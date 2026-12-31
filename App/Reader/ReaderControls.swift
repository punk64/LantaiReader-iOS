import SwiftUI

@MainActor @Observable
final class ReaderOptions {
    var hideTools = AppWords.preferences.bool(forKey: "reader.hideTools") {
        didSet { AppWords.preferences.set(hideTools, forKey: "reader.hideTools") }
    }
    var share = AppWords.preferences.bool(forKey: "reader.share") {
        didSet { AppWords.preferences.set(share, forKey: "reader.share") }
    }
    var text: TextLayout { didSet { save(text, "text") } }
    var comic: ComicLayout { didSet { save(comic, "comic") } }
    var awake = AppWords.preferences.bool(forKey: "reader.awake") {
        didSet { AppWords.preferences.set(awake, forKey: "reader.awake") }
    }
    var full = AppWords.preferences.bool(forKey: "reader.full") {
        didSet { AppWords.preferences.set(full, forKey: "reader.full") }
    }
    init() {
        text = Self.read("text") ?? TextLayout()
        comic = Self.read("comic") ?? ComicLayout()
    }

    func persistAndCheck() -> Bool {
        save(text, "text")
        save(comic, "comic")
        let stored = ReaderOptions()
        return stored.text == text && stored.comic == comic && stored.share == share
            && stored.awake == awake && stored.full == full && stored.hideTools == hideTools
    }

    private static func read<T: Decodable>(_ key: String) -> T? {
        guard let data = AppWords.preferences.data(forKey: "reader." + key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
    private func save<T: Encodable>(_ value: T, _ key: String) {
        AppWords.preferences.set(try? JSONEncoder().encode(value), forKey: "reader." + key)
    }
}

struct HarmonyChoiceBar<Value: Hashable>: View {
    let items: [(Value, String)]
    @Binding var selection: Value
    var scrollable = false

    var body: some View {
        Group {
            if scrollable {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        buttons(expand: false)
                    }
                    .padding(3)
                }
            } else {
                HStack(spacing: 4) {
                    buttons(expand: true)
                }
                .padding(3)
            }
        }
        .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.22)))
    }

    @ViewBuilder private func buttons(expand: Bool) -> some View {
        ForEach(items, id: \.0) { value, label in
            let selected = selection == value
            Button {
                selection = value
            } label: {
                Text(label)
                    .font(.caption.weight(selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.gold : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .padding(.horizontal, expand ? 4 : 10)
                    .frame(maxWidth: expand ? .infinity : nil, minHeight: 34)
                    .background(
                        selected ? Color.gold.opacity(0.18) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .stroke(selected ? Color.gold.opacity(0.45) : Color.clear)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selected ? .isSelected : [])
        }
    }
}

struct HarmonySegment: View {
    let labels: [String]
    @Binding var selection: Int

    var body: some View {
        HarmonyChoiceBar(
            items: labels.indices.map { ($0, labels[$0]) },
            selection: $selection
        )
    }
}

struct SettingsPanel: View {
    @Bindable var options: ReaderOptions
    let text: Bool
    var combined = false
    @Environment(\.dismiss) private var dismiss
    @State private var reset = false
    @State private var feedback = ""

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if combined || !text {
                        sectionHeader(tr("漫画"))
                        card {
                            segmentRow(tr("阅读模式"), [tr("单页"), tr("双页"), tr("长条"), tr("分页")], $options.comic.mode)
                            segmentRow(tr("画面适应"), [tr("适应"), tr("满宽"), tr("满高"), tr("原始")], $options.comic.fit)
                            segmentRow(tr("画质"), [tr("省流"), tr("标准"), tr("高清")], $options.comic.quality)
                            segmentRow(tr("页边距"), [tr("无"), tr("窄"), tr("标准"), tr("宽")], $options.comic.margin)
                            VStack(alignment: .leading, spacing: 6) {
                                Text(tr("翻页方向")).font(.caption).foregroundStyle(.secondary)
                                HarmonyChoiceBar(
                                    items: [(false, tr("从左往右")), (true, tr("从右向左"))],
                                    selection: $options.comic.reverse
                                )
                            }
                            Divider().opacity(0.4)
                            Toggle(tr("裁白边"), isOn: $options.comic.crop).tint(Color.gold)
                            Divider().opacity(0.4)
                            Toggle(tr("校色"), isOn: $options.comic.color).tint(Color.gold)
                            Text(tr("点两侧翻页，点中央切换工具栏。分页模式支持左右滑动，单页和双页可双指缩放。"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                    if combined || text {
                        sectionHeader(tr("正文"))
                        card {
                            segmentRow(tr("显示"), [tr("滚动"), tr("分页"), tr("双栏")], $options.text.columns)
                            sliderRow(
                                labelKey: "字号 #",
                                accessibilityTitle: tr("字号 #", Int(options.text.font)),
                                value: $options.text.font,
                                range: 14...32,
                                step: 1,
                                display: "\(Int(options.text.font))px"
                            )
                            sliderRow(
                                labelKey: "行距 #",
                                accessibilityTitle: tr("行距 #", options.text.spacing),
                                value: $options.text.spacing,
                                range: 1.1...2.6,
                                step: 0.05,
                                display: options.text.spacing.formatted(
                                    .number.precision(.fractionLength(2)).locale(AppWords.locale)
                                )
                            )
                            sliderRow(
                                labelKey: "版心 # 字",
                                accessibilityTitle: tr("版心 # 字", Int(options.text.width)),
                                value: $options.text.width,
                                range: 12...52,
                                step: 1,
                                display: "\(Int(options.text.width))"
                            )
                            segmentRow(tr("字体"), [tr("衬线"), tr("系统"), tr("圆体"), tr("等宽")], $options.text.family)
                            segmentRow(tr("主题"), [tr("随系统"), tr("白纸"), tr("豆绿"), tr("夜间")], $options.text.theme)
                            segmentRow(tr("段距"), [tr("紧"), tr("中"), tr("宽")], $options.text.gap)
                            Divider().opacity(0.4)
                            Toggle(tr("原书样式"), isOn: $options.text.original).tint(Color.gold)
                            Divider().opacity(0.4)
                            Toggle(tr("首行缩进"), isOn: $options.text.indent).tint(Color.gold)
                            Divider().opacity(0.4)
                            Toggle(tr("边缘点按翻页"), isOn: $options.text.taps).tint(Color.gold)
                            Divider().opacity(0.4)
                            Toggle(tr("从右向左"), isOn: $options.text.reverse)
                                .tint(Color.gold)
                                .disabled(options.text.columns == 0)
                        }
                    }
                    card {
                        Toggle(tr("屏幕常亮"), isOn: $options.awake).tint(Color.gold)
                        Divider().opacity(0.4)
                        Toggle(tr("自动隐藏工具栏"), isOn: $options.hideTools).tint(Color.gold)
                        Divider().opacity(0.4)
                        Toggle(tr("跨端偏好"), isOn: $options.share).tint(Color.gold)
                        if options.share {
                            Text(tr("仅保存开关，尚未同步到其他设备。"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Divider().opacity(0.4)
                        Toggle(tr("全屏"), isOn: $options.full).tint(Color.gold)
                    }
                    if combined {
                        Button {
                            feedback = options.persistAndCheck() ? tr("已保存") : Failure.storage.localizedDescription
                        } label: {
                            Text(tr("保存"))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .frame(maxWidth: .infinity, minHeight: 42)
                                .background(Color.gold, in: RoundedRectangle(cornerRadius: 11))
                        }
                        .buttonStyle(.plain)
                        if !feedback.isEmpty {
                            Text(feedback)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                    }
                    Button {
                        reset = true
                    } label: {
                        Text(tr("恢复默认"))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(Color.panel, in: RoundedRectangle(cornerRadius: 11))
                            .overlay(RoundedRectangle(cornerRadius: 11).stroke(Color.red.opacity(0.45)))
                    }
                    .buttonStyle(.plain)
                }
                .padding(16)
            }
            .background(Color.paper)
            .navigationTitle(tr("阅读偏好"))
            .navigationBarTitleDisplayMode(.inline)
            .onChange(of: options.text) { feedback = "" }
            .onChange(of: options.comic) { feedback = "" }
            .onChange(of: [options.awake, options.full, options.hideTools, options.share]) { feedback = "" }
            .toolbar { Button(tr("完成")) { dismiss() } }
            .confirmationDialog(tr("恢复当前阅读偏好？"), isPresented: $reset) {
                Button(tr("恢复默认"), role: .destructive) {
                    if text || combined {
                        options.text = TextLayout()
                    }
                    if !text || combined {
                        options.comic = ComicLayout()
                    }
                    options.awake = false
                    options.hideTools = false
                    options.share = false
                    options.full = false
                }
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 17, weight: .semibold))
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            content()
        }
        .font(.subheadline)
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))
    }

    private func segmentRow(_ title: String, _ labels: [String], _ value: Binding<Int>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HarmonySegment(labels: labels, selection: value)
        }
    }

    private func sliderRow(
        labelKey: String,
        accessibilityTitle: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        display: String
    ) -> some View {
        let template = AppWords.bundles[AppWords.language]?
            .localizedString(forKey: labelKey, value: labelKey, table: nil) ?? labelKey
        let prefix = template
            .components(separatedBy: "#")
            .first?
            .trimmingCharacters(in: CharacterSet(charactersIn: " ·")) ?? accessibilityTitle
        return HStack(spacing: 10) {
            Text(prefix)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(width: 58, alignment: .leading)
            Slider(value: value, in: range, step: step)
                .tint(Color.gold)
                .accessibilityLabel(accessibilityTitle)
            Text(display)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 44, alignment: .trailing)
        }
    }
}

struct TextSearch: View {
    let host: ReaderWeb
    let page: Int
    let count: Int
    let fetch: (Int) async throws -> Chapter
    let jump: (ChapterHit) -> Void
    @State private var continuation: ChapterHit?
    @State private var query = ""
    @State private var matches: [ChapterHit] = []
    @State private var searched = 0
    @State private var message = ""
    @State private var job: Task<Void, Never>?
    @State private var busy = false
    @State private var key = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(tr("搜索正文"), text: $query)
                        .font(.subheadline)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .onSubmit(search)
                        .accessibilityIdentifier("reader.search.query")
                    if !query.isEmpty {
                        Button {
                            query = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(tr("取消"))
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.22)))

                if busy {
                    Button {
                        cancel()
                    } label: {
                        Text(tr("取消"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.paper, in: RoundedRectangle(cornerRadius: 9))
                            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.secondary.opacity(0.24)))
                    }
                    .buttonStyle(.plain)
                } else {
                    Button(action: search) {
                        Text(tr("查找下一个"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(query.isEmpty ? .secondary : Color.gold)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                query.isEmpty ? Color.paper : Color.gold.opacity(0.14),
                                in: RoundedRectangle(cornerRadius: 9)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 9).stroke(
                                    query.isEmpty ? Color.secondary.opacity(0.22) : Color.gold.opacity(0.4)
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(query.isEmpty)

                    Menu {
                        Button(tr("查找下一个")) { otherChapter() }
                        Button(tr("全书搜索")) { otherChapter(all: true) }
                    } label: {
                        Text(tr("跨章"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(query.isEmpty ? .secondary : Color(uiColor: .label))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(Color.paper, in: RoundedRectangle(cornerRadius: 9))
                            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.secondary.opacity(0.24)))
                    }
                    .disabled(query.isEmpty)
                }
            }
            if busy {
                ProgressView(value: Double(searched), total: Double(max(1, count)))
                    .tint(Color.gold)
            }
            if !matches.isEmpty {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(matches.enumerated()), id: \.offset) { _, hit in
                            Button {
                                cancel()
                                jump(hit)
                            } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Text("\(hit.id)")
                                        .font(.caption.weight(.semibold).monospacedDigit())
                                        .foregroundStyle(Color.gold)
                                    Text(hit.excerpt)
                                        .font(.caption)
                                        .foregroundStyle(Color(uiColor: .label))
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                    Spacer(minLength: 0)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 8)
                                .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.18)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(maxHeight: 140)
            }
            if !busy, let continuation {
                Button {
                    otherChapter(all: true, after: continuation)
                } label: {
                    Text(tr("下一页"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.gold)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Color.paper, in: RoundedRectangle(cornerRadius: 9))
                        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.gold.opacity(0.35)))
                }
                .buttonStyle(.plain)
            }
            if !message.isEmpty {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
        .padding(.horizontal, 12)
            .onChange(of: query) { cancel() }
            .onChange(of: page) { cancel() }
            .onChange(of: ObjectIdentifier(host)) { cancel() }
            .onDisappear { cancel() }
    }

    func cancel() {
        key = UUID()
        matches = []
        continuation = nil
        searched = 0
        job?.cancel()
        job = nil
        busy = false
        message = ""
    }

    func search() {
        cancel()
        let id = key
        job = Task {
            let found = try? await host.find(query)
            if key == id, found != true { message = tr("未找到") }
        }
    }

    func otherChapter(all: Bool = false, after cursor: ChapterHit? = nil) {
        cancel()
        let id = key
        busy = true
        job = Task {
            defer { if key == id { busy = false } }
            do {
                let first = all ? (cursor?.id ?? 1) - 1 : 1
                for step in first..<count {
                    try Task.checkCancellation()
                    guard key == id, host.active() else { return }
                    let n = all ? step + 1 : (page + step - 1) % count + 1
                    let chapter = try await fetch(n)
                    let text = try await ReaderWeb.searchableText(chapter)
                    guard key == id, host.active() else { return }
                    searched += 1
                    var start = 0
                    if let cursor, cursor.id == n {
                        guard cursor.matches(text) else { throw Failure.uncertain }
                        start = cursor.offset + cursor.query.utf16.count
                    }
                    let batch = ChapterHit.batch(chapter: n, text: text, query: query,
                                                 from: start, limit: all ? 101 - matches.count : 1)
                    if !all, let hit = batch.first {
                        jump(hit)
                        return
                    }
                    matches += batch
                    if matches.count > 100 {
                        matches.removeLast()
                        continuation = matches.last
                        return
                    }
                }
                if matches.isEmpty { message = tr("未找到") }
            } catch {
                if key == id { message = error.localizedDescription }
            }
        }
    }
}

struct ComicCanvas: View {
    let page: Int
    let count: Int
    let image: UIImage
    let layout: ComicLayout
    let fetch: (Int, Int) async throws -> UIImage
    let jump: (Int) -> Void
    let toggle: () -> Void
    @Binding var previews: Bool
    @State private var visible: Int?
    @State private var magnified = Set<Int>()
    @GestureState(resetTransaction: Transaction(animation: .spring(duration: 0.22)))
    private var translation: CGFloat = 0

    private var zoomed: Bool { !magnified.isEmpty }

    private func zoom(_ number: Int) -> Binding<Bool> {
        Binding(get: { magnified.contains(number) }, set: { value in
            if value {
                magnified.insert(number)
            } else {
                magnified.remove(number)
            }
        })
    }

    var body: some View {
        GeometryReader { proxy in
            let fold = proxy.foldGeometry
            if layout.mode == 2 {
                ScrollView {
                    LazyVStack(spacing: layout.inset) {
                        ForEach(1...count, id: \.self) { n in
                            ComicTile(
                                number: n, current: n == page ? image : nil, layout: layout, fetch: fetch,
                                zoomed: zoom(n)
                            )
                            .id(n)
                        }
                    }.scrollTargetLayout()
                }.scrollPosition(id: $visible, anchor: .top)
                    .onAppear { visible = page }
                    .onChange(of: page) { if visible != page { visible = page } }
                    .onChange(of: visible) { _, value in
                        if let value, value != page { jump(value) }
                    }
                    .onTapGesture { if !zoomed { toggle() } }
                    .onChange(of: proxy.size) { old, new in
                        if abs(old.width - new.width) > 40 || abs(old.height - new.height) > 40 {
                            magnified.removeAll()
                        }
                    }
            } else {
                let first = layout.first(page)
                let last = layout.mode == 1 && first > 1 ? min(count, first + 1) : first
                let spread = fold.posture == .bookSpread && first != last
                Group {
                    if spread, let left = fold.leftPaneWidth, let right = fold.rightPaneWidth {
                        HStack(spacing: max(layout.inset, fold.hingeGap)) {
                            ComicTile(
                                number: first, current: first == page ? image : nil, layout: layout,
                                fetch: fetch, zoomed: zoom(first)
                            )
                            .frame(width: max(1, left - layout.inset))
                            ComicTile(
                                number: last, current: last == page ? image : nil, layout: layout,
                                fetch: fetch, zoomed: zoom(last)
                            )
                            .frame(width: max(1, right - layout.inset))
                        }
                    } else {
                        HStack(spacing: layout.inset) {
                            ForEach(first...last, id: \.self) { n in
                                ComicTile(
                                    number: n, current: n == page ? image : nil, layout: layout, fetch: fetch,
                                    zoomed: zoom(n))
                            }
                        }
                    }
                }
                .environment(\.layoutDirection, layout.reverse ? .rightToLeft : .leftToRight)
                .padding(layout.inset)
                .offset(x: translation)
                .contentShape(Rectangle())
                .onChange(of: proxy.size) { old, new in
                    if abs(old.width - new.width) > 40 || abs(old.height - new.height) > 40 {
                        magnified.removeAll()
                    }
                }
                .simultaneousGesture(
                    SpatialTapGesture().onEnded { event in
                        guard !zoomed else { return }
                        let x = event.location.x / max(1, proxy.size.width)
                        if x > 0.30 && x < 0.70 { toggle() } else { turn(x < 0.5 ? -1 : 1) }
                    }
                )
                .simultaneousGesture(
                    DragGesture(minimumDistance: 12)
                        .updating($translation) { event, state, _ in
                            state = layout.swipe(page: page, count: count, translation: event.translation,
                                                 width: proxy.size.width, zoomed: zoomed, released: false).offset
                        }
                        .onEnded { event in
                            let result = layout.swipe(page: page, count: count, translation: event.translation,
                                                      width: proxy.size.width, zoomed: zoomed, released: true)
                            if result.target != page { jump(result.target) }
                        })
            }
        }.clipped().contrast(layout.color ? 1.15 : 1).saturation(layout.color ? 1.18 : 1)
            .sheet(isPresented: $previews) {
                NavigationStack {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 92), spacing: 10)], spacing: 10) {
                                ForEach(1...count, id: \.self) { n in
                                    let selected = n == page
                                    Button {
                                        previews = false
                                        jump(n)
                                    } label: {
                                        VStack(spacing: 6) {
                                            PreviewTile(number: n, fetch: fetch)
                                                .frame(height: 114)
                                                .frame(maxWidth: .infinity)
                                                .background(Color.paper, in: RoundedRectangle(cornerRadius: 8))
                                                .clipShape(RoundedRectangle(cornerRadius: 8))
                                            Text(String(n))
                                                .font(.caption.monospacedDigit().weight(selected ? .semibold : .regular))
                                                .foregroundStyle(selected ? Color.gold : .secondary)
                                        }
                                        .padding(6)
                                        .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 12).stroke(
                                                selected ? Color.gold : Color.secondary.opacity(0.18),
                                                lineWidth: selected ? 1.5 : 1
                                            )
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .id(n)
                                }
                            }
                            .padding(16)
                        }
                        .background(Color.paper)
                        .onAppear { proxy.scrollTo(page, anchor: .center) }
                    }
                    .navigationTitle(tr("缩略图"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        Button(tr("关闭")) { previews = false }
                    }
                }
            }
    }
    func turn(_ step: Int) {
        let n = layout.turn(page, layout.reverse ? -step : step, count: count)
        if n != page { jump(n) }
    }
}

struct ComicTile: View {
    let number: Int
    let current: UIImage?
    let layout: ComicLayout
    let fetch: (Int, Int) async throws -> UIImage
    var zoomed: Binding<Bool> = .constant(false)
    @State private var picture: UIImage?
    @State private var failure = ""
    @State private var attempt = 0
    var body: some View {
        Group {
            if let picture {
                if layout.mode == 2 {
                    ZoomPage(image: picture, number: number, fit: layout.fit, zoomed: zoomed)
                        .id(ObjectIdentifier(picture))
                        .aspectRatio(picture.size, contentMode: .fit)
                        .frame(maxWidth: .infinity)
                } else {
                    ZoomPage(image: picture, number: number, fit: layout.fit, zoomed: zoomed).id(ObjectIdentifier(picture))
                }
            } else if !failure.isEmpty {
                VStack {
                    Text(failure).font(.caption).foregroundStyle(.secondary)
                    Button(tr("第 # 页加载失败 · 重试", number)) { attempt += 1 }
                }.frame(minHeight: 220)
            } else {
                ProgressView().frame(maxWidth: .infinity, minHeight: 220)
            }
        }.task(id: "\(number)/\(layout.quality)/\(layout.crop)/\(attempt)/\(current?.hash ?? 0)") {
            failure = ""
            zoomed.wrappedValue = false
            picture = nil
            do {
                let raw: UIImage
                if let current { raw = current } else { raw = try await fetch(number, layout.pixels) }
                try Task.checkCancellation()
                guard let cg = raw.cgImage else { throw Failure.invalid }
                let trimmed = await Task.detached { layout.trimmed(cg) }.value
                try Task.checkCancellation()
                picture = UIImage(cgImage: trimmed)
            } catch { if !Task.isCancelled { failure = error.localizedDescription } }
        }.onDisappear {
            zoomed.wrappedValue = false
            picture = nil
        }
    }
}

struct PreviewTile: View {
    let number: Int
    let fetch: (Int, Int) async throws -> UIImage
    @State private var thumbnail: UIImage?
    @State private var failed = false
    var body: some View {
        Group {
            if let thumbnail {
                Image(uiImage: thumbnail).resizable().scaledToFit()
            } else if failed {
                Image(systemName: "photo")
            } else {
                ProgressView()
            }
        }.task(id: number) {
            do {
                let raw = try await fetch(number, 240)
                try Task.checkCancellation()
                thumbnail = await raw.byPreparingThumbnail(ofSize: CGSize(width: 180, height: 228))
            } catch { if !Task.isCancelled { failed = true } }
        }.onDisappear { thumbnail = nil }
    }
}

struct ComicQuickSettings: View {
    @Bindable var options: ReaderOptions
    var focus: GuideStep? = nil
    @AppStorage("reader.comicGuide", store: AppWords.preferences) private var guided = true

    var body: some View {
        VStack(spacing: 10) {
            HarmonySegment(
                labels: [tr("单页"), tr("双页"), tr("连续滚动"), tr("分页")],
                selection: $options.comic.mode
            )
            .guideFocus(focus == .mode)
            HStack(spacing: 12) {
                Toggle(tr("裁白边"), isOn: $options.comic.crop)
                    .tint(Color.gold)
                    .guideFocus(focus == .crop)
                Toggle(tr("校色"), isOn: $options.comic.color)
                    .tint(Color.gold)
                    .guideFocus(focus == .enhance)
                Button(tr("阅读引导")) { guided = false }
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.gold)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.gold.opacity(0.12), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.gold.opacity(0.35)))
                    .buttonStyle(.plain)
            }
            HarmonySegment(
                labels: [tr("省流"), tr("标准"), tr("高清")],
                selection: $options.comic.quality
            )
            .guideFocus(focus == .quality)
        }
        .font(.caption)
        .padding(12)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
        .padding(.horizontal, 12)
    }
}

struct BackCorner: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "chevron.left").frame(width: 44, height: 44)
                .background(.thinMaterial, in: Circle())
        }.accessibilityLabel(tr("返回")).accessibilityIdentifier("reader.exit")
    }
}
