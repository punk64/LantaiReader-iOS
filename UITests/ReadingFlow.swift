import UIKit
import XCTest

@MainActor
final class ReadingFlow: XCTestCase {
    private let app = XCUIApplication()

    private func tap(_ name: String) {
        let button = app.buttons[name].firstMatch
        if !button.exists {
            XCTAssertTrue(button.waitForExistence(timeout: 12), name)
        }
        if !button.isHittable && (name == "device.entry" || name.hasPrefix("local.Sample.")) {
            for _ in 0..<3 where !button.isHittable { app.swipeUp() }
        }
        if button.isEnabled && button.isHittable {
            button.tap()
            return
        }
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == true AND hittable == true"), object: button)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 8), .completed, name)
        button.tap()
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

    private func capture(_ state: String) {
        let shot = XCTAttachment(data: XCUIScreen.main.screenshot().pngRepresentation, uniformTypeIdentifier: "public.png")
        shot.name = state
        shot.lifetime = .keepAlways
        add(shot)
    }

    func testVisibleValidationChangesLanguage() {
        continueAfterFailure = false
        app.launchEnvironment["M6_RUN"] = UUID().uuidString
        app.launchArguments = ["-appearance", "2"]
        app.launch()
        XCTAssertTrue(app.buttons["device.entry"].waitForExistence(timeout: 10))
        tap("login.language")
        tap("简体中文")
        tap("登录")
        for (language, message) in [
            ("English", "Enter server address"), ("日本語", "アドレスを入力してください"),
            ("简体中文", "请填写服务器地址"),
        ] {
            tap("login.language")
            tap(language)
            XCTAssertTrue(app.staticTexts[message].waitForExistence(timeout: 10))
            capture("UI-01-05-error-" + language)
        }
        tap("离线阅读")
        XCTAssertTrue(app.staticTexts["没有可用的本机会话，请先联网登录"].waitForExistence(timeout: 5))
        tap("login.language")
        tap("English")
        XCTAssertTrue(app.staticTexts["No saved session. Sign in online first."].waitForExistence(timeout: 5))
        tap("login.language")
        tap("简体中文")
    }

    private func startLibrary(skipGuide: Bool) throws {
        continueAfterFailure = false
        func bitmap(_ color: UIColor) -> Data {
            UIGraphicsImageRenderer(size: CGSize(width: 48, height: 72)).pngData { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 48, height: 72))
            }
        }
        let chapters = [12, 48, 120].enumerated().map { i, count in
            "第\(i + 1)章\n" + (1...count).map { "标记 \(i + 1) · 段 \($0) 正文" }.joined(separator: "\n")
        }
        let samples = [
            "txt": Data(chapters.joined(separator: "\n").utf8),
            "epub": Samples.epub, "cbz": Samples.zip([("1.png", bitmap(.blue)), ("2.png", bitmap(.orange))]), "pdf": try Samples.pdf(),
        ]
        app.launchEnvironment["M6_RUN"] = UUID().uuidString
        app.launchEnvironment["M6_BOOKS"] = String(decoding: try JSONEncoder().encode(samples), as: UTF8.self)
        app.launchArguments = ["-language", "zh-Hans", "-appearance", "2"]
        if skipGuide { app.launchArguments += ["-reader.comicGuide", "YES", "-reader.guide", "YES"] }
        app.launch()
        XCTAssertTrue(app.buttons["device.entry"].waitForExistence(timeout: 10))
        capture("UI-01-01")
        tap("登录")
        XCTAssertTrue(app.staticTexts["请填写服务器地址"].waitForExistence(timeout: 5))
        tap("device.entry")
        tap("Import M6")
    }

    func testVisibleChapterCrossingAndSelectionCancellation() throws {
        try startLibrary(skipGuide: true)
        tap("local.Sample.txt")
        let first = app.staticTexts["local.ready.1"]
        let second = app.staticTexts["local.ready.2"]
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        let web = app.webViews.firstMatch
        XCTAssertTrue(web.waitForExistence(timeout: 8))
        let paragraph = web.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "标记 1 · 段 2 正文")).firstMatch
        XCTAssertTrue(paragraph.waitForExistence(timeout: 8))
        let point = paragraph.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5))
        point.press(forDuration: 0.85)
        let cancel = app.buttons["selection.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 8))
        let current = app.staticTexts["local.chapter.1"]
        XCTAssertTrue((current.value as? String)?.hasPrefix("selected.") == true)
        XCTAssertFalse(app.buttons["selection.color.0"].exists)
        capture("local-selected")
        tap("selection.cancel")
        XCTAssertTrue(cancel.waitForNonExistence(timeout: 5))
        let visible = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH '标记 1 · 段 '"), object: current)
        XCTAssertEqual(XCTWaiter.wait(for: [visible], timeout: 6), .completed)
        XCTAssertTrue(first.exists)
        let cleared = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value ENDSWITH '.cleared'"), object: first)
        XCTAssertEqual(XCTWaiter.wait(for: [cleared], timeout: 5), .completed)
        capture("UI-06-13-cancelled")
        for _ in 0..<5 where !second.exists {
            web.swipeUp(velocity: .slow)
        }
        XCTAssertTrue(second.waitForExistence(timeout: 10))
        let next = app.staticTexts["local.chapter.2"]
        XCTAssertEqual(next.label, "第2章")
        let moved = XCTNSPredicateExpectation(predicate: NSPredicate(format: "value BEGINSWITH '标记 2 · 段 '"), object: next)
        XCTAssertEqual(XCTWaiter.wait(for: [moved], timeout: 6), .completed)
        XCTAssertTrue(web.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "标记 2 · 段")).firstMatch.exists)
        capture("UI-06-05-next")
        for _ in 0..<6 where !first.exists {
            web.swipeDown(velocity: .slow)
        }
        XCTAssertTrue(first.waitForExistence(timeout: 10))
        XCTAssertEqual(app.staticTexts["local.chapter.1"].label, "第1章")
        capture("UI-06-05-return")
    }

    func testGuideStepsReplayAndDismiss() throws {
        try startLibrary(skipGuide: false)
        for (ext, length) in [("txt", 27), ("cbz", 19)] {
            tap("local.Sample." + ext)
            XCTAssertTrue(app.buttons["reader.guide.next.0"].waitForExistence(timeout: 10))
            tap("关闭")
            XCTAssertTrue(app.buttons["reader.guide.next.0"].waitForNonExistence(timeout: 5))
            app.terminate()
            app.launch()
            tap("device.entry")
            tap("local.Sample." + ext)
            XCTAssertTrue(app.staticTexts["local.ready.1"].waitForExistence(timeout: 12))
            XCTAssertFalse(app.buttons["reader.guide.next.0"].waitForExistence(timeout: 2))
            tap("阅读引导")
            for step in 0..<length {
                let key = "reader.guide.next.\(step)"
                XCTAssertTrue(app.buttons[key].waitForExistence(timeout: 10))
                if step == 0 || step == 8 || step == length - 1 { capture(ext + "-guide-" + String(step)) }
                tap(key)
            }
            let steps = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'reader.guide.next.'"))
            XCTAssertTrue(steps.firstMatch.waitForNonExistence(timeout: 5))
            app.terminate()
            app.launch()
            tap("device.entry")
            tap("local.Sample." + ext)
            XCTAssertTrue(app.staticTexts["local.ready.1"].waitForExistence(timeout: 12))
            XCTAssertFalse(steps.firstMatch.waitForExistence(timeout: 2))
            capture(ext + "-guide-reopened")
            tap("阅读引导")
            XCTAssertTrue(app.buttons["reader.guide.next.0"].waitForExistence(timeout: 5))
            tap("关闭")
            tap("返回")
            if ext == "txt" { tap("reader.exit") }
        }
    }

    func testLocalBooksAndRestart() throws {
        try startLibrary(skipGuide: true)
        let formats = ["txt", "epub", "cbz", "pdf"]
        var expected = [String: String]()
        func close(_ ext: String) {
            tap("返回")
            if ext == "txt" || ext == "epub" { tap("reader.exit") }
        }
        for ext in formats {
            tap("local.Sample." + ext)
            XCTAssertTrue(app.staticTexts["local.ready.1"].waitForExistence(timeout: 12))
            tap(ext == "txt" || ext == "epub" ? "下一章" : "下一页")
            XCTAssertTrue(app.staticTexts["local.ready.2"].waitForExistence(timeout: 12))
            let actual = try XCTUnwrap(app.staticTexts["local.ready.2"].value as? String)
            XCTAssertFalse(actual.isEmpty)
            expected[ext] = actual
            capture(ext + "-second")
            tap("加入书签")
            XCTAssertTrue(app.buttons["取消书签"].waitForExistence(timeout: 5))
            if ext == "txt" {
                tap("搜索正文")
                let field = app.textFields["reader.search.query"]
                XCTAssertTrue(field.waitForExistence(timeout: 5))
                XCTAssertTrue(field.isHittable)
                tap("返回")
                XCTAssertTrue(field.waitForNonExistence(timeout: 5))
                XCTAssertTrue(app.staticTexts["local.ready.2"].exists)
            }
            close(ext)
        }
        app.terminate()
        app.launch()
        tap("device.entry")
        for ext in formats {
            tap("local.Sample." + ext)
            XCTAssertTrue(app.staticTexts["local.ready.2"].waitForExistence(timeout: 12))
            XCTAssertEqual(app.staticTexts["local.ready.2"].value as? String, expected[ext])
            tap(ext == "txt" || ext == "epub" ? "上一章" : "上一页")
            XCTAssertTrue(app.staticTexts["local.ready.1"].waitForExistence(timeout: 12))
            let first = try XCTUnwrap(app.staticTexts["local.ready.1"].value as? String)
            XCTAssertNotEqual(first, expected[ext])
            tap("目录")
            tap("bookmark.2")
            XCTAssertTrue(app.staticTexts["local.ready.2"].waitForExistence(timeout: 12))
            XCTAssertEqual(app.staticTexts["local.ready.2"].value as? String, expected[ext])
            capture(ext + "-reopened")
            close(ext)
        }
        tap("local.Sample.txt")
        XCTAssertTrue(app.staticTexts["local.ready.2"].waitForExistence(timeout: 12))
        tap("下一章")
        func verifyThird() throws -> String {
            let indicator = app.staticTexts["local.ready.3"]
            XCTAssertTrue(indicator.waitForExistence(timeout: 12))
            XCTAssertEqual(app.staticTexts["local.chapter.3"].label, "第3章")
            let value = try XCTUnwrap(indicator.value as? String)
            XCTAssertNotEqual(value, expected["txt"])
            return value
        }
        func visibleLine(differentFrom previous: String? = nil) throws -> String {
            let title = app.staticTexts["local.chapter.3"]
            var samples = StableParagraph()
            let ready = NSPredicate { _, _ in
                samples.observe(title.value as? String, after: previous, at: ProcessInfo.processInfo.systemUptime)
            }
            let condition = XCTNSPredicateExpectation(predicate: ready, object: title)
            XCTAssertEqual(XCTWaiter.wait(for: [condition], timeout: 12), .completed)
            return try XCTUnwrap(samples.confirmed)
        }
        func stableShot(_ tag: String, _ marker: String) throws {
            let line = app.webViews.firstMatch.staticTexts.matching(NSPredicate(format: "label == %@", marker)).firstMatch
            XCTAssertTrue(line.waitForExistence(timeout: 5))
            let frame = line.frame
            XCTAssertTrue(frame.intersects(app.webViews.firstMatch.frame))
            XCTAssertEqual(try visibleLine(), marker)
            XCTAssertEqual(line.frame.minY, frame.minY, accuracy: 1)
            capture(tag)
            XCTAssertEqual(line.frame.minY, frame.minY, accuracy: 1)
            XCTAssertEqual(app.staticTexts["local.chapter.3"].value as? String, marker)
        }
        let third = try verifyThird()
        let before = try visibleLine()
        XCTAssertEqual(StableParagraph.number(before), 1, "chapter jump must land at its start")
        try stableShot("C56-jump", before)
        app.webViews.firstMatch.swipeUp()
        let marker = try visibleLine(differentFrom: before)
        XCTAssertGreaterThan(try XCTUnwrap(StableParagraph.number(marker)), try XCTUnwrap(StableParagraph.number(before)))
        XCTAssertEqual(try verifyThird(), third)
        try stableShot("C56-scroll", marker)
        close("txt")
        tap("local.Sample.txt")
        XCTAssertEqual(try verifyThird(), third)
        XCTAssertEqual(try visibleLine(), marker)
        try stableShot("C64-list-reopen", marker)
        app.terminate()
        app.launch()
        tap("device.entry")
        tap("local.Sample.txt")
        XCTAssertEqual(try verifyThird(), third)
        XCTAssertEqual(try visibleLine(), marker)
        try stableShot("C64-process-reopen", marker)
        close("txt")
        tap("完成")
        XCUIDevice.shared.orientation = .landscapeLeft
        defer { XCUIDevice.shared.orientation = .portrait }
        app.swipeUp()
        capture("landscape")
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssertTrue(app.buttons["device.entry"].waitForExistence(timeout: 10))
        app.terminate()
        app.launchArguments = ["-language", "en", "-appearance", "1"]
        app.launch()
        let entry = app.buttons["device.entry"]
        XCTAssertTrue(entry.waitForExistence(timeout: 10))
        XCTAssertEqual(entry.label, "On this device")
        capture("english-light")
    }
}
