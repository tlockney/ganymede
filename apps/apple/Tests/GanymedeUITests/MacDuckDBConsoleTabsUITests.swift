#if os(macOS)
import AppKit
import XCTest

/// #1202's Mac hand checks of DuckDB console tabs (#399, #679, #729, #735)
/// as UI tests: File › New DuckDB Console beside a notebook, a second
/// console, the consoles' names and renaming, ⌘W, notebooks opened from a
/// console, Open Recent Console on an open console, the inspector on each
/// kind of tab, a data file's Open as Text and New Notebook from File, and
/// the menu in a machine's window. The notebooks are on This Mac's own server, in a
/// folder the test writes through the test server (see `thisMacFolder`).
@MainActor
final class MacDuckDBConsoleTabsUITests: MacMachineUITestCase {
    // MARK: Helpers

    /// This test's folder on the test server, as This Mac's root: the
    /// test build can't read the runner's container on every Mac.
    private func thisMacFolder() throws -> URL {
        let root = try XCTUnwrap(remote.rootDir, "run-uitests.sh gives the server's root")
        return root.appendingPathComponent(folder, isDirectory: true)
    }

    /// Presses `key` in the app under test, brought forward first.
    private func key(_ key: String, _ flags: XCUIElement.KeyModifierFlags = []) {
        ensureForeground()
        app.typeKey(key, modifierFlags: flags)
    }

    private func key(_ key: XCUIKeyboardKey, _ flags: XCUIElement.KeyModifierFlags = []) {
        ensureForeground()
        app.typeKey(key, modifierFlags: flags)
    }

    /// Types `text` in the app under test, brought forward first.
    private func type(_ text: String) {
        ensureForeground()
        app.typeText(text)
    }

    /// Opens `name` (in this test's folder) on This Mac.
    private func openOnThisMac(_ name: String) throws {
        launchApp(root: try thisMacFolder(), openPath: name, windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        ensureForeground()
    }

    /// The page's text holds `text` (not counting the cells' sources).
    private func pageShows(_ text: String) -> Bool {
        hasText(text, in: app.webViews.firstMatch)
    }

    /// The workspace tabs' titles, left to right, and which is selected.
    private func tabs() -> [(title: String, selected: Bool)] {
        elements("workspace-tab").allElementsBoundByIndex
            .sorted { $0.frame.minX < $1.frame.minX }
            .map { ($0.label, $0.isSelected) }
    }

    private func tabTitles() -> [String] { tabs().map(\.title) }

    private func selectedTitle() -> String? { tabs().first { $0.selected }?.title }

    /// Selects the tab whose title starts with `title` with ⌘<n>: the
    /// strip's buttons have no hit point for a click.
    private func selectTab(_ title: String) {
        let index = try? XCTUnwrap(tabTitles().firstIndex { $0.hasPrefix(title) }, "A tab is \(title): \(tabTitles())")
        guard let index else { return }
        key(String(index + 1), .command)
        XCTAssertTrue(waitUntil(timeout: 10) { self.selectedTitle()?.hasPrefix(title) == true }, "\(title)'s tab is selected")
    }

    /// File › New DuckDB Console, and waits for its tab.
    private func newConsole() {
        let count = tabTitles().count
        openMenu("File")
        let item = menuItem("File", "New DuckDB Console")
        waitForEnabled(item, timeout: 5)
        item.click()
        XCTAssertTrue(waitUntil(timeout: 20) { self.tabTitles().count == count + 1 },
                      "New DuckDB Console opens a tab: \(tabTitles())")
        XCTAssertTrue(waitUntil(timeout: 30) { self.sqlField.exists }, "The console's SQL field shows")
    }

    /// The front console's SQL field.
    private var sqlField: XCUIElement {
        selectedWebView().descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'SQL' OR title == 'SQL'")).firstMatch
    }

    /// Runs `sql` (ending in `;`) in the front console.
    private func runSQL(_ sql: String) {
        let field = sqlField
        waitFor(field, timeout: 30)
        field.click()
        type(sql)
        key(.enter)
    }

    /// Renames the front console from its header.
    private func renameFromHeader(_ old: String, to new: String) {
        let name = selectedWebView().buttons[old].firstMatch
        waitFor(name, timeout: 10)
        name.click()
        let field = selectedWebView().textFields["Console name"].firstMatch
        waitFor(field, timeout: 10)
        key("a", .command)
        type(new)
        key(.enter)
    }

    // MARK: New consoles

    /// #1202 (#399): with a notebook open, File › New DuckDB Console opens
    /// a tab of its own and leaves the notebook's tab as it was. A second
    /// one opens another tab, and the two are Console 1 and Console 2.
    func testNewDuckDBConsoleOpensTabsBesideTheNotebook() throws {
        try putNotebook("moons.ipynb", cells: [codeCell("1 + 1")])
        try openOnThisMac("moons.ipynb")
        let before = tabTitles()
        XCTAssertEqual(before.count, 1, "One tab, the notebook's: \(before)")

        newConsole()
        let one = try XCTUnwrap(selectedTitle(), "The console's tab is selected")
        XCTAssertTrue(one.hasPrefix("Console 1"), "The first console is Console 1: \(tabTitles())")
        XCTAssertTrue(tabTitles().contains(before[0]), "The notebook's tab is unchanged: \(tabTitles())")

        newConsole()
        let two = try XCTUnwrap(selectedTitle(), "The second console's tab is selected")
        XCTAssertTrue(two.hasPrefix("Console 2"), "The second console is Console 2: \(tabTitles())")
        XCTAssertEqual(tabTitles().filter { $0.hasPrefix("Console 1") }.count, 1, "The first console keeps its own tab")
    }

    /// #1202 (#399): ⌘W in a console's tab closes that tab only.
    func testCommandWClosesOnlyTheConsoleTab() throws {
        try putNotebook("moons.ipynb", cells: [codeCell("1 + 1")])
        try openOnThisMac("moons.ipynb")
        let notebook = tabTitles()
        newConsole()
        let windows = app.windows.count
        key("w", .command)
        XCTAssertTrue(waitUntil(timeout: 10) { self.tabTitles() == notebook }, "Only the notebook's tab is left: \(tabTitles())")
        XCTAssertEqual(app.windows.count, windows, "The window stays")
    }

    /// #1202 (#399): renaming a console from its header, and with File ›
    /// Rename…, renames its tab.
    func testRenamingAConsoleRenamesItsTab() throws {
        try putNotebook("moons.ipynb", cells: [codeCell("1 + 1")])
        try openOnThisMac("moons.ipynb")
        newConsole()
        renameFromHeader("Console 1", to: "Moon table")
        XCTAssertTrue(waitUntil(timeout: 10) { self.selectedTitle()?.hasPrefix("Moon table") == true },
                      "The tab follows the header: \(tabTitles())")

        openMenu("File")
        let rename = menuItem("File", "Rename…")
        waitForEnabled(rename, timeout: 5)
        rename.click()
        // A dialog of the app's own, "Rename “Moon table”", with the name
        // selected.
        let confirm = app.buttons.matching(NSPredicate(format: "title == 'Rename' OR label == 'Rename'")).firstMatch
        XCTAssertTrue(confirm.waitForExistence(timeout: 10), "File › Rename… asks for the console's name")
        key("a", .command)
        type("Orbit table")
        confirm.click()
        XCTAssertTrue(waitUntil(timeout: 10) { self.selectedTitle()?.hasPrefix("Orbit table") == true },
                      "The tab follows File › Rename…: \(tabTitles())")
    }

    /// #1202 (#399): Open Recent Console on a console whose tab is open
    /// brings that tab forward and opens no other.
    func testOpenRecentConsoleBringsAnOpenConsolesTabForward() throws {
        try putNotebook("moons.ipynb", cells: [codeCell("1 + 1")])
        try openOnThisMac("moons.ipynb")
        newConsole()
        runSQL("select 42 as answer;")
        XCTAssertTrue(waitUntil(timeout: 30) { self.pageShows("answer") }, "The statement runs")
        selectTab("moons")
        let count = tabTitles().count

        openMenu("File")
        let recent = menuItem("File", "Open Recent Console")
        waitForEnabled(recent, timeout: 5)
        recent.hover()
        let item = recent.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'Console 1'")).firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 5), "Open Recent Console lists Console 1")
        item.click()
        XCTAssertTrue(waitUntil(timeout: 10) { self.selectedTitle()?.hasPrefix("Console 1") == true },
                      "Console 1's tab comes forward: \(tabs())")
        XCTAssertEqual(tabTitles().count, count, "No tab opens")
    }

    // MARK: Inspector

    /// #1202 (#399): the inspector's toolbar button and ⌥⌘0 are there for a
    /// notebook's tab and not for a console's or a data file's, and the
    /// inspector shown on the notebook is still shown back on it.
    func testTheInspectorIsOnlyForNotebookTabs() throws {
        try putNotebook("moons.ipynb", cells: [codeCell("1 + 1")])
        try putText("rows.csv", "moon,radius\nIo,1821\n")
        try openOnThisMac("moons.ipynb")
        let toggle = element("inspector-toggle")
        waitForEnabled(toggle, timeout: 10)
        key("0", [.command, .option])
        XCTAssertTrue(element("inspector-panel").waitForExistence(timeout: 10), "⌥⌘0 shows the inspector on a notebook")

        func inspectorOff(_ what: String) {
            XCTAssertTrue(waitUntil(timeout: 10) { !toggle.exists || !toggle.isEnabled },
                          "No inspector button on \(what)")
            openMenu("View")
            let items = app.menuBars.menuBarItems["View"].menuItems
                .matching(NSPredicate(format: "title ENDSWITH 'Inspector'"))
            let enabled = items.allElementsBoundByIndex.filter(\.isEnabled).map(\.title)
            closeMenus()
            XCTAssertTrue(enabled.isEmpty, "View's inspector item is off on \(what): \(enabled)")
        }

        newConsole()
        inspectorOff("a console")

        sidebarRow("rows.csv", in: element("folder-sidebar")).click()
        XCTAssertTrue(waitUntil(timeout: 20) { self.selectedTitle()?.hasPrefix("rows") == true }, "The data file opens")
        inspectorOff("a data file")

        selectTab("moons")
        XCTAssertTrue(waitUntil(timeout: 10) { toggle.exists && toggle.isEnabled }, "The button is back on the notebook")
        XCTAssertTrue(element("inspector-panel").waitForExistence(timeout: 10), "The notebook's inspector is still shown")
    }

    // MARK: Opening from a console

    /// #1202 (#399): from a console's tab, ⌘N, a click on a notebook in the
    /// sidebar and the console's Export to Notebook each open a notebook in
    /// a tab of its own, and the console's tab keeps its statement.
    func testNotebooksOpenedFromAConsoleGetTabsOfTheirOwn() throws {
        try putNotebook("moons.ipynb", cells: [codeCell("1 + 1")])
        try putNotebook("other.ipynb", cells: [codeCell("2 + 2")])
        try openOnThisMac("moons.ipynb")
        newConsole()
        runSQL("select 1821 as io_radius;")
        XCTAssertTrue(waitUntil(timeout: 30) { self.pageShows("io_radius") }, "The statement runs")

        func opensATab(_ what: String, _ action: () -> Void) {
            selectTab("Console 1")
            let count = tabTitles().count
            action()
            XCTAssertTrue(waitUntil(timeout: 20) { self.tabTitles().count == count + 1 },
                          "\(what) opens a tab: \(tabTitles())")
            XCTAssertFalse(selectedTitle()?.hasPrefix("Console 1") ?? true, "\(what) leaves the console's tab: \(tabs())")
            selectTab("Console 1")
            // In the console's own web view (the one with Export to
            // Notebook): the exported notebook holds the same statement, and
            // on macOS 26 a hidden tab's web view can read as hittable, so
            // selectedWebView() may be another tab's.
            XCTAssertTrue(waitUntil(timeout: 10) {
                guard let console = self.app.webViews.allElementsBoundByIndex
                    .first(where: { $0.buttons["Export to Notebook"].exists })
                else { return false }
                return self.hasText("io_radius", in: console)
            },
                          "The console keeps its statement after \(what)")
        }

        opensATab("⌘N") { key("n", .command) }
        opensATab("A sidebar click") {
            sidebarRow("other.ipynb", in: element("folder-sidebar")).click()
        }
        opensATab("Export to Notebook") {
            let export = selectedWebView().buttons["Export to Notebook"].firstMatch
            waitForEnabled(export, timeout: 10)
            export.click()
        }
    }

    // MARK: Data files

    /// #1202 (#399): a data file's Open as Text opens it in the Mac's own
    /// editor, where ⌘S saves; New Notebook from File writes
    /// `<name>.ipynb` beside the file and opens it.
    func testOpenAsTextSavesAndNewNotebookFromFileOpensOne() throws {
        try putNotebook("moons.ipynb", cells: [codeCell("1 + 1")])
        try putText("rows.csv", "moon,radius\nIo,1821\n")
        try openOnThisMac("moons.ipynb")
        sidebarRow("rows.csv", in: element("folder-sidebar")).click()
        XCTAssertTrue(waitUntil(timeout: 20) { self.selectedTitle()?.hasPrefix("rows") == true }, "The data file opens")
        let data = try XCTUnwrap(selectedTitle())

        let openAsText = selectedWebView().buttons["Open as Text"].firstMatch
        waitFor(openAsText, timeout: 10)
        openAsText.click()
        // Matched in Swift: a value query can throw on the macOS 26 runners.
        var found: XCUIElement?
        XCTAssertTrue(waitUntil(timeout: 20) {
            found = self.app.textViews.allElementsBoundByIndex
                .first { ($0.value as? String ?? "").hasPrefix("moon,radius") }
            return found != nil
        }, "The file opens in the native editor")
        let editor = try XCTUnwrap(found)
        editor.click()
        key(.downArrow, .command)
        type("Europa,1561\n")
        key("s", .command)
        XCTAssertTrue(waitUntil(timeout: 20) { self.text(self.inFolder("rows.csv"))?.contains("Europa,1561") == true },
                      "⌘S saves the file: \(text(inFolder("rows.csv")) ?? "nil")")

        selectTab(data)
        let newNotebook = selectedWebView().buttons["New Notebook from File"].firstMatch
        waitFor(newNotebook, timeout: 10)
        newNotebook.click()
        XCTAssertTrue(waitUntil(timeout: 20) { self.text(self.inFolder("rows.ipynb")) != nil },
                      "rows.ipynb is written beside the file")
        // It opens in the data file's tab, titled by its heading, "rows.csv".
        XCTAssertTrue(waitUntil(timeout: 20) { self.hasText("Loaded into DuckDB as", in: self.selectedWebView()) },
                      "The notebook opens: \(tabs())")
    }

    // MARK: Machines

    /// #1202 (#399): File › New DuckDB Console is off in a machine's window.
    func testNewDuckDBConsoleIsOffInAMachinesWindow() throws {
        try putNotebook("moons.ipynb", cells: [codeCell("1 + 1")])
        launchWithMachine()
        openMachineWindow()
        expandFolder(showing: "moons.ipynb")
        sidebarRow("moons.ipynb", in: element("folder-sidebar")).click()
        waitForNotebookOpen(timeout: 25)
        openMenu("File")
        let item = menuItem("File", "New DuckDB Console")
        XCTAssertTrue(item.waitForExistence(timeout: 5), "File has New DuckDB Console")
        XCTAssertFalse(item.isEnabled, "It is off in a machine's window")
        closeMenus()
    }
}
#endif
