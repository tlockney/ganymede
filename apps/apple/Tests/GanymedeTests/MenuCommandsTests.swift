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
        file.addItem(item("Open…", nil, key: "o", hidden: true))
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
            AppCommandItem(id: "menu:new-tab", label: "New Tab", group: "Window", keys: "⌘T", enabled: true))
        // A disabled item is listed, disabled.
        XCTAssertEqual(
            byID["menu:close-tab"],
            AppCommandItem(id: "menu:close-tab", label: "Close", group: "Window", keys: "⌘W", enabled: false))
        // In a submenu.
        XCTAssertEqual(
            byID["menu:open-folder"],
            AppCommandItem(id: "menu:open-folder", label: "Open Folder…", group: "File", keys: "⇧⌘O", enabled: true))
        XCTAssertEqual(byID["menu:show-all-tabs"]?.keys, "⇧⌘\\")
        // No key.
        XCTAssertEqual(byID["menu:merge-all-windows"]?.keys, "")
        // The app menu is the first, whatever its title.
        XCTAssertEqual(
            byID["menu:agent-settings"],
            AppCommandItem(id: "menu:agent-settings", label: "Agent Settings…", group: "App", keys: "⌥⌘,", enabled: true))
        XCTAssertEqual(byID["menu:settings"]?.keys, "⌘,")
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
    }

    func testTheTableHasUniqueMenuIDs() {
        let ids = MenuCommandTable.entries.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertTrue(ids.allSatisfy { $0.hasPrefix("menu:") })
        XCTAssertTrue(MenuCommandTable.entries.allSatisfy { !$0.titles.isEmpty })
    }
}
#endif
