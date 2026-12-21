#if os(macOS)
import XCTest

/// The Mac's API Reference tab inserts an example into the window's
/// TypeScript notebook through the page's real command path (#1186, #1211):
/// `callAsyncJavaScript` runs `insert-snippet`, the page's answer comes back
/// as a Bool, and on true the notebook's tab shows with the new cell.
@MainActor
final class MacReferenceTabUITests: GanymedeUITestCase {
    func testReferenceTabInsertLandsInTheNotebookAndShowsIt() throws {
        try writeNotebook(relativePath: "alpha.ipynb", cells: [codeCell("console.log('alpha-ready');")])

        launchApp(openPath: "alpha.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        waitForTextInWebView("alpha-ready", timeout: 30)
        let window = app.windows.firstMatch
        XCTAssertEqual(codeCells(in: window), 1, "alpha starts with one code cell")

        // With a notebook window open, the reference opens as a tab of it.
        app.menuBars.menuBarItems["Help"].click()
        app.menuBars.menuBarItems["Help"].menuItems["API Reference"].click()
        XCTAssertTrue(
            waitUntil(timeout: 20) { !self.notebookIsShown(in: window) },
            "the reference tab covers the notebook")

        var insert: XCUIElement?
        XCTAssertTrue(
            waitUntil(timeout: 25) {
                insert = self.insertButtons(in: window).allElementsBoundByIndex.first { $0.isEnabled }
                return insert != nil
            },
            "an enabled Insert into notebook button")
        try XCTUnwrap(insert).click()

        // The page took it (true), so the notebook's tab shows, with the
        // example's cell.
        XCTAssertTrue(waitUntil(timeout: 20) { self.notebookIsShown(in: window) }, "the notebook's tab is selected")
        XCTAssertTrue(
            waitUntil(timeout: 20) { self.codeCells(in: window) == 2 },
            "one more code cell, not \(codeCells(in: window))")
        let example = NSPredicate(format: "label CONTAINS 'display' OR value CONTAINS 'display'")
        XCTAssertTrue(
            waitUntil(timeout: 10) { window.webViews.textViews.matching(example).firstMatch.exists },
            "the new cell holds the example's code")
    }

    /// A web page's button on macOS has its text as its title, not label.
    private func insertButtons(in window: XCUIElement) -> XCUIElementQuery {
        window.webViews.buttons.matching(
            NSPredicate(format: "title == 'Insert into notebook' OR label == 'Insert into notebook'"))
    }

    /// Whether `window` shows a notebook (its page, with a Run button).
    private func notebookIsShown(in window: XCUIElement) -> Bool {
        let run = window.descendants(matching: .any).matching(identifier: "run-button").firstMatch
        return (try? run.snapshot()) != nil
    }

    /// The code cells' editors: the most in any of the window's web views.
    private func codeCells(in window: XCUIElement) -> Int {
        window.webViews.allElementsBoundByIndex.map { $0.textViews.count }.max() ?? 0
    }
}
#endif
