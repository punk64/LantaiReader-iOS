import Foundation
import ImageIO
import zlib

enum CacheValidation {
    private static let images = try! NSRegularExpression(pattern: #"(?i)<(?:img|image)\b(?:[^>"']|"[^"]*"|'[^']*')*>"#)
    private static let source = try! NSRegularExpression(
        pattern: #"(?i)\ssrc\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#)
    private static let reference = try! NSRegularExpression(
        pattern: #"(?i)\s(?:xlink:)?href\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s>]+))"#)
    private static let allowed = ["png", "jpeg", "gif", "webp", "avif"]

    static func validate(_ data: Data, book: Book, page: Int) throws {
        guard page > 0, page <= book.count else { throw Failure.invalid }
        guard book.text else {
            guard !data.starts(with: "%PDF-".utf8) else { throw Failure.invalid }
            try decode(data)
            return
        }
        let chapter = try JSONDecoder().decode(Chapter.self, from: data)
        guard chapter.chapter == page, book.entries.indices.contains(page - 1),
            chapter.href == book.entries[page - 1].href,
            !chapter.html.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            !chapter.html.contains("data:image/svg+xml;charset=utf-8,%3Csvg")
        else { throw Failure.invalid }
        let html = chapter.html as NSString
        let tags = images.matches(in: chapter.html, range: NSRange(location: 0, length: html.length))
        var sizes: [Int: Int] = [:]
        for tag in tags {
            let attribute = html.substring(with: NSRange(location: tag.range.location, length: 4))
                .lowercased() == "<img" ? source : reference
            guard let src = attribute.firstMatch(in: chapter.html, range: tag.range),
                let range = (1...3).map({ src.range(at: $0) }).first(where: { $0.location != NSNotFound })
            else { throw Failure.invalid }
            let uri = html.substring(with: range)
            guard let comma = uri.firstIndex(of: ","),
                allowed.contains(where: { uri[..<comma].lowercased() == "data:image/\($0);base64" }),
                let bytes = Data(base64Encoded: String(uri[uri.index(after: comma)...]))
            else { throw Failure.invalid }
            try decode(bytes)
            sizes[bytes.count, default: 0] += 1
        }
        for item in chapter.images ?? [] {
            guard item.bytes > 0, sizes[item.bytes, default: 0] > 0 else { throw Failure.invalid }
            sizes[item.bytes, default: 0] -= 1
        }
    }

    private static func decode(_ data: Data) throws {
        if data.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]) {
            try validatePNG(data)
        } else if data.starts(with: [0xff, 0xd8]) {
            guard data.suffix(2).elementsEqual([0xff, 0xd9]) else { throw Failure.invalid }
        } else if data.starts(with: "GIF".utf8) {
            guard data.last == 0x3b else { throw Failure.invalid }
        } else if data.starts(with: "RIFF".utf8) {
            guard data.count >= 12,
                data.withUnsafeBytes({
                    Int(UInt32(littleEndian: $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self)))
                }) + 8 == data.count
            else { throw Failure.invalid }
        }
        guard let image = CGImageSourceCreateWithData(data as CFData, nil),
            CGImageSourceGetStatus(image) == .statusComplete,
            CGImageSourceGetCount(image) > 0
        else { throw Failure.invalid }
        for index in 0..<CGImageSourceGetCount(image) {
            guard
                let frame = CGImageSourceCreateImageAtIndex(
                    image, index, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary),
                frame.width > 0, frame.height > 0,
                CGImageSourceGetStatusAtIndex(image, index) == .statusComplete
            else { throw Failure.invalid }
        }
    }

    // ImageIO can decode a prefix even when the PNG trailer or a checksum is missing.
    private static func validatePNG(_ data: Data) throws {
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let bytes = raw.bindMemory(to: UInt8.self)
            var offset = 8
            while offset + 12 <= bytes.count {
                let length = Int(
                    UInt32(bigEndian: raw.loadUnaligned(fromByteOffset: offset, as: UInt32.self)))
                guard length <= Int(Int32.max), offset + length + 12 <= bytes.count else {
                    throw Failure.invalid
                }
                let expected = UInt32(
                    bigEndian: raw.loadUnaligned(fromByteOffset: offset + 8 + length, as: UInt32.self))
                let crc = crc32(0, bytes.baseAddress?.advanced(by: offset + 4), uInt(length + 4))
                guard crc == expected else { throw Failure.invalid }
                if bytes[offset + 4..<offset + 8].elementsEqual("IEND".utf8) {
                    guard length == 0, offset + 12 == bytes.count else { throw Failure.invalid }
                    return
                }
                offset += length + 12
            }
            throw Failure.invalid
        }
    }
}
