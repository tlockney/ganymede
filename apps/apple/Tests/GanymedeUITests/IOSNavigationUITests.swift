#if os(iOS)
import UIKit
import XCTest

/// iPad & iPhone navigation, orientation, swipe-back preservation, and outline
/// scrolling UI tests (#208, #209, #288, #357, #913–#915).
@MainActor
final class IOSNavigationUITests: GanymedeUITestCase {
    func testIPadOrientationSidebarAutoHideAndOutlineNavigation() throws {
        try XCTSkipUnless(isPad, "iPad-only split view & portrait auto-hide test")

        try writeNotebook(
            relativePath: "guide.ipynb",
            cells: [
                markdownCell("# Section One\n\nIntro prose."),
                codeCell("console.log('ipad-nav-ok');"),
                markdownCell("## Section Two\n\nDetails."),
                markdownCell("## Section Three\n\nWrap up."),
            ]
        )
        try writeNotebook(
            relativePath: "moons.ipynb",
            cells: [
                markdownCell("# Moons Overview\n\nOrbital notes."),
                markdownCell("## Europa Notes\n\nIce shell."),
            ]
        )

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "guide.ipynb")
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("Intro prose", timeout: 25)

        // Landscape shows sidebar, unified Find tab, and touch tab strip — without the bottom outline card.
        waitFor(element("sidebar-tab-files"), timeout: 10)
        waitFor(element("ipad-tab-strip"), timeout: 10)
        XCTAssertFalse(element("ipad-sidebar-outline-card").exists)
        XCTAssertFalse(element("sidebar-tab-outline").exists)
        XCTAssertFalse(element("sidebar-tab-search").exists)

        // Find tab shows the outline while the field is empty, and searches notebook + files when typed (#879).
        element("sidebar-tab-find").tap()
        let findField = element("find-field")
        waitFor(findField, timeout: 5)
        let sectionTwo = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Section Two'")).firstMatch
        waitFor(sectionTwo, timeout: 10)
        sectionTwo.tap()

        findField.tap()
        findField.typeText("ipad-nav-ok")
        let matchButton = app.buttons.containing(NSPredicate(format: "label CONTAINS 'ipad-nav-ok'")).firstMatch
        waitFor(matchButton, timeout: 10)
        let clearButton = element("find-clear-button")
        waitFor(clearButton, timeout: 5)
        clearButton.tap()
        waitFor(sectionTwo, timeout: 10)

        // Searching for another file lists folder matches and opens them from Find (#1073).
        findField.tap()
        findField.typeText("moons")
        let moonsMatch = app.buttons.containing(NSPredicate(format: "label CONTAINS 'moons'")).firstMatch
        waitFor(moonsMatch, timeout: 10)
        moonsMatch.tap()
        waitForTextInWebView("Orbital notes", timeout: 20)
        waitFor(clearButton, timeout: 5)
        clearButton.tap()
        let europaHeading = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Europa Notes'")).firstMatch
        waitFor(europaHeading, timeout: 10)

        element("sidebar-tab-running").tap()
        element("sidebar-tab-files").tap()

        // Portrait rotation auto-hides the sidebar column and restoring landscape brings it back (#208).
        XCUIDevice.shared.orientation = .portrait
        waitUntil(timeout: 10) { !isHittableNow(element("sidebar-tab-files")) }

        XCUIDevice.shared.orientation = .landscapeLeft
        waitFor(element("sidebar-tab-files"), timeout: 10)
    }

    func testIPadMultiTabSwitchingPreservesStateAndClosesTab() throws {
        try XCTSkipUnless(isPad, "iPad-only multi-WebView tab strip test")

        try writeNotebook(
            relativePath: "alpha.ipynb",
            // The code cell comes first: Run runs the active cell, which is
            // the first one when the notebook opens. With the heading first,
            // Run rendered the Markdown cell and moved on, and no kernel
            // started (#1190).
            cells: [
                codeCell("console.log('ALPHA_LIVE_' + (40 + 2));"),
                markdownCell("# Alpha Notebook"),
            ]
        )
        try writeNotebook(
            relativePath: "beta.ipynb",
            cells: [
                markdownCell("# Beta Notebook"),
                codeCell("console.log('BETA_LIVE_OK');"),
            ]
        )

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "alpha.ipynb")
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("Alpha Notebook", timeout: 25)
        waitFor(element("ipad-tab-strip"), timeout: 10)

        // Run cell in alpha so we can verify its output stays live across tab switches.
        element("run-button").tap()
        waitForTextInWebView("ALPHA_LIVE_42", timeout: 30)

        // Open beta.ipynb from the sidebar: opens as a second tab alongside alpha.
        let betaRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'beta' OR title CONTAINS 'beta'"))
            .firstMatch
        waitFor(betaRow, timeout: 15)
        betaRow.tap()

        waitForTextInWebView("Beta Notebook", timeout: 25)
        let tabStrip = element("ipad-tab-strip")
        let alphaTab = tabStrip.buttons.matching(NSPredicate(format: "label CONTAINS 'Alpha' OR label CONTAINS 'alpha'")).firstMatch
        waitFor(alphaTab, timeout: 10)

        // Switch back to alpha tab: live output is preserved immediately.
        alphaTab.tap()
        waitForTextInWebView("ALPHA_LIVE_42", timeout: 10)

        // Close alpha via its active-tab × button: switches cleanly to beta.
        let closeButton = element("ipad-tab-close")
        waitFor(closeButton, timeout: 10)
        closeButton.tap()

        waitForTextInWebView("Beta Notebook", timeout: 15)
    }

    /// Tabs that aren't selected keep their web views alive but out of the
    /// accessibility tree, so VoiceOver can't reach a page that isn't on
    /// screen (#1227). The tree holds the selected tab's page only, the
    /// reference tab's included, and the alive tab keeps its state.
    func testIPadHiddenTabsWebViewsStayOutOfTheAccessibilityTree() throws {
        try XCTSkipUnless(isPad, "iPad-only multi-WebView tab test")

        // Each step that opens a page starts a web content process. On a busy
        // CI runner the kernel's page took 17 s to load, and in another run
        // hadn't after 33 s (#1249). A page that never loads still fails.
        let newPageTimeout: TimeInterval = 90

        try writeNotebook(
            relativePath: "hide-alpha.ipynb",
            cells: [codeCell("console.log('HIDE_ALPHA_LIVE_' + (40 + 2));"), markdownCell("# Hide Alpha")]
        )
        try writeNotebook(
            relativePath: "hide-beta.ipynb",
            cells: [markdownCell("# Hide Beta")]
        )
        try writeNotebook(
            relativePath: "hide-gamma.ipynb",
            cells: [markdownCell("# Hide Gamma")]
        )

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "hide-alpha.ipynb")
        waitForNotebookOpen(timeout: newPageTimeout)
        waitForPageText("Hide Alpha", timeout: newPageTimeout)
        waitFor(element("ipad-tab-strip"), timeout: 10)
        element("run-button").tap()
        waitForPageText("HIDE_ALPHA_LIVE_42", timeout: newPageTimeout)
        // The app wrote the kernel log a failed test prints (#1249).
        XCTAssertTrue(
            waitUntil(timeout: 10) {
                kernelLogText.contains("page ready") && kernelLogText.contains("answered: message")
            },
            "kernel log: \(kernelLogText)")

        for name in ["hide-beta", "hide-gamma"] {
            let row = app.descendants(matching: .any)
                .matching(NSPredicate(format: "label CONTAINS %@ OR title CONTAINS %@", name, name))
                .firstMatch
            waitFor(row, timeout: 15)
            row.tap()
            waitForPageText("Hide \(name.dropFirst(5).capitalized)", timeout: newPageTimeout)
        }

        let tabs = elements("ipad-tab")
        XCTAssertTrue(waitUntil(timeout: 10) { tabs.count >= 3 }, "three notebook tabs are open")

        // Three live pages, one in the tree: the selected tab's.
        let notebooks = ["hide-alpha", "hide-beta", "hide-gamma"]
        assertReachablePages(["hide-gamma"], of: notebooks, "three tabs open, Gamma selected")

        // Selecting another tab swaps which one it is.
        let alphaTab = element("ipad-tab-strip").buttons.matching(NSPredicate(format: "label CONTAINS[c] 'alpha'")).firstMatch
        waitFor(alphaTab, timeout: 10)
        alphaTab.tap()
        waitForPageText("HIDE_ALPHA_LIVE_42", timeout: 15)
        assertReachablePages(["hide-alpha"], of: notebooks, "Alpha selected")

        // The reference tab hides every notebook's page, and its own web view
        // hides while a notebook shows.
        waitFor(element("sidebar-tab-reference"), timeout: 15).tap()
        let entry = app.buttons
            .containing(NSPredicate(format: "label CONTAINS 'jupyter.display'"))
            .firstMatch
        waitFor(entry, timeout: 20).tap()
        waitFor(element("api-reference-view"), timeout: 25)
        assertReachablePages([], of: notebooks, "reference selected")
        // The heading of the entry it opened at, `jupyter.display(obj, options?)`.
        let referenceText = app.webViews.staticTexts
            .containing(NSPredicate(format: "label CONTAINS 'display(obj'")).firstMatch
        XCTAssertTrue(waitUntil(timeout: newPageTimeout) { referenceText.exists }, "the reference page is in the tree")
        alphaTab.tap()
        waitForPageText("HIDE_ALPHA_LIVE_42", timeout: 15)
        assertReachablePages(["hide-alpha"], of: notebooks, "back on Alpha")
        XCTAssertTrue(
            waitUntil(timeout: 15) { !referenceText.exists },
            "the hidden reference page is out of the tree")
    }

    /// A text file tab the iPad isn't showing keeps its text view, but out
    /// of the accessibility tree, as a hidden notebook's page is (#1227).
    func testIPadHiddenEditorTabStaysOutOfTheAccessibilityTree() throws {
        try XCTSkipUnless(isPad, "iPad-only tab accessibility test")

        try writeNotebook(
            relativePath: "hide-host.ipynb",
            cells: [markdownCell("# Hide Host")]
        )
        _ = try writeTextFile(relativePath: "hide-draft.txt", contents: "HIDDEN_DRAFT_TEXT\nline 2")

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "hide-host.ipynb")
        waitForNotebookOpen(timeout: 35)
        waitForPageText("Hide Host", timeout: 25)
        waitFor(element("ipad-tab-strip"), timeout: 10)

        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'hide-draft' OR title CONTAINS 'hide-draft'"))
            .firstMatch
        waitFor(row, timeout: 15)
        row.tap()

        let editor = app.textViews.matching(identifier: "editor-text-view")
        func showsDraft() -> Bool {
            editor.firstMatch.exists && (editor.firstMatch.value as? String ?? "").contains("HIDDEN_DRAFT_TEXT")
        }
        if !waitUntil(timeout: 30, condition: { showsDraft() }) {
            dumpWebViewDiagnostics("text file selected")
            XCTFail("the selected text file tab's text isn't in the tree")
        }

        // Back on the notebook: the file tab is still open, its text view out
        // of the tree.
        let tabStrip = element("ipad-tab-strip")
        let hostTab = tabStrip.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'host'")).firstMatch
        waitFor(hostTab, timeout: 10).tap()
        waitForPageText("Hide Host", timeout: 15)
        let fileTab = tabStrip.buttons.matching(NSPredicate(format: "label CONTAINS 'hide-draft'")).firstMatch
        XCTAssertTrue(fileTab.exists, "the text file tab stays open")
        if !waitUntil(timeout: 15, condition: { editor.count == 0 }) {
            dumpWebViewDiagnostics("notebook selected, file tab hidden")
            XCTFail("the hidden text file tab's text view is in the tree (\(editor.count) text views)")
        }

        // Selecting the file tab again puts its text back.
        fileTab.tap()
        XCTAssertTrue(
            waitUntil(timeout: 15) { showsDraft() },
            "the reselected text file tab's text is back in the tree")
    }

    /// Waits for `text` anywhere in the tree, as `waitForTextInWebView` does,
    /// and prints the tree when it times out.
    private func waitForPageText(_ text: String, timeout: TimeInterval, file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        let found = waitUntil(timeout: timeout) {
            self.app.staticTexts.containing(predicate).firstMatch.exists
                || self.app.textViews.matching(predicate).firstMatch.exists
        }
        if !found {
            dumpWebViewDiagnostics("waiting for \(text)")
            XCTFail("Timed out waiting for text '\(text)' in web view", file: file, line: line)
        }
    }

    /// Asserts that, of `notebooks`, only `expected` have their page in the
    /// accessibility tree: a page's document is an element labeled with its
    /// notebook's name. Counting `app.webViews` doesn't work: one page is
    /// several nested web view elements, and the in-app kernel's web view
    /// sits inside the page it is lent to (#1227).
    private func assertReachablePages(
        _ expected: [String], of notebooks: [String], _ step: String,
        file: StaticString = #filePath, line: UInt = #line
    ) {
        func reachable() -> [String] {
            notebooks.filter {
                app.webViews.otherElements.matching(NSPredicate(format: "label == %@", $0)).firstMatch.exists
            }
        }
        if !waitUntil(timeout: 15, condition: { reachable() == expected }) {
            dumpWebViewDiagnostics(step)
            XCTFail("\(step): pages in the tree \(reachable()), expected \(expected)", file: file, line: line)
        }
    }

    /// Prints the accessibility tree to the log and attaches it, for a
    /// failure in a run on CI (#1227).
    private func dumpWebViewDiagnostics(_ step: String) {
        let tree = app.debugDescription
        print("=== #1227 \(step): tree\n\(tree)\n=== #1227 end")
        let attachment = XCTAttachment(string: tree)
        attachment.name = "\(step) tree"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    /// While a cell is edited with the on-screen keyboard, the iPhone's
    /// header strip and bottom bar go, and the key row's Hide keyboard brings
    /// them back (ganymede#1241).
    func testIPhoneEditingACellMakesRoomForCode() throws {
        try checkEditingMakesRoom(.portrait)
    }

    /// In landscape the keyboard leaves least room (ganymede#1241).
    func testIPhoneEditingACellMakesRoomForCodeInLandscape() throws {
        addTeardownBlock { @MainActor in XCUIDevice.shared.orientation = .portrait }
        try checkEditingMakesRoom(.landscapeLeft)
    }

    private func checkEditingMakesRoom(_ orientation: UIDeviceOrientation) throws {
        try XCTSkipIf(isPad, "iPhone-only bars")

        try writeNotebook(relativePath: "room.ipynb", cells: [codeCell("'ROOM_FOR_CODE'")])
        openOnPhone("room", orientation: orientation)
        waitFor(element("phone-header-strip"), timeout: 10)

        let hide = try editShowingKeyboard(codeText("ROOM_FOR_CODE"))
        waitForDisappear(element("phone-bottom-bar"), timeout: 10)
        waitForDisappear(element("phone-header-strip"), timeout: 10)
        // The system's form bar, with its arrows and checkmark.
        waitForDisappear(app.toolbars["Toolbar"].buttons["Done"], timeout: 10)

        hide.tap()
        waitFor(element("phone-bottom-bar"), timeout: 10)
        waitFor(element("phone-header-strip"), timeout: 10)
    }

    /// The last cell of a long notebook, tapped low on the screen, ends above
    /// the key row (ganymede#1241).
    func testIPhoneTappingTheLastCellKeepsItAboveTheKeyRow() throws {
        try XCTSkipIf(isPad, "iPhone-only bars")

        let cells = (1...30).map { codeCell("'CELL_\($0)'") } + [codeCell("'LAST_CELL'")]
        try writeNotebook(relativePath: "long.ipynb", cells: cells)
        openOnPhone("long", orientation: .portrait)
        waitFor(codeText("CELL_1"), timeout: 25)

        let last = codeText("LAST_CELL")
        for _ in 0..<30 where !(last.exists && last.isHittable) {
            app.webViews.firstMatch.swipeUp(velocity: .slow)
        }
        let hide = try editShowingKeyboard(last)
        let top = app.navigationBars.firstMatch
        let onScreen = waitUntil(timeout: 10) {
            last.exists && hide.exists && last.frame.maxY <= hide.frame.minY
                && last.frame.minY >= top.frame.maxY
        }
        XCTAssertTrue(onScreen, "the tapped cell is not between the navigation bar and the key row")
    }

    /// Next cell onto a code cell selects it without opening the keyboard
    /// (ganymede#1241).
    func testIPhoneNextCellLeavesTheKeyboardDown() throws {
        try XCTSkipIf(isPad, "iPhone-only bottom bar")

        try writeNotebook(relativePath: "steps.ipynb", cells: [codeCell("'FIRST_STEP'"), codeCell("'NEXT_STEP'")])
        openOnPhone("steps", orientation: .portrait)

        // Without a software keyboard the check below would prove nothing.
        let hide = try editShowingKeyboard(codeText("FIRST_STEP"))
        hide.tap()
        let keyboard = app.keyboards.firstMatch
        waitForDisappear(keyboard, timeout: 10)
        waitFor(element("phone-bottom-bar"), timeout: 10)

        let next = app.buttons["Next cell"].firstMatch
        waitFor(next, timeout: 10)
        next.tap()
        let stepper = element("phone-stepper-label")
        XCTAssertTrue(
            waitUntil(timeout: 10) { stepper.exists && stepper.label == "Cell 2 of 2" },
            "Next cell did not move to the second cell")
        // The keyboard would take a moment to come up.
        XCTAssertFalse(
            keyboard.waitForExistence(timeout: 3) && keyboard.isHittable, "Next cell opened the keyboard")
        XCTAssertTrue(element("phone-bottom-bar").exists)
    }

    private func openOnPhone(_ stem: String, orientation: UIDeviceOrientation) {
        XCUIDevice.shared.orientation = orientation
        launchApp()
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR title CONTAINS %@", stem, stem))
            .firstMatch
        waitFor(row, timeout: 25)
        row.tap()
        waitForNotebookOpen(timeout: 35)
        waitFor(element("phone-bottom-bar"), timeout: 10)
    }

    private func codeText(_ text: String) -> XCUIElement {
        app.webViews.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }

    /// Taps `code` and answers the key row's Hide keyboard, or skips the test
    /// where no software keyboard shows.
    private func editShowingKeyboard(_ code: XCUIElement) throws -> XCUIElement {
        waitFor(code, timeout: 25)
        code.tap()
        // A simulator with a hardware keyboard connected shows no software one.
        let keyboard = app.keyboards.firstMatch
        guard keyboard.waitForExistence(timeout: 10), keyboard.frame.height > 120 else {
            throw XCTSkip("The simulator showed no software keyboard: disconnect its hardware keyboard")
        }
        let hide = app.webViews.buttons["Hide keyboard"].firstMatch
        waitFor(hide, timeout: 10)
        return hide
    }

    func testIPhoneSwipeBackPreservesPageAndKernelAndOutlineSheetScrolls() throws {
        try XCTSkipIf(isPad, "iPhone-only NavigationStack & Outline sheet test")

        var cells: [[String: Any]] = [
            codeCell("console.log('KEEP_KERNEL_' + (19 + 23));"),
        ]
        for i in 1...12 {
            cells.append(markdownCell("# Heading \(i)\n\nParagraph \(i)."))
        }
        try writeNotebook(relativePath: "counter.ipynb", cells: cells)

        XCUIDevice.shared.orientation = .portrait
        launchApp()

        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'counter' OR title CONTAINS 'counter'"))
            .firstMatch
        waitFor(row, timeout: 25)
        row.tap()

        waitForNotebookOpen(timeout: 35)
        waitFor(element("phone-header-strip"), timeout: 10)
        waitFor(element("phone-bottom-bar"), timeout: 10)

        element("run-button").tap()
        waitForTextInWebView("KEEP_KERNEL_42", timeout: 30)

        // Edge-swipe back to the folder list, then tap counter.ipynb again: outputs stay (#357).
        let leftEdge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5))
        let midScreen = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
        leftEdge.press(forDuration: 0.05, thenDragTo: midScreen)

        waitFor(row, timeout: 15)
        row.tap()
        waitFor(element("phone-bottom-bar"), timeout: 10)
        waitForTextInWebView("KEEP_KERNEL_42", timeout: 15)

        // Open Outline sheet, scroll to bottom heading, tap to jump (#288, #915).
        element("phone-outline-button").tap()
        let sheet = element("outline-sheet")
        waitFor(sheet, timeout: 10)
        let targetHeading = sheet.buttons.containing(NSPredicate(format: "label CONTAINS 'Heading 12'")).firstMatch
        if !targetHeading.isHittable {
            sheet.swipeUp()
        }
        waitFor(targetHeading, timeout: 10)
        targetHeading.tap()
        waitForDisappear(sheet, timeout: 10)
    }

    func testIPadSidebarRowsStayUnderTheHeaderInDark() throws {
        try checkRowsStayUnderTheSidebarHeader(appearance: "dark")
    }

    func testIPadSidebarRowsStayUnderTheHeaderInLight() throws {
        try checkRowsStayUnderTheSidebarHeader(appearance: "light")
    }

    /// The sidebar header's tint is translucent, so no row may be behind it:
    /// its pixels are the same scrolled as not, and every tab's list starts
    /// below it (#1300).
    private func checkRowsStayUnderTheSidebarHeader(appearance: String) throws {
        try XCTSkipUnless(isPad, "iPad-only sidebar header test")

        for i in 0..<40 {
            try writeTextFile(relativePath: String(format: "strip-row-%02d.txt", i), contents: "row \(i)")
        }

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(appearance: appearance)

        let picker = waitFor(element("sidebar-tab-files"), timeout: 35)
        let list = waitFor(element("navigator-sidebar"), timeout: 10)
        // Far enough down to stay on screen after the scroll.
        let row = sidebarRow("strip-row-08.txt", in: list)
        waitFor(row, timeout: 25)

        // Found by identifier: the section under the header can be labelled
        // "Ganymede" too.
        let top = waitFor(element("ipad-sidebar-title"), timeout: 10).frame.minY
        let strip = CGRect(x: 0, y: top, width: list.frame.maxX, height: picker.frame.maxY - top)
        try checkStripStaysStill(strip, scrolling: list, watching: row, name: "files, \(appearance)")

        for name in ["files", "find", "running", "journals", "recents", "reference"] {
            waitFor(element("sidebar-tab-\(name)"), timeout: 10).tap()
            let pane = waitFor(element(name == "reference" ? "reference-pages" : "navigator-sidebar"), timeout: 20)
            XCTAssertTrue(
                waitUntil(timeout: 10) { pane.frame.minY >= picker.frame.maxY - 1 },
                "\(name): the list at \(pane.frame) starts above the tabs' bottom, \(picker.frame.maxY)")
            add(screenshot("\(name) tab, \(appearance)"))

            // Reference has its own list, below its filter field: the header
            // and the field are compared too. The field isn't focused, so no
            // caret blinks in the strip.
            if name == "reference" {
                let entry = app.buttons
                    .containing(NSPredicate(format: "label CONTAINS 'jupyter.display'"))
                    .firstMatch
                waitFor(entry, timeout: 20)
                let above = CGRect(x: 0, y: top, width: pane.frame.maxX, height: pane.frame.minY - top)
                try checkStripStaysStill(above, scrolling: pane, watching: entry, name: "\(name), \(appearance)")
            }
        }
    }

    /// Scrolls `list` and expects the pixels of `strip`, above it, to stay as
    /// they were. `row`, one of the list's, shows that it did scroll: it
    /// moved, or left the accessibility tree.
    private func checkStripStaysStill(
        _ strip: CGRect, scrolling list: XCUIElement, watching row: XCUIElement, name: String
    ) throws {
        let atRest = try settledStrip(strip)
        // A blank capture compares equal with itself, and would pass.
        XCTAssertFalse(
            try isOneColour(atRest),
            "\(name): the header strip at \(strip) is one flat colour, so the screenshot missed the header")
        let before = try row.snapshot().frame

        let start = list.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.7))
        // On a slow runner one drag can move the list only a few points.
        var after: CGRect?
        var moved = false
        for _ in 0..<4 where !moved {
            start.press(
                forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 0, dy: -200)),
                withVelocity: .slow, thenHoldForDuration: 0.3)
            moved = waitUntil(timeout: 2) {
                after = (try? row.snapshot())?.frame
                guard let frame = after else { return true }
                return frame.minY < before.minY - 50 || frame.minX < before.minX - 50
            }
        }
        XCTAssertTrue(
            moved,
            "\(name): the list did not scroll: row was at \(before), is at \(String(describing: after))")

        let scrolled = try settledStrip(strip)

        add(attachment(atRest, "header strip at rest, \(name)"))
        add(attachment(scrolled, "header strip scrolled, \(name)"))
        add(screenshot("sidebar scrolled, \(name)"))
        let differing = try differingFraction(atRest, scrolled)
        XCTAssertLessThan(
            differing, 0.002,
            "\(name): rows show through the header: \(String(format: "%.4f", differing)) of its pixels changed")
    }

    /// `rect` of the app (in points) once two successive screenshots agree.
    private func settledStrip(_ rect: CGRect) throws -> CGImage {
        var last = try strip(rect)
        var failure: Error?
        let settled = waitUntil(timeout: 15, pollInterval: 0.5) {
            do {
                let next = try strip(rect)
                let same = try differingFraction(last, next) == 0
                last = next
                return same
            } catch {
                failure = error
                return true
            }
        }
        if let failure { throw failure }
        XCTAssertTrue(settled, "the sidebar header did not settle")
        return last
    }

    /// `rect` of the app (in points), cut from a screenshot drawn upright. The
    /// whole screen's: `app.screenshot()` on a landscape iPad simulator is
    /// cropped, and misses part of the app.
    private func strip(_ rect: CGRect) throws -> CGImage {
        let upright = uprightImage(XCUIScreen.main.screenshot())
        let pixels = try XCTUnwrap(upright.cgImage)
        let scale = CGFloat(pixels.width) / app.frame.width
        let crop = rect.applying(CGAffineTransform(scaleX: scale, y: scale)).integral
        return try XCTUnwrap(pixels.cropping(to: crop), "no pixels at \(crop)")
    }

    /// The share of pixels that differ by more than a little noise in any
    /// channel.
    private func differingFraction(_ a: CGImage, _ b: CGImage) throws -> Double {
        XCTAssertEqual(a.width, b.width)
        XCTAssertEqual(a.height, b.height)
        let first = try rgba(a)
        let second = try rgba(b)
        let count = min(first.count, second.count) / 4
        let differing = (0..<count).filter { differs(first, $0, from: second, $0) }.count
        return Double(differing) / Double(max(count, 1))
    }

    /// Whether every pixel is the first one's colour, give or take noise.
    private func isOneColour(_ image: CGImage) throws -> Bool {
        let data = try rgba(image)
        return !(0..<data.count / 4).contains { differs(data, $0, from: data, 0) }
    }

    private func differs(_ a: [UInt8], _ pixel: Int, from b: [UInt8], _ other: Int) -> Bool {
        (0..<3).contains { abs(Int(a[pixel * 4 + $0]) - Int(b[other * 4 + $0])) > 8 }
    }

    private func rgba(_ image: CGImage) throws -> [UInt8] {
        var data = [UInt8](repeating: 0, count: image.width * image.height * 4)
        try data.withUnsafeMutableBytes { buffer in
            let context = try XCTUnwrap(CGContext(
                data: buffer.baseAddress, width: image.width, height: image.height,
                bitsPerComponent: 8, bytesPerRow: image.width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            context.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        }
        return data
    }

    private func attachment(_ image: CGImage, _ name: String) -> XCTAttachment {
        let attachment = XCTAttachment(image: UIImage(cgImage: image))
        attachment.name = name
        attachment.lifetime = .keepAlways
        return attachment
    }

    private func screenshot(_ name: String) -> XCTAttachment {
        let attachment = XCTAttachment(image: uprightImage(XCUIScreen.main.screenshot()))
        attachment.name = name
        attachment.lifetime = .keepAlways
        return attachment
    }

    /// The tabs and the selected one are back after the app is closed
    /// (#1225). The relaunch ignores the scene's own saved tabs, which
    /// `terminate` may keep and a swipe in the App Switcher drops, so only
    /// what the app keeps can bring them back.
    func testIPadReopensTheLastWindowsTabs() throws {
        try XCTSkipUnless(isPad, "iPad-only tab test")

        try writeNotebook(relativePath: "keep-alpha.ipynb", cells: [markdownCell("# Keep Alpha")])
        try writeNotebook(relativePath: "keep-beta.ipynb", cells: [markdownCell("# Keep Beta")])

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "keep-alpha.ipynb")
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("Keep Alpha", timeout: 25)
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'keep-beta' OR title CONTAINS 'keep-beta'"))
            .firstMatch
        waitFor(row, timeout: 15)
        row.tap()
        waitForPageText("Keep Beta", timeout: 25)

        // Alpha selected: not the last tab, nor the one opened last.
        func tab(_ name: String) -> XCUIElement {
            element("ipad-tab-strip").buttons
                .matching(NSPredicate(format: "label CONTAINS[c] %@", name)).firstMatch
        }
        waitFor(tab("alpha"), timeout: 10).tap()
        XCTAssertTrue(waitUntil(timeout: 10) { tab("alpha").isSelected }, "Alpha is selected")

        closeApp()
        launchApp(keepState: true, extraArguments: ["--uitest-drop-scene-tabs"])
        waitFor(tab("alpha"), timeout: 35)
        waitFor(tab("beta"), timeout: 10)
        XCTAssertEqual(elements("ipad-tab").count, 2)
        XCTAssertTrue(tab("alpha").isSelected, "Alpha is selected again")
        waitForPageText("Keep Alpha", timeout: 25)
    }

    /// The notebook is back after the app is closed, and the list when the
    /// list was showing (#1225).
    func testIPhoneReopensTheNotebookOrTheList() throws {
        try XCTSkipIf(isPad, "iPhone-only NavigationStack test")

        try writeNotebook(relativePath: "keep-solo.ipynb", cells: [markdownCell("# Keep Solo")])

        XCUIDevice.shared.orientation = .portrait
        launchApp()
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'keep-solo' OR title CONTAINS 'keep-solo'"))
            .firstMatch
        waitFor(row, timeout: 25)
        row.tap()
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("Keep Solo", timeout: 25)

        closeApp()
        launchApp(keepState: true)
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("Keep Solo", timeout: 25)

        let leftEdge = app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5))
        let midScreen = app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5))
        leftEdge.press(forDuration: 0.05, thenDragTo: midScreen)
        waitFor(row, timeout: 15)
        waitForDisappear(element("phone-bottom-bar"), timeout: 10)

        closeApp()
        launchApp(keepState: true)
        waitFor(row, timeout: 25)
        XCTAssertFalse(element("phone-bottom-bar").exists, "the list, not the notebook")
    }

    /// A link that launches the app opens over the restored tabs, also when
    /// the selected one is a text file, which has no page (#1225).
    func testIPadLinkAtLaunchOpensOverTheRestoredTabs() throws {
        try XCTSkipUnless(isPad, "iPad-only tab test")

        try writeNotebook(relativePath: "link-alpha.ipynb", cells: [markdownCell("# Link Alpha")])
        try writeNotebook(relativePath: "link-gamma.ipynb", cells: [markdownCell("# Link Gamma")])
        try writeTextFile(relativePath: "link-notes.txt", contents: "plain notes")

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "link-alpha.ipynb")
        waitForNotebookOpen(timeout: 35)
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'link-notes' OR title CONTAINS 'link-notes'"))
            .firstMatch
        waitFor(row, timeout: 15)
        row.tap()

        func tab(_ name: String) -> XCUIElement {
            element("ipad-tab-strip").buttons
                .matching(NSPredicate(format: "label CONTAINS[c] %@", name)).firstMatch
        }
        XCTAssertTrue(waitUntil(timeout: 15) { tab("notes").isSelected }, "The text file is selected")

        closeApp()
        launchApp(
            keepState: true, link: openLink("link-gamma.ipynb"),
            extraArguments: ["--uitest-drop-scene-tabs"])
        waitFor(tab("gamma"), timeout: 35)
        waitFor(tab("alpha"), timeout: 10)
        XCTAssertTrue(tab("notes").exists, "The text file's tab is back")
        XCTAssertTrue(waitUntil(timeout: 15) { tab("gamma").isSelected }, "The link's notebook is selected")
        waitForPageText("Link Gamma", timeout: 25)
    }

    /// A link that launches the app wins over the recorded notebook (#1225).
    func testIPhoneLinkAtLaunchWinsOverTheRecord() throws {
        try XCTSkipIf(isPad, "iPhone-only NavigationStack test")

        try writeNotebook(relativePath: "link-solo.ipynb", cells: [markdownCell("# Link Solo")])
        try writeNotebook(relativePath: "link-other.ipynb", cells: [markdownCell("# Link Other")])

        XCUIDevice.shared.orientation = .portrait
        launchApp()
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS 'link-solo' OR title CONTAINS 'link-solo'"))
            .firstMatch
        waitFor(row, timeout: 25)
        row.tap()
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("Link Solo", timeout: 25)

        closeApp()
        launchApp(keepState: true, link: openLink("link-other.ipynb"))
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("Link Other", timeout: 25)
    }

    /// `ganymede://open?path=` for a file in the test's folder.
    private func openLink(_ name: String) -> URL {
        var link = URLComponents()
        link.scheme = "ganymede"
        link.host = "open"
        link.queryItems = [URLQueryItem(name: "path", value: rootDir.appendingPathComponent(name).path)]
        return link.url!
    }

    /// Sends the app to the background, as leaving it does, then ends it.
    private func closeApp() {
        XCUIDevice.shared.press(.home)
        XCTAssertTrue(
            waitUntil(timeout: 15) {
                app.state == .runningBackground || app.state == .runningBackgroundSuspended
            },
            "the app is in the background")
        app.terminate()
    }
}
#endif
