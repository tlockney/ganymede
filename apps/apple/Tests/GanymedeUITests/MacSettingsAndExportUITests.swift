#if os(macOS)
import AppKit
import XCTest

/// #1202's Mac hand checks of Settings read from `ganymede.toml`, the
/// theme and appearance across a relaunch, the code font's Style picker,
/// and the save panels behind File › Publish as Web Page… and File ›
/// Export As (#399) as UI tests. The notebooks are on This Mac's own
/// server, in a folder the test writes through the test server (see
/// `folderOnThisMac`).
@MainActor
final class MacSettingsAndExportUITests: MacMachineUITestCase {
    // MARK: Helpers

    private func key(_ key: String, _ flags: XCUIElement.KeyModifierFlags = []) {
        ensureForeground()
        app.typeKey(key, modifierFlags: flags)
    }

    /// The UI test state folder, inside this test's folder so the test
    /// can write `config/ganymede.toml` through the test server.
    private func stateOnThisMac() throws -> String {
        try folderOnThisMac().appendingPathComponent("state", isDirectory: true).path
    }

    /// Launches on This Mac with this test's own state folder, kept.
    private func launchKeepingState(openPath: String? = nil) throws {
        launchApp(
            root: try folderOnThisMac(), openPath: openPath, windowSize: "1000x700", keepState: true,
            extraArguments: ["--uitest-state", try stateOnThisMac()])
        if openPath != nil { waitForNotebookOpen(timeout: 30) }
        ensureForeground()
    }

    private func quit() {
        key("q", .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), "The app quits")
    }

    /// Picks `title` in a File menu, or a submenu of it.
    private func fileMenu(_ path: String...) {
        openMenu("File")
        var menu = app.menuBars.menuBarItems["File"]
        for (index, title) in path.enumerated() {
            let item = menu.menuItems[title].firstMatch
            waitForEnabled(item, timeout: 10)
            if index == path.count - 1 { item.click() } else { item.hover(); menu = item }
        }
    }

    /// Waits for a save panel whose name field reads `stem` (the panel
    /// hides the extension), and cancels it.
    private func expectSavePanel(named stem: String) {
        // In a window: the Touch Bar has its own Save and Cancel.
        let save = app.windows.buttons["Save"].firstMatch
        XCTAssertTrue(save.waitForExistence(timeout: 15), "A save panel opens")
        XCTAssertTrue(waitUntil(timeout: 5) {
            // The panel's own fields: a sheet's, or else its window's.
            let holders = self.app.sheets.allElementsBoundByIndex + self.app.windows.allElementsBoundByIndex
            guard let panel = holders.first(where: { $0.buttons["Save"].exists }) else { return false }
            return panel.textFields.allElementsBoundByIndex.contains { ($0.value as? String) == stem }
        }, "Its name is \(stem)")
        app.windows.buttons["Cancel"].firstMatch.click()
        XCTAssertTrue(waitUntil(timeout: 10) { !save.exists }, "Cancel closes it")
    }

    private func key(_ key: XCUIKeyboardKey, _ flags: XCUIElement.KeyModifierFlags = []) {
        ensureForeground()
        app.typeKey(key, modifierFlags: flags)
    }

    /// A segment that is on: selected, or a radio button's value 1.
    private func chosen(_ segment: XCUIElement) -> Bool {
        segment.isSelected || (segment.value as? NSNumber)?.intValue == 1
    }

    // MARK: ganymede.toml

    /// #1202 (#399): a `[tailscale] allow` written by hand in
    /// `ganymede.toml` shows in Settings › General at launch.
    func testAHandEditedConfigShowsInSettings() throws {
        try putFolder("state")
        try putFolder("state/config")
        try putText("state/config/ganymede.toml", "[tailscale]\nallow = [\"moon@example.com\"]\n")
        try launchKeepingState()
        let settings = openSettings("General")
        XCTAssertTrue(waitUntil(timeout: 15) { self.hasText("moon@example.com", in: settings, exact: true) },
                      "Settings shows the hand-edited allow list")
    }

    // MARK: Theme

    /// #1202 (#399): a theme and a forced appearance chosen in Settings ›
    /// Appearance are still chosen after quitting and launching again.
    func testThemeAndAppearanceSurviveARelaunch() throws {
        try launchKeepingState()
        var settings = openSettings("Appearance")
        let cards = settings.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'theme-card-'"))
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 10), "Theme cards show")
        let card = try XCTUnwrap(cards.allElementsBoundByIndex.first { !$0.isSelected }, "A theme not chosen")
        let id = card.identifier
        card.click()
        XCTAssertTrue(waitUntil(timeout: 5) { settings.descendants(matching: .any)[id].isSelected }, "\(id) is chosen")
        let dark = settings.radioButtons["Dark"].firstMatch
        waitFor(dark, timeout: 5)
        dark.click()
        XCTAssertTrue(waitUntil(timeout: 5) { self.chosen(dark) }, "Dark is chosen")

        quit()
        try launchKeepingState()
        settings = openSettings("Appearance")
        XCTAssertTrue(waitUntil(timeout: 10) { settings.descendants(matching: .any)[id].isSelected },
                      "\(id) is still chosen after a relaunch")
        XCTAssertTrue(chosen(settings.radioButtons["Dark"].firstMatch), "Dark is still chosen")
    }

    // MARK: Code font

    /// #1202 (#399): Settings › Appearance's Code Font has a Style picker
    /// for JetBrains Mono: Standard, Slashed zero, Classic and Closed.
    func testTheCodeFontHasAStylePicker() throws {
        try launchKeepingState()
        let settings = openSettings("Appearance")
        // The Code Font section's first picker, by the font it shows.
        let fonts = ["System Monospace", "JetBrains Mono", "Monaspace Neon", "SF Mono", "Menlo"]
        var found: XCUIElement?
        XCTAssertTrue(waitUntil(timeout: 10) {
            found = settings.popUpButtons.allElementsBoundByIndex.first { fonts.contains($0.value as? String ?? "") }
            return found != nil
        }, "The Code Font picker shows: \(settings.popUpButtons.allElementsBoundByIndex.map { $0.value as? String ?? "" })")
        let font = try XCTUnwrap(found)
        if (font.value as? String) != "JetBrains Mono" {
            font.click()
            let item = app.menuItems["JetBrains Mono"].firstMatch
            waitFor(item, timeout: 5)
            item.click()
        }
        var styleFound: XCUIElement?
        XCTAssertTrue(waitUntil(timeout: 10) {
            styleFound = settings.popUpButtons.allElementsBoundByIndex.first { ($0.value as? String) == "Standard" }
            return styleFound != nil
        }, "A Style picker shows Standard")
        let style = try XCTUnwrap(styleFound)
        XCTAssertFalse(settings.descendants(matching: .any)["Alternates"].exists, "No Alternates list")
        style.click()
        let titles = style.menuItems.allElementsBoundByIndex.map(\.title)
        key(.escape)
        for name in ["Standard", "Slashed zero", "Classic", "Closed"] {
            XCTAssertTrue(titles.contains(name), "Style offers \(name): \(titles)")
        }
    }

    // MARK: Publish and export

    /// #1202 (#399): File › Publish as Web Page… opens the sheet, and its
    /// Publish shows a save panel for `<name>.html`.
    func testPublishAsWebPageShowsASavePanelForTheHTML() throws {
        try putNotebook("moons.ipynb", cells: [codeCell("1 + 1")])
        try launchKeepingState(openPath: "moons.ipynb")
        fileMenu("Publish as Web Page…")
        let publish = app.webViews.buttons["Publish"].firstMatch
        XCTAssertTrue(publish.waitForExistence(timeout: 10), "The Publish sheet opens")
        publish.click()
        expectSavePanel(named: "moons")
    }

    /// #1202 (#399): File › Export As › Script… shows a save panel for
    /// `<name>.ts`, and Markdown… for `<name>.md`.
    func testExportAsShowsSavePanelsForTheScriptAndTheMarkdown() throws {
        try putNotebook("moons.ipynb", cells: [codeCell("1 + 1")])
        try launchKeepingState(openPath: "moons.ipynb")
        fileMenu("Export As", "Script…")
        expectSavePanel(named: "moons")
        fileMenu("Export As", "Markdown…")
        expectSavePanel(named: "moons")
    }
}
#endif
