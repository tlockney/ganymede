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
        let draftURL = try writeTextFile(relativePath: "draft.txt", contents: "line 1\nline 2\nline 3")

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

        // Save the edit before leaving the editor: since #1072 an iPad editor
        // is a tab that stays open with its edits, so the toolbar's Save is
        // what puts the edit on disk.
        let save = element("editor-save-button")
        waitFor(save, timeout: 5)
        save.tap()
        // Check the file on disk rather than the Save button's enabled state,
        // which didn't turn off in time on the CI simulator.
        XCTAssertTrue(
            waitUntil(timeout: 15) {
                ((try? String(contentsOf: draftURL, encoding: .utf8)) ?? "").contains("EDITED_IN_STACK")
            },
            "draft.txt on disk never got the edit after Save"
        )

        // Navigate back to the notebook via the sidebar, then reopen
        // draft.txt and confirm the edit survived (#251, #357).
        openSidebarItem("work.ipynb")
        waitForNotebookOpen(timeout: 15)

        openSidebarItem("draft.txt")
        waitFor(editor, timeout: 15)
        XCTAssertTrue((editor.value as? String ?? "").contains("EDITED_IN_STACK"))
        closeEditor()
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

    func testIPadInspectorVariablesAndFillScreen() throws {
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
        XCTAssertFalse(isHittableNow(inspector))

        // Run markdown cell (advances to code cell) then code cell before
        // opening the inspector column so the standalone Run pill stays in the
        // toolbar regardless of simulator width.
        let runButton = element("run-button")
        waitFor(runButton, timeout: 10)
        runButton.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        runButton.tap()
        waitForTextInWebView("ipad-vars-42", timeout: 25)

        // Open inspector via toolbar button; verify Variables opens directly alongside Agent without Outline (#276, #123).
        toggle.tap()
        waitFor(inspector, timeout: 10)
        let tabPicker = element("inspector-tab-picker")
        waitFor(tabPicker, timeout: 5)
        XCTAssertTrue(tabPicker.buttons["Variables"].firstMatch.exists)
        XCTAssertTrue(tabPicker.buttons["Agent"].firstMatch.exists)
        XCTAssertFalse(tabPicker.buttons["Outline"].firstMatch.exists)
        XCTAssertFalse(inspector.buttons.containing(NSPredicate(format: "label CONTAINS 'First Heading'")).firstMatch.exists)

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
        let closed = waitUntil(timeout: 5) { !isHittableNow(inspector) }
        XCTAssertTrue(closed, "Expected iPad inspector to hide when closed")
    }

    func testKernelBusyInterruptAndSettingsRemotesCRUD() throws {
        try writeNotebook(
            relativePath: "busy.ipynb",
            // The first line prints a marker the source doesn't contain, so
            // the test can see that the cell itself is running.
            cells: [codeCell(
                "console.log('ios-' + 'started');\nawait new Promise(r => setTimeout(r, 300000));\nconsole.log('ios-done');")]
        )

        XCUIDevice.shared.orientation = isPad ? .landscapeLeft : .portrait
        launchApp(openPath: "busy.ipynb")
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("setTimeout", timeout: 25)

        let run = element("run-button")
        let interrupt = element("interrupt-button")
        run.tap()
        // While the in-app kernel runs the cell, one accessibility lookup on
        // the CI simulators can take over 10 s, so 20 s left room for only
        // two checks (#1190, #1230). The cell runs 300 s, longer than both
        // waits, so only Interrupt can stop it in time.
        waitForEnabled(interrupt, timeout: 45)
        // Interrupt enables on any busy status, which can come from a
        // request ahead of the cell on the kernel's queue (a comm, say).
        // Since cdp-kernel 0.20.0 an interrupt that finds no cell running
        // aborts the cells queued behind it (before, it left them to run),
        // so a tap before the cell starts would abort it instead of
        // stopping it. Wait for the cell's own output
        // so the tap stops a running cell.
        waitForTextInWebView("ios-started", timeout: 45)
        interrupt.tap()
        waitForDisappearOrDisabledInterrupt(interrupt)

        // On the iPhone, Back to the folder list, after which the app once
        // stopped going idle for minutes (#1230). A slow Back samples the
        // app's processes before the test fails.
        if !isPad && element("phone-bottom-bar").exists {
            assertQuick("Tapping Back after Interrupt", within: 20) {
                app.navigationBars.buttons.element(boundBy: 0).tap()
            }
        }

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

    /// A cell that keeps a CPU busy (#1230). The in-app kernel runs cells in
    /// a Worker of its hidden web view; a spinning Worker can't take an
    /// interrupt in place, so Interrupt stops the Worker and a new one runs
    /// the next cell. The app must answer quickly all along: while the cell
    /// spins, at Interrupt, after it, and when the iPhone leaves the notebook,
    /// where the app once stopped going idle for minutes.
    func testSpinningCellInterruptKeepsAppResponsive() throws {
        try writeNotebook(
            relativePath: "spin.ipynb",
            // The markers are split so the source doesn't contain them.
            cells: [
                codeCell(
                    "console.log('spin-' + 'started');\nconst end = Date.now() + 300000;\nwhile (Date.now() < end) {}\nconsole.log('spin-done');"),
                codeCell("console.log('after-' + 'interrupt');"),
            ]
        )

        XCUIDevice.shared.orientation = isPad ? .landscapeLeft : .portrait
        launchApp(openPath: "spin.ipynb")
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("Date.now", timeout: 25)

        let run = element("run-button")
        let interrupt = element("interrupt-button")
        run.tap()
        let busy = waitUntil(timeout: 45) { isEnabledNow(interrupt) }
        if !busy { sampleProcesses("spin-not-busy") }
        XCTAssertTrue(busy, "The kernel never went busy after Run")
        expectText("spin-started", timeout: 45, sampling: "spin-no-output")

        // The kernel web view, lent into this page, is out of the tree: its
        // document (titled "Ganymede kernels") isn't there, while the page's
        // own (titled with the notebook's name) still is.
        let kernelPage = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@", "Ganymede kernels")).firstMatch
        let notebookPage = app.webViews.otherElements
            .matching(NSPredicate(format: "label == %@", "spin")).firstMatch
        let pageFound = waitUntil(timeout: 10) { notebookPage.exists }
        let kernelFound = kernelPage.exists
        if !pageFound || kernelFound {
            print("=== #1230 accessibility tree\n\(app.debugDescription)\n=== #1230 end")
        }
        XCTAssertTrue(pageFound, "The notebook page is in the accessibility tree")
        XCTAssertFalse(kernelFound, "The kernel page is in the accessibility tree")

        // While the cell spins: a lookup and an accessibility read.
        assertQuick("Reading Run while the cell spins") { _ = try? run.snapshot() }
        assertQuick("Finding Interrupt while the cell spins") { XCTAssertTrue(interrupt.exists) }

        assertQuick("Tapping Interrupt") { interrupt.tap() }
        let stopped = waitUntil(timeout: 30) { !isEnabledNow(interrupt) }
        if !stopped { sampleProcesses("spin-not-stopped") }
        XCTAssertTrue(stopped, "Interrupt didn't stop the spinning cell")
        assertQuick("Reading Run after Interrupt") { _ = try? run.snapshot() }

        // Run advanced to the second cell; a new Worker runs it.
        assertQuick("Tapping Run after Interrupt") { run.tap() }
        expectText("after-interrupt", timeout: 45, sampling: "spin-no-second-output")
        XCTAssertTrue(waitUntil(timeout: 30) { !isEnabledNow(interrupt) }, "The kernel didn't go idle after the second cell")

        if !isPad {
            // Back to the folder list, where the app once hung (#1230).
            assertQuick("Tapping Back") { app.navigationBars.buttons.element(boundBy: 0).tap() }
            assertQuick("Finding Settings after Back") {
                XCTAssertTrue(element("settings-button").waitForExistence(timeout: 8))
            }
        }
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
            closeEditor()
            let dontSave = app.buttons["Don’t Save"].firstMatch
            if dontSave.waitForExistence(timeout: 3) {
                dontSave.tap()
            }

            openSidebarItem("gutter2.txt")
            waitFor(editor, timeout: 15)
            closeEditor()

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

    /// Waits for `text` anywhere in the app; when it doesn't come, attaches
    /// a screenshot and samples the processes before failing, so the
    /// failure shows whether the app, the page or the kernel was stuck.
    private func expectText(
        _ text: String, timeout: TimeInterval, sampling name: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        let found = waitUntil(timeout: timeout) {
            app.staticTexts.containing(predicate).firstMatch.exists
                || app.textViews.matching(predicate).firstMatch.exists
        }
        if !found {
            let shot = XCTAttachment(screenshot: app.screenshot())
            shot.name = name
            shot.lifetime = .keepAlways
            add(shot)
            sampleProcesses(name)
        }
        XCTAssertTrue(found, "Timed out waiting for '\(text)'", file: file, line: line)
    }

    private func waitForDisappearOrDisabledInterrupt(
        _ interrupt: XCUIElement, file: StaticString = #filePath, line: UInt = #line
    ) {
        let stopped = waitUntil(timeout: 30) { !isEnabledNow(interrupt) }
        XCTAssertTrue(stopped, "Interrupt didn't stop the cell", file: file, line: line)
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
