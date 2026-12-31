import SwiftUI

struct NoteRow: View {
    let note: Annotation
    let book: Book
    private var edge: Color {
        guard let raw = note.color?.uppercased(), Annotation.palette.contains(raw),
            let hex = Int(raw.dropFirst(), radix: 16) else { return .gold }
        return .adaptive(hex, hex)
    }
    var body: some View {
        HStack {
            RoundedRectangle(cornerRadius: 2).fill(edge).frame(width: 4)
            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Label(note.category, systemImage: note.marker == "BOOKMARK" ? "bookmark.fill" : "highlighter")
                    if let n = note.location(in: book) {
                        Text(book.text ? tr("第 # 章", n) : tr("第 # 页", n))
                    }
                    Spacer()
                    if let raw = note.lastModifiedDate, let stamp = AppWords.instant(raw) {
                        Text(stamp, style: .relative)
                    }
                }.font(.caption)
                if !note.textHighlight.isEmpty { Text(note.textHighlight).lineLimit(3) }
                if !note.note.isEmpty { Text(note.note).lineLimit(3).foregroundStyle(.secondary) }
            }
        }
    }
}
