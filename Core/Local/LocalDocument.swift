import Foundation
import ImageIO
import PDFKit

private final class PackageXML: NSObject, XMLParserDelegate {
    var root = ""
    var items: [String: String] = [:]
    var spine: [String] = []
    var cover: String?
    var navigation: String?
    var ncx: String?
    var links = [(String, String)]()
    private var href: String?
    private var label = ""
    private var collecting = false

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        if collecting && label.utf8.count < 512 { label += string }
    }

    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?) {
        if elementName == "a" || elementName == "text" { collecting = false }
        if elementName == "a" || elementName == "content" {
            let title = label.trimmingCharacters(in: .whitespacesAndNewlines)
            if let href, !title.isEmpty { links.append((href, title)) }
            href = nil
            label = ""
        }
    }

    func parse(_ data: Data) throws {
        guard let xml = String(data: data, encoding: .utf8),
            !xml.localizedCaseInsensitiveContains("<!ENTITY")
        else { throw ImportIssue.damaged }
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = self
        guard parser.parse() else { throw ImportIssue.damaged }
    }

    func parser(
        _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
        qualifiedName qName: String?, attributes attrs: [String: String]
    ) {
        switch elementName {
        case "a":
            href = attrs["href"]
            label = ""
            collecting = true
        case "text":
            collecting = true
            label = ""
        case "content": href = attrs["src"]
        case "rootfile" where root.isEmpty: root = attrs["full-path"] ?? ""
        case "item":
            if let id = attrs["id"], let path = attrs["href"] {
                items[id] = path
                if attrs["properties"]?.split(separator: " ").contains("nav") == true { navigation = path }
                if attrs["media-type"] == "application/x-dtbncx+xml" { ncx = path }
                if attrs["properties"]?.contains("cover-image") == true { cover = id }
            }
        case "meta" where attrs["name"] == "cover": cover = attrs["content"]
        case "itemref":
            if let id = attrs["idref"] { spine.append(id) }
        default: break
        }
    }
}

private struct Publication {
    let archive: BookArchive
    let paths: [String]
    let labels: [String]
    let cover: String?

    init(_ archive: BookArchive) throws {
        self.archive = archive
        guard !archive.names.contains("META-INF/encryption.xml") else { throw ImportIssue.encrypted }
        let container = PackageXML()
        try container.parse(archive.read("META-INF/container.xml", limit: 256 << 10))
        let package = PackageXML()
        try package.parse(archive.read(container.root, limit: 2 << 20))
        guard (1...10000).contains(package.spine.count) else { throw ImportIssue.damaged }
        paths = try package.spine.map { id in
            guard let path = package.items[id] else { throw ImportIssue.damaged }
            return try Self.resolve(path, from: container.root)
        }
        let available = Set(archive.names)
        guard paths.allSatisfy(available.contains) else { throw ImportIssue.damaged }
        var names: [String: String] = [:]
        for relative in [package.navigation, package.ncx].compactMap({ $0 }) {
            try Task.checkCancellation()
            let nav = PackageXML()
            guard let file = try? Self.resolve(relative, from: container.root),
                  let xml = try? archive.read(file, limit: 2 << 20), (try? nav.parse(xml)) != nil else { continue }
            for (href, title) in nav.links {
                if let path = try? Self.resolve(href, from: file), names[path] == nil { names[path] = title }
            }
        }
        labels = paths.map { names[$0] ?? ($0 as NSString).lastPathComponent }
        cover = try package.cover.flatMap { package.items[$0] }.map {
            try Self.resolve($0, from: container.root)
        }
    }

    static func resolve(_ link: String, from path: String) throws -> String {
        guard let target = String(link.prefix { $0 != "#" }).removingPercentEncoding,
            !target.hasPrefix("/"), !target.contains(":"), !target.contains("\\")
        else { throw ImportIssue.damaged }
        var parts = path.split(separator: "/").dropLast().map(String.init)
        for part in target.split(separator: "/") where part != "." {
            if part == ".." {
                guard parts.popLast() != nil else { throw ImportIssue.damaged }
            } else {
                parts.append(String(part))
            }
        }
        return parts.joined(separator: "/")
    }

    func chapter(_ path: String) throws -> String {
        var budget = 10 << 20
        func text(_ name: String) throws -> String {
            let bytes = try archive.read(name, limit: min(budget, 2 << 20))
            budget -= bytes.count
            guard let string = String(data: bytes, encoding: .utf8) else { throw ImportIssue.unsupported }
            return string
        }
        func embed(_ path: String) throws -> String {
            let types = [
                "jpg": "image/jpeg", "jpeg": "image/jpeg", "png": "image/png", "gif": "image/gif",
                "webp": "image/webp", "avif": "image/avif", "ttf": "font/ttf", "otf": "font/otf",
                "woff": "font/woff", "woff2": "font/woff2",
            ]
            let ext = (path as NSString).pathExtension.lowercased()
            guard let mime = types[ext] else { throw ImportIssue.unsupported }
            let bytes = try archive.read(path, limit: budget)
            budget -= bytes.count
            if mime.hasPrefix("image") { _ = try LocalDocument.decode(bytes, pixels: 32) }
            return "data:" + mime + ";base64," + bytes.base64EncodedString()
        }
        func replace(_ input: String, _ pattern: String, _ transform: (String) throws -> String) throws
            -> String
        {
            let regex = try NSRegularExpression(pattern: pattern, options: .caseInsensitive)
            let source = input as NSString
            var result = ""
            var start = 0
            let matches = regex.matches(in: input, range: NSRange(location: 0, length: source.length))
            guard matches.count <= 512 else { throw ImportIssue.limit }
            for match in matches {
                try Task.checkCancellation()
                result += source.substring(
                    with: NSRange(location: start, length: match.range.location - start))
                result += try transform(source.substring(with: match.range(at: 1)))
                start = NSMaxRange(match.range)
            }
            return result + source.substring(from: start)
        }
        var sheets = Set<String>()
        func stylesheet(_ href: String, relativeTo parent: String, depth: Int) throws -> String {
            guard depth <= 8, sheets.count < 64 else { throw ImportIssue.limit }
            guard href.lowercased().hasSuffix(".css"), !href.contains(":"), !href.hasPrefix("/") else {
                return ""
            }
            let file = try Self.resolve(href, from: parent)
            guard sheets.insert(file).inserted else { return "" }
            let raw = try text(file)
            guard !raw.localizedCaseInsensitiveContains("</style") else { throw ImportIssue.damaged }
            let expanded = try replace(raw, #"@import\s+(?:url\(\s*)?['"]?([^'")\s;]+)['"]?\s*\)?\s*;"#) { link in
                try stylesheet(link, relativeTo: file, depth: depth + 1)
            }
            return try replace(expanded, #"url\(\s*['"]?([^'")]+)['"]?\s*\)"#) { ref in
                if ref.hasPrefix("data:font/") || ref.hasPrefix("data:image/") { return "url(" + ref + ")" }
                guard !ref.contains(":"), !ref.hasPrefix("/") else { return "none" }
                return "url(" + (try embed(Self.resolve(ref, from: file))) + ")"
            }
        }
        let html = try replace(text(path), #"<link\b[^>]*?\shref\s*=\s*["']([^"']+)["'][^>]*>"#) { href in
            "<style>" + (try stylesheet(href, relativeTo: path, depth: 0)) + "</style>"
        }
        return try replace(
            html, #"<(?:img|image)\b[^>]*?\s(?:src|(?:xlink:)?href)\s*=\s*["']([^"']+)["'][^>]*>"#
        ) { src in
            let value = try src.hasPrefix("data:image/") ? src : embed(Self.resolve(src, from: path))
            return "<img src=\"" + value + "\">"
        }
    }
}

final class LocalDocument {
    static let extensions = Set(
        "epub kepub txt pdf zip cbz rar cbr 7z cb7 mobi azw3".split(separator: " ").map(String.init))
    let titles: [String]
    private let content: Content
    private enum Content {
        case plain([String])
        case epub(Publication)
        case comic(BookArchive)
        case pdf(PDFDocument)
    }

    var labels: [String] {
        if case .epub(let publication) = content { return publication.labels }
        return titles
    }

    var text: Bool {
        switch content {
        case .plain, .epub: return true
        default: return false
        }
    }

    init(_ data: Data, format: String) throws {
        try Task.checkCancellation()
        guard !data.isEmpty else { throw ImportIssue.damaged }
        switch format {
        case "txt":
            guard data.count <= 8 << 20 else { throw ImportIssue.limit }
            let gb = String.Encoding(
                rawValue: CFStringConvertEncodingToNSStringEncoding(
                    CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue)))
            let bom = data.starts(with: [255, 254]) || data.starts(with: [254, 255])
            guard
                let value = String(data: data, encoding: bom ? .utf16 : .utf8)
                    ?? String(data: data, encoding: gb),
                !value.contains("\0")
            else { throw ImportIssue.unsupported }
            var chapters = [String]()
            var labels = [String]()
            var body = ""
            var title = tr("正文")
            let heading = try NSRegularExpression(
                pattern: #"^(第.{1,12}[章回卷节]|chapter\s+\d+)"#, options: .caseInsensitive)
            for line in value.split(whereSeparator: \.isNewline) {
                try Task.checkCancellation()
                let clean = line.trimmingCharacters(
                    in: .whitespaces.union(CharacterSet(charactersIn: "\u{feff}")))
                guard !clean.isEmpty else { continue }
                let isTitle =
                    clean.utf16.count < 128
                    && heading.firstMatch(
                        in: clean,
                        range: NSRange(location: 0, length: clean.utf16.count)) != nil
                if !body.isEmpty && (isTitle || body.utf8.count >= 64000) {
                    chapters.append(body)
                    labels.append(title)
                    body = ""
                    title = tr("正文 #", labels.count + 1)
                }
                if isTitle { title = clean }
                body +=
                    "<p>"
                    + clean.replacingOccurrences(of: "&", with: "&amp;")
                    .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                    + "</p>"
                guard chapters.count < 10000, body.utf8.count <= 2 << 20 else { throw ImportIssue.limit }
            }
            guard !body.isEmpty else { throw ImportIssue.damaged }
            titles = labels + [title]
            content = .plain(chapters + [body])
        case "epub", "kepub":
            let publication = try Publication(BookArchive(data, format: format))
            titles = publication.paths
            content = .epub(publication)
        case "pdf":
            guard let pdf = PDFDocument(data: data) else { throw ImportIssue.damaged }
            guard !pdf.isEncrypted else { throw ImportIssue.encrypted }
            guard (1...20000).contains(pdf.pageCount) else { throw ImportIssue.damaged }
            titles = (1...pdf.pageCount).map { tr("第 # 页", $0) }
            content = .pdf(pdf)
        case "cbz", "zip", "rar", "cbr", "7z", "cb7":
            let archive = try BookArchive(data, format: format)
            let types: Set<String> = ["png", "jpeg", "jpg", "webp", "gif", "avif", "heic", "bmp"]
            let pages = archive.names.filter {
                !$0.hasPrefix("__MACOSX/") && !($0 as NSString).lastPathComponent.hasPrefix(".")
                    && types.contains(($0 as NSString).pathExtension.lowercased())
            }
            guard !pages.isEmpty else { throw ImportIssue.damaged }
            titles = pages.sorted {
                $0.compare($1, options: [.numeric, .caseInsensitive, .forcedOrdering]) == .orderedAscending
            }
            content = .comic(archive)
        default: throw ImportIssue.unsupported
        }
    }

    func chapter(_ number: Int) throws -> Chapter {
        guard titles.indices.contains(number - 1) else { throw ImportIssue.damaged }
        let html: String
        switch content {
        case .epub(let publication): html = try publication.chapter(titles[number - 1])
        case .plain(let chapters): html = chapters[number - 1]
        default: throw ImportIssue.unsupported
        }
        return Chapter(chapter: number, html: html, href: titles[number - 1])
    }

    static func decode(_ data: Data, pixels: Int) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetStatus(source) == .statusComplete,
            let meta = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let w = meta[kCGImagePropertyPixelWidth] as? Int,
            let h = meta[kCGImagePropertyPixelHeight] as? Int,
            w > 0, h > 0, w <= 80_000_000 / h,
            let image = CGImageSourceCreateThumbnailAtIndex(
                source, 0,
                [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: pixels,
                ] as CFDictionary)
        else { throw ImportIssue.damaged }
        return image
    }

    func page(_ number: Int, pixels: Int = 2400) throws -> CGImage {
        try Task.checkCancellation()
        guard titles.indices.contains(number - 1) else { throw ImportIssue.damaged }
        switch content {
        case .comic(let archive):
            return try Self.decode(archive.read(titles[number - 1]), pixels: pixels)
        case .epub(let publication):
            guard let cover = publication.cover else { throw ImportIssue.missing }
            return try Self.decode(publication.archive.read(cover), pixels: pixels)
        case .pdf(let pdf):
            guard let page = pdf.page(at: number - 1)?.pageRef else { throw ImportIssue.damaged }
            let rect = page.getBoxRect(.cropBox)
            let rotated = page.rotationAngle % 180 != 0
            guard rect.width > 0, rect.height > 0, max(rect.width, rect.height) < 1_000_000 else {
                throw ImportIssue.damaged
            }
            let scale = CGFloat(pixels) / max(rect.width, rect.height)
            let w = max(1, Int((rotated ? rect.height : rect.width) * scale))
            let h = max(1, Int((rotated ? rect.width : rect.height) * scale))
            guard
                let context = CGContext(
                    data: nil, width: w, height: h, bitsPerComponent: 8,
                    bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
            else { throw ImportIssue.limit }
            let box = CGRect(x: 0, y: 0, width: w, height: h)
            context.setFillColor(gray: 1, alpha: 1)
            context.fill(box)
            context.concatenate(
                page.getDrawingTransform(.cropBox, rect: box, rotate: 0, preserveAspectRatio: true))
            context.drawPDFPage(page)
            guard let image = context.makeImage() else { throw ImportIssue.damaged }
            return image
        default: throw ImportIssue.unsupported
        }
    }
}
