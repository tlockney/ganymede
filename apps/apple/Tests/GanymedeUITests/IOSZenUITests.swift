#if os(iOS)
import XCTest

/// iPad Zen mode (#1173): ⌃⌘Z hides and restores the sidebar and toolbar, and
/// rotating in Zen mode doesn't bring the sidebar back.
@MainActor
final class IOSZenUITests: GanymedeUITestCase {
    func testIPadZenModeHidesAndRestoresSidebarAndToolbar() throws {
        try XCTSkipUnless(isPad, "iPad-only Zen mode test")

        try writeNotebook(relativePath: "zen.ipynb", cells: [codeCell("console.log('ipad-zen');")])
        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "zen.ipynb")
        waitForNotebookOpen(timeout: 35)
        let sidebar = element("sidebar-tab-files")
        let toolbarItem = element("more-menu")
        waitFor(sidebar, timeout: 10)
        waitFor(toolbarItem, timeout: 10)

        // A hidden split-view column stays in the tree, off screen, so
        // "hidden" means not hittable, as the rotation test checks (#208).
        // `typeShortcut` types it again if the first press is lost (#1218).
        XCTAssertTrue(typeShortcut("z", modifierFlags: [.control, .command]) {
            !sidebar.exists || !sidebar.isHittable
        })
        XCTAssertTrue(waitUntil(timeout: 10) { !toolbarItem.exists || !toolbarItem.isHittable })

        // Rotating to portrait and back in Zen mode leaves the sidebar hidden.
        XCUIDevice.shared.orientation = .portrait
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        XCTAssertFalse(sidebar.exists && sidebar.isHittable)
        XCUIDevice.shared.orientation = .landscapeLeft
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        XCTAssertFalse(sidebar.exists && sidebar.isHittable, "widening in Zen mode keeps the sidebar hidden")
        XCTAssertFalse(toolbarItem.exists && toolbarItem.isHittable)

        // Keys are registered by now, so later presses must work first time.
        app.typeKey("z", modifierFlags: [.control, .command])
        XCTAssertTrue(waitUntil(timeout: 10) { sidebar.isHittable })
        XCTAssertTrue(waitUntil(timeout: 10) { toolbarItem.isHittable })
    }

    /// A key given to Enter or Exit Zen Mode in Settings › Shortcuts runs it
    /// in place of ⌃⌘Z (#1169). The launch argument seeds the store as the
    /// page's `app-command-keys` message would (`UserMenuKeys.receive`, covered
    /// by `UserMenuKeysTests`).
    func testIPadZenModeTakesTheKeyFromSettings() throws {
        try XCTSkipUnless(isPad, "iPad-only Zen mode test")

        try writeNotebook(relativePath: "zen-key.ipynb", cells: [codeCell("console.log('ipad-zen-key');")])
        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(
            openPath: "zen-key.ipynb",
            extraArguments: ["--uitest-menu-keys", #"{"toggle-zen":"Accel Alt Y"}"#])
        waitForNotebookOpen(timeout: 35)
        let sidebar = element("sidebar-tab-files")
        waitFor(sidebar, timeout: 10)

        XCTAssertTrue(typeShortcut("y", modifierFlags: [.command, .option]) {
            !sidebar.exists || !sidebar.isHittable
        })
        app.typeKey("y", modifierFlags: [.command, .option])
        XCTAssertTrue(waitUntil(timeout: 10) { sidebar.isHittable })

        // ⌃⌘Z was the item's own key, which the user's replaced.
        app.typeKey("z", modifierFlags: [.control, .command])
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        XCTAssertTrue(sidebar.isHittable, "⌃⌘Z is no longer Zen mode's key")
    }

    /// ⌥⌘T hides and shows the toolbar alone: the sidebar stays (#1173).
    /// The palette path (⇧⌘P, "Enter Zen Mode") isn't covered here: no iOS UI
    /// test drives the page's palette, and the page's own test covers its rows.
    func testIPadToolbarToggleLeavesTheSidebar() throws {
        try XCTSkipUnless(isPad, "iPad-only toolbar test")

        try writeNotebook(relativePath: "bar.ipynb", cells: [codeCell("console.log('ipad-bar');")])
        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "bar.ipynb")
        waitForNotebookOpen(timeout: 35)
        let sidebar = element("sidebar-tab-files")
        let toolbarItem = element("more-menu")
        waitFor(sidebar, timeout: 10)
        waitFor(toolbarItem, timeout: 10)

        XCTAssertTrue(typeShortcut("t", modifierFlags: [.command, .option]) {
            !toolbarItem.exists || !toolbarItem.isHittable
        })
        XCTAssertTrue(sidebar.isHittable, "only the toolbar goes")

        app.typeKey("t", modifierFlags: [.command, .option])
        XCTAssertTrue(waitUntil(timeout: 10) { toolbarItem.isHittable })
        XCTAssertTrue(sidebar.isHittable)
    }
}
#endif
