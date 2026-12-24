import Foundation
#if os(macOS)
import ServiceManagement
#endif
import XCTest

/// What a saved tab set restores to (#1224): moved, trashed and missing
/// notebooks, the background server on and off, machines removed from
/// Settings, the selection, and sets saved by earlier builds.
final class RestoredTabsTests: XCTestCase {
    private typealias Tab = RestorableTabSet.SavedTab
    private typealias File = RestorableTabSet.SavedFile

    private let machine = "3F2B8C1E-AAAA-4BBB-8CCC-0123456789AB"
    private let mount = ThisMacServer.backgroundMountID
    private let bookmark = Data("bookmark".utf8)

    /// A Mac with these files, where the bookmark finds `moved`. `server`
    /// is the root of an on and verified background server.
    private func environment(
        files: Set<String> = [], moved: String? = nil,
        machines: Set<String> = [], sshHosts: Set<UUID> = [], server: String? = nil,
        verified: Set<String> = []
    ) -> RestoredTabs.Environment {
        let mount = mount
        return RestoredTabs.Environment(
            fileExists: { files.contains($0) },
            resolveBookmark: { _ in moved.map { URL(fileURLWithPath: $0, isDirectory: false) } },
            isKnownMachine: { $0 == mount ? server != nil : machines.contains($0) },
            isSSHHost: { sshHosts.contains($0) },
            isVerifiedThisMac: { verified.contains($0) },
            routeLocal: { target in
                guard let server, case .file(let url) = target, url.path.hasPrefix(server + "/") else {
                    return target
                }
                return WindowTarget.machine(mount, path: String(url.path.dropFirst(server.count)), isFolder: false)
                    ?? target
            }
        )
    }

    private func fileTarget(_ path: String) -> WindowTarget {
        .file(URL(fileURLWithPath: path, isDirectory: false))
    }

    private func background(_ path: String) throws -> WindowTarget {
        try XCTUnwrap(WindowTarget.machine(mount, path: path, isFolder: false))
    }

    private func saved(_ path: String, sidebar: String = "/nb") -> Tab {
        .page(target: fileTarget(path), sidebarRoot: sidebar, file: File(path: path, bookmark: bookmark))
    }

    private func restore(_ tabs: [Tab], selected: Int = 0, in env: RestoredTabs.Environment) -> RestoredTabs.Restored {
        RestoredTabs.restore(RestorableTabSet(tabs: tabs, selectedIndex: selected), in: env)
    }

    private func only(_ tab: Tab, in env: RestoredTabs.Environment) -> Tab? {
        restore([tab], in: env).tabSet?.tabs.first
    }

    // MARK: Files on this Mac

    func testAFileStillThereKeepsItsPathAndIsRouted() throws {
        let tab = saved("/nb/a.ipynb")
        XCTAssertEqual(only(tab, in: environment(files: ["/nb/a.ipynb"], moved: "/nb/other.ipynb")), tab)
        let routed = Tab.page(
            target: try background("/a.ipynb"), sidebarRoot: "/nb",
            file: File(path: "/nb/a.ipynb", bookmark: bookmark))
        XCTAssertEqual(only(tab, in: environment(files: ["/nb/a.ipynb"], server: "/nb")), routed)
    }

    func testAMovedFileIsFollowedWithItsParentAsSidebarRoot() {
        let env = environment(files: ["/other/b.ipynb"], moved: "/other/b.ipynb")
        XCTAssertEqual(
            only(saved("/nb/a.ipynb", sidebar: "/nb"), in: env),
            saved("/other/b.ipynb", sidebar: "/other"))
        // A sidebar on some other folder stays.
        XCTAssertEqual(
            only(saved("/nb/a.ipynb", sidebar: "/projects"), in: env),
            saved("/other/b.ipynb", sidebar: "/projects"))
    }

    func testAMovedFileIsRoutedToTheBackgroundServer() throws {
        let env = environment(files: ["/nb/sub/a.ipynb"], moved: "/nb/sub/a.ipynb", server: "/nb")
        let next = try background("/sub/a.ipynb")
        XCTAssertEqual(
            only(saved("/nb/a.ipynb"), in: env),
            .page(target: next, sidebarRoot: FolderEntry.storageKey(next.folder),
                  file: File(path: "/nb/sub/a.ipynb", bookmark: bookmark)))
    }

    func testAFileInATrashKeepsItsSavedPath() {
        for trash in ["/Users/me/.Trash/a.ipynb", "/Volumes/d/.Trashes/501/a.ipynb"] {
            let tab = saved("/nb/a.ipynb")
            XCTAssertEqual(only(tab, in: environment(files: [trash], moved: trash)), tab, trash)
        }
    }

    func testAMissingFileKeepsItsTab() {
        let tab = saved("/nb/a.ipynb")
        XCTAssertEqual(only(tab, in: environment()), tab, "the bookmark doesn't resolve")
        let plain = Tab.page(target: fileTarget("/nb/a.ipynb"), sidebarRoot: "/nb")
        XCTAssertEqual(only(plain, in: environment(moved: "/elsewhere.ipynb")), plain, "no bookmark")
    }

    // MARK: The background server

    private func backgroundTab(file: File?) throws -> Tab {
        let target = try background("/a.ipynb")
        return .page(target: target, sidebarRoot: FolderEntry.storageKey(target.folder), file: file)
    }

    func testABackgroundTabStaysOnAVerifiedServer() throws {
        let tab = try backgroundTab(file: File(path: "/nb/a.ipynb", bookmark: bookmark))
        let restored = only(tab, in: environment(files: ["/nb/a.ipynb"], server: "/nb"))
        guard case .page(let target, _, _) = try XCTUnwrap(restored) else { return XCTFail("no page tab") }
        XCTAssertEqual(target, try background("/a.ipynb"))
    }

    func testABackgroundTabOpensOnTheAppsServerWhenThatServerIsOff() throws {
        let file = File(path: "/nb/a.ipynb", bookmark: bookmark)
        let restored = only(try backgroundTab(file: file), in: environment(files: ["/nb/a.ipynb"]))
        guard case .page(let target, _, let kept) = try XCTUnwrap(restored) else { return XCTFail("no page tab") }
        XCTAssertEqual(target, fileTarget("/nb/a.ipynb"))
        XCTAssertEqual(kept, file)
    }

    func testABackgroundTabWithoutAFileNeedsTheServer() throws {
        let tab = try backgroundTab(file: nil)
        XCTAssertEqual(only(tab, in: environment(server: "/nb")), tab)
        XCTAssertNil(only(tab, in: environment()))
        let folder = Tab.page(
            target: try XCTUnwrap(WindowTarget.machine(mount, path: "/sub", isFolder: true)),
            sidebarRoot: "")
        XCTAssertEqual(only(folder, in: environment(server: "/nb")), folder)
        XCTAssertNil(only(folder, in: environment()))
    }

    // MARK: Machines and other tabs

    func testMachineTabsStayWhileTheMachineIsInSettings() throws {
        let tabs: [Tab] = [
            .page(target: try XCTUnwrap(WindowTarget.machine(machine, path: "/a.ipynb", isFolder: false)),
                  sidebarRoot: ""),
            .page(target: try XCTUnwrap(WindowTarget.machine(machine, path: "/sub", isFolder: true)),
                  sidebarRoot: ""),
            .editor(request: EditorRequest(path: "/a.py", machine: machine), sidebarRoot: ""),
            .terminal(target: .server(try XCTUnwrap(UUID(uuidString: machine))), sidebarRoot: ""),
        ]
        XCTAssertEqual(restore(tabs, in: environment(machines: [machine])).tabSet?.tabs, tabs)
        let gone = restore(tabs, in: environment())
        XCTAssertNil(gone.tabSet)
        XCTAssertEqual(gone.droppedTargets.count, 2, "the two page tabs")
    }

    func testOtherTabsAreUnchanged() {
        let folder = URL(fileURLWithPath: "/nb", isDirectory: true)
        let ssh = UUID()
        let tabs: [Tab] = [
            .page(target: .console(folder: folder, id: UUID()), sidebarRoot: "/nb"),
            .reference(page: "api/tabs", anchor: nil, sidebarRoot: "/nb"),
            .terminal(target: .local(folder: folder), sidebarRoot: "/nb"),
            .terminal(target: .ssh(ssh), sidebarRoot: "/nb"),
            .editor(request: EditorRequest(path: "/nb/a.py"), sidebarRoot: "/nb"),
        ]
        XCTAssertEqual(restore(tabs, in: environment(sshHosts: [ssh])).tabSet?.tabs, tabs)
    }

    /// An SSH-only remote isn't a machine: its terminals follow its SSH.
    func testSSHTerminalTabsStayWhileTheirRemoteHasSSH() {
        let id = UUID()
        let tab = Tab.terminal(target: .ssh(id), sidebarRoot: "")
        XCTAssertEqual(only(tab, in: environment(sshHosts: [id])), tab)
        XCTAssertNil(only(tab, in: environment(sshHosts: [UUID()])))
    }

    func testAMovedFileOnAMachineThatIsThisMacIsFollowedWithinItsRoot() throws {
        let tab = Tab.page(
            target: try XCTUnwrap(WindowTarget.machine(machine, path: "/a.ipynb", isFolder: false)),
            sidebarRoot: "", file: File(path: "/nb/a.ipynb", bookmark: bookmark))
        let env = environment(
            files: ["/nb/sub/a.ipynb"], moved: "/nb/sub/a.ipynb", machines: [machine], verified: [machine])
        guard case .page(let target, _, _) = try XCTUnwrap(only(tab, in: env)) else { return XCTFail("no page tab") }
        XCTAssertEqual(target, WindowTarget.machine(machine, path: "/sub/a.ipynb", isFolder: false))
        let outside = environment(
            files: ["/out/a.ipynb"], moved: "/out/a.ipynb", machines: [machine], verified: [machine])
        XCTAssertEqual(only(tab, in: outside), tab)
    }

    /// The remote's address may name another server now: its saved file says
    /// nothing about what is there.
    func testAMovedFileOnAnUnverifiedMachineIsNotFollowed() throws {
        let tab = Tab.page(
            target: try XCTUnwrap(WindowTarget.machine(machine, path: "/a.ipynb", isFolder: false)),
            sidebarRoot: "", file: File(path: "/nb/a.ipynb", bookmark: bookmark, movedFrom: "/old.ipynb"))
        let env = environment(files: ["/nb/sub/a.ipynb"], moved: "/nb/sub/a.ipynb", machines: [machine])
        let restored = restore([tab], in: env)
        XCTAssertEqual(restored.tabSet?.tabs, [tab])
        XCTAssertEqual(restored.movedFrom, [:])
    }

    func testASetWithAMachinesTabSaysSo() throws {
        let target = try XCTUnwrap(WindowTarget.machine(machine, path: "/a.ipynb", isFolder: false))
        let machines: [Tab] = [
            .page(target: target, sidebarRoot: ""),
            .editor(request: EditorRequest(path: "/a.py", machine: machine), sidebarRoot: ""),
            .terminal(target: .server(try XCTUnwrap(UUID(uuidString: machine))), sidebarRoot: ""),
            .reference(page: nil, anchor: nil, sidebarRoot: FolderEntry.storageKey(target.folder)),
        ]
        for tab in machines {
            XCTAssertTrue(RestorableTabSet(tabs: [saved("/nb/a.ipynb"), tab], selectedIndex: 0).hasMachineTab, "\(tab)")
        }
        let local: [Tab] = [
            saved("/nb/a.ipynb"),
            .editor(request: EditorRequest(path: "/nb/a.py"), sidebarRoot: "/nb"),
            .terminal(target: .ssh(UUID()), sidebarRoot: "/nb"),
            .reference(page: nil, anchor: nil, sidebarRoot: "/nb"),
        ]
        XCTAssertFalse(RestorableTabSet(tabs: local, selectedIndex: 0).hasMachineTab)
    }

    // MARK: Selection

    func testTheSelectionStaysOnItsTabOrItsNearestNeighbour() {
        let gone = Tab.editor(request: EditorRequest(path: "/a.py", machine: machine), sidebarRoot: "")
        let a = saved("/nb/a.ipynb"), b = saved("/nb/b.ipynb")
        let env = environment(files: ["/nb/a.ipynb", "/nb/b.ipynb"])
        XCTAssertEqual(restore([gone, a, b], selected: 2, in: env).tabSet?.selectedIndex, 1)
        XCTAssertEqual(restore([a, gone, b], selected: 1, in: env).tabSet?.selectedIndex, 1, "the one after")
        XCTAssertEqual(restore([a, b, gone], selected: 2, in: env).tabSet?.selectedIndex, 1)
        XCTAssertEqual(restore([a, gone, gone, b], selected: 1, in: env).tabSet?.selectedIndex, 0, "the nearer one")
    }

    #if os(macOS)
    /// Enabled and verified, enabled and not yet, off, awaiting approval:
    /// only a server turned off loses its folder tab, and only a verified
    /// one serves a notebook.
    func testBackgroundTabsAreKeptWhileTheServerIsTurnedOn() throws {
        let folder = Tab.page(
            target: try XCTUnwrap(WindowTarget.machine(mount, path: "/sub", isFolder: true)),
            sidebarRoot: "")
        let notebook = try backgroundTab(file: File(path: "/nb/a.ipynb", bookmark: bookmark))
        let cases: [(SMAppService.Status, verified: Bool, keepsFolder: Bool)] = [
            (.enabled, true, true), (.enabled, false, true),
            (.notRegistered, false, false), (.requiresApproval, false, false),
        ]
        for (status, verified, keepsFolder) in cases {
            var env = environment(files: ["/nb/a.ipynb"], server: verified ? "/nb" : nil)
            env.isKnownMachine = { _ in BackgroundServerRouting.keepsBackgroundTabs(status) }
            XCTAssertEqual(only(folder, in: env) != nil, keepsFolder, "\(status.rawValue) \(verified)")
            guard case .page(let target, _, _) = try XCTUnwrap(only(notebook, in: env)) else {
                return XCTFail("no page tab")
            }
            let routed = try background("/a.ipynb")
            XCTAssertEqual(target, verified ? routed : fileTarget("/nb/a.ipynb"))
        }
    }
    #endif

    // MARK: Old paths of moved notebooks

    func testAMovedNotebooksOldPathGoesWithItsTabsNewIndex() {
        let gone = Tab.editor(request: EditorRequest(path: "/a.py", machine: machine), sidebarRoot: "")
        let env = environment(files: ["/other/b.ipynb"], moved: "/other/b.ipynb")
        let restored = restore([gone, saved("/nb/a.ipynb")], selected: 1, in: env)
        XCTAssertEqual(restored.movedFrom, [0: "/nb/a.ipynb"])
        XCTAssertEqual(restore([saved("/other/b.ipynb")], in: env).movedFrom, [:], "it didn't move")
    }

    func testABackgroundNotebooksOldPathIsUnderTheServersRoot() throws {
        let tab = try backgroundTab(file: File(path: "/nb/a.ipynb", bookmark: bookmark))
        let env = environment(files: ["/nb/sub/a.ipynb"], moved: "/nb/sub/a.ipynb", server: "/nb")
        XCTAssertEqual(restore([tab], in: env).movedFrom, [0: "/a.ipynb"])
        let unmoved = environment(files: ["/nb/a.ipynb"])
        XCTAssertEqual(restore([tab], in: unmoved).movedFrom, [:], "another server, not a move")
    }

    func testAnOldPathAcrossServers() throws {
        // Saved on the app's server, now on the background server: that one
        // never knew it.
        let into = environment(files: ["/nb/sub/a.ipynb"], moved: "/nb/sub/a.ipynb", server: "/nb")
        XCTAssertEqual(restore([saved("/nb/a.ipynb")], in: into).movedFrom, [:])
        // Saved on the background server, now on the app's: the absolute path.
        let tab = try backgroundTab(file: File(path: "/nb/a.ipynb", bookmark: bookmark))
        let off = environment(files: ["/other/a.ipynb"], moved: "/other/a.ipynb")
        XCTAssertEqual(restore([tab], in: off).movedFrom, [0: "/nb/a.ipynb"])
    }

    func testANotebookMovedOnAMachineThatIsThisMacHasItsOldPathThere() throws {
        let tab = Tab.page(
            target: try XCTUnwrap(WindowTarget.machine(machine, path: "/a.ipynb", isFolder: false)),
            sidebarRoot: "", file: File(path: "/nb/a.ipynb", bookmark: bookmark))
        let env = environment(
            files: ["/nb/sub/a.ipynb"], moved: "/nb/sub/a.ipynb", machines: [machine], verified: [machine])
        XCTAssertEqual(restore([tab], in: env).movedFrom, [0: "/a.ipynb"])
    }

    /// A move the page hadn't applied at Quit is saved with the tab.
    func testAPendingMoveComesBackWhileTheTabOpensWhereItDid() throws {
        let file = File(path: "/nb/b.ipynb", bookmark: bookmark, movedFrom: "/nb/a.ipynb")
        let tab = Tab.page(target: fileTarget("/nb/b.ipynb"), sidebarRoot: "/nb", file: file)
        let still = environment(files: ["/nb/b.ipynb"])
        XCTAssertEqual(restore([tab], in: still).movedFrom, [0: "/nb/a.ipynb"])
        // Moved again: from the path the page knows, the older one.
        let again = environment(files: ["/nb/c.ipynb"], moved: "/nb/c.ipynb")
        XCTAssertEqual(restore([tab], in: again).movedFrom, [0: "/nb/a.ipynb"])
        // Now on the background server, which knows neither path.
        let into = environment(files: ["/nb/b.ipynb"], server: "/nb")
        XCTAssertEqual(restore([tab], in: into).movedFrom, [:])
    }

    func testAPendingMoveOnTheBackgroundServer() throws {
        let file = File(path: "/nb/b.ipynb", bookmark: bookmark, movedFrom: "/a.ipynb")
        let tab = Tab.page(target: try background("/b.ipynb"), sidebarRoot: "", file: file)
        let on = environment(files: ["/nb/b.ipynb"], server: "/nb")
        XCTAssertEqual(restore([tab], in: on).movedFrom, [0: "/a.ipynb"])
        let again = environment(files: ["/nb/c.ipynb"], moved: "/nb/c.ipynb", server: "/nb")
        XCTAssertEqual(restore([tab], in: again).movedFrom, [0: "/a.ipynb"])
        XCTAssertEqual(restore([tab], in: environment(files: ["/nb/b.ipynb"])).movedFrom, [:])
    }

    // MARK: Saved sets

    /// A move saved with its time keeps it, however the file is found next.
    func testAPendingMoveKeepsItsTime() throws {
        let at = Date(timeIntervalSince1970: 1_766_000_000.123)
        let file = File(path: "/nb/b.ipynb", bookmark: bookmark, movedFrom: "/nb/a.ipynb", movedAt: at)
        let set = RestorableTabSet(
            tabs: [.page(target: fileTarget("/nb/b.ipynb"), sidebarRoot: "/nb", file: file)],
            selectedIndex: 0)
        let saved = try XCTUnwrap(RestorableTabSet(saved: set.encoded()))
        for env in [
            environment(files: ["/nb/b.ipynb"]),
            environment(files: ["/nb/c.ipynb"], moved: "/nb/c.ipynb"),
        ] {
            XCTAssertEqual(restore(saved.tabs, in: env).moves, [0: .init(from: "/nb/a.ipynb", at: at)])
        }
        // A move this launch finds has no time yet.
        let moved = environment(files: ["/nb/c.ipynb"], moved: "/nb/c.ipynb")
        XCTAssertEqual(
            restore([self.saved("/nb/a.ipynb")], in: moved).moves, [0: .init(from: "/nb/a.ipynb")])
    }

    /// A set saved before the time was kept.
    func testAPendingMoveSavedWithoutATimeStillDecodes() throws {
        let json = #"{"tabs":[{"page":{"target":{"file":{"_0":"file:\/\/\/nb\/b.ipynb"}},"sidebarRoot":"\/nb","file":{"path":"\/nb\/b.ipynb","movedFrom":"\/nb\/a.ipynb"}}}],"selectedIndex":0}"#
        let set = try XCTUnwrap(RestorableTabSet(saved: json))
        let restored = restore(set.tabs, in: environment(files: ["/nb/b.ipynb"]))
        XCTAssertEqual(restored.moves, [0: .init(from: "/nb/a.ipynb")])
    }

    #if os(macOS)
    /// Quit while the page still waits, twice: the move keeps the time of the
    /// launch that found it, and a saved one without a time gets the launch's.
    @MainActor
    func testAPendingMovesTimeIsSavedWithTheTab() throws {
        let root = URL(fileURLWithPath: "/nb", isDirectory: true)
        let first = Date(timeIntervalSince1970: 1_766_000_000)
        let later = Date(timeIntervalSince1970: 1_766_000_900)
        for (saved, kept) in [(nil, later), (first, first)] as [(Date?, Date)] {
            let controller = WorkspaceTabController(target: .folder(root), root: root)
            controller.restore(
                from: RestorableTabSet(tabs: [self.saved("/nb/b.ipynb")], selectedIndex: 0),
                placeResolver: { $0.place }, machineNameResolver: { _ in nil },
                thisMacRootResolver: { _ in nil }, fallbackRoot: root,
                moves: [0: .init(from: "/nb/a.ipynb", at: saved)], movedAt: later)
            let quit = try XCTUnwrap(RestorableTabSet(saved: controller.restorableTabSet.encoded()))
            let next = restore(quit.tabs, in: environment(files: ["/nb/b.ipynb"]))
            XCTAssertEqual(next.moves, [0: .init(from: "/nb/a.ipynb", at: kept)])
        }
    }
    #endif

    /// A literal set in the format of the builds before `file`.
    func testASetSavedWithoutFilesStillDecodes() throws {
        let json = #"{"tabs":[{"page":{"target":{"file":{"_0":"file:\/\/\/nb\/a.ipynb"}},"sidebarRoot":"\/nb"}}],"selectedIndex":0}"#
        let set = try XCTUnwrap(RestorableTabSet(saved: json))
        XCTAssertEqual(set.tabs.count, 1)
        guard case .page(let target, let sidebar, let file) = set.tabs[0] else { return XCTFail("no page tab") }
        XCTAssertEqual(target.url.path, "/nb/a.ipynb")
        XCTAssertEqual(sidebar, "/nb")
        XCTAssertNil(file)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(set.encoded().utf8)) as? [String: Any])
        let page = try XCTUnwrap((object["tabs"] as? [[String: [String: Any]]])?.first?["page"])
        XCTAssertEqual(Set(page.keys), ["target", "sidebarRoot"], "no key is written without one")
    }

    func testASavedFileRoundTrips() throws {
        let set = RestorableTabSet(tabs: [saved("/nb/a.ipynb")], selectedIndex: 0)
        XCTAssertEqual(RestorableTabSet(saved: set.encoded()), set)
    }

    // MARK: Bookmarks

    private func temporaryFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("restored-tabs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder.appendingPathComponent("moved"), withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    private func resolved(_ file: File) throws -> String {
        let data = try XCTUnwrap(file.bookmark)
        return try XCTUnwrap(RestoredTabs.resolveBookmark(data)).resolvingSymlinksInPath().path
    }

    private func savedFile(_ url: URL) throws -> File {
        try XCTUnwrap(File.of(.file(url), pagePlace: WorkspacePagePlace(place: .thisDevice, root: nil)))
    }

    func testABookmarkFindsAFileMovedToAnotherFolder() throws {
        let folder = try temporaryFolder()
        let url = folder.appendingPathComponent("a.ipynb")
        try Data("one".utf8).write(to: url)
        let file = try savedFile(url)
        let moved = folder.appendingPathComponent("moved/b.ipynb")
        try FileManager.default.moveItem(at: url, to: moved)
        XCTAssertEqual(try resolved(file), moved.resolvingSymlinksInPath().path)
    }

    /// A save replaces the file: the bookmark taken again after it follows
    /// the new one.
    func testABookmarkTakenAgainAfterAnAtomicReplaceFollowsTheNewFile() throws {
        let folder = try temporaryFolder()
        let url = folder.appendingPathComponent("a.ipynb")
        try Data("one".utf8).write(to: url)
        _ = try savedFile(url)
        try Data("two".utf8).write(to: url, options: .atomic)
        let file = try savedFile(url)
        let moved = folder.appendingPathComponent("moved/a.ipynb")
        try FileManager.default.moveItem(at: url, to: moved)
        XCTAssertEqual(try resolved(file), moved.resolvingSymlinksInPath().path)
    }

    func testOnlyNotebooksOnThisMacHaveASavedFile() throws {
        let embedded = WorkspacePagePlace(place: .thisDevice, root: nil)
        let verified = WorkspacePagePlace(place: .thisMac(mount), root: "/nb")
        let target = try background("/sub/a.ipynb")
        XCTAssertEqual(File.of(target, pagePlace: verified)?.path, "/nb/sub/a.ipynb")
        XCTAssertNil(File.of(target, pagePlace: WorkspacePagePlace(place: .machine(mount), root: nil)))
        XCTAssertNil(File.of(.folder(URL(fileURLWithPath: "/nb", isDirectory: true)), pagePlace: embedded))
    }

    // MARK: The window's tabs

    #if os(macOS)
    /// A tab keeps the file it was restored with, and a file that is missing
    /// keeps its bookmark, so the next quit saves it again.
    @MainActor
    func testRestoredTabsAreSavedWithTheirFiles() {
        let root = URL(fileURLWithPath: "/nb", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        let set = RestorableTabSet(tabs: [saved("/nb/missing.ipynb")], selectedIndex: 0)
        controller.restore(
            from: set, placeResolver: { $0.place }, machineNameResolver: { _ in nil },
            thisMacRootResolver: { _ in nil }, fallbackRoot: root)
        controller.activePage?.refreshSavedFile()
        XCTAssertEqual(controller.restorableTabSet, set)
    }

    /// Quit while the page still waits: the old path is saved, and restored
    /// to the next launch's page. Once the notebook opens, it isn't.
    @MainActor
    func testAPendingMoveIsSavedUntilThePageOpensTheNotebook() throws {
        let root = URL(fileURLWithPath: "/nb", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        controller.restore(
            from: RestorableTabSet(tabs: [saved("/nb/b.ipynb")], selectedIndex: 0),
            placeResolver: { $0.place }, machineNameResolver: { _ in nil },
            thisMacRootResolver: { _ in nil }, fallbackRoot: root,
            moves: [0: .init(from: "/nb/a.ipynb")])
        let quit = try XCTUnwrap(RestorableTabSet(saved: controller.restorableTabSet.encoded()))
        let next = restore(quit.tabs, in: environment(files: ["/nb/b.ipynb"]))
        XCTAssertEqual(next.movedFrom, [0: "/nb/a.ipynb"])
        controller.activePage?.pageOpened("nb/b.ipynb")
        XCTAssertEqual(controller.restorableTabSet.tabs, [saved("/nb/b.ipynb")])
    }

    /// A restored file on the background server has no verified root until
    /// that server is, and keeps its bookmark meanwhile.
    @MainActor
    func testAnUnverifiedServersTabKeepsItsSavedFile() throws {
        let target = try background("/a.ipynb")
        let page = PageTabState(
            target: target, loaded: target, loadedPlace: target.place,
            pagePlace: WorkspacePagePlace(place: target.place, root: nil),
            sidebarRoot: URL(fileURLWithPath: "/nb", isDirectory: true))
        let file = File(path: "/nb/a.ipynb", bookmark: bookmark)
        page.savedFile = file
        page.refreshSavedFile()
        XCTAssertEqual(page.savedFile, file)
        page.show(try background("/b.ipynb"), placeResolver: { $0.place }, thisMacRoot: { _ in nil })
        XCTAssertNil(page.savedFile)
    }

    /// A remote's file that can't be checked stays until the page saves. The
    /// background server's stays through a save too.
    @MainActor
    func testARemotesUnverifiedFileIsDroppedOnceThePageSaves() throws {
        let file = File(path: "/nb/a.ipynb", bookmark: bookmark)
        let remote = try XCTUnwrap(WindowTarget.machine(machine, path: "/a.ipynb", isFolder: false))
        let served = try background("/a.ipynb")
        for (target, kept) in [(remote, false), (served, true)] {
            let page = PageTabState(
                target: target, loaded: target, loadedPlace: target.place,
                pagePlace: WorkspacePagePlace(place: target.place, root: nil),
                sidebarRoot: URL(fileURLWithPath: "/nb", isDirectory: true))
            page.savedFile = file
            page.refreshSavedFile()
            XCTAssertEqual(page.savedFile, file)
            page.refreshSavedFile(saved: true)
            XCTAssertEqual(page.savedFile, kept ? file : nil)
        }
    }

    /// A page already loading for the target wouldn't be told of the move.
    @MainActor
    func testAMovedNotebookGetsAPageOfItsOwn() {
        let root = URL(fileURLWithPath: "/nb", isDirectory: true)
        let target = fileTarget("/nb/b.ipynb")
        let controller = WorkspaceTabController(target: target, root: root)
        let initial = controller.activePage
        let at = Date(timeIntervalSince1970: 1_766_000_000)
        controller.restore(
            from: RestorableTabSet(tabs: [saved("/nb/b.ipynb")], selectedIndex: 0),
            placeResolver: { $0.place }, machineNameResolver: { _ in nil },
            thisMacRootResolver: { _ in nil }, fallbackRoot: root,
            moves: [0: .init(from: "/nb/a.ipynb")], movedAt: at)
        XCTAssertFalse(controller.activePage === initial)
        XCTAssertEqual(
            controller.activePage?.move,
            NotebookMove(from: "/nb/a.ipynb", to: "/nb/b.ipynb", at: at))
    }

    /// The old path stays until the tab loads something else.
    @MainActor
    func testARestoredTabKeepsTheOldPathUntilItShowsSomethingElse() throws {
        let root = URL(fileURLWithPath: "/nb", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        controller.restore(
            from: RestorableTabSet(tabs: [saved("/nb/b.ipynb")], selectedIndex: 0),
            placeResolver: { $0.place }, machineNameResolver: { _ in nil },
            thisMacRootResolver: { _ in nil }, fallbackRoot: root,
            moves: [0: .init(from: "/nb/a.ipynb")])
        let page = try XCTUnwrap(controller.activePage)
        XCTAssertEqual(page.movedFrom, "/nb/a.ipynb")
        page.show(fileTarget("/nb/c.ipynb"), placeResolver: { $0.place }, thisMacRoot: { _ in nil })
        XCTAssertNil(page.movedFrom)
        XCTAssertNil(page.move, "its time goes with it")
    }

    /// Tabs opened while the window waited for its set stay, after the
    /// restored ones and selected; the untouched first page doesn't.
    @MainActor
    func testTabsOpenedMeanwhileSurviveARestore() {
        let root = URL(fileURLWithPath: "/nb", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        let opened = controller.addPageTab(
            target: fileTarget("/nb/new.ipynb"), place: .thisDevice, machineName: nil)
        controller.restore(
            from: RestorableTabSet(tabs: [saved("/nb/a.ipynb"), saved("/nb/b.ipynb")], selectedIndex: 0),
            placeResolver: { $0.place }, machineNameResolver: { _ in nil },
            thisMacRootResolver: { _ in nil }, fallbackRoot: root)
        XCTAssertEqual(
            controller.sessions.compactMap { $0.pageTab?.effectiveTarget },
            ["a", "b", "new"].map { fileTarget("/nb/\($0).ipynb") })
        XCTAssertEqual(controller.selectedID, opened)
    }

    /// The first page, having gone to another notebook, is kept.
    @MainActor
    func testAFirstPageThatShowsSomethingElseSurvivesARestore() throws {
        let root = URL(fileURLWithPath: "/nb", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        let page = try XCTUnwrap(controller.activePage)
        page.target = fileTarget("/nb/mine.ipynb")
        controller.restore(
            from: RestorableTabSet(tabs: [saved("/nb/a.ipynb")], selectedIndex: 0),
            placeResolver: { $0.place }, machineNameResolver: { _ in nil },
            thisMacRootResolver: { _ in nil }, fallbackRoot: root)
        XCTAssertEqual(controller.sessions.count, 2)
        XCTAssertTrue(controller.activePage === page)
    }

    /// New Notebook waits on the first page until it is ready: the page stays.
    @MainActor
    func testAFirstPageWithThePersonsCommandSurvivesARestore() throws {
        let root = URL(fileURLWithPath: "/nb", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        let page = try XCTUnwrap(controller.activePage)
        page.page.run("new-notebook", arg: "")
        XCTAssertFalse(controller.isUntouched)
        controller.restore(
            from: RestorableTabSet(tabs: [saved("/nb/a.ipynb")], selectedIndex: 0),
            placeResolver: { $0.place }, machineNameResolver: { _ in nil },
            thisMacRootResolver: { _ in nil }, fallbackRoot: root)
        XCTAssertEqual(controller.sessions.count, 2)
        XCTAssertTrue(controller.activePage === page)
        XCTAssertEqual(page.page.pendingCount, 1)
    }

    /// What the app sends on its own leaves the first page untouched.
    @MainActor
    func testTheAppsOwnCommandsLeaveTheFirstPageUntouched() throws {
        let root = URL(fileURLWithPath: "/nb", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        let page = try XCTUnwrap(controller.activePage)
        page.page.run("window-active", arg: "on")
        page.page.run("inspect-variables", arg: "off")
        XCTAssertTrue(controller.isUntouched)
    }

    /// The start folder and a window's late value load over the window's
    /// page only while nobody has used it (#1238).
    @MainActor
    func testOnlyAnUnusedPageCanLoadSomethingElse() throws {
        let root = URL(fileURLWithPath: "/nb", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        let page = try XCTUnwrap(controller.activePage)
        page.page.run("window-active", arg: "on")
        XCTAssertTrue(controller.onlyUnusedPage === page)
        page.page.run("new-notebook", arg: "")
        XCTAssertNil(controller.onlyUnusedPage)
    }

    /// A second tab open means the window is in use, though the page on
    /// screen is unused (#1238).
    @MainActor
    func testAWindowWithTwoTabsDoesNotLoadSomethingElse() throws {
        let root = URL(fileURLWithPath: "/nb", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        let first = try XCTUnwrap(controller.activePage)
        XCTAssertTrue(controller.onlyUnusedPage === first)
        controller.addPageTab(
            target: fileTarget("/nb/b.ipynb"), place: .thisDevice, machineName: nil,
            reuseExisting: false)
        XCTAssertEqual(controller.sessions.count, 2)
        let second = try XCTUnwrap(controller.activePage)
        XCTAssertFalse(second === first)
        XCTAssertFalse(second.pageReported)
        XCTAssertFalse(second.page.usedByPerson)
        XCTAssertNil(controller.onlyUnusedPage)
        controller.select(first.id)
        XCTAssertTrue(controller.activePage === first)
        XCTAssertFalse(first.pageReported)
        XCTAssertFalse(first.page.usedByPerson)
        XCTAssertNil(controller.onlyUnusedPage)
    }

    @MainActor
    func testAPageThatReportedDoesNotLoadSomethingElse() throws {
        let root = URL(fileURLWithPath: "/nb", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        try XCTUnwrap(controller.activePage).pageReported = true
        XCTAssertNil(controller.onlyUnusedPage)
    }

    /// The page a window loaded for the routed target is kept, though the
    /// window's own value still names the local file.
    @MainActor
    func testTheWindowsPageIsReusedForTheRoutedTarget() throws {
        let root = URL(fileURLWithPath: "/nb", isDirectory: true)
        let routed = try background("/a.ipynb")
        let page = PageTabState(
            target: fileTarget("/nb/a.ipynb"), loaded: routed, loadedPlace: routed.place,
            pagePlace: WorkspacePagePlace(place: routed.place, root: nil), sidebarRoot: root)
        let controller = WorkspaceTabController(initialPage: page)
        controller.restore(
            from: RestorableTabSet(tabs: [.page(target: routed, sidebarRoot: "")], selectedIndex: 0),
            placeResolver: { $0.place }, machineNameResolver: { _ in nil },
            thisMacRootResolver: { _ in nil }, fallbackRoot: root)
        XCTAssertTrue(controller.activePage === page)
        XCTAssertEqual(page.target, routed)
    }
    #endif
}
