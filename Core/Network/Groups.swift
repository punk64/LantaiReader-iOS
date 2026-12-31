import Foundation

enum GroupKind: String, CaseIterable {
    case collections, readlists

    var title: String { self == .collections ? tr("合集") : tr("书单") }
    var path: String { "api/v1/" + rawValue }
    var field: String { self == .collections ? "seriesIds" : "bookIds" }
}

struct LibraryGroup: Decodable, Identifiable, Equatable {
    let id, name: String
    let filtered: Bool
    var ordered: Bool?
    let seriesIds, bookIds: [String]?
    let lastModifiedDate: String

    func members(_ kind: GroupKind) throws -> [String] {
        guard let values = kind == .collections ? seriesIds : bookIds else { throw Failure.invalid }
        return values
    }
}

struct BookSeries: Decodable, Identifiable {
    struct Metadata: Decodable { let title, summary: String }
    let id: String
    let metadata: Metadata
    let booksCount: Int
    let booksReadCount, booksInProgressCount, booksUnreadCount: Int?

    var counts: (read: Int, active: Int, unread: Int)? {
        guard booksCount >= 0, let read = booksReadCount, let active = booksInProgressCount,
            let unread = booksUnreadCount, (0...booksCount).contains(read),
            (0...(booksCount - read)).contains(active), unread == booksCount - read - active
        else { return nil }
        return (read, active, unread)
    }
}

struct LibraryPage<T: Decodable>: Decodable {
    let content: [T]
    let totalPages: Int
}

func safeIdentifier(_ value: String) -> Bool {
    value.range(of: #"^[A-Za-z0-9_-]+\z"#, options: .regularExpression) != nil
}

private struct GroupWrite: Codable {
    let title: String
    let previousVersion: String?
    let ordered: Bool?
    let expected: [String]
    var id: String?

    func matches(_ group: LibraryGroup, kind: GroupKind) throws -> Bool {
        guard !group.filtered, group.name == title, id == nil || id == group.id,
            ordered == nil || group.ordered == ordered,
            !group.lastModifiedDate.isEmpty, group.lastModifiedDate != previousVersion else { return false }
        return try group.members(kind) == expected
    }
}

@MainActor
extension Session {
    var canManageGroups: Bool { ticket?.user.roles.contains("ADMIN") == true }

    func groups(_ kind: GroupKind) async throws -> [LibraryGroup] {
        let response: LibraryPage<LibraryGroup> = try await json(kind.path, ["unpaged": "true", "sort": "name,asc"])
        guard response.totalPages <= 1, response.content.allSatisfy({ safeIdentifier($0.id) })
        else { throw Failure.invalid }
        return response.content
    }

    func addMember(_ member: String, kind: GroupKind, to original: LibraryGroup?, name: String,
                   store: Store) async throws -> LibraryGroup {
        guard canManageGroups, ticket?.scope == store.scope else { throw Failure.denied }
        let title = original?.name ?? name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, safeIdentifier(member) else { throw Failure.invalid }
        await mutationQueue.acquire()
        defer { mutationQueue.release() }
        try check()
        let key = "group/" + kind.rawValue + "/" + (original.map { "id/" + $0.id } ?? "name/" + title)
        let legacy: String? = try store.get(key)
        guard legacy?.isEmpty != false else { throw Failure.uncertain }
        let writeKey = key + "/intent"
        let pending: [GroupWrite] = try store.get(writeKey) ?? []
        let all = try await groups(kind)
        let candidates = all.filter { group in
            if let original { return group.id == original.id }
            return group.name == title
        }
        if let intent = pending.first {
            guard candidates.count == 1, let entry = candidates.first,
                try intent.matches(entry, kind: kind) else { throw Failure.uncertain }
            try store.put(writeKey, [GroupWrite]())
            guard intent.expected.last == member else { throw Failure.uncertain }
            return entry
        }
        let expected: [String]
        var payload: [String: Any] = [:]
        if let original {
            guard candidates == [original], !original.filtered else { throw Failure.uncertain }
            let members = try original.members(kind)
            guard !members.contains(member) else { throw Failure.duplicate }
            expected = members + [member]
        } else {
            guard candidates.isEmpty else { throw Failure.duplicate }
            expected = [member]
            payload["name"] = title
            payload["ordered"] = kind == .readlists
        }
        payload[kind.field] = expected
        let data = try JSONSerialization.data(withJSONObject: payload)
        var intent = GroupWrite(title: title, previousVersion: original?.lastModifiedDate,
                                ordered: original?.ordered, expected: expected, id: original?.id)
        try store.put(writeKey, [intent])
        var id = original?.id
        do {
            if let original {
                _ = try await request(kind.path + "/" + original.id, method: "PATCH", body: data)
            } else {
                let created: LibraryGroup = try await json(kind.path, method: "POST", body: data)
                guard created.name == title, safeIdentifier(created.id) else { throw Failure.uncertain }
                id = created.id
                intent.id = id
                try store.put(writeKey, [intent])
            }
        } catch Failure.offline {
            // Only re-read after a lost response.
        } catch {
            if let failure = error as? Failure, failure == .denied || failure == .http(400) {
                try store.put(writeKey, [GroupWrite]())
            }
            throw error
        }
        let matches = try await groups(kind).filter { $0.name == title && (id == nil || $0.id == id) }
        guard matches.count == 1, let saved = matches.first, !saved.filtered,
            try intent.matches(saved, kind: kind) else { throw Failure.uncertain }
        try store.put(writeKey, [GroupWrite]())
        return saved
    }
}

struct ReadListWindow {
    let token = UUID()
    let revision: String
    let members: [String]
    var total: Int?
    var visits: [Int: [Int]] = [:]

    mutating func verify(page: Int, ids: [String], totalPages: Int) throws {
        guard totalPages <= members.count, (totalPages == 0 && page == 0 && ids.isEmpty)
            || ((0..<max(0, totalPages)).contains(page) && !ids.isEmpty) else {
            throw Failure.uncertain
        }
        if let total, total != totalPages { throw Failure.uncertain }
        var ranks: [String: Int] = [:]
        for (index, id) in members.enumerated() {
            guard ranks.updateValue(index, forKey: id) == nil else { throw Failure.uncertain }
        }
        let ordered = try ids.map { id in
            guard let rank = ranks[id] else { throw Failure.uncertain }
            return rank
        }
        guard ordered == ordered.sorted(), Set(ordered).count == ordered.count else {
            throw Failure.uncertain
        }
        for (earlierPage, visited) in visits {
            if earlierPage == page {
                guard visited == ordered else { throw Failure.uncertain }
            } else if let first = ordered.first, let last = ordered.last,
                      let low = visited.first, let high = visited.last {
                guard earlierPage < page ? high < first : last < low else { throw Failure.uncertain }
            }
        }
        total = totalPages
        visits[page] = ordered
    }
}

extension Session {
    func readListPage(_ group: LibraryGroup, page: Int) async throws -> Results {
        guard safeIdentifier(group.id), page >= 0 else { throw Failure.invalid }
        if group.ordered == true {
            let members = try group.members(.readlists)
            if group.filtered && filteredLists[group.id]?.revision != group.lastModifiedDate {
                filteredLists[group.id] = ReadListWindow(revision: group.lastModifiedDate, members: members)
            } else if !group.filtered {
                filteredLists.removeValue(forKey: group.id)
            }
            let token = filteredLists[group.id]?.token
            let response: Results = try await json(
                "api/v1/readlists/" + group.id + "/books", ["page": String(page), "size": "60"])
            let ids = response.content.map(\.id)
            guard ids.count <= 60, Set(ids).count == ids.count, page <= Int.max / 60 else {
                throw Failure.uncertain
            }
            guard (response.totalPages == 0 && ids.isEmpty && page == 0)
                || (response.totalPages > 0 && page < response.totalPages) else {
                throw Failure.uncertain
            }
            if !group.filtered {
                let expected = Array(members.dropFirst(page * 60).prefix(60))
                let pages = (members.count + 59) / 60
                guard response.totalPages == pages, expected == ids,
                    Set(members).count == members.count else { throw Failure.uncertain }
            } else {
                guard var current = filteredLists[group.id], current.token == token,
                    current.members == members else { throw Failure.uncertain }
                try current.verify(page: page, ids: ids, totalPages: response.totalPages)
                filteredLists[group.id] = current
            }
            return response
        }
        return try await search(CatalogQuery(readListId: group.id, sort: "metadata.title,asc", size: 60), page: page)
    }
}
