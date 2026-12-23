#if os(macOS)
import Foundation

/// Whether the windows and their tabs come back at the next start (#1224).
/// macOS drops window restoration state, and `@SceneStorage` with it, at Quit
/// unless the app's `NSQuitAlwaysKeepsWindows` default is true, and reads
/// that only at launch. So the app always sets it, and acts on the person's
/// choice itself, which then applies at once.
///
/// macOS can bring back a window as it was before the setting was turned off,
/// even much later: it saves late, and a crash skips that. So a window saves
/// a stamp with its tabs, and turning the setting off changes the stamp:
/// what has another one is left out.
enum ReopenWindows {
    /// The choice in Settings › General; absent is on.
    static let key = "reopenWindows"
    /// The stamp of what may come back; absent, as in windows saved by a
    /// version without one, until the setting is first turned off.
    static let stampKey = "reopenWindowsStamp"
    /// What a window saves for a stamp while the setting is off.
    static let offStamp = "off"
    static let systemKey = "NSQuitAlwaysKeepsWindows"

    static func isOn(in defaults: UserDefaults) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    static func set(_ on: Bool, in defaults: UserDefaults) {
        if !on { defaults.set(UUID().uuidString, forKey: stampKey) }
        defaults.set(on, forKey: key)
    }

    /// What a window saves beside its tabs now.
    static func stamp(in defaults: UserDefaults) -> String {
        isOn(in: defaults) ? defaults.string(forKey: stampKey) ?? "" : offStamp
    }

    /// Whether a window that saved `stamp` comes back as it was.
    static func reopens(stamp: String, in defaults: UserDefaults) -> Bool {
        isOn(in: defaults) && stamp == self.stamp(in: defaults)
    }

    /// Has macOS keep the windows, whatever System Settings says. Called
    /// before AppKit starts, and not under UI tests
    /// (`UITestHarness.prepare` says why).
    static func keepWindows(in defaults: UserDefaults) {
        defaults.set(true, forKey: systemKey)
    }
}
#endif
