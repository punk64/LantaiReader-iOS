import CoreGraphics
import XCTest

#if SWIFT_PACKAGE
    @testable import LantaiCore
#else
    @testable import Lantai
#endif

final class FoldGeometryTests: XCTestCase {
    func testStandardPhone() {
        let fold = FoldGeometry(size: CGSize(width: 393, height: 852), division: nil)
        XCTAssertEqual(fold.posture, .standard)
        XCTAssertFalse(fold.isCompactHeight)
        XCTAssertFalse(fold.isUnfoldedWide)
        XCTAssertEqual(fold.hingeGap, 0)
        XCTAssertEqual(fold.textColumnGap, 0)
        XCTAssertNil(fold.leftPaneWidth)
        XCTAssertNil(fold.rightPaneWidth)
    }

    func testDuoOuterCompactHeight() {
        let fold = FoldGeometry(size: CGSize(width: 466, height: 678), division: nil)
        XCTAssertEqual(fold.posture, .standard)
        XCTAssertTrue(fold.isCompactHeight)
        XCTAssertFalse(fold.isUnfoldedWide)
        XCTAssertEqual(fold.textColumnGap, 0)
    }

    func testDuoUnfoldedBookSpreadAndWideHinge() {
        let portrait = FoldGeometry(
            size: CGSize(width: 669, height: 951),
            division: CGRect(x: 330, y: 0, width: 8, height: 951)
        )
        XCTAssertEqual(portrait.posture, .bookSpread)
        XCTAssertFalse(portrait.isCompactHeight)
        XCTAssertTrue(portrait.isUnfoldedWide)
        XCTAssertEqual(portrait.leftPaneWidth, 330)
        XCTAssertEqual(portrait.rightPaneWidth, 331)
        XCTAssertEqual(portrait.hingeGap, 8)
        XCTAssertEqual(portrait.textColumnGap, 24)

        let landscape = FoldGeometry(
            size: CGSize(width: 951, height: 669),
            division: CGRect(x: 465, y: 0, width: 20, height: 669)
        )
        XCTAssertEqual(landscape.posture, .bookSpread)
        XCTAssertTrue(landscape.isCompactHeight)
        XCTAssertTrue(landscape.isUnfoldedWide)
        XCTAssertEqual(landscape.leftPaneWidth, 465)
        XCTAssertEqual(landscape.rightPaneWidth, 466)
        XCTAssertEqual(landscape.hingeGap, 20)
        XCTAssertEqual(landscape.textColumnGap, 36)
    }

    func testDuoUnfoldedWithoutActiveDivision() {
        let fold = FoldGeometry(size: CGSize(width: 669, height: 951), division: nil)
        XCTAssertEqual(fold.posture, .standard)
        XCTAssertTrue(fold.isUnfoldedWide)
        XCTAssertEqual(fold.hingeGap, 0)
        XCTAssertEqual(fold.textColumnGap, 24)
    }

    func testTabletopCreaseAvoidance() {
        let fold = FoldGeometry(
            size: CGSize(width: 669, height: 951),
            division: CGRect(x: 0, y: 471, width: 669, height: 8)
        )
        XCTAssertEqual(fold.posture, .tabletop)
        XCTAssertEqual(fold.topPaneHeight, 471)
        XCTAssertEqual(fold.bottomPaneHeight, 472)
        XCTAssertEqual(fold.hingeGap, 8)

        let movedTop = fold.safeCenterY(preferred: 470, cardHeight: 68, clearance: 12)
        XCTAssertEqual(movedTop, 425)

        let movedBottom = fold.safeCenterY(preferred: 480, cardHeight: 68, clearance: 12)
        XCTAssertEqual(movedBottom, 525)

        let unchanged = fold.safeCenterY(preferred: 860, cardHeight: 68, clearance: 12)
        XCTAssertEqual(unchanged, 860)
    }

    func testDegenerateOrNarrowDivisionsFallBackToStandard() {
        let offscreen = FoldGeometry(
            size: CGSize(width: 669, height: 951),
            division: CGRect(x: 700, y: 0, width: 8, height: 951)
        )
        XCTAssertEqual(offscreen.posture, .standard)

        let narrowLeft = FoldGeometry(
            size: CGSize(width: 669, height: 951),
            division: CGRect(x: 120, y: 0, width: 8, height: 951)
        )
        XCTAssertEqual(narrowLeft.posture, .standard)

        let narrowTop = FoldGeometry(
            size: CGSize(width: 669, height: 951),
            division: CGRect(x: 0, y: 100, width: 669, height: 8)
        )
        XCTAssertEqual(narrowTop.posture, .standard)

        let zeroSize = FoldGeometry(size: .zero, division: CGRect(x: 0, y: 0, width: 8, height: 100))
        XCTAssertEqual(zeroSize.posture, .standard)
        XCTAssertFalse(zeroSize.isCompactHeight)
        XCTAssertFalse(zeroSize.isUnfoldedWide)
    }
}
