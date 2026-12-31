import Foundation
import CArchive

struct ArchiveStream {
    enum Failure: LocalizedError {
        case invalid, encrypted, limit, missing, volume

        var errorDescription: String? {
            switch self {
            case .encrypted: return ImportIssue.encrypted.rawValue
            case .limit: return ImportIssue.limit.rawValue
            case .volume: return tr("不支持分卷压缩包")
            default: return tr("压缩包损坏或压缩方式不受支持")
            }
        }
    }

    struct Item {
        let index: Int
        let name: String
        let size: Int
    }

    private let source: Data
    let items: [Item]

    init(_ data: Data, maxEntries: Int = 4096, maxPage: Int = 32 << 20,
         maxTotal: Int = 256 << 20) throws {
        guard !data.isEmpty, data.count <= 128 << 20, maxEntries > 0,
              maxPage > 0, maxTotal > 0 else {
            throw Failure.limit
        }
        source = data
        items = try Self.scan(data, target: nil, maxEntries: maxEntries,
                              maxPage: maxPage, maxTotal: maxTotal).0
    }

    func read(index: Int) throws -> Data {
        guard let item = items.first(where: { $0.index == index }) else {
            throw Failure.missing
        }
        return try Self.scan(source, target: item, maxEntries: index + 1,
                             maxPage: item.size, maxTotal: item.size).1
    }

    // Only ordinary, single-volume archives. RAR5 headers use variable-size integers.
    private static func checkSignature(_ bytes: UnsafeRawBufferPointer) throws {
        if bytes.starts(with: [0x37, 0x7a, 0xbc, 0xaf, 0x27, 0x1c]) {
            return
        }
        guard bytes.count >= 14, bytes.starts(with: [0x52, 0x61, 0x72, 0x21, 0x1a, 7]) else {
            throw Failure.invalid
        }
        if bytes[6] == 0 {
            guard bytes[9] == 0x73, bytes[10] & 1 == 0 else {
                throw Failure.volume
            }
            return
        }
        guard bytes[6] == 1, bytes[7] == 0 else {
            throw Failure.invalid
        }
        var offset = 12
        func number() throws -> UInt64 {
            var value: UInt64 = 0
            for shift in stride(from: 0, through: 63, by: 7) {
                guard offset < bytes.count else {
                    throw Failure.invalid
                }
                let byte = bytes[offset]
                offset += 1
                guard shift < 63 || byte <= 1 else {
                    throw Failure.invalid
                }
                value |= UInt64(byte & 127) << shift
                if byte < 128 {
                    return value
                }
            }
            throw Failure.invalid
        }
        _ = try number() // Header size
        let type = try number()
        if type == 4 {
            throw Failure.encrypted
        }
        guard type == 1 else {
            throw Failure.invalid
        }
        let flags = try number()
        if flags & 1 != 0 {
            _ = try number() // Extra area size
        }
        if flags & 2 != 0 {
            _ = try number() // Data size
        }
        guard try number() & 1 == 0 else {
            throw Failure.volume
        }
    }

    private static func scan(_ data: Data, target: Item?, maxEntries: Int,
                             maxPage: Int, maxTotal: Int) throws -> ([Item], Data) {
        try data.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            try checkSignature(bytes)
            guard let reader = archive_read_new() else {
                throw Failure.invalid
            }
            defer { archive_read_free(reader) }
            guard archive_read_support_format_rar(reader) == ARCHIVE_OK,
                  archive_read_support_format_rar5(reader) == ARCHIVE_OK,
                  archive_read_support_format_7zip(reader) == ARCHIVE_OK,
                  archive_read_open_memory(reader, bytes.baseAddress, bytes.count) == ARCHIVE_OK else {
                throw Failure.invalid
            }
            var entries = [Item]()
            var buffer = [UInt8](repeating: 0, count: 65536)
            var remaining = maxTotal
            var index = 0
            var entry: OpaquePointer?
            while true {
                try Task.checkCancellation()
                let status = archive_read_next_header(reader, &entry)
                if status == ARCHIVE_EOF {
                    break
                }
                guard status == ARCHIVE_OK, let header = entry else {
                    throw Failure.invalid
                }
                guard index < maxEntries else {
                    throw Failure.limit
                }
                defer { index += 1 }
                guard archive_entry_is_encrypted(header) == 0 else {
                    throw Failure.encrypted
                }
                if let target, target.index != index {
                    guard archive_read_data_skip(reader) == ARCHIVE_OK else {
                        throw Failure.invalid
                    }
                    continue
                }
                let size = archive_entry_size(header)
                guard archive_entry_size_is_set(header) != 0, size >= 0,
                      size <= maxPage, size <= remaining else {
                    throw Failure.limit
                }
                remaining -= Int(size)
                let regular = archive_entry_filetype(header) == regularFile &&
                    archive_entry_hardlink(header) == nil && archive_entry_symlink(header) == nil
                if regular {
                    guard let path = archive_entry_pathname_utf8(header),
                          let name = String(validatingUTF8: path), name.utf8.count <= 1024,
                          !name.hasPrefix("/"), !name.contains(":"), !name.contains("\\"),
                          !name.split(separator: "/").contains("..") else {
                        throw Failure.invalid
                    }
                    entries.append(Item(index: index, name: name, size: Int(size)))
                }
                var result = Data()
                var count = 0
                while true {
                    try Task.checkCancellation()
                    let n = archive_read_data(reader, &buffer, buffer.count)
                    guard n >= 0, n <= Int(size) - count else {
                        throw Failure.invalid
                    }
                    if n == 0 {
                        break
                    }
                    count += n
                    if target != nil {
                        result.append(buffer, count: n)
                    }
                }
                guard count == size else {
                    throw Failure.invalid
                }
                if let target {
                    guard regular, target.size == count, entries.first?.name == target.name else {
                        throw Failure.invalid
                    }
                    return ([], result)
                }
            }
            guard target == nil, !entries.isEmpty, archive_read_has_encrypted_entries(reader) == 0 else {
                throw Failure.invalid
            }
            return (entries, Data())
        }
    }
}
