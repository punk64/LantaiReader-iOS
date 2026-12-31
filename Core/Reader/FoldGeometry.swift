import CoreGraphics
import Foundation

struct FoldGeometry: Equatable, Sendable {
    enum Posture: Equatable, Sendable {
        case standard
        case bookSpread
        case tabletop
    }

    let size: CGSize
    let division: CGRect?

    private static let minPaneSpan: CGFloat = 180
    private static let wideWidthThreshold: CGFloat = 600
    private static let compactHeightThreshold: CGFloat = 700
    private static let baseGutter: CGFloat = 24
    private static let creasePadding: CGFloat = 16

    var posture: Posture {
        guard let d = division, size.width > 0, size.height > 0, d.width >= 0, d.height >= 0 else {
            return .standard
        }
        let bounds = CGRect(origin: .zero, size: size)
        guard d.intersects(bounds) else {
            return .standard
        }
        if d.height > d.width && d.minX >= Self.minPaneSpan && (size.width - d.maxX) >= Self.minPaneSpan {
            return .bookSpread
        }
        if d.width > d.height && d.minY >= Self.minPaneSpan && (size.height - d.maxY) >= Self.minPaneSpan {
            return .tabletop
        }
        return .standard
    }

    var hingeGap: CGFloat {
        switch posture {
        case .bookSpread:
            return division?.width ?? 0
        case .tabletop:
            return division?.height ?? 0
        case .standard:
            return 0
        }
    }

    var leftPaneWidth: CGFloat? {
        guard posture == .bookSpread, let d = division else {
            return nil
        }
        return d.minX
    }

    var rightPaneWidth: CGFloat? {
        guard posture == .bookSpread, let d = division else {
            return nil
        }
        return max(0, size.width - d.maxX)
    }

    var topPaneHeight: CGFloat? {
        guard posture == .tabletop, let d = division else {
            return nil
        }
        return d.minY
    }

    var bottomPaneHeight: CGFloat? {
        guard posture == .tabletop, let d = division else {
            return nil
        }
        return max(0, size.height - d.maxY)
    }

    var isCompactHeight: Bool {
        size.height > 0 && size.height < Self.compactHeightThreshold
    }

    var isUnfoldedWide: Bool {
        size.width >= Self.wideWidthThreshold
    }

    var textColumnGap: CGFloat {
        if posture == .bookSpread {
            return max(Self.baseGutter, hingeGap + Self.creasePadding)
        }
        if isUnfoldedWide {
            return Self.baseGutter
        }
        return 0
    }

    func safeCenterY(preferred: CGFloat, cardHeight: CGFloat, clearance: CGFloat = 12) -> CGFloat {
        guard size.height > 0 else {
            return preferred
        }
        let half = max(0, cardHeight / 2)
        let lower = half + clearance
        let upper = max(lower, size.height - half - clearance)
        let clamped = min(upper, max(lower, preferred))
        guard posture == .tabletop, let d = division else {
            return clamped
        }
        let cardTop = clamped - half
        let cardBottom = clamped + half
        let creaseTop = d.minY - clearance
        let creaseBottom = d.maxY + clearance
        guard cardBottom > creaseTop && cardTop < creaseBottom else {
            return clamped
        }
        let topCandidate = d.minY - clearance - half
        let bottomCandidate = d.maxY + clearance + half
        let topFits = topCandidate >= lower
        let bottomFits = bottomCandidate <= upper
        if topFits && (!bottomFits || abs(topCandidate - clamped) <= abs(bottomCandidate - clamped)) {
            return topCandidate
        }
        if bottomFits {
            return bottomCandidate
        }
        return clamped
    }
}
