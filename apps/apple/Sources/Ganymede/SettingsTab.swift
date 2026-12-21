import Foundation

/// The tabs of the app's one Settings (#332): the Mac's Settings window
/// and the iPad and iPhone's Settings screen. The page asks for one by
/// name (`settings` message, `showAppSettings` in `native.ts`) where it
/// would otherwise show a sheet of its own.
enum SettingsTab: String, CaseIterable, Identifiable {
    case general, appearance, kernels, remotes, agent, shortcuts, device, developer

    var id: String { rawValue }

    /// The tab the Settings window shows, kept across launches.
    static let defaultsKey = "settingsTab"

    /// Whether Settings shows the Developer tab (General's "Show Developer
    /// Settings", #698), off by default.
    static let developerKey = "showDeveloperSettings"

    /// The tab to show: Developer falls back to General while it's hidden,
    /// as when the tab kept from the last launch is Developer and the
    /// switch has since been turned off.
    func shown(developer: Bool) -> SettingsTab {
        self == .developer && !developer ? .general : self
    }

    /// A tab the page names, or nil for anything else. Not Developer:
    /// that is for the person to turn on.
    init?(message body: Any) {
        guard let name = body as? String, let tab = SettingsTab(rawValue: name), tab != .developer else {
            return nil
        }
        self = tab
    }

    /// A tab named by a `ganymede://settings?tab=…` URL (#494): allowlisted
    /// case-insensitively, never `.developer`.
    init?(urlTab name: String) {
        guard let tab = SettingsTab(rawValue: name.lowercased()), tab != .developer else {
            return nil
        }
        self = tab
    }

    /// The iOS Settings `NavigationStack` path for `tab`: tabs that live at
    /// the root of `SettingsScreen` open the root (`[]`); sub-screens push
    /// straight to that tab.
    static func iosPath(for tab: SettingsTab?) -> [SettingsTab] {
        switch tab {
        case .appearance, .agent, .device, .shortcuts: [tab!]
        case nil, .general, .kernels, .remotes, .developer: []
        }
    }
}

/// Queues a Settings-tab open request on macOS until a SwiftUI view registers
/// `@Environment(\.openSettings)` (e.g. cold launch from tapping a widget's
/// `ganymede://settings?tab=device` link, #494).
@MainActor
final class SettingsOpenCoordinator {
    private var pending: SettingsTab?
    private var opener: ((SettingsTab) -> Void)?

    func register(_ open: @escaping (SettingsTab) -> Void) {
        opener = open
        if let tab = pending {
            pending = nil
            open(tab)
        }
    }

    func show(_ tab: SettingsTab) {
        if let opener {
            opener(tab)
        } else {
            pending = tab
        }
    }
}

extension Notification.Name {
    /// A page asked for Settings at a tab (`SettingsTab` is the userInfo's
    /// `tab`); on iOS, for the scene whose page is the object.
    static let showAppSettings = Notification.Name("GanymedeShowAppSettings")
}
