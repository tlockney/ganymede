#if os(macOS)
import XCTest

/// Only a build with a feed and a key updates itself (#411, #966).
final class UpdateFeedTests: XCTestCase {
    private let feed = "https://github.com/tlockney/ganymede-ui/releases/latest/download/appcast.xml"
    private let mainFeed = "https://github.com/tlockney/ganymede-ui/releases/download/main-build/appcast.xml"

    func testReleaseBuildHasAFeed() {
        let url = UpdateFeed.url(in: ["SUFeedURL": feed, "SUPublicEDKey": "abc="])
        XCTAssertEqual(url?.absoluteString, feed)
    }

    func testOtherBuildsHaveNone() {
        // project.yml leaves both empty outside release-app.sh.
        XCTAssertNil(UpdateFeed.url(in: ["SUFeedURL": "", "SUPublicEDKey": ""]))
        XCTAssertNil(UpdateFeed.url(in: [:]))
        XCTAssertNil(UpdateFeed.url(in: ["SUFeedURL": feed]))
        XCTAssertNil(UpdateFeed.url(in: ["SUFeedURL": feed, "SUPublicEDKey": "  "]))
        XCTAssertNil(UpdateFeed.url(in: ["SUPublicEDKey": "abc="]))
    }

    func testFeedMustBeHTTPS() {
        let plain = "http://github.com/tlockney/ganymede-ui/releases/latest/download/appcast.xml"
        XCTAssertNil(UpdateFeed.url(in: ["SUFeedURL": plain, "SUPublicEDKey": "abc="]))
        XCTAssertNil(UpdateFeed.url(in: ["SUFeedURL": "$(SPARKLE_FEED_URL)", "SUPublicEDKey": "abc="]))
    }

    func testBleedingEdgeFeedRequiresHTTPSAndKey() {
        let info: [String: Any] = [
            "SUFeedURL": feed,
            "GanymedeMainFeedURL": mainFeed,
            "SUPublicEDKey": "abc=",
        ]
        XCTAssertTrue(UpdateFeed.supportsBleedingEdge(in: info))
        XCTAssertEqual(UpdateFeed.url(in: info, channel: .bleedingEdge)?.absoluteString, mainFeed)
        XCTAssertEqual(UpdateFeed.feedURL(in: info, channel: .bleedingEdge)?.absoluteString, mainFeed)
        XCTAssertEqual(UpdateFeed.feedURL(in: info, channel: .releases)?.absoluteString, feed)

        XCTAssertNil(UpdateFeed.url(in: ["GanymedeMainFeedURL": mainFeed], channel: .bleedingEdge))
        XCTAssertNil(UpdateFeed.url(
            in: ["GanymedeMainFeedURL": "http://example.com/appcast.xml", "SUPublicEDKey": "abc="],
            channel: .bleedingEdge
        ))
        XCTAssertNil(UpdateFeed.url(
            in: ["GanymedeMainFeedURL": "$(SPARKLE_MAIN_FEED_URL)", "SUPublicEDKey": "abc="],
            channel: .bleedingEdge
        ))
    }

    func testFeedURLFallsBackToReleasesWhenMainFeedMissing() {
        let info: [String: Any] = ["SUFeedURL": feed, "SUPublicEDKey": "abc="]
        XCTAssertFalse(UpdateFeed.supportsBleedingEdge(in: info))
        XCTAssertEqual(UpdateFeed.feedURL(in: info, channel: .bleedingEdge)?.absoluteString, feed)
    }

    func testUpdateChannelDefaultsToReleasesAndPersists() throws {
        let suite = "UpdateFeedTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        XCTAssertEqual(UpdateChannel.load(from: defaults), .releases)

        UpdateChannel.bleedingEdge.save(to: defaults)
        XCTAssertEqual(UpdateChannel.load(from: defaults), .bleedingEdge)

        UpdateChannel.releases.save(to: defaults)
        XCTAssertEqual(UpdateChannel.load(from: defaults), .releases)

        defaults.set("unknown-channel", forKey: UpdateChannel.defaultsKey)
        XCTAssertEqual(UpdateChannel.load(from: defaults), .releases)
    }

    func testUpdateVersionDisplayIncludesBuildOnMainBuilds() {
        XCTAssertEqual(
            UpdateVersion.display(in: ["CFBundleShortVersionString": "0.17.0", "CFBundleVersion": "45"]),
            "0.17.0"
        )
        XCTAssertEqual(
            UpdateVersion.display(in: ["CFBundleShortVersionString": "0.17.0", "CFBundleVersion": "45.123"]),
            "0.17.0 (45.123)"
        )
        XCTAssertEqual(UpdateVersion.display(in: [:]), "?")
    }
}
#endif
