#if os(iOS)
import XCTest

/// The Keyboard Shortcuts overlay on the iPad (#1170, #1345, #1248): ⌥⌘/
/// opens and closes it through Help › Keyboard Shortcuts, a native menu key
/// that wins before WebKit, and Esc closes it. The page's own `?` and H are
/// IOSKeyDeliveryUITests'.
@MainActor
final class IOSShortcutsOverlayUITests: GanymedeUITestCase {
    func testIPadKeyboardShortcutsOverlayOpensAndClosesOnItsKey() throws {
        try XCTSkipUnless(isPad, "iPad-only keyboard shortcut test")

        try writeNotebook(
            relativePath: "overlay.ipynb",
            cells: [markdownCell("Overlay prose"), codeCell("console.log('ipad-overlay');")]
        )
        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "overlay.ipynb", extraArguments: ["--uitest-key-log"])
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("Overlay prose", timeout: 25)
        let overlay = shortcutsOverlay
        XCTAssertFalse(overlay.exists)

        // Command mode. The presses in the first 15 to 20 seconds after a
        // launch can arrive without their modifiers, before UIKit has the
        // scene's key commands (#1218), so `typeShortcut` types it again for
        // longer than its default, as IOSCloseTabKeyUITests does.
        waitFor(webText("Overlay prose"), timeout: 10).tap()
        XCTAssertTrue(typeShortcut("/", modifierFlags: [.command, .option], retries: 12) { overlay.exists })

        // Esc closes it. An iPad keyboard has no Esc key; ⌘. is its Esc,
        // which UIKit gives as `UIKeyInputEscape` and the app hands the page
        // as Esc (#1347). A typed Esc never reaches the app on the simulator
        // (seen in the key log on CI), so ⌘. stands in for it here.
        app.typeKey(".", modifierFlags: [.command])
        waitForDisappear(overlay, timeout: 10)

        // And opens again with its key.
        XCTAssertTrue(
            typeShortcut("/", modifierFlags: [.command, .option], retries: 2) { overlay.exists },
            "⌥⌘/ didn't open the overlay again after Esc closed it")

        // The same key closes it: the menu toggles, and the page doesn't act
        // on the press as well (which would close it and open it again).
        app.typeKey("/", modifierFlags: [.command, .option])
        waitForDisappear(overlay, timeout: 10)

        // And opens it again.
        XCTAssertTrue(
            typeShortcut("/", modifierFlags: [.command, .option], retries: 2) { overlay.exists },
            "⌥⌘/ didn't open the overlay again after it closed")
        app.typeKey("/", modifierFlags: [.command, .option])
        waitForDisappear(overlay, timeout: 10)

        // In a cell (edit mode), where the page had the key before and a text
        // input session is active: the menu key opens and closes it too, and
        // the page doesn't act on it as well.
        waitFor(webText("ipad-overlay"), timeout: 10).tap()
        XCTAssertTrue(typeShortcut("/", modifierFlags: [.command, .option]) { overlay.exists })
        app.typeKey("/", modifierFlags: [.command, .option])
        waitForDisappear(overlay, timeout: 10)
    }

    /// A key given to Keyboard Shortcuts in Settings › Shortcuts becomes the
    /// Help item's key (#1345): the new key opens the overlay and ⌥⌘/ doesn't.
    /// The launch argument seeds the page's row and the menu's store, as the
    /// page's `app-command-keys` message would.
    func testIPadKeyboardShortcutsTakesTheKeyFromSettings() throws {
        try XCTSkipUnless(isPad, "iPad-only keyboard shortcut test")

        try writeNotebook(
            relativePath: "overlay-key.ipynb",
            cells: [markdownCell("Overlay key prose"), codeCell("console.log('ipad-overlay-key');")]
        )
        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(
            openPath: "overlay-key.ipynb",
            extraArguments: ["--uitest-menu-keys", #"{"menu:keyboard-shortcuts":"Accel Alt K"}"#, "--uitest-key-log"])
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("Overlay key prose", timeout: 25)
        let overlay = shortcutsOverlay
        XCTAssertFalse(overlay.exists)

        // The same warm-up as above (#1218).
        waitFor(webText("Overlay key prose"), timeout: 10).tap()
        XCTAssertTrue(typeShortcut("k", modifierFlags: [.command, .option], retries: 12) { overlay.exists })
        app.typeKey("k", modifierFlags: [.command, .option])
        waitForDisappear(overlay, timeout: 10)

        // ⌥⌘/ was the item's own key, which the person's replaced.
        app.typeKey("/", modifierFlags: [.command, .option])
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        XCTAssertFalse(overlay.exists, "⌥⌘/ is no longer Keyboard Shortcuts' key")
    }
}
#endif
