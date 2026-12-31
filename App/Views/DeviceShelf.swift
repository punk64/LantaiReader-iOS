import SwiftUI
import UniformTypeIdentifiers

@MainActor @Observable
final class DeviceShelfModel {
    private var store: Store?
    var index = DeviceIndex()
    var errors: [String] = []
    var task: Task<Void, Never>?
    var scanToken = UUID()
    var fileProgress: (Int, Int)?
    var sourceProgress: (index: Int, total: Int, name: String)?
    var selected: DeviceBook?
    var document: LocalDocument?

    func load(scope: String) {
        do {
            let root = URL.applicationSupportDirectory.appendingPathComponent(
                "DeviceBooks", isDirectory: true)
            let disk = try Store(root: root, scope: scope)
            store = disk
            index = try disk.get("index") ?? DeviceIndex()
            for i in index.books.indices {
                let id = index.books[i].id
                index.books[i].voice = try disk.get("voice/" + id)
                if let position: DevicePosition = try disk.get("position/" + id) {
                    index.books[i].position = position
                }
            }
            for i in index.sources.indices {
                if (try? DeviceScan.resolve(index.sources[i])) == nil { index.sources[i].unavailable = true }
            }
        } catch { errors = [Failure.storage.localizedDescription] }
    }

    func save(_ value: DeviceIndex) {
        do {
            guard let store else { throw Failure.storage }
            try store.put("index", value)
            index = value
        } catch { errors.append(Failure.storage.localizedDescription) }
    }

    func update(_ item: DeviceBook) throws {
        guard let store, let i = index.books.firstIndex(where: { $0.id == item.id }) else {
            throw Failure.storage
        }
        if index.books[i].bookmarks == item.bookmarks && index.books[i].voice == item.voice {
            try store.put("position/" + item.id, item.position)
            index.books[i] = item
            return
        }
        var copy = index
        copy.books[i] = item
        try store.transaction {
            try store.put("position/" + item.id, item.position)
            if item.voice != index.books[i].voice {
                if let voice = item.voice {
                    try store.put("voice/" + item.id, voice)
                } else {
                    try store.removeValue("voice/" + item.id)
                }
            }
            if item.bookmarks != index.books[i].bookmarks {
                try store.put("index", copy)
            }
        }
        index = copy
    }

    func remove(_ item: DeviceBook?) {
        var copy = index
        let removed = copy.books.filter { item == nil || item?.id == $0.id }
        copy.books.removeAll { item == nil || item?.id == $0.id }
        copy.sources.removeAll { source in
            item == nil || (!source.folder && !copy.books.contains { $0.locations[source.id] != nil })
        }
        do {
            guard let store else { throw Failure.storage }
            try store.transaction {
                for book in removed {
                    try store.put("position/" + book.id, DevicePosition())
                    try store.removeValue("voice/" + book.id)
                }
                try store.put("index", copy)
            }
            index = copy
        } catch { errors.append(Failure.storage.localizedDescription) }
    }

    func scan(_ urls: [URL], replacing source: DeviceSource? = nil) {
        guard task == nil else { return }
        errors = []
        task = Task { [weak self] in
            guard let self else { return }
            defer {
                scanToken = UUID()
                fileProgress = nil
                sourceProgress = nil
                task = nil
            }
            for (i, url) in urls.enumerated() {
                sourceProgress = (i + 1, urls.count, url.lastPathComponent)
                if Task.isCancelled { return }
                let existing = source ?? index.sources.first { (try? DeviceScan.resolve($0)) == url }
                fileProgress = nil
                let token = UUID()
                scanToken = token
                let job = Task.detached(priority: .userInitiated) { [weak self] in
                    try DeviceScan.scan(url, replacing: existing) { [weak self] n, total in
                        Task { @MainActor in
                            guard let self, self.scanToken == token, n > (self.fileProgress?.0 ?? 0) else { return }
                            self.fileProgress = (n, total)
                        }
                    }
                }
                do {
                    let result = try await withTaskCancellationHandler(
                        operation: { try await job.value },
                        onCancel: { job.cancel() })
                    try Task.checkCancellation()
                    var copy = index
                    copy.merge(result)
                    save(copy)
                    errors += result.errors
                } catch is CancellationError { return } catch {
                    if let existing { unavailable(existing) }
                    errors.append(
                        url.lastPathComponent + " · " + ((error as? ImportIssue) ?? .missing).localizedDescription)
                }
            }
        }
    }

    func unavailable(_ source: DeviceSource) {
        var copy = index
        if let i = copy.sources.firstIndex(where: { $0.id == source.id }) {
            copy.sources[i].unavailable = true
            save(copy)
        }
    }

    func open(_ item: DeviceBook) {
        guard task == nil else { return }
        errors = []
        let sources = index.sources
        task = Task {
            defer { task = nil }
            let job = Task.detached(priority: .userInitiated) { try DeviceScan.open(item, sources: sources) }
            do {
                let book = try await withTaskCancellationHandler(
                    operation: { try await job.value },
                    onCancel: { job.cancel() })
                try Task.checkCancellation()
                document = book
                selected = item
            } catch is CancellationError { return } catch {
                if error as? ImportIssue == .missing || error as? ImportIssue == .changed {
                    var copy = index
                    if let i = copy.books.firstIndex(where: { $0.id == item.id }) {
                        copy.books[i].locations.removeAll()
                        copy.books[i].alternatives = nil
                        save(copy)
                    }
                }
                errors = [(error as? ImportIssue)?.localizedDescription ?? tr("无法读取书籍，请重扫或重新授权")]
            }
        }
    }
}

struct DeviceShelf: View {
    let scope: String
    var privateReading = false
    @State private var model = DeviceShelfModel()
    @State private var minimized = false
    @State private var speech = Speech()
    @Environment(VoiceDock.self) private var dock: VoiceDock?
    @State private var picker = false
    @State private var search = ""
    @State private var folder = false
    @State private var replacing: DeviceSource?
    @State private var deleting: DeviceBook?
    @State private var confirm = false
    @State private var incognito = false
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                VStack(spacing: 8) {
                    Image(systemName: "square.and.arrow.down")
                        .font(.headline.weight(.medium))
                        .foregroundStyle(Color.gold)
                        .frame(width: 36, height: 36)
                        .background(Color.gold.opacity(0.14), in: RoundedRectangle(cornerRadius: 10))
                        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.gold.opacity(0.35)))
                    Text(tr("从本机文件选书"))
                        .font(.subheadline.weight(.semibold))
                    Text(scope == "device" ? tr("未登录时使用设备共享库，保留原有书籍。") : tr("本机导入仅对当前账号可见，不上传。"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 10) {
                        Button {
                            pick(false)
                        } label: {
                            Label(tr("选择文件"), systemImage: "doc.badge.plus")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .systemBackground))
                                .frame(maxWidth: .infinity, minHeight: 38)
                                .background(Color.gold, in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.borderless)
                        .disabled(model.task != nil)
                        Button {
                            pick(true)
                        } label: {
                            Label(tr("授权文件夹"), systemImage: "folder")
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, minHeight: 38)
                                .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.28)))
                        }
                        .buttonStyle(.borderless)
                        .disabled(model.task != nil)
                    }
                }
                .padding(12)
                .frame(maxWidth: .infinity)
                .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
                .overlay(
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(Color.gold.opacity(0.45), style: StrokeStyle(lineWidth: 1, dash: [6, 4]))
                )
                .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 6, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.paper)

                #if DEBUG && targetEnvironment(simulator)
                if scope.hasPrefix("m6."), let payload = ProcessInfo.processInfo.environment["M6_BOOKS"] {
                    Button("Import M6") {
                        do {
                            let samples = try JSONDecoder().decode([String: Data].self, from: Data(payload.utf8))
                            let folder = URL.applicationSupportDirectory.appendingPathComponent(scope)
                            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                            for ext in ["txt", "epub", "cbz", "pdf"] {
                                guard let bytes = samples[ext] else { throw Failure.invalid }
                                try bytes.write(to: folder.appendingPathComponent("Sample." + ext), options: .atomic)
                            }
                            model.scan([folder])
                        } catch {
                            model.errors = [error.localizedDescription]
                        }
                    }
                    .buttonStyle(.borderless)
                    .disabled(model.task != nil)
                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 2, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.paper)
                }
                #endif

                if model.index.books.isEmpty {
                    supportedFormatsRow
                }

                VStack(alignment: .leading, spacing: 8) {
                    if privateReading {
                        Text(tr("隐身阅读 · 不记录位置或时长"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Toggle(tr("隐身阅读"), isOn: $incognito)
                            .tint(Color.gold)
                            .font(.subheadline)
                    }
                    if model.task != nil {
                        HStack {
                            if let progress = model.sourceProgress {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(tr("正在扫描 # / #", progress.index, progress.total)).font(.caption)
                                    Text(progress.name).lineLimit(1).font(.caption2).foregroundStyle(.secondary)
                                    if let file = model.fileProgress {
                                        Text(tr("文件 # / #", file.0, file.1)).font(.caption2)
                                        ProgressView(value: Double(file.0 - 1), total: Double(file.1))
                                            .tint(Color.gold)
                                    } else {
                                        ProgressView()
                                    }
                                }
                            } else {
                                ProgressView()
                            }
                            Button(tr("取消")) { model.task?.cancel() }
                                .buttonStyle(.bordered)
                                .font(.caption)
                        }
                    }
                    ForEach(Array(model.errors.enumerated()), id: \.offset) { _, error in
                        Text(error).foregroundStyle(.red).font(.footnote)
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
                .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 6, trailing: 16))
                .listRowSeparator(.hidden)
                .listRowBackground(Color.paper)

                Text(tr("已导入 · #", model.index.books.count))
                    .font(.system(size: 17, weight: .semibold))
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.paper)

                if model.index.books.isEmpty {
                    VStack(spacing: 8) {
                        Image(systemName: "books.vertical")
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text(tr("本机暂无书籍"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, minHeight: 110)
                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 8, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.paper)
                }

                if !model.index.books.isEmpty {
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
                            .buttonStyle(.borderless)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                    .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.secondary.opacity(0.18)))
                    .listRowInsets(EdgeInsets(top: 2, leading: 16, bottom: 4, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.paper)
                }

                ForEach(model.index.books.filter {
                    search.isEmpty || $0.title.localizedCaseInsensitiveContains(search)
                }) { item in
                    Button {
                        if model.selected?.id == item.id {
                            minimized = false
                        } else {
                            stopReader()
                            dock?.stop()
                            model.open(item)
                        }
                    } label: {
                        HStack(spacing: 12) {
                            if let data = item.cover, let cover = UIImage(data: data) {
                                Color.paper
                                    .frame(width: 44, height: 62)
                                    .overlay {
                                        Image(uiImage: cover)
                                            .resizable()
                                            .scaledToFill()
                                    }
                                    .clipped()
                                    .clipShape(RoundedRectangle(cornerRadius: 6))
                            } else {
                                Image(systemName: "book.closed")
                                    .font(.title3)
                                    .foregroundStyle(Color.gold)
                                    .frame(width: 44, height: 62)
                                    .background(Color.paper, in: RoundedRectangle(cornerRadius: 6))
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.title)
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(Color(uiColor: .label))
                                    .lineLimit(2)
                                if ["mobi", "azw3"].contains((item.title as NSString).pathExtension.lowercased()) {
                                    Text(ImportIssue.unsupported.localizedDescription)
                                        .font(.caption2)
                                        .foregroundStyle(.orange)
                                }
                                let accessible = model.index.sources.contains {
                                    !$0.unavailable && item.locations[$0.id] != nil
                                }
                                Text(item.missing || !accessible ? tr("原文件缺失") : tr("上次位置 · #", item.position.page))
                                    .font(.caption)
                                    .foregroundStyle(Color(uiColor: .secondaryLabel))
                            }
                            Spacer(minLength: 4)
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(Color(uiColor: .secondaryLabel))
                        }
                        .padding(10)
                        .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("local." + item.title)
                    .disabled(model.task != nil)
                    .listRowInsets(EdgeInsets(top: 3, leading: 16, bottom: 3, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.paper)
                    .swipeActions {
                        Button(tr("移除"), role: .destructive) {
                            deleting = item
                            confirm = true
                        }
                    }
                }

                if !model.index.books.isEmpty {
                    supportedFormatsRow
                }

                if !model.index.sources.isEmpty || !model.index.books.isEmpty {
                    Text(tr("来源"))
                        .font(.system(size: 17, weight: .semibold))
                        .listRowInsets(EdgeInsets(top: 12, leading: 16, bottom: 4, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.paper)

                    ForEach(model.index.sources) { source in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(source.name + (source.unavailable ? tr(" · 授权失效") : ""))
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            Text(tr("# 册", model.index.books.filter { $0.locations[source.id] != nil }.count))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 10) {
                                Button(tr("重扫")) {
                                    do {
                                        model.scan([try DeviceScan.resolve(source)], replacing: source)
                                    } catch {
                                        model.unavailable(source)
                                    }
                                }
                                .buttonStyle(.bordered)
                                .font(.caption)
                                Button(tr("重新授权")) { pick(source.folder, source) }
                                    .buttonStyle(.bordered)
                                    .font(.caption)
                            }
                        }
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
                        .disabled(model.task != nil)
                        .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.paper)
                    }

                    Button {
                        deleting = nil
                        confirm = true
                    } label: {
                        Text(tr("清空本机库"))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.red)
                            .frame(maxWidth: .infinity, minHeight: 42)
                            .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                            .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.red.opacity(0.45)))
                    }
                    .buttonStyle(.plain)
                    .disabled(model.task != nil)
                    .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 16, trailing: 16))
                    .listRowSeparator(.hidden)
                    .listRowBackground(Color.paper)
                }
            }
            .listStyle(.plain)
            .environment(\.defaultMinListRowHeight, 10)
            .scrollContentBackground(.hidden)
            .background(Color.paper)
            .navigationTitle(tr("本机书库"))
            .toolbar {
                Button(tr("完成")) {
                    model.task?.cancel()
                    dismiss()
                }
            }
            .confirmationDialog(
                deleting.map { tr("移除《#》的索引、进度和书签？原文件保留", $0.title) }
                    ?? tr("清空本机库的 # 本书及其进度和书签？原文件保留", model.index.books.count),
                isPresented: $confirm, titleVisibility: .visible
            ) {
                Button(tr("移除"), role: .destructive) {
                    if deleting == nil || deleting?.id == model.selected?.id { stopReader() }
                    model.remove(deleting)
                }
                Button(tr("取消"), role: .cancel) { deleting = nil }
            }
            .fileImporter(
                isPresented: $picker, allowedContentTypes: folder ? [.folder] : [.data],
                allowsMultipleSelection: !folder && replacing == nil
            ) { result in
                switch result {
                case .success(let urls): model.scan(urls, replacing: replacing)
                case .failure: model.errors = [tr("无法选择该来源")]
                }
            }
            .task { model.load(scope: scope) }
        }
        .accessibilityHidden(model.selected != nil && !minimized)
        .overlay {
            if let item = model.selected, let document = model.document {
                DeviceReader(item: item, document: document, incognito: privateReading || incognito,
                             save: model.update, speech: speech, minimized: $minimized, exit: stopReader)
                    .id(item.id)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color.paper.ignoresSafeArea())
                    .opacity(minimized ? 0 : 1)
                    .accessibilityHidden(minimized)
                    .allowsHitTesting(!minimized)
            }
        }
        .overlay(alignment: .bottom) {
            if minimized && speech.playing {
                VoiceReturnBar(speech: speech, open: { minimized = false }, stop: stopReader)
                    .padding(.horizontal).padding(.bottom, 16)
            }
        }
        .onChange(of: speech.playing) {
            if minimized && !speech.playing { stopReader() }
        }
        .onChange(of: incognito) { if minimized { stopReader() } }
        .onChange(of: model.index.books.filter { !$0.missing }.map(\.id)) {
            if let active = model.selected, !model.index.books.contains(where: { $0.id == active.id && !$0.missing }) {
                stopReader()
            }
        }
        .onDisappear { stopReader() }
    }

    private var supportedFormatsRow: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(tr("支持的格式"))
                .font(.subheadline.weight(.semibold))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(["EPUB", "TXT", "CBZ / CBR / CB7", "PDF", "KEPUB"], id: \.self) { fmt in
                        Text(verbatim: fmt)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(Color.panel, in: Capsule())
                            .overlay(Capsule().stroke(Color.secondary.opacity(0.24)))
                    }
                }
            }
        }
        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
        .listRowSeparator(.hidden)
        .listRowBackground(Color.paper)
    }

    private func stopReader() {
        speech.stop()
        model.selected = nil
        model.document = nil
        minimized = false
    }

    func pick(_ directory: Bool, _ source: DeviceSource? = nil) {
        replacing = source
        folder = directory
        picker = true
    }
}

struct DeviceEntry: View {
    var scope = "device"
    var privateReading = false
    @State private var showing = false
    var body: some View {
        Button {
            showing = true
        } label: {
            Label(tr("本机书库"), systemImage: "books.vertical")
        }
        .accessibilityIdentifier("device.entry")
        .fullScreenCover(isPresented: $showing) {
            #if DEBUG && targetEnvironment(simulator)
            if scope == "device", let raw = ProcessInfo.processInfo.environment["M6_RUN"],
                let run = UUID(uuidString: raw)
            {
                DeviceShelf(scope: "m6." + run.uuidString)
            } else {
                DeviceShelf(scope: scope, privateReading: privateReading)
            }
            #else
            DeviceShelf(scope: scope, privateReading: privateReading)
            #endif
        }
    }
}
