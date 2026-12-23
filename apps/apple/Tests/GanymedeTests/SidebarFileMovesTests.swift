#if os(macOS)
import AppKit
import WebKit
import XCTest

/// The Mac sidebar's renames and trashes, against the pages of every window
/// (#1226).
@MainActor
final class SidebarFileMovesTests: XCTestCase {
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
        SidebarFileMoves(place: place, controllers: controllers)
    }

    /// The tab's page as one that has its web view and shows `name`.
    @discardableResult
    private func hydrate(_ tab: PageTabState?, showing name: String, dirty: Bool = false) throws -> PageModel {
        let page = try XCTUnwrap(tab).page
        let web = WKWebView()
        webViews.append(web)
        page.webView = web
        var state = PageState()
        state.path = path(name)
        state.dirty = dirty
        page.update(state)
        return page
    }

    private func moved(_ from: String, _ to: String?) -> String {
        PageCommand.script("file-moved", arg: PageState.fileMoved(from: path(from), to: to.map { path($0) }))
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
