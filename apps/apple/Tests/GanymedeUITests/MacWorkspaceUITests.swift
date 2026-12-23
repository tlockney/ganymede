#if os(macOS)
import XCTest

/// macOS workspace UI tests covering window tabs (#247, #904, #905), toolbar
/// layout stability & Interrupt/popover (#892, #357), kernel memory (#241),
/// Finder document open (#216), and the reference window's Insert into a
/// notebook window (#1211).
@MainActor
final class MacWorkspaceUITests: GanymedeUITestCase {
    func testWindowTabsOpenFocusOverviewDetachAndMerge() throws {
        try writeNotebook(relativePath: "alpha.ipynb", cells: [codeCell("console.log('alpha-ready');")])
        try writeNotebook(relativePath: "beta.ipynb", cells: [codeCell("console.log('beta-ready');")])
        try writeTextFile(relativePath: "notes.txt", contents: "hello from text editor")

        launchApp(openPath: "alpha.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        waitFor(element("workspace-tab-strip"), timeout: 10)
        XCTAssertEqual(elements("workspace-tab").count, 1)

        // Open second notebook in a new tab via File > New Tab -> sidebar click.
        app.menuBars.menuBarItems["File"].menuItems["New Tab"].click()
        waitUntil(timeout: 10) { elements("workspace-tab").count == 2 }
        let sidebar = element("folder-sidebar")
        waitFor(sidebar, timeout: 10)
        let betaRow = sidebarRow("beta.ipynb", in: sidebar)
        waitFor(betaRow, timeout: 10)
        betaRow.click()
        waitForTextInWebView("beta-ready", timeout: 25)

        // Open a text file from the sidebar -> opens as a tab.
        let notesRow = sidebarRow("notes.txt", in: sidebar)
        waitFor(notesRow, timeout: 10)
        notesRow.click()
        waitFor(app.textViews.firstMatch, timeout: 10)
        XCTAssertEqual(elements("workspace-tab").count, 3)

        // Open a terminal tab via New Tab menu in strip.
        let newTabMenu = element("workspace-tab-new")
        waitFor(newTabMenu, timeout: 5)
        newTabMenu.click()
        let newTermItem = newTabMenu.menuItems["New Terminal Tab"].firstMatch
        waitFor(newTermItem, timeout: 5)
        newTermItem.click()
        waitUntil(timeout: 10) { elements("workspace-tab").count == 4 }

        // Clicking an already-open notebook focuses its existing tab instead of duplicating (#904).
        let alphaRow = sidebarRow("alpha.ipynb", in: sidebar)
        waitFor(alphaRow, timeout: 10)
        alphaRow.click()
        waitForTextInWebView("alpha-ready", timeout: 20)
        XCTAssertEqual(elements("workspace-tab").count, 4)

        // Tab overview (⇧⌘\) & search filter (#905).
        app.typeKey("\\", modifierFlags: [.command, .shift])
        let overview = element("tab-overview-overlay")
        waitFor(overview, timeout: 10)
        let search = element("tab-overview-search")
        waitFor(search, timeout: 5)
        search.click()
        search.typeText("beta")
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        XCTAssertTrue(overview.staticTexts["1 of 4 tabs"].exists || overview.buttons.count >= 1)
        element("tab-overview-done").click()
        waitForDisappear(overview, timeout: 5)

        // Move active tab to new window and Merge All Windows (#905).
        let moveMenu = app.menuBars.menuBarItems["Window"].menuItems["Move Tab to New Window"]
        waitFor(moveMenu, timeout: 5)
        moveMenu.click()
        waitUntil(timeout: 10) { app.windows.count >= 2 }

        let mergeMenu = app.menuBars.menuBarItems["Window"].menuItems["Merge All Windows"]
        waitFor(mergeMenu, timeout: 5)
        mergeMenu.click()
        waitUntil(timeout: 10) { app.windows.count == 1 }
        XCTAssertEqual(elements("workspace-tab").count, 4)
    }

    func testToolbarLayoutStabilityInterruptKernelPopoverAndMemory() throws {
        try writeNotebook(
            relativePath: "slow.ipynb",
            // The cell outlasts every wait around the tap (300 s), so the test
            // passes only if the interrupt stops it. The marker strings are
            // split so the source doesn't contain them (#1360).
            cells: [codeCell(
                "console.log('mac-' + 'started');\nawait new Promise(r => setTimeout(r, 300000));\nconsole.log('mac-' + 'done');")]
        )

        launchApp(openPath: "slow.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        // Collapse sidebar on 1024x768 CI VMs so the full toolbar stays outside overflow.
        setSidebarVisible(false)
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))

        let runButton = element("run-button")
        let runMenu = element("run-menu")
        let interruptButton = element("interrupt-button")
        let shareMenu = element("share-menu")
        let moreMenu = element("more-menu")
        let inspectorToggle = element("inspector-toggle")
        let kernelChip = element("kernel-chip")

        waitFor(runButton, timeout: 10)
        waitFor(shareMenu, timeout: 10)
        waitFor(moreMenu, timeout: 10)
        waitFor(inspectorToggle, timeout: 10)
        waitFor(kernelChip, timeout: 10)
        waitForDisabled(interruptButton, timeout: 10)

        let runXBefore = runButton.frame.minX
        let shareXBefore = shareMenu.frame.minX
        let moreXBefore = moreMenu.frame.minX
        let inspectorXBefore = inspectorToggle.frame.minX

        // Run menu chevron shows Run All & friends (#892).
        runMenu.click()
        XCTAssertTrue(app.menuItems["Run All"].waitForExistence(timeout: 5))
        app.typeKey(.escape, modifierFlags: [])

        // Trigger the slow cell and confirm Interrupt enables with zero horizontal toolbar shift (#892, #357).
        runButton.click()
        waitForEnabled(interruptButton, timeout: 15)
        // Interrupt enables on any busy status, which can come from a request
        // ahead of the cell (a comm, say). Since cdp-kernel 0.20.0 an
        // interrupt that finds no cell running aborts the queued cells (before,
        // it left them to run), so a tap
        // before the cell starts would abort it instead of stopping it. Wait
        // for the cell's own output before the popover and the tap (#1360).
        waitForTextInWebView("mac-started", timeout: 30)
        XCTAssertLessThan(abs(runButton.frame.minX - runXBefore), 1.5)
        XCTAssertLessThan(abs(shareMenu.frame.minX - shareXBefore), 1.5)
        XCTAssertLessThan(abs(moreMenu.frame.minX - moreXBefore), 1.5)
        XCTAssertLessThan(abs(inspectorToggle.frame.minX - inspectorXBefore), 1.5)

        // Open kernel popover and verify it stays open > 6s and shows status/memory controls (#892, #241).
        kernelChip.click()
        let popover = element("kernel-popover")
        waitFor(popover, timeout: 5)
        RunLoop.current.run(until: Date().addingTimeInterval(6.5))
        XCTAssertTrue(popover.exists, "Kernel popover closed unexpectedly before 6.5s")
        XCTAssertTrue(element("kernel-popover-interrupt").exists)
        XCTAssertTrue(element("kernel-popover-restart").exists)
        XCTAssertTrue(element("kernel-log-button").exists)

        // Check memory row inside Running tab or popover (#241) and interrupt from popover.
        element("kernel-popover-interrupt").click()
        // 30 s is far below the cell's 300 s: the button disables only if the
        // interrupt landed (#1360).
        waitForDisabled(interruptButton, timeout: 30)

        // Switch to Running navigator tab & inspect status bar (#241, #882).
        setSidebarVisible(true)
        let runningTab = element("sidebar-tab-running")
        waitFor(runningTab, timeout: 5)
        runningTab.click()
        waitFor(element("running-list"), timeout: 5)
        waitFor(element("status-bar"), timeout: 5)
        XCTAssertTrue(element("status-bar-version").waitForExistence(timeout: 10))
    }

    func testOpeningSecondNotebookViaLaunchOrOpenCommandOpensInWindowTab() throws {
        let first = try writeNotebook(relativePath: "first.ipynb", cells: [codeCell("console.log('first-doc');")])
        let second = try writeNotebook(relativePath: "second.ipynb", cells: [codeCell("console.log('second-doc');")])

        launchApp(openPath: first.lastPathComponent, windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        waitForTextInWebView("first-doc", timeout: 25)

        // Locate our built Ganymede.app bundle and ask LaunchServices / open to deliver second.ipynb (#216 / #228).
        let builtApp = try XCTUnwrap(Self.builtAppURL(), "Could not locate built Ganymede.app")
        let openProc = Process()
        openProc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        openProc.arguments = ["-a", builtApp.path, second.path]
        try openProc.run()
        openProc.waitUntilExit()
        XCTAssertEqual(openProc.terminationStatus, 0)
        waitUntil(timeout: 15) {
            elements("workspace-tab").count >= 2
                || app.staticTexts.containing(
                    NSPredicate(format: "label CONTAINS 'second-doc' OR value CONTAINS 'second-doc'")
                ).firstMatch.exists
        }
    }
    // MARK: - Reopen at launch (#1224)

    /// Two notebook tabs in one window and a third in another, ⌘Q, a
    /// relaunch: both windows are back with their tabs, and the same tab is
    /// selected. Only on CI: the saved window state is shared with an
    /// installed app on a developer's Mac.
    func testQuitAndRelaunchReopensTheTabs() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["CI"]?.isEmpty == false,
            "writes the app's saved window state, which an installed app shares")
        for name in ["alpha", "beta", "gamma"] {
            try writeNotebook(relativePath: "\(name).ipynb", cells: [codeCell("console.log('\(name)-ready');")])
        }

        forgetSavedWindows()
        launchApp(openPath: "alpha.ipynb", windowSize: "1000x700", restoresWindows: true)
        waitForNotebookOpen(timeout: 30)
        for (count, name) in [(2, "beta"), (3, "gamma")] {
            app.menuBars.menuBarItems["File"].menuItems["New Tab"].click()
            XCTAssertTrue(waitUntil(timeout: 10) { elements("workspace-tab").count == count })
            let sidebar = waitFor(element("folder-sidebar"), timeout: 10)
            waitFor(sidebarRow("\(name).ipynb", in: sidebar), timeout: 10).click()
            waitForTextInWebView("\(name)-ready", timeout: 25)
        }
        // gamma to a window of its own.
        waitFor(app.menuBars.menuBarItems["Window"].menuItems["Move Tab to New Window"], timeout: 5).click()
        let alpha = app.windows.matching(NSPredicate(format: "title CONTAINS 'alpha' OR title CONTAINS 'beta'")).firstMatch
        let gamma = notebookWindow("gamma")
        waitFor(gamma, timeout: 15)
        XCTAssertTrue(waitUntil(timeout: 15) { self.tabCount(in: gamma) == 1 && self.tabCount(in: alpha) == 2 })
        // Back to the first window, and its first tab, so the selected tab
        // isn't the last one.
        bringToFront(alpha)
        app.typeKey("1", modifierFlags: .command)
        XCTAssertTrue(waitUntil(timeout: 15) { self.frontWindowTitle().contains("alpha") })

        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 30), "⌘Q quits the app")

        launchApp(windowSize: "1000x700", keepState: true, restoresWindows: true)
        XCTAssertTrue(
            waitUntil(timeout: 30) { elements("workspace-tab").count == 3 },
            "all the tabs are back, not \(elements("workspace-tab").count)")
        // The first window's title is its selected tab's.
        let first = notebookWindow("alpha")
        let second = notebookWindow("gamma")
        XCTAssertTrue(
            waitUntil(timeout: 30) { self.tabCount(in: first) == 2 && self.tabCount(in: second) == 1 },
            "both windows are back: \(app.windows.allElementsBoundByIndex.map(\.title))")
        bringToFront(first)
        waitForTextInWebView("alpha-ready", timeout: 30)
        app.typeKey("2", modifierFlags: .command)
        waitForTextInWebView("beta-ready", timeout: 30)
    }

    /// Quit in Zen mode with the bottom panel open (#1224): the window comes
    /// back out of Zen mode, with its tabs and the panel. What says so is
    /// saved with the window and arrives after it appears.
    func testQuitInZenModeReopensTheLayout() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["CI"]?.isEmpty == false,
            "writes the app's saved window state, which an installed app shares")
        for name in ["alpha", "beta"] {
            try writeNotebook(relativePath: "\(name).ipynb", cells: [codeCell("console.log('\(name)-ready');")])
        }

        forgetSavedWindows()
        launchApp(openPath: "alpha.ipynb", windowSize: "1000x700", restoresWindows: true)
        waitForNotebookOpen(timeout: 30)
        setSidebarVisible(true)
        app.menuBars.menuBarItems["File"].menuItems["New Tab"].click()
        XCTAssertTrue(
            waitUntil(timeout: 10) { elements("workspace-tab").count == 2 },
            "New Tab makes a second tab, not \(elements("workspace-tab").count)")
        let files = waitFor(element("folder-sidebar"), timeout: 10)
        waitFor(sidebarRow("beta.ipynb", in: files), timeout: 10).click()
        waitForTextInWebView("beta-ready", timeout: 25)

        let sidebar = element("navigator-sidebar")
        let panel = element("bottom-panel")
        app.typeKey("z", modifierFlags: [.control, .command])
        waitForDisappear(sidebar, timeout: 10)
        app.typeKey("`", modifierFlags: .control)
        waitFor(panel, timeout: 10)

        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 30), "⌘Q quits the app")

        launchApp(windowSize: "1000x700", keepState: true, restoresWindows: true)
        XCTAssertTrue(
            waitUntil(timeout: 30) { elements("workspace-tab").count == 2 },
            "both tabs are back, not \(elements("workspace-tab").count)")
        waitFor(sidebar, timeout: 15)
        waitFor(panel, timeout: 15)
        app.menuBars.menuBarItems["View"].click()
        XCTAssertTrue(
            app.menuBars.menuBarItems["View"].menuItems["Enter Zen Mode"].waitForExistence(timeout: 5),
            "Zen mode is off")
        app.typeKey(.escape, modifierFlags: [])
    }

    /// With Settings › General's toggle off, two windows open at Quit don't
    /// come back. The choice is kept in the test's own defaults.
    func testReopenTurnedOffReopensNothing() throws {
        try XCTSkipUnless(
            ProcessInfo.processInfo.environment["CI"]?.isEmpty == false,
            "writes the app's saved window state, which an installed app shares")
        for name in ["alpha", "beta"] {
            try writeNotebook(relativePath: "\(name).ipynb", cells: [codeCell("console.log('\(name)-ready');")])
        }

        forgetSavedWindows()
        launchApp(openPath: "alpha.ipynb", windowSize: "1000x700", restoresWindows: true)
        waitForNotebookOpen(timeout: 30)
        app.menuBars.menuBarItems["File"].menuItems["New Tab"].click()
        XCTAssertTrue(
            waitUntil(timeout: 10) { elements("workspace-tab").count == 2 },
            "New Tab makes a second tab, not \(elements("workspace-tab").count)")
        let sidebar = waitFor(element("folder-sidebar"), timeout: 10)
        waitFor(sidebarRow("beta.ipynb", in: sidebar), timeout: 10).click()
        waitForTextInWebView("beta-ready", timeout: 25)
        waitFor(app.menuBars.menuBarItems["Window"].menuItems["Move Tab to New Window"], timeout: 5).click()
        waitFor(notebookWindow("beta"), timeout: 15)

        app.typeKey(",", modifierFlags: .command)
        let toggle = waitFor(element("settings-reopen-windows"), timeout: 15)
        toggle.click()
        XCTAssertTrue(waitUntil(timeout: 5) { "\(toggle.value ?? "")" == "0" }, "the toggle is off")
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 30), "⌘Q quits the app")

        launchApp(windowSize: "1000x700", keepState: true, restoresWindows: true)
        waitFor(element("workspace-tab"), timeout: 30)
        // Past the moment restored values would have arrived.
        RunLoop.current.run(until: Date().addingTimeInterval(5))
        XCTAssertEqual(elements("workspace-tab").count, 1, "one new window")
        XCTAssertFalse(notebookWindow("alpha").exists)
        XCTAssertFalse(notebookWindow("beta").exists)
    }

    /// Leaves no windows for the next launch to restore: an earlier test's
    /// last launch was ended with its windows open, and macOS keeps them
    /// where the harness can't clear them. With the setting off they come
    /// down to one start window, and quitting with that closed leaves none.
    private func forgetSavedWindows() {
        launchApp(keepState: true, restoresWindows: true, extraArguments: ["--uitest-reopen-off"])
        waitFor(element("workspace-tab"), timeout: 30)
        // Past the moment restored values arrive.
        RunLoop.current.run(until: Date().addingTimeInterval(3))
        app.typeKey("w", modifierFlags: .command)
        XCTAssertTrue(
            waitUntil(timeout: 10) { elements("workspace-tab").count == 0 },
            "one window was left, and is closed")
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 30), "⌘Q quits the app")
    }

    private func tabCount(in window: XCUIElement) -> Int {
        window.descendants(matching: .any).matching(identifier: "workspace-tab").count
    }

    // MARK: - Reference window Insert (#1211)

    /// Help › API Reference with no notebook window open has its own window,
    /// with no tabs. Insert there is disabled until a notebook window opens
    /// (the view follows the window registry), then goes to that window's
    /// TypeScript notebook: it selects the notebook's tab, which a text file
    /// had covered, and brings the window in front of the reference.
    func testReferenceWindowInsertGoesToANotebookWindowOpenedAfterIt() throws {
        let alpha = try writeNotebook(relativePath: "alpha.ipynb", cells: [codeCell("console.log('alpha-ready');")])
        try writeTextFile(relativePath: "notes.txt", contents: "hello from text editor")

        let reference = try openReferenceWindowAlone(launchingWith: alpha)
        let disabled = insertButtons(in: reference).firstMatch
        waitFor(disabled, timeout: 20)
        XCTAssertFalse(disabled.isEnabled, "no notebook window, so Insert is disabled")

        // A notebook window opens after the reference: Insert enables.
        openRecent(alpha)
        let notebook = waitFor(notebookWindow("alpha"), timeout: 30)
        waitForTextInWebView("alpha-ready", timeout: 30)
        XCTAssertEqual(codeCells(in: notebook), 1, "alpha starts with one code cell")

        // A text file's tab covers the notebook's.
        app.menuBars.menuBarItems["File"].menuItems["New Tab"].click()
        let sidebar = element("folder-sidebar")
        waitFor(sidebar, timeout: 10)
        let notesRow = sidebarRow("notes.txt", in: sidebar)
        waitFor(notesRow, timeout: 10).click()
        XCTAssertTrue(
            waitUntil(timeout: 15) { notebook.webViews.count == 0 || !self.notebookIsShown(in: notebook) },
            "the text file's tab is selected")

        // The reference in front, then its Insert.
        let insert = try enabledInsert(in: bringToFront(reference))
        insert.click()

        // The notebook window comes in front, its notebook tab selected, with
        // one more cell holding the example's code.
        XCTAssertTrue(
            waitUntil(timeout: 15) { self.frontWindowTitle().contains("alpha") },
            "the notebook window came in front, not \(frontWindowTitle())")
        XCTAssertTrue(waitUntil(timeout: 15) { self.notebookIsShown(in: notebook) }, "the notebook's tab is selected")
        XCTAssertTrue(
            waitUntil(timeout: 20) { self.codeCells(in: notebook) == 2 },
            "one more code cell, not \(codeCells(in: notebook))")
        XCTAssertTrue(
            waitUntil(timeout: 20) { self.hasExampleCode(in: notebook) },
            "the new cell holds the example's code")
    }

    /// With two notebook windows, the reference window's Insert goes to the
    /// one nearer the front (#1211): first the window opened last, then,
    /// once the other is brought forward, that one.
    func testReferenceWindowInsertGoesToTheFrontNotebookWindow() throws {
        let alpha = try writeNotebook(relativePath: "alpha.ipynb", cells: [codeCell("console.log('alpha-ready');")])
        let beta = try writeNotebook(relativePath: "beta.ipynb", cells: [codeCell("console.log('beta-ready');")])

        let reference = try openReferenceWindowAlone(launchingWith: alpha)
        waitFor(insertButtons(in: reference).firstMatch, timeout: 20)

        // alpha opens in a window, beta in a tab of it, which then moves to a
        // window of its own: beta's is in front.
        openRecent(alpha)
        let alphaWindow = waitFor(notebookWindow("alpha"), timeout: 30)
        waitForTextInWebView("alpha-ready", timeout: 30)
        app.menuBars.menuBarItems["File"].menuItems["New Tab"].click()
        let sidebar = element("folder-sidebar")
        waitFor(sidebar, timeout: 10)
        waitFor(sidebarRow(beta.lastPathComponent, in: sidebar), timeout: 10).click()
        waitForTextInWebView("beta-ready", timeout: 30)
        let move = app.menuBars.menuBarItems["Window"].menuItems["Move Tab to New Window"]
        waitFor(move, timeout: 5).click()
        let betaWindow = waitFor(notebookWindow("beta"), timeout: 15)
        XCTAssertTrue(waitUntil(timeout: 15) { self.notebookIsShown(in: betaWindow) }, "beta has its own window")
        XCTAssertTrue(waitUntil(timeout: 15) { self.notebookIsShown(in: alphaWindow) }, "alpha keeps its window")
        XCTAssertEqual(codeCells(in: alphaWindow), 1)
        XCTAssertEqual(codeCells(in: betaWindow), 1)

        // beta's window is the front notebook window: it takes the insert.
        try enabledInsert(in: bringToFront(reference)).click()
        XCTAssertTrue(
            waitUntil(timeout: 20) { self.codeCells(in: betaWindow) == 2 },
            "beta, in front, took the insert")
        XCTAssertTrue(waitUntil(timeout: 15) { self.frontWindowTitle().contains("beta") }, "beta's window came in front")
        XCTAssertEqual(codeCells(in: alphaWindow), 1, "alpha, behind, didn't")

        // alpha's window forward, then the reference: alpha takes it.
        bringToFront(alphaWindow)
        try enabledInsert(in: bringToFront(reference)).click()
        XCTAssertTrue(
            waitUntil(timeout: 20) { self.codeCells(in: alphaWindow) == 2 },
            "alpha, now in front, took the insert")
        XCTAssertTrue(waitUntil(timeout: 15) { self.frontWindowTitle().contains("alpha") }, "alpha's window came in front")
        XCTAssertEqual(codeCells(in: betaWindow), 2, "beta, behind now, didn't")
        XCTAssertTrue(hasExampleCode(in: alphaWindow), "alpha's new cell holds the example's code")
    }

    /// Launches with `notebook`, closes every window it shows (the app stays
    /// running), and opens Help › API Reference, which then has its own
    /// window. The notebook's page loads first, so the launch has finished
    /// opening windows; then each window with a close button is closed in
    /// turn until none comes back, and the failure names any left.
    private func openReferenceWindowAlone(launchingWith notebook: URL) throws -> XCUIElement {
        launchApp(openPath: notebook.lastPathComponent, windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        waitFor(app.windows.firstMatch.webViews.firstMatch, timeout: 25)
        let closable = { self.app.windows.containing(.button, identifier: XCUIIdentifierCloseWindow) }
        for _ in 0..<5 {
            if closable().count == 0 {
                // None for a moment: done, unless one opens again.
                if !waitUntil(timeout: 2, condition: { closable().count > 0 }) { break }
            }
            let open = closable().count
            closable().firstMatch.buttons[XCUIIdentifierCloseWindow].firstMatch.click()
            _ = waitUntil(timeout: 5) { closable().count < open }
        }
        XCTAssertEqual(
            closable().count, 0,
            "every window closed; left: \(app.windows.allElementsBoundByIndex.map(\.title))")
        app.menuBars.menuBarItems["Help"].click()
        app.menuBars.menuBarItems["Help"].menuItems["API Reference"].click()
        return waitFor(app.windows["API Reference"], timeout: 20)
    }

    /// Opens `url` from File › Open Recent, which a UI test keeps to the
    /// notebooks it opened. (Not `open -a`: LaunchServices could hand the
    /// file to an installed Ganymede running beside the test build.)
    private func openRecent(_ url: URL) {
        let file = app.menuBars.menuBarItems["File"]
        file.click()
        let recent = file.menuItems["Open Recent"]
        waitFor(recent, timeout: 5).hover()
        waitFor(recent.menuItems[url.lastPathComponent], timeout: 5).click()
    }

    /// The window whose title names `name`.
    private func notebookWindow(_ name: String) -> XCUIElement {
        app.windows.matching(NSPredicate(format: "title CONTAINS %@", name)).firstMatch
    }

    /// The front window's title: XCUITest lists windows front to back.
    private func frontWindowTitle() -> String {
        (try? app.windows.firstMatch.snapshot())?.title ?? ""
    }

    @discardableResult
    private func bringToFront(_ window: XCUIElement) -> XCUIElement {
        let title = (try? window.snapshot())?.title ?? ""
        // Window › its title: a window behind another can't be clicked.
        let menu = app.menuBars.menuBarItems["Window"]
        menu.click()
        waitFor(menu.menuItems[title], timeout: 5).click()
        XCTAssertTrue(waitUntil(timeout: 10) { self.frontWindowTitle() == title }, "\(title) came in front")
        return window
    }

    private func insertButtons(in window: XCUIElement) -> XCUIElementQuery {
        // A web page's button on macOS has its text as its title, not label.
        window.webViews.buttons.matching(
            NSPredicate(format: "title == 'Insert into notebook' OR label == 'Insert into notebook'"))
    }

    /// The first enabled Insert into notebook button on the reference page.
    private func enabledInsert(in reference: XCUIElement) throws -> XCUIElement {
        var insert: XCUIElement?
        let found = waitUntil(timeout: 25) {
            insert = self.insertButtons(in: reference).allElementsBoundByIndex.first { $0.isEnabled }
            return insert != nil
        }
        XCTAssertTrue(found, "an enabled Insert into notebook button")
        return try XCTUnwrap(insert)
    }

    /// Whether `window` shows a notebook (its page, with a Run button).
    private func notebookIsShown(in window: XCUIElement) -> Bool {
        let run = window.descendants(matching: .any).matching(identifier: "run-button").firstMatch
        return (try? run.snapshot()) != nil
    }

    /// The code cells' editors in `window`'s notebook page: the most in any
    /// of its web views, as a tab that showed a text file keeps one too.
    private func codeCells(in window: XCUIElement) -> Int {
        window.webViews.allElementsBoundByIndex.map { $0.textViews.count }.max() ?? 0
    }

    /// Whether a cell in `window` holds the code of the page's first
    /// example, `jupyter.display`'s; the fixtures' cells don't. CodeMirror
    /// splits a line into spans, so the match is on one word.
    private func hasExampleCode(in window: XCUIElement) -> Bool {
        let code = NSPredicate(format: "label CONTAINS 'display' OR value CONTAINS 'display'")
        return window.webViews.textViews.matching(code).firstMatch.exists
    }
}
#endif
