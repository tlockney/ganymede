#if os(macOS)
import AppKit

/// One of the app's menu items the page's palette lists (#1167): the Mac
/// reads it from the menu bar, so a row runs what the menu item runs.
struct MenuCommandEntry: Equatable {
    /// The command's id, `menu:` and a kebab-case name.
    let id: String
    /// The top-level menu it is in, as the menu bar titles it. `App` is the
    /// first menu, which the menu bar titles with the app's name.
    let menu: String
    /// The item titles that stand for it: a toggle has two.
    let titles: [String]
    /// The palette group.
    let group: String
    /// The menu item's own key (#1169): what Reset restores, which the item
    /// has until the person gives it another. Nil for none.
    var shortcut: MenuShortcut? = nil
    /// Whether the item is one of ours, drawn with a key the person can
    /// change; false for the system's (Settings…), which the app doesn't draw.
    var rebindable: Bool = true
    /// What Settings › Shortcuts calls it, where its menu title changes with
    /// its state; its first title otherwise.
    var settingsLabel: String? = nil
}

/// The menu items the palette lists besides the page's own commands and the
/// sidebar and inspector (#1166). The sidebar's Files, Find, Running,
/// Journals and Recents tabs are buttons with keys but have no menu items
/// (#1167), so they are not here.
enum MenuCommandTable {
    /// What the menu bar titles the app menu: `MenuCommandEntry.menu`.
    static let appMenu = "App"

    static let entries: [MenuCommandEntry] = [
        // Window
        MenuCommandEntry(
            id: "menu:new-tab", menu: "File", titles: [MacMenuTitle.newTab], group: "Window",
            shortcut: IPadMenuShortcut.newTab),
        MenuCommandEntry(
            id: "menu:new-window", menu: "File", titles: [MacMenuTitle.newWindow], group: "Window",
            shortcut: AppMenuShortcut.newWindow),
        MenuCommandEntry(
            id: "menu:close-tab", menu: "File", titles: [MacMenuTitle.close], group: "Window",
            shortcut: IPadMenuShortcut.closeTab),
        // The app's own titles first, then the system's.
        MenuCommandEntry(
            id: "menu:next-tab", menu: "Window",
            titles: [MacMenuTitle.nextTab, SystemMenuTitle.showNextTab], group: "Window",
            shortcut: IPadMenuShortcut.nextTab),
        MenuCommandEntry(
            id: "menu:previous-tab", menu: "Window",
            titles: [MacMenuTitle.previousTab, SystemMenuTitle.showPreviousTab], group: "Window",
            shortcut: IPadMenuShortcut.previousTab),
        MenuCommandEntry(
            id: "menu:show-all-tabs", menu: "Window",
            titles: [MacMenuTitle.showAllTabs, MacMenuTitle.hideAllTabs], group: "Window",
            shortcut: AppMenuShortcut.showAllTabs, settingsLabel: "Show or Hide All Tabs"),
        MenuCommandEntry(
            id: "menu:move-tab-to-new-window", menu: "Window",
            titles: [MacMenuTitle.moveTabToNewWindow], group: "Window"),
        MenuCommandEntry(
            id: "menu:merge-all-windows", menu: "Window",
            titles: [MacMenuTitle.mergeAllWindows], group: "Window"),
        // File
        MenuCommandEntry(
            id: "menu:open", menu: "File", titles: [MacMenuTitle.open], group: "File",
            shortcut: AppMenuShortcut.open),
        MenuCommandEntry(
            id: "menu:open-folder", menu: "File", titles: [MacMenuTitle.openFolder], group: "File",
            shortcut: AppMenuShortcut.openFolder),
        MenuCommandEntry(
            id: "menu:new-terminal", menu: "File", titles: [MacMenuTitle.newTerminal], group: "File",
            shortcut: AppMenuShortcut.newTerminal),
        // View
        MenuCommandEntry(
            id: "menu:terminal-panel", menu: "View",
            titles: [ToolbarMenu.showTerminalPanel, ToolbarMenu.hideTerminalPanel], group: "View",
            shortcut: IPadMenuShortcut.terminalPanel, settingsLabel: "Show or Hide Terminal Panel"),
        MenuCommandEntry(
            id: "menu:status-bar", menu: "View",
            titles: [StatusBarContent.menuTitle(shown: false), StatusBarContent.menuTitle(shown: true)], group: "View",
            shortcut: AppMenuShortcut.statusBar, settingsLabel: "Show or Hide Status Bar"),
        MenuCommandEntry(
            id: "menu:fill-window", menu: "View",
            titles: [FillWindowTitle.fill, FillWindowTitle.restore], group: "View",
            shortcut: AppMenuShortcut.fillWindow, settingsLabel: "Fill Window or Restore Layout"),
        MenuCommandEntry(
            id: "menu:code-font-bigger", menu: "View", titles: [CodeFontMenuTitle.bigger], group: "View",
            shortcut: IPadMenuShortcut.codeFontBigger),
        MenuCommandEntry(
            id: "menu:code-font-smaller", menu: "View", titles: [CodeFontMenuTitle.smaller], group: "View",
            shortcut: IPadMenuShortcut.codeFontSmaller),
        MenuCommandEntry(
            id: "menu:code-font-actual-size", menu: "View",
            titles: [CodeFontMenuTitle.actualSize], group: "View",
            shortcut: IPadMenuShortcut.codeFontActualSize),
        // Help and App. The app's Settings… replaces the page's own row.
        MenuCommandEntry(id: "menu:api-reference", menu: "Help", titles: [APIReferenceResources.title], group: "Help"),
        MenuCommandEntry(
            id: "menu:settings", menu: MenuCommandTable.appMenu,
            titles: [SystemMenuTitle.settings], group: "App",
            shortcut: AppMenuShortcut.settings, rebindable: false),
        MenuCommandEntry(
            id: "menu:agent-settings", menu: MenuCommandTable.appMenu,
            titles: [MacMenuTitle.agentSettings], group: "App",
            shortcut: AppMenuShortcut.agentSettings),
    ]
}

/// What the Mac window does with an id from the page's `appCommand`
/// handler (#1167). Any main-frame page can post one, so only a table
/// entry's menu item runs, never another menu item.
enum AppCommandRoute: Equatable {
    /// Run the menu item for this `menu:` id.
    case menu(String)
    /// Send the page a fresh `app-commands` list.
    case resend
    /// One of the window's own View commands, as `AppCommandList` names it.
    case view(String)

    static func route(_ id: String) -> AppCommandRoute {
        if id.hasPrefix("menu:") { return .menu(id) }
        if id == "app-commands" { return .resend }
        return .view(id)
    }
}

/// The Mac's menu items for the page's palette (#1167), read from the menu
/// bar when the list is sent so each row has the item's current title and
/// enabled state, and runs the item itself.
@MainActor
enum MenuCommands {
    /// A menu item and the menu that holds it.
    struct Found {
        let item: NSMenuItem
        let parent: NSMenu
    }

    /// The palette's items for the entries whose menu items exist and show.
    static func items(in menu: NSMenu) -> [AppCommandItem] {
        MenuCommandTable.entries.compactMap { entry in
            guard let found = find(entry, in: menu), !found.item.isHidden else { return nil }
            return AppCommandItem(
                id: entry.id,
                label: found.item.title,
                group: entry.group,
                keys: keys(for: found.item),
                enabled: found.item.isEnabled,
                keystroke: entry.shortcut.flatMap(UserMenuKeys.keystroke(for:)) ?? "",
                rebindable: entry.rebindable
            )
        }
    }

    /// What Settings › Shortcuts lists (#1169), with no menu to read: every
    /// entry with its fixed key and a title that doesn't change with state,
    /// the sidebar, inspector, Zen and toolbar rows beside them, and the
    /// person's key where one is set.
    static func settingsItems(userKeys: [String: String]) -> [AppCommandItem] {
        func row(_ id: String, _ label: String, _ fixed: MenuShortcut?, rebindable: Bool = true)
            -> AppCommandItem
        {
            AppCommandItem(
                id: id, label: label, group: "View", fixed: fixed, rebindable: rebindable,
                enabled: true, user: userKeys)
        }
        let view = [
            row("toggle-sidebar", "Show or Hide Sidebar", AppMenuShortcut.sidebar, rebindable: false),
            row("toggle-inspector", "Show or Hide Inspector", AppMenuShortcut.inspector),
            row(ZenMenu.zenID, "Enter or Exit Zen Mode", AppMenuShortcut.zen),
            row(ZenMenu.toolbarID, "Show or Hide Toolbar", AppMenuShortcut.toolbar),
        ]
        let menu = MenuCommandTable.entries.map { entry in
            AppCommandItem(
                id: entry.id, label: entry.settingsLabel ?? entry.titles[0], group: entry.group,
                fixed: entry.shortcut, rebindable: entry.rebindable, enabled: true, user: userKeys)
        }
        return view + menu + FixedMenuKeys.items(FixedMenuKeys.mac)
    }

    /// Runs the menu item for `id`, as picking it in the menu would: false
    /// when there is none, or it is disabled.
    @discardableResult
    static func run(id: String, in menu: NSMenu) -> Bool {
        guard let entry = MenuCommandTable.entries.first(where: { $0.id == id }),
            let found = find(entry, in: menu)
        else { return false }
        // Validates again: the state may have changed since the list was sent.
        found.parent.update()
        guard !found.item.isHidden, found.item.isEnabled else { return false }
        let index = found.parent.index(of: found.item)
        guard index >= 0 else { return false }
        found.parent.performActionForItem(at: index)
        return true
    }

    /// The entry's item: in its top-level menu, the first of its titles'
    /// items there, then in the submenus. The menu validates first, so
    /// `isEnabled` and the title are current.
    static func find(_ entry: MenuCommandEntry, in menu: NSMenu) -> Found? {
        guard let top = topLevelMenu(entry.menu, in: menu) else { return nil }
        top.update()
        return search(top, titles: entry.titles)
    }

    private static func topLevelMenu(_ name: String, in menu: NSMenu) -> NSMenu? {
        if name == MenuCommandTable.appMenu { return menu.items.first?.submenu }
        return menu.items.first { $0.title == name || $0.submenu?.title == name }?.submenu
    }

    /// Breadth first: a menu's own items before its submenus', so a
    /// submenu's item of the same title (a recent file's) doesn't win.
    private static func search(_ menu: NSMenu, titles: [String]) -> Found? {
        if let item = menu.items.first(where: { titles.contains($0.title) }) {
            return Found(item: item, parent: menu)
        }
        for sub in menu.items.compactMap(\.submenu) {
            sub.update()
            if let found = search(sub, titles: titles) { return found }
        }
        return nil
    }

    /// The item's key as the menu writes it: `⌃⌥⇧⌘` and the key; `""` for
    /// none.
    static func keys(for item: NSMenuItem) -> String {
        let key = item.keyEquivalent
        guard !key.isEmpty else { return "" }
        let mask = item.keyEquivalentModifierMask
        // A capital letter is typed with ⇧.
        let capital = key.count == 1 && key != key.lowercased() && key == key.uppercased()
        // Back-tab is ⇧⇥.
        let backTab = key == "\u{19}"
        var text = ""
        if mask.contains(.control) { text += "⌃" }
        if mask.contains(.option) { text += "⌥" }
        if mask.contains(.shift) || capital || backTab { text += "⇧" }
        if mask.contains(.command) { text += "⌘" }
        return text + keyName(key)
    }

    private static func keyName(_ key: String) -> String {
        switch key {
        case "\t", "\u{19}": return "⇥"
        case "\r": return "↩"
        case "\u{3}": return "⌤"
        case "\u{8}", "\u{7f}": return "⌫"
        case " ": return "Space"
        case "\u{1b}": return "⎋"
        case arrow(NSUpArrowFunctionKey): return "↑"
        case arrow(NSDownArrowFunctionKey): return "↓"
        case arrow(NSLeftArrowFunctionKey): return "←"
        case arrow(NSRightArrowFunctionKey): return "→"
        default: return key.uppercased()
        }
    }

    /// The key equivalent AppKit uses for an arrow key.
    private static func arrow(_ code: Int) -> String {
        UnicodeScalar(code).map { String(Character($0)) } ?? ""
    }
}
#endif
