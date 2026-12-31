import SwiftUI

private struct GuideAnchor: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? { nil }
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        if let target = nextValue() { value = target }
    }
}

extension View {
    func guideFocus(_ focused: Bool) -> some View {
        anchorPreference(key: GuideAnchor.self, value: .bounds) { focused ? $0 : nil }
    }

    func readerGuide(_ visible: Bool, steps: [GuideStep], step: Binding<Int>,
                     close: @escaping () -> Void) -> some View {
        overlayPreferenceValue(GuideAnchor.self) { anchor in
            if visible, steps.indices.contains(step.wrappedValue) {
                GeometryReader { area in
                    let fold = area.foldGeometry
                    let hole = anchor.map { area[$0].insetBy(dx: -5, dy: -5) }
                    let alignTop: Bool = {
                        if fold.posture == .tabletop, let d = fold.division {
                            return (hole?.midY ?? 0) >= d.midY
                        }
                        return (hole?.midY ?? area.size.height) >= area.size.height / 2
                    }()
                    let cardMaxWidth = min(420, (fold.leftPaneWidth ?? area.size.width) - 20)
                    let verticalPadding: CGFloat = fold.isCompactHeight ? 8 : 38
                    ZStack(alignment: alignTop ? .top : .bottom) {
                        Path { path in
                            path.addRect(CGRect(origin: .zero, size: area.size))
                            if let hole {
                                path.addRoundedRect(in: hole, cornerSize: CGSize(width: 9, height: 9))
                            }
                        }.fill(Color.black.opacity(0.5), style: FillStyle(eoFill: true))
                            .allowsHitTesting(false)
                        if let hole {
                            RoundedRectangle(cornerRadius: 9).stroke(Color.gold, lineWidth: 2)
                                .frame(width: hole.width, height: hole.height)
                                .position(x: hole.midX, y: hole.midY).allowsHitTesting(false)
                        }
                        GuideCard(steps: steps, step: step, close: close)
                            .frame(maxWidth: max(220, cardMaxWidth))
                            .padding(.horizontal, 10)
                            .padding(.vertical, verticalPadding)
                    }
                }
            }
        }
    }
}

private struct GuideCard: View {
    let steps: [GuideStep]
    @Binding var step: Int
    let close: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(tr("阅读引导") + " · \(step + 1) / \(steps.count)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Color.gold)
                Spacer()
                Button(tr("关闭"), action: close)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(tr(steps[step].rawValue))
                .font(.headline)
                .accessibilityIdentifier("reader.guide.step")
            HStack(spacing: 10) {
                Button {
                    step -= 1
                } label: {
                    Text(tr("上一页"))
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(step == 0 ? .secondary : .primary)
                        .padding(.horizontal, 14)
                        .frame(minHeight: 38)
                        .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.24)))
                }
                .buttonStyle(.plain)
                .disabled(step == 0)
                Spacer()
                Button {
                    if step + 1 == steps.count {
                        close()
                    } else {
                        step += 1
                    }
                } label: {
                    Text(step + 1 == steps.count ? tr("完成") : tr("下一页"))
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .padding(.horizontal, 18)
                        .frame(minHeight: 38)
                        .background(Color.gold, in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("reader.guide.next.\(step)")
            }
        }
        .padding(16)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.gold.opacity(0.45)))
        .shadow(radius: 12)
    }
}

struct GuidePanel: View {
    let step: GuideStep?
    @Bindable var options: ReaderOptions
    @Bindable var speech: Speech
    let page, count: Int
    let labels: [String]
    let bookmarks: [Int]
    let fetch: (Int, Int) async throws -> UIImage
    let jump: (Int) -> Void
    let reset: () -> Void
    let close: () -> Void
    @State private var query = ""
    @State private var preview: Double?

    var body: some View {
        Group {
            switch step {
            case .filter, .chapters, .closeContents:
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        HStack(spacing: 6) {
                            Image(systemName: "magnifyingglass")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            TextField(tr("搜索目录"), text: $query)
                                .font(.subheadline)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.22)))
                        .guideFocus(step == .filter)

                        Button(action: close) {
                            Text(tr("关闭"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(Color.gold)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(Color.paper, in: RoundedRectangle(cornerRadius: 9))
                                .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.gold.opacity(0.35)))
                        }
                        .buttonStyle(.plain)
                        .guideFocus(step == .closeContents)
                    }
                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            LazyHStack(spacing: 6) {
                                ForEach(labels.indices.filter {
                                    query.isEmpty || labels[$0].localizedCaseInsensitiveContains(query)
                                }, id: \.self) { index in
                                    let current = page == index + 1
                                    Button {
                                        jump(index + 1)
                                    } label: {
                                        Text(labels[index])
                                            .font(.caption.weight(current ? .semibold : .regular))
                                            .foregroundStyle(current ? Color.gold : .primary)
                                            .padding(.horizontal, 10)
                                            .padding(.vertical, 6)
                                            .background(
                                                current ? Color.gold.opacity(0.14) : Color.paper,
                                                in: RoundedRectangle(cornerRadius: 9)
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 9).stroke(
                                                    current ? Color.gold.opacity(0.45) : Color.secondary.opacity(0.2)
                                                )
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .id(index + 1)
                                }
                            }
                        }
                        .frame(height: 36)
                        .onAppear { proxy.scrollTo(page, anchor: .center) }
                    }
                    .guideFocus(step == .chapters)
                }
            case .categories:
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        if bookmarks.isEmpty {
                            Text(tr("暂无可显示的标注"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        ForEach(bookmarks, id: \.self) { n in
                            Button {
                                jump(n)
                            } label: {
                                Text(tr("第 # 项 · #%", n, 100 * n / max(1, count)))
                                    .font(.caption)
                                    .foregroundStyle(Color.gold)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(Color.paper, in: RoundedRectangle(cornerRadius: 9))
                                    .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.gold.opacity(0.35)))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .guideFocus(true)
            case .theme:
                HarmonySegment(
                    labels: [tr("随系统"), tr("白纸"), tr("豆绿"), tr("夜间")],
                    selection: $options.text.theme
                )
                .guideFocus(true)
            case .layout:
                HStack {
                    Text(tr("字号 #", Int(options.text.font)))
                    Slider(value: $options.text.font, in: 14...32, step: 1).tint(Color.gold)
                    Toggle(tr("原书样式"), isOn: $options.text.original).tint(Color.gold).fixedSize()
                }.guideFocus(true)
            case .columns:
                HarmonySegment(
                    labels: [tr("滚动"), tr("分页"), tr("双栏")],
                    selection: $options.text.columns
                )
                .guideFocus(true)
            case .voice:
                HarmonyChoiceBar(
                    items: Prosody.Style.allCases.map { ($0, $0.name) },
                    selection: Binding(
                        get: { speech.settings.style ?? .plain },
                        set: { speech.settings.style = $0 }
                    )
                )
                .guideFocus(true)
            case .awake:
                Toggle(tr("屏幕常亮"), isOn: $options.awake).tint(Color.gold).guideFocus(true)
            case .replay:
                Button(action: reset) {
                    Text(tr("重看引导"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(Color.gold)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(Color.gold.opacity(0.14), in: RoundedRectangle(cornerRadius: 9))
                        .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.gold.opacity(0.35)))
                }
                .buttonStyle(.plain)
                .guideFocus(true)
            case .slider:
                if count > 1 {
                    HStack {
                        Text("\(Int(preview ?? Double(page))) / \(count)")
                            .font(.caption.monospacedDigit())
                        Slider(value: Binding(get: { preview ?? Double(page) }, set: { preview = $0 }),
                               in: 1...Double(count), step: 1) { editing in
                            if !editing, let preview {
                                jump(Int(preview))
                                self.preview = nil
                            }
                        }
                        .tint(Color.gold)
                    }.guideFocus(true)
                } else {
                    Text("1 / 1").guideFocus(true)
                }
            case .strip:
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        LazyHStack {
                            ForEach(1...max(1, count), id: \.self) { n in
                                Button { jump(n) } label: {
                                    PreviewTile(number: n, fetch: fetch).frame(width: 52, height: 72)
                                        .overlay { if n == page { Rectangle().stroke(Color.gold, lineWidth: 2) } }
                                }.id(n)
                            }
                        }
                    }.frame(height: 76).onAppear { proxy.scrollTo(page, anchor: .center) }
                }.guideFocus(true)
            case .mode, .crop, .enhance, .quality:
                ComicQuickSettings(options: options, focus: step)
            case .hide:
                Toggle(tr("自动隐藏工具栏"), isOn: $options.hideTools).tint(Color.gold).guideFocus(true)
            default:
                EmptyView()
            }
        }
        .font(.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.18)))
    }
}

struct TouchZones: View {
    let text: Bool
    var body: some View {
        GeometryReader { area in
            let width = area.size.width * (text ? 0.28 : 1.0 / 3)
            HStack(spacing: 0) {
                Image(systemName: "chevron.left").frame(width: width)
                Image(systemName: "hand.tap").frame(maxWidth: .infinity)
                Image(systemName: "chevron.right").frame(width: width)
            }.frame(maxHeight: .infinity)
                .background {
                    HStack {
                        Color.gold.opacity(0.18).frame(width: width)
                        Spacer()
                        Color.gold.opacity(0.18).frame(width: width)
                    }
                }
        }.allowsHitTesting(false)
    }
}
