#if os(macOS)
import Foundation

/// Whether the windows and their tabs come back at the next start (#1224).
/// macOS drops window restoration state, and `@SceneStorage` with it, at Quit
/// unless the app's `NSQuitAlwaysKeepsWindows` default is true, and reads
/// that only at launch. So the app always sets it, and acts on the person's
/// choice itself, which then applies at once: with the setting off it closes
/// its windows at Quit and leaves out what a restored window saved
/// (`SavedTabsWait`).
enum ReopenWindows {
    /// The choice in Settings › General; absent is on.
    static let key = "reopenWindows"
    static let systemKey = "NSQuitAlwaysKeepsWindows"

    static func isOn(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    /// Has macOS keep the windows, whatever System Settings says. Called
    /// before AppKit starts, and not under UI tests
    /// (`UITestHarness.prepare` says why).
    static func keepWindows(in defaults: UserDefaults) {
        defaults.set(true, forKey: systemKey)
    }

    /// Whether Quit closes the windows first, so none is saved. Under UI
    /// tests only when restoring is what is tested.
    static func closesWindowsAtQuit(
        reopens: Bool, underUITest: Bool, restorationUnderTest: Bool
    ) -> Bool {
        !reopens && (!underUITest || restorationUnderTest)
    }
}
#endif
