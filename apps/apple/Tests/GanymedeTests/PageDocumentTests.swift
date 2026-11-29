#if os(macOS)
import XCTest

@MainActor
final class PageDocumentTests: XCTestCase {
    func testDataFileDoesNotCallRecentsOrSpotlight() {
        var recents: [(URL, Place)] = []
        var spotlight: [URL] = []
        let document = PageDocument(
            noteRecent: { recents.append(($0, $1)) },
            indexSaved: { spotlight.append($0) }
        )

        let opened = DocumentMessage(body: ["path": "Users/me/moons.csv", "dirty": false])!
        document.update(opened, in: .thisDevice)

        XCTAssertTrue(recents.isEmpty)
        XCTAssertTrue(spotlight.isEmpty)
        XCTAssertEqual(document.file, URL(fileURLWithPath: "/Users/me/moons.csv"))
        XCTAssertEqual(document.name, "moons")

        // Saving edits to a non-notebook never touches Recents or Spotlight either.
        document.update(DocumentMessage(body: ["path": "Users/me/moons.csv", "dirty": true])!, in: .thisDevice)
        document.update(opened, in: .thisDevice)
        XCTAssertTrue(recents.isEmpty)
        XCTAssertTrue(spotlight.isEmpty)
    }

    func testNotebookOpenAndSaveCallRecentsAndSpotlight() {
        var recents: [(URL, Place)] = []
        var spotlight: [URL] = []
        let document = PageDocument(
            noteRecent: { recents.append(($0, $1)) },
            indexSaved: { spotlight.append($0) }
        )

        let clean = DocumentMessage(body: ["path": "Users/me/Io.ipynb", "dirty": false])!
        let dirty = DocumentMessage(body: ["path": "Users/me/Io.ipynb", "dirty": true])!
        let expected = URL(fileURLWithPath: "/Users/me/Io.ipynb")

        document.update(clean, in: .thisDevice)
        XCTAssertEqual(recents.count, 1)
        XCTAssertEqual(recents.first?.0, expected)
        XCTAssertEqual(recents.first?.1, .thisDevice)
        XCTAssertTrue(spotlight.isEmpty)

        document.update(dirty, in: .thisDevice)
        document.update(clean, in: .thisDevice)
        XCTAssertEqual(recents.count, 1)
        XCTAssertEqual(spotlight, [expected])
    }

    func testMachineNotebookDoesNotCallRecentsOrSpotlight() {
        var recents: [(URL, Place)] = []
        var spotlight: [URL] = []
        let document = PageDocument(
            noteRecent: { recents.append(($0, $1)) },
            indexSaved: { spotlight.append($0) }
        )

        let clean = DocumentMessage(
            body: ["path": "Users/me/Io.ipynb", "dirty": false],
            place: .machine("m1")
        )!
        let dirty = DocumentMessage(
            body: ["path": "Users/me/Io.ipynb", "dirty": true],
            place: .machine("m1")
        )!

        document.update(clean, in: .machine("m1"))
        document.update(dirty, in: .machine("m1"))
        document.update(clean, in: .machine("m1"))
        XCTAssertTrue(recents.isEmpty)
        XCTAssertTrue(spotlight.isEmpty)
    }

    func testNotebookSaveRefreshesOfferedShareCopyLocallyOnly() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("page-doc-share-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let notebook = dir.appendingPathComponent("Local.ipynb")
        try Data("v1".utf8).write(to: notebook)
        let shareStore = ShareNotebooks(folder: dir.appendingPathComponent("Share"))
        let entry = try shareStore.add(notebook)

        let document = PageDocument(
            noteRecent: { _, _ in },
            indexSaved: { _ in },
            shareSaved: { _ = try? shareStore.refresh(at: $0) }
        )
        let clean = DocumentMessage(file: notebook, dirty: false)
        let dirty = DocumentMessage(file: notebook, dirty: true)

        // Open, edit, and save locally: refreshes share copy.
        document.update(clean, in: .thisDevice)
        try Data("v2".utf8).write(to: notebook)
        document.update(dirty, in: .thisDevice)
        document.update(clean, in: .thisDevice)
        XCTAssertEqual(try shareStore.data(for: entry), Data("v2".utf8))

        // This Mac's background server also indexes locally and refreshes the copy.
        try Data("v3".utf8).write(to: notebook)
        document.update(dirty, in: .thisMac("this-mac"))
        document.update(clean, in: .thisMac("this-mac"))
        XCTAssertEqual(try shareStore.data(for: entry), Data("v3".utf8))

        // Remote machine save does not refresh local share copies.
        try Data("v4".utf8).write(to: notebook)
        document.update(dirty, in: .machine("remote"))
        document.update(clean, in: .machine("remote"))
        XCTAssertEqual(try shareStore.data(for: entry), Data("v3".utf8))
    }
}
#endif
