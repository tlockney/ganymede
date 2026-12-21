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

    /// ⌘N on the blank start tab opens a notebook.
    func testIPadCommandNOpensANotebookWithoutFocusedMenuValues() throws {
        try XCTSkipUnless(isPad, "iPad-only tab key test")

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(extraArguments: ["--uitest-no-focused-menu-values"])

        let runButton = element("run-button")
        // Only an open notebook has an enabled Run button.
        let opened = typeShortcut("n", modifierFlags: .command, retries: 12) { runButton.exists && runButton.isEnabled }
        XCTAssertTrue(opened, "⌘N opens a notebook from the blank start tab with no focused tab commands (#1456, #1218)")
        if opened { waitForNotebookOpen(timeout: 35) }
        XCTAssertEqual(app.state, .runningForeground)
    }
}
#endif
