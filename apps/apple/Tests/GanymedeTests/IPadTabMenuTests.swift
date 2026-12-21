#if os(iOS)
import XCTest

/// Whether the iPad's File menu has New Tab and Close Tab (#1456).
final class IPadTabMenuTests: XCTestCase {
    private func commands() -> IPadTabCommands {
        IPadTabCommands(
            id: UUID(), canClose: true, canCycle: true, canCreateConsole: true,
            newTab: {}, newNotebook: {}, newConsole: {}, closeTab: {}, nextTab: {}, previousTab: {})
    }

    /// On the iPad, with or without the focused value: Close Tab must hold
    /// ⌘W while the value is nil.
    func testTheIPadAlwaysShowsTheTabItems() {
        XCTAssertTrue(IPadTabMenu.shown(focused: commands(), isPad: true))
        XCTAssertTrue(IPadTabMenu.shown(focused: nil, isPad: true))
    }

    /// Elsewhere (the iPhone has no tabs), only while a scene publishes them.
    func testOtherDevicesShowThemOnlyWithTheFocusedValue() {
        XCTAssertTrue(IPadTabMenu.shown(focused: commands(), isPad: false))
        XCTAssertFalse(IPadTabMenu.shown(focused: nil, isPad: false))
    }
}
#endif
