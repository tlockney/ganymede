import XCTest

/// Builds that aren't releases report to Sentry apart from them (#539,
/// #1287).
final class CrashEnvironmentTests: XCTestCase {
    func testReleaseBuildIsProduction() {
        XCTAssertEqual(CrashEnvironment.name(build: "24", iOS: false), "production")
        XCTAssertEqual(CrashEnvironment.name(build: "24", iOS: true), "production")
    }

    func testDottedMacBuildIsMain() {
        XCTAssertEqual(CrashEnvironment.name(build: "24.7", iOS: false), "main")
    }

    func testDottedIOSBuildIsTestFlight() {
        XCTAssertEqual(CrashEnvironment.name(build: "24.7", iOS: true), "testflight")
        XCTAssertEqual(CrashEnvironment.name(build: "24.7.2", iOS: true), "testflight")
    }
}
