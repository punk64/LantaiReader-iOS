import Foundation
import PDFKit
import XCTest

#if SWIFT_PACKAGE
    @testable import LantaiCore
#else
    @testable import Lantai
#endif

final class LocalTests: XCTestCase {
    func testArchivePages() throws {
        for (format, bytes) in [
            ("zip", Samples.zip(Samples.pages)), ("cbz", Samples.zip(Samples.pages, compressed: true)),
            ("rar", Samples.rar()), ("cbr", Samples.rar()), ("7z", Samples.seven()),
            ("cb7", Samples.seven()),
        ] {
            let book = try LocalDocument(bytes, format: format)
            XCTAssertEqual(book.titles, ["2.png", "10.png"])
            XCTAssertEqual(try book.page(1).width, 1)
            XCTAssertEqual(try book.page(2).height, 1)
            XCTAssertThrowsError(try book.page(3))
            XCTAssertThrowsError(try LocalDocument(Data(bytes.prefix(11)), format: format))
        }
    }

    func testLimitsAndDamage() throws {
        for name in ["../bad.png", "/bad.png", "C:\\bad.png"] {
            XCTAssertThrowsError(try BookArchive(Samples.zip([(name, Samples.pixel)]), format: "zip"))
        }
        var bytes = Samples.zip(Samples.pages)
        XCTAssertThrowsError(try BookArchive(bytes, format: "zip").read("2.png", limit: 1))
        bytes[40] ^= 1
        XCTAssertThrowsError(try LocalDocument(bytes, format: "zip").page(2))
        for ext in ["mobi", "azw3", "pdf", "txt", "epub", "cbz", "cbr", "cb7"] {
            XCTAssertThrowsError(try LocalDocument(Data([0, 0]), format: ext))
        }
    }

    func testTextSpineAndPDF() throws {
        for ext in ["epub", "kepub"] {
            let book = try LocalDocument(Samples.publication(kobo: ext == "kepub"), format: ext)
            XCTAssertEqual(book.labels, ["开篇", "尾声"])
            XCTAssertEqual(book.titles, ["O/second.xhtml", "O/first.xhtml"])
            XCTAssertTrue(try book.chapter(1).html.contains("data:image/png;base64,"))
            XCTAssertTrue(try book.chapter(2).html.contains("第一章"))
            XCTAssertEqual(try book.page(1).width, 1)
        }
        for encoding in [String.Encoding.utf8, .utf16] {
            let book = try LocalDocument(
                XCTUnwrap("第一章\n<abc>\n第二章\n更多".data(using: encoding)), format: "txt")
            XCTAssertEqual(book.titles, ["第一章", "第二章"])
            XCTAssertTrue(try book.chapter(1).html.contains("&lt;abc&gt;"))
        }
        let pdf = try LocalDocument(Samples.pdf(), format: "pdf")
        XCTAssertEqual(pdf.titles.count, 2)
        XCTAssertEqual(try pdf.page(2, pixels: 100).height, 50)
    }
}

extension LocalTests {
    #if os(macOS)
        func testNativeArchives() throws {
            let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .appendingPathComponent(".build/archive/fixtures")
            func load(_ file: String) throws -> Data {
                try Data(contentsOf: root.appendingPathComponent(file))
            }
            for (file, ext) in [("solid.cb7", "cb7"), ("legacy.cbr", "cbr")] {
                for _ in 0..<2 {
                    let document = try LocalDocument(load(file), format: ext)
                    XCTAssertEqual(document.titles.count, 2)
                    XCTAssertEqual(try document.page(1).width, 1)
                    XCTAssertEqual(try document.page(2).height, 1)
                    let archive = try BookArchive(load(file), format: ext)
                    XCTAssertEqual(try archive.read(document.titles[1]), try load("expected"))
                }
            }
            let compressed = try BookArchive(load("rar_compress_normal"), format: "rar")
            XCTAssertEqual(
                try compressed.names.map { try compressed.read($0).count }.sorted(), [20, 20111, 20111])
            let solid = try ArchiveStream(load("rar5_multiple_files_solid"))
            XCTAssertEqual(solid.items.count, 4)
            for item in solid.items {
                var expected = Data()
                for k in 1...1024 {
                    expected += little(max(0, k * k - 3 * k + 1 + item.index + 1), 4)
                }
                XCTAssertEqual(try solid.read(index: item.index), expected)
            }
            for name in [
                "bad", "split.001", "7zip_solid_zstd", "7zip_encryption", "7zip_encryption_header",
                "rar_multivolume.part0001", "rar5_multiarchive_solid.part01", "rar4_encrypted",
                "rar5_encrypted", "rar5_encrypted_filenames", "legacy-solid.cbr",
            ] {
                let bytes = try load(name)
                XCTAssertThrowsError(try ArchiveStream(bytes), name)
            }
        }
    #endif
}

extension LocalTests {
    @MainActor
    func testDeviceIndexReopenAndRescan() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("books/sub")
        let manager = FileManager.default
        try manager.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: root) }
        let folder = source.deletingLastPathComponent()
        let files: [(String, Data)] = [
            ("书.txt", Data("第一章\n甲\n第二章\n乙".utf8)), ("e.epub", Samples.epub),
            ("d.pdf", try Samples.pdf()), ("zip.cbz", Samples.zip(Samples.pages)),
            ("r.cbr", Samples.rar()), ("z.cb7", Samples.seven()), ("m.mobi", Data([1])),
            ("a.azw3", Data([2])), ("k.kepub", Samples.publication(kobo: true)),
            ("c.zip", Samples.zip(Samples.pages, compressed: true)),
        ]
        for (name, data) in files { try data.write(to: source.appendingPathComponent(name)) }
        try Samples.epub.write(to: source.appendingPathComponent("duplicate.epub"))
        let scan = try DeviceScan.scan(folder)
        XCTAssertTrue(scan.errors.isEmpty)
        let resolved = try DeviceScan.resolve(scan.source)
        for item in scan.books {
            let relative = try XCTUnwrap(item.locations[scan.source.id])
            XCTAssertEqual(relative, "sub/" + item.title)
            XCTAssertTrue(manager.fileExists(atPath: resolved.appendingPathComponent(relative).path))
        }
        var index = DeviceIndex()
        index.merge(scan)
        XCTAssertEqual(index.books.count, files.count)
        for i in index.books.indices {
            index.books[i].position = DevicePosition(page: 2, offset: 1, fraction: 0.2)
            index.books[i].bookmarks = [index.books[i].position]
        }
        let rootDB = root.appendingPathComponent("db")
        try Store(root: rootDB, scope: "device").put("index", index)
        let reopened = try Store(root: rootDB, scope: "device")
        index = try XCTUnwrap(reopened.get("index"))
        let cloud = try Store(root: rootDB, scope: "cloud")
        XCTAssertNil(try cloud.get("index") as DeviceIndex?)
        for item in index.books {
            if ["m.mobi", "a.azw3"].contains(item.title) {
                XCTAssertThrowsError(try DeviceScan.open(item, sources: index.sources))
                continue
            }
            let document = try DeviceScan.open(item, sources: index.sources)
            XCTAssertEqual(item.position, item.bookmarks.first)
            if document.text {
                XCTAssertFalse(try document.chapter(item.position.page).html.isEmpty)
            } else {
                XCTAssertNotNil(item.cover)
                XCTAssertGreaterThan(try document.page(item.position.page).width, 0)
            }
        }
        let original = try XCTUnwrap(index.books.first { $0.title == "书.txt" })
        let file = source.appendingPathComponent(original.title)
        try Data("不同内容".utf8).write(to: file)
        XCTAssertThrowsError(try DeviceScan.open(original, sources: index.sources))
        index.merge(try DeviceScan.scan(folder, replacing: scan.source))
        XCTAssertTrue(try XCTUnwrap(index.books.first { $0.id == original.id }).missing)
        try files[0].1.write(to: file)
        try Data([0]).write(to: source.appendingPathComponent("bad.cbz"))
        index.merge(try DeviceScan.scan(folder, replacing: scan.source))
        XCTAssertEqual(index.books.first { $0.id == original.id }?.position.page, 2)
        XCTAssertFalse(index.books.contains { $0.title == "bad.cbz" })
        var invalid = scan.source
        invalid.bookmark = Data([0])
        XCTAssertThrowsError(try DeviceScan.open(original, sources: [invalid]))
        index.merge(try DeviceScan.scan(folder, replacing: invalid))
        XCTAssertEqual(try DeviceScan.open(original, sources: index.sources).titles.count, 2)
        XCTAssertEqual(try Data(contentsOf: file), files[0].1)
    }

    func testComicModesAndCrop() throws {
        for mode in 0...3 {
            let preferences = ComicLayout(mode: mode, reverse: true, crop: true, color: true)
            let stored = try JSONDecoder().decode(ComicLayout.self, from: JSONEncoder().encode(preferences))
            XCTAssertEqual(stored, preferences)
            XCTAssertEqual(stored.turn(1, 1, count: 5), 2)
            XCTAssertEqual(stored.turn(2, 1, count: 5), mode == 1 ? 4 : 3)
            XCTAssertEqual(stored.first(5), mode == 1 ? 4 : 5)
        }
        let bitmap = try XCTUnwrap(
            CGContext(
                data: nil, width: 100, height: 100, bitsPerComponent: 8,
                bytesPerRow: 100, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue))
        bitmap.setFillColor(gray: 1, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 100, height: 100))
        bitmap.setFillColor(gray: 0, alpha: 1)
        bitmap.fill(CGRect(x: 20, y: 25, width: 60, height: 50))
        let trimmed = ComicLayout(crop: true).trimmed(try XCTUnwrap(bitmap.makeImage()))
        XCTAssertEqual(trimmed.width, 60)
        XCTAssertEqual(trimmed.height, 50)
    }
}

extension LocalTests {
    func testLocalCancellationAndLinkScope() async throws {
        let canceled = Task {
            while !Task.isCancelled { await Task.yield() }
            return try LocalDocument(Samples.rar(), format: "rar")
        }
        canceled.cancel()
        do {
            _ = try await canceled.value
            XCTFail()
        } catch { XCTAssertTrue(error is CancellationError) }
        let pages = ["O/A/one.xhtml", "O/B/two.xhtml"]
        XCTAssertEqual(ChapterLink.target("../B/two.xhtml#p", current: pages[0], entries: pages), 2)
        for name in ["https://invalid.example", "file:///private", "../../../B/two.xhtml", "//B/two.xhtml"] {
            XCTAssertNil(ChapterLink.target(name, current: pages[0], entries: pages))
        }
    }
}

extension LocalTests {
    @MainActor
    func testRollbackBeforeIndexCommitAndReopen() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let store = try Store(root: root, scope: "device")
        let key = "position/fixture"
        let original = DevicePosition(page: 2, offset: 18, fraction: 0.25)
        try store.put(key, original)
        XCTAssertThrowsError(try store.transaction {
            try store.put(key, DevicePosition())
            try store.put("index", Double.nan)
        })
        let reopened = try Store(root: root, scope: "device")
        XCTAssertEqual(try reopened.get(key), original)
        try reopened.transaction {
            try reopened.put(key, DevicePosition())
            try reopened.put("index", DeviceIndex())
        }
        XCTAssertEqual(try store.get(key), DevicePosition())
        XCTAssertNotNil(try store.get("index") as DeviceIndex?)
    }
}

extension LocalTests {
    func testComicSwipeBoundariesAndCancellation() {
        func swipe(_ dx: CGFloat, _ dy: CGFloat = 0, page: Int = 2, mode: Int = 3,
                   reversed: Bool = false, zoomed: Bool = false, end: Bool = true)
            -> (offset: CGFloat, target: Int) {
            ComicLayout(mode: mode, reverse: reversed).swipe(
                page: page, count: 3, translation: CGSize(width: dx, height: dy),
                width: 390, zoomed: zoomed, released: end)
        }
        XCTAssertEqual(swipe(-120, end: false).offset, -120)
        XCTAssertEqual(swipe(-120, end: false).target, 2)
        XCTAssertEqual(swipe(-20).target, 2)
        XCTAssertEqual(swipe(-120).target, 3)
        XCTAssertEqual(swipe(-120, reversed: true).target, 1)
        XCTAssertEqual(swipe(-120, 160).target, 2)
        XCTAssertEqual(swipe(-120, zoomed: true).target, 2)
        XCTAssertEqual(swipe(-120, mode: 0).target, 2)
        XCTAssertEqual(swipe(-120, page: 3).target, 3)
        XCTAssertEqual(swipe(100, page: 1, end: false).offset, 16)
    }
}

extension LocalTests {
    @MainActor
    func testSpeechBookmarkReopenChangeAndRemoval() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let text = "😀 first. Second."
        let start = (text as NSString).range(of: "Second").location
        let point = SpeechBookmark(chapter: 2, text: text, offset: start)
        let key = "voice/fixture"
        try Store(root: root, scope: "first").put(key, point)
        let other = try Store(root: root, scope: "other")
        XCTAssertNil(try other.get(key) as SpeechBookmark?)
        let reopened = try Store(root: root, scope: "first")
        let saved: SpeechBookmark = try XCTUnwrap(reopened.get(key))
        XCTAssertEqual(saved.verifiedOffset(in: text, chapter: 2), start)
        XCTAssertNil(saved.verifiedOffset(in: text + "!", chapter: 2))
        XCTAssertNil(saved.verifiedOffset(in: text, chapter: 3))
        var invalid = saved
        invalid.offset = 1
        XCTAssertNil(invalid.verifiedOffset(in: text, chapter: 2))
        try reopened.removeValue(key)
        XCTAssertNil(try reopened.get(key) as SpeechBookmark?)
    }
}

extension LocalTests {
    func testBookmarkOnlyChangesAfterSuccessfulCommit() throws {
        var item = DeviceBook(id: "local", locations: [:], title: "Local")
        var attempts = 0
        XCTAssertThrowsError(try item.togglingBookmark { _ in
            attempts += 1
            throw Failure.storage
        })
        XCTAssertTrue(item.bookmarks.isEmpty)
        XCTAssertEqual(attempts, 1)
        item = try item.togglingBookmark { saved in
            attempts += 1
            XCTAssertEqual(saved.bookmarks, [saved.position])
        }
        XCTAssertEqual(item.bookmarks.count, 1)
        XCTAssertThrowsError(try item.togglingBookmark { _ in throw Failure.storage })
        XCTAssertEqual(item.bookmarks.count, 1)
        item = try item.togglingBookmark { _ in attempts += 1 }
        XCTAssertTrue(item.bookmarks.isEmpty)
        XCTAssertEqual(attempts, 3)
    }

    func testReaderBackDismissesOneLayer() {
        XCTAssertEqual(ReaderBack.next(guide: true, panel: true, selection: true, speech: true, tools: true), .guide)
        XCTAssertEqual(ReaderBack.next(guide: false, panel: true, selection: true, speech: true, tools: true), .panel)
        XCTAssertEqual(ReaderBack.next(guide: false, panel: false, selection: true, speech: true, tools: true), .selection)
        XCTAssertEqual(ReaderBack.next(guide: false, panel: false, selection: false, speech: true, tools: true), .speech)
        XCTAssertEqual(ReaderBack.next(guide: false, panel: false, selection: false, speech: false, tools: true), .tools)
        XCTAssertEqual(ReaderBack.next(guide: false, panel: false, selection: false, speech: false, tools: false), .exit)
    }
}

extension LocalTests {
    func testMomentaryComicZoomKeepsTouchCenter() {
        for size in [CGSize(width: 390, height: 844), CGSize(width: 844, height: 390)] {
            let touch = CGPoint(x: 83, y: 102)
            let rect = ComicLayout.zoomRect(at: touch, viewport: size, scale: 1.5)
            XCTAssertEqual(rect.midX, touch.x, accuracy: 0.01)
            XCTAssertEqual(rect.midY, touch.y, accuracy: 0.01)
            XCTAssertEqual(rect.width * 1.5, size.width, accuracy: 0.01)
            XCTAssertEqual(rect.height * 1.5, size.height, accuracy: 0.01)
            XCTAssertEqual(ComicLayout.zoomRect(at: touch, viewport: size, scale: 1), .zero)
        }
    }
}

extension LocalTests {
    func testVisibleParagraphRequiresStableNumberAndActualMotion() {
        let first = "标记 3 · 段 1 正文"
        let middle = "标记 3 · 段 6 正文"
        let final = "标记 3 · 段 15 正文"
        var tracker = StableParagraph()
        for i in 0...4 {
            XCTAssertFalse(tracker.observe(first, after: first, at: Double(i)))
        }
        XCTAssertNil(tracker.confirmed)
        for invalid in ["第3章", "标记 2 · 段 9 正文", "标记 3 · 段 200 正文", ""] {
            XCTAssertFalse(tracker.observe(invalid, after: nil, at: 5))
        }
        XCTAssertFalse(tracker.observe(middle, after: first, at: 5.1))
        XCTAssertFalse(tracker.observe(middle, after: first, at: 5.3))
        XCTAssertFalse(tracker.observe(final, after: first, at: 5.6))
        XCTAssertFalse(tracker.observe(final, after: first, at: 5.9))
        XCTAssertFalse(tracker.observe(nil, after: first, at: 6.0))
        XCTAssertFalse(tracker.observe(final, after: first, at: 6.1))
        XCTAssertFalse(tracker.observe(final, after: first, at: 6.6))
        XCTAssertTrue(tracker.observe(final, after: first, at: 7.1))
        XCTAssertEqual(tracker.confirmed, final)
    }
}

extension LocalTests {
    func testComicZoomClampsOnlyAtEdges() {
        let viewport = CGSize(width: 390, height: 720)
        let content = CGSize(width: 390, height: 450)
        for (x, left) in [(4, 0), (156, 26), (234, 104), (389, 130)] {
            let rect = ComicLayout.zoomRect(at: CGPoint(x: x, y: 201), viewport: viewport, scale: 1.5, content: content)
            XCTAssertEqual(rect.minX, CGFloat(left), accuracy: 0.01)
            XCTAssertLessThanOrEqual(rect.maxX, content.width)
            XCTAssertEqual(rect.midY, content.height / 2, accuracy: 0.01)
        }
        let bad = CGPoint(x: CGFloat.nan, y: 1)
        XCTAssertEqual(ComicLayout.zoomRect(at: bad, viewport: viewport, scale: 1.5, content: content), .zero)
    }
}

extension LocalTests {
    func testSelectionMenuClearanceAtBothEdges() {
        for height in [52.0, 94.0, 132.0] {
            let nearTop = SelectionBounds(top: 0.12, bottom: 0.17)
            let nearBottom = SelectionBounds(top: 0.8, bottom: 0.86)
            XCTAssertGreaterThanOrEqual(nearTop.center(in: 600, height: height, clearance: 76) - height / 2, 178)
            XCTAssertLessThanOrEqual(nearBottom.center(in: 600, height: height, clearance: 76) + height / 2, 404)
        }
    }
}
