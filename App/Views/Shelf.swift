import SwiftUI
import Network

private struct Query: Equatable {
    var filter = CatalogQuery()
    var page = 0
    var tab = 0
}

struct Shelf: View {
    let account: Account
    @Bindable var login: Login
    @State private var selection = 0
    @State private var visited: Set<Int> = [0]

    var body: some View {
        ZStack {
            ForEach(visited.sorted(), id: \.self) { tab in
                ShelfTab(account: account, login: login, tab: tab, selection: Binding(
                    get: { selection },
                    set: { target in
                        visited.insert(target)
                        selection = target
                    }
                ))
                .opacity(selection == tab ? 1 : 0)
                .accessibilityHidden(selection != tab)
                .allowsHitTesting(selection == tab)
            }
        }.modifier(DockedReader(account: account, privateReading: login.incognito))
    }
}

private struct ShelfTab: View {
    @Binding var selection: Int
    @Environment(\.dismiss) private var dismiss
    @State private var catalogOpen = false
    @State private var serversOpen = false
    private let standalone: Bool
    private var visible: Bool { query.tab == selection }

    init(account: Account, login: Login, tab: Int, selection: Binding<Int>, standalone: Bool = false) {
        self.standalone = standalone
        self.account = account
        self.login = login
        _query = State(initialValue: Query(tab: tab))
        _selection = selection
    }

    let account: Account
    @Bindable var login: Login
    @AppStorage("wifiOnly", store: AppWords.preferences) private var wifiOnly = false
    @AppStorage("hand", store: AppWords.preferences) private var hand = 0
    @State private var query = Query()
    @State private var home: Home?
    @State private var stats: Stats?
    @State private var results: Results?
    @State private var resultQuery: Query?
    @State private var resultMode: DisplayMode?
    @State private var offlineLibrary = ""
    @State private var invalidCopies = 0
    @State private var offlineCards: [Card] = []
    @State private var downloads: [Book] = []
    @State private var message = ""
    @State private var loading = false
    @State private var confirm = false
    private var names: [String] { [tr("首页"), tr("书库"), tr("统计"), tr("我的")] }
    @State private var mode = DisplayMode.series
    @State private var searching = false
    @State private var updated: [Card] = []
    @State private var wanted: [Card] = []
    @State private var request = UUID()
    @State private var refresh = 0
    @State private var opening = false
    @State private var resumed = false
    @Namespace private var transition
    @State private var direct: Book?
    @State private var path: [Card] = []
    @State private var compactHeight = false
    @State private var wideLayout = false

    var body: some View {
        NavigationStack(path: $path) {
            VStack(spacing: 0) {
                if !standalone {
                    headerBar
                }
                if account.offline {
                    Text(tr("离线使用 · 仅显示已缓存书籍"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                }
                if !message.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(message).font(.footnote).foregroundStyle(.red)
                        Button(tr("重试")) { Task { await reload() } }
                            .font(.footnote.weight(.medium))
                            .buttonStyle(.bordered)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.top, 8)
                }
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if loading && home == nil && query.tab == 0 && !account.offline {
                            LibrarySkeleton(home: true)
                        } else if query.tab == 3 {
                            mineContent
                        } else if query.tab == 2 && account.offline {
                            Text(tr("离线时统计不可用")).foregroundStyle(.secondary)
                            Text(tr("同步与离线")).font(.system(size: 17, weight: .semibold))
                            SyncPanel(account: account) { await reload() }
                        } else if account.offline {
                            if query.tab == 0 { Text(tr("离线时首页不可用，以下为已缓存书籍")) }
                            if invalidCopies > 0 {
                                NavigationLink(tr("# 本缓存损坏或受限，联网后修复", invalidCopies)) {
                                    StorageView(account: account)
                                }
                            }
                            if query.tab == 1 {
                                Picker(tr("缓存来源"), selection: $offlineLibrary) {
                                    Text(tr("全部缓存")).tag("")
                                    ForEach(Set(downloads.map { $0.card.libraryId ?? tr("未知来源") }).sorted(), id: \.self) {
                                        Text($0).tag($0)
                                    }
                                }
                            }
                            if downloads.isEmpty && invalidCopies == 0 {
                                Text(tr("没有已缓存的书籍"))
                            }
                            let cards = offlineCards.filter {
                                query.tab != 1 || offlineLibrary.isEmpty || ($0.libraryId ?? tr("未知来源")) == offlineLibrary
                            }
                            if query.tab == 1 { catalog(cards) } else { grid(cards) }
                        } else if query.tab == 0, let home {
                            if let card = home.featured {
                                if #available(iOS 18, *) {
                                    hero(card).matchedTransitionSource(id: card.id, in: transition)
                                } else {
                                    hero(card)
                                }
                            }
                            if !home.recentRead.isEmpty { row(tr("最近在读"), home.recentRead) }
                            row(tr("待读"), wanted, readingList: true)
                            if !home.added.isEmpty { row(tr("最近添加"), home.added) }
                            if !updated.isEmpty { row(tr("最近更新"), updated) }
                        } else if query.tab == 1 {
                            CatalogControls(
                                session: account.session, libraries: home?.libraries ?? [],
                                filter: $query.filter, mode: $mode, searching: $searching, refresh: refresh
                            )
                            .onChange(of: query.filter) { query.page = 0 }
                            if loading && results == nil { LibrarySkeleton(home: false) }
                            if let results {
                                if results.content.isEmpty {
                                    Text(tr("没有匹配的书籍"))
                                }
                                if mode != .series {
                                    Text(tr("# 册", results.content.count)).font(.caption).foregroundStyle(.secondary)
                                        .accessibilityIdentifier("catalog.resultCount")
                                        .accessibilityValue(String(results.content.count))
                                }
                                catalog(results.content.map(\.card))
                                HStack {
                                    Button(tr("上一页")) { query.page -= 1 }.disabled(query.page == 0)
                                    Spacer()
                                    Menu("\(query.page+1) / \(max(1,results.totalPages))") {
                                        ForEach(0..<max(1, results.totalPages), id: \.self) { page in
                                            Button(tr("第 # 页", page+1)) { query.page = page }
                                        }
                                    }
                                    Spacer()
                                    Button(tr("下一页")) { query.page += 1 }.disabled(
                                        query.page + 1 >= results.totalPages)
                                }
                            }
                        } else if query.tab == 2 && loading && stats == nil {
                            ProgressView()
                                .frame(maxWidth: .infinity, minHeight: 160)
                        } else if let stats, query.tab == 2 {
                            ReadingSummary(stats: stats)
                            Text(tr("阅读排行")).font(.system(size: 17, weight: .semibold))
                            if stats.books.isEmpty {
                                VStack(spacing: 8) {
                                    Image(systemName: "book")
                                        .font(.title3)
                                        .foregroundStyle(.secondary)
                                    Text(tr("近 30 天没有读完的会话"))
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                    Text(tr("翻页与时长都记在服务端"))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary.opacity(0.8))
                                }
                                .frame(maxWidth: .infinity, minHeight: 120)
                                .padding()
                                .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
                            } else {
                                VStack(spacing: 8) {
                                    let ranked = stats.books.sorted { $0.durationMs > $1.durationMs }
                                    ForEach(Array(ranked.enumerated()), id: \.element.bookId) { index, item in
                                        NavigationLink(value: Card(id: item.bookId, title: item.bookName, profile: "", page: nil)) {
                                            HStack(spacing: 12) {
                                                Text("\(index + 1)")
                                                    .font(.caption.bold().monospacedDigit())
                                                    .foregroundStyle(index == 0 ? Color.gold : .secondary)
                                                    .frame(width: 24, height: 24)
                                                    .background(
                                                        index == 0 ? Color.gold.opacity(0.14) : Color.secondary.opacity(0.12),
                                                        in: Circle())
                                                Text(item.bookName)
                                                    .font(.subheadline)
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                Spacer()
                                                Text(tr("# 秒", item.durationMs / 1000) + " · " + tr("# 页", item.pagesRead))
                                                    .fixedSize()
                                                    .font(.caption.monospacedDigit())
                                                    .foregroundStyle(Color.gold)
                                            }
                                            .padding(.horizontal, 14)
                                            .padding(.vertical, 12)
                                            .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }
                            Text(tr("同步与离线")).font(.system(size: 17, weight: .semibold))
                            SyncPanel(account: account) { await reload() }
                        }
                    }.frame(maxWidth: query.tab == 1 ? .infinity : 820, alignment: .leading).padding(16)
                        .padding(.bottom, query.tab == 1 ? 24 : 0)
                        .frame(maxWidth: .infinity)
                }.accessibilityHidden(!visible)
                .refreshable {
                    refresh += 1
                    if query.tab == 1 && query.page != 0 { query.page = 0 } else { await reload() }
                }
                if !standalone { BottomTabs(names: names, selection: $selection, compact: compactHeight) }
            }
            .onGeometryChange(for: CGSize.self) { $0.size } action: { size in
                compactHeight = size.height < 700
                wideLayout = size.width >= 600
            }
            .overlay(alignment: hand == 1 ? .leading : .trailing) {
                if hand != 2, query.tab == 1, !account.offline, let results, results.totalPages > 1 {
                    CatalogPager(page: $query.page, pages: results.totalPages, left: hand == 1)
                        .disabled(loading)
                }
            }
            .background(Color.paper)
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle(standalone ? names[query.tab] : "")
            .toolbar(standalone ? .visible : .hidden, for: .navigationBar)
            .fullScreenCover(isPresented: $catalogOpen) {
                ShelfTab(account: account, login: login, tab: 1, selection: .constant(1), standalone: true)
            }
            .toolbar {
                if standalone {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(tr("返回")) { dismiss() }
                    }
                    if query.tab == 1 && !account.offline {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button {
                                searching.toggle()
                            } label: { Image(systemName: "magnifyingglass") }
                                .accessibilityLabel(tr("搜索书库")).accessibilityIdentifier("catalog.search")
                        }
                        ToolbarItem(placement: .topBarTrailing) {
                            Menu {
                                NavigationLink(tr("全部系列（不限制筛选条件）")) {
                                    Volumes(account: account, source: .catalog, incognito: login.incognito,
                                            sort: query.filter.sort == "lastModified,desc" ? query.filter.sort : "metadata.titleSort,asc")
                                }
                            } label: { Image(systemName: "ellipsis") }
                        }
                    }
                }
            }
            .disabled(opening)
            .fullScreenCover(item: $direct, onDismiss: { Task { await reload() } }) { book in
                let reader = Reader(account: account, book: book, start: nil, privateReading: login.incognito)
                if #available(iOS 18, *), home?.featured?.id == book.id {
                    reader.navigationTransition(.zoom(sourceID: book.id, in: transition))
                } else {
                    reader
                }
            }
            .onChange(of: path) { if path.isEmpty { Task { await reload() } } }
            .navigationDestination(for: Card.self) { card in
                BookView(
                    account: account, card: card, cached: downloads.first { $0.id == card.id },
                    privateReading: login.incognito)
            }
            .onChange(of: mode) {
                if query.page == 0 { Task { await reload() } } else { query.page = 0 }
            }
            .task { if query.tab == 0 { await account.transfers.verifyFinished() } }
            .task(id: wifiOnly) {
                guard query.tab == 0, !account.offline else { return }
                let queue = account.transfers
                queue.network(wifiOnly: wifiOnly, available: false)
                guard wifiOnly else { return }
                let monitor = NWPathMonitor()
                let changes = AsyncStream<Bool> { continuation in
                    monitor.pathUpdateHandler = { path in
                        continuation.yield(path.status == .satisfied && path.usesInterfaceType(.wifi)
                            && !path.isExpensive && !path.isConstrained)
                    }
                    monitor.start(queue: DispatchQueue(label: "reader.download.path"))
                }
                defer { monitor.cancel() }
                for await connected in changes {
                    guard !Task.isCancelled else { return }
                    queue.network(wifiOnly: true, available: connected)
                }
            }
            .task(id: visible ? query : nil) {
                guard visible else {
                    request = UUID()
                    loading = false
                    return
                }
                await reload()
            }
            .task {
                if query.tab == 0, !resumed, let card = account.resume {
                    resumed = true
                    await openReader(card)
                }
            }
        }
    }

    private var headerBar: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                switch query.tab {
                case 0:
                    HStack(spacing: 10) {
                        Image("BrandLogo")
                            .resizable()
                            .scaledToFill()
                            .frame(width: 34, height: 34)
                            .clipShape(RoundedRectangle(cornerRadius: 9))
                            .overlay(RoundedRectangle(cornerRadius: 9).stroke(Color.gold.opacity(0.35)))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(tr("兰台阅读"))
                                .font(.system(size: 18, weight: .semibold, design: .serif))
                                .tracking(3)
                                .accessibilityIdentifier("home.brand")
                            Text("LANTAI READER")
                                .font(.system(size: 9, design: .monospaced))
                                .tracking(2)
                                .foregroundStyle(.secondary)
                                .accessibilityIdentifier("home.subtitle")
                        }
                    }
                    .fixedSize(horizontal: true, vertical: true)
                    .foregroundStyle(Color.gold)
                    Spacer(minLength: 0)
                case 1:
                    Text(names[1])
                        .font(.system(size: 22, weight: .semibold, design: .serif))
                    Spacer()
                    if !account.offline {
                        Button {
                            searching.toggle()
                        } label: {
                            Image(systemName: "magnifyingglass")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.primary)
                        .accessibilityLabel(tr("搜索书库"))
                        .accessibilityIdentifier("catalog.search")
                        Menu {
                            NavigationLink(tr("全部系列（不限制筛选条件）")) {
                                Volumes(account: account, source: .catalog, incognito: login.incognito,
                                        sort: query.filter.sort == "lastModified,desc" ? query.filter.sort : "metadata.titleSort,asc")
                            }
                        } label: {
                            Image(systemName: "ellipsis")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .foregroundStyle(.primary)
                    }
                case 2:
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tr("阅读统计"))
                            .font(.system(size: 22, weight: .semibold, design: .serif))
                        Text(tr("时长只来自心跳 · 页数只来自翻页"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                default:
                    Text(names[3])
                        .font(.system(size: 22, weight: .semibold, design: .serif))
                    Spacer(minLength: 0)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            Rectangle()
                .fill(Color.secondary.opacity(0.18))
                .frame(height: 0.5)
        }
        .background(Color.paper)
    }

    private var mineContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: 46))
                        .foregroundStyle(Color.gold)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(account.session.ticket?.user.id ?? "").font(.headline)
                        Text(account.session.base.absoluteString)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                mineDivider
                mineNavRow {
                    Button(tr("账号与服务器")) { serversOpen = true }
                        .sheet(isPresented: $serversOpen) { ServerPanel(login: login) }
                }
                mineDivider
                mineNavRow {
                    Button(tr("切换账号或服务器")) { login.switchProfile() }
                }
            }
            .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))

            mineSection(tr("阅读与设置")) {
                mineRow { Toggle(tr("仅通过 Wi-Fi 下载"), isOn: $wifiOnly) }
                mineDivider
                mineRow { Toggle(tr("隐身阅读"), isOn: $login.incognito) }
                mineDivider
                mineNavRow { NavigationLink(tr("阅读偏好")) { PlatformPreferences() } }
            }

            mineSection(tr("书库与内容")) {
                mineNavRow { Button(tr("书库")) { catalogOpen = true } }
                mineDivider
                mineNavRow { DeviceEntry(scope: "account/" + account.store.scope, privateReading: login.incognito) }
                mineDivider
                mineNavRow { NavigationLink(tr("下载与存储")) { StorageView(account: account) } }
                if !account.offline {
                    ForEach(GroupKind.allCases, id: \.self) { kind in
                        mineDivider
                        mineNavRow {
                            NavigationLink(kind.title) {
                                GroupsView(account: account, kind: kind, incognito: login.incognito)
                            }
                        }
                    }
                    mineDivider
                    mineNavRow {
                        NavigationLink(tr("批注与书签")) {
                            NotesView(account: account, incognito: login.incognito)
                        }
                    }
                    mineDivider
                    mineNavRow {
                        NavigationLink(tr("全部待读")) {
                            Volumes(account: account, source: .wanted, incognito: login.incognito)
                        }
                    }
                }
            }

            mineSection(tr("账号管理")) {
                if !account.offline {
                    mineRow {
                        Button(tr("进入离线模式")) { Task { await login.connect(restore: true, localOnly: true) } }
                    }
                    mineDivider
                } else {
                    mineRow {
                        Button(tr("重新连接")) { Task { await login.connect(restore: true) } }
                    }
                    if !login.message.isEmpty {
                        Text(login.message)
                            .font(.caption)
                            .foregroundStyle(.red)
                            .padding(.horizontal, 14)
                            .padding(.bottom, 10)
                    }
                    mineDivider
                }
                mineRow(tint: .red) {
                    Button(tr("退出登录"), role: .destructive) { confirm = true }
                        .confirmationDialog(tr("退出登录？"), isPresented: $confirm) {
                            Button(tr("退出登录"), role: .destructive) { login.logout() }
                        }
                }
            }
        }
    }

    private var mineDivider: some View {
        Divider().opacity(0.45).padding(.leading, 14)
    }

    private func mineRow<Content: View>(tint: Color = .primary, @ViewBuilder content: () -> Content) -> some View {
        content()
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 14)
            .foregroundStyle(tint)
    }

    private func mineNavRow<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 8) {
            content()
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .foregroundStyle(.primary)
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .allowsHitTesting(false)
        }
        .padding(.horizontal, 14)
    }

    private func mineSection<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.leading, 4)
            VStack(spacing: 0) {
                content()
            }
            .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
        }
    }

    func reload() async {
        guard visible else { return }
        let id = UUID()
        request = id
        let snapshot = query
        await account.session.lastFinish?.value
        guard request == id, !Task.isCancelled, snapshot == query else { return }
        message = ""
        loading = true
        defer {
            if request == id { loading = false }
        }
        do {
            if account.offline {
                let copies = try account.store.registered()
                var valid: [Book] = []
                for copy in copies {
                    if await account.store.verified(copy) { valid.append(copy) }
                    guard request == id, query == snapshot, !Task.isCancelled else { return }
                }
                downloads = valid
                offlineCards = try downloads.map(account.store.offlineCard)
                invalidCopies = try account.store.registered().count - downloads.count
                return
            }
            switch snapshot.tab {
            case 0:
                let value = try await account.session.home()
                guard request == id, query == snapshot else { return }
                home = try account.store.displayingPending(value)
                // Keep the current shelf visible during a refresh.
                do {
                    let list: WantedBooks = try await account.session.json(
                        "api/lantai/v1/want-to-read", ["page": "0", "size": "12"])
                    guard request == id, query == snapshot else { return }
                    wanted = list.items.map(\.card)
                } catch {
                    guard request == id, query == snapshot, !Task.isCancelled else { return }
                    wanted = []
                    message = tr("待读加载失败 · ") + error.localizedDescription
                }
                let recent = try await account.session.search(
                    CatalogQuery(sort: "lastModified,desc", size: 12), page: 0)
                guard request == id, query == snapshot else { return }
                updated = recent.content.map(\.card)
            case 1:
                if resultQuery != snapshot || resultMode != mode { results = nil }
                if home == nil {
                    let value = try await account.session.home()
                    guard request == id, query == snapshot else { return }
                    home = value
                }
                try await Task.sleep(for: .milliseconds(250))
                let value: Results
                if mode == .series {
                    value = try await account.session.seriesPage(snapshot.filter, page: snapshot.page)
                } else {
                    value = try await account.session.search(snapshot.filter, page: snapshot.page)
                }
                guard request == id, query == snapshot else { return }
                if snapshot.page >= value.totalPages && snapshot.page > 0 {
                    query.page = max(0, value.totalPages - 1)
                } else {
                    resultQuery = snapshot
                    resultMode = mode
                    results = value
                }
            case 2:
                let value: Stats = try await account.session.json("api/lantai/v1/reading/stats")
                guard request == id, query == snapshot else { return }
                stats = value
            default: break
            }
        } catch {
            if request == id && !Task.isCancelled && snapshot == query {
                if error as? Failure == .denied {
                    results = nil
                    stats = nil
                    home = nil
                    wanted = []
                    updated = []
                }
                message = error.localizedDescription
            }
        }
    }

    private func openReader(_ card: Card) async {
        guard !opening else { return }
        opening = true
        defer { opening = false }
        do {
            let book = try await account.session.open(card)
            try account.session.check()
            direct = book
        } catch { message = error.localizedDescription }
    }

    func hero(_ card: Card) -> some View {
        Button {
            Task { await openReader(card) }
        } label: {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label(tr("继续阅读"), systemImage: "circle.fill")
                    Spacer()
                    if card.positionConflict == true {
                        Text(tr("位置冲突，请选择保留的位置"))
                    } else if card.unsynced == true {
                        Text(tr("待同步"))
                    }
                    if let raw = card.readDate, let date = AppWords.instant(raw) {
                        Text(date, style: .relative)
                    }
                }.font(.caption2).foregroundStyle(Color.gold)
                HStack(spacing: 14) {
                    let heroCoverWidth: CGFloat = wideLayout ? 100 : 88
                    let heroCoverHeight: CGFloat = wideLayout ? 140 : 124
                    Cover(card: card, account: account).frame(width: heroCoverWidth, height: heroCoverHeight)
                    VStack(alignment: .leading, spacing: 6) {
                        Text(card.title).font(.system(size: 19, weight: .semibold, design: .serif)).lineLimit(
                            2)
                        Text(card.seriesTitle ?? card.profile).lineLimit(1).font(.caption).foregroundStyle(
                            .secondary)
                        Text(tr("第 # 页 · 已读 #%", card.page ?? 1, card.percent)).font(.caption)
                        ProgressView(value: Double(card.percent), total: 100)
                        Label(opening ? tr("打开中…") : tr("继续阅读"), systemImage: "book").font(
                            .system(size: 12.5, weight: .semibold)
                        )
                        .frame(maxWidth: .infinity).frame(height: 34)
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .background(Color.gold, in: RoundedRectangle(cornerRadius: 9))
                    }.frame(minHeight: 124)
                }
            }.padding(14).background(
                LinearGradient(
                    colors: [Color.gold.opacity(0.08), Color.panel], startPoint: .topLeading,
                    endPoint: .bottomTrailing), in: RoundedRectangle(cornerRadius: 16)
            )
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.gold.opacity(0.25)))
        }.buttonStyle(.plain)
    }

    @ViewBuilder func catalog(_ cards: [Card]) -> some View {
        switch mode {
        case .grid: grid(cards)
        case .list:
            LazyVStack {
                ForEach(cards) { card in
                    NavigationLink(value: card) {
                        HStack {
                            Cover(card: card, account: account).frame(width: 50, height: 71)
                            VStack(alignment: .leading) {
                                Text(card.title).lineLimit(2)
                                if card.positionConflict == true { Text(tr("位置冲突，请选择保留的位置")) }
                                if card.unsynced == true { Text(tr("待同步")) }
                                Text(card.authors ?? card.profile).font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text("\(card.percent)%").font(.caption)
                        }
                    }.buttonStyle(.plain)
                }
            }
        case .series:
            let groups = Dictionary(grouping: cards) { $0.seriesKey }
            let titles = cards.compactMap { card in
                let title = card.seriesKey
                return groups[title]?.first?.id == card.id ? title : nil
            }
            let ordered = query.filter.sort == "booksCount,desc" ? titles.sorted {
                (groups[$0]?.count ?? 0) > (groups[$1]?.count ?? 0)
            } : titles
            Text(tr("书库内容") + " · " + tr("# 个系列", ordered.count))
                .font(.headline).accessibilityIdentifier("catalog.seriesCount")
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 12)], alignment: .leading, spacing: 16) {
                ForEach(ordered, id: \.self) { key in
                    let items = groups[key] ?? []
                    if let target = Card.resume(items) {
                        seriesCard(target, items: items)
                    }
                }
            }
        }
    }

    private func seriesCard(_ target: Card, items: [Card]) -> some View {
        let title = target.seriesTitle?.isEmpty == false ? target.seriesTitle ?? target.title : target.title
        return VStack(alignment: .leading, spacing: 6) {
            NavigationLink(value: target) {
                VStack(alignment: .leading, spacing: 6) {
                    Cover(card: target, account: account).overlay(alignment: .topTrailing) {
                        Text(tr("# 册", items.count)).font(.caption2).padding(4)
                            .foregroundStyle(.white).background(.black.opacity(0.68), in: Capsule()).padding(5)
                    }
                    Text(title).font(.subheadline).lineLimit(2)
                }
            }.buttonStyle(.plain).accessibilityLabel(title)
            Text(target.completed == true ? tr("已读") : target.canResetReading ? tr("在读") : tr("未读"))
                .font(.caption).foregroundStyle(.secondary)
            if items.count > 1 {
                Menu(tr("目录")) {
                    ForEach(items) { item in
                        NavigationLink(item.title, value: item)
                    }
                }
            }
            if !account.offline {
                Button(target.canResetReading ? tr("继续阅读") : tr("开始阅读")) {
                    Task { await openReader(target) }
                }.font(.caption)
            }
        }
    }

    func row(_ title: String, _ cards: [Card], readingList: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(title).font(.system(size: 17, weight: .semibold))
                if !cards.isEmpty && query.tab == 0 {
                    Text(tr("# 册", cards.count)).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
            }
            if cards.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "book")
                        .font(.title3)
                    if loading {
                        Text(tr("正在加载…"))
                    } else if readingList {
                        Text(tr("暂时没有待读的书"))
                        Text(tr("在书籍详情点「加入待读」")).font(.caption2).foregroundStyle(.secondary.opacity(0.8))
                    } else {
                        Text(tr("暂无书籍"))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 108)
                .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 12) {
                        ForEach(cards) { card in
                            cover(card, singleLine: true).frame(width: 96)
                        }
                    }
                }
            }
        }
    }

    func grid(_ cards: [Card]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 12)], spacing: 16) {
            ForEach(cards) { card in cover(card) }
        }
    }

    func cover(_ card: Card, singleLine: Bool = false) -> some View {
        NavigationLink(value: card) {
            VStack(alignment: .leading, spacing: 6) {
                Cover(card: card, account: account)
                if card.positionConflict == true { Text(tr("位置冲突，请选择保留的位置")).font(.caption2) }
                if card.unsynced == true { Text(tr("待同步")).font(.caption2).foregroundStyle(Color.gold) }
                Text(card.title)
                    .font(.system(size: 12))
                    .lineLimit(singleLine ? 1 : 2, reservesSpace: !singleLine)
                VStack(spacing: 3) {
                    HStack {
                        Text(card.profile).foregroundStyle(.secondary)
                        Spacer()
                        Text("\(card.percent)%").foregroundStyle(Color.gold)
                    }
                    .font(.system(size: 9, design: .monospaced))
                    GeometryReader { frame in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.22))
                            Capsule().fill(Color.gold)
                                .frame(width: frame.size.width * CGFloat(card.percent) / 100)
                        }
                    }
                    .frame(height: 2)
                }
            }
        }.buttonStyle(.plain)
            .accessibilityLabel(card.title)
            .accessibilityIdentifier(query.tab == 1 ? "catalog.result." + card.id : card.title)
    }
}

struct Cover: View {
    let card: Card
    let account: Account
    @State private var image: UIImage?
    @State private var loadedID: String?
    private static let tints = [
        (0x2c3a3a, 0x101919), (0x3a2c2c, 0x191313), (0x2b3340, 0x121721),
        (0x333c2c, 0x171b12), (0x3a3428, 0x191710), (0x2f2b3a, 0x141220),
    ]

    private var placeholder: some View {
        let hash = card.id.utf16.reduce(0) { ($0 + Int($1)) % 97 }
        let tint = Self.tints[hash % Self.tints.count]
        return LinearGradient(colors: [.adaptive(tint.0, tint.0), .adaptive(tint.1, tint.1)],
                              startPoint: .topLeading, endPoint: .bottomTrailing)
            .overlay {
                GeometryReader { bounds in
                    Text(verbatim: card.title.first.map(String.init) ?? "·")
                        .font(.system(size: max(16, bounds.size.width * 0.42), weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }.accessibilityHidden(true)
    }

    var body: some View {
        Rectangle().fill(Color.panel).aspectRatio(0.7, contentMode: .fit).overlay {
            if let image, loadedID == card.id {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                placeholder
            }
        }.clipShape(RoundedRectangle(cornerRadius: 8)).task(id: card.id) {
            guard card.safe, !account.offline else {
                return
            }
            if let data = try? await account.session.request("api/v1/books/\(card.id)/thumbnail") {
                guard !Task.isCancelled else { return }
                withAnimation(.easeOut(duration: 0.16)) {
                    loadedID = card.id
                    image = UIImage(data: data)
                }
            }
        }
    }
}

private struct ReaderLaunch: Identifiable {
    let id = UUID()
    let book: Book
    let start: Int?
    let privateReading: Bool
}

struct BookView: View {
    let account: Account
    let card: Card
    let cached: Book?
    @State var privateReading: Bool
    @State private var book: Book?
    @State private var launch: ReaderLaunch?
    @State private var available = false
    @State private var snapshot: Book?
    @State private var preview = false
    @State private var localCard: Card?
    @State private var message = ""
    @State private var attempt = 0
    @State private var changeRead = false
    @AppStorage("syncProgress", store: AppWords.preferences) private var syncEnabled = true
    @State private var complete = false
    @State private var marking = false
    @State private var reviewCompletion = false
    @State private var abandonment: ProgressSync.CompletionAttempt?
    @State private var completionHistory: [ProgressSync.CompletionAttempt] = []
    @State private var unresolved = true
    @ScaledMetric(relativeTo: .caption) private var actionWidth = 72.0
    @State private var zoom = false
    @State private var wanted: Bool?
    @State private var changing = false
    @State private var toc = ContentsPage()
    @State private var custom = ""
    @State private var showCustom = false
    @State private var reverse = false
    @State private var showInfo = false
    @State private var showCollections = false
    @State private var showSeries = false
    @State private var showReadlists = false
    @State private var showTransfers = false
    @State private var compactHeight = false

    private var current: Card { localCard ?? book?.card ?? card }
    private var stateLabel: String {
        if current.completed == true { return tr("已读") }
        return current.page ?? 0 > 0 ? tr("在读 · #%", current.percent) : tr("未读")
    }

    var body: some View {
        List {
            HStack(alignment: .top, spacing: 14) {
                Button {
                    zoom = true
                } label: {
                    Cover(card: current, account: account)
                        .frame(width: compactHeight ? 86 : 104, height: compactHeight ? 120 : 146)
                }.buttonStyle(.plain).disabled(account.offline)
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        pill(account.offline ? tr("离线副本") : tr("云端"))
                        pill(current.profile == "DIVINA" ? tr("漫画") : current.profile)
                        pill(stateLabel, highlight: current.completed == true || (current.page ?? 0) > 0)
                    }
                    if current.positionConflict == true { Text(tr("位置冲突，请选择保留的位置")).font(.caption2) }
                    if current.unsynced == true { Text(tr("待同步")).font(.caption2).foregroundStyle(Color.gold) }
                    Text(current.title)
                        .accessibilityIdentifier("detail.title")
                        .font(.system(.title3, design: .serif).bold())
                        .lineLimit(3)
                    if let author = current.authors, !author.isEmpty {
                        Text(author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    if let book {
                        HStack(spacing: 12) {
                            Text(tr("格式") + " · " + (current.profile == "DIVINA" ? tr("漫画") : current.profile))
                            Text((book.text ? tr("章数") : tr("页数")) + " · \(book.count)")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        Button {
                            showInfo.toggle()
                        } label: {
                            Label(tr("完整信息"), systemImage: showInfo ? "chevron.up" : "chevron.down")
                                .font(.caption)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.panel, in: RoundedRectangle(cornerRadius: 8))
                                .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.28)))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .listRowInsets(EdgeInsets(top: compactHeight ? 4 : 8, leading: 16, bottom: compactHeight ? 4 : 8, trailing: 16))
            .listRowSeparator(.hidden)
            .listRowBackground(Color.paper)
            if showInfo {
                BookMetadataRows(card: current)
            }
            if !message.isEmpty {
                Text(message).font(.footnote)
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.paper)
            }
            if snapshot != nil {
                Button(tr("只读打开已下载快照")) { preview = true }
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.paper)
            }
            if let book {
                VStack(spacing: 10) {
                    HStack(spacing: 10) {
                        Button {
                            launch = ReaderLaunch(book: book, start: nil, privateReading: privateReading)
                        } label: {
                            Label(current.canResetReading ? tr("继续阅读") : tr("开始阅读"), systemImage: "book")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .frame(maxWidth: .infinity, minHeight: compactHeight ? 38 : 42)
                                .background(Color.gold, in: RoundedRectangle(cornerRadius: 11))
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("detail.read")
                        Button {
                            launch = ReaderLaunch(book: book, start: nil, privateReading: true)
                        } label: {
                            Label(tr("隐身阅读"), systemImage: privateReading ? "eye.slash.fill" : "eye.slash")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(privateReading ? Color.gold : Color.primary)
                                .frame(minHeight: compactHeight ? 38 : 42)
                                .padding(.horizontal, 14)
                                .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 11)
                                        .stroke(privateReading ? Color.gold.opacity(0.55) : Color.secondary.opacity(0.25))
                                )
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("detail.incognito")
                    }
                    if !account.offline {
                        detailActions(book)
                    }
                }
                .padding(10)
                .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 6, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.paper)
                if current.profile == "PDF" {
                    Text(tr("远程 PDF 暂不支持离线缓存")).font(.caption).foregroundStyle(.secondary)
                        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 4, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.paper)
                }
                if available || account.offline {
                    Text(tr("已缓存")).font(.caption).foregroundStyle(.secondary)
                        .listRowInsets(EdgeInsets(top: 0, leading: 16, bottom: 4, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.paper)
                }
                if !account.offline {
                    BookReadingSummary(account: account, card: current).id(attempt)
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 6, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.paper)
                }
                contents(book)
                if !account.offline {
                    if let key = current.seriesId {
                        Button {
                            showSeries = true
                        } label: {
                            detailLinkRow(tr("系列详情"))
                        }
                        .buttonStyle(.borderless)
                        .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.paper)

                        Button {
                            showCollections = true
                        } label: {
                            detailLinkRow(tr("合集"))
                        }
                        .buttonStyle(.borderless)
                        .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.paper)
                        .sheet(isPresented: $showCollections) {
                            NavigationStack {
                                GroupsView(account: account, kind: .collections, member: key, incognito: privateReading)
                                    .toolbar { Button(tr("关闭")) { showCollections = false } }
                            }
                        }
                    }
                    Button {
                        showReadlists = true
                    } label: {
                        detailLinkRow(tr("书单"))
                    }
                    .buttonStyle(.borderless)
                    .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.paper)

                    if current.profile != "PDF" {
                        Button {
                            showTransfers = true
                        } label: {
                            detailLinkRow(tr("下载队列"))
                        }
                        .buttonStyle(.borderless)
                        .accessibilityIdentifier("detail.transfers")
                        .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.paper)
                    }
                }
            } else if message.isEmpty {
                ProgressView()
            } else {
                Button(tr("重试")) { attempt += 1 }
            }
            Color.clear.frame(height: 12).accessibilityHidden(true)
        }.listStyle(.plain).scrollContentBackground(.hidden).background(Color.paper)
            .onGeometryChange(for: Bool.self) { $0.size.height < 700 } action: { compactHeight = $0 }
            .environment(\.defaultMinListRowHeight, 36)
            .disabled(marking)
            .navigationTitle(tr("书籍详情"))
            .toolbar(.visible, for: .navigationBar)
            .navigationDestination(isPresented: $showSeries) {
                if let key = current.seriesId {
                    Volumes(account: account, source: .series(key), incognito: privateReading)
                }
            }
            .navigationDestination(isPresented: $showReadlists) {
                GroupsView(account: account, kind: .readlists, member: current.id, incognito: privateReading)
            }
            .navigationDestination(isPresented: $showTransfers) {
                StorageView(account: account)
            }
            .sheet(isPresented: $zoom) {
                CoverPreview(card: current, account: account)
            }
            .alert(tr("自定义每页数量"), isPresented: $showCustom) {
                TextField("1 – 500", text: $custom).keyboardType(.numberPad)
                Button(tr("取消"), role: .cancel) {}
                Button(tr("确定")) {
                    if let value = Int(custom) {
                        toc.resize(value)
                    }
                }
            }
            .task(id: attempt) {
                book = nil
                wanted = nil
                message = ""
                do {
                    if account.offline {
                        guard let cached else {
                            throw Failure.storage
                        }
                        localCard = try account.store.offlineCard(cached)
                        toc.load(text: cached.text, count: cached.count)
                        book = cached
                    } else {
                        snapshot = nil
                        available = false
                        if let copy = try account.store.registered().first(where: { $0.id == card.id }),
                           await account.store.verified(copy) {
                            snapshot = copy
                            available = true
                        }
                        await account.session.lastFinish?.value
                        let loaded = try await account.session.open(card)
                        try account.session.check()
                        toc.load(text: loaded.text, count: loaded.count)
                        let sync = ProgressSync(book: loaded, store: account.store, session: account.session)
                        reviewCompletion = try sync.needsCompletionReview()
                        completionHistory = try sync.completionHistory()
                        let progress = try sync.state()
                        unresolved = try account.store.blocked(loaded) || progress.pending != nil || progress.conflict
                        book = loaded
                        await updateWanted(nil)
                    }
                } catch {
                    if !Task.isCancelled {
                        if error as? Failure == .denied { snapshot = nil }
                        message = error.localizedDescription
                    }
                }
            }
            .fullScreenCover(isPresented: $preview) {
                if let snapshot {
                    let isolated = Account(session: account.session, store: account.store, offline: true,
                        heartbeat: false, transfers: account.transfers, resume: nil, snapshotOnly: true)
                    Reader(account: isolated, book: snapshot, start: 1, privateReading: true)
                }
            }
            .fullScreenCover(item: $launch, onDismiss: { attempt += 1 }) { target in
                Reader(account: account, book: target.book, start: target.start, privateReading: target.privateReading)
            }
    }

    private func pill(_ text: String, highlight: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(highlight ? Color.gold : .secondary)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(highlight ? Color.gold.opacity(0.12) : Color.panel, in: RoundedRectangle(cornerRadius: 6))
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(highlight ? Color.gold.opacity(0.4) : Color.secondary.opacity(0.28))
            )
    }

    private func action(_ title: String, _ icon: String, perform: @escaping () -> Void) -> some View {
        Button(action: perform) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                Text(title).font(.caption).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }.accessibilityLabel(title)
    }

    @ViewBuilder private func detailActions(_ book: Book) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: actionWidth), spacing: 6)], spacing: 8) {
            if reviewCompletion {
                action(tr("仅回查"), "arrow.clockwise") { change(book, review: true) }
                    .disabled(!syncEnabled)
                action(tr("放弃未决操作"), "archivebox") {
                    let sync = ProgressSync(book: book, store: account.store, session: account.session)
                    do {
                        abandonment = try sync.completionSnapshot()
                    } catch {
                        message = error.localizedDescription
                    }
                }.disabled(!syncEnabled).accessibilityIdentifier("detail.abandon")
            } else {
                action(tr("标记已读"), "checkmark") {
                    complete = true
                    changeRead = true
                }.disabled(!syncEnabled || unresolved || !current.canMarkRead)
                    .accessibilityIdentifier("detail.complete")
                action(tr("重置阅读进度"), "xmark") {
                    complete = false
                    changeRead = true
                }.disabled(!syncEnabled || unresolved || !current.canResetReading)
                    .accessibilityIdentifier("detail.reset")
            }
            action(wanted == nil ? tr("查询待读状态") : wanted == true ? tr("移除待读") : tr("加入待读"), "bookmark") {
                Task { await updateWanted(wanted.map { !$0 }) }
            }.disabled(changing)
            if current.profile != "PDF" {
                action(tr("离线缓存"), "arrow.down.to.line") {
                    do {
                        try account.transfers.enqueue(book)
                        message = tr("请在下载队列查看进度")
                    } catch { message = error.localizedDescription }
                }
            }
        }.buttonStyle(.borderless)
            .onChange(of: syncEnabled) { if !syncEnabled { changeRead = false } }
            .alert(complete ? tr("标记已读") : tr("重置阅读进度"), isPresented: $changeRead) {
                Button(tr("确认"), role: .destructive) { change(book, review: false) }
                Button(tr("取消"), role: .cancel) {}
            } message: {
                Text(tr("确认修改服务器上的阅读记录？"))
            }
            .alert(tr("放弃未决操作"), isPresented: Binding(
                get: { abandonment != nil },
                set: { if !$0 { abandonment = nil } }
            ), presenting: abandonment) { snapshot in
                Button(tr("确认"), role: .destructive) { change(book, review: true, abandon: snapshot) }
                Button(tr("取消"), role: .cancel) {}
            } message: { _ in
                Text(tr("保留本机历史并重新读取当前进度。不会再次提交或撤销服务器上的变更。"))
            }
        if !completionHistory.isEmpty {
            DisclosureGroup(tr("已放弃的操作")) {
                ForEach(Array(completionHistory.enumerated()), id: \.offset) { _, entry in
                    Text((entry.completed ? tr("标记已读") : tr("重置阅读进度")) + " · " +
                         tr("第 # 页", entry.before.page ?? 0))
                }
            }
        }
        if !syncEnabled {
            Text(tr("开启进度同步后才能修改云端已读状态。")).font(.footnote).foregroundStyle(.secondary)
        }
    }

    private func change(_ book: Book, review: Bool, abandon: ProgressSync.CompletionAttempt? = nil) {
        guard !marking, syncEnabled, review || !unresolved else { return }
        marking = true
        let completed = complete
        Task {
            defer { marking = false }
            let sync = ProgressSync(book: book, store: account.store, session: account.session)
            do {
                if let abandon {
                    try await sync.abandonCompletion(abandon)
                } else if review {
                    _ = try await sync.reviewCompletion()
                } else {
                    _ = try await sync.setCompleted(completed)
                }
                attempt += 1
            } catch {
                reviewCompletion = (try? sync.needsCompletionReview()) ?? true
                message = tr("阅读状态未确认，请重开详情核对 · ") + error.localizedDescription
            }
        }
    }

    private func updateWanted(_ change: Bool?) async {
        guard !changing else { return }
        changing = true
        defer { changing = false }
        do {
            wanted = try await account.session.wanted(card, change: change)
            message = ""
        } catch {
            wanted = nil
            message = tr("待读未确认 · ") + error.localizedDescription
        }
    }

    private func detailLinkRow(_ title: String) -> some View {
        HStack {
            Text(title)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(Color(uiColor: .label))
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(Color(uiColor: .secondaryLabel))
        }
        .padding(.horizontal, 14)
        .frame(maxWidth: .infinity, minHeight: 44)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.18)))
        .contentShape(Rectangle())
    }

    @ViewBuilder private func contents(_ book: Book) -> some View {
        let last = (book.count - 1) / toc.size
        Section(tr("目录")) {
            HStack(spacing: 8) {
                Button {
                    reverse.toggle()
                    toc.page = 0
                } label: {
                    tocPill(reverse ? tr("倒序") : tr("正序"))
                }
                Button {
                    toc.toggle()
                } label: {
                    tocPill(toc.grid ? tr("列表") : tr("网格"))
                }
                Spacer()
                Button {
                    custom = String(toc.size)
                    showCustom = true
                } label: {
                    tocPill(tr("每页 #", toc.size))
                }
            }
            .buttonStyle(.borderless)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.paper)
            if toc.grid {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 56))]) {
                    entries(book)
                }
                .buttonStyle(.borderless)
                .listRowSeparator(.hidden)
                .listRowBackground(Color.paper)
            } else {
                entries(book)
            }
            HStack {
                Button {
                    toc.page -= 1
                } label: {
                    tocPill(tr("上一页"), disabled: toc.page == 0)
                }
                .disabled(toc.page == 0)
                Spacer()
                Text("\(toc.page + 1) / \(last + 1)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    toc.page += 1
                } label: {
                    tocPill(tr("下一页"), disabled: toc.page >= last)
                }
                .disabled(toc.page >= last)
            }
            .buttonStyle(.borderless)
            .listRowSeparator(.hidden)
            .listRowBackground(Color.paper)
        }
    }

    private func tocPill(_ title: String, disabled: Bool = false) -> some View {
        Text(title)
            .font(.caption.weight(.medium))
            .foregroundStyle(disabled ? Color(uiColor: .tertiaryLabel) : Color(uiColor: .label))
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Color.panel, in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.secondary.opacity(0.24)))
    }

    private func entries(_ book: Book) -> some View {
        ForEach(toc.numbers(count: book.count, reverse: reverse), id: \.self) { n in
            let active = current.page == n
            Button {
                launch = ReaderLaunch(book: book, start: n, privateReading: privateReading)
            } label: {
                HStack {
                    Text(String(n))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(active ? Color.gold : Color(uiColor: .secondaryLabel))
                    if !toc.grid {
                        Text(book.text ? book.entries[n - 1].title : tr("第 # 页", n))
                            .foregroundStyle(active ? Color.gold : Color(uiColor: .label))
                            .lineLimit(2)
                        Spacer()
                    }
                }
                .padding(.horizontal, toc.grid ? 0 : 12)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    active ? Color.gold.opacity(0.22) : Color.panel,
                    in: RoundedRectangle(cornerRadius: 8)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(active ? Color.gold.opacity(0.45) : Color.secondary.opacity(0.18))
                )
            }
            .accessibilityIdentifier("detail.entry.\(n)")
            .listRowSeparator(.hidden)
            .listRowBackground(Color.paper)
        }
    }
}
