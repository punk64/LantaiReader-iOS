import SwiftUI

enum DisplayMode: String, CaseIterable {
    case series = "系列"
    case grid = "网格"
    case list = "列表"
}

struct CatalogControls: View {
    let session: Session
    let libraries: [LibraryRef]
    @Binding var filter: CatalogQuery
    @Binding var mode: DisplayMode
    @Binding var searching: Bool
    @State private var expanded = false
    @State private var facets: Facets?
    @State private var letters: [Letter] = []
    @State private var failed = false
    @State private var retry = 0
    let refresh: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            if searching || !filter.text.isEmpty {
                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextField(tr("搜索书库"), text: $filter.text)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .accessibilityIdentifier("catalog.query")
                    if !filter.text.isEmpty {
                        Button {
                            filter.text = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.2)))
            }
            choices(tr("来源"), $filter.library, [("", tr("全部"))] + libraries.map { ($0.id, $0.name) })
            Divider()
            choices(tr("显示"), Binding(get: { mode.rawValue }, set: { value in
                guard let next = DisplayMode(rawValue: value) else { return }
                if next != .series && filter.sort == "booksCount,desc" {
                    filter.sort = "metadata.title,asc"
                }
                mode = next
            }), DisplayMode.allCases.map { ($0.rawValue, tr($0.rawValue)) })
            Divider()
            choices(tr("格式"), $filter.profile, [("", tr("全部")), ("DIVINA", "CBZ/CBR"),
                                                 ("EPUB", "EPUB/KEPUB"), ("PDF", "PDF"), ("TXT", "TXT")])
            Divider()
            choices(tr("阅读状态"), $filter.read, [("", tr("全部")), ("UNREAD", tr("未读")),
                                                 ("IN_PROGRESS", tr("在读")), ("READ", tr("已读"))])
            Divider()
            choices(tr("排序"), $filter.sort, [("lastModified,desc", tr("按更新")), ("metadata.title,asc", tr("按标题"))]
                    + (mode == .series ? [("booksCount,desc", tr("按系列册数"))] : []))
            let fields: [WritableKeyPath<CatalogQuery, String>] = [
                \.profile, \.read, \.genre, \.serial, \.year, \.region, \.scrape, \.letter,
            ]
            let selected = fields.filter { !filter[keyPath: $0].isEmpty }
            if !selected.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 140))], alignment: .leading) {
                    ForEach(selected, id: \.self) { field in
                        let value = filter[keyPath: field]
                        Button {
                            filter[keyPath: field] = ""
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text(field == \CatalogQuery.profile && value == "DIVINA" ? tr("漫画") : value)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let count = count(for: field, value: value) {
                                    Text(String(count)).monospacedDigit().fixedSize()
                                }
                                Image(systemName: "xmark.circle").accessibilityHidden(true)
                            }
                        }.buttonStyle(.bordered)
                            .accessibilityLabel(value)
                            .accessibilityValue(count(for: field, value: value).map(String.init) ?? "")
                            .accessibilityIdentifier("catalog.selected." + dimension(field) + "." + value)
                    }
                }
            }
            DisclosureGroup(tr("筛选与排序"), isExpanded: $expanded) {
                VStack(spacing: 10) {
                    Picker(tr("每页"), selection: $filter.size) {
                        ForEach([12, 24, 32, 48, 100], id: \.self) { Text(tr("# 册", $0)).tag($0) }
                    }
                    if let facets {
                        menu(tr("分类"), facets.genres, $filter.genre)
                            .accessibilityIdentifier("catalog.genre")
                        menu(tr("连载"), facets.statuses, $filter.serial)
                            .accessibilityIdentifier("catalog.serial")
                        menu(tr("年份"), facets.years, $filter.year)
                        menu(tr("地区"), facets.regions, $filter.region)
                        menu(tr("刮削"), facets.scrapeStates, $filter.scrape)
                        menu(tr("首字母"), letters.map { Facet(value: $0.group, count: $0.count) }, $filter.letter)
                    } else if failed {
                        Button(tr("加载筛选项失败，重试")) { retry += 1 }
                    } else {
                        ProgressView()
                    }
                }.pickerStyle(.menu).padding().background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.animation(.easeInOut(duration: 0.2), value: expanded)
            Button(tr("重置")) { filter = CatalogQuery() }
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .font(.caption)
        .padding(12)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))
        .task(id: "\(refresh):\(retry):\(filter.library)") {
            facets = nil
            letters = []
            failed = false
            let scope = filter.library.isEmpty ? [:] : ["libraryId": filter.library]
            do {
                let values: Facets = try await session.json("api/lantai/v1/catalog/facets", scope)
                let groups: [Letter] = try await session.json("api/lantai/v1/books/letter-groups", scope)
                try Task.checkCancellation()
                try session.check()
                letters = groups
                facets = values
            } catch { if !Task.isCancelled { failed = true } }
        }
    }

    private func choices(_ label: String, _ value: Binding<String>, _ items: [(String, String)]) -> some View {
        CatalogWrap {
            Text(label).foregroundStyle(.secondary)
            ForEach(items, id: \.0) { item in
                let active = item.0 == value.wrappedValue
                Button(item.1) { value.wrappedValue = item.0 }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 8).padding(.vertical, 5)
                    .foregroundStyle(active ? Color.gold : Color.secondary)
                    .background(active ? Color.gold.opacity(0.12) : .clear, in: Capsule())
                    .overlay(Capsule().stroke(active ? Color.gold.opacity(0.5) : Color.secondary.opacity(0.2)))
                    .accessibilityAddTraits(active ? .isSelected : [])
            }
        }
    }

    private func dimension(_ field: WritableKeyPath<CatalogQuery, String>) -> String {
        switch field {
        case \CatalogQuery.profile: return "profile"
        case \CatalogQuery.read: return "read"
        case \CatalogQuery.genre: return "genre"
        case \CatalogQuery.region: return "region"
        case \CatalogQuery.serial: return "serial"
        case \CatalogQuery.scrape: return "scrape"
        case \CatalogQuery.year: return "year"
        case \CatalogQuery.letter: return "letter"
        default: preconditionFailure("Unknown catalog dimension")
        }
    }

    private func count(for field: WritableKeyPath<CatalogQuery, String>, value: String) -> Int? {
        guard let facets else { return nil }
        let options: [Facet]
        switch field {
        case \CatalogQuery.genre: options = facets.genres
        case \CatalogQuery.region: options = facets.regions
        case \CatalogQuery.serial: options = facets.statuses
        case \CatalogQuery.scrape: options = facets.scrapeStates
        case \CatalogQuery.year: options = facets.years
        case \CatalogQuery.letter: return letters.first { $0.group == value }?.count
        default: return nil
        }
        return options.first { $0.value == value }?.count
    }

    func menu(_ label: String, _ options: [Facet], _ selection: Binding<String>) -> some View {
        let current = selection.wrappedValue
        let count = options.first { $0.value == current }?.count
        let value = current.isEmpty ? tr("全部") : current + (count.map { " · " + String($0) } ?? "")
        return Menu {
            Button(tr("全部")) { selection.wrappedValue = "" }
            ForEach(options, id: \.value) { item in
                Button("\(item.value) · \(item.count)") { selection.wrappedValue = item.value }
            }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(label).foregroundStyle(.secondary).layoutPriority(1)
                Spacer(minLength: 0)
                Text(value).multilineTextAlignment(.trailing).fixedSize(horizontal: false, vertical: true)
                Image(systemName: "chevron.down").accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, minHeight: 36)
            .fixedSize(horizontal: false, vertical: true)
            .contentShape(Rectangle())
        }.accessibilityLabel(label).accessibilityValue(value)
    }
}

struct LibrarySkeleton: View {
    let home: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if home {
                RoundedRectangle(cornerRadius: 16).frame(height: 150)
            }
            ForEach(0..<(home ? 2 : 3), id: \.self) { _ in
                if home { Capsule().frame(width: 100, height: 14) }
                HStack(spacing: 12) {
                    ForEach(0..<(home ? 4 : 3), id: \.self) { _ in
                        VStack(alignment: .leading) {
                            RoundedRectangle(cornerRadius: 8).aspectRatio(0.7, contentMode: .fit)
                            Capsule().frame(height: 10)
                        }
                    }
                }
            }
        }.foregroundStyle(Color.secondary.opacity(0.16))
            .accessibilityElement(children: .ignore).accessibilityLabel(tr("正在加载…"))
    }
}

struct CatalogPager: View {
    @Binding var page: Int
    let pages: Int
    let left: Bool
    @State private var docked = false
    @State private var trigger = 0

    var body: some View {
        Group {
            if docked {
                Button {
                    docked = false
                    trigger += 1
                } label: {
                    Image(systemName: left ? "chevron.right" : "chevron.left")
                        .frame(width: 24, height: 72).background(Color.panel, in: Capsule())
                        .frame(maxHeight: .infinity).contentShape(Rectangle())
                }.accessibilityLabel(tr("翻页"))
            } else {
                VStack(spacing: 16) {
                    Button { page -= 1 } label: { Image(systemName: "chevron.up") }
                        .accessibilityLabel(tr("上一页")).disabled(page == 0)
                    Button { page += 1 } label: { Image(systemName: "chevron.down") }
                        .accessibilityLabel(tr("下一页")).disabled(page + 1 >= pages)
                }.padding(12).background(Color.panel, in: Capsule()).shadow(radius: 3)
                    .padding(left ? .leading : .trailing, 12)
            }
        }
        .onChange(of: page) {
            trigger += 1
            docked = false
        }
        .task(id: trigger) {
            do { try await Task.sleep(for: .seconds(4)) } catch { return }
            withAnimation { docked = true }
        }
    }
}

private struct CatalogWrap: Layout {
    private func frames(_ views: Subviews, width: CGFloat) -> [CGRect] {
        var x: CGFloat = 0
        var y: CGFloat = 0
        var bottom: CGFloat = 0
        return views.map { view in
            let size = view.sizeThatFits(ProposedViewSize(width: width, height: nil))
            if x > 0 && x + size.width > width {
                x = 0
                y = bottom + 6
            }
            let frame = CGRect(origin: CGPoint(x: x, y: y), size: size)
            x = frame.maxX + 6
            bottom = max(bottom, frame.maxY)
            return frame
        }
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.replacingUnspecifiedDimensions().width
        return CGSize(width: width, height: frames(subviews, width: width).map(\.maxY).max() ?? 0)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (view, rect) in zip(subviews, frames(subviews, width: bounds.width)) {
            view.place(at: CGPoint(x: bounds.minX + rect.minX, y: bounds.minY + rect.minY),
                       anchor: .topLeading, proposal: ProposedViewSize(rect.size))
        }
    }
}
