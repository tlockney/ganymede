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

    func testItIsOnWhenNothingWasChosen() {
        XCTAssertTrue(ReopenWindows.isOn(in: defaults))
        ReopenWindows.apply(to: defaults)
        XCTAssertEqual(written, true)
    }

    func testTheChoiceIsKeptAndApplied() {
        ReopenWindows.set(false, in: defaults, writesSystemKey: true)
        XCTAssertFalse(ReopenWindows.isOn(in: defaults))
        XCTAssertEqual(written, false, "an explicit false, not a removed key")
        ReopenWindows.set(true, in: defaults, writesSystemKey: true)
        XCTAssertEqual(written, true)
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

    func testUnderUITestsTheSystemKeyIsLeftAlone() {
        ReopenWindows.set(false, in: defaults, writesSystemKey: false)
        XCTAssertFalse(ReopenWindows.isOn(in: defaults))
        XCTAssertNil(written)
    }
}
#endif
