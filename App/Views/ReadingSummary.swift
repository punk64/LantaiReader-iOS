import SwiftUI

struct ReadingSummary: View {
    let stats: Stats

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text(tr("最近 30 天"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.gold)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.gold.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.gold.opacity(0.45)))
                if let first = stats.days.first, let last = stats.days.last {
                    Text(AppWords.date(first.date) + " ~ " + AppWords.date(last.date))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                Spacer(minLength: 0)
            }
            HStack(spacing: 0) {
                statColumn(stats.durationText, tr("总时长"), accent: true)
                Divider().frame(height: 32)
                statColumn("\(stats.totalPagesRead)", tr("翻页数"))
                Divider().frame(height: 32)
                statColumn("\(stats.bookCount)", tr("读过的书"))
            }
            .padding(.vertical, 16)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
            .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))

            Text(tr("每日趋势")).font(.system(size: 17, weight: .semibold))
            if stats.days.isEmpty || stats.days.allSatisfy({ $0.durationMs == 0 }) {
                VStack(spacing: 8) {
                    Image(systemName: "clock")
                        .font(.title3)
                        .foregroundStyle(.secondary)
                    Text(tr("暂无阅读记录"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(tr("读几页书，这里会出现每日时长"))
                        .font(.caption2)
                        .foregroundStyle(.secondary.opacity(0.8))
                }
                .frame(maxWidth: .infinity, minHeight: 120)
                .padding()
                .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    let peak = Double(max(1, stats.days.map(\.durationMs).max() ?? 1))
                    Text(tr("# 秒", Int(peak / 1000)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    HStack(alignment: .bottom, spacing: 3) {
                        ForEach(stats.days, id: \.date) { day in
                            let barHeight = max(2.0, 88.0 * Double(day.durationMs) / peak)
                            RoundedRectangle(cornerRadius: 3)
                                .fill(day.durationMs > 0 ? Color.gold : Color.secondary.opacity(0.3))
                                .frame(maxWidth: 24)
                                .frame(height: barHeight)
                                .accessibilityLabel(tr("# · # 秒 · # 页", AppWords.date(day.date),
                                                       day.durationMs / 1000, day.pagesRead))
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(height: 88, alignment: .bottom)
                    Divider()
                    if let first = stats.days.first, let last = stats.days.last {
                        HStack {
                            Text(AppWords.date(first.date))
                            Spacer()
                            Text(AppWords.date(last.date))
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    DisclosureGroup(tr("完整信息")) {
                        ForEach(stats.days, id: \.date) { day in
                            Text(tr("# · # 秒 · # 页", AppWords.date(day.date), day.durationMs / 1000, day.pagesRead))
                        }
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
            }
        }
    }

    private func statColumn(_ value: String, _ label: String, accent: Bool = false) -> some View {
        VStack(spacing: 4) {
            Text(value)
                .font(.title3.bold().monospacedDigit())
                .foregroundStyle(accent ? Color.gold : Color.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity)
    }
}

struct BookReadingSummary: View {
    let account: Account
    let card: Card
    @State private var rank: Stats.Rank?
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(tr("阅读进度与时长")).font(.subheadline.weight(.semibold))
                Spacer()
                miniPill(card.profile == "DIVINA" ? tr("漫画") : card.profile)
                miniPill("\(card.percent)%", accent: card.percent > 0)
            }
            ProgressView(value: Double(card.percent), total: 100)
                .tint(Color.gold)
            Text(card.canResetReading ? tr("第 # 页 · 已读 #%", card.page ?? card.pages ?? 0, card.percent) : tr("未读"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("detail.progress")
            HStack(spacing: 0) {
                miniStat(rank.map { tr("# 秒", $0.durationMs / 1000) } ?? "—", tr("累计"))
                miniStat(rank.map { "\($0.pagesRead)" } ?? "—", tr("累计页"))
                miniStat(rank.map { shortDate($0.lastReadAt) } ?? "—", tr("上次"))
            }
            if failed {
                Button(tr("重试")) { attempt += 1 }
                    .font(.caption)
                    .buttonStyle(.borderless)
            }
        }
        .padding(12)
        .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
        .task(id: attempt) {
            do {
                let stats: Stats = try await account.session.json("api/lantai/v1/reading/stats")
                try account.session.check(account.store)
                rank = stats.books.first { $0.bookId == card.id }
                failed = false
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }

    private func shortDate(_ raw: String) -> String {
        if let parsed = AppWords.instant(raw) {
            return parsed.formatted(.dateTime.locale(AppWords.locale).month().day())
        }
        return String(raw.prefix(10))
    }

    private func miniPill(_ text: String, accent: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 10, weight: .medium).monospacedDigit())
            .foregroundStyle(accent ? Color.gold : .secondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(accent ? Color.gold.opacity(0.12) : Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(accent ? Color.gold.opacity(0.35) : Color.secondary.opacity(0.2)))
    }

    private func miniStat(_ value: String, _ label: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .font(.caption.weight(.medium).monospacedDigit())
                .foregroundStyle(value == "—" ? .secondary : Color.gold)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

struct BookMetadataRows: View {
    let card: Card

    var body: some View {
        row(tr("格式"), card.profile)
        row(tr("系列"), card.seriesTitle)
        row(tr("作者"), card.authors)
        row(tr("卷号"), card.publication?.number)
        row(tr("出版社"), card.publication?.publisher)
        row(tr("出版日期"), card.publication?.releaseDate)
        row("ISBN", card.publication?.isbn)
        row(tr("语言"), card.publication?.language)
        row(tr("分类"), card.publication?.genres?.joined(separator: " · "))
        row(tr("标签"), card.publication?.tags?.joined(separator: " · "))
        if let summary = card.summary, !summary.isEmpty {
            Text(summary).font(.callout).textSelection(.enabled)
        }
    }

    @ViewBuilder private func row(_ name: String, _ value: String?) -> some View {
        if let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            LabeledContent(name, value: value).textSelection(.enabled)
        }
    }
}
