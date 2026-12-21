#if os(macOS)
import XCTest

/// Unmuting a server whose kernels' device calls were muted for the
/// session (ganymede-ui#1222): the notebook toolbar's Unmute and
/// Settings › Device › Muted Servers. `--uitest-mute-this-device` starts
/// the app with this Mac's own server muted, as a mute from one of its
/// dialogs would leave it, so no remote kernel's dialog is needed.
/// The dialog's own mute button is `MacRemoteAndIntegrationUITests`'.
@MainActor
final class MacDeviceMuteUITests: GanymedeUITestCase {
    private let serverName = "Mute Test Server"

    private var unmuteButton: XCUIElement { element("unmute-host-button") }

    private var settingsWindow: XCUIElement {
        app.windows.matching(
            NSPredicate(format: "identifier == 'com_apple_SwiftUI_Settings_window' OR title IN {'Settings', 'General', 'Device'}")
        ).firstMatch
    }

    private func launchMuted(_ notebook: String) throws {
        try writeNotebook(relativePath: notebook, cells: [codeCell("console.log(1);")])
        launchApp(
            openPath: notebook, windowSize: "1200x760",
            extraArguments: ["--uitest-mute-this-device", serverName])
        waitForNotebookOpen(timeout: 30)
    }

    /// Settings › Device, open.
    private func openDeviceSettings() -> XCUIElement {
        app.typeKey(",", modifierFlags: .command)
        let window = settingsWindow
        waitFor(window, timeout: 10)
        window.toolbars.buttons["Device"].firstMatch.click()
        return window
    }

    func testTheToolbarsUnmuteShowsWhileMutedAndUnmutes() throws {
        try launchMuted("muted-toolbar.ipynb")
        let button = waitFor(unmuteButton, timeout: 15)
        XCTAssertTrue(
            button.label.contains(serverName) || (button.title).contains(serverName),
            "the button names the server: label '\(button.label)', title '\(button.title)'")
        button.click()
        waitForDisappear(unmuteButton, timeout: 10)

        // Settings lists no muted server now.
        let settings = openDeviceSettings()
        XCTAssertFalse(settings.staticTexts["Muted Servers"].waitForExistence(timeout: 2))
        XCTAssertFalse(settings.buttons["Unmute \(serverName)"].exists)
    }

    func testSettingsListsTheMutedServerAndUnmutesIt() throws {
        try launchMuted("muted-settings.ipynb")
        waitFor(unmuteButton, timeout: 15)

        let settings = openDeviceSettings()
        let unmute = settings.buttons["Unmute \(serverName)"].firstMatch
        waitFor(unmute, timeout: 10)
        XCTAssertTrue(settings.staticTexts["Muted Servers"].exists, "the section's header")
        unmute.click()
        waitForDisappear(unmute, timeout: 5)
        XCTAssertFalse(settings.staticTexts["Muted Servers"].exists, "the section goes with the last muted server")

        // The notebook's toolbar follows: its Unmute goes too.
        settings.buttons[XCUIIdentifierCloseWindow].firstMatch.click()
        waitForDisappear(settings, timeout: 5)
        waitForDisappear(unmuteButton, timeout: 10)
    }
}
#endif
