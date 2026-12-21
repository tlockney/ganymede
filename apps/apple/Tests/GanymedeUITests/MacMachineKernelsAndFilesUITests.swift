#if os(macOS)
import XCTest

/// #1199's Mac lines on a machine's notebooks and files, and on where
/// kernels run (#399, #832, #842, #868): who an edit is credited to, the
/// line that says a remote kernels run on isn't answering, a machine's
/// text and data files in the editor, and Notebook Access on a machine.
@MainActor
final class MacMachineKernelsAndFilesUITests: MacMachineUITestCase {
    private var machine: String { Self.machineName }

    // MARK: Helpers

    /// Types `text` at the end of the open notebook's first cell, as a
    /// person does, and gives the room a moment to carry it.
    private func personTypes(_ text: String) {
        let cell = selectedWebView().textViews.firstMatch
        waitFor(cell, timeout: 20)
        cell.click()
        app.typeKey(.downArrow, modifierFlags: .command)
        app.typeText(text)
        RunLoop.current.run(until: Date().addingTimeInterval(3))
    }

    /// What `notebook_read` with `since` says others changed since `mark`,
    /// and the next mark.
    private func changes(_ session: String, _ path: String, since mark: String) throws -> (text: String, mark: String) {
        let text = toolText(try agentTool(session, "notebook_read", ["path": path, "since": mark]))
        return (text, Self.mark(in: text))
    }

    private static func mark(in read: String) -> String {
        read.components(separatedBy: "@@read ").last?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    /// A switch in `container` on the row of `label`: SwiftUI's switches
    /// carry no label of their own, so it is the one beside the label.
    private func switchBeside(_ label: String, in container: XCUIElement) -> XCUIElement {
        let text = container.staticTexts.matching(NSPredicate(format: "value BEGINSWITH %@", label)).firstMatch
        waitFor(text, timeout: 10)
        let row = text.frame.midY
        let switches = container.switches.allElementsBoundByIndex
        return switches.min { abs($0.frame.midY - row) < abs($1.frame.midY - row) } ?? container.switches.firstMatch
    }

    /// Turns "Show my name in this machine's notebooks" on or off for the
    /// machine in Settings › Remotes, and saves.
    private func setShowsMyName(_ on: Bool) {
        let settings = openSettings("Remotes")
        settings.buttons.matching(NSPredicate(format: "label == 'Edit'")).firstMatch.click()
        let sheet = settings.sheets.firstMatch
        waitFor(sheet, timeout: 10)
        let toggle = switchBeside("Show my name", in: sheet)
        if (toggle.value as? Int == 1) != on { toggle.click() }
        XCTAssertEqual(toggle.value as? Int, on ? 1 : 0, "The switch is \(on ? "on" : "off") before saving")
        sheet.buttons["Save"].firstMatch.click()
        waitForDisappear(sheet, timeout: 10)
        settings.buttons[XCUIIdentifierCloseWindow].firstMatch.click()
        waitForDisappear(settings, timeout: 5)
    }

    /// The Kernels pane's "Run kernels on" picker, set to `choice`.
    private func runKernels(on choice: String, in settings: XCUIElement) {
        let picker = settings.popUpButtons.firstMatch
        waitFor(picker, timeout: 10)
        picker.click()
        let item = picker.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", choice)).firstMatch
        waitFor(item, timeout: 5)
        item.click()
    }

    /// The texts in `container` that start with `prefix`.
    private func texts(_ container: XCUIElement, beginningWith prefix: String) -> XCUIElementQuery {
        container.staticTexts.matching(NSPredicate(format: "value BEGINSWITH %@", prefix))
    }

    /// The titles of Kernel › Change Kernel's items, each with whether it
    /// is enabled.
    private func changeKernelItems() -> [(title: String, enabled: Bool)] {
        openMenu("Kernel")
        let change = menuItem("Kernel", "Change Kernel")
        waitFor(change, timeout: 5)
        change.hover()
        let items = change.menuItems
        _ = items.firstMatch.waitForExistence(timeout: 3)
        let found = items.allElementsBoundByIndex.map { ($0.title, $0.isEnabled) }
        closeMenus()
        return found
    }

    // MARK: Who an edit is credited to

    /// #1199 (#399, #842): an edit made in a machine's notebook from the
    /// Mac is credited to the Mac account's name, as an agent there reads
    /// it (`notebook_read` with `since`). With "Show my name in this
    /// machine's notebooks" off, the window reloads and a new edit is "a
    /// person"'s; turned on again, edits carry the name again.
    func testAMachineEditCarriesThePersonsNameUnlessItsRemoteSaysNo() throws {
        let name = NSFullUserName()
        try XCTSkipIf(name.isEmpty, "This Mac's account has no full name to show")
        try putNotebook("edits.ipynb", cells: [codeCell("let a = 1;")])
        let path = inFolder("edits.ipynb")
        let session = try agentSession("name-checker")
        var mark = Self.mark(in: toolText(try agentTool(session, "notebook_read", ["path": path])))
        XCTAssertFalse(mark.isEmpty, "The agent's first read gives a mark")

        launchWithMachine()
        openMachineWindow()
        expandFolder(showing: "edits.ipynb")
        sidebarRow("edits.ipynb", in: element("folder-sidebar")).click()
        waitForNotebookOpen(timeout: 25)

        personTypes(" // first")
        var read = try changes(session, path, since: mark)
        XCTAssertTrue(read.text.contains("\"by\":\"\(name)\""), "The edit is credited to \(name): \(read.text)")
        mark = read.mark

        setShowsMyName(false)
        waitForNotebookOpen(timeout: 25)
        personTypes(" // second")
        read = try changes(session, path, since: mark)
        XCTAssertTrue(read.text.contains("\"by\":\"a person\""), "With the name off, the edit is a person's: \(read.text)")
        XCTAssertFalse(read.text.contains(name), "With the name off, the name goes nowhere: \(read.text)")
        mark = read.mark

        setShowsMyName(true)
        waitForNotebookOpen(timeout: 25)
        personTypes(" // third")
        read = try changes(session, path, since: mark)
        XCTAssertTrue(read.text.contains("\"by\":\"\(name)\""), "With the name on again, the edit is \(name)'s: \(read.text)")
    }

    // MARK: Where kernels run

    /// #1199 (#399, #832): Settings › Kernels › Where Kernels Run set to a
    /// remote that's down says "<remote> isn't answering: …" under the
    /// picker and in Installed, and the Kernel menu's Change Kernel ends
    /// with one dimmed line saying so. Once the remote answers, the line
    /// goes within about 15 s, Installed marks the remote's kernels
    /// "<kernel> · <remote>" and leaves this Mac's unmarked, and Change
    /// Kernel lists both. Switching to This Mac while the remote is down
    /// takes the line away at once, with nothing left of the remote.
    func testWhereKernelsRunSaysWhenItsRemoteIsntAnswering() throws {
        try putNotebook("local.ipynb", cells: [codeCell("1 + 1")])
        launchWithMachine(openPath: "local.ipynb", root: try folderOnThisMac())
        waitForNotebookOpen(timeout: 30)
        let notAnswering = "\(machine) isn’t answering: "
        let marked = NSPredicate(format: "value ENDSWITH %@", " · \(machine)")

        try controlServer("stop")
        var settings = openSettings("Kernels")
        runKernels(on: machine, in: settings)
        XCTAssertTrue(
            waitUntil(timeout: 45) { self.texts(settings, beginningWith: notAnswering).count >= 2 },
            "The not-answering line shows under the picker and in Installed")

        // This Mac again, while the remote is still down: the line goes at
        // once, and nothing of the remote stays.
        runKernels(on: "This Mac", in: settings)
        XCTAssertTrue(
            waitUntil(timeout: 2) { self.texts(settings, beginningWith: notAnswering).count == 0 },
            "Switching to This Mac takes the line away at once")
        RunLoop.current.run(until: Date().addingTimeInterval(5))
        XCTAssertEqual(texts(settings, beginningWith: machine).count, 0, "No line stays from the remote")
        XCTAssertEqual(settings.staticTexts.matching(marked).count, 0, "No kernel is marked as the remote's")

        runKernels(on: machine, in: settings)
        XCTAssertTrue(
            waitUntil(timeout: 45) { self.texts(settings, beginningWith: notAnswering).count >= 2 },
            "Back on the remote, still down, the line shows again")
        settings.buttons[XCUIIdentifierCloseWindow].firstMatch.click()
        waitForDisappear(settings, timeout: 5)
        var items: [(title: String, enabled: Bool)] = []
        XCTAssertTrue(waitUntil(timeout: 30) {
            items = self.changeKernelItems()
            return items.last?.title.hasPrefix(notAnswering) == true
        }, "Change Kernel ends with the not-answering line: \(items.map(\.title))")
        XCTAssertEqual(items.last?.enabled, false, "The not-answering line is dimmed")
        XCTAssertEqual(items.filter { $0.title.hasPrefix(notAnswering) }.count, 1, "One not-answering line")

        try controlServer("start")
        settings = openSettings("Kernels")
        // The picker's line goes by itself (it asks every 15 s); Installed
        // lists again on Refresh.
        XCTAssertTrue(
            waitUntil(timeout: 45, pollInterval: 3) {
                settings.buttons["Refresh"].firstMatch.click()
                return self.texts(settings, beginningWith: notAnswering).count == 0
            },
            "Once the remote answers, its line goes")
        XCTAssertTrue(waitUntil(timeout: 20, pollInterval: 2) {
            if settings.staticTexts.matching(marked).count == 0 { settings.buttons["Refresh"].firstMatch.click() }
            return settings.staticTexts.matching(marked).count > 0
        }, "Installed marks the remote's kernels \"<kernel> · \(machine)\"")
        XCTAssertTrue(
            settings.staticTexts.matching(NSPredicate(format: "value == 'Python (Pyodide, in app)'")).firstMatch.exists,
            "This Mac's in-app kernel is listed with no mark")
        settings.buttons[XCUIIdentifierCloseWindow].firstMatch.click()
        waitForDisappear(settings, timeout: 5)
        XCTAssertTrue(waitUntil(timeout: 40, pollInterval: 2) {
            items = self.changeKernelItems()
            return items.contains { $0.title.hasSuffix(" · \(self.machine)") }
                && !items.contains { $0.title.hasPrefix(notAnswering) }
        }, "Change Kernel lists the remote's kernels and no not-answering line: \(items.map(\.title))")
        XCTAssertTrue(items.contains { !$0.title.contains(" · ") }, "and this Mac's, unmarked: \(items.map(\.title))")
    }

    /// #1199 (#399, #832, #740): a machine's window whose machine runs its
    /// kernels on a remote that isn't answering says "<machine> runs
    /// kernels on <remote>, which isn't answering", in the kernel popover
    /// and at the end of Kernel › Change Kernel, dimmed.
    func testAMachineWhoseKernelsRunOnADownRemoteSaysSo() throws {
        let gateway = try otherServer("GATEWAY_MACHINE")
        let notebook = "\(folder)-gateway.ipynb"
        try put(notebook, ["type": "notebook", "format": "json", "content": notebookJSON(cells: [codeCell("1")])],
                server: gateway)
        defer { _ = try? request("DELETE", notebook, server: gateway) }

        launchWithMachine()
        let settings = openSettings("Remotes")
        addRemote(in: settings, name: "Gateway Box", url: gateway.url, token: gateway.token)
        settings.buttons[XCUIIdentifierCloseWindow].firstMatch.click()
        waitForDisappear(settings, timeout: 5)

        ensureForeground()
        placeMenu.click()
        let choice = placeMenu.menuItems.matching(NSPredicate(format: "title BEGINSWITH 'Gateway Box'")).firstMatch
        waitFor(choice, timeout: 10)
        choice.click()
        XCTAssertTrue(waitUntil(timeout: 20) { self.placeText.contains("Gateway Box") })
        let row = sidebarRow(notebook, in: element("folder-sidebar"))
        waitFor(row, timeout: 20)
        row.click()
        // No kernel starts there, so Run stays dimmed: the kernel chip is
        // what shows the notebook is open.

        let line = "Gateway Box runs kernels on 127.0.0.1, which isn’t answering"
        let chip = element("kernel-chip")
        waitFor(chip, timeout: 20)
        var shown = false
        XCTAssertTrue(waitUntil(timeout: 40, pollInterval: 2) {
            chip.click()
            let popover = self.element("kernel-popover")
            guard popover.waitForExistence(timeout: 5) else { return false }
            shown = popover.staticTexts.matching(NSPredicate(format: "value == %@", line)).firstMatch.exists
            self.app.typeKey(.escape, modifierFlags: [])
            self.waitForDisappear(popover, timeout: 5)
            return shown
        }, "The kernel popover says \"\(line)\"")
        let items = changeKernelItems()
        XCTAssertEqual(items.last?.title, line, "Change Kernel ends with the line: \(items.map(\.title))")
        XCTAssertEqual(items.last?.enabled, false, "The line is dimmed")
    }

    // MARK: A machine's files in the editor

    /// #1199 (#399): in a machine's window, a text file opened from the
    /// sidebar opens in the editor, titled "notes.md · <machine>", and
    /// saving writes the machine's file; a data file's page offers "Open as
    /// Text", which opens the machine's file in the editor.
    func testAMachinesTextAndDataFilesOpenInTheEditor() throws {
        try putText("notes.md", "# Notes\nfirst line\n")
        try putText("data.csv", "a,b\n1,2\n")
        launchWithMachine()
        openMachineWindow()

        expandFolder(showing: "notes.md")
        sidebarRow("notes.md", in: element("folder-sidebar")).click()
        let editor = element("editor-text-view")
        waitFor(editor, timeout: 20)
        XCTAssertTrue(waitUntil(timeout: 10) { (editor.value as? String)?.contains("first line") == true },
                      "The editor shows the machine's file")
        XCTAssertTrue(waitUntil(timeout: 5) { self.app.windows.firstMatch.title == "notes.md · \(self.machine)" },
                      "The window is titled for the file and the machine: \(app.windows.firstMatch.title)")
        editor.click()
        app.typeKey(.downArrow, modifierFlags: .command)
        app.typeText("saved from the Mac\n")
        app.typeKey("s", modifierFlags: .command)
        XCTAssertTrue(waitUntil(timeout: 10) { self.text(self.inFolder("notes.md"))?.contains("saved from the Mac") == true },
                      "Saving writes the machine's file: \(text(inFolder("notes.md")) ?? "nil")")

        sidebarRow("data.csv", in: element("folder-sidebar")).click()
        let openAsText = app.webViews.buttons["Open as Text"].firstMatch
        waitFor(openAsText, timeout: 25)
        openAsText.click()
        XCTAssertTrue(waitUntil(timeout: 20) {
            self.elements("editor-text-view").allElementsBoundByIndex.contains {
                ($0.value as? String)?.hasPrefix("a,b") == true
            }
        }, "Open as Text opens the machine's data file in the editor")
        XCTAssertTrue(waitUntil(timeout: 5) { self.app.windows.firstMatch.title == "data.csv · \(self.machine)" },
                      "The editor is the machine's: \(app.windows.firstMatch.title)")
    }

    // MARK: Notebook Access

    /// #1199 (#868, ganymede#973): Notebook Access in a machine's window
    /// opens the machine's sheet for the machine's notebook, and saving it
    /// changes the machine's grant for that notebook.
    func testNotebookAccessInAMachinesWindowSavesTheMachinesGrant() throws {
        try putNotebook("access.ipynb", cells: [codeCell("1")])
        let path = inFolder("access.ipynb")
        let before = apiJSON("api/host/grants/\(path)")
        let defaults = try XCTUnwrap(before?["defaults"] as? [String: Any], "The machine answers for the grant: \(String(describing: before))")
        let editsByDefault = defaults["edit_self"] as? Bool ?? false

        launchWithMachine()
        openMachineWindow()
        expandFolder(showing: "access.ipynb")
        sidebarRow("access.ipynb", in: element("folder-sidebar")).click()
        waitForNotebookOpen(timeout: 25)

        let access = menuItem("Kernel", "Notebook Access…")
        XCTAssertTrue(waitUntil(timeout: 20) {
            self.openMenu("Kernel")
            let enabled = access.waitForExistence(timeout: 2) && access.isEnabled
            if !enabled { self.closeMenus() }
            return enabled
        }, "Kernel › Notebook Access… is available")
        access.click()
        let sheet = app.webViews.groups.matching(NSPredicate(format: "title BEGINSWITH 'Access for'")).firstMatch
        waitFor(sheet, timeout: 15)
        let wording = "default: \(editsByDefault ? "on" : "off")"
        let useDefault = app.webViews.checkBoxes
            .matching(NSPredicate(format: "label ENDSWITH %@ OR title ENDSWITH %@", wording, wording))
            .firstMatch
        if !useDefault.waitForExistence(timeout: 10) {
            let boxes = app.webViews.checkBoxes.allElementsBoundByIndex.map { "\($0.label)|\($0.title)" }
            let texts = sheet.staticTexts.allElementsBoundByIndex.map { "\($0.label)|\(String(describing: $0.value))" }
            XCTFail("No \"\(wording)\" checkbox: \(boxes) texts: \(texts)")
            return
        }
        useDefault.click()
        let own = app.webViews.checkBoxes["Add, edit and delete its own cells"].firstMatch
        waitFor(own, timeout: 5)
        if (own.value as? Int == 1) == editsByDefault { own.click() }
        app.webViews.buttons["Save"].firstMatch.click()
        waitForDisappear(sheet, timeout: 10)

        XCTAssertTrue(waitUntil(timeout: 10) {
            let grant = self.apiJSON("api/host/grants/\(path)")?["grant"] as? [String: Any]
            return grant?["edit_self"] as? Bool == !editsByDefault
        }, "Saving changes the machine's grant: \(String(describing: apiJSON("api/host/grants/\(path)")))")
    }
}
#endif
