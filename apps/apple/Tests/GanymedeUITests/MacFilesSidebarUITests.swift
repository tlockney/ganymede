#if os(macOS)
import XCTest

/// The Mac Files sidebar's rows (#1200, from the by-hand checks of #787 and
/// #791): a click on a folder's name toggles it, the disclosure arrow still
/// does, a right-click opens the row's menu, and Up, Down, Right, Left and
/// Return act on the selected row without opening a file by accident.
///
/// The tree: `Alpha/` (holding `Beta/deep.ipynb` and `inner.ipynb`),
/// `top.ipynb` and `zeta.ipynb`. Folders list before files, so Down from
/// `Alpha` selects `Beta`, then `inner.ipynb`. The window opens `top.ipynb`;
/// `zeta.ipynb` stays closed until a key opens it.
@MainActor
final class MacFilesSidebarUITests: GanymedeUITestCase {
    private func openTree() throws -> XCUIElement {
        try writeNotebook(relativePath: "top.ipynb", cells: [markdownCell("Top notebook prose")])
        try writeNotebook(relativePath: "zeta.ipynb", cells: [markdownCell("Zeta notebook prose")])
        try writeNotebook(relativePath: "Alpha/inner.ipynb", cells: [markdownCell("Inner notebook prose")])
        try writeNotebook(relativePath: "Alpha/Beta/deep.ipynb", cells: [markdownCell("Deep notebook prose")])
        launchApp(openPath: "top.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        waitForTextInWebView("Top notebook prose", timeout: 25)
        setSidebarVisible(true)
        let filesTab = element("sidebar-tab-files")
        if filesTab.exists { filesTab.click() }
        return waitFor(element("folder-sidebar"), timeout: 10)
    }

    /// Two clicks on one row closer together than the double-click interval
    /// would be a double click.
    private func pause() {
        RunLoop.current.run(until: Date().addingTimeInterval(0.8))
    }

    func testAFolderToggledByItsNameItsArrowAndItsMenu() throws {
        let sidebar = try openTree()
        let alpha = waitFor(sidebarRow("Alpha", in: sidebar), timeout: 10)
        let inner = sidebarRow("inner.ipynb", in: sidebar)
        XCTAssertFalse(inner.exists, "Alpha starts collapsed")

        // A click on the folder's name expands it; another collapses it.
        alpha.click()
        waitFor(inner, timeout: 5)
        pause()
        alpha.click()
        waitForDisappear(inner, timeout: 5)
        pause()

        // The disclosure arrow still toggles it. Alpha is the only folder at
        // the top, so the first arrow is its own.
        let arrow = waitFor(sidebar.disclosureTriangles.firstMatch, timeout: 5)
        arrow.click()
        waitFor(inner, timeout: 5)
        pause()
        sidebar.disclosureTriangles.firstMatch.click()
        waitForDisappear(inner, timeout: 5)
        pause()

        // A right-click opens the folder's menu, and a file's.
        alpha.rightClick()
        waitFor(app.menuItems["New Notebook Here"].firstMatch, timeout: 5)
        app.typeKey(.escape, modifierFlags: [])
        waitForDisappear(app.menuItems["New Notebook Here"].firstMatch, timeout: 5)
        XCTAssertFalse(inner.exists, "the right-click didn't toggle the folder")
        pause()
        let top = waitFor(sidebarRow("top.ipynb", in: sidebar), timeout: 5)
        top.rightClick()
        // Show in Finder is in no menu of the menu bar, so it is the row's.
        waitFor(app.menuItems["Show in Finder"].firstMatch, timeout: 5)
        app.typeKey(.escape, modifierFlags: [])
        waitForDisappear(app.menuItems["Show in Finder"].firstMatch, timeout: 5)
    }

    func testArrowKeysAndReturnActOnTheSelectedRow() throws {
        let sidebar = try openTree()
        let alpha = waitFor(sidebarRow("Alpha", in: sidebar), timeout: 10)
        let inner = sidebarRow("inner.ipynb", in: sidebar)
        let deep = sidebarRow("deep.ipynb", in: sidebar)
        let tabs = elements("workspace-tab").count

        // A click selects the folder and expands it; the list has the keys.
        alpha.click()
        waitFor(inner, timeout: 5)

        // ← collapses the selected folder, → expands it, → again changes
        // nothing (#787 step 2).
        app.typeKey(.leftArrow, modifierFlags: [])
        waitForDisappear(inner, timeout: 5)
        app.typeKey(.rightArrow, modifierFlags: [])
        waitFor(inner, timeout: 5)
        app.typeKey(.rightArrow, modifierFlags: [])
        pause()
        XCTAssertTrue(inner.exists, "→ on an expanded folder changes nothing")
        XCTAssertFalse(deep.exists, "→ on Alpha didn't expand Beta")

        // ↓ moves the selection to Beta: → expands Beta, not Alpha (#787
        // step 1), and ← collapses it again.
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.rightArrow, modifierFlags: [])
        waitFor(deep, timeout: 5)
        app.typeKey(.leftArrow, modifierFlags: [])
        waitForDisappear(deep, timeout: 5)

        // ↓ to inner.ipynb opens nothing (#787 step 1).
        app.typeKey(.downArrow, modifierFlags: [])
        pause()
        XCTAssertEqual(elements("workspace-tab").count, tabs, "↓ opened no tab")
        XCTAssertFalse(webText("Inner notebook prose").exists, "↓ opened no notebook")

        // ← on a notebook in a folder selects the folder; ← again collapses
        // it (#791 step 1).
        app.typeKey(.leftArrow, modifierFlags: [])
        pause()
        XCTAssertTrue(inner.exists, "the first ← only selected Alpha")
        app.typeKey(.leftArrow, modifierFlags: [])
        waitForDisappear(inner, timeout: 5)

        // ← on a collapsed folder at the top does nothing (#791 step 1).
        app.typeKey(.leftArrow, modifierFlags: [])
        pause()
        XCTAssertTrue(alpha.exists)
        XCTAssertFalse(inner.exists)

        // Return on a folder expands it, and again collapses it (#787 step 3).
        app.typeKey(.return, modifierFlags: [])
        waitFor(inner, timeout: 5)
        app.typeKey(.return, modifierFlags: [])
        waitForDisappear(inner, timeout: 5)

        // ↓ past Alpha selects top.ipynb, ↓ again zeta.ipynb; neither opens
        // (#787 step 1).
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.downArrow, modifierFlags: [])
        pause()
        XCTAssertEqual(elements("workspace-tab").count, tabs, "↓ opened no tab")
        XCTAssertFalse(webText("Zeta notebook prose").exists, "↓ opened no notebook")

        // ↑ moves the selection without opening a file either (#787 step
        // 1): up to Alpha, expand it, down to top.ipynb, then ↑ onto
        // inner.ipynb.
        app.typeKey(.upArrow, modifierFlags: [])
        app.typeKey(.upArrow, modifierFlags: [])
        app.typeKey(.rightArrow, modifierFlags: [])
        waitFor(inner, timeout: 5)
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.upArrow, modifierFlags: [])
        pause()
        XCTAssertEqual(elements("workspace-tab").count, tabs, "↑ opened no tab")
        XCTAssertFalse(webText("Inner notebook prose").exists, "↑ opened no notebook")

        // ← on a top-level notebook changes nothing (#791 step 2): Alpha
        // stays expanded, and the selection stays on zeta.ipynb, so Return
        // opens it (#787 step 3). Had ← moved the selection to Alpha,
        // Return would collapse Alpha; to top.ipynb, it would show the
        // notebook already open.
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.downArrow, modifierFlags: [])
        app.typeKey(.leftArrow, modifierFlags: [])
        pause()
        XCTAssertTrue(inner.exists, "← on zeta.ipynb didn't collapse Alpha")
        XCTAssertEqual(elements("workspace-tab").count, tabs)
        app.typeKey(.return, modifierFlags: [])
        waitForTextInWebView("Zeta notebook prose", timeout: 25)
    }
}
#endif
