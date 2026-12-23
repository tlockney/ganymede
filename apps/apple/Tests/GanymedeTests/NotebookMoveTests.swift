import JavaScriptCore
import WebKit
import XCTest

/// How a restored notebook's move reaches its page (#1224): as a global set
/// by a document-start script, for one load.
final class NotebookMoveTests: XCTestCase {
    private let move = NotebookMove(from: "/nb/a.ipynb", to: "/nb/b.ipynb")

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
            context.evaluateScript(NotebookMove(from: name, to: name + ".new").pageScriptSource)
            XCTAssertNil(context.exception, name)
            XCTAssertEqual(context.evaluateScript("window.ganymedeMoved.from")?.toString(), name)
            XCTAssertEqual(context.evaluateScript("window.ganymedeMoved.to")?.toString(), name + ".new")
        }
    }

    @MainActor
    func testTheScriptRunsBeforeTheMainFramesPage() {
        XCTAssertEqual(move.pageScript.injectionTime, .atDocumentStart)
        XCTAssertTrue(move.pageScript.isForMainFrameOnly)
    }

    /// Spent by the commit of the load it was given to, not by another's, and
    /// kept for a load tried again.
    func testOneLoadGetsTheMove() {
        var delivery = NotebookMoveDelivery()
        delivery.pending = move
        let failed = NSObject(), other = NSObject(), retry = NSObject()
        delivery.started(failed)
        delivery.started(retry)
        XCTAssertFalse(delivery.committed(failed))
        XCTAssertFalse(delivery.committed(other))
        XCTAssertFalse(delivery.committed(nil))
        XCTAssertEqual(delivery.pending, move)
        XCTAssertTrue(delivery.committed(retry))
        XCTAssertNil(delivery.pending)
        XCTAssertFalse(delivery.committed(retry), "a later commit has none")
    }

    /// Installing the scripts again after the commit leaves it out.
    @MainActor
    func testTheScriptIsNotInstalledAfterItsLoad() {
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        var delivery = NotebookMoveDelivery()
        delivery.pending = move
        func install() -> [String] {
            PageScripts.install(
                on: view, loaded: nil, place: .thisDevice,
                settings: PlaceSettings(sharesName: false, usesDevice: false),
                extraScripts: delivery.pending.map { [$0.pageScript] } ?? [])
            return view.configuration.userContentController.userScripts.map(\.source)
        }
        let load = NSObject()
        delivery.started(load)
        XCTAssertTrue(install().contains(move.pageScriptSource))
        XCTAssertTrue(delivery.committed(load))
        XCTAssertFalse(install().contains(move.pageScriptSource))
    }
}
