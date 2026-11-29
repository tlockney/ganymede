#if os(macOS)
import XCTest

/// macOS connected-machine UI tests against a real local `ganymede serve`:
/// machine terminal + menu (#860), Notebook Access & ganymede:// links (#868),
/// and remote device prompts (#877).
@MainActor
final class MacRemoteAndIntegrationUITests: GanymedeUITestCase {
    private var server: TestGanymedeServer!

    override func setUpWithError() throws {
        try super.setUpWithError()
        server = try TestGanymedeServer()
        try server.start()
    }

    override func tearDownWithError() throws {
        server?.stop()
        server = nil
        try super.tearDownWithError()
    }

    func testConnectedMachineNotebookAccessLinksAndDevicePrompts() throws {
        try writeNotebook(
            relativePath: "sub/target.ipynb",
            in: server.serveRoot,
            cells: [codeCell("console.log('machine-target-opened');")]
        )
        try writeNotebook(
            relativePath: "links.ipynb",
            in: server.serveRoot,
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
        try writeNotebook(
            relativePath: "device-check.ipynb",
            in: server.serveRoot,
            cells: [codeCell(alertNotebookSource), codeCell(clipboardNotebookSource)]
        )

        launchApp(
            remoteURL: server.urlString,
            remoteToken: server.token,
            remoteName: "Lab Server",
            windowSize: "1200x820"
        )
        waitFor(element("folder-sidebar"), timeout: 25)

        // Open connected machine window via PlaceMenu.
        let placeMenu = element("place-menu")
        waitFor(placeMenu, timeout: 15)
        placeMenu.click()
        let machineChoice = app.menuItems.containing(NSPredicate(format: "title CONTAINS 'Lab Server'")).firstMatch
        waitFor(machineChoice, timeout: 10)
        machineChoice.click()

        // Machine window opens; wait for sidebar to list remote notebooks.
        waitUntil(timeout: 20) {
            app.descendants(matching: .any)
                .matching(NSPredicate(format: "label == 'device-check.ipynb' OR value == 'device-check.ipynb' OR title == 'device-check.ipynb'"))
                .firstMatch.exists
        }

        // Open device-check.ipynb on the machine while device permission is off by default (#877).
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'device-check.ipynb' OR value == 'device-check.ipynb' OR title == 'device-check.ipynb'"))
            .firstMatch.click()
        waitForNotebookOpen(timeout: 25)
        element("run-button").click()
        waitForTextInWebView("DEVICE_ERR:unavailable", timeout: 25)
        XCTAssertFalse(app.alerts.firstMatch.exists || app.sheets.firstMatch.exists)

        // Test machine terminal + button (#860): open panel, click +, open remote terminal or inspect menu.
        app.menuBars.menuBarItems["View"].menuItems["Show Terminal Panel"].click()
        waitFor(element("bottom-panel"), timeout: 10)
        let newTermMenu = element("bottom-panel-new-terminal")
        waitFor(newTermMenu, timeout: 5)
        newTermMenu.click()
        XCTAssertTrue(app.menuItems["New Terminal"].waitForExistence(timeout: 5))
        app.menuItems["New Terminal"].click()
        RunLoop.current.run(until: Date().addingTimeInterval(0.6))

        // Open Notebook Access sheet on the machine (#868).
        let accessItem = app.menuBars.menuBarItems["File"].menuItems["Notebook Access…"]
        if waitUntil(timeout: 10, condition: { accessItem.isEnabled }) {
            accessItem.click()
            let doneBtn = app.sheets.buttons.matching(NSPredicate(format: "title IN {'Done', 'Save', 'Cancel', 'OK'}")).firstMatch
            if doneBtn.waitForExistence(timeout: 5) {
                doneBtn.click()
            }
        }

        // Open links.ipynb and verify ganymede://open, ganymede://run refusal, and ../ refusal (#868).
        app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'links' OR label == 'links.ipynb' OR value == 'links' OR title == 'links'"))
            .firstMatch.click()
        waitForNotebookOpen(timeout: 20)
        waitForTextInWebView("jupyter.display", timeout: 20)
        element("run-button").click()
        let web = app.webViews.firstMatch
        waitFor(web.links["RefusedRun"], timeout: 25)

        web.links["RefusedRun"].click()
        let refusedNotice = app.sheets.staticTexts.containing(
            NSPredicate(format: "label CONTAINS 'another computer'")
        ).firstMatch
        waitFor(refusedNotice, timeout: 10)
        app.sheets.buttons["OK"].firstMatch.click()
        waitForDisappear(refusedNotice, timeout: 5)

        web.links["RefusedClimb"].click()
        waitFor(refusedNotice, timeout: 10)
        app.sheets.buttons["OK"].firstMatch.click()
        waitForDisappear(refusedNotice, timeout: 5)

        web.links["OpenTarget"].click()
        waitForTextInWebView("machine-target-opened", timeout: 25)

        // Enable "Let this machine's notebooks use this device" in Settings > Remotes (#877),
        // open a NEW window on the machine, and verify alert + clipboard prompts.
        app.typeKey(",", modifierFlags: .command)
        let settingsWin = app.windows["Settings"].firstMatch
        waitFor(settingsWin, timeout: 10)
        settingsWin.toolbars.buttons["Remotes"].firstMatch.click()
        settingsWin.buttons["Edit"].firstMatch.click()
        let sheet = settingsWin.sheets.firstMatch
        waitFor(sheet, timeout: 5)
        let deviceToggle = sheet.checkBoxes.containing(NSPredicate(format: "title CONTAINS 'use this device'")).firstMatch
        waitFor(deviceToggle, timeout: 5)
        deviceToggle.click()
        sheet.buttons["Save"].firstMatch.click()

        // Also test SSH-only remote + menu bar later, or close Settings cleanly first.
        settingsWin.buttons[XCUIIdentifierCloseWindow].firstMatch.click()

        // Reopen a fresh machine window via PlaceMenu so usesDevice applies (#877):
        // close the existing machine window first so PlaceMenu opens a brand-new
        // WebView configured with `usesDevice = true`.
        if app.windows.count > 1 {
            app.windows.firstMatch.click()
            app.typeKey("w", modifierFlags: [.command, .shift])
        }
        element("place-menu").click()
        let newPlaceWin = app.menuItems.containing(NSPredicate(format: "title CONTAINS 'Lab Server'")).firstMatch
        waitFor(newPlaceWin, timeout: 5)
        newPlaceWin.click()

        // Ensure we open device-check.ipynb in a fresh machine window (close old machine window or use File > New Window).
        let devRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'device-check.ipynb' OR value == 'device-check.ipynb' OR title == 'device-check.ipynb'"))
            .firstMatch
        waitFor(devRow, timeout: 15)
        devRow.click()
        waitForNotebookOpen(timeout: 20)
        element("run-button").click()

        let deviceAlertText = app.descendants(matching: .any).containing(
            NSPredicate(format: "label CONTAINS 'A cell on Lab Server asks to use this device'")
        ).firstMatch
        waitFor(deviceAlertText, timeout: 20)
        app.buttons["OK"].firstMatch.click()
        waitForTextInWebView("DEVICE_OK", timeout: 15)

        // Run second cell (clipboard.readText) and test Don't Allow prompt (#877).
        element("run-button").click()
        let clipPrompt = app.descendants(matching: .any).containing(
            NSPredicate(format: "label CONTAINS 'asks to read your clipboard'")
        ).firstMatch
        waitFor(clipPrompt, timeout: 20)
        app.buttons["Don’t Allow"].firstMatch.click()
        waitForTextInWebView("CLIP_ERR:denied", timeout: 15)
    }

    func testRemovedRemoteMachineTerminalPlusMenuDisablesNewTerminal() throws {
        launchApp(
            remoteURL: server.urlString,
            remoteToken: server.token,
            remoteName: "Lab Server",
            windowSize: "1200x820"
        )
        waitFor(element("folder-sidebar"), timeout: 25)

        // Open connected machine window first.
        let placeMenu = element("place-menu")
        waitFor(placeMenu, timeout: 15)
        placeMenu.click()
        app.menuItems.containing(NSPredicate(format: "title CONTAINS 'Lab Server'")).firstMatch.click()
        RunLoop.current.run(until: Date().addingTimeInterval(1.0))

        // Remove the remote from Settings > Remotes so the open machine window has no active remote (#860).
        app.typeKey(",", modifierFlags: .command)
        let settingsWin = app.windows["Settings"].firstMatch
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

        // Open panel in machine window and click +: New Terminal should be disabled (#860).
        app.menuBars.menuBarItems["View"].menuItems["Show Terminal Panel"].click()
        waitFor(element("bottom-panel"), timeout: 10)
        element("bottom-panel-new-terminal").click()
        let item = app.menuItems["New Terminal"].firstMatch
        waitFor(item, timeout: 5)
        XCTAssertFalse(item.isEnabled, "New Terminal should be dimmed after remote is removed")
    }
}
#endif
