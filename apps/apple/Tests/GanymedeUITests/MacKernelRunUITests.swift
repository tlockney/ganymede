#if os(macOS)
import AppKit
import XCTest

/// #1202's Mac hand checks of running kernels (#399, #470, #557, #796) as
/// UI tests: the kernel popover's memory and kernel picker, and the
/// Running list's memory; on the in-app TypeScript kernel, the chip and
/// Interrupt while a cell runs, cold and warm; the interrupt state-reset
/// notice; the kernel's state across ⌘R and Restart, and a quick quit; and
/// the kernel kept out of the server's files. The notebooks are on This
/// Mac's own server, in a folder the test writes through the test server
/// (see `thisMacFolder`).
@MainActor
final class MacKernelRunUITests: MacMachineUITestCase {
    // MARK: Helpers

    /// This test's folder on the test server, as This Mac's root: the
    /// test build can't read the runner's container on every Mac.
    private func thisMacFolder() throws -> URL {
        let root = try XCTUnwrap(remote.rootDir, "run-uitests.sh gives the server's root")
        return root.appendingPathComponent(folder, isDirectory: true)
    }

    /// Writes a notebook for the in-app TypeScript kernel.
    private func putInApp(_ path: String, cells: [[String: Any]]) throws {
        let notebook = notebookJSON(
            cells: cells, kernelName: "cdp-browser", kernelDisplayName: "TypeScript (cdp-kernel)")
        try put(inFolder(path), ["type": "notebook", "format": "json", "content": notebook])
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

    /// Picks `title` in the toolbar's run menu.
    private func runMenu(_ title: String) {
        let menu = element("run-menu")
        waitForEnabled(menu, timeout: 10)
        menu.click()
        let item = app.menuItems[title].firstMatch
        waitFor(item, timeout: 5)
        item.click()
    }

    /// The kernel chip's words, "TypeScript · This Mac · Idle" and so on.
    private var chip: String {
        let chip = element("kernel-chip")
        return [chip.label, chip.value as? String ?? ""].joined(separator: " ")
    }

    private var run: XCUIElement { element("run-button") }
    private var interrupt: XCUIElement { element("interrupt-button") }

    /// Clicks Run: runs the selected cell and selects the next.
    private func runSelected() {
        waitForEnabled(run, timeout: 20)
        run.click()
    }

    /// The cell editor whose source starts with `source`, top to bottom.
    /// Filtered in Swift, not with a value query: those time out on the
    /// macOS 26 runners.
    private func editor(startingWith source: String) -> XCUIElement? {
        selectedWebView().textViews.allElementsBoundByIndex
            .first { ($0.value as? String ?? "").hasPrefix(source) }
    }

    /// Clicks the cell whose source starts with `source`, and runs it.
    private func runCell(startingWith source: String) throws {
        let cell = try XCTUnwrap(editor(startingWith: source), "A cell starts with \(source)")
        cell.click()
        runSelected()
    }

    /// The labels and texts of the buttons and static texts under `root`.
    private func allText(in root: XCUIElement) -> String {
        let kinds: [XCUIElement.ElementType] = [.staticText, .button]
        return kinds.flatMap { root.descendants(matching: $0).allElementsBoundByIndex }
            .flatMap { [$0.label, $0.value as? String ?? ""] }
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    // MARK: Popover

    /// #1202 (#399): with a kernel running, the kernel popover shows its
    /// memory, and so does its row in the Running list; the popover's
    /// Kernel picker changes the notebook's kernel.
    func testMemoryShowsInThePopoverAndTheRunningListAndThePickerChangesKernel() throws {
        try putNotebook("mem.ipynb", cells: [codeCell("console.log(['mem', 'ran'].join(' '))")])
        try openOnThisMac("mem.ipynb")
        runSelected()
        XCTAssertTrue(waitUntil(timeout: 30) { self.pageShows("mem ran") }, "The cell runs")
        let sizes = NSPredicate(format: "SELF MATCHES %@", ".*[0-9].*(bytes|KB|MB|GB).*")

        // The Running list, while the notebook's own kernel runs (the
        // in-app kernel picked below reports no memory).
        let runningTab = element("sidebar-tab-running")
        waitFor(runningTab, timeout: 5)
        runningTab.click()
        let list = element("running-list")
        waitFor(list, timeout: 5)
        XCTAssertTrue(waitUntil(timeout: 20) {
            sizes.evaluate(with: self.allText(in: list))
        }, "The Running list shows a kernel's memory: \(allText(in: list))")
        element("sidebar-tab-files").click()

        let chipButton = element("kernel-chip")
        let before = chip
        chipButton.click()
        let popover = element("kernel-popover")
        waitFor(popover, timeout: 5)
        let memory = element("kernel-memory-row")
        XCTAssertTrue(waitUntil(timeout: 20) { memory.exists }, "The popover has a Memory row")
        let memoryText = [memory.label, memory.value as? String ?? "", allText(in: popover)].joined(separator: " ")
        XCTAssertTrue(sizes.evaluate(with: memoryText), "The Memory row reads a size: \(memoryText)")

        // The Kernel picker is the last: Runs On (advanced) comes first.
        XCTAssertTrue(popover.popUpButtons.firstMatch.waitForExistence(timeout: 5), "The popover has pickers")
        let picker = try XCTUnwrap(popover.popUpButtons.allElementsBoundByIndex.last, "The popover has a Kernel picker")
        picker.click()
        let items = picker.menuItems.allElementsBoundByIndex
        let names = items.map { "\($0.title)|\($0.label)|\($0.isSelected)|\($0.isEnabled)" }
        let other = try XCTUnwrap(items.first {
            $0.isEnabled && !$0.isSelected && !($0.title + $0.label).isEmpty
                && !before.contains($0.title.isEmpty ? $0.label : $0.title)
        }, "Another kernel to pick: \(names)")
        let otherTitle = other.title.isEmpty ? other.label : other.title
        other.click()
        XCTAssertTrue(waitUntil(timeout: 30) { self.chip != before }, "The chip follows the pick of \(otherTitle): \(chip)")
    }

    // MARK: Busy

    /// #1202 (#399): while a cell runs, Interrupt is on and the kernel chip
    /// reads "Running"; Kernel › Interrupt (⌘.) stops the cell, and then
    /// Interrupt is off and the chip reads "Idle". On a kernel that hasn't
    /// started, and again on the warm kernel.
    func testInterruptAndTheChipFollowARunningCellColdAndWarm() throws {
        let sleep = "console.log(['slept', 'started'].join(' ')); await new Promise(r => setTimeout(r, 300000));"
        try putInApp("busy.ipynb", cells: [codeCell(sleep), codeCell(sleep)])
        try openOnThisMac("busy.ipynb")
        waitForDisabled(interrupt, timeout: 15)

        // Cold: the kernel starts for this cell. The menu item stops it.
        runSelected()
        XCTAssertTrue(waitUntil(timeout: 30) { self.pageShows("slept started") }, "The cell runs")
        XCTAssertTrue(interrupt.isEnabled, "Interrupt is on while the cell runs")
        XCTAssertTrue(waitUntil(timeout: 5) { self.chip.contains("Running") }, "The chip reads Running: \(chip)")
        openMenu("Kernel")
        let item = menuItem("Kernel", "Interrupt")
        waitForEnabled(item, timeout: 5)
        item.click()
        waitForDisabled(interrupt, timeout: 30)
        XCTAssertTrue(waitUntil(timeout: 10) { self.chip.contains("Idle") }, "The chip reads Idle: \(chip)")

        // Warm: the second cell. ⌘. stops it.
        runSelected()
        XCTAssertTrue(waitUntil(timeout: 30) { self.interrupt.isEnabled }, "Interrupt is on again")
        XCTAssertTrue(waitUntil(timeout: 5) { self.chip.contains("Running") }, "The chip reads Running again: \(chip)")
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        key(".", .command)
        waitForDisabled(interrupt, timeout: 30)
        XCTAssertTrue(waitUntil(timeout: 10) { self.chip.contains("Idle") }, "The chip reads Idle again: \(chip)")
    }

    /// #1202 (#399): a cell that ends by itself turns Interrupt off and the
    /// chip back to "Idle".
    func testACellThatEndsTurnsInterruptOff() throws {
        try putInApp("short.ipynb", cells: [codeCell(
            "await new Promise(r => setTimeout(r, 4000)); console.log(['short', 'done'].join(' '));")])
        try openOnThisMac("short.ipynb")
        runSelected()
        XCTAssertTrue(waitUntil(timeout: 30) { self.interrupt.isEnabled && self.chip.contains("Running") },
                      "Running: \(chip)")
        XCTAssertTrue(waitUntil(timeout: 30) { self.pageShows("short done") }, "The cell ends")
        waitForDisabled(interrupt, timeout: 10)
        XCTAssertTrue(waitUntil(timeout: 10) { self.chip.contains("Idle") }, "Idle: \(chip)")
    }

    // MARK: State reset

    /// #1202 (#796): interrupting a busy loop on the in-app kernel says the
    /// state was reset and offers Restart & Run All; a variable set before
    /// is gone.
    func testAnInterruptedLoopSaysTheStateWasReset() throws {
        try putInApp("reset.ipynb", cells: [
            codeCell("const moon = ['Io', 'moon'].join('-');"),
            codeCell("while (true) {}"),
            codeCell("moon"),
        ])
        try openOnThisMac("reset.ipynb")
        runSelected()
        waitForDisabled(interrupt, timeout: 30)
        runSelected()
        XCTAssertTrue(waitUntil(timeout: 30) { self.interrupt.isEnabled }, "The loop runs")
        RunLoop.current.run(until: Date().addingTimeInterval(2))
        key(".", .command)
        XCTAssertTrue(waitUntil(timeout: 30) { self.pageShows("Kernel state was reset by the interrupt") },
                      "The notice says the state was reset")
        let restartAll = app.webViews.buttons["Restart & Run All"].firstMatch
        XCTAssertTrue(restartAll.waitForExistence(timeout: 5), "The notice offers Restart & Run All")
        waitForDisabled(interrupt, timeout: 30)

        // The third cell, selected now: the variable is gone.
        runSelected()
        XCTAssertTrue(waitUntil(timeout: 30) {
            self.pageShows("moon is not defined") || self.pageShows("Can't find variable: moon")
        }, "moon is gone")

        // Restart & Run All, offered, runs every cell again, the loop
        // too, so the test leaves it there: changing the loop's cell by
        // keys isn't reliable here (a click selects a cell without its
        // editor).
    }

    // MARK: State across restart

    /// #1202 (#470): the in-app kernel keeps its state between cells;
    /// Restart Kernel starts it fresh; and quitting with the kernel running
    /// takes well under 5 seconds. (The Mac app has no ⌘R reload.)
    func testTheInAppKernelStartsFreshOnRestartAndQuitsQuickly() throws {
        let report = "console.log(['mark', typeof globalThis.mark === 'number' ? String(globalThis.mark + 1) : 'gone'].join(' '));"
        try putInApp("state.ipynb", cells: [
            codeCell("globalThis.mark = 41; console.log(['mark', 'set'].join(' '));"),
            codeCell(report),
        ])
        try openOnThisMac("state.ipynb")
        runSelected()
        XCTAssertTrue(waitUntil(timeout: 30) { self.pageShows("mark set") }, "The first cell runs")
        runSelected()
        XCTAssertTrue(waitUntil(timeout: 30) { self.pageShows("mark 42") }, "The second cell sees the first's state")

        runMenu("Restart Kernel")
        if app.sheets.buttons["Restart"].waitForExistence(timeout: 3) { app.sheets.buttons["Restart"].click() }
        XCTAssertTrue(waitUntil(timeout: 30) { self.chip.contains("Idle") }, "It restarts: \(chip)")
        try runCell(startingWith: "console.log(['mark', typeof")
        XCTAssertTrue(waitUntil(timeout: 30) { self.pageShows("mark gone") }, "Restart starts fresh")

        // Quit with the kernel running.
        let started = Date()
        key("q", .command)
        let dontSave = app.dialogs.buttons["Don’t Save"].firstMatch
        var quitAt = started
        if dontSave.waitForExistence(timeout: 2) { quitAt = Date(); dontSave.click() }
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), "The app quits")
        XCTAssertLessThan(Date().timeIntervalSince(quitAt), 5, "Quitting with the kernel running is quick")
    }

    /// #1202 (#557, ganymede-ui#562): the in-app kernel starts, runs and
    /// restarts on its own data store, and can't read the server's files:
    /// `/api/contents/` answers 403.
    func testTheInAppKernelCantReadTheServersFiles() throws {
        // Each run prints a new token, and "fresh" only on a kernel that
        // hasn't run the cell before, so the rerun after the restart can be
        // told from the first run's output.
        try putInApp("store.ipynb", cells: [
            codeCell("console.log(['contents', String((await fetch('/api/contents/')).status), "
                + "globalThis.seen ? 'warm' : 'fresh', Math.random().toString(36).slice(2, 10)].join(' ')); "
                + "globalThis.seen = true;"),
        ])
        try openOnThisMac("store.ipynb")
        /// The tokens of the output lines that read `contents 403 fresh <token>`.
        func freshTokens() -> Set<String> {
            var found = Set<String>()
            for node in textSnapshots("contents 403 fresh ", in: app.webViews.firstMatch) where node.elementType != .textView {
                for field in [node.label, node.title, node.value as? String ?? ""] {
                    guard let range = field.range(of: "contents 403 fresh ") else { continue }
                    let token = field[range.upperBound...].prefix { $0.isLetter || $0.isNumber }
                    if !token.isEmpty { found.insert(String(token)) }
                }
            }
            return found
        }
        runSelected()
        var first = Set<String>()
        XCTAssertTrue(waitUntil(timeout: 30) { first = freshTokens(); return !first.isEmpty },
                      "/api/contents/ answers 403")
        runMenu("Restart & Run All")
        if app.sheets.buttons["Restart"].waitForExistence(timeout: 3) { app.sheets.buttons["Restart"].click() }
        XCTAssertTrue(waitUntil(timeout: 30) { !freshTokens().subtracting(first).isEmpty },
                      "After Restart & Run All the cell runs again on a fresh kernel and still gets 403: \(freshTokens())")
    }
}
#endif
