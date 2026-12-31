import Foundation

struct Profiles: Codable {
    private(set) var tickets: [Ticket] = []
    private(set) var active: String?
    var current: Ticket? { tickets.first { $0.scope == active } }

    static func decode(_ data: Data) throws -> Self {
        let decoder = JSONDecoder()
        if let legacy = try? decoder.decode(Ticket.self, from: data) {
            var migrated = Profiles()
            migrated.save(legacy)
            return migrated
        }
        return try decoder.decode(Self.self, from: data)
    }

    mutating func save(_ ticket: Ticket) {
        remove(ticket.scope)
        tickets.insert(ticket, at: 0)
        active = ticket.scope
    }

    mutating func remove(_ scope: String) {
        tickets.removeAll { $0.scope == scope }
        if active == scope { active = nil }
    }

    mutating func detach() { active = nil }
}

enum Discovery {
    static func address(host: String?, port: Int) throws -> String {
        guard let host, (1...65535).contains(port) else { throw Failure.invalid }
        let name = host.hasSuffix(".") ? String(host.dropLast()) : host
        guard name.lowercased().hasSuffix(".local"), name.count <= 253,
            name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({
                (1...63).contains($0.count) && $0.first != "-" && $0.last != "-"
                    && $0.utf8.allSatisfy {
                        (65...90).contains($0) || (97...122).contains($0)
                            || (48...57).contains($0) || $0 == 45
                    }
            })
        else { throw Failure.invalid }
        return "https://\(name):\(port)/"
    }
}

struct ReleaseInfo: Decodable {
    let version: String
    let url: URL

    static func source(_ address: String) throws -> URL {
        guard let url = URL(string: address), url.scheme == "https", url.host?.isEmpty == false,
            (1...65535).contains(url.port ?? 443),
            url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
        else { throw Failure.invalid }
        return url
    }

    func newer(than installed: String, source: URL) throws -> Bool {
        guard try Self.source(url.absoluteString).host == source.host, url.port == source.port else {
            throw Failure.invalid
        }
        func numbers(_ value: String) throws -> [Int] {
            let parts = value.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 3 else { throw Failure.invalid }
            return try parts.map {
                guard let number = Int($0), number >= 0, String(number) == $0 else { throw Failure.invalid }
                return number
            }
        }
        return try numbers(installed).lexicographicallyPrecedes(numbers(version))
    }
}

extension ReleaseInfo {
    static func check(_ address: String, installed: String,
                      configuration: URLSessionConfiguration = .ephemeral) async throws -> ReleaseInfo? {
        let source = try source(address)
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForRequest = 10
        #if DEBUG && targetEnvironment(simulator)
        if AppWords.fixtureRun != nil {
            configuration.protocolClasses = [OfflineCatalog.self]
        }
        #endif
        configuration.urlCache = nil
        let session = URLSession(configuration: configuration, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (stream, response) = try await session.bytes(from: source)
        guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == source else {
            throw Failure.invalid
        }
        var data = Data()
        for try await byte in stream {
            guard data.count < 16384 else { throw Failure.invalid }
            data.append(byte)
        }
        try Task.checkCancellation()
        let release = try JSONDecoder().decode(ReleaseInfo.self, from: data)
        return try release.newer(than: installed, source: source) ? release : nil
    }
}
