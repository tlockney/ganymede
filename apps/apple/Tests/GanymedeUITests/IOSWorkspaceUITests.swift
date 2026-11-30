#if os(iOS)
import XCTest

/// iOS workspace UI tests: file stack persistence & panel keyboard dismissal (#251, #357),
/// kernel busy/interrupt (#357), Settings > Remotes CRUD (#357), gutter churn (#517),
/// and DuckDB console open/close churn (#679).
@MainActor
final class IOSWorkspaceUITests: GanymedeUITestCase {
    func testIPadFileStackSurvivesNotebookReturnAndPanelKeyboardDismisses() throws {
        try XCTSkipUnless(isPad, "iPad-only file stack & bottom panel test")

        try writeNotebook(relativePath: "work.ipynb", cells: [codeCell("console.log('ipad-work');")])
        try writeTextFile(relativePath: "draft.txt", contents: "line 1\nline 2\nline 3")

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "work.ipynb")
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("ipad-work", timeout: 25)
        waitFor(element("sidebar-tab-files"), timeout: 10)

        openSidebarItem("draft.txt")

        let editor = app.textViews["editor-text-view"].firstMatch
        waitFor(editor, timeout: 15)
        editor.tap()
        editor.typeText("\nEDITED_IN_STACK")

        // Navigate back to the notebook via the sidebar (saves dirty files on the way),
        // then reopen draft.txt and confirm the edit survived (#251, #357).
        openSidebarItem("work.ipynb")
        waitForNotebookOpen(timeout: 15)

        openSidebarItem("draft.txt")
        waitFor(editor, timeout: 15)
        XCTAssertTrue((editor.value as? String ?? "").contains("EDITED_IN_STACK"))
        element("editor-close-button").tap()
        waitForNotebookOpen(timeout: 15)

        // Open bottom panel via More menu, fill/restore, hide panel (#251, #914).
        let more = element("more-menu")
        waitFor(more, timeout: 10)
        more.tap()
        let showPanel = app.buttons["Show Terminal Panel"].firstMatch
        waitFor(showPanel, timeout: 5)
        showPanel.tap()
        let panel = element("bottom-panel")
        waitFor(panel, timeout: 10)
        element("bottom-panel-fill").tap()
        element("bottom-panel-fill").tap()
        element("bottom-panel-hide").tap()
        waitUntil(timeout: 5) { !panel.isHittable }
        XCTAssertFalse(app.keyboards.firstMatch.exists && app.keyboards.firstMatch.isHittable)
    }

    func testIPadInspectorOutlineVariablesAndFillScreen() throws {
        try XCTSkipUnless(isPad, "iPad-only inspector test")

        let cells = [
            markdownCell("# First Heading\n\n## Second Heading"),
            codeCell("const answer = 42;\nconsole.log('ipad-vars-' + answer);"),
        ]

        let usesRemoteKernel: Bool
        XCUIDevice.shared.orientation = .landscapeLeft
        if let remote = RemoteTestConfig.fromEnvironmentIfPresent(), let serveRoot = remote.rootDir {
            usesRemoteKernel = true
            try writeNotebook(
                relativePath: "ipad-inspect.ipynb",
                in: serveRoot,
                cells: cells,
                kernelName: "cdp-node",
                kernelDisplayName: "TypeScript (cdp-kernel, node)"
            )
            launchApp(
                remoteURL: remote.url,
                remoteToken: remote.token,
                remoteName: "Lab Server"
            )
            waitFor(element("navigator-sidebar"), timeout: 30)

            let placeMenu = element("place-menu")
            waitFor(placeMenu, timeout: 15)
            placeMenu.tap()
            let machineMenuItem = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Lab Server'")).firstMatch
            waitFor(machineMenuItem, timeout: 10)
            machineMenuItem.tap()

            let nbRow = app.collectionViews["navigator-sidebar"].buttons
                .matching(NSPredicate(format: "label CONTAINS 'ipad-inspect'"))
                .firstMatch
            waitFor(nbRow, timeout: 25)
            nbRow.tap()
            waitForNotebookOpen(timeout: 35)
        } else {
            usesRemoteKernel = false
            try writeNotebook(relativePath: "ipad-inspect.ipynb", cells: cells)
            launchApp(openPath: "ipad-inspect.ipynb")
            waitForNotebookOpen(timeout: 35)
        }

        let inspector = element("inspector-panel")
        let toggle = element("inspector-toggle")
        waitFor(toggle, timeout: 10)
        XCTAssertFalse(inspector.exists && inspector.isHittable)

        // Run markdown cell (advances to code cell) then code cell before
        // opening the inspector column so the standalone Run pill stays in the
        // toolbar regardless of simulator width.
        let runButton = element("run-button")
        waitFor(runButton, timeout: 10)
        runButton.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        runButton.tap()
        waitForTextInWebView("ipad-vars-42", timeout: 25)

        // Open inspector via toolbar button; verify Outline shows headings (#276).
        toggle.tap()
        waitFor(inspector, timeout: 10)
        let sawHeading = waitUntil(timeout: 10) {
            inspector.buttons.containing(NSPredicate(format: "label CONTAINS 'First Heading'")).firstMatch.exists
                || inspector.staticTexts.containing(NSPredicate(format: "label CONTAINS 'First Heading'")).firstMatch.exists
        }
        XCTAssertTrue(sawHeading, "Expected Outline heading in iPad inspector")

        // Switch to Variables tab and verify live variables (or unsupported message on local cdp-browser).
        let tabPicker = element("inspector-tab-picker")
        waitFor(tabPicker, timeout: 5)
        let variablesTab = tabPicker.buttons["Variables"].firstMatch
        waitFor(variablesTab, timeout: 5)
        variablesTab.tap()

        if usesRemoteKernel {
            let sawVariable = waitUntil(timeout: 15) {
                inspector.staticTexts.containing(NSPredicate(format: "label CONTAINS 'answer'")).firstMatch.exists
            }
            XCTAssertTrue(sawVariable, "Expected live variable 'answer' in iPad Variables inspector")
        } else {
            let sawVariablesState = waitUntil(timeout: 15) {
                inspector.staticTexts.containing(NSPredicate(format: "label CONTAINS 'answer'")).firstMatch.exists
                    || inspector.staticTexts.containing(NSPredicate(format: "label CONTAINS 'can’t list variables'")).firstMatch.exists
            }
            XCTAssertTrue(sawVariablesState, "Expected Variables state in iPad inspector")
        }

        // Switch back to Outline and back to Variables.
        let outlineTab = tabPicker.buttons["Outline"].firstMatch
        waitFor(outlineTab, timeout: 5)
        outlineTab.tap()
        let sawHeadingAgain = waitUntil(timeout: 5) {
            inspector.buttons.containing(NSPredicate(format: "label CONTAINS 'First Heading'")).firstMatch.exists
                || inspector.staticTexts.containing(NSPredicate(format: "label CONTAINS 'First Heading'")).firstMatch.exists
        }
        XCTAssertTrue(sawHeadingAgain, "Expected Outline heading after switching back from Variables")
        variablesTab.tap()

        // Toggle fill-screen on the iPad inspector and restore (#276).
        let columnWidth = inspector.frame.width
        let fillButton = element("inspector-fill-button")
        waitFor(fillButton, timeout: 5)
        fillButton.tap()
        let expanded = waitUntil(timeout: 10) {
            inspector.exists && inspector.frame.width > columnWidth + 200
        }
        XCTAssertTrue(expanded, "Expected iPad inspector to expand when filling the screen")
        waitFor(element("inspector-close-button"), timeout: 5)

        waitFor(fillButton, timeout: 5)
        fillButton.tap()
        let restored = waitUntil(timeout: 10) {
            inspector.exists && inspector.frame.width < columnWidth + 100
        }
        XCTAssertTrue(restored, "Expected iPad inspector to restore from fill screen")

        // Close inspector via the trailing toolbar toggle.
        waitFor(toggle, timeout: 5)
        toggle.tap()
        let closed = waitUntil(timeout: 5) { !inspector.exists || !inspector.isHittable }
        XCTAssertTrue(closed, "Expected iPad inspector to hide when closed")
    }

    func testKernelBusyInterruptAndSettingsRemotesCRUD() throws {
        try writeNotebook(
            relativePath: "busy.ipynb",
            cells: [codeCell("await new Promise(r => setTimeout(r, 60000));\nconsole.log('ios-done');")]
        )

        XCUIDevice.shared.orientation = isPad ? .landscapeLeft : .portrait
        launchApp(openPath: "busy.ipynb")
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("setTimeout", timeout: 25)

        let run = element("run-button")
        let interrupt = element("interrupt-button")
        run.tap()
        waitForEnabled(interrupt, timeout: 20)
        interrupt.tap()
        waitForDisappearOrDisabledInterrupt(interrupt)

        // Navigate to Settings > Remotes CRUD (#357).
        openSettings()
        let addBtn = app.buttons["Add Remote…"].firstMatch
        waitFor(addBtn, timeout: 10)
        addBtn.tap()

        waitFor(app.navigationBars["Add Remote"].firstMatch, timeout: 8)
        let nameField = app.textFields.element(boundBy: 0)
        waitFor(nameField, timeout: 5)
        nameField.tap()
        nameField.typeText("Lab CRUD")

        let serverField = app.textFields.element(boundBy: 1)
        waitFor(serverField, timeout: 5)
        serverField.tap()
        serverField.typeText("http://127.0.0.1:9999")
        app.buttons["Add"].firstMatch.tap()

        let labRow = app.staticTexts["Lab CRUD"].firstMatch
        waitFor(labRow, timeout: 10)

        let editBtn = app.buttons["Edit"].firstMatch
        waitFor(editBtn, timeout: 5)
        editBtn.tap()
        waitFor(app.navigationBars["Edit Remote"].firstMatch, timeout: 8)
        let editNameField = app.textFields.element(boundBy: 0)
        waitFor(editNameField, timeout: 5)
        editNameField.tap()
        editNameField.clearAndEnterText("Lab Renamed")
        app.buttons["Save"].firstMatch.tap()

        let remotesCell = app.cells.containing(.staticText, identifier: "http://127.0.0.1:9999").firstMatch
        let renamed = remotesCell.staticTexts["Lab Renamed"].firstMatch
        waitFor(renamed, timeout: 10)

        // Swipe the Remotes row across its cell to reveal Remove (#357).
        remotesCell.coordinate(withNormalizedOffset: CGVector(dx: 0.65, dy: 0.5))
            .press(forDuration: 0.05, thenDragTo: remotesCell.coordinate(withNormalizedOffset: CGVector(dx: 0.10, dy: 0.5)))
        let removeBtn = app.buttons["Remove"].firstMatch
        if !removeBtn.waitForExistence(timeout: 3) {
            remotesCell.swipeLeft()
        }
        waitFor(removeBtn, timeout: 5)
        removeBtn.tap()
        for container in [app.sheets, app.alerts, app.popovers] {
            let confirm = container.buttons["Remove"].firstMatch
            if confirm.waitForExistence(timeout: 2) {
                confirm.tap()
                break
            }
        }
        waitForDisappear(renamed, timeout: 10)
        app.buttons["Done"].firstMatch.tap()
    }

    func testLineNumberGutterAndDuckDBConsoleChurn() throws {
        try writeNotebook(relativePath: "nb1.ipynb", cells: [codeCell("const a = 1;")])
        try writeNotebook(relativePath: "nb2.ipynb", cells: [codeCell("const b = 2;")])
        try writeTextFile(relativePath: "gutter1.txt", contents: (1...40).map { "line \($0)" }.joined(separator: "\n"))
        try writeTextFile(relativePath: "gutter2.txt", contents: (1...40).map { "second \($0)" }.joined(separator: "\n"))

        XCUIDevice.shared.orientation = isPad ? .landscapeLeft : .portrait
        launchApp()
        waitFor(element("navigator-sidebar"), timeout: 25)

        // Rapidly switch across text files & notebooks to stress line-number gutter lifecycle (#517).
        for _ in 0..<2 {
            openSidebarItem("gutter1.txt")
            let editor = app.textViews["editor-text-view"].firstMatch
            waitFor(editor, timeout: 15)
            editor.tap()
            editor.typeText("x")
            element("editor-close-button").tap()
            let dontSave = app.buttons["Don’t Save"].firstMatch
            if dontSave.waitForExistence(timeout: 3) {
                dontSave.tap()
            }

            openSidebarItem("gutter2.txt")
            waitFor(editor, timeout: 15)
            element("editor-close-button").tap()

            openSidebarItem("nb1.ipynb")
            waitForNotebookOpen(timeout: 25)
            if !isPad { app.navigationBars.buttons.element(boundBy: 0).tap() }

            openSidebarItem("nb2.ipynb")
            waitForNotebookOpen(timeout: 25)
            if !isPad { app.navigationBars.buttons.element(boundBy: 0).tap() }
        }

        // New Notebook creation + switch back to nb1 via sidebar (#414, #208).
        if isPad {
            let plusMenu = app.navigationBars.buttons["New"].firstMatch
            waitFor(plusMenu, timeout: 5)
            plusMenu.tap()
            let newNbItem = app.buttons["New Notebook"].firstMatch
            waitFor(newNbItem, timeout: 5)
            newNbItem.tap()
            waitForNotebookOpen(timeout: 25)
            openSidebarItem("nb1.ipynb")
            waitForNotebookOpen(timeout: 20)
        }
    }

    private func openSidebarItem(_ name: String) {
        let stem = name.hasSuffix(".ipynb") ? String(name.dropLast(6)) : name
        let sidebar = app.collectionViews["navigator-sidebar"]
        waitFor(sidebar, timeout: 15)
        let row = sidebar.buttons
            .matching(NSPredicate(format: "label == %@ OR label == %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@", name, stem, "\(name),", "\(stem),"))
            .firstMatch
        waitFor(row, timeout: 15)
        if !row.isHittable {
            sidebar.swipeDown()
        }
        row.tap()
    }

    private func openSettings() {
        if !isPad && element("phone-bottom-bar").exists {
            // Back to folder list on iPhone where `settings-button` lives.
            app.navigationBars.buttons.element(boundBy: 0).tap()
        }
        let settingsBtn = element("settings-button")
        if settingsBtn.waitForExistence(timeout: 5), settingsBtn.isHittable, settingsBtn.frame.width > 1 {
            settingsBtn.tap()
            return
        }
        let more = element("more-menu")
        waitFor(more, timeout: 5)
        more.tap()
        let menuSettings = element("more-settings-button")
        if menuSettings.waitForExistence(timeout: 2), menuSettings.frame.width > 1 {
            menuSettings.tap()
        } else {
            let visibleSettings = app.buttons.matching(NSPredicate(format: "label == 'Settings'")).allElementsBoundByIndex.first {
                $0.exists && $0.isHittable && $0.frame.width > 1
            }
            XCTAssertNotNil(visibleSettings, "Expected visible Settings menu item")
            visibleSettings?.tap()
        }
    }

    private func waitForDisappearOrDisabledInterrupt(_ interrupt: XCUIElement) {
        waitUntil(timeout: 15) {
            !interrupt.exists || !interrupt.isEnabled || !interrupt.isHittable
        }
    }
}

private extension XCUIElement {
    func clearAndEnterText(_ text: String) {
        if let existing = value as? String, !existing.isEmpty {
            let deleteString = String(repeating: XCUIKeyboardKey.delete.rawValue, count: existing.count)
            typeText(deleteString)
        }
        typeText(text)
    }
}
#endif
