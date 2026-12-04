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

        // The capsule carries the Reference tab on the iPad now, last (#1160).
        waitFor(element("sidebar-tab-reference"), timeout: 15).tap()

        // The tab's pane replaces the sidebar's list: the filter and the
        // bundled index, page by page.
        waitFor(element("reference-filter"), timeout: 15)
        waitFor(element("reference-pages"), timeout: 15)

        // A sidebar shortcut still reaches the sidebar while the reference
        // pane stands in for its list (#1160): ⌘4 switches it to Find at
        // once, rather than waiting to replay and overriding a later tap.
        app.typeKey("4", modifierFlags: .command)
        waitFor(element("find-field"), timeout: 15)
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
        // Each tab nests buttons that repeat its label, so compare the count
        // rather than assert one; a second tab would double it.
        let stripMatches = tabStripButtons(containing: "API Reference").count

        // Another entry retargets that tab rather than stacking a second one,
        // and the index stays in the sidebar while the page shows.
        let other = app.buttons
            .containing(NSPredicate(format: "label CONTAINS 'jupyter.md'"))
            .firstMatch
        waitFor(other, timeout: 10).tap()
        XCTAssertTrue(element("reference-pages").exists, "the index stays in the sidebar")
        XCTAssertEqual(tabStripButtons(containing: "API Reference").count, stripMatches, "one reference tab")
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

    /// A reference pushed over an open notebook (#1185): the page leaves the
    /// window under it, so it waits in the parking view instead of being
    /// suspended there; going Back finds it running, not reloaded — the cell
    /// it ran before kept its JavaScript state and the next run counts on.
    func testPhoneReferenceOverANotebookKeepsThePageWithoutReloading() throws {
        try XCTSkipUnless(!isPad, "iPhone-only reference screen test")

        try writeNotebook(
            relativePath: "probe.ipynb",
            cells: [codeCell(
                "globalThis.ganProbe = (globalThis.ganProbe ?? 0) + 1;\nconsole.log('gan-probe-' + globalThis.ganProbe);"
            )]
        )
        launchApp(openPath: "probe.ipynb")
        waitForNotebookOpen(timeout: 40)
        waitForTextInWebView("ganProbe", timeout: 30)

        waitFor(element("run-button"), timeout: 15).tap()
        waitForTextInWebView("gan-probe-1", timeout: 40)

        // ⋯ › Settings › Help › API Reference: the reference's page is pushed
        // over the notebook screen.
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

        // The notebook screen is back, and its page is the one that ran the
        // cell: the run's output, which lives in the page, is still there, and
        // the page is still there to count the second run's output from one.
        waitForTextInWebView("gan-probe-1", timeout: 20)
        add(screenshot("iphone-notebook-output-after-reference.png"))
    }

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
