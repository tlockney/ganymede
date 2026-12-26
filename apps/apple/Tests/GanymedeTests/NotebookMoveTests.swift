import JavaScriptCore
import WebKit
import XCTest

/// How a restored notebook's move reaches its page (#1224): as a global set
/// by a document-start script, until the page has a notebook open.
final class NotebookMoveTests: XCTestCase {
    private let move = NotebookMove(
        from: "/nb/a.ipynb", to: "/nb/b.ipynb",
        at: Date(timeIntervalSince1970: 1_766_000_000.125))

    /// The script's source, run, gives back exactly the names it was made of.
    func testTheScriptSetsOddNamesAsTheyAre() throws {
        let names = [
            "/nb/it's \"quoted\".ipynb",
            "/nb/</script><script>alert(1)</script>.ipynb",
            "/nb/line\u{2028}and\u{2029}paragraph.ipynb",
            "/nb/back\\slash\nand newline.ipynb",
        ]
        for name in names {
            let context = try XCTUnwrap(JSContext())
            context.evaluateScript("var window = {};")
            context.evaluateScript(
                NotebookMove(from: name, to: name + ".new", at: move.at).pageScriptSource)
            XCTAssertNil(context.exception, name)
            XCTAssertEqual(context.evaluateScript("window.ganymedeMoved.from")?.toString(), name)
            XCTAssertEqual(context.evaluateScript("window.ganymedeMoved.to")?.toString(), name + ".new")
        }
    }

    /// `at` is a whole number of ms, exact.
    func testTheScriptCarriesTheTime() throws {
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("var window = {};")
        context.evaluateScript(move.pageScriptSource)
        XCTAssertEqual(
            context.evaluateScript("window.ganymedeMoved.at === 1766000000125")?.toBool(), true)
        XCTAssertEqual(
            move.pageScriptSource,
            #"window.ganymedeMoved = {"at":1766000000125,"from":"\/nb\/a.ipynb","to":"\/nb\/b.ipynb"};"#)
    }

    @MainActor
    func testTheScriptRunsBeforeTheMainFramesPage() {
        XCTAssertEqual(move.pageScript.injectionTime, .atDocumentStart)
        XCTAssertTrue(move.pageScript.isForMainFrameOnly)
    }

    #if os(macOS)
    /// A tab's move is installed with the other page scripts, and
    /// leaves it out once the page has a notebook open.
    @MainActor
    func testTheViewHasTheScriptUntilThePageOpensTheNotebook() {
        let tab = movedTab()
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        func install() -> [String] {
            PageScripts.install(
                on: view, loaded: nil, place: .thisDevice,
                settings: PlaceSettings(sharesName: false, usesDevice: false), move: tab.move,
                unheard: [], localRoot: nil)
            return view.configuration.userContentController.userScripts.map(\.source)
        }
        XCTAssertTrue(install().contains(move.pageScriptSource))
        tab.pageOpened(nil)
        XCTAssertTrue(install().contains(move.pageScriptSource), "nothing is open yet")
        tab.pageOpened("nb/b.ipynb")
        XCTAssertNil(tab.movedFrom)
        XCTAssertFalse(install().contains(move.pageScriptSource))
    }

    /// Reading the tab's place again, which can give it a new web view,
    /// leaves the move for that view.
    @MainActor
    func testReadingAChangedPlaceKeepsTheMove() {
        let tab = movedTab()
        tab.readPlace(currentPlace: .thisMac(UUID().uuidString), thisMacRoot: { _ in nil })
        XCTAssertEqual(tab.move, move)
    }

    @MainActor
    private func movedTab() -> PageTabState {
        let target = WindowTarget.file(URL(fileURLWithPath: move.to, isDirectory: false))
        let tab = PageTabState(
            target: target, loaded: target, loadedPlace: .thisDevice,
            pagePlace: WorkspacePagePlace(place: .thisDevice, root: nil),
            sidebarRoot: URL(fileURLWithPath: "/nb", isDirectory: true))
        tab.pendingMove = .init(from: move.from, at: move.at)
        return tab
    }
    #endif
}
