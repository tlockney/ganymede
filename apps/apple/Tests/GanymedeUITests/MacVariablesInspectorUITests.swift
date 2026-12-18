#if os(macOS)
import AppKit
import XCTest

/// #1202's Mac hand checks of the native Variables inspector (#399, #1102,
/// #1105, #1127, #1195) as UI tests, on the in-app TypeScript kernel: a
/// variable listed, the `ƒ` toggle and its state across a relaunch, the
/// filter field and the Sort menu, a row's context menu, Open in Modal from
/// a filled inspector, and Expand All / Collapse All. The notebooks are on
/// This Mac's own server, in a folder the test writes through the test
/// server (see `folderOnThisMac`).
@MainActor
final class MacVariablesInspectorUITests: MacMachineUITestCase {
    // MARK: Helpers

    /// Writes a notebook for the in-app TypeScript kernel.
    private func putInApp(_ path: String, cells: [[String: Any]]) throws {
        let notebook = notebookJSON(
            cells: cells, kernelName: "cdp-browser", kernelDisplayName: "TypeScript (cdp-kernel)")
        try put(inFolder(path), ["type": "notebook", "format": "json", "content": notebook])
    }

    private func key(_ key: String, _ flags: XCUIElement.KeyModifierFlags = []) {
        ensureForeground()
        app.typeKey(key, modifierFlags: flags)
    }

    private func type(_ text: String) {
        ensureForeground()
        app.typeText(text)
    }

    /// Opens `name` (in this test's folder) on This Mac.
    private func openOnThisMac(_ name: String, keepState: Bool = false) throws {
        launchApp(root: try folderOnThisMac(), openPath: name, windowSize: "1000x700", keepState: keepState)
        waitForNotebookOpen(timeout: 30)
        ensureForeground()
    }

    /// Runs every cell, and waits for the kernel to settle.
    private func runAll() {
        let menu = element("run-menu")
        waitForEnabled(menu, timeout: 15)
        menu.click()
        let item = app.menuItems["Run All"].firstMatch
        waitFor(item, timeout: 5)
        item.click()
        let interrupt = element("interrupt-button")
        _ = waitUntil(timeout: 5) { interrupt.isEnabled }
        waitForDisabled(interrupt, timeout: 30)
    }

    private func key(_ key: XCUIKeyboardKey, _ flags: XCUIElement.KeyModifierFlags = []) {
        ensureForeground()
        app.typeKey(key, modifierFlags: flags)
    }

    private var inspector: XCUIElement { element("inspector-panel") }

    /// Shows the inspector (⌥⌘0) on its Variables tab.
    private func showVariables() {
        if !inspector.exists { key("0", [.command, .option]) }
        waitFor(inspector, timeout: 10)
        let variables = element("inspector-tab-picker").buttons["Variables"].firstMatch
        if variables.exists, !variables.isSelected { variables.click() }
    }

    /// A row's name in the inspector, by its exact text.
    private func row(_ name: String) -> XCUIElement {
        inspector.staticTexts[name].firstMatch
    }

    private func inspectorShows(_ name: String) -> Bool {
        hasText(name, in: inspector, exact: true)
    }

    /// The `ƒ` toggle, labelled "Show functions…" whichever state it is in.
    private var functionsToggle: XCUIElement {
        inspector.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Show functions'")).firstMatch
    }

    private let cells = [
        "const moons = ['Io', 'Europa'];",
        "function orbitPeriod(days: number) { return days * 24; }",
    ]

    // MARK: Listing and ƒ

    /// #1202 (#1127, #1102): a variable set on the in-app kernel shows in
    /// the Variables tab. Top-level functions are hidden at first and the
    /// `ƒ` toggle is off ("Show functions (1 hidden)", Hidden); a click
    /// shows them and turns it on (Shown, selected); another hides them.
    func testVariablesListAndTheFunctionsToggle() throws {
        try putInApp("vars.ipynb", cells: cells.map { codeCell($0) })
        try openOnThisMac("vars.ipynb")
        runAll()
        showVariables()
        XCTAssertTrue(waitUntil(timeout: 20) { self.inspectorShows("moons") }, "The Variables tab lists moons")

        let toggle = functionsToggle
        waitFor(toggle, timeout: 10)
        XCTAssertTrue(waitUntil(timeout: 10) { toggle.label == "Show functions (1 hidden)" }, "Off, one hidden: \(toggle.label)")
        XCTAssertEqual(toggle.value as? String, "Hidden")
        XCTAssertFalse(toggle.isSelected, "Off is not selected")
        XCTAssertFalse(inspectorShows("orbitPeriod"), "Functions are hidden at first")

        toggle.click()
        XCTAssertTrue(waitUntil(timeout: 10) { self.inspectorShows("orbitPeriod") }, "ƒ shows the function")
        XCTAssertEqual(toggle.label, "Show functions")
        XCTAssertEqual(toggle.value as? String, "Shown")
        XCTAssertTrue(toggle.isSelected, "On is selected")

        toggle.click()
        XCTAssertTrue(waitUntil(timeout: 10) { !self.inspectorShows("orbitPeriod") }, "ƒ again hides it")
        XCTAssertEqual(toggle.value as? String, "Hidden")
        XCTAssertFalse(toggle.isSelected)
    }

    /// #1202 (#1102): `ƒ` turned on stays on after quitting and launching
    /// again.
    func testFunctionsShownSurviveARelaunch() throws {
        try putInApp("vars.ipynb", cells: cells.map { codeCell($0) })
        try openOnThisMac("vars.ipynb", keepState: true)
        runAll()
        showVariables()
        let toggle = functionsToggle
        waitFor(toggle, timeout: 20)
        toggle.click()
        XCTAssertTrue(waitUntil(timeout: 10) { self.inspectorShows("orbitPeriod") }, "ƒ shows the function")

        key("q", .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), "The app quits")
        try openOnThisMac("vars.ipynb", keepState: true)
        runAll()
        showVariables()
        XCTAssertTrue(waitUntil(timeout: 20) { self.inspectorShows("orbitPeriod") }, "Functions still show after a relaunch")
        XCTAssertEqual(functionsToggle.value as? String, "Shown")
    }

    // MARK: Filter and sort

    /// #1202 (#399): the filter field keeps every key typed and narrows the
    /// list; the Sort menu's Name Z–A puts the rows in reverse order.
    func testTheFilterFieldAndTheSortMenu() throws {
        try putInApp("sort.ipynb", cells: [codeCell("const alpha = 1; const beta = 2; const gamma = 3;")])
        try openOnThisMac("sort.ipynb")
        runAll()
        showVariables()
        XCTAssertTrue(waitUntil(timeout: 20) { self.inspectorShows("gamma") }, "The variables list")

        func order() -> [String] {
            ["alpha", "beta", "gamma"].filter { row($0).exists }.sorted { row($0).frame.minY < row($1).frame.minY }
        }
        XCTAssertEqual(order(), ["alpha", "beta", "gamma"], "Natural order")
        inspector.menuButtons["Sort variables"].firstMatch.click()
        let zToA = app.menuItems["Name Z–A"].firstMatch
        waitFor(zToA, timeout: 5)
        zToA.click()
        XCTAssertTrue(waitUntil(timeout: 10) { order() == ["gamma", "beta", "alpha"] }, "Name Z–A: \(order())")

        let filter = inspector.textFields["Filter variables"].firstMatch
        waitFor(filter, timeout: 5)
        filter.click()
        type("bet")
        XCTAssertTrue(waitUntil(timeout: 10) { (filter.value as? String) == "bet" }, "The field keeps every key: \(filter.value ?? "nil")")
        XCTAssertTrue(waitUntil(timeout: 10) { !self.row("alpha").exists && !self.row("gamma").exists }, "The filter narrows the list")
        XCTAssertTrue(row("beta").exists, "beta stays")
    }

    // MARK: Row actions

    /// #1202 (#399): a row's context menu: Copy Value and Copy Expression
    /// put the value and the name on the pasteboard, Focus focuses the
    /// collection, and Open in Modal opens the viewer. The test puts back
    /// what the pasteboard held before.
    func testARowsContextMenuCopiesFocusesAndOpensTheModal() throws {
        try putInApp("menu.ipynb", cells: [codeCell(cells[0])])
        try openOnThisMac("menu.ipynb")
        runAll()
        showVariables()
        XCTAssertTrue(waitUntil(timeout: 20) { self.inspectorShows("moons") }, "moons lists")

        let pasteboard = NSPasteboard.general
        let saved = pasteboard.string(forType: .string)
        defer {
            pasteboard.clearContents()
            if let saved { pasteboard.setString(saved, forType: .string) }
        }

        func menu(_ title: String) {
            row("moons").rightClick()
            let item = app.menuItems[title].firstMatch
            waitFor(item, timeout: 5)
            item.click()
        }

        pasteboard.clearContents()
        menu("Copy Value")
        XCTAssertTrue(waitUntil(timeout: 5) {
            let text = pasteboard.string(forType: .string) ?? ""
            return text.contains("Io") && text.contains("Europa")
        }, "Copy Value copies the array: \(pasteboard.string(forType: .string) ?? "nil")")

        pasteboard.clearContents()
        menu("Copy Expression")
        XCTAssertTrue(waitUntil(timeout: 5) { pasteboard.string(forType: .string) == "moons" },
                      "Copy Expression copies the name: \(pasteboard.string(forType: .string) ?? "nil")")

        menu("Open in Modal")
        XCTAssertTrue(waitUntil(timeout: 10) { self.hasText("Copy value of moons", in: self.app.webViews.firstMatch) },
                      "Open in Modal opens the viewer")
        key(.escape)
        XCTAssertTrue(waitUntil(timeout: 10) { !self.hasText("Copy value of moons", in: self.app.webViews.firstMatch) },
                      "Esc closes it")

        menu("Focus moons")
        XCTAssertTrue(inspector.buttons["Globals"].firstMatch.waitForExistence(timeout: 10), "Focus shows the breadcrumbs")
        XCTAssertTrue(inspector.menuButtons["Sort moons"].firstMatch.exists, "The Sort menu is the collection's")
    }

    /// #1202 (#1105): with the inspector filling the window, Open in Modal
    /// brings the split back so the viewer shows.
    func testOpenInModalFromAFilledInspectorRestoresTheSplit() throws {
        try putInApp("fill.ipynb", cells: [codeCell(cells[0])])
        try openOnThisMac("fill.ipynb")
        runAll()
        showVariables()
        XCTAssertTrue(waitUntil(timeout: 20) { self.inspectorShows("moons") }, "moons lists")
        element("inspector-fill-button").click()
        let folded = element("folded-strip")
        waitFor(folded, timeout: 10)

        row("moons").rightClick()
        let item = app.menuItems["Open in Modal"].firstMatch
        waitFor(item, timeout: 5)
        item.click()
        XCTAssertTrue(waitUntil(timeout: 10) { !folded.exists }, "The fill ends")
        XCTAssertTrue(waitUntil(timeout: 10) { self.hasText("Copy value of moons", in: self.app.webViews.firstMatch) },
                      "The viewer shows")
    }

    // MARK: Expand and collapse

    /// #1202 (#1195): Expand All opens a nested object three levels down
    /// and Collapse All closes it; each button is off when it would do
    /// nothing.
    func testExpandAllAndCollapseAll() throws {
        try putInApp("deep.ipynb", cells: [codeCell("const deep = { outer: { middle: { inner: { leaf: 1 } } } };")])
        try openOnThisMac("deep.ipynb")
        runAll()
        showVariables()
        XCTAssertTrue(waitUntil(timeout: 20) { self.inspectorShows("deep") }, "deep lists")
        let expand = inspector.buttons["Expand all variables"].firstMatch
        let collapse = inspector.buttons["Collapse all variables"].firstMatch
        waitFor(expand, timeout: 5)
        XCTAssertTrue(waitUntil(timeout: 10) { expand.isEnabled }, "Expand All is on")
        XCTAssertFalse(collapse.isEnabled, "Collapse All is off with nothing open")

        expand.click()
        XCTAssertTrue(waitUntil(timeout: 15) { self.inspectorShows("inner") }, "Expand All opens three levels down")
        XCTAssertTrue(waitUntil(timeout: 10) { collapse.isEnabled }, "Collapse All is on")

        collapse.click()
        XCTAssertTrue(waitUntil(timeout: 10) { !self.inspectorShows("outer") }, "Collapse All closes them")
        XCTAssertTrue(waitUntil(timeout: 10) { !collapse.isEnabled }, "Collapse All is off again")
    }
}
#endif
