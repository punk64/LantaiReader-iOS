import Foundation
import PDFKit
import XCTest

#if UI_FIXTURES
    import zlib

    private extension Data {
        var bookCRC: Int {
            withUnsafeBytes { buffer in
                Int(crc32(0, buffer.bindMemory(to: Bytef.self).baseAddress, uInt(count)))
            }
        }
    }
#elseif SWIFT_PACKAGE
    @testable import LantaiCore
#else
    @testable import Lantai
#endif

func little(_ value: Int, _ count: Int = 2) -> Data {
    Data((0..<count).map { UInt8(truncatingIfNeeded: value >> ($0 * 8)) })
}

enum Samples {
    static let pixel = Data(
        base64Encoded:
            "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGNgYGD4DwABBAEAX+XDSwAAAABJRU5ErkJggg=="
    )!
    static let pages = [("10.png", pixel), ("2.png", pixel)]
    static func zip(_ entries: [(String, Data)], compressed: Bool = false) -> Data {
        var body = Data()
        var index = Data()
        for (name, data) in entries {
            let file = Data(name.utf8)
            var packed = data
            if compressed {
                packed = Data([1]) + little(data.count) + little(~data.count) + data
            }
            var fields = little(20) + little(0) + little(compressed ? 8 : 0) + little(0, 4)
            fields += little(data.bookCRC, 4) + little(packed.count, 4) + little(data.count, 4)
            fields += little(file.count) + little(0)
            index += Data([80, 75, 1, 2]) + little(20) + fields
            index += Data(count: 10) + little(body.count, 4) + file
            body += Data([80, 75, 3, 4]) + fields + file + packed
        }
        var end = Data([80, 75, 5, 6]) + little(0, 4) + little(entries.count) + little(entries.count)
        end += little(index.count, 4) + little(body.count, 4) + little(0)
        return body + index + end
    }

    static func rar() -> Data {
        func block(_ type: UInt8, _ flags: Int, _ payload: Data) -> Data {
            let bytes = Data([type]) + little(flags) + little(payload.count + 7) + payload
            return little(bytes.bookCRC) + bytes
        }
        var result = Data([82, 97, 114, 33, 26, 7, 0]) + block(0x73, 0, Data(count: 6))
        for (name, data) in pages {
            var file = little(data.count, 4) + little(data.count, 4) + Data([3]) + little(data.bookCRC, 4)
            file +=
                Data([0, 0, 0, 0, 20, 48]) + little(name.utf8.count) + little(33188, 4) + Data(name.utf8)
            result += block(0x74, 0x8000, file) + data
        }
        return result + block(0x7b, 0, Data())
    }

    static func seven() -> Data {
        let size = UInt8(pixel.count)
        var header = Data([
            1, 4, 6, 0, 2, 9, size, size, 0, 7, 11, 2, 0, 1, 1, 0, 1, 1, 0, 12, size, size, 10, 1,
        ])
        header += little(pixel.bookCRC, 4) + little(pixel.bookCRC, 4)
        let names = "10.png\02.png\0".data(using: .utf16LittleEndian)!
        header += Data([0, 8, 0, 0, 5, 2, 17, UInt8(names.count + 1), 0]) + names + Data([0, 0])
        let start = little(pixel.count * 2, 8) + little(header.count, 8) + little(header.bookCRC, 4)
        var result = Data([55, 122, 188, 175, 39, 28, 0, 4]) + little(start.bookCRC, 4) + start
        result += pixel + pixel + header
        return result
    }

    static var epub: Data { publication(kobo: false) }

    static func publication(kobo: Bool, css: String = ".sample {color:green}",
                            resources: [(String, Data)] = []) -> Data {
        let xml = """
            <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
            <rootfiles><rootfile full-path="O/book.opf" media-type="application/oebps-package+xml"/></rootfiles>
            </container>
            """
        let opf = """
            <package xmlns="http://www.idpf.org/2007/opf" version="3.0" unique-identifier="id">
            <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:identifier id="id">urn:uuid:4c55c1c2-f66b-4ac9-8588-007e4c4fe98c</dc:identifier>
            <dc:title>合成样书</dc:title><dc:language>zh</dc:language>
            <meta property="dcterms:modified">2026-01-01T00:00:00Z</meta></metadata>
            <manifest><item id="one" href="first.xhtml" media-type="application/xhtml+xml"/>
            <item id="two" href="second.xhtml" media-type="application/xhtml+xml"/>
            <item id="nav" href="nav.xhtml" properties="nav" media-type="application/xhtml+xml"/>
            <item id="css" href="style.css" media-type="text/css"/>
            <item id="img" href="p.png" media-type="image/png" properties="cover-image"/></manifest>
            <spine><itemref idref="two"/><itemref idref="one"/></spine></package>
            """
        func xhtml(_ body: String) -> Data {
            Data("""
                <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
                <head><title>样书</title><link href="style.css" rel="stylesheet"/></head>
                <body>\(body)</body></html>
                """.utf8)
        }
        let nav = """
            <nav epub:type="toc"><ol><li><a href="second.xhtml">开篇</a></li>
            <li><a href="first.xhtml">尾声</a></li></ol></nav>
            """
        let text = kobo ? "<span class='koboSpan' id='kobo.1.1'>第二章</span>" : "第二章"
        let html = "<p class='sample'>" + text + "</p><img src='p.png' alt='合成插图'/>"
        return zip([
            ("mimetype", Data("application/epub+zip".utf8)), ("META-INF/container.xml", Data(xml.utf8)),
            ("O/book.opf", Data(opf.utf8)), ("O/style.css", Data(css.utf8)),
            ("O/p.png", pixel), ("O/first.xhtml", xhtml("<p>第一章</p>")),
            ("O/second.xhtml", xhtml(html)), ("O/nav.xhtml", xhtml(nav))
        ] + resources)
    }

    static func pdf() throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 200, height: 100)
        let consumer = try XCTUnwrap(CGDataConsumer(data: data))
        let context = try XCTUnwrap(CGContext(consumer: consumer, mediaBox: &box, nil))
        for gray in [0.0, 0.5] {
            context.beginPDFPage(nil)
            context.setFillColor(gray: gray, alpha: 1)
            context.fill(box)
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }
}

/// Only numbered lines in the synthetic third chapter can qualify as visible anchors.
struct StableParagraph {
    private var candidate: String?
    private var first: TimeInterval = 0
    private var observations = 0
    private(set) var confirmed: String?

    static func number(_ marker: String) -> Int? {
        let tokens = marker.split(separator: " ")
        guard tokens.count == 6, tokens[0] == "标记", tokens[1] == "3", tokens[2] == "·",
            tokens[3] == "段", tokens[5] == "正文", let n = Int(tokens[4]), (1...120).contains(n)
        else { return nil }
        return n
    }

    mutating func observe(_ value: String?, after previous: String?, at time: TimeInterval) -> Bool {
        guard let value, let index = Self.number(value),
            previous == nil || index > (previous.flatMap(Self.number) ?? Int.max)
        else {
            candidate = nil
            confirmed = nil
            observations = 0
            return false
        }
        if value != candidate || time < first {
            candidate = value
            first = time
            observations = 1
            confirmed = nil
            return false
        }
        observations += 1
        guard observations >= 3, time - first >= 0.8 else { return false }
        confirmed = value
        return true
    }
}
