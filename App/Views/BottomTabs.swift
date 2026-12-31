import SwiftUI

struct BottomTabs: View {
    let names: [String]
    @Binding var selection: Int
    var compact = false
    @GestureState private var drag: CGFloat?
    private let icons = ["house", "books.vertical", "chart.bar", "person"]

    var body: some View {
        let innerHeight: CGFloat = compact ? 44 : 52
        let outerHeight: CGFloat = compact ? 54 : 64
        let corner: CGFloat = compact ? 26 : 30
        let outerPadding: CGFloat = compact ? 8 : 12
        GeometryReader { frame in
            let width = max(1, frame.size.width / CGFloat(names.count))
            let x = min(
                frame.size.width - width / 2, max(width / 2, drag ?? (CGFloat(selection) + 0.5) * width))
            ZStack {
                Circle().fill(
                    RadialGradient(
                        colors: [Color.gold.opacity(0.20), .clear], center: .center, startRadius: 0,
                        endRadius: 74)
                )
                .frame(width: 148, height: 148).position(x: x, y: innerHeight / 2)
                Capsule().fill(Color.gold).frame(width: 24, height: 3).position(x: x, y: 2)
                HStack(spacing: 0) {
                    ForEach(names.indices, id: \.self) { i in
                        Button {
                            selection = i
                        } label: {
                            VStack(spacing: compact ? 2 : 4) {
                                Image(systemName: icons[i])
                                Text(names[i]).font(compact ? .caption2 : .caption)
                            }.frame(width: width, height: innerHeight).contentShape(Rectangle())
                        }.foregroundStyle(selection == i ? Color.gold : .secondary)
                            .accessibilityIdentifier("shelf.tab.\(i)")
                            .accessibilityAddTraits(selection == i ? .isSelected : [])
                    }
                }
            }.frame(height: innerHeight)
                .gesture(
                    DragGesture(minimumDistance: 4).updating($drag) { event, state, _ in
                        state = event.location.x
                    }.onEnded { event in
                        let velocity = event.velocity.width
                        let bias: CGFloat = abs(velocity) < 14 ? 0 : velocity > 0 ? 0.4 : -0.4
                        let slot = Int((event.location.x / width - 0.5 + bias).rounded())
                        selection = max(0, min(names.count - 1, slot))
                    }
                )
                .animation(.spring(response: 0.32, dampingFraction: 0.68), value: selection)
                .animation(.spring(response: 0.32, dampingFraction: 0.68), value: drag == nil)
        }
        .padding(compact ? 5 : 6).frame(height: outerHeight).background(Color.panel)
        .clipShape(RoundedRectangle(cornerRadius: corner))
        .overlay(RoundedRectangle(cornerRadius: corner).stroke(Color.secondary.opacity(0.28)))
        .shadow(color: .black.opacity(0.12), radius: 8)
        .frame(maxWidth: 520)
        .padding([.horizontal, .bottom], outerPadding)
        .frame(maxWidth: .infinity)
    }
}
