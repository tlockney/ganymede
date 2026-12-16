#if os(macOS)
import XCTest

/// The command palette's navigator tab rows (#1193): ⇧⌘P, a tab's name, and
/// Return shows that sidebar tab, showing the sidebar first when it is hidden.
@MainActor
final class MacPaletteNavigatorTabsUITests: GanymedeUITestCase {
    /// Opens the palette, types `text`, and takes the first row with Return.
    private func pick(_ text: String) {
        app.typeKey("p", modifierFlags: [.command, .shift])
        // The palette's field is a web combobox, whose role varies, so find
        // it by its label or placeholder rather than by type.
        let field = app.webViews.descendants(matching: .any)
            .matching(NSPredicate(format: "label == 'Command' OR placeholderValue == 'Type a command'"))
            .firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 15), "the palette's field")
        app.typeText(text)
        // The row the app sends: the page lists it once its list has arrived.
        // WebKit exposes the option as a static text whose title joins its
        // label, group and keys ("Show Running in the Sidebar View ⌥⌘3"), so
        // match the title's start. The field (titled "Command", with the
        // typed text as its value) doesn't satisfy the wait.
        let row = app.webViews.descendants(matching: .any)
            .matching(NSPredicate(format: "title BEGINSWITH %@", text))
            .firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15), "a palette row for \(text)")
        app.typeKey(XCUIKeyboardKey.return.rawValue, modifierFlags: [])
    }

    /// The tab's own content, which shows only for the tab that is shown
    /// (the same identifiers the other Mac UI tests wait on), not the tab
    /// button's selection.
    private func content(_ tab: String) -> XCUIElement {
        switch tab {
        case "files": return element("folder-sidebar")
        case "running": return element("running-list")
        default: return element("\(tab)-navigator")
        }
    }

    private func isShown(_ tab: String) -> Bool {
        content(tab).exists
    }

    func testPickingATabShowsItAndTheHiddenSidebar() throws {
        try writeNotebook(relativePath: "alpha.ipynb", cells: [markdownCell("Alpha palette prose")])
        launchApp(openPath: "alpha.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        waitForTextInWebView("Alpha palette prose", timeout: 25)
        setSidebarVisible(true)
        waitFor(element("sidebar-tab-files"), timeout: 10)
        XCTAssertTrue(waitUntil(timeout: 10) { self.isShown("files") }, "the sidebar starts on Files")

        // A shown sidebar switches tab.
        pick("Show Running in the Sidebar")
        XCTAssertTrue(waitUntil(timeout: 10) { self.isShown("running") }, "Running shows")

        // A hidden one comes back on the tab.
        setSidebarVisible(false)
        pick("Show Journals in the Sidebar")
        waitFor(element("navigator-sidebar"), timeout: 10)
        XCTAssertTrue(waitUntil(timeout: 10) { self.isShown("journals") }, "Journals shows with the sidebar")
        XCTAssertFalse(isShown("running"))
    }
}
#endif
