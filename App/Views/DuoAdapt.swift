import SwiftUI

extension GeometryProxy {
    var foldGeometry: FoldGeometry {
        var division: CGRect?
        if #available(iOS 27.1, *) {
            division = reservedRegions(kind: .division).first(where: \.isActive)?.frame
        }
        return FoldGeometry(size: size, division: division)
    }
}

extension View {
    @ViewBuilder func readerHorizontalBars() -> some View {
        if #available(iOS 27.1, *) {
            self.toolbarVerticalBehavior(.disabled)
        } else {
            self
        }
    }
}
