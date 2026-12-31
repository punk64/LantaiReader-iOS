import Foundation
import Observation

enum DownloadPolicy {
    @TaskLocal static var wifiOnly = false
}

struct Transfer: Codable, Identifiable {
    enum Phase: String, Codable, CaseIterable {
        case waiting = "等待"
        case running = "缓存中"
        case paused = "暂停"
        case failed = "失败"
        case done = "完成"
    }
    var book: Book
    var phase = Phase.waiting
    var completed = 0
    var waitingForWiFi: Bool?
    var bytes: Int?
    var problem = ""
    var id: String { book.id }
}

@MainActor @Observable
final class Transfers {
    private let store: Store
    private let session: Session
    private var requiresWiFi = false
    private var hasWiFi = false
    private var suspended = false
    private var resumeOnReturn = Set<String>()

    func setForeground(_ visible: Bool) {
        guard suspended == visible else { return }
        suspended = !visible
        var next = jobs
        if suspended {
            for i in next.indices where [.waiting, .running].contains(next[i].phase) {
                resumeOnReturn.insert(next[i].id)
                next[i].phase = .paused
            }
            worker?.cancel()
        } else {
            for i in next.indices where resumeOnReturn.contains(next[i].id) && next[i].phase == .paused {
                next[i].phase = .waiting
            }
            resumeOnReturn.removeAll()
        }
        do {
            try commit(next)
            if visible { schedule() }
        } catch { self.error = Failure.storage.localizedDescription }
    }

    func removeMissing(_ book: Book, detected: Set<String>) async throws {
        try session.check(store)
        guard detected.contains(book.id), book.card.safe else { throw Failure.invalid }
        let confirmed = try await session.missing([book.id])
        try session.check(store)
        guard confirmed == [book.id], active != book.id,
            !jobs.contains(where: { $0.id == book.id && $0.phase == .waiting }),
            let current = try store.registered().first(where: { $0.id == book.id }),
            current.version == book.version, current.alternate == book.alternate,
            current.count == book.count else { throw Failure.uncertain }
        try remove(book.id)
    }

    func network(wifiOnly: Bool, available: Bool) {
        let changed = requiresWiFi != wifiOnly
        requiresWiFi = wifiOnly
        hasWiFi = available
        if wifiOnly && (!available || changed && active != nil) {
            do { try pause(network: true) } catch { self.error = error.localizedDescription }
        }
        if !wifiOnly || available {
            var next = jobs
            for index in next.indices where next[index].waitingForWiFi == true {
                next[index].phase = .waiting
                next[index].waitingForWiFi = nil
            }
            if jobs.contains(where: { $0.waitingForWiFi == true }) {
                do { try commit(next) } catch {
                    self.error = error.localizedDescription
                    return
                }
            }
            schedule()
        }
    }

    private var worker: Task<Void, Never>?
    private var active: String?
    private(set) var jobs: [Transfer] = []
    var error = ""

    init(store: Store, session: Session) {
        self.store = store
        self.session = session
        do {
            var restored: [Transfer] = try store.get("transfers") ?? []
            let needsPause = restored.contains {
                $0.waitingForWiFi == true || [.running, .waiting].contains($0.phase)
            }
            for index in restored.indices {
                if [.running, .waiting].contains(restored[index].phase) {
                    restored[index].phase = .paused
                }
                // Reconnection eligibility belongs to the live queue only.
                restored[index].waitingForWiFi = nil
            }
            jobs = restored
            if needsPause { try commit(restored) }
        } catch { self.error = Failure.storage.localizedDescription }
    }

    func verifyFinished() async {
        for saved in jobs where saved.phase == .done {
            let valid = await store.verified(saved.book)
            guard !Task.isCancelled, session.ticket != nil else { return }
            guard !valid, let index = jobs.firstIndex(where: { $0.id == saved.id }),
                jobs[index].phase == .done, jobs[index].book.version == saved.book.version,
                jobs[index].book.alternate == saved.book.alternate else { continue }
            jobs[index].phase = .failed
            jobs[index].problem = tr("副本不可用")
        }
    }

    private func commit(_ next: [Transfer]) throws {
        try session.check(store)
        try store.put("transfers", next)
        jobs = next
    }

    func enqueue(_ book: Book) throws {
        guard error.isEmpty else { throw Failure.storage }
        guard book.card.safe, book.card.profile != "PDF", book.count > 0 else { throw Failure.invalid }
        guard !jobs.contains(where: { $0.id == book.id && [.running, .waiting].contains($0.phase) })
        else { return }
        try commit(jobs.filter { $0.id != book.id } + [Transfer(book: book)])
        schedule()
    }

    func pause(_ id: String? = nil, network: Bool = false) throws {
        if !network {
            if let id { resumeOnReturn.remove(id) } else { resumeOnReturn.removeAll() }
        }
        var next = jobs
        for index in jobs.indices where id == nil || id == jobs[index].id {
            if [.waiting, .running].contains(jobs[index].phase) {
                next[index].phase = .paused
                next[index].waitingForWiFi = network
            } else if !network {
                next[index].waitingForWiFi = nil
            }
        }
        try commit(next)
        if id == nil || active == id { worker?.cancel() }
    }

    func clearFinished() throws {
        try commit(jobs.filter { ![.done, .failed].contains($0.phase) })
    }

    func remove(_ id: String) throws {
        try pause(id)
        try store.removePages(id)
        try commit(jobs.filter { $0.id != id })
    }

    private func schedule() {
        guard !suspended else { return }
        if requiresWiFi && !hasWiFi {
            if jobs.contains(where: { $0.phase == .waiting }) {
                do { try pause(network: true) } catch { self.error = error.localizedDescription }
            }
            return
        }
        guard worker == nil, let job = jobs.first(where: { $0.phase == .waiting }) else { return }
        active = job.id
        worker = Task {
            defer {
                active = nil
                worker = nil
                if session.ticket != nil && error.isEmpty { schedule() }
            }
            do {
                try Task.checkCancellation()
                try await DownloadPolicy.$wifiOnly.withValue(requiresWiFi) {
                    try update(job.id, .running)
                    let fresh = try await session.open(job.book.card)
                    try session.check()
                    try update(job.id, .running, book: fresh)
                    try await session.download(fresh, store: store) { n in
                        if let index = jobs.firstIndex(where: { $0.id == job.id }) {
                            jobs[index].completed = n
                        }
                    }
                    let copy = try store.registered().first { $0.id == job.id }
                    try update(job.id, .done, book: copy)
                }
            } catch {
                guard !Task.isCancelled, session.ticket != nil else { return }
                do { try update(job.id, .failed, problem: error.localizedDescription) } catch {
                    self.error = Failure.storage.localizedDescription
                }
            }
        }
    }

    private func update(
        _ id: String, _ phase: Transfer.Phase, book: Book? = nil, problem: String = ""
    ) throws {
        guard let index = jobs.firstIndex(where: { $0.id == id }) else { throw CancellationError() }
        var next = jobs
        next[index].phase = phase
        next[index].problem = problem
        if let book {
            next[index].book = book
            if phase == .done {
                next[index].bytes = try store.registeredSize(book)
            }
        }
        try commit(next)
    }
}

extension Session {
    func missing(_ ids: [String]) async throws -> Set<String> {
        struct Result: Decodable { let missing: [String] }
        var missing = Set<String>()
        for start in stride(from: 0, to: ids.count, by: 50) {
            let chunk = Array(ids.dropFirst(start).prefix(50))
            let value: Result = try await json(
                "api/lantai/v1/app/books/existence", method: "POST",
                body: JSONEncoder().encode(["ids": chunk]))
            guard Set(value.missing).isSubset(of: chunk) else { throw Failure.invalid }
            missing.formUnion(value.missing)
        }
        return missing
    }
}

struct MissingReading: Identifiable, Equatable {
    let id, title: String
    let sessions: Int
    let position, downloaded: Bool
}

extension Session {
    func missingReadings(_ store: Store) async throws -> [MissingReading] {
        try check(store)
        let pending = Set(try store.pendingIDs())
        let slices = Dictionary(grouping: try store.slices(), by: \.bookId)
        let copies = try store.registered()
        let keys = pending.union(slices.keys).union(copies.map(\.id))
        let absent = try await missing(keys.sorted())
        try check(store)
        return absent.sorted().map { id in
            let copy = copies.first { $0.id == id }
            return MissingReading(id: id, title: copy?.card.title ?? id,
                                  sessions: slices[id]?.count ?? 0,
                                  position: pending.contains(id), downloaded: copy != nil)
        }
    }
}
