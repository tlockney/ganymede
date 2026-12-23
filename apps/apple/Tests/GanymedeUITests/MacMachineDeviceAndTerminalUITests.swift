#if os(macOS)
import AppKit
import XCTest

/// #1199's Mac lines on a machine's cells using this device (#877) and on
/// a machine whose remote was saved again with SSH only (#860): what each
/// prompt says and how its buttons answer, This Mac's own notebook reading
/// the clipboard without asking, and the terminals such a machine's window
/// offers.
@MainActor
final class MacMachineDeviceAndTerminalUITests: MacMachineUITestCase {
    private var machine: String { Self.machineName }

    // MARK: Helpers

    /// A cell that calls the device's `method` with `params` (JSON) and
    /// logs `<tag>_OK:<result as JSON>` or `<tag>_ERR:<code>`.
    private func deviceCell(_ tag: String, _ method: String, _ params: String = "{}") -> [String: Any] {
        codeCell(Self.remoteDeviceCellHelper + "\n" + """
        // The tag is joined at run time, so the cell's source never holds
        // the output a test waits for.
        const tag = ["\(tag)", ""].join("_");
        try {
          const result = await invokeRemoteDevice("\(method)", \(params));
          console.log(tag + "OK:" + JSON.stringify(result));
        } catch (err) {
          console.log(tag + "ERR:" + (err?.message || String(err)));
        }
        """)
    }

    /// A first cell that starts the kernel: a device call in the very
    /// first cell can go out before the page answers the kernel's comms.
    private var warmUpCell: [String: Any] { codeCell("console.log(['warm', 'up'].join('-'));") }

    /// Runs the warm-up cell and waits for it, and a moment for the page.
    private func warmUp() {
        runNextCell()
        waitForTextInWebView("warm-up", timeout: 40)
        RunLoop.current.run(until: Date().addingTimeInterval(2))
    }

    /// The page's texts that start with `prefix`, for a failure's message.
    private func outputs(_ prefix: String) -> [String] {
        textSnapshots(prefix, in: app.webViews.firstMatch).map { $0.label.isEmpty ? ($0.value as? String ?? "") : $0.label }
    }

    private func runNextCell() {
        let run = element("run-button")
        waitForEnabled(run, timeout: 20)
        run.click()
    }

    /// The prompt's button titled one of `titles`, in a sheet or a dialog.
    private func promptButton(_ titles: [String]) -> XCUIElement {
        let predicate = NSPredicate(format: "title IN %@ OR label IN %@", titles, titles)
        let sheet = app.sheets.buttons.matching(predicate).firstMatch
        let dialog = app.dialogs.buttons.matching(predicate).firstMatch
        _ = waitUntil(timeout: 20) { sheet.exists || dialog.exists }
        return sheet.exists ? sheet : dialog
    }

    /// Whether a prompt (a sheet or a dialog) is up.
    private var promptShows: Bool { app.sheets.firstMatch.exists || app.dialogs.firstMatch.exists }

    /// Turns on "Let this machine's notebooks use this device" in Settings ›
    /// Remotes, as a person does, before the machine's window opens.
    private func allowTheMachineToUseThisDevice() {
        let settings = openSettings("Remotes")
        settings.buttons.matching(NSPredicate(format: "label == 'Edit'")).firstMatch.click()
        let sheet = settings.sheets.firstMatch
        waitFor(sheet, timeout: 10)
        let toggle = sheet.descendants(matching: .any).matching(identifier: "remote-use-device-toggle").firstMatch
        waitFor(toggle, timeout: 5)
        if toggle.value as? Int != 1 { toggle.click() }
        sheet.buttons["Save"].firstMatch.click()
        waitForDisappear(sheet, timeout: 10)
        settings.buttons[XCUIIdentifierCloseWindow].firstMatch.click()
        waitForDisappear(settings, timeout: 5)
    }

    /// Opens `name` in this test's folder in the machine's window.
    private func openMachineNotebook(_ name: String) {
        openMachineWindow()
        expandFolder(showing: name)
        sidebarRow(name, in: element("folder-sidebar")).click()
        waitForNotebookOpen(timeout: 25)
        setSidebarVisible(false)
    }

    // MARK: Device prompts

    /// #1199 (#877): with "Let this machine's notebooks use this device"
    /// on, a machine's `device.ui.pickDate()` says "A cell on <machine> asks
    /// to use this device." under its title; `device.files.pick()` asks
    /// first, naming the machine, with Continue and Cancel, and Cancel
    /// answers as a cancelled picker does (`[]`);
    /// `device.clipboard.readText()` asks "<machine> asks to read your
    /// clipboard." each time: Allow returns the text, Don't Allow and
    /// Escape fail it `denied`.
    func testAMachinesDevicePromptsNameTheMachineAndTheClipboardAsksEachTime() throws {
        let clip = "clip-\(UUID().uuidString.prefix(8))"
        try putNotebook("device.ipynb", cells: [
            warmUpCell,
            deviceCell("DATE", "ui.pickDate", #"{ title: "Pick a day", mode: "date" }"#),
            deviceCell("PICK", "files.pick"),
            deviceCell("CLIPA", "clipboard.readText"),
            deviceCell("CLIPB", "clipboard.readText"),
            deviceCell("CLIPC", "clipboard.readText"),
        ])
        let saved = savePasteboard()
        defer { restorePasteboard(saved) }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(clip, forType: .string)

        launchWithMachine()
        allowTheMachineToUseThisDevice()
        openMachineNotebook("device.ipynb")
        let onMachine = "A cell on \(machine) asks to use this device."
        warmUp()

        // ui.pickDate: the machine's line under the title; Cancel is null.
        runNextCell()
        XCTAssertTrue(waitUntil(timeout: 25) { self.hasText("Pick a day") && self.hasText(onMachine) },
                      "The date picker says \"\(onMachine)\" under its title: \(outputs("DATE_"))")
        promptButton(["Cancel"]).click()
        waitForTextInWebView("DATE_OK:null", timeout: 15)

        // files.pick: asks first, naming the machine; Cancel is [].
        runNextCell()
        XCTAssertTrue(waitUntil(timeout: 25) { self.hasText("\(onMachine) It wants to pick files.") },
                      "The picker asks first, naming the machine")
        XCTAssertTrue(promptButton(["Continue"]).exists, "The prompt offers Continue")
        promptButton(["Cancel"]).click()
        waitForTextInWebView("PICK_OK:[]", timeout: 15)
        XCTAssertFalse(app.sheets.firstMatch.exists || app.dialogs.firstMatch.exists, "No open panel follows Cancel")

        // clipboard.readText asks each time.
        let asks = "\(machine) asks to read your clipboard."
        runNextCell()
        XCTAssertTrue(waitUntil(timeout: 25) { self.hasText(asks) }, "The first read asks")
        promptButton(["Allow"]).click()
        waitForTextInWebView("CLIPA_OK:\"\(clip)\"", timeout: 15)

        runNextCell()
        XCTAssertTrue(waitUntil(timeout: 25) { self.hasText(asks) }, "The second read asks again")
        promptButton(["Don't Allow", "Don’t Allow"]).click()
        waitForTextInWebView("CLIPB_ERR:denied", timeout: 15)

        runNextCell()
        XCTAssertTrue(waitUntil(timeout: 25) { self.hasText(asks) }, "The third read asks again")
        app.typeKey(.escape, modifierFlags: [])
        waitForTextInWebView("CLIPC_ERR:denied", timeout: 15)
    }

    /// #1199 (#877): a notebook on This Mac's own server reads the
    /// clipboard with no prompt, as before.
    func testThisMacsOwnNotebookReadsTheClipboardWithoutAsking() throws {
        let clip = "local-\(UUID().uuidString.prefix(8))"
        try putNotebook("local-clip.ipynb", cells: [warmUpCell, deviceCell("LOCAL", "clipboard.readText")])
        let saved = savePasteboard()
        defer { restorePasteboard(saved) }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(clip, forType: .string)

        launchWithMachine(openPath: "local-clip.ipynb", root: try folderOnThisMac())
        waitForNotebookOpen(timeout: 30)
        warmUp()
        runNextCell()
        var prompted = false
        XCTAssertTrue(waitUntil(timeout: 30) {
            prompted = prompted || self.promptShows
            return self.hasText("LOCAL_OK:", in: self.app.webViews.firstMatch)
                || self.hasText("LOCAL_ERR:", in: self.app.webViews.firstMatch)
        }, "The cell answers")
        XCTAssertTrue(hasText("LOCAL_OK:\"\(clip)\"", in: app.webViews.firstMatch),
                      "This Mac's own notebook reads the clipboard: \(outputs("LOCAL_"))")
        XCTAssertFalse(prompted, "with no prompt")
    }

    // MARK: A remote saved again with SSH only

    /// The switch in `container` on the row of the text `label`.
    private func switchBeside(_ label: String, in container: XCUIElement) -> XCUIElement {
        XCTAssertTrue(waitUntil(timeout: 10) { self.hasText(label, in: container, exact: true) }, "\(label) shows")
        let row = textSnapshots(label, in: container, exact: true).first?.frame.midY ?? 0
        let switches = container.switches.allElementsBoundByIndex
        return switches.min { abs($0.frame.midY - row) < abs($1.frame.midY - row) } ?? container.switches.firstMatch
    }

    /// Edits the machine's remote in Settings › Remotes so it connects with
    /// SSH only: no server URL, an SSH host on a port nothing listens on.
    private func saveTheMachineWithSSHOnly() {
        let settings = openSettings("Remotes")
        settings.buttons.matching(NSPredicate(format: "label == 'Edit'")).firstMatch.click()
        let sheet = settings.sheets.firstMatch
        waitFor(sheet, timeout: 10)
        let address = sheet.textFields.element(boundBy: 1)
        address.click()
        app.typeKey("a", modifierFlags: .command)
        app.typeKey(.delete, modifierFlags: [])
        // SwiftUI's switches and fields carry no label of their own: the
        // switch is the one on "Connect with SSH"'s row, and the fields are
        // Name, URL, then Host, User and Port.
        let useSSH = switchBeside("Connect with SSH", in: sheet)
        if useSSH.value as? Int != 1 { useSSH.click() }
        let host = sheet.textFields.element(boundBy: 2)
        waitFor(host, timeout: 5)
        // The SSH fields open below the sheet's fold: scroll them up first.
        sheet.scrollViews.firstMatch.scroll(byDeltaX: 0, deltaY: -400)
        host.click()
        app.typeText("127.0.0.1")
        let port = sheet.textFields.element(boundBy: 4)
        port.click()
        app.typeText("1")
        let save = sheet.buttons["Save"].firstMatch
        waitForEnabled(save, timeout: 5)
        save.click()
        waitForDisappear(sheet, timeout: 10)
        settings.buttons[XCUIIdentifierCloseWindow].firstMatch.click()
        waitForDisappear(settings, timeout: 5)
    }

    /// #1199 (#860): a machine whose remote is saved again with SSH only
    /// has a dimmed File › New Terminal; the panel's + menu opens with New
    /// Terminal dimmed beside the remote's "(SSH)" item, which opens a
    /// terminal.
    func testAnSSHOnlyMachineDimsNewTerminalAndOffersItsSSHTerminal() throws {
        launchWithMachine()
        openMachineWindow()
        saveTheMachineWithSSHOnly()
        ensureForeground()

        openMenu("File")
        let fileNewTerminal = menuItem("File", "New Terminal")
        waitFor(fileNewTerminal, timeout: 5)
        XCTAssertFalse(fileNewTerminal.isEnabled, "File › New Terminal is dimmed for an SSH-only machine")
        closeMenus()

        openMenu("View")
        let show = menuItem("View", "Show Terminal Panel")
        waitFor(show, timeout: 5)
        show.click()
        let panel = element("bottom-panel")
        waitFor(panel, timeout: 10)
        let plus = element("bottom-panel-new-terminal")
        waitFor(plus, timeout: 5)
        plus.click()
        let newTerminal = plus.menuItems["New Terminal"].firstMatch
        waitFor(newTerminal, timeout: 5)
        XCTAssertFalse(newTerminal.isEnabled, "The + menu's New Terminal is dimmed")
        let viaSSH = plus.menuItems["\(machine) (SSH)"].firstMatch
        XCTAssertTrue(viaSSH.exists, "The + menu offers the remote's SSH terminal")
        XCTAssertFalse(plus.menuItems["\(machine) (Server)"].firstMatch.exists, "and no server terminal")
        viaSSH.click()
        XCTAssertTrue(waitUntil(timeout: 10) {
            panel.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "SSH to \(self.machine)")).count > 0
                || self.hasText("SSH to \(self.machine)", in: panel)
        }, "The SSH item opens a terminal tab")
    }
}
#endif
