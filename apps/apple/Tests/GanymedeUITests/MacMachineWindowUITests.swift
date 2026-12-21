#if os(macOS)
import AppKit
import XCTest

/// #1199's hand checks of a machine's window on the Mac (#399, #741, #753),
/// against the test server `run-uitests.sh` starts: the place menu, the
/// machine's tab and its menus, Settings › Remotes, Find and Journals, a
/// Finder open, and the machine going down and coming back.
@MainActor
final class MacMachineWindowUITests: MacMachineUITestCase {
    private let machine = MacMachineUITestCase.machineName

    /// The window's subtitle, "on <machine>", as a text in its title bar.
    private var machineSubtitle: XCUIElement {
        app.windows.firstMatch.staticTexts
            .matching(NSPredicate(format: "value == %@", "on \(machine)")).firstMatch
    }

    private func offlineLine() -> XCUIElementQuery {
        element("folder-sidebar").staticTexts
            .matching(NSPredicate(format: "value CONTAINS %@ OR label CONTAINS %@",
                                  "is offline. Reconnecting", "is offline. Reconnecting"))
    }

    private func didntAnswer() -> Bool {
        hasText("didn’t answer", in: app.windows.firstMatch)
    }

    /// Right-clicks `row` and waits for its menu, which every row's has
    /// Rename… in.
    private func rightClickMenu(_ row: XCUIElement) {
        row.rightClick()
        XCTAssertTrue(waitUntil(timeout: 5) { self.contextItem("Rename…").isHittable }, "The row's menu opens")
    }

    /// The open context menu's item titled `title`: the one that shows, as
    /// the menu bar's menus hold items of the same names.
    private func contextItem(_ title: String) -> XCUIElement {
        let all = app.menuItems.matching(NSPredicate(format: "identifier == %@ OR title == %@", title, title))
        return all.allElementsBoundByIndex.first { $0.isHittable } ?? all.firstMatch
    }

    /// Whether the open context menu shows an item titled `title`.
    private func contextOffers(_ title: String) -> Bool {
        app.menuItems.matching(NSPredicate(format: "identifier == %@ OR title == %@", title, title))
            .allElementsBoundByIndex.contains { $0.isHittable }
    }

    /// Writes `sub/inner.ipynb` on the machine and shows it in the Files
    /// tab, both folders expanded.
    private func showInnerNotebook() throws {
        try putFolder("sub")
        try putNotebook("sub/inner.ipynb", cells: [codeCell("1 + 1")])
        expandFolder(showing: "sub")
        let sub = sidebarRow("sub", in: element("folder-sidebar"))
        let inner = sidebarRow("inner.ipynb", in: element("folder-sidebar"))
        if !inner.exists { sub.click() }
        waitFor(inner, timeout: 10)
    }

    // MARK: The place menu and the machine's tab

    /// #1199: the place menu lists This Mac and the machine and says whether
    /// it answers; picking the machine shows its files, not this Mac's, in a
    /// tab with the native sidebar, toolbar, menus and tabs, titled for the
    /// folder with the subtitle "on <machine>"; a machine has no Recents
    /// tab and no Show in Finder.
    func testThePlaceMenuListsTheMachineAndItsTabShowsItsFiles() throws {
        try putNotebook("on-the-machine.ipynb", cells: [codeCell("1")])
        launchWithMachine()
        XCTAssertEqual(placeMenuTitles(), ["This Mac", machine], "The place menu lists This Mac, then the machine")
        XCTAssertTrue(waitUntil(timeout: 10) { self.placeText.hasSuffix(", reachable") },
                      "The place menu says the place answers: \(placeText)")
        // This Mac's window is rooted at this test's folder here.
        let localRoot = rootDir.lastPathComponent
        XCTAssertTrue(sidebarRow(localRoot, in: element("folder-sidebar")).waitForExistence(timeout: 15),
                      "This Mac's window shows this Mac's folder")

        openMachineWindow()
        XCTAssertTrue(waitUntil(timeout: 10) { self.machineSubtitle.exists }, "The window's subtitle is on \(machine)")
        XCTAssertTrue(app.windows.firstMatch.title.hasPrefix(machine), "The title is the folder, the machine's root: \(app.windows.firstMatch.title)")
        XCTAssertTrue(app.descendants(matching: .any)["Machine connected"].exists, "The window says the machine answers")
        expandFolder(showing: "on-the-machine.ipynb")
        XCTAssertFalse(sidebarRow(localRoot, in: element("folder-sidebar")).exists,
                       "The Files tab lists the machine's files, not this Mac's")
        for tab in ["files", "find", "running", "journals"] {
            XCTAssertTrue(element("sidebar-tab-\(tab)").exists, "A machine's window has the \(tab) tab")
        }
        XCTAssertFalse(element("sidebar-tab-recents").exists, "A machine has no Recents tab")
        XCTAssertTrue(element("kernel-chip").exists && element("more-menu").exists, "The native toolbar shows")
        XCTAssertTrue(app.windows.firstMatch.buttons.matching(identifier: "workspace-tab")
            .matching(NSPredicate(format: "label == %@", machine)).firstMatch.exists, "The machine's tab is in the tab bar")

        rightClickMenu(sidebarRow("on-the-machine.ipynb", in: element("folder-sidebar")))
        XCTAssertTrue(contextOffers("Open"), "A machine's notebook has a menu")
        XCTAssertFalse(contextOffers("Show in Finder"), "A machine's notebook isn't offered in Finder")
        app.typeKey(.escape, modifierFlags: [])
    }

    /// #1199: a machine's notebook isn't in File › Open Recent; a notebook of
    /// the same name on this Mac keeps its own entry.
    func testAMachinesNotebookStaysOutOfOpenRecent() throws {
        try writeNotebook(relativePath: "same.ipynb", cells: [codeCell("'here'")])
        try putNotebook("same.ipynb", cells: [codeCell("'there'")])
        launchWithMachine(openPath: "same.ipynb")
        waitForNotebookOpen(timeout: 30)
        XCTAssertEqual(openRecentEntries(named: "same"), 1, "This Mac's notebook is in Open Recent")

        openMachineWindow()
        expandFolder(showing: "same.ipynb")
        sidebarRow("same.ipynb", in: element("folder-sidebar")).doubleClick()
        XCTAssertTrue(waitUntil(timeout: 20) { self.app.windows.firstMatch.title.hasPrefix("same · \(self.machine)") },
                      "The machine's notebook opens: \(app.windows.firstMatch.title)")
        waitForNotebookOpen(timeout: 30)
        XCTAssertEqual(openRecentEntries(named: "same"), 1, "The machine's notebook adds no Open Recent entry")
    }

    private func openRecentEntries(named name: String) -> Int {
        openMenu("File")
        let recent = menuItem("File", "Open Recent")
        waitFor(recent, timeout: 5)
        recent.hover()
        let submenu = recent.menus.firstMatch
        _ = submenu.waitForExistence(timeout: 3)
        let count = submenu.menuItems.matching(NSPredicate(format: "title BEGINSWITH %@", name)).count
        closeMenus()
        return count
    }

    // MARK: Kernels

    /// #1199: Run Kernels On is under Kernel › Advanced on This Mac and not in
    /// the sidebar's foot, and the kernel popover offers Runs On; a
    /// machine's window has neither (where kernels run is This Mac's
    /// setting), and Settings › Remotes still opens.
    func testWhereKernelsRunIsOnlyOfferedOnThisMac() throws {
        try writeNotebook(relativePath: "local.ipynb", cells: [codeCell("1")])
        try putNotebook("remote.ipynb", cells: [codeCell("1")])
        launchWithMachine(openPath: "local.ipynb")
        waitForNotebookOpen(timeout: 30)

        XCTAssertFalse(element("navigator-sidebar").popUpButtons["Run Kernels On"].exists,
                       "Run Kernels On isn't in the sidebar's foot")
        XCTAssertTrue(kernelMenuHasAdvanced(), "This Mac's Kernel menu has Advanced")
        openMenu("Kernel")
        let advanced = menuItem("Kernel", "Advanced")
        advanced.hover()
        XCTAssertTrue(advanced.menuItems["Run Kernels On"].waitForExistence(timeout: 5)
                      || advanced.menus.firstMatch.menuItems["Run Kernels On"].exists,
                      "Kernel › Advanced has Run Kernels On")
        closeMenus()
        XCTAssertTrue(kernelPopoverOffersRunsOn(), "This Mac's kernel popover offers Runs On")

        let settings = openSettings("Remotes")
        XCTAssertTrue(settings.buttons["Add Remote…"].waitForExistence(timeout: 5), "Settings › Remotes opens")
        XCTAssertTrue(settings.staticTexts[machine].exists || settings.descendants(matching: .any)[machine].exists,
                      "Settings › Remotes lists the machine")
        settings.buttons[XCUIIdentifierCloseWindow].click()

        openMachineWindow()
        expandFolder(showing: "remote.ipynb")
        sidebarRow("remote.ipynb", in: element("folder-sidebar")).doubleClick()
        XCTAssertTrue(waitUntil(timeout: 20) { self.app.windows.firstMatch.title.contains("remote") })
        waitForNotebookOpen(timeout: 30)
        XCTAssertFalse(kernelMenuHasAdvanced(), "A machine's Kernel menu has no Advanced")
        XCTAssertFalse(kernelPopoverOffersRunsOn(), "A machine's kernel popover has no Runs On")
    }

    private func kernelMenuHasAdvanced() -> Bool {
        openMenu("Kernel")
        let present = menuItem("Kernel", "Advanced").waitForExistence(timeout: 2)
        closeMenus()
        return present
    }

    private func kernelPopoverOffersRunsOn() -> Bool {
        let chip = element("kernel-chip")
        waitForEnabled(chip, timeout: 20)
        chip.click()
        let popover = element("kernel-popover")
        waitFor(popover, timeout: 10)
        let runsOn = popover.staticTexts
            .matching(NSPredicate(format: "value BEGINSWITH 'Runs On'")).firstMatch.exists
        app.typeKey(.escape, modifierFlags: [])
        waitForDisappear(popover, timeout: 5)
        return runsOn
    }

    // MARK: New tabs and windows

    /// #1199: in a machine's window, File › New Tab (⌘T), the tab bar's + and
    /// File › New Window (⌥⌘N) each open on the same machine.
    func testNewTabsAndWindowsStayOnTheMachine() throws {
        launchWithMachine()
        openMachineWindow()
        let tabs = app.windows.firstMatch.buttons.matching(identifier: "workspace-tab")
        let before = tabs.count

        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(waitUntil(timeout: 10) { tabs.count == before + 1 }, "⌘T opens a tab")
        XCTAssertTrue(waitUntil(timeout: 10) { self.machineSubtitle.exists && self.placeText.contains(self.machine) },
                      "⌘T's tab is on the machine's root: \(app.windows.firstMatch.title)")
        XCTAssertTrue(sidebarRow(folder, in: element("folder-sidebar")).waitForExistence(timeout: 15),
                      "The new tab lists the machine's files")

        let plus = element("workspace-tab-new")
        plus.click()
        let newNotebookTab = app.menuItems["New Notebook Tab"].firstMatch
        waitFor(newNotebookTab, timeout: 5)
        newNotebookTab.click()
        XCTAssertTrue(waitUntil(timeout: 10) { tabs.count == before + 2 }, "The tab bar's + opens a tab")
        XCTAssertTrue(waitUntil(timeout: 10) { self.machineSubtitle.exists }, "The +'s tab is on the machine")

        let windows = app.windows.matching(NSPredicate(format: "title CONTAINS %@", "on \(machine)"))
        app.typeKey("n", modifierFlags: [.command, .option])
        XCTAssertTrue(waitUntil(timeout: 15) { self.app.windows.count == 2 }, "⌥⌘N opens a second window")
        XCTAssertTrue(waitUntil(timeout: 15) { windows.count == 2 },
                      "The second window is on the machine too: \(app.windows.allElementsBoundByIndex.map(\.title))")
    }

    /// #1199: in This Mac's window, New Tab, New Window and New Terminal work
    /// as before, on This Mac.
    func testThisMacsNewTabWindowAndTerminalStillWork() throws {
        launchWithMachine()
        openMenu("File")
        let newTerminal = menuItem("File", "New Terminal")
        waitForEnabled(newTerminal, timeout: 5)
        newTerminal.click()
        let terminalTab = element("bottom-panel").buttons.matching(NSPredicate(format: "label BEGINSWITH 'Terminal'")).firstMatch
        XCTAssertTrue(terminalTab.waitForExistence(timeout: 10), "New Terminal opens a terminal in the panel")
        XCTAssertFalse(terminalTab.label.contains(machine), "The terminal is This Mac's: \(terminalTab.label)")

        let tabs = app.windows.firstMatch.buttons.matching(identifier: "workspace-tab")
        let before = tabs.count
        app.typeKey("t", modifierFlags: .command)
        XCTAssertTrue(waitUntil(timeout: 10) { tabs.count == before + 1 }, "⌘T opens a tab")
        XCTAssertTrue(waitUntil(timeout: 10) { self.placeText.contains("This Mac") }, "The tab is on This Mac")
        XCTAssertFalse(machineSubtitle.exists)

        app.typeKey("n", modifierFlags: [.command, .option])
        XCTAssertTrue(waitUntil(timeout: 15) { self.app.windows.count == 2 }, "⌥⌘N opens a second window")
        XCTAssertFalse(app.windows.matching(NSPredicate(format: "title CONTAINS %@", "on \(machine)")).firstMatch.exists,
                       "Neither window is on the machine")
    }

    // MARK: Settings › Remotes

    /// #1199: with the machine's tab open, a remote added in Settings ›
    /// Remotes shows in the place menu at once and after ⌘R; the editor's
    /// Recent menu then offers the saved address.
    func testARemoteAddedInSettingsShowsInThePlaceMenu() throws {
        launchWithMachine()
        openMachineWindow()
        let settings = openSettings("Remotes")
        settings.buttons["Add Remote…"].click()
        // The editor's fields go by their placeholders: Name, then URL.
        let sheet = settings.sheets.firstMatch
        let name = sheet.textFields.element(boundBy: 0)
        waitFor(name, timeout: 10)
        name.click()
        name.typeText("Second Lab")
        let address = sheet.textFields.element(boundBy: 1)
        address.click()
        address.typeText(remote.url)
        let token = sheet.secureTextFields.firstMatch
        if token.exists {
            token.click()
            token.typeText(remote.token)
        }
        let add = sheet.buttons["Add"].firstMatch
        waitForEnabled(add, timeout: 5)
        add.click()
        waitForDisappear(name, timeout: 15)

        settings.buttons["Add Remote…"].click()
        waitFor(sheet.textFields.element(boundBy: 0), timeout: 10)
        let recentMenu = sheet.menuButtons["Recent"].firstMatch
        XCTAssertTrue(recentMenu.waitForExistence(timeout: 5), "The editor has a Recent menu once an address is saved")
        let tailnet = sheet.menuButtons["Tailnet Device"].firstMatch
        if tailnet.exists {
            // The form's next row: right under Tailnet Device, at its left edge.
            let below = recentMenu.frame.midY - tailnet.frame.midY
            XCTAssertTrue(below > 0 && below < 60, "Recent is the row after Tailnet Device (\(below) pt below)")
            XCTAssertLessThan(abs(recentMenu.frame.minX - tailnet.frame.minX), 4, "Recent lines up with Tailnet Device")
        }
        sheet.buttons["Cancel"].firstMatch.click()
        settings.buttons[XCUIIdentifierCloseWindow].click()

        XCTAssertTrue(placeMenuTitles().contains { $0.hasPrefix("Second Lab") }, "The place menu lists the new remote")
        app.typeKey("r", modifierFlags: .command)
        waitForMachinePlace()
        XCTAssertTrue(placeMenuTitles().contains { $0.hasPrefix("Second Lab") }, "After ⌘R the place menu still lists it")
    }

    // MARK: Find and Journals

    /// #1199: the Find tab finds a machine's files by name, and by contents
    /// with Contents ticked.
    func testFindSearchesTheMachine() throws {
        try putNotebook("findable-name.ipynb", cells: [codeCell("1")])
        try putNotebook("other.ipynb", cells: [codeCell("const zebraquartz = 1")])
        launchWithMachine()
        openMachineWindow()
        element("sidebar-tab-find").click()
        let field = element("find-field")
        waitFor(field, timeout: 10)
        field.click()
        field.typeText("findable-name")
        XCTAssertTrue(waitUntil(timeout: 30) {
            self.textSnapshots("findable-name", in: self.element("navigator-sidebar"))
                .contains { $0.elementType != .textField }
        }, "Find lists the machine's file by name")

        let contents = element("find-contents-toggle")
        if (contents.value as? Int ?? 0) == 0 { contents.click() }
        field.doubleClick()
        field.typeKey("a", modifierFlags: .command)
        field.typeText("zebraquartz")
        XCTAssertTrue(waitUntil(timeout: 20) {
            self.hasText("other", in: self.element("navigator-sidebar"))
        }, "Find with Contents lists the machine's notebook that holds the word")
    }

    /// #1199: ⌥⌘6 shows Journals, which lists a notebook an agent wrote on
    /// the machine with the agent's name, and opens it; with the machine
    /// stopped it says it couldn't list them, and lists them again once it
    /// is back.
    func testJournalsListTheMachinesAgentNotebooksAndRecover() throws {
        try putNotebook("journal-one.ipynb", cells: [markdownCell("# journal-one")])
        try writeAsAgent(inFolder("journal-one.ipynb"), agent: "test-agent", note: "A note from the agent")
        launchWithMachine()
        openMachineWindow()
        app.typeKey("6", modifierFlags: [.command, .option])
        let list = element("journals-navigator")
        waitFor(list, timeout: 10)
        let row = list.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'journal-one'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "Journals lists the agent's notebook")
        XCTAssertTrue(hasText("test-agent", in: list),
                      "The row names the agent")

        try controlServer("stop")
        XCTAssertTrue(waitUntil(timeout: 30) {
            self.hasText("Couldn’t list journals")
        }, "Journals says it couldn't list them while the machine is down")
        try controlServer("start")
        // The server keeps its rooms in memory, so a restarted one has none
        // until the agent writes again.
        try writeAsAgent(inFolder("journal-one.ipynb"), agent: "test-agent", note: "Back again")
        let recovered = waitUntil(timeout: 40) {
            !self.hasText("Couldn’t list journals") && list.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS 'journal-one'")).firstMatch.exists
        }
        XCTAssertTrue(recovered, "Journals lists them again once the machine is back")

        row.click()
        XCTAssertTrue(waitUntil(timeout: 20) { self.app.windows.firstMatch.title.contains("journal-one") },
                      "Clicking the journal opens it: \(app.windows.firstMatch.title)")
        XCTAssertTrue(element("journal-view-picker").waitForExistence(timeout: 20), "It opens in journal view")
    }

    // MARK: Finder

    /// Opens `file` in the app under test as Finder does: LaunchServices
    /// hands it to the running copy. `XCUIApplication.open(_:)` relaunches
    /// the app on macOS 26, and the relaunched copy outlived the test there
    /// and stole the front from the next one. The copy is picked by its
    /// bundle path, never the installed app's, which shares the bundle id.
    private func openFromOutside(_ file: URL) throws {
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: "com.ganymede-server.Ganymede")
            .filter { $0.bundleURL.map { !$0.path.hasPrefix("/Applications/") } ?? false }
        let target = try XCTUnwrap(running.first?.bundleURL, "The app under test is running")
        XCTAssertEqual(running.count, 1, "One copy of the app under test runs: \(running.compactMap(\.bundleURL))")
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        let done = expectation(description: "LaunchServices opened the file")
        NSWorkspace.shared.open([file], withApplicationAt: target, configuration: configuration) { _, error in
            XCTAssertNil(error, "LaunchServices opened the file")
            done.fulfill()
        }
        wait(for: [done], timeout: 15)
    }

    /// #1199: opening a notebook on this Mac from outside the app, as Finder
    /// does, opens it on This Mac even with the machine's tab in front.
    func testAFinderOpenOfALocalNotebookOpensOnThisMac() throws {
        let local = try writeNotebook(relativePath: "from-finder.ipynb", cells: [codeCell("1")])
        launchWithMachine()
        openMachineWindow()
        try openFromOutside(local)
        XCTAssertTrue(waitUntil(timeout: 20) { self.app.windows.firstMatch.title.contains("from-finder") },
                      "The notebook opens: \(app.windows.allElementsBoundByIndex.map(\.title))")
        XCTAssertTrue(waitUntil(timeout: 10) { self.placeText.contains("This Mac") },
                      "It opens on This Mac: \(placeText)")
        XCTAssertFalse(machineSubtitle.exists, "Its window isn't on the machine")
    }

    // MARK: Changing the machine's files

    /// #1199: the sidebar's menus create, rename, duplicate and delete on the
    /// machine; a folder has no Duplicate.
    func testTheSidebarsMenusChangeTheMachinesFiles() throws {
        launchWithMachine()
        openMachineWindow()
        try showInnerNotebook()
        let sidebar = element("folder-sidebar")

        rightClickMenu(sidebarRow("sub", in: sidebar))
        contextItem("New Folder Here").click()
        XCTAssertTrue(waitUntil(timeout: 15) { (self.names(in: self.inFolder("sub"))?.count ?? 0) == 2 },
                      "New Folder Here makes a folder on the machine: \(names(in: inFolder("sub")) ?? [])")

        rightClickMenu(sidebarRow("sub", in: sidebar))
        contextItem("New Notebook Here").click()
        XCTAssertTrue(waitUntil(timeout: 20) {
            (self.names(in: self.inFolder("sub")) ?? []).filter { $0.hasSuffix(".ipynb") }.count == 2
        }, "New Notebook Here makes a notebook on the machine: \(names(in: inFolder("sub")) ?? [])")

        rightClickMenu(sidebarRow("sub", in: sidebar))
        XCTAssertFalse(contextOffers("Duplicate"), "A machine's folder has no Duplicate")
        app.typeKey(.escape, modifierFlags: [])

        rightClickMenu(sidebarRow("inner.ipynb", in: sidebar))
        contextItem("Duplicate").click()
        XCTAssertTrue(waitUntil(timeout: 15) {
            (self.names(in: self.inFolder("sub")) ?? []).filter { $0.hasPrefix("inner") }.count == 2
        }, "Duplicate copies the notebook on the machine: \(names(in: inFolder("sub")) ?? [])")

        rightClickMenu(sidebarRow("inner.ipynb", in: sidebar))
        contextItem("Rename…").click()
        let field = app.dialogs.textFields.firstMatch.exists ? app.dialogs.textFields.firstMatch : app.sheets.textFields.firstMatch
        waitFor(field, timeout: 5)
        field.typeKey("a", modifierFlags: .command)
        field.typeText("renamed.ipynb")
        app.buttons["Rename"].firstMatch.click()
        XCTAssertTrue(waitUntil(timeout: 15) { self.exists(self.inFolder("sub/renamed.ipynb")) && !self.exists(self.inFolder("sub/inner.ipynb")) },
                      "Rename renames on the machine: \(names(in: inFolder("sub")) ?? [])")

        rightClickMenu(sidebarRow("renamed.ipynb", in: sidebar))
        contextItem("Delete…").click()
        let delete = app.buttons["Delete"].firstMatch
        waitFor(delete, timeout: 5)
        delete.click()
        XCTAssertTrue(waitUntil(timeout: 15) { !self.exists(self.inFolder("sub/renamed.ipynb")) },
                      "Delete deletes on the machine: \(names(in: inFolder("sub")) ?? [])")
    }

    // MARK: The machine going down

    /// #1199: stop the machine and the Files tab says once that it is offline
    /// and reconnecting, with no error under a folder; changes are dimmed in
    /// the menus and Open stays; start it and the line goes, and the
    /// expanded folder lists again without a click.
    func testAStoppedMachineIsOfflineAndListsAgainWhenItsBack() throws {
        launchWithMachine()
        openMachineWindow()
        try showInnerNotebook()
        let sidebar = element("folder-sidebar")

        try controlServer("stop")
        XCTAssertTrue(waitUntil(timeout: 25) { self.offlineLine().count > 0 }, "The offline line shows within 25 s")
        XCTAssertEqual(offlineLine().count, 1, "The offline line shows once")
        XCTAssertTrue(offlineLine().firstMatch.value as? String == "“\(machine)” is offline. Reconnecting…"
                      || offlineLine().firstMatch.label == "“\(machine)” is offline. Reconnecting…")
        XCTAssertFalse(didntAnswer(), "No folder shows an error while the machine is offline")

        rightClickMenu(sidebarRow("inner.ipynb", in: sidebar))
        XCTAssertTrue(contextItem("Open").isEnabled, "Open stays")
        XCTAssertTrue(contextItem("Open in New Tab").isEnabled, "Open in New Tab stays")
        for title in ["Rename…", "Duplicate", "Delete…"] {
            XCTAssertFalse(contextItem(title).isEnabled, "\(title) is dimmed while offline")
        }
        app.typeKey(.escape, modifierFlags: [])
        rightClickMenu(sidebarRow("sub", in: sidebar))
        for title in ["New Notebook Here", "New Folder Here", "Rename…", "Delete…"] {
            XCTAssertFalse(contextItem(title).isEnabled, "\(title) is dimmed while offline")
        }
        app.typeKey(.escape, modifierFlags: [])

        try controlServer("start")
        try putNotebook("sub/after-restart.ipynb", cells: [codeCell("2")])
        XCTAssertTrue(waitUntil(timeout: 40) { self.offlineLine().count == 0 }, "The offline line goes once the machine is back")
        XCTAssertTrue(sidebarRow("after-restart.ipynb", in: sidebar).waitForExistence(timeout: 20),
                      "The expanded folder lists again without a click")
    }

    /// #1199: a machine that is down when its tab opens says it didn't
    /// answer, then shows the offline line, then lists once it is back.
    func testAMachineDownWhenItsTabOpensSaysSoThenLists() throws {
        launchWithMachine()
        try controlServer("stop")
        openMachineWindow()
        XCTAssertTrue(element("folder-sidebar").exists, "The tab has its own sidebar, not a blank window")
        XCTAssertTrue(waitUntil(timeout: 20) {
            self.hasText("“\(self.machine)” didn’t answer.", in: self.app.windows.firstMatch, exact: true)
        }, "The folder says the machine didn't answer")
        XCTAssertTrue(waitUntil(timeout: 30) { self.offlineLine().count == 1 }, "Then the offline line shows")
        try controlServer("start")
        XCTAssertTrue(folderRow.waitForExistence(timeout: 40), "The folder lists once the machine is back")
        XCTAssertEqual(offlineLine().count, 0)
    }

    /// #1199: confirm Rename after the machine stops and an alert says it
    /// didn't answer.
    func testRenameConfirmedAfterTheMachineStopsSaysItDidntAnswer() throws {
        launchWithMachine()
        openMachineWindow()
        try showInnerNotebook()
        rightClickMenu(sidebarRow("inner.ipynb", in: element("folder-sidebar")))
        contextItem("Rename…").click()
        let rename = app.buttons["Rename"].firstMatch
        waitFor(rename, timeout: 5)
        try controlServer("stop")
        let field = app.dialogs.textFields.firstMatch.exists ? app.dialogs.textFields.firstMatch : app.sheets.textFields.firstMatch
        field.typeKey("a", modifierFlags: .command)
        field.typeText("while-down")
        rename.click()
        XCTAssertTrue(waitUntil(timeout: 20) {
            self.hasText("didn’t answer")
        }, "An alert says the machine didn't answer")
    }
}
#endif
