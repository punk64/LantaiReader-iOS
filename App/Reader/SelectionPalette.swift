import SwiftUI

struct SelectionPalette: View {
    let bounds: SelectionBounds
    let canWrite: Bool
    let highlight: (String) -> Void
    let underline, note, copy, speak, speakOnce, cancel: () -> Void
    @State private var expanded = false

    var body: some View {
        GeometryReader { area in
            // Leave room for WebKit's selection handles and the system edit menu.
            let editMenuClearance: CGFloat = 76
            let height: CGFloat = canWrite ? (expanded ? 132 : 94) : 52
            if let anchor = bounds.anchor {
                Path { path in
                    let y = anchor * area.size.height
                    path.move(to: CGPoint(x: 6, y: y))
                    path.addLine(to: CGPoint(x: max(6, area.size.width - 6), y: y))
                }.stroke(Color.gold, style: StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                    .allowsHitTesting(false)
            }
            VStack(spacing: 8) {
                if canWrite {
                    HStack(spacing: 14) {
                        swatches(0..<4)
                        Button { expanded.toggle() } label: { Image(systemName: "paintbrush") }
                            .accessibilityLabel(tr("更多颜色"))
                    }
                    if expanded {
                        HStack(spacing: 18) { swatches(4..<Annotation.palette.count) }
                    }
                }
                HStack(spacing: 14) {
                    if canWrite {
                        Button(action: underline) { Image(systemName: "underline") }
                            .accessibilityLabel(tr("下划线"))
                        Button(action: note) { Image(systemName: "pencil") }.accessibilityLabel(tr("笔记"))
                    }
                    Button(action: copy) { Image(systemName: "doc.on.doc") }.accessibilityLabel(tr("复制"))
                    Button(action: speak) { Image(systemName: "speaker.wave.2") }
                        .accessibilityLabel(tr("从选区开始"))
                    Button(action: speakOnce) { Image(systemName: "play.fill") }
                        .accessibilityLabel(tr("仅读所选"))
                    Button(action: cancel) { Image(systemName: "xmark") }.accessibilityLabel(tr("取消"))
                        .accessibilityIdentifier("selection.cancel")
                }
            }
            .font(.callout).padding(10)
            .background(Color.panel, in: RoundedRectangle(cornerRadius: 14))
            .overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.gold.opacity(0.32)))
            .shadow(radius: 5)
            .position(x: area.size.width / 2, y: bounds.center(in: area.size.height, height: height, clearance: editMenuClearance))
        }
    }

    private func swatches(_ indices: Range<Int>) -> some View {
        ForEach(indices, id: \.self) { index in
            let value = Annotation.palette[index]
            let hex = Int(value.dropFirst(), radix: 16) ?? 0
            Button { highlight(value) } label: {
                Circle().fill(Color.adaptive(hex, hex)).frame(width: 22, height: 22)
                    .overlay(Circle().stroke(Color.secondary, lineWidth: 0.5))
            }.accessibilityIdentifier("selection.color.\(index)").accessibilityLabel(tr("高亮") + " " + String(index + 1))
        }
    }
}
