import Foundation

enum Failure: LocalizedError, Equatable {
    case duplicate, invalid, denied, expired, offline, storage, uncertain
    case http(Int)
    case edition
    case unknownLocation
    case clockAhead

    var errorDescription: String? {
        switch self {
        case .edition: return tr("无法核对书籍版本。请关闭进度同步继续本机阅读，确认原版本后再开启。")
        case .unknownLocation: return tr("旧记录没有可用的章节定位，已保留云端进度")
        case .clockAhead: return tr("云端记录时间尚未到达，请核对设备时间，稍后重试或选择云端")
        case .duplicate: return tr("本章已有书签")
        case .invalid: return tr("地址、参数或服务器返回的数据无效")
        case .denied: return tr("无权阅读，请检查页流权限和书库授权")
        case .expired: return tr("认证失败或会话已失效，请重新登录")
        case .offline: return tr("网络不可用，请检查局域网权限和连接后重试")
        case .storage: return tr("本机存储失败，请检查设备可用空间")
        case .uncertain: return tr("未确认保存结果，请联网回读，勿重复提交")
        case .http(let code): return tr("请求失败（HTTP #）", code)
        }
    }
}

struct Identity: Codable {
    let id: String
    let roles: [String]
}

struct Ticket: Codable {
    let base: URL
    let user: Identity
    let cookies: [String: String]
    let device: String

    var scope: String {
        Data(base.absoluteString.utf8).base64EncodedString() + ":"
            + Data(user.id.utf8).base64EncodedString()
    }
}

final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

@MainActor
final class Session {
    let base: URL
    private let transport: URLSession
    private var valid = true
    private var localOnly = false
    private(set) var ticket: Ticket?
    var onExpire: () -> Void = {}
    private var persist: ((Ticket) throws -> Void)?
    private static let authCookies: Set<String> = ["LANTAI-SESSION", "lantai-remember-me"]

    func activate(save: @escaping (Ticket) throws -> Void) async throws -> Bool {
        do {
            let heartbeat = try await capabilities()
            try check()
            guard let ticket else { throw Failure.expired }
            try validate(ticket)
            try save(ticket)
            persist = save
            return heartbeat
        } catch {
            close()
            throw error
        }
    }

    private var homeCache: (etag: String, value: Home)?
    private var homeRequest = UUID()
    var filteredLists: [String: ReadListWindow] = [:]
    let readingQueue = ReadingQueue()
    let unversionedProgressID = UUID()
    let mutationQueue = ReadingQueue()
    var readingCard: Card?
    let streams = StreamAccess()
    var lastFinish: Task<Void, Never>?
    private(set) var foreground: UUID? = UUID()

    func setForeground(_ visible: Bool) {
        if !visible {
            foreground = nil
        } else if foreground == nil {
            foreground = UUID()
        }
    }

    static func normalized(_ address: String) throws -> URL {
        let input = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !input.isEmpty,
            let url = URL(string: input.contains("://") ? input : "https://" + input),
            url.scheme == "https", let host = url.host, !host.isEmpty,
            url.user == nil, url.password == nil, url.query == nil, url.fragment == nil,
            !url.pathComponents.contains("..")
        else {
            throw Failure.invalid
        }
        return url.appendingPathComponent("", isDirectory: true)
    }

    init(address: String, configuration: URLSessionConfiguration = .ephemeral) throws {
        base = try Self.normalized(address)
        #if DEBUG && targetEnvironment(simulator)
        if AppWords.fixtureRun != nil {
            configuration.protocolClasses = [OfflineCatalog.self]
        }
        #endif
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 15
        transport = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
    }

    static func logout(_ saved: Ticket) async throws {
        let session = try Session(address: saved.base.absoluteString)
        defer { session.close() }
        session.ticket = saved
        _ = try await session.send("api/logout", [:], method: "POST")
    }

    func close() {
        valid = false
        foreground = nil
        streams.close()
        homeCache = nil
        filteredLists.removeAll()
        lastFinish?.cancel()
        lastFinish = nil
        ticket = nil
        transport.invalidateAndCancel()
    }

    func check() throws {
        guard valid else {
            throw CancellationError()
        }
        try Task.checkCancellation()
    }

    func check(_ store: Store) throws {
        try check()
        guard ticket?.scope == store.scope else { throw Failure.expired }
    }

    func authenticate(name: String, password: String, device: String) async throws {
        guard !name.isEmpty, !name.contains(":"), !password.isEmpty, ticket == nil else {
            throw Failure.invalid
        }
        let token = Data("\(name):\(password)".utf8).base64EncodedString()
        let (data, cookies, _) = try await send(
            "api/v2/users/me", ["remember-me": "true"], basic: token)
        try check()
        try accept(data, cookies, device)
    }

    func restore(_ saved: Ticket, localOnly: Bool = false) async throws {
        guard saved.base == base, ticket == nil else {
            throw Failure.invalid
        }
        try validate(saved)
        ticket = saved
        if localOnly {
            self.localOnly = true
            return
        }
        do {
            let (data, cookies, _) = try await send("api/v2/users/me", [:])
            try accept(data, cookies, saved.device)
        } catch Failure.offline {
            self.localOnly = true
            throw Failure.offline
        } catch {
            close()
            throw error
        }
    }

    private func validate(_ value: Ticket) throws {
        guard !value.user.id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !value.device.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !value.cookies.isEmpty,
            value.cookies.allSatisfy({ name, value in
                Self.authCookies.contains(name) && !value.isEmpty
                    && value.utf8.allSatisfy { $0 > 32 && $0 < 127 && $0 != 59 }
            })
        else {
            throw Failure.expired
        }
        guard value.user.roles.contains("PAGE_STREAMING") else {
            throw Failure.denied
        }
    }

    private func accept(_ data: Data, _ cookies: [String: String], _ device: String) throws {
        let identity = try JSONDecoder().decode(Identity.self, from: data)
        if let previous = ticket, previous.user.id != identity.id {
            throw Failure.expired
        }
        let next = Ticket(base: base, user: identity, cookies: cookies, device: device)
        try check()
        try validate(next)
        ticket = next
    }

    func request(
        _ path: String, _ query: [String: String] = [:], method: String = "GET", body: Data? = nil
    )
        async throws -> Data
    {
        return try await authenticated(path, query, method: method, body: body).0
    }

    func advertisesPageMethod(_ path: String, method: String) async throws -> Bool {
        let (_, response) = try await authenticated(path, [:], method: "OPTIONS", body: nil)
        guard let allow = response.value(forHTTPHeaderField: "Allow") else { return false }
        return allow.split(separator: ",").contains {
            $0.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == method
        }
    }

    func progressionBytes(_ path: String) async throws -> Data? {
        let (data, response) = try await authenticated(path, [:], method: "GET", body: nil)
        if response.statusCode == 204 { return nil }
        guard response.statusCode == 200, !data.isEmpty else { throw Failure.invalid }
        return data
    }

    func home() async throws -> Home {
        let id = UUID()
        homeRequest = id
        let cached = homeCache
        let (data, response) = try await authenticated(
            "api/lantai/v1/app/home", ["limit": "16"], method: "GET", body: nil, etag: cached?.etag)
        guard id == homeRequest else { throw CancellationError() }
        if response.statusCode == 304, let cached { return cached.value }
        let value = try JSONDecoder().decode(Home.self, from: data)
        homeCache = response.value(forHTTPHeaderField: "ETag").map { ($0, value) }
        return value
    }

    private func authenticated(
        _ path: String, _ query: [String: String], method: String, body: Data?, etag: String? = nil
    ) async throws -> (Data, HTTPURLResponse) {
        guard !localOnly else { throw Failure.offline }
        guard ticket != nil else { throw Failure.expired }
        let (data, cookies, response) = try await send(
            path, query, method: method, body: body, etag: etag)
        if path != "api/v2/users/me", let previous = ticket, cookies != previous.cookies {
            let next = Ticket(base: base, user: previous.user, cookies: cookies, device: previous.device)
            do {
                try validate(next)
                try persist?(next)
            } catch {
                close()
                onExpire()
                throw error
            }
            ticket = next
        }
        return (data, response)
    }

    func json<T: Decodable>(
        _ path: String, _ query: [String: String] = [:], method: String = "GET", body: Data? = nil
    ) async throws -> T {
        let data = try await request(path, query, method: method, body: body)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func send(
        _ path: String, _ query: [String: String], method: String = "GET", body: Data? = nil,
        basic: String? = nil, etag: String? = nil
    ) async throws -> (Data, [String: String], HTTPURLResponse) {
        try check()
        guard path.hasPrefix("api/"), !path.contains(".."), !path.contains("%"),
            var parts = URLComponents(
                url: base.appendingPathComponent(path), resolvingAgainstBaseURL: false)
        else {
            throw Failure.invalid
        }
        if !query.isEmpty {
            parts.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        }
        guard let url = parts.url else {
            throw Failure.invalid
        }
        var request = URLRequest(url: url)
        if DownloadPolicy.wifiOnly {
            request.allowsCellularAccess = false
            request.allowsExpensiveNetworkAccess = false
            request.allowsConstrainedNetworkAccess = false
        }
        request.httpMethod = method
        request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        let sent = ticket?.cookies
        request.httpBody = body
        if body != nil {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        if let basic {
            request.setValue("Basic " + basic, forHTTPHeaderField: "Authorization")
        } else if let ticket {
            request.setValue(
                ticket.cookies.map { "\($0.key)=\($0.value)" }.joined(separator: "; "),
                forHTTPHeaderField: "Cookie")
        }
        let result: (Data, URLResponse)
        do {
            result = try await transport.data(for: request)
        } catch {
            try check()
            if let e = error as? URLError,
                [
                    .notConnectedToInternet, .timedOut, .networkConnectionLost, .cannotFindHost,
                    .cannotConnectToHost, .dnsLookupFailed,
                ].contains(e.code)
            {
                throw Failure.offline
            }
            throw error
        }
        try check()
        guard let response = result.1 as? HTTPURLResponse else {
            throw Failure.invalid
        }
        switch response.statusCode {
        case 200...299: break
        case 304 where etag != nil: break
        case 401, 302:
            // A concurrent response may already have rotated the active credentials.
            // Reject this request without replaying a potentially non-idempotent write.
            guard sent == ticket?.cookies else {
                throw Failure.expired
            }
            close()
            onExpire()
            throw Failure.expired
        case 403: throw Failure.denied
        default: throw Failure.http(response.statusCode)
        }
        var cookies = ticket?.cookies ?? [:]
        if let header = response.value(forHTTPHeaderField: "Set-Cookie") {
            for cookie in HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url) {
                guard Self.authCookies.contains(cookie.name), sent?[cookie.name] == cookies[cookie.name]
                else { continue }
                cookies[cookie.name] = cookie.expiresDate.map { $0 <= Date() } == true ? nil : cookie.value
            }
        }
        return (result.0, cookies, response)
    }
}

struct ServerAlias: Codable, Identifiable {
    let address: String
    let name: String
    var id: String { address }

    @MainActor
    func matches(_ input: String) -> Bool {
        (try? Session.normalized(input).absoluteString) == address
    }

    static func remembering(_ url: URL, name: String, in saved: [ServerAlias]) -> [ServerAlias] {
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = url.absoluteString
        let old = saved.first { $0.address == address }
        let fallback = old?.name ?? ((url.host ?? "") + url.path)
        return [ServerAlias(address: address, name: label.isEmpty ? fallback : label)]
            + saved.filter { $0.address != address }
    }
}

@MainActor
final class StreamAccess {
    private var revisions: [String: UUID] = [:]
    private var observer: (book: String, id: UUID, clear: () -> Void)?
    func observe(_ book: String, clear: @escaping () -> Void) -> UUID {
        let id = UUID()
        observer = (book, id, clear)
        return id
    }
    func remove(_ id: UUID?) {
        if observer?.id == id { observer = nil }
    }
    func revision(_ book: String) -> UUID? { revisions[book] }
    func revoke(_ book: String) {
        revisions[book] = UUID()
        if observer?.book == book { observer?.clear() }
    }
    func close() {
        observer?.clear()
        observer = nil
    }
}
