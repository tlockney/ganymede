#if os(macOS)
import Foundation
import XCTest

/// The background server's launchd job and the rule that says its process
/// predates the installed app (#1424).
final class BackgroundServerJobTests: XCTestCase {
    // MARK: launchctl print

    /// A bundled (`SMAppService`) job: launchd names the program by its
    /// bundle-relative identifier and has no `program =` line.
    private let printed = """
    gui/501/com.ganymede-server.Ganymede.server = {
    \tactive count = 1
    \tpath = /Users/me/Library/Application Support/com.apple.backgroundtaskmanagementagent/x.plist
    \ttype = Program
    \tstate = running

    \tprogram identifier = Contents/Helpers/ganymede (mode: 2)
    \targuments = {
    \t\t/Applications/Ganymede.app/Contents/Helpers/ganymede
    \t\tserve
    \t}

    \tproperties = keepalive | runatload
    \tpid = 123
    \timmediate reason = inefficient
    \tendpoints = {
    \t\t"com.ganymede-server.Ganymede.server" = {
    \t\t\tpid = 999
    \t\t}
    \t}
    }
    """

    func testTheJobsOwnPIDIsFoundWithoutAProgramLine() {
        XCTAssertFalse(printed.contains("\tprogram = "))
        XCTAssertEqual(LaunchctlPrint.pid(from: printed), 123)
    }

    func testTheJobsOwnPIDIsFoundWithAProgramLineToo() {
        XCTAssertEqual(
            LaunchctlPrint.pid(from: "\tprogram = /Applications/Ganymede.app/Contents/Helpers/ganymede\n\tpid = 77\n"),
            77)
    }

    func testNestedKeysAfterTheJobsOwnDoNotWin() {
        XCTAssertEqual(LaunchctlPrint.pid(from: "\tpid = 77\n\t\t\tpid = 5\n"), 77)
    }

    func testALoadedJobThatIsNotRunningHasNoPID() {
        let output = """
        gui/501/com.ganymede-server.Ganymede.server = {
        \tstate = waiting
        \tlast exit code = 0
        }
        """
        XCTAssertNil(LaunchctlPrint.pid(from: output))
    }

    func testAMissingJobHasNoPID() {
        XCTAssertNil(LaunchctlPrint.pid(
            from: "Could not find service \"com.ganymede-server.Ganymede.server\" in domain for user gui: 501\n"))
        XCTAssertNil(LaunchctlPrint.pid(from: ""))
    }

    func testPIDZeroAndNonNumbersAreIgnored() {
        XCTAssertNil(LaunchctlPrint.pid(from: "\tpid = 0\n"))
        XCTAssertNil(LaunchctlPrint.pid(from: "\tpid = \n\tpid = abc\n"))
        XCTAssertNil(LaunchctlPrint.pid(from: "\tpid = 99999999999\n"))
        XCTAssertEqual(LaunchctlPrint.pid(from: "\tpid = -4\n\tpid = 8\n"), 8)
        // Other keys that end in "pid" are not the job's pid.
        XCTAssertNil(LaunchctlPrint.pid(from: "\tspawn pid = 8\n\tparent pid = 9\n"))
    }

    // MARK: Staleness

    private func candidate(
        pid: Int32 = 100, version: String = "0.20.0"
    ) -> BackgroundServerStaleCandidate {
        BackgroundServerStaleCandidate(
            pid: pid, url: URL(string: "http://127.0.0.1:62026/")!, token: "tok",
            root: URL(fileURLWithPath: "/Users/me", isDirectory: true), version: version)
    }

    private let helperPath = "/Applications/Ganymede.app/Contents/Helpers/ganymede"
    private let movedAside = "/private/var/folders/x/T/Ganymede.app/Contents/Helpers/ganymede"

    /// By default a process of version 0.20.0 launched from this app's helper,
    /// whose binary the update moved aside, and a bundled 0.21.0.
    private func evaluate(
        jobPID: Int32? = 100,
        hasTeam: Bool = true,
        helper: String? = "/Applications/Ganymede.app/Contents/Helpers/ganymede",
        candidates: [BackgroundServerStaleCandidate]? = nil,
        bundled: String? = "0.21.0",
        launched: String? = "/Applications/Ganymede.app/Contents/Helpers/ganymede",
        live: String? = "/private/var/folders/x/T/Ganymede.app/Contents/Helpers/ganymede"
    ) -> StaleBackgroundServer? {
        BackgroundServerStaleness.evaluate(
            jobPID: jobPID, candidates: candidates ?? [candidate()], bundledVersion: bundled,
            helperPath: helper, hasTeam: hasTeam, launchedPath: launched, livePath: live)
    }

    func testAJobLaunchedFromAnotherPathIsNeverStale() {
        XCTAssertNotNil(evaluate())
        // Another copy of the app, a debug build, a Homebrew install.
        XCTAssertNil(evaluate(launched: "/Applications/Other.app/Contents/Helpers/ganymede"))
        XCTAssertNil(evaluate(launched: "/opt/homebrew/bin/ganymede"))
        XCTAssertNil(evaluate(launched: nil))
        // Whatever it runs now, and whatever its version.
        XCTAssertNil(evaluate(launched: "/opt/homebrew/bin/ganymede", live: nil))
    }

    func testAnAppWithoutATeamIdentifierOrAHelperNeverActs() {
        XCTAssertNil(evaluate(hasTeam: false))
        XCTAssertNil(evaluate(hasTeam: false, live: nil))
        XCTAssertNil(evaluate(helper: nil, launched: nil))
        XCTAssertNil(evaluate(helper: "", launched: ""))
    }

    func testNoJobPIDIsNeverStale() {
        XCTAssertNil(evaluate(jobPID: nil))
    }

    func testAJobPIDWithoutACandidateIsNeverStale() {
        XCTAssertNil(evaluate(jobPID: 200))
        XCTAssertNil(evaluate(candidates: []))
        // Another server of the old version is not the job's.
        XCTAssertNil(evaluate(candidates: [candidate(pid: 101)]))
    }

    func testAnotherVersionThanTheBundledToolsIsStale() {
        let stale = evaluate(live: helperPath)
        XCTAssertEqual(stale?.reason, .versionChanged)
        XCTAssertEqual(stale?.pid, 100)
        XCTAssertEqual(stale?.runningVersion, "0.20.0")
        XCTAssertEqual(stale?.bundledVersion, "0.21.0")
        XCTAssertEqual(stale?.token, "tok")
        XCTAssertEqual(stale?.restartTitle, "Restart to Update (v0.20.0 → v0.21.0)")
    }

    func testTheVersionsAreComparedTrimmed() {
        XCTAssertNil(evaluate(bundled: " 0.20.0\n", live: helperPath))
    }

    func testTheSameVersionIsStaleWhenTheLiveFileIsGone() {
        let stale = evaluate(bundled: "0.20.0", live: nil)
        XCTAssertEqual(stale?.reason, .helperReplaced)
        XCTAssertEqual(stale?.runningVersion, "0.20.0")
        XCTAssertEqual(stale?.restartTitle, "Restart to Update")
    }

    func testTheSameVersionIsStaleWhenTheLiveFileIsElsewhere() {
        let stale = evaluate(bundled: "0.20.0", live: movedAside)
        XCTAssertEqual(stale?.reason, .helperReplaced)
    }

    func testTheSameVersionIsCurrentWhenTheProcessRunsTheFileAtTheHelperPath() {
        XCTAssertNil(evaluate(bundled: "0.20.0", live: helperPath))
    }

    func testAnUnknownBundledVersionNeverMakesAServerStaleByItself() {
        XCTAssertNil(evaluate(bundled: nil, live: helperPath))
        XCTAssertNil(evaluate(bundled: "", live: helperPath))
        // The live path still counts.
        let stale = evaluate(bundled: nil, live: nil)
        XCTAssertEqual(stale?.reason, .helperReplaced)
        XCTAssertNil(stale?.bundledVersion)
    }

    func testAVersionChangeWinsOverAReplacedFile() {
        XCTAssertEqual(evaluate(live: nil)?.reason, .versionChanged)
    }
}
#endif
