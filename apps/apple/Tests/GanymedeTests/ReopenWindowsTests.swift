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

    private func reopens(_ stamp: String) -> Bool {
        ReopenWindows.reopens(stamp: stamp, in: defaults)
    }

    func testItIsOnUntilTurnedOff() {
        XCTAssertTrue(ReopenWindows.isOn(in: defaults))
        XCTAssertTrue(reopens(""), "a window an earlier version saved has no stamp")
        ReopenWindows.set(false, in: defaults)
        XCTAssertFalse(ReopenWindows.isOn(in: defaults))
        XCTAssertFalse(reopens(""))
        XCTAssertFalse(reopens(ReopenWindows.stamp(in: defaults)), "nor what is saved while off")
    }

    /// macOS can still have the windows from before the setting was off.
    func testWhatWasSavedBeforeItWasOffStaysAway() {
        let before = ReopenWindows.stamp(in: defaults)
        ReopenWindows.set(false, in: defaults)
        let whileOff = ReopenWindows.stamp(in: defaults)
        ReopenWindows.set(true, in: defaults)
        let after = ReopenWindows.stamp(in: defaults)
        XCTAssertFalse(reopens(before))
        XCTAssertFalse(reopens(whileOff))
        XCTAssertTrue(reopens(after))
        ReopenWindows.set(false, in: defaults)
        ReopenWindows.set(true, in: defaults)
        XCTAssertFalse(reopens(after), "off a second time")
    }

    /// Off too: macOS reads the key at launch, so turning the setting on
    /// would otherwise apply one launch late.
    func testMacOSKeepsTheWindowsWhateverTheChoice() {
        ReopenWindows.set(false, in: defaults)
        ReopenWindows.keepWindows(in: defaults)
        XCTAssertEqual(written, true)
        XCTAssertFalse(ReopenWindows.isOn(in: defaults))
    }
}
#endif
