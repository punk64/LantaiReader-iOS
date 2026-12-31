import WebKit
import XCTest

#if SWIFT_PACKAGE
    @testable import LantaiCore
#else
    @testable import Lantai
#endif

final class PlatformTests: XCTestCase {
    func testParagraphsAndSelection() throws {
        let text = "One. Two.\n😀 Three.\nFour."
        let range = (text as NSString).range(of: "😀 Three")
        var queue = try XCTUnwrap(Narration(text, offset: range.location))
        XCTAssertTrue(queue.sentence.contains("Three"))
        XCTAssertEqual(queue.paragraph(-1), 0)
        let target = try XCTUnwrap(queue.paragraph(1))
        XCTAssertTrue(queue.seek(target))
        XCTAssertEqual(queue.sentence, "Four.")
        XCTAssertFalse(queue.seek(target + 1))
        XCTAssertNil(queue.paragraph(1))
        let selected = try XCTUnwrap(Narration(text, selection: range))
        XCTAssertEqual(selected.sentence, "😀 Three")
        XCTAssertEqual(selected.ranges, [range])
        XCTAssertNil(Narration(text, selection: NSRange(location: 999, length: 1)))
        XCTAssertNil(Narration("  \n  "))
    }
}

extension PlatformTests {
    @MainActor
    func testProfilesMigrationAndIsolation() async throws {
        func ticket(_ path: String, _ id: String) throws -> Ticket {
            Ticket(
                base: try Session.normalized("https://books.invalid:8443/" + path),
                user: Identity(id: id, roles: []), cookies: [:], device: "fixture")
        }
        let a = try ticket("s", "A")
        let b = try ticket("s", "B")
        let c = try ticket("t", "A")
        var profiles = try Profiles.decode(JSONEncoder().encode(a))
        XCTAssertEqual(profiles.current?.scope, a.scope)
        profiles.save(b)
        profiles.save(c)
        profiles.save(c)
        XCTAssertEqual(profiles.tickets.count, 3)
        profiles.detach()
        XCTAssertNil(profiles.current)
        profiles.save(b)
        profiles.remove(a.scope)
        let loaded = try Profiles.decode(JSONEncoder().encode(profiles))
        XCTAssertEqual(loaded.current?.scope, b.scope)
        XCTAssertEqual(loaded.tickets.map(\.scope), [b.scope, c.scope])
    }

    func testDiscoveryBoundary() throws {
        XCTAssertEqual(
            try Discovery.address(host: "books.local.", port: 8443), "https://books.local:8443/")
        for host in ["books.invalid", "bad@books.local", "bad/path.local", "a..local"] {
            XCTAssertThrowsError(try Discovery.address(host: host, port: 443))
        }
        XCTAssertThrowsError(try Discovery.address(host: nil, port: 0))
    }

    func testRelease() throws {
        let source = try ReleaseInfo.source("https://books.invalid/releases/ios.json")
        let info = ReleaseInfo(version: "1.10.0", url: source.deletingLastPathComponent())
        XCTAssertTrue(try info.newer(than: "1.9.0", source: source))
        XCTAssertFalse(try info.newer(than: "1.10.0", source: source))
        XCTAssertThrowsError(try info.newer(than: "bad", source: source))
        XCTAssertThrowsError(try ReleaseInfo.source("http://books.invalid"))
        XCTAssertThrowsError(try ReleaseInfo.source("https://user@books.invalid"))
        XCTAssertThrowsError(
            try info.newer(than: "1.9.0", source: ReleaseInfo.source("https://other.invalid")))
    }
}

#if os(macOS)
    import AppKit
#endif
extension PlatformTests {
    @MainActor
    func testSearchUsesReaderDOM() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        let chapter = Chapter(
            chapter: 2, html: "<script>ignore</script><p>ab<b>c</b>&amp;d</p>", href: "ch2")
        let text = try await ReaderWeb.searchableText(chapter)
        XCTAssertTrue(text.contains("abc&d"))
        XCTAssertFalse(text.contains("ignore"))
    }
}

extension PlatformTests {
    @MainActor
    func testAuditHeadAndBody() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        let local = try LocalDocument(Samples.epub, format: "epub")
        let text = try await ReaderWeb.searchableText(local.chapter(1))
        XCTAssertFalse(text.contains("样书"))
        XCTAssertTrue(text.contains("第二章"))
        let online = Chapter(
            chapter: 1,
            html: "<html><head><title>Title</title></head><body><h1>Title</h1><p>Body</p></body></html>",
            href: "ch")
        let output = try await ReaderWeb.searchableText(online)
        XCTAssertEqual(output, "Title\nBody\n")
        XCTAssertEqual(Narration(output)?.range.location, 0)
    }

    @MainActor
    func testAuditColumnsWithoutTaps() async throws {
        #if os(macOS)
            _ = NSApplication.shared
        #endif
        let lines = (1...200).map { "段落\($0)内容" }.joined(separator: "\n")
        let doc = try LocalDocument(Data(lines.utf8), format: "txt")
        for count in [1, 2] {
            let host = ReaderWeb(
                bookID: "local", chapter: try doc.chapter(1), fraction: 0, fontSize: 18,
                layout: TextLayout(taps: false, columns: count))
            let ready = expectation(description: "reader")
            host.onText = { _ in ready.fulfill() }
            let view = host.makeView()
            defer { host.close() }
            await fulfillment(of: [ready], timeout: 8)
            let ok = try await view.evaluateJavaScript(
                """
                (()=>{
                    document.body.dispatchEvent(new MouseEvent('click',{clientX:innerWidth-10,bubbles:true}));
                    if(distance()!==0 || height()<main.clientWidth) return false;
                    getSelection().addRange(textRange(0,2));
                    if(stepColumn(1)) return false;
                    getSelection().removeAllRanges();
                    let steps=0;
                    while(stepColumn(1)) if(++steps>200) return false;
                    return steps>1 && Math.abs(distance()-height())<1 && stepColumn(-1);
                })()
                """)
            XCTAssertEqual(ok as? Bool, true)
            let found = try await host.find("段落155")
            XCTAssertTrue(found)
        }
    }

    func testAuditFolder() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for file in ["a.txt", "b.txt"] {
            try Data("第一章\n相同内容".utf8).write(to: root.appendingPathComponent(file))
        }
        var index = DeviceIndex()
        let scan = try DeviceScan.scan(root)
        index.merge(scan)
        XCTAssertEqual(index.books.count, 1)
        index.books[0].position.page = 2
        let id = scan.source.id
        let item = index.books[0]
        let primary = try XCTUnwrap(item.locations[id])
        let second = try XCTUnwrap(item.alternatives?[id]?.first)
        try FileManager.default.removeItem(at: root.appendingPathComponent(primary))
        XCTAssertNoThrow(try DeviceScan.open(item, sources: index.sources))
        try FileManager.default.removeItem(at: root.appendingPathComponent(second))
        try Data([0]).write(to: root.appendingPathComponent("bad.pdf"))
        let partial = try DeviceScan.scan(root, replacing: scan.source)
        XCTAssertEqual(partial.errors.count, 1)
        XCTAssertFalse(partial.source.unavailable)
        index.merge(partial)
        XCTAssertTrue(index.books[0].missing)
        XCTAssertEqual(index.books[0].position.page, 2)
    }

    func testAuditSpreadRetryAndVolumeOrder() throws {
        let layout = ComicLayout(mode: 1)
        XCTAssertEqual(layout.turn(2, 1, count: 3), 3)
        XCTAssertEqual(layout.turn(3, 1, count: 3), 3)
        XCTAssertEqual(layout.first(3), 2)
        XCTAssertEqual(layout.turn(3, -1, count: 3), 1)
        let bytes = Samples.zip([Samples.pages[1], ("3.png", Data([1, 2, 3]))])
        let doc = try LocalDocument(bytes, format: "cbz")
        XCTAssertNoThrow(try doc.page(1))
        for _ in 0..<2 { XCTAssertThrowsError(try doc.page(2)) }
        let a = Card(id: "a", title: "A", profile: "TXT", page: 2, readDate: "2025", volumeNumber: 1)
        let b = Card(id: "b", title: "B", profile: "TXT", page: 3, readDate: "2026", volumeNumber: 2)
        XCTAssertEqual(Card.resume([b, a])?.id, "a")
    }
}

extension PlatformTests {
    func testLanguagesAndPlaceholders() throws {
        let english = Locale(identifier: "en")
        XCTAssertEqual(
            AppWords.format("# books · # pages", [1, 2], locale: english), "1 book · 2 pages")
        XCTAssertEqual(AppWords.format("# · # volumes", ["A#B", 1], locale: english), "A#B · 1 volume")
        XCTAssertEqual(
            AppWords.format("#冊 · #ページ", [1, 2], locale: Locale(identifier: "ja")), "1冊 · 2ページ")
    }
}

extension PlatformTests {
    func testProsodySettings() throws {
        var options = Prosody()
        XCTAssertEqual(options.adjusted("Why?"), options)
        options.automatic = true
        XCTAssertGreaterThan(options.adjusted("为什么？").pitch, options.pitch)
        XCTAssertGreaterThan(options.adjusted("続く…").gap, options.gap)
        options.pitch = 2
        options.gap = 1.2
        XCTAssertEqual(options.adjusted("Stop!").pitch, 2)
        XCTAssertEqual(options.adjusted("Stop!").gap, 1.2)
        XCTAssertEqual(
            try JSONDecoder().decode(Prosody.self, from: JSONEncoder().encode(options)), options)
    }
}

extension PlatformTests {
    func testContentsModesAndRefresh() {
        var toc = ContentsPage()
        toc.load(text: false, count: 53)
        XCTAssertTrue(toc.grid)
        toc.page = 1
        XCTAssertEqual(toc.numbers(count: 53, reverse: false), [51, 52, 53])
        XCTAssertEqual(toc.numbers(count: 53, reverse: true), [3, 2, 1])
        toc.toggle()
        XCTAssertEqual(toc.page, 0)
        XCTAssertEqual(toc.size, 10)
        toc.resize(7)
        toc.page = 5
        toc.load(text: false, count: 8)
        XCTAssertEqual(toc.numbers(count: 8, reverse: false), [8])
        toc.toggle()
        XCTAssertEqual(toc.size, 50)
        toc.resize(0)
        XCTAssertEqual(toc.size, 1)
        toc.toggle()
        XCTAssertEqual(toc.size, 7)
        toc.resize(900)
        XCTAssertEqual(toc.size, 500)
        XCTAssertEqual(toc.numbers(count: 0, reverse: false), [])
    }
}

extension PlatformTests {
    func testPublicationMetadataAndLegacyCard() throws {
        let raw = #"{"id":"one","media":{"pagesCount":2,"mediaProfile":"PDF"},"metadata":{"title":"Fixture","number":"01","publisher":"Press","releaseDate":"2026-01-02","tags":["Blue"],"genres":[]}}"#
        let card = try JSONDecoder().decode(Detail.self, from: Data(raw.utf8)).card
        XCTAssertEqual(card.publication?.publisher, "Press")
        XCTAssertEqual(card.publication?.number, "01")
        let saved = try JSONEncoder().encode(card)
        XCTAssertEqual(try JSONDecoder().decode(Card.self, from: saved).publication?.tags, ["Blue"])
        let legacy = Data(#"{"id":"one","title":"Fixture","profile":"PDF"}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(Card.self, from: legacy).publication)
    }
}

extension PlatformTests {
    func testSeriesTotalsNeverSubstitutePageCounts() throws {
        func series(_ totals: String) throws -> BookSeries {
            let row = #"{"id":"fixture","metadata":{"title":"Test","summary":""},"booksCount":65"# + totals + "}"
            return try JSONDecoder().decode(BookSeries.self, from: Data(row.utf8))
        }
        let valid = try series(#","booksReadCount":34,"booksInProgressCount":1,"booksUnreadCount":30"#)
        XCTAssertEqual(valid.counts?.read, 34)
        XCTAssertEqual(valid.counts?.active, 1)
        XCTAssertNil(try series("").counts)
        XCTAssertNil(try series(#","booksReadCount":66,"booksInProgressCount":1,"booksUnreadCount":0"#).counts)
        XCTAssertNil(try series(#","booksReadCount":3,"booksInProgressCount":1,"booksUnreadCount":3"#).counts)
    }
}

extension PlatformTests {
    func testStyleAndPunctuationPlanDoesNotLoseText() throws {
        let legacy = Data(#"{"rate":1,"pitch":1,"gap":0.2,"automatic":false,"emphasis":0.5,"voice":""}"#.utf8)
        var settings = try JSONDecoder().decode(Prosody.self, from: legacy)
        XCTAssertNil(settings.style)
        let sample = "慢慢，走😀、看；听……再见。"
        XCTAssertEqual(settings.phrases(sample).count, 1)
        XCTAssertEqual(settings.innerPause(after: "慢慢，"), 0)
        settings.automatic = true
        let pieces = settings.phrases(sample).map { (sample as NSString).substring(with: $0) }
        XCTAssertEqual(pieces.count, 4)
        XCTAssertEqual(pieces.joined(), sample)
        XCTAssertGreaterThan(settings.innerPause(after: pieces[0]), 0)
        let pitch = settings.adjusted("慢慢走").pitch
        settings.emphasis = 0
        XCTAssertLessThan(settings.adjusted("慢慢走").pitch, pitch)
        settings.automatic = false
        settings.style = .lively
        let brisk = settings.adjusted("hello")
        settings.style = .calm
        let calm = settings.adjusted("hello")
        XCTAssertLessThan(calm.rate, brisk.rate)
        XCTAssertLessThan(calm.pitch, brisk.pitch)
        settings.style = .story
        XCTAssertGreaterThan(settings.adjusted("hello").gap, calm.gap)
        XCTAssertEqual(try JSONDecoder().decode(Prosody.self, from: JSONEncoder().encode(settings)), settings)
    }
}

extension PlatformTests {
    func testGuidePanelSequenceAndEndGuards() {
        XCTAssertEqual(GuideSequence.text.count, 27)
        XCTAssertEqual(GuideSequence.comic.count, 19)
        for text in [true, false] {
            let steps = text ? GuideSequence.text : GuideSequence.comic
            XCTAssertEqual(Set(steps).count, steps.count)
            XCTAssertNil(GuideSequence.current(text: text, index: -1, visible: true))
            XCTAssertNil(GuideSequence.current(text: text, index: steps.count, visible: true))
            for index in steps.indices {
                XCTAssertEqual(GuideSequence.current(text: text, index: index, visible: true), steps[index])
                XCTAssertNil(GuideSequence.current(text: text, index: index, visible: false))
            }
        }
        XCTAssertEqual(GuideSequence.text[9], .searchField)
        XCTAssertEqual(GuideSequence.comic[8], .strip)
        XCTAssertEqual(GuideSequence.comic.last, .hide)
    }
}
