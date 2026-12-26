#if os(iOS)
import XCTest

extension GanymedeUITestCase {
    /// Whether `text` shows in the selected tab's web view. CodeMirror splits
    /// the source into spans; its text view holds it whole.
    func notebookTextShown(_ text: String) -> Bool {
        let web = selectedWebView(timeout: 2)
        let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        return web.staticTexts.containing(predicate).firstMatch.exists
            || web.textViews.matching(predicate).firstMatch.exists
    }

    /// Types ⌘T until a second tab opens, and fails the test when it never
    /// does. For launches with `--uitest-no-focused-menu-values`, where New
    /// Tab runs on the key scene's commands (#1456) and must work however
    /// UIKit took the keys (#1218). Returns whether the tab opened.
    func openSecondTabUnderHook(_ tabs: XCUIElementQuery, file: StaticString = #filePath, line: UInt = #line) -> Bool {
        let opened = typeShortcut("t", modifierFlags: .command, retries: 12) { tabs.count == 2 }
        XCTAssertTrue(opened, "⌘T opens a second tab with no focused tab commands (#1456, #1218)", file: file, line: line)
        return opened
    }
}

/// The iPad's other tab menu items under `--uitest-no-focused-menu-values`
/// (#1456): tab cycling and New Notebook take the key scene's commands when
/// pressed, as Close Tab does.
@MainActor
final class IOSTabMenuFallbackUITests: GanymedeUITestCase {
    /// ⌃Tab cycles from the blank second tab back to the notebook's tab.
    func testIPadControlTabCyclesTabsWithoutFocusedMenuValues() throws {
        try XCTSkipUnless(isPad, "iPad-only tab key test")

        try writeNotebook(relativePath: "cycle-key.ipynb", cells: [codeCell("console.log('cycle-key');")])
        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "cycle-key.ipynb", extraArguments: ["--uitest-no-focused-menu-values"])
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("cycle-key")
        let tabs = elements("ipad-tab")
        guard openSecondTabUnderHook(tabs) else { return }
        XCTAssertTrue(waitUntil(timeout: 10) { !notebookTextShown("cycle-key") }, "the new blank tab is selected")

        // The press can be lost until UIKit has the app's keys (#1217).
        let cycled = typeShortcut(XCUIKeyboardKey.tab.rawValue, modifierFlags: .control, retries: 12) {
            notebookTextShown("cycle-key")
        }
        XCTAssertTrue(cycled, "⌃Tab selects the notebook's tab with no focused tab commands (#1456, #1217)")
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// ⌘N on the API reference tab opens a notebook in a tab of its own. The
    /// scene has no page there, so New Notebook's page fallback does nothing
    /// and only the tab commands can open it. (From a notebook's tab, the
    /// page's `new-notebook` opens a tab too, so it wouldn't tell them apart.)
    func testIPadCommandNOpensANotebookWithoutFocusedMenuValues() throws {
        try XCTSkipUnless(isPad, "iPad-only tab key test")

        try writeNotebook(relativePath: "new-key.ipynb", cells: [codeCell("console.log('new-key');")])
        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "new-key.ipynb", extraArguments: ["--uitest-no-focused-menu-values"])
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("new-key")

        waitFor(element("sidebar-tab-reference"), timeout: 15).tap()
        let entry = app.buttons
            .containing(NSPredicate(format: "label CONTAINS 'jupyter.display'"))
            .firstMatch
        waitFor(entry, timeout: 20).tap()
        waitFor(element("api-reference-view"), timeout: 25)
        // Only a notebook's tab has a Run button.
        XCTAssertTrue(waitUntil(timeout: 10) { !element("run-button").exists }, "the reference tab is selected")
        let tabs = elements("ipad-tab")
        XCTAssertEqual(tabs.count, 2, "the notebook's tab and the reference's")

        // At least three, so a slow open isn't pressed again past the count.
        let opened = typeShortcut("n", modifierFlags: .command, retries: 12) { tabs.count >= 3 }
        XCTAssertTrue(opened, "⌘N opens a tab from the reference tab with no focused tab commands (#1456, #1269)")
        guard opened else { return }
        waitForNotebookOpen(timeout: 35)
        XCTAssertEqual(tabs.count, 3, "one new tab")
        XCTAssertFalse(notebookTextShown("new-key"), "the new tab has a notebook of its own")

        // The first notebook is still in its tab.
        let first = tabs.matching(NSPredicate(format: "label CONTAINS 'new-key'")).firstMatch
        waitFor(first, timeout: 10).tap()
        XCTAssertTrue(waitUntil(timeout: 20) { notebookTextShown("new-key") }, "the first notebook is in its own tab")
        XCTAssertEqual(app.state, .runningForeground)
    }
}
#endif
