#if os(iOS)
import XCTest

/// The iPhone keeps ⌥⌘/ for the page (#1350, #1345). The iPad's Help ›
/// Keyboard Shortcuts menu item owns that key there, and the page then drops
/// its own row's "+" and its own key press. The iPhone has no menu, so two
/// call sites leave the item out (`phone: isPhone` where the notebook's list
/// is sent, the idiom check where Settings › Shortcuts answers the page).
/// The iPhone sends and answers none of those lists, so each test turns the
/// list on with `--uitest-phone-app-commands`, which runs the call site; one
/// test leaves it off, as the app ships.
@MainActor
final class IOSPhoneShortcutsKeyUITests: GanymedeUITestCase {
    private static let keyboardShortcutsID = "menu:keyboard-shortcuts"
    private var addKeyboardShortcuts: XCUIElement {
        app.webViews.buttons["Add a shortcut to Keyboard Shortcuts"].firstMatch
    }

    /// Opens Settings › Keyboard Shortcuts, the page's own list.
    private func openSettingsShortcuts() {
        waitFor(element("settings-button"), timeout: 45).tap()
        let row = element("settings-keyboard-shortcuts")
        for _ in 0..<12 {
            if row.exists, row.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(waitUntil(timeout: 10, condition: { row.isHittable }), "Settings' Keyboard Shortcuts row")
        row.tap()
    }

    /// As shipped: the iPhone's Settings › Shortcuts has no app commands, so
    /// the page's own Keyboard Shortcuts row takes a shortcut.
    func testPhoneSettingsShortcutsOffersAddingToKeyboardShortcuts() throws {
        try XCTSkipUnless(!isPad, "iPhone-only shortcut key test")

        launchApp(extraArguments: ["--uitest-hardware-keyboard"])
        openSettingsShortcuts()
        waitFor(addKeyboardShortcuts, timeout: 40)
    }

    /// The idiom check in Settings › Shortcuts: with the iPhone answering
    /// the page's request for the app's commands, the list leaves Keyboard
    /// Shortcuts out, and the page's row still takes a shortcut. A row of the
    /// list that does take one (Fill Screen or Restore Layout has no key)
    /// shows the list arrived, so a "+" that is there only because nothing
    /// arrived can't pass.
    func testPhoneSettingsShortcutsAnswerKeepsKeyboardShortcutsForThePage() throws {
        try XCTSkipUnless(!isPad, "iPhone-only shortcut key test")

        launchApp(extraArguments: ["--uitest-hardware-keyboard", "--uitest-phone-app-commands"])
        openSettingsShortcuts()
        waitFor(app.webViews.buttons["Add a shortcut to Fill Screen or Restore Layout"].firstMatch, timeout: 40)
        XCTAssertTrue(addKeyboardShortcuts.exists, "Keyboard Shortcuts still takes a shortcut in Settings")
        // The page may apply the list a moment after it shows a row.
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        XCTAssertTrue(addKeyboardShortcuts.exists, "Keyboard Shortcuts still takes a shortcut, after a moment")
    }

    /// The notebook's list: the iPhone's has no Keyboard Shortcuts item, the
    /// iPad's has it (the check that the file is the sent list).
    func testSentAppCommandsHaveKeyboardShortcutsOnlyOnTheIPad() throws {
        if isPad {
            try writeNotebook(relativePath: "keys.ipynb", cells: [markdownCell("Keys prose")])
            XCUIDevice.shared.orientation = .landscapeLeft
            launchApp(openPath: "keys.ipynb")
            waitForNotebookOpen(timeout: 35)
        } else {
            launchApp(extraArguments: ["--uitest-phone-app-commands"])
        }
        let sent = rootDir.appendingPathComponent("sent-app-commands.json")
        XCTAssertTrue(
            waitUntil(timeout: 40, condition: { FileManager.default.fileExists(atPath: sent.path) }),
            "the app wrote the commands it sends the page")
        let json = try String(contentsOf: sent, encoding: .utf8)
        XCTAssertTrue(json.contains("menu:api-reference"), "the list has the menu's commands: \(json)")
        if isPad {
            XCTAssertTrue(json.contains(Self.keyboardShortcutsID), "the iPad's list has Keyboard Shortcuts: \(json)")
        } else {
            XCTAssertFalse(
                json.contains(Self.keyboardShortcutsID),
                "the iPhone has no Keyboard Shortcuts menu item, so its list leaves it out: \(json)")
        }
    }
}
#endif
