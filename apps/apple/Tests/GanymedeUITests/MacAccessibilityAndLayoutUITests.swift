#if os(macOS)
import AppKit
import XCTest

/// #1205's Mac hand checks of what VoiceOver reads, the window's layout and
/// Zen mode (#399), as UI tests. XCUITest reads the same accessibility tree
/// VoiceOver speaks, so a check that VoiceOver "reads" a name, a value or a
/// table reads them here. The notebooks are on This Mac's own server, in a
/// folder the test writes through the test server, for the in-app kernel.
///
/// Cells log text joined at run time, so the source never holds the text
/// the test waits for.
@MainActor
final class MacAccessibilityAndLayoutUITests: MacMachineUITestCase {
    // MARK: Helpers

    /// This test's folder on the test server, as This Mac's root.
    private func thisMacFolder() throws -> URL {
        let root = try XCTUnwrap(remote.rootDir, "run-uitests.sh gives the server's root")
        return root.appendingPathComponent(folder, isDirectory: true)
    }

    /// Writes a notebook for the in-app TypeScript kernel in this test's
    /// folder, with `metadata` merged into its own.
    private func putInApp(_ path: String, cells: [[String: Any]], metadata: [String: Any] = [:]) throws {
        var notebook = notebookJSON(
            cells: cells, kernelName: "cdp-browser", kernelDisplayName: "TypeScript (cdp-kernel)")
        var meta = notebook["metadata"] as? [String: Any] ?? [:]
        meta.merge(metadata) { $1 }
        notebook["metadata"] = meta
        try put(inFolder(path), ["type": "notebook", "format": "json", "content": notebook])
    }

    /// Opens `name` (in this test's folder) on This Mac.
    private func openOnThisMac(_ name: String, keepState: Bool = false, windowSize: String = "1000x700") throws {
        launchApp(root: try thisMacFolder(), openPath: name, windowSize: windowSize, keepState: keepState)
        waitForNotebookOpen(timeout: 30)
        ensureForeground()
    }

    private func key(_ key: String, _ flags: XCUIElement.KeyModifierFlags = []) {
        ensureForeground()
        app.typeKey(key, modifierFlags: flags)
    }

    private func pageShows(_ text: String) -> Bool {
        hasText(text, in: app.webViews.firstMatch)
    }

    private func runAndWait(for text: String, timeout: TimeInterval = 40) {
        let run = element("run-button")
        waitForEnabled(run, timeout: 20)
        run.click()
        XCTAssertTrue(waitUntil(timeout: timeout) { self.pageShows(text) }, "The cell prints \(text)")
    }

    private func pause(_ seconds: TimeInterval) {
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
    }

    private func attachScreenshot(_ name: String) {
        let shot = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        shot.name = name
        shot.lifetime = .keepAlways
        add(shot)
    }

    // MARK: Folder rows

    /// #1205 (#399): a folder row in the Files sidebar reads its name and
    /// "Collapsed", then "Expanded" once toggled, and back. VoiceOver's
    /// hint (`accessibilityHint`) isn't among the attributes XCUITest
    /// reads, so the hint goes unchecked.
    func testAFolderRowSaysCollapsedOrExpanded() throws {
        try putFolder("Alpha")
        try putInApp("Alpha/inner.ipynb", cells: [markdownCell("Inner")])
        try putInApp("top.ipynb", cells: [markdownCell("Top")])
        try openOnThisMac("top.ipynb")
        setSidebarVisible(true)
        let filesTab = element("sidebar-tab-files")
        if filesTab.exists { filesTab.click() }
        let sidebar = waitFor(element("folder-sidebar"), timeout: 10)
        let alpha = sidebarRow("Alpha", in: sidebar)
        if !alpha.waitForExistence(timeout: 10) {
            let tree = XCTAttachment(string: sidebar.debugDescription)
            tree.name = "sidebar"
            tree.lifetime = .keepAlways
            add(tree)
        }
        waitFor(alpha, timeout: 1)
        let inner = sidebarRow("inner.ipynb", in: sidebar)

        XCTAssertEqual(alpha.value as? String, "Collapsed", "A closed folder reads Collapsed")
        alpha.click()
        waitFor(inner, timeout: 5)
        XCTAssertTrue(waitUntil(timeout: 5) { (alpha.value as? String) == "Expanded" },
                      "Open, it reads Expanded, not \(alpha.value ?? "nothing")")
        pause(0.8)
        alpha.click()
        waitForDisappear(inner, timeout: 5)
        XCTAssertTrue(waitUntil(timeout: 5) { (alpha.value as? String) == "Collapsed" },
                      "Closed again, it reads Collapsed, not \(alpha.value ?? "nothing")")
    }

    // MARK: Kernel popover

    /// #1205 (#399, #1229): the kernel popover's Interrupt, Restart and
    /// Kernel Log are buttons in the accessibility tree, and with the
    /// popover open, a cell finishing changes the chip's status while the
    /// popover stays where it was, on the chip.
    func testTheKernelPopoverHasItsButtonsAndStaysOnTheChip() throws {
        try putInApp("popover.ipynb", cells: [
            codeCell("await new Promise((r) => setTimeout(r, 8000)); console.log(['slow', 'done'].join('-'));"),
        ])
        try openOnThisMac("popover.ipynb")
        let chip = waitFor(element("kernel-chip"), timeout: 10)
        let run = element("run-button")
        waitForEnabled(run, timeout: 20)
        run.click()
        XCTAssertTrue(waitUntil(timeout: 20) { (chip.value as? String) == "Kernel busy" },
                      "The chip turns busy, not \(chip.value ?? "nothing")")
        chip.click()
        let popover = waitFor(element("kernel-popover"), timeout: 5)
        let interrupt = element("kernel-popover-interrupt")
        let restart = element("kernel-popover-restart")
        let log = element("kernel-log-button")
        XCTAssertEqual(interrupt.label, "Interrupt", "Interrupt is a button VoiceOver can reach")
        XCTAssertTrue(interrupt.isEnabled, "Interrupt is on while the cell runs")
        XCTAssertEqual(restart.label, "Restart", "Restart is a button VoiceOver can reach")
        XCTAssertEqual(log.label, "Kernel Log", "Kernel Log is a button VoiceOver can reach")
        XCTAssertEqual(popover.buttons.count, 3, "The popover has its three buttons")

        let before = popover.frame
        let chipFrame = chip.frame
        XCTAssertTrue(before.minX <= chipFrame.midX && chipFrame.midX <= before.maxX,
                      "The popover spans the chip's middle: \(before) and \(chipFrame)")
        XCTAssertGreaterThanOrEqual(before.minY, chipFrame.maxY,
                                    "The popover hangs under the chip: \(before) and \(chipFrame)")
        XCTAssertTrue(waitUntil(timeout: 20) { (chip.value as? String) == "Kernel idle" },
                      "The cell finishes with the popover open")
        XCTAssertTrue(popover.exists, "The popover stays open")
        let after = popover.frame
        XCTAssertEqual(after.minX, before.minX, accuracy: 1, "The popover doesn't move sideways: \(before) → \(after)")
        XCTAssertEqual(after.minY, before.minY, accuracy: 1, "The popover doesn't move up or down: \(before) → \(after)")
        XCTAssertTrue(after.minX <= chip.frame.midX && chip.frame.midX <= after.maxX,
                      "The popover is still on the chip: \(after) and \(chip.frame)")
        app.typeKey(.escape, modifierFlags: [])
    }

    // MARK: Device mark

    /// #1205 (#399, #648): the in-app TypeScript kernel is marked as one
    /// that offers the device API in the kernel popover's picker and in
    /// Kernel › Change Kernel. The menu bar's item shows "◆", and its
    /// accessibility label should say "offers the device API": on the
    /// m4mini (macOS 27) the menu item has no label, so VoiceOver reads the
    /// title's "◆" ("black diamond"). That step is an expected failure.
    func testTheInAppKernelIsMarkedInBothPickers() throws {
        try putInApp("mark.ipynb", cells: [markdownCell("Mark")])
        try openOnThisMac("mark.ipynb")
        let chip = waitFor(element("kernel-chip"), timeout: 10)
        chip.click()
        let popover = waitFor(element("kernel-popover"), timeout: 5)
        let picker = try XCTUnwrap(popover.popUpButtons.allElementsBoundByIndex.last, "The popover's Kernel picker")
        picker.click()
        let inApp = picker.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'TypeScript (cdp-kernel, in app)'")).firstMatch
        waitFor(inApp, timeout: 5)
        attachScreenshot("kernel picker")
        XCTAssertEqual(inApp.title, "TypeScript (cdp-kernel, in app), offers the device API",
                       "The popover's picker reads that the in-app kernel offers the device API")
        let node = picker.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'TypeScript (cdp-kernel, node)'")).firstMatch
        XCTAssertFalse(node.title.contains("device"), "A kernel without it isn't marked: \(node.title)")
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
        waitForDisappear(popover, timeout: 5)

        let kernelMenu = app.menuBars.menuBarItems["Kernel"]
        kernelMenu.click()
        let change = kernelMenu.menuItems["Change Kernel"].firstMatch
        waitFor(change, timeout: 5)
        change.hover()
        let item = change.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'TypeScript (cdp-kernel, in app)'")).firstMatch
        waitFor(item, timeout: 5)
        XCTAssertEqual(item.title, "TypeScript (cdp-kernel, in app) ◆", "Change Kernel shows ◆ on the in-app kernel")
        let nodeItem = change.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'TypeScript (cdp-kernel, node)'")).firstMatch
        XCTAssertFalse(nodeItem.title.contains("◆"), "A kernel without it has no ◆: \(nodeItem.title)")
        for one in change.menuItems.allElementsBoundByIndex {
            print("PROBE title=[\(one.title)] label=[\(one.label)] value=[\(String(describing: one.value))] id=[\(one.identifier)]")
        }
        print("PROBE tree \(change.debugDescription)")
        let label = item.label
        XCTExpectFailure("#1494: Change Kernel's menu item has no accessibility label") {
            XCTAssertEqual(label, "TypeScript (cdp-kernel, in app), offers the device API",
                           "VoiceOver reads that it offers the device API, not \"\(label)\"")
        }
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
    }

    // MARK: Variables

    /// #1205 (#399, #1202): the Variables inspector's `ƒ` button reads
    /// "Show functions" (with the hidden count) and "Hidden"; pressed, the
    /// function shows and it reads "Show functions" and "Shown".
    func testTheFunctionsToggleReadsShowFunctions() throws {
        try putInApp("functions.ipynb", cells: [
            codeCell("function twice(x: number) { return x * 2; }\nconst n = 3;\nconsole.log(['vars', 'set'].join('-'));"),
        ])
        try openOnThisMac("functions.ipynb")
        runAndWait(for: "vars-set")
        key("0", [.command, .option])
        let inspector = waitFor(element("inspector-panel"), timeout: 10)
        let variables = inspector.radioButtons["Variables"]
        if variables.exists, (variables.value as? Int) != 1 { variables.click() }
        let toggle = inspector.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Show functions'")).firstMatch
        waitFor(toggle, timeout: 15)
        let list = element("variables-inspector")
        XCTAssertTrue(waitUntil(timeout: 15) { self.hasText("n", in: list) }, "The variable n lists")
        XCTAssertEqual(toggle.label, "Show functions (1 hidden)", "It reads Show functions and the hidden count")
        XCTAssertEqual(toggle.value as? String, "Hidden", "It reads Hidden")
        XCTAssertFalse(hasText("twice", in: list), "The function is hidden")

        toggle.click()
        XCTAssertTrue(waitUntil(timeout: 10) { self.hasText("twice", in: list) }, "The function shows")
        XCTAssertTrue(waitUntil(timeout: 5) { (toggle.value as? String) == "Shown" },
                      "It reads Shown, not \(toggle.value ?? "nothing")")
        XCTAssertEqual(toggle.label, "Show functions", "It reads Show functions")
    }

    // MARK: Journal

    /// #1205 (#399, #798, PR #804): a wide Markdown table in a journal,
    /// which the journal lets scroll with `display: block`, is still a
    /// table to VoiceOver: a table, its rows and its cells.
    func testAWideJournalTableIsStillATable() throws {
        let columns = (1...12).map { "Column \($0) heading" }
        let header = "| " + columns.joined(separator: " | ") + " |"
        let rule = "|" + String(repeating: "---|", count: columns.count)
        let rows = (1...3).map { r in "| " + (1...12).map { "r\(r)c\($0) value" }.joined(separator: " | ") + " |" }
        try putInApp("journal.ipynb", cells: [markdownCell(([header, rule] + rows).joined(separator: "\n"))],
                     metadata: ["ganymede": ["journal": true]])
        try openOnThisMac("journal.ipynb")
        let web = app.webViews.firstMatch
        XCTAssertTrue(waitUntil(timeout: 20) { self.hasText("r2c5 value", in: web) }, "The journal shows the table")
        let table = web.tables.firstMatch
        XCTAssertTrue(table.exists, "The table is a table")
        XCTAssertGreaterThan(table.frame.width, 0)
        XCTAssertEqual(table.tableRows.count, 4, "A header row and three rows")
        let firstRow = table.tableRows.element(boundBy: 0)
        XCTAssertEqual(firstRow.cells.count, 12, "Twelve cells in a row")
        let cell = table.tableRows.element(boundBy: 2).cells.element(boundBy: 4)
        XCTAssertTrue(hasText("r2c5 value", in: cell), "Row 2, column 5 is its own cell")
    }

    // MARK: Layout

    /// #1205 (#399, #245): with two tabs and the inspector open in a small
    /// window, the sidebar, the tab strip, the notebook and
    /// the inspector stay inside the window and don't overlap.
    func testTwoTabsInASmallWindowNothingOverlaps() throws {
        try putInApp("first.ipynb", cells: [markdownCell("First")])
        try putInApp("second.ipynb", cells: [markdownCell("Second")])
        // Dragging the window's corner doesn't resize it under XCUITest
        // here (the frame stays put), so the window opens small instead:
        // 800 × 540, near the 720 × 480 the window allows.
        try openOnThisMac("first.ipynb", windowSize: "800x540")
        setSidebarVisible(true)
        key("0", [.command, .option])
        waitFor(element("inspector-panel"), timeout: 10)
        key("t", .command)
        XCTAssertTrue(waitUntil(timeout: 10) { self.elements("workspace-tab").count == 2 }, "⌘T opens a second tab")
        // The new tab opens the second notebook from the sidebar.
        let filesTab = element("sidebar-tab-files")
        if filesTab.exists { filesTab.click() }
        waitFor(sidebarRow("second.ipynb", in: element("folder-sidebar")), timeout: 10).click()
        XCTAssertTrue(waitUntil(timeout: 20) { self.pageShows("Second") }, "The second tab shows the second notebook")
        waitFor(element("inspector-panel"), timeout: 10)

        let window = app.windows.firstMatch
        XCTAssertTrue(waitUntil(timeout: 5) { window.frame.width <= 801 && window.frame.height <= 541 },
                      "The window is the small size it opened at: \(window.frame)")
        pause(1)

        let frame = window.frame
        let parts: [(String, XCUIElement)] = [
            ("sidebar", element("folder-sidebar")),
            ("tab strip", element("workspace-tab-strip")),
            ("notebook", app.webViews.firstMatch),
            ("inspector", element("inspector-panel")),
        ]
        var frames: [(String, CGRect)] = []
        for (name, part) in parts {
            XCTAssertTrue(part.exists, "The \(name) shows")
            let f = part.frame
            XCTAssertTrue(frame.insetBy(dx: -1, dy: -1).contains(f), "The \(name) is inside the window: \(f) in \(frame)")
            XCTAssertGreaterThan(f.width, 40, "The \(name) isn't squeezed to nothing: \(f)")
            frames.append((name, f))
        }
        // The tab strip sits over the notebook; the sidebar and inspector
        // sit beside both.
        let pairs = [("sidebar", "notebook"), ("sidebar", "tab strip"), ("sidebar", "inspector"),
                     ("notebook", "inspector"), ("tab strip", "notebook")]
        for (a, b) in pairs {
            guard let fa = frames.first(where: { $0.0 == a })?.1, let fb = frames.first(where: { $0.0 == b })?.1 else { continue }
            let overlap = fa.intersection(fb)
            XCTAssertTrue(overlap.isNull || overlap.width < 2 || overlap.height < 2,
                          "The \(a) and the \(b) don't overlap: \(fa), \(fb)")
        }
        for tab in elements("workspace-tab").allElementsBoundByIndex {
            XCTAssertTrue(frame.contains(tab.frame), "Each tab is inside the window: \(tab.frame)")
        }
    }

    // MARK: Zen mode

    /// #1205 (#399, #1173): in full screen, ⌃⌘Z hides the sidebar, the
    /// inspector, the toolbar and the status bar and brings them back.
    func testZenModeInFullScreen() throws {
        try putInApp("zen.ipynb", cells: [markdownCell("Zen")])
        try openOnThisMac("zen.ipynb")
        setSidebarVisible(true)
        let sidebar = element("navigator-sidebar")
        let inspector = element("inspector-panel")
        let statusBar = element("status-bar")
        key("0", [.command, .option])
        waitFor(inspector, timeout: 10)
        waitFor(statusBar, timeout: 10)
        waitFor(sidebar, timeout: 10)

        app.menuBars.menuBarItems["View"].click()
        let fullScreen = app.menuBars.menuItems.matching(identifier: "toggleFullScreen:").firstMatch
        waitFor(fullScreen, timeout: 5).click()
        let window = app.windows.firstMatch
        let screen = try XCTUnwrap(NSScreenFrame.main)
        XCTAssertTrue(waitUntil(timeout: 10) { window.frame.width >= screen.width - 1 }, "The window goes full screen")
        pause(1.5)

        key("z", [.control, .command])
        waitForDisappear(sidebar, timeout: 10)
        waitForDisappear(inspector, timeout: 10)
        waitForDisappear(statusBar, timeout: 10)
        XCTAssertFalse(element("kernel-chip").isHittable, "The toolbar is hidden")

        key("z", [.control, .command])
        waitFor(sidebar, timeout: 10)
        waitFor(inspector, timeout: 10)
        waitFor(statusBar, timeout: 10)

        // Out of full screen before the test ends: ending the app in full
        // screen leaves its Space going away under the next test's launch,
        // which took the test runner down once in three runs on the m4mini.
        // In full screen the menu bar is hidden: on the hosted macOS 26
        // runner XCUITest can't open View from it, and ⌃⌘F doesn't leave
        // full screen there. Hovering at the top of the screen shows it.
        window.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0)).hover()
        pause(1.5)
        app.menuBars.menuBarItems["View"].click()
        waitFor(app.menuBars.menuItems.matching(identifier: "toggleFullScreen:").firstMatch, timeout: 5).click()
        XCTAssertTrue(waitUntil(timeout: 10) { window.frame.width < screen.width - 1 }, "The window leaves full screen")
        pause(1.5)

        // Quit and relaunch isn't checked here: UI-test launches turn
        // window restoration off (`-ApplePersistenceIgnoreState YES`), so
        // the window would come back out of Zen mode on any build. The
        // panel isn't checked either. Both stay by-hand lines on #1205.
    }
}

/// The main screen's frame, read from the test runner.
private enum NSScreenFrame {
    @MainActor static var main: CGRect? { NSScreen.main?.frame }
}
#endif
