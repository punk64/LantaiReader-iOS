import Foundation

// Serialize the last progress write, stop and next open within one authenticated session.
@MainActor
final class ReadingQueue {
    private var locked = false
    private var waiting: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if locked {
            await withCheckedContinuation { waiting.append($0) }
        } else {
            locked = true
        }
    }

    func release() {
        if waiting.isEmpty { locked = false } else { waiting.removeFirst().resume() }
    }
}

private struct Snapshot: Decodable {
    let id, bookId: String
    let active: Bool
}

struct Capabilities: Decodable {
    let apiVersion: Int
    let heartbeat: Bool
}

@MainActor
extension Session {
    func checkBeats(_ store: Store) async throws -> Int {
        try check(store)
        let pending = try store.pendingBeats()
        let active: [Snapshot] = try await json("api/lantai/v1/reading/active")
        try check(store)
        return active.filter { $0.active && pending[$0.bookId] != nil }.count
    }

    func checkStops(_ store: Store) async throws -> Int {
        guard ticket?.scope == store.scope else { throw Failure.expired }
        let pending: [String: String] = try store.get("unconfirmedStops") ?? [:]
        let active: [Snapshot] = try await json("api/lantai/v1/reading/active")
        return active.filter { $0.active && pending[$0.id] == $0.bookId }.count
    }

    func capabilities() async throws -> Bool {
        let app: Capabilities = try await json("api/lantai/v1/app/capabilities")
        let reading: Capabilities = try await json("api/lantai/v1/reading/capabilities")
        guard app.apiVersion >= 1, reading.apiVersion >= 1 else {
            throw Failure.invalid
        }
        return app.heartbeat && reading.heartbeat
    }

    @discardableResult
    func activity(book: Book, page: Int?, privateReading: Bool) async throws -> String? {
        guard !privateReading, let ticket else {
            return nil
        }
        var payload: [String: Any] = ["bookId": book.id, "deviceId": ticket.device]
        let method: String
        if let page {
            guard (1...book.count).contains(page) else { throw Failure.invalid }
            method = "heartbeat"
            payload["page"] = page
            payload["client"] = "iOS"
            payload["deviceName"] = "iOS"
        } else {
            method = "stop"
        }
        let bytes = try await request(
            "api/lantai/v1/reading/" + method, method: "POST",
            body: JSONSerialization.data(withJSONObject: payload))
        guard let snapshot = try? JSONDecoder().decode(Snapshot.self, from: bytes),
            !snapshot.id.isEmpty, snapshot.bookId == book.id, snapshot.active == (page != nil)
        else { throw Failure.uncertain }
        return snapshot.id
    }
}

struct PlaybackPolicy {
    private(set) var resumeAfterInterruption = false
    private(set) var deadline: Date?

    mutating func setSleep(minutes: Int, now: Date = Date()) {
        deadline = minutes > 0 ? now.addingTimeInterval(Double(minutes) * 60) : nil
    }

    func mayContinue(at date: Date = Date()) -> Bool {
        guard let deadline else {
            return true
        }
        return deadline > date
    }

    mutating func interrupted(wasPlaying: Bool) { resumeAfterInterruption = wasPlaying }

    mutating func resume(allowed: Bool, now: Date = Date()) -> Bool {
        defer { resumeAfterInterruption = false }
        return allowed && resumeAfterInterruption && mayContinue(at: now)
    }
}

@MainActor
final class ReadingClock {
    let sync: ProgressSync
    private var confirmed: String?
    private var lastPage = 1
    private var uncertain = false
    private var epoch = UUID()
    private var reporting = true

    func disableReporting() {
        reporting = false
        epoch = UUID()
    }

    init(sync: ProgressSync) { self.sync = sync }

    func beat(_ page: Int) async throws {
        let token = epoch
        let session = sync.session
        await session.readingQueue.acquire()
        defer { session.readingQueue.release() }
        try session.check(sync.store)
        guard reporting, epoch == token else { throw CancellationError() }
        // A disappearing SwiftUI task must still learn whether its in-flight beat succeeded.
        guard try !sync.store.blocked(sync.book), let device = session.ticket?.device else {
            throw Failure.uncertain
        }
        // active lacks the device key. Only a fresh beat for this user/device/book can establish ownership.
        try sync.store.markBeat(sync.book.id, device: device, pending: true)
        lastPage = page
        uncertain = true
        confirmed = try await Task {
            try await session.activity(book: sync.book, page: page, privateReading: false)
        }.value
        try session.check(sync.store)
        try sync.store.markBeat(sync.book.id, device: device, pending: false)
        uncertain = false
    }

    func finish(flush: Bool, allowTail: Bool = true, exitLease: UUID? = nil) async throws {
        epoch = UUID()
        let permit = sync.permission
        let session = sync.session
        await session.readingQueue.acquire()
        defer { session.readingQueue.release() }
        try session.check(sync.store)
        var failure: Error? = uncertain ? Failure.uncertain : nil
        let current = confirmed
        confirmed = nil
        var canStop = false
        if let current {
            var pending: [String: String] = try sync.store.get("unconfirmedStops") ?? [:]
            pending[current] = sync.book.id
            try sync.store.put("unconfirmedStops", pending)
        }
        // stop closes without advancing duration. Reconfirm the exact live key before stopping.
        if reporting, allowTail, let current, !uncertain, try !sync.store.blocked(sync.book) {
            do {
                let tail = try await session.activity(book: sync.book, page: lastPage, privateReading: false)
                guard tail == current else { throw Failure.uncertain }
                canStop = true
            } catch { failure = error }
        }
        uncertain = false
        if current == nil { failure = nil }
        if flush && permit.valid && (exitLease == nil || session.foreground == exitLease) {
            do {
                if try sync.state().pending != nil { _ = try await sync.reconcile(exitLease: exitLease) }
            } catch { failure = error }
        }
        if reporting, canStop, let confirmed = current {
            guard try !sync.store.blocked(sync.book) else { throw Failure.denied }
            let stopped = try await session.activity(book: sync.book, page: nil, privateReading: false)
            guard stopped == confirmed else { throw Failure.uncertain }
            var pending: [String: String] = try sync.store.get("unconfirmedStops") ?? [:]
            pending.removeValue(forKey: confirmed)
            try sync.store.put("unconfirmedStops", pending)
        }
        if let failure { throw failure }
    }
}

struct PlaybackRun {
    enum Action: Equatable { case ignore, stop, advance, finishBook }
    private(set) var id = UUID()
    private var selection = false
    var isSelection: Bool { selection }
    private var finished = true

    mutating func start(selection: Bool) -> UUID {
        id = UUID()
        self.selection = selection
        finished = false
        return id
    }

    mutating func cancel() {
        id = UUID()
        finished = true
    }

    mutating func complete(_ token: UUID, atEnd: Bool) -> Action {
        guard token == id, !finished else { return .ignore }
        finished = true
        if selection { return .stop }
        return atEnd ? .finishBook : .advance
    }
}
