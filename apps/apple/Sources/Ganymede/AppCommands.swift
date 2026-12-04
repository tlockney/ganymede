import Foundation
import SwiftUI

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

/// A menu key (#1167): what the iPad menu's `.keyboardShortcut` calls take
/// and the palette writes as glyphs, so the two can't drift.
struct MenuShortcut: Equatable {
    var key: KeyEquivalent
    var modifiers: EventModifiers = .command

    /// The glyphs the Mac's palette rows use: modifiers `⌃⌥⇧⌘`, then the key.
    var glyphs: String {
        var out = ""
        if modifiers.contains(.control) { out += "⌃" }
        if modifiers.contains(.option) { out += "⌥" }
        if modifiers.contains(.shift) { out += "⇧" }
        if modifiers.contains(.command) { out += "⌘" }
        let c = key.character
        out += c == "\t" ? "⇥" : String(c).uppercased()
        return out
    }
}

extension View {
    /// `keyboardShortcut` from a shared `MenuShortcut`.
    func keyboardShortcut(_ shortcut: MenuShortcut) -> some View {
        keyboardShortcut(shortcut.key, modifiers: shortcut.modifiers)
    }
}

/// The keys of the menu commands the palette lists on the iPad (#1167).
enum IPadMenuShortcut {
    static let newTab = MenuShortcut(key: "t")
    static let closeTab = MenuShortcut(key: "w")
    static let nextTab = MenuShortcut(key: .tab, modifiers: [.control])
    static let previousTab = MenuShortcut(key: .tab, modifiers: [.control, .shift])
    static let terminalPanel = MenuShortcut(key: "`", modifiers: [.control])
    static let codeFontBigger = MenuShortcut(key: "+")
    static let codeFontSmaller = MenuShortcut(key: "-")
    static let codeFontActualSize = MenuShortcut(key: "0")
}

/// The iPad menu's titles that the menu and the palette both say (#1167), so
/// the two can't drift. The iPad's Fill Screen is not the Mac's Fill Window.
enum IPadMenuTitle {
    static let newTab = "New Tab"
    static let closeTab = "Close Tab"
    static let nextTab = "Select Next Tab"
    static let previousTab = "Select Previous Tab"
    static let fillScreen = "Fill Screen"
    static let restoreLayout = FillWindowTitle.restore
}

/// What the iPad menu's commands in the page's palette depend on (#1167); a
/// change resends the list.
struct IPadMenuState: Equatable {
    /// Whether the bottom panel shows.
    var panelShown: Bool
    /// Whether an area fills the window (`workspaceLayout.filled != nil`).
    var filled: Bool
    /// Whether the scene has iPad tabs, so New Tab, Close Tab and the tab
    /// cycling exist (`iPadTabCommands` is published). Always true where
    /// `sendAppCommands` runs today (`iPadRoot` only); kept for the table's
    /// own correctness.
    var hasTabs: Bool
    var canClose: Bool
    var canCycle: Bool
    /// Whether Help › API Reference can open (not under a full-screen cover).
    var apiReferenceAvailable: Bool
}

/// The iPad menu's commands that the page's palette doesn't list itself
/// (#1167), with the menu's titles and keys, in the Mac's `menu:` ids. Left
/// out: what the page lists (New Notebook, Save, journal, the Cell and
/// Kernel menus, Find, New DuckDB Console), and the sidebar, inspector,
/// Zen and toolbar rows (`AppCommandList`).
enum IPadMenuCommands {
    static func items(_ s: IPadMenuState) -> [AppCommandItem] {
        var items: [AppCommandItem] = []
        if s.hasTabs {
            items += [
                AppCommandItem(
                    id: "menu:new-tab", label: IPadMenuTitle.newTab, group: "Window",
                    keys: IPadMenuShortcut.newTab.glyphs, enabled: true),
                AppCommandItem(
                    id: "menu:close-tab", label: IPadMenuTitle.closeTab, group: "Window",
                    keys: IPadMenuShortcut.closeTab.glyphs, enabled: s.canClose),
                AppCommandItem(
                    id: "menu:next-tab", label: IPadMenuTitle.nextTab, group: "Window",
                    keys: IPadMenuShortcut.nextTab.glyphs, enabled: s.canCycle),
                AppCommandItem(
                    id: "menu:previous-tab", label: IPadMenuTitle.previousTab, group: "Window",
                    keys: IPadMenuShortcut.previousTab.glyphs, enabled: s.canCycle),
            ]
        }
        items += [
            AppCommandItem(
                id: "menu:terminal-panel",
                label: ToolbarMenu.terminalPanelTitle(shown: s.panelShown), group: "View",
                keys: IPadMenuShortcut.terminalPanel.glyphs, enabled: true),
            AppCommandItem(
                id: "menu:fill-window",
                label: s.filled ? IPadMenuTitle.restoreLayout : IPadMenuTitle.fillScreen,
                group: "View", keys: "", enabled: true),
            AppCommandItem(
                id: "menu:code-font-bigger", label: CodeFontMenuTitle.bigger, group: "View",
                keys: IPadMenuShortcut.codeFontBigger.glyphs, enabled: true),
            AppCommandItem(
                id: "menu:code-font-smaller", label: CodeFontMenuTitle.smaller, group: "View",
                keys: IPadMenuShortcut.codeFontSmaller.glyphs, enabled: true),
            AppCommandItem(
                id: "menu:code-font-actual-size", label: CodeFontMenuTitle.actualSize,
                group: "View", keys: IPadMenuShortcut.codeFontActualSize.glyphs, enabled: true),
            AppCommandItem(
                id: "menu:api-reference", label: APIReferenceResources.title, group: "Help",
                keys: "", enabled: s.apiReferenceAvailable),
        ]
        return items
    }
}

/// What the iPad does for a palette row's id (#1167): the view maps each
/// to the closure its menu item runs.
enum IPadMenuAction: Equatable {
    case newTab, closeTab, nextTab, previousTab
    case togglePanel, toggleFill
    case codeFontBigger, codeFontSmaller, codeFontActualSize
    case apiReference
}

extension IPadMenuCommands {
    /// The action for `id`: nil for an id the table doesn't list in this
    /// state, or whose row is disabled. Any page can post an id, so only a
    /// listed, enabled row runs.
    static func action(for id: String, state: IPadMenuState) -> IPadMenuAction? {
        guard let row = items(state).first(where: { $0.id == id }), row.enabled else { return nil }
        switch id {
        case "menu:new-tab": return .newTab
        case "menu:close-tab": return .closeTab
        case "menu:next-tab": return .nextTab
        case "menu:previous-tab": return .previousTab
        case "menu:terminal-panel": return .togglePanel
        case "menu:fill-window": return .toggleFill
        case "menu:code-font-bigger": return .codeFontBigger
        case "menu:code-font-smaller": return .codeFontSmaller
        case "menu:code-font-actual-size": return .codeFontActualSize
        case "menu:api-reference": return .apiReference
        default: return nil
        }
    }

    /// The whole list the iPad sends: the window's View commands, then the
    /// menu's.
    static func sentItems(app: AppCommandState, menu: IPadMenuState) -> [AppCommandItem] {
        AppCommandList.items(
            sidebarShown: app.sidebarShown,
            sidebarAvailable: app.sidebarAvailable,
            inspectorShown: app.inspectorShown,
            inspectorAvailable: app.inspectorAvailable,
            zen: app.zen,
            toolbarShown: app.toolbarShown
        ) + items(menu)
    }
}
