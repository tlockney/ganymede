import XCTest

/// What a `ganymede://open` link does on iPad and iPhone (#640): opens in
/// the open folder, asks before switching to a granted one, and says how
/// to grant a folder, with the app's actions replaced by recorders.
final class LinkOpenerTests: XCTestCase {
    private var base = URL(fileURLWithPath: "/")

    override func setUpWithError() throws {
        base = FileManager.default.temporaryDirectory
            .appendingPathComponent("LinkOpenerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: base)
    }

    @discardableResult
    private func folder(_ name: String) throws -> URL {
        let url = base.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    private func file(_ name: String, in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: url)
        return url
    }

    private func real(_ url: URL) -> String { AppURL.resolvedURL(url).path }

    private func link(_ route: String, _ items: [String: String]) throws -> URL {
        var parts = URLComponents()
        parts.scheme = "ganymede"
        parts.host = route
        parts.queryItems = items.map { URLQueryItem(name: $0.key, value: $0.value) }
        return try XCTUnwrap(parts.url)
    }

    /// The open folder, a vault with a notebook at `n/a.ipynb`, and an
    /// opener whose store holds only what a test adds.
    @MainActor
    private struct Fixture {
        var root: URL
        var vault: URL
        var note: URL
        var store: LinkFolderStore
        var opener: LinkOpener
    }

    @MainActor
    private func fixture(granting: Bool) throws -> Fixture {
        let suite = "LinkOpenerTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let root = try folder("Documents")
        let vault = try folder("Vault")
        let note = try file("n/a.ipynb", in: vault)
        let store = LinkFolderStore(defaults: defaults)
        if granting { try store.add(vault) }
        return Fixture(root: root, vault: vault, note: note, store: store, opener: LinkOpener(store: store))
    }

    @MainActor
    private func switchRequest(_ notice: LinkOpener.Notice?) throws -> LinkOpener.FolderSwitch {
        guard case .switchFolder(let change)? = notice?.action else {
            XCTFail("not a folder switch: \(String(describing: notice?.title))")
            throw LinkFolderError.notGranted
        }
        return change
    }

    // MARK: Routing

    func testShortcutsCallbacksAreKeptApart() throws {
        XCTAssertTrue(LinkOpener.isShortcutsCallback(try XCTUnwrap(URL(string: "ganymede://device-callback/shortcuts/t/success?result=1"))))
        XCTAssertTrue(LinkOpener.isShortcutsCallback(try XCTUnwrap(URL(string: "ganymede://DEVICE-CALLBACK/shortcuts/t/error"))))
        XCTAssertFalse(LinkOpener.isShortcutsCallback(try XCTUnwrap(URL(string: "ganymede://open?path=/a.ipynb"))))
        XCTAssertFalse(LinkOpener.isShortcutsCallback(try XCTUnwrap(URL(string: "ganymede://x-callback-url/open?path=/a"))))
        XCTAssertFalse(LinkOpener.isShortcutsCallback(try XCTUnwrap(URL(string: "ganymede://run?path=/device-callback"))))
    }

    // MARK: Machines (#1385)

    @MainActor
    func testServerLinkOpensOnTheMatchingMachine() throws {
        let f = try fixture(granting: false)
        let other = Remote(name: "Other", serverURL: "https://other.example.com")
        let box = Remote(name: "Box", serverURL: "https://box.example.com/lab")
        var opened: [(String, String)] = []
        f.opener.handle(
            try link("open", ["server": "https://BOX.example.com:443/lab/", "notebook": "/n/a b.ipynb"]),
            root: f.root, served: f.root, openFiles: { [] },
            remotes: [other, box], openMachine: { opened.append(($0.name, $1)) }
        ) { _ in XCTFail("opened on this device") }
        XCTAssertEqual(opened.map(\.0), ["Box"])
        XCTAssertEqual(opened.map(\.1), ["n/a b.ipynb"])
        XCTAssertNil(f.opener.notice)
        XCTAssertNil(f.opener.pending)
    }

    @MainActor
    func testServerLinkWithNoMachineSaysSoAndOpensNothing() throws {
        let f = try fixture(granting: false)
        let box = Remote(name: "Box", serverURL: "https://box.example.com")
        f.opener.handle(
            try link("open", ["server": "http://box.example.com", "notebook": "a.ipynb"]),
            root: f.root, served: f.root, openFiles: { [] },
            remotes: [box], openMachine: { _, _ in XCTFail("opened") }
        ) { _ in XCTFail("opened on this device") }
        XCTAssertEqual(
            f.opener.notice?.message,
            "No connected machine uses http://box.example.com. Add it in Settings › Remotes to open this notebook."
        )
        XCTAssertNil(f.opener.pending)
    }

    @MainActor
    func testServerLinkWithBadPathOpensNothing() throws {
        let f = try fixture(granting: false)
        let box = Remote(name: "Box", serverURL: "https://box.example.com")
        f.opener.handle(
            try link("open", ["server": "https://box.example.com", "notebook": "../etc/x"]),
            root: f.root, served: f.root, openFiles: { [] },
            remotes: [box], openMachine: { _, _ in XCTFail("opened") }
        ) { _ in XCTFail("opened on this device") }
        XCTAssertNotNil(f.opener.notice)
    }

    // MARK: Opening

    @MainActor
    func testFileInTheOpenFolderOpensAtOnce() throws {
        let f = try fixture(granting: false)
        try file("a.ipynb", in: f.root)
        var shown: [String] = []
        f.opener.handle(try link("open", ["path": "a.ipynb"]), root: f.root, served: f.root, openFiles: { [] }) { shown.append($0) }
        XCTAssertEqual(shown, ["a.ipynb"])
        XCTAssertNil(f.opener.notice)
        // The folder form too, and a file under the open folder that a
        // grant inside it also holds.
        let sub = try folder("Documents/Sub")
        try file("b.ipynb", in: sub)
        try f.store.add(sub)
        f.opener.handle(try link("open", ["folder": "Sub", "file": "b.ipynb"]), root: f.root, served: f.root, openFiles: { [] }) { shown.append($0) }
        XCTAssertEqual(shown, ["a.ipynb", "Sub/b.ipynb"])
        XCTAssertNil(f.opener.notice)
    }

    @MainActor
    func testFileInAnotherGrantedFolderAsksBeforeSwitching() throws {
        let f = try fixture(granting: true)
        var shown: [String] = []
        f.opener.handle(try link("open", ["folder": "Vault", "file": "n/a.ipynb"]), root: f.root, served: f.root, openFiles: { [] }) { shown.append($0) }
        XCTAssertEqual(shown, [])
        XCTAssertEqual(f.opener.notice?.title, "Open “a” from “Vault”?")
        XCTAssertEqual(
            f.opener.notice?.message,
            "Ganymede will switch from the folder “Documents” to “Vault”. Kernels running in “Documents” stop."
        )
        let change = try switchRequest(f.opener.notice)
        XCTAssertEqual(change.apiPath, "n/a.ipynb")
        XCTAssertEqual(real(change.folder), real(f.vault))
    }

    @MainActor
    func testFileInNoGrantedFolderOffersToGrant() throws {
        let f = try fixture(granting: false)
        let request = try link("open", ["path": f.note.path])
        var shown: [String] = []
        f.opener.handle(request, root: f.root, served: f.root, openFiles: { [] }) { shown.append($0) }
        XCTAssertEqual(shown, [])
        XCTAssertEqual(f.opener.notice?.title, "Ganymede can’t open this file")
        XCTAssertEqual(f.opener.notice?.message, LinkFolderError.notGranted.errorDescription)
        guard case .grant(let again)? = f.opener.notice?.action else { return XCTFail("no grant button") }
        XCTAssertEqual(again.command, .open(path: f.note.path))
        // A missing file outside the folders gets the same answer.
        f.opener.notice = nil
        f.opener.handle(try link("open", ["path": base.appendingPathComponent("Vault/none.ipynb").path]), root: f.root, served: f.root, openFiles: { [] }) { shown.append($0) }
        XCTAssertEqual(f.opener.notice?.message, LinkFolderError.notGranted.errorDescription)
    }

    @MainActor
    func testErrorsInAGrantedFolderArePlain() throws {
        let f = try fixture(granting: true)
        try file("c.txt", in: f.vault)
        f.opener.handle(try link("open", ["folder": "Vault", "file": "c.txt"]), root: f.root, served: f.root, openFiles: { [] }) { _ in XCTFail("opened") }
        XCTAssertEqual(f.opener.notice?.title, "Ganymede couldn’t open the link")
        XCTAssertEqual(f.opener.notice?.message, LinkFolderError.notNotebook("c.txt").errorDescription)
        f.opener.handle(try link("open", ["folder": "Vault", "file": "none.ipynb"]), root: f.root, served: f.root, openFiles: { [] }) { _ in XCTFail("opened") }
        XCTAssertEqual(f.opener.notice?.message, LinkFolderError.notFound("none.ipynb").errorDescription)
    }

    @MainActor
    func testBadLinksAreReported() throws {
        let f = try fixture(granting: false)
        f.opener.handle(try link("open", [:]), root: f.root, served: f.root, openFiles: { [] }) { _ in XCTFail("opened") }
        XCTAssertEqual(f.opener.notice?.message, "The URL needs “path”.")
        f.opener.handle(try link("delete", ["path": "/a"]), root: f.root, served: f.root, openFiles: { [] }) { _ in XCTFail("opened") }
        XCTAssertEqual(f.opener.notice?.message, AppURLError.unknownRoute("delete").errorDescription)
    }

    @MainActor
    func testSettingsLinkRoutesToOpenSettingsAndRejectsInvalidTabs() throws {
        let f = try fixture(granting: false)
        var openedTabs: [SettingsTab?] = []
        f.opener.handle(
            try link("settings", ["tab": "device"]),
            root: f.root, served: f.root, openFiles: { [] },
            openSettings: { openedTabs.append($0) },
            show: { _ in XCTFail("should open Settings, not a notebook") }
        )
        XCTAssertEqual(openedTabs, [.device])
        XCTAssertNil(f.opener.notice)

        f.opener.handle(
            try link("settings", [:]),
            root: f.root, served: f.root, openFiles: { [] },
            openSettings: { openedTabs.append($0) },
            show: { _ in XCTFail("should open Settings, not a notebook") }
        )
        XCTAssertEqual(openedTabs, [.device, nil])
        XCTAssertNil(f.opener.notice)

        f.opener.handle(
            try link("settings", ["tab": "developer"]),
            root: f.root, served: f.root, openFiles: { [] },
            openSettings: { _ in XCTFail("developer tab must be refused") },
            show: { _ in XCTFail("opened") }
        )
        XCTAssertEqual(f.opener.notice?.message, AppURLError.badValue("tab", "developer").errorDescription)

        f.opener.notice = nil
        f.opener.handle(
            try link("settings", ["tab": "device", "extra": "1"]),
            root: f.root, served: f.root, openFiles: { [] },
            openSettings: { _ in XCTFail("extra params must be refused") },
            show: { _ in XCTFail("opened") }
        )
        XCTAssertEqual(f.opener.notice?.message, AppURLError.unexpectedParameter("extra").errorDescription)
    }

    @MainActor
    func testRunAndNewWorkOnlyOnTheMac() throws {
        let f = try fixture(granting: true)
        for (route, items) in [("run", ["path": "a.ipynb"]), ("new", ["dir": "x"])] {
            f.opener.notice = nil
            f.opener.handle(try link(route, items), root: f.root, served: f.root, openFiles: { [] }) { _ in XCTFail("opened") }
            XCTAssertEqual(f.opener.notice?.message, "“\(route)” links work only on the Mac.")
            XCTAssertEqual(f.opener.notice?.title, "Ganymede couldn’t open the link")
        }
    }

    // MARK: iCloud

    @MainActor
    func testAnEvictedNotebookStartsDownloading() throws {
        let suite = "LinkOpenerTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let root = try folder("Documents")
        let vault = try folder("Vault")
        try Data().write(to: vault.appendingPathComponent(".n.ipynb.icloud"))
        let store = LinkFolderStore(defaults: defaults)
        try store.add(vault)
        var started: [URL] = []
        let opener = LinkOpener(store: store, isUbiquitous: { _ in true }, startDownload: { started.append($0) })
        opener.handle(try link("open", ["folder": "Vault", "file": "n.ipynb"]), root: root, served: root, openFiles: { [] }) { _ in XCTFail("opened") }
        XCTAssertEqual(opener.notice?.message, LinkFolderError.downloading("n.ipynb").errorDescription)
        XCTAssertEqual(started.map { real($0) }, [real(vault.appendingPathComponent("n.ipynb"))])
        // Outside the folders, the same file is only not granted: no download.
        started = []
        opener.handle(try link("open", ["path": base.appendingPathComponent("Documents/../Elsewhere/n.ipynb").path]), root: root, served: root, openFiles: { [] }) { _ in }
        XCTAssertEqual(opener.notice?.message, LinkFolderError.notGranted.errorDescription)
        XCTAssertEqual(started, [])
    }

    @MainActor
    func testAStrayPlaceholderIsJustMissing() throws {
        let suite = "LinkOpenerTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let root = try folder("Documents")
        let vault = try folder("Vault")
        try Data().write(to: vault.appendingPathComponent(".n.ipynb.icloud"))
        let store = LinkFolderStore(defaults: defaults)
        try store.add(vault)
        var started: [URL] = []
        // iCloud doesn't manage it: a hidden file of that name is a file.
        let opener = LinkOpener(store: store, isUbiquitous: { _ in false }, startDownload: { started.append($0) })
        opener.handle(try link("open", ["folder": "Vault", "file": "n.ipynb"]), root: root, served: root, openFiles: { [] }) { _ in XCTFail("opened") }
        XCTAssertEqual(opener.notice?.message, LinkFolderError.notFound("n.ipynb").errorDescription)
        XCTAssertEqual(started, [])
    }

    // MARK: Switching folders

    @MainActor
    func testASwitchIsRefusedWhileATextFileIsOpen() throws {
        let f = try fixture(granting: true)
        f.opener.handle(try link("open", ["folder": "Vault", "file": "n/a.ipynb"]), root: f.root, served: f.root, openFiles: { ["/Documents/src/main.py"] }) {
            _ in XCTFail("opened")
        }
        XCTAssertEqual(f.opener.notice?.message, LinkFolderError.openFile("main.py").errorDescription)
        XCTAssertEqual(
            f.opener.notice?.message,
            "Close “main.py” first: Ganymede switches folders by restarting, and open files would save into the new folder."
        )
        guard case .dismiss? = f.opener.notice?.action else { return XCTFail("a plain notice") }
        // A notebook in the open folder doesn't need the switch.
        try file("a.ipynb", in: f.root)
        var shown: [String] = []
        f.opener.handle(try link("open", ["path": "a.ipynb"]), root: f.root, served: f.root, openFiles: { ["/Documents/src/main.py"] }) { shown.append($0) }
        XCTAssertEqual(shown, ["a.ipynb"])
    }

    @MainActor
    func testTheSwitchPathIsWorkedOutInsideTheFoldersAccess() throws {
        let f = try fixture(granting: true)
        try file("deep/er/b.ipynb", in: f.vault)
        f.opener.handle(try link("open", ["folder": "Vault", "file": "deep/er/../er/b.ipynb"]), root: f.root, served: f.root, openFiles: { [] }) { _ in }
        XCTAssertEqual(try switchRequest(f.opener.notice).apiPath, "deep/er/b.ipynb")
    }

    @MainActor
    func testNoticesAfterAPickerOrAnActionWaitForTheScheduler() throws {
        let suite = "LinkOpenerTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        let root = try folder("Documents")
        let vault = try folder("Vault")
        let note = try file("n/a.ipynb", in: vault)
        let store = LinkFolderStore(defaults: defaults)
        var queued: [@MainActor () -> Void] = []
        let opener = LinkOpener(store: store, later: { queued.append($0) })
        // Right away: a link's own answer.
        opener.handle(try link("open", ["path": note.path]), root: root, served: root, openFiles: { [] }) { _ in }
        XCTAssertEqual(opener.notice?.title, "Ganymede can’t open this file")
        XCTAssertTrue(queued.isEmpty)
        // After the picker: the retry's notice waits.
        opener.notice = nil
        opener.beginGrant(for: try AppURL(try link("open", ["path": note.path])))
        opener.picked(.success(vault), root: root, served: root, openFiles: { [] }) { _ in }
        XCTAssertNil(opener.notice)
        XCTAssertEqual(queued.count, 1)
        queued.removeFirst()()
        let change = try switchRequest(opener.notice)
        // From an alert's action: the failure waits too.
        store.remove(try XCTUnwrap(store.folders.first).id)
        opener.notice = nil
        opener.confirm(change) { _ in XCTFail("opened") }
        XCTAssertNil(opener.notice)
        XCTAssertEqual(queued.count, 1)
        queued.removeFirst()()
        XCTAssertEqual(opener.notice?.message, LinkFolderError.notGranted.errorDescription)
        // And a picker's failure.
        opener.notice = nil
        opener.picked(.failure(CocoaError(.fileReadNoPermission)), root: root, served: root, openFiles: { [] }) { _ in }
        XCTAssertNil(opener.notice)
        queued.removeFirst()()
        XCTAssertEqual(opener.notice?.title, "Ganymede couldn’t add the folder")
    }

    @MainActor
    func testALinkThatLeavesItsFolderOffersNoGrant() throws {
        let f = try fixture(granting: true)
        try file("secret.ipynb", in: base)
        f.opener.handle(try link("open", ["folder": "Vault", "file": "../secret.ipynb"]), root: f.root, served: f.root, openFiles: { [] }) {
            _ in XCTFail("opened")
        }
        XCTAssertEqual(f.opener.notice?.message, LinkFolderError.badPath("../secret.ipynb").errorDescription)
        guard case .dismiss? = f.opener.notice?.action else { return XCTFail("no Grant Access…") }
    }

    @MainActor
    func testConfirmOpensTheGrantedFolder() throws {
        let f = try fixture(granting: true)
        f.opener.handle(try link("open", ["folder": "Vault", "file": "n/a.ipynb"]), root: f.root, served: f.root, openFiles: { [] }) { _ in }
        let change = try switchRequest(f.opener.notice)
        var opened: [URL] = []
        f.opener.confirm(change) { opened.append($0) }
        XCTAssertEqual(opened.map(real), [real(f.vault)])
        XCTAssertEqual(f.opener.pending?.apiPath, "n/a.ipynb")
    }

    @MainActor
    func testConfirmAfterRevokeOpensNothing() throws {
        let f = try fixture(granting: true)
        f.opener.handle(try link("open", ["folder": "Vault", "file": "n/a.ipynb"]), root: f.root, served: f.root, openFiles: { [] }) { _ in }
        let change = try switchRequest(f.opener.notice)
        f.store.remove(try XCTUnwrap(f.store.folders.first).id)
        var opened: [URL] = []
        f.opener.confirm(change) { opened.append($0) }
        XCTAssertEqual(opened, [])
        XCTAssertNil(f.opener.pending)
        XCTAssertEqual(f.opener.notice?.message, LinkFolderError.notGranted.errorDescription)
    }

    @MainActor
    func testTheNotebookOpensWhenTheNewFoldersPageIsReady() throws {
        let f = try fixture(granting: true)
        f.opener.handle(try link("open", ["folder": "Vault", "file": "n/a.ipynb"]), root: f.root, served: f.root, openFiles: { [] }) { _ in }
        f.opener.confirm(try switchRequest(f.opener.notice)) { _ in }
        var shown: [String] = []
        // Ready while the old folder's server runs (its start was still
        // queued at a cold launch) or none does: the notebook keeps waiting.
        f.opener.pageReady(served: f.root) { shown.append($0) }
        f.opener.pageReady(served: nil) { shown.append($0) }
        XCTAssertEqual(shown, [])
        XCTAssertNotNil(f.opener.pending)
        // Then the new folder's server is up.
        f.opener.pageReady(served: f.vault) { shown.append($0) }
        XCTAssertEqual(shown, ["n/a.ipynb"])
        XCTAssertNil(f.opener.pending)
        f.opener.pageReady(served: f.vault) { shown.append($0) }
        XCTAssertEqual(shown, ["n/a.ipynb"], "once")
    }

    @MainActor
    func testAnotherRootCancelsTheWaitingNotebook() throws {
        let f = try fixture(granting: true)
        f.opener.handle(try link("open", ["folder": "Vault", "file": "n/a.ipynb"]), root: f.root, served: f.root, openFiles: { [] }) { _ in }
        f.opener.confirm(try switchRequest(f.opener.notice)) { _ in }
        // The folder the notebook waits for becoming the root keeps it.
        f.opener.rootChanged(to: f.vault)
        XCTAssertNotNil(f.opener.pending)
        f.opener.rootChanged(to: try folder("Other"))
        XCTAssertNil(f.opener.pending)
        var shown: [String] = []
        f.opener.pageReady(served: f.vault) { shown.append($0) }
        XCTAssertEqual(shown, [])
    }

    @MainActor
    func testAServerThatDoesNotStartCancelsTheWaitingNotebook() throws {
        let f = try fixture(granting: true)
        f.opener.handle(try link("open", ["folder": "Vault", "file": "n/a.ipynb"]), root: f.root, served: f.root, openFiles: { [] }) { _ in }
        f.opener.confirm(try switchRequest(f.opener.notice)) { _ in }
        // The old folder's start failing (queued at a cold launch) is
        // not this switch's.
        f.opener.startFailed(on: f.root)
        XCTAssertNotNil(f.opener.pending)
        f.opener.startFailed(on: f.vault, reason: "Ganymede was not allowed to open Vault.")
        XCTAssertNil(f.opener.pending)
        XCTAssertEqual(f.opener.notice?.message, "Ganymede was not allowed to open Vault.", "said, not dropped silently")
        var shown: [String] = []
        f.opener.pageReady(served: f.vault) { shown.append($0) }
        XCTAssertEqual(shown, [])
    }

    @MainActor
    func testANotebookInTheOpenFolderWaitsWhileItsServerStarts() throws {
        let f = try fixture(granting: true)
        // A switch to the vault was asked for (root is the vault), but the
        // running server, or none, still serves another folder: a second
        // link into the vault waits for the vault's page.
        var shown: [String] = []
        f.opener.handle(try link("open", ["folder": "Vault", "file": "n/a.ipynb"]), root: f.vault, served: f.root, openFiles: { [] }) {
            shown.append($0)
        }
        f.opener.handle(try link("open", ["folder": "Vault", "file": "n/a.ipynb"]), root: f.vault, served: nil, openFiles: { [] }) {
            shown.append($0)
        }
        XCTAssertEqual(shown, [])
        XCTAssertNil(f.opener.notice)
        f.opener.pageReady(served: f.root) { shown.append($0) }
        XCTAssertEqual(shown, [])
        f.opener.pageReady(served: f.vault) { shown.append($0) }
        XCTAssertEqual(shown, ["n/a.ipynb"])
    }

    @MainActor
    func testAParkedLinkWaitsForThisDeviceWhileAMachineShows() throws {
        let f = try fixture(granting: false)
        try file("a.ipynb", in: f.root)
        let machine = Place.machine("3F2B8C1E-AAAA-4BBB-8CCC-0123456789AB")
        // The server is restarting (nothing served): the link is parked.
        f.opener.handle(try link("open", ["path": "a.ipynb"]), root: f.root, served: nil, openFiles: { [] }) { _ in }
        XCTAssertNotNil(f.opener.pending)
        XCTAssertTrue(f.opener.waitsForThisDevice(showing: machine))
        XCTAssertFalse(f.opener.waitsForThisDevice(showing: .thisDevice))
    }

    @MainActor
    func testALinkShownAtOnceWaitsForNothing() throws {
        let f = try fixture(granting: false)
        try file("a.ipynb", in: f.root)
        let machine = Place.machine("3F2B8C1E-AAAA-4BBB-8CCC-0123456789AB")
        var shown: [String] = []
        f.opener.handle(try link("open", ["path": "a.ipynb"]), root: f.root, served: f.root, openFiles: { [] }) { shown.append($0) }
        XCTAssertEqual(shown, ["a.ipynb"])
        XCTAssertFalse(f.opener.waitsForThisDevice(showing: machine))
        XCTAssertFalse(f.opener.waitsForThisDevice(showing: .thisDevice))
    }

    @MainActor
    func testANewLinkCancelsTheWaitingNotebook() throws {
        let f = try fixture(granting: true)
        f.opener.handle(try link("open", ["folder": "Vault", "file": "n/a.ipynb"]), root: f.root, served: f.root, openFiles: { [] }) { _ in }
        f.opener.confirm(try switchRequest(f.opener.notice)) { _ in }
        f.opener.handle(try link("run", ["path": "x"]), root: f.root, served: f.root, openFiles: { [] }) { _ in }
        XCTAssertNil(f.opener.pending)
    }

    // MARK: Granting

    @MainActor
    func testPickingTheFolderKeepsItAndTriesTheLinkOnce() throws {
        let f = try fixture(granting: false)
        f.opener.handle(try link("open", ["path": f.note.path]), root: f.root, served: f.root, openFiles: { [] }) { _ in XCTFail("opened") }
        guard case .grant(let request)? = f.opener.notice?.action else { return XCTFail("no grant button") }
        f.opener.notice = nil
        f.opener.beginGrant(for: request)
        f.opener.picked(.success(f.vault), root: f.root, served: f.root, openFiles: { [] }) { _ in XCTFail("not in the open folder") }
        XCTAssertEqual(f.store.folders.map(\.name), ["Vault"])
        // Granted now, but not the open folder: the link asks to switch.
        XCTAssertEqual(try switchRequest(f.opener.notice).apiPath, "n/a.ipynb")
        // Tried once: a second pick has no link to try.
        f.opener.notice = nil
        f.opener.picked(.success(try folder("Other")), root: f.root, served: f.root, openFiles: { [] }) { _ in XCTFail("opened") }
        XCTAssertNil(f.opener.notice)
    }

    @MainActor
    func testPickingTheOpenFolderOpensTheLink() throws {
        // The folder picked holds the file and is the one the app serves:
        // the link opens at once, with no question.
        let f = try fixture(granting: false)
        f.opener.beginGrant(for: try AppURL(try link("open", ["path": f.note.path])))
        var shown: [String] = []
        f.opener.picked(.success(f.vault), root: f.vault, served: f.vault, openFiles: { [] }) { shown.append($0) }
        XCTAssertEqual(shown, ["n/a.ipynb"])
        XCTAssertEqual(f.store.folders.count, 1)
    }

    @MainActor
    func testPickingAnotherFolderAsksAgain() throws {
        let f = try fixture(granting: false)
        let request = try AppURL(try link("open", ["path": f.note.path]))
        f.opener.beginGrant(for: request)
        let other = try folder("Other")
        f.opener.picked(.success(other), root: f.root, served: f.root, openFiles: { [] }) { _ in XCTFail("opened") }
        XCTAssertEqual(f.store.folders.map(\.name), ["Other"])
        XCTAssertEqual(f.opener.notice?.title, "Ganymede can’t open this file")
        guard case .grant(let again)? = f.opener.notice?.action else { return XCTFail("no grant button") }
        XCTAssertEqual(again, request)
    }

    @MainActor
    func testPickerAnswersThatAreNotFolders() throws {
        let f = try fixture(granting: false)
        f.opener.beginGrant(for: try AppURL(try link("open", ["path": f.note.path])))
        f.opener.picked(.failure(CocoaError(.userCancelled)), root: f.root, served: f.root, openFiles: { [] }) { _ in }
        XCTAssertNil(f.opener.notice, "cancelled")
        f.opener.beginGrant(for: try AppURL(try link("open", ["path": f.note.path])))
        f.opener.picked(.failure(CocoaError(.fileReadNoPermission)), root: f.root, served: f.root, openFiles: { [] }) { _ in }
        XCTAssertEqual(f.opener.notice?.title, "Ganymede couldn’t add the folder")
        // A folder that can't be kept is reported, and the link isn't tried.
        f.opener.notice = nil
        f.opener.beginGrant(for: try AppURL(try link("open", ["path": f.note.path])))
        f.opener.picked(.success(base.appendingPathComponent("Gone")), root: f.root, served: f.root, openFiles: { [] }) { _ in XCTFail("opened") }
        XCTAssertEqual(f.opener.notice?.title, "Ganymede couldn’t add the folder")
        XCTAssertTrue(f.store.folders.isEmpty)
    }

    // MARK: Alerts

    @MainActor
    func testDismissingAnAlertKeepsANewerOne() throws {
        let f = try fixture(granting: false)
        f.opener.handle(try link("run", ["path": "x"]), root: f.root, served: f.root, openFiles: { [] }) { _ in }
        let first = try XCTUnwrap(f.opener.notice?.id)
        f.opener.handle(try link("new", ["dir": "x"]), root: f.root, served: f.root, openFiles: { [] }) { _ in }
        let second = try XCTUnwrap(f.opener.notice?.id)
        f.opener.dismiss(first)
        XCTAssertEqual(f.opener.notice?.id, second)
        f.opener.dismiss(second)
        XCTAssertNil(f.opener.notice)
    }

    // MARK: Open text files

    @MainActor
    func testOpenTextFilesCoverEveryWindow() {
        let files = OpenTextFiles()
        let a = UUID(), b = UUID()
        XCTAssertEqual(files.all, [])
        files.set(["src/main.py"], for: a)
        files.set(["notes.md", "src/main.py"], for: b)
        // Another window's file counts too, each once.
        XCTAssertEqual(files.all, ["notes.md", "src/main.py"])
        files.set([], for: b)
        XCTAssertEqual(files.all, ["src/main.py"])
        files.set([], for: a)
        XCTAssertEqual(files.all, [])
    }

    @MainActor
    func testABadPathInTheOpenFolderIsReportedAsSuch() throws {
        let f = try fixture(granting: true)
        f.opener.handle(try link("open", ["path": "~/n.ipynb"]), root: f.root, served: f.root, openFiles: { [] }) { _ in XCTFail("opened") }
        XCTAssertNotNil(f.opener.notice)
        if case .grant? = f.opener.notice?.action { XCTFail("a grant can't help a home path") }
    }

    // MARK: Multi-root (#465)

    @MainActor
    func testMultiRootOpensFromAnyMountedFolderDirectlyEvenWithOpenTextFile() throws {
        let f = try fixture(granting: false)
        try file("a.ipynb", in: f.root)
        let mounts = MountTable([
            .init(name: "Ganymede", url: f.root),
            .init(name: "Vault", url: f.vault),
        ])
        var shown: [String] = []
        // Mountless path resolves against primary mount ("Ganymede").
        f.opener.handle(
            try link("open", ["path": "a.ipynb"]),
            root: f.root, served: f.root, mounts: mounts,
            openFiles: { ["/Documents/src/main.py"] }
        ) { shown.append($0) }
        // folder= naming a mounted folder opens immediately with virtual path, no switch prompt.
        f.opener.handle(
            try link("open", ["folder": "Vault", "file": "n/a.ipynb"]),
            root: f.root, served: f.root, mounts: mounts,
            openFiles: { ["/Documents/src/main.py"] }
        ) { shown.append($0) }
        // Virtual path with mount prefix also works directly.
        f.opener.handle(
            try link("open", ["path": "Vault/n/a.ipynb"]),
            root: f.root, served: f.root, mounts: mounts,
            openFiles: { ["/Documents/src/main.py"] }
        ) { shown.append($0) }
        XCTAssertEqual(shown, ["Ganymede/a.ipynb", "Vault/n/a.ipynb", "Vault/n/a.ipynb"])
        XCTAssertNil(f.opener.notice)
    }

    @MainActor
    func testMultiRootAsksToAddUnmountedGrantedFolderAndConfirmsIntoLiveMount() async throws {
        let f = try fixture(granting: true)
        let mounts = MountTable([.init(name: "Ganymede", url: f.root)])
        var shown: [String] = []
        f.opener.handle(
            try link("open", ["folder": "Vault", "file": "n/a.ipynb"]),
            root: f.root, served: f.root, mounts: mounts,
            openFiles: { [] }
        ) { shown.append($0) }
        XCTAssertEqual(shown, [])
        let change = try switchRequest(f.opener.notice)
        XCTAssertTrue(change.addsMount)
        XCTAssertEqual(change.apiPath, "n/a.ipynb")
        XCTAssertEqual(f.opener.notice?.message, "Ganymede will add the folder “Vault” to your sidebar.")

        var addedURLs: [URL] = []
        await f.opener.confirmAddMount(
            change,
            addFolder: { url in
                addedURLs.append(url)
                return "Vault 2"
            },
            show: { shown.append($0) }
        )
        XCTAssertEqual(addedURLs.map(real), [real(f.vault)])
        XCTAssertEqual(shown, ["Vault 2/n/a.ipynb"])
    }

    @MainActor
    func testMultiRootRejectsTraversalAndOverlappingParentGrant() throws {
        let f = try fixture(granting: false)
        try file("secret.ipynb", in: base)
        let mounts = MountTable([
            .init(name: "Ganymede", url: f.root),
            .init(name: "Vault", url: f.vault),
        ])
        f.opener.handle(
            try link("open", ["folder": "Vault", "file": "../secret.ipynb"]),
            root: f.root, served: f.root, mounts: mounts,
            openFiles: { [] }
        ) { _ in XCTFail("opened") }
        XCTAssertEqual(f.opener.notice?.message, LinkFolderError.badPath("../secret.ipynb").errorDescription)

        // Granting the parent of a mounted folder cannot be added as a second overlapping mount.
        try f.store.add(base)
        f.opener.notice = nil
        f.opener.handle(
            try link("open", ["path": base.appendingPathComponent("secret.ipynb").path]),
            root: f.root, served: f.root, mounts: mounts,
            openFiles: { [] }
        ) { _ in XCTFail("opened") }
        XCTAssertEqual(f.opener.notice?.title, "Ganymede couldn’t open the link")
        guard case .dismiss? = f.opener.notice?.action else { return XCTFail("expected dismiss notice for overlap") }
    }

    @MainActor
    func testMultiRootColdLaunchGrantedParentWrappingMountOpensOnPageReady() throws {
        let f = try fixture(granting: false)
        // Granted parent folder `base` wraps already-mounted child `Vault`.
        try f.store.add(base)
        let mounts = MountTable([
            .init(name: "Ganymede", url: f.root),
            .init(name: "Vault", url: f.vault),
        ])
        var shown: [String] = []
        // Cold launch (`served == nil`) link via the wrapping parent grant.
        f.opener.handle(
            try link("open", ["folder": base.lastPathComponent, "file": "Vault/n/a.ipynb"]),
            root: f.root, served: nil, mounts: mounts,
            openFiles: { [] }
        ) { shown.append($0) }
        XCTAssertEqual(shown, [])
        XCTAssertNotNil(f.opener.pending)

        // Once the multi-root server comes up, pageReady matches the mounted virtual path.
        f.opener.pageReady(served: f.root, mounts: mounts) { shown.append($0) }
        XCTAssertEqual(shown, ["Vault/n/a.ipynb"])
        XCTAssertNil(f.opener.pending)
    }

    @MainActor
    func testMultiRootColdLaunchServerStartFailureClearsPickedMountPendingLink() throws {
        let f = try fixture(granting: false)
        let mounts = MountTable([
            .init(name: "Ganymede", url: f.root),
            .init(name: "Vault", url: f.vault),
        ])
        var shown: [String] = []
        // Cold launch link targeting picked mount `Vault` while multi-root server is starting.
        f.opener.handle(
            try link("open", ["folder": "Vault", "file": "n/a.ipynb"]),
            root: f.root, served: nil, mounts: mounts,
            openFiles: { [] }
        ) { shown.append($0) }
        XCTAssertNotNil(f.opener.pending)

        // Server boot fails reporting `model.failedRoot = f.root` (Ganymede, not Vault).
        f.opener.startFailed(on: f.root, reason: "Port unavailable.")
        XCTAssertNil(f.opener.pending, "pending multi-root link must clear on server start failure")
        XCTAssertEqual(f.opener.notice?.message, "Port unavailable.")
        f.opener.pageReady(served: f.root, mounts: mounts) { shown.append($0) }
        XCTAssertEqual(shown, [])
    }

    @MainActor
    func testMultiRootSettingsLinkDispatchesOpenSettings() throws {
        let f = try fixture(granting: false)
        let mounts = MountTable([
            .init(name: "Ganymede", url: f.root),
            .init(name: "Vault", url: f.vault),
        ])
        var tabs: [SettingsTab?] = []
        var shown: [String] = []
        f.opener.handle(
            try link("settings", ["tab": "device"]),
            root: f.root, served: f.root, mounts: mounts,
            openFiles: { [] },
            openSettings: { tabs.append($0) },
            show: { shown.append($0) }
        )
        f.opener.handle(
            try link("settings", [:]),
            root: f.root, served: f.root, mounts: mounts,
            openFiles: { [] },
            openSettings: { tabs.append($0) },
            show: { shown.append($0) }
        )
        XCTAssertEqual(tabs, [.device, nil])
        XCTAssertEqual(shown, [])
        XCTAssertNil(f.opener.notice)
    }

    /// `handle` defaults `remotes` to [] and `openMachine` to a no-op, so
    /// a server link only reaches a machine if ContentView passes both
    /// (#1385).
    func testContentViewPassesRemotesAndOpenMachineToLinks() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // GanymedeTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // apple
            .appendingPathComponent("Sources/Ganymede", isDirectory: true)
        let source = try String(
            contentsOf: sources.appendingPathComponent("ContentView.swift"), encoding: .utf8)
        XCTAssertTrue(source.contains("remotes: model.remotes,\n                    openMachine: showMachineNotebook,"))
        XCTAssertTrue(source.contains("func showMachineNotebook("))
    }
}
