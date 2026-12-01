#if os(iOS)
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

        XCUIDevice.shared.orientation = .landscapeLeft
        launchApp(openPath: "guide.ipynb")
        waitForNotebookOpen(timeout: 35)
        waitForTextInWebView("Intro prose", timeout: 25)

        // Landscape shows sidebar, navigator tabs, touch tab strip, and inline outline card (#914).
        waitFor(element("sidebar-tab-files"), timeout: 10)
        waitFor(element("ipad-tab-strip"), timeout: 10)
        waitFor(element("ipad-sidebar-outline-card"), timeout: 10)

        element("sidebar-tab-outline").tap()
        let sectionTwo = app.buttons.containing(NSPredicate(format: "label CONTAINS 'Section Two'")).firstMatch
        waitFor(sectionTwo, timeout: 10)
        sectionTwo.tap()

        element("sidebar-tab-running").tap()
        element("sidebar-tab-search").tap()
        waitFor(element("find-field"), timeout: 5)
        element("sidebar-tab-files").tap()

        // Portrait rotation auto-hides the sidebar column and restoring landscape brings it back (#208).
        XCUIDevice.shared.orientation = .portrait
        waitUntil(timeout: 10) { !element("sidebar-tab-files").isHittable }

        XCUIDevice.shared.orientation = .landscapeLeft
        waitFor(element("sidebar-tab-files"), timeout: 10)
    }

    func testIPadMultiTabSwitchingPreservesStateAndClosesTab() throws {
        try XCTSkipUnless(isPad, "iPad-only multi-WebView tab strip test")

        try writeNotebook(
            relativePath: "alpha.ipynb",
            cells: [
                markdownCell("# Alpha Notebook"),
                codeCell("console.log('ALPHA_LIVE_' + (40 + 2));"),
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
}
#endif
