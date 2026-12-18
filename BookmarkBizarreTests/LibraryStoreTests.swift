import XCTest
@testable import BookmarkBizarre

// Store tests run against a throwaway library in a temp directory — never
// J's real Application Support folder. No teardown delete (rule #1); macOS
// reaps $TMPDIR.
final class LibraryStoreTests: XCTestCase {

    private var dir: URL!
    private var store: (any LibraryStore)!

    private let sample = """
    <!DOCTYPE NETSCAPE-Bookmark-file-1>
    <META HTTP-EQUIV="Content-Type" CONTENT="text/html; charset=UTF-8">
    <TITLE>Bookmarks</TITLE>
    <H1>Bookmarks</H1>
    <DL><p>
        <DT><H3 PERSONAL_TOOLBAR_FOLDER="true">Bookmarks Bar</H3>
        <DL><p>
            <DT><A HREF="https://example.com/a">A</A>
            <DT><A HREF="https://example.com/b">B</A>
            <DT><H3>Nested</H3>
            <DL><p>
                <DT><A HREF="https://example.com/c">C</A>
            </DL><p>
        </DL><p>
        <DT><A HREF="https://example.com/a/?utm_source=x">A again</A>
    </DL><p>
    """

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bmz-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let src = dir.appendingPathComponent("sample.html")
        try sample.write(to: src, atomically: true, encoding: .utf8)
        let info = try Importer.importFile(at: src, into: dir)
        store = try openLibrary(at: info.fileURL)
    }


    private func allIDs() throws -> [Int] {
        try store.bookmarks(search: "", scope: .all, limit: 100, offset: 0).map(\.id)
    }

    func testImportFoundAllRowsAndDupGroup() throws {
        let rows = try store.bookmarks(search: "", scope: .all, limit: 100, offset: 0)
        XCTAssertEqual(rows.count, 4)
        // "/a" and "/a/?utm_source=x" are one page under the shared normalizer
        let grouped = rows.filter { $0.dupGroup != nil }
        XCTAssertEqual(grouped.count, 2)
        XCTAssertEqual(Set(grouped.map(\.normURL)), ["https://example.com/a"])
    }

    func testDeleteCollectionRemovesGroupingButNeverBookmarks() throws {
        let ids = try allIDs()
        try store.addToCollection(bookmarkID: ids[0], name: "Keep")
        try store.addToCollection(bookmarkID: ids[1], name: "Keep")
        try store.addToCollection(bookmarkID: ids[2], name: "Other")

        let removed = try store.deleteCollection(name: "Keep")

        XCTAssertEqual(removed, [ids[0], ids[1]])
        XCTAssertEqual(try store.collections(), ["Other"], "only the named collection goes")
        XCTAssertEqual(try store.bookmarkTotal(search: "", scope: .all), 4, "bookmarks untouched")
        XCTAssertEqual(try store.collectionMembers(name: "Other"), [ids[2]])
    }

    func testDeleteCollectionIsUndoable() throws {
        let ids = try allIDs()
        try store.addToCollection(bookmarkID: ids[0], name: "Reading")
        try store.addToCollection(bookmarkID: ids[3], name: "Reading")
        let removed = try store.deleteCollection(name: "Reading")
        XCTAssertTrue(try store.collections().isEmpty)

        try store.restoreCollection(name: "Reading", members: removed)

        XCTAssertEqual(try store.collections(), ["Reading"])
        XCTAssertEqual(try store.collectionMembers(name: "Reading"), Set([ids[0], ids[3]]))
    }

    func testRestoreSkipsVanishedIDs() throws {
        let ids = try allIDs()
        try store.restoreCollection(name: "X", members: [ids[0], 999_999])
        XCTAssertEqual(try store.collectionMembers(name: "X"), [ids[0]])
    }

    func testDeleteMissingCollectionIsHarmless() throws {
        XCTAssertEqual(try store.deleteCollection(name: "nope"), [])
    }

    func testFolderScopeCoversSubtree() throws {
        let bar = try XCTUnwrap(try store.folders().first { $0.isToolbar })
        XCTAssertEqual(try store.bookmarkTotal(search: "", scope: .folder(bar.id)), 3)
        let nested = try XCTUnwrap(try store.folders().first { $0.name == "Nested" })
        XCTAssertEqual(try store.bookmarkTotal(search: "", scope: .folder(nested.id)), 1)
    }

    // MARK: - Wave 3: move / delete / restore / export

    func testMoveReparentsAndKeepsPosition() throws {
        let nested = try XCTUnwrap(store.folders().first { $0.name == "Nested" })
        let a = try XCTUnwrap(store.bookmarks(search: "", scope: .all, limit: 100, offset: 0).first { $0.title == "A" })
        try store.move(bookmarkID: a.id, toFolder: nested.id)
        let inNested = try store.bookmarks(search: "", scope: .folder(nested.id), limit: 100, offset: 0)
        XCTAssertEqual(inNested.map(\.title), ["A", "C"], "A keeps its file position, so it sorts before C")
        try store.move(bookmarkID: a.id, toFolder: nil)
        XCTAssertEqual(try store.bookmarks(search: "", scope: .top, limit: 100, offset: 0).map(\.title).sorted(), ["A", "A again"])
    }

    func testDeleteIsUndoableAndRecomputesDupGroup() throws {
        let before = try store.bookmarks(search: "", scope: .all, limit: 100, offset: 0)
        let a = try XCTUnwrap(before.first { $0.title == "A" })
        let again = try XCTUnwrap(before.first { $0.title == "A again" })
        XCTAssertNotNil(a.dupGroup); XCTAssertEqual(a.dupGroup, again.dupGroup)
        try store.addToCollection(bookmarkID: a.id, name: "keep")

        let snap = try store.delete(bookmarkID: a.id)
        XCTAssertEqual(snap.collections, ["keep"])
        XCTAssertEqual(try store.bookmarkTotal(search: "", scope: .all), before.count - 1)
        let lone = try XCTUnwrap(store.bookmarks(search: "again", scope: .all, limit: 10, offset: 0).first)
        XCTAssertNil(lone.dupGroup, "the survivor of a 2-member group is no longer a duplicate")
        XCTAssertFalse(try store.collectionMembers(name: "keep").contains(a.id))

        try store.restore(snap)
        let after = try store.bookmarks(search: "", scope: .all, limit: 100, offset: 0)
        XCTAssertEqual(after.count, before.count)
        let back = try XCTUnwrap(after.first { $0.id == a.id })
        XCTAssertEqual(back.title, "A"); XCTAssertEqual(back.folderID, a.folderID)
        XCTAssertNotNil(back.dupGroup, "dup group comes back with the row")
        XCTAssertTrue(try store.collectionMembers(name: "keep").contains(a.id))
    }

    func testExportLibraryRoundTripsAndDropsMarkedRows() throws {
        let b = try XCTUnwrap(store.bookmarks(search: "", scope: .all, limit: 100, offset: 0).first { $0.title == "B" })
        try store.setRemoval(bookmarkID: b.id, true)
        let out = dir.appendingPathComponent("curated.html")
        let n = try store.exportLibrary(to: out)
        XCTAssertEqual(n, 3, "4 bookmarks minus the one marked for removal")
        let text = try String(contentsOf: out, encoding: .utf8)
        XCTAssertTrue(text.contains("PERSONAL_TOOLBAR_FOLDER=\"true\""))
        XCTAssertFalse(text.contains("example.com/b"))
        // Re-import the export: same tree, same survivors.
        let again = try Importer.importFile(at: out, into: dir)
        let re = try openLibrary(at: again.fileURL)
        XCTAssertEqual(try re.bookmarkTotal(search: "", scope: .all), 3)
        XCTAssertEqual(try re.folders().map(\.name), ["Bookmarks Bar", "Nested"])
        XCTAssertEqual(try re.bookmarks(search: "", scope: .top, limit: 10, offset: 0).map(\.title), ["A again"])
    }
}
