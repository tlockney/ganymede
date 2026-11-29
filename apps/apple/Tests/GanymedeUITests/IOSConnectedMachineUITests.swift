#if os(iOS)
import XCTest

/// Connected-machine UI tests on iPad and iPhone Simulator (#855, #858, #868, #877)
/// backed by an external `ganymede serve` configured via UITEST_REMOTE_URL/TOKEN.
@MainActor
final class IOSConnectedMachineUITests: GanymedeUITestCase {
    func testConnectedMachineFilesTerminalsLinksAndDevicePrompts() throws {
        let remote = try RemoteTestConfig.fromEnvironment()
        let serveRoot = try XCTUnwrap(remote.rootDir, "UITEST_REMOTE_ROOT is required for fixture setup")

        try writeNotebook(
            relativePath: "sub/next.ipynb",
            in: serveRoot,
            cells: [codeCell("console.log('ios-machine-next');")],
            kernelName: "cdp-node",
            kernelDisplayName: "TypeScript (cdp-kernel, node)"
        )
        try writeNotebook(
            relativePath: "ios-links.ipynb",
            in: serveRoot,
            cells: [
                codeCell("""
                await jupyter.display(
                  jupyter.html`<p><a href="ganymede://open?path=sub/next.ipynb">OpenNext</a></p><p><a href="ganymede://run?path=sub/next.ipynb">RefusedRun</a></p>`
                );
                """),
            ],
            kernelName: "cdp-node",
            kernelDisplayName: "TypeScript (cdp-kernel, node)"
        )
        try writeTextFile(relativePath: "machine-note.txt", in: serveRoot, contents: "from remote machine")
        try writeNotebook(
            relativePath: "ios-device.ipynb",
            in: serveRoot,
            cells: [
                codeCell(Self.remoteDeviceCellHelper + "\n" + """
                try {
                  await invokeRemoteDevice("ui.alert", { message: "ios-remote-alert" });
                  console.log("IOS_DEVICE_OK");
                } catch (err) {
                  console.log("IOS_DEVICE_ERR:" + (err?.message || String(err)));
                }
                """),
            ],
            kernelName: "cdp-node",
            kernelDisplayName: "TypeScript (cdp-kernel, node)"
        )

        XCUIDevice.shared.orientation = isPad ? .landscapeLeft : .portrait
        launchApp(
            remoteURL: remote.url,
            remoteToken: remote.token,
            remoteName: "Lab Server"
        )
        waitFor(element("navigator-sidebar"), timeout: 30)

        // Switch to connected machine place (place-menu popup on iPad, inline row on iPhone).
        if isPad {
            let placeMenu = element("place-menu")
            waitFor(placeMenu, timeout: 15)
            placeMenu.tap()
            let machineMenuItem = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Lab Server'")).firstMatch
            waitFor(machineMenuItem, timeout: 10)
            machineMenuItem.tap()
        } else {
            let machineEntry = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS 'Lab Server' OR title CONTAINS 'Lab Server'"))
                .firstMatch
            waitFor(machineEntry, timeout: 15)
            machineEntry.tap()
        }

        // Verify #855 connected machine text file opens cleanly.
        let noteRow = app.collectionViews["navigator-sidebar"].buttons
            .matching(NSPredicate(format: "label CONTAINS 'machine-note.txt'"))
            .firstMatch
        waitFor(noteRow, timeout: 25)
        noteRow.tap()
        let noteEditor = app.textViews["editor-text-view"].firstMatch
        waitFor(noteEditor, timeout: 15)
        element("editor-close-button").tap()

        // Verify #858 machine terminal menu (no Kernel Log tab on iPad panel).
        if isPad {
            let more = element("more-menu")
            waitFor(more, timeout: 10)
            more.tap()
            let toggle = app.buttons["Show Terminal Panel"].firstMatch
            waitFor(toggle, timeout: 5)
            toggle.tap()
            waitFor(element("bottom-panel"), timeout: 10)
            XCTAssertFalse(element("bottom-panel-tab-kernel-log").exists)
            element("bottom-panel-hide").tap()
        }

        // Verify #877 device off by default -> unavailable.
        let devRow = app.collectionViews["navigator-sidebar"].buttons
            .matching(NSPredicate(format: "label CONTAINS 'ios-device'"))
            .firstMatch
        waitFor(devRow, timeout: 15)
        devRow.tap()
        waitForNotebookOpen(timeout: 30)
        waitForTextInWebView("invokeRemoteDevice", timeout: 25)
        element("run-button").tap()
        waitForTextInWebView("IOS_DEVICE_ERR:unavailable", timeout: 30)

        // Verify #868 ganymede:// links & refusal alert.
        if !isPad {
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        let linksRow = app.collectionViews["navigator-sidebar"].buttons
            .matching(NSPredicate(format: "label CONTAINS 'ios-links'"))
            .firstMatch
        waitFor(linksRow, timeout: 15)
        linksRow.tap()
        waitForNotebookOpen(timeout: 30)
        waitForTextInWebView("jupyter.display", timeout: 25)
        element("run-button").tap()

        let web = app.webViews.firstMatch
        waitFor(web.links["RefusedRun"], timeout: 25)
        web.links["RefusedRun"].tap()
        let refusedAlert = app.alerts.staticTexts.containing(
            NSPredicate(format: "label CONTAINS 'another computer'")
        ).firstMatch
        waitFor(refusedAlert, timeout: 10)
        app.alerts.buttons["OK"].firstMatch.tap()

        web.links["OpenNext"].tap()
        waitForTextInWebView("ios-machine-next", timeout: 25)
    }
}
#endif
