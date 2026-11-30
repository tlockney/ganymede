import DeviceBridge
import XCTest

/// Unit tests for multi-root iOS folders (#465): mount naming, canonical
/// overlap detection, strict virtual <-> filesystem path containment, bookmark
/// persistence and legacy migration, and multi-root adapters (`PageRoot`,
/// `LocalFileSource`, `SidebarTree`, `SwitchSaveCoordinator`).
final class MountedFoldersTests: XCTestCase {
    private var base: URL!

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("MountedFoldersTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: base)
    }

    @discardableResult
    private func makeFolder(_ relative: String) throws -> URL {
        let url = base.appendingPathComponent(relative, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func makeFile(_ relative: String, in folder: URL, contents: String = "{}") throws -> URL {
        let url = folder.appendingPathComponent(relative)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func makeDefaults() throws -> UserDefaults {
        let suite = "MountedFoldersTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        return defaults
    }

    // MARK: - Mount Name Validation & Disambiguation

    func testMountNameValidationMatchesServerRules() {
        XCTAssertTrue(MountedFolders.isValidMountName("Ganymede"))
        XCTAssertTrue(MountedFolders.isValidMountName("My Notes 2"))
        XCTAssertTrue(MountedFolders.isValidMountName("work-data_2026"))

        XCTAssertFalse(MountedFolders.isValidMountName(""))
        XCTAssertFalse(MountedFolders.isValidMountName("."))
        XCTAssertFalse(MountedFolders.isValidMountName(".."))
        XCTAssertFalse(MountedFolders.isValidMountName(".hidden"))
        XCTAssertFalse(MountedFolders.isValidMountName("a/b"))
        XCTAssertFalse(MountedFolders.isValidMountName("a\\b"))
        XCTAssertFalse(MountedFolders.isValidMountName("a:b"))
        XCTAssertFalse(MountedFolders.isValidMountName("a\0b"))
    }

    func testSanitizeAndUniqueNameDisambiguatesCaseInsensitively() {
        XCTAssertEqual(MountedFolders.sanitizeMountName(".secret"), "secret")
        XCTAssertEqual(MountedFolders.sanitizeMountName("..."), "Folder")
        XCTAssertEqual(MountedFolders.sanitizeMountName("a/b:c\\d"), "a-b-c-d")
        XCTAssertEqual(MountedFolders.sanitizeMountName("   "), "Folder")

        XCTAssertEqual(
            MountedFolders.uniqueName(from: "Notes", existing: ["Ganymede"]),
            "Notes"
        )
        XCTAssertEqual(
            MountedFolders.uniqueName(from: "ganymede", existing: ["Ganymede"]),
            "ganymede 2"
        )
        XCTAssertEqual(
            MountedFolders.uniqueName(from: "Notes", existing: ["Ganymede", "notes", "NOTES 2"]),
            "Notes 3"
        )
    }

    // MARK: - Canonical Overlap Detection

    func testOverlapDetectsDuplicateSymlinkNestedAndAncestorWithoutFalsePositiveOnPrefix() throws {
        let appDir = try makeFolder("Ganymede")
        let work = try makeFolder("Work")
        let workSub = try makeFolder("Work/Sub")
        let work2 = try makeFolder("Work2")
        let workLink = base.appendingPathComponent("WorkLink", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: workLink, withDestinationURL: work)

        let existing = [
            MountTable.Entry(name: "Ganymede", url: appDir),
            MountTable.Entry(name: "Work", url: work),
        ]

        XCTAssertEqual(MountedFolders.overlap(of: work, with: existing), .duplicate(existingName: "Work"))
        XCTAssertEqual(MountedFolders.overlap(of: workLink, with: existing), .duplicate(existingName: "Work"))
        XCTAssertEqual(MountedFolders.overlap(of: workSub, with: existing), .insideExisting(existingName: "Work"))
        XCTAssertEqual(MountedFolders.overlap(of: base, with: existing), .containsExisting(existingName: "Ganymede"))
        // Sibling sharing a string prefix must not falsely collide.
        XCTAssertNil(MountedFolders.overlap(of: work2, with: existing))
    }

    // MARK: - MountTable Path Translation & Security Containment

    func testMountTableTranslatesAcrossMultipleMountsAndRejectsTraversalAndEscapes() throws {
        let appDir = try makeFolder("Ganymede")
        let notesDir = try makeFolder("Notes")
        let outsideDir = try makeFolder("Secret")
        let appNb = try makeFile("intro.ipynb", in: appDir)
        let notesNb = try makeFile("sub/plan.ipynb", in: notesDir)
        let secretFile = try makeFile("secret.ipynb", in: outsideDir)

        // Symlink inside Notes escaping outside all mounts.
        let escapeOutside = notesDir.appendingPathComponent("escape.ipynb")
        try FileManager.default.createSymbolicLink(at: escapeOutside, withDestinationURL: secretFile)
        // Symlink inside Notes pointing into sibling mount Ganymede: MUST still be rejected!
        let escapeSibling = notesDir.appendingPathComponent("to-app.ipynb")
        try FileManager.default.createSymbolicLink(at: escapeSibling, withDestinationURL: appNb)

        let table = MountTable([
            .init(name: "Ganymede", url: appDir),
            .init(name: "Notes", url: notesDir),
        ])

        // Valid virtual -> fileURL
        XCTAssertEqual(table.fileURL(for: "Ganymede")?.standardizedFileURL, appDir.standardizedFileURL)
        XCTAssertEqual(table.fileURL(for: "Ganymede/intro.ipynb")?.standardizedFileURL, appNb.standardizedFileURL)
        XCTAssertEqual(table.fileURL(for: "Notes/sub/plan.ipynb")?.standardizedFileURL, notesNb.standardizedFileURL)

        // Valid fileURL -> virtual
        XCTAssertEqual(table.virtualPath(for: appDir), "Ganymede")
        XCTAssertEqual(table.virtualPath(for: appNb), "Ganymede/intro.ipynb")
        XCTAssertEqual(table.virtualPath(for: notesNb), "Notes/sub/plan.ipynb")
        XCTAssertNil(table.virtualPath(for: secretFile))

        // Invalid & traversal virtual paths rejected
        XCTAssertNil(table.fileURL(for: ""))
        XCTAssertNil(table.fileURL(for: "/Ganymede/intro.ipynb"))
        XCTAssertNil(table.fileURL(for: "Unknown/intro.ipynb"))
        XCTAssertNil(table.fileURL(for: "Notes/../Ganymede/intro.ipynb"))
        XCTAssertNil(table.fileURL(for: "Notes/sub/../../Secret/secret.ipynb"))
        XCTAssertNil(table.fileURL(for: "Notes/./sub/plan.ipynb"))
        XCTAssertNil(table.fileURL(for: "Notes//plan.ipynb"))
        XCTAssertNil(table.fileURL(for: "Notes\\sub\\plan.ipynb"))
        XCTAssertNil(table.fileURL(for: "Notes/plan.ipynb\0"))

        // Symlinks escaping a mount (outside OR into sibling mount) rejected!
        XCTAssertNil(table.fileURL(for: "Notes/escape.ipynb"))
        XCTAssertNil(table.fileURL(for: "Notes/to-app.ipynb"))

        // resolveNotebookPath handles both virtual API paths and canonical OS paths
        // (including real Darwin `/private/var` -> `/var` prefix rewriting as emitted
        // by Rust `std::fs::canonicalize`).
        XCTAssertEqual(table.resolveNotebookPath("Notes/sub/plan.ipynb"), notesNb.standardizedFileURL.path)
        let canonicalNotesNb = FileStamp.canonical(notesNb)
        XCTAssertEqual(table.resolveNotebookPath(canonicalNotesNb), notesNb.standardizedFileURL.path)
        XCTAssertNil(table.resolveNotebookPath(secretFile.path))
        XCTAssertNil(table.resolveNotebookPath("Notes/../Ganymede/intro.ipynb"))
        XCTAssertNil(table.resolveNotebookPath("Notes/escape.ipynb"))
        XCTAssertNil(table.resolveNotebookPath("Notes/to-app.ipynb"))
    }

    func testResolveInitialOpenPathSupportsMountlessVirtualAndAbsolutePaths() throws {
        let appDir = try makeFolder("Ganymede")
        let notesDir = try makeFolder("Notes")
        let notesNb = try makeFile("plan.ipynb", in: notesDir)
        let table = MountTable([
            .init(name: "Ganymede", url: appDir),
            .init(name: "Notes", url: notesDir),
        ])

        XCTAssertEqual(table.resolveInitialOpenPath("guide.ipynb"), "Ganymede/guide.ipynb")
        XCTAssertEqual(table.resolveInitialOpenPath("Notes/plan.ipynb"), "Notes/plan.ipynb")
        XCTAssertEqual(table.resolveInitialOpenPath(notesNb.path), "Notes/plan.ipynb")
    }

    func testServerConfigMountsEncodesEveryEntry() throws {
        let appDir = try makeFolder("Ganymede")
        let notesDir = try makeFolder("Notes")
        let table = MountTable([
            .init(name: "Ganymede", url: appDir),
            .init(name: "Notes", url: notesDir),
        ])
        let encoded = MountedFolders.serverConfigMounts(for: table)
        XCTAssertEqual(encoded.count, 2)
        XCTAssertEqual(encoded[0]["name"] as? String, "Ganymede")
        XCTAssertEqual(encoded[0]["path"] as? String, appDir.path)
        XCTAssertEqual(encoded[0]["read_only"] as? Bool, false)
        XCTAssertEqual(encoded[1]["name"] as? String, "Notes")
        XCTAssertEqual(encoded[1]["path"] as? String, notesDir.path)
    }

    // MARK: - Persistence & Legacy Migration

    func testStoreMigratesLegacySingleFolderBookmarkOnceAndNeverResurrectsAfterRemove() throws {
        let defaults = try makeDefaults()
        let appDir = try makeFolder("Ganymede")
        let vault = try makeFolder("Vault")
        let legacyBookmark = try vault.bookmarkData()
        defaults.set(legacyBookmark, forKey: MountedFolderStore.legacyBookmarkKey)

        let store = MountedFolderStore(defaults: defaults)
        let migrated = store.loadAndMigrate(appFolder: appDir)
        XCTAssertEqual(migrated.count, 1)
        XCTAssertEqual(migrated[0].name, "Vault")
        XCTAssertNil(defaults.data(forKey: MountedFolderStore.legacyBookmarkKey), "legacy key cleared")

        // Removing the migrated folder persists an empty list and must not re-migrate.
        store.remove(id: migrated[0].id)
        XCTAssertEqual(store.load(), [])
        XCTAssertEqual(store.loadAndMigrate(appFolder: appDir), [])
    }

    func testStoreMigrationSkipsOverlappingAppFolderAndCorruptBookmarks() throws {
        let defaults1 = try makeDefaults()
        let appDir = try makeFolder("Ganymede")
        let nested = try makeFolder("Ganymede/Sub")
        defaults1.set(try nested.bookmarkData(), forKey: MountedFolderStore.legacyBookmarkKey)
        let store1 = MountedFolderStore(defaults: defaults1)
        XCTAssertEqual(store1.loadAndMigrate(appFolder: appDir), [])
        XCTAssertNil(defaults1.data(forKey: MountedFolderStore.legacyBookmarkKey))

        let defaults2 = try makeDefaults()
        defaults2.set(Data([0xDE, 0xAD, 0xBE, 0xEF]), forKey: MountedFolderStore.legacyBookmarkKey)
        let store2 = MountedFolderStore(defaults: defaults2)
        XCTAssertEqual(store2.loadAndMigrate(appFolder: appDir), [])
        XCTAssertNil(defaults2.data(forKey: MountedFolderStore.legacyBookmarkKey))
    }

    func testStoreMigrationDisambiguatesFolderNamedGanymede() throws {
        let defaults = try makeDefaults()
        let appDir = try makeFolder("AppDocs")
        let picked = try makeFolder("Picked/Ganymede")
        defaults.set(try picked.bookmarkData(), forKey: MountedFolderStore.legacyBookmarkKey)

        let store = MountedFolderStore(defaults: defaults)
        let migrated = store.loadAndMigrate(appFolder: appDir)
        XCTAssertEqual(migrated.map(\.name), ["Ganymede 2"])
    }

    func testStoreMigrationPreservesTemporarilyOfflineFolderAndSkipsRegularFile() throws {
        // Offline / temporarily unmounted folder bookmark is kept across migration so
        // it recovers once online again (matching `loadInitialMounts`).
        let defaults1 = try makeDefaults()
        let appDir = try makeFolder("Ganymede")
        let offline = try makeFolder("OfflineShare")
        let bookmark = try offline.bookmarkData()
        try FileManager.default.removeItem(at: offline)
        defaults1.set(bookmark, forKey: MountedFolderStore.legacyBookmarkKey)

        let store1 = MountedFolderStore(defaults: defaults1)
        let migrated = store1.loadAndMigrate(appFolder: appDir)
        XCTAssertEqual(migrated.map(\.name), ["OfflineShare"])
        XCTAssertNil(defaults1.data(forKey: MountedFolderStore.legacyBookmarkKey))

        // Regular file (not a directory) is still skipped.
        let defaults2 = try makeDefaults()
        let regularFile = try makeFile("plain.txt", in: base)
        defaults2.set(try regularFile.bookmarkData(), forKey: MountedFolderStore.legacyBookmarkKey)
        let store2 = MountedFolderStore(defaults: defaults2)
        XCTAssertEqual(store2.loadAndMigrate(appFolder: appDir), [])
    }

    // MARK: - Multi-Root Lifecycle Invariants

    @MainActor
    func testMultiRootLifecycleRestartStopsOldBeforeRefreshingAndSnapshottingMounts() async throws {
        var events: [String] = []
        var activeMounts = ["Ganymede", "Notes"]
        var launchedMounts: [String] = []

        let result: Result<String, Error> = await MultiRootLifecycle.restart(
            stopOld: {
                events.append("stopOld:start")
                // Simulate a queued removal/vanished folder draining before refresh.
                activeMounts = ["Ganymede", "Work"]
                events.append("stopOld:done")
            },
            refreshAndSnapshot: {
                events.append("refreshAndSnapshot")
                return activeMounts.map { ["name": $0, "path": "/tmp/\($0)", "read_only": false] }
            },
            launch: { mounts in
                events.append("launch")
                launchedMounts = mounts.compactMap { $0["name"] as? String }
                return .success("started")
            }
        )

        XCTAssertEqual(try result.get(), "started")
        XCTAssertEqual(events, ["stopOld:start", "stopOld:done", "refreshAndSnapshot", "launch"])
        XCTAssertEqual(launchedMounts, ["Ganymede", "Work"])
    }

    @MainActor
    func testMultiRootLifecycleRemoveFolderGuardsTextFilesHiddenDocsPostAwaitAndRemoveBeforeClose() async {
        // 1. Visible or hidden dirty open text file in the mount refuses removal immediately.
        var errors: [String] = []
        var serverRemoveCalls = 0
        let blockedByFile = await MultiRootLifecycle.removeFolder(
            mountName: "Notes",
            openTextFiles: { ["Notes/draft.md"] },
            openPages: { [] },
            guardDirty: { _ in XCTFail("should not prompt for dirty notebooks when blocked by text file"); return true },
            serialize: { work in await work() },
            isStillMounted: { true },
            removeFromServer: { serverRemoveCalls += 1; return .success(()) },
            finishCleanup: { _ in XCTFail("should not clean up when blocked") },
            onError: { errors.append($0) }
        )
        XCTAssertFalse(blockedByFile)
        XCTAssertEqual(serverRemoveCalls, 0)
        XCTAssertEqual(errors, ["Close “draft.md” before removing “Notes”."])

        // 2. Post-await re-check: a text file opened during guardSwitch blocks removal before removeMount.
        errors.removeAll()
        var currentOpenFiles: [String] = []
        final class FakePage {
            var path: String?
            var dirty: Bool
            var closed = false
            init(path: String?, dirty: Bool) { self.path = path; self.dirty = dirty }
        }
        let pageA = FakePage(path: "Notes/a.ipynb", dirty: true)
        let blockedAfterGuard = await MultiRootLifecycle.removeFolder(
            mountName: "Notes",
            openTextFiles: { currentOpenFiles },
            openPages: {
                [
                    MultiRootLifecycle.RemovalPage(
                        id: ObjectIdentifier(pageA),
                        path: { pageA.path },
                        isDirty: { pageA.dirty },
                        displayName: { "a.ipynb" },
                        save: { .saved },
                        download: {},
                        close: { pageA.closed = true }
                    )
                ]
            },
            guardDirty: { _ in
                // Another window opens a text file inside Notes while save/prompt awaits.
                currentOpenFiles = ["Notes/late.py"]
                return true
            },
            serialize: { work in await work() },
            isStillMounted: { true },
            removeFromServer: { serverRemoveCalls += 1; return .success(()) },
            finishCleanup: { _ in XCTFail("must not clean up when late text file opened") },
            onError: { errors.append($0) }
        )
        XCTAssertFalse(blockedAfterGuard)
        XCTAssertFalse(pageA.closed, "open page stays untouched")
        XCTAssertEqual(serverRemoveCalls, 0)
        XCTAssertEqual(errors, ["Close “late.py” before removing “Notes”."])

        // 3. Failed removeFromServer leaves open pages open and does NOT run finishCleanup/stopScope.
        errors.removeAll()
        let pageB = FakePage(path: "Notes/b.ipynb", dirty: false)
        var cleanupRan = false
        struct RemoveFailed: LocalizedError { var errorDescription: String? { "busy" } }
        let failedRemove = await MultiRootLifecycle.removeFolder(
            mountName: "Notes",
            openTextFiles: { [] },
            openPages: {
                [
                    MultiRootLifecycle.RemovalPage(
                        id: ObjectIdentifier(pageB),
                        path: { pageB.path },
                        isDirty: { pageB.dirty },
                        displayName: { "b.ipynb" },
                        save: { .saved },
                        download: {},
                        close: { pageB.closed = true }
                    )
                ]
            },
            guardDirty: { _ in true },
            serialize: { work in await work() },
            isStillMounted: { true },
            removeFromServer: { .failure(RemoveFailed()) },
            finishCleanup: { _ in cleanupRan = true },
            onError: { errors.append($0) }
        )
        XCTAssertFalse(failedRemove)
        XCTAssertFalse(pageB.closed, "failed removeMount must not close open notebooks")
        XCTAssertFalse(cleanupRan)
        XCTAssertEqual(errors, ["Ganymede couldn’t remove “Notes”: busy"])

        // 4. Successful removeFromServer runs BEFORE closing pages, evicting caches, and stopping scopes;
        //    and a second dirty page opened during the first guard is prompted before proceeding.
        var order: [String] = []
        let page1 = FakePage(path: "Notes/1.ipynb", dirty: true)
        let page2 = FakePage(path: "Notes/2.ipynb", dirty: false)
        var guardCalls = 0
        let succeeded = await MultiRootLifecycle.removeFolder(
            mountName: "Notes",
            openTextFiles: { [] },
            openPages: {
                [page1, page2].map { page in
                    MultiRootLifecycle.RemovalPage(
                        id: ObjectIdentifier(page),
                        path: { page.path },
                        isDirty: { page.dirty },
                        displayName: { page.path ?? "" },
                        save: {
                            page.dirty = false
                            return .saved
                        },
                        download: {},
                        close: {
                            page.closed = true
                            order.append("close:\(page.path ?? "")")
                        }
                    )
                }
            },
            guardDirty: { targets in
                guardCalls += 1
                order.append("guard:\(guardCalls):\(targets.count)")
                for target in targets {
                    _ = await target.save()
                }
                if guardCalls == 1 {
                    // Simulate another window dirtying page2 while page1 was being guarded.
                    page2.dirty = true
                }
                return true
            },
            serialize: { work in await work() },
            isStillMounted: { true },
            removeFromServer: {
                order.append("removeFromServer")
                return .success(())
            },
            finishCleanup: { pages in
                order.append("finishCleanup:start")
                for p in pages { p.close() }
                order.append("stopScope")
            },
            onError: { XCTFail("unexpected error: \($0)") }
        )
        XCTAssertTrue(succeeded)
        XCTAssertEqual(guardCalls, 2, "newly dirtied second page was caught and guarded")
        XCTAssertEqual(order, [
            "guard:1:1",
            "guard:2:1",
            "removeFromServer",
            "finishCleanup:start",
            "close:Notes/1.ipynb",
            "close:Notes/2.ipynb",
            "stopScope",
        ])

        // 5. Approved-discard scoping (#465): a cleanly saved page that gets new
        //    edits (or a discarded page that opens a different dirty notebook) is
        //    guarded again instead of silently discarded.
        let win1 = FakePage(path: "Notes/a.ipynb", dirty: true)
        let win2 = FakePage(path: "Notes/b.ipynb", dirty: true)
        let scopedGuard = SwitchSaveCoordinator(afterAlertDismiss: {})
        var scopedGuardCalls = 0
        var scopedRemoved = false
        let scopedResult = await MultiRootLifecycle.removeFolder(
            mountName: "Notes",
            openTextFiles: { [] },
            openPages: {
                [win1, win2].map { page in
                    MultiRootLifecycle.RemovalPage(
                        id: ObjectIdentifier(page),
                        path: { page.path },
                        isDirty: { page.dirty },
                        displayName: { page.path ?? "" },
                        save: {
                            if page === win2 && page.path == "Notes/b.ipynb" {
                                return .failed
                            }
                            page.dirty = false
                            return .saved
                        },
                        download: {},
                        close: { page.closed = true }
                    )
                }
            },
            guardDirty: { targets in
                scopedGuardCalls += 1
                if scopedGuardCalls > 3 {
                    XCTFail("unexpected extra guard pass (\(scopedGuardCalls))")
                    return false
                }
                if scopedGuardCalls == 1 {
                    // win1 saves cleanly (dirty -> false); win2 fails and user chooses Remove Without Saving.
                    XCTAssertEqual(targets.count, 2)
                } else if scopedGuardCalls == 2 {
                    // win1 was edited again while waiting in serialize -> must be guarded!
                    XCTAssertEqual(targets.count, 1)
                    XCTAssertEqual(targets[0].name(), "Notes/a.ipynb")
                } else {
                    // Guard call 3 catches win2's NEW path Notes/c.ipynb!
                    XCTAssertEqual(targets.count, 1)
                    XCTAssertEqual(targets[0].name(), "Notes/c.ipynb")
                }
                let ok = await scopedGuard.guardSwitch(
                    targets: targets,
                    action: .removingFolder("Notes"),
                    askChoice: { prompt in
                        XCTAssertEqual(prompt.notebookName, "Notes/b.ipynb")
                        return .switchWithoutSaving
                    },
                    commit: {}
                )
                if scopedGuardCalls == 2 {
                    // Meanwhile win2 (approved only for Notes/b.ipynb) opens a different dirty notebook!
                    win2.path = "Notes/c.ipynb"
                    win2.dirty = true
                }
                return ok
            },
            serialize: { work in
                // Mutate win1 to dirty while waiting in serialize on the first entry ->
                // exercises the inside-serialize `.needsDirtyGuard` branch!
                if scopedGuardCalls == 1 {
                    win1.dirty = true
                }
                return await work()
            },
            isStillMounted: { true },
            removeFromServer: {
                scopedRemoved = true
                return .success(())
            },
            finishCleanup: { pages in
                for p in pages { p.close() }
            },
            onError: { XCTFail("unexpected error: \($0)") }
        )
        XCTAssertTrue(scopedResult)
        XCTAssertTrue(scopedRemoved)
        XCTAssertEqual(scopedGuardCalls, 3, "re-edited saved page and new path on discarded page were both guarded")

        // 6. Inside-serialize critical-section re-checks: `isStillMounted == false`
        //    and a text file opened while waiting to enter `serialize` both abort before removeFromServer.
        var criticalRemoveCalls = 0
        var stillMounted = true
        let goneInQueue = await MultiRootLifecycle.removeFolder(
            mountName: "Notes",
            openTextFiles: { [] },
            openPages: { [] },
            guardDirty: { _ in true },
            serialize: { work in
                stillMounted = false
                return await work()
            },
            isStillMounted: { stillMounted },
            removeFromServer: { criticalRemoveCalls += 1; return .success(()) },
            finishCleanup: { _ in XCTFail("must not clean up when already unmounted") },
            onError: { XCTFail("unexpected error: \($0)") }
        )
        XCTAssertFalse(goneInQueue)
        XCTAssertEqual(criticalRemoveCalls, 0)

        var queuedFiles: [String] = []
        var queuedErrors: [String] = []
        let fileOpenedInQueue = await MultiRootLifecycle.removeFolder(
            mountName: "Notes",
            openTextFiles: { queuedFiles },
            openPages: { [] },
            guardDirty: { _ in true },
            serialize: { work in
                queuedFiles = ["Notes/queued.txt"]
                return await work()
            },
            isStillMounted: { true },
            removeFromServer: { criticalRemoveCalls += 1; return .success(()) },
            finishCleanup: { _ in XCTFail("must not clean up when text file opened in queue") },
            onError: { queuedErrors.append($0) }
        )
        XCTAssertFalse(fileOpenedInQueue)
        XCTAssertEqual(criticalRemoveCalls, 0)
        XCTAssertEqual(queuedErrors, ["Close “queued.txt” before removing “Notes”."])
    }

    /// iPad Stage Manager scenario (#1031): while Window 2's save-failure alert
    /// stays open, the user switches to cleanly-saved Window 1 and edits the
    /// same notebook again, then chooses Remove Without Saving on Window 2.
    /// Neither Window 1 (saved cleanly) nor Window 3 (not yet attempted because
    /// `SwitchSaveCoordinator` stopped at Window 2) may enter `approvedDiscards`:
    /// both must be guarded and saved on the next pass before removal runs.
    @MainActor
    func testMultiRootLifecycleRemoveFolderReGuardsSavedWindowEditedDuringSiblingAlert() async {
        final class FakePage {
            var path: String?
            var dirty: Bool
            var saveCalls = 0
            var closed = false
            let shouldFailSave: Bool
            init(path: String, dirty: Bool, shouldFailSave: Bool = false) {
                self.path = path
                self.dirty = dirty
                self.shouldFailSave = shouldFailSave
            }
        }

        let win1 = FakePage(path: "Notes/a.ipynb", dirty: true)
        let win2 = FakePage(path: "Notes/b.ipynb", dirty: true, shouldFailSave: true)
        let win3 = FakePage(path: "Notes/c.ipynb", dirty: true)
        let coordinator = SwitchSaveCoordinator(afterAlertDismiss: {})
        var guardPasses: [[String]] = []
        var promptedNames: [String] = []
        var removeCalls = 0

        let removed = await MultiRootLifecycle.removeFolder(
            mountName: "Notes",
            openTextFiles: { [] },
            openPages: {
                [win1, win2, win3].map { page in
                    MultiRootLifecycle.RemovalPage(
                        id: ObjectIdentifier(page),
                        path: { page.path },
                        isDirty: { page.dirty },
                        displayName: { page.path ?? "" },
                        save: {
                            page.saveCalls += 1
                            if page.shouldFailSave {
                                return .failed
                            }
                            page.dirty = false
                            return .saved
                        },
                        download: {},
                        close: { page.closed = true }
                    )
                }
            },
            guardDirty: { targets in
                guardPasses.append(targets.map { $0.name() })
                if guardPasses.count > 2 {
                    XCTFail("unexpected extra guard pass: \(guardPasses)")
                    return false
                }
                return await coordinator.guardSwitch(
                    targets: targets,
                    action: .removingFolder("Notes"),
                    askChoice: { prompt in
                        promptedNames.append(prompt.notebookName)
                        // Window 1 already saved cleanly; Window 3 hasn't been attempted yet.
                        XCTAssertFalse(win1.dirty)
                        XCTAssertEqual(win1.saveCalls, 1)
                        XCTAssertEqual(win3.saveCalls, 0)
                        // Stage Manager: user edits Window 1 again while Window 2's alert is open.
                        win1.dirty = true
                        return .switchWithoutSaving
                    },
                    commit: {}
                )
            },
            serialize: { work in await work() },
            isStillMounted: { true },
            removeFromServer: {
                // Both Window 1's post-alert edit and Window 3 must have saved before removal.
                XCTAssertFalse(win1.dirty)
                XCTAssertFalse(win3.dirty)
                removeCalls += 1
                return .success(())
            },
            finishCleanup: { pages in
                for p in pages { p.close() }
            },
            onError: { XCTFail("unexpected error: \($0)") }
        )

        XCTAssertTrue(removed)
        XCTAssertEqual(removeCalls, 1)
        XCTAssertEqual(promptedNames, ["Notes/b.ipynb"])
        XCTAssertEqual(guardPasses, [
            ["Notes/a.ipynb", "Notes/b.ipynb", "Notes/c.ipynb"],
            ["Notes/a.ipynb", "Notes/c.ipynb"],
        ])
        XCTAssertEqual(win1.saveCalls, 2, "Window 1 saved initially and again after Stage Manager re-edit")
        XCTAssertEqual(win2.saveCalls, 1, "Explicitly discarded Window 2 was not re-prompted")
        XCTAssertEqual(win3.saveCalls, 1, "Un-attempted Window 3 was saved rather than silently discarded")
        XCTAssertTrue(win1.closed && win2.closed && win3.closed)
    }

    /// Save-timeout scenario (#1031): when a dirty window's save returns `.timedOut`
    /// and the user chooses Remove Without Saving, it enters `approvedDiscards` and
    /// removal proceeds cleanly without looping or re-prompting.
    @MainActor
    func testMultiRootLifecycleRemoveFolderApprovesTimedOutSaveDiscardWithoutLooping() async {
        final class FakePage {
            var path: String?
            var dirty: Bool
            var saveCalls = 0
            var closed = false
            init(path: String, dirty: Bool) {
                self.path = path
                self.dirty = dirty
            }
        }

        let timedOutWin = FakePage(path: "Notes/slow.ipynb", dirty: true)
        let coordinator = SwitchSaveCoordinator(afterAlertDismiss: {})
        var guardCalls = 0
        var seenTimedOutPrompt = false
        var removeCalls = 0

        let removed = await MultiRootLifecycle.removeFolder(
            mountName: "Notes",
            openTextFiles: { [] },
            openPages: {
                [
                    MultiRootLifecycle.RemovalPage(
                        id: ObjectIdentifier(timedOutWin),
                        path: { timedOutWin.path },
                        isDirty: { timedOutWin.dirty },
                        displayName: { timedOutWin.path ?? "" },
                        save: {
                            timedOutWin.saveCalls += 1
                            return .timedOut
                        },
                        download: {},
                        close: { timedOutWin.closed = true }
                    ),
                ]
            },
            guardDirty: { targets in
                guardCalls += 1
                if guardCalls > 1 {
                    XCTFail("timed-out window was re-prompted instead of approved for discard")
                    return false
                }
                return await coordinator.guardSwitch(
                    targets: targets,
                    action: .removingFolder("Notes"),
                    askChoice: { prompt in
                        XCTAssertEqual(prompt.notebookName, "Notes/slow.ipynb")
                        XCTAssertTrue(prompt.timedOut)
                        XCTAssertEqual(prompt.discardButtonTitle, "Remove Without Saving")
                        seenTimedOutPrompt = true
                        return .switchWithoutSaving
                    },
                    commit: {}
                )
            },
            serialize: { work in await work() },
            isStillMounted: { true },
            removeFromServer: {
                removeCalls += 1
                return .success(())
            },
            finishCleanup: { pages in
                for p in pages { p.close() }
            },
            onError: { XCTFail("unexpected error: \($0)") }
        )

        XCTAssertTrue(removed)
        XCTAssertTrue(seenTimedOutPrompt)
        XCTAssertEqual(guardCalls, 1)
        XCTAssertEqual(timedOutWin.saveCalls, 1)
        XCTAssertEqual(removeCalls, 1)
        XCTAssertTrue(timedOutWin.closed)
    }

    // MARK: - Multi-Root Adapters

    func testPageRootAndLocalFileSourceResolveAcrossMounts() throws {
        let appDir = try makeFolder("Ganymede")
        let notesDir = try makeFolder("Notes")
        let appNb = try makeFile("a.ipynb", in: appDir)
        let notesNb = try makeFile("dir/b.ipynb", in: notesDir)
        let outside = try makeFile("x.ipynb", in: try makeFolder("Other"))

        let table = MountTable([
            .init(name: "Ganymede", url: appDir),
            .init(name: "Notes", url: notesDir),
        ])
        let root = PageRoot(url: appDir, mounts: table)

        XCTAssertEqual(root.resolveFile("Ganymede/a.ipynb")?.standardizedFileURL, appNb.standardizedFileURL)
        XCTAssertEqual(root.resolveFile("Notes/dir/b.ipynb")?.standardizedFileURL, notesNb.standardizedFileURL)
        XCTAssertNil(root.resolveFile("Notes/../Ganymede/a.ipynb"))
        XCTAssertEqual(
            root.files(["Ganymede/a.ipynb", "Notes/../secret.ipynb", "Notes/dir/b.ipynb"]).map(\.standardizedFileURL),
            [appNb.standardizedFileURL, notesNb.standardizedFileURL]
        )

        let source = LocalFileSource.multiRoot(table)
        XCTAssertEqual(source.serverPath(appNb), "Ganymede/a.ipynb")
        XCTAssertEqual(source.serverPath(notesNb), "Notes/dir/b.ipynb")
        XCTAssertEqual(source.serverPath(outside), "")
    }

    func testSidebarTreeSupportsMultipleMountRoots() throws {
        let appDir = try makeFolder("Ganymede")
        let appSub = try makeFolder("Ganymede/Sub")
        let appNested = try makeFile("Sub/x.ipynb", in: appDir)
        let notesDir = try makeFolder("Notes")
        let notesFile = try makeFile("note.ipynb", in: notesDir)
        let outsideFile = try makeFile("stray.ipynb", in: base)

        let subEntry = FolderEntry(url: appSub, isDirectory: true)
        let nestedEntry = FolderEntry(url: appNested, isDirectory: false)
        let notesEntry = FolderEntry(url: notesFile, isDirectory: false)
        let strayEntry = FolderEntry(url: outsideFile, isDirectory: false)
        let roots: Set<URL> = [appDir, notesDir]

        var tree = SidebarTree()
        _ = tree.listed([subEntry], in: appDir, keeping: nil, roots: roots)
        _ = tree.listed([nestedEntry], in: appSub, keeping: nestedEntry, roots: roots)
        let keptNotes = tree.listed([notesEntry], in: notesDir, keeping: notesEntry, roots: roots)

        XCTAssertEqual(keptNotes, notesEntry)
        XCTAssertTrue(tree.lists(subEntry, roots: roots))
        XCTAssertTrue(tree.lists(nestedEntry, roots: roots))
        XCTAssertTrue(tree.lists(notesEntry, roots: roots))
        XCTAssertFalse(tree.lists(strayEntry, roots: roots))
        XCTAssertNil(tree.parent(of: subEntry, roots: roots))
        XCTAssertNil(tree.parent(of: notesEntry, roots: roots))
        XCTAssertEqual(tree.parent(of: nestedEntry, roots: roots)?.url, appSub)
    }

    @MainActor
    func testSwitchSaveGuardFormatsRemoveFolderPromptAndBlocksDirtyNotebook() async {
        let guarder = SwitchSaveCoordinator(afterAlertDismiss: {})
        var seenPrompt: BlockedSwitchPrompt?
        var committed = false
        let target = SwitchSaveTarget(
            name: { "Plan" },
            save: { .failed },
            download: {}
        )

        let proceeded = await guarder.guardSwitch(
            targets: [target],
            action: .removingFolder("Notes"),
            askChoice: { prompt in
                seenPrompt = prompt
                return .switchWithoutSaving
            },
            commit: { committed = true }
        )

        XCTAssertTrue(proceeded)
        XCTAssertTrue(committed)
        XCTAssertEqual(seenPrompt?.action, .removingFolder("Notes"))
        XCTAssertEqual(seenPrompt?.discardButtonTitle, "Remove Without Saving")
        XCTAssertEqual(seenPrompt?.title, "Save “Plan” before removing “Notes”?")
    }
}
