import Foundation

struct Annotation: Codable, Identifiable {
    var id: String?
    let bookId: String
    let href: String
    let marker: String
    let progression: Double?
    let textHighlight: String
    var note: String
    var textBefore: String?
    var textAfter: String?
    var selection: String?
    var color: String?
    var lastModifiedDate: String?

    var category: String {
        if !note.isEmpty { return tr("笔记") }
        return marker == "BOOKMARK" ? tr("书签") : tr("高亮")
    }

    func location(in book: Book) -> Int? {
        guard book.id == bookId else { return nil }
        if book.text { return book.index(href) }
        guard href.hasPrefix("#page="), let n = Int(href.dropFirst(6)), n > 0, n <= book.count else {
            return nil
        }
        return n
    }

    func same(_ item: Annotation) -> Bool {
        bookId == item.bookId && href == item.href && marker == item.marker
            && (textBefore ?? "") == (item.textBefore ?? "") && (textAfter ?? "") == (item.textAfter ?? "")
            && (color ?? "#FFEB3B").uppercased() == (item.color ?? "#FFEB3B").uppercased()
            && selection == item.selection
            && textHighlight == item.textHighlight && note == item.note
            && (progression == nil) == (item.progression == nil)
            && abs((progression ?? 0) - (item.progression ?? 0)) < 0.00001
    }
}

@MainActor
extension Store {
    func uncertain(_ book: Book) throws -> [Annotation] { try get("uncertain/" + book.id) ?? [] }

    func drafts(_ book: Book) throws -> [Annotation] {
        let pending = try uncertain(book)
        let items: [Annotation] = try get("drafts/" + book.id) ?? []
        return items.filter { !pending.contains(where: $0.same) }
    }

    func keep(_ draft: Annotation, book: Book) throws {
        var items: [Annotation] = try get("drafts/" + book.id) ?? []
        if !items.contains(where: draft.same) {
            items.append(draft)
        }
        try put("drafts/" + book.id, items)
    }

    func confirm(_ draft: Annotation, book: Book) throws {
        let items: [Annotation] = try get("drafts/" + book.id) ?? []
        try put("drafts/" + book.id, items.filter { !draft.same($0) })
        try put("uncertain/" + book.id, try uncertain(book).filter { !draft.same($0) })
    }
}

@MainActor
extension Session {
    func notes(_ book: Book) async throws -> [Annotation] {
        let items: [Annotation] = try await json("api/lantai/v1/annotations", ["bookId": book.id])
        guard
            items.allSatisfy({
                $0.bookId == book.id
                    && $0.id?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            })
        else {
            throw Failure.invalid
        }
        return items
    }

    func recheck(_ draft: Annotation, book: Book, store: Store) async throws -> Annotation {
        try check(store)
        guard draft.bookId == book.id else { throw Failure.invalid }
        let items = try await notes(book)
        let expected = try store.uncertain(book).first(where: draft.same)?.id ?? draft.id
        let matches = items.filter { draft.same($0) && (expected == nil || $0.id == expected) }
        guard matches.count == 1, let saved = matches.first else { throw Failure.uncertain }
        try store.confirm(draft, book: book)
        return saved
    }

    func create(_ draft: Annotation, book: Book, store: Store) async throws -> Annotation {
        try check(store)
        guard draft.bookId == book.id, !draft.href.isEmpty, draft.id == nil else { throw Failure.invalid }
        guard try !store.blocked(book) else { throw Failure.denied }
        await mutationQueue.acquire()
        defer { mutationQueue.release() }
        try check()
        if try store.uncertain(book).contains(where: draft.same) {
            return try await recheck(draft, book: book, store: store)
        }
        let previous: [Annotation]
        do {
            previous = try await notes(book)
        } catch {
            try store.keep(draft, book: book)
            throw error
        }
        var attempts = try store.uncertain(book)
        guard !attempts.contains(where: draft.same) else { throw Failure.uncertain }
        let existing = previous.filter(draft.same)
        if let saved = existing.first {
            guard existing.count == 1 else { throw Failure.uncertain }
            try store.confirm(draft, book: book)
            return saved
        }
        if draft.marker == "BOOKMARK",
            (previous + attempts).contains(where: { $0.marker == draft.marker && $0.href == draft.href })
        {
            throw Failure.duplicate
        }
        try store.keep(draft, book: book)
        guard try !store.blocked(book) else { throw Failure.denied }
        let key = "uncertain/" + book.id
        attempts.append(draft)
        try store.put(key, attempts)
        do {
            let created: Annotation = try await json(
                "api/lantai/v1/annotations", method: "POST", body: JSONEncoder().encode(draft))
            guard created.same(draft),
                created.id?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            else { throw Failure.uncertain }
            var latest = try store.uncertain(book)
            if let i = latest.firstIndex(where: draft.same) {
                latest[i] = created
                try store.put(key, latest)
            }
        } catch Failure.offline {
            // The server may have committed before the response was lost.
        } catch {
            if let failure = error as? Failure, failure == .denied || failure == .http(400) {
                let latest = try store.uncertain(book)
                try store.put(key, latest.filter { !draft.same($0) })
            }
            throw error
        }
        return try await recheck(draft, book: book, store: store)
    }
}

struct NoteChange: Codable {
    let original: Annotation
    let note: String?
    var attempted = false
}

extension Store {
    func stage(_ change: NoteChange, for book: Book) throws {
        guard change.original.bookId == book.id, try self.change(book) == nil,
            try !blocked(book) else { throw Failure.uncertain }
        try put("change/" + book.id, [change])
    }

    func change(_ book: Book) throws -> NoteChange? {
        let list: [NoteChange] = try get("change/" + book.id) ?? []
        return list.first
    }
}

extension Session {
    func changeNote(_ change: NoteChange, book: Book, store: Store) async throws -> [Annotation] {
        await mutationQueue.acquire()
        defer { mutationQueue.release() }
        try check()
        guard ticket?.scope == store.scope, change.original.bookId == book.id,
            let id = change.original.id, safeIdentifier(id), try !store.blocked(book)
        else { throw Failure.denied }
        let key = "change/" + book.id
        let existing = try store.change(book)
        if let existing {
            guard existing.original.id == id, existing.note == change.note else { throw Failure.uncertain }
        }
        var intent = existing ?? change
        let revision = streams.revision(book.id)
        try store.put(key, [intent])
        func confirmed(_ values: [Annotation]) -> Bool {
            let matched = values.filter { $0.id == id }
            guard let note = intent.note else { return matched.isEmpty }
            var updated = intent.original
            updated.note = note
            return matched.count == 1 && updated.same(matched[0])
        }
        var values = try await notes(book)
        if !confirmed(values) {
            let matches = values.filter { $0.id == id }
            guard !intent.attempted, matches.count == 1, matches[0].same(intent.original),
                matches[0].lastModifiedDate == intent.original.lastModifiedDate,
                revision == streams.revision(book.id), try !store.blocked(book) else { throw Failure.uncertain }
            intent.attempted = true
            try store.put(key, [intent])
            do {
                let data = try intent.note.map { try JSONEncoder().encode(["note": $0]) }
                _ = try await request("api/lantai/v1/annotations/" + id,
                                      method: data == nil ? "DELETE" : "PATCH", body: data)
            } catch Failure.offline {
                // The remote mutation may already have happened.
            } catch {
                if let failure = error as? Failure, failure == .denied || failure == .http(400) {
                    intent.attempted = false
                    try store.put(key, [intent])
                }
                throw error
            }
            values = try await notes(book)
        }
        guard confirmed(values), revision == streams.revision(book.id), try !store.blocked(book) else {
            throw Failure.uncertain
        }
        try store.put(key, [NoteChange]())
        return values
    }
}

extension Store {
    func preservedChanges(_ book: Book) throws -> [NoteChange] {
        try get("preserved/" + book.id) ?? []
    }

    func resolveUnsent(_ item: NoteChange, book: Book, keep: Bool) throws {
        guard !item.attempted, let current = try change(book), !current.attempted,
              current.original.bookId == book.id, current.original.id == item.original.id,
              current.original.same(item.original), current.note == item.note, try !blocked(book)
        else { throw Failure.uncertain }
        if keep {
            try put("preserved/" + book.id, preservedChanges(book) + [current])
        }
        try put("change/" + book.id, [NoteChange]())
    }
}

extension Annotation {
    static let palette = ["#C9A24B", "#B0402C", "#46523F", "#2F5D8A", "#7B4F6B", "#E3C377"]
}

struct SelectionBounds: Equatable {
    let top: Double
    let bottom: Double
    var anchor: Double? = nil

    func center(in viewport: Double, height: Double, clearance: Double = 16) -> Double {
        let roomAbove = top * viewport
        let roomBelow = (1 - bottom) * viewport
        let above = roomAbove - clearance - height / 2
        let below = bottom * viewport + clearance + height / 2
        let useAbove = roomAbove >= height + clearance || (roomBelow < height + clearance && roomAbove > roomBelow)
        let proposed = useAbove ? above : below
        return min(max(height / 2, proposed), max(height / 2, viewport - height / 2))
    }
}

struct RecentAnnotation: Identifiable {
    let book: Book
    let note: Annotation
    var id: String { book.id + "/" + (note.id ?? "") }
    var chapter: Int? { note.location(in: book) }
}

extension Session {
    func recentAnnotations(_ store: Store) async throws -> (items: [RecentAnnotation], failures: Int, removed: [String]) {
        try check(store)
        let stats: Stats = try await json("api/lantai/v1/reading/stats")
        var items: [RecentAnnotation] = []
        var failures = 0
        var removed = [String]()
        for rank in stats.recent {
            try check(store)
            do {
                let card = Card(id: rank.bookId, title: rank.bookName, profile: "", page: nil)
                let book: Book
                do {
                    book = try await open(card)
                } catch Failure.http(404) {
                    removed.append(rank.bookName)
                    continue
                }
                guard try !store.blocked(book) else { throw Failure.denied }
                let values = try await notes(book)
                try check(store)
                guard try !store.blocked(book) else { throw Failure.denied }
                items += values.map { RecentAnnotation(book: book, note: $0) }
            } catch {
                try check(store)
                failures += 1
            }
        }
        return (items, failures, removed)
    }
}
