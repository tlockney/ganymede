import DeviceBridge
import XCTest

// Opt-in widget background refresh, App Group copy store, Darwin canonical
// path normalization, and deleted/renamed notebook cleanup (#494).
@MainActor
final class WidgetRefreshTests: XCTestCase {
    /// Generous `ScriptRunner` time limit for non-timeout tests so cold
    /// JavaScriptCore startup under iOS Simulator CI CPU spikes does not
    /// trip the 10-second production `WidgetRefresher.timeLimit` (#1045).
    /// 30 s still tripped with several iOS jobs on one busy runner (#1423);
    /// these tests check what a run publishes, not how fast it is, and the
    /// timeout test sets its own limit.
    private static let testTimeLimit: TimeInterval = 120

    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("WidgetRefreshTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func engine() throws -> String {
        try XCTUnwrap(
            ScriptRunner.bundledEngine(in: Bundle(for: Self.self)),
            "build/runner/engine.js is missing: run apps/apple/scripts/bootstrap.sh"
        )
    }

    private func makeDefaults() throws -> (UserDefaults, String) {
        let suite = "WidgetRefreshTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return (defaults, suite)
    }

    private func writeNotebook(_ relativePath: String, code: String) throws -> URL {
        let url = folder.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let nb: [String: Any] = [
            "cells": [["cell_type": "code", "source": code]],
            "metadata": ["language_info": ["name": "typescript"]],
            "nbformat": 4,
            "nbformat_minor": 5,
        ]
        let data = try JSONSerialization.data(withJSONObject: nb)
        try data.write(to: url)
        return url
    }

    private func publish(_ store: WidgetStore, notebook: String, kind: String, title: String) throws {
        let bridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        bridge.addWidgets(PublishedWidgets(store: store), enabled: { true })
        bridge.setNotebook(notebook, for: 1)
        var reply: [String: Any]?
        bridge.respond(
            to: ["id": 1, "owner": 1, "method": "widget.update", "params": ["kind": kind, "content": ["title": title]]]
        ) { reply = $0 }
        XCTAssertTrue(reply?["result"] is NSNull)
    }

    /// The real POSIX `realpath` spelling for `url`'s parent + leaf name
    /// (preserves `/private/var/...` on macOS/iOS).
    private func realParentPath(for url: URL) -> String {
        let parent = FileStamp.canonical(url.deletingLastPathComponent())
        return (parent == "/" ? "" : parent) + "/" + url.lastPathComponent
    }

    // MARK: WidgetNotebooks

    func testWidgetNotebooksAddRefreshRemoveByIDMoveRemoveAndPrune() throws {
        let copies = WidgetNotebooks(folder: folder.appendingPathComponent("Widgets", isDirectory: true))
        let a = try writeNotebook("dir/Alpha.ipynb", code: "return 1")
        let b = try writeNotebook("dir/sub/Beta.ipynb", code: "return 2")
        let sibling = try writeNotebook("dir2/Gamma.ipynb", code: "return 3")
        let flat = try writeNotebook("dir.ipynb", code: "return 4")

        let entryA = try copies.add(a)
        let entryB = try copies.add(b)
        let entrySibling = try copies.add(sibling)
        _ = try copies.add(flat)
        XCTAssertEqual(entryA.name, "Alpha")
        XCTAssertEqual(entryA.path, WidgetNotebooks.normalizedDarwinPath(a.standardizedFileURL.path))
        XCTAssertEqual(copies.list().count, 4)

        // Adding the same notebook again refreshes its copy without duplicating.
        try Data("updated".utf8).write(to: a)
        XCTAssertEqual(try copies.add(a), entryA)
        XCTAssertEqual(copies.list().count, 4)
        XCTAssertEqual(try copies.data(forPath: a.path), Data("updated".utf8))

        // Direct removal by copy ID (Settings › Device › Remove button) drops only that copy.
        try copies.remove(entrySibling.id)
        XCTAssertEqual(copies.list().count, 3)
        XCTAssertThrowsError(try copies.data(for: entrySibling))
        XCTAssertNotNil(try copies.data(for: entryB))

        // Re-add sibling for folder boundary checks.
        _ = try copies.add(sibling)

        // Folder move uses strict `/` boundary: dir2 and dir.ipynb stay untouched.
        let dirPath = WidgetNotebooks.normalizedDarwinPath(folder.appendingPathComponent("dir").standardizedFileURL.path)
        let movedDirPath = WidgetNotebooks.normalizedDarwinPath(folder.appendingPathComponent("moved").standardizedFileURL.path)
        let siblingNorm = WidgetNotebooks.normalizedDarwinPath(sibling.standardizedFileURL.path)
        let flatNorm = WidgetNotebooks.normalizedDarwinPath(flat.standardizedFileURL.path)
        XCTAssertEqual(try copies.move(from: dirPath, to: movedDirPath), 2)
        XCTAssertEqual(
            Set(copies.list().map(\.path)),
            [
                movedDirPath + "/Alpha.ipynb",
                movedDirPath + "/sub/Beta.ipynb",
                siblingNorm,
                flatNorm,
            ]
        )

        // Folder remove uses strict `/` boundary.
        XCTAssertEqual(try copies.remove(notebook: movedDirPath), 2)
        XCTAssertEqual(Set(copies.list().map(\.path)), [siblingNorm, flatNorm])
        XCTAssertThrowsError(try copies.data(for: entryA), "copy file deleted from disk")

        // Prune missing removes only copies whose original path no longer exists.
        try FileManager.default.removeItem(at: flat)
        XCTAssertEqual(try copies.pruneMissing(), 1)
        XCTAssertEqual(copies.list().map(\.path), [siblingNorm])
    }

    func testWidgetNotebooksMatchesDarwinPrivateVarSpellingsSymmetrically() throws {
        let widgetsDir = folder.appendingPathComponent("Widgets", isDirectory: true)
        try FileManager.default.createDirectory(at: widgetsDir, withIntermediateDirectories: true)
        let copies = WidgetNotebooks(folder: widgetsDir)

        // Simulate a legacy or `.fileImporter` index entry stored under `/private/var/mobile/...`.
        let copyID = "ios-copy.ipynb"
        let payload = Data("{\"cells\":[]}".utf8)
        try payload.write(to: widgetsDir.appendingPathComponent(copyID))
        let legacyEntry = WidgetNotebook(
            id: copyID,
            name: "Weather",
            path: "/private/var/mobile/Containers/Data/Application/UUID/Documents/Weather.ipynb"
        )
        try JSONEncoder().encode([legacyEntry]).write(to: widgetsDir.appendingPathComponent("notebooks.json"))

        // Lookup by `/var/mobile/...` (as AppKernels/PublishedWidgets keys it on iOS) finds the copy.
        let varPath = "/var/mobile/Containers/Data/Application/UUID/Documents/Weather.ipynb"
        let foundFromVar = try XCTUnwrap(copies.entry(for: varPath))
        XCTAssertEqual(foundFromVar.id, copyID)
        XCTAssertEqual(try copies.data(forPath: varPath), payload)

        // Adding a real `/private/var/...` URL normalizes to `/var/...` and deduplicates against `/var/...`.
        let nb = try writeNotebook("Weather.ipynb", code: "return 1")
        let privURL = URL(fileURLWithPath: realParentPath(for: nb))
        let addedFromPriv = try copies.add(privURL)
        let addedFromStd = try copies.add(nb)
        XCTAssertEqual(addedFromPriv.id, addedFromStd.id, "must not duplicate across /private/var and /var")
        XCTAssertEqual(copies.entry(for: privURL.path)?.id, addedFromPriv.id)
        XCTAssertEqual(copies.entry(for: nb.standardizedFileURL.path)?.id, addedFromPriv.id)
    }

    // MARK: WidgetCleanup & LocalFileSource wiring

    func testWidgetCleanupDeletesMovesAndPrunesBothStores() throws {
        let (defaults, _) = try makeDefaults()
        let store = UserDefaultsWidgetStore(defaults: defaults, widgetKind: nil, reloadsTimelines: false)
        let copies = WidgetNotebooks(folder: folder.appendingPathComponent("Widgets", isDirectory: true))

        let a = try writeNotebook("proj/A.ipynb", code: "return 1")
        let sibling = try writeNotebook("proj2/B.ipynb", code: "return 2")
        let aCanonical = realParentPath(for: a)
        let siblingNorm = WidgetNotebooks.normalizedDarwinPath(sibling.standardizedFileURL.path)
        try publish(store, notebook: aCanonical, kind: "k", title: "A")
        try publish(store, notebook: sibling.standardizedFileURL.path, kind: "k", title: "B")
        try publish(store, notebook: "shortcuts/pseudo.ipynb", kind: "k", title: "S")
        _ = try copies.add(a)
        _ = try copies.add(sibling)

        // Machine URLs are ignored (not local files).
        let remoteURL = try XCTUnwrap(URL(string: "ganymede-machine://m1/proj/A.ipynb"))
        XCTAssertEqual(WidgetCleanup.notebookDeleted(at: remoteURL, store: store, copies: copies), 0)
        XCTAssertEqual(store.load().count, 3)

        // Move folder with oldResolvedPath == nil: still moves `/private/var/...` canonical entry!
        let oldDir = folder.appendingPathComponent("proj", isDirectory: true)
        let newDir = folder.appendingPathComponent("renamed", isDirectory: true)
        try FileManager.default.moveItem(at: oldDir, to: newDir)
        XCTAssertEqual(WidgetCleanup.notebookMoved(from: oldDir, to: newDir, store: store, copies: copies), 1)
        let movedA = newDir.appendingPathComponent("A.ipynb")
        let movedACanonical = realParentPath(for: movedA)
        let movedANorm = WidgetNotebooks.normalizedDarwinPath(movedA.standardizedFileURL.path)
        XCTAssertEqual(Set(store.load().map(\.notebook)), [movedACanonical, sibling.standardizedFileURL.path, "shortcuts/pseudo.ipynb"])
        XCTAssertEqual(Set(copies.list().map(\.path)), [movedANorm, siblingNorm])

        // Delete folder: drops movedACanonical from both store and copies.
        XCTAssertEqual(WidgetCleanup.notebookDeleted(at: newDir, store: store, copies: copies), 1)
        XCTAssertEqual(Set(store.load().map(\.notebook)), [sibling.standardizedFileURL.path, "shortcuts/pseudo.ipynb"])
        XCTAssertEqual(copies.list().map(\.path), [siblingNorm])

        // Prune missing: drops deleted sibling, keeps pseudo-path.
        try FileManager.default.removeItem(at: sibling)
        XCTAssertEqual(WidgetCleanup.pruneMissing(store: store, copies: copies), 1)
        XCTAssertEqual(store.load().map(\.notebook), ["shortcuts/pseudo.ipynb"])
        XCTAssertEqual(copies.list(), [])
    }

    func testSwitchingOffClearsPublishedWidgetsAndKeepsRefreshCopies() throws {
        let (defaults, _) = try makeDefaults()
        let store = UserDefaultsWidgetStore(defaults: defaults, widgetKind: nil, reloadsTimelines: false)
        let copies = WidgetNotebooks(folder: folder.appendingPathComponent("Widgets", isDirectory: true))
        let a = try writeNotebook("A.ipynb", code: "return 1")
        try publish(store, notebook: a.standardizedFileURL.path, kind: "today", title: "A")
        try publish(store, notebook: a.standardizedFileURL.path, kind: "week", title: "A2")
        try publish(store, notebook: "shortcuts/pseudo.ipynb", kind: "k", title: "S")
        _ = try copies.add(a)

        XCTAssertEqual(WidgetCleanup.switchedOff(store: store), 3)
        XCTAssertEqual(store.load(), [])
        XCTAssertEqual(WidgetState.published(in: defaults), [])
        XCTAssertEqual(copies.list().count, 1, "background-refresh copies are setup, not published content")
        XCTAssertEqual(WidgetCleanup.switchedOff(store: store), 0, "nothing left to clear")
    }

    func testSwitchChangedOffClearsSeededStoreAndReloadsOnLeavesItAlone() throws {
        let (defaults, _) = try makeDefaults()
        let store = UserDefaultsWidgetStore(defaults: defaults, widgetKind: nil, reloadsTimelines: false)
        try publish(store, notebook: "shortcuts/a.ipynb", kind: "k", title: "A")
        try publish(store, notebook: "shortcuts/b.ipynb", kind: "k", title: "B")

        var reloads = 0
        WidgetCleanup.switchChanged(enabled: true, store: store) { reloads += 1 }
        XCTAssertEqual(store.load().count, 2, "switching on leaves published widgets alone")
        XCTAssertEqual(reloads, 1)

        WidgetCleanup.switchChanged(enabled: false, store: store) { reloads += 1 }
        XCTAssertEqual(store.load(), [])
        XCTAssertEqual(reloads, 2)
    }

    func testWidgetCleanupDoesNotClimbOnUnstandardizedDotDotURLs() throws {
        let (defaults, _) = try makeDefaults()
        let store = UserDefaultsWidgetStore(defaults: defaults, widgetKind: nil, reloadsTimelines: false)
        let copies = WidgetNotebooks(folder: folder.appendingPathComponent("Widgets", isDirectory: true))

        let inside = try writeNotebook("proj/sub/Inside.ipynb", code: "return 1")
        let keep = try writeNotebook("Keep.ipynb", code: "return 2")
        let insidePath = inside.standardizedFileURL.path
        let keepPath = keep.standardizedFileURL.path
        let keepNorm = WidgetNotebooks.normalizedDarwinPath(keepPath)
        try publish(store, notebook: insidePath, kind: "k", title: "Inside")
        try publish(store, notebook: keepPath, kind: "k", title: "Keep")
        _ = try copies.add(inside)
        _ = try copies.add(keep)

        // Unstandardized URLs ending in `..` resolve to `<folder>/proj` and
        // `<folder>/archive/moved`, NOT `<folder>` / `<folder>/archive`.
        let unstandardizedProj = URL(fileURLWithPath: folder.path + "/proj/sub/..")
        let unstandardizedMoved = URL(fileURLWithPath: folder.path + "/archive/moved/sub/..")
        XCTAssertEqual(unstandardizedProj.lastPathComponent, "..")
        XCTAssertEqual(unstandardizedMoved.lastPathComponent, "..")

        XCTAssertEqual(WidgetCleanup.notebookMoved(from: unstandardizedProj, to: unstandardizedMoved, store: store, copies: copies), 1)
        let movedInsidePath = folder.appendingPathComponent("archive/moved/sub/Inside.ipynb").standardizedFileURL.path
        let movedInsideNorm = WidgetNotebooks.normalizedDarwinPath(movedInsidePath)
        XCTAssertEqual(Set(store.load().map(\.notebook)), [movedInsidePath, keepPath], "must not climb to parent and move Keep.ipynb")
        XCTAssertEqual(Set(copies.list().map(\.path)), [movedInsideNorm, keepNorm])

        // Also test delete on a top-level `<folder>/proj2/sub/..` whose unstandardized parent would be `<folder>`.
        let proj2 = try writeNotebook("proj2/sub/Other.ipynb", code: "return 3")
        try publish(store, notebook: proj2.standardizedFileURL.path, kind: "k", title: "Other")
        _ = try copies.add(proj2)
        let unstandardizedProj2 = URL(fileURLWithPath: folder.path + "/proj2/sub/..")
        XCTAssertEqual(WidgetCleanup.notebookDeleted(at: unstandardizedProj2, store: store, copies: copies), 1)
        XCTAssertEqual(Set(store.load().map(\.notebook)), [movedInsidePath, keepPath], "must not climb to parent and delete Keep.ipynb")
        XCTAssertEqual(Set(copies.list().map(\.path)), [movedInsideNorm, keepNorm])
    }

    func testLocalFileSourceDeleteAndRenameWireToWidgetCleanup() async throws {
        let (defaults, _) = try makeDefaults()
        let store = UserDefaultsWidgetStore(defaults: defaults, widgetKind: nil, reloadsTimelines: false)
        let copies = WidgetNotebooks(folder: folder.appendingPathComponent("Widgets", isDirectory: true))

        let source = LocalFileSource(
            root: folder,
            deletesForGood: true,
            onDeleted: { url, resolved in
                await WidgetCleanup.notebookDeleted(at: url, resolvedPath: resolved, store: store, copies: copies)
            },
            onMoved: { oldURL, newURL, oldResolved in
                await WidgetCleanup.notebookMoved(from: oldURL, to: newURL, oldResolvedPath: oldResolved, store: store, copies: copies)
            }
        )

        // Create a symlinked parent folder so `realParentPath` genuinely differs
        // from `standardizedFileURL.path` on every host (in addition to `/var` → `/private/var`).
        let realGroup = folder.appendingPathComponent("real-group", isDirectory: true)
        try FileManager.default.createDirectory(at: realGroup, withIntermediateDirectories: true)
        let linkGroup = folder.appendingPathComponent("group", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkGroup, withDestinationURL: realGroup)

        let one = try writeNotebook("real-group/One.ipynb", code: "return 1")
        let oneViaLink = linkGroup.appendingPathComponent("One.ipynb")
        let two = try writeNotebook("real-group/Two.ipynb", code: "return 2")
        let other = try writeNotebook("group2/Other.ipynb", code: "return 3")

        // Seed `one` with real POSIX `realpath` (different from `oneViaLink` on every host,
        // including iOS Simulator where `temporaryDirectory` is under `/Users/...`, and
        // additionally `/private/var/...` vs `/var/...` on macOS).
        let oneCanonical = realParentPath(for: one)
        XCTAssertNotEqual(oneCanonical, oneViaLink.standardizedFileURL.path)
        if folder.standardizedFileURL.path.hasPrefix("/var/") {
            XCTAssertNotEqual(oneCanonical, one.standardizedFileURL.path)
        }
        XCTAssertEqual(WidgetCleanup.parentCanonicalPath(for: oneViaLink), oneCanonical)

        try publish(store, notebook: oneCanonical, kind: "k", title: "One")
        try publish(store, notebook: two.standardizedFileURL.path, kind: "k", title: "Two")
        try publish(store, notebook: other.standardizedFileURL.path, kind: "k", title: "Other")
        _ = try copies.add(oneViaLink)
        _ = try copies.add(two)
        _ = try copies.add(other)

        // Rename single notebook through the symlinked folder via LocalFileSource.
        let renamedOne = try await source.rename(oneViaLink, to: "Renamed.ipynb")
        let renamedCanonical = realParentPath(for: realGroup.appendingPathComponent("Renamed.ipynb"))
        XCTAssertTrue(store.load().contains { $0.notebook == renamedCanonical })
        XCTAssertFalse(store.load().contains { $0.notebook == oneCanonical })
        XCTAssertTrue(copies.list().contains { $0.path == WidgetNotebooks.normalizedDarwinPath(renamedOne.standardizedFileURL.path) })

        // Failed rename leaves widget entries intact.
        do {
            _ = try await source.rename(folder.appendingPathComponent("real-group/missing.ipynb"), to: "X.ipynb")
            XCTFail("expected error")
        } catch {}

        // Delete single notebook through LocalFileSource drops canonical `/private/var/...` entry.
        _ = try await source.delete(renamedOne)
        XCTAssertFalse(store.load().contains { $0.notebook == renamedCanonical })
        XCTAssertFalse(copies.list().contains { $0.path == WidgetNotebooks.normalizedDarwinPath(renamedOne.standardizedFileURL.path) })

        // Delete entire folder through LocalFileSource: drops `real-group/Two.ipynb`, keeps `group2/Other.ipynb`.
        _ = try await source.delete(realGroup)
        XCTAssertEqual(store.load().map(\.notebook), [other.standardizedFileURL.path])
        XCTAssertEqual(copies.list().map(\.path), [WidgetNotebooks.normalizedDarwinPath(other.standardizedFileURL.path)])
    }

    #if os(macOS)
    func testLocalFileSourceTrashBranchCleansUpWidgetsAndCopies() async throws {
        let (defaults, _) = try makeDefaults()
        let store = UserDefaultsWidgetStore(defaults: defaults, widgetKind: nil, reloadsTimelines: false)
        let copies = WidgetNotebooks(folder: folder.appendingPathComponent("Widgets", isDirectory: true))

        let source = LocalFileSource(
            root: folder,
            deletesForGood: false,
            onDeleted: { url, resolved in
                await WidgetCleanup.notebookDeleted(at: url, resolvedPath: resolved, store: store, copies: copies)
            }
        )

        let doomed = try writeNotebook("TrashMe.ipynb", code: "return 1")
        let keep = try writeNotebook("KeepMe.ipynb", code: "return 2")
        let doomedCanonical = realParentPath(for: doomed)
        XCTAssertNotEqual(doomedCanonical, doomed.standardizedFileURL.path)
        try publish(store, notebook: doomedCanonical, kind: "k", title: "TrashMe")
        try publish(store, notebook: keep.standardizedFileURL.path, kind: "k", title: "KeepMe")
        _ = try copies.add(doomed)
        _ = try copies.add(keep)

        let trashed = try await source.delete(doomed)
        let trashedURL = try XCTUnwrap(trashed)
        defer { try? FileManager.default.removeItem(at: trashedURL) }

        XCTAssertEqual(store.load().map(\.notebook), [keep.standardizedFileURL.path])
        XCTAssertEqual(copies.list().map(\.path), [WidgetNotebooks.normalizedDarwinPath(keep.standardizedFileURL.path)])
    }
    #endif

    func testThisMacMachineFileSourceRenameAndDeleteWireToWidgetCleanup() async throws {
        let (defaults, _) = try makeDefaults()
        let store = UserDefaultsWidgetStore(defaults: defaults, widgetKind: nil, reloadsTimelines: false)
        let copies = WidgetNotebooks(folder: folder.appendingPathComponent("Widgets", isDirectory: true))
        let id = ThisMacServers.backgroundMountID
        let server = try XCTUnwrap(URL(string: "http://127.0.0.1:8123/?token=abc"))

        // Use an explicit symlinked root (`link-root` -> `real-root`) so `aCanonical`
        // differs from the path under `localRoot` on BOTH macOS and iOS Simulator.
        let realRoot = folder.appendingPathComponent("real-root", isDirectory: true)
        try FileManager.default.createDirectory(at: realRoot, withIntermediateDirectories: true)
        let linkRoot = folder.appendingPathComponent("link-root", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkRoot, withDestinationURL: realRoot)

        // Only `.thisMac` (where `indexesLocally == true`) supplies a localRoot; remote `.machine` gets nil.
        XCTAssertEqual(MachineFileSource.localRoot(for: .thisMac(id), thisMacRoot: linkRoot), linkRoot)
        XCTAssertEqual(MachineFileSource.localRoot(for: .thisMac("other-id"), thisMacRoot: linkRoot), linkRoot)
        XCTAssertNil(MachineFileSource.localRoot(for: .machine("remote-id"), thisMacRoot: linkRoot))

        let aReal = try writeNotebook("real-root/work/A.ipynb", code: "return 1")
        let a = linkRoot.appendingPathComponent("work/A.ipynb")
        _ = try writeNotebook("real-root/work2/B.ipynb", code: "return 2")
        let sibling = linkRoot.appendingPathComponent("work2/B.ipynb")
        let aCanonical = realParentPath(for: aReal)
        XCTAssertNotEqual(aCanonical, a.standardizedFileURL.path)
        try publish(store, notebook: aCanonical, kind: "k", title: "A")
        try publish(store, notebook: sibling.standardizedFileURL.path, kind: "k", title: "B")
        _ = try copies.add(a)
        _ = try copies.add(sibling)

        let okResponse: @Sendable (URLRequest) async throws -> (Data, URLResponse) = { request in
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if request.httpMethod == "PATCH",
               let body = request.httpBody,
               let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
               let target = obj["path"] as? String
            {
                let data = try JSONSerialization.data(withJSONObject: ["path": target])
                return (data, response)
            }
            return (Data(), response)
        }

        // Remote machine (`localRoot: nil`) must NEVER touch local widgets or copies.
        let remoteSource = MachineFileSource(
            id: "remote-id",
            server: server,
            localRoot: nil,
            send: okResponse,
            onDeleted: { url, resolved in
                await WidgetCleanup.notebookDeleted(at: url, resolvedPath: resolved, store: store, copies: copies)
            },
            onMoved: { oldURL, newURL, oldResolved in
                await WidgetCleanup.notebookMoved(from: oldURL, to: newURL, oldResolvedPath: oldResolved, store: store, copies: copies)
            }
        )
        let remoteA = try XCTUnwrap(FolderEntry.machineURL("remote-id", path: "work/A.ipynb"))
        _ = try await remoteSource.delete(remoteA)
        XCTAssertEqual(store.load().count, 2, "remote machine delete must not touch local widgets")
        XCTAssertEqual(copies.list().count, 2, "remote machine delete must not touch local copies")

        // `.thisMac` source (`localRoot: linkRoot`) moves and deletes local widgets & copies.
        let thisMacSource = MachineFileSource(
            id: id,
            server: server,
            localRoot: linkRoot,
            send: okResponse,
            onDeleted: { url, resolved in
                await WidgetCleanup.notebookDeleted(at: url, resolvedPath: resolved, store: store, copies: copies)
            },
            onMoved: { oldURL, newURL, oldResolved in
                await WidgetCleanup.notebookMoved(from: oldURL, to: newURL, oldResolvedPath: oldResolved, store: store, copies: copies)
            }
        )
        let workURL = try XCTUnwrap(FolderEntry.machineURL(id, path: "work"))
        _ = try await thisMacSource.rename(workURL, to: "archive")
        let movedA = linkRoot.appendingPathComponent("archive/A.ipynb")
        let movedACanonical = FileStamp.canonical(realRoot) + "/archive/A.ipynb"
        XCTAssertEqual(Set(store.load().map(\.notebook)), [movedACanonical, sibling.standardizedFileURL.path])
        XCTAssertEqual(
            Set(copies.list().map(\.path)),
            [
                WidgetNotebooks.normalizedDarwinPath(movedA.standardizedFileURL.path),
                WidgetNotebooks.normalizedDarwinPath(sibling.standardizedFileURL.path),
            ]
        )

        // Failed DELETE (500) must leave widgets and copies untouched.
        let failingSource = MachineFileSource(
            id: id,
            server: server,
            localRoot: linkRoot,
            send: { request in
                let response = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
                return (Data(), response)
            },
            onDeleted: { url, resolved in
                await WidgetCleanup.notebookDeleted(at: url, resolvedPath: resolved, store: store, copies: copies)
            }
        )
        let archiveURL = try XCTUnwrap(FolderEntry.machineURL(id, path: "archive"))
        do {
            _ = try await failingSource.delete(archiveURL)
            XCTFail("expected 500 error")
        } catch {}
        XCTAssertEqual(store.load().count, 2)

        // Successful DELETE removes `archive` entries and leaves `work2/B.ipynb` intact.
        _ = try await thisMacSource.delete(archiveURL)
        XCTAssertEqual(store.load().map(\.notebook), [sibling.standardizedFileURL.path])
        XCTAssertEqual(copies.list().map(\.path), [WidgetNotebooks.normalizedDarwinPath(sibling.standardizedFileURL.path)])

        // `localFileURL(for:)` rejects empty, root, and dot/encoded-dot traversal segments directly.
        for bad in ["", "/", "///", ".", "..", "work/../secret.ipynb", "work/./A.ipynb", "%2e/A.ipynb", "%2E%2e/secret.ipynb"] {
            XCTAssertNil(thisMacSource.localFileURL(for: bad), "must reject \(bad)")
        }
        XCTAssertEqual(
            thisMacSource.localFileURL(for: "work/A.ipynb")?.path,
            linkRoot.appendingPathComponent("work/A.ipynb").standardizedFileURL.path
        )
        XCTAssertNil(remoteSource.localFileURL(for: "work/A.ipynb"))
    }

    // MARK: WidgetRefresher

    func testRefreshIntervals() {
        XCTAssertEqual(WidgetRefreshInterval.fifteenMinutes.seconds, 900)
        XCTAssertEqual(WidgetRefreshInterval.thirtyMinutes.seconds, 1800)
        XCTAssertEqual(WidgetRefreshInterval.hourly.seconds, 3600)
        XCTAssertEqual(WidgetRefreshInterval.threeHours.seconds, 10800)
        XCTAssertEqual(WidgetRefreshInterval.sixHours.seconds, 21600)
        XCTAssertEqual(WidgetRefreshInterval.allCases.map(\.label), ["15 minutes", "30 minutes", "1 hour", "3 hours", "6 hours"])
    }

    func testResolveTimelineNeverRunsWhenOffUnsetOptedOutOrMissingCopy() async throws {
        let (defaults, _) = try makeDefaults()
        defaults.set(true, forKey: AppGroup.widgetsKey)
        let store = UserDefaultsWidgetStore(defaults: defaults, widgetKind: nil, reloadsTimelines: false)
        let copies = WidgetNotebooks(folder: folder.appendingPathComponent("Widgets", isDirectory: true))
        let nb = try writeNotebook("Weather.ipynb", code: "return 1")
        let nbPath = nb.standardizedFileURL.path
        try publish(store, notebook: nbPath, kind: "today", title: "Cached")
        let selection = WidgetState.id(notebook: nbPath, kind: "today")

        var runs = 0
        let runner: (Data, String, UserDefaults) async -> ScriptResult = { _, _, _ in
            runs += 1
            return ScriptResult()
        }

        // Opt-in enabled, but no copy in WidgetNotebooks yet -> does not run, policy .never.
        let noCopy = await WidgetRefresher.resolveTimeline(
            defaults: defaults, selection: selection, refreshInBackground: true,
            interval: .hourly, notebooks: copies, run: runner
        )
        XCTAssertFalse(noCopy.ranBackgroundRefresh)
        XCTAssertEqual(noCopy.policy, .never)
        XCTAssertEqual(runs, 0)

        // Add copy, but opt-in toggle is off (default) -> does not run, policy .never.
        _ = try copies.add(nb)
        let optedOut = await WidgetRefresher.resolveTimeline(
            defaults: defaults, selection: selection, refreshInBackground: false,
            interval: .hourly, notebooks: copies, run: runner
        )
        XCTAssertFalse(optedOut.ranBackgroundRefresh)
        XCTAssertEqual(optedOut.policy, .never)
        XCTAssertEqual(runs, 0)
        if case let .shown(w) = optedOut.state {
            XCTAssertEqual(w.content.title, "Cached")
        } else {
            XCTFail("expected cached widget")
        }

        // Unset selection -> does not run, policy .never.
        let unset = await WidgetRefresher.resolveTimeline(
            defaults: defaults, selection: nil, refreshInBackground: true,
            interval: .hourly, notebooks: copies, run: runner
        )
        XCTAssertEqual(unset.state, .unset)
        XCTAssertEqual(unset.policy, .never)
        XCTAssertFalse(unset.ranBackgroundRefresh)
        XCTAssertEqual(runs, 0)

        // Master switch off -> does not run even when refreshInBackground is true and copy exists.
        defaults.set(false, forKey: AppGroup.widgetsKey)
        let off = await WidgetRefresher.resolveTimeline(
            defaults: defaults, selection: selection, refreshInBackground: true,
            interval: .hourly, notebooks: copies, run: runner
        )
        XCTAssertEqual(off.state, .off)
        XCTAssertEqual(off.policy, .never)
        XCTAssertFalse(off.ranBackgroundRefresh)
        XCTAssertEqual(runs, 0)
    }

    func testResolveTimelineOptInRunsRealScriptRunnerAndSuppressesTimelineReload() async throws {
        let (defaults, _) = try makeDefaults()
        defaults.set(true, forKey: AppGroup.widgetsKey)
        let store = UserDefaultsWidgetStore(defaults: defaults, widgetKind: nil, reloadsTimelines: false)
        let copies = WidgetNotebooks(folder: folder.appendingPathComponent("Widgets", isDirectory: true))
        let nb = try writeNotebook("Weather.ipynb", code: """
        const temp: number = 19;
        await device.widget.update("today", {
          title: "Fresh",
          rows: [{ label: "Temp", value: temp, unit: "°C" }],
          tint: "blue",
          sparkline: [17, 18, 19]
        });
        """)
        let nbPath = nb.standardizedFileURL.path
        try publish(store, notebook: nbPath, kind: "today", title: "Stale")
        _ = try copies.add(nb)

        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let selection = WidgetState.id(notebook: nbPath, kind: "today")
        let bundled = try engine()
        var timelineReloads = 0
        let outcome = await WidgetRefresher.resolveTimeline(
            defaults: defaults,
            selection: selection,
            refreshInBackground: true,
            interval: .thirtyMinutes,
            notebooks: copies,
            ledgerStore: MemoryLedgerStore(),
            now: fixedNow,
            timeLimit: Self.testTimeLimit,
            widgetReloader: { timelineReloads += 1 },
            engine: { bundled }
        )

        XCTAssertTrue(outcome.ranBackgroundRefresh)
        XCTAssertNil(outcome.refreshError)
        XCTAssertEqual(timelineReloads, 0, "refresh inside timeline provider must never call WidgetCenter.reloadTimelines")
        XCTAssertEqual(outcome.policy, .after(fixedNow.addingTimeInterval(30 * 60)))
        guard case let .shown(widget) = outcome.state else {
            return XCTFail("expected refreshed widget, got \(outcome.state)")
        }
        XCTAssertEqual(widget.content.title, "Fresh")
        XCTAssertEqual(widget.content.rows.first?.label, "Temp")
        XCTAssertEqual(widget.content.rows.first?.value, 19)
        XCTAssertEqual(widget.content.rows.first?.unit, "°C")
        XCTAssertEqual(widget.content.tint, "blue")
        XCTAssertEqual(widget.content.sparkline, [17, 18, 19])
    }

    func testResolveTimelineMatchesDarwinPrivateVarCopyAndRunsUnderSelectedNotebookPath() async throws {
        let (defaults, _) = try makeDefaults()
        defaults.set(true, forKey: AppGroup.widgetsKey)
        let store = UserDefaultsWidgetStore(defaults: defaults, widgetKind: nil, reloadsTimelines: false)
        let widgetsDir = folder.appendingPathComponent("Widgets", isDirectory: true)
        try FileManager.default.createDirectory(at: widgetsDir, withIntermediateDirectories: true)
        let copies = WidgetNotebooks(folder: widgetsDir)

        // Write a real notebook copy whose index path uses explicit Darwin `/private/var/...`
        // (as iOS `.fileImporter` produces on device) while the widget selection and kept Always
        // ledger grant use `/var/...` (as `AppKernels.resolve` produces), independent of where
        // the test host's `temporaryDirectory` lives (iOS Simulator uses `/Users/.../tmp`).
        let nb = try writeNotebook("Weather.ipynb", code: """
        await device.widget.update("today", { title: "Matched" });
        """)
        let varPath = "/var/mobile/Containers/Data/Application/UUID/Documents/Weather.ipynb"
        let privPath = "/private/var/mobile/Containers/Data/Application/UUID/Documents/Weather.ipynb"
        XCTAssertNotEqual(varPath, privPath)
        XCTAssertEqual(WidgetNotebooks.normalizedDarwinPath(privPath), varPath)

        let copyID = "priv-copy.ipynb"
        try Data(contentsOf: nb).write(to: widgetsDir.appendingPathComponent(copyID))
        let privEntry = WidgetNotebook(id: copyID, name: "Weather", path: privPath)
        try JSONEncoder().encode([privEntry]).write(to: widgetsDir.appendingPathComponent("notebooks.json"))

        try publish(store, notebook: varPath, kind: "today", title: "Old")
        let selection = WidgetState.id(notebook: varPath, kind: "today")

        // Verify customRun receives `varPath` (from selection), never `privEntry.path`.
        var receivedPaths: [String] = []
        _ = await WidgetRefresher.resolveTimeline(
            defaults: defaults,
            selection: selection,
            refreshInBackground: true,
            interval: .hourly,
            notebooks: copies,
            run: { _, path, _ in
                receivedPaths.append(path)
                return ScriptResult()
            }
        )
        XCTAssertEqual(receivedPaths, [varPath])

        // Verify real ScriptRunner publishes under `varPath` (updating the selected entry without duplicating)
        // and looks up kept Always grants under `varPath`.
        let ledgerStore = MemoryLedgerStore()
        let ledger = PermissionLedger(store: ledgerStore)
        ledger.record(.always, notebook: varPath, capability: "location")
        let bundled = try engine()
        let outcome = await WidgetRefresher.resolveTimeline(
            defaults: defaults,
            selection: selection,
            refreshInBackground: true,
            interval: .hourly,
            notebooks: copies,
            ledgerStore: ledgerStore,
            timeLimit: Self.testTimeLimit,
            engine: { bundled }
        )
        XCTAssertTrue(outcome.ranBackgroundRefresh)
        XCTAssertNil(outcome.refreshError)
        XCTAssertEqual(store.load().count, 1, "must update existing widget, not create duplicate under /private/var")
        XCTAssertEqual(store.load().first?.notebook, varPath)
        guard case let .shown(updated) = outcome.state else {
            return XCTFail("expected updated widget")
        }
        XCTAssertEqual(updated.content.title, "Matched")

        // Symmetric check: `makeBridge` with `notebookPath = varPath` sees the Always grant stored under `varPath`.
        let bridge = WidgetRefresher.makeBridge(defaults: defaults, ledgerStore: ledgerStore)
        XCTAssertEqual(bridge.ledger.answer(notebook: varPath, capability: "location"), .always)
        XCTAssertNil(bridge.ledger.answer(notebook: privPath, capability: "location"))
    }

    func testResolveTimelineFallbacksForMissingEngineCorruptNotebookAndMidRunToggleOff() async throws {
        let (defaults, _) = try makeDefaults()
        defaults.set(true, forKey: AppGroup.widgetsKey)
        let store = UserDefaultsWidgetStore(defaults: defaults, widgetKind: nil, reloadsTimelines: false)
        let copies = WidgetNotebooks(folder: folder.appendingPathComponent("Widgets", isDirectory: true))
        let nb = try writeNotebook("Bad.ipynb", code: "return 1")
        let nbPath = nb.standardizedFileURL.path
        try publish(store, notebook: nbPath, kind: "k", title: "Cached")
        let entry = try copies.add(nb)
        let selection = WidgetState.id(notebook: nbPath, kind: "k")

        // Missing engine bundle: does not run, reports error, preserves cached widget, policy .never.
        let noEngine = await WidgetRefresher.resolveTimeline(
            defaults: defaults,
            selection: selection,
            refreshInBackground: true,
            interval: .hourly,
            notebooks: copies,
            engine: { nil }
        )
        XCTAssertFalse(noEngine.ranBackgroundRefresh)
        XCTAssertEqual(noEngine.refreshError, "the runner isn't in this build")
        XCTAssertEqual(noEngine.policy, .never)
        if case let .shown(w) = noEngine.state { XCTAssertEqual(w.content.title, "Cached") } else { XCTFail("cached") }

        // Corrupt `.ipynb` copy: runs, reports parse error, preserves cached widget.
        try Data("not json".utf8).write(to: copies.folder.appendingPathComponent(entry.id))
        let bundled = try engine()
        let corrupt = await WidgetRefresher.resolveTimeline(
            defaults: defaults,
            selection: selection,
            refreshInBackground: true,
            interval: .hourly,
            notebooks: copies,
            ledgerStore: MemoryLedgerStore(),
            timeLimit: Self.testTimeLimit,
            engine: { bundled }
        )
        XCTAssertTrue(corrupt.ranBackgroundRefresh)
        let corruptError = try XCTUnwrap(corrupt.refreshError)
        XCTAssertFalse(corruptError.contains("took longer than"), "corrupt notebook should fail parsing, not time out: \(corruptError)")
        if case let .shown(w) = corrupt.state { XCTAssertEqual(w.content.title, "Cached") } else { XCTFail("cached") }

        // Master switch toggled off during async run: resolves to `.off` and `.never`.
        let toggledOff = await WidgetRefresher.resolveTimeline(
            defaults: defaults,
            selection: selection,
            refreshInBackground: true,
            interval: .hourly,
            notebooks: copies,
            run: { _, _, suite in
                suite.set(false, forKey: AppGroup.widgetsKey)
                return ScriptResult()
            }
        )
        XCTAssertTrue(toggledOff.ranBackgroundRefresh)
        XCTAssertEqual(toggledOff.state, .off)
        XCTAssertEqual(toggledOff.policy, .never)

        // A run that publishes and loses the race with the switch-off must not
        // leave its content behind.
        defaults.set(true, forKey: AppGroup.widgetsKey)
        let raced = await WidgetRefresher.resolveTimeline(
            defaults: defaults,
            selection: selection,
            refreshInBackground: true,
            interval: .hourly,
            notebooks: copies,
            run: { _, path, suite in
                let raceStore = UserDefaultsWidgetStore(defaults: suite, widgetKind: nil, reloadsTimelines: false)
                try? self.publish(raceStore, notebook: path, kind: "today", title: "Late")
                suite.set(false, forKey: AppGroup.widgetsKey)
                return ScriptResult()
            }
        )
        XCTAssertEqual(raced.state, .off)
        XCTAssertEqual(store.load(), [], "content published during the racing run is cleared")
    }

    func testResolveTimelineEnforcesAlwaysOnlyLedgerAndPreservesCachedWidgetOnError() async throws {
        let (defaults, _) = try makeDefaults()
        defaults.set(true, forKey: AppGroup.widgetsKey)
        let store = UserDefaultsWidgetStore(defaults: defaults, widgetKind: nil, reloadsTimelines: false)
        let copies = WidgetNotebooks(folder: folder.appendingPathComponent("Widgets", isDirectory: true))
        // Calls a permissioned API without a kept "Always" grant -> headless bridge denies it.
        let nb = try writeNotebook("Locate.ipynb", code: """
        await device.location.current();
        await device.widget.update("loc", { title: "Should Not Publish" });
        """)
        let nbPath = nb.standardizedFileURL.path
        try publish(store, notebook: nbPath, kind: "loc", title: "Cached")
        _ = try copies.add(nb)

        let fixedNow = Date(timeIntervalSince1970: 1_700_000_000)
        let bundled = try engine()
        let outcome = await WidgetRefresher.resolveTimeline(
            defaults: defaults,
            selection: WidgetState.id(notebook: nbPath, kind: "loc"),
            refreshInBackground: true,
            interval: .hourly,
            notebooks: copies,
            ledgerStore: MemoryLedgerStore(),
            now: fixedNow,
            timeLimit: Self.testTimeLimit,
            engine: { bundled }
        )

        XCTAssertTrue(outcome.ranBackgroundRefresh)
        let error = try XCTUnwrap(outcome.refreshError, "permissioned call without Always grant must fail headless")
        XCTAssertFalse(error.contains("took longer than"), "expected headless permission denial, not timeout: \(error)")
        XCTAssertEqual(outcome.policy, .after(fixedNow.addingTimeInterval(3600)))
        guard case let .shown(widget) = outcome.state else {
            return XCTFail("cached widget must remain shown after a failed refresh")
        }
        XCTAssertEqual(widget.content.title, "Cached")
    }

    func testResolveTimelineRespectsTightWidgetTimeBudget() async throws {
        let (defaults, _) = try makeDefaults()
        defaults.set(true, forKey: AppGroup.widgetsKey)
        let store = UserDefaultsWidgetStore(defaults: defaults, widgetKind: nil, reloadsTimelines: false)
        let copies = WidgetNotebooks(folder: folder.appendingPathComponent("Widgets", isDirectory: true))
        let nb = try writeNotebook("Slow.ipynb", code: "await new Promise(() => {})")
        let nbPath = nb.standardizedFileURL.path
        try publish(store, notebook: nbPath, kind: "slow", title: "Cached")
        _ = try copies.add(nb)

        XCTAssertEqual(WidgetRefresher.timeLimit, 10, "production widget refresh timeLimit must stay at 10 seconds")
        let bundled = try engine()
        let outcome = await WidgetRefresher.resolveTimeline(
            defaults: defaults,
            selection: WidgetState.id(notebook: nbPath, kind: "slow"),
            refreshInBackground: true,
            interval: .fifteenMinutes,
            notebooks: copies,
            ledgerStore: MemoryLedgerStore(),
            timeLimit: 0.2,
            engine: { bundled }
        )

        XCTAssertTrue(outcome.ranBackgroundRefresh)
        XCTAssertEqual(outcome.refreshError, "the run took longer than 0.2 seconds and was stopped")
        guard case let .shown(widget) = outcome.state else {
            return XCTFail("cached widget must remain shown after timeout")
        }
        XCTAssertEqual(widget.content.title, "Cached")
    }

    func testResolveTimelineWiresSecretsWithAlwaysOnlyLedger() async throws {
        let (defaults, suite) = try makeDefaults()
        defaults.set(true, forKey: AppGroup.widgetsKey)
        let store = UserDefaultsWidgetStore(defaults: defaults, widgetKind: nil, reloadsTimelines: false)
        let copies = WidgetNotebooks(folder: folder.appendingPathComponent("Widgets", isDirectory: true))
        let secretStore = WidgetTestSecretStore()
        let sharedSecrets = SharedSecrets(store: secretStore, defaults: defaults, gateKey: suite)
        try await sharedSecrets.add("ghp_widget", name: "GitHub")
        secretStore.readCalls = 0

        let ledgerStore = MemoryLedgerStore()
        let bridge = WidgetRefresher.makeBridge(defaults: defaults, ledgerStore: ledgerStore, secrets: sharedSecrets)
        for method in [
            "secrets.get",
            "secrets.set",
            "secrets.delete",
            "secrets.list",
            "secrets.authorizationStatus",
            "secrets.requestAuthorization",
        ] {
            XCTAssertTrue(bridge.capabilities.contains(method), "WidgetRefresher.makeBridge should register \(method)")
        }

        let nb = try writeNotebook("TokenWidget.ipynb", code: """
        const token = await device.secrets.get("github");
        await device.widget.update("gh", { title: token ?? "missing" });
        """)
        let nbPath = nb.standardizedFileURL.path
        try publish(store, notebook: nbPath, kind: "gh", title: "Cached")
        _ = try copies.add(nb)

        let bundled = try engine()
        let selection = WidgetState.id(notebook: nbPath, kind: "gh")

        // Without a kept Always read grant: fails headless, keeps cached widget, never reads secret store.
        let denied = await WidgetRefresher.resolveTimeline(
            defaults: defaults,
            selection: selection,
            refreshInBackground: true,
            interval: .hourly,
            notebooks: copies,
            ledgerStore: ledgerStore,
            secrets: sharedSecrets,
            timeLimit: Self.testTimeLimit,
            engine: { bundled }
        )
        XCTAssertTrue(denied.ranBackgroundRefresh)
        let deniedError = try XCTUnwrap(denied.refreshError, "secret read without Always grant must fail headless")
        XCTAssertFalse(deniedError.contains("took longer than"), "expected headless secret denial, not timeout: \(deniedError)")
        XCTAssertEqual(secretStore.readCalls, 0)
        guard case let .shown(cached) = denied.state else {
            return XCTFail("cached widget must remain shown when secret is denied headless")
        }
        XCTAssertEqual(cached.content.title, "Cached")

        // With a kept Always read grant: reads secret headless and publishes fresh widget content.
        PermissionLedger(store: ledgerStore).record(.always, notebook: nbPath, capability: "secrets:github")
        let allowed = await WidgetRefresher.resolveTimeline(
            defaults: defaults,
            selection: selection,
            refreshInBackground: true,
            interval: .hourly,
            notebooks: copies,
            ledgerStore: ledgerStore,
            secrets: sharedSecrets,
            timeLimit: Self.testTimeLimit,
            engine: { bundled }
        )
        XCTAssertTrue(allowed.ranBackgroundRefresh)
        XCTAssertNil(allowed.refreshError)
        XCTAssertEqual(secretStore.readCalls, 1)
        XCTAssertNotNil(defaults.object(forKey: SharedSecrets.readKey(for: "github", notebook: nbPath)))
        guard case let .shown(fresh) = allowed.state else {
            return XCTFail("expected refreshed widget with secret value")
        }
        XCTAssertEqual(fresh.content.title, "ghp_widget")
    }
}

@MainActor
private final class WidgetTestSecretStore: DeviceSecretStore {
    var storage: [String: (value: String, label: String?)] = [:]
    var readCalls = 0
    func read(_ account: String) async throws -> String? {
        readCalls += 1
        return storage[account]?.value
    }
    func write(_ value: String, to account: String, label: String) async throws {
        storage[account] = (value, storage[account]?.label ?? label)
    }
    func delete(_ account: String) async throws -> Bool { storage.removeValue(forKey: account) != nil }
    func accounts() async throws -> [String] { Array(storage.keys) }
    func items() async throws -> [StoredSecret] { storage.map { StoredSecret(account: $0.key, label: $0.value.label) } }
}
