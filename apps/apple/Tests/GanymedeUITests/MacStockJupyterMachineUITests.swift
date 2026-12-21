#if os(macOS)
import XCTest

/// #1199's Mac lines on a machine that is a stock `jupyter server`, not
/// Ganymede: its badge and note in Settings › Remotes, its Server
/// Capabilities, its Journals tab and its kernels' memory.
@MainActor
final class MacStockJupyterMachineUITests: MacMachineUITestCase {
    private var machine: String { Self.machineName }
    /// Window › `item`: the previous or next tab.
    private func selectTab(_ item: String) {
        openMenu("Window")
        let entry = menuItem("Window", item)
        waitFor(entry, timeout: 5)
        entry.click()
    }

    private func runNextCell() {
        let run = element("run-button")
        waitForEnabled(run, timeout: 20)
        run.click()
    }

    // MARK: A stock jupyter server

    /// The texts in Settings › Remotes with `identifier`, in order.
    private func values(_ settings: XCUIElement, _ identifier: String) -> [String] {
        settings.staticTexts.matching(identifier: identifier).allElementsBoundByIndex.compactMap { $0.value as? String }
    }

    /// Opens Edit for the remote at `index` in Settings › Remotes.
    private func editRemote(_ index: Int, in settings: XCUIElement) -> XCUIElement {
        settings.buttons.matching(NSPredicate(format: "label == 'Edit'")).element(boundBy: index).click()
        let sheet = settings.sheets.firstMatch
        waitFor(sheet, timeout: 10)
        return sheet
    }

    private func capability(_ id: String, in sheet: XCUIElement) -> String? {
        let row = sheet.staticTexts.matching(identifier: "remote-capability-\(id)").firstMatch
        return row.waitForExistence(timeout: 15) ? row.value as? String : nil
    }

    /// #1199: with a `ganymede serve` remote and a stock `jupyter server`
    /// one, Settings › Remotes badges them "Ganymede" (no note) and
    /// "Jupyter Server" with the note on what it lacks; Edit Remote ›
    /// Server Capabilities lists Server, Live editing, Journals and Kernel
    /// usage for each, Check Again probes again, and a changed URL drops the
    /// old answer.
    func testSettingsBadgesAndChecksAStockJupyterRemote() throws {
        let stock = try otherServer("STOCK_JUPYTER")
        launchWithMachine()
        let settings = openSettings("Remotes")
        addRemote(in: settings, name: "Stock Lab", url: stock.url, token: stock.token)
        XCTAssertTrue(waitUntil(timeout: 20) {
            self.values(settings, "remote-server-kind-badge") == ["Ganymede", "Jupyter Server"]
        }, "The rows are badged Ganymede and Jupyter Server: \(values(settings, "remote-server-kind-badge"))")
        XCTAssertEqual(
            values(settings, "remote-capability-note"),
            ["Live editing and journals aren’t available; notebooks save directly."],
            "Only the stock server's row has a note")

        var sheet = editRemote(0, in: settings)
        XCTAssertEqual(sheet.staticTexts["remote-editor-server-kind"].firstMatch.value as? String, "Ganymede")
        XCTAssertEqual(capability("collaboration", in: sheet), "Available")
        XCTAssertEqual(capability("journals", in: sheet), "Available")
        XCTAssertNotNil(capability("resourceUsage", in: sheet), "Kernel usage is listed")
        sheet.buttons["Cancel"].firstMatch.click()
        waitForDisappear(sheet, timeout: 5)

        sheet = editRemote(1, in: settings)
        XCTAssertEqual(sheet.staticTexts["remote-editor-server-kind"].firstMatch.value as? String, "Jupyter Server")
        XCTAssertEqual(capability("collaboration", in: sheet), "Not available")
        XCTAssertEqual(capability("journals", in: sheet), "Not available")
        XCTAssertEqual(capability("resourceUsage", in: sheet), "Not available")
        let check = sheet.buttons["remote-check-server-button"].firstMatch
        waitFor(check, timeout: 5)
        XCTAssertEqual(check.label, "Check Again")
        check.click()
        XCTAssertTrue(waitUntil(timeout: 15) {
            self.capability("journals", in: sheet) == "Not available" && check.isEnabled
        }, "Check Again probes again, with the same answer")

        let address = sheet.textFields.element(boundBy: 1)
        address.click()
        app.typeKey(.rightArrow, modifierFlags: .command)
        app.typeText("x")
        XCTAssertTrue(waitUntil(timeout: 10) {
            !sheet.staticTexts.matching(identifier: "remote-capability-journals").firstMatch.exists
        }, "A changed URL drops the old server's capabilities")
        sheet.buttons["Cancel"].firstMatch.click()
        waitForDisappear(sheet, timeout: 5)
    }

    /// #1199: the stock server's window: its Journals tab (⌥⌘6) says
    /// "Journals aren't available on this server." with no error, and a
    /// running kernel there shows no memory in the status bar, where the
    /// Ganymede machine's does. Switching between
    /// a Ganymede tab and the stock server's tab in one window with Journals
    /// open shows each place's own.
    func testAStockJupyterMachineHasNoJournalsOrKernelMemory() throws {
        let stock = try otherServer("STOCK_JUPYTER")
        let notebook = "\(folder)-stock.ipynb"
        try put(notebook, ["type": "notebook", "format": "json",
                           "content": notebookJSON(cells: [codeCell("console.log(['stock', 'ran'].join('-'));")])],
                server: stock)
        defer { _ = try? request("DELETE", notebook, server: stock) }
        try putNotebook("ganymede.ipynb", cells: [codeCell("console.log(['ganymede', 'ran'].join('-'));")])

        launchWithMachine()
        let settings = openSettings("Remotes")
        addRemote(in: settings, name: "Stock Lab", url: stock.url, token: stock.token)
        settings.buttons[XCUIIdentifierCloseWindow].firstMatch.click()
        waitForDisappear(settings, timeout: 5)

        // The Ganymede machine's kernel shows its memory.
        openMachineWindow()
        expandFolder(showing: "ganymede.ipynb")
        sidebarRow("ganymede.ipynb", in: element("folder-sidebar")).click()
        waitForNotebookOpen(timeout: 25)
        runNextCell()
        waitForTextInWebView("ganymede-ran", timeout: 30)
        XCTAssertTrue(element("status-bar-memory").waitForExistence(timeout: 20),
                      "A Ganymede machine's kernel shows its memory in the status bar")

        // A tab on the stock server, in the same window.
        app.typeKey("t", modifierFlags: .command)
        ensureForeground()
        placeMenu.click()
        let choice = placeMenu.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'Stock Lab'")).firstMatch
        waitFor(choice, timeout: 10)
        choice.click()
        XCTAssertTrue(waitUntil(timeout: 20) { self.placeText.contains("Stock Lab") })
        let row = sidebarRow(notebook, in: element("folder-sidebar"))
        waitFor(row, timeout: 20)
        row.click()
        waitForNotebookOpen(timeout: 25)
        runNextCell()
        waitForTextInWebView("stock-ran", timeout: 40)
        RunLoop.current.run(until: Date().addingTimeInterval(8))
        XCTAssertFalse(element("status-bar-memory").exists, "The stock server's kernel shows no memory")

        app.typeKey("6", modifierFlags: [.command, .option])
        let navigator = element("journals-navigator")
        waitFor(navigator, timeout: 10)
        let unavailable = "Journals aren’t available on this server."
        XCTAssertTrue(waitUntil(timeout: 15) { self.hasText(unavailable) }, "The stock server's Journals say \"\(unavailable)\"")
        XCTAssertFalse(hasText("Couldn’t list journals"), "No error on the stock server")

        // Back to the Ganymede tab, Journals still open: its own list.
        selectTab("Select Previous Tab")
        XCTAssertTrue(waitUntil(timeout: 15) { self.placeText.contains(self.machine) },
                      "The Ganymede tab is in front: \(placeText)")
        XCTAssertTrue(waitUntil(timeout: 15) { !self.hasText(unavailable) }, "The Ganymede tab's Journals don't say unavailable")
        XCTAssertFalse(hasText("Couldn’t list journals"))
        selectTab("Select Next Tab")
        XCTAssertTrue(waitUntil(timeout: 15) { self.placeText.contains("Stock Lab") })
        XCTAssertTrue(waitUntil(timeout: 15) { self.hasText(unavailable) }, "The stock tab's Journals say unavailable again")
    }
}
#endif
