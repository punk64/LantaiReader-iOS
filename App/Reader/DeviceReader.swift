import SwiftUI
import CryptoKit

actor DeviceContent {
    let document: LocalDocument
    init(_ book: LocalDocument) { document = book }
    func chapter(_ n: Int) throws -> Chapter { try document.chapter(n) }
    func image(_ n: Int, _ pixels: Int) throws -> CGImage { try document.page(n, pixels: pixels) }
}

struct DeviceReader: View {
    @State var item: DeviceBook
    let document: LocalDocument
    let incognito: Bool
    let save: (DeviceBook) throws -> Void
    let speech: Speech
    @Binding var minimized: Bool
    let exit: () -> Void
    @State private var selection = ""
    @State private var selectionCleared = false
    @State private var selectionBounds: SelectionBounds?
    @State private var options = ReaderOptions()
    @State private var content: DeviceContent?
    @State private var host: ReaderWeb?
    @State private var image: UIImage?
    @State private var dragging: Double?
    @State private var tools = true
    @State private var guide = 0
    @AppStorage("reader.guide", store: AppWords.preferences) private var textGuided = false
    private var guiding: Bool {
        requested == nil && (document.text ? host != nil && !textGuided : image != nil && !comicGuided)
    }
    private var stage: GuideStep? {
        GuideSequence.current(text: document.text, index: guide, visible: guiding)
    }
    private func finishGuide() {
        if document.text { textGuided = true } else { comicGuided = true }
        searching = false
    }
    @State private var searching = false
    @State private var viewportMarker = ""
    @State private var searchOrigin: DevicePosition?
    @State private var bookmarkFailed = false
    @AppStorage("reader.comicGuide", store: AppWords.preferences) private var comicGuided = false
    @State private var settings = false
    @State private var outline = false
    @State private var previews = false
    @State private var filter = ""
    @State private var error = ""
    @State private var requested: DevicePosition?
    @State private var token = UUID()
    @State private var job: Task<Void, Never>?
    @State private var fold = FoldGeometry(size: .zero, division: nil)
    @Environment(\.scenePhase) private var phase
    var count: Int { document.titles.count }
    var page: Int { item.position.page }

    private var renderedValue: String {
        #if DEBUG && targetEnvironment(simulator)
        if ProcessInfo.processInfo.environment["M6_RUN"] != nil {
            let bytes: Data
            if let host {
                bytes = Data(host.content.utf8)
            } else if let image, let raster = image.pngData() {
                bytes = raster
            } else {
                return ""
            }
            return Data(SHA256.hash(data: bytes)).base64EncodedString()
        }
        #endif
        return "\(page) / \(count)"
    }

    private func back() {
        switch ReaderBack.next(guide: guiding, panel: searching,
                               selection: !selection.isEmpty, speech: speech.playing,
                               tools: tools && document.text && error.isEmpty) {
        case .guide: finishGuide()
        case .panel: searching = false
        case .selection:
            host?.clearSelection()
        case .speech: speech.stop()
        case .tools: tools = false
        case .exit: exit()
        }
    }

    private func toggleBookmark() {
        guard !incognito else { return }
        do {
            item = try item.togglingBookmark(save: save)
            bookmarkFailed = false
        } catch {
            bookmarkFailed = true
        }
    }

    var body: some View {
        VStack(spacing: 10) {
            if tools || !error.isEmpty {
                HStack {
                    Button(tr("返回"), action: back).guideFocus(stage == .back)
                    Spacer()
                    VStack {
                        Text(item.title).lineLimit(1)
                        if document.text && document.labels.indices.contains(page - 1) {
                            Text(document.labels[page - 1]).font(.caption).lineLimit(1)
                                .accessibilityValue(AppWords.fixtureRun == nil || selection.isEmpty ? viewportMarker : "selected." + selection)
                                .accessibilityIdentifier("local.chapter.\(page)")
                        }
                    }.guideFocus(stage == .title || stage == .chapter)
                    Spacer()
                    Button {
                        guide = 0
                        if document.text { textGuided = false } else { comicGuided = false }
                    } label: {
                        Image(systemName: "questionmark.circle")
                    }.accessibilityLabel(tr("阅读引导")).guideFocus(stage == .guide)
                    if document.text {
                        Button(tr("搜索正文")) { searching.toggle() }.guideFocus(stage == .search)
                    }
                    Button(tr("目录")) { outline = true }.guideFocus(stage == .contents || stage == .annotations)
                }
                if searching, let host, let content {
                    TextSearch(host: host, page: page, count: count) { n in
                        try await content.chapter(n)
                    } jump: { hit in
                        searchOrigin = searchOrigin ?? item.position
                        searching = false
                        go(DevicePosition(page: hit.id), match: hit)
                    }.disabled(speech.playing).guideFocus(stage == .searchField)
                }
            }
            if let origin = searchOrigin, tools {
                Button(tr("返回搜索前位置")) { go(origin) }
            }
            if !error.isEmpty {
                Text(error).foregroundStyle(.red)
                Button(tr("重试当前页")) { go(requested ?? item.position) }
            }
            ZStack {
                if let host {
                    TextPage(host: host, layout: options.text, hingeGap: fold.textColumnGap)
                        .id(ObjectIdentifier(host))
                    if !selection.isEmpty, let bounds = selectionBounds, !speech.playing {
                        SelectionPalette(bounds: bounds, canWrite: false, highlight: { _ in },
                                         underline: {}, note: {}, copy: {
                            UIPasteboard.general.string = selection
                            host.clearSelection { selectionCleared = true }
                        }, speak: { narrate(host) }, speakOnce: { narrate(host, onlySelection: true) },
                                         cancel: { host.clearSelection { selectionCleared = true } })
                    }
                } else if let image {
                    ComicCanvas(
                        page: page, count: count, image: image, layout: options.comic, fetch: fetch,
                        jump: { go(DevicePosition(page: $0)) }, toggle: { tools.toggle() }, previews: $previews)

                } else if error.isEmpty {
                    ProgressView()
                }
                if stage == .zones { TouchZones(text: document.text) }
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
                .guideFocus(stage == .zones || stage == .gestures || stage == .selection)
            if tools {
                if guiding {
                    GuidePanel(step: stage, options: options, speech: speech, page: page,
                               count: count, labels: document.labels, bookmarks: Set(item.bookmarks.map(\.page)).sorted(),
                               fetch: fetch, jump: { n in
                                   finishGuide()
                                   go(DevicePosition(page: n))
                               }, reset: { guide = 0 }, close: finishGuide)
                }
                if !document.text && count > 1 {
                    Slider(
                        value: Binding(get: { dragging ?? Double(page) }, set: { dragging = $0 }),
                        in: 1...Double(count), step: 1
                    ) { editing in
                        if !editing, let value = dragging {
                            dragging = nil
                            go(DevicePosition(page: Int(value)))
                        }
                    }
                    .tint(Color.gold)
                    .guideFocus(stage == .percentage)
                }
                HStack {
                    Button(tr("上一") + (document.text ? tr("章") : tr("页"))) { turn(-1) }.disabled(page <= 1).guideFocus(stage == .previous)
                    Spacer()
                    Text("\(Int(dragging ?? Double(page))) / \(count)")
                        .accessibilityIdentifier(requested == nil && (host != nil || image != nil)
                            ? "local.ready.\(page)" : "local.loading")
                        .accessibilityValue(renderedValue + (AppWords.fixtureRun != nil && selectionCleared ? ".cleared" : "")).guideFocus(stage == .page || stage == .position)
                    Spacer()
                    if page == count {
                        Button(tr("读完")) {
                            item.position.fraction = 1
                            persist()
                        }
                    } else {
                        Button(document.text ? tr("下一章") : tr("下一页")) { turn(1) }.guideFocus(stage == .next || stage == .nextChapter)
                    }
                }
                HStack {
                    if let host, !speech.playing {
                        if selection.isEmpty {
                            NarrationButton(host: host) { narrate(host, visible: $0) }.guideFocus(stage == .speak)
                            if !incognito, let saved = item.voice {
                                Button {
                                    go(DevicePosition(page: saved.chapter, offset: saved.offset), resumeVoice: saved)
                                } label: {
                                    Image(systemName: "play.circle")
                                }.accessibilityLabel(tr("从上次朗读处继续"))
                            }
                        } else {
                            Menu(tr("朗读")) {
                                Button(tr("从选区开始")) { narrate(host) }
                                Button(tr("仅读所选")) { narrate(host, onlySelection: true) }
                            }
                        }
                    }
                    if !document.text {
                        Button(tr("缩略图")) { previews = true }.guideFocus(stage == .thumbs)
                    }
                    Button(document.text ? tr("阅读偏好") : tr("画质与版式")) { settings = true }
                        .guideFocus(stage == .qualityPanel || stage == .preferences)
                    Spacer()
                    if incognito {
                        Text(tr("隐身"))
                    } else {
                        Button(item.bookmarks.contains(item.position) ? tr("取消书签") : tr("加入书签"),
                               action: toggleBookmark)
                            .disabled(requested != nil || !error.isEmpty).guideFocus(stage == .bookmark)

                    }
                }.guideFocus(stage == .toolbar)
            }
        }.padding(.horizontal, 12).background(Color.paper)
            .overlay(alignment: .bottom) {
                if !tools || stage == .collapsed {
                    Text("\(page) / \(count)").font(.caption).padding(6)
                        .background(.thinMaterial, in: Capsule()).allowsHitTesting(false).guideFocus(stage == .collapsed)
                }
            }
            .onChange(of: stage) { old, next in
                if old == .searchField || next == .searchField { searching = next == .searchField }
            }
            .readerGuide(guiding, steps: document.text ? GuideSequence.text : GuideSequence.comic,
                         step: $guide, close: finishGuide)
            .overlay {
                if speech.playing && !minimized {
                    SpeechBar(speech: speech, minimize: incognito || speech.run.isSelection ? nil : {
                        minimized = true
                    }, cover: item.cover.flatMap { UIImage(data: $0) })
                }
            }
            .onChange(of: minimized) {
                UIApplication.shared.isIdleTimerDisabled = !minimized && options.awake
            }
            .overlay(alignment: .topLeading) {
                if !tools && error.isEmpty { BackCorner(action: back) }
            }
            .accessibilityAction(.escape, back)
            .alert(Failure.storage.localizedDescription, isPresented: $bookmarkFailed) {
                Button(tr("重试"), action: toggleBookmark)
                Button(tr("取消"), role: .cancel) {}
            }
            .task(id: options.hideTools && tools && !settings && !guiding && !previews && !searching) {
                guard options.hideTools, tools, !settings, !guiding, !previews, !searching else { return }
                do { try await Task.sleep(for: .milliseconds(document.text ? 5000 : 3200)) } catch { return }
                if selection.isEmpty { tools = false }
            }
            .statusBarHidden(!minimized && (options.full || !tools))
            .readerHorizontalBars()
            .onGeometryChange(for: FoldGeometry.self) { $0.foldGeometry } action: { fold = $0 }
            .onAppear {
                content = DeviceContent(document)
                UIApplication.shared.isIdleTimerDisabled = options.awake
                go(item.position)
            }
            .onChange(of: options.awake) { UIApplication.shared.isIdleTimerDisabled = options.awake }
            .onChange(of: options.comic.quality) { go(item.position) }
            .onChange(of: phase) { if phase != .active { persist() } }
            .onDisappear {
                token = UUID()
                speech.stop()
                job?.cancel()
                host?.close()
                UIApplication.shared.isIdleTimerDisabled = false
            }
            .sheet(isPresented: $settings) { SettingsPanel(options: options, text: document.text) }
            .sheet(isPresented: $outline) {
                NavigationStack {
                    List {
                        Section {
                            ForEach(Array(item.bookmarks.enumerated()), id: \.offset) { _, point in
                                Button {
                                    outline = false
                                    go(point)
                                } label: {
                                    HStack {
                                        Text(tr("第 # 项 · #%", point.page, Int(point.fraction * 100)))
                                            .font(.subheadline)
                                            .foregroundStyle(Color(uiColor: .label))
                                        Spacer()
                                        Image(systemName: "bookmark.fill")
                                            .font(.caption)
                                            .foregroundStyle(Color.gold)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 10)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.18)))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.borderless)
                                .accessibilityIdentifier("bookmark.\(point.page)")
                                .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.paper)
                            }
                        } header: {
                            Text(tr("本机书签")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        }
                        Section {
                            HStack(spacing: 8) {
                                Image(systemName: "magnifyingglass")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                TextField(tr("搜索目录"), text: $filter)
                                    .font(.subheadline)
                                    .autocorrectionDisabled()
                                    .textInputAutocapitalization(.never)
                                if !filter.isEmpty {
                                    Button {
                                        filter = ""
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

                            ForEach(
                                document.titles.indices.filter {
                                    filter.isEmpty
                                        || document.labels[$0].localizedCaseInsensitiveContains(filter)
                                }, id: \.self
                            ) { i in
                                let active = i + 1 == page
                                Button {
                                    outline = false
                                    go(DevicePosition(page: i + 1))
                                } label: {
                                    HStack {
                                        Text(document.labels[i])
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
                                    .frame(maxWidth: .infinity, alignment: .leading)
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
                    .toolbar { Button(tr("关闭")) { outline = false } }
                }
            }
    }

    func persist() {
        guard !incognito else { return }
        do { try save(item) } catch { self.error = Failure.storage.localizedDescription }
    }

    func turn(_ step: Int) {
        if step == 0 {
            tools.toggle()
            return
        }
        let n = document.text ? page + step : options.comic.turn(page, step, count: count)
        if n != page { go(DevicePosition(page: n)) }
    }

    func fetch(_ n: Int, pixels: Int) async throws -> UIImage {
        guard let content else { throw CancellationError() }
        return UIImage(cgImage: try await content.image(n, pixels))
    }

    func narrate(_ web: ReaderWeb, onlySelection: Bool = false, visible: Int? = nil) {
        let id = token
        let run = speech.run.start(selection: onlySelection)
        let resume = incognito ? nil : item.voice?.verifiedOffset(in: web.content, chapter: page)
        let start = visible ?? web.selectionStart ?? resume ?? web.offset ?? 0
        var point = SpeechBookmark(chapter: page, text: web.content)
        let range = onlySelection ? NSRange(location: start, length: selection.utf16.count) : nil
        speech.failed = { error = $0 }
        speech.highlight = { [weak web] line in
            guard id == token, let web else { return }
            web.web?.evaluateJavaScript("spokenRange(\(line.location),\(NSMaxRange(line)))")
            if !onlySelection, line.length > 0 {
                if !incognito {
                    point.offset = line.location
                    item.voice = point
                }
                item.position = DevicePosition(
                    page: page, offset: line.location,
                    fraction: Double(line.location) / Double(max(1, web.content.utf16.count)))
                persist()
            }
        }
        speech.next = {
            guard id == token else { return }
            switch speech.run.complete(run, atEnd: page == count) {
            case .advance: go(DevicePosition(page: page + 1), carry: run)
            case .stop, .finishBook: speech.stop()
            case .ignore: break
            }
        }
        speech.speak(Narration(web.content, offset: start, selection: range), title: item.title)
    }

    func go(_ position: DevicePosition, carry: UUID? = nil, match: ChapterHit? = nil,
            fragment: String? = nil, resumeVoice: SpeechBookmark? = nil) {
        let n = position.page
        guard n > 0, n <= count, let content else { return }
        viewportMarker = ""
        requested = position
        if carry == nil { speech.stop() }
        selection = ""
        token = UUID()
        let id = token
        job?.cancel()
        error = ""
        job = Task {
            do {
                if document.text {
                    let chapter = try await content.chapter(n)
                    guard token == id else { return }
                    let web = ReaderWeb(
                        bookID: "local", chapter: chapter, fraction: position.fraction,
                        fontSize: options.text.font, offset: position.offset, layout: options.text, chapterCount: count)
                    web.active = { token == id }
                    web.onViewport = { if token == id { viewportMarker = $0 } }
                    web.neighbor = { target in
                        guard token == id, (1...count).contains(target), options.text.columns == 0 else { throw CancellationError() }
                        return try await content.chapter(target)
                    }
                    web.onCross = { [weak web] target, fraction in
                        guard token == id, let web else { return }
                        speech.stop()
                        item.position = DevicePosition(page: target, offset: web.offset, fraction: fraction)
                        persist()
                    }
                    web.onTurn = { turn($0) }
                    web.onLink = { href in
                        if let target = ChapterLink.target(
                            href, current: document.titles[page - 1], entries: document.titles)
                        {
                            go(DevicePosition(page: target), fragment: ChapterLink.fragment(href))
                        }
                    }
                    web.onSelection = { value in
                        guard token == id else { return }
                        if !value.isEmpty { selectionCleared = false }
                        selection = value
                    }
                    web.onBounds = { selectionBounds = $0 }
                    web.onFailure = {
                        if token == id {
                            speech.stop()
                            error = tr("正文或插图无法显示")
                        }
                    }
                    web.onText = { [weak web] _ in
                        guard token == id, error.isEmpty else { return }
                        requested = nil
                        if let resumeVoice {
                            guard !incognito, let web,
                                let offset = resumeVoice.verifiedOffset(in: web.content, chapter: n) else {
                                error = tr("正文已变化，无法恢复朗读位置。")
                                return
                            }
                            item.position = position
                            narrate(web, visible: offset)
                            return
                        }
                        if let fragment {
                            Task {
                                let found = try? await web?.jump(fragment: fragment)
                                if id == token, found != true { error = tr("缺少定位信息") }
                            }
                            return
                        }
                        if let match {
                            Task {
                                let found = try? await web?.locate(match)
                                if id == token, found != true { error = tr("未找到") }
                            }
                            return
                        }
                        item.position = position
                        if searchOrigin == position { searchOrigin = nil }
                        persist()
                        if let carry, carry == speech.run.id, speech.playing, let web { narrate(web, visible: 0) }
                    }
                    web.onScroll = { [weak web] fraction in
                        guard token == id, error.isEmpty else { return }
                        item.position = DevicePosition(page: web?.currentChapter ?? n, offset: web?.offset, fraction: fraction)
                        persist()
                    }
                    host?.close()
                    host = web
                } else {
                    let next = try await fetch(n, pixels: options.comic.pixels)
                    guard token == id else { return }
                    requested = nil
                    image = next
                    item.position = position
                    persist()
                }
            } catch is CancellationError { return } catch {
                if token == id {
                    speech.stop()
                    self.error = error.localizedDescription
                }
            }
        }
    }
}
