import SwiftUI

struct NotesView: View {
    let account: Account
    let incognito: Bool
    @State private var rows: [RecentAnnotation] = []
    @State private var category = tr("全部")
    @State private var problem = ""
    @State private var loading = false
    @State private var selected: RecentAnnotation?

    private var emptyIcon: String {
        if category == tr("书签") {
            return "bookmark"
        }
        if category == tr("笔记") {
            return "note.text"
        }
        return "highlighter"
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HarmonyChoiceBar(
                    items: [tr("全部"), tr("高亮"), tr("书签"), tr("笔记")].map { type in
                        let total = type == tr("全部") ? rows.count : rows.filter { $0.note.category == type }.count
                        return (type, "\(type) \(total)")
                    },
                    selection: $category
                )
                if loading {
                    ProgressView()
                        .frame(maxWidth: .infinity, minHeight: 120)
                }
                if !problem.isEmpty {
                    Text(problem)
                        .font(.footnote)
                        .foregroundStyle(.red)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color.panel, in: RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.red.opacity(0.28)))
                }
                let visible = rows.filter { category == tr("全部") || $0.note.category == category }
                if visible.isEmpty && !loading {
                    VStack(spacing: 10) {
                        Image(systemName: emptyIcon)
                            .font(.title2)
                            .foregroundStyle(.secondary)
                        Text(tr("暂无可显示的标注"))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                        Text(tr("在阅读器里长按选段即可添加"))
                            .font(.caption2)
                            .foregroundStyle(.secondary.opacity(0.8))
                    }
                    .frame(maxWidth: .infinity, minHeight: 150)
                    .padding()
                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 16))
                    .overlay(RoundedRectangle(cornerRadius: 16).stroke(Color.secondary.opacity(0.18)))
                }
                ForEach(visible) { row in
                    Button {
                        selected = row
                    } label: {
                        HStack(spacing: 10) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text(row.book.card.title)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                NoteRow(note: row.note, book: row.book)
                            }
                            Spacer(minLength: 4)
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
                    .disabled(row.chapter == nil)
                }
                Text(tr("说明"))
                    .font(.system(size: 17, weight: .semibold))
                    .padding(.top, 6)
                Text(tr("最近 30 天内最近阅读的 12 本书"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.secondary.opacity(0.18)))
            }
            .padding(16)
            .frame(maxWidth: 720, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color.paper)
        .navigationTitle(tr("批注与书签"))
        .task { await load() }
        .refreshable { await load() }
        .fullScreenCover(item: $selected, onDismiss: { Task { await load() } }) { row in
            Reader(account: account, book: row.book, start: row.chapter,
                   privateReading: incognito, note: row.note)
        }
    }

    private func load() async {
        guard !loading else {
            return
        }
        loading = true
        rows = []
        problem = ""
        defer { loading = false }
        do {
            let (items, failures, removed) = try await account.session.recentAnnotations(account.store)
            rows = items
            if failures > 0 {
                problem = tr("# 本无法读取，下拉重试", failures)
            }
            if !removed.isEmpty {
                problem += tr("书籍已移除 · ") + removed.joined(separator: "、")
            }
        } catch {
            problem = error.localizedDescription
        }
    }
}
