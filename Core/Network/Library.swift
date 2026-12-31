import Foundation

struct Card: Codable, Identifiable, Hashable {
    let id: String
    let title: String
    let profile: String
    var page: Int?
    var pages: Int? = nil
    var completed: Bool? = nil
    var libraryId: String?
    var seriesId: String?
    var seriesTitle: String?
    var summary: String?
    var authors: String?
    var readDate: String?
    var appliedPercent: Int?
    var unsynced: Bool?
    var positionConflict: Bool?
    var volumeNumber: Double?
    var publication: PublicationInfo?
    var canMarkRead: Bool { completed != true }
    var canResetReading: Bool { completed == true || (page ?? 0) > 0 }
    var percent: Int {
        if let appliedPercent { return appliedPercent }
        if completed == true {
            return 100
        }
        guard let page, let pages, pages > 0 else {
            return 0
        }
        return Int(min(100, max(0, Double(page) / Double(pages) * 100)))
    }
    var seriesKey: String {
        guard let libraryId, let seriesId else { return "book/" + id }
        return "library/" + libraryId + "/series/" + seriesId
    }
    var safe: Bool { id.range(of: "^[A-Za-z0-9_-]+$", options: .regularExpression) != nil }
}

struct LibraryRef: Decodable, Identifiable {
    let id, name: String
}

struct Home: Decodable {
    let libraries: [LibraryRef]?
    var featured: Card? { continueReading.first ?? recentRead.first }
    let continueReading, added, recentRead: [Card]
}

struct PublicationInfo: Codable, Hashable {
    let publisher, releaseDate, isbn, language, number: String?
    let genres, tags: [String]?
}

struct Detail: Decodable {
    struct Media: Decodable {
        let pagesCount: Int
        let mediaProfile: String
        let status: String?
    }
    struct Meta: Decodable {
        struct Author: Decodable { let name: String }
        let title: String
        let numberSort: Double?
        let summary: String?
        let authors: [Author]?
        let publisher, releaseDate, isbn, language, number: String?
        let genres, tags: [String]?
    }
    var libraryId: String?
    var seriesId: String?
    let seriesTitle: String?
    struct Progress: Decodable {
        let page: Int
        let readDate: String
        let completed: Bool?
    }
    let id: String
    let media: Media
    let metadata: Meta
    let readProgress: Progress?
    let fileHash: String?
    let deleted: Bool?
    var unavailable: Bool {
        deleted == true || media.status.map { $0 != "READY" } == true
    }
    var card: Card {
        Card(
            id: id, title: metadata.title, profile: media.mediaProfile, page: readProgress?.page,
            pages: media.pagesCount, completed: readProgress?.completed, libraryId: libraryId, seriesId: seriesId, seriesTitle: seriesTitle,
            summary: metadata.summary, authors: metadata.authors?.map(\.name).joined(separator: "、"),
            readDate: readProgress?.readDate, volumeNumber: metadata.numberSort,
            publication: PublicationInfo(publisher: metadata.publisher, releaseDate: metadata.releaseDate,
                                         isbn: metadata.isbn, language: metadata.language, number: metadata.number,
                                         genres: metadata.genres, tags: metadata.tags))
    }
}

struct Results: Decodable {
    let content: [Detail]
    let totalPages: Int
}

struct Entry: Codable, Identifiable {
    let n: Int
    let title: String
    let href: String
    let chars: Int
    var id: Int { n }
}

struct Outline: Decodable {
    let entries: [Entry]
    let total: Int
}

struct Chapter: Codable {
    struct ImageRef: Codable { let bytes: Int }
    var images: [ImageRef]?
    let chapter: Int
    let html: String
    let href: String
}

struct Book: Codable, Identifiable {
    let card: Card
    let count: Int
    let entries: [Entry]
    var version: String? = nil
    var editionVersion: String? { Self.validVersion(version) }

    static func validVersion(_ value: String?) -> String? {
        guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }
        return value
    }

    var alternate: Bool?
    var id: String { card.id }
    var text: Bool { !entries.isEmpty }
    var path: String { "api/v1/books/\(id)" }

    func index(_ href: String) -> Int? {
        let clean = String(href.prefix { $0 != "#" })
        return entries.first {
            ($0.href.removingPercentEncoding ?? $0.href) == (clean.removingPercentEncoding ?? clean)
        }?.n
    }

    // A page-only PATCH lost the original text locator. Invert the weighted page estimate.
    func legacyPoint(_ progress: Detail.Progress, pages: Int, device: Device) throws -> Position {
        guard pages > 0, (1...pages).contains(progress.page), !progress.readDate.isEmpty else {
            throw Failure.invalid
        }
        let n: Int
        let fraction: Double
        if text && progress.completed == true {
            guard progress.page == pages else { throw Failure.invalid }
            n = count
            fraction = 1
        } else if text {
            guard card.profile == "TXT" else { throw Failure.unknownLocation }
            let total = entries.reduce(0.0) { $0 + Double(max(0, $1.chars)) }
            guard total > 0 else { throw Failure.invalid }
            let ratio = Double(progress.page) / Double(pages)
            var remaining = ratio * total
            var index = count
            var within = 1.0
            for entry in entries {
                let width = Double(max(0, entry.chars))
                if remaining < width {
                    index = entry.n
                    within = remaining / width
                    break
                }
                remaining -= width
            }
            n = index
            fraction = within
        } else {
            guard pages == count else { throw Failure.invalid }
            n = progress.page
            fraction = 0
        }
        return Position(
            modified: progress.readDate, device: device,
            locator: point(n, fraction, device: device.id).locator, legacy: true)
    }

    func annotationProgress(_ n: Int, _ fraction: Double) -> Double {
        (Double(n - 1) + fraction) / Double(count)
    }

    func annotationFraction(_ n: Int, _ progression: Double?) -> Double {
        guard let progression else {
            return 0
        }
        return min(1, max(0, progression * Double(count) - Double(n - 1)))
    }

    func point(_ n: Int, _ fraction: Double, device: String, now: Date = Date()) -> Position {
        let href = text ? entries[n - 1].href : "#page=\(n)"
        let type: String
        switch card.profile {
        case "EPUB": type = "application/xhtml+xml"
        case "TXT": type = "text/plain"
        case "PDF": type = "application/pdf"
        default: type = "image/jpeg"
        }
        let sum = entries.reduce(0.0) { $0 + Double(max(0, $1.chars)) }
        let total: Double
        if !text {
            total = Double(n) / Double(count)
        } else if sum > 0 {
            let before = entries.prefix(n - 1).reduce(0.0) { $0 + Double(max(0, $1.chars)) }
            total = (before + fraction * Double(max(0, entries[n - 1].chars))) / sum
        } else {
            total = (Double(n - 1) + fraction) / Double(count)
        }
        let locations = Locations(position: n, progression: fraction, totalProgression: total)
        return Position(
            modified: now.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true)),
            device: Device(id: device, name: "iOS"),
            locator: Locator(href: href, type: type, locations: locations))
    }
}

@MainActor
extension Session {
    func search(_ text: String, profile: String, page: Int) async throws -> Results {
        try await search(CatalogQuery(text: text, profile: profile), page: page)
    }

    func open(_ card: Card) async throws -> Book {
        guard card.safe else {
            throw Failure.invalid
        }
        let detail: Detail = try await json("api/v1/books/\(card.id)")
        guard detail.id == card.id, !detail.unavailable else {
            throw Failure.invalid
        }
        var entries: [Entry] = []
        var count = detail.media.pagesCount
        switch detail.media.mediaProfile {
        case "EPUB", "TXT":
            repeat {
                let outline: Outline = try await json(
                    "api/lantai/v1/read/\(card.id)/outline",
                    ["from": String(entries.count + 1), "window": "500"])
                guard !outline.entries.isEmpty, entries.isEmpty || outline.total == count else {
                    throw Failure.invalid
                }
                count = outline.total
                for entry in outline.entries {
                    guard entry.n == entries.count + 1, entry.n <= count, !entry.href.isEmpty else {
                        throw Failure.invalid
                    }
                    entries.append(entry)
                }
            } while entries.count < count
        case "PDF", "DIVINA": break
        default: throw Failure.invalid
        }
        guard count > 0 else {
            throw Failure.invalid
        }
        return Book(card: detail.card, count: count, entries: entries, version: Book.validVersion(detail.fileHash))
    }

    func readerPage(_ book: Book, _ n: Int, store: Store, offline: Bool, width: Int = 2048)
        async throws -> (bytes: Data, cached: Bool) {
        let revision = streams.revision(book.id)
        do {
            let bytes = try await page(book, n, store: store, offline: offline, width: width)
            return (bytes, offline)
        } catch Failure.offline {
            try check(store)
            guard !offline, revision == streams.revision(book.id), try !store.blocked(book),
                  let copy = try store.registered().first(where: { $0.id == book.id }),
                  let version = book.version, !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  copy.version == version, copy.count == book.count,
                  copy.card.profile == book.card.profile, copy.entries.map(\.href) == book.entries.map(\.href),
                  await store.verified(copy) else { throw Failure.offline }
            try check(store)
            guard revision == streams.revision(book.id) else { throw Failure.denied }
            return (try store.read(copy, n), true)
        }
    }

    func page(_ book: Book, _ n: Int, store: Store, offline: Bool, width: Int = 2048) async throws -> Data {
        try check(store)
        guard book.card.safe, book.count > 0, (1...book.count).contains(n) else {
            throw Failure.invalid
        }
        let data: Data
        if offline {
            guard try !store.blocked(book) else { throw Failure.denied }
            return try store.read(book, n)
        }
        let revision = streams.revision(book.id)
        do {
            if book.text {
                data = try await request(
                    "api/lantai/v1/read/\(book.id)/chapter/\(n)",
                    ["images": "inline", "w": "1600", "fmt": "jpeg"])
            } else {
                var options = ["convert": "jpeg", "w": String(width)]
                if book.card.profile == "PDF" { options["contentNegotiation"] = "false" }
                data = try await request("\(book.path)/pages/\(n)", options)
            }
        } catch Failure.denied {
            streams.revoke(book.id)
            try store.put("blocked/" + book.id, true)
            throw Failure.denied
        }
        guard streams.revision(book.id) == revision else { throw CancellationError() }
        try CacheValidation.validate(data, book: book, page: n)
        if try store.blocked(book) { try store.put("blocked/" + book.id, false) }
        return data
    }

    func download(_ book: Book, store: Store, progress: (Int) -> Void) async throws {
        try check(store)
        guard book.card.safe, book.count > 0, book.card.profile != "PDF" else {
            throw Failure.invalid
        }
        if try store.blocked(book) {
            _ = try await page(book, 1, store: store, offline: false)
        }
        let revision = streams.revision(book.id)
        var target = book
        if book.version?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty != false,
            let previous = try store.registered().first(where: { $0.id == book.id })
        {
            target.alternate = previous.alternate != true
        }
        for n in 1...book.count {
            try check()
            if let version = book.version, !version.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, (try? store.read(book, n)) != nil {
                progress(n)
                continue
            }
            let data = try await page(book, n, store: store, offline: false)
            try check()
            guard streams.revision(book.id) == revision else { throw Failure.denied }
            try store.cache(data, book: target, n: n)
            _ = try store.read(target, n)
            progress(n)
        }
        try check()
        guard await store.verified(target) else { throw Failure.storage }
        try check(store)
        guard revision == streams.revision(book.id) else { throw Failure.denied }
        try store.put("downloads", try store.registered().filter { $0.id != book.id } + [target])
    }
}
