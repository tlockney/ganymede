import XCTest

/// The page's `keydown` for a hardware press the app hands it (#1347).
final class HardwareKeysTests: XCTestCase {
    private func key(
        _ usage: Int, _ characters: String, _ bare: String,
        shift: Bool = false, alt: Bool = false, ctrl: Bool = false, meta: Bool = false
    ) -> HardwareKey? {
        HardwareKey(usage: usage, characters: characters, bare: bare, shift: shift, alt: alt, ctrl: ctrl, meta: meta)
    }

    func testLettersAreKeyCodesAndTypedCharacters() {
        XCTAssertEqual(key(4, "a", "a")?.code, "KeyA")
        XCTAssertEqual(key(4, "a", "a")?.keyCode, 65)
        XCTAssertEqual(key(4, "a", "a")?.key, "a")
        XCTAssertEqual(key(29, "z", "z")?.code, "KeyZ")
        XCTAssertEqual(key(29, "z", "z")?.keyCode, 90)
        let shifted = key(5, "B", "b", shift: true)
        XCTAssertEqual(shifted?.key, "B")
        XCTAssertEqual(shifted?.shiftKey, true)
        XCTAssertEqual(key(13, "j", "j")?.keyCode, 74)
        XCTAssertEqual(key(14, "k", "k")?.keyCode, 75)
        XCTAssertEqual(key(16, "m", "m")?.keyCode, 77)
    }

    func testQuestionMarkIsShiftSlash() {
        let question = key(56, "?", "/", shift: true)
        XCTAssertEqual(question?.key, "?")
        XCTAssertEqual(question?.code, "Slash")
        XCTAssertEqual(question?.keyCode, 191)
        XCTAssertEqual(question?.shiftKey, true)
    }

    func testDigits() {
        XCTAssertEqual(key(30, "1", "1")?.code, "Digit1")
        XCTAssertEqual(key(30, "1", "1")?.keyCode, 49)
        XCTAssertEqual(key(39, "0", "0")?.code, "Digit0")
        XCTAssertEqual(key(39, "0", "0")?.keyCode, 48)
    }

    func testNamedKeys() {
        let enter = key(40, "\r", "\r", shift: true)
        XCTAssertEqual(enter?.key, "Enter")
        XCTAssertEqual(enter?.keyCode, 13)
        XCTAssertEqual(key(41, "\u{1B}", "\u{1B}")?.key, "Escape")
        XCTAssertEqual(key(82, "\u{F700}", "\u{F700}")?.key, "ArrowUp")
        XCTAssertEqual(key(82, "\u{F700}", "\u{F700}")?.keyCode, 38)
        XCTAssertEqual(key(44, " ", " ")?.key, " ")
        XCTAssertEqual(key(58, "\u{F704}", "\u{F704}")?.key, "F1")
        XCTAssertEqual(key(58, "\u{F704}", "\u{F704}")?.keyCode, 112)
    }

    func testCommandAndControlKeepTheBareKey() {
        XCTAssertEqual(key(22, "s", "s", meta: true)?.key, "s")
        XCTAssertEqual(key(22, "\u{13}", "s", ctrl: true)?.key, "s")
        XCTAssertEqual(key(22, "S", "s", shift: true, meta: true)?.key, "S")
        // ⌥ types a character, as a browser's `key` gives it.
        XCTAssertEqual(key(23, "†", "t", alt: true)?.key, "†")
    }

    func testCommandPeriodIsTheIPadsEscape() {
        // UIKit names ⌘. `UIKeyInputEscape`, in both fields (seen on CI).
        let escape = key(55, "UIKeyInputEscape", "UIKeyInputEscape", meta: true)
        XCTAssertEqual(escape?.key, "Escape")
        XCTAssertEqual(escape?.code, "Escape")
        XCTAssertEqual(escape?.keyCode, 27)
        XCTAssertEqual(escape?.metaKey, false)
    }

    func testSpecialNamesOtherwiseAreNotKeys() {
        // A key with no name here that UIKit gives a `UIKeyInput…` name.
        XCTAssertNil(key(55, "UIKeyInputSomething", "UIKeyInputSomething", meta: true))
        XCTAssertEqual(key(82, "UIKeyInputUpArrow", "UIKeyInputUpArrow")?.key, "ArrowUp")
    }

    func testModifiersAloneAndUnknownKeysAreNotPassed() {
        XCTAssertNil(key(225, "", "", shift: true))
        XCTAssertNil(key(227, "", "", meta: true))
        XCTAssertNil(key(226, "", "", alt: true))
        XCTAssertNil(key(0, "", ""))
    }

    func testDictionaryHasTheKeydownFields() {
        let fields = key(56, "?", "/", shift: true)!.dictionary
        XCTAssertEqual(fields["key"] as? String, "?")
        XCTAssertEqual(fields["code"] as? String, "Slash")
        XCTAssertEqual(fields["keyCode"] as? Int, 191)
        XCTAssertEqual(fields["shiftKey"] as? Bool, true)
        XCTAssertEqual(fields["metaKey"] as? Bool, false)
    }
}
