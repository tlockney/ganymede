#if os(iOS)
import XCTest

/// The iPad's API Reference tab (#1160): the capsule's last tab lists the
/// bundled offline reference, and picking an entry opens its page in a main
/// view tab beside the notebooks — one reference tab, whichever entries are
/// picked, and the index stays in the sidebar while it shows.
@MainActor
final class IOSReferenceTabUITests: GanymedeUITestCase {
    func testTheReferenceTabListsTheIndexAndOpensAPageInATab() throws {
        try XCTSkipUnless(isPad, "iPad-only reference tab test")

        try writeNotebook(
            relativePath: "guide.ipynb",
            cells: [markdownCell("# Guide\n\nIntro prose.")]
        )

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "guide.ipynb")
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("Intro prose", timeout: 25)
        waitFor(element("ipad-tab-strip"), timeout: 15)

        // The notebook tab's chrome, the baseline for what the reference tab
        // leaves out (#1187). The iPad is landscape, so the Run pill and the
        // Share button stand alone in the toolbar (`IPadLayout`), and a
        // notebook has the inspector toggle and Rename… in the ⋯ menu. The
        // sidebar's New menu is on the Files list.
        waitFor(element("run-button"), timeout: 15)
        waitFor(element("share-menu"), timeout: 15)
        waitFor(element("inspector-toggle"), timeout: 15)
        waitFor(element("sidebar-new-menu"), timeout: 15)
        XCTAssertTrue(moreMenuShowsRename(), "a notebook's ⋯ menu has Rename…")

        // The capsule carries the Reference tab on the iPad now, last (#1160).
        waitFor(element("sidebar-tab-reference"), timeout: 15).tap()

        // The tab's pane replaces the sidebar's list: the filter and the
        // bundled index, page by page.
        waitFor(element("reference-filter"), timeout: 15)
        waitFor(element("reference-pages"), timeout: 15)
        // No New menu while the sidebar shows Reference: it lists no files
        // to create in (#1187).
        XCTAssertFalse(element("sidebar-new-menu").exists, "no New menu on the Reference pane")

        // A sidebar shortcut still reaches the sidebar while the reference
        // pane stands in for its list (#1160): ⌘4 switches it to Find at
        // once, rather than waiting to replay and overriding a later tap.
        // Typed again if the first press is lost (#1218).
        XCTAssertTrue(typeShortcut("4", modifierFlags: .command) { self.element("find-field").exists })
        XCTAssertFalse(element("reference-pages").exists, "the index gave way to Find")

        // Back to the index for a pick.
        waitFor(element("sidebar-tab-reference"), timeout: 15).tap()
        waitFor(element("reference-pages"), timeout: 15)

        let entry = app.buttons
            .containing(NSPredicate(format: "label CONTAINS 'jupyter.display'"))
            .firstMatch
        waitFor(entry, timeout: 20)
        add(screenshot("ipad-reference-index.png"))

        // An entry opens the page in a main-view tab, not in the sidebar.
        entry.tap()
        waitFor(tabStripButton(containing: "API Reference"), timeout: 25)
        waitFor(element("api-reference-view"), timeout: 25)
        add(screenshot("ipad-reference-page.png"))
        XCTAssertEqual(element("notebook-title").label, "API Reference", "the reference is the main view's")

        // The tab has no notebook, so the toolbar leaves out the notebook's
        // controls (#1187); the notebook tab above had every one of them.
        XCTAssertTrue(
            waitUntil(timeout: 10) { !self.element("run-button").exists },
            "no Run pill on the reference tab")
        XCTAssertFalse(element("share-menu").exists, "no Share button on the reference tab")
        XCTAssertFalse(element("inspector-toggle").exists, "no inspector toggle on the reference tab")
        // The sidebar still shows the index, so it has no New menu.
        XCTAssertFalse(element("sidebar-new-menu").exists, "no New menu beside the reference page")

        // The page's location is the first entry's heading: the anchor id
        // `reference-index.json` gives `jupyter.display(obj, options?)`.
        let view = element("api-reference-view")
        XCTAssertTrue(
            waitUntil(timeout: 15) { (view.value as? String)?.contains("jupyter-display") == true },
            "the reference tab shows jupyter.display's heading, not \(String(describing: view.value))")
        // Each tab nests buttons that repeat its label, so compare the count
        // rather than assert one; a second tab would double it.
        let stripMatches = tabStripButtons(containing: "API Reference").count

        // Another entry retargets that tab rather than stacking a second one,
        // and the index stays in the sidebar while the page shows.
        let other = app.buttons
            .containing(NSPredicate(format: "label CONTAINS 'jupyter.md'"))
            .firstMatch
        waitFor(other, timeout: 10).tap()

        // The retarget took effect (#1187): the tab's location, which the
        // reference view exposes as its value, moved from the first entry's
        // heading to the second's. Both entries are on the `jupyter` page,
        // so only the anchor tells them apart (`jupyter-md` is
        // `jupyter.md`'s id in `reference-index.json`). The tab count is read
        // once it has, so a second tab opened late would show.
        XCTAssertTrue(
            waitUntil(timeout: 25) { (view.value as? String)?.contains("jupyter-md") == true },
            "the reference tab retargeted to jupyter.md, not \(String(describing: view.value))")
        XCTAssertFalse(
            (view.value as? String)?.contains("jupyter-display") == true,
            "the first entry's heading is no longer the location")
        let settled = waitUntil(timeout: 10) {
            self.tabStripButtons(containing: "API Reference").count == stripMatches
        }
        XCTAssertTrue(settled, "the tab count settled at one reference tab")
        XCTAssertEqual(tabStripButtons(containing: "API Reference").count, stripMatches, "one reference tab")
        XCTAssertTrue(element("reference-pages").exists, "the index stays in the sidebar")

        // Last, since the open ⋯ menu covers the page: no Rename… there.
        XCTAssertFalse(moreMenuShowsRename(), "no Rename… in the reference tab's ⋯ menu")
    }

    /// Insert into a sleeping notebook tab (#1211). With one live web view,
    /// opening a data file puts the TypeScript notebook to sleep; the
    /// reference's Insert still targets it, wakes it, and the example's cell
    /// lands once its notebook has opened. Sent as soon as the page was
    /// connected, before the notebook loaded, the insert would be refused and
    /// the notebook would show its own text alone.
    func testIPadInsertWakesASleepingNotebookAndLandsOnceItOpens() throws {
        try XCTSkipUnless(isPad, "iPad-only sleeping-tab insert")

        try writeNotebook(relativePath: "alpha.ipynb", cells: [markdownCell("# Alpha\n\nAlpha prose.")])
        try writeTextFile(relativePath: "data.csv", contents: "moon,count\nio,4\neuropa,2\n")

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "alpha.ipynb", extraArguments: ["--uitest-max-live-webviews", "1"])
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("Alpha prose", timeout: 25)
        waitFor(element("ipad-tab-strip"), timeout: 15)

        // A second page tab, with one live web view allowed, puts the
        // notebook to sleep.
        waitFor(element("sidebar-tab-files"), timeout: 10).tap()
        let sidebar = app.collectionViews["navigator-sidebar"]
        waitFor(sidebar, timeout: 15)
        let row = sidebar.buttons
            .matching(NSPredicate(format: "label == 'data.csv' OR label BEGINSWITH 'data.csv,'"))
            .firstMatch
        waitFor(row, timeout: 15)
        if !row.isHittable { sidebar.swipeDown() }
        row.tap()
        waitForTextInWebView("europa", timeout: 25)

        // The reference opens in its own tab.
        waitFor(element("sidebar-tab-reference"), timeout: 15).tap()
        let entry = app.buttons
            .containing(NSPredicate(format: "label CONTAINS 'jupyter.display'"))
            .firstMatch
        waitFor(entry, timeout: 20).tap()
        waitFor(element("api-reference-view"), timeout: 25)

        // Insert is enabled for the sleeping TypeScript notebook; touch shows
        // the buttons without hover.
        var insert: XCUIElement?
        let found = waitUntil(timeout: 25) {
            insert = self.selectedWebView(timeout: 2).buttons
                .matching(NSPredicate(format: "label == 'Insert into notebook'"))
                .allElementsBoundByIndex
                .first { $0.isHittable && $0.isEnabled }
            return insert != nil
        }
        XCTAssertTrue(found, "an enabled Insert into notebook button on the reference page")
        add(screenshot("ipad-sleeping-insert-reference.png"))
        try XCTUnwrap(insert).tap()

        // The notebook wakes and opens, and the example's code cell follows
        // its own text: the insert waited for the notebook.
        waitForNotebookOpen(timeout: 45)
        let web = selectedWebView(timeout: 15)
        let prose = NSPredicate(format: "label CONTAINS 'Alpha prose' OR value CONTAINS 'Alpha prose'")
        // CodeMirror splits the code into spans: `jupyter.display`'s
        // example, the page's first, shows its call's name in one.
        let code = NSPredicate(format: "label CONTAINS 'display' OR value CONTAINS 'display'")
        XCTAssertTrue(
            waitUntil(timeout: 30) { web.staticTexts.containing(prose).firstMatch.exists },
            "the woken notebook shows its own text")
        XCTAssertTrue(
            waitUntil(timeout: 30) {
                web.textViews.matching(code).firstMatch.exists
                    || web.staticTexts.containing(code).firstMatch.exists
            },
            "the inserted example's code is in the woken notebook")
        XCTAssertEqual(web.textViews.count, 1, "one code cell, the example's, went in")
        add(screenshot("ipad-sleeping-insert-notebook.png"))
    }

    /// A notebook tab the iPad put to sleep comes back connected (#1211):
    /// woken by its tab, its notebook opens editable and stays so past
    /// y-websocket's 30-second quiet-connection check with no Reconnecting
    /// banner (#1374), and a new cell lands.
    func testIPadWokenNotebookReconnectsAndTakesEdits() throws {
        try XCTSkipUnless(isPad, "iPad-only sleeping-tab test")

        try writeNotebook(relativePath: "alpha.ipynb", cells: [codeCell("console.log('alpha-ready');")])
        try writeTextFile(relativePath: "data.csv", contents: "moon,count\nio,4\neuropa,2\n")

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "alpha.ipynb", extraArguments: ["--uitest-max-live-webviews", "1"])
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("alpha-ready", timeout: 25)
        waitFor(element("ipad-tab-strip"), timeout: 15)

        // The CSV's tab puts the notebook to sleep.
        waitFor(element("sidebar-tab-files"), timeout: 10).tap()
        let sidebar = app.collectionViews["navigator-sidebar"]
        waitFor(sidebar, timeout: 15)
        let row = sidebar.buttons
            .matching(NSPredicate(format: "label == 'data.csv' OR label BEGINSWITH 'data.csv,'"))
            .firstMatch
        waitFor(row, timeout: 15)
        if !row.isHittable { sidebar.swipeDown() }
        row.tap()
        waitForTextInWebView("europa", timeout: 25)

        // Its tab wakes it.
        let alphaTab = element("ipad-tab-strip").buttons
            .containing(NSPredicate(format: "label CONTAINS 'alpha'"))
            .firstMatch
        waitFor(alphaTab, timeout: 10).tap()
        waitForNotebookOpen(timeout: 45)
        waitForTextInWebView("alpha-ready", timeout: 30)

        // Past one quiet-connection check, the notebook stayed live: no
        // Reconnecting banner at any point. y-websocket drops a socket that
        // hears nothing for 30 s, and the server doesn't echo a client's own
        // awareness, so a lone client was dropped and went read-only for a
        // moment every 30 s (#1374) until the room asked for awareness when
        // quiet. Polled, so a short drop can slip between two looks; the
        // e2e test `keeps a quiet notebook's room connected` counts sockets.
        let banner = app.webViews.staticTexts
            .containing(NSPredicate(format: "label CONTAINS 'Reconnecting'"))
            .firstMatch
        let quietUntil = Date().addingTimeInterval(40)
        var bannerSeen = false
        while Date() < quietUntil {
            if banner.exists {
                bannerSeen = true
                add(screenshot("ipad-woken-notebook-reconnecting.png"))
                break
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }
        XCTAssertFalse(bannerSeen, "the woken notebook stayed connected past 30 seconds")
        XCTAssertTrue(waitUntil(timeout: 15) { !banner.exists }, "the woken notebook is connected")
        let web = selectedWebView(timeout: 10)
        XCTAssertEqual(web.textViews.count, 1, "alpha has one code cell")
        let addCode = web.buttons.matching(NSPredicate(format: "label == 'Add Code Cell'")).firstMatch
        waitFor(addCode, timeout: 10)
        if !isHittableNow(addCode) { web.swipeUp() }
        // Tap only once the add-cell bar is hittable and no banner shows: an
        // offline room makes the notebook read-only and hides the bar.
        XCTAssertTrue(
            waitUntil(timeout: 15) { !banner.exists && self.isHittableNow(addCode) },
            "Add Code Cell is hittable with no Reconnecting banner")
        addCode.tap()
        let added = waitUntil(timeout: 15) { web.textViews.count == 2 }
        if !added {
            // Say what the page showed: the banner, or the read-only state
            // (no add-cell bar), or neither.
            add(screenshot("ipad-woken-notebook-no-new-cell.png"))
            let bannerState = banner.exists ? "showing" : "hidden"
            let barState = !addCode.exists
                ? "gone (read-only)"
                : isHittableNow(addCode) ? "hittable" : "not hittable"
            XCTFail(
                "the woken notebook took no new cell, \(web.textViews.count) code cells; "
                    + "Reconnecting banner \(bannerState), Add Code Cell \(barState)")
        }
        add(screenshot("ipad-woken-notebook-editable.png"))
    }

    /// Picking This iPad in the place menu from the reference tab leaves it
    /// for a page tab (#1187). The place menu shows on the Reference pane
    /// only with a machine, so an unreachable one is seeded: `Places.entries`
    /// lists a remote with a server whether it answers or not.
    func testPickingThisIPadFromTheReferenceTabLandsOnANotebook() throws {
        try XCTSkipUnless(isPad, "iPad-only reference tab test")

        try writeNotebook(
            relativePath: "guide.ipynb",
            cells: [markdownCell("# Guide\n\nIntro prose.")]
        )

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(
            openPath: "guide.ipynb",
            remoteURL: "http://127.0.0.1:9",
            remoteToken: "unreachable",
            remoteName: "Offline Machine"
        )
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("Intro prose", timeout: 25)
        waitFor(element("ipad-tab-strip"), timeout: 15)

        waitFor(element("sidebar-tab-reference"), timeout: 15).tap()
        waitFor(element("reference-pages"), timeout: 15)
        let entry = app.buttons
            .containing(NSPredicate(format: "label CONTAINS 'jupyter.display'"))
            .firstMatch
        waitFor(entry, timeout: 20).tap()
        waitFor(element("api-reference-view"), timeout: 25)
        XCTAssertEqual(element("notebook-title").label, "API Reference", "the reference tab is selected")

        // The place menu stands over the Reference pane, since the list's is
        // gone with the list.
        let placeMenu = waitFor(element("place-menu"), timeout: 15)
        placeMenu.tap()
        let thisIPad = app.buttons
            .matching(NSPredicate(format: "label CONTAINS 'This iPad' AND identifier != 'place-menu'"))
            .firstMatch
        waitFor(thisIPad, timeout: 10).tap()

        // This iPad goes to this device's notebook, never the reference tab.
        XCTAssertTrue(
            waitUntil(timeout: 20) { self.element("notebook-title").label != "API Reference" },
            "picking This iPad left the reference tab")
        waitForNotebookOpen(timeout: 30)
        // The notebook's own controls are back. The reference tab's view
        // stays in the accessibility tree while hidden (#1227), so its
        // absence can't be asserted.
        waitFor(element("run-button"), timeout: 15)
    }

    /// The iPhone's reference (#1185): the list's API Reference row pushes the
    /// index, a pick pushes the page, and Back returns to the index. The
    /// screen is the main view's, as the rule from #1160 says.
    func testThePhoneReferenceIndexPushesAPageAndBackReturns() throws {
        try XCTSkipUnless(!isPad, "iPhone-only reference screen test")

        launchApp(appearance: "dark", extraArguments: ["-AppleInterfaceStyle", "Dark"])
        let row = waitFor(element("phone-api-reference"), timeout: 45)
        for _ in 0..<6 where !row.isHittable {
            app.swipeUp()
        }
        row.tap()

        let filter = waitFor(element("reference-filter"), timeout: 20)
        waitFor(element("reference-pages"), timeout: 20)
        add(screenshot("iphone-reference-index.png"))
        filter.tap()
        filter.typeText("table")

        let entry = app.buttons
            .containing(NSPredicate(format: "label CONTAINS 'jupyter.table'"))
            .firstMatch
        waitFor(entry, timeout: 20).tap()

        waitFor(element("api-reference-view"), timeout: 30)
        XCTAssertTrue(
            app.navigationBars["API Reference"].waitForExistence(timeout: 20),
            "the page is titled API Reference"
        )
        // The pick names the entry's anchor (#1160): the page opens scrolled to
        // jupyter.table's heading, not at its top (#1185).
        let heading = app.webViews.staticTexts
            .containing(NSPredicate(format: "label CONTAINS 'table(value'"))
            .firstMatch
        waitFor(heading, timeout: 20)
        XCTAssertTrue(
            waitUntil(timeout: 15) { heading.isHittable },
            "the page opened at jupyter.table's heading"
        )
        add(screenshot("iphone-reference-page.png"))

        // The system back button, not a Done: the page is a pushed screen.
        let back = app.navigationBars["API Reference"].buttons.element(boundBy: 0)
        waitFor(back, timeout: 10).tap()
        waitFor(element("reference-pages"), timeout: 20)
        XCTAssertTrue(element("reference-filter").exists, "Back returned to the index")
        add(screenshot("iphone-reference-index-after-back.png"))
    }

    /// Settings › Help › API Reference on the iPhone (#1185): Settings closes,
    /// the reference's page is pushed over the list, and Back returns to the
    /// list, with no Settings sheet left behind.
    func testPhoneSettingsHelpPushesTheReferenceAndBackReturnsToTheList() throws {
        try XCTSkipUnless(!isPad, "iPhone-only reference screen test")

        launchApp()
        waitFor(element("settings-button"), timeout: 45).tap()

        // The Help section is below the fold, and a SwiftUI form builds its
        // rows as they come into view.
        let row = element("settings-api-reference")
        for _ in 0..<12 {
            if row.exists, row.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(waitUntil(timeout: 10, condition: { row.isHittable }), "the Help section's row")
        row.tap()

        waitFor(element("api-reference-view"), timeout: 30)
        XCTAssertTrue(
            app.navigationBars["API Reference"].waitForExistence(timeout: 20),
            "the reference's page is pushed"
        )
        XCTAssertFalse(app.navigationBars["Settings"].exists, "the Settings sheet closed")
        XCTAssertFalse(element("settings-api-reference").exists, "Settings is gone")
        add(screenshot("iphone-settings-help-reference.png"))

        // Back returns to the folder list, not to a Settings sheet.
        let back = app.navigationBars["API Reference"].buttons.element(boundBy: 0)
        waitFor(back, timeout: 10).tap()
        let listRow = waitFor(element("phone-api-reference"), timeout: 20)
        XCTAssertTrue(waitUntil(timeout: 10) { listRow.isHittable }, "Back returned to the list")
        // The list's own Help section holds the reference's row, in light.
        add(screenshot("iphone-main-list-api-reference.png"))
        XCTAssertFalse(element("api-reference-view").exists, "the reference screen popped")
        XCTAssertFalse(app.navigationBars["Settings"].exists, "no Settings sheet reopened")
    }

    /// A notebook's page while the reference is read from the list (#1210):
    /// a cell ticks for two minutes, and after a round trip through the list
    /// and the reference the page still gets the run's later ticks. Only the
    /// page holding the run gets them; a reloaded page shows only what was
    /// saved and gets no new ones. (The kernel runs in `AppKernels`' own web view and outlives a
    /// reload, so a counter in it can't tell the two apart.)
    func testPhoneNotebookKeepsItsPageUnderAReferenceFromTheList() throws {
        try XCTSkipUnless(!isPad, "iPhone-only reference screen test")

        try writeNotebook(
            relativePath: "parked.ipynb",
            cells: [codeCell(Self.tickingCell)]
        )
        launchApp()

        // The folder list, then the notebook pushed onto it. The parked page
        // sits earlier in the window's tree and its own label is the
        // notebook's title, so look for the row in the list alone.
        let list = app.collectionViews["navigator-sidebar"]
        let row = sidebarRow("parked.ipynb", in: list)
        waitFor(row, timeout: 45)
        row.tap()
        waitForNotebookOpen(timeout: 40)
        waitForTextInWebView("gan-tick-", timeout: 30)

        waitFor(element("run-button"), timeout: 15).tap()
        waitForTextInWebView("gan-tick-3.", timeout: 40)

        // Back to the list while the cell runs: the page waits in the
        // parking view behind it.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let referenceRow = waitFor(element("phone-api-reference"), timeout: 20)
        for _ in 0..<6 where !referenceRow.isHittable {
            app.swipeUp()
        }
        referenceRow.tap()
        waitFor(element("reference-pages"), timeout: 25)

        // A pick pushes a page, and Back twice returns to the list, with the
        // reference covering the list, and the parked page behind it, while
        // each screen showed.
        let entry = app.buttons
            .containing(NSPredicate(format: "label CONTAINS 'jupyter.display'"))
            .firstMatch
        waitFor(entry, timeout: 20).tap()
        waitFor(element("api-reference-view"), timeout: 30)
        add(screenshot("iphone-parked-reference-page.png"))

        // Back to the index, then to the list: both screens covered the list,
        // and the parking view behind it, while they showed.
        app.navigationBars["API Reference"].buttons.element(boundBy: 0).tap()
        waitFor(element("reference-pages"), timeout: 20)
        app.navigationBars["API Reference"].buttons.element(boundBy: 0).tap()
        waitFor(element("phone-api-reference"), timeout: 20)
        let notebookRow = sidebarRow("parked.ipynb", in: list)
        for _ in 0..<8 where !notebookRow.isHittable {
            app.swipeDown()
        }
        waitFor(notebookRow, timeout: 20).tap()
        waitFor(element("phone-bottom-bar"), timeout: 20)
        // Tick 200 comes 100 s after the run started, well after the round
        // trip: only a page that kept the run's output stream shows it.
        waitForTextInWebView("gan-tick-200.", timeout: 110)
        add(screenshot("iphone-parked-ticks.png"))
    }

    /// Insert from a reference opened from the list (#1211): the notebook the
    /// list last opened takes the example, though its page waits in the
    /// parking view behind the list, and the notebook screen is pushed back
    /// with one more cell holding the example's code.
    func testPhoneInsertFromTheListsReferenceLandsInTheParkedNotebook() throws {
        try XCTSkipUnless(!isPad, "iPhone-only reference screen test")

        try writeNotebook(relativePath: "parked.ipynb", cells: [codeCell("console.log('parked-ready');")])
        launchApp()

        let list = app.collectionViews["navigator-sidebar"]
        let row = sidebarRow("parked.ipynb", in: list)
        waitFor(row, timeout: 45)
        row.tap()
        waitForNotebookOpen(timeout: 40)
        waitForTextInWebView("parked-ready", timeout: 30)
        XCTAssertTrue(waitUntil(timeout: 15) { self.phoneCodeCells() == 1 }, "the notebook starts with one code cell")

        // Back to the list, then its Help row's reference, and a page.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let referenceRow = waitFor(element("phone-api-reference"), timeout: 20)
        for _ in 0..<6 where !referenceRow.isHittable {
            app.swipeUp()
        }
        referenceRow.tap()
        waitFor(element("reference-pages"), timeout: 25)
        let entry = app.buttons
            .containing(NSPredicate(format: "label CONTAINS 'jupyter.display'"))
            .firstMatch
        waitFor(entry, timeout: 20).tap()
        waitFor(element("api-reference-view"), timeout: 30)

        try phoneEnabledInsert().tap()

        // The notebook screen is pushed back, with the example below its cell.
        waitFor(element("phone-bottom-bar"), timeout: 20)
        XCTAssertTrue(
            waitUntil(timeout: 20) { !self.app.navigationBars["API Reference"].exists },
            "the reference screens gave way to the notebook")
        XCTAssertTrue(
            waitUntil(timeout: 30) { self.phoneCodeCells() == 2 },
            "one more code cell, not \(phoneCodeCells())")
        XCTAssertTrue(
            waitUntil(timeout: 20) { self.phoneHasExampleCode(besides: "parked-ready") },
            "the new cell holds the example's code")
        add(screenshot("iphone-insert-from-list-reference.png"))
    }

    /// Insert from a reference pushed over the open notebook (#1211): the
    /// screens above the notebook go, and it shows the example's new cell.
    func testPhoneInsertFromAReferenceOverTheNotebookReturnsToIt() throws {
        try XCTSkipUnless(!isPad, "iPhone-only reference screen test")

        try writeNotebook(relativePath: "probe.ipynb", cells: [codeCell("console.log('probe-ready');")])
        launchApp(openPath: "probe.ipynb")
        waitForNotebookOpen(timeout: 40)
        waitForTextInWebView("probe-ready", timeout: 30)
        XCTAssertTrue(waitUntil(timeout: 15) { self.phoneCodeCells() == 1 }, "the notebook starts with one code cell")

        openSettingsFromMore()
        element("settings-api-reference").tap()
        waitFor(element("api-reference-view"), timeout: 30)

        // The page opens at its top: its contents table's jupyter.display
        // link goes to that member and its example.
        let link = app.webViews.links
            .containing(NSPredicate(format: "label CONTAINS 'jupyter.displa'"))
            .firstMatch
        waitFor(link, timeout: 20).tap()

        try phoneEnabledInsert().tap()

        waitFor(element("phone-bottom-bar"), timeout: 20)
        XCTAssertTrue(
            waitUntil(timeout: 20) { !self.app.navigationBars["API Reference"].exists },
            "the reference screen gave way to the notebook")
        XCTAssertTrue(
            waitUntil(timeout: 30) { self.phoneCodeCells() == 2 },
            "one more code cell, not \(phoneCodeCells())")
        XCTAssertTrue(
            waitUntil(timeout: 20) { self.phoneHasExampleCode(besides: "probe-ready") },
            "the new cell holds the example's code")
    }

    /// The reference page's first enabled, tappable Insert into notebook
    /// button; touch shows the buttons without hover.
    private func phoneEnabledInsert() throws -> XCUIElement {
        var insert: XCUIElement?
        let found = waitUntil(timeout: 25) {
            insert = self.app.webViews.buttons
                .matching(NSPredicate(format: "label == 'Insert into notebook'"))
                .allElementsBoundByIndex
                .first { $0.isEnabled && self.isHittableNow($0) }
            return insert != nil
        }
        XCTAssertTrue(found, "an enabled Insert into notebook button on the reference page")
        return try XCTUnwrap(insert)
    }

    /// The code cells' editors in the notebook's page: the most any web view
    /// has, since the reference's may linger in the tree.
    private func phoneCodeCells() -> Int {
        app.webViews.allElementsBoundByIndex.map { $0.textViews.count }.max() ?? 0
    }

    /// Whether the notebook's page, the one showing `marker` from its own
    /// cell, also shows the code of `jupyter.display`'s example, which both
    /// tests insert. CodeMirror splits the code into spans, so look for the
    /// call's name in the page that holds the fixture's cell, not in the
    /// reference's page, which may linger in the tree.
    private func phoneHasExampleCode(besides marker: String) -> Bool {
        let has = { (text: String) in
            NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        }
        guard let notebook = app.webViews.allElementsBoundByIndex.first(where: {
            $0.descendants(matching: .any).matching(has(marker)).firstMatch.exists
        }) else { return false }
        return notebook.descendants(matching: .any).matching(has("display")).firstMatch.exists
    }

    /// A reference pushed over an open notebook (#1185): the page leaves the
    /// window under it, so it waits in the parking view; going Back finds
    /// the same page, not a reloaded one. The cell ticks for two minutes, and
    /// after the round trip the page still gets the run's later ticks: only
    /// the page holding the run gets them, while a reloaded page shows only
    /// what was saved (#1209, #1210). A counter in the kernel couldn't tell,
    /// since the kernel lives in its own web view and outlives a reload.
    func testPhoneReferenceOverANotebookKeepsThePageWithoutReloading() throws {
        try XCTSkipUnless(!isPad, "iPhone-only reference screen test")

        try writeNotebook(
            relativePath: "probe.ipynb",
            cells: [codeCell(Self.tickingCell)]
        )
        launchApp(openPath: "probe.ipynb")
        waitForNotebookOpen(timeout: 40)
        waitForTextInWebView("gan-tick-", timeout: 30)

        waitFor(element("run-button"), timeout: 15).tap()
        waitForTextInWebView("gan-tick-3.", timeout: 40)

        // ⋯ › Settings › Help › API Reference while the cell runs: the
        // reference's page is pushed over the notebook screen.
        openSettingsFromMore()
        let row = waitFor(element("settings-api-reference"), timeout: 20)
        for _ in 0..<10 where !row.isHittable {
            app.swipeUp()
        }
        row.tap()
        waitFor(element("api-reference-view"), timeout: 30)
        XCTAssertFalse(app.navigationBars["Settings"].exists, "the Settings sheet closed")

        let back = app.navigationBars["API Reference"].buttons.element(boundBy: 0)
        waitFor(back, timeout: 10).tap()

        // Tick 200 comes 100 s after the run started, well after the round
        // trip: only the page that holds the run shows it.
        waitForTextInWebView("gan-tick-200.", timeout: 110)
        add(screenshot("iphone-notebook-ticks-after-reference.png"))
    }

    /// The covered flag must clear on Back (#1209): the notebook goes back
    /// to the list, and straight into the notebook again, after a reference
    /// covered it. Popping the notebook screen dismantles its web view, which
    /// parks the page plainly at once and again later
    /// (`WebView.dismantleUIView`), and the list's `onAppear` parks it too.
    /// The later park normally runs 0.6 s after the pop;
    /// `--uitest-late-park` makes it 45 s, so it lands on the reopened
    /// notebook (#1274), and records that it ran. A reopen slower than that
    /// fails the test rather than passing it untested.
    /// Without `cover.rehost()` the flag stays set from the reference,
    /// `park()` takes the plain park for a covered one, and parks the visible
    /// page: the notebook goes blank. With it cleared, a plain park leaves a
    /// page that is in a window alone.
    /// (The third root's sheet has no test: it only shows on an idiom that is
    /// neither phone nor pad, and no target runs on one.)
    func testPhoneNotebookStaysVisibleAfterAReferenceAndAQuickReopen() throws {
        try XCTSkipUnless(!isPad, "iPhone-only reference screen test")

        try writeNotebook(
            relativePath: "reopen.ipynb",
            // Four minutes of ticks, so the run is still going after the
            // late park on a slow runner.
            cells: [codeCell(Self.ticking(480))]
        )
        launchApp(openPath: "reopen.ipynb", extraArguments: ["--uitest-late-park", "45"])
        waitForNotebookOpen(timeout: 40)
        waitForTextInWebView("gan-tick-", timeout: 30)
        waitFor(element("run-button"), timeout: 15).tap()
        waitForTextInWebView("gan-tick-3.", timeout: 40)

        // The reference over the notebook, then Back: the page is rehosted.
        openSettingsFromMore()
        let row = waitFor(element("settings-api-reference"), timeout: 20)
        for _ in 0..<10 where !row.isHittable {
            app.swipeUp()
        }
        row.tap()
        waitFor(element("api-reference-view"), timeout: 30)
        app.navigationBars["API Reference"].buttons.element(boundBy: 0).tap()
        waitFor(element("phone-bottom-bar"), timeout: 20)

        // Back to the list and in again, before the late park.
        app.navigationBars.buttons.element(boundBy: 0).tap()
        let list = app.collectionViews["navigator-sidebar"]
        let notebookRow = sidebarRow("reopen.ipynb", in: list)
        waitFor(notebookRow, timeout: 20).tap()
        waitFor(element("phone-bottom-bar"), timeout: 20)
        let marker = rootDir.appendingPathComponent("late-park.txt")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: marker.path),
            "the notebook reopened before the late park")

        XCTAssertTrue(
            waitUntil(timeout: 60) { FileManager.default.fileExists(atPath: marker.path) },
            "the late park ran")
        XCTAssertEqual(
            try String(contentsOf: marker, encoding: .utf8), "shown",
            "the late park left the reopened notebook's page on screen")

        // And the page on screen is still running: it shows a tick ten (5 s)
        // past the latest one it showed after the park.
        var latest: Int?
        XCTAssertTrue(
            waitUntil(timeout: 20) {
                latest = self.latestTick()
                return latest != nil
            },
            "the notebook shows ticks after the late park")
        let parked = try XCTUnwrap(latest)
        XCTAssertTrue(
            waitUntil(timeout: 40) { (self.latestTick() ?? 0) >= parked + 10 },
            "a tick later than gan-tick-\(parked). after the late park")
        add(screenshot("iphone-notebook-ticks-after-reopen.png"))
    }

    /// The highest `gan-tick-N.` on screen, read from one snapshot of the
    /// app's accessibility tree; `nil` if none shows.
    private func latestTick() -> Int? {
        guard let root = try? app.snapshot() else { return nil }
        var nodes: [any XCUIElementSnapshot] = [root]
        var latest: Int?
        while let node = nodes.popLast() {
            nodes.append(contentsOf: node.children)
            for text in [node.label, node.value as? String ?? ""] {
                for match in text.matches(of: #/gan-tick-([0-9]+)\./#) {
                    guard let tick = Int(match.1) else { continue }
                    latest = max(latest ?? tick, tick)
                }
            }
        }
        return latest
    }

    /// Logs `gan-tick-N.` every half second, `count` times. The trailing
    /// `.` keeps `gan-tick-20.` from matching `gan-tick-200.`, and the source
    /// holds no literal tick a test waits for.
    private static func ticking(_ count: Int) -> String {
        "for (let i = 1; i <= \(count); i++) {\n  console.log('gan-tick-' + i + '.');\n  await new Promise(r => setTimeout(r, 500));\n}"
    }

    /// Two minutes of ticks.
    private static let tickingCell = ticking(240)

    /// Opens Settings from the notebook screen's ⋯ menu (#1185). The menu's
    /// first tap can be lost to its animation, the sheet takes a moment, and
    /// the Help section is below the fold, so swipe to it and try again
    /// rather than fail the run.
    private func openSettingsFromMore() {
        let row = element("settings-api-reference")
        for _ in 0..<3 {
            let more = app.buttons["More"].firstMatch
            guard waitUntil(timeout: 10, condition: { more.exists }) else { continue }
            more.tap()
            let settings = app.buttons["Settings"].firstMatch
            guard waitUntil(timeout: 8, condition: { settings.exists }) else { continue }
            settings.tap()
            for _ in 0..<10 {
                if row.exists, row.isHittable { return }
                app.swipeUp()
            }
        }
        XCTFail("Settings › Help never showed")
    }

    /// Opens the toolbar's ⋯ menu, says whether it has Rename…, and closes it
    /// (#1187). Settings (`more-settings-button`) is in every ⋯ menu, so it says the
    /// menu opened; a menu that never opened can't pass for one without Rename….
    private func moreMenuShowsRename() -> Bool {
        let more = waitFor(element("more-menu"), timeout: 15)
        more.tap()
        waitFor(element("more-settings-button"), timeout: 10)
        let hasRename = app.buttons["Rename…"].firstMatch.exists
        let dismiss = app.otherElements["PopoverDismissRegion"].firstMatch
        if dismiss.exists {
            dismiss.tap()
        } else {
            more.tap()
        }
        waitForDisappear(element("more-settings-button"), timeout: 10)
        return hasRename
    }

    /// The tab strip's button whose label names `text`.
    private func tabStripButtons(containing text: String) -> XCUIElementQuery {
        element("ipad-tab-strip")
            .buttons
            .containing(NSPredicate(format: "label CONTAINS %@", text))
    }

    private func tabStripButton(containing text: String) -> XCUIElement {
        tabStripButtons(containing: text).firstMatch
    }

    private func screenshot(_ name: String) -> XCTAttachment {
        let attachment = XCTAttachment(screenshot: app.windows.firstMatch.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        return attachment
    }
}
#endif
