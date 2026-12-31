import Foundation

struct CatalogQuery: Equatable {
    var text = ""
    var profile = ""
    var library = ""
    var read = ""
    var readListId = ""
    var serial = ""
    var letter = ""
    var genre = ""
    var region = ""
    var scrape = ""
    var year = ""
    var sort = "metadata.title,asc"
    var size = 32

    func body() throws -> Data {
        var query: [String: Any] = [:]
        var filters: [[String: Any]] = []
        for (key, value) in [("mediaProfile", profile), ("libraryId", library), ("readStatus", read), ("readListId", readListId)]
        where !value.isEmpty {
            filters.append([key: ["operator": "is", "value": value]])
        }
        var group: [String: Any] = [:]
        for (key, value) in [
            ("seriesStatus", serial), ("firstLetter", letter), ("genre", genre), ("scrapeState", scrape),
        ] where !value.isEmpty {
            group[key] = value
        }
        if region == "__none" {
            group["regionUnknown"] = true
        } else if !region.isEmpty {
            group["region"] = region
        }
        if !group.isEmpty { filters.append(["bookSeriesFilter": group]) }
        if !year.isEmpty {
            guard year.range(of: "^[0-9]{4}$", options: .regularExpression) != nil else {
                throw Failure.invalid
            }
            guard let number = Int(year), (2...9998).contains(number) else { throw Failure.invalid }
            // The server compares UTC LocalDate using strict inequalities.
            let before = String(format: "%04d-01-01T00:00:00Z", number + 1)
            let after = String(format: "%04d-12-31T00:00:00Z", number - 1)
            for (op, bound) in [("after", after), ("before", before)] {
                filters.append(["releaseDate": ["operator": op, "dateTime": bound]])
            }
        }
        if !filters.isEmpty { query["condition"] = ["allOf": filters] }
        if !text.isEmpty { query["fullTextSearch"] = text }
        return try JSONSerialization.data(withJSONObject: query)
    }
}

struct Facet: Decodable {
    let value: String
    let count: Int
}

struct Facets: Decodable {
    let genres, regions, years, scrapeStates, statuses: [Facet]
}

struct Letter: Decodable {
    let group: String
    let count: Int
}

struct WantedBooks: Decodable {
    let items: [Detail]
    let total: Int?
}
private struct WantedState: Decodable { let wanted: Bool }

@MainActor
extension Session {
    func search(_ query: CatalogQuery, page: Int) async throws -> Results {
        guard page >= 0, (1...500).contains(query.size), query.sort != "booksCount,desc" else { throw Failure.invalid }
        return try await json(
            "api/v1/books/list",
            ["page": String(page), "size": String(query.size), "readerView": "true", "sort": query.sort],
            method: "POST", body: query.body())
    }

    func wanted(_ card: Card, change: Bool? = nil) async throws -> Bool {
        guard card.safe else { throw Failure.invalid }
        let path = "api/lantai/v1/want-to-read/book/" + card.id
        if let change {
            _ = try await request(
                path, method: change ? "POST" : "DELETE", body: change ? Data("{}".utf8) : nil)
        }
        let result: WantedState = try await json(path)
        if let change, change != result.wanted { throw Failure.uncertain }
        return result.wanted
    }
}

extension Session {
    func seriesPage(_ query: CatalogQuery, page: Int) async throws -> Results {
        guard (1...500).contains(query.size), page >= 0, page <= Int.max / query.size else {
            throw Failure.invalid
        }
        var request = query
        request.size = 500
        let byCount = query.sort == "booksCount,desc"
        if byCount { request.sort = "lastModified,desc" }
        let start = page * query.size
        var keys: [String] = []
        var counts: [String: Int] = [:]
        var seen = Set<String>()
        var selected: [String: [Detail]] = [:]
        var pages = 1
        var index = 0
        while index < pages {
            try check()
            let slice = try await search(request, page: index)
            if index == 0 { pages = slice.totalPages }
            guard pages >= 0, pages == slice.totalPages else { throw Failure.uncertain }
            for item in slice.content {
                guard seen.insert(item.id).inserted else { throw Failure.uncertain }
                let key = item.card.seriesKey
                if counts[key] == nil {
                    if !byCount && keys.count >= start && keys.count - start < query.size {
                        selected[key] = []
                    }
                    keys.append(key)
                }
                counts[key, default: 0] += 1
                selected[key]?.append(item)
            }
            index += 1
        }
        if byCount {
            keys.sort { counts[$0, default: 0] > counts[$1, default: 0] }
        }
        let window = keys.dropFirst(start).prefix(query.size)
        if byCount && !window.isEmpty {
            // Counts are only known after the last page. Keep full metadata for just the requested groups.
            for key in window { selected[key] = [] }
            for i in 0..<pages {
                try check()
                let slice = try await search(request, page: i)
                guard slice.totalPages == pages else { throw Failure.uncertain }
                for item in slice.content {
                    guard seen.remove(item.id) != nil else { throw Failure.uncertain }
                    selected[item.card.seriesKey]?.append(item)
                }
            }
            guard seen.isEmpty, window.allSatisfy({ selected[$0]?.count == counts[$0] })
            else { throw Failure.uncertain }
        }
        return Results(content: window.flatMap { selected[$0] ?? [] },
                       totalPages: (keys.count + query.size - 1) / query.size)
    }
}

extension Card {
    static func resume(_ cards: [Card]) -> Card? {
        let ordered = cards.sorted { ($0.volumeNumber ?? .infinity) < ($1.volumeNumber ?? .infinity) }
        return ordered.first { $0.completed != true && ($0.page ?? 0) > 0 }
            ?? ordered.first { $0.completed != true } ?? ordered.first
    }
}

extension Store {
    func offlineCard(_ book: Book) throws -> Card {
        var card = book.card
        guard let state: ReadingState = try get("progress/" + book.id),
              !state.needsReview(book, store: self), let position = state.current, (1...book.count).contains(position.number),
              !book.text || book.index(position.locator.href ?? "") == position.number else { return card }
        card.page = position.number
        card.pages = book.count
        card.completed = position.number == book.count && (!book.text || position.fraction == 1)
        card.appliedPercent = Int(min(1,max(0,position.locator.locations?.totalProgression ?? 0))*100)
        card.unsynced = state.pending != nil
        card.positionConflict = state.conflict
        card.readDate = position.modified
        return card
    }
}

extension Store {
    func displayingPending(_ home: Home) throws -> Home {
        func overlay(_ card: Card) throws -> Card {
            guard card.safe, let state: ReadingState = try get("progress/" + card.id),
                let point = state.pending, point.number > 0,
                let ratio = point.locator.locations?.totalProgression, (0...1).contains(ratio),
                (try get("blocked/" + card.id) as Bool?) != true
            else { return card }
            var displayed = card
            // Home cards have no edition hash. Only the pending and conflict badges are local.
            displayed.unsynced = true
            displayed.positionConflict = state.conflict
            return displayed
        }
        return try Home(libraries: home.libraries, continueReading: home.continueReading.map(overlay),
                        added: home.added.map(overlay), recentRead: home.recentRead.map(overlay))
    }
}
