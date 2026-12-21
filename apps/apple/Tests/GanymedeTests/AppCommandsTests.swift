import XCTest

/// The app's own commands in the page's palette (#1166): the View menu's
/// sidebar and inspector toggles, as the page lists and asks the app to run
/// them.
final class AppCommandsTests: XCTestCase {
    func testShownCommandsSayHide() {
        let items = AppCommandList.items(
            sidebarShown: true,
            sidebarAvailable: true,
            inspectorShown: true,
            inspectorAvailable: true,
            zen: false,
            toolbarShown: true
        )
        XCTAssertEqual(
            items.map(\.id),
            ["toggle-sidebar", "toggle-inspector", "toggle-zen", "toggle-toolbar"])
        XCTAssertEqual(items[0].label, "Hide Sidebar")
        XCTAssertEqual(items[0].group, "View")
        XCTAssertEqual(items[0].keys, "⌃⌘S")
        XCTAssertTrue(items[0].enabled)
        XCTAssertEqual(items[1].label, "Hide Inspector")
        XCTAssertEqual(items[1].group, "View")
        XCTAssertEqual(items[1].keys, "⌥⌘0")
        XCTAssertTrue(items[1].enabled)
    }

    func testHiddenCommandsSayShow() {
        let items = AppCommandList.items(
            sidebarShown: false,
            sidebarAvailable: true,
            inspectorShown: false,
            inspectorAvailable: true,
            zen: false,
            toolbarShown: true
        )
        XCTAssertEqual(items[0].label, "Show Sidebar")
        XCTAssertEqual(items[1].label, "Show Inspector")
    }

    func testTheInspectorIsDisabledWithoutANotebook() {
        let noNotebook = AppCommandList.items(
            sidebarShown: true,
            sidebarAvailable: true,
            inspectorShown: false,
            inspectorAvailable: false,
            zen: false,
            toolbarShown: true
        )
        XCTAssertTrue(noNotebook[0].enabled, "the sidebar is always there")
        XCTAssertFalse(noNotebook[1].enabled, "a console or data file has no inspector")
    }

    func testACompactIPadHasNoSidebarItem() {
        // Its split view has no sidebar column: the page's own list shows
        // instead, so the app has no sidebar to show or hide (#1166).
        let items = AppCommandList.items(
            sidebarShown: false,
            sidebarAvailable: false,
            inspectorShown: false,
            inspectorAvailable: true,
            zen: false,
            toolbarShown: true
        )
        XCTAssertEqual(items.map(\.id), ["toggle-inspector", "toggle-zen", "toggle-toolbar"])
    }

    func testZenAndToolbarItemsFollowTheirState() throws {
        let off = AppCommandList.items(
            sidebarShown: true, sidebarAvailable: true,
            inspectorShown: false, inspectorAvailable: true,
            zen: false, toolbarShown: true
        )
        let zenOff = try XCTUnwrap(off.first { $0.id == "toggle-zen" })
        let toolbarOff = try XCTUnwrap(off.first { $0.id == "toggle-toolbar" })
        XCTAssertEqual(zenOff.label, "Enter Zen Mode")
        XCTAssertEqual(toolbarOff.label, "Hide Toolbar")

        let on = AppCommandList.items(
            sidebarShown: false, sidebarAvailable: true,
            inspectorShown: false, inspectorAvailable: true,
            zen: true, toolbarShown: false
        )
        let zenOn = try XCTUnwrap(on.first { $0.id == "toggle-zen" })
        let toolbarOn = try XCTUnwrap(on.first { $0.id == "toggle-toolbar" })
        XCTAssertEqual(zenOn.label, "Exit Zen Mode")
        XCTAssertEqual(toolbarOn.label, "Show Toolbar")
        for item in [zenOff, zenOn, toolbarOff, toolbarOn] {
            XCTAssertEqual(item.group, "View")
            XCTAssertTrue(item.enabled)
        }
        XCTAssertEqual(zenOn.keys, "⌃⌘Z")
        XCTAssertEqual(toolbarOn.keys, "⌥⌘T")
    }

    func testZenAndToolbarItemsAreThereWithoutANotebookOrASidebar() {
        // The window owns both, whatever its tab shows (#1173).
        let items = AppCommandList.items(
            sidebarShown: false, sidebarAvailable: false,
            inspectorShown: false, inspectorAvailable: false,
            zen: false, toolbarShown: true
        )
        XCTAssertTrue(items.contains { $0.id == "toggle-zen" && $0.enabled })
        XCTAssertTrue(items.contains { $0.id == "toggle-toolbar" && $0.enabled })
    }

    func testSidebarToggleAction() {
        // A filled area folds the sidebar away, so showing it restores first.
        XCTAssertEqual(
            SidebarToggle.action(shown: false, foldedByFill: true), .restoreAndShow
        )
        XCTAssertEqual(
            SidebarToggle.action(shown: true, foldedByFill: true), .restoreAndShow
        )
        XCTAssertEqual(SidebarToggle.action(shown: true, foldedByFill: false), .hide)
        XCTAssertEqual(SidebarToggle.action(shown: false, foldedByFill: false), .show)
    }

    func testJSONRoundTrip() throws {
        let items = AppCommandList.items(
            sidebarShown: false,
            sidebarAvailable: true,
            inspectorShown: true,
            inspectorAvailable: false,
            zen: false,
            toolbarShown: true
        )
        let json = AppCommandList.json(items)
        let data = try XCTUnwrap(json.data(using: .utf8))
        let decoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        )
        XCTAssertEqual(decoded.count, items.count)
        for (row, item) in zip(decoded, items) {
            XCTAssertEqual(row["id"] as? String, item.id)
            XCTAssertEqual(row["label"] as? String, item.label)
            XCTAssertEqual(row["group"] as? String, item.group)
            XCTAssertEqual(row["keys"] as? String, item.keys)
            XCTAssertEqual(row["enabled"] as? Bool, item.enabled)
            XCTAssertEqual(row["keystroke"] as? String, item.keystroke)
            XCTAssertEqual(row["rebindable"] as? Bool, item.rebindable)
        }
    }

    func testKeysNameTheFixedKeyAndWhetherSettingsCanChangeIt() {
        let items = AppCommandList.items(
            sidebarShown: true, sidebarAvailable: true, inspectorShown: true,
            inspectorAvailable: true, zen: false, toolbarShown: true)
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        // The system's sidebar item owns its key.
        XCTAssertEqual(byID["toggle-sidebar"]?.keystroke, "Accel Ctrl S")
        XCTAssertEqual(byID["toggle-sidebar"]?.rebindable, false)
        XCTAssertEqual(byID["toggle-inspector"]?.keystroke, "Accel Alt 0")
        XCTAssertEqual(byID["toggle-inspector"]?.rebindable, true)
        XCTAssertEqual(byID["toggle-zen"]?.keystroke, "Accel Ctrl Z")
        XCTAssertEqual(byID["toggle-toolbar"]?.keystroke, "Accel Alt T")
    }

    func testTheEffectiveKeyIsTheUsersElseTheFixedOne() {
        let user = ["toggle-zen": "Accel Shift K", "toggle-toolbar": ""]
        let items = AppCommandList.items(
            sidebarShown: true, sidebarAvailable: true, inspectorShown: true,
            inspectorAvailable: true, zen: false, toolbarShown: true, userKeys: user)
        let byID = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
        XCTAssertEqual(byID["toggle-zen"]?.keys, "⇧⌘K")
        // Reset's key stays the fixed one.
        XCTAssertEqual(byID["toggle-zen"]?.keystroke, "Accel Ctrl Z")
        XCTAssertEqual(byID["toggle-toolbar"]?.keys, "")
        XCTAssertEqual(byID["toggle-inspector"]?.keys, "⌥⌘0")
    }

    func testEmptyJSONIsAnEmptyArgument() {
        XCTAssertEqual(AppCommandList.json([]), "[]")
    }

    // MARK: Navigator tabs (#1193)

    func testMacListsOneRowPerTabWithItsOptionCommandKey() {
        let tabs = NavigatorTab.tabs(for: .thisDevice)
        let items = NavigatorTabCommands.items(tabs: tabs, platform: .mac)
        XCTAssertEqual(
            items.map(\.id),
            ["sidebar-tab:files", "sidebar-tab:find", "sidebar-tab:running", "sidebar-tab:recents",
             "sidebar-tab:journals", "sidebar-tab:reference"])
        XCTAssertEqual(
            items.map(\.label),
            ["Show Files in the Sidebar", "Show Find in the Sidebar", "Show Running in the Sidebar",
             "Show Recents in the Sidebar", "Show Journals in the Sidebar",
             "Show Reference in the Sidebar"])
        XCTAssertEqual(items.map(\.keys), ["⌥⌘1", "⌥⌘2", "⌥⌘3", "⌥⌘5", "⌥⌘6", "⌥⌘7"])
        XCTAssertTrue(items.allSatisfy { $0.group == "View" && $0.enabled })
    }

    func testIPadKeysAreCommandDigits() {
        let items = NavigatorTabCommands.items(tabs: [.files, .journals], platform: .iPad)
        XCTAssertEqual(items.map(\.keys), ["⌘1", "⌘6"])
    }

    /// The conflict check reads the `key:sidebar-*` rows (#1169): these rows
    /// send no keystroke, so Settings doesn't list the same key twice, and
    /// none is a `key:` row, which the palette leaves out.
    func testRowsSendNoKeystrokeAndAreNotKeyRows() {
        let items = NavigatorTabCommands.items(tabs: NavigatorTab.tabs(for: .thisDevice), platform: .mac)
        XCTAssertTrue(items.allSatisfy { $0.keystroke.isEmpty && !$0.rebindable })
        XCTAssertTrue(items.allSatisfy { !$0.id.hasPrefix(FixedMenuKeys.idPrefix) })
    }

    func testAMachineHasNoRecentsRow() {
        let machine = Place.machine("m1")
        let ids = NavigatorTabCommands.items(tabs: NavigatorTab.tabs(for: machine), platform: .mac).map(\.id)
        XCTAssertFalse(ids.contains("sidebar-tab:recents"))
        XCTAssertTrue(ids.contains("sidebar-tab:journals"))
    }

    func testTabForIDOnlyNamesTabsTheWindowShows() {
        let tabs = NavigatorTab.tabs(for: .thisDevice)
        XCTAssertEqual(NavigatorTabCommands.tab(for: "sidebar-tab:running", in: tabs), .running)
        XCTAssertEqual(NavigatorTabCommands.tab(for: NavigatorTabCommands.id(.reference), in: tabs), .reference)
        // Search and Outline are stored values the Find tab replaced.
        XCTAssertNil(NavigatorTabCommands.tab(for: "sidebar-tab:search", in: tabs))
        XCTAssertNil(NavigatorTabCommands.tab(for: "sidebar-tab:recents", in: NavigatorTab.tabs(for: .machine("m1"))))
        XCTAssertNil(NavigatorTabCommands.tab(for: "sidebar-tab:nope", in: tabs))
        XCTAssertNil(NavigatorTabCommands.tab(for: "toggle-sidebar", in: tabs))
        XCTAssertNil(NavigatorTabCommands.tab(for: "key:sidebar-files", in: tabs))
    }

    func testRoundTripOfEveryRow() {
        let tabs = NavigatorTab.tabs(for: .thisDevice)
        for item in NavigatorTabCommands.items(tabs: tabs, platform: .mac) {
            XCTAssertNotNil(NavigatorTabCommands.tab(for: item.id, in: tabs), item.id)
        }
    }
}
