import Foundation

/// A hardware key press as the page's `keydown` would describe it (#1347).
///
/// On the iPad, WebKit gives the page a hardware key only while a text input
/// session is active, so in command mode (focus on a cell, not in an editor)
/// the page never sees A, B, M, J, K, `?` or H, nor Shift+Enter. The app does
/// get the press (`PageWebView.pressesBegan`), and hands it to the page as
/// this, where `startHardwareKeys` (src/lib/hardware-keys.ts) dispatches it.
/// Lumino matches keys by `keyCode`, so it carries one; `code` and `key` are
/// what a browser on a US layout would give.
struct HardwareKey: Equatable {
    let key: String
    let code: String
    let keyCode: Int
    let shiftKey: Bool
    let altKey: Bool
    let ctrlKey: Bool
    let metaKey: Bool

    /// `usage`: the key's HID usage (`UIKey.keyCode`). `characters` and
    /// `bare`: `UIKey.characters` and `charactersIgnoringModifiers`. Nil
    /// for a modifier alone (WebKit already gives the page those), and for
    /// a key without a DOM code here.
    ///
    /// ⌘. is the iPad's Esc (its keyboards have no Esc key): UIKit gives
    /// it as `UIKeyInputEscape`, and it goes to the page as Esc.
    init?(usage: Int, characters: String, bare: String, shift: Bool, alt: Bool, ctrl: Bool, meta: Bool) {
        if characters == Self.escapeInput || (meta && bare == Self.escapeInput) {
            self.init(key: "Escape", code: "Escape", keyCode: 27, shift: false, alt: false, ctrl: false, meta: false)
            return
        }
        guard let entry = Self.codes[usage] else { return nil }
        let (code, keyCode, named) = entry
        let key: String
        if let named {
            key = named
        } else if !meta, !ctrl, characters.count == 1, !Self.isControl(characters) {
            // What the key types: `?` for Shift+/, `A` for Shift+A, `†` for ⌥T.
            key = characters
        } else if bare.count == 1, !Self.isControl(bare) {
            key = shift ? bare.uppercased() : bare
        } else {
            return nil
        }
        self.init(key: key, code: code, keyCode: keyCode, shift: shift, alt: alt, ctrl: ctrl, meta: meta)
    }

    private init(key: String, code: String, keyCode: Int, shift: Bool, alt: Bool, ctrl: Bool, meta: Bool) {
        self.key = key
        self.code = code
        self.keyCode = keyCode
        shiftKey = shift
        altKey = alt
        ctrlKey = ctrl
        metaKey = meta
    }

    /// `UIKeyCommand.inputEscape`, spelled out so this file needs no UIKit.
    static let escapeInput = "UIKeyInputEscape"

    /// The page's `keydown` fields.
    var dictionary: [String: Any] {
        [
            "key": key, "code": code, "keyCode": keyCode,
            "shiftKey": shiftKey, "altKey": altKey, "ctrlKey": ctrlKey, "metaKey": metaKey,
        ]
    }

    private static func isControl(_ text: String) -> Bool {
        text.unicodeScalars.allSatisfy { $0.value < 0x20 || $0.value == 0x7F || (0xF700...0xF8FF).contains($0.value) }
    }

    /// HID usage (keyboard page) to DOM `code`, `keyCode`, and the `key` of a
    /// key that types nothing.
    static let codes: [Int: (String, Int, String?)] = {
        var map: [Int: (String, Int, String?)] = [:]
        // A to Z: usages 4 to 29.
        for (offset, scalar) in "ABCDEFGHIJKLMNOPQRSTUVWXYZ".unicodeScalars.enumerated() {
            map[4 + offset] = ("Key\(Character(scalar))", 65 + offset, nil)
        }
        // 1 to 9, then 0: usages 30 to 39.
        for digit in 1...9 { map[29 + digit] = ("Digit\(digit)", 48 + digit, nil) }
        map[39] = ("Digit0", 48, nil)
        let others: [(Int, String, Int, String?)] = [
            (40, "Enter", 13, "Enter"),
            (41, "Escape", 27, "Escape"),
            (42, "Backspace", 8, "Backspace"),
            (43, "Tab", 9, "Tab"),
            (44, "Space", 32, nil),
            (45, "Minus", 189, nil),
            (46, "Equal", 187, nil),
            (47, "BracketLeft", 219, nil),
            (48, "BracketRight", 221, nil),
            (49, "Backslash", 220, nil),
            (51, "Semicolon", 186, nil),
            (52, "Quote", 222, nil),
            (53, "Backquote", 192, nil),
            (54, "Comma", 188, nil),
            (55, "Period", 190, nil),
            (56, "Slash", 191, nil),
            (74, "Home", 36, "Home"),
            (75, "PageUp", 33, "PageUp"),
            (76, "Delete", 46, "Delete"),
            (77, "End", 35, "End"),
            (78, "PageDown", 34, "PageDown"),
            (79, "ArrowRight", 39, "ArrowRight"),
            (80, "ArrowLeft", 37, "ArrowLeft"),
            (81, "ArrowDown", 40, "ArrowDown"),
            (82, "ArrowUp", 38, "ArrowUp"),
            (88, "NumpadEnter", 13, "Enter"),
        ]
        for (usage, code, keyCode, named) in others { map[usage] = (code, keyCode, named) }
        // F1 to F12: usages 58 to 69.
        for n in 1...12 { map[57 + n] = ("F\(n)", 111 + n, "F\(n)") }
        return map
    }()
}
