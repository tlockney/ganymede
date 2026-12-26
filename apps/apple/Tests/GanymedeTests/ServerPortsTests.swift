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

    private func candidates(replacing current: Int? = nil) -> [Int] {
        ServerPorts.candidates(in: defaults, replacing: current)
    }

    func testCandidatesAreTheUsualPortThenTheFallbackThenAny() {
        XCTAssertEqual(candidates(), [0])
        save(usual: 5001)
        XCTAssertEqual(candidates(), [5001, 0])
        save(fallback: 5002)
        XCTAssertEqual(candidates(), [5001, 5002, 0])
    }

    func testCandidatesSkipInvalidAndRepeatedPorts() {
        save(usual: -1, fallback: 70000)
        XCTAssertEqual(candidates(), [0])
        save(usual: 65536, fallback: 65535)
        XCTAssertEqual(candidates(), [65535, 0])
        save(usual: 5001, fallback: 5001)
        XCTAssertEqual(candidates(), [5001, 0])
    }

    func testTheFirstPortListenedOnBecomesTheUsualOne() {
        ServerPorts.record(5001, in: defaults)
        XCTAssertEqual(candidates(), [5001, 0])
    }

    /// One launch with the port taken must not move the app's origin for good.
    func testAnotherPortLeavesTheUsualOneSaved() {
        ServerPorts.record(5001, in: defaults)
        ServerPorts.record(5002, in: defaults)
        XCTAssertEqual(candidates(), [5001, 5002, 0])
        ServerPorts.record(5001, in: defaults)
        XCTAssertEqual(candidates(), [5001, 5002, 0])
        ServerPorts.record(5003, in: defaults)
        XCTAssertEqual(candidates(), [5001, 5003, 0])
    }

    func testAnInvalidBoundPortSavesNothing() {
        ServerPorts.record(0, in: defaults)
        ServerPorts.record(70000, in: defaults)
        XCTAssertNil(defaults.object(forKey: "serverPort"))
        XCTAssertNil(defaults.object(forKey: "serverFallbackPort"))
    }

    /// The open windows' pages stay on their origin through a restart.
    func testARestartAsksForTheReplacedServersPortFirst() {
        save(usual: 5001, fallback: 5002)
        XCTAssertEqual(candidates(replacing: 5003), [5003, 5001, 5002, 0])
        XCTAssertEqual(candidates(replacing: 5002), [5002, 5001, 0])
        XCTAssertEqual(candidates(replacing: 0), [5001, 5002, 0])
        XCTAssertEqual(candidates(replacing: nil), [5001, 5002, 0])
    }

    func testARestartOnTheFallbackStaysThereThoughTheUsualPortIsFree() throws {
        save(usual: 5001, fallback: 5002)
        let bound = try ServerPorts.open(onFirstOf: candidates(replacing: 5002)) { $0 }
        XCTAssertEqual(bound, 5002)
        ServerPorts.record(bound, in: defaults)
        XCTAssertEqual(candidates(), [5001, 5002, 0])
    }

    func testAFirstLaunchAsksForAnyPort() throws {
        var asked: [Int] = []
        let bound = try ServerPorts.open(onFirstOf: candidates()) { port -> Int in
            asked.append(port)
            return 5001
        }
        XCTAssertEqual(bound, 5001)
        XCTAssertEqual(asked, [0])
    }

    private struct Refused: Error, Equatable { let port: Int }

    func testEachPortIsTriedInTurnAndTheLastErrorIsThrown() {
        var asked: [Int] = []
        XCTAssertThrowsError(
            try ServerPorts.open(onFirstOf: [5001, 5002, 0]) { port -> Int in
                asked.append(port)
                throw Refused(port: port)
            }
        ) { XCTAssertEqual($0 as? Refused, Refused(port: 0)) }
        XCTAssertEqual(asked, [5001, 5002, 0])
    }
}
