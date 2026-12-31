import WebKit
import XCTest

#if SWIFT_PACKAGE
    @testable import LantaiCore
#else
    @testable import Lantai
#endif

@MainActor
final class LayoutTests: XCTestCase {
    func testReflowSearchAndRestore() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        let text = (1...100).map { "段落\($0) · 同一段文字定位和重排测试" }.joined(separator: "\n")
        let book = try LocalDocument(Data(text.utf8), format: "txt")
        var saved: Int?
        for pass in 0...1 {
            let host = ReaderWeb(
                bookID: "local", chapter: try book.chapter(1), fraction: 0,
                fontSize: pass == 0 ? 18 : 26, offset: saved)
            let loaded = expectation(description: "正文已显示")
            host.onText = { value in
                XCTAssertTrue(value.contains("段落55"))
                loaded.fulfill()
            }
            let view = host.makeView()
            defer { host.close() }
            await fulfillment(of: [loaded], timeout: 8)
            if pass == 0 {
                let found = try await host.find("段落55")
                XCTAssertTrue(found)
                try await Task.sleep(for: .milliseconds(200))
                saved = try XCTUnwrap(host.offset)
                XCTAssertGreaterThan(saved ?? 0, 0)
                _ = try await view.evaluateJavaScript("resizeFont(26)")
                view.frame = CGRect(x: 0, y: 0, width: 740, height: 330)
            }
            try await Task.sleep(for: .milliseconds(300))
            let visible = try await view.evaluateJavaScript(
                """
                (()=>{const p=[...document.querySelectorAll('p')].find(p=>p.textContent.startsWith('段落55'));
                  const box=p.getBoundingClientRect();return box.top>=-2 && box.top<innerHeight/2 && box.bottom>0;})()
                """)
            XCTAssertEqual(visible as? Bool, true)
        }
    }

    func testEPUBStyleAndImage() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        for ext in ["epub", "kepub"] {
            let doc = try LocalDocument(Samples.publication(kobo: ext == "kepub"), format: ext)
            let host = ReaderWeb(
                bookID: "local", chapter: try doc.chapter(1), fraction: 0, fontSize: 18,
                layout: TextLayout(original: true))
            let loaded = expectation(description: "CSS 和图片")
            host.onText = { value in
                XCTAssertTrue(value.contains("第二章"))
                loaded.fulfill()
            }
            let view = host.makeView()
            defer { host.close() }
            await fulfillment(of: [loaded], timeout: 8)
            let ok = try await view.evaluateJavaScript(
                """
                document.images[0].naturalWidth===1 && getComputedStyle(document.querySelector('.sample')).color==='rgb(0, 128, 0)'
                """)
            XCTAssertEqual(ok as? Bool, true)
        }
    }
}

extension LayoutTests {
    func testContinuousChapterOwnershipAndPaginationIsolation() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        func sample(_ n: Int) -> Chapter {
            let body = String(repeating: "<p>Chapter \(n) — text</p>", count: 60)
            return Chapter(chapter: n, html: body + "<script>window.bad=true</script>", href: "c\(n)")
        }
        let host = ReaderWeb(bookID: "b", chapter: sample(1), fraction: 0, fontSize: 18)
        var crossings: [Int] = []
        host.neighbor = { n in
            guard n <= 3 else { throw Failure.offline }
            return sample(n)
        }
        host.onCross = { n, _ in crossings.append(n) }
        let view = host.makeView()
        defer { host.close() }
        func waitFor(_ js: String) async throws {
            for _ in 0..<125 {
                if (try? await view.evaluateJavaScript(js)) as? Bool == true { return }
                try await Task.sleep(for: .milliseconds(40))
            }
            XCTFail(js)
        }
        try await waitFor("document.querySelectorAll('main').length===2")
        _ = try await view.evaluateJavaScript("scrollTo(0,main.nextElementSibling.offsetTop+60)")
        try await waitFor("currentChapter===2 && document.querySelectorAll('main').length===3")
        XCTAssertEqual(host.currentChapter, 2)
        XCTAssertTrue(host.content.contains("Chapter 2"))
        XCTAssertFalse(host.content.contains("Chapter 1"))
        _ = try await view.evaluateJavaScript("scrollTo(0,main.previousElementSibling.offsetTop+40)")
        try await waitFor("currentChapter===1 && document.querySelectorAll('main').length===2")
        try await waitFor("!window.bad && main.textContent.includes('Chapter 1')")
        let visible = try await view.evaluateJavaScript(
            "applyLayout({...layout,columns:1}); document.querySelectorAll('main:not([hidden])').length")
        XCTAssertEqual(visible as? Int, 1)
        XCTAssertEqual(crossings, [2, 1])
    }
}

extension LayoutTests {
    func testSelectionPaletteTracksFirstLineWhileHandlesMove() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        let html = "<p>😀One</p><p>Two</p><p style='position:relative;top:-95px'>Three</p>"
        let host = ReaderWeb(bookID: "b", chapter: Chapter(chapter: 1, html: html, href: "a"),
                             fraction: 0, fontSize: 18)
        let loaded = expectation(description: "loaded")
        host.onText = { _ in loaded.fulfill() }
        let view = host.makeView()
        defer { host.close() }
        await fulfillment(of: [loaded], timeout: 8)
        for start in [0, 5] {
            let placed = expectation(description: "marker")
            var matched = false
            var position: Double?
            host.onBounds = { bounds in
                guard let bounds, host.selectionStart == start, !matched else { return }
                matched = true
                position = bounds.anchor
                placed.fulfill()
            }
            let first = try await view.evaluateJavaScript("""
                (()=>{
                    const range=textRange(\(start),13), s=getSelection();
                    s.removeAllRanges(); s.addRange(range);
                    return Array.from(range.getClientRects()).find(r=>r.width>0).top/innerHeight;
                })()
                """)
            await fulfillment(of: [placed], timeout: 5)
            XCTAssertEqual(try XCTUnwrap(position), try XCTUnwrap(first as? Double), accuracy: 0.001)
            XCTAssertEqual(host.selectionStart, start)
        }
    }

    func testSelectionPaletteRepositionClearAndPaint() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        let chapter = Chapter(chapter: 1, html: "<p>Singular selection.</p>", href: "a")
        let host = ReaderWeb(bookID: "b", chapter: chapter, fraction: 0, fontSize: 18)
        let loaded = expectation(description: "loaded")
        let selection = expectation(description: "geometry")
        let cleared = expectation(description: "cleared")
        var seen = false
        host.onText = { _ in loaded.fulfill() }
        host.onBounds = { box in
            if let box, !seen {
                seen = true
                XCTAssertGreaterThan(box.bottom, box.top)
                selection.fulfill()
            } else if seen && box == nil {
                cleared.fulfill()
            }
        }
        let view = host.makeView()
        defer { host.close() }
        await fulfillment(of: [loaded], timeout: 8)
        _ = try await view.evaluateJavaScript("getSelection().addRange(textRange(0,8))")
        await fulfillment(of: [selection], timeout: 8)
        XCTAssertEqual(host.selectionStart, 0)
        var mark = Annotation(id: "a", bookId: "b", href: "a", marker: "HIGHLIGHT",
                              progression: 0, textHighlight: "Singular", note: "")
        for (i, color) in Annotation.palette.enumerated() {
            mark.color = color
            let painted = try await host.paint([mark], focus: nil)
            XCTAssertTrue(painted)
            let size = try await view.evaluateJavaScript("CSS.highlights.get('mark\(i)').size")
            XCTAssertEqual(size as? Int, 1)
        }
        mark.color = "invalid"
        _ = try await host.paint([mark], focus: nil)
        let fallback = try await view.evaluateJavaScript("CSS.highlights.get('marked').size")
        XCTAssertEqual(fallback as? Int, 1)
        _ = try await view.evaluateJavaScript("getSelection().removeAllRanges()")
        await fulfillment(of: [cleared], timeout: 8)
        XCTAssertNil(host.selectionStart)
        XCTAssertEqual(SelectionBounds(top: 0, bottom: 0.1).center(in: 400, height: 60), 86)
        XCTAssertEqual(SelectionBounds(top: 0.9, bottom: 1).center(in: 400, height: 60), 314)
    }
}

extension LayoutTests {
    func testUnequalTXTThirdChapterScrollAndStoreReopen() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let file = root.appendingPathComponent("Synthetic.txt")
        let rows = [12, 48, 120].enumerated().map { i, count in
            "第\(i + 1)章\n" + (1...count).map { "标记 \(i + 1) · 段 \($0) 正文" }.joined(separator: "\n")
        }
        try Data(rows.joined(separator: "\n").utf8).write(to: file)
        let scan = try DeviceScan.scan(file)
        let item = try XCTUnwrap(scan.books.first)
        let key = "position/" + item.id
        var saved: DevicePosition?
        for pass in 0...1 {
            let store = try Store(root: root, scope: "device")
            let book = try DeviceScan.open(item, sources: [scan.source])
            let position: DevicePosition = try store.get(key) ?? DevicePosition(page: 3)
            XCTAssertEqual(book.labels, ["第1章", "第2章", "第3章"])
            XCTAssertEqual(position.page, 3)
            if pass == 1 { XCTAssertEqual(position, saved) }
            let host = ReaderWeb(bookID: "local", chapter: try book.chapter(position.page),
                                 fraction: position.fraction, fontSize: 18, offset: position.offset)
            let loaded = expectation(description: "chapter")
            host.onText = { _ in loaded.fulfill() }
            let view = host.makeView()
            defer { host.close() }
            await fulfillment(of: [loaded], timeout: 8)
            XCTAssertEqual(host.currentChapter, 3)
            XCTAssertTrue(host.content.contains("标记 3 · 段 60"))
            XCTAssertFalse(host.content.contains("标记 1 ·"))
            if pass == 0 {
                let scrolled = expectation(description: "new anchor")
                host.onScroll = { fraction in
                    guard fraction > 0, saved == nil else { return }
                    saved = DevicePosition(page: host.currentChapter, offset: host.offset, fraction: fraction)
                    scrolled.fulfill()
                }
                let found = try await host.find("标记 3 · 段 60")
                XCTAssertTrue(found)
                await fulfillment(of: [scrolled], timeout: 5)
                let point = try XCTUnwrap(saved)
                XCTAssertGreaterThan(point.offset ?? 0, 0)
                try store.put(key, point)
            } else {
                let visible = try await view.evaluateJavaScript("""
                    (()=>{const row=[...main.querySelectorAll('p')].find(p=>p.textContent.includes('标记 3 · 段 60'));
                    return row.getBoundingClientRect().top < innerHeight/2 && row.getBoundingClientRect().bottom > 0;})()
                    """)
                XCTAssertEqual(visible as? Bool, true)
            }
        }
    }
}

extension LayoutTests {
    func testThirdWindowFractionAndBottomWithoutOffset() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        func chapter(_ n: Int, count: Int) -> Chapter {
            let html = (0..<count).map { "<p>Chapter \(n) line \($0).</p>" }.joined()
            return Chapter(chapter: n, html: html, href: "c\(n)")
        }
        let last = chapter(2, count: 42)
        var anchors = [Int]()
        for previous in [0, 42, 87] {
            let host = ReaderWeb(bookID: "book", chapter: last, fraction: 0, fontSize: 18)
            if previous > 0 {
                host.neighbor = { n in
                    guard n == 1 else { throw Failure.offline }
                    return chapter(n, count: previous)
                }
            }
            let view = host.makeView()
            defer { host.close() }
            let expected = previous == 0 ? 1 : 2
            for _ in 0..<120 {
                let count = try? await view.evaluateJavaScript("document.querySelectorAll('main').length")
                if !host.content.isEmpty, count as? Int == expected { break }
                try await Task.sleep(for: .milliseconds(35))
            }
            let total = try await view.evaluateJavaScript("document.querySelectorAll('main').length")
            XCTAssertEqual(total as? Int, expected)
            for ratio in [0.6, 1.0] {
                let moved = expectation(description: "fraction")
                var value: Double?
                host.onScroll = { fraction in
                    if value == nil { moved.fulfill() }
                    value = fraction
                }
                _ = try await view.evaluateJavaScript(
                    "scrollTo(0,chapterTop()-16+\(ratio)*Math.max(0,main.offsetHeight-innerHeight+32))")
                await fulfillment(of: [moved], timeout: 5)
                let observed = try XCTUnwrap(value)
                XCTAssertEqual(observed, ratio, accuracy: 0.002)
                if ratio == 1 { XCTAssertEqual(observed, 1) }
                let before = try XCTUnwrap(host.offset)
                if ratio == 0.6 { anchors.append(before) }
                let restored = ReaderWeb(bookID: "book", chapter: last, fraction: observed, fontSize: 18)
                let loaded = expectation(description: "restore")
                restored.onText = { _ in loaded.fulfill() }
                let copy = restored.makeView()
                await fulfillment(of: [loaded], timeout: 5)
                XCTAssertEqual(restored.offset, before)
                restored.close()
                withExtendedLifetime(copy) {}
            }
        }
        XCTAssertEqual(Set(anchors).count, 1)
        let short = ReaderWeb(bookID: "book", chapter: chapter(1, count: 1), fraction: 0, fontSize: 18)
        let ready = expectation(description: "short")
        short.onText = { _ in ready.fulfill() }
        let shortView = short.makeView()
        defer { short.close() }
        await fulfillment(of: [ready], timeout: 5)
        let shortRatio = try await shortView.evaluateJavaScript("localRatio()")
        XCTAssertEqual(shortRatio as? Double, 0)
    }
}
