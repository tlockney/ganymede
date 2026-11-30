import DeviceBridge
import XCTest

// The share extension's notebook list and input (#435, a spike).
final class ShareNotebooksTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("share-\(UUID().uuidString)")
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    func testOffersACopyKeyedByTheOriginalPath() throws {
        let original = folder.appendingPathComponent("src/Tidy Text.ipynb")
        try FileManager.default.createDirectory(at: original.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("one".utf8).write(to: original)
        let store = ShareNotebooks(folder: folder.appendingPathComponent("Share"))

        let entry = try store.add(original)
        XCTAssertEqual(entry.name, "Tidy Text")
        XCTAssertEqual(entry.path, original.standardizedFileURL.path)
        XCTAssertEqual(store.list(), [entry])

        // Offering it again refreshes the copy, not the list.
        try Data("two".utf8).write(to: original)
        XCTAssertEqual(try store.add(original), entry)
        XCTAssertEqual(store.list().count, 1)
        XCTAssertEqual(try store.data(for: entry), Data("two".utf8))

        try store.remove(entry.id)
        XCTAssertEqual(store.list(), [])
        XCTAssertThrowsError(try store.data(for: entry))
    }

    func testRefreshUpdatesOfferedCopyAndLeavesNonOfferedAlone() throws {
        let offered = folder.appendingPathComponent("src/Offered.ipynb")
        let other = folder.appendingPathComponent("src/Other.ipynb")
        try FileManager.default.createDirectory(at: offered.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("v1".utf8).write(to: offered)
        try Data("other".utf8).write(to: other)
        let store = ShareNotebooks(folder: folder.appendingPathComponent("Share"))

        // Fast no-op on an empty store: nothing created.
        XCTAssertFalse(try store.refresh(at: offered))
        XCTAssertFalse(FileManager.default.fileExists(atPath: store.folder.path))

        let entry = try store.add(offered)
        XCTAssertEqual(try store.data(for: entry), Data("v1".utf8))

        // Non-offered notebook is a no-op.
        XCTAssertFalse(try store.refresh(at: other))
        XCTAssertEqual(store.list(), [entry])

        // Saving the original refreshes the stored copy.
        try Data("v2".utf8).write(to: offered)
        XCTAssertTrue(try store.refresh(at: offered))
        XCTAssertEqual(store.list(), [entry])
        XCTAssertEqual(try store.data(for: entry), Data("v2".utf8))

        // Refresh also matches across symlink / canonical path spellings (e.g. /var vs /private/var).
        let link = folder.appendingPathComponent("src/Linked.ipynb")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: offered)
        let linkedStore = ShareNotebooks(folder: folder.appendingPathComponent("ShareLink"))
        let linkedEntry = try linkedStore.add(link)
        try Data("v3".utf8).write(to: offered)
        let canonical = URL(fileURLWithPath: FileStamp.canonical(offered))
        XCTAssertTrue(try linkedStore.refresh(at: canonical))
        XCTAssertEqual(try linkedStore.data(for: linkedEntry), Data("v3".utf8))
    }

    func testMoveUpdatesSingleFilePathNameAndCopy() throws {
        let dir = folder.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let oldURL = dir.appendingPathComponent("Tidy Text.ipynb")
        let newURL = dir.appendingPathComponent("Clean Text.ipynb")
        let customOld = dir.appendingPathComponent("Raw.ipynb")
        let customNew = dir.appendingPathComponent("Processed.ipynb")
        try Data("v1".utf8).write(to: oldURL)
        try Data("c1".utf8).write(to: customOld)

        let store = ShareNotebooks(folder: folder.appendingPathComponent("Share"))
        let defaultNamed = try store.add(oldURL)
        let customNamed = try store.add(customOld, name: "My Custom Tool")

        // Moving to the same path or moving an unrelated path does nothing.
        XCTAssertFalse(try store.move(from: oldURL, to: oldURL))
        XCTAssertFalse(try store.move(from: dir.appendingPathComponent("Unrelated.ipynb"), to: dir.appendingPathComponent("Other.ipynb")))

        // Rename on disk (with updated content as open-notebook rename saves first).
        try FileManager.default.moveItem(at: oldURL, to: newURL)
        try Data("v2".utf8).write(to: newURL)
        XCTAssertTrue(try store.move(from: oldURL, to: newURL))

        let movedDefault = try XCTUnwrap(store.list().first { $0.id == defaultNamed.id })
        XCTAssertEqual(movedDefault.path, newURL.standardizedFileURL.path)
        XCTAssertEqual(movedDefault.name, "Clean Text")
        XCTAssertEqual(try store.data(for: movedDefault), Data("v2".utf8))

        // Custom display name is preserved when renaming the file.
        try FileManager.default.moveItem(at: customOld, to: customNew)
        XCTAssertTrue(try store.move(from: customOld, to: customNew))
        let movedCustom = try XCTUnwrap(store.list().first { $0.id == customNamed.id })
        XCTAssertEqual(movedCustom.path, customNew.standardizedFileURL.path)
        XCTAssertEqual(movedCustom.name, "My Custom Tool")
    }

    func testMoveUpdatesParentFolderAndRespectsSlashBoundary() throws {
        let base = folder.appendingPathComponent("workspace")
        let files = [
            base.appendingPathComponent("b/One.ipynb"),
            base.appendingPathComponent("b/nested/Two.ipynb"),
            base.appendingPathComponent("bar.ipynb"),
            base.appendingPathComponent("b2/Three.ipynb"),
        ]
        for file in files {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(file.lastPathComponent.utf8).write(to: file)
        }
        let store = ShareNotebooks(folder: folder.appendingPathComponent("Share"))
        let one = try store.add(files[0])
        let two = try store.add(files[1])
        let bar = try store.add(files[2])
        let three = try store.add(files[3])

        let oldFolder = base.appendingPathComponent("b")
        let newFolder = base.appendingPathComponent("d")
        XCTAssertTrue(try store.move(from: oldFolder, to: newFolder))

        let byID = Dictionary(uniqueKeysWithValues: store.list().map { ($0.id, $0) })
        XCTAssertEqual(byID[one.id]?.path, newFolder.appendingPathComponent("One.ipynb").standardizedFileURL.path)
        XCTAssertEqual(byID[one.id]?.name, "One")
        XCTAssertEqual(byID[two.id]?.path, newFolder.appendingPathComponent("nested/Two.ipynb").standardizedFileURL.path)
        XCTAssertEqual(byID[two.id]?.name, "Two")
        // Negative boundary checks: /a/b must NOT match /a/bar.ipynb or /a/b2/Three.ipynb.
        XCTAssertEqual(byID[bar.id]?.path, files[2].standardizedFileURL.path)
        XCTAssertEqual(byID[three.id]?.path, files[3].standardizedFileURL.path)
    }

    func testMoveMatchesCanonicalAncestorAfterOriginalMovedAway() throws {
        let realRoot = folder.appendingPathComponent("real")
        let linkRoot = folder.appendingPathComponent("link")
        let realTrips = realRoot.appendingPathComponent("trips")
        try FileManager.default.createDirectory(at: realTrips, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkRoot, withDestinationURL: realRoot)
        let linkFile = linkRoot.appendingPathComponent("trips/Plan.ipynb")
        try Data("plan".utf8).write(to: realTrips.appendingPathComponent("Plan.ipynb"))

        let store = ShareNotebooks(folder: folder.appendingPathComponent("Share"))
        let entry = try store.add(linkFile)

        // Move the real folder so `linkRoot/trips` no longer exists on disk.
        let realTravel = realRoot.appendingPathComponent("travel")
        try FileManager.default.moveItem(at: realTrips, to: realTravel)
        let canonicalOld = FileStamp.canonical(realRoot) + "/trips"
        let canonicalNew = FileStamp.canonical(realRoot) + "/travel"
        XCTAssertTrue(try store.move(from: canonicalOld, to: canonicalNew))
        let updated = try XCTUnwrap(store.list().first { $0.id == entry.id })
        XCTAssertEqual(updated.path, canonicalNew + "/Plan.ipynb")
    }

    func testMoveDisplacesStaleEntryAtDestination() throws {
        let dir = folder.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let oldURL = dir.appendingPathComponent("Old.ipynb")
        let newURL = dir.appendingPathComponent("New.ipynb")
        try Data("old-body".utf8).write(to: oldURL)
        try Data("stale-body".utf8).write(to: newURL)

        let store = ShareNotebooks(folder: folder.appendingPathComponent("Share"))
        let oldEntry = try store.add(oldURL)
        let staleEntry = try store.add(newURL)
        XCTAssertEqual(store.list().count, 2)

        try FileManager.default.removeItem(at: newURL)
        try FileManager.default.moveItem(at: oldURL, to: newURL)
        XCTAssertTrue(try store.move(from: oldURL, to: newURL))

        XCTAssertEqual(store.list().count, 1)
        XCTAssertEqual(store.list().first?.id, oldEntry.id)
        XCTAssertEqual(store.list().first?.path, newURL.standardizedFileURL.path)
        XCTAssertEqual(try store.data(for: try XCTUnwrap(store.list().first)), Data("old-body".utf8))
        XCTAssertThrowsError(try store.data(for: staleEntry), "displaced copy removed")
    }

    func testMoveRejectsEmptyAndRootOldOrNewPaths() throws {
        let dir = folder.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let notebook = dir.appendingPathComponent("Keep.ipynb")
        try Data("keep".utf8).write(to: notebook)

        let store = ShareNotebooks(folder: folder.appendingPathComponent("Share"))
        let entry = try store.add(notebook)
        // Seed a synthetic root entry so deleting `old != "/"` alone fails this test.
        let rootEntry = ShareNotebook(id: "root.ipynb", name: "Root", path: "/")
        try Data("root".utf8).write(to: store.folder.appendingPathComponent(rootEntry.id))
        try JSONEncoder().encode([entry, rootEntry]).write(to: store.folder.appendingPathComponent("notebooks.json"))

        XCTAssertFalse(try store.move(from: "", to: "/moved"), "empty old path must be rejected")
        XCTAssertFalse(try store.move(from: "/", to: "/moved"), "root old path must be rejected")
        XCTAssertFalse(try store.move(from: entry.path, to: ""), "empty new path must be rejected")
        XCTAssertFalse(try store.move(from: dir.standardizedFileURL.path, to: "/"), "root new path must be rejected")

        let byID = Dictionary(uniqueKeysWithValues: store.list().map { ($0.id, $0.path) })
        XCTAssertEqual(byID[entry.id], entry.path)
        XCTAssertEqual(byID[rootEntry.id], "/")
    }

    func testMoveDisplacesStaleEntryStoredUnderSymlinkSpelling() throws {
        let realRoot = folder.appendingPathComponent("real")
        let linkRoot = folder.appendingPathComponent("link")
        try FileManager.default.createDirectory(at: realRoot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: linkRoot, withDestinationURL: realRoot)

        let oldReal = realRoot.appendingPathComponent("Old.ipynb")
        let newReal = realRoot.appendingPathComponent("New.ipynb")
        let newLink = linkRoot.appendingPathComponent("New.ipynb")
        try Data("old".utf8).write(to: oldReal)
        try Data("stale".utf8).write(to: newReal)

        let store = ShareNotebooks(folder: folder.appendingPathComponent("Share"))
        let oldEntry = try store.add(oldReal)
        let staleLinkEntry = try store.add(newLink)
        XCTAssertEqual(store.list().count, 2)

        try FileManager.default.removeItem(at: newReal)
        try FileManager.default.moveItem(at: oldReal, to: newReal)
        XCTAssertTrue(try store.move(from: oldReal, to: newReal))

        XCTAssertEqual(store.list().count, 1)
        XCTAssertEqual(store.list().first?.id, oldEntry.id)
        XCTAssertThrowsError(try store.data(for: staleLinkEntry), "canonical duplicate at destination removed")
    }

    func testMutationsPostDidChangeNotification() throws {
        let dir = folder.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let original = dir.appendingPathComponent("Notify.ipynb")
        let renamed = dir.appendingPathComponent("Renamed.ipynb")
        try Data("v1".utf8).write(to: original)

        let store = ShareNotebooks(folder: folder.appendingPathComponent("Share"))
        var notifications = 0
        let token = NotificationCenter.default.addObserver(
            forName: ShareNotebooks.didChangeNotification,
            object: nil,
            queue: nil
        ) { _ in
            notifications += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        let entry = try store.add(original)
        XCTAssertEqual(notifications, 1, "add posts notification")

        try Data("v2".utf8).write(to: original)
        XCTAssertTrue(try store.refresh(at: original))
        XCTAssertEqual(notifications, 2, "refresh with changed bytes posts notification")

        // No-op refresh with identical bytes does not spam notifications.
        XCTAssertTrue(try store.refresh(at: original))
        XCTAssertEqual(notifications, 2)

        try FileManager.default.moveItem(at: original, to: renamed)
        XCTAssertTrue(try store.move(from: original, to: renamed))
        XCTAssertEqual(notifications, 3, "move posts notification")

        try store.remove(entry.id)
        XCTAssertEqual(notifications, 4, "remove posts notification")
    }

    @MainActor
    func testSidebarLocalMoveResolvesThisDeviceThisMacAndIgnoresRemoteMachines() throws {
        let root = folder.appendingPathComponent("Notebooks")
        let trips = root.appendingPathComponent("trips")
        try FileManager.default.createDirectory(at: trips, withIntermediateDirectories: true)
        let notebook = trips.appendingPathComponent("Plan.ipynb")
        try Data("plan".utf8).write(to: notebook)

        let store = ShareNotebooks(folder: folder.appendingPathComponent("Share"))
        let entry = try store.add(notebook)

        // Background Server (.thisMac): sidebar uses ganymede-machine:// URLs; localMovePath
        // joins serverPath onto thisMacRoot so closed-notebook and folder renames sync.
        let machineOld = try XCTUnwrap(FolderEntry.machineURL("this-mac", path: "trips"))
        let machineNew = try XCTUnwrap(FolderEntry.machineURL("this-mac", path: "travel"))
        Place.notifyLocalMove(
            in: .thisMac("this-mac"),
            from: machineOld, oldServerPath: "trips",
            to: machineNew, newServerPath: "travel",
            thisMacRoot: root
        ) { old, new in
            _ = try? store.move(from: old, to: new)
        }
        XCTAssertEqual(
            store.list().first?.path,
            root.appendingPathComponent("travel/Plan.ipynb").standardizedFileURL.path
        )

        // .thisMac without a known root does not fire.
        var firedWithoutRoot = false
        Place.notifyLocalMove(
            in: .thisMac("this-mac"),
            from: machineOld, oldServerPath: "trips",
            to: machineNew, newServerPath: "travel",
            thisMacRoot: nil
        ) { _, _ in firedWithoutRoot = true }
        XCTAssertFalse(firedWithoutRoot)

        // Remote machine (.machine) never fires local moves — even if given a file:// URL.
        XCTAssertNil(
            Place.machine("remote").localMovePath(
                url: root.appendingPathComponent("travel/Plan.ipynb"),
                serverPath: "travel/Plan.ipynb",
                thisMacRoot: root
            )
        )
        // .thisMac with empty or root-only serverPath returns nil.
        let machineRoot = try XCTUnwrap(FolderEntry.machineURL("this-mac", path: ""))
        XCTAssertNil(Place.thisMac("this-mac").localMovePath(url: machineRoot, serverPath: "", thisMacRoot: root))
        XCTAssertNil(Place.thisMac("this-mac").localMovePath(url: machineRoot, serverPath: "/", thisMacRoot: root))

        let remoteOld = try XCTUnwrap(FolderEntry.machineURL("remote", path: "travel"))
        let remoteNew = try XCTUnwrap(FolderEntry.machineURL("remote", path: "elsewhere"))
        Place.notifyLocalMove(
            in: .machine("remote"),
            from: remoteOld, oldServerPath: "travel",
            to: remoteNew, newServerPath: "elsewhere",
            thisMacRoot: root
        ) { old, new in
            _ = try? store.move(from: old, to: new)
        }
        XCTAssertEqual(
            store.list().first?.path,
            root.appendingPathComponent("travel/Plan.ipynb").standardizedFileURL.path
        )

        // .thisDevice with file URLs resolves directly.
        let localOld = root.appendingPathComponent("travel/Plan.ipynb")
        let localNew = root.appendingPathComponent("travel/Final.ipynb")
        Place.notifyLocalMove(
            in: .thisDevice,
            from: localOld, oldServerPath: "travel/Plan.ipynb",
            to: localNew, newServerPath: "travel/Final.ipynb"
        ) { old, new in
            _ = try? store.move(from: old, to: new)
        }
        XCTAssertEqual(store.list().first?.id, entry.id)
        XCTAssertEqual(store.list().first?.path, localNew.standardizedFileURL.path)
        XCTAssertEqual(store.list().first?.name, "Final")
    }

    @MainActor
    func testLocalSaveNotificationRefreshesOfferedShareNotebookLocallyOnly() throws {
        let root = folder.appendingPathComponent("Local")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let notebook = root.appendingPathComponent("Saved.ipynb")
        try Data("v1".utf8).write(to: notebook)

        let store = ShareNotebooks(folder: folder.appendingPathComponent("Share"))
        let entry = try store.add(notebook)
        let pageRoot = PageRoot(url: root)

        try Data("v2".utf8).write(to: notebook)
        // Clean->clean, dirty->dirty, empty/nil path, and remote machine saves do not trigger.
        var called = false
        DocumentEffects.notifyLocalSave(wasDirty: false, isDirty: false, path: "Saved.ipynb", in: .thisDevice, pageRoot: pageRoot) { _ in
            called = true
        }
        DocumentEffects.notifyLocalSave(wasDirty: true, isDirty: true, path: "Saved.ipynb", in: .thisDevice, pageRoot: pageRoot) { _ in
            called = true
        }
        DocumentEffects.notifyLocalSave(wasDirty: true, isDirty: false, path: "", in: .thisDevice, pageRoot: pageRoot) { _ in
            called = true
        }
        DocumentEffects.notifyLocalSave(wasDirty: true, isDirty: false, path: nil, in: .thisDevice, pageRoot: pageRoot) { _ in
            called = true
        }
        DocumentEffects.notifyLocalSave(wasDirty: true, isDirty: false, path: "Saved.ipynb", in: .machine("remote"), pageRoot: pageRoot) { _ in
            called = true
        }
        XCTAssertFalse(called)
        XCTAssertEqual(try store.data(for: entry), Data("v1".utf8))

        // Local dirty->clean refreshes the copy.
        DocumentEffects.notifyLocalSave(wasDirty: true, isDirty: false, path: "Saved.ipynb", in: .thisDevice, pageRoot: pageRoot) {
            _ = try? store.refresh(at: $0)
        }
        XCTAssertEqual(try store.data(for: entry), Data("v2".utf8))

        // Multi-root PageRoot resolves mounted paths and ignores unknown/traversal paths (#465).
        let mountB = folder.appendingPathComponent("MountB", isDirectory: true)
        try FileManager.default.createDirectory(at: mountB, withIntermediateDirectories: true)
        let mounted = mountB.appendingPathComponent("Note.ipynb")
        try Data("m1".utf8).write(to: mounted)
        let multiRoot = PageRoot(
            url: root,
            mounts: MountTable([.init(name: "Ganymede", url: root), .init(name: "Notes", url: mountB)])
        )
        var resolvedURLs: [URL] = []
        DocumentEffects.notifyLocalSave(wasDirty: true, isDirty: false, path: "Unknown/Note.ipynb", in: .thisDevice, pageRoot: multiRoot) {
            resolvedURLs.append($0)
        }
        DocumentEffects.notifyLocalSave(wasDirty: true, isDirty: false, path: "Notes/../Local/Saved.ipynb", in: .thisDevice, pageRoot: multiRoot) {
            resolvedURLs.append($0)
        }
        DocumentEffects.notifyLocalSave(wasDirty: true, isDirty: false, path: "Notes/Note.ipynb", in: .thisDevice, pageRoot: multiRoot) {
            resolvedURLs.append($0)
        }
        XCTAssertEqual(resolvedURLs.map(\.standardizedFileURL.path), [mounted.standardizedFileURL.path])
    }

    func testInputTakesTheFirstTextAndLinkAndEveryFile() {
        let input = ShareInput.input([
            .text("first"), .link(URL(string: "https://a.test")!), .text("second"),
            .file(name: "a.txt", type: "text/plain", data: Data("a".utf8)),
            .link(URL(string: "https://b.test")!),
            .file(name: "b.png", type: "image/png", data: Data([1])),
            .file(name: "big", type: "", data: Data(count: DeviceBridge.maxBinaryBytes + 1)),
        ])
        XCTAssertEqual(input.text, "first")
        XCTAssertEqual(input.url, URL(string: "https://a.test"))
        XCTAssertEqual(input.files.map(\.name), ["a.txt", "b.png"])
    }

    func testFilesTogetherStayWithin16MiB() {
        let half = Data(count: DeviceBridge.maxBinaryBytes / 2)
        let input = ShareInput.input([
            .file(name: "1", type: "", data: half), .file(name: "2", type: "", data: half),
            .file(name: "3", type: "", data: Data([1])),
        ])
        XCTAssertEqual(input.files.map(\.name), ["1", "2"])
    }

    func testReadsAFileOnlyWithinTheBudget() throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("photo.png")
        try Data(count: 10).write(to: file)
        XCTAssertEqual(ShareInput.file(at: file, budget: 10), .file(name: "photo.png", type: "image/png", data: Data(count: 10)))
        XCTAssertNil(ShareInput.file(at: file, budget: 9))
        XCTAssertNil(ShareInput.file(at: folder.appendingPathComponent("missing"), budget: 10))
    }

    func testTheLedgerMovesToTheGroupOnce() throws {
        let appSuite = "app-\(UUID().uuidString)", groupSuite = "group-\(UUID().uuidString)"
        let app = try XCTUnwrap(UserDefaults(suiteName: appSuite))
        let group = try XCTUnwrap(UserDefaults(suiteName: groupSuite))
        defer {
            app.removePersistentDomain(forName: appSuite)
            group.removePersistentDomain(forName: groupSuite)
        }
        let rows = [["notebook": "/n.ipynb", "capability": "location", "answer": "always"]]
        app.set(rows, forKey: AppGroup.ledgerKey)

        AppGroup.copyOnce(AppGroup.ledgerKey, from: app, to: group)
        XCTAssertEqual(group.array(forKey: AppGroup.ledgerKey) as? [[String: String]], rows)
        XCTAssertNil(app.object(forKey: AppGroup.ledgerKey))

        // A revoke in the group isn't undone by rows the app kept since.
        group.set([[String: String]](), forKey: AppGroup.ledgerKey)
        app.set(rows, forKey: AppGroup.ledgerKey)
        AppGroup.copyOnce(AppGroup.ledgerKey, from: app, to: group)
        XCTAssertEqual(group.array(forKey: AppGroup.ledgerKey)?.count, 0)
        XCTAssertNil(app.object(forKey: AppGroup.ledgerKey))
    }

    func testABuildWithNoTeamHasNoGroup() {
        let app = "com.ganymede-server.Ganymede"
        XCTAssertNil(AppGroup.usable(app, bundleID: app))
        XCTAssertNil(AppGroup.usable("", bundleID: app))
        XCTAssertNil(AppGroup.usable(nil, bundleID: app))
        XCTAssertEqual(AppGroup.usable("group.\(app)", bundleID: app), "group.\(app)")
        #if os(macOS)
        XCTAssertNil(AppGroup.usable(app, bundleID: "\(app).Share"))
        XCTAssertEqual(AppGroup.usable("ABCDE12345.\(app)", bundleID: app), "ABCDE12345.\(app)")
        #endif
    }

    @MainActor
    func testNoGroupInATestBundle() {
        XCTAssertNil(AppGroup.id)
        XCTAssertNil(AppGroup.ledgerStore())
        XCTAssertNil(AppGroup.keychainAccessGroup)
    }

    func testKeychainAccessGroupRequiresTeamPrefix() {
        XCTAssertNil(AppGroup.usableKeychainGroup(nil))
        XCTAssertNil(AppGroup.usableKeychainGroup(""))
        XCTAssertNil(AppGroup.usableKeychainGroup("ganymede.device"))
        XCTAssertEqual(AppGroup.usableKeychainGroup("ABCDE12345.ganymede.device"), "ABCDE12345.ganymede.device")
    }

    @MainActor
    func testShareBridgeAndShareModelRegisterSecrets() {
        let bridge = ShareBridge.make(ledgerStore: MemoryLedgerStore())
        for method in [
            "secrets.get",
            "secrets.set",
            "secrets.delete",
            "secrets.list",
            "secrets.authorizationStatus",
            "secrets.requestAuthorization",
        ] {
            XCTAssertTrue(bridge.capabilities.contains(method), "ShareBridge.make should register \(method)")
            XCTAssertTrue(ShareModel.bridge.capabilities.contains(method), "ShareModel.bridge should register \(method)")
        }
    }

    /// #1012: The Share extension's `ShareBridge.make` (used by `ShareModel.bridge`)
    /// registers `device.vision` (headless-capable, no permission trio) and never
    /// exposes it via `deviceRemote`.
    @MainActor
    func testShareBridgeExposesVisionHeadlessAndNotRemote() {
        let bridge = ShareBridge.make(ledgerStore: MemoryLedgerStore())
        XCTAssertTrue(bridge.capabilities.contains("vision.recognizeText"))
        XCTAssertTrue(bridge.capabilities.contains("vision.barcodes"))
        XCTAssertFalse(bridge.capabilities.contains("vision.authorizationStatus"))
        XCTAssertFalse(bridge.capabilities.contains("vision.requestAuthorization"))

        XCTAssertTrue(ShareModel.bridge.capabilities.contains("vision.recognizeText"))
        XCTAssertTrue(ShareModel.bridge.capabilities.contains("vision.barcodes"))

        let headless = bridge.engineDevice(headless: true)
        XCTAssertTrue(headless.allows("vision.recognizeText"))
        XCTAssertTrue(headless.allows("vision.barcodes"))

        var remoteHello: [String: Any]?
        bridge.respondRemote(to: ["owner": 1, "method": "hello", "params": [:]]) { remoteHello = $0 }
        let remoteCaps = (remoteHello?["result"] as? [String: Any])?["capabilities"] as? [String] ?? []
        XCTAssertFalse(remoteCaps.contains("vision.recognizeText"))
        XCTAssertFalse(remoteCaps.contains("vision.barcodes"))

        var remoteText: [String: Any]?
        bridge.respondRemote(to: ["id": 1, "owner": 1, "method": "vision.recognizeText", "params": [:]]) { remoteText = $0 }
        XCTAssertEqual((remoteText?["error"] as? [String: Any])?["code"] as? String, "unavailable")

        var remoteBarcodes: [String: Any]?
        bridge.respondRemote(to: ["id": 2, "owner": 1, "method": "vision.barcodes", "params": [:]]) { remoteBarcodes = $0 }
        XCTAssertEqual((remoteBarcodes?["error"] as? [String: Any])?["code"] as? String, "unavailable")
    }

    /// #1014: `ShareBridge.make` registers `device.maps` for headless Share Sheet
    /// runs on both macOS and iOS/iPadOS without requiring a ledger grant.
    @MainActor
    func testShareBridgeExposesMapsForHeadlessRuns() {
        let bridge = ShareBridge.make(ledgerStore: MemoryLedgerStore())
        let headless = bridge.engineDevice(headless: true)
        for method in ["maps.search", "maps.directions", "maps.travelTime"] {
            XCTAssertTrue(bridge.capabilities.contains(method), "ShareBridge should expose \(method)")
            XCTAssertTrue(headless.allows(method), "ShareBridge headless engine should allow \(method)")
        }
    }
}
