import XCTest

/// Captures dark and light Fremont Bridge screenshots across Mac, iPad, and iPhone (#919, #844).
@MainActor
final class ScreenshotUITests: GanymedeUITestCase {
    private var fremontDir: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        fremontDir = rootDir.appendingPathComponent("fremont", isDirectory: true)
        #if os(macOS)
        _ = try copyFremontFixture(to: fremontDir, rewriteKernelForIOS: false)
        #else
        _ = try copyFremontFixture(to: fremontDir, rewriteKernelForIOS: true)
        #endif
    }

    #if os(macOS)
    func testCaptureMacScreenshots() throws {
        try captureMac(appearance: "light", attachmentName: "mac-light.png")
        app.terminate()
        try captureMac(appearance: "dark", attachmentName: "mac-dark.png")
    }

    private func captureMac(appearance: String, attachmentName: String) throws {
        launchApp(
            root: fremontDir,
            appearance: appearance,
            openPath: "2026-11-09-fremont-bridge.ipynb",
            windowSize: "1280x820"
        )
        waitForNotebookOpen(timeout: 30)
        waitForTextInWebView("Fremont Bridge", timeout: 25)
        trustNotebookIfPromptedMac()

        let web = app.webViews.firstMatch
        waitFor(web, timeout: 15)
        // Allow SVG charts and fonts to settle cleanly before capture.
        RunLoop.current.run(until: Date().addingTimeInterval(2.0))

        let window = app.windows.firstMatch
        waitFor(window, timeout: 10)
        let attachment = XCTAttachment(screenshot: window.screenshot())
        attachment.name = attachmentName
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func trustNotebookIfPromptedMac() {
        let trust = element("trust-button")
        guard trust.waitForExistence(timeout: 3), trust.isHittable else { return }
        trust.click()
        let confirm = app.dialogs.buttons["Trust"].firstMatch
        if confirm.waitForExistence(timeout: 5) {
            confirm.click()
        } else {
            let sheetConfirm = app.sheets.buttons["Trust"].firstMatch
            if sheetConfirm.waitForExistence(timeout: 3) {
                sheetConfirm.click()
            }
        }
        waitForDisappear(trust, timeout: 10)
    }
    #endif

    #if os(iOS)
    func testCaptureIOSScreenshots() throws {
        let prefix = isPad ? "ipad" : "iphone"
        XCUIDevice.shared.orientation = isPad ? .landscapeLeft : .portrait
        try captureIOS(appearance: "light", attachmentName: "\(prefix)-light.png")
        app.terminate()
        try captureIOS(appearance: "dark", attachmentName: "\(prefix)-dark.png")
    }

    private func captureIOS(appearance: String, attachmentName: String) throws {
        launchApp(
            root: fremontDir,
            appearance: appearance,
            openPath: "2026-11-09-fremont-bridge.ipynb"
        )
        XCUIDevice.shared.orientation = isPad ? .landscapeLeft : .portrait
        if isPad {
            waitForNotebookOpen(timeout: 35)
        } else {
            // Journal-mode notebooks on iPhone replace `run-button` with the
            // section outline bar (`phone-journal-outline-button`).
            let barReady = waitUntil(timeout: 35) {
                let run = self.element("run-button")
                let journalOutline = self.element("phone-journal-outline-button")
                return self.isEnabledNow(run) || journalOutline.exists
            }
            XCTAssertTrue(barReady, "Timed out waiting for notebook or journal bar on iPhone")
        }
        let web = app.webViews.firstMatch
        waitFor(web, timeout: 30)
        waitForTextInWebView("Fremont Bridge", timeout: 30)
        trustNotebookIfPromptedIOS()

        RunLoop.current.run(until: Date().addingTimeInterval(2.0))
        let screenshot = XCUIScreen.main.screenshot()
        let attachment = makeIOSAttachment(from: screenshot)
        attachment.name = attachmentName
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func makeIOSAttachment(from screenshot: XCUIScreenshot) -> XCTAttachment {
        guard isPad, needsUprightRedraw(screenshot.image) else {
            return XCTAttachment(screenshot: screenshot)
        }
        let upright = uprightImage(screenshot)
        if let png = upright.pngData() {
            return XCTAttachment(data: png, uniformTypeIdentifier: "public.png")
        }
        return XCTAttachment(screenshot: screenshot)
    }

    private func trustNotebookIfPromptedIOS() {
        if isPad {
            let trust = element("trust-button")
            guard trust.waitForExistence(timeout: 3), trust.isHittable else { return }
            trust.tap()
        } else {
            let more = element("more-menu")
            guard more.waitForExistence(timeout: 3), more.isHittable else { return }
            more.tap()
            let trustMenu = app.buttons["Trust Notebook"].firstMatch
            guard trustMenu.waitForExistence(timeout: 3) else {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2)).tap()
                return
            }
            trustMenu.tap()
        }
        let alertTrust = app.alerts.buttons["Trust"].firstMatch
        if alertTrust.waitForExistence(timeout: 5) {
            alertTrust.tap()
        }
    }
    #endif
}
