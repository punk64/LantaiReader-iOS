import Foundation
import ImageIO
import WebKit
import XCTest

#if SWIFT_PACKAGE
    @testable import LantaiCore
#else
    @testable import Lantai
#endif

private let pixel =
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg=="
private let accountJSON = #"{"id":"A","roles":["PAGE_STREAMING"]}"#
private let detailJSON =
    #"{"id":"b","media":{"pagesCount":12,"mediaProfile":"DIVINA"},"metadata":{"title":"样书"},"readProgress":{"page":7,"readDate":"2026-01-02T12:00:00Z"}}"#
private let markJSON =
    #"{"id":"m","bookId":"b","href":"ch1","marker":"BOOKMARK","textHighlight":"","note":"试读","progression":0.4}"#

private struct Reply {
    var status: Int
    var data: Data
    var cookie: String?
    var etag: String?
    var allow: String?
    var hold: ((@escaping () -> Void) -> Void)?
    init(_ status: Int = 200, _ body: String = "", _ cookie: String? = nil) {
        self.status = status
        data = Data(body.utf8)
        self.cookie = cookie
    }
}

private final class Mock: URLProtocol {
    static var route: (URLRequest) -> Reply = { _ in Reply(500) }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let result = Self.route(request)
        if let hold = result.hold {
            hold { self.deliver(result) }
            return
        }
        deliver(result)
    }

    private func deliver(_ result: Reply) {
        if result.status == 0 {
            client?.urlProtocol(self, didFailWithError: URLError(.timedOut))
            return
        }
        var headers: [String: String] = [:]
        headers["ETag"] = result.etag
        headers["Allow"] = result.allow
        headers["Set-Cookie"] = result.cookie
        let response = HTTPURLResponse(
            url: request.url!, statusCode: result.status, httpVersion: nil, headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: result.data)
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor
final class ReaderTests: XCTestCase {
    private let card = Card(id: "b", title: "样书", profile: "TXT", page: nil)
    private var book: Book {
        Book(
            card: card, count: 2,
            entries: [
                Entry(n: 1, title: "第一章", href: "ch1", chars: 100),
                Entry(n: 2, title: "第二章", href: "ch2", chars: 300),
            ])
    }
    private func client() throws -> Session {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Mock.self]
        return try Session(address: "fixture.invalid/reverse/", configuration: config)
    }

    private func login() async throws -> Session {
        let session = try client()
        Mock.route = { request in
            XCTAssertEqual(
                request.url?.absoluteString,
                "https://fixture.invalid/reverse/api/v2/users/me?remember-me=true")
            XCTAssertTrue(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true)
            return Reply(200, accountJSON, "LANTAI-SESSION=mock; Path=/; Secure")
        }
        try await session.authenticate(name: "sample", password: "fixture", device: "test")
        return session
    }

    private func store() throws -> Store {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        let fixture = Ticket(base: try Session.normalized("fixture.invalid/reverse/"),
                             user: Identity(id: "A", roles: []), cookies: [:], device: "")
        return try Store(root: root, scope: fixture.scope)
    }

    func testPermissionCookieRotationAndExpiry() async throws {
        XCTAssertThrowsError(try Session(address: "http://fixture.invalid"))
        XCTAssertThrowsError(try Session(address: "https://user@fixture.invalid"))
        let denied = try client()
        Mock.route = { _ in Reply(200, #"{"id":"A","roles":["FILE_DOWNLOAD"]}"#, "LANTAI-SESSION=mock") }
        do {
            try await denied.authenticate(name: "a", password: "b", device: "test")
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .denied) }
        XCTAssertNil(denied.ticket)
        let session = try await login()
        Mock.route = { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "LANTAI-SESSION=mock")
            return Reply(200, "{}", "LANTAI-SESSION=next; Path=/")
        }
        _ = try await session.request("api/lantai/v1/app/capabilities")
        XCTAssertEqual(session.ticket?.cookies["LANTAI-SESSION"], "next")
        Mock.route = { _ in Reply(403) }
        do {
            _ = try await session.page(book, 1, store: store(), offline: false)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .denied) }
        Mock.route = { _ in Reply(401) }
        do {
            _ = try await session.request("api/v2/users/me")
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .expired) }
        XCTAssertNil(session.ticket)
    }

    func testSwitchWhileInFlightAndScopeIsolation() async throws {
        let session = try await login()
        let ticket = try XCTUnwrap(session.ticket)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let first = try Store(root: root, scope: ticket.scope)
        try first.put("b", "private")
        for other in [
            Ticket(base: ticket.base, user: Identity(id: "B", roles: []), cookies: [:], device: ""),
            Ticket(base: URL(string: "https://other.invalid")!, user: ticket.user, cookies: [:], device: ""),
        ] {
            let value: String? = try Store(root: root, scope: other.scope).get("b")
            XCTAssertNil(value)
        }
        let started = expectation(description: "in flight")
        Mock.route = { _ in
            started.fulfill()
            Thread.sleep(forTimeInterval: 0.15)
            return Reply(200, "{}", "LANTAI-SESSION=stale")
        }
        let task = Task { try await session.request("api/v1/books/b") }
        await fulfillment(of: [started], timeout: 2)
        session.close()
        do {
            _ = try await task.value
            XCTFail()
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertNil(session.ticket)
    }

    func test501AndOfflineRelaunch() async throws {
        let session = try await login()
        Mock.route = { request in
            if request.url!.path.hasSuffix("/books/b") {
                return Reply(200, detailJSON.replacingOccurrences(of: "DIVINA", with: "TXT"))
            }
            let first = request.url!.query!.contains("from=501") ? 501 : 1
            let entries = (first...min(first + 499, 501)).map {
                Entry(n: $0, title: "标题", href: "ch\($0)", chars: 1)
            }
            let json = String(decoding: try! JSONEncoder().encode(entries), as: UTF8.self)
            return Reply(200, "{\"entries\":\(json),\"total\":501}")
        }
        let long = try await session.open(card)
        XCTAssertEqual(long.entries.last?.href, "ch501")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let ticket = try XCTUnwrap(session.ticket)
        let disk = try Store(root: root, scope: ticket.scope)
        Mock.route = { request in
            let n = request.url!.lastPathComponent
            let chapter = Chapter(
                chapter: Int(n)!, html: "<p>试读</p><img src='data:image/png;base64,\(pixel)'>", href: "ch" + n)
            return Reply(200, String(decoding: try! JSONEncoder().encode(chapter), as: UTF8.self))
        }
        let target = try await session.page(long, 501, store: disk, offline: false)
        XCTAssertEqual(try JSONDecoder().decode(Chapter.self, from: target).href, "ch501")
        try await session.download(book, store: disk) { _ in }
        session.close()
        let next = try client()
        Mock.route = { _ in Reply(0) }
        do {
            try await next.restore(ticket)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .offline) }
        let reopened = try Store(root: root, scope: ticket.scope)
        let copy = try XCTUnwrap(reopened.books().first)
        Mock.route = { _ in
            XCTFail("offline network")
            return Reply(500)
        }
        let page = try await next.page(copy, 2, store: reopened, offline: true)
        XCTAssertEqual(try JSONDecoder().decode(Chapter.self, from: page).href, "ch2")
    }

    func testPatchFallbackAndPageStreaming() async throws {
        let session = try await login()
        Mock.route = { request in
            switch request.url!.lastPathComponent {
            case "b": return Reply(200, detailJSON)
            case "progression":
                return Reply(
                    200, #"{"modified":"2026-01-02T12:00:00Z","device":{"id":"","name":""},"locator":{}}"#)
            case "7":
                XCTAssertTrue(request.url!.path.hasSuffix("/pages/7"))
                XCTAssertTrue(request.url!.query!.contains("convert=jpeg"))
                var response = Reply()
                response.data = Data(base64Encoded: pixel)!
                return response
            default:
                XCTFail()
                return Reply(500)
            }
        }
        let comic = try await session.open(card)
        let disk = try store()
        let pos = try await ProgressSync(book: comic, store: disk, session: session).remote()
        XCTAssertEqual(pos?.number, 7)
        XCTAssertEqual(pos?.modified, "2026-01-02T12:00:00Z")
        _ = try await session.page(comic, 7, store: disk, offline: false)
    }

    func testConflictRetainsBothAndDoesNotWrite() async throws {
        let session = try await login()
        let sync = ProgressSync(book: book, store: try store(), session: session)
        try sync.record(2, 0.5)
        let pending = try XCTUnwrap(sync.state().pending)
        XCTAssertEqual(pending.locator.locations?.totalProgression, 0.625)
        XCTAssertEqual(pending.locator.type, "text/plain")
        let other = book.point(1, 0.8, device: "web", now: Date.distantPast)
        let data = try JSONEncoder().encode(other)
        Mock.route = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            return Reply(200, String(decoding: data, as: UTF8.self))
        }
        let conflict = try await sync.sync()
        XCTAssertTrue(conflict.conflict)
        XCTAssertEqual(conflict.pending, pending)
        XCTAssertEqual(conflict.remote, other)
        let remotePlan = try await sync.prepare(useRemote: true)
        try sync.applied(remotePlan, chapter: 1, fraction: 0.8)
        XCTAssertEqual(try sync.state().current, other)
    }

    private nonisolated static func stream(_ request: URLRequest, epub: Bool = false) -> Reply? {
        guard let url = request.url, url.path.contains("/chapter/") else { return nil }
        let n = url.lastPathComponent
        let href = epub ? "text/b.xhtml" : "ch" + n
        return Reply(200, #"{"chapter":\#(n),"href":"\#(href)","html":"<p>合成正文</p>"}"#)
    }

    func test409AndLostResponsePreserveTimestamp() async throws {
        let session = try await login()
        let sync = ProgressSync(book: book, store: try store(), session: session)
        try sync.record(1, 0.1)
        let first = try XCTUnwrap(sync.state().pending)
        Mock.route = { request in
            if let page = Self.stream(request) { return page }
            return request.httpMethod == "PUT" ? Reply(0) : Reply(204)
        }
        do {
            _ = try await sync.sync()
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .offline) }
        XCTAssertEqual(try sync.state().pending, first)
        var put = false
        let encoded = try JSONEncoder().encode(first)
        Mock.route = { request in
            if let page = Self.stream(request) { return page }
            if request.httpMethod == "PUT" {
                put = true
                return Reply(409)
            }
            return put ? Reply(200, String(decoding: encoded, as: UTF8.self)) : Reply(204)
        }
        let state = try await sync.sync()
        XCTAssertNil(state.pending)
        XCTAssertEqual(state.base, first)
        XCTAssertFalse(state.conflict)
    }

    func testAnnotationTimeoutReadbackAndDeduplication() async throws {
        let session = try await login()
        let disk = try store()
        var draft = try JSONDecoder().decode(Annotation.self, from: Data(markJSON.utf8))
        draft.id = nil
        var count = 0
        Mock.route = { request in
            if request.httpMethod == "POST" {
                count += 1
                return Reply(0)
            }
            return Reply(200, "[]")
        }
        for _ in 0..<2 {
            do {
                _ = try await session.create(draft, book: book, store: disk)
                XCTFail()
            } catch { XCTAssertEqual(error as? Failure, .uncertain) }
        }
        XCTAssertEqual(count, 1)
        Mock.route = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            return Reply(200, "[\(markJSON)]")
        }
        let result = try await session.create(draft, book: book, store: disk)
        XCTAssertEqual(result.id, "m")
    }

    func testFalseSuccessRejectedAndRealReadbackRequired() async throws {
        let session = try await login()
        var draft = try JSONDecoder().decode(Annotation.self, from: Data(markJSON.utf8))
        draft.id = nil
        for response in [#"{"ok":true}"#, markJSON] {
            Mock.route = { request in request.httpMethod == "POST" ? Reply(200, response) : Reply(200, "[]") }
            do {
                _ = try await session.create(draft, book: book, store: store())
                XCTFail()
            } catch { XCTAssertTrue(error is DecodingError || error as? Failure == .uncertain) }
        }
        var saved = false
        Mock.route = { request in
            if request.httpMethod == "POST" {
                saved = true
                return Reply(200, markJSON)
            }
            return Reply(200, saved ? "[\(markJSON)]" : "[]")
        }
        let result = try await session.create(draft, book: book, store: store())
        XCTAssertEqual(result.id, "m")
    }

    func testWebKitChapterImageSelectionAndScriptIsolation() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        let body = String(repeating: "<p onclick='window.bad=1'>合成章节</p>", count: 80)
        let chapter = Chapter(
            chapter: 2,
            html: "<svg><script>window.bad=1</script><image href='data:image/png;base64,\(pixel)'/><image xlink:href='data:image/png;base64,\(pixel)'/></svg><img src='data:image/png;base64,\(pixel)'>\(body)",
            href: "ch2")
        let host = ReaderWeb(bookID: "b", chapter: chapter, fraction: 0.4, fontSize: 18)
        let loaded = expectation(description: "native text")
        let selection = expectation(description: "selection")
        let moved = expectation(description: "position")
        host.onText = { text in
            XCTAssertTrue(text.contains("合成章节"))
            loaded.fulfill()
        }
        host.onSelection = { if $0.contains("合成章节") { selection.fulfill() } }
        host.onScroll = { if $0 > 0.95 { moved.fulfill() } }
        let view = host.makeView()
        defer { host.close() }
        await fulfillment(of: [loaded], timeout: 8)
        try await Task.sleep(for: .milliseconds(400))
        let result = try await view.evaluateJavaScript(
            """
            (() => {
                const p = document.querySelector('p');
                p.click();
                getSelection().selectAllChildren(p);
                const ok = !window.bad && !p.hasAttribute('onclick') && document.images.length===3 && Array.from(document.images).every(i=>i.naturalWidth===1) && scrollY>0;
                const highlighted = spokenRange(0,4) && CSS.highlights.has('spoken');
                scrollTo(0,document.documentElement.scrollHeight);
                return ok && highlighted;
            })()
            """)
        XCTAssertEqual(result as? Bool, true)
        await fulfillment(of: [selection, moved], timeout: 5)
    }

    func testAuthenticationBoundariesAndRestoreIdentity() async throws {
        XCTAssertThrowsError(try Session(address: ""))
        let auth = try client()
        Mock.route = { _ in
            XCTFail("empty username")
            return Reply(500)
        }
        do {
            try await auth.authenticate(name: "", password: "x", device: "test")
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .invalid) }
        Mock.route = { _ in Reply(401) }
        do {
            try await auth.authenticate(name: "u", password: "x", device: "test")
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .expired) }
        let original = try await login()
        let saved = try XCTUnwrap(original.ticket)
        for code in [200, 401, 403] {
            let fresh = try client()
            Mock.route = { _ in Reply(code, accountJSON.replacingOccurrences(of: "\"A\"", with: "\"B\"")) }
            do {
                try await fresh.restore(saved)
                XCTFail()
            } catch { XCTAssertNil(fresh.ticket) }
        }
        let fresh = try client()
        Mock.route = { _ in Reply(200, accountJSON) }
        try await fresh.restore(saved)
        XCTAssertEqual(fresh.ticket?.scope, saved.scope)
    }

    func testCapabilitiesHomeLibraryAndPrivacy() async throws {
        let session = try await login()
        var paths: [String] = []
        Mock.route = { request in
            let path = request.url!.path
            paths.append(path)
            switch request.url!.lastPathComponent {
            case "capabilities": return Reply(200, #"{"apiVersion":1,"heartbeat":true}"#)
            case "home":
                return Reply(
                    200,
                    #"{"continueReading":[{"id":"b","title":"样书","profile":"DIVINA","page":7}],"recentRead":[],"added":[]}"#
                )
            case "list":
                XCTAssertEqual(request.httpMethod, "POST")
                return Reply(200, "{\"content\":[\(detailJSON)],\"totalPages\":1}")
            case "heartbeat": return Reply(200, #"{"id":"s","bookId":"b","active":true}"#)
            case "stop": return Reply(200, #"{"id":"s","bookId":"b","active":false}"#)
            default:
                XCTFail(path)
                return Reply(500)
            }
        }
        let enabled = try await session.capabilities()
        XCTAssertTrue(enabled)
        let home: Home = try await session.json("api/lantai/v1/app/home")
        let results = try await session.search("样书", profile: "DIVINA", page: 0)
        XCTAssertEqual(home.continueReading.first?.id, results.content.first?.id)
        for privacy in [true, false] {
            try await session.activity(book: book, page: 1, privateReading: privacy)
            try await session.activity(book: book, page: nil, privateReading: privacy)
        }
        XCTAssertEqual(paths.count, 6)
        XCTAssertTrue(paths[4].hasSuffix("/heartbeat"))
        XCTAssertTrue(paths[5].hasSuffix("/stop"))
    }

    func testEPUBPositionRoundTripAndReset() async throws {
        let session = try await login()
        let epub = Book(
            card: Card(id: "ep", title: "电子书", profile: "EPUB", page: nil), count: 2,
            entries: [
                Entry(n: 1, title: "一", href: "text/a.xhtml", chars: 25),
                Entry(n: 2, title: "二", href: "text/b.xhtml", chars: 75),
            ])
        let disk = try store()
        let sync = ProgressSync(book: epub, store: disk, session: session)
        var response = Reply(204)
        var puts = 0
        Mock.route = { req in
            if let page = Self.stream(req, epub: true) { return page }
            if req.httpMethod == "PUT" {
                puts += 1
                guard let input = req.httpBodyStream else {
                    XCTFail("missing body")
                    return Reply(400)
                }
                input.open()
                defer { input.close() }
                var bytes = [UInt8](repeating: 0, count: 4096)
                let size = input.read(&bytes, maxLength: bytes.count)
                let value = try! JSONDecoder().decode(Position.self, from: Data(bytes.prefix(size)))
                XCTAssertEqual(value.locator.href, "text/b.xhtml")
                XCTAssertEqual(value.locator.type, "application/xhtml+xml")
                XCTAssertEqual(value.locator.locations?.totalProgression, 0.625)
                XCTAssertEqual(value.device.id, "test")
                response = Reply(200, String(decoding: bytes.prefix(size), as: UTF8.self))
                return Reply(204)
            }
            return response
        }
        let initial = try await sync.sync()
        XCTAssertNil(initial.current)
        XCTAssertEqual(puts, 0)
        try sync.record(2, 0.5)
        let written = try await sync.sync()
        XCTAssertNil(written.pending)
        XCTAssertEqual(puts, 1)
        let reopened = ProgressSync(book: epub, store: disk, session: session)
        XCTAssertEqual(try reopened.state().current?.fraction, 0.5)
        XCTAssertEqual(epub.annotationProgress(2, 0.5), 0.75)
        XCTAssertEqual(epub.annotationFraction(2, 0.75), 0.5)
        response = Reply(204)
        let plan = try await reopened.prepare()
        try reopened.applied(plan, chapter: 1, fraction: 0)
        let cleared = try await reopened.sync()
        XCTAssertNil(cleared.current)
    }

    func testEqualTimeConflictAndExplicitLocalChoice() async throws {
        let session = try await login()
        let sync = ProgressSync(book: book, store: try store(), session: session)
        try sync.record(1, 0.25)
        let pending = try XCTUnwrap(sync.state().pending)
        let remote = Position(
            modified: pending.modified, device: pending.device,
            locator: book.point(2, 0.9, device: "web").locator)
        let data = try JSONEncoder().encode(remote)
        var code = 204
        Mock.route = { req in
            if let page = Self.stream(req) { return page }
            if req.httpMethod == "PUT" {
                code = 200
                return Reply(409)
            }
            return code == 204 ? Reply(204) : Reply(200, String(decoding: data, as: UTF8.self))
        }
        let conflict = try await sync.sync()
        XCTAssertEqual(conflict.pending, pending)
        XCTAssertEqual(conflict.remote, remote)
        XCTAssertTrue(conflict.conflict)
        try await Task.sleep(for: .milliseconds(5))
        try await applyTextChoice(sync)
        var written = false
        let local = try JSONEncoder().encode(sync.state().pending)
        Mock.route = { request in
            if let page = Self.stream(request) { return page }
            if request.httpMethod == "PUT" {
                written = true
                return Reply(204)
            }
            return Reply(200, String(decoding: written ? local : data, as: UTF8.self))
        }
        let confirmed = try await sync.sync()
        XCTAssertTrue(written)
        XCTAssertNil(confirmed.pending)
        XCTAssertEqual(confirmed.current?.number, 1)
    }

    func testPDFPageRetryAndDownloadRestriction() async throws {
        let session = try await login()
        let disk = try store()
        let pdf = Book(card: Card(id: "pdf", title: "样本", profile: "PDF", page: nil), count: 9, entries: [])
        Mock.route = { _ in
            XCTFail("no PDF download")
            return Reply(500)
        }
        do {
            try await session.download(pdf, store: disk) { _ in }
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .invalid) }
        Mock.route = { _ in Reply(200, "broken") }
        do {
            _ = try await session.page(pdf, 9, store: disk, offline: false)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .invalid) }
        Mock.route = { request in
            XCTAssertTrue(request.url!.path.hasSuffix("/pdf/pages/9"))
            var response = Reply()
            response.data = Data(base64Encoded: pixel)!
            return response
        }
        _ = try await session.page(pdf, 9, store: disk, offline: false)
        XCTAssertEqual(pdf.point(9, 0, device: "test").locator.type, "application/pdf")
    }

    func testOfflineDraftAndWriteDenied() async throws {
        let session = try await login()
        let disk = try store()
        let draft = Annotation(
            bookId: "b", href: "ch1", marker: "HIGHLIGHT", progression: 0.2, textHighlight: "试读", note: "离线")
        try disk.keep(draft, book: book)
        try disk.keep(draft, book: book)
        Mock.route = { req in req.httpMethod == "POST" ? Reply(403) : Reply(200, "[]") }
        do {
            _ = try await session.create(draft, book: book, store: disk)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .denied) }
        let items = try disk.drafts(book)
        XCTAssertEqual(items.count, 1)
        XCTAssertNil(items.first?.id)
    }

    func testSleepAndInterruptionPolicy() async {
        let now = Date()
        var policy = PlaybackPolicy()
        policy.interrupted(wasPlaying: false)
        XCTAssertFalse(policy.resume(allowed: true))
        policy.interrupted(wasPlaying: true)
        XCTAssertTrue(policy.resume(allowed: true))
        XCTAssertFalse(policy.resume(allowed: true))
        policy.interrupted(wasPlaying: true)
        XCTAssertFalse(policy.resume(allowed: false))
        policy.setSleep(minutes: 1, now: now)
        policy.interrupted(wasPlaying: true)
        XCTAssertTrue(policy.mayContinue(at: now.addingTimeInterval(59)))
        XCTAssertFalse(policy.resume(allowed: true, now: now.addingTimeInterval(60)))
        XCTAssertFalse(policy.mayContinue(at: now.addingTimeInterval(61)))
    }

    func testStaleFrameAndUnknownBridgeActionRejected() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        let chapter = Chapter(
            chapter: 1,
            html: "<p>正文</p><img src='https://fixture.invalid/out'><a href='javascript:void(0)'>测试</a>",
            href: "ch1")
        let host = ReaderWeb(bookID: "b", chapter: chapter, fraction: 0, fontSize: 18)
        let loaded = expectation(description: "page")
        host.onText = { _ in loaded.fulfill() }
        host.onScroll = { _ in XCTFail("stale progress") }
        let view = host.makeView()
        defer { host.close() }
        await fulfillment(of: [loaded], timeout: 8)
        let invalid = try await view.callAsyncJavaScript(
            """
            try {
                await send({method:"POST",book:"other"});
                return false;
            } catch {
                return document.querySelectorAll('img,a').length === 0;
            }
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(invalid as? Bool, true)
        host.active = { false }
        let stale = try await view.callAsyncJavaScript(
            """
            try {
                await send({ratio:0.5});
                return false;
            } catch { return true; }
            """, arguments: [:], in: nil, contentWorld: .page)
        XCTAssertEqual(stale as? Bool, true)
    }

    func testInterruptedDownloadResumeAndMissingResource() async throws {
        let session = try await login()
        let disk = try store()
        var sample = book
        sample.version = "v1"
        var calls: [Int] = []
        Mock.route = { request in
            let n = Int(request.url!.lastPathComponent)!
            calls.append(n)
            if calls.count == 2 {
                return Reply(0)
            }
            let data = try! JSONEncoder().encode(Chapter(chapter: n, html: "<p>样书</p>", href: "ch\(n)"))
            return Reply(200, String(decoding: data, as: UTF8.self))
        }
        do {
            try await session.download(sample, store: disk) { _ in }
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .offline) }
        XCTAssertTrue(try disk.books().isEmpty)
        try await session.download(sample, store: disk) { _ in }
        XCTAssertEqual(calls, [1, 2, 2])
        XCTAssertEqual(try disk.books().first?.version, "v1")
        sample.version = "v2"
        XCTAssertThrowsError(try disk.read(sample, 1))
        Mock.route = { _ in
            Reply(
                200,
                #"{"chapter":1,"href":"ch1","html":"<img src='data:image/svg+xml;charset=utf-8,%3Csvg'>"}"#)
        }
        do {
            try await session.download(sample, store: disk) { _ in }
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .invalid) }
        XCTAssertEqual(try disk.books().first?.version, "v1")
    }

    func testDuplicateChapterAndReadbackIDMismatch() async throws {
        let session = try await login()
        let disk = try store()
        let draft = Annotation(
            bookId: "b", href: "ch1", marker: "BOOKMARK", progression: 0.2, textHighlight: "", note: "试读")
        Mock.route = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            return Reply(200, "[\(markJSON)]")
        }
        do {
            _ = try await session.create(draft, book: book, store: disk)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .duplicate) }
        XCTAssertTrue(try disk.drafts(book).isEmpty)
        var sent = false
        let content = markJSON.replacingOccurrences(of: "0.4", with: "0.2")
        Mock.route = { request in
            if request.httpMethod == "POST" {
                sent = true
                return Reply(200, content)
            }
            let another = content.replacingOccurrences(of: "\"m\"", with: "\"other\"")
            return Reply(200, sent ? "[\(another)]" : "[]")
        }
        do {
            _ = try await session.create(draft, book: book, store: disk)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .uncertain) }
    }
}

extension ReaderTests {
    func testAliasesKeepProxyPathsAndSelectedServer() throws {
        let first = try Session.normalized("fixture.invalid/lt/")
        let next = try Session.normalized("https://fixture.invalid:8443/proxy/t")
        var servers = ServerAlias.remembering(first, name: "S", in: [])
        servers = ServerAlias.remembering(next, name: "T", in: servers)
        let saved = try JSONDecoder().decode([ServerAlias].self, from: JSONEncoder().encode(servers))
        let selected = try XCTUnwrap(saved.first { $0.name == "T" })
        XCTAssertEqual(selected.address, "https://fixture.invalid:8443/proxy/t/")
        XCTAssertEqual(saved.filter { $0.matches(selected.address) }.map(\.name), ["T"])
        XCTAssertEqual(ServerAlias.remembering(next, name: "", in: saved).map(\.name), ["T", "S"])
        XCTAssertThrowsError(try Session.normalized("https://fixture.invalid/?key=x"))
    }

    func testHome304IsScopedAndEmptyReplacesFeatured() async throws {
        let session = try await login()
        let empty = #"{"continueReading":[],"added":[],"recentRead":[]}"#
        var round = 0
        Mock.route = { request in
            round += 1
            switch round {
            case 1:
                XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
                var response = Reply(
                    200,
                    #"{"continueReading":[],"added":[],"recentRead":[{"title":"新","id":"b","profile":"TXT","page":1}],"libraries":[{"id":"l","name":"库"}]}"#
                )
                response.etag = "\"first\""
                return response
            case 2:
                XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "\"first\"")
                return Reply(304)
            default: return Reply(200, empty)
            }
        }
        let first = try await session.home()
        let cached = try await session.home()
        XCTAssertEqual(first.featured?.id, "b")
        XCTAssertEqual(cached.libraries?.first?.id, "l")
        let refreshed = try await session.home()
        XCTAssertNil(refreshed.featured)
        session.close()
        let other = try await login()
        Mock.route = { request in
            XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
            return Reply(304)
        }
        do {
            _ = try await other.home()
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .http(304)) }
    }

    func testCatalogFilterWireAndPaging() async throws {
        let session = try await login()
        var query = CatalogQuery(
            text: "合成", profile: "TXT", library: "L", read: "IN_PROGRESS", serial: "ENDED", letter: "A",
            genre: "小说", region: "__none", scrape: "done", year: "2026", sort: "lastModified,desc", size: 12)
        let json = try JSONSerialization.jsonObject(with: query.body()) as! [String: Any]
        let condition = json["condition"] as! [String: Any]
        let parts = condition["allOf"] as! [[String: Any]]
        XCTAssertEqual(parts.count, 6)
        XCTAssertEqual(json["fullTextSearch"] as? String, "合成")
        XCTAssertEqual((parts[2]["readStatus"] as? [String: String])?["value"], "IN_PROGRESS")
        XCTAssertEqual((parts[3]["bookSeriesFilter"] as? [String: Any])?["regionUnknown"] as? Bool, true)
        XCTAssertEqual((parts[5]["releaseDate"] as? [String: String])?["dateTime"], "2027-01-01T00:00:00Z")
        Mock.route = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertTrue(request.url!.path.hasSuffix("/api/v1/books/list"))
            XCTAssertTrue(request.url!.query!.contains("page=2"))
            XCTAssertTrue(request.url!.query!.contains("size=12"))
            return Reply(200, #"{"totalPages":0,"content":[]}"#)
        }
        let page = try await session.search(query, page: 2)
        XCTAssertTrue(page.content.isEmpty)
        query.year = "20"
        XCTAssertThrowsError(try query.body())
        query = CatalogQuery()
        XCTAssertEqual(String(decoding: try query.body(), as: UTF8.self), "{}")
    }

    func testWantedRequiresFreshReadback() async throws {
        let session = try await login()
        var methods: [String] = []
        Mock.route = { request in
            XCTAssertTrue(request.url!.path.hasSuffix("/want-to-read/book/b"))
            methods.append(request.httpMethod!)
            return Reply(200, #"{"wanted":true}"#)
        }
        let added = try await session.wanted(card, change: true)
        XCTAssertTrue(added)
        do {
            _ = try await session.wanted(card, change: false)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .uncertain) }
        XCTAssertEqual(methods, ["POST", "GET", "DELETE", "GET"])
    }

    func testWeightedLegacyTextAndBookmarkRoundTrip() async throws {
        let session = try await login()
        let sync = ProgressSync(book: book, store: try store(), session: session)
        Mock.route = { request in
            if request.url!.lastPathComponent == "progression" {
                return Reply(
                    200, #"{"modified":"old","device":{"id":"","name":""},"locator":{"href":"","type":""}}"#)
            }
            return Reply(
                200,
                detailJSON.replacingOccurrences(of: "DIVINA", with: "TXT").replacingOccurrences(
                    of: "12,", with: "8,"
                ).replacingOccurrences(of: "page\":7", with: "page\":5"))
        }
        let point = try await sync.remote()
        XCTAssertEqual(point?.number, 2)
        XCTAssertEqual(point?.fraction, 0.5)
        XCTAssertEqual(point?.locator.locations?.totalProgression, 0.625)
        let mark = book.annotationProgress(2, 0.5)
        XCTAssertEqual(mark, 0.75)
        XCTAssertEqual(book.annotationFraction(2, mark), 0.5)
    }

    func testClockStopsOnceAfterFailedWriteKeepsPending() async throws {
        let session = try await login()
        let sync = ProgressSync(book: book, store: try store(), session: session)
        let clock = ReadingClock(sync: sync)
        var events: [String] = []
        Mock.route = { request in
            if let page = Self.stream(request) { return page }
            let key = request.url!.lastPathComponent
            events.append(key)
            switch key {
            case "heartbeat": return Reply(200, #"{"bookId":"b","id":"session","active":true}"#)
            case "stop": return Reply(200, #"{"bookId":"b","id":"session","active":false}"#)
            default: return Reply(request.httpMethod == "PUT" ? 503 : 204)
            }
        }
        try await clock.beat(2)
        try sync.record(2, 0.3)
        let original = try sync.state().pending
        do {
            try await clock.finish(flush: true)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .http(503)) }
        try await clock.finish(flush: false)
        XCTAssertEqual(events, ["heartbeat", "heartbeat", "progression", "progression", "stop"])
        XCTAssertEqual(try sync.state().pending, original)
    }

    func testUnconfirmedHeartbeatNeverStopsAnotherDevice() async throws {
        let session = try await login()
        let clock = ReadingClock(sync: ProgressSync(book: book, store: try store(), session: session))
        Mock.route = { request in
            XCTAssertEqual(request.url!.lastPathComponent, "heartbeat")
            return Reply(200, #"{"id":"session","bookId":"different","active":true}"#)
        }
        do {
            try await clock.beat(1)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .uncertain) }
        try await clock.finish(flush: false)
    }

    func testResetAndConcurrentChange() async throws {
        let session = try await login()
        var detail = detailJSON
        Mock.route = { request in
            if request.url?.lastPathComponent == "1" {
                var page = Reply()
                page.data = Data(base64Encoded: pixel)!
                return page
            }
            if request.httpMethod == "DELETE" {
                detail =
                    #"{"id":"b","media":{"pagesCount":12,"mediaProfile":"DIVINA"},"metadata":{"title":"样书"}}"#
                return Reply(204)
            }
            if request.url!.lastPathComponent == "progression" { return Reply(204) }
            return Reply(200, detail)
        }
        let comic = try await session.open(card)
        let disk = try store()
        let sync = ProgressSync(book: comic, store: disk, session: session)
        let reset = try await sync.setCompleted(false)
        XCTAssertNil(reset.page)
        XCTAssertNil(try ProgressSync(book: comic, store: disk, session: session).state().current)
        Mock.route = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            return Reply(200, detailJSON.replacingOccurrences(of: "page\":7", with: "page\":8"))
        }
        do {
            _ = try await sync.setCompleted(true)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .uncertain) }
    }
}

extension ReaderTests {
    func testLocalOnlyRestoreAndSuspendedPendingWrite() async throws {
        let session = try await login()
        let offline = try client()
        Mock.route = { _ in
            XCTFail("离线不应发包")
            return Reply(500)
        }
        try await offline.restore(XCTUnwrap(session.ticket), localOnly: true)
        do {
            _ = try await offline.home()
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .offline) }
        let sync = ProgressSync(book: book, store: try store(), session: session)
        try sync.record(1, 0.25)
        sync.suspendWrites()
        XCTAssertThrowsError(try sync.record(2, 0.75))
        Mock.route = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            return Reply(204)
        }
        do {
            _ = try await sync.sync()
            XCTFail()
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(try sync.state().pending?.fraction, 0.25)
    }

    func testPageStreamingOnlyFourFormatsAndDenial() async throws {
        let session = try await login()
        let disk = try store()
        for profile in ["EPUB", "TXT", "DIVINA", "PDF"] {
            let isText = ["TXT", "EPUB"].contains(profile)
            Mock.route = { request in
                let path = request.url!.path
                XCTAssertEqual(request.httpMethod, "GET")
                switch path {
                case "/reverse/api/v1/books/b":
                    return Reply(200, detailJSON.replacingOccurrences(of: "DIVINA", with: profile))
                case "/reverse/api/lantai/v1/read/b/outline":
                    XCTAssertTrue(isText)
                    return Reply(200, #"{"entries":[{"n":1,"title":"一","href":"a","chars":100}],"total":1}"#)
                case "/reverse/api/lantai/v1/read/b/chapter/1":
                    XCTAssertTrue(isText)
                    return Reply(200, #"{"chapter":1,"href":"a","html":"<p>合成</p>"}"#)
                case "/reverse/api/v1/books/b/pages/1":
                    XCTAssertFalse(isText)
                    var reply = Reply()
                    reply.data = Data(base64Encoded: pixel)!
                    return reply
                default:
                    XCTFail("出现预期外路径")
                    return Reply(400)
                }
            }
            let value = try await session.open(card)
            let bytes = try await session.page(value, 1, store: disk, offline: false)
            XCTAssertFalse(bytes.isEmpty)
            Mock.route = { _ in Reply(403) }
            do {
                _ = try await session.page(value, 1, store: disk, offline: false)
                XCTFail()
            } catch { XCTAssertEqual(error as? Failure, .denied) }
            XCTAssertThrowsError(try disk.read(value, 1))
        }
    }

    func testLegacyPatchBaselineMovesBeforeWrite() async throws {
        let session = try await login()
        var detail = detailJSON.replacingOccurrences(of: #""id":"b""#, with: #""id":"b","fileHash":"v1""#)
        Mock.route = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            if request.url!.lastPathComponent == "progression" {
                return Reply(
                    200,
                    #"{"modified":"legacy","device":{"id":"","name":""},"locator":{"href":"","type":""}}"#)
            }
            return Reply(200, detail)
        }
        let comic = try await session.open(card)
        let sync = ProgressSync(book: comic, store: try store(), session: session)
        let plan = try await sync.prepare()
        try sync.applied(plan, chapter: 7, fraction: 0)
        try sync.record(8, 0)
        detail = detailJSON.replacingOccurrences(of: "page\":7", with: "page\":9")
        let result = try await sync.sync()
        XCTAssertTrue(result.conflict)
        XCTAssertEqual(result.remote?.number, 9)
        XCTAssertEqual(result.pending?.number, 8)
    }

    func testOverlappingSyncSinglePutAndRepeatedStop() async throws {
        let session = try await login()
        let disk = try store()
        let first = ProgressSync(book: book, store: disk, session: session)
        let second = ProgressSync(book: book, store: disk, session: session)
        try first.record(2, 0.75)
        let expected = try JSONEncoder().encode(XCTUnwrap(first.state().pending))
        var puts = 0
        var stops = 0
        Mock.route = { request in
            if let page = Self.stream(request) { return page }
            switch request.url!.lastPathComponent {
            case "heartbeat": return Reply(200, #"{"id":"s","bookId":"b","active":true}"#)
            case "stop":
                stops += 1
                return Reply(200, #"{"id":"s","bookId":"b","active":false}"#)
            default:
                if request.httpMethod == "PUT" {
                    puts += 1
                    return Reply(204)
                }
                return puts == 0 ? Reply(204) : Reply(200, String(decoding: expected, as: UTF8.self))
            }
        }
        let clock = ReadingClock(sync: first)
        try await clock.beat(2)
        async let a: Void = clock.finish(flush: true)
        async let b = second.sync()
        _ = try await (a, b)
        try await clock.finish(flush: true)
        XCTAssertEqual(puts, 1)
        XCTAssertEqual(stops, 1)
        XCTAssertNil(try first.state().pending)
    }
}

extension ReaderTests {
    func testBackgroundNeverAdoptsUnappliedRemote() async throws {
        let session = try await login()
        let disk = try store()
        let sync = ProgressSync(book: book, store: disk, session: session)
        let first = book.point(1, 0.2, device: "local")
        let other = book.point(2, 0.6, device: "other")
        try disk.put("progress/b", ReadingState(base: first))
        let bytes = try JSONEncoder().encode(other)
        var writes = 0
        Mock.route = { request in
            if let page = Self.stream(request) { return page }
            if request.httpMethod == "PUT" {
                writes += 1
                return Reply(204)
            }
            return Reply(200, String(decoding: bytes, as: UTF8.self))
        }
        let background = try await sync.sync()
        XCTAssertTrue(background.conflict, "未应用的远端位置需要冲突提示")
        XCTAssertTrue(try sync.state().base == first, "不能提前推进基线")
        try? sync.record(1, 0.4)
        _ = try await sync.sync()
        _ = try await sync.sync()
        XCTAssertEqual(writes, 0)
    }

    func testEmpty200PreservesBase() async throws {
        let session = try await login()
        let disk = try store()
        let sync = ProgressSync(book: book, store: disk, session: session)
        let first = book.point(1, 0.2, device: "local")
        try disk.put("progress/b", ReadingState(base: first))
        Mock.route = { _ in Reply(200) }
        do {
            _ = try await sync.sync()
            XCTFail("空 200 必须拒绝")
        } catch { XCTAssertEqual(error as? Failure, .invalid) }
        XCTAssertTrue(try sync.state().base == first, "必须保留原基线")
    }

    func testFutureClockDoesNotRetry() async throws {
        let session = try await login()
        let disk = try store()
        let sync = ProgressSync(book: book, store: disk, session: session)
        let remote = book.point(2, 0.8, device: "other", now: Date().addingTimeInterval(86400))
        try sync.record(1, 0.2)
        let encoded = try JSONEncoder().encode(remote)
        var writes = 0
        Mock.route = { request in
            if request.httpMethod == "PUT" {
                writes += 1
                return Reply(409)
            }
            return Reply(200, String(decoding: encoded, as: UTF8.self))
        }
        _ = try await sync.sync()
        for _ in 0..<2 {
            do {
                try await applyTextChoice(sync)
                XCTFail("快钟下必须阻止无效重试")
            } catch { XCTAssertTrue(error.localizedDescription.contains("时间")) }
            _ = try await sync.sync()
            XCTAssertTrue(try sync.state().conflict)
        }
        XCTAssertEqual(writes, 0)
    }

    func testCompletedTextEmptyHref() async throws {
        let session = try await login()
        let sync = ProgressSync(book: book, store: try store(), session: session)
        Mock.route = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            if request.url!.lastPathComponent == "progression" {
                return Reply(
                    200,
                    #"{"modified":"2026-01-01T00:00:00Z","device":{"id":"","name":""},"locator":{"href":"","type":""}}"#
                )
            }
            return Reply(
                200,
                #"{"id":"b","media":{"pagesCount":12,"mediaProfile":"TXT"},"metadata":{"title":"样书"},"readProgress":{"page":12,"completed":true,"readDate":"2026-01-01T00:00:00Z"}}"#
            )
        }
        let position = try await sync.remote()
        XCTAssertEqual(position?.number, 2)
        XCTAssertEqual(position?.fraction, 1)
        XCTAssertNil(try sync.state().pending)
    }

    func testRestorationFailureStaleCallbacksAndCloudChoice() async throws {
        let session = try await login()
        let disk = try store()
        let sync = ProgressSync(book: book, store: disk, session: session)
        let first = book.point(1, 0.2, device: "local")
        let other = book.point(2, 0.6, device: "other")
        let data = try JSONEncoder().encode(other)
        try disk.put("progress/b", ReadingState(base: first))
        Mock.route = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            return Reply(200, String(decoding: data, as: UTF8.self))
        }
        let failed = try await sync.prepare()
        XCTAssertThrowsError(try sync.applied(failed, chapter: 1, fraction: 0.6))
        XCTAssertEqual(try sync.state().base, first)
        let foreground = try await sync.sync()
        XCTAssertTrue(foreground.conflict)
        let stale = try await sync.prepare(useRemote: true)
        let latest = try await sync.prepare(useRemote: true)
        XCTAssertThrowsError(try sync.applied(stale, chapter: 2, fraction: 0.6))
        XCTAssertTrue(try sync.state().conflict)
        XCTAssertEqual(try sync.state().base, first)
        try sync.applied(latest, chapter: 2, fraction: 0.6)
        XCTAssertFalse(try sync.state().conflict)
        XCTAssertEqual(try sync.state().base, other)
        XCTAssertThrowsError(try sync.applied(latest, chapter: 2, fraction: 0.6))
        for _ in 0..<2 {
            let unchanged = try await sync.sync()
            XCTAssertFalse(unchanged.conflict)
            XCTAssertNil(unchanged.pending)
        }
        let closing = try await sync.prepare()
        sync.invalidateRestoration()
        XCTAssertThrowsError(try sync.applied(closing, chapter: 2, fraction: 0.6))
    }

    func testExplicitJumpRequiresApplicationAndCurrentRemote() async throws {
        let session = try await login()
        let sync = ProgressSync(book: book, store: try store(), session: session)
        let old = book.point(1, 0.25, device: "other")
        var data = try JSONEncoder().encode(old)
        Mock.route = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            return Reply(200, String(decoding: data, as: UTF8.self))
        }
        let jump = try await sync.prepare()
        try sync.applied(jump, chapter: 2, fraction: 0, explicitJump: true)
        XCTAssertNil(try sync.state().base)
        XCTAssertTrue(try XCTUnwrap(sync.state().pending).modified.hasSuffix("Z"))
        data = try JSONEncoder().encode(book.point(1, 0.3, device: "other"))
        let conflict = try await sync.sync()
        XCTAssertTrue(conflict.conflict)
        XCTAssertEqual(conflict.pending?.number, 2)
    }

    func testUnknownTextLocationIsNotStart() async throws {
        let session = try await login()
        let sync = ProgressSync(book: book, store: try store(), session: session)
        for locator in [#"{"href":"absent","type":"text/plain"}"#, #"{"href":"","type":""}"#] {
            Mock.route = { request in
                XCTAssertEqual(request.httpMethod, "GET")
                if request.url!.lastPathComponent == "progression" {
                    return Reply(
                        200,
                        "{\"modified\":\"2026-01-02T00:00:00Z\",\"device\":{\"id\":\"\",\"name\":\"\"},\"locator\":\(locator)}"
                    )
                }
                return Reply(
                    200,
                    #"{"id":"b","media":{"pagesCount":12,"mediaProfile":"TXT"},"metadata":{"title":"样书"},"readProgress":{"page":15,"completed":false,"readDate":"2026-01-01T00:00:00Z"}}"#
                )
            }
            do {
                _ = try await sync.prepare()
                XCTFail()
            } catch { XCTAssertEqual(error as? Failure, .invalid) }
        }
        XCTAssertNil(try sync.state().current)
    }
}

extension ReaderTests {
    func testInvalidInlineNeverRegisters() async throws {
        let session = try await login()
        let disk = try store()
        Mock.route = { request in
            let n = Int(request.url!.lastPathComponent)!
            let bytes = try! JSONEncoder().encode(
                Chapter(chapter: n, html: "<img src='data:image/png;base64,AAAA'>", href: "ch\(n)"))
            return Reply(200, String(decoding: bytes, as: UTF8.self))
        }
        do {
            try await session.download(book, store: disk) { _ in }
            XCTFail("损坏资源不应完成下载")
        } catch { XCTAssertEqual(error as? Failure, .invalid) }
        XCTAssertTrue(try disk.books().isEmpty)
    }
}

extension ReaderTests {
    func testLegacyInvalidAssetsRepairAndKeepLastGoodCopy() async throws {
        let session = try await login()
        let disk = try store()
        var sample = book
        sample.version = "content"
        let valid = try JSONEncoder().encode(
            Chapter(chapter: 1, html: "<img src='data:image/png;base64,\(pixel)'>", href: "ch1"))
        let broken = try JSONEncoder().encode(
            Chapter(chapter: 2, html: "<img src='data:image/png;base64,AAAA'>", href: "ch2"))
        try disk.cache(valid, book: sample, n: 1)
        try disk.cache(broken, book: sample, n: 2)
        try disk.put("downloads", [sample])
        XCTAssertTrue(try disk.books().isEmpty)
        XCTAssertThrowsError(try disk.read(sample, 2))
        let repaired = try JSONEncoder().encode(Chapter(chapter: 2, html: "<p>已修复</p>", href: "ch2"))
        Mock.route = { request in
            XCTAssertEqual(request.url!.lastPathComponent, "2")
            return Reply(200, String(decoding: repaired, as: UTF8.self))
        }
        try await session.download(sample, store: disk) { _ in }
        XCTAssertEqual(try disk.books().count, 1)
        XCTAssertEqual(try disk.read(sample, 1), valid)
        XCTAssertEqual(try disk.read(sample, 2), repaired)
        let comic = Book(card: Card(id: "p", title: "页", profile: "DIVINA", page: 1), count: 1, entries: [])
        let png = try XCTUnwrap(Data(base64Encoded: pixel))
        var altered = png
        altered[42] ^= 1
        XCTAssertThrowsError(try CacheValidation.validate(altered, book: comic, page: 1))
        let missing = Chapter(images: [.init(bytes: png.count)], chapter: 1, html: "<p>缺失插图</p>", href: "ch1")
        XCTAssertThrowsError(
            try CacheValidation.validate(JSONEncoder().encode(missing), book: sample, page: 1))
        try disk.cache(png.dropLast(20), book: comic, n: 1)
        try disk.put("downloads", [sample, comic])
        XCTAssertEqual(try disk.books().map(\.id), ["b"])
        try disk.cache(png, book: comic, n: 1)
        XCTAssertEqual(try disk.books().count, 2)
    }

    func testUnversionedFailedRefreshKeepsBothOriginalChapters() async throws {
        let session = try await login()
        let disk = try store()
        var refresh = false
        Mock.route = { request in
            let n = Int(request.url!.lastPathComponent)!
            let html = refresh ? (n == 1 ? "新版" : "<img src='data:image/png;base64,AAAA'>") : "原文"
            let data = try! JSONEncoder().encode(Chapter(chapter: n, html: html, href: "ch\(n)"))
            return Reply(200, String(decoding: data, as: UTF8.self))
        }
        try await session.download(book, store: disk) { _ in }
        refresh = true
        do {
            try await session.download(book, store: disk) { _ in }
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .invalid) }
        let saved = try XCTUnwrap(disk.books().first)
        for n in 1...2 {
            let chapter = try JSONDecoder().decode(Chapter.self, from: disk.read(saved, n))
            XCTAssertEqual(chapter.html, "原文")
        }
    }
}

extension ReaderTests {
    func testSelectionStopsAndObsoleteSpeechCannotAdvance() {
        var run = PlaybackRun()
        for last in [false, true] {
            let selection = run.start(selection: true)
            XCTAssertEqual(run.complete(selection, atEnd: last), .stop)
            XCTAssertEqual(run.complete(selection, atEnd: last), .ignore)
        }
        let stopped = run.start(selection: false)
        run.cancel()
        XCTAssertEqual(run.complete(stopped, atEnd: true), .ignore)
        let old = run.start(selection: false)
        let active = run.start(selection: false)
        XCTAssertEqual(run.complete(old, atEnd: true), .ignore)
        XCTAssertEqual(run.complete(active, atEnd: false), .advance)
        let end = run.start(selection: false)
        XCTAssertEqual(run.complete(end, atEnd: true), .finishBook)
    }
}

extension ReaderTests {
    func testIdentityAndCapabilitiesRollbackBeforePersistence() async throws {
        for (identity, cookie) in [
            (#"{"id":"   ","roles":["PAGE_STREAMING"]}"#, "LANTAI-SESSION=test"),
            (accountJSON, "other=unrelated"), (accountJSON, "LANTAI-SESSION="),
        ] {
            let candidate = try client()
            Mock.route = { _ in Reply(200, identity, cookie) }
            do {
                try await candidate.authenticate(name: "a", password: "b", device: "test")
                XCTFail()
            } catch { XCTAssertEqual(error as? Failure, .expired) }
            XCTAssertNil(candidate.ticket)
        }
        var saves = 0
        for failure in [0, 401, 403, 500] {
            let session = try await login()
            Mock.route = { request in
                if request.url!.path.contains("/app/") {
                    return Reply(200, #"{"apiVersion":2,"heartbeat":true}"#, "LANTAI-SESSION=changed")
                }
                return Reply(failure)
            }
            do {
                _ = try await session.activate { _ in saves += 1 }
                XCTFail()
            } catch { XCTAssertNil(session.ticket) }
        }
        XCTAssertEqual(saves, 0)
        let active = try await login()
        Mock.route = { _ in Reply(200, #"{"apiVersion":1,"heartbeat":true}"#) }
        _ = try await active.activate { _ in saves += 1 }
        XCTAssertEqual(saves, 1)
        Mock.route = { _ in Reply(200, "{}", "LANTAI-SESSION=rotated") }
        _ = try await active.request("api/test")
        XCTAssertEqual(saves, 2)
        active.close()
        let rejected = try await login()
        Mock.route = { _ in Reply(200, #"{"apiVersion":1,"heartbeat":true}"#) }
        do {
            _ = try await rejected.activate { _ in throw Failure.storage }
            XCTFail()
        } catch { XCTAssertNil(rejected.ticket) }
    }

    func testExpiryAndDifferentIdentityDoNotReplayOldWrite() async throws {
        let old = try await login()
        let ticket = try XCTUnwrap(old.ticket)
        let sync = ProgressSync(book: book, store: try store(), session: old)
        try sync.record(1, 0.2)
        var writes = 0
        Mock.route = { req in
            if let page = Self.stream(req) { return page }
            if req.httpMethod == "PUT" {
                writes += 1
                return Reply(401)
            }
            return Reply(204)
        }
        do {
            _ = try await sync.sync()
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .expired) }
        XCTAssertNotNil(try sync.state().pending)
        let new = try client()
        Mock.route = { req in
            if let page = Self.stream(req) { return page }
            XCTAssertEqual(req.httpMethod, "GET")
            XCTAssertNil(req.value(forHTTPHeaderField: "Cookie"))
            return Reply(200, #"{"id":"B","roles":["PAGE_STREAMING"]}"#, "LANTAI-SESSION=second")
        }
        try await new.authenticate(name: "b", password: "fixture", device: "test")
        XCTAssertNotEqual(ticket.scope, new.ticket?.scope)
        do {
            _ = try await sync.sync()
            XCTFail()
        } catch { XCTAssertTrue(error is CancellationError) }
        XCTAssertEqual(writes, 1)
    }
}

extension ReaderTests {
    func testUnknownAnnotationAfterReopenReadOnlyRecovery() async throws {
        let session = try await login()
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var mark = try JSONDecoder().decode(Annotation.self, from: Data(markJSON.utf8))
        mark.id = nil
        for code in [0, 404, 409, 500, 200, 403] {
            let root = root.appendingPathComponent(String(code))
            let scope = try XCTUnwrap(session.ticket?.scope)
            var writes = 0
            var visible = false
            Mock.route = { request in
                if request.httpMethod == "POST" {
                    writes += 1
                    return Reply(code, "{}")
                }
                return Reply(200, visible ? "[\(markJSON)]" : "[]")
            }
            do {
                let disk = try Store(root: root, scope: scope)
                _ = try await session.create(mark, book: book, store: disk)
                XCTFail()
            } catch {}
            let reopened = try Store(root: root, scope: scope)
            if code == 403 {
                XCTAssertEqual(try reopened.drafts(book).count, 1)
                XCTAssertTrue(try reopened.uncertain(book).isEmpty)
            } else {
                XCTAssertTrue(try reopened.drafts(book).isEmpty)
                XCTAssertEqual(try reopened.uncertain(book).count, 1)
                do {
                    _ = try await session.create(mark, book: book, store: reopened)
                    XCTFail()
                } catch { XCTAssertEqual(error as? Failure, .uncertain) }
            }
            visible = true
            let saved = try await session.recheck(mark, book: book, store: reopened)
            XCTAssertEqual(saved.id, "m")
            XCTAssertEqual(writes, 1)
            XCTAssertTrue(try reopened.uncertain(book).isEmpty)
            XCTAssertTrue(try reopened.drafts(book).isEmpty)
        }
    }
}

extension ReaderTests {
    func testDeniedWritesPreserveDataAndStreamDenialInvalidatesInFlight() async throws {
        let session = try await login()
        let disk = try store()
        let sync = ProgressSync(book: book, store: disk, session: session)
        try sync.record(1, 0.3)
        var cleared = 0
        let observer = session.streams.observe(book.id) { cleared += 1 }
        let mark = Annotation(
            bookId: "b", href: "ch1", marker: "BOOKMARK", progression: 0.15, textHighlight: "", note: "试读")
        Mock.route = { request in
            if request.httpMethod != "GET" { return Reply(403) }
            switch request.url!.lastPathComponent {
            case "annotations": return Reply(200, "[]")
            case "progression": return Reply(204)
            default: return Reply(200, #"{"chapter":1,"href":"ch1","html":"<p>允许阅读</p>"}"#)
            }
        }
        do {
            _ = try await sync.sync()
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .denied) }
        do {
            _ = try await session.create(mark, book: book, store: disk)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .denied) }
        _ = try await session.page(book, 1, store: disk, offline: false)
        XCTAssertEqual(cleared, 0)
        let started = expectation(description: "late page")
        Mock.route = { _ in
            started.fulfill()
            Thread.sleep(forTimeInterval: 0.1)
            return Reply(200, #"{"chapter":1,"href":"ch1","html":"<p>旧回包</p>"}"#)
        }
        let stale = Task { try await session.page(book, 1, store: disk, offline: false) }
        await fulfillment(of: [started], timeout: 2)
        session.streams.revoke(book.id)
        do {
            _ = try await stale.value
            XCTFail()
        } catch { XCTAssertTrue(error is CancellationError) }
        Mock.route = { _ in Reply(403) }
        do {
            _ = try await session.page(book, 2, store: disk, offline: false)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .denied) }
        XCTAssertEqual(cleared, 2)
        XCTAssertEqual(try sync.state().pending?.number, 1)
        XCTAssertEqual(try disk.drafts(book).count, 1)
        session.streams.remove(observer)
        session.close()
        XCTAssertEqual(cleared, 2)
    }

    func testEPUBAndPDFLegacyResponses() async throws {
        let session = try await login()
        for profile in ["EPUB", "PDF"] {
            let sample = Book(
                card: Card(id: "b", title: "合成", profile: profile, page: nil),
                count: profile == "EPUB" ? 2 : 9, entries: profile == "EPUB" ? book.entries : [])
            let disk = try store()
            let sync = ProgressSync(book: sample, store: disk, session: session)
            let initial = sample.point(2, 0, device: "test")
            try disk.put("progress/b", ReadingState(base: initial))
            for code in [200, 404, 403] {
                Mock.route = { request in
                    XCTAssertEqual(request.httpMethod, "GET")
                    return Reply(code)
                }
                do {
                    _ = try await sync.sync()
                    XCTFail()
                } catch {
                    XCTAssertEqual(
                        error as? Failure, code == 200 ? .invalid : code == 404 ? .http(404) : .denied)
                }
                XCTAssertEqual(try sync.state().base, initial)
            }
            for page in [2, 9, 10] {
                Mock.route = { request in
                    XCTAssertEqual(request.httpMethod, "GET")
                    if request.url!.lastPathComponent == "progression" {
                        return Reply(
                            200,
                            #"{"modified":"2026-01-01T00:00:00Z","device":{"id":"","name":""},"locator":{"href":"","type":""}}"#
                        )
                    }
                    return Reply(
                        200,
                        #"{"id":"b","media":{"pagesCount":9,"mediaProfile":"\#(profile)"},"metadata":{"title":"样书"},"readProgress":{"page":\#(page),"completed":\#(page == 9),"readDate":"2026-01-01T00:00:00Z"}}"#
                    )
                }
                do {
                    let plan = try await sync.prepare()
                    XCTAssertLessThanOrEqual(page, 9)
                    if profile == "EPUB" {
                        XCTAssertEqual(page, 9)
                        XCTAssertEqual(plan.target?.number, 2)
                        XCTAssertEqual(plan.target?.fraction, 1)
                    } else {
                        XCTAssertEqual(plan.target?.number, page)
                    }
                } catch {
                    XCTAssertTrue(page == 10 || (profile == "EPUB" && page == 2))
                    XCTAssertEqual(error as? Failure, page == 10 ? .invalid : .unknownLocation)
                }
                XCTAssertEqual(try sync.state().base, initial)
                XCTAssertNil(try sync.state().pending)
            }
        }
    }
}

extension ReaderTests {
    func testRasterInSVGOnlineDownloadAndDamage() async throws {
        let session = try await login()
        let disk = try store()
        let epub = Book(card: Card(id: "b", title: "封面", profile: "EPUB", page: nil),
                        count: 1, entries: [Entry(n: 1, title: "", href: "cover.xhtml", chars: 1)])
        let src = "data:image/png;base64," + pixel
        let img = "<img src='\(src)'/>"
        let svg = "<svg><image href='\(src)'/><image xlink:href='\(src)'/></svg>"
        for html in [svg, img + svg, svg.replacingOccurrences(of: src, with: "data:image/png;base64,AAAA")] {
            let chapter = Chapter(chapter: 1, html: html, href: "cover.xhtml")
            let data = try JSONEncoder().encode(chapter)
            Mock.route = { _ in Reply(200, String(decoding: data, as: UTF8.self)) }
            do {
                _ = try await session.page(epub, 1, store: disk, offline: false)
                try await session.download(epub, store: disk) { _ in }
                XCTAssertFalse(html.contains("AAAA'"))
                XCTAssertTrue(try disk.books().contains { $0.id == "b" })
            } catch {
                XCTAssertTrue(html.contains("AAAA'"))
                do {
                    try await session.download(epub, store: disk) { _ in }
                    XCTFail()
                } catch { XCTAssertTrue(try disk.books().contains { $0.id == "b" }) }
            }
        }
    }

    func testYearStrictUTCDateBounds() throws {
        let body = try JSONSerialization.jsonObject(with: CatalogQuery(year: "2024").body()) as! [String: Any]
        let condition = body["condition"] as! [String: Any]
        let items = condition["allOf"] as! [[String: [String: String]]]
        let bounds = items.map { String($0["releaseDate"]!["dateTime"]!.prefix(10)) }
        let days = ["2023-12-31", "2024-01-01", "2024-02-29", "2024-12-31", "2025-01-01"]
        XCTAssertEqual(days.filter { $0 > bounds[0] && $0 < bounds[1] }, Array(days[1...3]))
    }

    func testRevokedPendingAndDelayedProgressGET() async throws {
        let session = try await login()
        let disk = try store()
        let sync = ProgressSync(book: book, store: disk, session: session)
        try sync.record(2, 0)
        let started = expectation(description: "before revocation")
        Mock.route = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            started.fulfill()
            Thread.sleep(forTimeInterval: 0.1)
            return Reply(204)
        }
        let task = Task { try await sync.sync() }
        await fulfillment(of: [started], timeout: 2)
        session.streams.revoke(book.id)
        try disk.put("blocked/b", true)
        do {
            _ = try await task.value
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .denied) }
        Mock.route = { request in
            XCTAssertEqual(request.url?.lastPathComponent, "2")
            return Reply(403)
        }
        do {
            _ = try await ProgressSync(book: book, store: disk, session: session).prepare()
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .denied) }
        XCTAssertEqual(try sync.state().pending?.number, 2)
        Mock.route = { _ in Reply(200, #"{"chapter":2,"href":"ch2","html":"<p>恢复</p>"}"#) }
        _ = try await session.page(book, 2, store: disk, offline: false)
        XCTAssertFalse(try disk.blocked(book))
    }

    func testTailTimeoutOrNewSessionNeverStops() async throws {
        for status in [0, 200] {
            let session = try await login()
            let clock = ReadingClock(sync: ProgressSync(book: book, store: try store(), session: session))
            var count = 0
            Mock.route = { request in
                XCTAssertEqual(request.url?.lastPathComponent, "heartbeat")
                count += 1
                let id = count == 1 ? "s" : "other"
                return Reply(count == 1 ? 200 : status, #"{"id":"\#(id)","bookId":"b","active":true}"#)
            }
            try await clock.beat(1)
            do {
                try await clock.finish(flush: false)
                XCTFail()
            } catch { XCTAssertEqual(count, 2) }
            try await clock.finish(flush: false)
            XCTAssertEqual(count, 2)
        }
    }
}

extension ReaderTests {
    private func fixtureRoot() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: root) }
        return root
    }

    func testProgressDoubleSuccessDelayedMismatchRestartAndChoice() async throws {
        let session = try await login()
        let root = try fixtureRoot()
        let scope = try XCTUnwrap(session.ticket?.scope)
        let disk = try Store(root: root, scope: scope)
        let sync = ProgressSync(book: book, store: disk, session: session)
        try sync.record(2, 0.4)
        let local = try XCTUnwrap(sync.state().pending)
        let other = Position(modified: local.modified, device: Device(id: "other", name: ""),
                             locator: book.point(1, 0, device: "other").locator)
        let values = try [local, other].map { String(decoding: try JSONEncoder().encode($0), as: UTF8.self) }
        var puts = 0
        var reads = 0
        Mock.route = { request in
            if let page = Self.stream(request) { return page }
            if request.httpMethod == "PUT" {
                puts += 1
                return Reply(204)
            }
            reads += 1
            return reads == 1 ? Reply(204) : Reply(200, values[min(1, reads - 2)])
        }
        let result = try await sync.sync()
        XCTAssertTrue(result.conflict)
        let reopened = try Store(root: root, scope: scope)
        let retry = ProgressSync(book: book, store: reopened, session: session)
        _ = try await retry.sync()
        XCTAssertEqual(try reopened.pendingIDs(), ["b"])
        XCTAssertEqual(try retry.state().pending, local)
        XCTAssertEqual(try retry.state().remote, other)
        XCTAssertEqual(puts, 1)
        XCTAssertTrue(try Store(root: root, scope: scope + "-switch").pendingIDs().isEmpty)
        let plan = try await retry.prepare(useRemote: true)
        try retry.applied(plan, chapter: 1, fraction: 0)
        XCTAssertTrue(try reopened.pendingIDs().isEmpty)
    }

    func testMidnightPartialReceiptRetryAfterRestartAndClockJump() async throws {
        let session = try await login()
        let scope = try XCTUnwrap(session.ticket?.scope)
        let root = try fixtureRoot()
        let disk = try Store(root: root, scope: scope)
        let start = Date(timeIntervalSince1970: 86398)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        try disk.appendTime(book: book, start: start, end: start.addingTimeInterval(5),
                            elapsed: 5, first: 1, last: 2, calendar: calendar)
        XCTAssertThrowsError(try disk.appendTime(book: book, start: start, end: start.addingTimeInterval(50),
                                                elapsed: 5, first: 1, last: 2))
        let slices = try disk.slices()
        XCTAssertEqual(slices.map(\.durationMs), [2000, 3000])
        let ids = slices.map(\.clientSessionId)
        var posts = 0
        Mock.route = { request in
            XCTAssertTrue(request.url!.path.hasSuffix("/reading/sync"))
            posts += 1
            if posts == 1 {
                return Reply(200, #"{"confirmed":["\#(ids[0])"],"rejected":[{"clientSessionId":"\#(ids[1])","bookId":"b","reason":"future"}]}"#)
            }
            return posts == 2 ? Reply(0) : Reply(200, #"{"confirmed":["\#(ids[1])"],"duplicateCount":1,"rejected":[]}"#)
        }
        for _ in 0..<2 {
            do {
                try await session.submitTime(disk)
                XCTFail()
            } catch { XCTAssertEqual(try disk.slices().map(\.clientSessionId), [ids[1]]) }
        }
        let other = try Store(root: root, scope: scope + "-other")
        do {
            try await session.submitTime(other)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .expired) }
        let restored = try Store(root: root, scope: scope)
        async let a: Void = session.submitTime(restored)
        async let b: Void = session.submitTime(restored)
        _ = try await (a, b)
        XCTAssertEqual(posts, 3)
        XCTAssertTrue(try disk.slices().isEmpty)
    }

    func testQueuePauseRestartAndScopedRemoval() async throws {
        let session = try await login()
        let scope = try XCTUnwrap(session.ticket?.scope)
        let root = try fixtureRoot()
        let disk = try Store(root: root, scope: scope)
        let queue = Transfers(store: disk, session: session)
        let data = Data(base64Encoded: pixel)!
        let sample = Book(card: Card(id: "b", title: "漫画", profile: "DIVINA", page: nil),
                          count: 2, entries: [], version: "v")
        let started = expectation(description: "second page")
        var pages: [String] = []
        Mock.route = { request in
            let part = request.url!.lastPathComponent
            if part == "b" {
                return Reply(200, #"{"id":"b","media":{"pagesCount":2,"mediaProfile":"DIVINA"},"metadata":{"title":"漫画"},"fileHash":"v"}"#)
            }
            pages.append(part)
            if pages.count == 2 {
                started.fulfill()
                Thread.sleep(forTimeInterval: 0.1)
            }
            var reply = Reply()
            reply.data = data
            return reply
        }
        try queue.enqueue(sample)
        try queue.enqueue(sample)
        await fulfillment(of: [started], timeout: 2)
        try queue.pause()
        try await Task.sleep(for: .milliseconds(180))
        let next = Transfers(store: try Store(root: root, scope: scope), session: session)
        XCTAssertEqual(next.jobs.map(\.phase), [.paused])
        try next.enqueue(sample)
        for _ in 0..<100 where next.jobs.first?.phase != .done {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(next.jobs.first?.phase, .done)
        XCTAssertEqual(pages, ["1", "2", "2"])
        try next.clearFinished()
        XCTAssertEqual(try disk.books().count, 1)
        try disk.setLimit(512)
        XCTAssertThrowsError(try disk.setLimit(0))
        XCTAssertEqual(try disk.get("limitMB") as Int?, 512)
        try ProgressSync(book: sample, store: disk, session: session).record(1, 0)
        let other = try Store(root: root, scope: scope + "-path")
        try other.cache(data, book: sample, n: 1)
        try next.remove("b")
        XCTAssertTrue(try disk.pageFiles().isEmpty)
        XCTAssertEqual(try disk.pendingIDs(), ["b"])
        XCTAssertEqual(try other.read(sample, 1), data)
        XCTAssertEqual(try other.partialIDs(), ["b"])
    }
}

extension ReaderTests {
    func testScopeReopenAfter403() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:root) }
        let original = try await login()
        let ticket = try XCTUnwrap(original.ticket)
        let disk = try Store(root:root,scope:ticket.scope)
        let one = Book(card:card,count:1,entries:[book.entries[0]])
        Mock.route = { _ in Reply(200,#"{"chapter":1,"href":"ch1","html":"<p>fixture</p>"}"#) }
        try await original.download(one,store:disk) { _ in }
        Mock.route = { _ in Reply(403) }
        do { _ = try await original.page(one,1,store:disk,offline:false); XCTFail() }
        catch { XCTAssertEqual(error as? Failure,.denied) }
        original.close()
        Mock.route = { _ in XCTFail(); return Reply(500) }
        let offline = try client()
        try await offline.restore(ticket,localOnly:true)
        let reopened = try Store(root:root,scope:ticket.scope)
        XCTAssertTrue(try reopened.books().isEmpty)
        XCTAssertEqual(try reopened.registered().count, 1)
        XCTAssertThrowsError(try reopened.read(one, 1))
        do {
            _ = try await offline.page(one, 1, store: reopened, offline: true)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .denied) }
        let permitted = try await login()
        Mock.route = { _ in Reply(200, #"{"chapter":1,"href":"ch1","html":"<p>恢复</p>"}"#) }
        _ = try await permitted.page(one, 1, store: reopened, offline: false)
        XCTAssertEqual(try reopened.books().count, 1)
        for changed in [
            Ticket(base:ticket.base,user:Identity(id:"B",roles:ticket.user.roles),cookies:ticket.cookies,device:ticket.device),
            Ticket(base:try Session.normalized("fixture.invalid/another"),user:ticket.user,cookies:ticket.cookies,device:ticket.device)
        ] {
            let other = try Store(root:root,scope:changed.scope)
            XCTAssertTrue(try other.books().isEmpty)
            XCTAssertThrowsError(try other.read(one,1))
        }
    }

    func testCloudThenMoveBeforeClockCatchesUp() async throws {
        let s = try await login()
        let sync = ProgressSync(book:book,store:try store(),session:s)
        let remote = book.point(2,0.6,device:"other",now:Date().addingTimeInterval(7200))
        let payload = String(decoding:try JSONEncoder().encode(remote),as:UTF8.self)
        var writes = 0
        Mock.route = { req in
            if let page = Self.stream(req) { return page }
            if req.httpMethod == "PUT" {
                writes += 1
                return Reply(409)
            }
            return Reply(200,payload)
        }
        try sync.record(1,0)
        _ = try await sync.sync()
        let cloud = try await sync.prepare(useRemote:true)
        try sync.applied(cloud,chapter:2,fraction:0.6)
        try sync.record(2,0.8)
        do {
            _ = try await sync.sync()
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .clockAhead) }
        let result = try sync.state()
        XCTAssertTrue(result.conflict)
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(result.pending?.fraction,0.8)
        XCTAssertEqual(result.remote,remote)
    }

    func testHomeOutlineCatalogStop() async throws {
        let s = try await login()
        let disk = try store()
        let entries = (1...501).map { Entry(n:$0,title:"章",href:"c\($0)",chars:1) }
        let first = String(decoding:try JSONEncoder().encode(Array(entries.prefix(500))),as:UTF8.self)
        let last = String(decoding:try JSONEncoder().encode(Array(entries.suffix(1))),as:UTF8.self)
        var calls:[String] = []
        Mock.route = { req in
            let url = req.url!
            calls.append(url.lastPathComponent)
            switch url.lastPathComponent {
            case "home": return Reply(200,#"{"continueReading":[],"recentRead":[{"id":"b","title":"例","profile":"EPUB","page":2}],"added":[]}"#)
            case "b": return Reply(200,detailJSON.replacingOccurrences(of:"DIVINA",with:"EPUB"))
            case "outline":
                XCTAssertTrue(url.query!.contains("window=500"))
                return Reply(200,"{\"entries\":" + (url.query!.contains("from=501") ? last : first) + ",\"total\":501}")
            case "501": return Reply(200,#"{"chapter":501,"href":"c501","html":"<p>末章</p>"}"#)
            case "heartbeat": return Reply(200,#"{"bookId":"b","id":"one","active":true}"#)
            case "stop": return Reply(200,#"{"bookId":"b","id":"other","active":false}"#)
            default: XCTFail(); return Reply(500)
            }
        }
        let home = try await s.home()
        let sample = try await s.open(XCTUnwrap(home.featured))
        let page = try await s.page(sample,501,store:disk,offline:false)
        XCTAssertEqual(try JSONDecoder().decode(Chapter.self,from:page).href,"c501")
        let clock = ReadingClock(sync:ProgressSync(book:sample,store:disk,session:s))
        try await clock.beat(501)
        do { try await clock.finish(flush:false); XCTFail() } catch { XCTAssertEqual(error as? Failure,.uncertain) }
        try await clock.finish(flush:false)
        XCTAssertEqual(calls,["home","b","outline","outline","501","heartbeat","heartbeat","stop"])
        let unresolved: [String: String] = try disk.get("unconfirmedStops") ?? [:]
        XCTAssertEqual(unresolved["one"], "b")
        let query = CatalogQuery(text:"末",profile:"EPUB",library:"L",read:"READ",serial:"ENDED",letter:"A",genre:"科幻",region:"华东",scrape:"done",year:"2025")
        let encoded = String(decoding:try query.body(),as:UTF8.self)
        for field in ["libraryId","readStatus","mediaProfile","seriesStatus","firstLetter","genre","region","scrapeState","releaseDate","fullTextSearch"] {
            XCTAssertTrue(encoded.contains(field))
        }
        do { _ = try await s.search(query,page:-1); XCTFail() } catch { XCTAssertEqual(error as? Failure,.invalid) }
    }
}

extension ReaderTests {
    func testSeriesAndGroupRightsReadback() async throws {
        let first = Card(id: "one", title: "一", profile: "TXT", page: nil, libraryId: "A", seriesId: "s")
        var second = first
        second.libraryId = "B"
        XCTAssertNotEqual(first.seriesKey, second.seriesKey)
        let visitor = try await login()
        let root = try fixtureRoot()
        let disk = try Store(root: root, scope: XCTUnwrap(visitor.ticket?.scope))
        do {
            _ = try await visitor.addMember("b", kind: .readlists, to: nil, name: "列表", store: disk)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .denied) }
        let admin = try client()
        Mock.route = { _ in
            Reply(200, #"{"id":"A","roles":["PAGE_STREAMING","ADMIN"]}"#, "LANTAI-SESSION=mock; Path=/; Secure")
        }
        try await admin.authenticate(name: "sample", password: "fixture", device: "test")
        for kind in GroupKind.allCases {
            var posts = 0
            var updates = 0
            Mock.route = { request in
                if request.httpMethod == "POST" {
                    posts += 1
                    return Reply(0)
                }
                if request.httpMethod == "PATCH" {
                    updates += 1
                    return Reply(204)
                }
                let ids = updates == 0 ? #"["b"]"# : #"["b","c"]"#
                let item = #"{"id":"g","name":"列表","filtered":false,"lastModifiedDate":"v\#(updates)","\#(kind.field)":\#(ids)}"#
                return Reply(200, #"{"content":[\#(posts == 0 ? "" : item)],"totalPages":1}"#)
            }
            let created = try await admin.addMember("b", kind: kind, to: nil, name: "列表", store: disk)
            let updated = try await admin.addMember("c", kind: kind, to: created, name: "", store: disk)
            XCTAssertEqual(try updated.members(kind), ["b", "c"])
            do {
                _ = try await admin.addMember("c", kind: kind, to: updated, name: "", store: disk)
                XCTFail()
            } catch { XCTAssertEqual(error as? Failure, .duplicate) }
            XCTAssertEqual(posts, 1)
            XCTAssertEqual(updates, 1)
        }
    }
}

extension ReaderTests {
    func testPDFNegotiationUnderProxyRetryAndDenial() async throws {
        let session = try await login()
        let disk = try store()
        let pdf = Book(card: Card(id: "pdf", title: "合成", profile: "PDF", page: nil), count: 3, entries: [])
        let comic = Book(card: Card(id: "comic", title: "漫画", profile: "DIVINA", page: nil), count: 1, entries: [])
        let source = try XCTUnwrap(CGImageSourceCreateWithData(Data(base64Encoded: pixel)! as CFData, nil))
        let jpeg = NSMutableData()
        let target = try XCTUnwrap(CGImageDestinationCreateWithData(jpeg, "public.jpeg" as CFString, 1, nil))
        CGImageDestinationAddImageFromSource(target, source, 0, nil)
        XCTAssertTrue(CGImageDestinationFinalize(target))
        var deny = false
        var count = 0
        Mock.route = { request in
            let url = request.url!
            XCTAssertTrue(url.path.hasPrefix("/reverse/api/v1/books/"))
            XCTAssertTrue(url.path.contains("/pages/"))
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!
            XCTAssertTrue(items.contains(URLQueryItem(name: "convert", value: "jpeg")))
            XCTAssertTrue(items.contains(URLQueryItem(name: "w", value: "2048")))
            count += 1
            if url.path.contains("/pdf/") {
                if deny { return Reply(403) }
                if !items.contains(URLQueryItem(name: "contentNegotiation", value: "false")) || count == 1 {
                    return Reply(200, "%PDF-1.7\n%%EOF")
                }
            } else {
                XCTAssertFalse(items.contains { $0.name == "contentNegotiation" })
            }
            var response = Reply()
            response.data = jpeg as Data
            return response
        }
        for page in [0, 4, 1] {
            do {
                _ = try await session.page(pdf, page, store: disk, offline: false)
                XCTFail()
            } catch { XCTAssertEqual(error as? Failure, .invalid) }
        }
        for page in [1, 3, 2] {
            let data = try await session.page(pdf, page, store: disk, offline: false)
            XCTAssertEqual(data, jpeg as Data)
        }
        deny = true
        do {
            _ = try await session.page(pdf, 1, store: disk, offline: false)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .denied) }
        XCTAssertTrue(try disk.blocked(pdf))
        _ = try await session.page(comic, 1, store: disk, offline: false)
        XCTAssertEqual(count, 6)
    }
}

extension ReaderTests {
    func testComicBookmarkMutationUnknownRestartAndDelete() async throws {
        let session = try await login()
        let root = try fixtureRoot()
        let scope = try XCTUnwrap(session.ticket?.scope)
        let disk = try Store(root: root, scope: scope)
        let comic = Book(card: Card(id: "b", title: "漫画", profile: "DIVINA", page: nil), count: 3, entries: [])
        let mark = Annotation(id: "m", bookId: "b", href: "#page=2", marker: "BOOKMARK",
                              progression: 1.0 / 3, textHighlight: "", note: "")
        XCTAssertEqual(mark.location(in: comic), 2)
        XCTAssertEqual(mark.category, "书签")
        var edited = mark
        edited.note = "第二页"
        let original = String(decoding: try JSONEncoder().encode([mark]), as: UTF8.self)
        let changed = String(decoding: try JSONEncoder().encode([edited]), as: UTF8.self)
        var patches = 0
        var deletes = 0
        var visible = original
        Mock.route = { request in
            switch request.httpMethod {
            case "PATCH":
                patches += 1
                return Reply(0)
            case "DELETE":
                deletes += 1
                visible = "[]"
                return Reply(0)
            default: return Reply(200, visible)
            }
        }
        let intent = NoteChange(original: mark, note: edited.note)
        for _ in 0..<2 {
            do {
                _ = try await session.changeNote(intent, book: comic, store: disk)
                XCTFail()
            } catch { XCTAssertEqual(error as? Failure, .uncertain) }
        }
        let reopened = try Store(root: root, scope: scope)
        visible = changed
        let pending = try XCTUnwrap(reopened.change(comic))
        let notes = try await session.changeNote(pending, book: comic, store: reopened)
        XCTAssertEqual(notes.first?.category, "笔记")
        XCTAssertEqual(patches, 1)
        let result = try await session.changeNote(NoteChange(original: edited, note: nil), book: comic, store: reopened)
        XCTAssertTrue(result.isEmpty)
        XCTAssertNil(try reopened.change(comic))
        XCTAssertEqual(deletes, 1)
    }

    func testDeniedEditRetainsTextAndDoesNotRevoke() async throws {
        let session = try await login()
        let disk = try Store(root: fixtureRoot(), scope: XCTUnwrap(session.ticket?.scope))
        let mark = try JSONDecoder().decode(Annotation.self, from: Data(markJSON.utf8))
        Mock.route = { $0.httpMethod == "GET" ? Reply(200, "[\(markJSON)]") : Reply(403) }
        do {
            _ = try await session.changeNote(NoteChange(original: mark, note: "保留"), book: book, store: disk)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .denied) }
        XCTAssertEqual(try disk.change(book)?.note, "保留")
        XCTAssertFalse(try disk.blocked(book))
    }

    func testRecentTwelveAndRepeatedQuoteWebKit() async throws {
        let ranks = (1...13).map {
            Stats.Rank(bookId: String($0), bookName: "书", lastReadAt: String(format: "2026-01-%02d", $0),
                       durationMs: 1000, pagesRead: 1)
        }
        let stats = Stats(totalDurationMs: 13000, totalPagesRead: 13, bookCount: 13, days: [], books: ranks)
        XCTAssertEqual(stats.recent.count, 12)
        XCTAssertEqual(stats.recent.last?.bookId, "2")
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        let chapter = Chapter(chapter: 1, html: "<p>甲同句乙</p><p>丙<b>同</b>句丁</p>", href: "ch1")
        let host = ReaderWeb(bookID: "b", chapter: chapter, fraction: 0, fontSize: 18)
        let loaded = expectation(description: "text")
        host.onText = { _ in loaded.fulfill() }
        let view = host.makeView()
        defer { host.close() }
        await fulfillment(of: [loaded], timeout: 5)
        var mark = Annotation(id: "a", bookId: "b", href: "ch1", marker: "UNDERLINE", progression: 0,
                              textHighlight: "同句", note: "")
        let ambiguous = try await host.paint([mark], focus: "a")
        XCTAssertFalse(ambiguous)
        mark.textBefore = "丙"
        mark.textAfter = "丁"
        let found = try await host.paint([mark], focus: "a")
        XCTAssertTrue(found)
        let selected = try await view.evaluateJavaScript(
            "Array.from(CSS.highlights.get('underlined'))[0].startContainer.parentElement.localName")
        XCTAssertEqual(selected as? String, "b")
    }
}

extension ReaderTests {
    func testOfflineEditConflictAndScopeMismatch() async throws {
        let session = try await login()
        let root = try fixtureRoot()
        let scope = try XCTUnwrap(session.ticket?.scope)
        let disk = try Store(root: root, scope: scope)
        let note = try JSONDecoder().decode(Annotation.self, from: Data(markJSON.utf8))
        let change = NoteChange(original: note, note: "本机")
        try disk.stage(change, for: book)
        Mock.route = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            return Reply(200, "[" + markJSON.replacingOccurrences(of: "试读", with: "云端") + "]")
        }
        let next = try Store(root: root, scope: scope)
        do {
            _ = try await session.changeNote(change, book: book, store: next)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .uncertain) }
        XCTAssertEqual(try next.change(book)?.note, "本机")
        let wrong = try Store(root: root, scope: scope + "-other")
        Mock.route = { _ in
            XCTFail()
            return Reply(500)
        }
        do {
            _ = try await session.page(book, 1, store: wrong, offline: false)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .expired) }
        XCTAssertThrowsError(try ProgressSync(book: book, store: wrong, session: session).record(1, 0))
    }

    func testReadListPageTwoAndMissingSubset() async throws {
        let session = try await login()
        let query = CatalogQuery(readListId: "group", size: 60)
        let body = String(decoding: try query.body(), as: UTF8.self)
        XCTAssertTrue(body.contains("readListId"))
        Mock.route = { request in
            if request.url!.lastPathComponent == "existence" {
                return Reply(200, #"{"missing":["gone"]}"#)
            }
            XCTAssertTrue(request.url!.query!.contains("page=1"))
            XCTAssertTrue(request.url!.query!.contains("size=60"))
            return Reply(200, #"{"content":[],"totalPages":2}"#)
        }
        _ = try await session.search(query, page: 1)
        let ids = try await session.missing(["b", "gone"])
        XCTAssertEqual(ids, ["gone"])
        do {
            _ = try await session.missing(["b"])
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .invalid) }
    }
}

extension ReaderTests {
    func testReviewWriteGate() async throws {
        for status in [0, 403, 200] {
            let session = try await login()
            let root = try fixtureRoot()
            let scope = try XCTUnwrap(session.ticket?.scope)
            let sync = ProgressSync(book: book, store: try Store(root: root, scope: scope), session: session)
            try sync.record(2, 0.4)
            let point = try XCTUnwrap(sync.state().pending)
            let response = String(decoding: try JSONEncoder().encode(point), as: UTF8.self)
            var puts = 0
            Mock.route = { request in
                if request.url!.path.contains("/chapter/") {
                    XCTAssertEqual(request.url!.lastPathComponent, "2")
                    return Reply(status, #"{"chapter":2,"href":"ch2","html":"<p>测试</p>"}"#)
                }
                if request.httpMethod == "PUT" {
                    puts += 1
                    return Reply(204)
                }
                return puts == 0 ? Reply(204) : Reply(200, response)
            }
            do {
                try await ReadingClock(sync: sync).finish(flush: true)
                XCTAssertEqual(status, 200)
            } catch { XCTAssertNotEqual(status, 200) }
            let restarted = ProgressSync(book: book, store: try Store(root: root, scope: scope), session: session)
            XCTAssertEqual(puts, status == 200 ? 1 : 0)
            XCTAssertEqual(try restarted.state().pending, status == 200 ? nil : point)
        }
    }

    func testReviewHeartbeatRecovery() async throws {
        let session = try await login()
        let sync = ProgressSync(book: book, store: try store(), session: session)
        let clock = ReadingClock(sync: sync)
        var beats = 0
        var stops = 0
        Mock.route = { request in
            switch request.url!.lastPathComponent {
            case "active": return Reply(200, #"[{"bookId":"b","id":"other","active":true}]"#)
            case "heartbeat":
                beats += 1
                return beats == 1 ? Reply(0) : Reply(200, #"{"bookId":"b","id":"ours","active":true}"#)
            default:
                stops += 1
                return Reply(200, #"{"bookId":"b","id":"ours","active":false}"#)
            }
        }
        do { try await clock.beat(1); XCTFail() } catch {}
        for _ in 0..<3 { try? await clock.beat(2) }
        XCTAssertEqual(beats, 4)
        try await clock.finish(flush: false)
        XCTAssertEqual(stops, 1)
    }

    func testReviewGroupConcurrentRemoval() async throws {
        for kind in GroupKind.allCases {
            for changed in [#"["b","c"]"#, #"["b","a","c"]"#] {
                let admin = try client()
                Mock.route = { _ in
                    Reply(200, #"{"id":"A","roles":["PAGE_STREAMING","ADMIN"]}"#, "LANTAI-SESSION=mock")
                }
                try await admin.authenticate(name:"fixture",password:"fixture",device:"test")
                let root = try fixtureRoot()
                var patches = 0
                Mock.route = { request in
                    if request.httpMethod == "PATCH" {
                        patches += 1
                        return Reply(204)
                    }
                    let list = patches == 0 ? #"["a","b"]"# : changed
                    let item = #"{"id":"g","name":"组","filtered":false,"lastModifiedDate":"v\#(patches)","\#(kind.field)":\#(list)}"#
                    return Reply(200, #"{"content":[\#(item)],"totalPages":1}"#)
                }
                let values = try await admin.groups(kind)
                for _ in 0..<2 {
                    let disk = try Store(root:root,scope:XCTUnwrap(admin.ticket?.scope))
                    do {
                        _ = try await admin.addMember("c",kind:kind,to:values.first,name:"",store:disk)
                        XCTFail("不应确认缺失或异序的整表")
                    } catch { XCTAssertEqual(error as? Failure,.uncertain) }
                }
                XCTAssertEqual(patches,1)
            }
        }
    }
}

extension ReaderTests {
    func testReviewOfflineOverlayAndUnsentCopy() async throws {
        let disk = try store()
        let session = try await login()
        defer { session.close() }
        var versioned = book
        versioned.version = "v1"
        let sync = ProgressSync(book: versioned, store: disk, session: session)
        try sync.record(2, 0.5)
        let shown = try disk.offlineCard(versioned)
        XCTAssertEqual(shown.page, 2)
        XCTAssertEqual(shown.unsynced, true)
        XCTAssertFalse(shown.completed == true)
        let original = try JSONDecoder().decode(Annotation.self, from: Data(markJSON.utf8))
        var edit = NoteChange(original: original, note: "仅本机")
        try disk.stage(edit, for: versioned)
        Mock.route = { _ in Reply(200, "[]") }
        do {
            _ = try await session.changeNote(edit, book: versioned, store: disk)
            XCTFail()
        } catch {
            XCTAssertEqual(error as? Failure, .uncertain)
        }
        try disk.resolveUnsent(edit, book: versioned, keep: true)
        XCTAssertNil(try disk.change(versioned))
        XCTAssertEqual(try disk.preservedChanges(versioned).first?.note, "仅本机")
        edit.attempted = true
        try disk.stage(edit, for: versioned)
        XCTAssertThrowsError(try disk.resolveUnsent(edit, book: versioned, keep: false))
    }

    func testReviewSeriesAcrossPages() async throws {
        let session = try await login()
        Mock.route = { request in
            let page = request.url!.query!.contains("page=1")
            let item = detailJSON.replacingOccurrences(of: #""id":"b""#, with:
                #""id":"\#(page ? "two":"one")","libraryId":"A","seriesId":"s""#)
            return Reply(200,#"{"content":[\#(item)],"totalPages":2}"#)
        }
        let results = try await session.seriesPage(CatalogQuery(library:"A",size:1),page:0)
        XCTAssertEqual(results.totalPages,1)
        XCTAssertEqual(results.content.map(\.id),["one","two"])
        XCTAssertNotNil(Card.resume(results.content.map(\.card)))
    }
}

extension ReaderTests {
    func testReviewStatsAndCacheReconnect() async throws {
        var book = self.book
        book.version = "v1"
        let session = try await login()
        for (value, text) in [("59000","59 秒"),("61000","1 分 1 秒"),("90061000","25 小时 1 分 1 秒"),("null","暂无时长")] {
            Mock.route = { _ in
                Reply(200,#"{"totalDurationMs":\#(value),"totalPagesRead":0,"bookCount":0,"days":[],"books":[]}"#)
            }
            let stats: Stats = try await session.json("api/lantai/v1/reading/stats")
            XCTAssertEqual(stats.durationText,text)
        }
        let disk = try store()
        for n in 1...2 {
            let chapter = Chapter(chapter:n,html:"<p>缓存</p>",href:"ch\(n)")
            try disk.cache(JSONEncoder().encode(chapter),book:book,n:n)
        }
        try disk.put("downloads",[book])
        Mock.route = { _ in Reply(0) }
        let offline = try await session.readerPage(book,2,store:disk,offline:false)
        XCTAssertTrue(offline.cached)
        Mock.route = { Self.stream($0) ?? Reply(500) }
        let online = try await session.readerPage(book,2,store:disk,offline:false)
        XCTAssertFalse(online.cached)
        for status in [403,0] {
            Mock.route = { _ in Reply(status) }
            do {
                _ = try await session.readerPage(book,2,store:disk,offline:false)
                XCTFail()
            } catch { XCTAssertTrue(try disk.blocked(book)) }
        }
    }
}

extension ReaderTests {
    func testReviewUnconfirmedBeatSurvivesOfflineRestart() async throws {
        let session = try await login()
        let root = try fixtureRoot()
        let scope = try XCTUnwrap(session.ticket?.scope)
        let disk = try Store(root: root, scope: scope)
        let first = ReadingClock(sync: ProgressSync(book: book, store: disk, session: session))
        var stops = 0
        Mock.route = { req in
            if req.url?.lastPathComponent == "stop" { stops += 1 }
            return Reply(0)
        }
        do {
            try await first.beat(2)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure, .offline) }
        try await first.finish(flush: false)
        let reopened = try Store(root: root, scope: scope)
        XCTAssertEqual(try reopened.pendingBeats()[book.id], ["test"])
        let second = ReadingClock(sync: ProgressSync(book: book, store: reopened, session: session))
        try await second.finish(flush: false)
        XCTAssertEqual(stops, 0)
        var calls = 0
        Mock.route = { request in
            calls += 1
            XCTAssertEqual(request.url?.lastPathComponent, "heartbeat")
            return Reply(200, #"{"bookId":"b","active":true,"id":"new"}"#)
        }
        try await second.beat(2)
        XCTAssertEqual(calls, 1)
        XCTAssertTrue(try reopened.pendingBeats().isEmpty)
    }

    func testReviewCloseBeforeApplyAndRestore() async throws {
        let session = try await login()
        let disk = try store()
        let sync = ProgressSync(book: book, store: disk, session: session)
        try sync.record(2, 0.6)
        let point = try XCTUnwrap(sync.state().pending)
        let response = String(decoding: try JSONEncoder().encode(point), as: UTF8.self)
        var puts = 0
        var permitted = false
        Mock.route = { req in
            if req.httpMethod == "PUT" {
                puts += 1
                return Reply(204)
            }
            if let page = Self.stream(req) { return permitted ? page : Reply(0) }
            return puts == 0 ? Reply(204) : Reply(200,response)
        }
        sync.canSubmit = false
        let plan = try await sync.prepare()
        XCTAssertEqual(plan.target, point)
        do {
            _ = try await session.page(book,2,store:disk,offline:false)
            XCTFail()
        } catch { XCTAssertEqual(error as? Failure,.offline) }
        try await ReadingClock(sync:sync).finish(flush:false)
        XCTAssertEqual(puts,0)
        XCTAssertEqual(try sync.state().pending,point)
        permitted = true
        let restored = try await sync.prepare()
        try sync.applied(restored,chapter:2,fraction:0.6)
        XCTAssertEqual(try sync.state().pending,point)
        XCTAssertEqual(puts,0)
        sync.canSubmit = true
        let saved = try await sync.sync()
        XCTAssertEqual(puts,1)
        XCTAssertNil(saved.pending)
    }
}
extension ReaderTests {
    func testAuditRotate() async throws {
        let root = try fixtureRoot()
        var owners = Set<String>()
        var unresolved = Set<String>()
        for round in 0...2 {
            let session = try client()
            var auth = 0
            Mock.route = { _ in
                auth += 1
                return Reply(200, accountJSON, "LANTAI-SESSION=mock; Path=/; Secure")
            }
            try await session.authenticate(name: "sample", password: "fixture", device: UUID().uuidString)
            XCTAssertEqual(auth, 1)
            let ticket = try XCTUnwrap(session.ticket)
            XCTAssertTrue(owners.insert(ticket.device).inserted)
            if round == 0 { unresolved.insert(ticket.device) }
            let disk = try Store(root: root, scope: ticket.scope)
            let clock = ReadingClock(sync: ProgressSync(book: book, store: disk, session: session))
            var operations = [String]()
            var correctOwner = true
            Mock.route = { request in
                var body = request.httpBody ?? Data()
                if let input = request.httpBodyStream {
                    input.open()
                    defer { input.close() }
                    var bytes = [UInt8](repeating: 0, count: 4096)
                    let size = input.read(&bytes, maxLength: bytes.count)
                    if size > 0 { body = Data(bytes.prefix(size)) }
                }
                let payload = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
                correctOwner = correctOwner && payload?["deviceId"] as? String == ticket.device
                let operation = request.url?.lastPathComponent ?? ""
                operations.append(operation)
                if round == 0 { return Reply(0) }
                let active = operation != "stop"
                return Reply(200, #"{"id":"own\#(round)","bookId":"b","active":\#(active)}"#)
            }
            for _ in 0..<(round == 0 ? 1 : 3) {
                do {
                    try await clock.beat(1)
                    XCTAssertNotEqual(round, 0)
                } catch {
                    XCTAssertEqual(round, 0)
                    XCTAssertEqual(error as? Failure, .offline)
                }
            }
            try await clock.finish(flush: false)
            XCTAssertTrue(correctOwner)
            XCTAssertTrue(try disk.pendingBeats()[book.id] == unresolved)
            Mock.route = { request in
                XCTAssertEqual(request.httpMethod, "GET")
                XCTAssertEqual(request.url?.lastPathComponent, "active")
                return Reply(200, #"[{"id":"other","bookId":"b","active":true}]"#)
            }
            let candidates = try await session.checkBeats(disk)
            XCTAssertEqual(candidates, 1)
            XCTAssertTrue(try disk.pendingBeats()[book.id] == unresolved)
            XCTAssertEqual(operations, round == 0 ? ["heartbeat"] : Array(repeating: "heartbeat", count: 4) + ["stop"])
            session.close()
        }
    }

    func testAuditNoVersion() async throws {
        let session = try await login()
        let disk = try store()
        for version in [nil, "", "  ", "v1"] as [String?] {
            var older = book
            older.version = version
            for n in 1...2 {
                let item = Chapter(chapter: n, html: "<p>旧版\(n)</p>", href: "ch\(n)")
                try disk.cache(JSONEncoder().encode(item), book: older, n: n)
            }
            try disk.put("downloads", [older])
            Mock.route = { request in
                request.url?.lastPathComponent == "1" ? Self.stream(request) ?? Reply(500) : Reply(0)
            }
            for next in [version, "v2"] {
                let revised = Book(card: older.card, count: 2, entries: [
                    older.entries[0], Entry(n: 2, title: "修订篇", href: "ch2", chars: 900)
                ], version: next)
                let first = try await session.readerPage(revised, 1, store: disk, offline: false)
                XCTAssertFalse(first.cached)
                do {
                    let page = try await session.readerPage(revised, 2, store: disk, offline: false)
                    XCTAssertTrue(page.cached && version == "v1" && next == version)
                } catch {
                    XCTAssertEqual(error as? Failure, .offline)
                    XCTAssertFalse(version == "v1" && next == version)
                }
            }
        }
    }
}

extension ReaderTests {
    func testAuditWiFiGateAndCorruptSnapshot() async throws {
        let disk = try store()
        let session = try await login()
        let queue = Transfers(store: disk, session: session)
        Mock.route = { _ in
            XCTFail("A blocked transfer must not start")
            return Reply(500)
        }
        queue.network(wifiOnly: true, available: false)
        try queue.enqueue(book)
        await Task.yield()
        XCTAssertEqual(queue.jobs.first?.phase, .paused)
        for n in 1...2 {
            let chapter = Chapter(chapter: n, html: "<p>fixture</p>", href: "ch\(n)")
            try disk.cache(JSONEncoder().encode(chapter), book: book, n: n)
        }
        let valid = await disk.verified(book)
        XCTAssertTrue(valid)
        let file = try XCTUnwrap(disk.pageFiles(book.id).first)
        try Data([0]).write(to: file)
        let corrupted = await disk.verified(book)
        XCTAssertFalse(corrupted)
    }
}

extension ReaderTests {
    func testAuditLegacyReceiptAndScope() async throws {
        let session = try await login()
        let root = try fixtureRoot()
        let disk = try Store(root: root, scope: try XCTUnwrap(session.ticket?.scope))
        try disk.put("unconfirmedBeat/" + book.id, "legacy")
        let clock = ReadingClock(sync: ProgressSync(book: book, store: disk, session: session))
        Mock.route = { request in
            XCTAssertEqual(request.url?.lastPathComponent, "heartbeat")
            return Reply(200, #"{"id":"mine","bookId":"b","active":true}"#)
        }
        try await clock.beat(1)
        XCTAssertTrue(try disk.pendingBeats()[book.id] == ["legacy"])
        let other = try Store(root: root, scope: "another")
        XCTAssertTrue(try other.pendingBeats().isEmpty)
        do {
            _ = try await session.readerPage(book, 1, store: other, offline: false)
            XCTFail("scope mismatch")
        } catch {
            XCTAssertEqual(error as? Failure, .expired)
        }
    }

    func testAuditConflictOverlay() async throws {
        let session = try await login()
        defer { session.close() }
        let disk = try store()
        var versioned = book
        versioned.version = "v1"
        let local = versioned.point(2, 0.5, device: "local")
        let remote = versioned.point(1, 0.25, device: "remote")
        try disk.put("progress/" + versioned.id, ReadingState(pending: local, remote: remote, conflict: true))
        XCTAssertNil(try disk.offlineCard(versioned).page)

        try disk.removeValue("progress/" + versioned.id)
        let sync = ProgressSync(book: versioned, store: disk, session: session)
        try sync.record(2, 0.5)
        let encodedRemote = try JSONEncoder().encode(remote)
        var putCount = 0
        Mock.route = { request in
            if let reply = Self.stream(request) { return reply }
            if request.url?.lastPathComponent == "progression" {
                if request.httpMethod == "PUT" {
                    putCount += 1
                    return Reply(409)
                }
                if putCount == 0 {
                    return Reply(204)
                }
                var reply = Reply(200)
                reply.data = encodedRemote
                return reply
            }
            return Reply(
                200,
                #"{"id":"b","media":{"pagesCount":2,"mediaProfile":"TXT"},"metadata":{"title":"样书"},"fileHash":"v1"}"#
            )
        }
        let synced = try await sync.sync()
        XCTAssertEqual(putCount, 1)
        XCTAssertTrue(synced.conflict)
        XCTAssertEqual(synced.remote, remote)

        let shown = try disk.offlineCard(versioned)
        XCTAssertEqual(shown.page, 2)
        XCTAssertEqual(shown.unsynced, true)
        XCTAssertEqual(shown.positionConflict, true)
        XCTAssertNil(versioned.card.page)
    }
}

extension ReaderTests {
    func testLateExpiryAfterRotation() async throws {
        for status in [401, 302] {
            let session = try await login()
            var expired = 0
            session.onExpire = { expired += 1 }
            let (held, sender) = AsyncStream<@Sendable () -> Void>.makeStream()
            Mock.route = { request in
                if request.url?.lastPathComponent == "slow" {
                    var reply = Reply(status)
                    reply.hold = { finish in
                        sender.yield { finish() }
                        sender.finish()
                    }
                    return reply
                }
                return Reply(200, "{}", "LANTAI-SESSION=next")
            }
            let slow = Task { try await session.request("api/slow") }
            for await finish in held {
                defer { finish() }
                _ = try await session.request("api/rotate")
            }
            do {
                _ = try await slow.value
                XCTFail("Rejected request must fail")
            } catch {
                XCTAssertEqual(error as? Failure, .expired)
            }
            XCTAssertEqual(expired, 0)
            XCTAssertNotNil(session.ticket)
            session.close()
        }
    }
}

extension ReaderTests {
    func testLongSelectionAcrossEmojiBoundary() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        let text = String(repeating: "字", count: 4095) + "😀" + String(repeating: "尾", count: 905)
        let chapter = Chapter(chapter: 1, html: "<p>" + text + "</p>", href: "ch1")
        let host = ReaderWeb(bookID: "local", chapter: chapter, fraction: 0, fontSize: 18)
        let loaded = expectation(description: "text")
        let selected = expectation(description: "selection")
        host.onText = { _ in loaded.fulfill() }
        host.onSelection = { value in
            guard !value.isEmpty else { return }
            XCTAssertEqual(value, text)
            let range = NSRange(location: 0, length: value.utf16.count)
            let narration = Narration(text, selection: range)
            XCTAssertEqual(narration?.ranges.last.map(NSMaxRange), text.utf16.count)
            selected.fulfill()
        }
        let view = host.makeView()
        defer { host.close() }
        await fulfillment(of: [loaded], timeout: 8)
        _ = try await view.evaluateJavaScript("getSelection().addRange(textRange(0,5002))")
        await fulfillment(of: [selected], timeout: 8)
    }
}

extension ReaderTests {
    func testDisableSyncDuringPageValidation() async throws {
        let suite = "M6." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = try await login()
        let sync = ProgressSync(book: book, store: try store(), session: session, preferences: preferences)
        try sync.record(2, 0.75)
        let pending = try XCTUnwrap(sync.state().pending)
        var puts = 0
        Mock.route = { request in
            if let page = Self.stream(request) {
                preferences.set(false, forKey: "syncProgress")
                return page
            }
            if request.httpMethod == "PUT" {
                puts += 1
            }
            return Reply(204)
        }
        do {
            _ = try await sync.sync()
            XCTFail("Expected the in-flight write to be cancelled")
        } catch is CancellationError {}
        XCTAssertFalse(sync.syncEnabled)
        XCTAssertEqual(puts, 0)
        XCTAssertEqual(try sync.state().pending, pending)
    }

    func testReleasePortsAndUnicode() throws {
        for port in [0, 65536, 99999] {
            XCTAssertThrowsError(try ReleaseInfo.source("https://books.invalid:\(port)/app"))
        }
        for port in [1, 65535] {
            let url = try ReleaseInfo.source("https://books.invalid:\(port)/新 版")
            XCTAssertEqual(url.port, port)
            XCTAssertEqual(try ReleaseInfo.source(url.absoluteString), url)
        }
    }
}

extension ReaderTests {
    func testRapidSyncToggleNeedsFreshAttempt() async throws {
        let suite = "M6." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = try await login()
        let sync = ProgressSync(book: book, store: try store(), session: session, preferences: preferences)
        try sync.record(2, 0.75)
        let pending = try XCTUnwrap(sync.state().pending)
        let response = String(decoding: try JSONEncoder().encode(pending), as: UTF8.self)
        var puts = 0
        let (held, sender) = AsyncStream<@Sendable () -> Void>.makeStream()
        Mock.route = { request in
            if var page = Self.stream(request) {
                page.hold = { finish in
                    sender.yield { finish() }
                    sender.finish()
                }
                return page
            }
            if request.httpMethod == "PUT" {
                puts += 1
            }
            return Reply(204)
        }
        let attempt = Task { try await sync.sync() }
        for await finish in held {
            ProgressPermission.set(false, in: preferences)
            ProgressPermission.set(true, in: preferences)
            finish()
        }
        do {
            _ = try await attempt.value
            XCTFail("Old attempt must remain cancelled")
        } catch is CancellationError {}
        XCTAssertEqual(puts, 0)
        XCTAssertEqual(try sync.state().pending, pending)
        Mock.route = { request in
            if let page = Self.stream(request) { return page }
            if request.httpMethod == "PUT" {
                puts += 1
                return Reply(204)
            }
            return puts == 0 ? Reply(204) : Reply(200, response)
        }
        let result = try await sync.sync()
        XCTAssertNil(result.pending)
        XCTAssertEqual(puts, 1)
    }
}

extension ReaderTests {
    func testDisableSyncBeforeCompletionWrite() async throws {
        let suite = "M6." + UUID().uuidString
        let preferences = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = try await login()
        let detail = try JSONDecoder().decode(Detail.self, from: Data(detailJSON.utf8))
        let comic = Book(card: detail.card, count: 12, entries: [])
        let sync = ProgressSync(book: comic, store: try store(), session: session, preferences: preferences)
        var mutations = 0
        Mock.route = { request in
            if request.httpMethod != "GET" {
                mutations += 1
            }
            preferences.set(false, forKey: "syncProgress")
            return Reply(200, detailJSON)
        }
        for completed in [true, false] {
            ProgressPermission.set(true, in: preferences)
            do {
                _ = try await sync.setCompleted(completed)
                XCTFail("Completion write must be cancelled")
            } catch is CancellationError {}
        }
        XCTAssertEqual(mutations, 0)
    }
}

extension ReaderTests {
    func testCacheUsageSeparatesOldAndUnregisteredVersions() throws {
        let disk = try store()
        XCTAssertEqual(try disk.cacheUsage([]), CacheUsage())
        var older = book
        older.version = "previous"
        let comic = Book(card: Card(id: "book-with-dashes", title: "Comic", profile: "DIVINA", page: nil),
                         count: 1, entries: [])
        try disk.cache(Data([1, 2]), book: book, n: 1)
        try disk.cache(Data([1, 2, 3]), book: older, n: 1)
        try disk.cache(Data([1]), book: comic, n: 1)
        XCTAssertEqual(try disk.cacheUsage([book, comic]), CacheUsage(text: 2, pages: 1, other: 3))
        XCTAssertEqual(try disk.cacheUsage([book]), CacheUsage(text: 2, pages: 0, other: 4))
        XCTAssertThrowsError(try disk.cacheUsage([book, older]))
    }

    func testChapterHitLiteralAndUnicode() {
        let hit = ChapterHit(chapter: 9, text: "前😀[.*]后", query: "[.*]")
        XCTAssertEqual(hit?.id, 9)
        XCTAssertEqual(hit?.excerpt, "前😀[.*]后")
        XCTAssertNil(ChapterHit(chapter: 2, text: "abc", query: ".*"))
        XCTAssertNil(ChapterHit(chapter: 2, text: "abc", query: ""))
    }
}

extension ReaderTests {
    func testRoundTwoLateProgressDoesNotFreezeLocalPosition() async throws {
        for restoring in [false, true] {
            for reopenSwitch in [false, true] {
                let suite = "M6." + UUID().uuidString
                let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
                defer { prefs.removePersistentDomain(forName: suite) }
                let session = try await login()
                let root = try fixtureRoot()
                let scope = try XCTUnwrap(session.ticket?.scope)
                let disk = try Store(root: root, scope: scope)
                let sync = ProgressSync(book: book, store: disk, session: session, preferences: prefs)
                try sync.record(2, 0.75)
                let before = try sync.state()
                let remote = try JSONEncoder().encode(book.point(1, 0.5, device: "other"))
                let (held, sender) = AsyncStream<@Sendable () -> Void>.makeStream()
                var requests: [String] = []
                Mock.route = { request in
                    requests.append(request.httpMethod ?? "")
                    var reply = Reply()
                    reply.data = remote
                    reply.hold = { finish in
                        sender.yield { finish() }
                        sender.finish()
                    }
                    return reply
                }
                let pending = Task {
                    if restoring {
                        _ = try await sync.prepare()
                    } else {
                        _ = try await sync.sync()
                    }
                }
                for await finish in held {
                    ProgressPermission.set(false, in: prefs)
                    if reopenSwitch { ProgressPermission.set(true, in: prefs) }
                    finish()
                }
                do {
                    try await pending.value
                } catch is CancellationError {}
                XCTAssertEqual(requests, ["GET"])
                XCTAssertEqual(try sync.state(), before)
                do {
                    try sync.record(2, 0.88)
                } catch {
                    XCTFail("Local recording was frozen")
                }
                let second = try Store(root: root, scope: scope)
                let reopened = ProgressSync(book: book, store: second, session: session, preferences: prefs)
                XCTAssertEqual(try reopened.state().pending?.fraction, 0.88)
                XCTAssertFalse(try reopened.state().conflict)
                session.close()
            }
        }
    }

    func testRoundTwoInterruptedStagingRecovery() throws {
        let root = try fixtureRoot()
        let disk = try Store(root: root, scope: "one")
        let stable = try JSONEncoder().encode(Chapter(chapter: 1, html: "<p>safe</p>", href: "ch1"))
        try disk.cache(stable, book: book, n: 1)
        try disk.put("progress/b", "keep")
        let folder = try XCTUnwrap(disk.pageFiles().first?.deletingLastPathComponent())
        let stale = folder.appendingPathComponent(UUID().uuidString + ".partial")
        let unrelated = folder.appendingPathComponent("book.partial")
        let live = folder.appendingPathComponent(UUID().uuidString + ".partial")
        let fs = FileManager.default
        try Data(count: 1 << 20).write(to: stale)
        try Data([1]).write(to: unrelated)
        try Data([2]).write(to: live)
        let old = Date(timeIntervalSinceNow: -172800)
        try fs.setAttributes([.modificationDate: old], ofItemAtPath: stale.path)
        try fs.setAttributes([.modificationDate: old], ofItemAtPath: unrelated.path)
        _ = try Store(root: root, scope: "two")
        XCTAssertTrue(fs.fileExists(atPath: stale.path))
        let reopened = try Store(root: root, scope: "one")
        XCTAssertFalse(fs.fileExists(atPath: stale.path))
        XCTAssertTrue(fs.fileExists(atPath: live.path))
        XCTAssertTrue(fs.fileExists(atPath: unrelated.path))
        XCTAssertEqual(try reopened.read(book, 1), stable)
        XCTAssertEqual(try reopened.get("progress/b"), "keep")
    }
}

extension ReaderTests {
    func testRecoveryRespectsWriterAndSymlink() throws {
        let root = try fixtureRoot()
        let disk = try Store(root: root, scope: "one")
        try disk.cache(Data([1]), book: book, n: 1)
        let folder = try XCTUnwrap(disk.pageFiles().first?.deletingLastPathComponent())
        let old = folder.appendingPathComponent(UUID().uuidString + ".partial")
        let link = folder.appendingPathComponent(UUID().uuidString + ".partial")
        let fs = FileManager.default
        let target = root.appendingPathComponent("source.txt")
        try Data([7]).write(to: target)
        try fs.createSymbolicLink(at: link, withDestinationURL: target)
        try Data([1, 2, 3]).write(to: old)
        try fs.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -172800)], ofItemAtPath: old.path)
        try disk.transaction {
            _ = try Store(root: root, scope: "one")
            XCTAssertTrue(fs.fileExists(atPath: old.path))
            XCTAssertEqual(try disk.cacheUsage([]).other, 4)
        }
        _ = try Store(root: root, scope: "one")
        XCTAssertFalse(fs.fileExists(atPath: old.path))
        XCTAssertEqual(try Data(contentsOf: link), Data([7]))
        XCTAssertEqual(try Data(contentsOf: target), Data([7]))
    }
}

extension ReaderTests {
    func testLargeSeriesInventoryAndSortBoundary() async throws {
        let session = try await login()
        var requests = 0
        Mock.route = { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let page = components?.queryItems?.first { $0.name == "page" }?.value ?? ""
            requests += 1
            let key = page == "40" ? "late" : "many"
            let item = detailJSON.replacingOccurrences(of: #""id":"b""#, with:
                #""id":"id\#(page)","libraryId":"A","seriesId":"\#(key)""#)
            return Reply(200, #"{"content":[\#(item)],"totalPages":41}"#)
        }
        let last = try await session.seriesPage(CatalogQuery(size: 1), page: 1)
        XCTAssertEqual(requests, 41)
        XCTAssertEqual(last.totalPages, 2)
        XCTAssertEqual(last.content.map(\.id), ["id40"])
        let countSort = CatalogQuery(sort: "booksCount,desc", size: 1)
        let most = try await session.seriesPage(countSort, page: 0)
        XCTAssertEqual(most.content.count, 40)
        XCTAssertEqual(requests, 123)
        do {
            _ = try await session.search(countSort, page: 0)
            XCTFail("Non-series queries must not silently change sort order")
        } catch Failure.invalid {}
        XCTAssertEqual(requests, 123)
    }
}

extension ReaderTests {
    func testManualAndDefaultReadListsAcrossSixty() async throws {
        let session = try await login()
        let ascending = (1...61).map { String(format: "vol%02d", $0) }
        let descending = Array(ascending.reversed())
        let group = LibraryGroup(id: "r", name: "List", filtered: false, ordered: true,
                                 seriesIds: nil, bookIds: descending, lastModifiedDate: "2026")
        Mock.route = { request in
            let components = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)
            let items = components?.queryItems ?? []
            let second = items.contains(URLQueryItem(name: "page", value: "1"))
            let manual = request.url!.path.hasSuffix("/readlists/r/books")
            XCTAssertTrue(items.contains(URLQueryItem(name: "size", value: "60")))
            if !manual {
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertTrue(items.contains(URLQueryItem(name: "sort", value: "metadata.title,asc")))
            }
            let ids = (manual ? descending : ascending).dropFirst(second ? 60 : 0).prefix(60)
            let rows = ids.map { detailJSON.replacingOccurrences(of: #""id":"b""#, with: #""id":"\#($0)""#) }
            return Reply(200, #"{"totalPages":2,"content":[\#(rows.joined(separator: ","))]}"#)
        }
        for manual in [true, false] {
            var list = group
            list.ordered = manual
            var ids: [String] = []
            for page in 0...1 {
                let result = try await session.readListPage(list, page: page)
                XCTAssertEqual(result.content.count, page == 0 ? 60 : 1)
                ids += result.content.map(\.id)
            }
            XCTAssertEqual(ids, manual ? descending : ascending)
        }
        Mock.route = { _ in Reply(200, #"{"totalPages":2,"content":[]}"#) }
        do {
            _ = try await session.readListPage(group, page: 1)
            XCTFail("Missing item 61 was silently accepted")
        } catch Failure.uncertain {}
    }

    func testMissingTimeOnlyAndScopeIsolation() async throws {
        let session = try await login()
        let disk = try store()
        let now = Date()
        try disk.appendTime(book: book, start: now.addingTimeInterval(-5), end: now,
                            elapsed: 5, first: 1, last: 1)
        let count = try disk.slices().count
        XCTAssertTrue(try disk.registered().isEmpty)
        XCTAssertTrue(try disk.pendingIDs().isEmpty)
        Mock.route = { request in
            XCTAssertEqual(request.url?.lastPathComponent, "existence")
            return Reply(200, #"{"missing":["b"]}"#)
        }
        let missing = try await session.missingReadings(disk)
        XCTAssertEqual(missing, [MissingReading(id: "b", title: "b", sessions: count,
                                                position: false, downloaded: false)])
        XCTAssertEqual(try disk.slices().count, count)
        let other = try Store(root: fixtureRoot(), scope: "other")
        do {
            _ = try await session.missingReadings(other)
            XCTFail()
        } catch Failure.expired {}
    }

    func testNetworkPauseVersusManualPauseAndOfflineReopen() async throws {
        let session = try await login()
        let root = try fixtureRoot()
        let scope = try XCTUnwrap(session.ticket?.scope)
        let disk = try Store(root: root, scope: scope)
        let queue = Transfers(store: disk, session: session)
        let data = try XCTUnwrap(Data(base64Encoded: pixel))
        let comic = Book(card: Card(id: "b", title: "Comic", profile: "DIVINA", page: nil),
                         count: 2, entries: [], version: "one")
        queue.network(wifiOnly: true, available: false)
        try queue.enqueue(comic)
        XCTAssertEqual(queue.jobs.first?.waitingForWiFi, true)
        try queue.pause("b")
        queue.network(wifiOnly: true, available: true)
        XCTAssertNil(queue.jobs.first?.waitingForWiFi)
        XCTAssertEqual(queue.jobs.first?.phase, .paused)
        queue.network(wifiOnly: true, available: false)
        try queue.enqueue(comic)
        Mock.route = { request in
            if request.url?.lastPathComponent == "b" {
                return Reply(200, #"{"id":"b","media":{"pagesCount":2,"mediaProfile":"DIVINA"},"metadata":{"title":"Comic"},"fileHash":"one"}"#)
            }
            var result = Reply()
            result.data = data
            return result
        }
        queue.network(wifiOnly: true, available: true)
        for _ in 0..<150 where queue.jobs.first?.phase != .done {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(queue.jobs.first?.phase, .done)
        XCTAssertEqual(queue.jobs.first?.bytes, data.count * 2)
        let ticket = try XCTUnwrap(session.ticket)
        session.close()
        Mock.route = { _ in
            XCTFail("Offline opening must not send any request")
            return Reply(0)
        }
        let reopened = try Store(root: root, scope: scope)
        let local = try client()
        try await local.restore(ticket, localOnly: true)
        let copy = try XCTUnwrap(reopened.registered().first)
        let verified = await reopened.verified(copy)
        XCTAssertTrue(verified)
        for n in 1...2 {
            let page = try await local.page(copy, n, store: reopened, offline: true)
            XCTAssertEqual(page, data)
        }
    }
}

extension ReaderTests {
    func testThirteenBookSummaryAndAnchorOwnership() async throws {
        let session = try await login()
        let disk = try store()
        let stats = (1...13).map {
            #"{"bookId":"b\#($0)","bookName":"Fixture","lastReadAt":"2026-01-\#(String(format:"%02d",$0))","durationMs":1,"pagesRead":1}"#
        }.joined(separator: ",")
        var books = [String]()
        Mock.route = { request in
            let url = request.url!
            switch url.lastPathComponent {
            case "stats":
                return Reply(200, #"{"totalPagesRead":13,"bookCount":13,"days":[],"books":[\#(stats)]}"#)
            case "outline":
                return Reply(200, #"{"entries":[{"n":1,"title":"A","href":"a","chars":10},{"n":2,"title":"B","href":"b","chars":120}],"total":2}"#)
            case "annotations":
                let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value ?? ""
                let marks = ["BOOKMARK", "HIGHLIGHT", "COMMENT"].map { marker in
                    Annotation(id: marker, bookId: id, href: "b#anchor", marker: marker, progression: 0.5,
                               textHighlight: marker == "BOOKMARK" ? "" : "Target",
                               note: marker == "COMMENT" ? "Note" : "")
                }
                var reply = Reply()
                reply.data = try! JSONEncoder().encode(marks)
                return reply
            default:
                let id = url.lastPathComponent
                books.append(id)
                return Reply(200, #"{"id":"\#(id)","media":{"pagesCount":2,"mediaProfile":"TXT"},"metadata":{"title":"Test"}}"#)
            }
        }
        let rows = try await session.recentAnnotations(disk)
        XCTAssertEqual(rows.failures, 0)
        XCTAssertEqual(books, (2...13).reversed().map { "b" + String($0) })
        XCTAssertEqual(rows.items.count, 36)
        XCTAssertEqual(Set(rows.items.map(\.id)).count, 36)
        XCTAssertEqual(Dictionary(grouping: rows.items, by: { $0.note.category }).values.map(\.count).sorted(),
                       [12, 12, 12])
        let chosen = try XCTUnwrap(rows.items.first { $0.note.marker == "HIGHLIGHT" })
        XCTAssertEqual(chosen.chapter, 2)
        XCTAssertEqual(chosen.book.id, "b13")
        XCTAssertNil(chosen.note.location(in: book))
        let invalid = Annotation(bookId: chosen.book.id, href: "missing", marker: "BOOKMARK",
                                 progression: 0, textHighlight: "", note: "")
        XCTAssertNil(RecentAnnotation(book: chosen.book, note: invalid).chapter)
    }

    func testComicPageFourCreateThenReadWithFreshClient() async throws {
        let session = try await login()
        let disk = try store()
        let comic = Book(card: Card(id: "b", title: "Comic", profile: "DIVINA", page: 3),
                         count: 4, entries: [])
        let draft = Annotation(bookId: "b", href: "#page=4", marker: "BOOKMARK",
                               progression: 0.75, textHighlight: "", note: "", color: "#C9A24B")
        var saved = draft
        saved.id = "created"
        let row = String(decoding: try JSONEncoder().encode(saved), as: UTF8.self)
        var calls = [String]()
        Mock.route = { request in
            calls.append(request.httpMethod ?? "")
            if request.httpMethod == "POST" { return Reply(200, row) }
            return Reply(200, calls.count == 1 ? "[]" : "[" + row + "]")
        }
        let created = try await session.create(draft, book: comic, store: disk)
        XCTAssertEqual(created.location(in: comic), 4)
        XCTAssertEqual(calls, ["GET", "POST", "GET"])
        session.close()
        let second = try await login()
        Mock.route = { _ in Reply(200, "[" + row + "]") }
        let values = try await second.notes(comic)
        XCTAssertEqual(values.first?.id, created.id)
        XCTAssertEqual(values.first?.location(in: comic), 4)
        XCTAssertNotEqual(values.first?.location(in: comic), comic.card.page)
    }
}

extension ReaderTests {
    func testThirdDisabledConflictChoiceAndReopen() async throws {
        let session = try await login()
        let scope = try XCTUnwrap(session.ticket?.scope)
        let root = try fixtureRoot()
        let disk = try Store(root: root, scope: scope)
        let suite = UUID().uuidString
        let prefs = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let sync = ProgressSync(book: book, store: disk, session: session, preferences: prefs)
        try sync.record(2, 0.75)
        var original = try sync.state()
        original.conflict = true
        original.remote = book.point(1, 0.5, device: "peer")
        try disk.put("progress/b", original)
        ProgressPermission.set(false, in: prefs)
        Mock.route = { _ in
            XCTFail("A local choice must not submit a request")
            return Reply(500)
        }
        let choice = try await sync.prepare(useRemote: true)
        XCTAssertEqual(choice.target, original.remote)
        XCTAssertNil(choice.conflict)
        XCTAssertEqual(try sync.state(), original)
        XCTAssertThrowsError(try sync.applied(choice, chapter: 2, fraction: 0.75))
        XCTAssertEqual(try sync.state(), original)
        let confirmed = try await sync.prepare(useRemote: true)
        try sync.applied(confirmed, chapter: 1, fraction: 0.5)
        let reopened = try Store(root: root, scope: scope)
        let state: ReadingState = try XCTUnwrap(reopened.get("progress/b"))
        XCTAssertEqual(state.base, original.remote)
        XCTAssertNil(state.pending)
        XCTAssertFalse(state.conflict)
        try disk.put("progress/b", original)
        try await applyTextChoice(sync)
        try sync.record(2, 0.88)
        let kept = try await sync.prepare()
        XCTAssertEqual(kept.target?.fraction, 0.88)
        XCTAssertNil(kept.conflict)
        ProgressPermission.set(true, in: prefs)
        XCTAssertThrowsError(try sync.applied(kept, chapter: 2, fraction: 0.88))
        XCTAssertEqual(try sync.state().pending?.fraction, 0.88)
    }

    func testThirdManualListRejectsContradictoryTotal() async throws {
        let session = try await login()
        let ids = (1...61).map { "id" + String($0) }
        let list = LibraryGroup(id: "g", name: "Test", filtered: false, ordered: true,
                                seriesIds: nil, bookIds: ids, lastModifiedDate: "2026")
        let items = ids.prefix(60).map {
            detailJSON.replacingOccurrences(of: #""id":"b""#, with: #""id":"\#($0)""#)
        }.joined(separator: ",")
        for total in [1, 3] {
            Mock.route = { _ in Reply(200, #"{"totalPages":\#(total),"content":[\#(items)]}"#) }
            do {
                _ = try await session.readListPage(list, page: 0)
                XCTFail("Contradictory total page count was accepted")
            } catch Failure.uncertain {}
        }
    }
}

extension ReaderTests {
    func testPrivateBoundaryDoesNotPostATailBeat() async throws {
        let session = try await login()
        let disk = try store()
        let sync = ProgressSync(book: book, store: disk, session: session)
        let clock = ReadingClock(sync: sync)
        var calls = 0
        Mock.route = { _ in
            calls += 1
            return Reply(200, #"{"id":"sample","bookId":"b","active":true}"#)
        }
        try await clock.beat(1)
        sync.suspendWrites()
        clock.disableReporting()
        try await clock.finish(flush: false)
        XCTAssertEqual(calls, 1)
        let unresolved: [String: String]? = try disk.get("unconfirmedStops")
        XCTAssertEqual(unresolved?["sample"], "b")
        XCTAssertThrowsError(try sync.record(2, 0.4))
    }

    func testPendingHomeDoesNotInventOrRevealBooks() throws {
        let disk = try store()
        let row = Home(libraries: [], continueReading: [], added: [card], recentRead: [])
        let state = ReadingState(pending: book.point(2, 0.5, device: "fixture"), conflict: true)
        try disk.put("progress/b", state)
        let result = try disk.displayingPending(row)
        XCTAssertNil(result.featured)
        XCTAssertEqual(result.added.first?.unsynced, true)
        XCTAssertEqual(result.added.first?.positionConflict, true)
        XCTAssertNil(result.added.first?.page)
        var server = card
        server.page = 1
        server.pages = 4
        server.completed = false
        server.readDate = "server"
        try disk.put("progress/b", ReadingState(pending: book.point(2, 1, device: "old")))
        let home = Home(libraries: [], continueReading: [server], added: [], recentRead: [])
        let visible = try XCTUnwrap(disk.displayingPending(home).featured)
        XCTAssertEqual(visible.page, 1)
        XCTAssertEqual(visible.percent, 25)
        XCTAssertEqual(visible.completed, false)
        XCTAssertEqual(visible.readDate, "server")
        let empty = Home(libraries: [], continueReading: [], added: [], recentRead: [])
        XCTAssertNil(try disk.displayingPending(empty).featured)
        try disk.put("blocked/b", true)
        XCTAssertNil(try disk.displayingPending(row).featured)
    }
}

extension ReaderTests {
    func testPagePatchOnlyWithAdvertisedMethodAndStableBaseline() async throws {
        for mode in ["ok", "drift", "noAllow", "denied", "missing", "conflict", "timeout", "pageDenied"] {
            let session = try await login()
            let disk = try store()
            let comic = Book(card: Card(id: "b", title: "Comic", profile: "DIVINA", page: 7),
                             count: 12, entries: [], version: "v1")
            let sync = ProgressSync(book: comic, store: disk, session: session)
            var changes = 0
            var probes = 0
            var page = 7
            Mock.route = { request in
                if request.httpMethod == "OPTIONS" {
                    var reply = Reply(204)
                    reply.allow = mode == "noAllow" ? "GET" : "GET, PATCH"
                    return reply
                }
                if request.httpMethod == "PATCH" {
                    changes += 1
                    if mode == "timeout" { return Reply(0) }
                    page = 8
                    return Reply(204)
                }
                XCTAssertEqual(request.httpMethod, "GET")
                switch request.url!.lastPathComponent {
                case "progression":
                    if mode == "denied" { return Reply(403) }
                    if mode == "conflict" { return Reply(409) }
                    if mode == "missing" { return Reply(404) }
                    return Reply(405)
                case "b":
                    probes += 1
                    if mode == "drift", probes == 3 { page = 9 }
                    return Reply(200, detailJSON.replacingOccurrences(of: #""id":"b""#, with: #""id":"b","fileHash":"v1""#).replacingOccurrences(of: "page\":7", with: "page\":\(page)"))
                default:
                    if mode == "pageDenied" { return Reply(403) }
                    var reply = Reply()
                    reply.data = Data(base64Encoded: pixel)!
                    return reply
                }
            }
            do {
                let plan = try await sync.prepare()
                try sync.applied(plan, chapter: 7, fraction: 0)
                try sync.record(8, 0)
                let state = try await sync.sync()
                if mode == "ok" {
                    XCTAssertEqual(state.base?.number, 8)
                    XCTAssertNil(state.pending)
                } else {
                    XCTAssertEqual(mode, "drift")
                    XCTAssertTrue(state.conflict)
                    XCTAssertEqual(state.remote?.number, 9)
                    XCTAssertEqual(state.pending?.number, 8)
                }
            } catch {
                XCTAssertTrue(["noAllow", "denied", "missing", "conflict", "timeout", "pageDenied"].contains(mode), mode)
                if mode == "timeout" {
                    do {
                        _ = try await sync.sync()
                        XCTFail()
                    } catch Failure.uncertain {}
                    XCTAssertEqual(try sync.state().pending?.number, 8)
                }
            }
            XCTAssertEqual(changes, ["ok", "timeout"].contains(mode) ? 1 : 0, mode)
            session.close()
        }
    }
}

extension ReaderTests {
    func testBackgroundResumeDoesNotOverrideManualPauseOrRestart() async throws {
        let session = try await login()
        let disk = try store()
        let queue = Transfers(store: disk, session: session)
        let data = try XCTUnwrap(Data(base64Encoded: pixel))
        let sample = Book(card: Card(id: "b", title: "Comic", profile: "DIVINA", page: nil),
                          count: 2, entries: [], version: "v")
        Mock.route = { request in
            if request.url?.lastPathComponent == "b" {
                return Reply(200, #"{"id":"b","media":{"pagesCount":2,"mediaProfile":"DIVINA"},"metadata":{"title":"Comic"},"fileHash":"v"}"#)
            }
            var reply = Reply()
            reply.data = data
            return reply
        }
        try queue.enqueue(sample)
        queue.setForeground(false)
        XCTAssertEqual(queue.jobs.first?.phase, .paused)
        let restarted = Transfers(store: disk, session: session)
        restarted.setForeground(true)
        XCTAssertEqual(restarted.jobs.first?.phase, .paused)
        try queue.pause("b")
        queue.setForeground(true)
        XCTAssertEqual(queue.jobs.first?.phase, .paused)
        try queue.enqueue(sample)
        queue.setForeground(false)
        queue.setForeground(true)
        for _ in 0..<100 where queue.jobs.first?.phase != .done {
            try await Task.sleep(for: .milliseconds(30))
        }
        XCTAssertEqual(queue.jobs.first?.phase, .done)
        XCTAssertEqual(try disk.registered().map(\.id), ["b"])
        let complete = await disk.verified(sample)
        XCTAssertTrue(complete)
        try disk.put("progress/b", "keep")
        Mock.route = { _ in Reply(200, #"{"missing":[]}"#) }
        do {
            try await queue.removeMissing(sample, detected: ["b"])
            XCTFail("A recovered book must be kept")
        } catch Failure.uncertain {}
        XCTAssertEqual(try disk.registered().count, 1)
        Mock.route = { _ in Reply(200, #"{"missing":["b"]}"#) }
        try await queue.removeMissing(sample, detected: ["b"])
        XCTAssertTrue(try disk.registered().isEmpty)
        XCTAssertEqual(try disk.get("progress/b"), "keep")
    }
}

extension ReaderTests {
    func testReleaseCheckAgainstSyntheticManifest() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Mock.self]
        let source = "https://fixture.invalid/releases/ios.json"
        var replies = [
            Reply(500),
            Reply(200, #"{"version":"2.0.0","url":"https://other.invalid/latest"}"#),
            Reply(200, String(repeating: "a", count: 16385)),
            Reply(200, #"{"version":"1.0.0","url":"https://fixture.invalid/current"}"#),
            Reply(200, #"{"version":"2.0.0","url":"https://fixture.invalid/latest"}"#),
        ]
        Mock.route = { request in
            XCTAssertEqual(request.url?.absoluteString, source)
            XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
            guard !replies.isEmpty else { return Reply(500) }
            return replies.removeFirst()
        }
        for _ in 0..<3 {
            do {
                _ = try await ReleaseInfo.check(source, installed: "1.0.0", configuration: config)
                XCTFail("Bad update was accepted")
            } catch Failure.invalid {}
        }
        let current = try await ReleaseInfo.check(source, installed: "1.0.0", configuration: config)
        XCTAssertNil(current)
        let update = try await ReleaseInfo.check(source, installed: "1.0.0", configuration: config)
        XCTAssertEqual(update?.version, "2.0.0")
        XCTAssertTrue(replies.isEmpty)
    }
}

extension ReaderTests {
    func testPatchRejectionAndTimeoutPermitExplicitRecovery() async throws {
        for status in [0, 403] {
            let session = try await login()
            let root = try fixtureRoot()
            let scope = try XCTUnwrap(session.ticket?.scope)
            let disk = try Store(root: root, scope: scope)
            let comic = Book(card: Card(id: "b", title: "Fixture", profile: "DIVINA", page: 7),
                             count: 12, entries: [], version: "v1")
            let first = ProgressSync(book: comic, store: disk, session: session)
            var writes = 0
            var page = 7
            let detail = detailJSON.replacingOccurrences(of: #""id":"b""#, with: #""id":"b","fileHash":"v1""#)
            Mock.route = { request in
                switch request.httpMethod {
                case "OPTIONS":
                    var result = Reply(204)
                    result.allow = "PATCH"
                    return result
                case "PATCH":
                    writes += 1
                    if writes == 1 { return Reply(status) }
                    page = 9
                    return Reply(204)
                default:
                    if request.url?.lastPathComponent == "progression" { return Reply(405) }
                    if request.url?.lastPathComponent == "b" {
                        return Reply(200, detail.replacingOccurrences(of: "page\":7", with: "page\":\(page)"))
                    }
                    var result = Reply()
                    result.data = Data(base64Encoded: pixel)!
                    return result
                }
            }
            let plan = try await first.prepare()
            try first.applied(plan, chapter: 7, fraction: 0)
            try first.record(8, 0)
            do {
                _ = try await first.sync()
                XCTFail()
            } catch {
                XCTAssertEqual(error as? Failure, status == 403 ? .denied : .offline)
            }
            XCTAssertEqual(try first.state().pending?.number, 8)
            try first.record(9, 0)
            let reopened = try Store(root: root, scope: scope)
            let next = ProgressSync(book: comic, store: reopened, session: session)
            if status == 0 {
                do {
                    _ = try await next.sync()
                } catch Failure.uncertain {}
                XCTAssertTrue(try next.state().conflict)
                XCTAssertEqual(try next.state().remote?.number, 7)
                XCTAssertEqual(writes, 1)
                guard try next.state().conflict else { continue }
                try next.chooseLocal()
            } else {
                XCTAssertNil(try reopened.get("pageWrite/b") as Position?)
            }
            let result = try await next.sync()
            XCTAssertEqual(writes, 2)
            XCTAssertEqual(result.base?.number, 9)
            XCTAssertNil(result.pending)
        }
    }
}

extension ReaderTests {
    func testPatchReceiptVersionScopeCommittedAndSuperseded() async throws {
        for scenario in ["committed", "newer", "changed", "refused", "unversioned"] {
            let session = try await login()
            let root = try fixtureRoot()
            let scope = try XCTUnwrap(session.ticket?.scope)
            let disk = try Store(root: root, scope: scope)
            var book = Book(card: Card(id: "b", title: "Synthetic", profile: "DIVINA", page: 7),
                            count: 12, entries: [], version: "v1")
            var page = 7
            var writes = 0
            var version = "v1"
            var denied = false
            Mock.route = { request in
                switch request.httpMethod {
                case "OPTIONS":
                    var response = Reply(204)
                    response.allow = "PATCH"
                    return response
                case "PATCH":
                    writes += 1
                    page = 8
                    return Reply(0)
                default:
                    if denied { return Reply(403) }
                    if request.url?.lastPathComponent == "progression" { return Reply(501) }
                    if request.url?.lastPathComponent == "b" {
                        let detail = detailJSON.replacingOccurrences(of: #""id":"b""#,
                            with: #""id":"b","fileHash":"\#(version)""#)
                        return Reply(200, detail.replacingOccurrences(of: "page\":7", with: "page\":\(page)"))
                    }
                    var response = Reply()
                    response.data = Data(base64Encoded: pixel)!
                    return response
                }
            }
            let sync = ProgressSync(book: book, store: disk, session: session)
            let baseline = try await sync.prepare()
            try sync.applied(baseline, chapter: 7, fraction: 0)
            try sync.record(8, 0)
            do {
                _ = try await sync.sync()
                XCTFail()
            } catch Failure.offline {}
            let other = try Store(root: root, scope: "other")
            XCTAssertNil(try other.get("pageWrite/b") as Position?)
            let wrong = ProgressSync(book: book, store: other, session: session)
            do {
                _ = try await wrong.reviewPageWrite()
                XCTFail()
            } catch Failure.expired {}
            if scenario == "newer" { try sync.record(9, 0) }
            if scenario == "changed" {
                version = "v2"
                book.version = version
            }
            if scenario == "unversioned" { try disk.removeValue("pageEdition/b") }
            let reopened = try Store(root: root, scope: scope)
            let next = ProgressSync(book: book, store: reopened, session: session)
            if scenario == "refused" {
                denied = true
                do {
                    _ = try await next.reviewPageWrite()
                    XCTFail()
                } catch Failure.denied {}
                XCTAssertEqual(try next.state().pending?.number, 8)
                denied = false
            }
            let checked = try await next.reviewPageWrite()
            if scenario == "changed" || scenario == "unversioned" {
                XCTAssertEqual(checked.pageReview, .differentEdition)
                XCTAssertThrowsError(try next.chooseLocal())
                let plan = try await next.prepare(useRemote: true)
                XCTAssertNotNil(try next.state().pending)
                try next.applied(plan, chapter: 8, fraction: 0)
                XCTAssertTrue(try next.preservedPages().contains(8))
                try next.record(9, 0)
                XCTAssertEqual(try next.state().pending?.number, 9)
            } else {
                XCTAssertEqual(checked.base?.number, 8)
                XCTAssertFalse(checked.conflict)
                XCTAssertEqual(checked.pending?.number, scenario == "newer" ? 9 : nil)
            }
            XCTAssertEqual(writes, 1)
            session.close()
        }
    }
}

extension ReaderTests {
    func testColdRestartNeverResumesOldWiFiWait() async throws {
        let session = try await login()
        let scope = try XCTUnwrap(session.ticket?.scope)
        let root = try fixtureRoot()
        let disk = try Store(root: root, scope: scope)
        let sample = Book(card: Card(id: "b", title: "Test", profile: "DIVINA", page: nil),
                          count: 1, entries: [], version: "one")
        let old = Transfers(store: disk, session: session)
        old.network(wifiOnly: true, available: false)
        try old.enqueue(sample)
        XCTAssertEqual(old.jobs.first?.waitingForWiFi, true)
        let cold = Transfers(store: try Store(root: root, scope: scope), session: session)
        XCTAssertNil(cold.jobs.first?.waitingForWiFi)
        var requests = 0
        Mock.route = { request in
            requests += 1
            if request.url?.lastPathComponent == "b" {
                return Reply(200, #"{"id":"b","media":{"pagesCount":1,"mediaProfile":"DIVINA"},"metadata":{"title":"Test"},"fileHash":"one"}"#)
            }
            var result = Reply()
            result.data = Data(base64Encoded: pixel)!
            return result
        }
        cold.network(wifiOnly: true, available: true)
        XCTAssertEqual(cold.jobs.first?.phase, .paused)
        await Task.yield()
        XCTAssertEqual(requests, 0)
        try cold.enqueue(sample)
        for _ in 0..<100 where cold.jobs.first?.phase != .done {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(cold.jobs.first?.phase, .done)
        XCTAssertEqual(requests, 2)
        XCTAssertEqual(try disk.registered().map(\.id), ["b"])
    }

    func testFilteredManualPagesRejectRepeatedAndReversedIDs() async throws {
        for (first, second, total) in [("a", "a", 2), ("b", "a", 2), ("a", "b", 0), ("a", "b", 2)] {
            let session = try await login()
            let group = LibraryGroup(id: "list", name: "Filtered", filtered: true, ordered: true,
                                     seriesIds: nil, bookIds: ["a", "b"], lastModifiedDate: "v1")
            Mock.route = { request in
                let id = request.url!.query!.contains("page=1") ? second : first
                let item = detailJSON.replacingOccurrences(of: #""id":"b""#, with: #""id":"\#(id)""#)
                return Reply(200, #"{"totalPages":\#(total),"content":[\#(item)]}"#)
            }
            do {
                _ = try await session.readListPage(group, page: 0)
                let result = try await session.readListPage(group, page: 1)
                XCTAssertEqual(result.content.first?.id, "b")
                XCTAssertTrue(first == "a" && second == "b" && total == 2)
            } catch Failure.uncertain {
                XCTAssertFalse(first == "a" && second == "b" && total == 2)
            }
            session.close()
        }
    }

}

extension ReaderTests {
    func testFilteredPageWindowDetectsRefreshAndHoles() throws {
        var window = ReadListWindow(revision: "old", members: ["a", "b", "c", "d", "e"])
        try window.verify(page: 1, ids: ["c", "e"], totalPages: 2)
        try window.verify(page: 0, ids: ["a"], totalPages: 2)
        try window.verify(page: 0, ids: ["a"], totalPages: 2)
        XCTAssertThrowsError(try window.verify(page: 0, ids: ["b"], totalPages: 2))
        XCTAssertThrowsError(try window.verify(page: 1, ids: ["e", "c"], totalPages: 2))
        XCTAssertThrowsError(try window.verify(page: 1, ids: ["c", "e"], totalPages: 3))
        XCTAssertThrowsError(try window.verify(page: 1, ids: ["missing"], totalPages: 2))
        var revised = ReadListWindow(revision: "new", members: ["b", "c", "e"])
        XCTAssertNotEqual(revised.token, window.token)
        try revised.verify(page: 0, ids: ["b", "e"], totalPages: 1)
    }
}

extension ReaderTests {
    func testUntrustedPageEditionNeverWritesOrRetiresPending() async throws {
        for version in [nil, "", "   ", "v1", "replaced", "removed"] as [String?] {
            let session = try await login()
            let disk = try store()
            var comic = Book(card: Card(id: "b", title: "Comic", profile: "DIVINA", page: 7),
                             count: 12, entries: [], version: version)
            let sync = ProgressSync(book: comic, store: disk, session: session)
            var writes = 0
            var server = version
            Mock.route = { request in
                if request.httpMethod == "OPTIONS" {
                    var reply = Reply(204)
                    reply.allow = "PATCH"
                    return reply
                }
                if request.httpMethod == "PATCH" { writes += 1; return Reply(204) }
                if request.url?.lastPathComponent == "progression" { return Reply(405) }
                if request.url?.lastPathComponent == "b" {
                    let field = server.map { #""fileHash":"\#($0)","# } ?? ""
                    let removed = server == "removed" ? #""deleted":true,"# : ""
                    return Reply(200, "{" + field + removed + detailJSON.dropFirst())
                }
                var reply = Reply()
                reply.data = Data(base64Encoded: pixel)!
                return reply
            }
            try sync.record(8, 0)
            var local = try sync.state()
            local.base = try comic.legacyPoint(JSONDecoder().decode(Detail.self, from: Data(detailJSON.utf8)).readProgress!,
                                               pages: 12, device: Device(id: "", name: ""))
            try disk.put("progress/b", local)
            if version == "replaced" { comic.version = "v2"; server = "v2" }
            if version == "v1" { server = "v2" }
            let reopened = ProgressSync(book: comic, store: disk, session: session)
            do { _ = try await reopened.sync(); XCTFail("unverified edition") } catch Failure.edition {}
            XCTAssertEqual(writes, 0)
            XCTAssertEqual(try reopened.state().pending?.number, 8)
            XCTAssertNil(try disk.get("pageWrite/b") as Position?)
            session.close()
        }
    }

    func testProgressRunDomainsSurviveReopenWithoutChangingStandard() async throws {
        let session = try await login()
        let standard = ProgressPermission(.standard)
        XCTAssertTrue(AppWords.preferences(for: nil) === UserDefaults.standard)
        let ids = [UUID(), UUID()]
        defer {
            for id in ids {
                AppWords.preferences(for: id).removePersistentDomain(forName: "local.lantai.ui." + id.uuidString)
            }
        }
        for id in ids {
            ProgressPermission.set(!standard.valid, in: AppWords.preferences(for: id))
        }
        let other = ProgressPermission(AppWords.preferences(for: ids[1]))
        ProgressPermission.set(standard.valid, in: AppWords.preferences(for: ids[0]))
        XCTAssertTrue(other.unchanged)
        for (index, id) in ids.enumerated() {
            let domain = AppWords.preferences(for: id)
            let disk = try store()
            let sync = ProgressSync(book: book, store: disk, session: session, preferences: domain)
            let enabled = index == 0 ? standard.valid : !standard.valid
            XCTAssertEqual(sync.syncEnabled, enabled)
            try sync.record(2, 0.75)
            let pending = try XCTUnwrap(sync.state().pending)
            let data = try JSONEncoder().encode(pending)
            var requests = 0
            var puts = 0
            Mock.route = { request in
                requests += 1
                if let page = Self.stream(request) { return page }
                if request.httpMethod == "PUT" { puts += 1; return Reply(204) }
                if puts == 0 { return Reply(204) }
                var reply = Reply()
                reply.data = data
                return reply
            }
            let reopened = ProgressSync(book: book, store: disk, session: session,
                                        preferences: AppWords.preferences(for: id))
            let result = try await reopened.sync()
            XCTAssertEqual(puts, enabled ? 1 : 0)
            XCTAssertEqual(requests > 0, enabled)
            XCTAssertEqual(result.pending, enabled ? nil : pending)
        }
        XCTAssertTrue(standard.unchanged)
    }

    func testFilteredPositivePageCannotBeEmpty() throws {
        var empty = ReadListWindow(revision: "1", members: ["a"])
        XCTAssertThrowsError(try empty.verify(page: 0, ids: ["a"], totalPages: 3))
        try empty.verify(page: 0, ids: [], totalPages: 0)
        var inconsistent = ReadListWindow(revision: "2", members: ["a", "b"])
        XCTAssertThrowsError(try inconsistent.verify(page: 0, ids: [], totalPages: 1))
        try inconsistent.verify(page: 0, ids: ["a"], totalPages: 2)
        XCTAssertThrowsError(try inconsistent.verify(page: 1, ids: [], totalPages: 2))
    }
}

extension ReaderTests {
    func testReplacedPendingCannotBecomeCurrentOrBeOverwritten() async throws {
        for enabled in [false, true] {
            for count in [5, 12] {
                let session = try await login()
                defer { session.close() }
                let disk = try store()
                let id = UUID()
                let prefs = AppWords.preferences(for: id)
                defer { prefs.removePersistentDomain(forName: "local.lantai.ui." + id.uuidString) }
                ProgressPermission.set(enabled, in: prefs)
                let card = Card(id: "b", title: "Synthetic", profile: "DIVINA", page: nil)
                let old = Book(card: card, count: 12, entries: [], version: "old")
                let current = Book(card: card, count: count, entries: [], version: "new")
                try ProgressSync(book: old, store: disk, session: session, preferences: prefs).record(8, 0)
                let sync = ProgressSync(book: current, store: disk, session: session, preferences: prefs)
                var requests = 0
                Mock.route = { _ in
                    requests += 1
                    return Reply(204)
                }
                let plan = try await sync.prepare()
                XCTAssertNil(plan.target)
                XCTAssertEqual(plan.conflict?.pending?.number, 8)
                XCTAssertThrowsError(try sync.applied(plan, chapter: 2, fraction: 0, explicitJump: true))
                XCTAssertThrowsError(try sync.record(3, 0))
                XCTAssertEqual(try sync.state().pending?.number, 8)
                XCTAssertEqual(requests, 0)
            }
        }
    }
}

extension ReaderTests {
    func testPageRecoveryArchiveRollbackAndReopen() async throws {
        let session = try await login()
        defer { session.close() }
        let root = try fixtureRoot()
        let scope = try XCTUnwrap(session.ticket?.scope)
        let disk = try Store(root: root, scope: scope)
        let card = Card(id: "b", title: "Synthetic", profile: "DIVINA", page: nil)
        let old = Book(card: card, count: 12, entries: [], version: "old")
        var book = Book(card: card, count: 5, entries: [], version: "second")
        var requests = 0
        Mock.route = { _ in
            requests += 1
            return Reply(500)
        }
        try ProgressSync(book: old, store: disk, session: session).record(8, 0)
        let sync = ProgressSync(book: book, store: disk, session: session)
        let warning = try sync.state()
        XCTAssertNil(warning.current)
        XCTAssertNil(try disk.offlineCard(book).page)
        XCTAssertThrowsError(try sync.recoveryPlan(for: warning, keepPage: true))
        let cancelled = try sync.recoveryPlan(for: warning, keepPage: false)
        sync.invalidateRestoration()
        XCTAssertThrowsError(try sync.applied(cancelled, chapter: 1, fraction: 0))
        let denied = try sync.recoveryPlan(for: warning, keepPage: false)
        session.streams.revoke("b")
        XCTAssertThrowsError(try sync.applied(denied, chapter: 1, fraction: 0))
        try disk.put("blocked/b", true)
        XCTAssertThrowsError(try sync.recoveryPlan(for: warning, keepPage: false))
        try disk.put("blocked/b", false)
        let failed = try sync.recoveryPlan(for: warning, keepPage: false)
        try disk.put("preservedPages/b", "unreadable")
        XCTAssertThrowsError(try sync.applied(failed, chapter: 1, fraction: 0))
        XCTAssertEqual(try sync.state(), warning)
        try disk.removeValue("preservedPages/b")
        let plan = try sync.recoveryPlan(for: warning, keepPage: false)
        try sync.applied(plan, chapter: 1, fraction: 0)
        let restored = ProgressSync(book: book, store: try Store(root: root, scope: scope), session: session)
        let resume = try await restored.prepare()
        XCTAssertEqual(resume.target?.number, 1)
        XCTAssertNil(try restored.state().pending)
        _ = try await restored.sync()
        try restored.record(4, 0)
        book.version = "third"
        let third = ProgressSync(book: book, store: disk, session: session)
        let keep = try third.recoveryPlan(for: third.state(), keepPage: true)
        try third.applied(keep, chapter: 4, fraction: 0)
        let final = ProgressSync(book: book, store: try Store(root: root, scope: scope), session: session)
        XCTAssertEqual(try final.state().current?.number, 4)
        XCTAssertEqual(try final.preservedPages(), [8, 4])
        XCTAssertEqual(try final.history().map(\.version), ["old", "second"])
        XCTAssertEqual(try final.history().map(\.count), [12, 5])
        XCTAssertNil(try Store(root: root, scope: "other").get("preservedPages/b") as [String]?)
        XCTAssertEqual(requests, 0)
    }

    func testMissingPageEditionAndSameVersion() async throws {
        let session = try await login()
        defer { session.close() }
        let disk = try store()
        let book = Book(card: Card(id: "b", title: "Synthetic", profile: "PDF", page: nil),
                        count: 12, entries: [], version: "same")
        let id = UUID()
        let prefs = AppWords.preferences(for: id)
        defer { prefs.removePersistentDomain(forName: "local.lantai.ui." + id.uuidString) }
        ProgressPermission.set(false, in: prefs)
        let sync = ProgressSync(book: book, store: disk, session: session, preferences: prefs)
        try sync.record(8, 0)
        let valid = try await sync.prepare()
        XCTAssertEqual(valid.target?.number, 8)
        XCTAssertNil(valid.conflict)
        for partial in [false, true] {
            var legacy = ["pending": try JSONSerialization.jsonObject(with: JSONEncoder().encode(valid.target))]
            if partial {
                legacy["pendingEdition"] = ["version": "same"]
            }
            let raw = try JSONSerialization.data(withJSONObject: legacy)
            try disk.put("progress/b", JSONDecoder().decode(ReadingState.self, from: raw))
            let plan = try await sync.prepare(useRemote: true)
            XCTAssertNil(plan.target)
            XCTAssertEqual(plan.conflict?.pageReview, .unverifiedPending)
            XCTAssertThrowsError(try sync.chooseLocal())
            let choice = try sync.recoveryPlan(for: sync.state(), keepPage: true)
            try sync.applied(choice, chapter: 8, fraction: 0)
        }
        XCTAssertEqual(try sync.preservedPages(), [8, 8])
    }
}

extension ReaderTests {
    func testPageConflictKeepsRemoteUntilApplied() async throws {
        let session = try await login()
        defer { session.close() }
        let root = try fixtureRoot()
        let scope = try XCTUnwrap(session.ticket?.scope)
        let disk = try Store(root: root, scope: scope)
        let book = Book(card: Card(id: "b", title: "Synthetic", profile: "DIVINA", page: nil),
                        count: 12, entries: [], version: "one")
        let sync = ProgressSync(book: book, store: disk, session: session)
        var page = 7
        var offline = false
        var writes = 0
        Mock.route = { request in
            if request.httpMethod == "OPTIONS" {
                var reply = Reply(204)
                reply.allow = "PATCH"
                return reply
            }
            if request.httpMethod == "PATCH" {
                writes += 1
                page = 7
                return Reply(204)
            }
            if request.url?.lastPathComponent == "progression" { return Reply(offline ? 0 : 405) }
            if request.url?.lastPathComponent == "b" {
                let detail = detailJSON.replacingOccurrences(of: #""id":"b""#, with: #""id":"b","fileHash":"one""#)
                return Reply(200, detail.replacingOccurrences(of: "page\":7", with: "page\":\(page)"))
            }
            var reply = Reply()
            reply.data = Data(base64Encoded: pixel)!
            return reply
        }
        let initial = try await sync.prepare()
        try sync.applied(initial, chapter: 7, fraction: 0)
        page = 9
        let conflict = try await sync.sync()
        XCTAssertTrue(conflict.conflict)
        XCTAssertEqual(conflict.remote?.number, 9)
        let next = ProgressSync(book: book, store: try Store(root: root, scope: scope), session: session)
        offline = true
        do {
            _ = try await next.localPlan(for: conflict)
            XCTFail()
        } catch Failure.offline {}
        offline = false
        let cancelled = try await next.localPlan(for: conflict)
        next.invalidateRestoration()
        XCTAssertThrowsError(try next.applied(cancelled, chapter: 7, fraction: 0))
        XCTAssertEqual(try next.state(), conflict)
        XCTAssertEqual(writes, 0)
        let accepted = try await next.localPlan(for: conflict)
        try next.applied(accepted, chapter: 7, fraction: 0)
        let result = try await next.sync()
        XCTAssertEqual(result.base?.number, 7)
        XCTAssertNil(result.pending)
        XCTAssertEqual(writes, 1)
        try disk.put("progress/b", ReadingState(base: result.base))
        page = 9
        _ = try await next.sync()
        XCTAssertThrowsError(try next.chooseLocal())
        XCTAssertTrue(try next.state().conflict)
        XCTAssertEqual(try next.state().remote?.number, 9)
        XCTAssertEqual(writes, 1)
    }
}

extension ReaderTests {
    func testDetailCompletionChecksBeforeMutation() async throws {
        for complete in [false, true] {
            for mode in ["missing", "changed", "deleted", "denied", "drift", "old", "modern", "timeout", "noAllow"] {
                let session = try await login()
                defer { session.close() }
                let disk = try store()
                var writes = [String]()
                var probes = 0
                var reads = 0
                let method = complete ? "PATCH" : "DELETE"
                let modern = mode == "modern"
                let version = modern || mode == "missing" ? "" : #""fileHash":"one","#
                func detail(_ saved: Bool) -> String {
                    let progress = saved ? (complete ? #","readProgress":{"completed":true,"page":12,"readDate":"2026-02-01T12:00:00Z"}"# : "")
                        : #","readProgress":{"page":7,"readDate":"2026-01-02T12:00:00Z"}"#
                    return #"{\#(version)"id":"b","media":{"pagesCount":12,"mediaProfile":"DIVINA"},"metadata":{"title":"Sample"}\#(progress)}"#
                }
                Mock.route = { _ in Reply(200, detail(false)) }
                let comic = try await session.open(card)
                let sync = ProgressSync(book: comic, store: disk, session: session)
                Mock.route = { request in
                    if request.httpMethod == "OPTIONS" {
                        var reply = Reply(204)
                        reply.allow = mode == "noAllow" ? "GET" : method
                        return reply
                    }
                    if request.httpMethod != "GET" {
                        writes.append(request.httpMethod ?? "")
                        return Reply(mode == "timeout" ? 0 : 204)
                    }
                    if request.url?.lastPathComponent == "progression" {
                        if !modern { return Reply(405) }
                        if writes.isEmpty || !complete { return Reply(204) }
                        var reply = Reply()
                        reply.data = try! JSONEncoder().encode(comic.point(12, 1, device: "test"))
                        return reply
                    }
                    if request.url?.lastPathComponent == "b" {
                        reads += 1
                        var json = detail(!writes.isEmpty)
                        if mode == "deleted" { json = "{\"deleted\":true," + json.dropFirst() }
                        if mode == "changed" || (mode == "drift" && probes > 0) {
                            json = json.replacingOccurrences(of: "one", with: "two")
                        }
                        return Reply(200, json)
                    }
                    probes += 1
                    if mode == "denied" { return Reply(403) }
                    var reply = Reply()
                    reply.data = Data(base64Encoded: pixel)!
                    return reply
                }
                do {
                    let result = try await sync.setCompleted(complete)
                    XCTAssertTrue(["old", "modern"].contains(mode), mode)
                    XCTAssertEqual(result.page, complete ? 12 : nil)
                } catch {
                    XCTAssertFalse(["old", "modern"].contains(mode), "\(mode) \(error)")
                }
                let allowed = ["old", "modern", "timeout"].contains(mode)
                XCTAssertEqual(writes, allowed ? [method] : [], mode)
                if mode == "timeout" {
                    let reopened = ProgressSync(book: comic, store: disk, session: session)
                    XCTAssertTrue(try reopened.needsCompletionReview())
                    do {
                        _ = try await reopened.setCompleted(complete)
                        XCTFail()
                    } catch Failure.uncertain {}
                    let reviewed = try await reopened.reviewCompletion()
                    XCTAssertEqual(reviewed.page, complete ? 12 : nil)
                    XCTAssertFalse(try reopened.needsCompletionReview())
                    XCTAssertEqual(writes, [method])
                }
                if allowed {
                    XCTAssertEqual(probes, 1)
                    XCTAssertGreaterThanOrEqual(reads, 2)
                }
            }
        }
    }
}

extension ReaderTests {
    func testDetailCompletionUsesExplicitState() {
        var card = Card(id: "b", title: "Synthetic", profile: "DIVINA", page: nil, pages: 4)
        XCTAssertTrue(card.canMarkRead)
        XCTAssertFalse(card.canResetReading)
        card.page = 4
        XCTAssertEqual(card.percent, 100)
        XCTAssertTrue(card.canMarkRead)
        XCTAssertTrue(card.canResetReading)
        card.completed = true
        XCTAssertFalse(card.canMarkRead)
        XCTAssertTrue(card.canResetReading)
    }
}

extension ReaderTests {
    func testAppearanceSuitesAreIndependent() {
        let initial = UserDefaults.standard.integer(forKey: "appearance")
        let ids = [UUID(), UUID()]
        defer {
            for id in ids {
                AppWords.preferences(for: id).removePersistentDomain(forName: "local.lantai.ui." + id.uuidString)
            }
        }
        for (index, id) in ids.enumerated() {
            AppWords.preferences(for: id).set(index + 1, forKey: "appearance")
        }
        XCTAssertEqual(AppWords.preferences(for: ids[0]).integer(forKey: "appearance"), 1)
        XCTAssertEqual(AppWords.preferences(for: ids[1]).integer(forKey: "appearance"), 2)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: "appearance"), initial)
    }
}

extension ReaderTests {
    func testPagePatchDoesNotRetireNewSamePageIntent() async throws {
        let session = try await login()
        defer { session.close() }
        let disk = try store()
        let book = Book(card: Card(id: "b", title: "Synthetic", profile: "DIVINA", page: 7),
                        count: 12, entries: [], version: "one")
        let sync = ProgressSync(book: book, store: disk, session: session)
        let (held, sender) = AsyncStream<@Sendable () -> Void>.makeStream()
        var page = 7
        var writes = 0
        Mock.route = { request in
            if request.httpMethod == "OPTIONS" {
                var reply = Reply(204)
                reply.allow = "PATCH"
                return reply
            }
            if request.httpMethod == "PATCH" {
                writes += 1
                page = 8
                var reply = Reply(204)
                reply.hold = { finish in
                    sender.yield { finish() }
                    sender.finish()
                }
                return reply
            }
            if request.url?.lastPathComponent == "progression" { return Reply(405) }
            if request.url?.lastPathComponent == "b" {
                let detail = detailJSON.replacingOccurrences(of: #""id":"b""#, with: #""id":"b","fileHash":"one""#)
                return Reply(200, detail.replacingOccurrences(of: "page\":7", with: "page\":\(page)"))
            }
            var reply = Reply()
            reply.data = Data(base64Encoded: pixel)!
            return reply
        }
        let initial = try await sync.prepare()
        try sync.applied(initial, chapter: 7, fraction: 0)
        try sync.record(8, 0)
        let task = Task {
            defer { sender.finish() }
            return try await sync.sync()
        }
        var last: Position?
        for await finish in held {
            defer { finish() }
            try sync.record(9, 0)
            try sync.record(8, 0)
            last = try sync.state().pending
        }
        let state = try await task.value
        XCTAssertNotNil(last)
        XCTAssertEqual(state.pending, last)
        XCTAssertEqual(try sync.state().pending, last)
        XCTAssertEqual(state.base?.number, 8)
        XCTAssertEqual(writes, 1)
    }
}

extension ReaderTests {
    func testPageRecoveryMissingVersionCanReadOnlyUntilReopen() async throws {
        let session = try await login()
        defer { session.close() }
        let book = Book(card: Card(id: "b", title: "Synthetic", profile: "DIVINA", page: nil), count: 12, entries: [])
        let disk = try store()
        let sync = ProgressSync(book: book, store: disk, session: session)
        try sync.record(8, 0)
        let plan = try sync.recoveryPlan(for: sync.state(), keepPage: false)
        var requests = 0
        var changed = true
        Mock.route = { request in
            XCTAssertEqual(request.httpMethod, "GET")
            XCTAssertEqual(request.url?.lastPathComponent, "b")
            requests += 1
            return Reply(200, changed ? "{\"fileHash\":\"new\"," + detailJSON.dropFirst() : detailJSON)
        }
        do {
            try await sync.verifyRecoveryEdition(plan)
            XCTFail()
        } catch Failure.edition {}
        XCTAssertEqual(try sync.state().pending?.number, 8)
        XCTAssertTrue(try sync.history().isEmpty)
        changed = false
        let accepted = try sync.recoveryPlan(for: sync.state(), keepPage: false)
        try await sync.verifyRecoveryEdition(accepted)
        try sync.applied(accepted, chapter: 1, fraction: 0)
        try sync.record(3, 0)
        _ = try await sync.sync()
        XCTAssertEqual(try sync.state().current?.number, 3)
        XCTAssertEqual(try sync.preservedPages(), [8])
        let reopened = ProgressSync(book: book, store: disk, session: session)
        let warning = try await reopened.prepare()
        XCTAssertNil(warning.target)
        XCTAssertEqual(warning.conflict?.recovered?.number, 3)
        XCTAssertEqual(requests, 2)
    }
}

extension ReaderTests {
    func testTextEchoWireVariants() async throws {
        for mode in ["empty", "float", "both", "anchor", "device", "stamp", "total", "missing", "late"] {
            let session = try await login()
            defer { session.close() }
            let disk = try store()
            let text = Book(card: card, count: 3, entries: (1...3).map {
                Entry(n: $0, title: "Test", href: "ch\($0)", chars: 100)
            })
            let sync = ProgressSync(book: text, store: disk, session: session)
            let context = LocatorText(before: "", highlight: "sample", after: "suffix")
            try sync.record(2, 0, context: context)
            let point = try XCTUnwrap(sync.state().pending)
            var echo = point
            if !["float", "device", "stamp", "total", "late"].contains(mode) {
                echo.locator.text = LocatorText(before: mode == "anchor" ? " " : nil,
                                                highlight: "sample", after: "suffix")
            }
            if mode == "missing" { echo.locator.text = nil }
            if mode != "empty" {
                echo.locator.locations = Locations(position: 2, progression: 0,
                                                   totalProgression: mode == "total" ? 0.34 : 0.33333334)
            }
            let device = Device(id: "other", name: "iOS")
            let foreign = Position(modified: point.modified, device: device, locator: echo.locator)
            if mode == "device" { echo = foreign }
            if mode == "stamp" {
                echo = Position(modified: "2026-01-01T00:00:00Z", device: point.device, locator: echo.locator)
            }
            var puts = 0
            var reads = 0
            let value = try JSONEncoder().encode(echo)
            let changed = try JSONEncoder().encode(foreign)
            Mock.route = { request in
                if let page = Self.stream(request) { return page }
                if request.httpMethod == "PUT" {
                    puts += 1
                    return Reply(204)
                }
                reads += 1
                if reads == 1 { return Reply(204) }
                var response = Reply()
                response.data = mode == "late" && reads == 3 ? changed : value
                return response
            }
            let state = try await sync.sync()
            let accepted = ["empty", "float", "both"].contains(mode)
            XCTAssertEqual(state.conflict, !accepted, mode)
            XCTAssertEqual(state.pending, accepted ? nil : point, mode)
            XCTAssertEqual(puts, 1, mode)
            if accepted || mode == "late" { XCTAssertEqual(reads, 3, mode) }
            if mode == "late" { XCTAssertEqual(state.remote, foreign) }
        }
    }
}

extension ReaderTests {
    func testTextEchoVersionAndDelayedLayout() async throws {
        let session = try await login()
        defer { session.close() }
        let disk = try store()
        var edition = book
        edition.version = "v1"
        let sync = ProgressSync(book: edition, store: disk, session: session)
        try sync.record(2, 0, context: LocatorText(before: "", highlight: "sample", after: "end"))
        let original = try XCTUnwrap(sync.state().pending)
        try sync.record(2, 0)
        XCTAssertEqual(try sync.state().pending, original)
        let data = try JSONEncoder().encode(original)
        var writes = 0
        Mock.route = { request in
            if request.httpMethod != "GET" { writes += 1 }
            if request.url?.lastPathComponent == "progression" {
                var reply = Reply()
                reply.data = data
                return reply
            }
            return Reply(200, #"{"id":"b","fileHash":"v2","media":{"pagesCount":2,"mediaProfile":"TXT"},"metadata":{"title":"Test"}}"#)
        }
        do {
            _ = try await sync.sync()
            XCTFail()
        } catch Failure.edition {}
        edition.version = "v2"
        let reopened = ProgressSync(book: edition, store: disk, session: session)
        let plan = try await reopened.prepare()
        XCTAssertNotNil(plan.conflict)
        XCTAssertThrowsError(try reopened.record(1, 0))
        XCTAssertEqual(try reopened.state().pending, original)
        XCTAssertEqual(writes, 0)
    }
}

extension ReaderTests {
    func testTextEchoRequiresExactIdentityAndAnchor() {
        let device = Device(id: "origin", name: "iOS")
        var locator = book.point(2, 0, device: device.id).locator
        locator.text = LocatorText(before: "", highlight: "first", after: "")
        let point = Position(modified: "2026-12-30T09:05:14.580Z", device: device, locator: locator)
        let canonical = "2026-12-30T09:05:14.58Z"
        locator.text = LocatorText(before: nil, highlight: "first", after: nil)
        XCTAssertTrue(point.confirms(Position(modified: canonical, device: device, locator: locator)))
        XCTAssertFalse(point.confirms(Position(modified: "2026-12-30T09:05:14.5801Z", device: device, locator: locator)))
        for anchor in [LocatorText(before: nil, highlight: "second", after: nil),
                       LocatorText(before: nil, highlight: "first", after: "suffix"),
                       LocatorText(before: "prefix", highlight: "first", after: nil)] {
            var changed = locator
            changed.text = anchor
            XCTAssertFalse(point.confirms(Position(modified: canonical, device: device, locator: changed)))
        }
        var nearby = locator
        nearby.locations = Locations(position: 2, progression: 0.000001,
                                     totalProgression: locator.locations?.totalProgression)
        XCTAssertFalse(point.confirms(Position(modified: canonical, device: device, locator: nearby)))
    }
}

extension ReaderTests {
    private func applyTextChoice(_ sync: ProgressSync) async throws {
        let plan = try await sync.localPlan(for: sync.state())
        try await sync.verifyRecoveryEdition(plan)
        let target = try XCTUnwrap(plan.target)
        try sync.applied(plan, chapter: target.number, fraction: target.fraction)
    }

    func testRound8CompletionRecovery() async throws {
        for complete in [false, true] {
            for changed in [false, true] {
                let session = try await login()
                defer { session.close() }
                let root = try fixtureRoot()
                let scope = try XCTUnwrap(session.ticket?.scope)
                var version = "v1"
                var page = 7
                var writes = 0
                var timeout = false
                Mock.route = { request in
                    if request.httpMethod == "OPTIONS" {
                        var reply = Reply(204)
                        reply.allow = complete ? "PATCH" : "DELETE"
                        return reply
                    }
                    if request.httpMethod != "GET" {
                        writes += 1
                        return Reply(0)
                    }
                    if timeout { return Reply(0) }
                    if request.url?.lastPathComponent == "progression" { return Reply(405) }
                    if request.url?.lastPathComponent == "b" {
                        let detail = detailJSON.replacingOccurrences(of: #""id":"b""#, with: #""id":"b","fileHash":"\#(version)""#)
                        return Reply(200, detail.replacingOccurrences(of: "page\":7", with: "page\":\(page)"))
                    }
                    var reply = Reply()
                    reply.data = Data(base64Encoded: pixel)!
                    return reply
                }
                let original = try await session.open(card)
                let disk = try Store(root: root, scope: scope)
                let first = ProgressSync(book: original, store: disk, session: session)
                do {
                    _ = try await first.setCompleted(complete)
                    XCTFail()
                } catch Failure.offline {}
                if changed { version = "v2" }
                page = 9
                let book = try await session.open(card)
                let next = ProgressSync(book: book, store: try Store(root: root, scope: scope), session: session)
                do {
                    _ = try await next.reviewCompletion()
                    XCTFail()
                } catch Failure.edition {
                    XCTAssertTrue(changed)
                } catch Failure.uncertain {
                    XCTAssertFalse(changed)
                }
                XCTAssertTrue(try next.needsCompletionReview())
                do {
                    _ = try await next.prepare()
                    XCTFail()
                } catch Failure.uncertain {}
                XCTAssertEqual(writes, 1)
                let snapshot = try XCTUnwrap(next.completionSnapshot())
                timeout = true
                do {
                    try await next.abandonCompletion(snapshot)
                    XCTFail()
                } catch Failure.offline {}
                XCTAssertEqual(try next.completionSnapshot(), snapshot)
                XCTAssertTrue(try next.completionHistory().isEmpty)
                timeout = false
                try await next.abandonCompletion(snapshot)
                let reopened = ProgressSync(book: book, store: try Store(root: root, scope: scope), session: session)
                XCTAssertFalse(try reopened.needsCompletionReview())
                XCTAssertEqual(try reopened.completionHistory(), [snapshot])
                XCTAssertEqual(try reopened.state().base?.number, 9)
                let plan = try await reopened.prepare()
                XCTAssertEqual(plan.target?.number, 9)
                XCTAssertEqual(writes, 1)
            }
        }
    }

    func testRound8LocalChoice() async throws {
        for mode in ["denied", "offline", "cancel", "exit", "changed", "version", "permission", "storage", "success"] {
            let session = try await login()
            defer { session.close() }
            var text = book
            text.version = "one"
            let root = try fixtureRoot()
            let scope = try XCTUnwrap(session.ticket?.scope)
            let disk = try Store(root: root, scope: scope)
            let sync = ProgressSync(book: text, store: disk, session: session)
            try sync.record(2, 0)
            var state = try sync.state()
            state.conflict = true
            state.remote = text.point(1, 0, device: "peer", now: Date(timeIntervalSince1970: 100))
            try disk.put("progress/b", state)
            let remote = try JSONEncoder().encode(state.remote)
            var writes = 0
            Mock.route = { request in
                if request.httpMethod != "GET" { writes += 1 }
                if request.url?.lastPathComponent == "progression" {
                    var reply = Reply()
                    reply.data = remote
                    return reply
                }
                if request.url?.lastPathComponent == "b" {
                    let version = mode == "version" ? "two" : "one"
                    return Reply(200, #"{"id":"b","fileHash":"\#(version)","media":{"pagesCount":2,"mediaProfile":"TXT"},"metadata":{"title":"Test"}}"#)
                }
                if mode == "denied" { return Reply(403) }
                if mode == "offline" { return Reply(0) }
                return Self.stream(request) ?? Reply(500)
            }
            XCTAssertThrowsError(try sync.chooseLocal())
            let plan = try await sync.localPlan(for: state)
            XCTAssertEqual(try sync.state(), state)
            do {
                _ = try await session.page(text, 2, store: disk, offline: false)
                try await sync.verifyRecoveryEdition(plan)
                switch mode {
                case "cancel": sync.invalidateRestoration()
                case "exit": sync.suspendWrites()
                case "permission": session.streams.revoke(text.id)
                case "changed":
                    state.remote = text.point(1, 0.5, device: "peer")
                    try disk.put("progress/b", state)
                case "storage":
                    let competing = try Store(root: root, scope: scope)
                    try competing.transaction {
                        XCTAssertThrowsError(try sync.applied(plan, chapter: 2, fraction: 0))
                    }
                    throw Failure.storage
                default: break
                }
                try sync.applied(plan, chapter: 2, fraction: 0)
                XCTAssertEqual(mode, "success")
            } catch {
                XCTAssertNotEqual(mode, "success", "\(error)")
            }
            let reopened = ProgressSync(book: text, store: try Store(root: root, scope: scope), session: session)
            if mode == "success" {
                XCTAssertFalse(try reopened.state().conflict)
                XCTAssertEqual(try reopened.state().expectedForWrite, state.remote)
            } else {
                XCTAssertEqual(try reopened.state(), state, mode)
                _ = try? await reopened.sync()
                XCTAssertEqual(try reopened.state(), state)
            }
            XCTAssertEqual(writes, 0)
        }
    }

    func testRound8RawReceipt() async throws {
        for mode in ["contradictory", "missing", "unversioned"] {
            let session = try await login()
            defer { session.close() }
            let disk = try store()
            var text = book
            let old = ProgressSync(book: text, store: disk, session: session)
            try old.record(2, 0)
            let pending = try XCTUnwrap(old.state().pending)
            if mode == "unversioned" { text.version = "new" }
            var echo = pending
            echo.locator.locations = Locations(position: mode == "contradictory" ? 1 : 2,
                progression: mode == "missing" ? nil : 0, totalProgression: pending.locator.locations?.totalProgression)
            let data = try JSONEncoder().encode(echo)
            var puts = 0
            Mock.route = { request in
                if request.httpMethod == "PUT" { puts += 1 }
                var reply = Reply()
                reply.data = data
                return reply
            }
            let next = ProgressSync(book: text, store: disk, session: session)
            do {
                _ = try await next.sync()
                XCTFail(mode)
            } catch Failure.edition {
                XCTAssertEqual(mode, "unversioned")
            } catch Failure.uncertain {
                XCTAssertNotEqual(mode, "unversioned")
                let readable = try await next.remote()
                XCTAssertEqual(readable?.number, 2)
            }
            XCTAssertEqual(try next.state().pending, pending, mode)
            XCTAssertEqual(puts, 0)
        }
    }
}

extension ReaderTests {
    func testRound8ChangedCloudMustBeShownAgain() async throws {
        for mode in ["move", "delete", "timeout", "unchanged", "disabled"] {
            let session = try await login()
            defer { session.close() }
            let disk = try store()
            let id = UUID()
            let prefs = AppWords.preferences(for: id)
            defer { prefs.removePersistentDomain(forName: "local.lantai.ui." + id.uuidString) }
            ProgressPermission.set(mode != "disabled", in: prefs)
            let sync = ProgressSync(book: book, store: disk, session: session, preferences: prefs)
            try sync.record(2, 0.5)
            var state = try sync.state()
            let previous = book.point(1, 0.25, device: "peer")
            let current = book.point(1, 0.75, device: "third")
            state.conflict = true
            state.remote = previous
            try disk.put("progress/b", state)
            var reads = 0
            let data = try JSONEncoder().encode(mode == "unchanged" ? previous : current)
            Mock.route = { request in
                reads += 1
                XCTAssertEqual(request.httpMethod, "GET")
                if mode == "timeout" { return Reply(0) }
                if mode == "delete" { return Reply(204) }
                var result = Reply()
                result.data = data
                return result
            }
            do {
                let plan = try await sync.prepare(useRemote: true)
                if mode == "unchanged" || mode == "disabled" {
                    XCTAssertEqual(plan.target, previous)
                    XCTAssertNil(plan.conflict)
                } else {
                    XCTAssertNotNil(plan.conflict, mode)
                    XCTAssertThrowsError(try sync.applied(plan, chapter: 1, fraction: 0.25))
                    XCTAssertEqual(try sync.state().remote, mode == "delete" ? nil : current)
                }
            } catch Failure.offline { XCTAssertEqual(mode, "timeout") }
            XCTAssertEqual(try sync.state().pending, state.pending)
            XCTAssertEqual(reads, mode == "disabled" ? 0 : 1)
        }
    }

    func testRound8OldPendingCannotBeClaimed() async throws {
        for version in [nil, "other"] as [String?] {
            let session = try await login()
            defer { session.close() }
            let root = try fixtureRoot()
            let scope = try XCTUnwrap(session.ticket?.scope)
            let disk = try Store(root: root, scope: scope)
            let original = book.point(2, 0, device: "old")
            try disk.put("progress/b", ReadingState(pending: original))
            var current = book
            current.version = version
            let sync = ProgressSync(book: current, store: try Store(root: root, scope: scope), session: session)
            var requests = 0
            Mock.route = { request in
                requests += 1
                if let reply = Self.stream(request) { return reply }
                return Reply(204)
            }
            do {
                _ = try await sync.sync()
                XCTFail()
            } catch Failure.edition {}
            XCTAssertEqual(requests, 0)
            XCTAssertEqual(try sync.state().pending, original)
            XCTAssertTrue(try sync.state().conflict)
        }
    }
}

extension ReaderTests {
    func testCompletionRequiresRawLocatorOnWriteAndReview() async throws {
        let session = try await login()
        defer { session.close() }
        let disk = try store()
        let sync = ProgressSync(book: book, store: disk, session: session)
        var writes = 0
        var mode = 0
        let last = book.point(2, 1, device: "test")
        Mock.route = { request in
            if let page = Self.stream(request) { return page }
            if request.httpMethod == "PATCH" {
                writes += 1
                return Reply(204)
            }
            if request.url?.lastPathComponent == "progression" {
                if writes == 0 { return Reply(204) }
                var value = last
                value.locator.locations = Locations(position: mode == 0 ? 1 : 2,
                                                    progression: mode == 1 ? nil : 1, totalProgression: 1)
                if mode == 2 { value.locator = Locator(href: "", type: "text/plain") }
                var reply = Reply()
                reply.data = try! JSONEncoder().encode(value)
                return reply
            }
            let saved = writes == 0 ? "" : #","readProgress":{"page":2,"completed":true,"readDate":"2026-01-02T12:00:00Z"}"#
            return Reply(200, #"{"id":"b","media":{"pagesCount":2,"mediaProfile":"TXT"},"metadata":{"title":"Test"}\#(saved)}"#)
        }
        for step in 0...2 {
            mode = step
            do {
                if step == 0 {
                    _ = try await sync.setCompleted(true)
                } else {
                    _ = try await sync.reviewCompletion()
                }
                XCTFail()
            } catch Failure.uncertain {}
            XCTAssertTrue(try sync.needsCompletionReview())
            XCTAssertNil(try sync.state().base)
        }
        mode = 3
        _ = try await sync.reviewCompletion()
        XCTAssertFalse(try sync.needsCompletionReview())
        XCTAssertEqual(writes, 1)
    }

    func testBlankTextVersionsAreSessionLocal() async throws {
        let session = try await login()
        defer { session.close() }
        let other = try await login()
        defer { other.close() }
        for version in [nil, "", " \t\n"] as [String?] {
            let disk = try store()
            var text = book
            text.version = version
            let sync = ProgressSync(book: text, store: disk, session: session)
            try sync.record(2, 0)
            XCTAssertFalse(try sync.state().conflict)
            let reopened = ProgressSync(book: text, store: disk, session: other)
            XCTAssertTrue(try reopened.state().conflict)
            XCTAssertNil(try reopened.state().current)
            XCTAssertEqual(try reopened.state().pending?.number, 2)
        }
    }
}

extension ReaderTests {
    func testOfficialCompletionPlaceholderRequiresConsistentDetail() async throws {
        let session = try await login()
        defer { session.close() }
        let disk = try store()
        var text = book
        text.version = "one"
        let sync = ProgressSync(book: text, store: disk, session: session)
        var writes = 0
        var fraction = ".124"
        var locator = #"{"locations":{"position":2}}"#
        Mock.route = { request in
            if let page = Self.stream(request) { return page }
            if request.httpMethod == "PATCH" {
                writes += 1
                return Reply(204)
            }
            if request.url?.lastPathComponent == "progression" {
                if writes == 0 { return Reply(204) }
                return Reply(200, #"{"modified":"2026-12-30T10:41:46\#(fraction)Z","device":{"id":"","name":""},"locator":\#(locator)}"#)
            }
            let saved = writes == 0 ? "" : #","readProgress":{"page":2,"completed":true,"readDate":"2026-12-30T10:41:46Z"}"#
            return Reply(200, #"{"id":"b","fileHash":"one","media":{"pagesCount":2,"mediaProfile":"TXT"},"metadata":{"title":"Test"}\#(saved)}"#)
        }
        do {
            _ = try await sync.setCompleted(true)
            XCTFail()
        } catch Failure.uncertain {}
        locator = "{}"
        fraction = "invalid"
        do {
            _ = try await sync.reviewCompletion()
            XCTFail()
        } catch Failure.uncertain {}
        XCTAssertTrue(try sync.needsCompletionReview())
        fraction = ".124"
        let confirmed = try await sync.reviewCompletion()
        XCTAssertTrue(confirmed.completed == true)
        XCTAssertTrue(try sync.state().base?.legacy == true)
        XCTAssertFalse(try sync.needsCompletionReview())
        XCTAssertEqual(writes, 1)
    }
}
