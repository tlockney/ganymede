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
        try writeRemoteNotebook(
            relativePath: "device-check.ipynb",
            cells: [codeCell(alertNotebookSource), codeCell(clipboardNotebookSource)]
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
        if waitUntil(timeout: 10, condition: { accessItem.exists && accessItem.isEnabled }) {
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
