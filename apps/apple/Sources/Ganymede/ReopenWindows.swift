#if os(macOS)
import Foundation

/// Whether the windows and their tabs come back at the next start (#1224).
/// macOS drops window restoration state, and `@SceneStorage` with it, at Quit
/// unless the app's `NSQuitAlwaysKeepsWindows` default is true: the person's
/// choice is kept under our own key and written there. macOS reads it at
/// launch, so with the setting off the app also closes its windows at Quit
/// and leaves out what a restored window saved (`SavedTabsWait`).
enum ReopenWindows {
    /// The choice in Settings › General; absent is on.
    static let key = "reopenWindows"
    static let systemKey = "NSQuitAlwaysKeepsWindows"

    static func isOn(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    /// Writes the choice where macOS reads it. An explicit false when off,
    /// so the System Settings choice doesn't apply instead.
    static func apply(to defaults: UserDefaults) {
        defaults.set(isOn(in: defaults), forKey: systemKey)
    }

    /// Whether Quit closes the windows first, so none is saved. Under UI
    /// tests only when restoring is what is tested.
    static func closesWindowsAtQuit(
        reopens: Bool, underUITest: Bool, restorationUnderTest: Bool
    ) -> Bool {
        !reopens && (!underUITest || restorationUnderTest)
    }

    /// Keeps the choice and applies it. Under UI tests the system key is
    /// left alone (`UITestHarness.prepare` says why).
    static func set(
        _ on: Bool, in defaults: UserDefaults, writesSystemKey: Bool = !UITestHarness.isActive
    ) {
        defaults.set(on, forKey: key)
        if writesSystemKey { apply(to: defaults) }
    }
}
#endif
