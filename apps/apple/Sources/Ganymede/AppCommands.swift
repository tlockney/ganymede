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
    /// The menu's key as the menu writes it now, `⌃⌘S` (the person's, if
    /// they chose one); `""` for none.
    let keys: String
    let enabled: Bool
    /// The menu's own key as a Lumino keystroke, `Accel Ctrl S`, which Reset
    /// restores in Settings (#1169); `""` for none.
    var keystroke: String = ""
    /// Whether Settings can give it a key (#1169): false for the system's
    /// own menu items and any the app doesn't draw with a key of its own.
    var rebindable: Bool = false
}

extension AppCommandItem {
    /// A command with a key equivalent of the app's own (#1169): `fixed` is
    /// its key until the person's `user` map says another, and `rebindable`
    /// says whether Settings may.
    init(
        id: String, label: String, group: String, fixed: MenuShortcut?, rebindable: Bool = true,
        enabled: Bool, user: [String: String]
    ) {
        self.init(
            id: id, label: label, group: group,
            keys: UserMenuKeys.glyphs(id: id, fixed: fixed, user: user), enabled: enabled,
            keystroke: fixed.flatMap(UserMenuKeys.keystroke(for:)) ?? "", rebindable: rebindable)
    }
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
        toolbarShown: Bool,
        userKeys: [String: String] = [:]
    ) -> [AppCommandItem] {
        var items: [AppCommandItem] = []
        // A compact iPad collapses the split view to one stack that shows
        // the sidebar's list, so its sidebar has no Show or Hide there (#1166).
        if sidebarAvailable {
            // The system's Show/Hide Sidebar owns its key (`SidebarCommands`).
            items.append(
                AppCommandItem(
                    id: "toggle-sidebar",
                    label: sidebarShown ? "Hide Sidebar" : "Show Sidebar",
                    group: "View",
                    fixed: AppMenuShortcut.sidebar,
                    rebindable: false,
                    enabled: true,
                    user: userKeys
                )
            )
        }
        items.append(
            AppCommandItem(
                id: "toggle-inspector",
                label: inspectorShown ? "Hide Inspector" : "Show Inspector",
                group: "View",
                fixed: AppMenuShortcut.inspector,
                // Only a tab with a notebook has one, as `InspectorCommands`
                // disables its item (#729).
                enabled: inspectorAvailable,
                user: userKeys
            )
        )
        // Zen mode and the toolbar are the window's, on every tab (#1173).
        items.append(
            AppCommandItem(
                id: ZenMenu.zenID,
                label: ZenMenu.zenTitle(inZen: zen),
                group: "View",
                fixed: AppMenuShortcut.zen,
                enabled: true,
                user: userKeys
            )
        )
        items.append(
            AppCommandItem(
                id: ZenMenu.toolbarID,
                label: ZenMenu.toolbarTitle(shown: toolbarShown),
                group: "View",
                fixed: AppMenuShortcut.toolbar,
                enabled: true,
                user: userKeys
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

/// The sidebar's navigator tabs as palette commands (#1193): one row per tab
/// the window's sidebar shows, with the key the tab's button has, each
/// showing that tab (and the sidebar first, when it is hidden). The keys are
/// `FixedMenuKeys`' `key:sidebar-*` rows already, which the conflict check
/// reads, so these rows send no `keystroke`: Settings lists no second row for
/// the same key.
enum NavigatorTabCommands {
    /// The ids' prefix, `sidebar-tab:files`. Not `key:`, which the page's
    /// palette leaves out.
    static let idPrefix = "sidebar-tab:"

    static func id(_ tab: NavigatorTab) -> String { idPrefix + tab.rawValue }

    /// What the row says: the tab's name, as `FixedMenuKeys` says it.
    static func label(_ tab: NavigatorTab) -> String { "Show \(tab.title) in the Sidebar" }

    /// The rows for `tabs` (`NavigatorTab.tabs(for:)`), in the sidebar's order.
    static func items(
        tabs: [NavigatorTab], platform: NavigatorTab.SidebarPlatform = NavigatorTab.platform
    ) -> [AppCommandItem] {
        tabs.map { tab in
            AppCommandItem(
                id: id(tab), label: label(tab), group: "View",
                keys: MenuShortcut(
                    key: tab.shortcut, modifiers: NavigatorTab.shortcutModifiers(for: platform)
                ).glyphs,
                enabled: true)
        }
    }

    /// The tab a palette id names, if the window shows it: any page can post
    /// an id, so a tab the sidebar doesn't have (Recents on a machine) does
    /// nothing.
    static func tab(for id: String, in tabs: [NavigatorTab]) -> NavigatorTab? {
        guard id.hasPrefix(idPrefix) else { return nil }
        let name = String(id.dropFirst(idPrefix.count))
        return tabs.first { $0.rawValue == name }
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
        if let name = Self.keyNames.first(where: { $0.key == key })?.glyph { return out + name }
        return out + String(key.character).uppercased()
    }

    /// The glyphs of the keys that aren't one character, as the Mac's menus
    /// write them.
    private static let keyNames: [(key: KeyEquivalent, glyph: String)] = [
        (.tab, "⇥"), (.return, "↩"), (.space, "Space"), (.delete, "⌫"), (.deleteForward, "⌦"),
        (.escape, "⎋"), (.upArrow, "↑"), (.downArrow, "↓"), (.leftArrow, "←"), (.rightArrow, "→"),
        (.home, "↖"), (.end, "↘"), (.pageUp, "⇞"), (.pageDown, "⇟"),
    ]
}

/// The fixed keys of the app's commands that the palette lists (#1169),
/// shared by the menus that draw them and the rows that name them, so the
/// two can't drift. The sidebar's is the system's, so the person can't
/// change it; a command with no key here has none until the person gives it
/// one. The tab, panel and code font keys are `IPadMenuShortcut`'s.
enum AppMenuShortcut {
    static let sidebar = MenuShortcut(key: "s", modifiers: [.control, .command])
    static let inspector = MenuShortcut(key: "0", modifiers: [.command, .option])
    static let zen = MenuShortcut(key: "z", modifiers: [.control, .command])
    static let toolbar = MenuShortcut(key: "t", modifiers: [.command, .option])
    /// The iPad's Help › Keyboard Shortcuts (#1345). The Mac's item has no key:
    /// the page owns ⌥⌘/ there.
    static let keyboardShortcuts = MenuShortcut(key: "/", modifiers: [.command, .option])
    static let newWindow = MenuShortcut(key: "n", modifiers: [.command, .option])
    static let showAllTabs = MenuShortcut(key: "\\", modifiers: [.command, .shift])
    static let open = MenuShortcut(key: "o")
    static let openFolder = MenuShortcut(key: "o", modifiers: [.command, .shift])
    static let newTerminal = MenuShortcut(key: "`", modifiers: [.control, .shift])
    static let statusBar = MenuShortcut(key: "/")
    static let fillWindow = MenuShortcut(key: .return, modifiers: [.command, .shift])
    /// The system's Settings… item.
    static let settings = MenuShortcut(key: ",")
    static let agentSettings = MenuShortcut(key: ",", modifiers: [.command, .option])
    // Keys of ours that Settings can't change, but a key given to another
    // command must not take (`FixedMenuKeys`).
    static let newNotebook = MenuShortcut(key: "n")
    static let save = MenuShortcut(key: "s")
    static let interrupt = MenuShortcut(key: ".")
    /// The iPad's Cell › Run All Cells; on the Mac Fill Window has the key.
    static let runAllCells = MenuShortcut(key: .return, modifiers: [.command, .shift])
    static let findInNotebook = MenuShortcut(key: "f", modifiers: [.command, .shift])
    /// The Find tab's keys: ⌥⌘4 on the Mac, ⌘4 on the iPad.
    static let findTabMac = MenuShortcut(key: "4", modifiers: [.command, .option])
    static let findTabIPad = MenuShortcut(key: "4")
    /// The iPad's Cell › Find….
    static let find = MenuShortcut(key: "f")
    // The Mac's system menu items, which the app doesn't draw or replace.
    static let quit = MenuShortcut(key: "q")
    static let hide = MenuShortcut(key: "h")
    static let hideOthers = MenuShortcut(key: "h", modifiers: [.command, .option])
    static let minimize = MenuShortcut(key: "m")
    static let enterFullScreen = MenuShortcut(key: "f", modifiers: [.control, .command])
    /// View › Command Palette…, which is fixed in the menu.
    static let commandPalette = MenuShortcut(key: "p", modifiers: [.command, .shift])
}

/// The app's menu keys that Settings can't change (#1169), sent as
/// `rebindable: false` rows with a key so the page's conflict check refuses
/// them: the notebook's and the sidebar's own, the tab keys and the
/// system's Edit menu. The ids start `key:` and are no palette rows. The
/// ones that are ours share their constants with the menus.
enum FixedMenuKeys {
    /// The ids' prefix, which the page's palette leaves out.
    static let idPrefix = "key:"

    struct Key: Equatable {
        let id: String
        let label: String
        let group: String
        let shortcut: MenuShortcut
    }

    /// The navigator tabs' keys, `⌥⌘1`–`⌥⌘7` on the Mac and `⌘1`–`⌘7` on the
    /// iPad, one row for a key.
    private static func sidebarTabs(_ platform: NavigatorTab.SidebarPlatform) -> [Key] {
        var seen: [MenuShortcut] = []
        var keys: [Key] = []
        for tab in NavigatorTab.allCases {
            let shortcut = MenuShortcut(
                key: tab.shortcut, modifiers: NavigatorTab.shortcutModifiers(for: platform))
            guard !seen.contains(shortcut) else { continue }
            seen.append(shortcut)
            keys.append(Key(id: "\(idPrefix)sidebar-\(tab.rawValue)", label: "Show \(tab.title) in the Sidebar", group: "View", shortcut: shortcut))
        }
        return keys
    }

    /// The system's Edit menu, on the Mac.
    private static let edit: [Key] = [
        Key(id: "key:copy", label: "Copy", group: "Edit", shortcut: MenuShortcut(key: "c")),
        Key(id: "key:paste", label: "Paste", group: "Edit", shortcut: MenuShortcut(key: "v")),
        Key(id: "key:cut", label: "Cut", group: "Edit", shortcut: MenuShortcut(key: "x")),
        Key(id: "key:undo", label: "Undo", group: "Edit", shortcut: MenuShortcut(key: "z")),
        Key(
            id: "key:redo", label: "Redo", group: "Edit",
            shortcut: MenuShortcut(key: "z", modifiers: [.command, .shift])),
        Key(id: "key:select-all", label: "Select All", group: "Edit", shortcut: MenuShortcut(key: "a")),
    ]

    /// The Mac menus' keys the app doesn't draw or replace: the system's app
    /// menu (Quit, Hide, Hide Others), Window › Minimize, View › Enter Full
    /// Screen, and our View › Command Palette…, whose key is fixed. A menu
    /// holding a key twice fires the first item in menu order, so a command
    /// given one of these would shadow it or never run.
    private static let macSystem: [Key] = [
        Key(id: "key:quit", label: "Quit", group: "App", shortcut: AppMenuShortcut.quit),
        Key(id: "key:hide", label: "Hide", group: "App", shortcut: AppMenuShortcut.hide),
        Key(id: "key:hide-others", label: "Hide Others", group: "App", shortcut: AppMenuShortcut.hideOthers),
        Key(id: "key:minimize", label: "Minimize", group: "Window", shortcut: AppMenuShortcut.minimize),
        Key(
            id: "key:enter-full-screen", label: "Enter Full Screen", group: "View",
            shortcut: AppMenuShortcut.enterFullScreen),
        Key(
            id: "key:command-palette", label: "Command Palette…", group: "View",
            shortcut: AppMenuShortcut.commandPalette),
    ]

    static var mac: [Key] {
        let tabs = (1...9).map { digit in
            Key(
                id: "\(idPrefix)select-tab-\(digit)", label: "Select Tab \(digit)", group: "Window",
                shortcut: MenuShortcut(key: KeyEquivalent(Character("\(digit)"))))
        }
        return [
            Key(id: "key:new-notebook", label: "New Notebook", group: "File", shortcut: AppMenuShortcut.newNotebook),
            Key(id: "key:save", label: "Save", group: "File", shortcut: AppMenuShortcut.save),
            Key(id: "key:interrupt", label: "Interrupt", group: "Kernel", shortcut: AppMenuShortcut.interrupt),
            Key(id: "key:find", label: "Find", group: "View", shortcut: AppMenuShortcut.findTabMac),
            Key(id: "key:find-in-notebook", label: "Find in Notebook", group: "View", shortcut: AppMenuShortcut.findInNotebook),
        ] + tabs + sidebarTabs(.mac) + edit + macSystem
    }

    static var iPad: [Key] {
        [
            Key(id: "key:settings", label: "Settings", group: "App", shortcut: AppMenuShortcut.settings),
            Key(id: "key:find-tab", label: "Find", group: "View", shortcut: AppMenuShortcut.findTabIPad),
            Key(id: "key:find-in-notebook", label: "Find in Notebook", group: "View", shortcut: AppMenuShortcut.findInNotebook),
            Key(id: "key:new-notebook", label: "New Notebook", group: "File", shortcut: AppMenuShortcut.newNotebook),
            Key(id: "key:save", label: "Save", group: "File", shortcut: AppMenuShortcut.save),
            Key(id: "key:run-all-cells", label: "Run All Cells", group: "Cell", shortcut: AppMenuShortcut.runAllCells),
            Key(id: "key:find-cell", label: "Find…", group: "Cell", shortcut: AppMenuShortcut.find),
            Key(id: "key:interrupt", label: "Interrupt", group: "Kernel", shortcut: AppMenuShortcut.interrupt),
        ] + sidebarTabs(.iPad)
    }

    /// `keys` as rows the page counts as taken, and lists nowhere.
    static func items(_ keys: [Key]) -> [AppCommandItem] {
        keys.map {
            AppCommandItem(
                id: $0.id, label: $0.label, group: $0.group, fixed: $0.shortcut, rebindable: false,
                enabled: true, user: [:])
        }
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
    static let keyboardShortcuts = "Keyboard Shortcuts"
}

/// The Mac menu titles that the menus and the palette's `MenuCommandTable`
/// both say (#1197), so renaming a menu item can't drop its palette row.
/// Where the iPad's menu says the same item, this reuses `IPadMenuTitle`.
/// The Mac's Close is not the iPad's Close Tab.
enum MacMenuTitle {
    // File
    static let newTab = IPadMenuTitle.newTab
    static let newWindow = "New Window"
    static let close = "Close"
    static let open = "Open…"
    static let openFolder = "Open Folder…"
    static let newTerminal = "New Terminal"
    // Window (`WindowTabCommands`)
    static let nextTab = IPadMenuTitle.nextTab
    static let previousTab = IPadMenuTitle.previousTab
    static let showAllTabs = "Show All Tabs"
    static let hideAllTabs = "Hide All Tabs"
    static let moveTabToNewWindow = "Move Tab to New Window"
    static let mergeAllWindows = "Merge All Windows"
    // App
    static let agentSettings = "Agent Settings…"
}

/// Menu titles macOS writes, not the app, so no menu code of ours can share
/// them (#1197). The table finds Settings… by this title alone, and lists
/// Show Next and Show Previous Tab as fallbacks beside the app's own titles.
/// `Settings…` is the app menu's item SwiftUI adds for the `Settings` scene
/// (`rebindable: false`). `Show Next Tab` and `Show Previous Tab` are the
/// Window menu items AppKit adds for windows that use native tabs; the
/// app's own `WindowTabCommands` write `MacMenuTitle.nextTab` and
/// `.previousTab` instead.
enum SystemMenuTitle {
    static let settings = "Settings…"
    static let showNextTab = "Show Next Tab"
    static let showPreviousTab = "Show Previous Tab"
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
    static func items(_ s: IPadMenuState, userKeys: [String: String] = [:]) -> [AppCommandItem] {
        func row(
            _ id: String, _ label: String, _ group: String, _ fixed: MenuShortcut?, enabled: Bool = true
        ) -> AppCommandItem {
            AppCommandItem(
                id: id, label: label, group: group, fixed: fixed, enabled: enabled, user: userKeys)
        }
        var items: [AppCommandItem] = []
        if s.hasTabs {
            items += [
                row("menu:new-tab", IPadMenuTitle.newTab, "Window", IPadMenuShortcut.newTab),
                row(
                    "menu:close-tab", IPadMenuTitle.closeTab, "Window", IPadMenuShortcut.closeTab,
                    enabled: s.canClose),
                row(
                    "menu:next-tab", IPadMenuTitle.nextTab, "Window", IPadMenuShortcut.nextTab,
                    enabled: s.canCycle),
                row(
                    "menu:previous-tab", IPadMenuTitle.previousTab, "Window",
                    IPadMenuShortcut.previousTab, enabled: s.canCycle),
            ]
        }
        items += [
            row(
                "menu:terminal-panel", ToolbarMenu.terminalPanelTitle(shown: s.panelShown), "View",
                IPadMenuShortcut.terminalPanel),
            row(
                "menu:fill-window", s.filled ? IPadMenuTitle.restoreLayout : IPadMenuTitle.fillScreen,
                "View", nil),
            row("menu:code-font-bigger", CodeFontMenuTitle.bigger, "View", IPadMenuShortcut.codeFontBigger),
            row(
                "menu:code-font-smaller", CodeFontMenuTitle.smaller, "View",
                IPadMenuShortcut.codeFontSmaller),
            row(
                "menu:code-font-actual-size", CodeFontMenuTitle.actualSize, "View",
                IPadMenuShortcut.codeFontActualSize),
            row(
                "menu:api-reference", APIReferenceResources.title, "Help", nil,
                enabled: s.apiReferenceAvailable),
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

    /// The whole list the iPad sends: the window's View commands, the sidebar's
    /// tabs (`sidebarTabs`, which the caller leaves empty where the sidebar
    /// isn't tabbed, #1193), then the menu's.
    static func sentItems(
        app: AppCommandState, menu: IPadMenuState, userKeys: [String: String] = [:],
        phone: Bool = false, sidebarTabs: [NavigatorTab] = []
    ) -> [AppCommandItem] {
        AppCommandList.items(
            sidebarShown: app.sidebarShown,
            sidebarAvailable: app.sidebarAvailable,
            inspectorShown: app.inspectorShown,
            inspectorAvailable: app.inspectorAvailable,
            zen: app.zen,
            toolbarShown: app.toolbarShown,
            userKeys: userKeys
        ) + (app.sidebarAvailable && !phone
                ? NavigatorTabCommands.items(tabs: sidebarTabs, platform: .iPad) : [])
            + items(menu, userKeys: userKeys)
            + (phone ? [] : [keyboardShortcutsItem(userKeys: userKeys)])
            + FixedMenuKeys.items(FixedMenuKeys.iPad)
    }

    /// Help › Keyboard Shortcuts (#1345), with the key the menu has now. It
    /// is not a row of `items`: the page's palette lists its own Keyboard
    /// Shortcuts row, and this item only tells the page that the menu owns
    /// that row's key on the iPad (WebKit takes a hardware key before the
    /// page sees it), so the page sends the person's key for it as this id
    /// and no longer acts on the press (`APP_OWNED_PALETTE` in the page's
    /// `shortcuts.ts`). The menu runs the page's `show-shortcuts`. The iPhone
    /// has no menu bar, so its lists leave the item out (`phone`) and the page
    /// keeps the key.
    static func keyboardShortcutsItem(userKeys: [String: String]) -> AppCommandItem {
        AppCommandItem(
            id: keyboardShortcutsID, label: IPadMenuTitle.keyboardShortcuts, group: "Help",
            fixed: AppMenuShortcut.keyboardShortcuts, enabled: true, user: userKeys)
    }

    /// The id the page's `APP_OWNED_PALETTE` and the menu's key use.
    static let keyboardShortcutsID = "menu:keyboard-shortcuts"
}

extension IPadMenuCommands {
    /// What Settings › Shortcuts lists on the iPad (#1169): the page asks the
    /// app, and the app answers with the commands whose keys it can change,
    /// and those whose fixed keys the check must know, with neutral titles.
    static func settingsItems(userKeys: [String: String], phone: Bool = false) -> [AppCommandItem] {
        func row(
            _ id: String, _ label: String, _ group: String, _ fixed: MenuShortcut?,
            rebindable: Bool = true
        ) -> AppCommandItem {
            AppCommandItem(
                id: id, label: label, group: group, fixed: fixed, rebindable: rebindable,
                enabled: true, user: userKeys)
        }
        return [
            row("toggle-sidebar", "Show or Hide Sidebar", "View", AppMenuShortcut.sidebar, rebindable: false),
            row("toggle-inspector", "Show or Hide Inspector", "View", AppMenuShortcut.inspector),
            row(ZenMenu.zenID, "Enter or Exit Zen Mode", "View", AppMenuShortcut.zen),
            row(ZenMenu.toolbarID, "Show or Hide Toolbar", "View", AppMenuShortcut.toolbar),
            row("menu:new-tab", IPadMenuTitle.newTab, "Window", IPadMenuShortcut.newTab),
            row("menu:close-tab", IPadMenuTitle.closeTab, "Window", IPadMenuShortcut.closeTab),
            row("menu:next-tab", IPadMenuTitle.nextTab, "Window", IPadMenuShortcut.nextTab),
            row("menu:previous-tab", IPadMenuTitle.previousTab, "Window", IPadMenuShortcut.previousTab),
            row("menu:terminal-panel", "Show or Hide Terminal Panel", "View", IPadMenuShortcut.terminalPanel),
            row("menu:fill-window", "Fill Screen or Restore Layout", "View", nil),
            row("menu:code-font-bigger", CodeFontMenuTitle.bigger, "View", IPadMenuShortcut.codeFontBigger),
            row("menu:code-font-smaller", CodeFontMenuTitle.smaller, "View", IPadMenuShortcut.codeFontSmaller),
            row(
                "menu:code-font-actual-size", CodeFontMenuTitle.actualSize, "View",
                IPadMenuShortcut.codeFontActualSize),
            row("menu:api-reference", APIReferenceResources.title, "Help", nil),
        ] + (phone ? [] : [keyboardShortcutsItem(userKeys: userKeys)])
            + FixedMenuKeys.items(FixedMenuKeys.iPad)
    }
}
