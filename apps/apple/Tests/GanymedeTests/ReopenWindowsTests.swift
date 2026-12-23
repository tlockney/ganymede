#if os(macOS)
import Foundation
import XCTest

/// The default macOS reads to keep windows on Quit (#1224), against a
/// throwaway suite.
final class ReopenWindowsTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suite = "reopen-windows-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
    }

    /// The suite's own value: a read would also see the Mac's global one.
    private var written: Bool? {
        defaults.persistentDomain(forName: suite)?[ReopenWindows.systemKey] as? Bool
    }

    func testItIsOnUnlessTurnedOff() {
        XCTAssertTrue(ReopenWindows.isOn(in: defaults))
        defaults.set(false, forKey: ReopenWindows.key)
        XCTAssertFalse(ReopenWindows.isOn(in: defaults))
    }

    /// Off too: macOS reads the key at launch, so turning the setting on
    /// would otherwise apply one launch late.
    func testMacOSKeepsTheWindowsWhateverTheChoice() {
        defaults.set(false, forKey: ReopenWindows.key)
        ReopenWindows.keepWindows(in: defaults)
        XCTAssertEqual(written, true)
        XCTAssertFalse(ReopenWindows.isOn(in: defaults))
    }

    func testQuitClosesTheWindowsOnlyWhenOff() {
        func closes(_ reopens: Bool, test: Bool, restoring: Bool) -> Bool {
            ReopenWindows.closesWindowsAtQuit(
                reopens: reopens, underUITest: test, restorationUnderTest: restoring)
        }
        XCTAssertTrue(closes(false, test: false, restoring: false))
        XCTAssertFalse(closes(true, test: false, restoring: true))
        XCTAssertTrue(closes(false, test: true, restoring: true))
        XCTAssertFalse(closes(false, test: true, restoring: false))
    }
}
#endif
