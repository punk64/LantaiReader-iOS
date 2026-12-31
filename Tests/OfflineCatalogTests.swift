#if DEBUG && (SWIFT_PACKAGE || targetEnvironment(simulator))
import Foundation
import XCTest

#if SWIFT_PACKAGE
    @testable import LantaiCore
#else
    @testable import Lantai
#endif

private final class CatalogProtocol: OfflineCatalog {
    static var service = FixtureLibrary(root: nil, scenario: .empty)
    override class var backend: FixtureLibrary { service }
}

@MainActor
final class OfflineCatalogTests: XCTestCase {
    private func makeSession(_ scenario: OfflineCatalog.Scenario, root: URL) async throws -> Session {
        CatalogProtocol.service = FixtureLibrary(root: root, scenario: scenario)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CatalogProtocol.self]
        let session = try Session(address: OfflineCatalog.origin, configuration: config)
        try await session.restore(OfflineCatalog.ticket(), localOnly: scenario == .offline)
        return session
    }

    func testCatalogFilterDetailCacheReadbackAndRelaunch() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await makeSession(.shelf, root: root)
        let heartbeat = try await session.activate { _ in }
        XCTAssertFalse(heartbeat)
        let home = try await session.home()
        XCTAssertEqual(home.added.count, 4)
        let facets: Facets = try await session.json("api/lantai/v1/catalog/facets")
        let genre = try XCTUnwrap(facets.genres.first)
        let selected = try await session.search(CatalogQuery(genre: genre.value), page: 0)
        XCTAssertEqual(selected.content.count, genre.count)
        XCTAssertEqual(selected.content.map(\.id), ["comic"])
        let unmatched = try await session.search(CatalogQuery(genre: "absent"), page: 0)
        XCTAssertTrue(unmatched.content.isEmpty)
        let results = try await session.search(CatalogQuery(text: "pages", profile: "DIVINA"), page: 0)
        XCTAssertEqual(results.content.map(\.id), ["comic"])
        let empty = try await session.search(CatalogQuery(text: "pages", profile: "TXT"), page: 0)
        XCTAssertTrue(empty.content.isEmpty)
        let book = try await session.open(XCTUnwrap(results.content.first?.card))
        XCTAssertEqual(book.count, 4)
        let scope = try XCTUnwrap(session.ticket?.scope)
        let disk = try Store(root: root, scope: scope)
        let sync = ProgressSync(book: book, store: disk, session: session)
        try sync.record(4, 0)
        let result = try await sync.sync()
        XCTAssertNil(result.pending)
        let mark = Annotation(bookId: book.id, href: "#page=4", marker: "BOOKMARK",
                              progression: 0.75, textHighlight: "", note: "")
        let saved = try await session.create(mark, book: book, store: disk)
        XCTAssertNotNil(saved.id)
        try await session.download(book, store: disk) { _ in }
        session.close()
        let second = try await makeSession(.shelf, root: root)
        let reopened = try await second.home()
        XCTAssertEqual(reopened.featured?.page, 4)
        let notes = try await second.notes(book)
        XCTAssertEqual(notes.first?.id, saved.id)
        XCTAssertEqual(notes.first?.location(in: book), 4)
        second.close()
        let local = try await makeSession(.offline, root: root)
        let next = try Store(root: root, scope: scope)
        let copy = try XCTUnwrap(next.registered().first)
        let valid = await next.verified(copy)
        XCTAssertTrue(valid)
        let first = try await local.page(copy, 1, store: next, offline: true)
        let last = try await local.page(copy, 4, store: next, offline: true)
        XCTAssertNotEqual(first, last)
        do {
            _ = try await local.home()
            XCTFail("A disconnected session cannot refresh")
        } catch Failure.offline {}
        local.close()
    }

    func testLastComicPageDoesNotImplyCompletion() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await makeSession(.shelf, root: root)
        defer { session.close() }
        let home = try await session.home()
        let card = try XCTUnwrap(home.added.first { $0.id == "comic" })
        let disk = try Store(root: root, scope: XCTUnwrap(session.ticket?.scope))
        let book = try await session.open(card)
        let sync = ProgressSync(book: book, store: disk, session: session)
        try sync.record(book.count, 0)
        do {
            _ = try await sync.setCompleted(true)
            XCTFail()
        } catch Failure.uncertain {}
        XCTAssertEqual(try sync.state().pending?.number, book.count)
        _ = try await sync.sync()
        let last = try await session.open(card)
        XCTAssertEqual(last.card.percent, 100)
        XCTAssertTrue(last.card.canMarkRead && last.card.canResetReading)
        let marking = ProgressSync(book: last, store: disk, session: session)
        _ = try await marking.setCompleted(true)
        let finished = try await session.open(card)
        XCTAssertFalse(finished.card.canMarkRead)
        XCTAssertTrue(finished.card.canResetReading)
        let reset = ProgressSync(book: finished, store: disk, session: session)
        _ = try await reset.setCompleted(false)
        let empty = try await session.open(card)
        XCTAssertTrue(empty.card.canMarkRead)
        XCTAssertFalse(empty.card.canResetReading)
        XCTAssertNil(try reset.state().current)
    }

    func testDeniedPageAndForeignRouteAreClosed() async throws {
        let root = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try await makeSession(.denied, root: root)
        defer { session.close() }
        let home = try await session.home()
        let sample = try await session.open(XCTUnwrap(home.added.first))
        let disk = try Store(root: root, scope: XCTUnwrap(session.ticket?.scope))
        do {
            try await session.download(sample, store: disk) { _ in }
            XCTFail()
        } catch Failure.denied {}
        XCTAssertTrue(try disk.blocked(sample))
        XCTAssertTrue(try disk.registered().isEmpty)
        XCTAssertTrue(try disk.pageFiles().isEmpty)
        let other = URLRequest(url: try XCTUnwrap(URL(string: "https://unrelated.invalid/api/v2/users/me")))
        XCTAssertThrowsError(try CatalogProtocol.service.handle(other))
        let missing = URLRequest(url: try XCTUnwrap(URL(string: OfflineCatalog.origin + "unknown")))
        XCTAssertEqual(try CatalogProtocol.service.handle(missing).status, 404)
    }
}
#endif
