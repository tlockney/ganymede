#if os(macOS)
import AppKit
import WebKit
import XCTest

/// The Mac sidebar's renames and trashes, against the pages of every window
/// (#1226).
@MainActor
final class SidebarFileMovesTests: XCTestCase {
    private let at = Date(timeIntervalSince1970: 5)
    private let root = URL(fileURLWithPath: "/tmp/moves", isDirectory: true)
    /// `PageModel.webView` is weak.
    private var webViews: [WKWebView] = []

    private func entry(_ name: String, isDirectory: Bool = false) -> FolderEntry {
        FolderEntry(url: root.appendingPathComponent(name, isDirectory: isDirectory), isDirectory: isDirectory)
    }

    private func path(_ name: String) -> String { entry(name).serverPath }

    private func window(_ name: String) -> WorkspaceTabController {
        WorkspaceTabController(target: .file(root.appendingPathComponent(name)), root: root)
    }

    private func moves(_ controllers: WorkspaceTabController..., place: Place = .thisDevice) -> SidebarFileMoves {
        SidebarFileMoves(place: place, controllers: controllers, at: at)
    }

    /// The tab's page as one that has its web view and shows `name`.
    @discardableResult
    private func hydrate(
        _ tab: PageTabState?, showing name: String, dirty: Bool = false,
        opened: Bool = true, readOnly: Bool = false
    ) throws -> PageModel {
        let page = try XCTUnwrap(tab).page
        let web = WKWebView()
        webViews.append(web)
        page.webView = web
        var state = PageState()
        state.path = path(name)
        state.dirty = dirty
        state.notebookOpen = opened
        state.readOnly = readOnly
        page.update(state)
        return page
    }

    private func moved(_ from: String, _ to: String?) -> String {
        PageCommand.script("file-moved", arg: PageState.fileMoved(from: path(from), to: to.map { path($0) }, at: at))
    }

    private func open(_ name: String) -> String { PageCommand.script("open", arg: path(name)) }

    private var close: String { PageCommand.script("close") }

    private func isThroughPage(_ rename: SidebarFileMoves.Rename, _ page: PageModel) -> Bool {
        if case .throughPage(let shower) = rename { return shower === page }
        return false
    }

    private func isBlocked(_ rename: SidebarFileMoves.Rename) -> Bool {
        if case .blocked = rename { return true }
        return false
    }

    private func isDirect(_ rename: SidebarFileMoves.Rename) -> Bool {
        if case .direct = rename { return true }
        return false
    }

    func testATerminalTabSelectedStillReachesTheWindowsPage() throws {
        let controller = window("a/A.ipynb")
        let page = try hydrate(controller.activePage, showing: "a/A.ipynb")
        controller.addTerminalTab(target: .local(folder: root), sidebarRoot: root)
        XCTAssertNil(controller.activePage)
        let moves = moves(controller)
        XCTAssertTrue(isThroughPage(moves.renaming(entry("a/A.ipynb")), page))
        moves.moved(from: path("a"), to: path("b"))
        XCTAssertEqual(page.pendingCommands, [moved("a", "b"), open("b/A.ipynb")])
    }

    func testEveryPageTabIsToldAndTheOneShowingTheFileOpensItsNewPath() throws {
        let controller = window("Other.ipynb")
        let other = try hydrate(controller.activePage, showing: "Other.ipynb")
        controller.addPageTab(
            target: .file(root.appendingPathComponent("a/A.ipynb")), place: .thisDevice, machineName: nil)
        let second = try hydrate(controller.activePage, showing: "a/A.ipynb")
        controller.select(at: 0)
        let moves = moves(controller)
        XCTAssertTrue(isThroughPage(moves.renaming(entry("a/A.ipynb")), second))
        moves.moved(from: path("a"), to: path("b"))
        XCTAssertEqual(other.pendingCommands, [moved("a", "b")])
        XCTAssertEqual(second.pendingCommands, [moved("a", "b"), open("b/A.ipynb")])
    }

    func testASecondWindowsPageIsToldAndItsEditsBlockARename() throws {
        let here = window("Other.ipynb")
        try hydrate(here.activePage, showing: "Other.ipynb")
        let there = window("a/A.ipynb")
        let page = try hydrate(there.activePage, showing: "a/A.ipynb", dirty: true)
        let moves = moves(here, there)
        XCTAssertTrue(isBlocked(moves.renaming(entry("a", isDirectory: true))))
        XCTAssertTrue(isThroughPage(moves.renaming(entry("a/A.ipynb")), page), "the page saves first")
        let state = moves.openState(of: path("a"))
        XCTAssertTrue(state.holdsOpen && state.dirty && state.otherWindow)
        moves.trashed(path("a"))
        XCTAssertEqual(page.pendingCommands, [moved("a", nil), close])
    }

    /// Such a page's `rename` does nothing and says nothing, so the sidebar
    /// renames the file, as it did before pages of other tabs were asked.
    func testAPageThatCannotRenameIsPassedOver() throws {
        for (opened, readOnly) in [(true, true), (false, false)] {
            let here = window("a/A.ipynb")
            let page = try hydrate(
                here.activePage, showing: "a/A.ipynb", opened: opened, readOnly: readOnly)
            XCTAssertTrue(isDirect(moves(here).renaming(entry("a/A.ipynb"))))
            moves(here).moved(from: path("a/A.ipynb"), to: path("a/B.ipynb"))
            XCTAssertEqual(page.pendingCommands, [moved("a/A.ipynb", "a/B.ipynb"), open("a/B.ipynb")])
            let there = window("a/A.ipynb")
            let writable = try hydrate(there.activePage, showing: "a/A.ipynb")
            XCTAssertTrue(isThroughPage(moves(here, there).renaming(entry("a/A.ipynb")), writable))
        }
    }

    private func addConsole(to controller: WorkspaceTabController, on name: String) throws -> PageTabState {
        controller.addPageTab(
            target: .console(folder: root.appendingPathComponent(name, isDirectory: true), id: UUID()),
            place: .thisDevice, machineName: nil)
        let tab = try XCTUnwrap(controller.activePage)
        let web = WKWebView()
        webViews.append(web)
        tab.page.webView = web
        return tab
    }

    func testAConsoleTabFollowsItsFolder() throws {
        let controller = window("Other.ipynb")
        let tab = try addConsole(to: controller, on: "a/data")
        guard case .console(_, let id) = tab.target else { return XCTFail("no console") }
        moves(controller).moved(from: path("a"), to: path("b"))
        XCTAssertEqual(tab.target, .console(
            folder: URL(fileURLWithPath: "/" + path("b/data"), isDirectory: true), id: id))
        XCTAssertEqual(tab.page.pendingCommands, [moved("a", "b")], "its page moves it: no open")
    }

    func testTrashingAConsolesFolderAsksThenClosesItsTab() throws {
        let controller = window("Other.ipynb")
        let kept = controller.selectedID
        _ = try addConsole(to: controller, on: "a/data")
        let state = moves(controller).openState(of: path("a"))
        XCTAssertTrue(state.holdsOpen && state.console)
        XCTAssertFalse(state.dirty || state.otherWindow)
        XCTAssertFalse(moves(controller).openState(of: path("b")).holdsOpen)
        moves(controller).trashed(path("b"))
        XCTAssertEqual(controller.sessions.count, 2)
        moves(controller).trashed(path("a"))
        XCTAssertEqual(controller.sessions.map(\.id), [kept])
    }

    func testAWindowsLastConsoleShowsTheFolderAroundTheTrashedOne() throws {
        let controller = WorkspaceTabController(
            target: .console(folder: root.appendingPathComponent("a", isDirectory: true), id: UUID()), root: root)
        let tab = try XCTUnwrap(controller.activePage)
        moves(controller).trashed(path("a"))
        XCTAssertEqual(controller.sessions.count, 1)
        guard case .folder(let shown) = tab.loaded else { return XCTFail("still the console") }
        XCTAssertEqual(FolderEntry.serverPath(shown), FolderEntry.serverPath(root))
        XCTAssertEqual(tab.target, tab.loaded)
    }

    /// A console opened in a page, not in a tab of its own, is asked for too.
    func testAConsoleInAPageHoldsItsFolder() throws {
        let controller = window("Other.ipynb")
        let page = try XCTUnwrap(controller.activePage).page
        var state = PageState()
        state.backend = PageState.Backend(label: "Ganymede", detail: "local server")
        state.console = PageState.Console(id: "c", name: "Console")
        state.consoles = [PageState.RecentConsole(id: "c", name: "Console", folder: path("a"))]
        page.update(state)
        XCTAssertTrue(moves(controller).openState(of: path("a")).console)
        XCTAssertFalse(moves(controller).openState(of: path("b")).holdsOpen)
    }

    func testEveryWindowListsTheSidebarsFirstAndOnce() {
        let here = window("A.ipynb")
        let there = window("B.ipynb")
        let windows = [NSWindow(), NSWindow()]
        for (controller, window) in zip([there, here], windows) {
            window.isReleasedWhenClosed = false
            WorkspaceTabs.registerController(controller, for: window)
        }
        defer {
            WorkspaceTabs.unregisterController(there, for: windows[0])
            WorkspaceTabs.unregisterController(here, for: windows[1])
        }
        let all = SidebarFileMoves.everyWindow(first: here)
        XCTAssertTrue(all.first === here)
        XCTAssertEqual(all.filter { $0 === here }.count, 1)
        XCTAssertTrue(all.contains { $0 === there })
    }

    func testAnotherPlacesPagesAreLeftAlone() throws {
        let controller = window("a/A.ipynb")
        let page = try hydrate(controller.activePage, showing: "a/A.ipynb", dirty: true)
        let moves = moves(controller, place: .thisMac("this-mac"))
        XCTAssertTrue(isDirect(moves.renaming(entry("a/A.ipynb"))))
        XCTAssertFalse(moves.openState(of: path("a")).holdsOpen)
        moves.moved(from: path("a"), to: path("b"))
        moves.trashed(path("a"))
        XCTAssertEqual(page.pendingCommands, [])
    }

    func testAFolderWhoseNameOnlyStartsTheSameIsNotTheOneMoved() throws {
        let controller = window("ab/A.ipynb")
        let page = try hydrate(controller.activePage, showing: "ab/A.ipynb", dirty: true)
        let moves = moves(controller)
        XCTAssertTrue(isDirect(moves.renaming(entry("a", isDirectory: true))))
        XCTAssertFalse(moves.openState(of: path("a")).holdsOpen)
        moves.moved(from: path("a"), to: path("c"))
        XCTAssertEqual(page.pendingCommands, [moved("a", "c")], "told, not reopened")
        moves.trashed(path("a"))
        XCTAssertFalse(page.pendingCommands.contains(close))
    }

    /// A connected page with nothing open no longer holds its tab's old file.
    func testAConnectedPageThatClosedItsNotebookHoldsNothing() throws {
        let controller = window("a/A.ipynb")
        var state = PageState()
        state.backend = PageState.Backend(label: "Ganymede", detail: "local server")
        try XCTUnwrap(controller.activePage).page.update(state)
        XCTAssertFalse(moves(controller).openState(of: path("a")).holdsOpen)
    }

    func testATabWithoutAWebViewLoadsTheNewPath() throws {
        let controller = window("a/A.ipynb")
        let tab = try XCTUnwrap(controller.activePage)
        moves(controller).moved(from: path("a"), to: path("b"))
        let target = try XCTUnwrap(WindowTarget.file(serverPath: path("b/A.ipynb"), in: .thisDevice))
        XCTAssertEqual(tab.target, target)
        XCTAssertEqual(tab.loaded, target)
        XCTAssertEqual(tab.page.pendingCommands, [])
    }

    func testATabWithoutAWebViewClosesWhenItsFileIsTrashed() throws {
        let controller = window("Other.ipynb")
        let kept = controller.selectedID
        controller.addPageTab(
            target: .file(root.appendingPathComponent("a/A.ipynb")), place: .thisDevice, machineName: nil)
        moves(controller).trashed(path("a"))
        XCTAssertEqual(controller.sessions.map(\.id), [kept])
    }
}
#endif
