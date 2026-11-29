#if os(macOS)
import Sparkle
import XCTest

/// Tests for `AppUpdater`'s Sparkle delegate wiring and channel switching (#966).
@MainActor
final class AppUpdaterTests: XCTestCase {
    private let releaseFeed = "https://github.com/tlockney/ganymede-ui/releases/latest/download/appcast.xml"
    private let mainFeed = "https://github.com/tlockney/ganymede-ui/releases/download/main-build/appcast.xml"

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suiteName = "AppUpdaterTests.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDown() {
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        defaults = nil
        suiteName = nil
    }

    private func bothFeedsInfo() -> [String: Any] {
        [
            "SUFeedURL": releaseFeed,
            "GanymedeMainFeedURL": mainFeed,
            "SUPublicEDKey": "abc=",
        ]
    }

    /// The real `SPUStandardUpdaterController` calls `AppUpdater`'s
    /// `SPUUpdaterDelegate.feedURLString(for:)` and switches URLs when the
    /// channel changes. Fails if `updaterDelegate: self` is dropped or if
    /// `feedURLString(for:)` ignores `channel`.
    func testStandardControllerQueriesAppUpdaterDelegateForActiveFeed() {
        let updater = AppUpdater(infoProvider: bothFeedsInfo, defaults: defaults)
        let standard = updater.makeStandardController(startingUpdater: false)

        XCTAssertEqual(standard.updater.feedURL?.absoluteString, releaseFeed)

        updater.setChannel(.bleedingEdge)
        XCTAssertEqual(standard.updater.feedURL?.absoluteString, mainFeed)

        updater.setChannel(.releases)
        XCTAssertEqual(standard.updater.feedURL?.absoluteString, releaseFeed)
    }

    func testSetChannelPersistsAndResetsUpdateCycleWhenIdle() {
        var backends: [FakeUpdaterBackend] = []
        let updater = AppUpdater(
            infoProvider: bothFeedsInfo,
            defaults: defaults,
            makeController: { _ in
                let backend = FakeUpdaterBackend(checksAutomatically: true)
                backends.append(backend)
                return backend
            }
        )

        updater.start()
        XCTAssertTrue(updater.isEnabled)
        XCTAssertTrue(updater.supportsBleedingEdge)
        XCTAssertEqual(updater.channel, .releases)
        XCTAssertEqual(backends.count, 1)

        // Idle: keep the existing controller so Sparkle's resetUpdateCycle sees
        // the feed URL changed and checks immediately after a short delay.
        updater.setChannel(.bleedingEdge)
        XCTAssertEqual(updater.channel, .bleedingEdge)
        XCTAssertEqual(UpdateChannel.load(from: defaults), .bleedingEdge)
        XCTAssertEqual(backends.count, 1)
        XCTAssertEqual(backends[0].resetUpdateCycleCount, 1)
        XCTAssertEqual(backends[0].backgroundCheckCount, 0)
    }

    func testSetChannelDropsPendingToolbarUpdateAndStartsFreshController() {
        for downloaded in [false, true] {
            var backends: [FakeUpdaterBackend] = []
            let localDefaults = UserDefaults(suiteName: "\(suiteName!).\(downloaded)")!
            defer { localDefaults.removePersistentDomain(forName: "\(suiteName!).\(downloaded)") }

            let updater = AppUpdater(
                infoProvider: bothFeedsInfo,
                defaults: localDefaults,
                makeController: { _ in
                    let backend = FakeUpdaterBackend(checksAutomatically: true)
                    backends.append(backend)
                    return backend
                }
            )
            updater.start()
            updater.setChannel(.bleedingEdge)
            XCTAssertEqual(backends.count, 1)

            // Simulate a toolbar update (downloaded or not) from Bleeding edge.
            backends[0].sessionInProgress = true
            updater.setAvailableForTesting(.init(version: "0.17.1 (main, abc1234)", downloaded: downloaded))

            updater.setChannel(.releases)

            XCTAssertNil(updater.available)
            XCTAssertEqual(backends.count, 2)
            XCTAssertEqual(backends[1].backgroundCheckCount, 1)
            XCTAssertEqual(UpdateChannel.load(from: localDefaults), .releases)
        }
    }

    func testSetChannelKeepsActiveSessionWhenNoToolbarUpdate() {
        var backends: [FakeUpdaterBackend] = []
        let updater = AppUpdater(
            infoProvider: bothFeedsInfo,
            defaults: defaults,
            makeController: { _ in
                let backend = FakeUpdaterBackend(checksAutomatically: true)
                backends.append(backend)
                return backend
            }
        )
        updater.start()
        backends[0].sessionInProgress = true

        updater.setChannel(.bleedingEdge)

        XCTAssertEqual(backends.count, 1)
        XCTAssertEqual(backends[0].resetUpdateCycleCount, 1)
    }
}

@MainActor
private final class FakeUpdaterBackend: UpdaterBackend {
    var canCheckForUpdates = true
    var automaticallyChecksForUpdates: Bool
    var automaticallyDownloadsUpdates = false
    var sessionInProgress = false
    private(set) var checkForUpdatesCount = 0
    private(set) var backgroundCheckCount = 0
    private(set) var resetUpdateCycleCount = 0

    init(checksAutomatically: Bool = true) {
        self.automaticallyChecksForUpdates = checksAutomatically
    }

    func checkForUpdates() { checkForUpdatesCount += 1 }
    func checkForUpdatesInBackground() { backgroundCheckCount += 1 }
    func resetUpdateCycleAfterShortDelay() { resetUpdateCycleCount += 1 }

    func observeState(
        onCanCheck: @escaping @MainActor (Bool) -> Void,
        onChecksAutomatically: @escaping @MainActor (Bool) -> Void,
        onDownloadsAutomatically: @escaping @MainActor (Bool) -> Void
    ) -> [NSKeyValueObservation] {
        onCanCheck(canCheckForUpdates)
        onChecksAutomatically(automaticallyChecksForUpdates)
        onDownloadsAutomatically(automaticallyDownloadsUpdates)
        return []
    }
}
#endif
