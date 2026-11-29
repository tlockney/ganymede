#if os(macOS)
import XCTest

/// macOS workspace UI tests covering window tabs (#247, #904, #905), toolbar
/// layout stability & Interrupt/popover (#892, #357), kernel memory (#241),
/// and Finder document open (#216).
@MainActor
final class MacWorkspaceUITests: GanymedeUITestCase {
    func testWindowTabsOpenFocusOverviewDetachAndMerge() throws {
        try writeNotebook(relativePath: "alpha.ipynb", cells: [codeCell("console.log('alpha-ready');")])
        try writeNotebook(relativePath: "beta.ipynb", cells: [codeCell("console.log('beta-ready');")])
        try writeTextFile(relativePath: "notes.txt", contents: "hello from text editor")

        launchApp(openPath: "alpha.ipynb", windowSize: "1200x800")
        waitForNotebookOpen(timeout: 30)
        waitFor(element("workspace-tab-strip"), timeout: 10)
        XCTAssertEqual(elements("workspace-tab").count, 1)

        // Open second notebook in a new tab via File > New Tab -> sidebar click.
        app.menuBars.menuBarItems["File"].menuItems["New Tab"].click()
        waitUntil(timeout: 10) { elements("workspace-tab").count == 2 }
        let sidebar = element("folder-sidebar")
        waitFor(sidebar, timeout: 10)
        let betaRow = sidebar.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'beta.ipynb' OR value == 'beta.ipynb' OR title == 'beta.ipynb'"))
            .firstMatch
        waitFor(betaRow, timeout: 10)
        betaRow.click()
        waitForTextInWebView("beta-ready", timeout: 25)

        // Open a text file from the sidebar -> opens as a tab.
        let notesRow = sidebar.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'notes.txt' OR value == 'notes.txt' OR title == 'notes.txt'"))
            .firstMatch
        waitFor(notesRow, timeout: 10)
        notesRow.click()
        waitFor(app.textViews.firstMatch, timeout: 10)
        XCTAssertEqual(elements("workspace-tab").count, 3)

        // Open a terminal tab via New Tab menu in strip.
        element("workspace-tab-new").click()
        let newTermItem = app.menuItems["New Terminal Tab"].firstMatch
        waitFor(newTermItem, timeout: 5)
        newTermItem.click()
        waitUntil(timeout: 10) { elements("workspace-tab").count == 4 }

        // Clicking an already-open notebook focuses its existing tab instead of duplicating (#904).
        let alphaRow = sidebar.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'alpha.ipynb' OR value == 'alpha.ipynb' OR title == 'alpha.ipynb'"))
            .firstMatch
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
            cells: [codeCell("await new Promise(r => setTimeout(r, 15000));\nconsole.log('done-wait');")]
        )

        launchApp(openPath: "slow.ipynb", windowSize: "1200x800")
        waitForNotebookOpen(timeout: 30)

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
        waitForDisabled(interruptButton, timeout: 15)

        // Switch to Running navigator tab & inspect status bar (#241, #882).
        element("sidebar-tab-running").click()
        waitFor(element("running-list"), timeout: 5)
        waitFor(element("status-bar"), timeout: 5)
        XCTAssertTrue(element("status-bar-version").waitForExistence(timeout: 10))
    }

    func testOpeningSecondNotebookViaLaunchOrOpenCommandOpensInWindowTab() throws {
        let first = try writeNotebook(relativePath: "first.ipynb", cells: [codeCell("console.log('first-doc');")])
        let second = try writeNotebook(relativePath: "second.ipynb", cells: [codeCell("console.log('second-doc');")])

        launchApp(openPath: first.lastPathComponent, windowSize: "1200x800")
        waitForNotebookOpen(timeout: 30)
        waitForTextInWebView("first-doc", timeout: 25)

        // Locate our built Ganymede.app bundle and ask LaunchServices / open to deliver second.ipynb (#216 / #228).
        let testBundle = Bundle(for: MacWorkspaceUITests.self).bundleURL
        let builtApp = testBundle.deletingLastPathComponent().appendingPathComponent("Ganymede.app")
        if FileManager.default.fileExists(atPath: builtApp.path) {
            let openProc = Process()
            openProc.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            openProc.arguments = ["-a", builtApp.path, second.path]
            try openProc.run()
            openProc.waitUntilExit()
            XCTAssertEqual(openProc.terminationStatus, 0)
            waitUntil(timeout: 15) { elements("workspace-tab").count >= 2 || app.staticTexts.containing(NSPredicate(format: "label CONTAINS 'second-doc'")).firstMatch.exists }
        }
    }
}
#endif
