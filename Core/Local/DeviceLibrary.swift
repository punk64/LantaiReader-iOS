import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct DevicePosition: Codable, Equatable {
    var page = 1
    var offset: Int?
    var fraction = 0.0
}

struct DeviceBook: Codable, Identifiable {
    let id: String
    var locations: [UUID: String]
    var alternatives: [UUID: [String]]?
    var title: String
    var cover: Data?
    var position = DevicePosition()
    var bookmarks: [DevicePosition] = []
    var voice: SpeechBookmark?
    var missing: Bool { locations.isEmpty }
}

struct DeviceSource: Codable, Identifiable {
    var id: UUID
    var name: String
    var folder: Bool
    var bookmark: Data
    var unavailable = false
}

struct DeviceIndex: Codable {
    var sources: [DeviceSource] = []
    var books: [DeviceBook] = []

    mutating func merge(_ scan: DeviceScan) {
        let id = scan.source.id
        sources.removeAll { $0.id == id }
        sources.append(scan.source)
        // Only verified paths are offered as readable. Keep the record and position even
        // when an incomplete traversal cannot currently establish a usable location.
        for i in books.indices {
            books[i].locations[id] = nil
            books[i].alternatives?[id] = nil
        }
        for item in scan.books {
            if let i = books.firstIndex(where: { $0.id == item.id }) {
                if let path = item.locations[id], let primary = books[i].locations[id] {
                    if primary != path {
                        var extra = books[i].alternatives ?? [:]
                        extra[id, default: []].append(path)
                        books[i].alternatives = extra
                    }
                } else {
                    books[i].locations[id] = item.locations[id]
                    books[i].title = item.title
                }
            } else {
                books.append(item)
            }
        }
    }
}

struct DeviceScan {
    var source: DeviceSource
    var books: [DeviceBook] = []
    var errors: [String] = []

    private static func access<T>(_ url: URL, _ action: (URL) throws -> T) throws -> T {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard url.isFileURL, FileManager.default.isReadableFile(atPath: url.path),
            try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false
        else { throw ImportIssue.missing }
        return try action(url)
    }

    static func resolve(_ source: DeviceSource) throws -> URL {
        var stale = false
        let url = try URL(
            resolvingBookmarkData: source.bookmark, options: [.withoutUI],
            relativeTo: nil, bookmarkDataIsStale: &stale)
        guard !stale else { throw ImportIssue.missing }
        return url
    }

    private static func file(_ url: URL) throws -> (Data, String) {
        var failure: NSError?
        var result: Result<(Data, String), Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &failure) {
            file in
            result = Result {
                let values = try file.resourceValues(forKeys: [
                    .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey,
                ])
                guard values.isRegularFile == true, values.isSymbolicLink == false,
                    let size = values.fileSize
                else { throw ImportIssue.missing }
                guard size > 0, size <= 128 << 20 else { throw ImportIssue.limit }
                let handle = try FileHandle(forReadingFrom: file)
                defer { try? handle.close() }
                var hash = SHA256()
                let manager = FileManager.default
                let snapshot = manager.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                guard
                    manager.createFile(
                        atPath: snapshot.path, contents: nil, attributes: [.posixPermissions: 0o600])
                else { throw Failure.storage }
                defer { try? manager.removeItem(at: snapshot) }
                let output = try FileHandle(forWritingTo: snapshot)
                var count = 0
                while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
                    try Task.checkCancellation()
                    guard count + chunk.count <= size else { throw ImportIssue.changed }
                    hash.update(data: chunk)
                    try output.write(contentsOf: chunk)
                    count += chunk.count
                }
                try output.close()
                guard count == size else { throw ImportIssue.changed }
                return (
                    try Data(contentsOf: snapshot, options: .alwaysMapped),
                    Data(hash.finalize()).base64EncodedString()
                )
            }
        }
        guard let result else { throw ImportIssue.missing }
        return try result.get()
    }

    static func open(_ book: DeviceBook, sources: [DeviceSource]) throws -> LocalDocument {
        var issue = ImportIssue.missing
        for source in sources {
            guard let primary = book.locations[source.id] else { continue }
            for path in [primary] + (book.alternatives?[source.id] ?? []) {
                do {
                    return try access(resolve(source)) { root in
                        let fileURL = source.folder ? root.appendingPathComponent(path) : root
                        if source.folder {
                            let resolved = fileURL.resolvingSymlinksInPath().standardizedFileURL
                            guard
                                resolved.path.hasPrefix(
                                    root.resolvingSymlinksInPath().standardizedFileURL.path + "/")
                            else { throw ImportIssue.missing }
                        }
                        let (bytes, id) = try file(fileURL)
                        guard id == book.id else { throw ImportIssue.changed }
                        return try LocalDocument(bytes, format: fileURL.pathExtension.lowercased())
                    }
                } catch is CancellationError { throw CancellationError() } catch {
                    issue = error as? ImportIssue ?? .missing
                }
            }
        }
        throw issue
    }

    static func scan(_ url: URL, replacing previous: DeviceSource? = nil,
                     progress: @Sendable (Int, Int) -> Void = { _, _ in }) throws -> DeviceScan {
        try access(url) { root in
            let folder = try root.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            guard previous == nil || previous?.folder == folder else { throw ImportIssue.missing }
            let bookmark = try root.bookmarkData(
                options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
            let source = DeviceSource(
                id: previous?.id ?? UUID(), name: root.lastPathComponent,
                folder: folder, bookmark: bookmark)
            var scan = DeviceScan(source: source)
            let rootParts = root.resolvingSymlinksInPath().standardizedFileURL.pathComponents
            var files = [root]
            if folder {
                files = []
                var partial = false
                guard
                    let iterator = FileManager.default.enumerator(
                        at: root,
                        includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
                        options: [.skipsHiddenFiles, .skipsPackageDescendants],
                        errorHandler: { _, _ in
                            partial = true
                            return true
                        })
                else { throw ImportIssue.missing }
                var visited = 0
                for case let url as URL in iterator {
                    try Task.checkCancellation()
                    visited += 1
                    guard visited <= 20000, files.count < 1000 else { throw ImportIssue.limit }
                    let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    if values.isSymbolicLink == true {
                        iterator.skipDescendants()
                        continue
                    }
                    if values.isRegularFile == true
                        && LocalDocument.extensions.contains(url.pathExtension.lowercased())
                    {
                        files.append(url)
                    }
                }
                if partial {
                    scan.source.unavailable = true
                    scan.errors.append(tr("部分目录无法读取"))
                }
            }
            for (position, url) in files.enumerated() {
                progress(position + 1, files.count)
                try Task.checkCancellation()
                do {
                    let item = try autoreleasepool { () throws -> DeviceBook in
                        let ext = url.pathExtension.lowercased()
                        guard LocalDocument.extensions.contains(ext) else { throw ImportIssue.unsupported }
                        let components = url.resolvingSymlinksInPath().standardizedFileURL.pathComponents
                        guard components.starts(with: rootParts) else { throw ImportIssue.missing }
                        let path = components.dropFirst(rootParts.count).joined(separator: "/")
                        let (bytes, id) = try file(url)
                        var item = DeviceBook(
                            id: id, locations: [source.id: path], title: url.lastPathComponent)
                        if !["mobi", "azw3"].contains(ext) {
                            let document = try LocalDocument(bytes, format: ext)
                            if document.text { _ = try document.chapter(1) }
                            if !document.text || ext != "txt" {
                                let cover =
                                    document.text
                                    ? try? document.page(1, pixels: 140) : try document.page(1, pixels: 140)
                                if let cover {
                                    let buffer = NSMutableData()
                                    if let output = CGImageDestinationCreateWithData(
                                        buffer, UTType.jpeg.identifier as CFString, 1, nil)
                                    {
                                        CGImageDestinationAddImage(output, cover, nil)
                                        if CGImageDestinationFinalize(output) { item.cover = buffer as Data }
                                    }
                                }
                            }
                        }
                        return item
                    }
                    scan.books.append(item)
                } catch is CancellationError { throw CancellationError() } catch {
                    scan.errors.append(
                        url.lastPathComponent + " · "
                            + ((error as? LocalizedError)?.errorDescription ?? ImportIssue.missing.rawValue))
                }
            }
            return scan
        }
    }
}

extension DeviceBook {
    func togglingBookmark(save: (DeviceBook) throws -> Void) throws -> DeviceBook {
        var next = self
        if let i = bookmarks.firstIndex(of: position) {
            next.bookmarks.remove(at: i)
        } else {
            next.bookmarks.append(position)
        }
        try save(next)
        return next
    }
}
