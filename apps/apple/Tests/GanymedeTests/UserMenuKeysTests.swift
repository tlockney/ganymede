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
