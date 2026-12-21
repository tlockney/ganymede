#if os(macOS)
import XCTest

/// #1204's Mac hand checks of Help › API Reference and the Developer
/// settings (#399) as UI tests: the reference opens as a tab of the notebook
/// window behind Settings, from Settings › Help and from the menu bar; ⌘W
/// closes only that tab; with no notebook window the dedicated window opens once and ⌘W leaves no
/// other window; General's Show Developer Settings adds and removes the
/// Developer tab, whose crash report tests follow Send crash reports.
@MainActor
final class MacReferenceAndDeveloperUITests: GanymedeUITestCase {
    // MARK: Helpers

    private static let settingsID = "com_apple_SwiftUI_Settings_window"

    private func key(_ key: String, _ flags: XCUIElement.KeyModifierFlags = []) {
        app.typeKey(key, modifierFlags: flags)
    }

    /// A Settings switch, by its title. The form's switches have no label
    /// of their own: the title is a text beside them, on the same row.
    private func control(_ title: String, in window: XCUIElement) -> XCUIElement {
        let text = window.staticTexts.matching(NSPredicate(format: "value == %@ OR label == %@", title, title)).firstMatch
        let form = window.scrollViews.firstMatch
        // Scroll the row into the form's frame.
        for delta in [-300.0, 300.0] {
            var tries = 0
            while text.exists, !form.frame.contains(CGPoint(x: text.frame.midX, y: text.frame.midY)), tries < 20 {
                form.scroll(byDeltaX: 0, deltaY: delta)
                tries += 1
            }
        }
        guard text.exists else { return window.switches.matching(identifier: "no-such-switch").firstMatch }
        let row = text.frame.midY
        return window.switches.allElementsBoundByIndex.first { abs($0.frame.midY - row) < 12 }
            ?? window.switches.matching(identifier: "no-such-switch").firstMatch
    }

    private func text(_ text: String, in window: XCUIElement) -> XCUIElement {
        window.staticTexts.matching(NSPredicate(format: "value == %@ OR label == %@", text, text)).firstMatch
    }

    private func isOn(_ toggle: XCUIElement) -> Bool {
        if let number = toggle.value as? NSNumber { return number.boolValue }
        return (toggle.value as? String) == "1"
    }

    private func openNotebook() throws -> XCUIElement {
        try writeNotebook(relativePath: "alpha.ipynb", cells: [codeCell("console.log('alpha-ready');")])
        launchApp(openPath: "alpha.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        return app.windows.element(matching: NSPredicate(format: "identifier != %@", Self.settingsID))
    }

    private func openSettings(_ pane: String) -> XCUIElement {
        key(",", .command)
        let window = app.windows.matching(identifier: Self.settingsID).firstMatch
        waitFor(window, timeout: 10)
        let button = window.toolbars.buttons[pane].firstMatch
        waitFor(button, timeout: 10)
        button.click()
        return window
    }

    private func helpAPIReference() {
        app.menuBars.menuBarItems["Help"].click()
        app.menuBars.menuBarItems["Help"].menuItems["API Reference"].click()
    }

    private func tabTitles() -> [String] {
        elements("workspace-tab").allElementsBoundByIndex
            .sorted { $0.frame.minX < $1.frame.minX }
            .map(\.label)
    }

    private func selectedTab() -> String? {
        elements("workspace-tab").allElementsBoundByIndex.first(where: \.isSelected)?.label
    }

    private var dedicatedWindow: XCUIElement { app.windows["API Reference"] }

    /// The app's windows other than Settings. A notebook window takes its
    /// selected tab's title, "API Reference" too, so the tests count windows.
    private func appWindows() -> Int {
        app.windows.matching(NSPredicate(format: "identifier != %@", Self.settingsID)).count
    }

    /// Whether `window` shows the reference (its view) and not the notebook.
    private func showsReference(in window: XCUIElement) -> Bool {
        window.descendants(matching: .any)["api-reference-view"].exists
            && !(window.descendants(matching: .any)["run-button"].firstMatch.isHittable)
    }

    // MARK: Opening the reference

    /// #1204: with Settings in front of a notebook window, Settings › Help ›
    /// API Reference opens the reference as a tab of that window, not the
    /// dedicated window.
    func testSettingsHelpOpensTheReferenceInTheNotebookWindowBehind() throws {
        let window = try openNotebook()
        let settings = openSettings("General")
        let button = settings.buttons["settings-api-reference"].firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 10), "Settings › Help › API Reference")
        button.click()
        XCTAssertTrue(waitUntil(timeout: 20) { self.showsReference(in: window) }, "The notebook window shows the reference")
        XCTAssertEqual(tabTitles().count, 2, "A tab beside the notebook's: \(tabTitles())")
        XCTAssertEqual(appWindows(), 1, "No dedicated API Reference window")
    }

    /// #1204: Help › API Reference from the menu bar with Settings in front
    /// does the same.
    func testHelpMenuOpensTheReferenceInTheNotebookWindowBehindSettings() throws {
        let window = try openNotebook()
        let settings = openSettings("General")
        XCTAssertTrue(settings.exists)
        let before = app.windows.count
        helpAPIReference()
        XCTAssertTrue(waitUntil(timeout: 20) { self.showsReference(in: window) }, "The notebook window shows the reference")
        XCTAssertEqual(tabTitles().count, 2, "A tab beside the notebook's: \(tabTitles())")
        XCTAssertEqual(app.windows.count, before, "No dedicated API Reference window")
    }

    /// #1204: ⌘W on the reference tab closes it alone, with no prompt.
    func testCommandWClosesOnlyTheReferenceTab() throws {
        let window = try openNotebook()
        helpAPIReference()
        XCTAssertTrue(waitUntil(timeout: 20) { self.showsReference(in: window) }, "The reference shows")
        XCTAssertEqual(tabTitles().count, 2)
        key("w", .command)
        XCTAssertTrue(waitUntil(timeout: 10) { self.tabTitles().count == 1 }, "One tab left: \(tabTitles())")
        XCTAssertTrue(window.exists, "The window stays")
        XCTAssertEqual(window.sheets.count, 0, "No prompt")
        XCTAssertEqual(app.dialogs.count, 0, "No prompt")
        XCTAssertTrue(waitUntil(timeout: 10) { self.element("run-button").isHittable }, "The notebook shows")
    }

    /// #1204: with no notebook window, Help › API Reference opens the
    /// dedicated window, whose filter narrows the index. Choosing it again
    /// opens no second one, and ⌘W closes it with no stray window after.
    func testWithNoNotebookWindowTheDedicatedWindowOpensOnceAndCloses() throws {
        launchApp(windowSize: "1000x700")
        XCTAssertTrue(waitUntil(timeout: 20) { self.app.windows.count > 0 }, "A window at launch")
        while app.windows.count > 0 {
            let count = app.windows.count
            app.windows.firstMatch.click()
            key("w", .command)
            XCTAssertTrue(waitUntil(timeout: 10) { self.app.windows.count < count }, "⌘W closes a window")
            if app.windows.count >= count { break }
        }
        XCTAssertEqual(app.windows.count, 0, "No window")

        helpAPIReference()
        XCTAssertTrue(dedicatedWindow.waitForExistence(timeout: 20), "The API Reference window opens")
        // Its index and filter are in the page.
        let web = dedicatedWindow.webViews.firstMatch
        XCTAssertTrue(waitUntil(timeout: 20) { web.links.count > 20 }, "Its index lists entries")
        // The index can still be filling in: read its size once it holds
        // still for a second.
        var all = web.links.count
        _ = waitUntil(timeout: 10) {
            RunLoop.current.run(until: Date().addingTimeInterval(1))
            let now = web.links.count
            defer { all = now }
            return now == all
        }
        let filter = web.searchFields.count > 0 ? web.searchFields.firstMatch : web.textFields.firstMatch
        XCTAssertTrue(filter.waitForExistence(timeout: 10), "The page's filter")
        filter.click()
        app.typeText("sql")
        // On the hosted macOS 26 runner the filter took over 10 s to show
        // in the accessibility tree once (f60230d).
        XCTAssertTrue(waitUntil(timeout: 30) { (1..<all).contains(web.links.count) },
                      "The filter narrows the index: \(all) to \(web.links.count)")
        XCTAssertTrue(waitUntil(timeout: 10) { self.dedicatedWindow.webViews.staticTexts.count > 10 },
                      "The page renders")

        helpAPIReference()
        XCTAssertTrue(waitUntil(timeout: 5) { self.app.windows.matching(identifier: "API Reference").count <= 1 })
        XCTAssertEqual(app.windows.count, 1, "Choosing it again opens no other window")

        key("w", .command)
        XCTAssertTrue(waitUntil(timeout: 10) { !self.dedicatedWindow.exists }, "⌘W closes it")
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        XCTAssertEqual(app.windows.count, 0, "No stray window after")
    }

    // MARK: Developer settings

    /// #1204: General's Show Developer Settings adds a Developer tab; off,
    /// it goes and Settings shows General.
    func testShowDeveloperSettingsAddsAndRemovesTheDeveloperTab() throws {
        _ = try openNotebook()
        let settings = openSettings("General")
        let developer = settings.toolbars.buttons["Developer"]
        XCTAssertFalse(developer.exists, "No Developer tab at first")
        let toggle = control("Show Developer Settings", in: settings)
        XCTAssertTrue(toggle.waitForExistence(timeout: 10), "General › Show Developer Settings")
        toggle.click()
        XCTAssertTrue(developer.waitForExistence(timeout: 10), "A Developer tab appears")
        let testError = settings.buttons["Send a Test Error"].firstMatch
        XCTAssertTrue(waitUntil(timeout: 10) {
            if !testError.exists { developer.click() }
            return testError.waitForExistence(timeout: 2)
        }, "Developer shows its crash report tests")

        settings.toolbars.buttons["General"].click()
        control("Show Developer Settings", in: settings).click()
        XCTAssertTrue(waitUntil(timeout: 10) { !developer.exists }, "The Developer tab goes")
        XCTAssertTrue(control("Show Developer Settings", in: settings).exists, "Settings shows General")
    }

    /// #1204: Developer's crash report tests are off, with a hint, while
    /// Send crash reports is off, and on while it is on. The test doesn't
    /// press them: they send a report or end the app.
    func testCrashReportTestsFollowSendCrashReports() throws {
        _ = try openNotebook()
        let settings = openSettings("General")
        let show = control("Show Developer Settings", in: settings)
        XCTAssertTrue(show.waitForExistence(timeout: 10), "General › Show Developer Settings")
        show.click()
        let send = control("Send crash reports", in: settings)
        XCTAssertTrue(send.waitForExistence(timeout: 10), "General › Send crash reports")
        XCTAssertEqual(isOn(send), false, "Crash reports start off in a UI test")

        let names = ["Send a Test Error", "Crash the App (Swift)"]
        settings.toolbars.buttons["Developer"].click()
        let hint = text("Turn on Send crash reports in General to use these.", in: settings)
        XCTAssertTrue(hint.waitForExistence(timeout: 10), "The hint shows")
        let buttons = settings.buttons.matching(NSPredicate(format: "label IN %@ OR label BEGINSWITH 'Crash the App'", names))
        XCTAssertEqual(buttons.count, 3, "Three test buttons: \(buttons.allElementsBoundByIndex.map(\.label))")
        XCTAssertTrue(buttons.allElementsBoundByIndex.allSatisfy { !$0.isEnabled }, "All off")

        settings.toolbars.buttons["General"].click()
        control("Send crash reports", in: settings).click()
        defer {
            settings.toolbars.buttons["General"].click()
            let again = control("Send crash reports", in: settings)
            if isOn(again) { again.click() }
        }
        settings.toolbars.buttons["Developer"].click()
        XCTAssertTrue(waitUntil(timeout: 10) { !hint.exists }, "The hint goes")
        XCTAssertTrue(waitUntil(timeout: 10) { buttons.allElementsBoundByIndex.allSatisfy(\.isEnabled) }, "All on")
    }
}

#endif
