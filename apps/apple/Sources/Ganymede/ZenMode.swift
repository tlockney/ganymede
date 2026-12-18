import Foundation

/// A window's layout as Zen mode saves it on entering (#1173): whether the
/// sidebar, inspector, terminal panel and toolbar were shown, and the area
/// that filled the window, if any. The window keeps it as JSON, so a
/// window that quit in Zen mode can put its layout back.
struct ZenSnapshot: Codable, Equatable {
    var sidebar: Bool
    var inspector: Bool
    var panel: Bool
    var toolbar: Bool
    var filled: WindowArea?

    /// The layout of a window with everything showing and nothing filling
    /// it: what a snapshot that can't be read gives back.
    static let allShown = ZenSnapshot(
        sidebar: true, inspector: true, panel: false, toolbar: true, filled: nil)

    /// The JSON the window stores: `""` only if encoding failed, which for
    /// these fields it doesn't.
    func encoded() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

extension ZenSnapshot {
    /// The snapshot a window stored, or nil for `""` (not in Zen mode) and
    /// for text that isn't one.
    init?(stored: String) {
        guard !stored.isEmpty,
            let snapshot = try? JSONDecoder().decode(ZenSnapshot.self, from: Data(stored.utf8))
        else { return nil }
        self = snapshot
    }
}

/// Zen mode (#1173): the window hides its sidebar, inspector, terminal
/// panel and toolbar, and, with the setting on, the status bar. Pure, so
/// the Mac and iPad windows share it and tests cover it without a window.
enum ZenMode {
    /// UserDefaults key for "Hide status bar in Zen mode", default on.
    static let hidesStatusBarKey = "zen.hidesStatusBar"

    /// What the window shows again on leaving Zen mode: a panel shown now
    /// (opened during Zen mode) stays shown, and one hidden now comes back
    /// to how it was before. The fill is the one from before, unless
    /// something filled the window during Zen mode.
    static func restored(from snapshot: ZenSnapshot, now: ZenSnapshot) -> ZenSnapshot {
        ZenSnapshot(
            sidebar: now.sidebar || snapshot.sidebar,
            inspector: now.inspector || snapshot.inspector,
            panel: now.panel || snapshot.panel,
            toolbar: now.toolbar || snapshot.toolbar,
            filled: now.filled ?? snapshot.filled
        )
    }

    /// What a window does to enter or leave Zen mode: the text it stores
    /// (`""` once out) and the layout it applies. The window only applies it.
    struct Plan: Equatable {
        var snapshot: String
        var layout: ZenSnapshot
    }

    /// Entering: store the layout as it is, and hide everything, with no fill.
    static func enter(current: ZenSnapshot) -> Plan {
        Plan(
            snapshot: current.encoded(),
            layout: ZenSnapshot(
                sidebar: false, inspector: false, panel: false, toolbar: false, filled: nil))
    }

    /// Leaving: `restored` from what was stored (everything shown if that
    /// can't be read) and `now`. A window opening in Zen mode (`onLaunch`)
    /// puts no fill back, as fills aren't kept across launches.
    static func exit(stored: String, now: ZenSnapshot, onLaunch: Bool) -> Plan {
        let saved = ZenSnapshot(stored: stored) ?? .allShown
        var layout = restored(from: saved, now: now)
        if onLaunch { layout.filled = nil }
        return Plan(snapshot: "", layout: layout)
    }

    /// What the iPad's split view shows while the window decides its
    /// columns (a size change, a fill starting or ending, entering Zen mode):
    /// hidden in Zen mode, in portrait or narrow Split View, and under a
    /// fill that hides the sidebar; otherwise the system's choice.
    static func iPadColumns(inZen: Bool, portrait: Bool, hidesSidebar: Bool) -> SidebarColumns {
        inZen || portrait || hidesSidebar ? .hidden : .automatic
    }

    /// What a fill starting or ending does to the iPad's columns: hidden in
    /// Zen mode or under a fill that hides the sidebar; the system's choice
    /// when a fill ends in a wide window; nil, no change, when it ends in
    /// portrait, where the person may have shown the column again (⌃⌘S).
    static func iPadColumnsOnFillChange(
        inZen: Bool, portrait: Bool, hidesSidebar: Bool
    ) -> SidebarColumns? {
        if hidesSidebar || inZen { return .hidden }
        return portrait ? nil : .automatic
    }

    /// The columns on leaving Zen mode, from whether the sidebar showed
    /// before: the system's choice, which a portrait window hides itself.
    static func iPadColumnsOnExit(sidebar: Bool) -> SidebarColumns {
        sidebar ? .automatic : .hidden
    }

    /// Whether the status bar draws: the person's preference, unless Zen
    /// mode is on and the setting hides it there.
    static func showsStatusBar(preference: Bool, zen: Bool, hideInZen: Bool) -> Bool {
        preference && !(zen && hideInZen)
    }
}

/// The View menu's Zen mode and toolbar items, and the palette's rows for
/// them (#1173): one set of titles, keys and ids, so they can't drift.
enum ZenMenu {
    static let enterTitle = "Enter Zen Mode"
    static let exitTitle = "Exit Zen Mode"
    static let showToolbarTitle = "Show Toolbar"
    static let hideToolbarTitle = "Hide Toolbar"

    /// The keys as the palette writes them; the menus' shortcuts are ⌃⌘Z
    /// and ⌥⌘T.
    static let zenKeys = "⌃⌘Z"
    static let toolbarKeys = "⌥⌘T"

    /// The page command ids the window runs from the palette.
    static let zenID = "toggle-zen"
    static let toolbarID = "toggle-toolbar"

    /// What the menu item says: what choosing it does.
    static func zenTitle(inZen: Bool) -> String {
        inZen ? exitTitle : enterTitle
    }

    static func toolbarTitle(shown: Bool) -> String {
        shown ? hideToolbarTitle : showToolbarTitle
    }

    /// Whether the View menu's Zen mode and toolbar items are disabled on
    /// iOS: on the iPhone, which has neither, while no scene offers them
    /// (`hasToggles`: the focused value or the key scene's), so the items
    /// don't take ⌃⌘Z and ⌥⌘T from a hardware keyboard to do nothing. Never
    /// on the iPad, where a menu built before the scene's toggles arrived
    /// would keep the items disabled (#1219). Pure, so it is unit-tested
    /// (#1458); `ZenCommands.swift` passes the idiom and the toggles.
    static func unavailable(isPad: Bool, hasToggles: Bool) -> Bool {
        !isPad && !hasToggles
    }
}
