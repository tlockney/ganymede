import Foundation
import XCTest

final class ServerPortsTests: XCTestCase {
    private var suite = ""
    private var defaults: UserDefaults!

    override func setUpWithError() throws {
        suite = "ServerPortsTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    }

    override func tearDown() {
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func save(usual: Int? = nil, fallback: Int? = nil) {
        if let usual { defaults.set(usual, forKey: "serverPort") }
        if let fallback { defaults.set(fallback, forKey: "serverFallbackPort") }
    }

    func testCandidatesAreTheUsualPortThenTheFallbackThenAny() {
        XCTAssertEqual(ServerPorts.candidates(in: defaults), [0])
        save(usual: 5001)
        XCTAssertEqual(ServerPorts.candidates(in: defaults), [5001, 0])
        save(fallback: 5002)
        XCTAssertEqual(ServerPorts.candidates(in: defaults), [5001, 5002, 0])
    }

    func testCandidatesSkipInvalidAndRepeatedPorts() {
        save(usual: -1, fallback: 70000)
        XCTAssertEqual(ServerPorts.candidates(in: defaults), [0])
        save(usual: 65536, fallback: 65535)
        XCTAssertEqual(ServerPorts.candidates(in: defaults), [65535, 0])
        save(usual: 5001, fallback: 5001)
        XCTAssertEqual(ServerPorts.candidates(in: defaults), [5001, 0])
    }

    func testTheFirstPortListenedOnBecomesTheUsualOne() {
        ServerPorts.record(5001, in: defaults)
        XCTAssertEqual(ServerPorts.candidates(in: defaults), [5001, 0])
    }

    /// One launch with the port taken must not move the app's origin for good.
    func testAnotherPortLeavesTheUsualOneSaved() {
        ServerPorts.record(5001, in: defaults)
        ServerPorts.record(5002, in: defaults)
        XCTAssertEqual(ServerPorts.candidates(in: defaults), [5001, 5002, 0])
        ServerPorts.record(5001, in: defaults)
        XCTAssertEqual(ServerPorts.candidates(in: defaults), [5001, 5002, 0])
        ServerPorts.record(5003, in: defaults)
        XCTAssertEqual(ServerPorts.candidates(in: defaults), [5001, 5003, 0])
    }

    func testAnInvalidBoundPortSavesNothing() {
        ServerPorts.record(0, in: defaults)
        ServerPorts.record(70000, in: defaults)
        XCTAssertNil(defaults.object(forKey: "serverPort"))
        XCTAssertNil(defaults.object(forKey: "serverFallbackPort"))
    }
}
