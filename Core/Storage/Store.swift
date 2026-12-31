import CryptoKit
import Darwin
import Foundation
import SQLite3

@MainActor
final class Store {
    private var filesRevision: [String: UUID] = [:]
    private var validated: [String: Data] = [:]
    private var db: OpaquePointer?
    let scope: String
    private let root: URL

    init(root: URL, scope: String) throws {
        self.scope = scope
        let key = SHA256.hash(data: Data(scope.utf8)).map { String(format: "%02x", $0) }.joined()
        self.root = root.appendingPathComponent(key)
        try FileManager.default.createDirectory(at: self.root, withIntermediateDirectories: true)
        guard sqlite3_open(self.root.appendingPathComponent("state.sqlite").path, &db) == SQLITE_OK,
            sqlite3_exec(
                db, "CREATE TABLE IF NOT EXISTS state(k TEXT PRIMARY KEY,v BLOB NOT NULL)", nil, nil, nil)
                == SQLITE_OK
        else {
            throw Failure.storage
        }
        try recoverStaging()
    }

    private func stagingFiles() throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey]
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: Array(keys))
            .filter { file in
                let name = file.deletingPathExtension().lastPathComponent
                guard file.pathExtension == "partial", UUID(uuidString: name)?.uuidString == name else {
                    return false
                }
                let values = try file.resourceValues(forKeys: keys)
                return values.isRegularFile == true && values.isSymbolicLink == false
            }
    }

    private func recoverStaging() throws {
        // Writers hold the same scoped SQLite write lock from staging through rename.
        // A competing opener must not interrupt an active download.
        let code = sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil)
        if code == SQLITE_BUSY || code == SQLITE_LOCKED { return }
        guard code == SQLITE_OK else { throw Failure.storage }
        defer { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) }
        let cutoff = Date().addingTimeInterval(-86400)
        for file in try stagingFiles() {
            let values = try file.resourceValues(forKeys: [.contentModificationDateKey])
            if let modified = values.contentModificationDate, modified < cutoff {
                try FileManager.default.removeItem(at: file)
            }
        }
    }

    deinit { sqlite3_close(db) }

    func transaction(_ changes: () throws -> Void) throws {
        guard sqlite3_exec(db, "BEGIN IMMEDIATE", nil, nil, nil) == SQLITE_OK else {
            throw Failure.storage
        }
        do {
            try changes()
            guard sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else {
                throw Failure.storage
            }
        } catch {
            sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
            throw error
        }
    }

    func put<T: Encodable>(_ key: String, _ value: T) throws {
        let data = try JSONEncoder().encode(value)
        try statement("INSERT OR REPLACE INTO state VALUES (?,?)", key) { stmt in
            try data.withUnsafeBytes {
                guard sqlite3_bind_blob(stmt, 2, $0.baseAddress, Int32($0.count), nil) == SQLITE_OK,
                    sqlite3_step(stmt) == SQLITE_DONE
                else {
                    throw Failure.storage
                }
            }
        }
    }

    func removeValue(_ key: String) throws {
        try statement("DELETE FROM state WHERE k=?", key) { stmt in
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure.storage }
        }
    }

    func get<T: Decodable>(_ key: String) throws -> T? {
        try statement("SELECT v FROM state WHERE k=?", key) { stmt in
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return nil
            case SQLITE_ROW:
                guard let ptr = sqlite3_column_blob(stmt, 0) else {
                    throw Failure.storage
                }
                let data = Data(bytes: ptr, count: Int(sqlite3_column_bytes(stmt, 0)))
                return try JSONDecoder().decode(T.self, from: data)
            default: throw Failure.storage
            }
        }
    }

    private func statement<T>(_ sql: String, _ key: String, _ perform: (OpaquePointer) throws -> T) throws
        -> T
    {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw Failure.storage
        }
        defer { sqlite3_finalize(stmt) }
        return try key.withCString {
            guard sqlite3_bind_text(stmt, 1, $0, -1, nil) == SQLITE_OK else {
                throw Failure.storage
            }
            return try perform(stmt)
        }
    }

    func blocked(_ book: Book) throws -> Bool { try get("blocked/" + book.id) ?? false }

    func registered() throws -> [Book] { try get("downloads") ?? [] }

    func books() throws -> [Book] {
        try registered().filter(isComplete)
    }

    // Snapshot SQLite metadata on its owning actor. Hash files off the UI thread on every
    // check, but decode unchanged images only once per version, page and expected href.
    func verified(_ book: Book) async -> Bool {
        guard (try? blocked(book)) == false, book.card.safe, book.count > 0,
            !book.text || book.entries.count == book.count else { return false }
        let revision = filesRevision[book.id]
        var pages: [(url: URL, key: String, digest: Data, decode: Bool)] = []
        for n in 1...book.count {
            let name = resource(book, n)
            guard let digest: Data = try? get("digest/" + name) else { return false }
            let key = name + ":" + book.card.profile + ":" + (book.text ? book.entries[n - 1].href : "")
            pages.append((url(book, n), key, digest, validated[key] != digest))
        }
        let job = Task.detached(priority: .utility) { [pages] in
            for (index, page) in pages.enumerated() {
                try Task.checkCancellation()
                try autoreleasepool {
                    let bytes = try Data(contentsOf: page.url)
                    guard Data(SHA256.hash(data: bytes)) == page.digest else { throw Failure.storage }
                    if page.decode { try CacheValidation.validate(bytes, book: book, page: index + 1) }
                }
            }
        }
        do {
            try await withTaskCancellationHandler(operation: { try await job.value }, onCancel: { job.cancel() })
            guard revision == filesRevision[book.id], try !blocked(book), !Task.isCancelled else { return false }
            if validated.count > 10000 { validated.removeAll() }
            for page in pages { validated[page.key] = page.digest }
            return true
        } catch { return false }
    }

    func isComplete(_ book: Book) -> Bool {
        guard (try? blocked(book)) == false, book.card.safe, book.count > 0 else { return false }
        for n in 1...book.count {
            guard (try? read(book, n)) != nil else { return false }
        }
        return true
    }

    private func resource(_ book: Book, _ n: Int) -> String {
        let version = Data((book.version ?? "").utf8)
        let hash = SHA256.hash(data: version).map { String(format: "%02x", $0) }.joined()
        let suffix = book.alternate == true ? "-alt" : ""
        return "\(book.id)-\(hash)-\(n)\(suffix)"
    }

    private func url(_ book: Book, _ n: Int) -> URL {
        root.appendingPathComponent(resource(book, n) + ".page")
    }

    private static let pagePattern = #"^([A-Za-z0-9_-]+)-[a-f0-9]{64}-[0-9]+(-alt)?\.page\z"#

    func partialIDs() throws -> [String] {
        let complete = Set(try registered().map(\.id))
        return Set(try pageFiles().map {
            $0.lastPathComponent.replacingOccurrences(of: Self.pagePattern, with: "$1", options: .regularExpression)
        }).subtracting(complete).sorted()
    }

    func pageFiles(_ id: String? = nil) throws -> [URL] {
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
        return files.filter { file in
            let name = file.lastPathComponent
            let pattern = Self.pagePattern
            guard name.range(of: pattern, options: .regularExpression) != nil else { return false }
            return id == nil || name.replacingOccurrences(of: pattern, with: "$1", options: .regularExpression) == id
        }
    }

    func size(_ files: [URL]) throws -> Int {
        try files.reduce(0) { try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0) }
    }

    func removePages(_ id: String) throws {
        filesRevision[id] = UUID()
        validated.removeAll()
        for file in try pageFiles(id) {
            try FileManager.default.removeItem(at: file)
            try statement("DELETE FROM state WHERE k=?", "digest/" + file.deletingPathExtension().lastPathComponent) {
                guard sqlite3_step($0) == SQLITE_DONE else { throw Failure.storage }
            }
        }
        try put("downloads", registered().filter { $0.id != id })
    }

    func pendingBeats() throws -> [String: Set<String>] {
        var pending: [String: Set<String>] = try get("beatOwners") ?? [:]
        // M4 kept a single device per book. Read it without claiming ownership.
        let prefix = "unconfirmedBeat/"
        try statement("SELECT k FROM state WHERE k LIKE ?", prefix + "%") { stmt in
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw Failure.storage }
                let key = String(cString: sqlite3_column_text(stmt, 0))
                if let device: String = try get(key), !device.isEmpty {
                    pending[String(key.dropFirst(prefix.count)), default: []].insert(device)
                }
            }
        }
        return pending
    }

    func markBeat(_ book: String, device: String, pending: Bool) throws {
        var owners: [String: Set<String>] = try get("beatOwners") ?? [:]
        if pending {
            owners[book, default: []].insert(device)
        } else {
            owners[book]?.remove(device)
            if owners[book]?.isEmpty == true { owners[book] = nil }
            let key = "unconfirmedBeat/" + book
            if try get(key) as String? == device { try put(key, "") }
        }
        try put("beatOwners", owners)
    }

    func pendingIDs() throws -> [String] {
        var ids: [String] = []
        try statement("SELECT k FROM state WHERE k LIKE ?", "progress/%") { stmt in
            while true {
                let code = sqlite3_step(stmt)
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else { throw Failure.storage }
                let key = String(cString: sqlite3_column_text(stmt, 0))
                let state: ReadingState? = try get(key)
                if state?.pending != nil { ids.append(String(key.dropFirst("progress/".count))) }
            }
        }
        return ids
    }

    func setLimit(_ mb: Int) throws {
        guard (256...65536).contains(mb) else { throw Failure.invalid }
        try put("limitMB", mb)
    }

    func cache(_ data: Data, book: Book, n: Int) throws {
        try transaction {
            try replacePage(data, book: book, n: n)
        }
    }

    private func replacePage(_ data: Data, book: Book, n: Int) throws {
        if let limit: Int = try get("limitMB") {
            let files = try pageFiles().filter { $0 != url(book, n) }
            guard try size(files) + size(stagingFiles()) + data.count <= limit * 1048576 else { throw Failure.storage }
        }
        filesRevision[book.id] = UUID()
        // Stage beside the destination so replacement never needs a system temporary directory.
        let staging = root.appendingPathComponent(UUID().uuidString + ".partial")
        do {
            try data.write(to: staging, options: .withoutOverwriting)
            guard rename(staging.path, url(book, n).path) == 0 else {
                throw Failure.storage
            }
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        try put("digest/" + resource(book, n), Data(SHA256.hash(data: data)))
    }

    func read(_ book: Book, _ n: Int) throws -> Data {
        guard try !blocked(book) else { throw Failure.denied }
        let data = try Data(contentsOf: url(book, n))
        let digest: Data? = try get("digest/" + resource(book, n))
        guard digest == Data(SHA256.hash(data: data)) else {
            throw Failure.storage
        }
        try CacheValidation.validate(data, book: book, page: n)
        return data
    }
}

struct CacheUsage: Equatable {
    var text = 0
    var pages = 0
    var other = 0
    var total: Int { text + pages + other }
}

extension Store {
    func registeredSize(_ book: Book) throws -> Int {
        guard book.count > 0 else { throw Failure.invalid }
        return try size((1...book.count).map { url(book, $0) })
    }

    func cacheUsage(_ copies: [Book]) throws -> CacheUsage {
        var byID: [String: Book] = [:]
        for book in copies {
            guard byID[book.id] == nil else { throw Failure.storage }
            byID[book.id] = book
        }
        var usage = CacheUsage(other: try size(stagingFiles()))
        for file in try pageFiles() {
            let bytes = try size([file])
            let name = file.deletingPathExtension().lastPathComponent
            let id = file.lastPathComponent.replacingOccurrences(
                of: Self.pagePattern, with: "$1", options: .regularExpression)
            let parts = name.split(separator: "-")
            let page = parts.last == "alt" ? parts.dropLast().last : parts.last
            guard let book = byID[id], let page, let n = Int(page), n > 0, n <= book.count,
                resource(book, n) == name else {
                usage.other += bytes
                continue
            }
            if book.text {
                usage.text += bytes
            } else {
                usage.pages += bytes
            }
        }
        return usage
    }
}
