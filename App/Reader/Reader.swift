import SwiftUI
import WebKit

@MainActor @Observable
final class Reading {
    let account: Account
    let book: Book
    let sync: ProgressSync
    let speech = Speech()
    var number = 1
    var fraction = 0.0
    let options = ReaderOptions()
    var tools = true
    var font: Double {
        get { options.text.font }
        set { options.text.font = newValue }
    }

    func adjacent(_ n: Int, pixels: Int) async throws -> UIImage {
        guard !closed, !needsVerification, !revoked, ready else { throw CancellationError() }
        let result = try await account.session.readerPage(book, n, store: account.store,
                                                            offline: account.offline, width: pixels)
        guard !closed, !needsVerification, !revoked, ready else { throw CancellationError() }
        return UIImage(cgImage: try LocalDocument.decode(result.bytes, pixels: pixels))
    }

    func turn(_ step: Int) {
        if step == 0 {
            tools.toggle()
            return
        }
        let next = book.text ? number + step : options.comic.turn(number, step, count: book.count)
        guard next != number, (1...book.count).contains(next), !needsVerification, ready, conflict == nil else {
            return
        }
        Task { await go(next) }
    }
    var selection = ""
    var selectionCleared = false
    var paintedColors = ""
    var selectionBounds: SelectionBounds?
    var markColor = "#FFEB3B"
    var markChapter: Int?

    func clearSelection() {
        web?.clearSelection { [weak self] in self?.selectionCleared = true }
    }

    var text = ""
    var web: ReaderWeb?
    var image: UIImage?
    var fromCopy = false
    var loading = false
    var error = ""
    var status = ""
    var conflict: ReadingState?
    var pageHistory: [PageHistory] = []
    var notes: [Annotation] = []
    var drafts: [Annotation] = []
    var uncertain: [Annotation] = []
    var saving = false
    var draft = ""
    private var generation = UUID()
    private var displayedGeneration = UUID()
    private var delayed: Task<Void, Never>?
    private var prefetch: WKWebView?
    private var prepared: (Chapter, String)?
    private var retryPage: Int?
    private var restoring = false
    private var choosingCloud = false
    private(set) var ready = false {
        didSet { sync.canSubmit = ready && !needsVerification && !revoked && !closed }
    }
    private(set) var hasContent = false
    var markedText = ""
    var marker = "HIGHLIGHT"
    var before = ""
    var after = ""
    var focus: Annotation?
    var preserved: [NoteChange] = []
    var pendingChange: NoteChange?

    func resolveUnsent(_ change: NoteChange, keep: Bool) {
        guard !saving, !closed, !revoked, !needsVerification else { return }
        do {
            try account.store.resolveUnsent(change, book: book, keep: keep)
            try reloadDrafts()
        } catch { self.error = error.localizedDescription }
    }
    var bookmark: Annotation? {
        notes.first { $0.marker == "BOOKMARK" && $0.location(in: book) == number }
    }

    func repaint() {
        guard ready, let web else { return }
        guard !notes.isEmpty || focus == nil else { return }
        let marks = notes.filter { $0.location(in: book) == number && !$0.textHighlight.isEmpty }
        let target = focus?.textHighlight.isEmpty == true ? nil : focus
        focus = nil
        Task {
            do {
                let found = try await web.paint(marks, focus: target?.id)
                #if DEBUG && targetEnvironment(simulator)
                if AppWords.fixtureRun != nil, self.web === web, let view = web.web {
                    let script = "[0,1,2,3].map(i=>CSS.highlights.get('mark'+i)?.size || 0).join(',')"
                    let counts = try await view.evaluateJavaScript(script) as? String
                    if self.web === web { paintedColors = counts ?? "" }
                }
                #endif
                if !found && target != nil { status = tr("原文位置不唯一或已变化，已保留章节定位") }
            } catch {
                if self.web === web && !revoked { status = tr("未能显示高亮") }
            }
        }
    }

    func apply(_ change: NoteChange) async {
        guard !account.snapshotOnly else { return }
        guard ready, !saving, !closed, !needsVerification else { return }
        saving = true
        defer {
            saving = false
            do { try reloadDrafts() } catch { self.error = Failure.storage.localizedDescription }
        }
        do {
            if account.offline {
                try account.store.stage(change, for: book)
                status = tr("本机待同步，联网后请在目录中核对")
                return
            }
            let values = try await account.session.changeNote(change, book: book, store: account.store)
            guard !revoked, !closed else { return }
            try account.store.put("notes/" + book.id, values)
            notes = values
            error = ""
            status = tr("变更已回读确认")
            repaint()
        } catch {
            await verifyStream(after: error)
            if !revoked { self.error = tr("变更未确认，原批注仍保留 · ") + error.localizedDescription }
        }
    }
    private(set) var privateReading: Bool
    private let clock: ReadingClock
    private var closed = false
    private(set) var minimized = false
    private var retainedView: WKWebView?

    var canMinimize: Bool {
        !closed && !revoked && !needsVerification && !loading && !privateReading
            && !account.snapshotOnly && ready && conflict == nil && speech.playing
            && !speech.run.isSelection && account.session.ticket?.scope == account.store.scope
    }

    func minimize() -> Bool {
        guard canMinimize, let view = web?.web, (try? account.store.blocked(book)) == false else {
            return false
        }
        retainedView = view
        minimized = true
        updateTracking(false)
        return true
    }

    func checkReturn() async throws {
        guard minimized, !closed, !revoked, speech.playing, !privateReading else {
            throw CancellationError()
        }
        let page = number
        let id = generation
        try account.session.check(account.store)
        _ = try await account.session.page(book, page, store: account.store, offline: account.offline)
        try account.session.check(account.store)
        guard !closed, !revoked, generation == id, speech.playing, ready,
            !loading, !privateReading, try !account.store.blocked(book) else { throw CancellationError() }
        needsVerification = false
    }

    func showAgain() {
        minimized = false
        retainedView = nil
        tools = true
    }

    private var streamObserver: UUID?
    var revoked = false
    var needsVerification = false {
        didSet { sync.canSubmit = ready && !needsVerification && !revoked && !closed }
    }
    private var verification = UUID()

    func visibility(_ visible: Bool) async {
        guard !closed, !account.offline, !revoked else { return }
        verification = UUID()
        let token = verification
        guard visible else {
            needsVerification = true
            updateTracking(false)
            return
        }
        guard needsVerification else { return }
        await account.session.lastFinish?.value
        guard verification == token, !closed, !revoked else { return }
        do {
            _ = try await account.session.page(book, number, store: account.store, offline: false)
            guard verification == token, !closed, !revoked else { return }
            needsVerification = false
            if ready { await flush() }
        } catch { self.error = error.localizedDescription }
    }
    var unknownLocation = false

    private func revoke() {
        revoked = true
        retainedView = nil
        generation = UUID()
        sync.invalidateRestoration()
        ready = false
        hasContent = false
        active = false
        loading = false
        retryPage = nil
        speech.stop()
        web?.close()
        web = nil
        image = nil
        prepared = nil
        prefetch = nil
        selection = ""
        markedText = ""
        text = ""
        notes = []
        finishTracking(flush: false)
        error = Failure.denied.localizedDescription
    }

    private func verifyStream(after error: Error) async {
        guard error as? Failure == .denied, !revoked, !account.offline else { return }
        // A rejected write alone says nothing about page access. Recheck the current stream.
        _ = try? await account.session.page(book, number, store: account.store, offline: false)
    }

    func preview(_ start: Int?) async {
        enterPrivate()
        unknownLocation = false
        restoring = false
        await go(start ?? 1, record: false)
    }
    private var active = false
    private var loop: Task<Void, Never>?

    private var interval: (Date, TimeInterval, Int)?

    private func checkpoint(restart: Bool) {
        let now = Date()
        let uptime = ProcessInfo.processInfo.systemUptime
        defer { interval = restart ? (now, uptime, number) : nil }
        guard let (start, tick, page) = interval else { return }
        do {
            try account.store.appendTime(book: book, start: start, end: now, elapsed: uptime - tick,
                                         first: page, last: number)
        } catch { status = tr("离线计时异常，请检查时钟和存储") }
    }

    func updateTracking(_ visible: Bool) {
        guard visible != active, !closed else { return }
        active = visible
        guard visible else {
            finishTracking(flush: false)
            return
        }
        if account.offline && !privateReading {
            checkpoint(restart: true)
            loop = Task {
                while !Task.isCancelled && active && !privateReading {
                    do { try await Task.sleep(for: .seconds(30)) } catch { return }
                    checkpoint(restart: true)
                }
            }
            return
        }
        guard !privateReading, account.heartbeat else { return }
        loop = Task {
            while !Task.isCancelled && active && !privateReading {
                do { try await clock.beat(number) } catch {
                    if !Task.isCancelled { status = tr("阅读计时未确认，稍后重试") }
                }
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
    }

    private func finishTracking(flush: Bool = true, allowTail: Bool = true, exitLease: UUID? = nil) {
        if interval != nil { checkpoint(restart: false) }
        loop?.cancel()
        loop = nil
        delayed?.cancel()
        guard !account.offline, !privateReading else { return }
        let previous = account.session.lastFinish
        let permit = sync.permission
        account.session.lastFinish = Task {
            await previous?.value
            do {
                try await clock.finish(flush: flush && permit.valid, allowTail: allowTail && !privateReading,
                                       exitLease: exitLease)
            } catch {
                status = tr("进度或停止计时未确认")
                if error as? Failure == .denied, !revoked {
                    _ = try? await account.session.page(book, number, store: account.store, offline: false)
                }
            }
        }
    }

    func enterPrivate() {
        sync.suspendWrites()
        clock.disableReporting()
        finishTracking(flush: false, allowTail: false)
        privateReading = true
        account.session.readingCard = nil
        delayed?.cancel()
        status = tr("隐身阅读 · 不记录位置或时长")
    }

    init(account: Account, book: Book, privateReading: Bool) {
        self.privateReading = privateReading || account.snapshotOnly
        self.account = account
        self.book = book
        let sync = ProgressSync(book: book, store: account.store, session: account.session)
        self.sync = sync
        sync.canSubmit = false
        clock = ReadingClock(sync: sync)
    }

    func open(_ start: Int?, useRemote: Bool = false, keepPage: Bool? = nil, localChoice: ReadingState? = nil) async {
        guard !closed, !loading else { return }
        revoked = false
        needsVerification = false
        unknownLocation = false
        streamObserver = account.session.streams.observe(book.id) { [weak self] in self?.revoke() }
        restoring = true
        choosingCloud = useRemote
        ready = false
        if !privateReading { account.session.readingCard = book.card }
        loading = true
        error = ""
        defer { loading = false }
        do {
            if account.snapshotOnly {
                await go(start ?? 1, record: false)
                return
            }
            var plan: Restoration?
            let target: Position?
            if privateReading {
                if account.offline {
                    target = try sync.state().current
                } else {
                    target = try await sync.remote()
                }
            } else if let localChoice {
                let local = try await sync.localPlan(for: localChoice)
                plan = local
                target = local.target
            } else if let keepPage, let conflict {
                let recovery = try sync.recoveryPlan(for: conflict, keepPage: keepPage)
                plan = recovery
                target = recovery.target
            } else if try sync.state().pageReview == .unverifiedPending, try !account.store.blocked(book) {
                conflict = try sync.state()
                pageHistory = try sync.history()
                return
            } else if account.offline {
                let local = try sync.state()
                target = local.current
                conflict = local.conflict ? local : nil
            } else {
                // A progression endpoint may still accept writes after page access has been removed.
                if sync.syncEnabled, let pending = try sync.state().pending, try !account.store.blocked(book) {
                    _ = try await account.session.page(book, min(book.count, max(1, pending.number)), store: account.store, offline: false)
                    guard !closed, !revoked, !privateReading else { return }
                }
                let prepared = try await sync.prepare(useRemote: useRemote, displayed: useRemote ? conflict : nil)
                plan = prepared
                target = prepared.target
                conflict = prepared.conflict
            }
            guard !closed else { return }
            let jump = start != nil && conflict == nil
            let n = jump ? start ?? 1 : target?.number ?? 1
            if !jump { focus = nil }
            let ratio = jump ? book.annotationFraction(n, focus?.progression) : target?.fraction ?? 0
            await go(n, ratio: ratio, record: jump, restoration: plan)
            guard !revoked, !closed else { return }
            try reloadDrafts()
            if account.offline {
                notes = try account.store.get("notes/" + book.id) ?? []
                repaint()
            } else {
                let fetched = try await account.session.notes(book)
                guard !closed, !saving, !revoked else { return }
                try account.store.put("notes/" + book.id, fetched)
                notes = fetched
                repaint()
            }
        } catch {
            unknownLocation = error as? Failure == .unknownLocation
            self.error = error.localizedDescription
            await verifyStream(after: error)
            if let current = try? sync.state(), current.conflict {
                conflict = current
            }
            if !ready && !revoked && error as? Failure == .denied {
                unknownLocation = true
                self.error = tr("进度访问被拒，未覆盖原记录")
            }
        }
    }

    func go(
        _ n: Int, ratio: Double = 0, record: Bool = true, runID: UUID? = nil,
        restoration: Restoration? = nil, match: ChapterHit? = nil, restoreOffset: Int? = nil,
        fragment: String? = nil, resumeVoice: SpeechBookmark? = nil
    ) async {
        guard !closed, !revoked else { return }
        guard n > 0, n <= book.count, ratio >= 0, ratio <= 1 else {
            error = Failure.invalid.localizedDescription
            return
        }
        let carry = runID != nil
        let id = UUID()
        let oldID = displayedGeneration
        if carry && (!speech.playing || speech.run.id != runID) {
            return
        }
        generation = id
        sync.canSubmit = false
        if !carry && speech.playing {
            speech.stop()
        }
        loading = true
        retryPage = n
        error = ""
        defer {
            if generation == id {
                loading = false
            }
        }
        do {
            let chapter: Chapter?
            var spoken: String?
            var page: UIImage?
            if carry, let prepared, prepared.0.chapter == n {
                chapter = prepared.0
                spoken = prepared.1
            } else {
                let result = try await account.session.readerPage(
                    book, n, store: account.store, offline: account.offline, width: options.comic.pixels)
                if (restoration?.localChoice == true || restoration?.onlineCloudChoice == true) && result.cached {
                    throw Failure.offline
                }
                if let restoration, !account.offline, !book.text || (!restoration.localChoice && !restoration.onlineCloudChoice) {
                    try await sync.verifyRecoveryEdition(restoration)
                }
                let bytes = result.bytes
                guard generation == id else {
                    return
                }
                fromCopy = result.cached && !account.offline
                if book.text {
                    chapter = try JSONDecoder().decode(Chapter.self, from: bytes)
                } else {
                    chapter = nil
                    page = UIImage(cgImage: try LocalDocument.decode(bytes, pixels: options.comic.pixels))
                }
            }
            try account.session.check()
            if carry && (!speech.playing || speech.run.id != runID) {
                generation = oldID
                sync.canSubmit = ready && !needsVerification && !revoked && !closed
                loading = false
                retryPage = nil
                return
            }
            displayedGeneration = id
            number = n
            fraction = ratio
            selection = ""
            text = ""
            prepared = nil
            prefetch = nil
            image = page
            ready = false
            retryPage = nil
            web?.close()
            if let chapter {
                let anchor: DevicePosition? = try? account.store.get("anchor/" + book.id)
                let same = !account.snapshotOnly && !record && anchor?.page == n && anchor?.fraction == ratio
                let host = ReaderWeb(bookID: book.id, chapter: chapter, fraction: ratio, fontSize: font,
                                     offset: restoreOffset ?? (same ? anchor?.offset : nil), layout: options.text,
                                     context: record ? nil : restoration?.target?.locator.text, chapterCount: book.count)
                host.neighbor = { [weak self] target in
                    guard let self, self.generation == id, self.ready, !self.revoked, !self.closed,
                        !self.needsVerification, self.conflict == nil, self.options.text.columns == 0,
                        (1...self.book.count).contains(target)
                    else { throw CancellationError() }
                    let result = try await self.account.session.readerPage(
                        self.book, target, store: self.account.store, offline: self.account.offline)
                    guard !self.needsVerification, !self.revoked, !self.closed, self.generation == id,
                        result.cached == (self.account.offline || self.fromCopy) else { throw CancellationError() }
                    return try JSONDecoder().decode(Chapter.self, from: result.bytes)
                }
                host.onCross = { [weak self, weak host] target, ratio in
                    guard let self, let host, self.generation == id, self.ready else { return }
                    self.speech.stop()
                    self.prepared = nil
                    self.prefetch = nil
                    self.number = target
                    self.retryPage = nil
                    self.text = host.content
                    self.moved(ratio, offset: host.offset)
                    self.repaint()
                }
                host.onTurn = { [weak self] step in self?.turn(step) }
                host.onLink = { [weak self] href in
                    guard let self, self.ready, !self.needsVerification, self.conflict == nil,
                        let target = ChapterLink.target(href, current: self.book.entries[self.number - 1].href, entries: self.book.entries.map(\.href))
                    else { return }
                    Task { await self.go(target, fragment: ChapterLink.fragment(href)) }
                }
                host.active = { [weak self] in self?.generation == id && self?.account.session.ticket != nil }
                host.onScroll = { [weak self] ratio in self?.moved(ratio) }
                host.onBounds = { [weak self] box in self?.selectionBounds = box }
                host.onSelection = { [weak self] value in
                    if !value.isEmpty { self?.selectionCleared = false }
                    self?.selection = value
                }
                host.onFailure = { [weak self] in
                    guard self?.generation == id else { return }
                    self?.speech.stop()
                    self?.ready = false
                    self?.hasContent = false
                    self?.updateTracking(false)
                    self?.error = tr("正文或插图加载失败")
                    self?.retryPage = n
                }
                host.onText = { [weak self] value in
                    guard let self, self.retryPage == nil, self.generation == id else { return }
                    guard !self.ready else { return }
                    self.text = value
                    if let restoration, restoration.localChoice || restoration.onlineCloudChoice {
                        Task {
                            do {
                                try await self.sync.verifyRecoveryEdition(restoration)
                                guard self.generation == id, !self.revoked, !self.closed,
                                      !self.needsVerification, self.retryPage == nil, !self.privateReading else { return }
                                self.contentLoaded(restoration, record: false)
                            } catch {
                                if self.generation == id && !self.closed {
                                    self.error = error.localizedDescription
                                }
                            }
                        }
                        return
                    }
                    self.contentLoaded(restoration, record: record && match == nil && fragment == nil)
                    if let resumeVoice {
                        guard self.ready, !self.privateReading, !self.revoked, !self.needsVerification,
                            let offset = resumeVoice.verifiedOffset(in: value, chapter: self.number) else {
                            self.error = tr("正文已变化，无法恢复朗读位置。")
                            return
                        }
                        self.readAloud(visible: offset)
                    }
                    if let fragment {
                        Task {
                            let found = try? await self.web?.jump(fragment: fragment)
                            if self.generation == id, found != true { self.error = tr("缺少定位信息") }
                        }
                    }
                    if let match {
                        Task {
                            let found = try? await self.web?.locate(match)
                            if self.generation == id, found != true { self.error = tr("未找到") }
                        }
                    }
                    if carry && spoken == nil && self.speech.playing && self.speech.run.id == runID {
                        self.readAloud(carry: true)
                    }
                }
                web = host
                if minimized { retainedView = host.makeView() }
            }
            if chapter == nil { contentLoaded(restoration, record: record) }
            if let spoken {
                text = spoken
                readAloud(carry: true)
            }
        } catch {
            if generation == id {
                if error as? Failure == .denied {
                    web?.close()
                    web = nil
                    image = nil
                    ready = false
                    hasContent = false
                    updateTracking(false)
                }
                generation = oldID
                sync.canSubmit = ready && !needsVerification && !revoked && !closed
                loading = false
                self.error = error.localizedDescription
                if error as? Failure == .offline, !account.offline,
                    let copies = try? account.store.registered(), copies.contains(where: { $0.id == book.id }) {
                    self.error += " · " + tr("返回详情打开已下载快照，位置不会上传")
                }
                speech.stop()
            }
        }
    }

    private func contentLoaded(_ plan: Restoration?, record: Bool) {
        guard !closed else { return }
        do {
            if let plan, plan.conflict == nil, !privateReading {
                try sync.applied(plan, chapter: number, fraction: fraction, explicitJump: record)
                conflict = nil
                if plan.target?.legacy == true && book.text && !record {
                    status = tr("旧记录未保存章内位置，按完读状态或页码估算")
                }
            }
            restoring = false
            choosingCloud = false
            ready = true
            hasContent = true
            repaint()
            if record {
                moved(fraction)
            } else if plan != nil && !privateReading && conflict == nil {
                Task { await flush() }
            }
        } catch { self.error = tr("位置应用失败，请重新加载") }
    }

    func resumeNarration() async {
        guard ready, !privateReading, !closed, !revoked, !needsVerification, conflict == nil,
            !loading, !speech.playing, !account.snapshotOnly else { return }
        do {
            try account.session.check(account.store)
            guard let saved: SpeechBookmark = try account.store.get("voice/" + book.id),
                (1...book.count).contains(saved.chapter) else {
                error = tr("没有可恢复的朗读位置")
                return
            }
            await go(saved.chapter, record: false, restoreOffset: saved.offset, resumeVoice: saved)
        } catch { self.error = error.localizedDescription }
    }

    func readAloud(onlySelection: Bool = false, carry: Bool = false, visible: Int? = nil) {
        guard !closed, !revoked, account.session.ticket != nil else { return }
        if !carry { speech.stop() }
        speech.allowed = { [weak self] in
            guard let self else { return false }
            return !self.closed && !self.revoked && self.account.session.ticket?.scope == self.account.store.scope
                && (try? self.account.store.blocked(self.book)) == false
        }
        speech.failed = { [weak self] in self?.error = $0 }
        let token = speech.run.start(selection: onlySelection)
        let page = generation
        speech.next = { [weak self] in
            guard let self, !self.closed, self.generation == page, self.speech.playing else { return }
            switch self.speech.run.complete(token, atEnd: self.number == self.book.count) {
            case .ignore: return
            case .stop: self.speech.stop()
            case .finishBook:
                self.speech.stop()
                self.moved(1, spoken: true)
            case .advance:
                Task {
                    guard self.generation == page, self.speech.run.id == token, self.speech.playing else {
                        return
                    }
                    await self.go(self.number + 1, runID: token)
                }
            }
        }
        let saved: SpeechBookmark? = privateReading ? nil : try? account.store.get("voice/" + book.id)
        let resume = saved?.verifiedOffset(in: text, chapter: number)
        let start = carry ? 0 : visible ?? web?.selectionStart ?? resume ?? web?.offset ?? 0
        var point = SpeechBookmark(chapter: number, text: text)
        let selected = onlySelection ? NSRange(location: start, length: selection.utf16.count) : nil
        speech.highlight = { [weak self] range in
            guard let self, self.generation == page else { return }
            self.web?.web?.evaluateJavaScript("spokenRange(\(range.location),\(NSMaxRange(range)))")
            if !onlySelection, range.length > 0 {
                if !self.privateReading, self.conflict == nil, self.number == point.chapter,
                    !self.closed, !self.revoked, self.account.session.ticket != nil {
                    point.offset = range.location
                    do {
                        try self.account.session.check(self.account.store)
                        try self.account.store.put("voice/" + self.book.id, point)
                    } catch { self.error = Failure.storage.localizedDescription }
                }
                self.moved(Double(range.location) / Double(max(1, self.text.utf16.count)), offset: range.location, spoken: true)
            }
        }
        speech.speak(Narration(text, offset: start, selection: selected),
                     title: book.card.title + " · " + book.entries[number - 1].title)
        guard speech.playing, !onlySelection, number < book.count else { return }
        let id = generation
        Task { [self] in
            do {
                let data = try await account.session.page(
                    book, number + 1, store: account.store, offline: account.offline)
                guard id == generation, speech.playing, speech.run.id == token else {
                    return
                }
                let chapter = try JSONDecoder().decode(Chapter.self, from: data)
                let parser = ReaderWeb(bookID: book.id, chapter: chapter, fraction: 0, fontSize: font)
                parser.onText = { [weak self] value in
                    if self?.generation == id, self?.speech.run.id == token {
                        self?.prepared = (chapter, value)
                        self?.prefetch = nil
                    }
                }
                prefetch = parser.makeView()
            } catch {
                if generation == id { status = tr("下一章预取失败") }
            }
        }
    }

    func moved(_ ratio: Double, offset: Int? = nil, spoken: Bool = false) {
        guard !closed, !revoked, conflict == nil, ready || spoken,
            !needsVerification || spoken else { return }
        fraction = ratio
        guard !privateReading else {
            return
        }
        do {
            let context = book.text && (number < book.count || ratio < 1) ? LocatorText.capture(text, offset: offset ?? web?.offset) : nil
            try sync.record(number, ratio, context: context)
            if book.text {
                let point = DevicePosition(page: number, offset: offset ?? web?.offset, fraction: ratio)
                try account.store.put("anchor/" + book.id, point)
            }
            guard sync.syncEnabled else { status = tr("已保存")
                return }
            status = tr("本机已保存，待同步")
            delayed?.cancel()
            guard !needsVerification else { return }
            let permit = sync.permission
            delayed = Task {
                do { try await Task.sleep(for: .milliseconds(700)) } catch { return }
                delayed = nil
                guard permit.valid else { return }
                await flush()
            }
        } catch { self.error = error.localizedDescription }
    }

    func flush() async {
        let permit = sync.permission
        guard permit.valid, !closed, !needsVerification, !privateReading, ready, !account.offline else {
            return
        }
        do {
            guard conflict == nil else { return }
            if active, account.heartbeat, try sync.state().pending != nil {
                // notePage may move the server heartbeat anchor on a forward page change.
                do { try await clock.beat(number) } catch { status = tr("计时未确认") }
            }
            guard permit.valid, !closed, !needsVerification, !privateReading, !revoked else { return }
            let result = try await sync.sync()
            guard !privateReading, !closed else { return }
            conflict = result.conflict ? result : nil
            if result.pending == nil && result.base != nil {
                status = tr("位置已同步")
            }
        } catch {
            if let current = try? sync.state(), current.conflict {
                conflict = current
            }
            self.error =
                error as? Failure == .denied ? tr("进度访问被拒，本机位置已保留") : tr("进度未同步 · ") + error.localizedDescription
            await verifyStream(after: error)
        }
    }

    func reviewPageWrite() async {
        guard !closed, !revoked, !privateReading, !account.offline, !loading, !needsVerification else { return }
        loading = true
        defer { loading = false }
        do {
            let result = try await sync.reviewPageWrite()
            guard !closed, !revoked, !privateReading else { return }
            conflict = result.conflict ? result : nil
            error = ""
            status = result.conflict ? tr("未确认保存结果，请联网回读，勿重复提交")
                : result.pending == nil ? tr("位置已同步") : tr("本机已保存，待同步")
        } catch { self.error = error.localizedDescription }
    }

    func resolve(_ local: Bool) async {
        guard !privateReading, !account.offline, !loading else { return }
        guard let conflict else { return }
        await open(nil, useRemote: !local, localChoice: local ? conflict : nil)
    }

    func retry(_ start: Int?) async {
        if revoked {
            await open(start)
            return
        }
        if needsVerification {
            await visibility(true)
            return
        }
        if restoring {
            await open(choosingCloud ? nil : start, useRemote: choosingCloud)
        } else if let retryPage {
            await go(retryPage, ratio: retryPage == number ? fraction : 0)
        } else if !ready {
            await open(start)
        } else {
            error = ""
            await flush()
            if !account.offline && !revoked {
                do {
                    let readback = try await account.session.notes(book)
                    guard !closed, !revoked, !saving else { return }
                    notes = readback
                } catch {
                    self.error = error.localizedDescription
                    await verifyStream(after: error)
                }
            }
        }
    }

    func save() async {
        guard !account.snapshotOnly else { return }
        guard !saving, ready else {
            return
        }
        guard markChapter == nil || markChapter == number else {
            error = tr("位置应用失败，请重新加载")
            return
        }
        let point = book.point(number, fraction, device: "")
        let mark = Annotation(
            bookId: book.id, href: point.locator.href ?? "",
            marker: markedText.isEmpty ? "BOOKMARK" : marker,
            progression: book.annotationProgress(number, markedText.isEmpty ? fraction : 0),
            textHighlight: markedText, note: draft, textBefore: markedText.isEmpty ? "" : before,
            textAfter: markedText.isEmpty ? "" : after, color: markedText.isEmpty ? "#C9A24B" : markColor)
        if account.offline {
            do {
                if mark.marker == "BOOKMARK", (drafts + uncertain).contains(where: {
                    $0.marker == mark.marker && $0.href == mark.href
                }) { throw Failure.duplicate }
                try account.store.keep(mark, book: book)
                drafts = try account.store.drafts(book)
                status = tr("批注仅保存在本机，联网后请在目录中同步")
                draft = ""
            } catch { self.error = error.localizedDescription }
            return
        }
        await submit(mark)
    }

    private func reloadDrafts() throws {
        pageHistory = try sync.history()
        pendingChange = try account.store.change(book)
        preserved = try account.store.preservedChanges(book)
        uncertain = try account.store.uncertain(book)
        drafts = try account.store.drafts(book)
    }

    func submit(_ mark: Annotation, checkOnly: Bool = false) async {
        guard !saving, !closed, !needsVerification, ready else { return }
        saving = true
        defer {
            saving = false
            do { try reloadDrafts() } catch { self.error = Failure.storage.localizedDescription }
        }
        status = ""
        do {
            let result: Annotation
            if checkOnly {
                result = try await account.session.recheck(mark, book: book, store: account.store)
            } else {
                result = try await account.session.create(mark, book: book, store: account.store)
            }
            guard !closed, !revoked else { return }
            notes.removeAll { $0.id == result.id }
            notes.append(result)
            if !mark.textHighlight.isEmpty { clearSelection() }
            try account.store.put("notes/" + book.id, notes)
            repaint()
            draft = ""
            error = ""
            status = tr("批注已回读确认")
        } catch {
            await verifyStream(after: error)
            guard !revoked else { return }
            if (try? account.store.uncertain(book).contains(where: mark.same)) == true {
                self.error = tr("批注未确认，已保留在目录中，请回查，勿重复提交")
            } else if error as? Failure == .denied || error as? Failure == .http(400) {
                self.error = tr("批注请求被拒绝，已保留本机草稿")
            } else {
                self.error = tr("批注未确认 · ") + error.localizedDescription
            }
        }
    }

    func close(foreground: Bool = false) {
        guard !closed else { return }
        let eligible = foreground && active && ready && !loading && !needsVerification && !revoked
            && !privateReading && !account.offline && !fromCopy && conflict == nil && sync.syncEnabled
            && account.session.ticket?.scope == account.store.scope
        let lease = eligible ? account.session.foreground : nil
        closed = true
        minimized = false
        retainedView = nil
        sync.invalidateRestoration()
        account.session.readingCard = nil
        account.session.streams.remove(streamObserver)
        generation = UUID()
        sync.canSubmit = false
        finishTracking(flush: lease != nil, allowTail: !revoked, exitLease: lease)
        speech.stop()
        web?.close()
        prefetch = nil
        delayed?.cancel()
    }
}

struct Reader: View {
    @Environment(VoiceDock.self) private var dock: VoiceDock?
    private var resuming = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var model: Reading
    @State private var showList = false
    @State private var previews = false
    @State private var layoutPanel = false
    @State private var searching = false
    @State private var searchOrigin: DevicePosition?
    @State private var speechCover: UIImage?
    @AppStorage("reader.guide", store: AppWords.preferences) private var guided = false
    @AppStorage("reader.comicGuide", store: AppWords.preferences) private var comicGuided = false
    @State private var guide = 0
    @State private var settings = false
    @State private var query = ""
    @State private var showDraft = false
    @State private var editing: Annotation?
    @State private var editText = ""
    @State private var deleting: Annotation?
    @State private var unmark: Annotation?
    @State private var fold = FoldGeometry(size: .zero, division: nil)
    let start: Int?

    private var stage: GuideStep? {
        GuideSequence.current(text: model.book.text, index: guide, visible: guiding)
    }

    private func finishGuide() {
        if model.book.text { guided = true } else { comicGuided = true }
        searching = false
        layoutPanel = false
    }

    private var guidePanel: some View {
        GuidePanel(step: stage, options: model.options, speech: model.speech,
                   page: model.number, count: model.book.count, labels: model.book.entries.map(\.title),
                   bookmarks: Set(model.notes.compactMap { $0.location(in: model.book) }).sorted(),
                   fetch: model.adjacent, jump: { n in
                       finishGuide()
                       Task { await model.go(n) }
                   }, reset: { guide = 0 }, close: finishGuide)
    }

    private var guiding: Bool {
        model.ready && !model.needsVerification && (model.book.text ? !guided : !comicGuided)
    }

    @MainActor init(account: Account, book: Book, start: Int?, privateReading: Bool, note: Annotation? = nil) {
        let reading = Reading(account: account, book: book, privateReading: privateReading)
        reading.focus = note
        _model = State(initialValue: reading)
        self.start = start
    }

    @MainActor init(resuming reading: Reading) {
        _model = State(initialValue: reading)
        start = nil
        resuming = true
    }

    private func back() {
        let showingGuide = model.book.text ? !guided && model.ready : !comicGuided && model.image != nil
        switch ReaderBack.next(guide: showingGuide, panel: searching || layoutPanel,
                               selection: !model.selection.isEmpty, speech: model.speech.playing,
                               tools: model.tools && model.book.text && model.ready && model.error.isEmpty) {
        case .guide: finishGuide()
        case .panel:
            searching = false
            layoutPanel = false
        case .selection: model.clearSelection()
        case .speech: model.speech.stop()
        case .tools: model.tools = false
        case .exit: dismiss()
        }
    }

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 8) {
            if model.tools || !model.error.isEmpty || model.conflict != nil || model.needsVerification {
            HStack {
                Button(tr("返回"), action: back).guideFocus(stage == .back)
                Spacer()
                VStack {
                    Text(model.book.card.title).lineLimit(1)
                    if model.book.text, model.book.entries.indices.contains(model.number - 1) {
                        Text(model.book.entries[model.number - 1].title).font(.caption).lineLimit(1)
                    }
                }.guideFocus(stage == .chapter || stage == .title)
                Spacer()
                if !model.privateReading && model.conflict == nil {
                    Button(tr("隐身")) { model.enterPrivate() }.guideFocus(stage == .awake)
                } else if model.privateReading {
                    Text(tr("隐身")).font(.caption)
                }
                Button {
                    if model.book.text { guided = false } else { comicGuided = false }
                    guide = 0
                    model.tools = true
                } label: {
                    Image(systemName: "questionmark.circle")
                }.accessibilityLabel(tr("阅读引导")).guideFocus(stage == .guide)
            }.padding(.horizontal)
            if searching, let host = model.web, !model.needsVerification, model.ready {
                TextSearch(host: host, page: model.number, count: model.book.count) { n in
                    let result = try await model.account.session.readerPage(
                        model.book, n, store: model.account.store, offline: model.account.offline)
                    return try JSONDecoder().decode(Chapter.self, from: result.bytes)
                } jump: { hit in
                    searchOrigin = searchOrigin ?? DevicePosition(page: model.number, offset: host.offset,
                                                                   fraction: model.fraction)
                    searching = false
                    Task { await model.go(hit.id, match: hit) }
                }.disabled(model.loading || model.conflict != nil || model.speech.playing).guideFocus(stage == .searchField)
            }
            }
            if let origin = searchOrigin, model.tools, !model.revoked, !model.needsVerification {
                Button(tr("返回搜索前位置")) {
                    Task {
                        await model.go(origin.page, ratio: origin.fraction, restoreOffset: origin.offset)
                        if model.web?.currentChapter == origin.page && model.error.isEmpty {
                            searchOrigin = nil
                        }
                    }
                }.disabled(model.loading || model.conflict != nil)
            }
            if let state = model.conflict {
                Text(tr("位置冲突，请选择保留的位置"))
                if state.pageReview == .unverifiedPending {
                    Text(tr("无法核对旧版第 # 页。选择后会保留旧记录，所选起点仅存本机。",
                            state.pending?.number ?? state.recovered?.number ?? 0)).font(.caption)
                    HStack {
                        Button(tr("从新版首页开始")) { Task { await model.open(nil, keepPage: false) } }
                        Button(tr("沿用本机页码")) { Task { await model.open(nil, keepPage: true) } }
                            .disabled(!state.canKeepPage(in: model.book))
                        Button(tr("取消"), role: .cancel) { dismiss() }
                    }.disabled(model.loading || model.revoked || model.needsVerification)
                } else {
                    if !model.sync.syncEnabled {
                        Text(tr("同步已关闭，云端位置为上次回读的快照。应用后才替换本机位置。")).font(.caption)
                    }
                    if let review = state.pageReview {
                        Text(review == .differentEdition ? tr("版本无法核对。选用云端位置后，旧页码仍保留在本机。")
                             : tr("旧页码写入未确认。请先回查，再选择保留的位置。")).font(.caption)
                        Button(tr("仅回查")) { Task { await model.reviewPageWrite() } }
                            .disabled(model.loading || model.account.offline || !model.sync.syncEnabled)
                    }
                    HStack {
                        Button(tr("本机 ") + describe(state.pending)) { Task { await model.resolve(true) } }
                            .disabled(state.pageReview == .differentEdition || (state.pageReview != nil && !model.sync.syncEnabled))
                        Button(tr("云端 ") + describe(state.remote)) { Task { await model.resolve(false) } }
                            .disabled(state.pageReview != nil && !model.sync.syncEnabled)
                        Button(tr("取消"), role: .cancel) { dismiss() }
                    }.disabled(model.loading || model.account.offline)
                }
            }
            if model.fromCopy && !model.revoked {
                Button(tr("当前使用完整缓存 · 重新连接")) {
                    Task { await model.go(model.number, ratio: model.fraction, record: false) }
                }.disabled(model.loading || model.needsVerification)
            }
            if !model.error.isEmpty {
                Text(model.error).foregroundStyle(.red)
                if model.unknownLocation {
                    Button(tr("隐身重读，不覆盖原进度")) { Task { await model.preview(start) } }
                }
                Button(tr("重试或回读")) { Task { await model.retry(start) } }
            }
            ZStack {
                if let host = model.web {
                    TextPage(host: host, layout: model.options.text, hingeGap: fold.textColumnGap)
                        .id(ObjectIdentifier(host))
                }
                if !model.selection.isEmpty, let bounds = model.selectionBounds, model.ready,
                    !model.speech.playing, !model.saving, !showDraft {
                    SelectionPalette(
                        bounds: bounds, canWrite: !model.account.snapshotOnly,
                        highlight: { color in select("HIGHLIGHT", color: color) },
                        underline: { select("UNDERLINE") }, note: { select("COMMENT") },
                        copy: {
                            UIPasteboard.general.string = model.selection
                            model.clearSelection()
                        },
                        speak: { model.readAloud() }, speakOnce: { model.readAloud(onlySelection: true) },
                        cancel: model.clearSelection)
                }
                if let image = model.image {
                    ComicCanvas(page: model.number, count: model.book.count, image: image,
                                layout: model.options.comic, fetch: model.adjacent,
                                jump: { n in Task { await model.go(n) } }, toggle: { model.tools.toggle() },
                                previews: $previews)
                }
                if stage == .zones { TouchZones(text: model.book.text) }
                if model.loading {
                    ProgressView()
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding(.bottom, fold.posture == .tabletop ? max(0, fold.hingeGap + 8) : 0)
                .guideFocus(stage == .zones || stage == .selection || stage == .gestures)
                .opacity(model.needsVerification || phase != .active ? 0 : 1)
                .accessibilityHidden(model.needsVerification || phase != .active)
                .disabled(model.needsVerification || model.conflict != nil || model.loading)
            if model.tools {
            if guiding { guidePanel }
            if !model.book.text && layoutPanel {
                ComicQuickSettings(options: model.options)
                    .disabled(model.needsVerification || !model.ready || model.loading)
            }
            HStack(spacing: 10) {
                if !model.book.text && model.book.count > 1 {
                    PageSlider(model: model, focusPage: stage == .page || stage == .position)
                        .id(model.number).guideFocus(stage == .percentage)
                }
                Button {
                    model.turn(-1)
                } label: {
                    if model.book.text {
                        Text(tr("上一章"))
                    } else {
                        Image(systemName: "chevron.left")
                            .frame(width: 44, height: 44)
                            .background(Color.panel, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.24)))
                            .contentShape(Rectangle())
                            .accessibilityLabel(tr("上一页"))
                    }
                }.disabled(model.number <= 1).guideFocus(stage == .previous)
                if model.book.text || model.book.count == 1 {
                    Spacer()
                    Text("\(model.number) / \(model.book.count)")
                        .accessibilityValue(selectionStatus)
                        .accessibilityIdentifier(model.ready && !model.loading ? "reader.ready.\(model.number)" : "reader.loading")
                        .guideFocus(stage == .position || stage == .page)
                    Spacer()
                }
                Button {
                    if model.number == model.book.count {
                        model.moved(1)
                    } else {
                        model.turn(1)
                    }
                } label: {
                    if model.number == model.book.count {
                        Text(tr("读完")).frame(minWidth: 44)
                    } else if model.book.text {
                        Text(tr("下一章"))
                    } else {
                        Image(systemName: "chevron.right")
                            .frame(width: 44, height: 44)
                            .background(Color.panel, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.24)))
                            .contentShape(Rectangle())
                            .accessibilityLabel(tr("下一页"))
                    }
                }.guideFocus(stage == .next || stage == .nextChapter)
            }.padding(.horizontal).disabled(!model.ready || model.loading || model.conflict != nil)
            HStack(spacing: 6) {
                if !model.book.text {
                    Button { previews = true } label: { Label(tr("缩略图"), systemImage: "square.grid.2x2") }
                        .guideFocus(stage == .thumbs)
                    Button { layoutPanel.toggle() } label: { Label(tr("画质与版式"), systemImage: "gearshape") }
                        .guideFocus(stage == .qualityPanel)
                }
                if model.book.text {
                    Button { showList = true } label: { Label(tr("目录"), systemImage: "list.bullet") }
                        .guideFocus(stage == .contents || stage == .annotations)
                    Button { searching.toggle() } label: { Label(tr("搜索正文"), systemImage: "magnifyingglass") }
                        .guideFocus(stage == .search)
                    if !model.speech.playing {
                        if model.selection.isEmpty {
                            if let host = model.web {
                                NarrationButton(host: host) { model.readAloud(visible: $0) }
                                    .disabled(model.text.isEmpty).guideFocus(stage == .speak)
                                if !model.privateReading {
                                    Button { Task { await model.resumeNarration() } } label: {
                                        Label(tr("续听"), systemImage: "play.circle")
                                    }.accessibilityLabel(tr("从上次朗读处继续"))
                                }
                            }
                        } else {
                            Menu(tr("朗读")) {
                                Button(tr("从选区开始")) { model.readAloud() }
                                Button(tr("仅读所选")) { model.readAloud(onlySelection: true) }
                            }
                        }
                    }
                }
                if model.account.snapshotOnly {
                    EmptyView()
                } else if model.selection.isEmpty {
                    if let bookmark = model.bookmark {
                        Button { unmark = bookmark } label: {
                            Label(tr("取消书签"), systemImage: "bookmark.fill").foregroundStyle(Color.gold)
                        }.disabled(model.saving).guideFocus(stage == .bookmark)
                    } else {
                        Button { select("BOOKMARK") } label: {
                            Label(tr("书签"), systemImage: "bookmark")
                        }.disabled(model.saving).guideFocus(stage == .bookmark)
                    }
                } else {
                    Menu(tr("标注")) {
                        Button(tr("高亮")) { select("HIGHLIGHT") }
                        Button(tr("下划线")) { select("UNDERLINE") }
                        Button(tr("笔记")) { select("COMMENT") }
                        Button(tr("复制")) { UIPasteboard.general.string = model.selection }
                    }.disabled(model.saving)
                }
                if model.book.text {
                    Button { settings = true } label: { Label(tr("偏好"), systemImage: "gearshape") }
                        .guideFocus(stage == .preferences)
                } else {
                    Menu {
                        Button(tr("目录与批注")) { showList = true }
                        Button(tr("阅读偏好")) { settings = true }
                    } label: {
                        Image(systemName: "ellipsis.circle").frame(width: 44, height: 44)
                    }
                }
            }.padding(.horizontal, 12).guideFocus(stage == .toolbar)
                .labelStyle(ReaderToolLabel()).font(.caption).lineLimit(1).minimumScaleFactor(0.65)
                .disabled(model.needsVerification || !model.ready || model.loading || model.conflict != nil)
            Text(model.status.isEmpty ? " " : model.status).font(.caption).foregroundStyle(.secondary)
            }
        }.background(Color.paper)
            .overlay(alignment: .bottom) {
                if (!model.tools || stage == .collapsed) && model.ready && !model.needsVerification {
                    Text("\(model.number) / \(model.book.count)")
                        .font(.caption).padding(6).background(.thinMaterial, in: Capsule())
                        .guideFocus(stage == .collapsed).allowsHitTesting(false)
                }
            }
            .accessibilityAction(.escape, back)
            .overlay(alignment: .topLeading) {
                if !model.tools && model.error.isEmpty && model.conflict == nil && !model.needsVerification {
                    BackCorner(action: back)
                }
            }
            .onChange(of: guiding) {
                if guiding {
                    model.tools = true
                    guide = 0
                    layoutPanel = false
                }
            }
            .onChange(of: stage) { old, next in
                if old == .searchField || next == .searchField { searching = next == .searchField }
            }
            .readerGuide(guiding, steps: model.book.text ? GuideSequence.text : GuideSequence.comic, step: $guide, close: finishGuide)
            .overlay {
                if model.speech.playing {
                    SpeechBar(speech: model.speech, minimize: model.canMinimize ? {
                        if dock?.minimize(model) == true { dismiss() }
                    } : nil, cover: speechCover)
                    .task {
                        guard !model.privateReading, !model.account.offline, !model.revoked, model.book.card.safe,
                            let data = try? await model.account.session.request("api/v1/books/\(model.book.id)/thumbnail"),
                            !model.revoked, !Task.isCancelled else { return }
                        speechCover = UIImage(data: data)
                    }
                }
            }
            .task(id: model.options.hideTools && model.tools && !settings && !guiding && !previews && !layoutPanel && !searching) {
                guard model.options.hideTools, model.tools, !settings, !guiding, !previews, !layoutPanel, !searching else { return }
                do { try await Task.sleep(for: .milliseconds(model.book.text ? 5000 : 3200)) } catch { return }
                if model.selection.isEmpty { model.tools = false }
            }
            .statusBarHidden(model.options.full || !model.tools)
            .readerHorizontalBars()
            .onGeometryChange(for: FoldGeometry.self) { $0.foldGeometry } action: { fold = $0 }
            .sheet(isPresented: $settings) { SettingsPanel(options: model.options, text: model.book.text) }
            .onChange(of: model.options.comic.quality) {
                if !model.book.text, model.ready, !model.needsVerification, model.conflict == nil {
                    Task { await model.go(model.number, record: false) }
                }
            }
            .onChange(of: model.options.awake, initial: true) {
                UIApplication.shared.isIdleTimerDisabled = model.options.awake
            }
            .task {
                if resuming {
                    model.showAgain()
                } else {
                    if dock?.parked !== model { dock?.stop() }
                    await model.open(start)
                }
            }
            .onChange(
                of: model.hasContent && !model.needsVerification && phase == .active && !model.privateReading && model.conflict == nil,
                initial: true
            ) { _, visible in
                model.updateTracking(visible)
            }
            .onChange(of: phase) {
                if phase != .active && !model.account.offline {
                    model.needsVerification = true
                    showList = false
                    showDraft = false
                }
                let visible = phase == .active
                Task { await model.visibility(visible) }
            }
            .onChange(of: model.revoked) {
                if model.revoked {
                    showList = false
                    showDraft = false
                }
            }
            .onDisappear {
                UIApplication.shared.isIdleTimerDisabled = false
                if !model.minimized { model.close(foreground: phase == .active) }
            }
            .confirmationDialog(tr("删除这条标注？"), isPresented: present($unmark), presenting: unmark) { item in
                Button(tr("删除"), role: .destructive) {
                    Task { await model.apply(NoteChange(original: item, note: nil)) }
                }
            }
            .alert(tr("添加批注"), isPresented: $showDraft) {
                TextField(tr("笔记（可选）"), text: $model.draft)
                Button(tr("保存")) { Task { await model.save() } }
                Button(tr("取消"), role: .cancel) {}
            }
            .sheet(isPresented: $showList) {
                NavigationStack {
                    List {
                        if !model.pageHistory.isEmpty {
                            Section {
                                ForEach(Array(model.pageHistory.enumerated()), id: \.offset) { _, page in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(tr("第 # 页", page.position.number)).font(.subheadline.weight(.medium))
                                        Text(tr("版本 # · 共 # 页", page.version ?? "—", page.count.map(String.init) ?? "—"))
                                            .font(.caption).foregroundStyle(.secondary)
                                        Text(page.position.modified).font(.caption2).foregroundStyle(.secondary)
                                    }
                                    .padding(12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.18)))
                                    .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                                    .listRowSeparator(.hidden)
                                    .listRowBackground(Color.paper)
                                }
                            } header: {
                                Text(tr("保留的本机副本")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            }
                        }
                        if !model.uncertain.isEmpty {
                            Section {
                                ForEach(Array(model.uncertain.enumerated()), id: \.offset) { _, mark in
                                    Button {
                                        showList = false
                                        Task { await model.submit(mark, checkOnly: true) }
                                    } label: {
                                        Text(tr("回查 ") + (mark.note.isEmpty ? mark.href : mark.note))
                                            .font(.subheadline)
                                            .foregroundStyle(Color(uiColor: .label))
                                            .padding(12)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.18)))
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(model.account.offline || model.saving)
                                    .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                                    .listRowSeparator(.hidden)
                                    .listRowBackground(Color.paper)
                                }
                            } header: {
                                Text(tr("未确认 · 仅回查，不重复提交")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            }
                        }
                        if !model.drafts.isEmpty {
                            Section {
                                ForEach(Array(model.drafts.enumerated()), id: \.offset) { _, mark in
                                    VStack(alignment: .leading, spacing: 8) {
                                        Text(mark.note.isEmpty ? mark.href : mark.note)
                                            .font(.subheadline)
                                        HStack {
                                            Button(tr("仅回查")) {
                                                showList = false
                                                Task { await model.submit(mark, checkOnly: true) }
                                            }
                                            Button(tr("重新提交")) {
                                                showList = false
                                                Task { await model.submit(mark) }
                                            }
                                        }
                                        .buttonStyle(.bordered)
                                        .font(.caption)
                                    }
                                    .padding(12)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.18)))
                                    .disabled(model.account.offline || model.saving)
                                    .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                                    .listRowSeparator(.hidden)
                                    .listRowBackground(Color.paper)
                                }
                            } header: {
                                Text(tr("仅本机 · 待同步")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            }
                        }
                        if !model.preserved.isEmpty {
                            Section {
                                ForEach(Array(model.preserved.enumerated()), id: \.offset) { _, item in
                                    Text(item.note ?? item.original.note)
                                        .textSelection(.enabled)
                                        .font(.subheadline)
                                        .padding(12)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.18)))
                                        .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                                        .listRowSeparator(.hidden)
                                        .listRowBackground(Color.paper)
                                }
                            } header: {
                                Text(tr("保留的本机副本")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            }
                        }
                        if let pending = model.pendingChange {
                            Section {
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(pending.note ?? tr("删除标注")).font(.subheadline)
                                    if !pending.attempted {
                                        if !model.account.offline && !model.notes.contains(where: {
                                            $0.id == pending.original.id && $0.same(pending.original)
                                                && $0.lastModifiedDate == pending.original.lastModifiedDate
                                        }) {
                                            Text(tr("云端原记录已变更或缺失，请核对")).font(.caption).foregroundStyle(.red)
                                        }
                                        Button(tr("保留本机副本并解除待提交")) { model.resolveUnsent(pending, keep: true) }
                                            .buttonStyle(.bordered)
                                            .font(.caption)
                                        Button(tr("放弃未发送的修改"), role: .destructive) { model.resolveUnsent(pending, keep: false) }
                                            .buttonStyle(.bordered)
                                            .font(.caption)
                                    }
                                    Button(pending.attempted ? tr("仅回查") : tr("重试变更")) {
                                        showList = false
                                        Task { await model.apply(pending) }
                                    }
                                    .buttonStyle(.bordered)
                                    .font(.caption)
                                    .disabled(model.account.offline)
                                }
                                .padding(12)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.18)))
                                .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.paper)
                            } header: {
                                Text(tr("变更未确认")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            }
                        }
                        ForEach([tr("高亮"), tr("书签"), tr("笔记")], id: \.self) { category in
                            let items = model.notes.filter { $0.category == category }
                            if !items.isEmpty {
                                Section {
                                    ForEach(items) { note in
                                        Button {
                                            if let n = note.location(in: model.book) {
                                                model.focus = note.textHighlight.isEmpty ? nil : note
                                                jump(n, model.book.annotationFraction(n, note.progression))
                                            } else {
                                                model.error = tr("缺少定位信息")
                                                showList = false
                                            }
                                        } label: {
                                            NoteRow(note: note, book: model.book)
                                                .foregroundStyle(Color(uiColor: .label))
                                                .padding(12)
                                                .frame(maxWidth: .infinity, alignment: .leading)
                                                .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                                                .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.18)))
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.borderless)
                                        .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                                        .listRowSeparator(.hidden)
                                        .listRowBackground(Color.paper)
                                        .swipeActions {
                                            Button(tr("删除"), role: .destructive) { deleting = note }
                                            Button(tr("编辑")) {
                                                editing = note
                                                editText = note.note
                                            }
                                        }
                                    }
                                } header: {
                                    Text(category).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                                }
                            }
                        }
                        Section {
                            HStack(spacing: 8) {
                                Image(systemName: "magnifyingglass")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                TextField(tr("搜索目录"), text: $query)
                                    .font(.subheadline)
                                    .autocorrectionDisabled()
                                    .textInputAutocapitalization(.never)
                                if !query.isEmpty {
                                    Button {
                                        query = ""
                                    } label: {
                                        Image(systemName: "xmark.circle.fill")
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.18)))
                            .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 6, trailing: 16))
                            .listRowSeparator(.hidden)
                            .listRowBackground(Color.paper)

                            ForEach((1...model.book.count).filter { n in
                                query.isEmpty || (model.book.text ? model.book.entries[n - 1].title : String(n))
                                    .localizedCaseInsensitiveContains(query)
                            }, id: \.self) { n in
                                let active = n == model.number
                                Button {
                                    jump(n, 0)
                                } label: {
                                    HStack {
                                        Text(String(n))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(active ? Color.gold : Color(uiColor: .secondaryLabel))
                                        Text(model.book.text ? model.book.entries[n - 1].title : tr("第 # 页", n))
                                            .font(.subheadline.weight(active ? .semibold : .regular))
                                            .foregroundStyle(active ? Color.gold : Color(uiColor: .label))
                                            .lineLimit(2)
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(Color(uiColor: .secondaryLabel))
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                    .background(
                                        active ? Color.gold.opacity(0.14) : Color.panel,
                                        in: RoundedRectangle(cornerRadius: 12)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 12)
                                            .stroke(active ? Color.gold.opacity(0.45) : Color.secondary.opacity(0.18))
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.paper)
                            }
                        } header: {
                            Text(tr("目录")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        }
                    }
                    .listStyle(.plain)
                    .environment(\.defaultMinListRowHeight, 10)
                    .scrollContentBackground(.hidden)
                    .background(Color.paper)
                    .navigationTitle(tr("目录与书签"))
                    .toolbar { Button(tr("关闭")) { showList = false } }
                    .alert(tr("编辑笔记"), isPresented: present($editing), presenting: editing) { item in
                        TextField(tr("笔记"), text: $editText)
                        Button(tr("保存")) {
                            let change = NoteChange(original: item, note: editText)
                            showList = false
                            Task { await model.apply(change) }
                        }
                        Button(tr("取消"), role: .cancel) {}
                    } message: { item in
                        if !item.textHighlight.isEmpty { Text(item.textHighlight) }
                    }
                    .confirmationDialog(tr("删除这条标注？"), isPresented: present($deleting), presenting: deleting) { item in
                        Button(tr("删除"), role: .destructive) {
                            showList = false
                            Task { await model.apply(NoteChange(original: item, note: nil)) }
                        }
                    }
                }
            }
    }

    private func present(_ value: Binding<Annotation?>) -> Binding<Bool> {
        Binding(get: { value.wrappedValue != nil }, set: { if !$0 { value.wrappedValue = nil } })
    }

    private var selectionStatus: String {
        #if DEBUG && targetEnvironment(simulator)
        if AppWords.fixtureRun != nil {
            if !model.selection.isEmpty { return model.selection }
            return (model.selectionCleared ? "cleared." : "") + model.paintedColors
        }
        #endif
        return ""
    }

    private func select(_ marker: String, color: String = "#FFEB3B") {
        model.markChapter = model.number
        model.markColor = color
        model.marker = marker
        model.markedText = marker == "BOOKMARK" ? "" : model.selection
        model.before = model.web?.before ?? ""
        model.after = model.web?.after ?? ""
        model.draft = ""
        showDraft = true
    }

    func describe(_ point: Position?) -> String {
        guard let point else {
            return tr("已重置")
        }
        if model.book.text {
            return tr("第 # 章 #%", point.number, Int(point.fraction*100))
        }
        return tr("第 # 页", point.number)
    }

    func jump(_ n: Int, _ ratio: Double) {
        showList = false
        Task { await model.go(n, ratio: ratio) }
    }
}

private struct ReaderToolLabel: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        VStack(spacing: 4) {
            configuration.icon.font(.body)
            configuration.title
        }
        .frame(maxWidth: .infinity, minHeight: 44)
        .contentShape(Rectangle())
    }
}

struct PageSlider: View {
    let model: Reading
    let focusPage: Bool
    @State private var target: Double?
    var body: some View {
        let display = Int(target ?? Double(model.number))
        HStack {
            Text("\(display) / \(model.book.count)")
                .foregroundStyle(.secondary)
                .accessibilityIdentifier(model.ready && !model.loading ? "reader.ready.\(model.number)" : "reader.loading")
                .fixedSize().guideFocus(focusPage)
            Slider(
                value: Binding(get: { target ?? Double(model.number) }, set: { target = $0 }),
                in: 1...Double(model.book.count), step: 1
            ) { editing in
                if !editing, let target {
                    self.target = nil
                    Task { await model.go(Int(target)) }
                }
            }
            .tint(Color.gold)
            Text("\(100 * display / model.book.count)%")
                .foregroundStyle(.secondary)
        }.font(.caption.monospacedDigit())
            .disabled(!model.ready || model.loading || model.conflict != nil)
    }
}

struct TextPage: UIViewRepresentable {
    let host: ReaderWeb
    let layout: TextLayout
    var hingeGap: CGFloat = 0
    func makeUIView(context: Context) -> WKWebView {
        let view = host.web ?? host.makeView()
        DispatchQueue.main.async {
            if view.window != nil, !view.isFirstResponder {
                _ = view.becomeFirstResponder()
            }
        }
        return view
    }
    func updateUIView(_ view: WKWebView, context: Context) {
        if !view.isLoading {
            let gap = Int(hingeGap.rounded())
            view.evaluateJavaScript("setHingeGap(\(gap)); applyLayout(\(layout.script))")
        }
    }
}

struct ZoomPage: UIViewRepresentable {
    let image: UIImage
    let number: Int
    let fit: Int
    @Binding var zoomed: Bool

    final class Zoom: NSObject, UIScrollViewDelegate {
        let picture = UIImageView()
        var changed: (Bool) -> Void = { _ in }
        func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }
        func scrollViewDidZoom(_ view: UIScrollView) {
            (view as? Panel)?.centerContent()
            picture.accessibilityValue = "\(Int((view.zoomScale * 100).rounded()))%"
            changed(view.zoomScale > 1.01)
        }
    }

    final class Panel: UIScrollView {
        var picture: UIImageView?
        var fit = 0
        private var last = CGSize.zero
        private var momentaryZoom = false

        @objc func inspect(_ gesture: UILongPressGestureRecognizer) {
            switch gesture.state {
            case .began:
                guard zoomScale <= 1.01, let picture, !bounds.isEmpty else { return }
                let point = gesture.location(in: picture)
                guard picture.bounds.contains(point) else { return }
                momentaryZoom = true
                let target = ComicLayout.zoomRect(at: point, viewport: bounds.size, scale: 1.5,
                                                 content: picture.bounds.size)
                zoom(to: target, animated: true)
            case .cancelled, .failed, .ended:
                if momentaryZoom {
                    #if DEBUG && targetEnvironment(simulator)
                    if AppWords.fixtureRun != nil, zoomScale > 1.01, let picture {
                        let visible = convert(bounds, to: picture)
                        let left = Int((100 * visible.minX / picture.bounds.width).rounded())
                        let right = Int((100 * (picture.bounds.width - visible.maxX) / picture.bounds.width).rounded())
                        picture.accessibilityLabel = "inspected.\(Int((zoomScale * 100).rounded())).\(left).\(right)"
                    }
                    #endif
                    momentaryZoom = false
                    setZoomScale(minimumZoomScale, animated: true)
                }
            default: break
            }
        }

        override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
            if gesture === panGestureRecognizer && zoomScale <= 1.01 {
                let velocity = panGestureRecognizer.velocity(in: self)
                if abs(velocity.y) >= abs(velocity.x) && contentSize.height <= bounds.height + 1 {
                    return false
                }
                if abs(velocity.x) > abs(velocity.y) && contentSize.width <= bounds.width + 1 {
                    return false
                }
            }
            return super.gestureRecognizerShouldBegin(gesture)
        }

        func centerContent() {
            let x = max(0, (bounds.width - contentSize.width) / 2)
            let y = max(0, (bounds.height - contentSize.height) / 2)
            contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            guard let picture, let image = picture.image, bounds.size != last, !bounds.isEmpty else { return }
            last = bounds.size
            zoomScale = 1
            let x = last.width / image.size.width
            let y = last.height / image.size.height
            let scale = fit == 1 ? x : fit == 2 ? y : fit == 3 ? 1 : min(x,y)
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            picture.frame = CGRect(origin: .zero, size: size)
            contentSize = size
            centerContent()
            contentOffset = CGPoint(x: -contentInset.left, y: -contentInset.top)
        }
        func update(_ value: Int) {
            guard fit != value else { return }
            fit = value
            last = .zero
            setNeedsLayout()
        }
    }

    func makeCoordinator() -> Zoom { Zoom() }
    func makeUIView(context: Context) -> Panel {
        let view = Panel()
        view.maximumZoomScale = 5
        view.contentInsetAdjustmentBehavior = .never
        view.delegate = context.coordinator
        context.coordinator.changed = { zoomed = $0 }
        let picture = context.coordinator.picture
        picture.image = image
        picture.isAccessibilityElement = true
        picture.accessibilityTraits = .image
        picture.accessibilityLabel = tr("第 # 页", number)
        picture.accessibilityIdentifier = "comic.image.\(number)"
        picture.accessibilityValue = "100%"
        view.addGestureRecognizer(UILongPressGestureRecognizer(target: view, action: #selector(Panel.inspect(_:))))
        view.picture = picture
        view.addSubview(picture)
        return view
    }
    func updateUIView(_ view: Panel, context: Context) { view.update(fit) }
}
