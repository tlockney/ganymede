#if os(iOS)
import XCTest

/// ⌘W on the iPad closes tabs and never the window (#1241). With the menu's
/// Close Tab disabled, ⌘W went to the system's Close Window, which closed the
/// scene and the app with it.
@MainActor
final class IOSCloseTabKeyUITests: GanymedeUITestCase {
    /// From the blank start tab: ⌘T opens a second tab, ⌘W closes it, and
    /// ⌘W on the lone blank start tab does nothing.
    func testIPadCloseTabKeyFromTheBlankStartTab() throws {
        try XCTSkipUnless(isPad, "iPad-only tab key test")

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp()
        let tabs = elements("ipad-tab")
        // The strip shows from two tabs. `typeShortcut` types ⌘T again while
        // UIKit hasn't registered the app's keys yet (#1218).
        try openSecondTab(tabs)

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitUntil(timeout: 10) { tabs.count == 0 }, "⌘W closes the new tab")
        XCTAssertEqual(app.state, .runningForeground, "⌘W keeps the app")

        // The lone blank start tab: nothing to close, and the window stays.
        app.typeKey("w", modifierFlags: .command)
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        XCTAssertEqual(app.state, .runningForeground, "⌘W on the start tab keeps the app")
        XCTAssertTrue(app.windows.firstMatch.exists)
    }

    /// With a notebook open: ⌘W closes the new tab, then the notebook's tab
    /// (leaving the blank start tab), then does nothing.
    func testIPadCloseTabKeyWithANotebook() throws {
        try XCTSkipUnless(isPad, "iPad-only tab key test")

        try writeNotebook(relativePath: "close-key.ipynb", cells: [codeCell("console.log('close-key');")])
        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "close-key.ipynb")
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("close-key")
        let tabs = elements("ipad-tab")
        try openSecondTab(tabs)

        // 1: closes the new tab; the notebook's tab is left, alone (the strip
        // still shows a lone notebook tab, and hides for the start tab).
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitUntil(timeout: 10) { tabs.count == 1 }, "⌘W closes the new tab")
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(waitUntil(timeout: 10) { notebookShown }, "the notebook's tab is left")

        // 2: closes the notebook's tab into the blank start tab.
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitUntil(timeout: 10) { !notebookShown }, "⌘W closes the last notebook tab")
        XCTAssertEqual(tabs.count, 0, "the blank start tab alone hides the strip")
        XCTAssertEqual(app.state, .runningForeground, "closing the last tab keeps the app")

        // 3: the lone blank start tab stays.
        app.typeKey("w", modifierFlags: .command)
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        XCTAssertEqual(app.state, .runningForeground, "⌘W on the start tab keeps the app")
        XCTAssertFalse(notebookShown)
        XCTAssertTrue(app.windows.firstMatch.exists)
    }

    /// With Close Tab moved to ⌥⌘W in Settings › Shortcuts, ⌘W closes
    /// nothing and keeps the app (#1242): no command has it, so the system's
    /// Close Window would take it. ⌥⌘W closes the tab.
    func testIPadCommandWKeepsTheWindowWhenCloseTabHasAnotherKey() throws {
        try XCTSkipUnless(isPad, "iPad-only tab key test")

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(extraArguments: ["--uitest-menu-keys", #"{"menu:close-tab":"Accel Alt W"}"#])
        let tabs = elements("ipad-tab")
        // ⌘T working first means the app has its key commands (#1218), so a
        // ⌘W that does nothing below is the app's doing, not a lost press.
        try openSecondTab(tabs)

        app.typeKey("w", modifierFlags: .command)
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        XCTAssertEqual(app.state, .runningForeground, "⌘W keeps the app")
        XCTAssertTrue(app.windows.firstMatch.exists)
        XCTAssertEqual(tabs.count, 2, "⌘W is no longer Close Tab's key")

        app.typeKey("w", modifierFlags: [.command, .option])
        XCTAssertTrue(waitUntil(timeout: 10) { tabs.count == 0 }, "⌥⌘W closes the new tab")

        // On the lone blank start tab too.
        app.typeKey("w", modifierFlags: .command)
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        XCTAssertEqual(app.state, .runningForeground, "⌘W on the start tab keeps the app")
        XCTAssertTrue(app.windows.firstMatch.exists)
    }

    /// With the scene's focused tab commands withheld, as after a first launch
    /// (#1348, #1456), Close Tab is still in the menu and holds ⌘W: it closes
    /// the second tab through the key scene's commands, and on the lone blank
    /// start tab the app stays.
    func testIPadCommandWClosesTabsWithoutFocusedMenuValues() throws {
        try XCTSkipUnless(isPad, "iPad-only tab key test")

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(extraArguments: ["--uitest-no-focused-menu-values"])
        let tabs = elements("ipad-tab")
        // Fails rather than skips: under the hook ⌘T is New Tab from the
        // key scene's commands (#1456), which must work however UIKit took
        // the keys (#1218).
        guard openSecondTabUnderHook(tabs) else { return }

        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(waitUntil(timeout: 10) { tabs.count == 0 }, "⌘W closes the new tab")
        XCTAssertEqual(app.state, .runningForeground, "⌘W keeps the app")

        // The lone blank start tab: nothing to close, and the window stays.
        app.typeKey("w", modifierFlags: .command)
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        XCTAssertEqual(app.state, .runningForeground, "⌘W on the start tab keeps the app")
        XCTAssertTrue(app.windows.firstMatch.exists)
    }

    /// With the focused tab commands withheld, ⌘W closes a notebook's tab
    /// with no ⌘T first (#1456): Close Tab asks the key scene's probe for the
    /// commands. Without that fallback ⌘W does nothing, and the test fails.
    func testIPadCommandWClosesANotebookTabWithoutFocusedMenuValues() throws {
        try XCTSkipUnless(isPad, "iPad-only tab key test")

        try writeNotebook(relativePath: "close-key.ipynb", cells: [codeCell("console.log('close-key');")])
        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "close-key.ipynb", extraArguments: ["--uitest-no-focused-menu-values"])
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("close-key")

        // `typeShortcut` types ⌘W again while UIKit hasn't registered the
        // app's keys yet (#1218); it stops at the first press that closes.
        let closed = typeShortcut("w", modifierFlags: .command, retries: 12) { !notebookTextShown("close-key") }
        XCTAssertTrue(closed, "⌘W closes the notebook's tab with no focused tab commands (#1456, #1218)")
        XCTAssertEqual(app.state, .runningForeground, "closing the last tab keeps the app")
    }

    /// Whether the notebook's cell shows in the selected tab.
    private var notebookShown: Bool { notebookTextShown("close-key") }

    private func openSecondTab(_ tabs: XCUIElementQuery) throws {
        let opened = typeShortcut("t", modifierFlags: .command, retries: 12) { tabs.count == 2 }
        // On some simulator runs UIKit never registers the keys (#1218); the
        // test can't press ⌘W then, so it says so rather than failing.
        if !opened { throw XCTSkip("The simulator never took ⌘T as a key command (#1218)") }
    }
}
#endif
