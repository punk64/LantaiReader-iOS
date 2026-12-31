import XCTest
import UIKit

/// Real app interactions with a process-local fixture transport, never a reference device.
@MainActor
final class CatalogFlow: XCTestCase {
    private let app = XCUIApplication()
    private let run = UUID().uuidString

    private func launch(_ scenario: String = "shelf", language: String = "zh-Hans") {
        continueAfterFailure = false
        app.launchEnvironment["M6_RUN"] = run
        app.launchEnvironment["M6_SCENE"] = scenario
        app.launchArguments = [
            "-language", language, "-appearance", "2", "-reader.comicGuide", "YES",
            "-reader.guide", "YES", "-reader.hideTools", "NO",
        ]
        if language != "zh-Hans" {
            app.launchArguments += ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryXXXL"]
        }
        app.launch()
    }

    private func checkBrand(_ expected: String) {
        for (id, title) in [("home.brand", expected), ("home.subtitle", "LANTAI READER")] {
            let element = app.staticTexts[id]
            XCTAssertTrue(element.waitForExistence(timeout: 12))
            XCTAssertEqual(element.label, title)
            XCTAssertGreaterThan(element.frame.width, 0)
            XCTAssertTrue(app.frame.contains(element.frame))
        }
    }

    override func setUp() {
        super.setUp()
        let marker = XCTAttachment(string: "begin")
        marker.name = "m6-start"
        marker.lifetime = .keepAlways
        add(marker)
    }

    override func tearDown() {
        let marker = XCTAttachment(string: "end")
        marker.name = "m6-end"
        marker.lifetime = .keepAlways
        add(marker)
        super.tearDown()
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func wait(_ element: XCUIElement, until predicate: NSPredicate, timeout: TimeInterval = 10) {
        if element.exists && predicate.evaluate(with: element) { return }
        let condition = XCTNSPredicateExpectation(predicate: predicate, object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [condition], timeout: timeout), .completed, element.identifier)
    }

    private func tap(_ name: String, scroll: Bool = false) {
        let target = app.buttons[name].firstMatch
        if scroll && !target.exists {
            for _ in 0..<3 where !target.exists { app.swipeUp() }
        }
        if !target.exists {
            XCTAssertTrue(target.waitForExistence(timeout: 12), name)
        }
        if scroll {
            for _ in 0..<5 where !target.isHittable {
                if target.frame.midY < app.frame.midY { app.swipeDown() } else { app.swipeUp() }
            }
        }
        wait(target, until: NSPredicate(format: "hittable == true AND enabled == true"))
        target.tap()
    }

    private func page(_ number: Int) {
        let text = app.staticTexts["reader.ready.\(number)"]
        XCTAssertTrue(text.waitForExistence(timeout: 10), "Missing committed page")
        XCTAssertTrue(text.label.hasPrefix("\(number) / "))
    }

    private func open(_ name: String, result: String? = nil) {
        tap(result ?? name, scroll: true)
        let title = app.staticTexts["detail.title"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        XCTAssertEqual(title.label, name)
        XCTAssertTrue(app.buttons["detail.read"].waitForExistence(timeout: 10))
    }

    func testExpiredSessionReturnsToLogin() {
        launch("invalidLogin")
        let message = app.staticTexts["认证失败或会话已失效，请重新登录"]
        XCTAssertTrue(message.waitForExistence(timeout: 10))
        XCTAssertTrue(app.textFields["login.address"].exists)
        XCTAssertFalse(app.buttons["shelf.tab.1"].exists)
        capture("UI-01-04-expired")
    }

    func testCatalogFilterDetailAndBack() {
        launch()
        XCTAssertTrue(app.buttons["SyntheticPages"].firstMatch.waitForExistence(timeout: 12))
        checkBrand("兰台阅读")
        capture("UI-02-03-fixture-home")
        tap("shelf.tab.1")
        tap("网格")
        tap("catalog.search")
        let input = app.textFields["catalog.query"]
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        input.tap()
        input.typeText("SyntheticP\n")
        wait(input, until: NSPredicate(format: "value == %@", "SyntheticP"))
        XCTAssertEqual(input.value as? String, "SyntheticP")
        XCTAssertTrue(app.buttons["catalog.result.comic"].firstMatch.waitForExistence(timeout: 10))
        wait(app.staticTexts["catalog.resultCount"], until: NSPredicate(format: "value == '1'"))
        XCTAssertTrue(app.buttons["catalog.result.txt"].firstMatch.waitForNonExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "catalog.result.txt").count, 0)
        tap("TXT")
        XCTAssertTrue(app.staticTexts["没有匹配的书籍"].waitForExistence(timeout: 10))
        capture("UI-03-01-empty-combination")
        tap("CBZ/CBR")
        let result = app.buttons["catalog.result.comic"].firstMatch
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        let y = result.frame.minY
        capture("UI-03-07-grid")
        open("SyntheticPages", result: "catalog.result.comic")
        capture("UI-04-04-detail")
        let complete = app.buttons["detail.complete"]
        let reset = app.buttons["detail.reset"]
        XCTAssertTrue(complete.isHittable && complete.isEnabled)
        XCTAssertFalse(reset.isEnabled)
        XCTAssertFalse(complete.frame.intersects(reset.frame))
        XCTAssertTrue(app.staticTexts["detail.progress"].isHittable)
        XCTAssertTrue(app.buttons["detail.entry.1"].isHittable)
        tap("detail.complete")
        XCTAssertTrue(app.alerts.staticTexts["标记已读"].waitForExistence(timeout: 5))
        tap("取消")
        XCTAssertFalse(reset.isEnabled)
        tap("detail.complete")
        XCTAssertTrue(app.alerts.staticTexts["标记已读"].waitForExistence(timeout: 5))
        tap("确认")
        wait(reset, until: NSPredicate(format: "enabled == true AND hittable == true"))
        XCTAssertFalse(complete.isEnabled)
        tap("detail.reset")
        XCTAssertTrue(app.alerts.staticTexts["重置阅读进度"].waitForExistence(timeout: 5))
        tap("确认")
        wait(complete, until: NSPredicate(format: "enabled == true AND hittable == true"))
        XCTAssertFalse(reset.isEnabled)
        let back = app.buttons["BackButton"].firstMatch
        if back.exists {
            back.tap()
        } else {
            app.navigationBars.buttons.firstMatch.tap()
        }
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        XCTAssertEqual(input.value as? String, "SyntheticP")
        XCTAssertEqual(result.frame.minY, y, accuracy: 2)
        XCTAssertFalse(app.buttons["catalog.result.txt"].firstMatch.exists)
        capture("FUNC-03-22-return")
        tap("重置")
        open("SyntheticText", result: "catalog.result.txt")
        tap("detail.read")
        let web = app.webViews.firstMatch
        let current = app.staticTexts["reader.ready.1"]
        func selectParagraph(_ number: Int) {
            let label = "标记 1 · 段 \(number) 合成正文"
            let line = web.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", label)).firstMatch
            XCTAssertTrue(line.waitForExistence(timeout: 10))
            let start = line.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5))
            start.press(forDuration: 0.85)
            wait(current, until: NSPredicate(format: "value BEGINSWITH '标记'"))
            // WebKit selects the first word. Extend it from the trailing handle, not from the text.
            let handle = line.coordinate(withNormalizedOffset: CGVector(dx: 0.20, dy: 1.23))
            let end = line.coordinate(withNormalizedOffset: CGVector(dx: 0.87, dy: 0.5))
            handle.press(forDuration: 0.25, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.25)
            wait(current, until: NSPredicate(format: "value CONTAINS %@", "段 \(number)"))
        }
        selectParagraph(2)
        for i in 0..<4 { XCTAssertTrue(app.buttons["selection.color." + String(i)].isHittable) }
        XCTAssertFalse(app.buttons["selection.color.4"].exists)
        capture("UI-06-12-online-colors")
        tap("selection.cancel")
        wait(current, until: NSPredicate(format: "value BEGINSWITH 'cleared.'"))
        XCTAssertFalse(app.buttons["selection.color.0"].exists)
        for i in 0..<4 {
            selectParagraph(i + 2)
            tap("selection.color." + String(i))
            tap("保存")
            let expected = (0..<4).map { $0 <= i ? "1" : "0" }.joined(separator: ",")
            wait(current, until: NSPredicate(format: "value == %@", "cleared." + expected))
        }
        app.terminate()
        launch()
        open("SyntheticText")
        tap("detail.read")
        wait(current, until: NSPredicate(format: "value == %@", "1,1,1,1"))
        for language in ["ja", "en"] {
            app.terminate()
            launch(language: language)
            checkBrand("Lantai Reader")
        }
    }

    func testLongGenreCountAndRemoval() {
        launch()
        tap("shelf.tab.1")
        tap("网格")
        XCTAssertTrue(app.buttons["catalog.result.txt"].firstMatch.waitForExistence(timeout: 10))
        tap("筛选与排序")
        tap("catalog.genre")
        let genre = "合成长标签用于验证计数与窄屏折行"
        tap(genre + " · 1")
        let chip = app.buttons["catalog.selected.genre." + genre].firstMatch
        XCTAssertTrue(chip.waitForExistence(timeout: 10))
        if !chip.isHittable { app.swipeDown() }
        XCTAssertEqual(chip.label, genre)
        XCTAssertEqual(chip.value as? String, "1")
        XCTAssertGreaterThan(chip.frame.height, 44, "long chip must wrap")
        XCTAssertTrue(app.frame.contains(chip.frame))
        let category = app.buttons["catalog.genre"]
        let serial = app.buttons["catalog.serial"]
        XCTAssertTrue(category.isHittable && serial.isHittable)
        XCTAssertLessThanOrEqual(category.frame.maxY, serial.frame.minY)
        XCTAssertEqual(category.value as? String, genre + " · 1")
        capture("UI-03-02-long-genre")
        tap("筛选与排序")
        wait(app.staticTexts["catalog.resultCount"], until: NSPredicate(format: "value == '1'"))
        XCTAssertTrue(app.buttons["catalog.result.txt"].firstMatch.waitForNonExistence(timeout: 10))
        XCTAssertEqual(app.buttons.matching(identifier: "catalog.result.txt").count, 0)
        XCTAssertTrue(app.buttons["catalog.result.comic"].firstMatch.waitForExistence(timeout: 10))
        wait(chip, until: NSPredicate(format: "hittable == true"))
        chip.tap()
        XCTAssertTrue(app.buttons["catalog.result.txt"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(chip.exists)
        wait(app.staticTexts["catalog.resultCount"], until: NSPredicate(format: "value == '4'"))
        for id in ["txt", "comic", "epub", "pdf"] {
            XCTAssertEqual(app.buttons.matching(identifier: "catalog.result." + id).count, 1)
        }
    }

    func testDeniedStreamDoesNotExposeContent() {
        launch("denied")
        open("SyntheticText")
        tap("detail.read")
        XCTAssertTrue(app.staticTexts["无权阅读，请检查页流权限和书库授权"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.webViews.firstMatch.exists)
        XCTAssertFalse(app.staticTexts["reader.ready.1"].exists)
        capture("UI-21-01-revoked")
    }

    private func checkColor(_ n: Int) {
        let image = app.images["comic.image." + String(n)]
        XCTAssertTrue(image.waitForExistence(timeout: 8))
        guard let source = image.screenshot().image.cgImage,
              let center = source.cropping(to: CGRect(x: source.width / 2, y: source.height / 2, width: 1, height: 1)),
              let space = CGColorSpace(name: CGColorSpace.sRGB) else { return XCTFail("missing center") }
        var bytes = [UInt8](repeating: 0, count: 4)
        bytes.withUnsafeMutableBytes { buffer in
            let canvas = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                   bytesPerRow: 4, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            canvas?.draw(center, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        }
        let expected = [[31, 99, 181], [56, 161, 107], [242, 168, 71], [199, 94, 176]][n - 1]
        for i in 0..<3 { XCTAssertEqual(Int(bytes[i]), expected[i], accuracy: 18) }
    }

    private func checkStripe(_ frame: CGRect, at x: CGFloat, halfWidth: CGFloat = 0.03) throws {
        let shot = XCUIScreen.main.screenshot().image
        let source = try XCTUnwrap(shot.cgImage)
        let scale = CGFloat(source.width) / app.frame.width
        let y = (frame.midY * scale).rounded()
        let rect = CGRect(x: frame.minX * scale, y: y, width: frame.width * scale, height: 1)
        let row = try XCTUnwrap(source.cropping(to: rect))
        var pixels = [UInt8](repeating: 0, count: row.width * 4)
        try pixels.withUnsafeMutableBytes { buffer in
            let canvas = try XCTUnwrap(CGContext(data: buffer.baseAddress, width: row.width, height: 1,
                bitsPerComponent: 8, bytesPerRow: row.width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            canvas.draw(row, in: CGRect(x: 0, y: 0, width: row.width, height: 1))
        }
        let white = (0..<row.width).filter { pixels[$0 * 4] > 230 && pixels[$0 * 4 + 1] > 230 }
        XCTAssertGreaterThan(white.count, row.width / 50)
        XCTAssertEqual(CGFloat(try XCTUnwrap(white.first)) / CGFloat(row.width), x - halfWidth, accuracy: 0.06)
    }

    func testComicPinchLastSpreadBookmarkAndReopen() throws {
        launch()
        open("SyntheticPages")
        tap("detail.read")
        page(1)
        tap("画质与版式")
        tap("分页")
        tap("画质与版式")
        let image = app.images["comic.image.1"]
        checkColor(1)
        image.swipeLeft()
        page(2)
        checkColor(2)
        app.images["comic.image.2"].swipeRight()
        page(1)
        checkColor(1)
        let frame = image.frame
        let scroll = app.scrollViews.containing(.image, identifier: "comic.image.1").firstMatch
        let viewportFrame = scroll.exists && scroll.frame.width > 0 ? scroll.frame : frame
        let ratio = viewportFrame.width / (1.5 * frame.width)

        for x in [0.4, 0.92, 0.08] {
            image.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5)).press(forDuration: 1.3)
            wait(image, until: NSPredicate(format: "label BEGINSWITH 'inspected.' AND value == %@", "100%"))
            let parts = image.label.split(separator: ".").compactMap { Int($0) }
            XCTAssertEqual(parts.count, 3)
            XCTAssertEqual(try XCTUnwrap(parts.first), 150, accuracy: 2)

            let expectedLeft: Int
            let expectedRight: Int
            if ratio >= 1.0 {
                let inset = Int((100 * (1 - ratio) / 2).rounded())
                expectedLeft = inset
                expectedRight = inset
            } else {
                let start = max(0, min(x - ratio / 2, 1 - ratio))
                expectedLeft = Int((100 * start).rounded())
                expectedRight = Int((100 * (1 - ratio - start)).rounded())
            }
            XCTAssertEqual(try XCTUnwrap(parts.dropFirst().first), expectedLeft, accuracy: 2)
            XCTAssertEqual(try XCTUnwrap(parts.last), expectedRight, accuracy: 2)
            XCTAssertEqual(image.frame.minX, frame.minX, accuracy: 2)
        }
        image.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)).tap()
        page(2)
        app.images["comic.image.2"].coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.5)).tap()
        page(1)
        image.tap()
        XCTAssertTrue(app.buttons["画质与版式"].waitForNonExistence(timeout: 4))
        image.tap()
        page(1)
        XCTAssertTrue(image.waitForExistence(timeout: 10))
        XCTAssertEqual(image.value as? String, "100%")
        image.pinch(withScale: 1.8, velocity: 1)
        wait(image, until: NSPredicate(format: "value != %@ AND value != nil", "100%"))
        let scale = try XCTUnwrap(Int((image.value as? String ?? "").replacingOccurrences(of: "%", with: "")))
        XCTAssertTrue((101...500).contains(scale))
        let zoomedWidth = CGFloat(scale) / 100 * frame.width
        let stripeHalfWidth = (5.0 / 320.0) * zoomedWidth / viewportFrame.width
        func expectedStripe(pannedRight: Bool) -> CGFloat {
            let originX: CGFloat
            if zoomedWidth <= viewportFrame.width {
                originX = (viewportFrame.width - zoomedWidth) / 2
            } else {
                originX = pannedRight ? viewportFrame.width - zoomedWidth : 0
            }
            let firstStripe = (originX + 0.25 * zoomedWidth) / viewportFrame.width
            let secondStripe = (originX + 0.75 * zoomedWidth) / viewportFrame.width
            return firstStripe > 0.04 ? firstStripe : secondStripe
        }

        let viewport = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: frame.midX, dy: frame.midY))
        let left = viewport.withOffset(CGVector(dx: -0.4 * frame.width, dy: 0))
        let right = viewport.withOffset(CGVector(dx: 0.4 * frame.width, dy: 0))
        right.press(forDuration: 0.05, thenDragTo: left)
        try checkStripe(viewportFrame, at: expectedStripe(pannedRight: true), halfWidth: stripeHalfWidth)
        left.press(forDuration: 0.05, thenDragTo: right)
        try checkStripe(viewportFrame, at: expectedStripe(pannedRight: false), halfWidth: stripeHalfWidth)
        page(1)
        XCTAssertFalse(app.staticTexts["reader.ready.2"].waitForExistence(timeout: 1))
        capture("UI-07-06-pinch")
        image.pinch(withScale: 0.2, velocity: -2)
        wait(image, until: NSPredicate(format: "value == %@", "100%"))
        image.swipeLeft()
        page(2)
        checkColor(2)
        app.images["comic.image.2"].swipeRight()
        page(1)
        tap("画质与版式")
        tap("双页")
        tap("画质与版式")
        tap("下一页")
        page(2)
        XCTAssertTrue(app.images["comic.image.3"].waitForExistence(timeout: 8))
        capture("UI-07-03-spread")
        tap("下一页")
        page(4)
        checkColor(4)
        XCTAssertFalse(app.images["comic.image.5"].exists)
        tap("书签")
        tap("保存")
        XCTAssertTrue(app.buttons["取消书签"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["批注已回读确认"].waitForExistence(timeout: 10))
        capture("UI-07-10-bookmarked")
        tap("返回")
        wait(app.buttons["detail.read"], until: NSPredicate(format: "label == '继续阅读'"))
        app.terminate()
        launch()
        open("SyntheticPages")
        tap("detail.read")
        page(4)
        checkColor(4)
        XCTAssertTrue(app.buttons["取消书签"].waitForExistence(timeout: 10))
        tap("上一页")
        page(2)
        XCTAssertTrue(app.buttons["书签"].waitForExistence(timeout: 8))
        tap("下一页")
        page(4)
        checkColor(4)
        XCTAssertTrue(app.buttons["取消书签"].exists)
        capture("FUNC-07-16-bookmark-reopened")
    }

    func testCompletedCopyReopensDisconnected() {
        launch()
        open("SyntheticPages")
        tap("离线缓存", scroll: true)
        tap("detail.transfers", scroll: true)
        let size = app.staticTexts["transfer.completedSize"].firstMatch
        XCTAssertTrue(size.waitForExistence(timeout: 12))
        XCTAssertFalse(size.label.isEmpty)
        XCTAssertTrue(app.staticTexts["SyntheticPages"].firstMatch.exists)
        capture("UI-12-07-finished")
        app.terminate()
        launch("offline")
        XCTAssertTrue(app.staticTexts["离线使用 · 仅显示已缓存书籍"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["SyntheticText"].firstMatch.exists)
        capture("UI-02-08-disconnected")
        open("SyntheticPages")
        XCTAssertTrue(app.staticTexts["已缓存"].exists)
        tap("detail.read")
        for n in 1...4 {
            if n > 1 { tap("下一页") }
            page(n)
            checkColor(n)
            XCTAssertTrue(app.images["comic.image.\(n)"].waitForExistence(timeout: 8))
        }
        capture("FUNC-12-15-last-offline")
    }
}
