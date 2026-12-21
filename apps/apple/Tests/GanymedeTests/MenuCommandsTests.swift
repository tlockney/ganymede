#if os(macOS)
import AppKit
import XCTest

/// The Mac's menu commands in the page's palette (#1167): read from the menu
/// bar, so each row says what its menu item says and runs it.
@MainActor
final class MenuCommandsTests: XCTestCase {
    /// The target of the test menu items' actions.
    private final class Target: NSObject {
        var fired: [String] = []
        @objc func newTab(_ sender: Any?) { fired.append("New Tab") }
        @objc func openFile(_ sender: Any?) { fired.append("Open…") }
        @objc func closeTab(_ sender: Any?) { fired.append("Close") }
        @objc func showAllTabs(_ sender: Any?) { fired.append("Show All Tabs") }
        @objc func mergeAllWindows(_ sender: Any?) { fired.append("Merge All Windows") }
        @objc func openFolder(_ sender: Any?) { fired.append("Open Folder…") }
        @objc func agentSettings(_ sender: Any?) { fired.append("Agent Settings…") }
        @objc func settings(_ sender: Any?) { fired.append("Settings…") }
    }

    private let target = Target()

    override func setUp() {
        super.setUp()
        _ = NSApplication.shared
    }

    private func item(
        _ title: String,
        _ action: Selector?,
        key: String = "",
        modifiers: NSEvent.ModifierFlags = .command,
        enabled: Bool = true,
        hidden: Bool = false
    ) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.target = target
        item.isEnabled = enabled
        item.isHidden = hidden
        return item
    }

    /// A menu bar: the app menu, with Settings… and Agent Settings…; File with New Tab, a disabled Close, a hidden Open…, and
    /// a submenu holding Open Folder…; Window with a toggle and Merge All
    /// Windows.
    private func menuBar(showAllTabsTitle: String = "Show All Tabs") -> NSMenu {
        let bar = NSMenu(title: "")
        bar.autoenablesItems = false

        // The first menu is the app's, whatever its title.
        let app = NSMenu(title: "Ganymede")
        app.autoenablesItems = false
        app.addItem(item("Settings…", #selector(Target.settings), key: ",", modifiers: .command))
        app.addItem(item(
            "Agent Settings…", #selector(Target.agentSettings), key: ",", modifiers: [.command, .option]))
        let appItem = NSMenuItem(title: "Ganymede", action: nil, keyEquivalent: "")
        appItem.submenu = app
        bar.addItem(appItem)

        let file = NSMenu(title: "File")
        file.autoenablesItems = false
        file.addItem(item("New Tab", #selector(Target.newTab), key: "t"))
        file.addItem(item("Close", #selector(Target.closeTab), key: "w", enabled: false))
        file.addItem(item("Open…", #selector(Target.openFile), key: "o", hidden: true))
        let recent = NSMenu(title: "Open Recent")
        recent.autoenablesItems = false
        recent.addItem(item("Open Folder…", #selector(Target.openFolder), key: "o", modifiers: [.command, .shift]))
        let recentItem = NSMenuItem(title: "Open Recent", action: nil, keyEquivalent: "")
        recentItem.submenu = recent
        file.addItem(recentItem)
        let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        fileItem.submenu = file
        bar.addItem(fileItem)

        let window = NSMenu(title: "Window")
        window.autoenablesItems = false
        window.addItem(item(showAllTabsTitle, #selector(Target.showAllTabs), key: "\\", modifiers: [.command, .shift]))
        window.addItem(item("Merge All Windows", #selector(Target.mergeAllWindows)))
        let windowItem = NSMenuItem(title: "Window", action: nil, keyEquivalent: "")
        windowItem.submenu = window
        bar.addItem(windowItem)
        return bar
    }

    func testItemsHaveLabelsGroupsKeysAndState() {
        let items = MenuCommands.items(in: menuBar())
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })

        XCTAssertEqual(
            byID["menu:new-tab"],
            AppCommandItem(id: "menu:new-tab", label: "New Tab", group: "Window", keys: "⌘T", enabled: true,
                keystroke: "Accel T", rebindable: true))
        // A disabled item is listed, disabled.
        XCTAssertEqual(
            byID["menu:close-tab"],
            AppCommandItem(id: "menu:close-tab", label: "Close", group: "Window", keys: "⌘W", enabled: false,
                keystroke: "Accel W", rebindable: true))
        // In a submenu.
        XCTAssertEqual(
            byID["menu:open-folder"],
            AppCommandItem(id: "menu:open-folder", label: "Open Folder…", group: "File", keys: "⇧⌘O", enabled: true,
                keystroke: "Accel Shift O", rebindable: true))
        XCTAssertEqual(byID["menu:show-all-tabs"]?.keys, "⇧⌘\\")
        // No key.
        XCTAssertEqual(byID["menu:merge-all-windows"]?.keys, "")
        // The app menu is the first, whatever its title.
        XCTAssertEqual(
            byID["menu:agent-settings"],
            AppCommandItem(id: "menu:agent-settings", label: "Agent Settings…", group: "App", keys: "⌥⌘,", enabled: true,
                keystroke: "Accel Alt ,", rebindable: true))
        XCTAssertEqual(byID["menu:settings"]?.keys, "⌘,")
        // The system's Settings… has a key Settings can't change (#1169).
        XCTAssertEqual(byID["menu:settings"]?.keystroke, "Accel ,")
        XCTAssertEqual(byID["menu:settings"]?.rebindable, false)
        // The key shown is the menu's own, so it follows a user key; Reset's is the fixed one.
        XCTAssertEqual(byID["menu:merge-all-windows"]?.keystroke, "")
        XCTAssertEqual(byID["menu:merge-all-windows"]?.rebindable, true)
    }

    func testSettingsListsEveryEntryWithItsFixedKey() {
        let items = MenuCommands.settingsItems(userKeys: [:])
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        // The menu's entries and the four View rows, then the fixed keys only
        // the conflict check reads: each counted apart, so a new fixed key
        // changes neither.
        let fixed = items.filter { $0.id.hasPrefix(FixedMenuKeys.idPrefix) }
        let listed = items.filter { !$0.id.hasPrefix(FixedMenuKeys.idPrefix) }
        XCTAssertEqual(listed.count, MenuCommandTable.entries.count + 4)
        XCTAssertEqual(fixed.map(\.id), FixedMenuKeys.mac.map(\.id))
        for entry in MenuCommandTable.entries {
            XCTAssertNotNil(byID[entry.id], entry.id)
        }
        XCTAssertEqual(byID["menu:close-tab"]?.keystroke, "Accel W")
        XCTAssertEqual(byID["menu:fill-window"]?.keystroke, "Accel Shift Enter")
        XCTAssertEqual(byID["menu:fill-window"]?.keys, "⇧⌘↩")
        XCTAssertEqual(byID["menu:terminal-panel"]?.label, "Show or Hide Terminal Panel")
        XCTAssertEqual(byID["menu:settings"]?.rebindable, false)
        XCTAssertEqual(byID["toggle-sidebar"]?.rebindable, false)
        XCTAssertEqual(byID["toggle-zen"]?.rebindable, true)
        // The person's key shows, and Reset's is still the fixed one.
        let user = MenuCommands.settingsItems(userKeys: ["menu:close-tab": "Accel Shift K", "toggle-zen": ""])
        let changed = Dictionary(uniqueKeysWithValues: user.map { ($0.id, $0) })
        XCTAssertEqual(changed["menu:close-tab"]?.keys, "⇧⌘K")
        XCTAssertEqual(changed["menu:close-tab"]?.keystroke, "Accel W")
        XCTAssertEqual(changed["toggle-zen"]?.keys, "")
    }

    func testAToggleSaysWhatItSaysNow() {
        XCTAssertEqual(
            MenuCommands.items(in: menuBar(showAllTabsTitle: "Hide All Tabs"))
                .first { $0.id == "menu:show-all-tabs" }?.label,
            "Hide All Tabs")
    }

    func testMissingAndHiddenItemsAreSkipped() {
        let ids = MenuCommands.items(in: menuBar()).map(\.id)
        // Hidden.
        XCTAssertFalse(ids.contains("menu:open"))
        // Not in the menus at all.
        XCTAssertFalse(ids.contains("menu:new-terminal"))
        XCTAssertFalse(ids.contains("menu:api-reference"))
        XCTAssertEqual(
            ids,
            [
                "menu:new-tab", "menu:close-tab", "menu:show-all-tabs", "menu:merge-all-windows",
                "menu:open-folder", "menu:settings", "menu:agent-settings",
            ])
    }

    func testAMenusOwnItemBeatsASubmenusOfTheSameTitle() {
        let bar = NSMenu(title: "")
        bar.autoenablesItems = false
        bar.addItem(NSMenuItem(title: "Ganymede", action: nil, keyEquivalent: ""))
        let file = NSMenu(title: "File")
        file.autoenablesItems = false
        // The submenu comes first, so a depth-first search would find it.
        let more = NSMenu(title: "More")
        more.autoenablesItems = false
        more.addItem(item("New Tab", #selector(Target.newTab), key: "x"))
        let moreItem = NSMenuItem(title: "More", action: nil, keyEquivalent: "")
        moreItem.submenu = more
        file.addItem(moreItem)
        file.addItem(item("New Tab", #selector(Target.newTab), key: "t"))
        let fileItem = NSMenuItem(title: "File", action: nil, keyEquivalent: "")
        fileItem.submenu = file
        bar.addItem(fileItem)
        XCTAssertEqual(MenuCommands.items(in: bar).map(\.keys), ["⌘T"])
    }

    #if DEBUG
    /// The DEBUG readout the Mac UI test reads (#1169): each rebindable entry's
    /// key as the menu writes it, and `absent`, `hidden` or `none` apart from a
    /// key, so a missing item doesn't look like a wrong key.
    func testTheMenuKeysReadoutSaysWhatEachItemShows() {
        XCTAssertEqual(
            MenuKeysReadout.text(menu: menuBar()),
            "menu:new-tab=⌘T;menu:new-window=absent;menu:close-tab=⌘W;"
                + "menu:next-tab=absent;menu:previous-tab=absent;menu:show-all-tabs=⇧⌘\\;"
                + "menu:move-tab-to-new-window=absent;menu:merge-all-windows=none;"
                + "menu:open=hidden;menu:open-folder=⇧⌘O;menu:new-terminal=absent;"
                + "menu:terminal-panel=absent;menu:status-bar=absent;menu:fill-window=absent;"
                + "menu:code-font-bigger=absent;menu:code-font-smaller=absent;"
                + "menu:code-font-actual-size=absent;menu:api-reference=absent;"
                + "menu:agent-settings=⌥⌘,;toggle-inspector=absent;toggle-toolbar=absent;")
        // Settings… isn't rebindable, so it isn't listed.
        XCTAssertFalse(MenuKeysReadout.text(menu: menuBar()).contains("menu:settings"))
        // No menu bar: every entry is absent.
        let none = MenuKeysReadout.text(menu: nil)
        XCTAssertEqual(none.split(separator: ";").count, MenuKeysReadout.entries.filter(\.rebindable).count)
        XCTAssertTrue(none.split(separator: ";").allSatisfy { $0.hasSuffix("=absent") })
    }
    #endif

    func testAnEmptyMenuBarHasNoItems() {
        XCTAssertEqual(MenuCommands.items(in: NSMenu(title: "")), [])
    }

    func testKeys() {
        func keys(_ key: String, _ modifiers: NSEvent.ModifierFlags) -> String {
            MenuCommands.keys(for: item("X", nil, key: key, modifiers: modifiers))
        }
        XCTAssertEqual(keys("s", [.control, .command]), "⌃⌘S")
        XCTAssertEqual(keys("0", [.option, .command]), "⌥⌘0")
        XCTAssertEqual(keys("\r", [.shift, .command]), "⇧⌘↩")
        XCTAssertEqual(keys("\t", [.control]), "⌃⇥")
        XCTAssertEqual(keys("\\", [.shift, .command]), "⇧⌘\\")
        XCTAssertEqual(keys("\u{1b}", []), "⎋")
        XCTAssertEqual(keys("`", [.control]), "⌃`")
        XCTAssertEqual(keys("/", [.command]), "⌘/")
        XCTAssertEqual(keys(String(UnicodeScalar(NSUpArrowFunctionKey)!), [.command]), "⌘↑")
        XCTAssertEqual(keys(String(UnicodeScalar(NSLeftArrowFunctionKey)!), [.option]), "⌥←")
        // The order is ⌃⌥⇧⌘ whatever the mask's.
        XCTAssertEqual(keys("a", [.command, .shift, .option, .control]), "⌃⌥⇧⌘A")
        // A capital letter is typed with ⇧.
        XCTAssertEqual(keys("S", [.command]), "⇧⌘S")
        XCTAssertEqual(keys("S", [.command, .shift]), "⇧⌘S")
        XCTAssertEqual(MenuCommands.keys(for: item("X", nil)), "")
        // Back-tab is ⇧⇥.
        XCTAssertEqual(keys("\u{19}", [.control]), "⌃⇧⇥")
        XCTAssertEqual(keys(" ", [.command]), "⌘Space")
        XCTAssertEqual(keys("\u{7f}", [.command]), "⌘⌫")
        XCTAssertEqual(keys("\u{8}", [.command]), "⌘⌫")
        XCTAssertEqual(keys("\u{3}", [.command]), "⌘⌤")
    }

    func testRunFiresAnEnabledItem() {
        let bar = menuBar()
        XCTAssertTrue(MenuCommands.run(id: "menu:new-tab", in: bar))
        XCTAssertTrue(MenuCommands.run(id: "menu:open-folder", in: bar))
        XCTAssertEqual(target.fired, ["New Tab", "Open Folder…"])
    }

    func testRunDoesNotFireADisabledMissingOrUnknownItem() {
        let bar = menuBar()
        XCTAssertFalse(MenuCommands.run(id: "menu:close-tab", in: bar))
        XCTAssertFalse(MenuCommands.run(id: "menu:new-terminal", in: bar))
        XCTAssertFalse(MenuCommands.run(id: "menu:nope", in: bar))
        XCTAssertFalse(MenuCommands.run(id: "toggle-sidebar", in: bar))
        XCTAssertEqual(target.fired, [])
    }

    /// A hidden item has an action and is enabled, so only the guard keeps
    /// it from running: the same item runs once it shows.
    func testRunDoesNotFireAHiddenItem() throws {
        let bar = menuBar()
        let file = try XCTUnwrap(bar.items.first { $0.title == "File" }?.submenu)
        let openItem = try XCTUnwrap(file.item(withTitle: "Open…"))
        XCTAssertTrue(openItem.isHidden)
        XCTAssertTrue(openItem.isEnabled)
        XCTAssertFalse(MenuCommands.run(id: "menu:open", in: bar))
        XCTAssertEqual(target.fired, [])
        openItem.isHidden = false
        XCTAssertTrue(MenuCommands.run(id: "menu:open", in: bar))
        XCTAssertEqual(target.fired, ["Open…"])
    }

    func testRunFiresTheAppMenusItems() {
        let bar = menuBar()
        XCTAssertTrue(MenuCommands.run(id: "menu:settings", in: bar))
        XCTAssertTrue(MenuCommands.run(id: "menu:agent-settings", in: bar))
        XCTAssertEqual(target.fired, ["Settings…", "Agent Settings…"])
    }

    func testIDsRouteToTheMenuTheRefreshOrTheViewCommands() {
        XCTAssertEqual(AppCommandRoute.route("menu:new-tab"), .menu("menu:new-tab"))
        XCTAssertEqual(AppCommandRoute.route("app-commands"), .resend)
        XCTAssertEqual(AppCommandRoute.route("toggle-sidebar"), .view("toggle-sidebar"))
        XCTAssertEqual(AppCommandRoute.route("toggle-inspector"), .view("toggle-inspector"))
        XCTAssertEqual(AppCommandRoute.route(""), .view(""))
    }

    /// The table finds items by the titles the menus' source writes, so a
    /// rename there must not leave a row behind.
    func testTheTableKeepsTheTitlesTheMenusUse() {
        func titles(_ id: String) -> [String] {
            MenuCommandTable.entries.first { $0.id == id }?.titles ?? []
        }
        for shown in [true, false] {
            XCTAssertTrue(titles("menu:status-bar").contains(StatusBarContent.menuTitle(shown: shown)))
            XCTAssertTrue(titles("menu:terminal-panel").contains(ToolbarMenu.terminalPanelTitle(shown: shown)))
        }
        XCTAssertTrue(titles("menu:fill-window").contains(FillWindowTitle.fill))
        XCTAssertTrue(titles("menu:fill-window").contains(FillWindowTitle.restore))
        XCTAssertEqual(titles("menu:code-font-bigger"), [CodeFontMenuTitle.bigger])
        XCTAssertEqual(titles("menu:code-font-smaller"), [CodeFontMenuTitle.smaller])
        XCTAssertEqual(titles("menu:code-font-actual-size"), [CodeFontMenuTitle.actualSize])
        // The titles the Mac menus write through `MacMenuTitle` (#1197).
        XCTAssertEqual(titles("menu:new-tab"), [MacMenuTitle.newTab])
        XCTAssertEqual(titles("menu:new-window"), [MacMenuTitle.newWindow])
        XCTAssertEqual(titles("menu:close-tab"), [MacMenuTitle.close])
        XCTAssertEqual(titles("menu:open"), [MacMenuTitle.open])
        XCTAssertEqual(titles("menu:open-folder"), [MacMenuTitle.openFolder])
        XCTAssertEqual(titles("menu:new-terminal"), [MacMenuTitle.newTerminal])
        XCTAssertEqual(titles("menu:agent-settings"), [MacMenuTitle.agentSettings])
        XCTAssertEqual(titles("menu:api-reference"), [APIReferenceResources.title])
        XCTAssertEqual(titles("menu:move-tab-to-new-window"), [MacMenuTitle.moveTabToNewWindow])
        XCTAssertEqual(titles("menu:merge-all-windows"), [MacMenuTitle.mergeAllWindows])
        // The Window menu's tab items: the app's own title first, then the system's.
        XCTAssertEqual(titles("menu:next-tab"), [MacMenuTitle.nextTab, SystemMenuTitle.showNextTab])
        XCTAssertEqual(titles("menu:previous-tab"), [MacMenuTitle.previousTab, SystemMenuTitle.showPreviousTab])
        XCTAssertEqual(titles("menu:show-all-tabs"), [MacMenuTitle.showAllTabs, MacMenuTitle.hideAllTabs])
        XCTAssertEqual(titles("menu:settings"), [SystemMenuTitle.settings])
        // What the iPad menu says too is one string.
        XCTAssertEqual(MacMenuTitle.newTab, IPadMenuTitle.newTab)
        XCTAssertEqual(MacMenuTitle.nextTab, IPadMenuTitle.nextTab)
        XCTAssertEqual(MacMenuTitle.previousTab, IPadMenuTitle.previousTab)
    }

    func testTheTableHasUniqueMenuIDs() {
        let ids = MenuCommandTable.entries.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertTrue(ids.allSatisfy { $0.hasPrefix("menu:") })
        XCTAssertTrue(MenuCommandTable.entries.allSatisfy { !$0.titles.isEmpty })
    }

    /// The Mac UI test `testEveryMenuCommandShowsItsKeyFromSettings` seeds a
    /// key for each of these ids (`MacPanelAndInspectorUITests.seededMenuKeys`;
    /// it can't see the table). A command added or made fixed fails here until
    /// that list follows.
    func testTheMacUITestSeedsEveryRebindableMenuCommand() {
        let seeded = [
            "menu:new-tab",
            "menu:new-window",
            "menu:close-tab",
            "menu:next-tab",
            "menu:previous-tab",
            "menu:show-all-tabs",
            "menu:move-tab-to-new-window",
            "menu:merge-all-windows",
            "menu:open",
            "menu:open-folder",
            "menu:new-terminal",
            "menu:terminal-panel",
            "menu:status-bar",
            "menu:fill-window",
            "menu:code-font-bigger",
            "menu:code-font-smaller",
            "menu:code-font-actual-size",
            "menu:api-reference",
            "menu:agent-settings",
        ]
        let rebindable = MenuCommandTable.entries.filter(\.rebindable).map(\.id)
        XCTAssertEqual(seeded, rebindable)
        #if DEBUG
        // And the View items the readout lists besides the table (#1237).
        XCTAssertEqual(
            MenuKeysReadout.viewEntries.map(\.id), ["toggle-inspector", "toggle-toolbar"],
            "the UI test seeds these two after the table's ids")
        #endif
    }
}
#endif
