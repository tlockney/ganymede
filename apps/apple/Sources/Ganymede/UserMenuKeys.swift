import Foundation
import Observation
import SwiftUI

/// The keys a person gave the app's own commands in Settings › Shortcuts
/// (#1169), and how they become menu key equivalents. The page keeps them
/// as Lumino keystrokes (`Accel Shift K`) and sends the app its changes
/// with `app-command-keys`; the menus then take them as their keys.
///
/// What is pure lives here, so a test can run it: parsing a keystroke into
/// a `MenuShortcut` and back, the stored map, and which key a command
/// has now.
enum UserMenuKeys {
    /// The `appCommand` id that carries the page's keys.
    static let messageID = "app-command-keys"
    /// The `appCommand` id that carries the keys of the page's own commands
    /// (`PageKeyStore`, #1684).
    static let pageMessageID = "page-command-keys"

    /// Whether `id` is one of the two messages that carry keys, which are
    /// never commands, even when `receive` refuses what they hold.
    static func isKeysMessage(_ id: String) -> Bool {
        id == messageID || id == pageMessageID
    }

    /// The names Lumino gives the keys that aren't one character.
    private static let namedKeys: [(name: String, key: KeyEquivalent)] = [
        ("Enter", .return),
        ("Escape", .escape),
        ("Tab", .tab),
        ("Space", .space),
        ("Backspace", .delete),
        ("Delete", .deleteForward),
        ("ArrowUp", .upArrow),
        ("ArrowDown", .downArrow),
        ("ArrowLeft", .leftArrow),
        ("ArrowRight", .rightArrow),
        ("Home", .home),
        ("End", .end),
        ("PageUp", .pageUp),
        ("PageDown", .pageDown),
    ]

    /// A Lumino keystroke as a menu key: modifiers (`Accel` or `Cmd` for ⌘,
    /// `Ctrl`, `Alt` for ⌥, `Shift`) and then the key, separated by spaces.
    /// Nil for what a SwiftUI key equivalent can't be: no key, a sequence of
    /// keystrokes, a function key (`F5`: SwiftUI has no name for one), a key
    /// name it doesn't know, or no ⌘, ⌃ or ⌥ (a bare letter would fire
    /// while typing).
    static func parse(_ keystroke: String) -> MenuShortcut? {
        let tokens = keystroke.split(whereSeparator: { $0 == " " || $0 == "\t" }).map(String.init)
        guard let last = tokens.last else { return nil }
        var modifiers: EventModifiers = []
        for token in tokens.dropLast() {
            switch token {
            case "Accel", "Cmd": modifiers.insert(.command)
            case "Ctrl": modifiers.insert(.control)
            case "Alt": modifiers.insert(.option)
            case "Shift": modifiers.insert(.shift)
            default: return nil
            }
        }
        guard !modifiers.isDisjoint(with: [.command, .control, .option]) else { return nil }
        if let named = namedKeys.first(where: { $0.name == last }) {
            return MenuShortcut(key: named.key, modifiers: modifiers)
        }
        // One character: a letter is lower case, as the menus write it.
        let lower = last.lowercased()
        guard last.count == 1, lower.count == 1, let scalar = last.unicodeScalars.first,
            !CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains(scalar)
        else { return nil }
        return MenuShortcut(key: KeyEquivalent(Character(lower)), modifiers: modifiers)
    }

    /// A menu key as the page writes it: `Accel Shift K`. Nil for a key the
    /// page has no name for.
    static func keystroke(for shortcut: MenuShortcut) -> String? {
        var parts: [String] = []
        if shortcut.modifiers.contains(.command) { parts.append("Accel") }
        if shortcut.modifiers.contains(.control) { parts.append("Ctrl") }
        if shortcut.modifiers.contains(.option) { parts.append("Alt") }
        if shortcut.modifiers.contains(.shift) { parts.append("Shift") }
        if let named = namedKeys.first(where: { $0.key == shortcut.key }) {
            parts.append(named.name)
        } else {
            let text = String(shortcut.key.character)
            guard text.count == 1, text.unicodeScalars.first.map({ $0.value < 0xF700 }) == true else {
                return nil
            }
            // The key without Shift, as the page's layout names it: ⌘+ is ⌘= on
            // a US keyboard, and AppKit fires "+" for either.
            parts.append(text == "+" ? "=" : text.uppercased())
        }
        return parts.joined(separator: " ")
    }

    /// The key a command has now: the person's from `user` when it holds
    /// one, else `fixed`. `""` in `user` is a key taken away, which leaves
    /// none; a keystroke SwiftUI can't take leaves the fixed key.
    static func effective(id: String, fixed: MenuShortcut?, user: [String: String]) -> MenuShortcut? {
        guard let keystroke = user[id] else { return fixed }
        if keystroke.isEmpty { return nil }
        return parse(keystroke) ?? fixed
    }

    /// Whether no iPad command has ⌘W (#1242): Close Tab has another key or
    /// none, and the person gave ⌘W to no other command. The iPad then puts a
    /// guard on ⌘W, which the system's Close Window would take otherwise,
    /// closing the scene and the app with it.
    static func closeKeyIsFree(user: [String: String]) -> Bool {
        let key = IPadMenuShortcut.closeTab
        if effective(id: "menu:close-tab", fixed: key, user: user) == key { return false }
        return !user.keys.contains { id in effective(id: id, fixed: nil, user: user) == key }
    }

    /// The glyphs the palette writes for the command's key now; `""` for none.
    static func glyphs(id: String, fixed: MenuShortcut?, user: [String: String]) -> String {
        effective(id: id, fixed: fixed, user: user)?.glyphs ?? ""
    }

    /// A tooltip: `label`, with the key in parentheses when there is one.
    static func help(_ label: String, keys: String?) -> String {
        guard let keys, !keys.isEmpty else { return label }
        return "\(label) (\(keys))"
    }

    /// What the page's `app-command-keys` message changes: an id's keystroke,
    /// `""` for none, or nil for the app's own key. Only what the message
    /// names. Nil for a body that isn't one.
    static func changes(in body: [String: Any]) -> [String: String?]? {
        guard body["id"] as? String == messageID, let keys = body["keys"] as? [String: Any] else {
            return nil
        }
        var out: [String: String?] = [:]
        for (id, value) in keys where !id.isEmpty {
            if let text = value as? String {
                out[id] = text
            } else if value is NSNull {
                out[id] = .some(nil)
            }
        }
        return out
    }

    /// Handles a page's message `body` for the stores: applies the keys of an
    /// `app-command-keys` or `page-command-keys` message and says so. Only the
    /// page itself may send it, not an output frame, so a body from another
    /// frame, and one that isn't either message (any other id, or keys that
    /// aren't a map), change nothing and give false. One function for both
    /// places a page's messages arrive, a notebook's and Settings', so a test
    /// covers both.
    @MainActor
    @discardableResult
    static func receive(
        _ body: Any, isMainFrame: Bool, store: UserMenuKeyStore = .shared,
        pageKeys: PageKeyStore = .shared
    ) -> Bool {
        guard isMainFrame, let body = body as? [String: Any] else { return false }
        if body["id"] as? String == pageMessageID {
            guard let keys = body["keys"] as? [String: Any] else { return false }
            pageKeys.apply(keys)
            return true
        }
        guard let changes = changes(in: body) else { return false }
        store.apply(changes)
        return true
    }

    /// `changes` applied to `keys`: a nil removes the id.
    static func applying(_ changes: [String: String?], to keys: [String: String]) -> [String: String] {
        var out = keys
        for (id, keystroke) in changes {
            if let keystroke { out[id] = keystroke } else { out.removeValue(forKey: id) }
        }
        return out
    }

    /// The map as the JSON `UserDefaults` keeps it, and back; an unreadable
    /// value is no keys.
    static func encode(_ keys: [String: String]) -> Data {
        (try? JSONEncoder().encode(keys)) ?? Data("{}".utf8)
    }

    static func decode(_ data: Data?) -> [String: String] {
        guard let data, let keys = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return keys
    }
}

#if os(macOS)
/// The Mac's tooltips that name a command's key (#1682): each one's words,
/// command id and fixed key, so a test can check them without the view. A
/// view passes `UserMenuKeyStore.shared.keys` in its body, so the tooltip
/// follows a change.
enum MacTooltip: Equatable {
    case inspector(shown: Bool)
    case hidePanel
    case newTerminal
    /// The tab strip's +.
    case newTab
    /// The tab overview's +.
    case openNewTab
    /// A tab's ×. Close's key closes the active tab, so only its × names it.
    case closeTab(active: Bool)
    case agentSettings
    /// An area's button while it fills the window, and a folded strip's item
    /// that brings the layout back.
    case restoreLayout
    /// The folded strip's Sidebar.
    case sidebar
    /// The folded strip under the bottom panel. A shown panel that is folded
    /// comes back with Restore Layout; a hidden one with the panel's own
    /// command.
    case terminalPanel(shown: Bool)

    private var command: (label: String, id: String, fixed: MenuShortcut?) {
        switch self {
        case .inspector(let shown):
            return (
                shown ? "Hide the inspector" : "Show the inspector", "toggle-inspector",
                AppMenuShortcut.inspector)
        case .hidePanel:
            return ("Hide the panel", "menu:terminal-panel", IPadMenuShortcut.terminalPanel)
        case .newTerminal:
            return ("New Terminal", "menu:new-terminal", AppMenuShortcut.newTerminal)
        case .newTab:
            return ("New tab", "menu:new-tab", IPadMenuShortcut.newTab)
        case .openNewTab:
            return ("Open a new tab", "menu:new-tab", IPadMenuShortcut.newTab)
        case .closeTab(let active):
            return ("Close tab", "menu:close-tab", active ? IPadMenuShortcut.closeTab : nil)
        case .agentSettings:
            return ("Agent Settings", "menu:agent-settings", AppMenuShortcut.agentSettings)
        case .restoreLayout:
            return ("Restore the layout", "menu:fill-window", AppMenuShortcut.fillWindow)
        case .sidebar:
            return ("Show Sidebar", "toggle-sidebar", AppMenuShortcut.sidebar)
        case .terminalPanel(let shown):
            let (_, id, fixed) = (shown ? MacTooltip.restoreLayout : .hidePanel).command
            return ("Show Terminal Panel", id, fixed)
        }
    }

    /// The glyphs of the key now; nil for none.
    func key(user: [String: String]) -> String? {
        let (_, id, fixed) = command
        switch self {
        // Settings can't change it.
        case .sidebar:
            return fixed?.glyphs
        // No key, not even the person's: it would close another tab.
        case .closeTab(active: false):
            return nil
        default:
            return UserMenuKeys.effective(id: id, fixed: fixed, user: user)?.glyphs
        }
    }

    /// The tooltip: the words, with the key when there is one.
    func help(user: [String: String]) -> String {
        UserMenuKeys.help(command.label, keys: key(user: user))
    }
}
#endif

/// The keys of the page's commands that the app's own controls run (#1684),
/// as the page writes them (`⇧↩`, `D D`, `F5`), `""` for none. The page
/// sends them when it has the app's command list and after a change. Kept in
/// memory only, and observable so a tooltip follows a change.
@MainActor
@Observable
final class PageKeyStore {
    static let shared = PageKeyStore()
    /// The rows the page reports.
    nonisolated static let ids = [
        "run-and-advance", "palette:trust", "palette:notebook-access", "palette:agent-reset",
        "palette:toggle-journal", "palette:interrupt",
    ]

    /// By row id. Run Cell's is its default until the page reports.
    private(set) var keys: [String: String] = ["run-and-advance": "⇧↩"]

    /// Takes the values of the known ids that `sent` names; other ids, and
    /// values that aren't strings, change nothing.
    func apply(_ sent: [String: Any]) {
        var next = keys
        for id in Self.ids {
            if let text = sent[id] as? String { next[id] = text }
        }
        if next != keys { keys = next }
    }
}

/// The tooltips of the controls whose keys the page has (#1684): each one's
/// words and row id. A view passes `PageKeyStore.shared.keys` in its body,
/// so the tooltip follows a change.
enum PageTooltip: Equatable {
    case run
    case trust
    /// What the notebook asks for that its grant doesn't give.
    case access([String])
    case newConversation
    case journalView
    /// The key given to the page's Interrupt Kernel, else the app's own ⌘.,
    /// which works either way.
    case interrupt

    private var command: (label: String, id: String) {
        switch self {
        case .run:
            return ("Run the selected cell and select the next", "run-and-advance")
        case .trust:
            return ("Trust this notebook's HTML and JavaScript outputs", "palette:trust")
        case .access(let wanted):
            return (
                "Notebook Access: this notebook asks for \(wanted.joined(separator: ", "))",
                "palette:notebook-access")
        case .newConversation:
            return ("Start a new agent conversation", "palette:agent-reset")
        case .journalView:
            return ("Show the notebook, or its journal view", "palette:toggle-journal")
        case .interrupt:
            return ("Interrupt the kernel", "palette:interrupt")
        }
    }

    /// The tooltip: the words, with the key when there is one.
    func help(keys: [String: String]) -> String {
        var key = keys[command.id] ?? ""
        if key.isEmpty, self == .interrupt { key = AppMenuShortcut.interrupt.glyphs }
        return UserMenuKeys.help(command.label, keys: key)
    }
}

/// The person's keys for the app's commands, kept in `UserDefaults` so the
/// menus have them at launch, and observable so a menu takes a new key as
/// soon as it is set (#1169).
@MainActor
@Observable
final class UserMenuKeyStore {
    /// Under `-UITesting` the isolated defaults, so a test's keys never reach
    /// the real ones; otherwise `UserDefaults.standard`.
    static let shared = UserMenuKeyStore(defaults: UITestHarness.defaults)
    /// The one `UserDefaults` key: the map as JSON.
    nonisolated static let defaultsKey = "ganymede.userMenuKeys"

    /// The keystrokes by command id, as the page sends them.
    private(set) var keys: [String: String]
    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        keys = UserMenuKeys.decode(defaults.data(forKey: Self.defaultsKey))
    }

    /// Applies the page's changes and keeps them.
    func apply(_ changes: [String: String?]) {
        let next = UserMenuKeys.applying(changes, to: keys)
        guard next != keys else { return }
        keys = next
        if next.isEmpty {
            defaults.removeObject(forKey: Self.defaultsKey)
        } else {
            defaults.set(UserMenuKeys.encode(next), forKey: Self.defaultsKey)
        }
    }

    /// The key of `id` now, given its fixed one.
    func shortcut(for id: String, fixed: MenuShortcut?) -> MenuShortcut? {
        UserMenuKeys.effective(id: id, fixed: fixed, user: keys)
    }
}

/// Gives a menu item the key the person chose for `id`, else its fixed one.
/// It reads the store in its body, so the menu follows a change.
private struct UserMenuKey: ViewModifier {
    let id: String
    let fixed: MenuShortcut?

    func body(content: Content) -> some View {
        let shortcut: KeyboardShortcut? = UserMenuKeyStore.shared.shortcut(for: id, fixed: fixed)
            .map { KeyboardShortcut($0.key, modifiers: $0.modifiers) }
        content.keyboardShortcut(shortcut)
    }
}

extension View {
    /// The menu key of the app command `id` (#1169): the person's, or `fixed`
    /// (nil for an item with no key until one is given).
    func userMenuKey(_ id: String, fixed: MenuShortcut?) -> some View {
        modifier(UserMenuKey(id: id, fixed: fixed))
    }
}
