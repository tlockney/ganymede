#if os(macOS)
import AppKit
import XCTest

/// The wait for a restored window's saved values (#1224), with the timers
/// recorded and run by hand.
@MainActor
final class SavedTabsWaitTests: XCTestCase {
    private var timers: [(delay: Duration, action: @MainActor () -> Void)] = []

    private func makeWait() -> SavedTabsWait {
        SavedTabsWait { [weak self] delay, action in self?.timers.append((delay, action)) }
    }

    private func fire(_ delay: Duration) {
        for timer in timers where timer.delay == delay { timer.action() }
    }

    private var delays: [Duration] { timers.map(\.delay) }

    func testOnlyARestoredWindowWithoutItsTabsWaits() {
        func needed(_ tabs: String, reopens: Bool, finished: Bool) -> Bool {
            SavedTabsWait.isNeeded(savedTabs: tabs, reopens: reopens, restoringFinished: finished)
        }
        XCTAssertTrue(needed("", reopens: true, finished: false))
        XCTAssertFalse(needed("tabs", reopens: true, finished: false))
        XCTAssertFalse(needed("", reopens: true, finished: true))
        XCTAssertTrue(needed("tabs", reopens: false, finished: false), "off: what arrives is left out")
        XCTAssertFalse(needed("", reopens: false, finished: true))
    }

    func testTheSavedTabsSettleItAfterAMoment() {
        let wait = makeWait()
        wait.start(restoration: WindowRestoration())
        XCTAssertTrue(wait.isHolding)
        wait.valueArrived(hasTabs: true)
        wait.valueArrived(hasTabs: true)
        XCTAssertEqual(delays, [SavedTabsWait.limit, SavedTabsWait.settleDelay])
        XCTAssertFalse(wait.settle(), "the others may not be in yet")
        fire(SavedTabsWait.settleDelay)
        XCTAssertEqual(wait.state, .due)
        XCTAssertTrue(wait.isHolding, "nothing is written before it restores")
        XCTAssertTrue(wait.settle())
        XCTAssertFalse(wait.isHolding)
        XCTAssertFalse(wait.settle())
        fire(SavedTabsWait.limit)
        wait.valueArrived(hasTabs: true)
        wait.start(restoration: WindowRestoration())
        XCTAssertEqual(wait.state, .settled, "once")
    }

    func testAValueWithoutTheTabsSettlesItLater() {
        let wait = makeWait()
        wait.start(restoration: WindowRestoration())
        wait.valueArrived(hasTabs: false)
        wait.valueArrived(hasTabs: false)
        XCTAssertEqual(delays, [SavedTabsWait.limit, SavedTabsWait.withoutTabs])
        fire(SavedTabsWait.withoutTabs)
        XCTAssertTrue(wait.settle(), "a window an older version saved")
    }

    func testTabsAfterAnotherValueSettleItSooner() {
        let wait = makeWait()
        wait.start(restoration: WindowRestoration())
        wait.valueArrived(hasTabs: false)
        wait.valueArrived(hasTabs: true)
        XCTAssertEqual(
            delays, [SavedTabsWait.limit, SavedTabsWait.withoutTabs, SavedTabsWait.settleDelay])
        fire(SavedTabsWait.settleDelay)
        XCTAssertTrue(wait.settle())
        fire(SavedTabsWait.withoutTabs)
        XCTAssertFalse(wait.settle())
    }

    func testWhatASettledWindowDoes() {
        let target = WindowTarget.file(URL(fileURLWithPath: "/nb/a.ipynb"))
        var restores = 0
        func settled(reopens: Bool, arrived: WindowTarget?, restored: Bool) -> SettledWindow {
            SettledWindow.after(reopens: reopens, arrived: arrived) {
                restores += 1
                return restored
            }
        }
        XCTAssertEqual(settled(reopens: false, arrived: target, restored: true), .startFolder)
        XCTAssertEqual(restores, 0, "with the setting off, late state isn't restored")
        XCTAssertEqual(settled(reopens: true, arrived: target, restored: true), .restored)
        XCTAssertEqual(settled(reopens: true, arrived: target, restored: false), .showArrived(target))
        XCTAssertEqual(settled(reopens: true, arrived: nil, restored: false), .asItIs)
        XCTAssertEqual(restores, 3)
    }

    func testWithoutAValueItEndsAfterRestoringFinishes() {
        let restoration = WindowRestoration()
        let wait = makeWait()
        wait.start(restoration: restoration)
        XCTAssertEqual(delays, [SavedTabsWait.limit])
        restoration.finish()
        restoration.finish()
        XCTAssertEqual(delays, [SavedTabsWait.limit, SavedTabsWait.afterRestoring])
        fire(SavedTabsWait.afterRestoring)
        XCTAssertTrue(wait.settle())
    }

    func testAfterRestoringFinishedTheShortTimerStartsAtOnce() {
        let restoration = WindowRestoration()
        restoration.finish()
        makeWait().start(restoration: restoration)
        XCTAssertEqual(delays, [SavedTabsWait.limit, SavedTabsWait.afterRestoring])
    }

    func testItEndsAtTheLimitWhenRestoringNeverFinishes() {
        let wait = makeWait()
        wait.start(restoration: WindowRestoration())
        fire(SavedTabsWait.limit)
        XCTAssertTrue(wait.settle())
    }

    func testAWindowThatGoesAwayRestoresAndWritesNothing() {
        let wait = makeWait()
        wait.start(restoration: WindowRestoration())
        wait.cancel()
        fire(SavedTabsWait.limit)
        XCTAssertFalse(wait.settle())
        XCTAssertTrue(wait.isHolding)
    }

    func testRestoringFinishesWhenAppKitSaysSo() {
        let center = NotificationCenter()
        let restoration = WindowRestoration()
        restoration.observe(center)
        XCTAssertFalse(restoration.isFinished)
        center.post(name: NSApplication.didFinishRestoringWindowsNotification, object: nil)
        XCTAssertTrue(restoration.isFinished)
    }
}
#endif
