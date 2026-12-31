import Foundation
import zlib

enum ImportIssue: String, LocalizedError {
    case damaged = "书籍损坏或内容不完整"
    case encrypted = "不支持加密书籍"
    case limit = "书籍或单项资源超过安全上限"
    case unsupported = "暂不支持此格式、编码或压缩方式"
    case missing = "原文件缺失或授权失效，请重新授权"
    case changed = "文件已变化，请重新扫描"
    var errorDescription: String? { tr(rawValue) }
}

private struct Cursor {
    let data: Data
    var position = 0

    mutating func take(_ count: Int) throws -> Data {
        guard count >= 0, position >= 0, count <= data.count - position else {
            throw ImportIssue.damaged
        }
        defer { position += count }
        return data.subdata(in: position..<(position + count))
    }

    mutating func int(_ size: Int) throws -> Int {
        let bytes = try take(size)
        guard size < 8 || bytes.last! < 128 else { throw ImportIssue.limit }
        return bytes.reversed().reduce(0) { ($0 << 8) | Int($1) }
    }

}

extension Data {
    var bookCRC: Int {
        withUnsafeBytes { buffer in
            Int(crc32(0, buffer.bindMemory(to: Bytef.self).baseAddress, uInt(count)))
        }
    }
}

struct BookArchive {
    private struct Part {
        let offset: Int
        let packed: Int
        let size: Int
        let crc: Int?
        var deflated = false
    }
    private let data: Data
    private var stream: ArchiveStream?
    private var parts: [String: Part] = [:]
    var names: [String] { Array(parts.keys) }

    init(_ bytes: Data, format: String) throws {
        data = bytes
        switch format {
        case "rar", "cbr", "7z", "cb7":
            let archive = try ArchiveStream(bytes)
            for item in archive.items {
                guard parts[item.name] == nil else { throw ImportIssue.damaged }
                parts[item.name] = Part(offset: item.index, packed: 0, size: item.size, crc: nil)
            }
            stream = archive
        default: try zip()
        }
        guard !parts.isEmpty else { throw ImportIssue.damaged }
    }

    private mutating func register(_ name: String, _ part: Part) throws {
        try Task.checkCancellation()
        guard name.utf8.count <= 1024, !name.hasPrefix("/"), !name.contains(":"),
            !name.contains("\\"), !name.contains("\0"), !name.split(separator: "/").contains(".."),
            !name.isEmpty, parts[name] == nil, part.packed <= data.count - part.offset,
            part.deflated || part.size == part.packed
        else { throw ImportIssue.damaged }
        guard parts.count < 20000 else { throw ImportIssue.limit }
        if !name.hasSuffix("/") { parts[name] = part }
    }

    func read(_ name: String, limit: Int = 24 << 20) throws -> Data {
        try Task.checkCancellation()
        guard let part = parts[name] else { throw ImportIssue.damaged }
        guard part.size <= limit, part.packed <= limit + 65536 else { throw ImportIssue.limit }
        if let stream { return try stream.read(index: part.offset) }
        var cursor = Cursor(data: data, position: part.offset)
        let input = try cursor.take(part.packed)
        var output = input
        if part.deflated {
            var stream = z_stream()
            guard
                inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
            else { throw ImportIssue.damaged }
            defer { inflateEnd(&stream) }
            output = Data(count: part.size + 1)
            try input.withUnsafeBytes { source in
                try output.withUnsafeMutableBytes { destination in
                    stream.next_in = UnsafeMutablePointer(
                        mutating: source.bindMemory(to: Bytef.self).baseAddress)
                    stream.avail_in = uInt(source.count)
                    stream.next_out = destination.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(destination.count)
                    guard inflate(&stream, Z_FINISH) == Z_STREAM_END,
                        stream.total_out == part.size, stream.avail_in == 0
                    else { throw ImportIssue.damaged }
                }
            }
            output.removeLast()
        }
        if let crc = part.crc, output.bookCRC != crc { throw ImportIssue.damaged }
        return output
    }

    private mutating func zip() throws {
        guard data.count >= 22,
            let end = data.range(
                of: Data([80, 75, 5, 6]), options: .backwards,
                in: max(0, data.count - 65557)..<data.count)
        else { throw ImportIssue.damaged }
        var c = Cursor(data: data, position: end.upperBound)
        guard try c.int(4) == 0 else { throw ImportIssue.unsupported }
        let count = try c.int(2)
        guard try c.int(2) == count, count <= 20000 else { throw ImportIssue.limit }
        let length = try c.int(4)
        let offset = try c.int(4)
        guard offset + length == end.lowerBound else { throw ImportIssue.damaged }
        c.position = offset
        for _ in 0..<count {
            guard try c.int(4) == 0x0201_4b50 else { throw ImportIssue.damaged }
            c.position += 4
            let flags = try c.int(2)
            let method = try c.int(2)
            guard flags & 65 == 0 else { throw ImportIssue.encrypted }
            guard method == 0 || method == 8 else { throw ImportIssue.unsupported }
            c.position += 4
            let crc = try c.int(4)
            let packed = try c.int(4)
            let size = try c.int(4)
            let nameLength = try c.int(2)
            let extra = try c.int(2)
            let comment = try c.int(2)
            c.position += 8
            var local = Cursor(data: data, position: try c.int(4))
            let raw = try c.take(nameLength)
            guard let name = String(data: raw, encoding: .utf8),
                try local.int(4) == 0x0403_4b50
            else { throw ImportIssue.damaged }
            local.position += 2
            guard try local.int(2) == flags, try local.int(2) == method else { throw ImportIssue.damaged }
            local.position += 16
            guard try local.int(2) == nameLength else { throw ImportIssue.damaged }
            let padding = try local.int(2)
            guard try local.take(nameLength) == raw, local.position + padding + packed <= offset
            else { throw ImportIssue.damaged }
            try register(
                name,
                Part(
                    offset: local.position + padding, packed: packed, size: size,
                    crc: crc, deflated: method == 8))
            c.position += extra + comment
        }
        guard c.position == end.lowerBound else { throw ImportIssue.damaged }
    }
}
