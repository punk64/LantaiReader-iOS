import WebKit
import XCTest

#if SWIFT_PACKAGE
    @testable import LantaiCore
#else
    @testable import Lantai
#endif

@MainActor
final class ChapterWindowTests: XCTestCase {
    private func chapter(_ n: Int) -> Chapter {
        let style = n == 1 ? "#aa1100" : "#0055cc"
        let html = """
            <style>p, .body {color: \(style); position:fixed} body {line-height:1.6}</style>
            """ + String(repeating: "<p class='body'>第\(n)章 试读😀。</p>", count: 70)
        return Chapter(chapter: n, html: html, href: "c\(n)")
    }

    private func wait(_ view: WKWebView, for script: String) async throws {
        for _ in 0..<90 {
            if (try? await view.evaluateJavaScript(script)) as? Bool == true { return }
            try await Task.sleep(for: .milliseconds(40))
        }
        let status = try? await view.evaluateJavaScript(
            "[currentChapter,continuous,document.querySelectorAll('main').length,scrollY,restoredY]")
        XCTFail("Condition failed: \(script), window: \(String(describing: status))")
        throw Failure.offline
    }

    func testOriginalStylesRemainScopedAcrossChapterWindow() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        let host = ReaderWeb(bookID: "fixture", chapter: chapter(1), fraction: 0, fontSize: 18,
                             layout: TextLayout(original: true))
        host.neighbor = { [self] n in
            guard n <= 3 else { throw Failure.offline }
            return chapter(n)
        }
        let view = host.makeView()
        defer { host.close() }
        try await wait(view, for: "document.querySelectorAll('main:not([hidden])').length===2")
        let colors = try await view.evaluateJavaScript("""
            [...document.querySelectorAll("main p:first-child")].map(p => getComputedStyle(p).color)
            """)
        XCTAssertEqual(colors as? [String], ["rgb(170, 17, 0)", "rgb(0, 85, 204)"])
        let fixed = try await view.evaluateJavaScript("getComputedStyle(main.firstChild).position")
        XCTAssertEqual(fixed as? String, "static")
        _ = try await view.evaluateJavaScript("scrollTo(0,main.nextElementSibling.offsetTop+180)")
        try await wait(view, for: "currentChapter===2 && document.querySelectorAll('main').length===3")
        XCTAssertEqual(host.currentChapter, 2)
        let selected = expectation(description: "active chapter selection")
        host.onSelection = { value in
            if !value.isEmpty {
                XCTAssertEqual(value, "第2章")
                selected.fulfill()
            }
        }
        _ = try await view.evaluateJavaScript("getSelection().addRange(textRange(0,3))")
        await fulfillment(of: [selected], timeout: 5)
        _ = try await view.evaluateJavaScript("getSelection().removeAllRanges(); applyLayout({...layout,original:false})")
        let plain = try await view.evaluateJavaScript("getComputedStyle(main.firstChild).color")
        XCTAssertNotEqual(plain as? String, "rgb(0, 85, 204)")
        _ = try await view.evaluateJavaScript("applyLayout({...layout,original:true}); scrollTo(0,0)")
        try await wait(view, for: "currentChapter===1 && document.querySelectorAll('main').length===2")
        XCTAssertEqual(host.currentChapter, 1)
    }
}

extension ChapterWindowTests {
    func testBookStylesheetImportsAreLocalAndBounded() throws {
        let input = Samples.publication(kobo: false, css: "@import 'nested/base.css';", resources: [
            ("O/nested/base.css", Data("""
                @import url('../style.css');
                .sample{color:purple}
                .outside{background:url(https://example.invalid/a.png)}
                .inline{background:url('../p.png')}
                """.utf8)),
        ])
        let html = try LocalDocument(input, format: "epub").chapter(1).html
        XCTAssertEqual(html.components(separatedBy: "color:purple").count, 2)
        XCTAssertFalse(html.contains("example.invalid"))
        XCTAssertTrue(html.contains("url(data:image/png;base64,"))
        let escaped = Samples.publication(kobo: false, css: "@import '../../outside.css';")
        XCTAssertThrowsError(try LocalDocument(escaped, format: "epub").chapter(1))
        let cycle = Samples.publication(kobo: false, css: "@import 'style.css';")
        XCTAssertNoThrow(try LocalDocument(cycle, format: "epub").chapter(1))
    }
}

extension ChapterWindowTests {
    func testSearchCursorAndExactRepeatPlacement() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        let chapter = Chapter(chapter: 4, html: String(repeating: "<p>😀 needle</p>", count: 105), href: "four")
        let host = ReaderWeb(bookID: "test", chapter: chapter, fraction: 0, fontSize: 18)
        let view = host.makeView()
        defer {
            host.close()
            withExtendedLifetime(view) {}
        }
        try await wait(view, for: "windowLoaded")
        let batch = ChapterHit.batch(chapter: 4, text: host.content, query: "needle")
        XCTAssertEqual(batch.count, 100)
        let last = try XCTUnwrap(batch.last)
        let next = ChapterHit.batch(chapter: 4, text: host.content, query: "needle",
                                    from: last.offset + last.query.utf16.count)
        XCTAssertEqual(next.count, 5)
        let target = try XCTUnwrap(next.first)
        let found = try await host.locate(target)
        XCTAssertTrue(found)
        let offset = try await view.evaluateJavaScript("lastHit")
        XCTAssertEqual(offset as? Int, target.offset)
        XCTAssertGreaterThan(target.offset, last.offset)
        let stale = try XCTUnwrap(ChapterHit(chapter: 4, text: host.content + "!", query: "needle"))
        let rejected = try await host.locate(stale)
        XCTAssertFalse(rejected)
        let wrong = try XCTUnwrap(ChapterHit(chapter: 5, text: host.content, query: "needle"))
        let other = try await host.locate(wrong)
        XCTAssertFalse(other)
    }
}

extension ChapterWindowTests {
    func testPublicationIDsFragmentsAndPagedQuote() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        let html = """
            <style>#end {color:rgb(12,34,56)}</style>
            <a href="#end">同章</a><a href="two.xhtml#end">跨章</a>
            <p>甲同句乙</p>
            """ + String(repeating: "<p>冗长的测试行。</p>", count: 180)
            + "<p id='end'>丙同句丁<sup>1</sup></p>"
        for mode in [0, 1, 2] {
            let page = Chapter(chapter: 1, html: html, href: "one.xhtml")
            let host = ReaderWeb(bookID: "b", chapter: page, fraction: 0, fontSize: 18,
                                 layout: TextLayout(original: true, columns: mode))
            let view = host.makeView()
            defer { host.close() }
            try await wait(view, for: "windowLoaded")
            let style = try await view.evaluateJavaScript(
                "getComputedStyle(document.querySelector('[data-anchor=end]')).color")
            XCTAssertEqual(style as? String, "rgb(12, 34, 56)")
            let mark = Annotation(id: "m", bookId: "b", href: "one.xhtml", marker: "HIGHLIGHT",
                                  progression: 0.5, textHighlight: "同句", note: "", textBefore: "丙", textAfter: "丁")
            let painted = try await host.paint([mark], focus: "m")
            XCTAssertTrue(painted)
            try await wait(view, for: "distance()>0 && main.querySelector('sup')!==null")
            _ = try await view.evaluateJavaScript("main.scrollLeft=0;scrollTo(0,0);main.querySelector('[role=link]').click()")
            try await wait(view, for: "distance()>0")
            let linked = expectation(description: "fragment passed through")
            host.onLink = { link in
                XCTAssertEqual(ChapterLink.target(link, current: "one.xhtml", entries: ["one.xhtml", "two.xhtml"]), 2)
                XCTAssertEqual(ChapterLink.fragment(link), "end")
                linked.fulfill()
            }
            _ = try await view.evaluateJavaScript("main.querySelectorAll('[role=link]')[1].click()")
            await fulfillment(of: [linked], timeout: 5)
            let missing = try await host.jump(fragment: "missing")
            XCTAssertFalse(missing)
            let located = try await host.jump(fragment: "end")
            XCTAssertTrue(located)
        }
    }
}

extension ChapterWindowTests {
    func testSerializedLocatorRestoresWithoutLocalAnchorAcrossLayouts() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        let html = (1...421).map { n in
            "<p>Paragraph \(n) " + String(repeating: "中文正文 ", count: n < 211 ? 16 : 2) + "</p>"
        }.joined()
        let chapter = Chapter(chapter: 1, html: html, href: "chapter")
        let host = ReaderWeb(bookID: "fixture", chapter: chapter, fraction: 0, fontSize: 18)
        let view = host.makeView()
        defer {
            host.close()
            withExtendedLifetime(view) {}
        }
        try await wait(view, for: "windowLoaded")
        let moved = expectation(description: "scroll")
        var ratio: Double?
        host.onScroll = { value in
            if ratio == nil { moved.fulfill() }
            ratio = value
        }
        let found = try await host.find("Paragraph 205 ")
        XCTAssertTrue(found)
        await fulfillment(of: [moved], timeout: 5)
        let value = try XCTUnwrap(ratio)
        let book = Book(card: Card(id: "fixture", title: "Synthetic", profile: "TXT", page: nil),
                        count: 1, entries: [Entry(n: 1, title: "First", href: chapter.href, chars: 10000)])
        var point = book.point(1, value, device: "test")
        point.locator.text = try XCTUnwrap(LocatorText.capture(host.content, offset: host.offset))
        let encoded = try JSONEncoder().encode(point)
        let remote = try JSONDecoder().decode(Position.self, from: encoded)
        let sizes: [(CGFloat, CGFloat, Double)] = [(390, 844, 18), (390, 844, 30), (844, 390, 18)]
        var fallback = [Int]()
        for (w, h, font) in sizes {
            for exact in [false, true] {
                let copy = ReaderWeb(bookID: "copy", chapter: chapter, fraction: remote.fraction,
                                     fontSize: font, context: exact ? remote.locator.text : nil)
                let fresh = copy.makeView()
                defer { copy.close() }
                fresh.frame = CGRect(x: 0, y: 0, width: w, height: h)
                try await wait(fresh, for: "windowLoaded")
                let visible = try await fresh.evaluateJavaScript(
                    "[...main.querySelectorAll('p')].findIndex(p=>p.getBoundingClientRect().bottom>12)+1")
                let n = try XCTUnwrap(visible as? Int)
                if exact {
                    XCTAssertEqual(n, 205)
                } else {
                    fallback.append(n)
                }
            }
        }
        print("R3 ratio-only visible paragraphs", fallback)
        XCTAssertEqual(fallback.first, 205)
        XCTAssertTrue(fallback.contains { $0 != 205 })
    }
}

extension ChapterWindowTests {
    func testPartlyVisibleNextChapterKeepsDistinctTextAnchors() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        func sample(_ n: Int) -> Chapter {
            let html = (0..<42).map { "<p>Chapter \(n) line \($0)</p>" }.joined()
            return Chapter(chapter: n, html: html, href: "ch\(n)")
        }
        let host = ReaderWeb(bookID: "b", chapter: sample(1), fraction: 0, fontSize: 18)
        host.neighbor = { n in
            guard n == 2 else { throw Failure.offline }
            return sample(2)
        }
        let view = host.makeView()
        defer { host.close() }
        try await wait(view, for: "windowLoaded && document.querySelectorAll('main').length===2")
        let height = try await view.evaluateJavaScript("main.offsetHeight")
        XCTAssertEqual(height as? Int, 2095)
        var ratios = [Double]()
        var anchors = [Int]()
        for distance in [1300, 1700, 2000] {
            let moved = expectation(description: "actual scroll")
            var observed: Double?
            host.onScroll = { ratio in
                if observed == nil { moved.fulfill() }
                observed = ratio
            }
            _ = try await view.evaluateJavaScript("scrollTo(0,\(distance))")
            await fulfillment(of: [moved], timeout: 4)
            XCTAssertEqual(host.currentChapter, 1)
            let ratio = try XCTUnwrap(observed)
            ratios.append(ratio)
            let offset = try XCTUnwrap(host.offset)
            anchors.append(offset)
            XCTAssertLessThan(ratio, 1)
            let reference = try XCTUnwrap(LocatorText.capture(host.content, offset: offset))
            let encoded = try JSONEncoder().encode(reference)
            let decoded = try JSONDecoder().decode(LocatorText.self, from: encoded)
            for (font, width, height, exact) in [(18.0, 390.0, 844.0, false),
                                                 (30.0, 390.0, 844.0, true),
                                                 (18.0, 844.0, 390.0, true)] {
                let fresh = ReaderWeb(bookID: "new", chapter: sample(1), fraction: ratio,
                                      fontSize: font, context: exact ? decoded : nil, chapterCount: 2)
                fresh.neighbor = { _ in sample(2) }
                var incidentalWrites = 0
                fresh.onScroll = { _ in incidentalWrites += 1 }
                let copy = fresh.makeView()
                defer { fresh.close() }
                copy.frame = CGRect(x: 0, y: 0, width: width, height: height)
                try await wait(copy, for: "document.querySelectorAll('main').length===2 && pendingLanding===null")
                let restored = try await copy.evaluateJavaScript("capture()")
                let actual = try XCTUnwrap(restored as? Int)
                let first = (host.content as NSString).lineRange(for: NSRange(location: offset, length: 0))
                XCTAssertTrue(NSLocationInRange(actual, first))
                if !exact {
                    let y = try await copy.evaluateJavaScript("scrollY")
                    XCTAssertEqual(try XCTUnwrap(y as? Double), Double(distance), accuracy: 1)
                }
                XCTAssertEqual(incidentalWrites, 0)
            }
            print("Transition", distance, ratio, offset)
        }
        XCTAssertEqual(Set(ratios).count, 3)
        XCTAssertEqual(Set(anchors).count, 3)
    }
}

extension ChapterWindowTests {
    func testLateNeighborDoesNotReplaceUserScrollAndShortChapterStaysFinite() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        let book = chapter(1)
        let host = ReaderWeb(bookID: "a", chapter: book, fraction: 0.8, fontSize: 18, chapterCount: 2)
        let view = host.makeView()
        defer { host.close() }
        try await wait(view, for: "windowLoaded")
        _ = try await view.evaluateJavaScript("scrollTo(0,300)")
        try await wait(view, for: "pendingLanding===null")
        host.neighbor = { [self] _ in chapter(2) }
        host.warmWindow()
        try await wait(view, for: "document.querySelectorAll('main').length===2")
        let y = try await view.evaluateJavaScript("scrollY")
        XCTAssertEqual(try XCTUnwrap(y as? Double), 300, accuracy: 1)
        let single = Chapter(chapter: 1, html: "<p>One</p>", href: "one")
        let short = ReaderWeb(bookID: "b", chapter: single, fraction: 0, fontSize: 18, chapterCount: 2)
        short.neighbor = { _ in Chapter(chapter: 2, html: "<p>Two</p>", href: "two") }
        let brief = short.makeView()
        defer { short.close() }
        try await wait(brief, for: "document.querySelectorAll('main').length===2")
        let zero = try await brief.evaluateJavaScript("localRatio()")
        XCTAssertEqual(zero as? Double, 0)
        XCTAssertEqual(short.currentChapter, 1)
    }
}
