import SwiftUI

private struct SeriesLaunch: Identifiable {
    let id = UUID()
    let book: Book
    let privateReading: Bool
}

struct GroupsView: View {
    let account: Account
    let kind: GroupKind
    var member: String?
    let incognito: Bool
    @State private var search = ""
    @State private var groups: [LibraryGroup] = []
    @State private var listGeneration = UUID()
    @State private var name = ""
    @State private var message = ""
    @State private var busy = false
    @State private var selection: LibraryGroup?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if busy {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 80)
                }
                if !message.isEmpty {
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.22)))
                }
                if member != nil && account.session.canManageGroups {
                    VStack(alignment: .leading, spacing: 10) {
                        TextField(tr("新建") + kind.title, text: $name)
                            .padding(12)
                            .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                        Button {
                            save(nil)
                        } label: {
                            Text(tr("新建并加入"))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .frame(maxWidth: .infinity, minHeight: 40)
                                .background(Color.gold, in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .disabled(name.isEmpty)
                    }
                    .padding(14)
                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))
                } else if !account.session.canManageGroups {
                    Text(tr("仅管理员可修改"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                }
                if groups.isEmpty && !busy && message.isEmpty {
                    VStack(spacing: 10) {
                        Image(systemName: kind == .collections ? "square.grid.2x2" : "list.bullet")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text(tr("暂无") + kind.title)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(tr("可在书籍详情中加入合集或书单。"))
                            .font(.caption2)
                            .foregroundStyle(.secondary.opacity(0.8))
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity, minHeight: 160)
                    .padding()
                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))
                }
                if !groups.isEmpty {
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        TextField(tr("搜索书库"), text: $search)
                            .font(.subheadline)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                        if !search.isEmpty {
                            Button {
                                search = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.18)))
                }
                ForEach(groups.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { group in
                    if let member, account.session.canManageGroups {
                        let exists = (try? group.members(kind).contains(member)) == true
                        Button {
                            selection = group
                        } label: {
                            HStack {
                                Text(group.name)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if exists {
                                    groupPill(tr("已加入"), accent: true)
                                } else if group.filtered {
                                    groupPill(tr("只读"))
                                }
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(group.filtered || exists)
                    } else if kind == .readlists {
                        ReadListRow(account: account, group: group, incognito: incognito)
                            .id(group.id + listGeneration.uuidString)
                    } else {
                        NavigationLink {
                            Volumes(account: account, source: .group(kind, group), incognito: incognito)
                        } label: {
                            HStack {
                                Text(group.name)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(.primary)
                                Spacer()
                                if group.filtered {
                                    groupPill(tr("只读"))
                                }
                                Image(systemName: "chevron.right")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color.paper)
        .navigationTitle(kind.title)
        .disabled(busy)
        .confirmationDialog(tr("服务器会替换整个成员列表，其他管理员同时编辑可能丢失变更。"),
                            isPresented: Binding(get: { selection != nil }, set: { if !$0 { selection = nil } }),
                            presenting: selection) { group in
            Button(tr("加入「#」", group.name)) { save(group) }
        }
        .task { await load() }
        .refreshable { await load() }
    }

    private func load() async {
        guard !busy else {
            return
        }
        busy = true
        defer { busy = false }
        message = ""
        do {
            groups = try await account.session.groups(kind)
            if kind == .readlists {
                account.session.filteredLists.removeAll()
                listGeneration = UUID()
            }
        } catch {
            message = error.localizedDescription
        }
    }

    private func save(_ group: LibraryGroup?) {
        guard !busy, let member else {
            return
        }
        busy = true
        Task {
            defer { busy = false }
            do {
                let saved = try await account.session.addMember(member, kind: kind, to: group, name: name,
                                                                store: account.store)
                groups = groups.filter { $0.id != saved.id } + [saved]
                name = ""
                message = tr("已回读确认 · ") + saved.name
            } catch Failure.duplicate {
                message = tr("名称或成员已存在")
            } catch Failure.denied {
                message = tr("没有修改权限")
            } catch {
                message = tr("操作未确认，下拉刷新核对 · ") + error.localizedDescription
            }
        }
    }
}

struct Volumes: View {
    enum Source {
        case wanted
        case group(GroupKind, LibraryGroup)
        case series(String)
        case catalog
    }
    let account: Account
    let source: Source
    let incognito: Bool
    var sort = "metadata.titleSort,asc"
    @State private var title = ""
    @State private var summary = ""
    @State private var showSummary = false
    @State private var overview: BookSeries?
    @State private var books: [Detail] = []
    @State private var series: [BookSeries] = []
    @State private var resume: Card?
    @State private var directLaunch: SeriesLaunch?
    @State private var page = 0
    @State private var pages = 0
    @State private var busy = false
    @State private var problem = ""
    @State private var token = UUID()

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                if busy {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 140)
                }
                if !problem.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(problem).font(.footnote).foregroundStyle(.red)
                        Button(tr("重试")) { Task { await load() } }
                            .font(.caption.weight(.medium))
                            .buttonStyle(.bordered)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.red.opacity(0.28)))
                } else if !busy {
                    if case .series(let id) = source, let overview {
                        seriesHeader(overview)
                        seriesActions(id)
                        if showSummary && !summary.isEmpty {
                            Text(summary)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .padding(14)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
                        }
                    } else if !summary.isEmpty {
                        DisclosureGroup(tr("系列简介")) { Text(summary) }
                            .padding(14)
                            .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
                    }
                    if books.isEmpty && series.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "books.vertical")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                            if case .group(.collections, _) = source {
                                Text(tr("这个合集还没有系列"))
                            } else {
                                Text(tr("暂无内容"))
                            }
                        }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 140)
                        .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))
                    }
                    if !series.isEmpty {
                        VStack(spacing: 10) {
                            ForEach(series) { item in
                                NavigationLink {
                                    Volumes(account: account, source: .series(item.id), incognito: incognito)
                                } label: {
                                    HStack {
                                        SeriesSummary(series: item)
                                        Spacer()
                                        Image(systemName: "chevron.right")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(14)
                                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                    if !books.isEmpty {
                        if case .series = source {
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(tr("分册")).font(.system(size: 17, weight: .semibold))
                                Text(tr("# 册", books.count)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        VStack(spacing: 0) {
                            ForEach(Array(books.enumerated()), id: \.element.id) { idx, detail in
                                if idx > 0 {
                                    Divider().opacity(0.45).padding(.leading, 78)
                                }
                                NavigationLink {
                                    BookView(account: account, card: detail.card, cached: nil, privateReading: incognito)
                                } label: {
                                    HStack(spacing: 12) {
                                        Cover(card: detail.card, account: account)
                                            .frame(width: 52, height: 74)
                                        VStack(alignment: .leading, spacing: 6) {
                                            Text(detail.card.title)
                                                .font(.subheadline.weight(.medium))
                                                .foregroundStyle(.primary)
                                                .lineLimit(2)
                                            HStack(spacing: 6) {
                                                groupPill(detail.card.profile == "DIVINA" ? tr("漫画") : detail.card.profile)
                                                groupPill("#\(idx + 1 + page * 32)")
                                                groupPill("\(detail.card.percent)%", accent: detail.card.percent > 0)
                                            }
                                        }
                                        Spacer(minLength: 4)
                                        Image(systemName: "chevron.right")
                                            .font(.caption2.weight(.semibold))
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(12)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
                        .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))
                    }
                    if pages > 1 {
                        HStack {
                            Button(tr("上一页")) { page -= 1 }
                                .disabled(page == 0)
                                .buttonStyle(.bordered)
                            Spacer()
                            Text("\(page + 1) / \(max(1, pages))")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(tr("下一页")) { page += 1 }
                                .disabled(page + 1 >= pages)
                                .buttonStyle(.bordered)
                        }
                    }
                }
            }
            .padding(16)
            .frame(maxWidth: 820, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color.paper)
        .fullScreenCover(item: $directLaunch, onDismiss: { Task { await load() } }) { target in
            Reader(account: account, book: target.book, start: nil, privateReading: target.privateReading)
        }
        .navigationTitle(title)
        .task(id: page) { await load() }
        .refreshable { await load() }
    }

    @ViewBuilder private func seriesHeader(_ overview: BookSeries) -> some View {
        HStack(alignment: .top, spacing: 14) {
            if let coverCard = resume ?? books.first?.card {
                Cover(card: coverCard, account: account).frame(width: 100, height: 140)
            }
            VStack(alignment: .leading, spacing: 10) {
                groupPill(tr("# 册", overview.booksCount))
                Text(overview.metadata.title)
                    .font(.system(.title3, design: .serif).bold())
                    .lineLimit(3)
                if let counts = overview.counts, overview.booksCount > 0 {
                    let fraction = Double(counts.read) / Double(overview.booksCount)
                    HStack(spacing: 12) {
                        ZStack {
                            Circle().stroke(Color.secondary.opacity(0.18), lineWidth: 5)
                            Circle().trim(from: 0, to: fraction)
                                .stroke(Color.gold, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                            Text("\(Int(fraction * 100))%")
                                .font(.caption2.bold().monospacedDigit())
                                .foregroundStyle(Color.gold)
                        }
                        .frame(width: 52, height: 52)
                        VStack(alignment: .leading, spacing: 3) {
                            Text(tr("已读 # / # 册", counts.read, overview.booksCount))
                                .font(.subheadline.weight(.medium))
                            Text(tr("在读 # 册", counts.active))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }

    private func seriesActions(_ seriesID: String) -> some View {
        VStack(spacing: 10) {
            if let resume {
                HStack(spacing: 10) {
                    Button {
                        Task { await openSeriesBook(resume, privateReading: incognito) }
                    } label: {
                        Label(tr("继续阅读 · ") + resume.title, systemImage: "book")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .foregroundStyle(Color(uiColor: .systemBackground))
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .padding(.horizontal, 8)
                            .background(Color.gold, in: RoundedRectangle(cornerRadius: 11))
                    }
                    .buttonStyle(.plain)
                    Button {
                        Task { await openSeriesBook(resume, privateReading: true) }
                    } label: {
                        Label(tr("隐身阅读"), systemImage: incognito ? "eye.slash.fill" : "eye.slash")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(incognito ? Color.gold : .primary)
                            .frame(minHeight: 42)
                            .padding(.horizontal, 14)
                            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 11))
                            .overlay(
                                RoundedRectangle(cornerRadius: 11)
                                    .stroke(incognito ? Color.gold.opacity(0.5) : Color.secondary.opacity(0.25))
                            )
                    }
                    .buttonStyle(.plain)
                }
            }
            HStack(spacing: 10) {
                if !summary.isEmpty {
                    Button {
                        showSummary.toggle()
                    } label: {
                        Label(tr("系列简介"), systemImage: "info.circle")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.primary)
                            .frame(maxWidth: .infinity, minHeight: 38)
                            .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .buttonStyle(.plain)
                }
                NavigationLink {
                    GroupsView(account: account, kind: .collections, member: seriesID, incognito: incognito)
                } label: {
                    Label(tr("合集"), systemImage: "square.grid.2x2")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(10)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
    }

    private func openSeriesBook(_ card: Card, privateReading: Bool) async {
        do {
            let opened = try await account.session.open(card)
            directLaunch = SeriesLaunch(book: opened, privateReading: privateReading)
        } catch {
            problem = error.localizedDescription
        }
    }

    private func load() async {
        let id = UUID()
        token = id
        busy = true
        problem = ""
        defer { if token == id { busy = false } }
        let session = account.session
        var query = ["page": String(page), "size": "32"]
        do {
            let result: Results
            switch source {
            case .wanted:
                title = tr("待读")
                let list: WantedBooks = try await session.json("api/lantai/v1/want-to-read", query)
                result = Results(content: list.items, totalPages: ((list.total ?? 0) + 31) / 32)
            case .series(let key):
                guard safeIdentifier(key) else { throw Failure.invalid }
                let value: BookSeries = try await session.json("api/v1/series/" + key)
                guard value.id == key, token == id else { throw Failure.invalid }
                title = value.metadata.title
                summary = value.metadata.summary
                overview = value
                query["sort"] = "metadata.numberSort,asc"
                let path = "api/v1/series/\(key)/books"
                result = try await session.json(path, query)
                guard result.totalPages <= 625 else { throw Failure.invalid }
                var candidates = [Card]()
                for n in 0..<max(1, result.totalPages) {
                    guard token == id else { return }
                    query["page"] = String(n)
                    let slice: Results = n == page ? result : try await session.json(path, query)
                    guard slice.totalPages == result.totalPages else { throw Failure.uncertain }
                    candidates.append(contentsOf: slice.content.map(\.card))
                    if candidates.contains(where: { $0.completed != true && ($0.page ?? 0) > 0 }) { break }
                }
                guard token == id else { return }
                resume = Card.resume(candidates)
            case .group(.readlists, let group):
                title = group.name
                result = try await session.readListPage(group, page: page)
            case .group(.collections, let group):
                title = group.name
                let value: LibraryPage<BookSeries> = try await session.json("api/v1/collections/\(group.id)/series", query)
                guard token == id else { return }
                series = value.content
                pages = value.totalPages
                return
            case .catalog:
                title = tr("全部系列")
                query["sort"] = sort
                query["readerView"] = "true"
                let value: LibraryPage<BookSeries> = try await session.json("api/v1/series/list", query,
                                                                             method: "POST", body: Data("{}".utf8))
                guard token == id else { return }
                series = value.content
                pages = value.totalPages
                return
            }
            guard token == id else { return }
            books = result.content
            pages = result.totalPages
        } catch Failure.uncertain {
            if token == id {
                problem = tr("书单顺序或页数已变化，请下拉刷新")
            }
        } catch {
            if token == id {
                problem = error.localizedDescription
            }
        }
    }
}

private struct ReadListRow: View {
    let account: Account
    let group: LibraryGroup
    let incognito: Bool
    @State private var expanded = false
    @State private var result: Results?
    @State private var problem = ""
    @State private var page = 0
    @State private var attempt = 0

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            if expanded {
                VStack(alignment: .leading, spacing: 8) {
                    if let result {
                        if result.content.isEmpty {
                            Text(tr("暂无可读书籍")).font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(result.content, id: \.id) { book in
                            NavigationLink {
                                BookView(account: account, card: book.card, cached: nil, privateReading: incognito)
                            } label: {
                                HStack(spacing: 8) {
                                    if group.ordered == true,
                                        let position = group.bookIds?.firstIndex(of: book.id) {
                                        Text(String(position + 1))
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(book.card.title)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                        .lineLimit(2)
                                    Spacer()
                                    if book.unavailable {
                                        Text(tr("不可读")).font(.caption).foregroundStyle(.secondary)
                                    } else {
                                        Text("\(book.card.percent)%")
                                            .font(.caption.monospacedDigit())
                                            .foregroundStyle(Color.gold)
                                            .fixedSize()
                                    }
                                }
                                .padding(.vertical, 6)
                            }
                            .buttonStyle(.plain)
                            .disabled(book.unavailable)
                        }
                        if result.totalPages > 1 {
                            HStack {
                                Button(tr("上一页")) { page -= 1 }.disabled(page == 0)
                                Spacer()
                                Button(tr("下一页")) { page += 1 }.disabled(page + 1 >= result.totalPages)
                            }
                            .font(.caption)
                            .buttonStyle(.borderless)
                        }
                    } else if !problem.isEmpty {
                        Button(problem + tr(" · 重试")) { attempt += 1 }
                            .font(.caption)
                    } else {
                        ProgressView().padding(.vertical, 8)
                    }
                }
                .padding(.top, 8)
                .task(id: "\(group.lastModifiedDate)-\(page)-\(attempt)") {
                    result = nil
                    problem = ""
                    do {
                        let value = try await account.session.readListPage(group, page: page)
                        try account.session.check()
                        result = value
                    } catch Failure.uncertain {
                        if !Task.isCancelled {
                            problem = tr("书单顺序或页数已变化，请下拉刷新")
                        }
                    } catch {
                        if !Task.isCancelled {
                            problem = error.localizedDescription
                        }
                    }
                }
            }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text(group.name).font(.subheadline.weight(.medium)).foregroundStyle(.primary)
                HStack(spacing: 6) {
                    groupPill(group.ordered == true ? tr("手动排序") : tr("默认排序"))
                    if group.filtered {
                        groupPill(tr("部分书籍受限"))
                    }
                }
            }
        }
        .padding(14)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
    }
}

private struct SeriesSummary: View {
    let series: BookSeries

    var body: some View {
        HStack(spacing: 14) {
            if let counts = series.counts, series.booksCount > 0 {
                let fraction = Double(counts.read) / Double(series.booksCount)
                ZStack {
                    Circle().stroke(Color.secondary.opacity(0.15), lineWidth: 5)
                    Circle().trim(from: 0, to: fraction)
                        .stroke(Color.gold, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text("\(Int(fraction * 100))%").font(.caption.monospacedDigit())
                }.frame(width: 52, height: 52)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(series.metadata.title).font(.headline).lineLimit(2)
                Text(tr("# 册", series.booksCount)).font(.caption).foregroundStyle(.secondary)
                if let counts = series.counts {
                    Text(tr("已读 # · 在读 # · 未读 #", counts.read, counts.active, counts.unread))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }.padding(.vertical, 4)
    }
}

private func groupPill(_ text: String, accent: Bool = false) -> some View {
    Text(text)
        .font(.system(size: 10, weight: .medium).monospacedDigit())
        .foregroundStyle(accent ? Color.gold : .secondary)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(accent ? Color.gold.opacity(0.12) : Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
        .overlay(RoundedRectangle(cornerRadius: 6).stroke(accent ? Color.gold.opacity(0.35) : Color.secondary.opacity(0.22)))
}
