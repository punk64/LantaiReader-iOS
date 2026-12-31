import Foundation

struct Device: Codable, Equatable {
    let id, name: String
}

struct Locations: Codable, Equatable {
    let position: Int?
    let progression, totalProgression: Double?
}

struct LocatorText: Codable, Equatable {
    let before, highlight, after: String?

    static func capture(_ text: String, offset: Int?) -> Self? {
        guard let offset, (0..<text.utf16.count).contains(offset),
            let index = String.Index(text.utf16.index(text.utf16.startIndex, offsetBy: offset), within: text)
        else { return nil }
        let quotation = text[index...].prefix(24)
        guard !quotation.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return Self(before: String(text[..<index].suffix(16)), highlight: String(quotation),
                    after: String(text[quotation.endIndex...].prefix(16)))
    }

    // v0.8.10 omits empty context strings. Whitespace and the quotation itself are significant.
    var wireValue: Self {
        Self(before: before == "" ? nil : before, highlight: highlight, after: after == "" ? nil : after)
    }

    var script: String {
        guard let highlight, !highlight.isEmpty, highlight.utf16.count <= 512,
            (before?.utf16.count ?? 0) <= 512, (after?.utf16.count ?? 0) <= 512,
            let bytes = try? JSONEncoder().encode(self) else { return "null" }
        return "JSON.parse(new TextDecoder().decode(Uint8Array.from(atob('\(bytes.base64EncodedString())'),c=>c.charCodeAt(0))))"
    }
}

struct Locator: Codable, Equatable {
    let href, type: String?
    var locations: Locations?
    var text: LocatorText?
}

struct Position: Codable, Equatable {
    let modified: String
    let device: Device
    var locator: Locator
    var legacy: Bool?
    var number: Int { locator.locations?.position ?? 0 }
    var fraction: Double { locator.locations?.progression ?? 0 }

    func matches(_ other: Position?) -> Bool {
        guard let other, let here = locator.locations, let there = other.locator.locations else {
            return false
        }
        // R2Locator.Location stores both fractions as Float, not an epsilon around the displayed percent.
        return here.position == there.position && locator.href == other.locator.href
            && locator.type == other.locator.type && locator.text?.wireValue == other.locator.text?.wireValue
            && here.progression.map(Float.init) == there.progression.map(Float.init)
            && here.totalProgression.map(Float.init) == there.totalProgression.map(Float.init)
    }

    private var wireTimestamp: String {
        guard modified.hasSuffix("Z"), modified.contains(".") else { return modified }
        var value = modified.dropLast()
        while value.last == "0" {
            value = value.dropLast()
        }
        if value.last == "." {
            value = value.dropLast()
        }
        return value + "Z"
    }

    func confirms(_ other: Position?) -> Bool {
        guard let other, !device.id.isEmpty, device == other.device, legacy == other.legacy,
              wireTimestamp == other.wireTimestamp else { return false }
        return matches(other)
    }
}

enum PageReview: String, Codable {
    case unresolved, differentEdition, unverifiedPending
}

fileprivate struct PageEdition: Codable, Equatable {
    let scope, bookID, profile: String?
    let version: String?
    let count: Int?

    @MainActor init(_ book: Book, store: Store) {
        scope = store.scope
        bookID = book.id
        profile = book.card.profile
        version = book.editionVersion
        count = book.count
    }

    func verifies(_ edition: Self?) -> Bool {
        version?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false && self == edition
    }
}

private struct PreservedPage: Codable {
    let attempt: Position
    let edition: PageEdition?
    let pending: Position?
    var pendingEdition: PageEdition?
}

struct PageHistory {
    let position: Position
    let version: String?
    let count: Int?
}

struct ReadingState: Codable, Equatable {
    fileprivate var pendingEdition: PageEdition?
    fileprivate var baseEdition: PageEdition?
    fileprivate var pendingIntent: UUID?
    fileprivate var unversionedSession: UUID?
    var pageReview: PageReview?
    var expectedForWrite: Position?
    var expectsEmpty: Bool?
    var base: Position?
    var pending: Position?
    var remote: Position?
    var conflict = false
    var recovered: Position?
    var current: Position? {
        if pageReview == .unverifiedPending || pageReview == .differentEdition {
            return nil
        }
        return pending ?? recovered ?? base
    }

    @MainActor func needsReview(_ book: Book, store: Store, sessionID: UUID? = nil) -> Bool {
        if book.text, pending != nil, pendingEdition == nil {
            return book.editionVersion != nil || unversionedSession == nil || unversionedSession != sessionID
        }
        if book.text, let pendingEdition, ["TXT", "EPUB"].contains(pendingEdition.profile ?? "") {
            return !PageEdition(book, store: store).verifies(pendingEdition)
        }
        guard let point = pending ?? recovered,
              !book.text || pendingEdition != nil || point.locator.href?.hasPrefix("#page=") == true else {
            return false
        }
        return !PageEdition(book, store: store).verifies(pendingEdition)
            || point.number < 1 || point.number > book.count || !(0...1).contains(point.fraction)
    }

    func canKeepPage(in book: Book) -> Bool {
        guard let page = (pending ?? recovered)?.number else { return false }
        return !book.text && page > 0 && page <= book.count
    }
}

extension ReadingState {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        unversionedSession = try fields.decodeIfPresent(UUID.self, forKey: .unversionedSession)
        pendingIntent = try fields.decodeIfPresent(UUID.self, forKey: .pendingIntent)
        baseEdition = try fields.decodeIfPresent(PageEdition.self, forKey: .baseEdition)
        pendingEdition = try fields.decodeIfPresent(PageEdition.self, forKey: .pendingEdition)
        pageReview = try fields.decodeIfPresent(PageReview.self, forKey: .pageReview)
        expectedForWrite = try fields.decodeIfPresent(Position.self, forKey: .expectedForWrite)
        expectsEmpty = try fields.decodeIfPresent(Bool.self, forKey: .expectsEmpty)
        base = try fields.decodeIfPresent(Position.self, forKey: .base)
        pending = try fields.decodeIfPresent(Position.self, forKey: .pending)
        remote = try fields.decodeIfPresent(Position.self, forKey: .remote)
        conflict = try fields.decodeIfPresent(Bool.self, forKey: .conflict) ?? false
        recovered = try fields.decodeIfPresent(Position.self, forKey: .recovered)
    }
}

struct Restoration {
    fileprivate let permit: ProgressPermission
    fileprivate let token: UUID
    fileprivate let previous: ReadingState
    let target: Position?
    let conflict: ReadingState?
    var onlineCloudChoice: Bool {
        permit.valid && previous.conflict && previous.pageReview == nil && conflict == nil && !localChoice
    }
    fileprivate var recovery: Bool = false
    fileprivate(set) var localChoice: Bool = false
    fileprivate var revision: UUID?
}

struct ProgressPermission {
    private let preferences: UserDefaults
    private let revision: String?
    private let enabled: Bool

    init(_ preferences: UserDefaults = AppWords.preferences) {
        self.preferences = preferences
        revision = preferences.string(forKey: "syncProgressRevision")
        enabled = preferences.object(forKey: "syncProgress") as? Bool ?? true
    }

    @MainActor
    static func set(_ enabled: Bool, in preferences: UserDefaults = AppWords.preferences) {
        preferences.set(UUID().uuidString, forKey: "syncProgressRevision")
        preferences.set(enabled, forKey: "syncProgress")
    }

    var unchanged: Bool {
        revision == preferences.string(forKey: "syncProgressRevision")
            && enabled == (preferences.object(forKey: "syncProgress") as? Bool ?? true)
    }
    var valid: Bool { enabled && unchanged }
}

@MainActor
final class ProgressSync {
    let book: Book
    let store: Store
    let session: Session
    var canSubmit = true
    private let preferences: UserDefaults
    var permission: ProgressPermission { ProgressPermission(preferences) }
    var syncEnabled: Bool { permission.valid }
    private var writesAllowed = true
    private var restorationID = UUID()
    private var verifiedChoice: UUID?
    // A user-confirmed, unversioned copy can be read locally for this opening only.
    private var localOnly: ReadingState?

    func invalidateRestoration() { restorationID = UUID() }

    // Fetching a locator never means the reader successfully displayed it.
    func prepare(useRemote: Bool = false, displayed: ReadingState? = nil) async throws -> Restoration {
        invalidateRestoration()
        let token = restorationID
        let permit = permission
        await session.readingQueue.acquire()
        defer { session.readingQueue.release() }
        try session.check(store)
        guard try !needsCompletionReview() else { throw Failure.uncertain }
        if try store.blocked(book) {
            let page = min(book.count, max(1, try state().current?.number ?? 1))
            _ = try await session.page(book, page, store: store, offline: false)
        }
        try session.check(store)
        guard permit.unchanged, restorationID == token else { throw CancellationError() }
        var local = try state()
        if let displayed, displayed != local { throw Failure.uncertain }
        if local.pageReview == .unverifiedPending || local.recovered != nil {
            return Restoration(permit: permit, token: token, previous: local, target: local.current,
                               conflict: local.conflict ? local : nil)
        }
        if !permit.valid {
            if useRemote && local.conflict && local.pageReview == nil {
                // Present only the previously observed snapshot. applied() checks state
                // and the preference revision again before retiring the local conflict.
                return Restoration(permit: permit, token: token, previous: local, target: local.remote,
                                   conflict: nil)
            }
            return Restoration(permit: permit, token: token, previous: local, target: local.current,
                               conflict: local.conflict ? local : nil)
        }
        if local.pageReview != nil {
            let reading = try await readPosition()
            try session.check(store)
            guard permit.valid, restorationID == token, try state() == local, try !store.blocked(book)
            else { throw CancellationError() }
            guard let reviewed = try inspectAttempt(reading, local: local) else { throw Failure.uncertain }
            let accepted = useRemote && reviewed.conflict && local.remote == reviewed.remote
                && local.pageReview == reviewed.pageReview
            return Restoration(permit: permit, token: token, previous: reviewed,
                               target: accepted || reviewed.pageReview == .differentEdition ? reviewed.remote : reviewed.current,
                               conflict: reviewed.conflict && !accepted ? reviewed : nil)
        }
        if !local.conflict, let pending = local.pending {
            let reading = try await readPosition(confirming: local.pending != nil)
            let observed = reading.value
            try await verifyTextEdition(local)
            try session.check(store)
            guard permit.valid, restorationID == token, try state() == local, try !store.blocked(book)
            else { throw CancellationError() }
            if let reviewed = try inspectAttempt(reading, local: local) {
                return Restoration(permit: permit, token: token, previous: reviewed,
                                   target: reviewed.pageReview == .differentEdition ? reviewed.remote : reviewed.current,
                                   conflict: reviewed.conflict ? reviewed : nil)
            }
            let expected = local.expectsEmpty == true ? nil : local.expectedForWrite ?? local.base
            if !pending.confirms(observed), expected != observed {
                local.remote = observed
                local.conflict = true
                try store.put(key, local)
            } else {
                return Restoration(permit: permit, token: token, previous: local, target: pending, conflict: nil)
            }
        }
        if local.conflict && useRemote {
            let revision = session.streams.revision(book.id)
            let latest = try await readPosition(confirming: true).value
            if book.editionVersion != nil {
                let detail: Detail = try await session.json(book.path)
                try checkDetail(detail, legacy: false)
            }
            try session.check(store)
            guard permit.valid, token == restorationID, revision == session.streams.revision(book.id),
                  try state() == local, try !store.blocked(book) else { throw CancellationError() }
            if latest != local.remote {
                local.remote = latest
                try store.put(key, local)
                return Restoration(permit: permit, token: token, previous: local, target: local.current,
                                   conflict: local)
            }
            return Restoration(permit: permit, token: token, previous: local, target: latest, conflict: nil,
                               revision: revision)
        }
        let target: Position?
        if local.conflict {
            target = useRemote ? local.remote : local.pending
        } else {
            target = try await remote()
        }
        try session.check(store)
        guard permit.valid, restorationID == token, try state() == local, try !store.blocked(book)
        else { throw CancellationError() }
        return Restoration(
            permit: permit, token: token, previous: local, target: target,
            conflict: local.conflict && !useRemote ? local : nil)
    }

    func localPlan(for displayed: ReadingState) async throws -> Restoration {
        invalidateRestoration()
        let token = restorationID
        let permit = permission
        let revision = session.streams.revision(book.id)
        await session.readingQueue.acquire()
        defer { session.readingQueue.release() }
        try session.check(store)
        let sameEdition = PageEdition(book, store: store).verifies(displayed.pendingEdition)
        let unversionedText = book.text && book.editionVersion == nil && displayed.pendingIntent != nil
        guard displayed.conflict, let pending = displayed.pending, sameEdition || unversionedText, displayed.pageReview != .unverifiedPending,
              displayed.pageReview != .differentEdition, try state() == displayed,
              !book.text || book.index(pending.locator.href ?? "") == pending.number,
              try !store.blocked(book), writesAllowed else { throw Failure.edition }
        if permit.valid {
            let observed = try await remote()
            try session.check(store)
            guard observed == displayed.remote else { throw Failure.uncertain }
        }
        guard try state() == displayed, revision == session.streams.revision(book.id),
              permit.unchanged, token == restorationID else { throw CancellationError() }
        return Restoration(permit: permit, token: token, previous: displayed, target: displayed.pending,
                           conflict: nil, localChoice: true, revision: revision)
    }

    func recoveryPlan(for displayed: ReadingState, keepPage: Bool) throws -> Restoration {
        try session.check(store)
        guard writesAllowed, displayed.pageReview == .unverifiedPending, try state() == displayed,
              try !store.blocked(book), let ticket = session.ticket, book.count > 0,
              !keepPage || displayed.canKeepPage(in: book) else { throw Failure.uncertain }
        invalidateRestoration()
        let old = displayed.pending ?? displayed.recovered
        let number = keepPage ? old?.number ?? 1 : 1
        return Restoration(permit: permission, token: restorationID, previous: displayed,
                           target: book.point(number, 0, device: ticket.device), conflict: nil,
                           recovery: true, revision: session.streams.revision(book.id))
    }

    func applied(_ plan: Restoration, chapter: Int, fraction: Double, explicitJump: Bool = false) throws {
        try session.check(store)
        guard plan.permit.unchanged, plan.conflict == nil, plan.token == restorationID, writesAllowed,
              try !needsCompletionReview(), try state() == plan.previous
        else {
            throw CancellationError()
        }
        guard let ticket = session.ticket, (1...book.count).contains(chapter), (0...1).contains(fraction)
        else { throw Failure.invalid }
        invalidateRestoration()
        if explicitJump {
            guard !plan.previous.conflict else { throw Failure.uncertain }
            let jump = book.point(chapter, fraction, device: ticket.device)
            if !jump.matches(plan.target) {
                var local = plan.previous
                local.unversionedSession = session.unversionedProgressID
                local.pendingEdition = writeEdition
                local.recovered = nil
                local.pendingIntent = UUID()
                local.pending = jump
                if plan.previous.pending == nil {
                    local.expectedForWrite = plan.target
                    local.expectsEmpty = plan.target == nil
                }
                try store.put(key, local)
                return
            }
        }
        guard chapter == (plan.target?.number ?? 1), abs(fraction - (plan.target?.fraction ?? 0)) < 0.00001
        else { throw Failure.invalid }
        if plan.localChoice {
            guard plan.revision == session.streams.revision(book.id) else { throw CancellationError() }
            guard !book.text || verifiedChoice == plan.token else { throw Failure.uncertain }
            try commitLocal(plan.previous)
            return
        }
        if plan.recovery {
            guard plan.revision == session.streams.revision(book.id), try !store.blocked(book),
                  let old = plan.previous.pending ?? plan.previous.recovered,
                  try store.get(receiptKey) as Position? == nil else { throw Failure.uncertain }
            var next = ReadingState()
            next.pendingEdition = writeEdition
            next.recovered = plan.target
            try store.transaction {
                guard try state() == plan.previous else { throw CancellationError() }
                var archive: [PreservedPage] = try store.get(archiveKey) ?? []
                archive.append(PreservedPage(attempt: old, edition: plan.previous.pendingEdition, pending: nil))
                try store.put(archiveKey, archive)
                try store.put(key, next)
            }
            if next.needsReview(book, store: store) { localOnly = next }
            return
        }
        if !plan.previous.conflict, plan.previous.pending != nil || plan.previous.recovered != nil {
            return
        }
        try store.transaction {
            guard try state() == plan.previous else { throw Failure.uncertain }
            if plan.onlineCloudChoice {
                guard session.streams.revision(book.id) == plan.revision, try !store.blocked(book) else {
                    throw CancellationError()
                }
            }
            if plan.previous.conflict { try preserveAttempt(local: plan.previous) }
            var applied = ReadingState(base: plan.target)
            applied.baseEdition = writeEdition
            applied.unversionedSession = session.unversionedProgressID
            try store.put(key, applied)
        }
    }

    func suspendWrites() {
        writesAllowed = false
        invalidateRestoration()
    }

    private var writeEdition: PageEdition? {
        if book.text && book.editionVersion == nil {
            return nil
        }
        return PageEdition(book, store: store)
    }

    private func verifyTextEdition(_ local: ReadingState) async throws {
        guard book.text, local.pending != nil, let edition = local.pendingEdition else { return }
        guard edition.verifies(writeEdition) else { throw Failure.edition }
        let detail: Detail = try await session.json(book.path)
        try checkDetail(detail, legacy: false)
    }

    private var key: String { "progress/" + book.id }

    init(book: Book, store: Store, session: Session, preferences: UserDefaults = AppWords.preferences) {
        self.preferences = preferences
        self.book = book
        self.store = store
        self.session = session
    }

    // Derive the warning for this open edition without rewriting the original record.
    func state() throws -> ReadingState {
        var local: ReadingState = try store.get(key) ?? ReadingState()
        if local.conflict, !book.text, local.pending == nil, let base = local.base {
            local.pending = base
            local.pendingEdition = local.baseEdition
        }
        if local != localOnly, local.needsReview(book, store: store, sessionID: session.unversionedProgressID) {
            let receipt: Position? = try store.get(receiptKey)
            if receipt == nil {
                local.pageReview = .unverifiedPending
            } else if local.pageReview != .differentEdition {
                local.pageReview = .differentEdition
                local.remote = nil
            }
            local.conflict = true
        }
        return local
    }

    func record(_ n: Int, _ fraction: Double, context: LocatorText? = nil) throws {
        try session.check(store)
        guard writesAllowed, try !store.blocked(book), try !needsCompletionReview() else { throw CancellationError() }
        guard (1...book.count).contains(n), (0...1).contains(fraction), let ticket = session.ticket
        else {
            throw Failure.invalid
        }
        var local = try state()
        guard !local.conflict else {
            throw Failure.uncertain
        }
        var next = book.point(n, fraction, device: ticket.device)
        if book.text { next.locator.text = context }
        if local == localOnly {
            local.recovered = next
            try store.put(key, local)
            localOnly = local
            return
        }
        if context == nil, let current = local.current, current.number == n,
           Float(current.fraction) == Float(fraction), current.locator.href == next.locator.href {
            // A delayed layout callback without a quote cannot erase the active anchor.
            return
        }
        if !next.matches(local.current) {
            local.unversionedSession = session.unversionedProgressID
            local.pendingEdition = writeEdition
            local.recovered = nil
            local.pendingIntent = UUID()
            local.pending = next
            try store.put(key, local)
        }
    }

    private var receiptKey: String { "pageWrite/" + book.id }
    private var intentKey: String { "pageIntent/" + book.id }
    private var editionKey: String { "pageEdition/" + book.id }
    private var archiveKey: String { "preservedPages/" + book.id }

    private func clearAttempt() throws {
        try store.removeValue(receiptKey)
        try store.removeValue(editionKey)
        try store.removeValue(intentKey)
    }

    // Called only inside an explicit choice transaction. Preserve both the unconfirmed
    // request and any newer local position before releasing the write gate.
    private func preserveAttempt(local: ReadingState) throws {
        guard let attempted: Position = try store.get(receiptKey) else { return }
        var archive: [PreservedPage] = try store.get(archiveKey) ?? []
        archive.append(PreservedPage(attempt: attempted, edition: try store.get(editionKey),
                                     pending: local.pending, pendingEdition: local.pendingEdition))
        try store.put(archiveKey, archive)
        try clearAttempt()
    }

    func preservedPages() throws -> [Int] {
        try history().map { $0.position.number }
    }

    func history() throws -> [PageHistory] {
        try session.check(store)
        let items: [PreservedPage] = try store.get(archiveKey) ?? []
        var result: [PageHistory] = []
        for item in items {
            result.append(PageHistory(position: item.attempt, version: item.edition?.version, count: item.edition?.count))
            if let pending = item.pending, pending != item.attempt {
                result.append(PageHistory(position: pending, version: item.pendingEdition?.version,
                                          count: item.pendingEdition?.count))
            }
        }
        return result
    }

    private func inspectAttempt(_ reading: (value: Position?, patch: Bool),
                                local: ReadingState) throws -> ReadingState? {
        guard let attempt: Position = try store.get(receiptKey) else { return nil }
        let edition: PageEdition? = try store.get(editionKey)
        let same = PageEdition(book, store: store).verifies(edition)
        var next = local
        if same, reading.patch, let observed = reading.value, observed.number == attempt.number,
            observed.locator.href == attempt.locator.href {
            next.baseEdition = edition
            next.base = observed
            next.pageReview = nil
            next.expectedForWrite = nil
            next.expectsEmpty = nil
            next.remote = nil
            next.conflict = false
            let attemptedIntent: UUID? = try store.get(intentKey)
            if next.pending == attempt && next.pendingIntent == attemptedIntent && next.pendingEdition == edition {
                next.pendingIntent = nil
                next.pending = nil
                next.pendingEdition = nil
            }
            try store.transaction {
                try store.put(key, next)
                try clearAttempt()
            }
        } else {
            next.remote = reading.value
            next.conflict = true
            next.pageReview = same ? .unresolved : .differentEdition
            try store.put(key, next)
        }
        return next
    }

    func reviewPageWrite() async throws -> ReadingState {
        let permit = permission
        let revision = session.streams.revision(book.id)
        await session.readingQueue.acquire()
        defer { session.readingQueue.release() }
        try session.check(store)
        let local = try state()
        guard !book.text, permit.valid, writesAllowed, try !store.blocked(book),
            try store.get(receiptKey) as Position? != nil else { throw Failure.uncertain }
        let reading = try await readPosition()
        try session.check(store)
        guard revision == session.streams.revision(book.id), try !store.blocked(book),
            try state() == local, permit.valid, writesAllowed else { throw CancellationError() }
        guard let result = try inspectAttempt(reading, local: local) else { throw Failure.uncertain }
        return result
    }

    func remote() async throws -> Position? {
        try await readPosition().value
    }

    private func pagePosition() async throws -> Position? {
        try session.check(store)
        let detail: Detail = try await session.json(book.path)
        try session.check(store)
        let edition = PageEdition(book, store: store)
        var returned = book
        returned.version = detail.fileHash
        guard !detail.unavailable, detail.id == book.id, detail.media.mediaProfile == book.card.profile,
            book.count > 0, detail.media.pagesCount == book.count,
            edition.verifies(PageEdition(returned, store: store)) else {
            throw Failure.edition
        }
        let local = try state()
        if local.pending != nil, try store.get(receiptKey) as Position? == nil,
            !edition.verifies(local.pendingEdition) {
            throw Failure.edition
        }
        guard let progress = detail.readProgress else { return nil }
        var point = try book.legacyPoint(progress, pages: book.count, device: Device(id: "", name: ""))
        if progress.completed == true {
            guard progress.page == book.count else { throw Failure.uncertain }
            point.locator.locations = Locations(position: book.count, progression: 1, totalProgression: 1)
        }
        return point
    }

    private func checkedReceipt(_ point: Position) throws -> Position {
        guard !point.modified.isEmpty, let href = point.locator.href,
              let position = point.locator.locations?.position, position > 0, position <= book.count,
              let fraction = point.locator.locations?.progression, (0...1).contains(fraction),
              book.text ? book.index(href) == position : href == "#page=\(position)" else {
            throw Failure.uncertain
        }
        return point
    }

    private func completionPosition(detail: Detail) async throws -> Position? {
        guard let bytes = try await session.progressionBytes(book.path + "/progression") else {
            return nil
        }
        let point = try JSONDecoder().decode(Position.self, from: bytes)
        // v0.8.10 markReadProgressCompleted saves no locator or device. Only its literal
        // empty placeholder may use a versioned, terminal detail as a legacy baseline.
        if point.device.id.isEmpty, point.device.name.isEmpty,
           let body = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
           let locator = body["locator"] as? [String: Any], locator.isEmpty {
            guard book.editionVersion != nil, let progress = detail.readProgress,
                  progress.completed == true, progress.page == detail.media.pagesCount,
                  let stamp = AppWords.instant(point.modified), let date = AppWords.instant(progress.readDate),
                  stamp.timeIntervalSince1970.rounded(.down) == date.timeIntervalSince1970 else {
                throw Failure.uncertain
            }
            return try book.legacyPoint(progress, pages: detail.media.pagesCount, device: point.device)
        }
        return try checkedReceipt(point)
    }

    private func readPosition(confirming: Bool = false) async throws -> (value: Position?, patch: Bool) {
        let bytes: Data
        do {
            guard let data = try await session.progressionBytes(book.path + "/progression") else {
                return (nil, false)
            }
            bytes = data
        } catch Failure.http(let code) where code == 405 || code == 501 {
            // Reading a verified detail does not require permission to mutate it.
            guard !book.text, ["DIVINA", "PDF"].contains(book.card.profile) else {
                throw Failure.http(code)
            }
            return (try await pagePosition(), true)
        }
        var value = try JSONDecoder().decode(Position.self, from: bytes)
        guard !value.modified.isEmpty else { throw Failure.invalid }
        if (value.locator.href ?? "").isEmpty && value.number == 0 {
            let detail: Detail = try await session.json(book.path)
            guard detail.id == book.id, detail.media.mediaProfile == book.card.profile,
                let progress = detail.readProgress
            else { throw Failure.invalid }
            return (try book.legacyPoint(progress, pages: detail.media.pagesCount, device: value.device), false)
        }
        if confirming {
            return (try checkedReceipt(value), false)
        }
        if book.text {
            guard let href = value.locator.href, let n = book.index(href),
                (0...1).contains(value.fraction)
            else {
                throw Failure.invalid
            }
            value.locator.locations = Locations(
                position: n, progression: value.fraction,
                totalProgression: value.locator.locations?.totalProgression)
        }
        guard (1...book.count).contains(value.number), (0...1).contains(value.fraction) else {
            throw Failure.invalid
        }
        return (value, false)
    }

    struct CompletionAttempt: Codable, Equatable {
        fileprivate var id: UUID?

        fileprivate let edition: PageEdition
        let completed: Bool
        let legacy: Bool
        let priorPosition: Position?
        let before: Card
        let local: ReadingState
    }

    private var completionKey: String { "completionAttempt/" + book.id }

    func needsCompletionReview() throws -> Bool {
        try session.check(store)
        return try store.get(completionKey) as CompletionAttempt? != nil
    }

    func completionSnapshot() throws -> CompletionAttempt? {
        try session.check(store)
        return try store.get(completionKey)
    }

    func completionHistory() throws -> [CompletionAttempt] {
        try session.check(store)
        return try store.get("completionHistory/" + book.id) ?? []
    }

    func abandonCompletion(_ displayed: CompletionAttempt) async throws {
        let permit = permission
        let revision = session.streams.revision(book.id)
        await session.readingQueue.acquire()
        defer { session.readingQueue.release() }
        func check() throws {
            try session.check(store)
            guard permit.valid, writesAllowed, canSubmit, revision == session.streams.revision(book.id),
                  try !store.blocked(book), try completionSnapshot() == displayed,
                  displayed.edition.scope == store.scope, displayed.edition.bookID == book.id,
                  (try store.get(key) as ReadingState? ?? ReadingState()) == displayed.local,
                  displayed.local.pending == nil, !displayed.local.conflict,
                  try store.get(receiptKey) as Position? == nil else { throw Failure.uncertain }
        }
        try check()
        let before: Detail = try await session.json(book.path)
        try checkDetail(before, legacy: false)
        try check()
        _ = try await session.page(book, 1, store: store, offline: false)
        try check()
        let point = displayed.legacy ? try await pagePosition() : try await completionPosition(detail: before)
        let after: Detail = try await session.json(book.path)
        try checkDetail(after, legacy: false)
        guard matchesBaseline(before.card, after.card),
              book.text || point?.number == after.card.page else { throw Failure.uncertain }
        try store.transaction {
            try check()
            var history = try completionHistory()
            history.append(displayed)
            try store.put("completionHistory/" + book.id, history)
            var next = ReadingState(base: point)
            next.baseEdition = writeEdition
            try store.put(key, next)
            try store.removeValue(completionKey)
        }
    }

    private func checkDetail(_ detail: Detail, legacy: Bool) throws {
        guard !detail.unavailable, detail.id == book.id, detail.media.mediaProfile == book.card.profile,
              Book.validVersion(detail.fileHash) == book.editionVersion,
              book.text || detail.media.pagesCount == book.count,
              !legacy || book.editionVersion != nil
        else { throw Failure.edition }
    }

    private func matchesBaseline(_ card: Card, _ baseline: Card) -> Bool {
        card.page == baseline.page && card.readDate == baseline.readDate && card.completed == baseline.completed
    }

    // Reopen an uncertain operation by reading it back, never by replaying the mutation.
    func reviewCompletion() async throws -> Card {
        await session.readingQueue.acquire()
        defer { session.readingQueue.release() }
        try session.check(store)
        guard let attempt: CompletionAttempt = try store.get(completionKey),
              attempt.edition == PageEdition(book, store: store) else { throw Failure.edition }
        return try await confirmCompletion(attempt, permit: permission, revision: session.streams.revision(book.id),
                                           reviewing: true)
    }

    private func confirmCompletion(_ attempt: CompletionAttempt, permit: ProgressPermission,
                                   revision: UUID?, reviewing: Bool) async throws -> Card {
        try session.check(store)
        guard permit.valid, try !store.blocked(book) else { throw Failure.denied }
        let detail: Detail = try await session.json(book.path)
        try checkDetail(detail, legacy: attempt.legacy)
        let value: Position?
        if attempt.legacy {
            value = try detail.readProgress.map {
                try book.legacyPoint($0, pages: book.count, device: Device(id: "", name: ""))
            }
        } else {
            value = try await completionPosition(detail: detail)
        }
        try session.check(store)
        guard permit.valid, writesAllowed, session.streams.revision(book.id) == revision,
              try !store.blocked(book), try state() == attempt.local else { throw Failure.uncertain }
        let confirmed = attempt.completed
            ? detail.readProgress?.completed == true && value?.number == book.count
            : detail.readProgress == nil && value == nil
        let unchanged = matchesBaseline(detail.card, attempt.before)
            && (attempt.legacy || (attempt.id != nil && value == attempt.priorPosition))
        guard confirmed || (reviewing && unchanged) else {
            throw Failure.uncertain
        }
        try store.transaction {
            guard try completionSnapshot() == attempt, try state() == attempt.local else { throw Failure.uncertain }
            if confirmed {
                var point = value
                if attempt.legacy && attempt.completed {
                    point?.locator.locations = Locations(position: book.count, progression: 1, totalProgression: 1)
                }
                var next = ReadingState(base: point)
                next.baseEdition = book.text ? nil : attempt.edition
                try store.put(key, next)
            }
            try store.removeValue(completionKey)
        }
        return detail.card
    }

    func verifyRecoveryEdition(_ plan: Restoration) async throws {
        guard plan.recovery || plan.localChoice || plan.onlineCloudChoice else { return }
        try session.check(store)
        if plan.onlineCloudChoice || (plan.localChoice && book.text && plan.permit.valid) {
            let current = try await readPosition(confirming: true).value
            guard current == plan.previous.remote else { throw Failure.uncertain }
        }
        if !book.text || book.editionVersion != nil {
            let current: Detail = try await session.json(book.path)
            try checkDetail(current, legacy: false)
        }
        try session.check(store)
        guard plan.token == restorationID, plan.permit.unchanged, try state() == plan.previous,
              session.streams.revision(book.id) == plan.revision, try !store.blocked(book) else {
            throw CancellationError()
        }
        if plan.localChoice { verifiedChoice = plan.token }
    }

    func setCompleted(_ completed: Bool) async throws -> Card {
        let permit = permission
        guard permit.valid, writesAllowed else { throw CancellationError() }
        await session.readingQueue.acquire()
        defer { session.readingQueue.release() }
        try session.check(store)
        let revision = session.streams.revision(book.id)
        let local = try state()
        guard !local.conflict, local.pending == nil, try !needsCompletionReview(),
              try store.get(receiptKey) as Position? == nil, try !store.blocked(book) else {
            throw Failure.uncertain
        }
        func checkAccess() throws {
            try session.check(store)
            guard permit.valid, writesAllowed, canSubmit else { throw CancellationError() }
            guard try state() == local, try !store.blocked(book),
                  session.streams.revision(book.id) == revision else { throw Failure.uncertain }
        }
        let before: Detail = try await session.json(book.path)
        try checkAccess()
        guard matchesBaseline(before.card, book.card) else { throw Failure.uncertain }
        try checkDetail(before, legacy: false)
        let method = completed ? "PATCH" : "DELETE"
        let path = book.path + "/read-progress"
        var legacy = false
        var priorPosition: Position?
        do {
            priorPosition = try await completionPosition(detail: before)
        } catch Failure.http(let code) where code == 405 || code == 501 {
            guard !book.text, ["DIVINA", "PDF"].contains(book.card.profile),
                  try await session.advertisesPageMethod(path, method: method) else { throw Failure.http(code) }
            legacy = true
            try checkDetail(before, legacy: true)
        }
        try checkAccess()
        _ = try await session.page(book, 1, store: store, offline: false)
        try checkAccess()
        let latest: Detail = try await session.json(book.path)
        try checkDetail(latest, legacy: legacy)
        guard matchesBaseline(latest.card, book.card) else { throw Failure.uncertain }
        try checkAccess()
        let attempt = CompletionAttempt(id: UUID(), edition: PageEdition(book, store: store), completed: completed,
                                        legacy: legacy, priorPosition: priorPosition,
                                        before: book.card, local: local)
        try store.put(completionKey, attempt)
        _ = try await session.request(path, method: method, body: completed ? Data(#"{"completed":true}"#.utf8) : nil)
        return try await confirmCompletion(attempt, permit: permit, revision: revision, reviewing: false)
    }

    func chooseLocal() throws {
        guard !book.text else { throw Failure.uncertain }
        try commitLocal(state())
    }

    private func commitLocal(_ snapshot: ReadingState) throws {
        try session.check(store)
        var local = snapshot
        guard local.pageReview != .unverifiedPending, try !store.blocked(book),
              book.text || PageEdition(book, store: store).verifies(local.pendingEdition) else {
            throw Failure.edition
        }
        if try store.get(receiptKey) as Position? != nil {
            let owner: PageEdition? = try store.get(editionKey)
            guard local.pageReview == .unresolved, PageEdition(book, store: store).verifies(owner),
                try !store.blocked(book) else { throw Failure.uncertain }
        }
        let previous = local
        guard writesAllowed, local.conflict, let pending = local.pending,
            (1...book.count).contains(pending.number), let ticket = session.ticket
        else { throw Failure.invalid }
        var next = book.point(pending.number, pending.fraction, device: ticket.device)
        next.locator.text = pending.locator.text
        if let stamp = local.remote?.modified {
            let parser = ISO8601DateFormatter()
            parser.formatOptions.insert(.withFractionalSeconds)
            guard let remote = parser.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp),
                let now = parser.date(from: next.modified)
            else { throw Failure.invalid }
            guard now > remote else { throw Failure.clockAhead }
        }
        local.expectedForWrite = local.remote
        local.expectsEmpty = local.remote == nil
        local.remote = nil
        local.conflict = false
        local.pendingIntent = UUID()
        local.pending = next
        local.pageReview = nil
        try store.transaction {
            guard try state() == snapshot, try !needsCompletionReview() else { throw Failure.uncertain }
            try preserveAttempt(local: previous)
            try store.put(key, local)
        }
    }

    // Compare against the last observed server state. v0.8.10 does not provide an atomic CAS.
    func sync() async throws -> ReadingState {
        let permit = permission
        await session.readingQueue.acquire()
        defer { session.readingQueue.release() }
        try session.check(store)
        guard permit.valid else { return try state() }
        return try await reconcile()
    }

    func reconcile(exitLease: UUID? = nil) async throws -> ReadingState {
        func canWrite() -> Bool {
            if let exitLease { return session.foreground == exitLease }
            return canSubmit
        }
        let permit = permission
        guard permit.valid else { return try state() }
        let revision = session.streams.revision(book.id)
        func checkAccess() throws {
            try session.check(store)
            guard revision == session.streams.revision(book.id), try !store.blocked(book) else {
                throw Failure.denied
            }
        }
        for _ in 0..<2 {
            try checkAccess()
            var local = try state()
            guard try !needsCompletionReview() else { throw Failure.uncertain }
            if local.pageReview == .unverifiedPending { throw Failure.edition }
            if local.recovered != nil {
                return local
            }
            if local.conflict {
                return local
            }
            guard permit.valid else { return local }
            let reading = try await readPosition(confirming: local.pending != nil)
            let observed = reading.value
            try await verifyTextEdition(local)
            try checkAccess()
            // A stale GET must not retire a pending write or introduce a conflict.
            // After PUT, keep the separate readback path even if the switch changes.
            guard permit.valid else { return try state() }
            guard try state() == local else { continue }
            guard let pending = local.pending else {
                guard observed != local.base else { return local }
                guard let ticket = session.ticket else { throw Failure.expired }
                local.conflict = true
                local.pendingEdition = local.baseEdition
                if book.text && book.editionVersion == nil {
                    local.unversionedSession = session.unversionedProgressID
                }
                local.pendingIntent = UUID()
                local.pending = local.base ?? book.point(1, 0, device: ticket.device)
                local.remote = observed
                try store.put(key, local)
                return local
            }
            if let reviewed = try inspectAttempt(reading, local: local) {
                if reviewed.conflict { throw Failure.uncertain }
                return reviewed
            }
            var confirmedPatch = false
            var actual = observed
            let expected = local.expectsEmpty == true ? nil : local.expectedForWrite ?? local.base
            if !pending.confirms(observed), observed == expected {
                guard writesAllowed else { throw CancellationError() }
                let parser = ISO8601DateFormatter()
                parser.formatOptions.insert(.withFractionalSeconds)
                func date(_ stamp: String) throws -> Date {
                    guard let result = parser.date(from: stamp) ?? ISO8601DateFormatter().date(from: stamp)
                    else { throw Failure.invalid }
                    return result
                }
                let proposed = try date(pending.modified)
                let base = try observed.map { try date($0.modified) } ?? .distantPast
                if proposed <= base || proposed > Date().addingTimeInterval(1) {
                    local.remote = observed
                    local.conflict = true
                    try store.put(key, local)
                    throw Failure.clockAhead
                }
                guard canWrite(), permit.valid else { throw CancellationError() }
                _ = try await session.page(book, pending.number, store: store, offline: false)
                try checkAccess()
                guard permit.valid, canWrite(), writesAllowed, try state() == local else { throw CancellationError() }
                try await verifyTextEdition(local)
                try checkAccess()
                guard permit.valid, canWrite(), writesAllowed, try state() == local else { throw CancellationError() }
                if reading.patch {
                    guard try await session.advertisesPageMethod(book.path + "/read-progress", method: "PATCH") else {
                        throw Failure.uncertain
                    }
                    // PATCH has no condition field. Recheck the exact version and page after the permission probe.
                    let latest = try await pagePosition()
                    try checkAccess()
                    guard permit.valid, canWrite(), writesAllowed, try state() == local else {
                        throw CancellationError()
                    }
                    if latest != observed {
                        local.remote = latest
                        local.conflict = true
                        try store.put(key, local)
                        return local
                    }
                    let payload = try JSONEncoder().encode(["page": pending.number])
                    try store.transaction {
                        try store.put(receiptKey, pending)
                        if let intent = local.pendingIntent {
                            try store.put(intentKey, intent)
                        } else {
                            try store.removeValue(intentKey)
                        }
                        try store.put(editionKey, PageEdition(book, store: store))
                    }
                    do {
                        _ = try await session.request(book.path + "/read-progress", method: "PATCH", body: payload)
                    } catch let error as Failure {
                        switch error {
                        case .denied, .http(400), .http(405), .http(422):
                            if try store.get(receiptKey) as Position? == pending {
                                try store.transaction { try clearAttempt() }
                            }
                        default: break
                        }
                        throw error
                    }
                    actual = try await pagePosition()
                    guard actual?.number == pending.number else { throw Failure.uncertain }
                    confirmedPatch = true
                } else {
                    do {
                        _ = try await session.request(
                            book.path + "/progression", method: "PUT", body: JSONEncoder().encode(pending))
                    } catch Failure.http(409) {
                        // An equal timestamp may mean the previous response was lost.
                    }
                    actual = try await readPosition(confirming: true).value
                }
                // Two concurrent PUTs may both return 204. Check again before retiring the local copy.
                if !reading.patch && pending.confirms(actual) {
                    try await Task.sleep(for: .milliseconds(120))
                    actual = try await readPosition(confirming: true).value
                }
            }
            if !pending.confirms(observed), observed == expected {
                try await verifyTextEdition(local)
            }
            try checkAccess()
            let latest = try state()
            guard latest.base == local.base, latest.baseEdition == local.baseEdition,
                latest.pendingEdition == local.pendingEdition, !latest.conflict,
                latest.expectedForWrite == local.expectedForWrite, latest.expectsEmpty == local.expectsEmpty
            else { throw Failure.uncertain }
            let sameIntent = latest.pendingIntent == local.pendingIntent && latest.pending == pending
            local = latest
            local.expectedForWrite = nil
            local.expectsEmpty = nil
            let samePage = reading.patch && actual?.number == pending.number
            if samePage || pending.confirms(actual) {
                local.baseEdition = local.pendingEdition
                local.base = actual
                if sameIntent {
                    local.pendingIntent = nil
                    local.pending = nil
                    local.pendingEdition = nil
                }
            } else {
                local.conflict = true
                local.remote = actual
            }
            try store.transaction {
                try store.put(key, local)
                if confirmedPatch { try clearAttempt() }
            }
            // A newer request for the same page still needs its own observation.
            if !sameIntent && local.pending?.matches(actual) == true {
                return local
            }
            if local.pending == nil || local.conflict {
                return local
            }
        }
        throw Failure.uncertain
    }
}
