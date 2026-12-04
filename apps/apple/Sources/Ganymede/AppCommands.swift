import Foundation

/// A command the app's menus own, listed in the page's command palette
/// (#1166): the app sends a JSON array of them with its `app-commands`
/// command, and the page runs one by its `id` through its `appCommand`
/// handler.
struct AppCommandItem: Encodable, Equatable {
    /// The page command's id, as `toggle-sidebar` and `toggle-inspector`.
    let id: String
    /// What the menu would say now: `Hide Sidebar` or `Show Sidebar`.
    let label: String
    /// The palette group: `View`.
    let group: String
    /// The menu's key as the menu writes it, `⌃⌘S`; `""` for none.
    let keys: String
    let enabled: Bool
}

/// The View commands the app hands its page's palette (#1166, #1173), each doing
/// what the window's own View item does.
enum AppCommandList {
    static func items(
        sidebarShown: Bool,
        sidebarAvailable: Bool,
        inspectorShown: Bool,
        inspectorAvailable: Bool,
        zen: Bool,
        toolbarShown: Bool
    ) -> [AppCommandItem] {
        var items: [AppCommandItem] = []
        // A compact iPad collapses the split view to one stack that shows
        // the sidebar's list, so its sidebar has no Show or Hide there (#1166).
        if sidebarAvailable {
            items.append(
                AppCommandItem(
                    id: "toggle-sidebar",
                    label: sidebarShown ? "Hide Sidebar" : "Show Sidebar",
                    group: "View",
                    keys: "⌃⌘S",
                    enabled: true
                )
            )
        }
        items.append(
            AppCommandItem(
                id: "toggle-inspector",
                label: inspectorShown ? "Hide Inspector" : "Show Inspector",
                group: "View",
                keys: "⌥⌘0",
                // Only a tab with a notebook has one, as `InspectorCommands`
                // disables its item (#729).
                enabled: inspectorAvailable
            )
        )
        // Zen mode and the toolbar are the window's, on every tab (#1173).
        items.append(
            AppCommandItem(
                id: ZenMenu.zenID,
                label: ZenMenu.zenTitle(inZen: zen),
                group: "View",
                keys: ZenMenu.zenKeys,
                enabled: true
            )
        )
        items.append(
            AppCommandItem(
                id: ZenMenu.toolbarID,
                label: ZenMenu.toolbarTitle(shown: toolbarShown),
                group: "View",
                keys: ZenMenu.toolbarKeys,
                enabled: true
            )
        )
        return items
    }

    /// The `app-commands` command's argument: `items` as JSON.
    static func json(_ items: [AppCommandItem]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(items) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// What showing the sidebar from the palette does (#1166), from whether it
/// shows and whether a filled area folds it away.
enum SidebarToggleAction: Equatable {
    /// A filled area folds the sidebar away: restore the layout, then show it.
    case restoreAndShow
    /// It shows without a fill: hide it.
    case hide
    /// It is hidden or folded: show it, restoring the layout if a fill folds it.
    case show
}

enum SidebarToggle {
    /// The action for the palette's Show/Hide Sidebar, as the Mac and iPad
    /// windows' own sidebar toggles do it.
    static func action(shown: Bool, foldedByFill: Bool) -> SidebarToggleAction {
        if foldedByFill { return .restoreAndShow }
        return shown ? .hide : .show
    }
}

/// What the app's commands in the page's palette depend on (#1166): the
/// window sends its active page a new list whenever any of it changes.
struct AppCommandState: Equatable {
    /// The active tab.
    var page: UUID?
    /// Whether its page has posted its state: a freshly loaded page has none,
    /// and gets the list when it first does.
    var ready: Bool
    /// Whether the sidebar shows, which a filled area may fold away.
    var sidebarShown: Bool
    /// Whether this window has a sidebar to show: the Mac always, the iPad
    /// only when its split view has a column.
    var sidebarAvailable: Bool
    /// The area filling the window, if any.
    var filled: WindowArea?
    /// Whether the inspector shows, and whether this tab has one.
    var inspectorShown: Bool
    var inspectorAvailable: Bool
    /// Whether the window is in Zen mode, and whether its toolbar shows (#1173).
    var zen: Bool
    var toolbarShown: Bool
}
