#if os(macOS)
import XCTest

/// macOS connected-machine UI tests against a real local `ganymede serve`:
/// machine terminal + menu (#860), Notebook Access & ganymede:// links (#868),
/// and remote device prompts (#877).
@MainActor
final class MacRemoteAndIntegrationUITests: GanymedeUITestCase {
    private var server: TestGanymedeServer?
    private var externalRemote: RemoteTestConfig?
    private var uploadedPaths: [String] = []

    /// Waits until the window title or web view label reflects `substring`.
    private func waitForActiveNotebook(_ substring: String, timeout: TimeInterval = 15) {
        let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", substring, substring)
        waitUntil(timeout: timeout) {
            self.elements("notebook-title").matching(predicate).firstMatch.exists
                || self.app.webViews.matching(predicate).firstMatch.exists
        }
    }

    /// Sends ⌘W / ⇧⌘W, clicks "Don’t Save" if prompted, and waits for `condition`.
    private func closeDismissingPrompt(modifiers: XCUIElement.KeyModifierFlags, until condition: () -> Bool) {
        app.typeKey("w", modifierFlags: modifiers)
        let dontSave = app.sheets.buttons["Don’t Save"].firstMatch
        if waitUntil(timeout: 3, condition: { condition() || dontSave.exists }), dontSave.exists {
            dontSave.click()
        }
        waitUntil(timeout: 5, condition: condition)
    }

    private var remoteURLString: String {
        externalRemote?.url ?? server!.urlString
    }

    private var remoteToken: String {
        externalRemote?.token ?? server!.token
    }

    override func setUpWithError() throws {
        try super.setUpWithError()
        uploadedPaths = []
        if let remote = RemoteTestConfig.fromEnvironmentIfPresent() {
            externalRemote = remote
        } else {
            let localServer = try TestGanymedeServer()
            try localServer.start()
            server = localServer
        }
    }

    override func tearDownWithError() throws {
        // Delete uploaded fixtures in reverse creation order (leaf files before
        // directories) so an external server stays clean across test methods.
        if let remote = externalRemote {
            for path in uploadedPaths.reversed() {
                _ = try? contentsRequest(method: "DELETE", relativePath: path, remote: remote, body: nil)
            }
        }
        uploadedPaths = []
        externalRemote = nil
        server?.stop()
        server = nil
        try super.tearDownWithError()
    }

    private func writeRemoteNotebook(relativePath: String, cells: [[String: Any]]) throws {
        if let remote = externalRemote {
            let parts = relativePath.split(separator: "/").map(String.init)
            if parts.count > 1 {
                for i in 0..<(parts.count - 1) {
                    let dir = parts[0...i].joined(separator: "/")
                    if !uploadedPaths.contains(dir) {
                        let status = try contentsRequest(
                            method: "PUT",
                            relativePath: dir,
                            remote: remote,
                            body: ["type": "directory"],
                            allowedStatuses: [200, 201, 409]
                        )
                        if status == 200 || status == 201 {
                            uploadedPaths.append(dir)
                        }
                    }
                }
            }
            let payload: [String: Any] = [
                "type": "notebook",
                "format": "json",
                "content": notebookJSON(cells: cells),
            ]
            try contentsRequest(method: "PUT", relativePath: relativePath, remote: remote, body: payload)
            uploadedPaths.append(relativePath)
        } else {
            try writeNotebook(relativePath: relativePath, in: server!.serveRoot, cells: cells)
        }
    }

    @discardableResult
    private func contentsRequest(
        method: String,
        relativePath: String,
        remote: RemoteTestConfig,
        body: [String: Any]?,
        allowedStatuses: Set<Int> = [200, 201, 204]
    ) throws -> Int {
        let base = remote.url.hasSuffix("/") ? String(remote.url.dropLast()) : remote.url
        let encodedPath = relativePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? relativePath
        guard let url = URL(string: "\(base)/api/contents/\(encodedPath)") else {
            throw NSError(domain: "MacRemoteAndIntegrationUITests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Invalid contents URL for \(relativePath)"])
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("token \(remote.token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let sem = DispatchSemaphore(value: 0)
        var resultStatus = 0
        var resultError: Error?
        URLSession.shared.dataTask(with: request) { _, response, error in
            resultError = error
            resultStatus = (response as? HTTPURLResponse)?.statusCode ?? 0
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 10)
        if let resultError {
            throw resultError
        }
        guard allowedStatuses.contains(resultStatus) else {
            throw NSError(
                domain: "MacRemoteAndIntegrationUITests",
                code: resultStatus,
                userInfo: [NSLocalizedDescriptionKey: "\(method) \(url) returned HTTP \(resultStatus)"]
            )
        }
        return resultStatus
    }

    /// The text of a file on the machine, or nil while it doesn't exist yet.
    /// A terminal's output can't be read through accessibility (SwiftTerm
    /// exposes none), so terminal checks have the shell write a file and
    /// read it back here.
    private func remoteText(_ relativePath: String) -> String? {
        guard let remote = externalRemote else {
            let url = server!.serveRoot.appendingPathComponent(relativePath)
            return try? String(contentsOf: url, encoding: .utf8)
        }
        let base = remote.url.hasSuffix("/") ? String(remote.url.dropLast()) : remote.url
        let encodedPath = relativePath.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? relativePath
        guard let url = URL(string: "\(base)/api/contents/\(encodedPath)?content=1&type=file&format=text") else { return nil }
        var request = URLRequest(url: url)
        request.setValue("token \(remote.token)", forHTTPHeaderField: "Authorization")
        let sem = DispatchSemaphore(value: 0)
        var text: String?
        URLSession.shared.dataTask(with: request) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200, let data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                text = json["content"] as? String
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 10)
        return text
    }

    /// The text of a file in this Mac's test folder, or nil while it
    /// doesn't exist yet: what a shell on this Mac writes.
    private func localText(_ relativePath: String) -> String? {
        try? String(contentsOf: rootDir.appendingPathComponent(relativePath), encoding: .utf8)
    }

    /// Types `command` into the focused terminal and waits for the file it
    /// writes, typing again (after a click into the terminal) if the shell
    /// wasn't ready for the first try. Returns the file's text. The file is
    /// on the machine, unless `onThisMac` says the shell runs here.
    @discardableResult
    private func runInTerminal(
        _ command: String,
        writes relativePath: String,
        onThisMac: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> String {
        if !onThisMac, externalRemote != nil, !uploadedPaths.contains(relativePath) {
            uploadedPaths.append(relativePath)
        }
        var text: String?
        for attempt in 0..<3 {
            if attempt > 0 {
                element("bottom-panel").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).click()
            }
            app.typeText(command + "\n")
            if waitUntil(timeout: 10, condition: {
                text = onThisMac ? localText(relativePath) : remoteText(relativePath)
                return !(text ?? "").isEmpty
            }) {
                return text!
            }
        }
        XCTFail("The terminal never wrote \(relativePath) for `\(command)`", file: file, line: line)
        return ""
    }

    /// How many terminals the machine's server is running, or nil if the
    /// list couldn't be read.
    private func remoteTerminalCount() -> Int? {
        let base = remoteURLString.hasSuffix("/") ? String(remoteURLString.dropLast()) : remoteURLString
        guard let url = URL(string: "\(base)/api/terminals") else { return nil }
        var request = URLRequest(url: url)
        request.setValue("token \(remoteToken)", forHTTPHeaderField: "Authorization")
        let sem = DispatchSemaphore(value: 0)
        var count: Int?
        URLSession.shared.dataTask(with: request) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200, let data,
               let list = try? JSONSerialization.jsonObject(with: data) as? [Any] {
                count = list.count
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 10)
        return count
    }

    /// Opens Lab Server's machine window from the place menu.
    private func openMachineWindow() {
        let placeMenu = element("place-menu")
        waitFor(placeMenu, timeout: 15)
        placeMenu.click()
        let machineChoice = placeMenu.menuItems.containing(NSPredicate(format: "title CONTAINS 'Lab Server'")).firstMatch
        waitFor(machineChoice, timeout: 10)
        machineChoice.click()
    }

    func testConnectedMachineNotebookAccessLinksAndDevicePrompts() throws {
        try writeRemoteNotebook(
            relativePath: "sub/target.ipynb",
            cells: [codeCell("console.log('machine-target-opened');")]
        )
        try writeRemoteNotebook(
            relativePath: "links.ipynb",
            cells: [
                codeCell("""
                await jupyter.display(
                  jupyter.html`<p><a href="ganymede://open?path=sub/target.ipynb">OpenTarget</a></p><p><a href="ganymede://run?path=sub/target.ipynb">RefusedRun</a></p><p><a href="ganymede://open?path=../etc/passwd">RefusedClimb</a></p>`
                );
                """),
            ]
        )
        let alertNotebookSource = Self.remoteDeviceCellHelper + "\n" + """
        try {
          await invokeRemoteDevice("ui.alert", { message: "hi-from-machine" });
          console.log("DEVICE_OK");
        } catch (err) {
          console.log("DEVICE_ERR:" + (err?.message || String(err)));
        }
        """
        let clipboardNotebookSource = Self.remoteDeviceCellHelper + "\n" + """
        try {
          const txt = await invokeRemoteDevice("clipboard.readText", {});
          console.log("CLIP_OK:" + txt);
        } catch (err) {
          console.log("CLIP_ERR:" + (err?.message || String(err)));
        }
        """
        // A third alert, to mute Lab Server from (ganymede-ui#1222).
        let muteNotebookSource = Self.remoteDeviceCellHelper + "\n" + """
        try {
          await invokeRemoteDevice("ui.alert", { message: "mute-me" });
          console.log("MUTE_OK");
        } catch (err) {
          console.log("MUTE_ERR:" + (err?.message || String(err)));
        }
        """
        try writeRemoteNotebook(
            relativePath: "device-check.ipynb",
            cells: [codeCell(alertNotebookSource), codeCell(clipboardNotebookSource), codeCell(muteNotebookSource)]
        )

        launchApp(
            remoteURL: remoteURLString,
            remoteToken: remoteToken,
            remoteName: "Lab Server",
            windowSize: "1000x700"
        )
        waitFor(element("folder-sidebar"), timeout: 25)

        // Open connected machine window via PlaceMenu.
        let placeMenu = element("place-menu")
        waitFor(placeMenu, timeout: 15)
        placeMenu.click()
        let machineChoice = placeMenu.menuItems.containing(NSPredicate(format: "title CONTAINS 'Lab Server'")).firstMatch
        waitFor(machineChoice, timeout: 10)
        machineChoice.click()

        // Machine window opens; wait for sidebar to list remote notebooks.
        let deviceRow = sidebarRow("device-check.ipynb")
        waitFor(deviceRow, timeout: 20)

        // Open device-check.ipynb on the machine while device permission is off by default (#877).
        deviceRow.click()
        setSidebarVisible(false)
        waitForNotebookOpen(timeout: 25)
        element("run-button").click()
        waitForTextInWebView("DEVICE_ERR:unavailable", timeout: 25)
        XCTAssertFalse(app.alerts.firstMatch.exists || app.sheets.firstMatch.exists)

        // Test machine terminal + button (#860): open panel, click +, open remote terminal or inspect menu.
        app.menuBars.menuBarItems["View"].menuItems["Show Terminal Panel"].click()
        waitFor(element("bottom-panel"), timeout: 10)
        let newTermMenu = element("bottom-panel-new-terminal")
        waitFor(newTermMenu, timeout: 5)
        let chevron = newTermMenu.menuButtons.firstMatch
        if chevron.exists {
            chevron.click()
        } else {
            newTermMenu.click()
        }
        let newTermItem = newTermMenu.menuItems["New Terminal"].firstMatch
        XCTAssertTrue(newTermItem.waitForExistence(timeout: 5))
        newTermItem.click()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        // Collapse the terminal panel before opening Notebook Access and links.ipynb
        // so the web view is not squeezed into half the window height (#920).
        element("bottom-panel-hide").click()
        waitForDisappear(element("bottom-panel"), timeout: 5)

        // Open Notebook Access dialog on the machine (#868).
        let accessItem = app.menuBars.menuBarItems["Kernel"].menuItems["Notebook Access…"]
        if waitUntil(timeout: 10, condition: { isEnabledNow(accessItem) }) {
            app.menuBars.menuBarItems["Kernel"].click()
            waitFor(accessItem, timeout: 5)
            accessItem.click()
            let accessDialog = app.webViews.groups.matching(
                NSPredicate(format: "title BEGINSWITH 'Access for'")
            ).firstMatch
            let dialogBtn = accessDialog.buttons.matching(
                NSPredicate(format: "title IN {'Cancel', 'Done', 'Save', 'OK'}")
            ).firstMatch
            let sheetBtn = app.sheets.buttons.matching(
                NSPredicate(format: "title IN {'Done', 'Save', 'Cancel', 'OK'}")
            ).firstMatch
            if waitUntil(timeout: 5, condition: { dialogBtn.exists || sheetBtn.exists }) {
                if dialogBtn.exists {
                    dialogBtn.click()
                    waitForDisappear(accessDialog, timeout: 5)
                } else {
                    sheetBtn.click()
                }
            }
        }

        // Open links.ipynb and verify ganymede://open, ganymede://run refusal, and ../ refusal (#868).
        setSidebarVisible(true)
        let linksRow = sidebarRow("links.ipynb")
        waitFor(linksRow, timeout: 10)
        linksRow.click()
        waitForActiveNotebook("links")
        setSidebarVisible(false)
        waitForNotebookOpen(timeout: 20)
        waitForTextInWebView("jupyter.display", timeout: 20)
        element("run-button").click()
        let refusedRunLink = app.webViews.links["RefusedRun"].firstMatch
        waitFor(refusedRunLink, timeout: 25)

        refusedRunLink.click()
        let refusedNotice = app.sheets.staticTexts.containing(
            NSPredicate(format: "label CONTAINS 'another computer' OR value CONTAINS 'another computer'")
        ).firstMatch
        waitFor(refusedNotice, timeout: 10)
        app.sheets.buttons["OK"].firstMatch.click()
        waitForDisappear(refusedNotice, timeout: 5)

        let refusedClimbLink = app.webViews.links["RefusedClimb"].firstMatch
        waitFor(refusedClimbLink, timeout: 10)
        refusedClimbLink.click()
        waitFor(refusedNotice, timeout: 10)
        app.sheets.buttons["OK"].firstMatch.click()
        waitForDisappear(refusedNotice, timeout: 5)

        let openTargetLink = app.webViews.links["OpenTarget"].firstMatch
        waitFor(openTargetLink, timeout: 10)
        openTargetLink.click()
        waitForTextInWebView("machine-target-opened", timeout: 25)

        // Enable "Let this machine's notebooks use this device" in Settings > Remotes (#877),
        // open a NEW window on the machine, and verify alert + clipboard prompts.
        app.typeKey(",", modifierFlags: .command)
        let settingsWin = app.windows.matching(
            NSPredicate(format: "identifier == 'com_apple_SwiftUI_Settings_window' OR title IN {'Settings', 'General', 'Remotes'}")
        ).firstMatch
        waitFor(settingsWin, timeout: 10)
        settingsWin.toolbars.buttons["Remotes"].firstMatch.click()
        settingsWin.buttons["Edit"].firstMatch.click()
        let sheet = settingsWin.sheets.firstMatch
        waitFor(sheet, timeout: 5)
        let deviceToggle = sheet.descendants(matching: .any).matching(identifier: "remote-use-device-toggle").firstMatch
        waitFor(deviceToggle, timeout: 5)
        deviceToggle.click()
        sheet.buttons["Save"].firstMatch.click()
        waitForDisappear(sheet, timeout: 5)

        // Also test SSH-only remote + menu bar later, or close Settings cleanly first.
        settingsWin.buttons[XCUIIdentifierCloseWindow].firstMatch.click()
        waitForDisappear(settingsWin, timeout: 5)

        // Reopen a fresh machine tab/window via PlaceMenu so usesDevice applies (#877):
        // close the existing machine tab/window (opening a fresh blank tab first if the
        // machine replaced the lone tab) so PlaceMenu builds a brand-new WebView with `usesDevice = true`.
        if app.windows.count > 1 {
            closeDismissingPrompt(modifiers: [.command, .shift]) { self.app.windows.count == 1 }
        } else {
            if elements("workspace-tab").count == 1 {
                app.typeKey("t", modifierFlags: .command)
                waitUntil(timeout: 5) { self.elements("workspace-tab").count >= 2 }
                app.menuBars.menuBarItems["Window"].click()
                let prevTab = app.menuBars.menuBarItems["Window"].menuItems["Select Previous Tab"].firstMatch
                waitFor(prevTab, timeout: 5)
                prevTab.click()
            }
            if elements("workspace-tab").count > 1 {
                closeDismissingPrompt(modifiers: .command) { self.elements("workspace-tab").count == 1 }
            }
        }
        setSidebarVisible(true)
        let placeMenuAfterClose = element("place-menu")
        waitFor(placeMenuAfterClose, timeout: 10)
        placeMenuAfterClose.click()
        let newPlaceWin = placeMenuAfterClose.menuItems.containing(NSPredicate(format: "title CONTAINS 'Lab Server'")).firstMatch
        waitFor(newPlaceWin, timeout: 5)
        newPlaceWin.click()
        let placeSwitchPredicate = NSPredicate(format: "label CONTAINS 'Lab Server' OR title CONTAINS 'Lab Server'")
        waitUntil(timeout: 15) {
            self.elements("place-menu").matching(placeSwitchPredicate).firstMatch.exists
                || self.elements("workspace-tab").count >= 2
        }

        // Ensure we open device-check.ipynb in the fresh machine tab/window.
        let devRow = sidebarRow("device-check.ipynb")
        waitFor(devRow, timeout: 15)
        devRow.click()
        waitForActiveNotebook("device-check")
        setSidebarVisible(false)
        waitForNotebookOpen(timeout: 20)
        waitForTextInWebView("invokeRemoteDevice", timeout: 20)
        element("run-button").click()

        let deviceAlertText = app.descendants(matching: .any).containing(
            NSPredicate(format: "label CONTAINS 'A cell on Lab Server asks to use this device' OR value CONTAINS 'A cell on Lab Server asks to use this device'")
        ).firstMatch
        waitFor(deviceAlertText, timeout: 20)
        app.sheets.buttons["OK"].firstMatch.click()
        waitForTextInWebView("DEVICE_OK", timeout: 15)

        // Run second cell (clipboard.readText) and test Don't Allow prompt (#877).
        element("run-button").click()
        let clipPrompt = app.descendants(matching: .any).containing(
            NSPredicate(format: "label CONTAINS 'asks to read your clipboard' OR value CONTAINS 'asks to read your clipboard'")
        ).firstMatch
        waitFor(clipPrompt, timeout: 20)
        let dontAllowTitles = ["Don't Allow", "Don’t Allow"]
        let dontAllowPredicate = NSPredicate(
            format: "title IN %@ OR label IN %@", dontAllowTitles, dontAllowTitles
        )
        let sheetDontAllow = app.sheets.buttons.matching(dontAllowPredicate).firstMatch
        let dialogDontAllow = app.dialogs.buttons.matching(dontAllowPredicate).firstMatch
        XCTAssertTrue(
            waitUntil(timeout: 5) { sheetDontAllow.exists || dialogDontAllow.exists },
            "Timed out waiting for Don't Allow button in sheet or dialog"
        )
        (sheetDontAllow.exists ? sheetDontAllow : dialogDontAllow).click()
        waitForTextInWebView("CLIP_ERR:denied", timeout: 15)

        // Run the third cell and mute Lab Server from its alert
        // (ganymede-ui#1222): the call fails `unavailable`, and the
        // toolbar's Unmute shows until it is clicked.
        element("run-button").click()
        let muteTitles = ["Mute Lab Server for This Session"]
        let mutePredicate = NSPredicate(format: "title IN %@ OR label IN %@", muteTitles, muteTitles)
        let sheetMute = app.sheets.buttons.matching(mutePredicate).firstMatch
        let dialogMute = app.dialogs.buttons.matching(mutePredicate).firstMatch
        XCTAssertTrue(
            waitUntil(timeout: 20) { sheetMute.exists || dialogMute.exists },
            "Timed out waiting for the alert's Mute Lab Server for This Session button"
        )
        (sheetMute.exists ? sheetMute : dialogMute).click()
        waitForTextInWebView("MUTE_ERR:unavailable", timeout: 15)
        let unmute = element("unmute-host-button")
        waitFor(unmute, timeout: 10)
        unmute.click()
        waitForDisappear(unmute, timeout: 10)
    }

    /// #1199's machine-terminal checks (#399, #858): a machine window's
    /// terminals run on the machine, in the right folder, and survive the
    /// panel being hidden.
    func testMachineWindowTerminalsRunOnTheMachineInTheRightFolder() throws {
        try writeRemoteNotebook(relativePath: "sub/term.ipynb", cells: [codeCell("console.log('term');")])

        launchApp(
            remoteURL: remoteURLString,
            remoteToken: remoteToken,
            remoteName: "Lab Server",
            windowSize: "1000x700"
        )
        waitFor(element("folder-sidebar"), timeout: 25)
        openMachineWindow()
        let folderRow = sidebarRow("sub")
        waitFor(folderRow, timeout: 20)

        // A machine window with no notebook: showing the panel starts a
        // shell on the machine, at its root, and the panel has no Kernel Log.
        app.menuBars.menuBarItems["View"].menuItems["Show Terminal Panel"].click()
        waitFor(element("bottom-panel"), timeout: 10)
        let machineTab = element("bottom-panel").buttons.matching(NSPredicate(format: "label == 'Terminal on Lab Server'")).firstMatch
        waitFor(machineTab, timeout: 10)
        XCTAssertFalse(element("bottom-panel-tab-kernel-log").exists, "A machine window's panel has no Kernel Log tab")
        let rootPwd = runInTerminal("pwd > root-pwd.txt", writes: "root-pwd.txt")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(rootPwd.hasSuffix("/sub"), "The first shell should start at the machine's root, got \(rootPwd)")
        app.menuBars.menuBarItems["View"].menuItems["Hide Terminal Panel"].click()
        waitForDisappear(element("bottom-panel"), timeout: 5)

        // Open sub/term.ipynb on the machine.
        folderRow.click()
        let notebookRow = sidebarRow("term.ipynb")
        waitFor(notebookRow, timeout: 10)
        notebookRow.click()
        waitForActiveNotebook("term")
        waitForNotebookOpen(timeout: 25)

        // File > New Terminal On lists the machine's server terminal.
        let fileMenu = app.menuBars.menuBarItems["File"]
        fileMenu.click()
        let terminalOn = fileMenu.menuItems["New Terminal On"].firstMatch
        waitFor(terminalOn, timeout: 5)
        terminalOn.hover()
        XCTAssertTrue(
            terminalOn.menuItems["Lab Server (Server)"].firstMatch.waitForExistence(timeout: 5),
            "File > New Terminal On should list Lab Server (Server)"
        )
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])

        // File > New Terminal is enabled and starts a second shell on the
        // machine, in the notebook's folder.
        fileMenu.click()
        let newTerminal = fileMenu.menuItems["New Terminal"].firstMatch
        waitForEnabled(newTerminal, timeout: 5)
        newTerminal.click()
        waitFor(element("bottom-panel"), timeout: 10)
        XCTAssertTrue(
            waitUntil(timeout: 10) {
                self.element("bottom-panel").buttons.matching(NSPredicate(format: "label == 'Terminal on Lab Server'")).count >= 2
            },
            "File > New Terminal should add a second Terminal on Lab Server tab"
        )
        let subPwd = runInTerminal("pwd > pwd-check.txt", writes: "sub/pwd-check.txt")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(subPwd.hasSuffix("/sub"), "New Terminal should start in the notebook's folder, got \(subPwd)")

        // The panel's + menu offers New Terminal and the machine's terminal.
        // Opened as the connected-machine test above opens it: its arrow if
        // it shows one, else a click, else a press and hold.
        let plus = element("bottom-panel-new-terminal")
        waitFor(plus, timeout: 5)
        let plusItem = plus.menuItems["New Terminal"].firstMatch
        let chevron = plus.menuButtons.firstMatch
        if chevron.exists {
            chevron.click()
        } else {
            plus.click()
        }
        if !plusItem.waitForExistence(timeout: 3) {
            plus.press(forDuration: 1.2)
        }
        XCTAssertTrue(plusItem.waitForExistence(timeout: 5), "The panel's + menu should open and offer New Terminal")
        XCTAssertTrue(plus.menuItems["Lab Server (Server)"].firstMatch.exists, "The + menu should offer Lab Server (Server)")
        app.typeKey(.escape, modifierFlags: [])

        // The shell survives hiding and showing the panel.
        element("bottom-panel").coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7)).click()
        runInTerminal("export GCHK=alive; echo set > set-check.txt", writes: "sub/set-check.txt")
        app.menuBars.menuBarItems["View"].menuItems["Hide Terminal Panel"].click()
        waitForDisappear(element("bottom-panel"), timeout: 5)
        app.menuBars.menuBarItems["View"].menuItems["Show Terminal Panel"].click()
        waitFor(element("bottom-panel"), timeout: 10)
        let alive = runInTerminal("echo $GCHK > alive-check.txt", writes: "sub/alive-check.txt")
        XCTAssertEqual(alive.trimmingCharacters(in: .whitespacesAndNewlines), "alive", "Hiding the panel should keep the same shell")
    }

    /// #1199's machine-terminal checks (#399, #248): a machine's terminal
    /// moves to a tab of its own and back with the same shell, closing it
    /// ends its shell on the machine, and the kernel popover's Kernel Log is
    /// dimmed there.
    func testMachineTerminalMovesToATabAndBackAndClosingEndsItsShell() throws {
        try writeRemoteNotebook(relativePath: "sub/move.ipynb", cells: [codeCell("console.log('move-' + 'ran');")])

        launchApp(
            remoteURL: remoteURLString,
            remoteToken: remoteToken,
            remoteName: "Lab Server",
            windowSize: "1000x700"
        )
        waitFor(element("folder-sidebar"), timeout: 25)
        openMachineWindow()
        let folderRow = sidebarRow("sub")
        waitFor(folderRow, timeout: 20)
        folderRow.click()
        let notebookRow = sidebarRow("move.ipynb")
        waitFor(notebookRow, timeout: 10)
        notebookRow.click()
        waitForActiveNotebook("move")
        waitForNotebookOpen(timeout: 25)

        // The kernel popover's Kernel Log is dimmed on a machine. The button is
        // also dimmed while the kernel has no id, so run the cell first: once
        // its output shows, the kernel has one, and only the machine window
        // (no panel for the popover) can dim the button.
        element("run-button").click()
        waitForTextInWebView("move-ran", timeout: 30)
        let chip = element("kernel-chip")
        waitForEnabled(chip, timeout: 15)
        chip.click()
        waitFor(element("kernel-popover"), timeout: 5)
        XCTAssertTrue(element("kernel-popover-restart").isEnabled, "The kernel should be running before the Kernel Log check")
        let logButton = waitFor(element("kernel-log-button"), timeout: 5)
        XCTAssertFalse(logButton.isEnabled, "The kernel popover's Kernel Log should be dimmed in a machine window")
        app.typeKey(.escape, modifierFlags: [])
        waitForDisappear(element("kernel-popover"), timeout: 5)

        // A machine shell in the panel, with a variable set in it.
        let fileMenu = app.menuBars.menuBarItems["File"]
        fileMenu.click()
        let newTerminal = fileMenu.menuItems["New Terminal"].firstMatch
        waitForEnabled(newTerminal, timeout: 5)
        newTerminal.click()
        waitFor(element("bottom-panel"), timeout: 10)
        let tabPredicate = NSPredicate(format: "label == 'Terminal on Lab Server'")
        let panelTab = element("bottom-panel").buttons.matching(tabPredicate).firstMatch
        waitFor(panelTab, timeout: 10)
        runInTerminal("export GCHK=moved; echo set > move-set.txt", writes: "sub/move-set.txt")

        // Move to Tab gives the shell a tab of its own; Move to Panel brings
        // it back to the panel, still the same shell.
        let tabsBefore = elements("workspace-tab").count
        panelTab.rightClick()
        let moveToTab = app.menuItems["Move to Tab"].firstMatch
        waitFor(moveToTab, timeout: 5)
        moveToTab.click()
        XCTAssertTrue(
            waitUntil(timeout: 10) { self.elements("workspace-tab").count > tabsBefore },
            "Move to Tab should add a workspace tab"
        )
        let moveToPanel = app.buttons.matching(NSPredicate(format: "label == 'Move to Panel'")).firstMatch
        waitForEnabled(moveToPanel, timeout: 10)
        moveToPanel.click()
        XCTAssertTrue(
            waitUntil(timeout: 10) { self.elements("workspace-tab").count == tabsBefore },
            "Move to Panel should take the terminal's tab away"
        )
        waitFor(element("bottom-panel"), timeout: 10)
        waitFor(element("bottom-panel").buttons.matching(tabPredicate).firstMatch, timeout: 10)
        let moved = runInTerminal("echo $GCHK > move-alive.txt", writes: "sub/move-alive.txt")
        XCTAssertEqual(moved.trimmingCharacters(in: .whitespacesAndNewlines), "moved", "Moving to a tab and back should keep the same shell")

        // Closing the terminal ends its shell on the machine.
        let before = try XCTUnwrap(remoteTerminalCount(), "Couldn't list the machine's terminals")
        let close = element("bottom-panel").buttons.matching(NSPredicate(format: "label == 'Close Terminal on Lab Server'")).firstMatch
        waitFor(close, timeout: 5)
        close.click()
        XCTAssertTrue(
            waitUntil(timeout: 10) { (self.remoteTerminalCount() ?? before) < before },
            "Closing the terminal should end its shell on the machine"
        )
    }

    /// #1199's checks on This Mac's own window, with a machine set up
    /// (#399, #858): its terminals still run here, in the open notebook's
    /// folder, it keeps the Kernel Log, and a panel restored at launch
    /// starts its shell in that folder too.
    func testThisMacWindowTerminalsStartInTheNotebooksFolderAndKeepKernelLog() throws {
        try writeNotebook(relativePath: "sub/local.ipynb", cells: [codeCell("console.log('local-' + 'ran');")])
        let notebookFolder = rootDir.appendingPathComponent("sub").path
        func isNotebookFolder(_ pwd: String) -> Bool {
            // /var and /private/var name the same folder, so compare the
            // test folder's own name and the subfolder.
            pwd.hasSuffix("/" + rootDir.lastPathComponent + "/sub")
        }

        launchApp(
            openPath: "sub/local.ipynb",
            remoteURL: remoteURLString,
            remoteToken: remoteToken,
            remoteName: "Lab Server",
            windowSize: "1000x700"
        )
        waitForNotebookOpen(timeout: 30)

        // The kernel popover's Kernel Log is live in This Mac's window, and
        // opens the panel's Kernel Log tab. Run the cell first, so the
        // kernel has an id.
        element("run-button").click()
        waitForTextInWebView("local-ran", timeout: 30)
        let chip = element("kernel-chip")
        waitForEnabled(chip, timeout: 15)
        chip.click()
        waitFor(element("kernel-popover"), timeout: 5)
        let logButton = waitFor(element("kernel-log-button"), timeout: 5)
        waitForEnabled(logButton, timeout: 5)
        logButton.click()
        waitFor(element("bottom-panel"), timeout: 10)
        waitFor(element("bottom-panel-tab-kernel-log"), timeout: 10)
        if element("kernel-popover").exists {
            app.typeKey(.escape, modifierFlags: [])
        }

        // File > New Terminal starts a shell on this Mac, in the notebook's
        // folder.
        let fileMenu = app.menuBars.menuBarItems["File"]
        fileMenu.click()
        let newTerminal = fileMenu.menuItems["New Terminal"].firstMatch
        waitForEnabled(newTerminal, timeout: 5)
        newTerminal.click()
        let terminalTab = element("bottom-panel").buttons.matching(NSPredicate(format: "label BEGINSWITH 'Terminal'")).firstMatch
        waitFor(terminalTab, timeout: 10)
        XCTAssertFalse(
            element("bottom-panel").buttons.matching(NSPredicate(format: "label CONTAINS 'Lab Server'")).firstMatch.exists,
            "This Mac's terminal shouldn't be the machine's"
        )
        XCTAssertTrue(element("bottom-panel-tab-kernel-log").exists, "This Mac's panel keeps its Kernel Log tab")
        let pwd = runInTerminal("pwd > local-pwd.txt", writes: "sub/local-pwd.txt", onThisMac: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(isNotebookFolder(pwd), "This Mac's terminal should start in \(notebookFolder), got \(pwd)")

        // Relaunch with the panel showing: the restored panel starts a new
        // shell, in the open notebook's folder.
        app.terminate()
        launchApp(
            openPath: "sub/local.ipynb",
            remoteURL: remoteURLString,
            remoteToken: remoteToken,
            remoteName: "Lab Server",
            windowSize: "1000x700",
            keepState: true
        )
        waitForNotebookOpen(timeout: 30)
        waitFor(element("bottom-panel"), timeout: 15)
        let restoredTab = element("bottom-panel").buttons.matching(NSPredicate(format: "label BEGINSWITH 'Terminal'")).firstMatch
        waitFor(restoredTab, timeout: 10)
        restoredTab.click()
        let restoredPwd = runInTerminal("pwd > restored-pwd.txt", writes: "sub/restored-pwd.txt", onThisMac: true)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(
            isNotebookFolder(restoredPwd),
            "A panel restored at launch should start its shell in \(notebookFolder), got \(restoredPwd)"
        )
    }

    /// #1199's panel toggles in a machine's window (#399, #248): ⌃` and the
    /// toolbar's More menu each show and hide the bottom panel, and the
    /// machine's shell survives each toggle.
    func testMachineWindowPanelTogglesWithControlBacktickAndTheMoreMenu() throws {
        try writeRemoteNotebook(relativePath: "sub/toggle.ipynb", cells: [codeCell("console.log('toggle');")])

        launchApp(
            remoteURL: remoteURLString,
            remoteToken: remoteToken,
            remoteName: "Lab Server",
            windowSize: "1000x700"
        )
        waitFor(element("folder-sidebar"), timeout: 25)
        openMachineWindow()
        let folderRow = sidebarRow("sub")
        waitFor(folderRow, timeout: 20)
        folderRow.click()
        let notebookRow = sidebarRow("toggle.ipynb")
        waitFor(notebookRow, timeout: 10)
        notebookRow.click()
        waitForActiveNotebook("toggle")
        waitForNotebookOpen(timeout: 25)

        let panel = element("bottom-panel")
        XCTAssertFalse(panel.exists, "The panel starts hidden")
        let machineTab = NSPredicate(format: "label == 'Terminal on Lab Server'")

        // ⌃` shows the panel with a shell on the machine. Typed into that
        // shell, a second ⌃` still hides the panel.
        app.typeKey("`", modifierFlags: .control)
        waitFor(panel, timeout: 10)
        waitFor(panel.buttons.matching(machineTab).firstMatch, timeout: 10)
        runInTerminal("export GCHK=kept; echo set > toggle-set.txt", writes: "sub/toggle-set.txt")
        app.typeKey("`", modifierFlags: .control)
        waitForDisappear(panel, timeout: 5)

        // The toolbar's More menu shows it again, with the same shell, and
        // hides it.
        let more = element("more-menu")
        waitFor(more, timeout: 10)
        more.click()
        let show = app.menuItems["Show Terminal Panel"].firstMatch
        waitFor(show, timeout: 5)
        show.click()
        waitFor(panel, timeout: 10)
        XCTAssertEqual(
            panel.buttons.matching(machineTab).count, 1,
            "Showing the panel again should keep its one machine terminal, not start another"
        )
        let kept = runInTerminal("echo $GCHK > toggle-kept.txt", writes: "sub/toggle-kept.txt")
        XCTAssertEqual(kept.trimmingCharacters(in: .whitespacesAndNewlines), "kept", "Toggling the panel should keep the same shell")
        more.click()
        let hide = app.menuItems["Hide Terminal Panel"].firstMatch
        waitFor(hide, timeout: 5)
        hide.click()
        waitForDisappear(panel, timeout: 5)
    }

    func testRemovedRemoteMachineTerminalPlusMenuDisablesNewTerminal() throws {
        launchApp(
            remoteURL: remoteURLString,
            remoteToken: remoteToken,
            remoteName: "Lab Server",
            windowSize: "1000x700"
        )
        waitFor(element("folder-sidebar"), timeout: 25)

        // Open connected machine window first.
        let placeMenu = element("place-menu")
        waitFor(placeMenu, timeout: 15)
        placeMenu.click()
        let machineChoice = placeMenu.menuItems.containing(NSPredicate(format: "title CONTAINS 'Lab Server'")).firstMatch
        waitFor(machineChoice, timeout: 10)
        machineChoice.click()
        let placeSwitchPredicate = NSPredicate(format: "label CONTAINS 'Lab Server' OR title CONTAINS 'Lab Server'")
        waitUntil(timeout: 15) {
            self.elements("place-menu").matching(placeSwitchPredicate).firstMatch.exists
                || self.elements("workspace-tab").count >= 2
        }

        // Remove the remote from Settings > Remotes so the open machine window has no active remote (#860).
        app.typeKey(",", modifierFlags: .command)
        let settingsWin = app.windows.matching(
            NSPredicate(format: "identifier == 'com_apple_SwiftUI_Settings_window' OR title IN {'Settings', 'General', 'Remotes'}")
        ).firstMatch
        waitFor(settingsWin, timeout: 10)
        settingsWin.toolbars.buttons["Remotes"].firstMatch.click()
        let removeBtn = settingsWin.buttons["Remove Lab Server"].firstMatch
        waitFor(removeBtn, timeout: 5)
        removeBtn.click()
        let confirmRemove = settingsWin.dialogs.buttons["Remove"].firstMatch
        if confirmRemove.waitForExistence(timeout: 3) {
            confirmRemove.click()
        } else if settingsWin.sheets.buttons["Remove"].firstMatch.waitForExistence(timeout: 3) {
            settingsWin.sheets.buttons["Remove"].firstMatch.click()
        }
        settingsWin.buttons[XCUIIdentifierCloseWindow].firstMatch.click()
        waitForDisappear(settingsWin, timeout: 5)

        // File > New Terminal is dimmed in the machine's window (#1199).
        let fileMenu = app.menuBars.menuBarItems["File"]
        fileMenu.click()
        let fileNewTerminal = fileMenu.menuItems["New Terminal"].firstMatch
        waitFor(fileNewTerminal, timeout: 5)
        XCTAssertFalse(fileNewTerminal.isEnabled, "File > New Terminal should be dimmed once the machine's remote is removed")
        app.typeKey(.escape, modifierFlags: [])

        // Open panel in machine window and click +: New Terminal should be disabled (#860).
        app.menuBars.menuBarItems["View"].menuItems["Show Terminal Panel"].click()
        waitFor(element("bottom-panel"), timeout: 10)
        let newTermMenu = element("bottom-panel-new-terminal")
        waitFor(newTermMenu, timeout: 5)
        newTermMenu.click()
        let item = newTermMenu.menuItems["New Terminal"].firstMatch
        waitFor(item, timeout: 5)
        XCTAssertFalse(item.isEnabled, "New Terminal should be dimmed after remote is removed")
    }
}
#endif
