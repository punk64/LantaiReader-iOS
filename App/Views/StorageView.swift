import SwiftUI

struct StorageView: View {
    let account: Account
    private var queue: Transfers { account.transfers }
    @State private var copies: [Book] = []
    @State private var invalid = Set<String>()
    @State private var revision = UUID()
    @State private var fragments: [String] = []
    @State private var missing = Set<String>()
    @State private var orphan: Book?
    @State private var remove: Card?
    @State private var usage = CacheUsage()
    @State private var completedSizes: [String: Int] = [:]
    private var size: Int { usage.total }
    @State private var limit = ""
    @State private var savedLimit: Int?
    @State private var phase: Transfer.Phase?
    @State private var status = ""
    @State private var busy = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                storageCard(tr("离线缓存 · ") + ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .file)) {
                    CacheBreakdown(usage: usage)
                    if let savedLimit, savedLimit > 0 {
                        ProgressView(value: min(1, Double(size) / (Double(savedLimit) * 1048576)))
                            .tint(Color.gold)
                        Text("\(savedLimit) MiB")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    TextField(tr("离线副本上限（256 至 65536 MiB）"), text: $limit)
                        .keyboardType(.numberPad)
                        .padding(10)
                        .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                    HStack(spacing: 10) {
                        Button(tr("保存容量上限")) {
                            perform {
                                guard let value = Int(limit) else { throw Failure.invalid }
                                try account.store.setLimit(value)
                            }
                        }
                        .buttonStyle(.bordered)
                        .font(.caption)
                        if !account.offline {
                            Button(tr("检测失效副本")) {
                                busy = true
                                Task {
                                    defer { busy = false }
                                    do {
                                        missing = try await account.session.missing(copies.map(\.id))
                                        status = tr("云端缺失 # 本", missing.count)
                                    } catch {
                                        status = error.localizedDescription
                                    }
                                }
                            }
                            .disabled(busy)
                            .buttonStyle(.bordered)
                            .font(.caption)
                        }
                    }
                    if !status.isEmpty {
                        Text(status).font(.caption).foregroundStyle(.secondary)
                    }
                    if !queue.error.isEmpty {
                        Text(queue.error).font(.caption).foregroundStyle(.red)
                    }
                }

                storageCard(tr("下载队列")) {
                    let phaseItems: [(Transfer.Phase?, String)] = [(nil, "\(tr("全部")) \(queue.jobs.count)")]
                        + Transfer.Phase.allCases.map { state in
                            let count = queue.jobs.filter { $0.phase == state }.count
                            return (Optional(state), "\(tr(state.rawValue)) \(count)")
                        }
                    HarmonyChoiceBar(items: phaseItems, selection: $phase, scrollable: true)

                    let visible = queue.jobs.filter { phase == nil || $0.phase == phase }
                    let activeJobs = visible.filter { $0.phase != .done }
                    let doneJobs = (phase == nil || phase == .done)
                        ? queue.jobs.filter { $0.phase == .done }
                        : []

                    if activeJobs.isEmpty && doneJobs.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "arrow.down.circle")
                                .font(.title2)
                                .foregroundStyle(.secondary)
                            Text(tr("暂无任务"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, minHeight: 100)
                    } else {
                        ForEach(activeJobs) { job in
                            HStack(spacing: 12) {
                                Cover(card: job.book.card, account: account).frame(width: 44, height: 62)
                                VStack(alignment: .leading, spacing: 6) {
                                    Text(job.book.card.title).font(.subheadline.weight(.medium)).lineLimit(2)
                                    ProgressView(value: Double(job.completed), total: Double(job.book.count))
                                        .tint(Color.gold)
                                    Text("\(job.waitingForWiFi == true ? tr("等待 Wi-Fi") : tr(job.phase.rawValue)) \(job.completed)/\(job.book.count) \(job.problem)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                    HStack(spacing: 10) {
                                        if [.running, .waiting].contains(job.phase) || job.waitingForWiFi == true {
                                            Button(tr("暂停")) { perform { try queue.pause(job.id) } }
                                                .buttonStyle(.bordered)
                                                .font(.caption)
                                        } else if !account.offline && job.phase != .done {
                                            Button(tr("继续 / 重试")) { perform { try queue.enqueue(job.book) } }
                                                .buttonStyle(.bordered)
                                                .font(.caption)
                                        }
                                        Button(tr("移除"), role: .destructive) { remove = job.book.card }
                                            .buttonStyle(.bordered)
                                            .font(.caption)
                                    }
                                }
                            }
                            Divider().opacity(0.4)
                        }

                        if !doneJobs.isEmpty {
                            Text(tr("完成"))
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            ForEach(doneJobs) { job in
                                HStack(spacing: 12) {
                                    Cover(card: job.book.card, account: account).frame(width: 44, height: 62)
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(job.book.card.title)
                                            .font(.subheadline.weight(.medium))
                                            .lineLimit(2)
                                        if let bytes = job.bytes ?? completedSizes[job.id] {
                                            Text(ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file))
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                                .accessibilityIdentifier("transfer.completedSize")
                                        }
                                    }
                                    Spacer()
                                    Button(tr("移除"), role: .destructive) { remove = job.book.card }
                                        .buttonStyle(.bordered)
                                        .font(.caption)
                                }
                            }
                        }
                    }

                    HStack(spacing: 10) {
                        Button {
                            perform { try queue.pause() }
                        } label: {
                            Label(tr("全部暂停"), systemImage: "pause")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .frame(maxWidth: .infinity, minHeight: 38)
                                .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.secondary.opacity(0.28)))
                        }
                        .buttonStyle(.plain)
                        Button {
                            perform { try queue.clearFinished() }
                        } label: {
                            Text(tr("清除完成与失败记录，保留缓存"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.red)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                                .frame(maxWidth: .infinity, minHeight: 38)
                                .padding(.horizontal, 6)
                                .background(Color.paper, in: RoundedRectangle(cornerRadius: 10))
                                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.red.opacity(0.45)))
                        }
                        .buttonStyle(.plain)
                    }
                }

                if !fragments.isEmpty {
                    storageCard(tr("未完成的缓存")) {
                        ForEach(fragments, id: \.self) { id in
                            Button(tr("清除残留缓存 · ") + id, role: .destructive) {
                                remove = Card(id: id, title: id, profile: "", page: nil)
                            }
                            .font(.caption)
                            .buttonStyle(.bordered)
                        }
                    }
                }

                if !copies.isEmpty {
                    storageCard(tr("已登记副本")) {
                        ForEach(Array(copies.enumerated()), id: \.element.id) { idx, book in
                            if idx > 0 {
                                Divider().opacity(0.4)
                            }
                            VStack(alignment: .leading, spacing: 6) {
                                Text(book.card.title).font(.subheadline.weight(.medium))
                                if missing.contains(book.id) {
                                    Text(tr("云端缺失")).font(.caption).foregroundStyle(.orange)
                                    Button(tr("核对后清理失效副本"), role: .destructive) { orphan = book }
                                        .disabled(busy)
                                        .buttonStyle(.bordered)
                                        .font(.caption)
                                }
                                if invalid.contains(book.id) {
                                    Text(tr("损坏或无权访问")).font(.caption).foregroundStyle(.red)
                                    if !account.offline {
                                        Button(tr("重新缓存")) { perform { try queue.enqueue(book) } }
                                            .buttonStyle(.bordered)
                                            .font(.caption)
                                    }
                                }
                                Button(tr("清除此书缓存"), role: .destructive) { remove = book.card }
                                    .buttonStyle(.bordered)
                                    .font(.caption)
                            }
                        }
                    }
                }

                Text(tr("同步与离线"))
                    .font(.system(size: 17, weight: .semibold))
                SyncPanel(account: account)
            }
            .padding(16)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color.paper)
        .navigationTitle(tr("下载与存储"))
        .confirmationDialog(tr("重新核对云端后删除本机副本？保留待同步记录。"),
                            isPresented: Binding(get: { orphan != nil }, set: { if !$0 { orphan = nil } }),
                            titleVisibility: .visible, presenting: orphan) { book in
            Button(tr("清除《#》", book.card.title), role: .destructive) {
                busy = true
                Task {
                    defer { busy = false }
                    do {
                        try await queue.removeMissing(book, detected: missing)
                        missing.remove(book.id)
                        perform {}
                    } catch {
                        status = error.localizedDescription
                    }
                }
            }
        }
        .onAppear { perform {} }
        .task(id: revision) {
            var failed = Set<String>()
            for book in copies {
                let valid = await account.store.verified(book)
                guard !Task.isCancelled else { return }
                if !valid {
                    failed.insert(book.id)
                }
            }
            invalid = failed
        }
        .onChange(of: queue.jobs.map(\.phase)) { perform {} }
        .confirmationDialog(tr("移除任务和本账号下该书的全部缓存版本？原文件和待同步记录将保留。"),
                            isPresented: Binding(get: { remove != nil }, set: { if !$0 { remove = nil } }),
                            presenting: remove) { card in
            Button(tr("清除《#》", card.title), role: .destructive) { perform { try queue.remove(card.id) } }
        }
    }

    private func storageCard<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(.system(size: 17, weight: .semibold))
            VStack(alignment: .leading, spacing: 12) {
                content()
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))
        }
    }

    private func perform(_ action: () throws -> Void) {
        do {
            try action()
            copies = try account.store.registered()
            revision = UUID()
            fragments = try account.store.partialIDs().filter { id in !queue.jobs.contains { $0.id == id } }
            usage = try account.store.cacheUsage(copies)
            completedSizes = [:]
            for job in queue.jobs where job.phase == .done && job.bytes == nil {
                completedSizes[job.id] = try? account.store.registeredSize(job.book)
            }
            let value: Int? = try account.store.get("limitMB")
            savedLimit = value
            limit = value.map(String.init) ?? ""
            status = ""
        } catch { status = error.localizedDescription }
    }
}

struct SyncPanel: View {
    let account: Account
    var onSynced: (() async -> Void)? = nil
    @State private var pending: [String] = []
    @State private var seconds = 0
    @State private var stops = 0
    @State private var beats = 0
    @State private var problems: [String] = []
    @State private var absent: [MissingReading] = []
    @State private var status = ""
    @State private var busy = false

    private var isSynced: Bool {
        seconds == 0 && pending.isEmpty && stops == 0 && beats == 0 && problems.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text(tr("待同步 · 阅读 # 秒 · 进度 # 本", seconds, pending.count))
                    .font(.subheadline)
                Spacer()
                Text(isSynced ? tr("已同步") : tr("待同步"))
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(isSynced ? Color.green : Color.gold)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(
                        (isSynced ? Color.green : Color.gold).opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 6))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6)
                            .stroke((isSynced ? Color.green : Color.gold).opacity(0.45)))
            }
            if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
            ForEach(problems, id: \.self) { Text(tr("补报被拒 · ") + $0).font(.caption).foregroundStyle(.red) }
            if !account.offline {
                ForEach(absent) { row in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(row.title)
                        Text(tr("待补报 # 条", row.sessions))
                        if row.position { Text(tr("待同步")) }
                        if row.downloaded { Text(tr("已登记副本")) }
                    }.font(.caption)
                }
                if beats > 0 {
                    Button(tr("心跳未确认 # 次 · 只读核对", beats)) {
                        Task {
                            do {
                                let count = try await account.session.checkBeats(account.store)
                                status = tr("同书活跃 # 项，设备归属与时长未确认", count)
                            } catch { status = error.localizedDescription }
                        }
                    }
                    .font(.caption)
                }
                if stops > 0 {
                    Button(tr("停止未确认 # 次 · 只读核对", stops)) {
                        Task {
                            do {
                                let count = try await account.session.checkStops(account.store)
                                status = tr("仍活跃 # 次，非活跃不代表时长已入账", count)
                            } catch { status = error.localizedDescription }
                        }
                    }
                    .font(.caption)
                }
                HStack(spacing: 10) {
                    Button(tr("检测失效书籍")) {
                        guard !busy else { return }
                        busy = true
                        absent = []
                        Task {
                            defer { busy = false }
                            do {
                                absent = try await account.session.missingReadings(account.store)
                                status = tr("云端缺失 # 本", absent.count)
                            } catch { status = error.localizedDescription }
                        }
                    }
                    .disabled(busy)
                    .buttonStyle(.bordered)
                    .font(.caption)
                    Button(busy ? tr("同步中…") : tr("手动同步")) {
                        busy = true
                        let permit = ProgressPermission()
                        Task {
                            defer {
                                refresh()
                                busy = false
                            }
                            var errors: [String] = []
                            do { try await account.session.submitTime(account.store) }
                            catch { errors.append(tr("时长部分或全部未确认")) }
                            for id in pending {
                                guard permit.valid else {
                                    errors.append(tr("本机已保存，待同步"))
                                    break
                                }
                                do {
                                    let card = Card(id: id, title: "", profile: "", page: nil)
                                    let book = try await account.session.open(card)
                                    let sync = ProgressSync(book: book, store: account.store, session: account.session)
                                    let local = try sync.state()
                                    if local.pageReview == .unverifiedPending {
                                        errors.append(tr("《#》需进入阅读器选择位置", book.card.title))
                                        continue
                                    }
                                    _ = try await account.session.page(book, local.current?.number ?? 1,
                                                                       store: account.store, offline: false)
                                    guard permit.valid else { throw CancellationError() }
                                    let state = try await sync.sync()
                                    if state.pending != nil && !state.conflict {
                                        errors.append(tr("本机已保存，待同步"))
                                    }
                                    if state.conflict { errors.append(tr("《#》需进入阅读器选择位置", book.card.title)) }
                                } catch { errors.append(tr("进度未确认 · ") + error.localizedDescription) }
                            }
                            status = errors.isEmpty ? tr("已回查，请刷新统计") : errors.joined(separator: "\n")
                            refresh()
                            await onSynced?()
                        }
                    }
                    .disabled(busy)
                    .buttonStyle(.bordered)
                    .font(.caption)
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
        .onAppear { refresh() }
    }

    private func refresh() {
        do {
            let unresolved: [String: String] = try account.store.get("unconfirmedStops") ?? [:]
            beats = try account.store.pendingBeats().values.reduce(0) { $0 + $1.count }
            stops = unresolved.count
            let slices = try account.store.slices()
            problems = Array(Set(slices.compactMap(\.rejection))).sorted()
            seconds = slices.reduce(0) { $0 + $1.durationMs } / 1000
            pending = try account.store.pendingIDs()
        } catch { status = error.localizedDescription }
    }
}

private struct CacheBreakdown: View {
    let usage: CacheUsage

    var body: some View {
        let total = Double(max(1, usage.total))
        let split = Double(usage.text) / total
        HStack(spacing: 18) {
            ZStack {
                Circle().stroke(Color.secondary.opacity(0.3), lineWidth: 9)
                Circle().trim(from: 0, to: split).stroke(Color.gold, lineWidth: 9)
                Circle().trim(from: split, to: split + Double(usage.pages) / total)
                    .stroke(Color.teal, lineWidth: 9)
            }.rotationEffect(.degrees(-90)).frame(width: 68, height: 68)
            VStack(spacing: 6) {
                amount(tr("正文"), usage.text, .gold)
                amount(tr("漫画"), usage.pages, .teal)
                amount(tr("其他缓存"), usage.other, .secondary)
            }.font(.caption)
        }.padding(.vertical, 8)
    }

    private func amount(_ label: String, _ value: Int, _ color: Color) -> some View {
        HStack {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(label)
            Spacer()
            Text(ByteCountFormatter.string(fromByteCount: Int64(value), countStyle: .file))
        }
    }
}
