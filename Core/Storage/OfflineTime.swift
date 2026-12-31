import Foundation

struct Stats: Decodable {
    struct Day: Decodable {
        let date: String
        let durationMs, pagesRead: Int
    }
    struct Rank: Decodable {
        let bookId, bookName, lastReadAt: String
        let durationMs, pagesRead: Int
    }
    let totalDurationMs: Int?
    let totalPagesRead, bookCount: Int
    var durationText: String {
        guard let totalDurationMs, totalDurationMs >= 0 else { return tr("暂无时长") }
        let seconds = totalDurationMs / 1000
        if seconds < 60 { return tr("# 秒", seconds) }
        let prefix = seconds >= 3600 ? tr("# 小时 ", seconds/3600) : ""
        return prefix + tr("# 分 # 秒", seconds/60%60, seconds%60)
    }
    let days: [Day]
    let books: [Rank]
    var recent: [Rank] {
        Array(books.sorted { $0.lastReadAt > $1.lastReadAt }.prefix(12))
    }
}

struct ReadingSlice: Codable {
    let clientSessionId, bookId, startedAt, endedAt, client: String
    let durationMs, startPage, lastPage, pagesRead: Int
    var rejection: String?
}

private struct Receipt: Decodable {
    struct Rejection: Decodable {
        let clientSessionId, bookId: String?
        let reason: String
    }
    let confirmed: [String]
    let rejected: [Rejection]
}

@MainActor
extension Store {
    func slices() throws -> [ReadingSlice] { try get("time") ?? [] }

    func appendTime(book: Book, start: Date, end: Date, elapsed: Double, first: Int, last: Int,
                    calendar: Calendar = .current) throws {
        guard elapsed > 0, elapsed < 120, end > start,
            abs(end.timeIntervalSince(start) - elapsed) < 1 else { throw Failure.clockAhead }
        var pending = try slices()
        let style = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        var cursor = start
        while cursor < end {
            guard let midnight = calendar.dateInterval(of: .day, for: cursor)?.end, midnight > cursor else {
                throw Failure.invalid
            }
            let stop = min(end, midnight)
            let ms = Int(stop.timeIntervalSince(cursor) * 1000)
            if ms >= 1 {
                pending.append(ReadingSlice(
                    clientSessionId: UUID().uuidString, bookId: book.id,
                    startedAt: cursor.ISO8601Format(style), endedAt: stop.ISO8601Format(style),
                    client: "iOS", durationMs: ms, startPage: first,
                    lastPage: stop == end ? last : first, pagesRead: stop == end ? max(0, last - first) : 0))
            }
            cursor = stop
        }
        try put("time", pending)
    }
}

@MainActor
extension Session {
    func submitTime(_ store: Store) async throws {
        await mutationQueue.acquire()
        defer { mutationQueue.release() }
        try check()
        guard let ticket, ticket.scope == store.scope else { throw Failure.expired }
        struct Batch: Encodable {
            let device: Device
            let sessions: [ReadingSlice]
        }
        let pending = try store.slices()
        guard !pending.isEmpty else { return }
        let device: String = try store.get("timeDevice") ?? ticket.device
        try store.put("timeDevice", device)
        var partial = false
        for start in stride(from: 0, to: pending.count, by: 50) {
            var sessions: [ReadingSlice] = []
            for var slice in pending.dropFirst(start).prefix(50) {
                let blocked: Bool = try store.get("blocked/" + slice.bookId) ?? false
                if blocked {
                    partial = true
                    continue
                }
                slice.rejection = nil
                sessions.append(slice)
            }
            guard !sessions.isEmpty else { continue }
            let batch = Batch(device: Device(id: device, name: "iOS"), sessions: sessions)
            let receipt: Receipt = try await json("api/lantai/v1/reading/sync", method: "POST",
                                                 body: JSONEncoder().encode(batch))
            let sent = Set(batch.sessions.map(\.clientSessionId))
            let accepted = Set(receipt.confirmed)
            guard accepted.isSubset(of: sent), accepted.count == receipt.confirmed.count,
                receipt.rejected.allSatisfy({ item in
                    batch.sessions.contains { $0.clientSessionId == item.clientSessionId && $0.bookId == item.bookId }
                        && !accepted.contains(item.clientSessionId ?? "")
                }) else { throw Failure.uncertain }
            var remaining = try store.slices().filter { !accepted.contains($0.clientSessionId) }
            for rejection in receipt.rejected {
                if let i = remaining.firstIndex(where: { $0.clientSessionId == rejection.clientSessionId }) {
                    remaining[i].rejection = rejection.reason
                }
            }
            try store.put("time", remaining)
            if accepted != sent { partial = true }
        }
        if partial { throw Failure.uncertain }
    }
}
