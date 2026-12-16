#if os(macOS)
import XCTest

/// macOS bottom panel, Kernel Log scroll-pin (#248, #372), fill window (#250),
/// and inspector (#249, #892) UI tests.
@MainActor
final class MacPanelAndInspectorUITests: GanymedeUITestCase {
    func testBottomPanelToggleResizePersistenceAndKernelLogScrollPin() throws {
        try writeNotebook(
            relativePath: "log-test.ipynb",
            cells: [
                codeCell("""
                for (let i = 1; i <= 50; i++) {
                  console.error(`UITEST_LOG_LINE_${i}`);
                }
                console.log("batch-1-done");
                """),
                codeCell("""
                for (let i = 51; i <= 80; i++) {
                  console.error(`UITEST_LOG_LINE_${i}`);
                }
                console.log("batch-2-done");
                """),
            ]
        )

        launchApp(openPath: "log-test.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)

        let panel = element("bottom-panel")
        XCTAssertFalse(panel.exists)

        // ⌃` opens the bottom panel (#248).
        app.typeKey("`", modifierFlags: .control)
        waitFor(panel, timeout: 10)
        XCTAssertTrue(panel.frame.height > 80)
        let initialHeight = panel.frame.height

        // Drag the top resize edge upward to grow the panel and verify height changes.
        let resizeEdge = element("bottom-panel-resize-edge")
        waitFor(resizeEdge, timeout: 5)
        let start = resizeEdge.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let end = start.withOffset(CGVector(dx: 0, dy: -90))
        start.press(forDuration: 0.05, thenDragTo: end)
        waitUntil(timeout: 5) { abs(panel.frame.height - initialHeight) > 20 }
        let resizedHeight = panel.frame.height

        // ⌃` hides it, relaunching with --uitest-keep-state remembers the resized height (#248).
        app.typeKey("`", modifierFlags: .control)
        waitForDisappear(panel, timeout: 5)
        app.typeKey("`", modifierFlags: .control)
        waitFor(panel, timeout: 5)

        app.terminate()
        launchApp(openPath: "log-test.ipynb", windowSize: "1000x700", keepState: true)
        waitForNotebookOpen(timeout: 30)
        waitFor(panel, timeout: 10)
        XCTAssertLessThan(abs(panel.frame.height - resizedHeight), 25)

        // Run first cell to populate stderr lines, then switch to Kernel Log (#248, #372).
        element("run-button").click()
        waitForTextInWebView("batch-1-done", timeout: 25)

        element("bottom-panel-tab-kernel-log").click()
        let kernelLog = element("kernel-log")
        waitFor(kernelLog, timeout: 10)
        waitUntil(timeout: 15) {
            kernelLog.staticTexts.containing(NSPredicate(format: "label CONTAINS 'UITEST_LOG_LINE_50'")).firstMatch.exists
        }

        // Scroll up away from the end so new lines don't snap back down (#372).
        kernelLog.scroll(byDeltaX: 0, deltaY: 300)
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))

        element("run-button").click()
        waitForTextInWebView("batch-2-done", timeout: 25)
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))

        // Scrolled to top/middle, line 1 or early lines should remain visible and line 80 shouldn't force scroll down.
        let line1 = kernelLog.staticTexts.containing(NSPredicate(format: "label CONTAINS 'UITEST_LOG_LINE_1'")).firstMatch
        let line80 = kernelLog.staticTexts.containing(NSPredicate(format: "label CONTAINS 'UITEST_LOG_LINE_80'")).firstMatch
        if line1.exists && line80.exists {
            XCTAssertFalse(line80.isHittable && !line1.isHittable, "Kernel log snapped down while scrolled up")
        }

        // Scroll back to end and confirm following resumes (#372).
        kernelLog.scroll(byDeltaX: 0, deltaY: -800)
        waitUntil(timeout: 10) { line80.exists && line80.isHittable }
    }

    func testInspectorToggleVariablesAndFillWindowRestore() throws {
        try writeNotebook(
            relativePath: "inspect.ipynb",
            cells: [
                markdownCell("# First Heading\n\n## Second Heading"),
                codeCell("const answer = 42;\nconsole.log(answer);"),
            ]
        )

        launchApp(openPath: "inspect.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        setSidebarVisible(false)

        let inspectorToggle = element("inspector-toggle")
        let inspector = element("inspector-panel")
        waitFor(inspectorToggle, timeout: 10)
        XCTAssertFalse(inspector.exists)

        // Run cell, then toggle inspector via toolbar button (#249, #892).
        element("run-button").click()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        element("run-button").click()
        waitForTextInWebView("42", timeout: 25)

        inspectorToggle.click()
        waitFor(inspector, timeout: 10)
        let tabPicker = element("inspector-tab-picker")
        waitFor(tabPicker, timeout: 5)
        XCTAssertFalse(inspector.descendants(matching: .any)["outline-navigator"].exists)
        XCTAssertFalse(
            tabPicker.descendants(matching: .any)
                .matching(NSPredicate(format: "label == 'Outline' OR title == 'Outline' OR value == 'Outline'"))
                .firstMatch.exists
        )
        XCTAssertTrue(
            tabPicker.descendants(matching: .any)
                .matching(NSPredicate(format: "label == 'Agent' OR title == 'Agent' OR value == 'Agent'"))
                .firstMatch.exists
        )

        let foundAnswer = waitUntil(timeout: 10) {
            inspector.staticTexts.containing(
                NSPredicate(format: "label CONTAINS 'answer' OR value CONTAINS 'answer'")
            ).firstMatch.exists
        }
        XCTAssertTrue(foundAnswer, "Timed out waiting for variable 'answer' in inspector")

        // Fill window with Inspector via its fill button and restore from folded strip (#250).
        element("inspector-fill-button").click()
        let folded = element("folded-strip")
        waitFor(folded, timeout: 10)
        XCTAssertGreaterThan(inspector.frame.width, 800)

        let restoreTrigger = folded.buttons.firstMatch
        waitFor(restoreTrigger, timeout: 5)
        restoreTrigger.click()
        waitForDisappear(folded, timeout: 10)

        // Relaunching with --uitest-keep-state remembers the inspector shown on Variables (#249).
        app.terminate()
        launchApp(openPath: "inspect.ipynb", windowSize: "1000x700", keepState: true)
        waitForNotebookOpen(timeout: 30)
        setSidebarVisible(false)
        waitFor(inspector, timeout: 10)
        let persistedVariables = waitUntil(timeout: 10) {
            element("variables-inspector").exists
                || inspector.staticTexts.containing(NSPredicate(format: "label CONTAINS 'Run a cell'")).firstMatch.exists
        }
        XCTAssertTrue(persistedVariables, "Expected Inspector Variables view to persist across relaunch")
        XCTAssertFalse(inspector.descendants(matching: .any)["outline-navigator"].exists)

        // Toggle inspector off with ⌥⌘0 (#892).
        app.typeKey("0", modifierFlags: [.command, .option])
        waitForDisappear(inspector, timeout: 5)

        // Open bottom panel and fill/restore via ⇧⌘↩ (#250).
        app.typeKey("`", modifierFlags: .control)
        let panel = element("bottom-panel")
        waitFor(panel, timeout: 10)
        let smallPanelHeight = panel.frame.height
        element("panel-fill-button").click()
        waitFor(folded, timeout: 10)
        XCTAssertGreaterThan(panel.frame.height, smallPanelHeight + 200)

        app.typeKey(.return, modifierFlags: [.command, .shift])
        waitForDisappear(folded, timeout: 10)
    }

    /// Zen mode (#1173): hides the sidebar, inspector and status bar, and
    /// exiting brings them back, from the View menu and from ⌃⌘Z, and with
    /// a filled window first.
    func testZenModeHidesAndRestoresTheLayout() throws {
        try writeNotebook(
            relativePath: "zen.ipynb",
            cells: [
                markdownCell("# Zen"),
                codeCell("console.log(1);"),
            ]
        )

        launchApp(openPath: "zen.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        setSidebarVisible(true)

        let sidebar = element("navigator-sidebar")
        let inspector = element("inspector-panel")
        let statusBar = element("status-bar")
        let folded = element("folded-strip")
        waitFor(element("inspector-toggle"), timeout: 10).click()
        waitFor(inspector, timeout: 10)
        waitFor(statusBar, timeout: 10)
        waitFor(sidebar, timeout: 10)

        // In through the View menu.
        app.menuBars.menuBarItems["View"].click()
        app.menuBars.menuBarItems["View"].menuItems["Enter Zen Mode"].click()
        waitForDisappear(sidebar, timeout: 10)
        waitForDisappear(inspector, timeout: 10)
        waitForDisappear(statusBar, timeout: 10)

        // Out with the key.
        app.typeKey("z", modifierFlags: [.control, .command])
        waitFor(sidebar, timeout: 10)
        waitFor(inspector, timeout: 10)
        waitFor(statusBar, timeout: 10)

        // In with the key, out through the menu.
        app.typeKey("z", modifierFlags: [.control, .command])
        waitForDisappear(sidebar, timeout: 10)
        waitForDisappear(inspector, timeout: 10)
        waitForDisappear(statusBar, timeout: 10)
        app.menuBars.menuBarItems["View"].click()
        app.menuBars.menuBarItems["View"].menuItems["Exit Zen Mode"].click()
        waitFor(inspector, timeout: 10)
        waitFor(statusBar, timeout: 10)

        // A filled window comes back filled.
        app.typeKey(.return, modifierFlags: [.command, .shift])
        waitFor(folded, timeout: 10)
        app.typeKey("z", modifierFlags: [.control, .command])
        waitForDisappear(inspector, timeout: 10)
        waitForDisappear(statusBar, timeout: 10)
        app.typeKey("z", modifierFlags: [.control, .command])
        waitFor(statusBar, timeout: 10)
        waitFor(folded, timeout: 10)

        // Restoring the layout brings the sidebar and inspector back, as before.
        app.typeKey(.return, modifierFlags: [.command, .shift])
        waitForDisappear(folded, timeout: 10)
        waitFor(sidebar, timeout: 10)
        waitFor(inspector, timeout: 10)
    }

    /// A key given to Enter or Exit Zen Mode in Settings › Shortcuts is the
    /// menu item's key (#1169). The launch argument seeds the store as the
    /// page's `app-command-keys` message would (`UserMenuKeys.receive`,
    /// covered by `UserMenuKeysTests`), then the menu is the one that runs
    /// the key. XCUITest can't read a menu item's key, so this checks what
    /// the key does: ⌥⌘Y runs Zen mode and ⌃⌘Z, the item's own key, no longer
    /// does. The glyph in the menu is for a person to look at.
    func testAKeyFromSettingsIsTheZenMenuItemsKey() throws {
        // A code cell only: the first press may reach the page as a bare Y.
        try writeNotebook(relativePath: "zen-key.ipynb", cells: [codeCell("console.log(1);")])
        launchApp(
            openPath: "zen-key.ipynb", windowSize: "1000x700",
            extraArguments: ["--uitest-menu-keys", #"{"toggle-zen":"Accel Alt Y"}"#])
        waitForNotebookOpen(timeout: 30)
        setSidebarVisible(true)
        let sidebar = element("navigator-sidebar")
        waitFor(sidebar, timeout: 10)

        // In and out with the user's key.
        XCTAssertTrue(typeShortcut("y", modifierFlags: [.command, .option]) { !sidebar.exists })
        app.typeKey("y", modifierFlags: [.command, .option])
        waitFor(sidebar, timeout: 10)

        // The menu item has the user's key in place of its own.
        app.typeKey("z", modifierFlags: [.control, .command])
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))
        XCTAssertTrue(sidebar.exists, "⌃⌘Z is no longer Zen mode's key")
        app.menuBars.menuBarItems["View"].click()
        XCTAssertTrue(
            app.menuBars.menuBarItems["View"].menuItems["Enter Zen Mode"].waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])
    }

    /// Every menu item of ours that takes a key from Settings › Shortcuts has
    /// the person's key, not only Zen's (#1169). Seeds a distinct key (⌃⌥⌘ and
    /// a letter, which nothing else on the Mac uses) for each rebindable
    /// `menu:` command, and for View › Show/Hide Inspector and Show/Hide
    /// Toolbar (#1237), and reads each menu item's key from the app's DEBUG
    /// readout of the real menu bar (`MenuKeysReadout`). The page's palette
    /// can't show it: its storage is seeded with the same keys. A
    /// `.userMenuKey` call site that went back to a fixed key shows that key
    /// instead. The ids are the rebindable ones of `MenuCommandTable`; the
    /// unit test `testTheMacUITestSeedsEveryRebindableMenuCommand` keeps this
    /// list in step with it.
    private static let seededMenuKeys: [(id: String, letter: String)] = [
        ("menu:new-tab", "A"),
        ("menu:new-window", "B"),
        ("menu:close-tab", "C"),
        ("menu:next-tab", "E"),
        ("menu:previous-tab", "G"),
        ("menu:show-all-tabs", "J"),
        ("menu:move-tab-to-new-window", "K"),
        ("menu:merge-all-windows", "L"),
        ("menu:open", "M"),
        ("menu:open-folder", "N"),
        ("menu:new-terminal", "O"),
        ("menu:terminal-panel", "P"),
        ("menu:status-bar", "Q"),
        ("menu:fill-window", "R"),
        ("menu:code-font-bigger", "S"),
        ("menu:code-font-smaller", "U"),
        ("menu:code-font-actual-size", "V"),
        ("menu:api-reference", "W"),
        ("menu:agent-settings", "X"),
        ("toggle-inspector", "Y"),
        ("toggle-toolbar", "Z"),
    ]

    func testEveryMenuCommandShowsItsKeyFromSettings() throws {
        try writeNotebook(relativePath: "menu-keys.ipynb", cells: [codeCell("console.log(1);")])
        let seeded = Self.seededMenuKeys
        let json = seeded.map { "\"\($0.id)\":\"Accel Ctrl Alt \($0.letter)\"" }.joined(separator: ",")
        launchApp(
            openPath: "menu-keys.ipynb", windowSize: "1000x700",
            extraArguments: ["--uitest-menu-keys", "{\(json)}"])
        waitForNotebookOpen(timeout: 30)

        // What the menu writes for ⌃⌥⌘ and the letter.
        let expected = seeded.map { (id: $0.id, glyphs: "⌃⌥⌘\($0.letter)") }
        // The debug readout lists each menu item's key as read from the real
        // menu bar (`MenuKeysReadout`, `id=glyphs;`; `absent` for an item the
        // menu doesn't have), which the app refreshes twice a second.
        let readout = element("uitest-menu-keys")
        waitFor(readout, timeout: 10)
        func shownKeys() -> [String: String] {
            let value = (readout.value as? String) ?? ""
            let text = value.contains("=") ? value : readout.label
            var keys: [String: String] = [:]
            for part in text.split(separator: ";") {
                let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
                if pair.count == 2 { keys[pair[0]] = pair[1] }
            }
            return keys
        }
        func wrong() -> [String] {
            let keys = shownKeys()
            return expected.filter { keys[$0.id] != $0.glyphs }.map {
                "\($0.id): wanted \($0.glyphs), the menu shows \(keys[$0.id] ?? "nothing (not in the readout)")"
            }
        }
        _ = waitUntil(timeout: 15) { wrong().isEmpty }
        XCTAssertEqual(
            wrong(), [],
            "these menu items don't have the user's key; readout label '\(readout.label)', value '\(String(describing: readout.value))'")
    }

    /// ⌥⌘T and View › Hide/Show Toolbar hide and show the window's toolbar (#1173).
    func testToolbarToggleHidesAndShowsTheWindowToolbar() throws {
        try writeNotebook(relativePath: "bar.ipynb", cells: [codeCell("console.log(1);")])
        launchApp(openPath: "bar.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)

        let toolbar = app.windows.firstMatch.toolbars.firstMatch
        waitFor(toolbar, timeout: 10)

        app.typeKey("t", modifierFlags: [.command, .option])
        waitForDisappear(toolbar, timeout: 10)

        app.menuBars.menuBarItems["View"].click()
        app.menuBars.menuBarItems["View"].menuItems["Show Toolbar"].click()
        waitFor(toolbar, timeout: 10)

        app.menuBars.menuBarItems["View"].click()
        app.menuBars.menuBarItems["View"].menuItems["Hide Toolbar"].click()
        waitForDisappear(toolbar, timeout: 10)

        app.typeKey("t", modifierFlags: [.command, .option])
        waitFor(toolbar, timeout: 10)
    }

    /// With "Hide status bar in Zen mode" off, the status bar stays in Zen mode (#1173).
    func testStatusBarStaysInZenWhenTheSettingIsOff() throws {
        try writeNotebook(relativePath: "bar.ipynb", cells: [codeCell("console.log(1);")])
        launchApp(openPath: "bar.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        let statusBar = element("status-bar")
        waitFor(statusBar, timeout: 10)

        app.typeKey(",", modifierFlags: .command)
        let settingsWin = app.windows.matching(
            NSPredicate(format: "identifier == 'com_apple_SwiftUI_Settings_window' OR title IN {'Settings', 'General'}")
        ).firstMatch
        waitFor(settingsWin, timeout: 10)
        let toggle = settingsWin.descendants(matching: .any)
            .matching(identifier: "settings-zen-hides-status-bar").firstMatch
        waitFor(toggle, timeout: 5).click()
        app.typeKey("w", modifierFlags: .command)
        waitForDisappear(settingsWin, timeout: 5)

        let sidebar = element("navigator-sidebar")
        app.typeKey("z", modifierFlags: [.control, .command])
        waitForDisappear(sidebar, timeout: 10)
        RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        XCTAssertTrue(statusBar.exists, "the setting is off, so Zen mode keeps the status bar")

        app.typeKey("z", modifierFlags: [.control, .command])
        waitFor(sidebar, timeout: 10)
        XCTAssertTrue(statusBar.exists)
    }

    /// A terminal panel opened during Zen mode stays open on exit (#1173).
    func testAPanelOpenedInZenStaysOpenAfterExit() throws {
        try writeNotebook(relativePath: "zenpanel.ipynb", cells: [codeCell("console.log(1);")])
        launchApp(openPath: "zenpanel.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        let sidebar = element("navigator-sidebar")
        let panel = element("bottom-panel")
        XCTAssertFalse(panel.exists)

        app.typeKey("z", modifierFlags: [.control, .command])
        waitForDisappear(sidebar, timeout: 10)
        app.typeKey("`", modifierFlags: .control)
        waitFor(panel, timeout: 10)

        app.menuBars.menuBarItems["View"].click()
        app.menuBars.menuBarItems["View"].menuItems["Exit Zen Mode"].click()
        waitFor(sidebar, timeout: 10)
        XCTAssertTrue(panel.exists, "opened during Zen mode, the panel stays")
    }

    /// A window that publishes no Zen toggles (here Settings) still gets View ›
    /// Hide/Show Toolbar from the system, with the title following its toolbar (#1173).
    func testToolbarItemWorksInAWindowWithoutZenToggles() throws {
        try writeNotebook(relativePath: "bar.ipynb", cells: [codeCell("console.log(1);")])
        launchApp(openPath: "bar.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)

        app.typeKey(",", modifierFlags: .command)
        let settingsWin = app.windows.matching(
            NSPredicate(format: "identifier == 'com_apple_SwiftUI_Settings_window' OR title IN {'Settings', 'General'}")
        ).firstMatch
        waitFor(settingsWin, timeout: 10)
        let toolbar = settingsWin.toolbars.firstMatch
        waitFor(toolbar, timeout: 10)

        let view = app.menuBars.menuBarItems["View"]
        func toolbarItem(_ title: String) -> XCUIElement {
            view.click()
            let item = view.menuItems[title]
            waitFor(item, timeout: 5)
            return item
        }
        let hide = toolbarItem("Hide Toolbar")
        try XCTSkipUnless(hide.isEnabled, "this window's toolbar can't be hidden")
        app.typeKey(.escape, modifierFlags: [])

        app.typeKey("t", modifierFlags: [.command, .option])
        waitForDisappear(toolbar, timeout: 10)
        _ = toolbarItem("Show Toolbar")
        app.typeKey(.escape, modifierFlags: [])

        app.typeKey("t", modifierFlags: [.command, .option])
        waitFor(toolbar, timeout: 10)
        _ = toolbarItem("Hide Toolbar")
        app.typeKey(.escape, modifierFlags: [])
    }

    /// The Keyboard Shortcuts overlay (#1170): ⌥⌘/ opens and closes it from
    /// command mode and from inside a cell editor, Esc closes it, and Help ›
    /// Keyboard Shortcuts opens it. The page owns the key (the Help item has
    /// none), so each press needs the web view to have the keyboard focus:
    /// the cells are clicked first.
    func testKeyboardShortcutsOverlayOpensFromTheKeyAndTheHelpMenu() throws {
        try writeNotebook(
            relativePath: "overlay.ipynb",
            cells: [markdownCell("Overlay prose"), codeCell("const kilroy = 1;")]
        )
        launchApp(openPath: "overlay.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        waitForTextInWebView("Overlay prose", timeout: 25)
        let overlay = shortcutsOverlay
        XCTAssertFalse(overlay.exists)

        // Command mode: a rendered Markdown cell is selected, not edited.
        waitFor(webText("Overlay prose"), timeout: 10).click()
        app.typeKey("/", modifierFlags: [.command, .option])
        waitFor(overlay, timeout: 10)
        // The same key closes it.
        app.typeKey("/", modifierFlags: [.command, .option])
        waitForDisappear(overlay, timeout: 10)

        // Inside a cell editor, where a bare key would type.
        waitFor(webText("kilroy"), timeout: 10).click()
        app.typeKey("/", modifierFlags: [.command, .option])
        waitFor(overlay, timeout: 10)
        // Esc closes it, and the key was not typed into the cell.
        app.typeKey(.escape, modifierFlags: [])
        waitForDisappear(overlay, timeout: 10)
        XCTAssertFalse(webText("kilroy/").exists, "⌥⌘/ didn't type into the cell")

        // Help › Keyboard Shortcuts.
        app.menuBars.menuBarItems["Help"].click()
        app.menuBars.menuBarItems["Help"].menuItems["Keyboard Shortcuts"].click()
        waitFor(overlay, timeout: 10)
        app.typeKey(.escape, modifierFlags: [])
        waitForDisappear(overlay, timeout: 10)
    }

    /// The Settings window's Shortcuts tab (#1170): its editing view has the
    /// "Add a shortcut to …" buttons, which the overlay doesn't.
    private var settingsShortcuts: XCUIElement {
        app.windows.matching(
            NSPredicate(
                format:
                    "identifier == 'com_apple_SwiftUI_Settings_window' OR title IN {'Settings', 'General', 'Shortcuts'}")
        ).firstMatch.webViews.buttons.matching(
            NSPredicate(format: "label BEGINSWITH 'Add a shortcut to'")
        ).firstMatch
    }

    /// A text of the page that is exactly `text`: "Copy" is a system key's
    /// row, and "Copy cells" is the notebook's.
    private func webTextExactly(_ text: String) -> XCUIElement {
        app.webViews.firstMatch.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ OR value == %@", text, text))
            .firstMatch
    }

    /// Help › Keyboard Shortcuts with no notebook window in front (#1170): there
    /// is no page to ask, so it opens Settings › Shortcuts, as before the
    /// overlay. Guards the `else` branch of `KeyboardShortcutsCommand`.
    func testHelpKeyboardShortcutsWithOnlyTheAPIReferenceWindowOpensSettings() throws {
        try writeNotebook(relativePath: "help-only.ipynb", cells: [markdownCell("Help only prose")])
        launchApp(openPath: "help-only.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        // Close the notebook window (the app stays running), so Help ›
        // API Reference opens its own window and no notebook is in front.
        app.windows.firstMatch.buttons[XCUIIdentifierCloseWindow].firstMatch.click()
        app.menuBars.menuBarItems["Help"].click()
        app.menuBars.menuBarItems["Help"].menuItems["API Reference"].click()
        waitFor(app.windows["API Reference"], timeout: 20)

        app.menuBars.menuBarItems["Help"].click()
        app.menuBars.menuBarItems["Help"].menuItems["Keyboard Shortcuts"].click()
        waitFor(settingsShortcuts, timeout: 20)
        XCTAssertFalse(shortcutsOverlay.exists, "no page, so no overlay")
    }

    /// Customize… closes the overlay and opens Settings › Shortcuts (#1170), and
    /// the list has the app's menu keys and none of the system's. Guards
    /// `onCustomize` and the `SYSTEM_KEYS` filter.
    func testOverlayListsMenuKeysAndCustomizeOpensSettingsShortcuts() throws {
        try writeNotebook(relativePath: "custom.ipynb", cells: [markdownCell("Custom prose")])
        launchApp(openPath: "custom.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        waitForTextInWebView("Custom prose", timeout: 25)
        let overlay = shortcutsOverlay

        waitFor(webText("Custom prose"), timeout: 10).click()
        app.typeKey("/", modifierFlags: [.command, .option])
        waitFor(overlay, timeout: 10)

        // A menu key row (View › Show or Hide Inspector, which takes a user
        // key, so it is always listed; the notebook window sends its current
        // title), and none of the system's.
        waitFor(
            app.webViews.firstMatch.descendants(matching: .any).matching(
                NSPredicate(
                    format: "label IN %@ OR value IN %@",
                    ["Show Inspector", "Hide Inspector"], ["Show Inspector", "Hide Inspector"])
            ).firstMatch, timeout: 10)
        for system in ["Quit", "Hide", "Hide Others", "Copy", "Paste", "Cut", "Select All"] {
            XCTAssertFalse(webTextExactly(system).exists, "\(system) is the system's, not listed")
        }

        overlay.click()
        waitFor(settingsShortcuts, timeout: 20)
        XCTAssertFalse(overlay.exists, "Customize… closed the overlay")
    }

    /// Help › Keyboard Shortcuts with the keyboard focus in the native sidebar
    /// (#1170): the page is given the keyboard first, so Esc reaches it and
    /// closes the overlay, and what is typed goes to its filter. Not proven as a
    /// guard of `makeFirstResponder(web)` in `KeyboardShortcutsCommand`: with
    /// that line removed it still passed on CI (#1248), so the overlay's own
    /// DOM focus seems to give the web view the keyboard in this scenario.
    func testHelpKeyboardShortcutsWithFocusInTheSidebarOpensAndEscCloses() throws {
        try writeNotebook(relativePath: "sidebar-focus.ipynb", cells: [markdownCell("Sidebar focus prose")])
        launchApp(openPath: "sidebar-focus.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        waitForTextInWebView("Sidebar focus prose", timeout: 25)
        setSidebarVisible(true)
        let sidebar = element("navigator-sidebar")
        waitFor(sidebar, timeout: 10)
        let overlay = shortcutsOverlay

        // A click on a row of the native sidebar takes the first responder.
        let row = sidebarRow("sidebar-focus.ipynb", in: sidebar)
        waitFor(row, timeout: 10).click()

        app.menuBars.menuBarItems["Help"].click()
        app.menuBars.menuBarItems["Help"].menuItems["Keyboard Shortcuts"].click()
        waitFor(overlay, timeout: 10)
        // A typed character lands in the overlay's filter field, not in the
        // sidebar's outline (type-to-select).
        let filter = app.webViews.searchFields["Filter shortcuts"].firstMatch
        waitFor(filter, timeout: 10)
        app.typeText("zen")
        let typed = expectation(
            for: NSPredicate(format: "value == %@", "zen"), evaluatedWith: filter)
        wait(for: [typed], timeout: 10)
        app.typeKey(.escape, modifierFlags: [])
        waitForDisappear(overlay, timeout: 10)
    }

    /// A key a person gave in Settings › Shortcuts shows in the overlay's list
    /// (#1170). The launch argument seeds the app's store and the page's own
    /// storage with ⌥⌘Y for Zen mode, as testAKeyFromSettingsIsTheZenMenuItemsKey
    /// does, so the row of that menu item shows it instead of its default.
    func testAKeyFromSettingsShowsInTheOverlay() throws {
        try writeNotebook(relativePath: "overlay-key.ipynb", cells: [markdownCell("Overlay key prose")])
        launchApp(
            openPath: "overlay-key.ipynb", windowSize: "1000x700",
            extraArguments: ["--uitest-menu-keys", #"{"toggle-zen":"Accel Alt Y"}"#])
        waitForNotebookOpen(timeout: 30)
        waitForTextInWebView("Overlay key prose", timeout: 25)
        let overlay = shortcutsOverlay

        waitFor(webText("Overlay key prose"), timeout: 10).click()
        app.typeKey("/", modifierFlags: [.command, .option])
        waitFor(overlay, timeout: 10)
        // The key is a <kbd> of the row, in the Mac's glyphs.
        // The <kbd> is exactly the key. An equality match: some element in
        // the overlay has a numeric value, which `CONTAINS` throws on.
        waitFor(webTextExactly("⌥ ⌘ Y"), timeout: 10)
    }

    /// Esc closes the overlay and the cell has the keyboard back (#1170): a
    /// capital Q types into the cell, which command mode would ignore.
    func testEscapeFromTheOverlayReturnsFocusToTheCell() throws {
        try writeNotebook(relativePath: "focus.ipynb", cells: [codeCell("const kilroy = 1;")])
        launchApp(openPath: "focus.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        waitForTextInWebView("kilroy", timeout: 25)
        let overlay = shortcutsOverlay

        waitFor(webText("kilroy"), timeout: 10).click()
        app.typeKey("/", modifierFlags: [.command, .option])
        waitFor(overlay, timeout: 10)
        app.typeKey(.escape, modifierFlags: [])
        waitForDisappear(overlay, timeout: 10)
        app.typeText("Q")
        waitFor(webText("Q"), timeout: 5)
    }
}
#endif
