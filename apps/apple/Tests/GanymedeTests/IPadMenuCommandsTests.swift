import XCTest

/// The iPad menu's commands in the page's palette (#1167).
final class IPadMenuCommandsTests: XCTestCase {
    private func state(
        panelShown: Bool = false,
        filled: Bool = false,
        hasTabs: Bool = true,
        canClose: Bool = true,
        canCycle: Bool = true,
        apiReferenceAvailable: Bool = true
    ) -> IPadMenuState {
        IPadMenuState(
            panelShown: panelShown, filled: filled, hasTabs: hasTabs, canClose: canClose,
            canCycle: canCycle,
            apiReferenceAvailable: apiReferenceAvailable)
    }

    private func item(_ id: String, _ s: IPadMenuState) -> AppCommandItem? {
        IPadMenuCommands.items(s).first { $0.id == id }
    }

    func testRowsAndOrderWithTabs() {
        XCTAssertEqual(
            IPadMenuCommands.items(state()).map(\.id),
            [
                "menu:new-tab", "menu:close-tab", "menu:next-tab", "menu:previous-tab",
                "menu:terminal-panel", "menu:fill-window",
                "menu:code-font-bigger", "menu:code-font-smaller", "menu:code-font-actual-size",
                "menu:api-reference",
            ])
    }

    func testRowsWithoutTabsLeaveOutTheTabRows() {
        XCTAssertEqual(
            IPadMenuCommands.items(state(hasTabs: false)).map(\.id),
            [
                "menu:terminal-panel", "menu:fill-window", "menu:code-font-bigger",
                "menu:code-font-smaller", "menu:code-font-actual-size", "menu:api-reference",
            ])
    }

    func testLabelsFollowThePanelAndTheFill() {
        XCTAssertEqual(item("menu:terminal-panel", state(panelShown: false))?.label, "Show Terminal Panel")
        XCTAssertEqual(item("menu:terminal-panel", state(panelShown: true))?.label, "Hide Terminal Panel")
        XCTAssertEqual(item("menu:fill-window", state(filled: false))?.label, "Fill Screen")
        XCTAssertEqual(item("menu:fill-window", state(filled: true))?.label, "Restore Layout")
    }

    func testLabelsAndGroups() {
        let s = state()
        XCTAssertEqual(item("menu:new-tab", s)?.label, "New Tab")
        XCTAssertEqual(item("menu:close-tab", s)?.label, "Close Tab")
        XCTAssertEqual(item("menu:next-tab", s)?.label, "Select Next Tab")
        XCTAssertEqual(item("menu:previous-tab", s)?.label, "Select Previous Tab")
        XCTAssertEqual(item("menu:code-font-bigger", s)?.label, CodeFontMenuTitle.bigger)
        XCTAssertEqual(item("menu:code-font-smaller", s)?.label, CodeFontMenuTitle.smaller)
        XCTAssertEqual(item("menu:code-font-actual-size", s)?.label, CodeFontMenuTitle.actualSize)
        XCTAssertEqual(item("menu:api-reference", s)?.label, "API Reference")
        for id in ["menu:new-tab", "menu:close-tab", "menu:next-tab", "menu:previous-tab"] {
            XCTAssertEqual(item(id, s)?.group, "Window", id)
        }
        for id in [
            "menu:terminal-panel", "menu:fill-window", "menu:code-font-bigger",
            "menu:code-font-smaller", "menu:code-font-actual-size",
        ] {
            XCTAssertEqual(item(id, s)?.group, "View", id)
        }
        XCTAssertEqual(item("menu:api-reference", s)?.group, "Help")
    }

    func testEnabledFollowsTheState() {
        let on = state()
        XCTAssertTrue(IPadMenuCommands.items(on).allSatisfy(\.enabled))

        let off = state(canClose: false, canCycle: false, apiReferenceAvailable: false)
        XCTAssertTrue(item("menu:new-tab", off)?.enabled == true)
        XCTAssertEqual(item("menu:close-tab", off)?.enabled, false)
        XCTAssertEqual(item("menu:next-tab", off)?.enabled, false)
        XCTAssertEqual(item("menu:previous-tab", off)?.enabled, false)
        XCTAssertEqual(item("menu:api-reference", off)?.enabled, false)
        XCTAssertEqual(item("menu:terminal-panel", off)?.enabled, true)
        XCTAssertEqual(item("menu:fill-window", off)?.enabled, true)
        XCTAssertEqual(item("menu:code-font-bigger", off)?.enabled, true)

        // Each flag affects only its own rows.
        XCTAssertEqual(item("menu:close-tab", state(canClose: false))?.enabled, false)
        XCTAssertEqual(item("menu:next-tab", state(canClose: false))?.enabled, true)
        XCTAssertEqual(item("menu:next-tab", state(canCycle: false))?.enabled, false)
        XCTAssertEqual(item("menu:close-tab", state(canCycle: false))?.enabled, true)
        XCTAssertEqual(item("menu:api-reference", state(apiReferenceAvailable: false))?.enabled, false)
    }

    func testKeys() {
        let s = state()
        XCTAssertEqual(item("menu:new-tab", s)?.keys, "⌘T")
        XCTAssertEqual(item("menu:close-tab", s)?.keys, "⌘W")
        XCTAssertEqual(item("menu:next-tab", s)?.keys, "⌃⇥")
        XCTAssertEqual(item("menu:previous-tab", s)?.keys, "⌃⇧⇥")
        XCTAssertEqual(item("menu:terminal-panel", s)?.keys, "⌃`")
        XCTAssertEqual(item("menu:fill-window", s)?.keys, "")
        XCTAssertEqual(item("menu:code-font-bigger", s)?.keys, "⌘+")
        XCTAssertEqual(item("menu:code-font-smaller", s)?.keys, "⌘-")
        XCTAssertEqual(item("menu:code-font-actual-size", s)?.keys, "⌘0")
        XCTAssertEqual(item("menu:api-reference", s)?.keys, "")
    }

    func testIDsAreUniqueMenuIDs() {
        for s in [state(), state(hasTabs: false)] {
            let ids = IPadMenuCommands.items(s).map(\.id)
            XCTAssertEqual(Set(ids).count, ids.count)
            XCTAssertTrue(ids.allSatisfy { $0.hasPrefix("menu:") })
        }
    }

    func testIDsDoNotRepeatTheViewCommands() {
        let view = AppCommandList.items(
            sidebarShown: true, sidebarAvailable: true, inspectorShown: true,
            inspectorAvailable: true, zen: false, toolbarShown: true
        ).map(\.id)
        let ids = Set(IPadMenuCommands.items(state()).map(\.id))
        XCTAssertTrue(ids.isDisjoint(with: view))
    }

    #if os(macOS)
    /// One id per command: a command the Mac menu also has uses its id.
    func testSharedIDsAreInTheMacTable() {
        let mac = Set(MenuCommandTable.entries.map(\.id))
        for id in IPadMenuCommands.items(state()).map(\.id) {
            XCTAssertTrue(mac.contains(id), id)
        }
    }

    func testTitlesMatchTheMacTableWhereTheCommandIsTheSame() {
        for row in IPadMenuCommands.items(state(panelShown: true, filled: true)) {
            guard let entry = MenuCommandTable.entries.first(where: { $0.id == row.id }) else { continue }
            // The iPad says Fill Screen where the Mac says Fill Window, and
            // the Mac's tab items have their own titles.
            if ["menu:fill-window", "menu:close-tab"].contains(row.id) { continue }
            XCTAssertTrue(entry.titles.contains(row.label), row.id)
        }
    }
    #endif

    func testGlyphs() {
        XCTAssertEqual(IPadMenuShortcut.newTab.glyphs, "⌘T")
        XCTAssertEqual(IPadMenuShortcut.closeTab.glyphs, "⌘W")
        XCTAssertEqual(IPadMenuShortcut.nextTab.glyphs, "⌃⇥")
        XCTAssertEqual(IPadMenuShortcut.previousTab.glyphs, "⌃⇧⇥")
        XCTAssertEqual(IPadMenuShortcut.terminalPanel.glyphs, "⌃`")
        XCTAssertEqual(IPadMenuShortcut.codeFontBigger.glyphs, "⌘+")
        XCTAssertEqual(IPadMenuShortcut.codeFontSmaller.glyphs, "⌘-")
        XCTAssertEqual(IPadMenuShortcut.codeFontActualSize.glyphs, "⌘0")
        XCTAssertEqual(MenuShortcut(key: "0", modifiers: [.command, .option]).glyphs, "⌥⌘0")
    }

    func testEveryListedIDHasItsOwnAction() {
        let ids = IPadMenuCommands.items(state()).map(\.id)
        let actions = ids.map { IPadMenuCommands.action(for: $0, state: state()) }
        XCTAssertTrue(actions.allSatisfy { $0 != nil })
        XCTAssertEqual(Set(actions.compactMap { $0 }).count, ids.count)
        XCTAssertEqual(IPadMenuCommands.action(for: "menu:close-tab", state: state()), .closeTab)
        XCTAssertEqual(IPadMenuCommands.action(for: "menu:fill-window", state: state()), .toggleFill)
        XCTAssertEqual(IPadMenuCommands.action(for: "menu:terminal-panel", state: state()), .togglePanel)
    }

    func testDisabledUnknownAndUnlistedIDsHaveNoAction() {
        XCTAssertNil(IPadMenuCommands.action(for: "menu:close-tab", state: state(canClose: false)))
        XCTAssertNil(IPadMenuCommands.action(for: "menu:next-tab", state: state(canCycle: false)))
        XCTAssertNil(
            IPadMenuCommands.action(for: "menu:api-reference", state: state(apiReferenceAvailable: false)))
        XCTAssertNil(IPadMenuCommands.action(for: "menu:quit", state: state()))
        XCTAssertNil(IPadMenuCommands.action(for: "toggle-sidebar", state: state()))
        XCTAssertNil(IPadMenuCommands.action(for: "menu:new-tab", state: state(hasTabs: false)))
    }

    func testSentListHasBothSets() {
        let app = AppCommandState(
            page: nil, ready: true, sidebarShown: true, sidebarAvailable: true, filled: nil,
            inspectorShown: false, inspectorAvailable: true, zen: false, toolbarShown: true)
        let ids = IPadMenuCommands.sentItems(app: app, menu: state()).map(\.id)
        XCTAssertEqual(Array(ids.prefix(4)), ["toggle-sidebar", "toggle-inspector", "toggle-zen", "toggle-toolbar"])
        let menu = IPadMenuCommands.items(state()).map(\.id)
        XCTAssertEqual(Array(ids.dropFirst(4).prefix(menu.count)), menu)
        // Then Help › Keyboard Shortcuts, which the page's palette lists as its
        // own row (#1345), and the fixed keys that only the conflict check
        // reads (#1169).
        XCTAssertEqual(ids[4 + menu.count], "menu:keyboard-shortcuts")
        XCTAssertEqual(Array(ids.dropFirst(5 + menu.count)), FixedMenuKeys.iPad.map(\.id))
    }

    /// The sidebar's tabs sit after the View commands (#1193), and only where
    /// the iPad has a sidebar to show them in.
    func testSentListHasSidebarTabsWhereTheSidebarIs() {
        func appState(sidebarAvailable: Bool) -> AppCommandState {
            AppCommandState(
                page: nil, ready: true, sidebarShown: true, sidebarAvailable: sidebarAvailable,
                filled: nil, inspectorShown: false, inspectorAvailable: true, zen: false,
                toolbarShown: true)
        }
        let tabs: [NavigatorTab] = [.files, .find]
        let ids = IPadMenuCommands.sentItems(
            app: appState(sidebarAvailable: true), menu: state(), sidebarTabs: tabs).map(\.id)
        XCTAssertEqual(
            Array(ids.dropFirst(4).prefix(2)), ["sidebar-tab:files", "sidebar-tab:find"])
        let compact = IPadMenuCommands.sentItems(
            app: appState(sidebarAvailable: false), menu: state(), sidebarTabs: tabs).map(\.id)
        XCTAssertFalse(compact.contains("sidebar-tab:files"))
        let phone = IPadMenuCommands.sentItems(
            app: appState(sidebarAvailable: true), menu: state(), phone: true, sidebarTabs: tabs).map(\.id)
        XCTAssertFalse(phone.contains("sidebar-tab:files"))
    }

    /// Help › Keyboard Shortcuts (#1345): the iPad's menu owns ⌥⌘/, and the
    /// page learns that from this item.
    func testKeyboardShortcutsItemNamesTheMenusKey() {
        let item = IPadMenuCommands.keyboardShortcutsItem(userKeys: [:])
        XCTAssertEqual(item.id, "menu:keyboard-shortcuts")
        XCTAssertEqual(item.label, "Keyboard Shortcuts")
        XCTAssertEqual(item.group, "Help")
        XCTAssertEqual(item.keys, "⌥⌘/")
        XCTAssertEqual(item.keystroke, "Accel Alt /")
        XCTAssertTrue(item.rebindable)
        XCTAssertEqual(AppMenuShortcut.keyboardShortcuts, MenuShortcut(key: "/", modifiers: [.command, .option]))
        // Not a row of `items`, which the palette's actions and the Mac's
        // table cover: the page's own Keyboard Shortcuts row is the palette's.
        XCTAssertNil(IPadMenuCommands.items(state()).first { $0.id == item.id })
        XCTAssertNil(IPadMenuCommands.action(for: item.id, state: state()))
    }

    func testKeyboardShortcutsKeyFollowsThePersonsKeyForThePageRow() {
        // The page sends the key given to its Keyboard Shortcuts row as this id.
        let id = IPadMenuCommands.keyboardShortcutsID
        let moved = IPadMenuCommands.keyboardShortcutsItem(userKeys: [id: "Accel Alt K"])
        XCTAssertEqual(moved.keys, "⌥⌘K")
        XCTAssertEqual(moved.keystroke, "Accel Alt /", "Reset's key is still the menu's own")
        XCTAssertEqual(IPadMenuCommands.keyboardShortcutsItem(userKeys: [id: ""]).keys, "")
        XCTAssertEqual(
            UserMenuKeys.effective(id: id, fixed: AppMenuShortcut.keyboardShortcuts, user: [id: "Accel Alt K"]),
            MenuShortcut(key: "k", modifiers: [.command, .option]))
        XCTAssertNil(
            UserMenuKeys.effective(id: id, fixed: AppMenuShortcut.keyboardShortcuts, user: [id: ""]))
        XCTAssertEqual(
            UserMenuKeys.effective(id: id, fixed: AppMenuShortcut.keyboardShortcuts, user: [:]),
            AppMenuShortcut.keyboardShortcuts)
    }

    func testSettingsListsKeyboardShortcutsOnce() {
        let items = IPadMenuCommands.settingsItems(userKeys: [:])
        XCTAssertEqual(items.filter { $0.id == "menu:keyboard-shortcuts" }.count, 1)
    }

    /// The iPhone has no Help menu item, and its page never gets the app-owned
    /// list, so its lists leave the item out and the page keeps the key (#1345).
    func testPhoneListsLeaveKeyboardShortcutsOut() {
        let app = AppCommandState(
            page: nil, ready: true, sidebarShown: true, sidebarAvailable: true, filled: nil,
            inspectorShown: false, inspectorAvailable: true, zen: false, toolbarShown: true)
        let sent = IPadMenuCommands.sentItems(app: app, menu: state(), phone: true).map(\.id)
        XCTAssertFalse(sent.contains("menu:keyboard-shortcuts"))
        XCTAssertEqual(
            sent.count, IPadMenuCommands.sentItems(app: app, menu: state()).count - 1)
        let settings = IPadMenuCommands.settingsItems(userKeys: [:], phone: true).map(\.id)
        XCTAssertFalse(settings.contains("menu:keyboard-shortcuts"))
    }
}
