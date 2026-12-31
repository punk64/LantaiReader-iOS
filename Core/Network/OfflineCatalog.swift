#if DEBUG && (SWIFT_PACKAGE || targetEnvironment(simulator))
import Foundation
import ImageIO
import UniformTypeIdentifiers

// Opt-in fixture transport. This class never forwards a request to URLSession.
class OfflineCatalog: URLProtocol {
    enum Scenario: String {
        case shelf, offline, denied, invalidLogin, empty
    }

    static let origin = "https://catalog.invalid/"
    static let scenario = Scenario(rawValue: ProcessInfo.processInfo.environment["M6_SCENE"] ?? "") ?? .empty

    static var root: URL? {
        guard let id = AppWords.fixtureRun else { return nil }
        return URL.applicationSupportDirectory.appendingPathComponent("M6-" + id.uuidString, isDirectory: true)
    }

    static func ticket() throws -> Ticket {
        guard let url = URL(string: origin) else { throw Failure.invalid }
        return Ticket(base: url, user: Identity(id: "Synthetic", roles: ["PAGE_STREAMING"]),
                      cookies: ["LANTAI-SESSION": UUID().uuidString], device: UUID().uuidString)
    }

    private static let catalog = FixtureLibrary(root: root, scenario: scenario)
    class var backend: FixtureLibrary { catalog }
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        do {
            let response = try Self.backend.handle(request)
            guard let url = request.url,
                  let http = HTTPURLResponse(url: url, statusCode: response.status,
                                             httpVersion: nil, headerFields: ["Content-Type": response.type])
            else { throw Failure.invalid }
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            if !response.data.isEmpty { client?.urlProtocol(self, didLoad: response.data) }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        }
    }
}

final class FixtureLibrary {
    typealias Object = [String: Any]
    struct Response {
        let status: Int
        let data: Data
        let type: String

        init(_ status: Int, data: Data = Data(), type: String = "application/json") {
            self.status = status
            self.data = data
            self.type = type
        }
    }

    private let lock = NSLock()
    private let root: URL?
    private let scenario: OfflineCatalog.Scenario
    private let samples = [
        ("txt", "SyntheticText", "TXT", 3),
        ("comic", "SyntheticPages", "DIVINA", 4),
        ("epub", "Synthetichref", "EPUB", 3),
        ("pdf", "Synthetic", "PDF", 2),
    ]

    init(root: URL?, scenario: OfflineCatalog.Scenario) {
        self.root = root
        self.scenario = scenario
    }

    private func json(_ value: Any) throws -> Response {
        Response(200, data: try JSONSerialization.data(withJSONObject: value))
    }

    private func body(_ request: URLRequest) throws -> Data {
        if let data = request.httpBody { return data }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let read = stream.read(&buffer, maxLength: buffer.count)
            guard read >= 0, data.count + read <= 65536 else { throw Failure.invalid }
            if read == 0 { return data }
            data.append(contentsOf: buffer.prefix(read))
        }
    }

    private func picture(_ n: Int, landscape: Bool = false) throws -> Response {
        let width = landscape ? 480 : 320
        let height = landscape ? 320 : 480
        let colors: [(CGFloat, CGFloat, CGFloat)] = [(0.12, 0.39, 0.71), (0.22, 0.63, 0.42),
                                                     (0.95, 0.66, 0.28), (0.78, 0.37, 0.69)]
        let color = colors[(n - 1) % colors.count]
        let data = NSMutableData()
        guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                     bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let target = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw Failure.storage }
        canvas.setFillColor(red: color.0, green: color.1, blue: color.2, alpha: 1)
        canvas.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if n == 1 && !landscape {
            canvas.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
            for x in [width / 4, width * 3 / 4] {
                canvas.fill(CGRect(x: x - 5, y: 0, width: 10, height: height))
            }
        }
        guard let image = canvas.makeImage() else { throw Failure.storage }
        CGImageDestinationAddImage(target, image, nil)
        guard CGImageDestinationFinalize(target) else { throw Failure.storage }
        return Response(200, data: data as Data, type: "image/png")
    }

    private func saved(_ id: String, in root: URL) throws -> Position? {
        let path = root.appendingPathComponent(id + ".position")
        guard FileManager.default.fileExists(atPath: path.path) else { return nil }
        return try JSONDecoder().decode(Position.self, from: Data(contentsOf: path))
    }

    func handle(_ request: URLRequest) throws -> Response {
        lock.lock()
        defer { lock.unlock() }
        guard let root, let url = request.url, url.scheme == "https", url.host == "catalog.invalid",
              url.port == nil, url.user == nil, url.password == nil, scenario != .offline else {
            throw Failure.offline
        }
        if scenario == .invalidLogin { return Response(401) }
        guard scenario == .shelf || scenario == .denied else { throw Failure.offline }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let parts = url.pathComponents
        let verb = request.httpMethod ?? "GET"
        let args = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func arg(_ key: String) -> String? { args.first { $0.name == key }?.value }
        let cards: [Object] = try samples.map { id, title, profile, count in
            var value: Object = ["id": id, "title": title, "profile": profile, "pages": count,
                                 "libraryId": "sample", "seriesId": id, "seriesTitle": title]
            if let point = try saved(id, in: root) {
                value["page"] = point.number
                value["readDate"] = point.modified
                value["completed"] = FileManager.default.fileExists(atPath: root.appendingPathComponent(id + ".done").path)
            }
            return value
        }
        let details: [Object] = try samples.map { id, title, profile, count in
            var value: Object = [
                "id": id, "libraryId": "sample", "seriesId": id, "seriesTitle": title,
                "fileHash": "fixture-" + id,
                "media": ["mediaProfile": profile, "pagesCount": count, "status": "READY"] as Object,
                "metadata": ["title": title, "summary": "合成样书 · " + title,
                             "authors": [["name": "Fixture"]]] as Object,
            ]
            if let point = try saved(id, in: root) {
                let done = FileManager.default.fileExists(atPath: root.appendingPathComponent(id + ".done").path)
                value["readProgress"] = ["page": point.number, "readDate": point.modified, "completed": done] as Object
            }
            return value
        }
        let genre = "合成长标签用于验证计数与窄屏折行"
        switch (verb, url.path) {
        case ("GET", "/api/v2/users/me"):
            return try json(["id": "Synthetic", "roles": ["PAGE_STREAMING"]] as Object)
        case ("GET", "/api/lantai/v1/app/capabilities"), ("GET", "/api/lantai/v1/reading/capabilities"):
            return try json(["apiVersion": 1, "heartbeat": false] as Object)
        case ("GET", "/api/lantai/v1/app/home"):
            let reading = cards.filter { $0["page"] != nil }
            return try json(["continueReading": reading, "recentRead": reading, "added": cards,
                             "libraries": [["id": "sample", "name": "Synthetic"]]] as Object)
        case ("GET", "/api/lantai/v1/catalog/facets"):
            return try json(["genres": [["value": genre, "count": 1] as Object], "regions": [], "years": [], "scrapeStates": [], "statuses": []] as Object)
        case ("GET", "/api/lantai/v1/books/letter-groups"):
            return try json([])
        case ("GET", "/api/lantai/v1/want-to-read"):
            return try json(["items": [], "total": 0] as Object)
        case ("GET", "/api/lantai/v1/reading/stats"):
            return try json(["bookCount": 0, "totalPagesRead": 0, "totalDurationMs": 0,
                             "books": [], "days": []] as Object)
        case ("POST", "/api/v1/books/list"):
            guard let filter = try JSONSerialization.jsonObject(with: body(request)) as? Object else {
                return Response(400)
            }
            let text = filter["fullTextSearch"] as? String ?? ""
            let fields = (filter["condition"] as? Object)?["allOf"] as? [Object] ?? []
            let profile = fields.compactMap { ($0["mediaProfile"] as? Object)?["value"] as? String }.first
            let selected = fields.compactMap { ($0["bookSeriesFilter"] as? Object)?["genre"] as? String }.first
            let result = details.filter {
                if let selected, selected != genre || ($0["id"] as? String) != "comic" { return false }
                let title = ($0["metadata"] as? Object)?["title"] as? String ?? ""
                let kind = ($0["media"] as? Object)?["mediaProfile"] as? String
                return (text.isEmpty || title.localizedCaseInsensitiveContains(text)) && (profile == nil || profile == kind)
            }
            return try json(["content": result, "totalPages": result.isEmpty ? 0 : 1] as Object)
        default: break
        }
        if verb == "POST", url.path == "/api/lantai/v1/annotations" {
            var note = try JSONDecoder().decode(Annotation.self, from: body(request))
            guard samples.contains(where: { $0.0 == note.bookId }), note.id == nil, scenario != .denied else {
                return Response(403)
            }
            let file = root.appendingPathComponent(note.bookId + ".annotations")
            var values = [Annotation]()
            if FileManager.default.fileExists(atPath: file.path) {
                values = try JSONDecoder().decode([Annotation].self, from: Data(contentsOf: file))
            }
            note.id = "mark-\(values.count + 1)"
            values.append(note)
            try JSONEncoder().encode(values).write(to: file, options: .atomic)
            return Response(200, data: try JSONEncoder().encode(note))
        }
        let id = parts.first { part in samples.contains(where: { $0.0 == part }) } ?? arg("bookId") ?? ""
        guard let index = samples.firstIndex(where: { $0.0 == id }) else { return Response(404) }
        let count = samples[index].3
        if scenario == .denied && (parts.contains("pages") || parts.contains("chapter")) { return Response(403) }
        let done = root.appendingPathComponent(id + ".done")
        let position = root.appendingPathComponent(id + ".position")
        switch (verb, url.path) {
        case ("PATCH", "/api/v1/books/" + id + "/read-progress"):
            guard id == "comic", try JSONDecoder().decode([String: Bool].self, from: body(request)) == ["completed": true]
            else { return Response(400) }
            let parsed = try JSONDecoder().decode(Detail.self, from: JSONSerialization.data(withJSONObject: details[index]))
            let book = Book(card: parsed.card, count: count, entries: [], version: parsed.fileHash)
            try JSONEncoder().encode(book.point(count, 1, device: "fixture")).write(to: position, options: .atomic)
            try Data().write(to: done)
            return Response(204)
        case ("DELETE", "/api/v1/books/" + id + "/read-progress"):
            for file in [position, done] where FileManager.default.fileExists(atPath: file.path) {
                try FileManager.default.removeItem(at: file)
            }
            return Response(204)
        case ("GET", "/api/v1/books/" + id):
            return try json(details[index])
        case ("GET", "/api/lantai/v1/want-to-read/book/" + id):
            return try json(["wanted": false])
        case ("GET", "/api/v1/books/" + id + "/thumbnail"):
            return try picture(index + 1)
        case ("GET", "/api/lantai/v1/read/" + id + "/outline"):
            let entries: [Object] = (1...count).map { n in
                ["n": n, "title": "第\(n)章", "href": "ch\(n)", "chars": n * 800]
            }
            return try json(["entries": entries, "total": count] as Object)
        case ("GET", "/api/v1/books/" + id + "/progression"):
            guard let position = try saved(id, in: root) else { return Response(204) }
            return Response(200, data: try JSONEncoder().encode(position))
        case ("PUT", "/api/v1/books/" + id + "/progression"):
            let data = try body(request)
            let point = try JSONDecoder().decode(Position.self, from: data)
            guard (1...count).contains(point.number) else { return Response(400) }
            if FileManager.default.fileExists(atPath: done.path) {
                try FileManager.default.removeItem(at: done)
            }
            try data.write(to: position, options: .atomic)
            return Response(204)
        case ("GET", "/api/lantai/v1/annotations"):
            let file = root.appendingPathComponent(id + ".annotations")
            guard FileManager.default.fileExists(atPath: file.path) else { return try json([]) }
            return Response(200, data: try Data(contentsOf: file))
        default: break
        }
        guard verb == "GET", let n = Int(url.lastPathComponent), (1...count).contains(n) else {
            return Response(404)
        }
        if url.path == "/api/v1/books/\(id)/pages/\(n)" {
            return try picture(n, landscape: id == "pdf" && n == 2)
        }
        if url.path == "/api/lantai/v1/read/\(id)/chapter/\(n)" {
            let paragraphs = (1...(n * 40)).map { "<p>标记 \(n) · 段 \($0) 合成正文。</p>" }.joined()
            return Response(200, data: try JSONEncoder().encode(
                Chapter(chapter: n, html: paragraphs, href: "ch\(n)")))
        }
        return Response(404)
    }
}
#endif
