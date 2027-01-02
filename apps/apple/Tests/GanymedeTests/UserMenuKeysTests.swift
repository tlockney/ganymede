import SwiftUI
import XCTest

/// Keys the person gave the app's own commands (#1169): a Lumino keystroke
/// from the page as a menu key and back, the map the app keeps, and the key
/// a command has now.
@MainActor
final class UserMenuKeysTests: XCTestCase {
    func testParsesAKeystrokeIntoAMenuKey() {
        XCTAssertEqual(
            UserMenuKeys.parse("Accel Shift K"),
            MenuShortcut(key: "k", modifiers: [.command, .shift]))
        XCTAssertEqual(
            UserMenuKeys.parse("Ctrl Alt 9"), MenuShortcut(key: "9", modifiers: [.control, .option]))
        XCTAssertEqual(
            UserMenuKeys.parse("Accel ArrowUp"), MenuShortcut(key: .upArrow, modifiers: .command))
        // What the page stores on a Mac: Lumino writes ⌘ as `Cmd`.
        XCTAssertEqual(UserMenuKeys.parse("Cmd Shift ,"), MenuShortcut(key: ",", modifiers: [.command, .shift]))
        XCTAssertEqual(UserMenuKeys.parse("Ctrl Tab"), MenuShortcut(key: .tab, modifiers: .control))
        XCTAssertEqual(UserMenuKeys.parse("Accel Enter"), MenuShortcut(key: .return, modifiers: .command))
        XCTAssertEqual(UserMenuKeys.parse("Accel Backspace"), MenuShortcut(key: .delete, modifiers: .command))
        XCTAssertEqual(UserMenuKeys.parse("Accel Alt PageDown"), MenuShortcut(key: .pageDown, modifiers: [.command, .option]))
        XCTAssertEqual(UserMenuKeys.parse("Accel `"), MenuShortcut(key: "`", modifiers: .command))
    }

    func testRejectsWhatSwiftUICantExpress() {
        XCTAssertNil(UserMenuKeys.parse(""))
        XCTAssertNil(UserMenuKeys.parse("Accel"), "a modifier is not a key")
        XCTAssertNil(UserMenuKeys.parse("Accel F5"), "SwiftUI has no function key")
        XCTAssertNil(UserMenuKeys.parse("F5"))
        XCTAssertNil(UserMenuKeys.parse("Accel K L"), "a sequence")
        XCTAssertNil(UserMenuKeys.parse("Accel Hyper K"), "an unknown modifier")
        XCTAssertNil(UserMenuKeys.parse("Accel Foo"), "an unknown key name")
        // Typing, with no ⌘, ⌃ or ⌥ (⇧ alone still types).
        XCTAssertNil(UserMenuKeys.parse("K"))
        XCTAssertNil(UserMenuKeys.parse("Shift K"))
    }

    func testWritesAMenuKeyAsAKeystrokeAndBack() throws {
        let shortcuts = [
            MenuShortcut(key: "k", modifiers: [.command, .shift]),
            MenuShortcut(key: "0", modifiers: [.command, .option]),
            MenuShortcut(key: "`", modifiers: [.control, .shift]),
            MenuShortcut(key: .tab, modifiers: [.control, .shift]),
            MenuShortcut(key: .return, modifiers: [.command, .shift]),
            MenuShortcut(key: "\\", modifiers: [.command, .shift]),
            MenuShortcut(key: .leftArrow, modifiers: [.command, .option, .control]),
        ]
        for shortcut in shortcuts {
            let text = try XCTUnwrap(UserMenuKeys.keystroke(for: shortcut))
            XCTAssertEqual(UserMenuKeys.parse(text), shortcut, text)
        }
        XCTAssertEqual(UserMenuKeys.keystroke(for: MenuShortcut(key: "k", modifiers: [.command, .shift])), "Accel Shift K")
        XCTAssertEqual(UserMenuKeys.keystroke(for: MenuShortcut(key: "s", modifiers: [.control, .command])), "Accel Ctrl S")
        // A function key's private-use character has no name.
        let f5 = KeyEquivalent(Character(UnicodeScalar(0xF708)!))
        XCTAssertNil(UserMenuKeys.keystroke(for: MenuShortcut(key: f5, modifiers: .command)))
    }

    func testGlyphsOfTheKeysTheMenusWrite() {
        XCTAssertEqual(MenuShortcut(key: "k", modifiers: [.command, .shift]).glyphs, "⇧⌘K")
        XCTAssertEqual(MenuShortcut(key: .return, modifiers: [.command, .shift]).glyphs, "⇧⌘↩")
        XCTAssertEqual(MenuShortcut(key: .tab, modifiers: [.control]).glyphs, "⌃⇥")
        XCTAssertEqual(MenuShortcut(key: .upArrow, modifiers: [.command]).glyphs, "⌘↑")
        XCTAssertEqual(MenuShortcut(key: ",", modifiers: [.command, .option]).glyphs, "⌥⌘,")
    }

    func testTheEffectiveKeyIsTheUsersElseTheFixedOne() {
        let fixed = MenuShortcut(key: "z", modifiers: [.control, .command])
        XCTAssertEqual(UserMenuKeys.effective(id: "toggle-zen", fixed: fixed, user: [:]), fixed)
        XCTAssertEqual(
            UserMenuKeys.effective(id: "toggle-zen", fixed: fixed, user: ["toggle-zen": "Accel Shift K"]),
            MenuShortcut(key: "k", modifiers: [.command, .shift]))
        // A key taken away leaves none, and another command's key is not this one's.
        XCTAssertNil(UserMenuKeys.effective(id: "toggle-zen", fixed: fixed, user: ["toggle-zen": ""]))
        XCTAssertEqual(UserMenuKeys.effective(id: "toggle-zen", fixed: fixed, user: ["menu:open": ""]), fixed)
        // A key SwiftUI can't take is not applied: the fixed key stays.
        XCTAssertEqual(UserMenuKeys.effective(id: "toggle-zen", fixed: fixed, user: ["toggle-zen": "Accel F5"]), fixed)
        // A command with no fixed key takes one.
        XCTAssertEqual(
            UserMenuKeys.effective(id: "menu:api-reference", fixed: nil, user: ["menu:api-reference": "Accel Alt R"]),
            MenuShortcut(key: "r", modifiers: [.command, .option]))
        XCTAssertEqual(UserMenuKeys.glyphs(id: "toggle-zen", fixed: fixed, user: [:]), "⌃⌘Z")
        XCTAssertEqual(UserMenuKeys.glyphs(id: "toggle-zen", fixed: fixed, user: ["toggle-zen": ""]), "")
    }

    func testReadsThePagesMessage() throws {
        let body: [String: Any] = [
            "id": "app-command-keys",
            "keys": ["toggle-zen": "Accel Shift K", "menu:close-tab": NSNull(), "menu:open": "", "bad": 7],
        ]
        let changes = try XCTUnwrap(UserMenuKeys.changes(in: body))
        XCTAssertEqual(changes.count, 3, "a value that isn't text or null is dropped")
        XCTAssertEqual(changes["toggle-zen"], .some("Accel Shift K"))
        XCTAssertEqual(changes["menu:open"], .some(""))
        XCTAssertEqual(changes["menu:close-tab"], .some(nil))
        // Not the page's key message.
        XCTAssertNil(UserMenuKeys.changes(in: ["id": "toggle-zen"]))
        XCTAssertNil(UserMenuKeys.changes(in: ["id": "app-command-keys"]))
        XCTAssertNil(UserMenuKeys.changes(in: ["id": "app-command-keys", "keys": "x"]))
    }

    func testChangesNameOnlyWhatTheyChangeAndNullResets() {
        let start = ["toggle-zen": "Accel Shift K", "menu:open": "Accel Alt O"]
        let next = UserMenuKeys.applying(["toggle-zen": nil, "menu:new-tab": "Accel Alt N"], to: start)
        XCTAssertEqual(next, ["menu:open": "Accel Alt O", "menu:new-tab": "Accel Alt N"])
    }

    func testTheStoreKeepsTheMapInUserDefaults() throws {
        let suite = "UserMenuKeysTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = UserMenuKeyStore(defaults: defaults)
        XCTAssertEqual(store.keys, [:])
        store.apply(["toggle-zen": "Accel Shift K", "menu:open": ""])
        XCTAssertEqual(store.keys, ["toggle-zen": "Accel Shift K", "menu:open": ""])
        XCTAssertEqual(
            store.shortcut(for: "toggle-zen", fixed: AppMenuShortcut.zen),
            MenuShortcut(key: "k", modifiers: [.command, .shift]))
        XCTAssertNil(store.shortcut(for: "menu:open", fixed: AppMenuShortcut.open))
        XCTAssertEqual(store.shortcut(for: "toggle-toolbar", fixed: AppMenuShortcut.toolbar), AppMenuShortcut.toolbar)

        // A new store, as at the next launch, has them.
        let relaunched = UserMenuKeyStore(defaults: defaults)
        XCTAssertEqual(relaunched.keys, store.keys)

        // Reset sends null, which removes the entry; the last one removes the value.
        relaunched.apply(["toggle-zen": nil, "menu:open": nil])
        XCTAssertEqual(relaunched.keys, [:])
        XCTAssertNil(defaults.data(forKey: UserMenuKeyStore.defaultsKey))
    }

    func testAnUnreadableStoredValueIsNoKeys() throws {
        let suite = "UserMenuKeysTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data("not json".utf8), forKey: UserMenuKeyStore.defaultsKey)
        XCTAssertEqual(UserMenuKeyStore(defaults: defaults).keys, [:])
        XCTAssertEqual(UserMenuKeys.decode(UserMenuKeys.encode(["a": "Accel K"])), ["a": "Accel K"])
    }

    func testTheCodeFontsBiggerKeyIsSentAsTheKeyLuminoSees() {
        // ⌘+ is typed ⌘⇧= on a US keyboard, and AppKit fires "+" for ⌘= as
        // well; the page's conflict check sees ⌘=.
        XCTAssertEqual(UserMenuKeys.keystroke(for: IPadMenuShortcut.codeFontBigger), "Accel =")
        XCTAssertEqual(UserMenuKeys.keystroke(for: IPadMenuShortcut.codeFontSmaller), "Accel -")
        XCTAssertEqual(
            UserMenuKeys.parse("Accel ="), MenuShortcut(key: "=", modifiers: .command))
    }

    /// The page's message reaches the store (#1169): both the notebook page's
    /// handler and Settings' call `UserMenuKeys.receive`, so removing the
    /// `apply` in it, or either call, fails here or in the UI test.
    func testThePagesMessageIsAppliedToTheStoreFromTheMainFrameOnly() throws {
        let suite = "UserMenuKeysTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserMenuKeyStore(defaults: defaults)

        func message(_ keys: [String: Any]) -> [String: Any] { ["id": "app-command-keys", "keys": keys] }

        // A keystroke sets, as does '' for none.
        XCTAssertTrue(
            UserMenuKeys.receive(
                message(["toggle-zen": "Accel Alt Y", "menu:open": ""]), isMainFrame: true, store: store))
        XCTAssertEqual(store.keys, ["toggle-zen": "Accel Alt Y", "menu:open": ""])
        XCTAssertEqual(
            store.shortcut(for: "toggle-zen", fixed: AppMenuShortcut.zen),
            MenuShortcut(key: "y", modifiers: [.command, .option]))
        // And it is kept, as the next launch reads it.
        XCTAssertEqual(UserMenuKeyStore(defaults: defaults).keys, store.keys)

        // Another frame, as an output could be, changes nothing.
        XCTAssertFalse(
            UserMenuKeys.receive(message(["toggle-zen": "Accel Alt U"]), isMainFrame: false, store: store))
        XCTAssertEqual(store.keys["toggle-zen"], "Accel Alt Y")

        // Not the message, or malformed: ignored.
        XCTAssertFalse(UserMenuKeys.receive(["id": "toggle-zen"], isMainFrame: true, store: store))
        XCTAssertFalse(
            UserMenuKeys.receive(["id": "app-command-keys", "keys": "x"], isMainFrame: true, store: store))
        XCTAssertFalse(UserMenuKeys.receive("app-command-keys", isMainFrame: true, store: store))
        XCTAssertFalse(UserMenuKeys.receive(NSNull(), isMainFrame: true, store: store))
        XCTAssertEqual(store.keys, ["toggle-zen": "Accel Alt Y", "menu:open": ""])

        // null resets one to the app's own key.
        XCTAssertTrue(
            UserMenuKeys.receive(message(["toggle-zen": NSNull()]), isMainFrame: true, store: store))
        XCTAssertEqual(store.keys, ["menu:open": ""])
        XCTAssertEqual(store.shortcut(for: "toggle-zen", fixed: AppMenuShortcut.zen), AppMenuShortcut.zen)
    }

    /// The page's keys for its own commands (#1684), from the main frame.
    func testThePagesOwnKeysAreAppliedFromTheMainFrameOnly() throws {
        let suite = "UserMenuKeysTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = UserMenuKeyStore(defaults: defaults)
        store.apply(["toggle-zen": "Accel Alt Y"])
        let pageKeys = PageKeyStore()
        XCTAssertEqual(pageKeys.keys, ["run-and-advance": "⇧↩"], "the default, before the page reports")

        func message(_ keys: Any) -> [String: Any] { ["id": "page-command-keys", "keys": keys] }
        func receive(_ body: Any, isMainFrame: Bool = true) -> Bool {
            UserMenuKeys.receive(body, isMainFrame: isMainFrame, store: store, pageKeys: pageKeys)
        }

        XCTAssertTrue(receive(message(["run-and-advance": "F5", "palette:trust": "D D"])))
        let set = ["run-and-advance": "F5", "palette:trust": "D D"]
        XCTAssertEqual(pageKeys.keys, set)
        XCTAssertEqual(store.keys, ["toggle-zen": "Accel Alt Y"], "the menu keys are left alone")

        // Another frame, as an output could be, changes nothing.
        XCTAssertFalse(receive(message(["palette:trust": "⌘T"]), isMainFrame: false))
        XCTAssertFalse(receive(message("x")))
        XCTAssertFalse(receive(["id": "page-command-keys"]))
        XCTAssertEqual(pageKeys.keys, set)

        // Unknown ids and values that aren't strings are ignored.
        let mixed: [String: Any] = [
            "palette:trust": NSNull(), "run-and-advance": 7, "palette:save": "⌘S",
            "palette:agent-reset": "⌥⌘N",
        ]
        XCTAssertTrue(receive(message(mixed)))
        XCTAssertEqual(
            pageKeys.keys,
            ["run-and-advance": "F5", "palette:trust": "D D", "palette:agent-reset": "⌥⌘N"])

        // '' is a key taken away.
        XCTAssertTrue(receive(message(["run-and-advance": ""])))
        XCTAssertEqual(pageKeys.keys["run-and-advance"], "")

        // The menu keys' message leaves the page's alone.
        let before = pageKeys.keys
        XCTAssertTrue(
            receive(["id": "app-command-keys", "keys": ["palette:trust": "Accel K"]]))
        XCTAssertEqual(pageKeys.keys, before)
    }

    /// The tooltips read the shared store, which is the one the handlers, which
    /// name none, write to (#1684).
    func testThePagesKeysReachTheStoreTheTooltipsRead() {
        let before = PageKeyStore.shared.keys
        // Every id, so that one with no key before gets none again.
        defer {
            PageKeyStore.shared.apply(
                Dictionary(uniqueKeysWithValues: PageKeyStore.ids.map { ($0, before[$0] ?? "") }))
        }
        let body: [String: Any] = ["id": "page-command-keys", "keys": ["palette:trust": "F7"]]
        XCTAssertTrue(UserMenuKeys.receive(body, isMainFrame: true))
        XCTAssertEqual(PageKeyStore.shared.keys["palette:trust"], "F7")
    }

    func testAKeysMessageIsNoCommand() {
        XCTAssertTrue(UserMenuKeys.isKeysMessage("app-command-keys"))
        XCTAssertTrue(UserMenuKeys.isKeysMessage("page-command-keys"))
        XCTAssertFalse(UserMenuKeys.isKeysMessage("toggle-zen"))
    }

    /// The buttons whose file this target leaves out take their tooltips from
    /// `PageTooltip` and the shared store, each its own (#1684). Run's are in
    /// `IPadChromeTests`.
    func testTheOtherControlsFollowThePagesKeys() throws {
        func source(_ file: String) throws -> String {
            try String(
                contentsOf: URL(fileURLWithPath: #filePath)
                    .deletingLastPathComponent() // GanymedeTests
                    .deletingLastPathComponent() // Tests
                    .deletingLastPathComponent() // apple
                    .appendingPathComponent("Sources/Ganymede/\(file)"),
                encoding: .utf8
            )
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .joined(separator: "\n")
        }
        for (file, text) in [
            ("NativeChrome.swift", ".help(PageTooltip.trust.help(keys: PageKeyStore.shared.keys))\n"
                + ".accessibilityIdentifier(\"trust-button\")"),
            ("NativeChrome.swift", ".accessibilityIdentifier(\"access-button\")\n"
                + ".help(PageTooltip.access(wanted).help(keys: PageKeyStore.shared.keys))"),
            ("JournalViewPicker.swift", ".accessibilityIdentifier(\"journal-view-picker\")\n"
                + ".help(PageTooltip.journalView.help(keys: PageKeyStore.shared.keys))"),
            ("RunMenu.swift", ".accessibilityIdentifier(\"interrupt-button\")\n"
                + ".help(PageTooltip.interrupt.help(keys: PageKeyStore.shared.keys))"),
        ] {
            XCTAssertTrue(try source(file).contains(text), "\(file) needs `\(text)`")
        }
    }

    /// Each page tooltip with its command's key, a changed key, and none (#1684).
    func testEachPageTooltipNamesTheKeyItsCommandHasNow() {
        let tooltips: [(PageTooltip, String, String)] = [
            (.run, "run-and-advance", "Run the selected cell and select the next"),
            (.trust, "palette:trust", "Trust this notebook's HTML and JavaScript outputs"),
            (.access(["a", "b"]), "palette:notebook-access", "Notebook Access: this notebook asks for a, b"),
            (.newConversation, "palette:agent-reset", "Start a new agent conversation"),
            (.journalView, "palette:toggle-journal", "Show the notebook, or its journal view"),
        ]
        XCTAssertEqual(tooltips.map { $0.1 } + ["palette:interrupt"], PageKeyStore.ids)
        for (tooltip, id, words) in tooltips {
            XCTAssertEqual(tooltip.help(keys: [id: "⇧↩"]), "\(words) (⇧↩)")
            XCTAssertEqual(tooltip.help(keys: [id: "D D"]), "\(words) (D D)")
            XCTAssertEqual(tooltip.help(keys: [id: ""]), words)
            XCTAssertEqual(tooltip.help(keys: [:]), words)
        }
        // Interrupt has the app's own key when the page has none for it.
        let interrupt = PageTooltip.interrupt
        XCTAssertEqual(interrupt.help(keys: ["palette:interrupt": "F8"]), "Interrupt the kernel (F8)")
        XCTAssertEqual(interrupt.help(keys: ["palette:interrupt": ""]), "Interrupt the kernel (⌘.)")
        XCTAssertEqual(interrupt.help(keys: [:]), "Interrupt the kernel (⌘.)")
    }

    func testTheMacCountsTheSystemMenuKeysAsTaken() {
        let mac = Dictionary(uniqueKeysWithValues: FixedMenuKeys.items(FixedMenuKeys.mac).map { ($0.id, $0.keystroke) })
        XCTAssertEqual(mac["key:quit"], "Accel Q")
        XCTAssertEqual(mac["key:hide"], "Accel H")
        XCTAssertEqual(mac["key:hide-others"], "Accel Alt H")
        XCTAssertEqual(mac["key:minimize"], "Accel M")
        XCTAssertEqual(mac["key:enter-full-screen"], "Accel Ctrl F")
        XCTAssertEqual(mac["key:command-palette"], "Accel Shift P")
        // None of them is an iPad key, which has no such menus.
        XCTAssertNil(FixedMenuKeys.iPad.first { $0.id == "key:quit" })
    }

    func testATooltipAddsTheKeyOnlyWhenThereIsOne() {
        XCTAssertEqual(UserMenuKeys.help("Close tab", keys: "⌘W"), "Close tab (⌘W)")
        XCTAssertEqual(UserMenuKeys.help("Restore", keys: ""), "Restore")
        XCTAssertEqual(UserMenuKeys.help("notes.ipynb", keys: nil), "notes.ipynb")
    }

    #if os(macOS)
    /// Each Mac tooltip with no key changed, with its command's key changed,
    /// and with it taken away.
    func testEachMacTooltipNamesTheKeyItsCommandHasNow() {
        // The words, the command, and the tooltip with its fixed key.
        let rebindable: [(MacTooltip, String, String)] = [
            (.inspector(shown: true), "toggle-inspector", "Hide the inspector (⌥⌘0)"),
            (.inspector(shown: false), "toggle-inspector", "Show the inspector (⌥⌘0)"),
            (.hidePanel, "menu:terminal-panel", "Hide the panel (⌃`)"),
            (.newTerminal, "menu:new-terminal", "New Terminal (⌃⇧`)"),
            (.newTab, "menu:new-tab", "New tab (⌘T)"),
            (.openNewTab, "menu:new-tab", "Open a new tab (⌘T)"),
            (.closeTab(active: true), "menu:close-tab", "Close tab (⌘W)"),
            (.agentSettings, "menu:agent-settings", "Agent Settings (⌥⌘,)"),
            (.restoreLayout, "menu:fill-window", "Restore the layout (⇧⌘↩)"),
            (.terminalPanel(shown: true), "menu:fill-window", "Show Terminal Panel (⇧⌘↩)"),
            (.terminalPanel(shown: false), "menu:terminal-panel", "Show Terminal Panel (⌃`)"),
        ]
        for (tooltip, id, fixed) in rebindable {
            let words = String(fixed.prefix(upTo: fixed.range(of: " (")!.lowerBound))
            XCTAssertEqual(tooltip.help(user: [:]), fixed)
            XCTAssertEqual(tooltip.help(user: [id: "Accel Shift K"]), "\(words) (⇧⌘K)")
            XCTAssertEqual(tooltip.help(user: [id: ""]), words)
            XCTAssertNil(tooltip.key(user: [id: ""]), words)
        }
        // Settings can't change these keys, and a tab that isn't active has none.
        let unchanging: [(MacTooltip, String, String)] = [
            (.sidebar, "toggle-sidebar", "Show Sidebar (⌃⌘S)"),
            (.closeTab(active: false), "menu:close-tab", "Close tab"),
        ]
        for (tooltip, id, help) in unchanging {
            for user: [String: String] in [[:], [id: "Accel Shift K"], [id: ""]] {
                XCTAssertEqual(tooltip.help(user: user), help)
            }
        }
    }
    #endif

    func testTheFixedKeysOfOursEachHaveAKeystrokeThatParsesBack() {
        let keys: [MenuShortcut] = [
            AppMenuShortcut.sidebar, AppMenuShortcut.inspector, AppMenuShortcut.zen,
            AppMenuShortcut.toolbar, AppMenuShortcut.newWindow, AppMenuShortcut.showAllTabs,
            AppMenuShortcut.open, AppMenuShortcut.openFolder, AppMenuShortcut.newTerminal,
            AppMenuShortcut.statusBar, AppMenuShortcut.fillWindow, AppMenuShortcut.settings,
            AppMenuShortcut.agentSettings, IPadMenuShortcut.newTab, IPadMenuShortcut.closeTab,
            IPadMenuShortcut.nextTab, IPadMenuShortcut.previousTab, IPadMenuShortcut.terminalPanel,
            IPadMenuShortcut.codeFontSmaller, IPadMenuShortcut.codeFontActualSize,
        ]
        for key in keys {
            let text = UserMenuKeys.keystroke(for: key)
            XCTAssertNotNil(text, key.glyphs)
            XCTAssertEqual(text.flatMap(UserMenuKeys.parse), key, key.glyphs)
        }
    }

    func testTheFixedKeysNoRowListsAreSentAsKeysTheCheckKnows() {
        for (name, list) in [("Mac", FixedMenuKeys.mac), ("iPad", FixedMenuKeys.iPad)] {
            let ids = list.map(\.id)
            XCTAssertEqual(Set(ids).count, ids.count, name)
            for key in list {
                XCTAssertTrue(key.id.hasPrefix(FixedMenuKeys.idPrefix), key.id)
            }
            let items = FixedMenuKeys.items(list)
            XCTAssertTrue(items.allSatisfy { !$0.rebindable && !$0.keystroke.isEmpty }, name)
        }
        let mac = Dictionary(uniqueKeysWithValues: FixedMenuKeys.items(FixedMenuKeys.mac).map { ($0.id, $0.keystroke) })
        XCTAssertEqual(mac["key:new-notebook"], "Accel N")
        XCTAssertEqual(mac["key:select-tab-1"], "Accel 1")
        XCTAssertEqual(mac["key:select-tab-9"], "Accel 9")
        XCTAssertEqual(mac["key:interrupt"], "Accel .")
        XCTAssertEqual(mac["key:find"], "Accel Alt 4")
        XCTAssertEqual(mac["key:find-in-notebook"], "Accel Shift F")
        XCTAssertEqual(mac["key:find-text"], "Accel F")
        XCTAssertEqual(mac["key:copy"], "Accel C")
        XCTAssertEqual(mac["key:redo"], "Accel Shift Z")
        XCTAssertEqual(mac["key:select-all"], "Accel A")
        XCTAssertEqual(mac["key:sidebar-files"], "Accel Alt 1")
        let iPad = Dictionary(uniqueKeysWithValues: FixedMenuKeys.items(FixedMenuKeys.iPad).map { ($0.id, $0.keystroke) })
        XCTAssertEqual(iPad["key:settings"], "Accel ,")
        XCTAssertEqual(iPad["key:find-tab"], "Accel 4")
        XCTAssertEqual(iPad["key:run-all-cells"], "Accel Shift Enter")
        XCTAssertEqual(iPad["key:find-cell"], "Accel F")
        XCTAssertEqual(iPad["key:save"], "Accel S")
        XCTAssertEqual(iPad["key:sidebar-files"], "Accel 1")
    }

    func testBothSettingsListsCarryThem() {
        #if os(macOS)
        let mac = MenuCommands.settingsItems(userKeys: [:]).map(\.id)
        XCTAssertTrue(FixedMenuKeys.mac.allSatisfy { mac.contains($0.id) })
        #endif
        let iPad = IPadMenuCommands.settingsItems(userKeys: [:]).map(\.id)
        XCTAssertTrue(FixedMenuKeys.iPad.allSatisfy { iPad.contains($0.id) })
    }

    /// ⌘W gets the iPad's guard only when no command has it (#1242).
    func testTheCloseKeyIsFreeOnlyWhenNoCommandHasIt() {
        // Close Tab keeps its own ⌘W.
        XCTAssertFalse(UserMenuKeys.closeKeyIsFree(user: [:]))
        XCTAssertFalse(UserMenuKeys.closeKeyIsFree(user: ["menu:close-tab": "Accel W"]))
        // A keystroke SwiftUI can't take leaves the fixed key.
        XCTAssertFalse(UserMenuKeys.closeKeyIsFree(user: ["menu:close-tab": "F5"]))
        // Moved off ⌘W, or taken away: free.
        XCTAssertTrue(UserMenuKeys.closeKeyIsFree(user: ["menu:close-tab": "Accel Alt W"]))
        XCTAssertTrue(UserMenuKeys.closeKeyIsFree(user: ["menu:close-tab": ""]))
        // Unless another command has it.
        XCTAssertFalse(
            UserMenuKeys.closeKeyIsFree(user: ["menu:close-tab": "Accel Alt W", "toggle-zen": "Accel W"]))
        XCTAssertTrue(
            UserMenuKeys.closeKeyIsFree(user: ["menu:close-tab": "", "toggle-zen": "Accel Shift W"]))
    }
}
