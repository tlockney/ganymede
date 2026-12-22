#if os(iOS)
import XCTest

/// The iPad's hardware keys reach the notebook: right after it opens, with
/// no tap first (#1217), and in command mode, where WebKit gives the page no
/// keydown and the app hands it the press (#1347). `typeKey` on the simulator
/// sends hardware keyboard events, as a keyboard attached to an iPad does.
@MainActor
final class IOSKeyDeliveryUITests: GanymedeUITestCase {
    /// The page's code cell editors: a cell A or B inserts is a code cell.
    private var editorCount: Int {
        selectedWebView(timeout: 2).textViews.count
    }

    private func openNotebook(_ name: String, prose: String, code: String) throws {
        try writeNotebook(relativePath: name, cells: [markdownCell(prose), codeCell(code)])
        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: name, extraArguments: ["--uitest-key-log"])
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView(prose, timeout: 25)
    }

    /// #1217: right after a notebook opens, with nothing tapped, a key goes
    /// to the notebook. Before, nothing was first responder, so the press
    /// reached neither the page nor anything else. B is typed once: a key
    /// with no modifier isn't changed after a launch as ⌘, ⌃, ⌥ and ⇧ ones
    /// can be (#1218). It also checks the page runs the press once: on CI
    /// WebKit passed that first press to the page too, after the app's.
    func testIPadKeysWorkRightAfterANotebookOpensWithNoTap() throws {
        try XCTSkipUnless(isPad, "iPad-only keyboard test")
        try openNotebook("first-key.ipynb", prose: "First key prose", code: "console.log('first-key');")
        let before = editorCount
        XCTAssertEqual(before, 1, "one code cell's editor")

        // B: insert a cell below, in command mode.
        app.typeKey("b", modifierFlags: [])
        XCTAssertTrue(
            waitUntil(timeout: 10) { editorCount == before + 1 },
            "B right after the notebook opened didn't insert a cell: \(editorCount) editors")

        // ?: the keyboard shortcuts overlay. Shift is a modifier, and in the
        // first seconds after a launch the simulator can drop it (#1218; on
        // CI `?` arrived as a bare `/`, which does nothing), so it's typed
        // again until the overlay shows.
        let overlay = shortcutsOverlay
        XCTAssertFalse(overlay.exists)
        XCTAssertTrue(typeShortcut("?", modifierFlags: [], retries: 12) { overlay.exists })
        // Closed by its menu key, which can be lost after a launch (#1218).
        XCTAssertTrue(typeShortcut("/", modifierFlags: [.command, .option], retries: 12) { !overlay.exists })
    }

    /// The overlay's filter, empty or not: its value, or its placeholder.
    private var overlayFilterText: String {
        let web = selectedWebView(timeout: 2)
        let search = web.searchFields.firstMatch
        let field = search.exists ? search : web.textFields.firstMatch
        return (field.value as? String) ?? ""
    }

    /// The first key after a notebook opens, with nothing tapped, is `?`:
    /// it opens the overlay, which focuses its filter, and WebKit's late
    /// duplicate of the press (#1217) would land there and type `?`. The
    /// page stops it: the press was dispatched outside a field.
    func testIPadFirstKeyOpeningTheOverlayIsNotTypedInItsFilter() throws {
        try XCTSkipUnless(isPad, "iPad-only keyboard test")
        try openNotebook("first-overlay.ipynb", prose: "Overlay prose", code: "console.log('first-overlay');")
        let overlay = shortcutsOverlay
        XCTAssertFalse(overlay.exists)
        // Typed again while Shift is lost after the launch (#1218): a bare
        // `/` does nothing in command mode.
        XCTAssertTrue(typeShortcut("?", modifierFlags: [], retries: 12) { overlay.exists })
        // WebKit's duplicate came up to 2.2 s after the press on CI.
        RunLoop.current.run(until: Date().addingTimeInterval(4))
        let text = overlayFilterText
        XCTAssertFalse(text.contains("?") || text.contains("/"), "the press was typed in the filter: \(text)")
    }

    /// The keyboard goes with the selected iPad tab: keys typed on another
    /// tab don't reach the notebook whose tab was left (where X would cut
    /// its cells), and reach it again, with no tap, when its tab is back.
    func testIPadKeysGoWithTheSelectedTab() throws {
        try XCTSkipUnless(isPad, "iPad-only keyboard test")
        try openNotebook("tab-keys.ipynb", prose: "Tab keys prose", code: "console.log('tab-keys');")
        waitFor(webText("Tab keys prose"), timeout: 10).tap()
        // A hidden tab's web view has no children in the accessibility tree
        // (#1227), so the notebook's editors can be counted only while its
        // tab is the selected one.
        let editors = { self.editorCount }
        let before = editors()
        XCTAssertEqual(before, 1, "one code cell's editor")
        app.typeKey("b", modifierFlags: [])
        XCTAssertTrue(waitUntil(timeout: 10) { editors() == before + 1 }, "B didn't insert a cell")

        let tabs = elements("ipad-tab")
        XCTAssertTrue(
            typeShortcut("t", modifierFlags: .command, retries: 12) { tabs.count == 2 },
            "⌘T didn't open a second tab")
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        app.typeKey("b", modifierFlags: [])
        app.typeKey("b", modifierFlags: [])
        RunLoop.current.run(until: Date().addingTimeInterval(4))

        let named = tabs.matching(NSPredicate(format: "label CONTAINS %@", "tab-keys")).firstMatch
        (named.exists ? named : tabs.element(boundBy: 0)).tap()
        let prose = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", "Tab keys prose", "Tab keys prose")
        XCTAssertTrue(
            waitUntil(timeout: 10) {
                self.selectedWebView(timeout: 1).descendants(matching: .any).matching(prose).firstMatch.exists
            },
            "the notebook's tab is back")
        // Counted once its tab is back and its editors have settled: the two
        // B presses on the other tab would show here as two more cells.
        XCTAssertTrue(waitUntil(timeout: 5) { editors() >= before + 1 }, "the notebook's editors are back")
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        // Waited for, not read once: right after the tab comes back its web
        // view can briefly list no children (#1227), and a single read then
        // saw 0 editors. A leak shows as more cells, which never matches.
        XCTAssertTrue(
            waitUntil(timeout: 5) { editors() == before + 1 },
            "B on the new tab reached the notebook whose tab was left: \(editors()) editors")
        app.typeKey("b", modifierFlags: [])
        XCTAssertTrue(
            waitUntil(timeout: 10) { editors() >= before + 2 },
            "B didn't reach the notebook when its tab came back: \(editors()) editors")
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        XCTAssertTrue(waitUntil(timeout: 5) { editors() == before + 2 }, "one B, one cell: \(editors()) editors")
    }

    /// #1347: in command mode after a tap on a cell, the notebook's own keys
    /// reach the page: B and A insert cells, K and J move between them, X
    /// cuts one, and `?` and H open the shortcuts overlay.
    func testIPadCommandModeKeysReachThePage() throws {
        try XCTSkipUnless(isPad, "iPad-only keyboard test")
        try openNotebook("command-keys.ipynb", prose: "Command prose", code: "console.log('command-keys');")
        // Command mode, on the Markdown cell.
        waitFor(webText("Command prose"), timeout: 10).tap()
        let before = editorCount
        XCTAssertEqual(before, 1, "one code cell's editor")

        app.typeKey("b", modifierFlags: [])
        XCTAssertTrue(waitUntil(timeout: 10) { editorCount == before + 1 }, "B didn't insert a cell below")
        app.typeKey("a", modifierFlags: [])
        XCTAssertTrue(waitUntil(timeout: 10) { editorCount == before + 2 }, "A didn't insert a cell above")

        // Cells: the Markdown cell, A's (active), B's, the code cell. K up
        // to the Markdown cell and X cuts it: its text goes. (Not D D: on CI
        // a `typeKey` can take over a second, longer than the page waits for
        // a chord's second key.)
        let prose = webText("Command prose")
        app.typeKey("k", modifierFlags: [])
        app.typeKey("x", modifierFlags: [])
        waitForDisappear(prose, timeout: 10)
        XCTAssertEqual(editorCount, before + 2, "X cut a code cell, not the Markdown cell K went to")
        // A's cell is active now; J down to B's, and X cuts it.
        app.typeKey("j", modifierFlags: [])
        app.typeKey("x", modifierFlags: [])
        XCTAssertTrue(waitUntil(timeout: 10) { editorCount == before + 1 }, "J then X didn't cut a cell")

        let overlay = shortcutsOverlay
        XCTAssertFalse(overlay.exists)
        app.typeKey("?", modifierFlags: [])
        waitFor(overlay, timeout: 10)
        XCTAssertTrue(typeShortcut("/", modifierFlags: [.command, .option], retries: 12) { !overlay.exists })
        // H opens it too.
        app.typeKey("h", modifierFlags: [])
        waitFor(overlay, timeout: 10)
        app.typeKey("/", modifierFlags: [.command, .option])
        waitForDisappear(overlay, timeout: 10)
    }
}
#endif
