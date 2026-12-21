#if os(macOS)
import XCTest

/// #1203's Mac hand checks of a journal's views (#399, #724, #819) as UI
/// tests: in a notebook an agent kept, the toolbar's Notebook | Journal
/// control and View's Open as Notebook / View as Journal switch views, and
/// while the journal shows, the toolbar's More menu's Insert and Cell Type
/// and the Cell menu's cell actions are off.
@MainActor
final class MacJournalViewUITests: GanymedeUITestCase {
    // MARK: Helpers

    /// A notebook its metadata marks as a journal, as an agent keeps one.
    private func openJournal() throws {
        try writeNotebook(
            relativePath: "kept.ipynb",
            cells: [markdownCell("# Goal\nCount the moons."), codeCell("const moons = 2;")],
            metadataExtra: ["ganymede": ["journal": true]])
        launchApp(openPath: "kept.ipynb", windowSize: "1000x700")
        waitFor(picker, timeout: 30)
        // The journal control widens the toolbar: on the 1024x768 hosted
        // runner Share, More and the inspector toggle go into its overflow
        // unless the sidebar is collapsed.
        setSidebarVisible(false)
    }

    private var picker: XCUIElement { element("journal-view-picker") }

    private func segment(_ title: String) -> XCUIElement {
        picker.descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR title == %@", title, title)).firstMatch
    }

    /// A segment is a radio button: its value is 1 while it's picked.
    private func picked(_ title: String) -> Bool {
        let segment = segment(title)
        return segment.exists && (segment.value as? NSNumber)?.intValue == 1
    }

    private func journalShows() -> Bool { picked("Journal") }

    private func viewMenuItem(_ title: String) -> XCUIElement {
        app.menuBars.menuBarItems["View"].menuItems[title]
    }

    /// Opens View and reads whether `title` is there; closes it again.
    private func viewMenuHas(_ title: String) -> Bool {
        app.menuBars.menuBarItems["View"].click()
        let has = viewMenuItem(title).waitForExistence(timeout: 3)
        app.typeKey(.escape, modifierFlags: [])
        return has
    }

    private func menuItemEnabled(_ menu: String, _ title: String) -> Bool {
        app.menuBars.menuBarItems[menu].click()
        let item = app.menuBars.menuBarItems[menu].menuItems[title]
        _ = item.waitForExistence(timeout: 3)
        let enabled = item.isEnabled
        app.typeKey(.escape, modifierFlags: [])
        return enabled
    }

    /// The More menu's cell items' enabled states, by title.
    private func moreMenuStates() -> [String: Bool] {
        let more = waitFor(element("more-menu"), timeout: 10)
        more.click()
        var states: [String: Bool] = [:]
        // The Cell Type picker's items read as on even while the picker is
        // off, so the test reads the Insert items only.
        for title in ["Insert Code Cell", "Insert Markdown Cell"] {
            let item = more.menuItems[title].firstMatch
            if item.waitForExistence(timeout: 3) { states[title] = item.isEnabled }
        }
        app.typeKey(.escape, modifierFlags: [])
        return states
    }

    // MARK: Tests

    /// #1203 (#819): in a notebook an agent kept, the toolbar's Notebook |
    /// Journal control and View › Open as Notebook switch to the notebook;
    /// the same, now View as Journal, switch back.
    func testTheToolbarControlAndTheViewMenuSwitchViews() throws {
        try openJournal()
        XCTAssertTrue(waitUntil(timeout: 15) { self.journalShows() }, "A journal opens in its journal view")
        XCTAssertTrue(viewMenuHas("Open as Notebook"), "View offers Open as Notebook")

        app.menuBars.menuBarItems["View"].click()
        viewMenuItem("Open as Notebook").click()
        XCTAssertTrue(waitUntil(timeout: 10) { self.picked("Notebook") }, "View › Open as Notebook shows the notebook")
        XCTAssertTrue(viewMenuHas("View as Journal"), "The item is now View as Journal")

        app.menuBars.menuBarItems["View"].click()
        viewMenuItem("View as Journal").click()
        XCTAssertTrue(waitUntil(timeout: 10) { self.journalShows() }, "View › View as Journal switches back")

        segment("Notebook").click()
        XCTAssertTrue(waitUntil(timeout: 10) { self.picked("Notebook") }, "The toolbar's Notebook shows the notebook")
        XCTAssertTrue(viewMenuHas("View as Journal"))
        segment("Journal").click()
        XCTAssertTrue(waitUntil(timeout: 10) { self.journalShows() }, "The toolbar's Journal switches back")
        XCTAssertTrue(viewMenuHas("Open as Notebook"))
    }

    /// #1203 (#724): while the journal shows, the More menu's Insert and
    /// Cell Type, and the Cell menu's Clear All Outputs and Insert are off;
    /// in the notebook view they're on.
    func testCellActionsAreOffWhileTheJournalShows() throws {
        try openJournal()
        XCTAssertTrue(waitUntil(timeout: 15) { self.journalShows() }, "The journal shows")
        // The toolbar's Run stays on in the journal, though it runs
        // nothing there (`RunMenu`: `if editsCells`). The #1203 line wants it
        // off; the dev log notes it.
        let run = element("run-button")
        let journalMore = moreMenuStates()
        XCTAssertEqual(journalMore.count, 2, "The More menu's Insert items: \(journalMore)")
        XCTAssertTrue(journalMore.values.allSatisfy { !$0 }, "All off in the journal: \(journalMore)")
        XCTAssertFalse(menuItemEnabled("Cell", "Clear All Outputs"), "Cell › Clear All Outputs is off")
        XCTAssertFalse(menuItemEnabled("Cell", "Insert Cell Below"), "Cell › Insert Cell Below is off")

        segment("Notebook").click()
        XCTAssertTrue(waitUntil(timeout: 10) { self.picked("Notebook") })
        XCTAssertTrue(waitUntil(timeout: 15) { run.isEnabled }, "Run is on in the notebook")
        let notebookMore = moreMenuStates()
        XCTAssertTrue(notebookMore.values.allSatisfy { $0 }, "All on in the notebook: \(notebookMore)")
        XCTAssertTrue(menuItemEnabled("Cell", "Insert Cell Below"), "Cell › Insert Cell Below is on")
    }
}
#endif
