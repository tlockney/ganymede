#if os(macOS)
import XCTest

/// The lifecycle of this Mac's checks (#883), with the world they ask
/// faked: one check out at a time, the check asked for while one is out,
/// the check that began before the trust was dropped, and the watches that
/// end a remote's trust with the process that earned it.
final class ThisMacChecksTests: XCTestCase {
    private let pid: Int32 = 4242

    private func server(
        port: Int = 8888, token: String = "a-token", root: String = "/Users/me/work", pid: Int32? = nil
    ) -> ThisMacServer {
        ThisMacServer(
            pid: pid ?? self.pid, url: URL(string: "http://127.0.0.1:\(port)/")!, token: token,
            root: URL(fileURLWithPath: root, isDirectory: true), version: "0.17.0")
    }

    private func remote(port: Int = 8888) -> Remote {
        Remote(name: "here", serverURL: "http://127.0.0.1:\(port)")
    }

    /// The checks, matched against `remotes` as the app matches them: each
    /// remote with the server it names, on its address and with its token.
    @MainActor
    private func checks(_ world: FakeWorld, remotes: [Remote], token: String = "a-token") -> ThisMacChecks {
        let checks = ThisMacChecks(world: world)
        checks.remotes = { remotes }
        checks.token = { _ in token }
        return checks
    }

    /// What a check asks, answered by the test: the servers it finds, the
    /// info files' dates, and whether a check is held before it answers so
    /// a test can ask for another.
    @MainActor
    private final class FakeWorld: ThisMacCheckWorld {
        /// What a check finds, read when it answers. When `scanResult` is set
        /// it is returned directly; otherwise `now` is wrapped as verified
        /// servers.
        var now: [ThisMacServer] = []
        /// Verified bundled helpers with a version mismatch (#912).
        var mismatched: [ThisMacServer] = []
        /// Whether the background server LaunchAgent is enabled (#912).
        var isBackgroundServerEnabled = false
        /// The background server's stale process, as launchd names it (#1424),
        /// and how many times a check asked.
        var stale: StaleBackgroundServerCheck = .notStale(jobPID: nil)
        var staleAsked = 0
        /// What a check that wants the kernel providers is answered instead
        /// of `stale`, as for a server with no provider socket
        /// (ganymede#1302), and what each check asked.
        var providersOff: StaleBackgroundServerCheck?
        var staleWants: [Bool] = []
        var staleHeld = false
        var staleGates: [CheckedContinuation<Void, Never>] = []
        /// Explicit scan result override for failure-notice tests (#887).
        var scanResult: ThisMacScanResult?
        /// The runtime directory's `jpserver-*.json` files and their dates.
        var dates: [String: Date] = [:]
        /// How many checks asked for the servers, how many a window asked
        /// for here and now, and how many process watches were cancelled.
        var asked = 0
        var askedNow = 0
        var cancelled = 0
        /// Whether a check waits before it answers, and the gates the held
        /// checks wait on.
        var held = false
        var gates: [CheckedContinuation<Void, Never>] = []
        /// Each verified pid's exit, as the app would be told of it.
        var exits: [(pid: Int32, exit: @MainActor () -> Void)] = []
        /// The runtime directory's watch, if one was taken.
        var directoryChange: (@MainActor () -> Void)?
        var directoryWatches = 0
        var debounce: Duration = .zero

        func scan() async -> ThisMacScanResult {
            asked += 1
            if held { await withCheckedContinuation { gates.append($0) } }
            return scanResult ?? ThisMacScanResult(verified: now, mismatched: mismatched)
        }

        func scanNow() -> ThisMacScanResult {
            askedNow += 1
            return scanResult ?? ThisMacScanResult(verified: now, mismatched: mismatched)
        }

        func staleBackgroundServer(wantsKernelProviders: Bool) async -> StaleBackgroundServerCheck {
            staleAsked += 1
            staleWants.append(wantsKernelProviders)
            if staleHeld { await withCheckedContinuation { staleGates.append($0) } }
            if wantsKernelProviders, let providersOff { return providersOff }
            return stale
        }

        func watch(pid: Int32, exit: @escaping @MainActor @Sendable () -> Void) -> any ThisMacWatch {
            exits.append((pid, { exit() }))
            return Watch { [weak self] in self?.cancelled += 1 }
        }

        func watchRuntimeDirectory(
            _ change: @escaping @MainActor @Sendable () -> Void
        ) -> (any ThisMacWatch)? {
            directoryWatches += 1
            directoryChange = { change() }
            return Watch { [weak self] in self?.cancelled += 1 }
        }

        func infoFileDates() -> [String: Date] { dates }

        /// Lets every held check answer.
        func release() {
            held = false
            let waiting = gates
            gates = []
            for gate in waiting { gate.resume() }
        }

        /// Tells the app a write was made in the runtime directory.
        func changed() { directoryChange?() }

        /// Ends the verified server's process.
        func exit(_ pid: Int32) {
            for watch in exits where watch.pid == pid { watch.exit() }
        }
    }

    /// A watch the fake world hands out, which counts its cancellation.
    @MainActor
    private final class Watch: ThisMacWatch {
        private let onCancel: @MainActor () -> Void

        init(_ onCancel: @escaping @MainActor () -> Void) { self.onCancel = onCancel }

        func cancel() { onCancel() }
    }

    /// Polls `check` until it is true: a check runs in a task of its own.
    @MainActor
    private func eventually(_ what: String, _ check: () -> Bool) async {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if check() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("timed out waiting for \(what)")
    }

    // MARK: one check at a time

    /// One check is out at a time, and one asked for while it is out runs
    /// once more when it ends — not once for each asking (#883).
    @MainActor
    func testOneCheckIsOutAtATimeAndTheCheckAskedForDuringItRunsAfter() async throws {
        let world = FakeWorld()
        world.now = [server()]
        let here = remote()
        let checks = checks(world, remotes: [here])
        world.held = true
        checks.refresh()
        try await eventually("the check to reach the world") { world.gates.count == 1 }
        // Asked for again and again while it is out: one more runs, once.
        checks.refresh()
        checks.refresh()
        checks.refresh()
        XCTAssertEqual(world.asked, 1)
        XCTAssertTrue(checks.servers.isEmpty)
        world.release()
        await checks.waitForChecks()
        XCTAssertEqual(world.asked, 2)
        XCTAssertEqual(checks.servers.ids, [here.id.uuidString])
        XCTAssertEqual(world.askedNow, 0)
    }

    /// A check that began before the trust was dropped names mounts that are
    /// gone: its answer applies nothing (#883).
    @MainActor
    func testACheckThatBeganBeforeTheTrustWasDroppedAppliesNothing() async throws {
        let world = FakeWorld()
        world.now = [server()]
        let here = remote()
        let checks = checks(world, remotes: [here])
        world.held = true
        checks.refresh()
        try await eventually("the check to reach the world") { world.gates.count == 1 }
        // The app's server stopped while that check was out.
        checks.stopTrust()
        world.release()
        await checks.waitForChecks()
        XCTAssertTrue(checks.servers.isEmpty)
        // And the next check, after the drop, does apply.
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(checks.servers.ids, [here.id.uuidString])
    }

    // MARK: the trust

    /// The trust goes with the server it was verified for: nothing mounted,
    /// nothing of this Mac's own (#883). `AppModel.stopServer`,
    /// `stopForQuit`, a restart's `start()` and `syncMachines`' no-server
    /// path all call this.
    @MainActor
    func testTheTrustGoesWithTheServerItWasVerifiedFor() async {
        let world = FakeWorld()
        world.now = [server()]
        let here = remote()
        let checks = checks(world, remotes: [here])
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(checks.servers.ids, [here.id.uuidString])
        XCTAssertEqual(world.exits.map(\.pid), [pid])
        let generation = checks.generation
        checks.stopTrust()
        XCTAssertTrue(checks.servers.isEmpty)
        // Its process and the runtime directory aren't watched any more, and
        // what a check that is out finds belongs to the server that stopped.
        XCTAssertEqual(world.cancelled, 2)
        XCTAssertGreaterThan(checks.generation, generation)
        // Trust comes again from a check, not from the watches that ended.
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(checks.servers.ids, [here.id.uuidString])
    }

    /// The verified server's process ended: its remote is a machine again at
    /// once, and the runtime directory is read again for a server that took
    /// its place (#883).
    @MainActor
    func testAProcessExitEndsItsRemotesTrustAndAsksAgain() async {
        let world = FakeWorld()
        world.now = [server()]
        let here = remote()
        let checks = checks(world, remotes: [here])
        checks.refresh()
        await checks.waitForChecks()
        let asked = world.asked
        // The server is gone, and then its process ends.
        world.now = []
        world.exit(pid)
        XCTAssertTrue(checks.servers.isEmpty)
        await eventually("the next check") { world.asked > asked }
        await checks.waitForChecks()
        XCTAssertTrue(checks.servers.isEmpty)
        // An exit reported for a pid the server no longer has ends nothing:
        // a server that took its place keeps its trust.
        world.now = [server(pid: 5252)]
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(checks.servers.ids, [here.id.uuidString])
        checks.processExited(id: here.id.uuidString, pid: pid)
        XCTAssertEqual(checks.servers.ids, [here.id.uuidString])
    }

    /// Editing a trusted remote — another address or token, which is another
    /// server the app would send its token to — drops its trust before its
    /// mount is made again (#883).
    @MainActor
    func testForgettingOneRemoteLeavesTheOthersTrusted() async {
        let world = FakeWorld()
        let here = remote()
        let mini = remote(port: 9999)
        world.now = [server(), server(port: 9999, token: "b-token", pid: 4343)]
        let checks = ThisMacChecks(world: world)
        checks.remotes = { [here, mini] }
        checks.token = { $0 == here.id ? "a-token" : "b-token" }
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(checks.servers.ids, [here.id.uuidString, mini.id.uuidString])
        // The remote saved again with another token: its server isn't the
        // one that was verified.
        checks.forget(here.id.uuidString)
        XCTAssertEqual(checks.servers.ids, [mini.id.uuidString])
        XCTAssertNil(checks.servers.root(for: .thisMac(here.id.uuidString)))
        // The edit is applied by the next check, which drops it for good.
        world.now = [server(), server(port: 9999, token: "b-token", pid: 4343)]
        checks.token = { $0 == here.id ? "another" : "b-token" }
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(checks.servers.ids, [mini.id.uuidString])
    }

    // MARK: a window's check

    /// A check made here and now, before a window's first load, applies at
    /// once and drops the check that is out: that one names mounts from
    /// before the window asked (#883).
    @MainActor
    func testACheckMadeHereAndNowAppliesAtOnceAndDropsTheOneThatIsOut() async throws {
        let world = FakeWorld()
        let here = remote()
        let checks = checks(world, remotes: [here])
        world.held = true
        checks.refresh()
        try await eventually("the check to reach the world") { world.gates.count == 1 }
        world.now = [server()]
        checks.checkNow()
        XCTAssertEqual(world.askedNow, 1)
        // What it found applies before the page is loaded, without waiting
        // for the check that is out.
        XCTAssertEqual(checks.servers.ids, [here.id.uuidString])
        // The mounts changed while that check was out: its answer is older
        // than the one that was applied, and applies nothing.
        world.now = []
        world.release()
        await checks.waitForChecks()
        XCTAssertEqual(checks.servers.ids, [here.id.uuidString])
    }

    /// A check asked for while the dropped one was out still runs once it
    /// ends (#883): the window's check drops what the old one found, not
    /// the asking that came after it.
    @MainActor
    func testTheCheckAskedForWhileADroppedOneWasOutStillRuns() async throws {
        let world = FakeWorld()
        let here = remote()
        let checks = checks(world, remotes: [here])
        world.held = true
        checks.refresh()
        try await eventually("the check to reach the world") { world.gates.count == 1 }
        // Asked for again while that one is out, then a window's check.
        checks.refresh()
        world.now = [server()]
        checks.checkNow()
        world.release()
        await checks.waitForChecks()
        XCTAssertEqual(world.asked, 2)
        XCTAssertEqual(checks.servers.ids, [here.id.uuidString])
    }

    // MARK: Open Recent

    /// A this-Mac window's Open Recent lists the notebooks under its
    /// server's root, by their paths there, and opens one in a new tab
    /// through the mount as a machine's target (#883). This device's lists
    /// them all, by their own paths.
    func testAThisMacWindowsRecentsAreTheOnesUnderItsRoot() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = dir.appendingPathComponent("work", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("notes"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let inside = root.appendingPathComponent("notes/Io.ipynb")
        let outside = dir.appendingPathComponent("elsewhere.ipynb")
        let entries = RecentEntry.entries([inside, outside, root], root: root)
        XCTAssertEqual(entries.map(\.path), ["notes/Io.ipynb"])
        XCTAssertEqual(entries.map(\.url), [inside])
        let id = remote().id.uuidString
        XCTAssertEqual(
            entries.first?.tabTarget(in: .thisMac(id)),
            WindowTarget.machine(id, path: "notes/Io.ipynb", isFolder: false))
        // This device's window: every recent, by its own path, and a new tab
        // is this device's file.
        let all = RecentEntry.entries([inside, outside], root: nil)
        XCTAssertEqual(all.map(\.url), [inside, outside])
        XCTAssertEqual(all.first?.tabTarget(in: .thisDevice), WindowTarget(opening: inside))
    }

    // MARK: the runtime directory

    /// A write in the runtime directory sends a check when the
    /// `jpserver-*.json` files or their dates changed, and no check for a
    /// kernel's own `kernel-*.json` write, which is no info file (#883).
    @MainActor
    func testOnlyTheServerInfoFilesSendACheck() async {
        let world = FakeWorld()
        let start = Date(timeIntervalSince1970: 1_000)
        world.dates = ["jpserver-4242.json": start]
        world.now = [server()]
        let here = remote()
        let checks = checks(world, remotes: [here])
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(world.directoryWatches, 1)
        let asked = world.asked
        // A kernel's write: the info files are as they were.
        world.changed()
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(world.asked, asked)
        // A server's info file changed.
        world.dates = ["jpserver-4242.json": start.addingTimeInterval(60)]
        world.changed()
        await eventually("the check the changed info file sends") { world.asked > asked }
        await checks.waitForChecks()
        // Another info file: a server started.
        let afterChange = world.asked
        world.dates["jpserver-4343.json"] = start
        world.changed()
        await eventually("the check the new info file sends") { world.asked > afterChange }
        await checks.waitForChecks()
    }

    /// A few writes come with one action: the system waits for them rather
    /// than checking for each.
    @MainActor
    func testTheRuntimeDirectorysWritesAreDebounced() {
        XCTAssertEqual(SystemThisMacCheckWorld().debounce, .milliseconds(500))
    }

    // MARK: trust failure notice lifecycle (#887)

    /// A failing loopback remote carries a notice naming the failed check,
    /// clears once the server verifies and upgrades to This Mac, reappears if
    /// the server later downgrades, and is cleared by `forget` and `stopTrust`.
    /// A non-loopback remote never gets a notice.
    @MainActor
    func testNoticeAppearsOnFailureClearsOnUpgradeAndNeverShowsForOtherComputers() async {
        let world = FakeWorld()
        let here = remote()
        let mini = Remote(name: "mini", serverURL: "http://mac-mini:8888")
        let hereID = here.id.uuidString
        let miniID = mini.id.uuidString

        world.scanResult = ThisMacScanResult(entries: [
            ThisMacScanEntry(
                url: URL(string: "http://127.0.0.1:8888/")!, hostname: "127.0.0.1",
                port: 8888, token: "a-token", isRunning: true,
                failure: .versionMismatch(server: "0.16.0", app: "0.17.0")),
        ])
        let checks = checks(world, remotes: [here, mini])
        checks.refresh()
        await checks.waitForChecks()

        XCTAssertEqual(
            checks.servers.failure(for: .machine(hereID)),
            .versionMismatch(server: "0.16.0", app: "0.17.0"))
        XCTAssertNotNil(checks.servers.notice(for: .machine(hereID)))
        XCTAssertNil(checks.servers.notice(for: .machine(miniID)))

        // Server is restarted at the matching version -> upgraded to This Mac, notice clears.
        world.scanResult = nil
        world.now = [server()]
        checks.refresh()
        await checks.waitForChecks()

        XCTAssertEqual(checks.servers.ids, [hereID])
        XCTAssertNil(checks.servers.notice(for: .thisMac(hereID)))
        XCTAssertNil(checks.servers.notice(for: .machine(hereID)))

        // Server exits and is replaced by one bound to 0.0.0.0 -> downgraded, notice returns.
        world.scanResult = ThisMacScanResult(entries: [
            ThisMacScanEntry(
                url: URL(string: "http://localhost:8888/")!, hostname: "0.0.0.0",
                port: 8888, token: "a-token", isRunning: true, failure: .wildcardBind),
        ])
        let asked = world.asked
        world.exit(pid)
        await eventually("re-check after exit") { world.asked > asked }
        await checks.waitForChecks()
        XCTAssertEqual(checks.servers.failure(for: .machine(hereID)), .wildcardBind)
        XCTAssertNotNil(checks.servers.notice(for: .machine(hereID)))

        // Editing the remote clears the stale failure immediately (`forget`).
        checks.forget(hereID)
        XCTAssertNil(checks.servers.notice(for: .machine(hereID)))

        // Re-populate failure, then verify `stopTrust` clears it too.
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertNotNil(checks.servers.notice(for: .machine(hereID)))
        checks.stopTrust()
        XCTAssertNil(checks.servers.notice(for: .machine(hereID)))
    }

    // MARK: A stale background server (#1424)

    private func staleServer(pid: Int32 = 5151) -> StaleBackgroundServer {
        StaleBackgroundServer(
            pid: pid, url: URL(string: "http://127.0.0.1:62026/")!, token: "old-token",
            root: URL(fileURLWithPath: "/Users/me", isDirectory: true),
            runningVersion: "0.20.0", bundledVersion: "0.21.0", reason: .versionChanged)
    }

    /// What the stale server's handling does: the kernel count it answers,
    /// what the person answers, and what ran.
    @MainActor
    private final class StaleLog {
        var kernels: Int?
        var answer = false
        var kernelAsks: [Int32] = []
        var prompts: [(pid: Int32, count: Int?)] = []
        var restarts = 0
    }

    @MainActor
    private func staleChecks(
        _ world: FakeWorld, _ log: StaleLog, restart: KernelProviderRestart? = nil
    ) -> ThisMacChecks {
        let checks = ThisMacChecks(world: world, providerRestart: restart)
        checks.kernelCount = { stale in
            log.kernelAsks.append(stale.pid)
            return log.kernels
        }
        checks.askToRestart = { stale, count in
            log.prompts.append((stale.pid, count))
            return log.answer
        }
        checks.restartBackgroundServer = { stillNeeded in
            // Runs the restart's turn check as the real restart does.
            guard await stillNeeded() else { return false }
            log.restarts += 1
            return true
        }
        return checks
    }

    @MainActor
    func testStaleServerWithNoKernelsRestartsWithoutAsking() async {
        let world = FakeWorld()
        world.isBackgroundServerEnabled = true
        world.stale = .stale(staleServer())
        let log = StaleLog()
        log.kernels = 0
        let checks = staleChecks(world, log)

        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(log.restarts, 1)
        XCTAssertTrue(log.prompts.isEmpty)
        // The restart is followed by a check for the new server.
        XCTAssertGreaterThanOrEqual(world.asked, 2)
    }

    @MainActor
    func testStaleServerWithKernelsAsksAndRestartsOnlyWhenTheAnswerIsYes() async {
        let world = FakeWorld()
        world.isBackgroundServerEnabled = true
        world.stale = .stale(staleServer())
        let log = StaleLog()
        log.kernels = 2
        log.answer = false
        let checks = staleChecks(world, log)

        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(log.prompts.map { $0.pid }, [5151])
        XCTAssertEqual(log.prompts.map { $0.count }, [2])
        XCTAssertEqual(log.restarts, 0, "Later leaves it running")

        // Another stale process, another question; this one is answered yes.
        world.stale = .stale(staleServer(pid: 6262))
        log.answer = true
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(log.prompts.map { $0.pid }, [5151, 6262])
        XCTAssertEqual(log.restarts, 1)
    }

    @MainActor
    func testStaleServerWhoseKernelsCantBeListedAsks() async {
        let world = FakeWorld()
        world.isBackgroundServerEnabled = true
        world.stale = .stale(staleServer())
        let log = StaleLog()
        log.kernels = nil
        log.answer = true
        let checks = staleChecks(world, log)

        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(log.prompts.count, 1)
        XCTAssertNil(log.prompts.first?.count)
        XCTAssertEqual(log.restarts, 1)
    }

    @MainActor
    func testTheSameStalePIDIsHandledOncePerRun() async {
        let world = FakeWorld()
        world.isBackgroundServerEnabled = true
        world.stale = .stale(staleServer())
        let log = StaleLog()
        log.kernels = 1
        log.answer = false
        let checks = staleChecks(world, log)

        for _ in 0..<3 {
            checks.refresh()
            await checks.waitForChecks()
        }
        XCTAssertEqual(log.kernelAsks, [5151])
        XCTAssertEqual(log.prompts.count, 1)
        XCTAssertEqual(checks.handledStalePIDs, [5151])

        // Once the process is gone it is forgotten, so a reused pid is new.
        world.stale = .notStale(jobPID: nil)
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertTrue(checks.handledStalePIDs.isEmpty)
        world.stale = .stale(staleServer())
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(log.prompts.count, 2)
    }

    @MainActor
    func testACheckThatCouldntTellDoesNotMakeAHandledProcessNew() async {
        let world = FakeWorld()
        world.isBackgroundServerEnabled = true
        world.stale = .stale(staleServer(pid: 5001))
        let log = StaleLog()
        log.kernels = 2
        log.answer = false // Later
        let checks = staleChecks(world, log)

        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(log.prompts.map { $0.pid }, [5001])

        // A launchctl timeout or an unreadable info file, then a normal check.
        world.stale = .unknown
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(checks.handledStalePIDs, [5001])
        world.stale = .stale(staleServer(pid: 5001))
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(log.prompts.map { $0.pid }, [5001], "asked once per process")
    }

    @MainActor
    func testACompletedCheckThatNamesTheSameJobPIDKeepsItHandled() async {
        let world = FakeWorld()
        world.isBackgroundServerEnabled = true
        world.stale = .stale(staleServer(pid: 5001))
        let log = StaleLog()
        log.kernels = 2
        let checks = staleChecks(world, log)

        checks.refresh()
        await checks.waitForChecks()
        // The process is current for one check (say, the file was briefly
        // newer), but launchd still names it.
        world.stale = .notStale(jobPID: 5001)
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(checks.handledStalePIDs, [5001])
        world.stale = .stale(staleServer(pid: 5001))
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(log.prompts.map { $0.pid }, [5001])
    }

    @MainActor
    func testACompletedCheckThatNamesNoJobOrAnotherOneForgetsTheProcess() async {
        let completed: [StaleBackgroundServerCheck] = [.notStale(jobPID: nil), .notStale(jobPID: 6002)]
        for check in completed {
            let world = FakeWorld()
            world.isBackgroundServerEnabled = true
            world.stale = .stale(staleServer(pid: 5001))
            let log = StaleLog()
            log.kernels = 2
            let checks = staleChecks(world, log)

            checks.refresh()
            await checks.waitForChecks()
            world.stale = check
            checks.refresh()
            await checks.waitForChecks()
            XCTAssertEqual(checks.handledStalePIDs, Set<Int32>(), "\(check)")
            world.stale = .stale(staleServer(pid: 5001))
            checks.refresh()
            await checks.waitForChecks()
            XCTAssertEqual(log.prompts.map { $0.pid }, [5001, 5001], "\(check)")
        }
    }

    @MainActor
    func testNothingHappensToAStaleServerWhenTheBackgroundServerIsOff() async {
        let world = FakeWorld()
        world.isBackgroundServerEnabled = false
        world.stale = .stale(staleServer())
        let log = StaleLog()
        log.kernels = 0
        let checks = staleChecks(world, log)

        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(world.staleAsked, 0)
        XCTAssertTrue(log.kernelAsks.isEmpty)
        XCTAssertTrue(log.prompts.isEmpty)
        XCTAssertEqual(log.restarts, 0)
    }

    @MainActor
    func testAYesRestartsOnlyWhileTheSameProcessIsStillTheJobsStaleOne() async {
        // While the question is open the job's server stops being stale (the
        // person restarted it themselves), or another process runs the job.
        let replacements: [StaleBackgroundServerCheck] = [.notStale(jobPID: nil), .stale(staleServer(pid: 7777))]
        for replacement in replacements {
            let world = FakeWorld()
            world.isBackgroundServerEnabled = true
            world.stale = .stale(staleServer())
            let log = StaleLog()
            log.kernels = 2
            let checks = staleChecks(world, log)
            checks.askToRestart = { stale, count in
                log.prompts.append((stale.pid, count))
                // Yes to the first question only; a different stale process
                // is a new question, answered Later here.
                guard stale.pid == 5151 else { return false }
                world.stale = replacement
                return true
            }

            checks.refresh()
            await checks.waitForChecks()
            XCTAssertEqual(log.prompts.first?.pid, 5151)
            XCTAssertEqual(log.restarts, 0, "replaced by \(String(describing: replacement))")
        }
    }

    @MainActor
    func testAYesAfterTheBackgroundServerWasTurnedOffDoesNotRestart() async {
        let world = FakeWorld()
        world.isBackgroundServerEnabled = true
        world.stale = .stale(staleServer())
        let log = StaleLog()
        log.kernels = 2
        let checks = staleChecks(world, log)
        checks.askToRestart = { stale, count in
            log.prompts.append((stale.pid, count))
            world.isBackgroundServerEnabled = false
            return true
        }

        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(log.prompts.count, 1)
        XCTAssertEqual(log.restarts, 0)
    }

    @MainActor
    func testAYesRestartsWhenTheSameProcessIsStillStale() async {
        let world = FakeWorld()
        world.isBackgroundServerEnabled = true
        world.stale = .stale(staleServer())
        let log = StaleLog()
        log.kernels = 2
        log.answer = true
        let checks = staleChecks(world, log)

        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(log.restarts, 1)
        // Once for the check and once to confirm the answer.
        XCTAssertGreaterThanOrEqual(world.staleAsked, 2)
    }

    @MainActor
    func testHandledStalePIDsAreForgottenWhenTheBackgroundServerIsTurnedOff() async {
        let world = FakeWorld()
        world.isBackgroundServerEnabled = true
        world.stale = .stale(staleServer())
        let log = StaleLog()
        log.kernels = 1
        let checks = staleChecks(world, log)

        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(checks.handledStalePIDs, [5151])

        world.isBackgroundServerEnabled = false
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertTrue(checks.handledStalePIDs.isEmpty)

        // Turned on again, the same pid is asked about afresh.
        world.isBackgroundServerEnabled = true
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(log.prompts.count, 2)
    }

    @MainActor
    func testTheAppModelsHookupReplacesTheDefaults() async {
        let world = FakeWorld()
        world.isBackgroundServerEnabled = true
        world.stale = .stale(staleServer())
        let checks = ThisMacChecks(world: world)
        checks.kernelCount = { _ in 0 }
        XCTAssertFalse(checks.isStaleServerHandlingConfigured)
        // Unconfigured, nothing restarts and nobody is asked.
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertNil(checks.askToRestart)
        XCTAssertNil(checks.restartBackgroundServer)

        var restarts = 0
        checks.configureStaleServerHandling { stillNeeded in
            restarts += 1
            return await stillNeeded()
        }
        XCTAssertTrue(checks.isStaleServerHandlingConfigured)
        XCTAssertNotNil(checks.askToRestart)
        let restart = checks.restartBackgroundServer
        let restarted = await restart?({ true })
        XCTAssertEqual(restarted, true)
        XCTAssertEqual(restarts, 1)
    }

    @MainActor
    func testTheRestartIsOnlyStillNeededWhileTheSameProcessIsStaleAndTheServerEnabled() async {
        let world = FakeWorld()
        world.isBackgroundServerEnabled = true
        world.stale = .stale(staleServer())
        let checks = ThisMacChecks(world: world)
        checks.kernelCount = { _ in 0 }
        var answers: [Bool] = []
        checks.configureStaleServerHandling { stillNeeded in
            // The restart's turn: the job's process changes, then the
            // server is turned off, while the restart waited.
            answers.append(await stillNeeded())
            world.stale = .stale(self.staleServer(pid: 7777))
            answers.append(await stillNeeded())
            world.stale = .notStale(jobPID: nil)
            answers.append(await stillNeeded())
            world.stale = .stale(self.staleServer())
            world.isBackgroundServerEnabled = false
            answers.append(await stillNeeded())
            return false
        }
        checks.refresh()
        await checks.waitForChecks()
        XCTAssertEqual(answers, [true, false, false, false])
    }

    func testAppModelConfiguresTheStaleServerHandling() throws {
        let source = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent() // GanymedeTests
                .deletingLastPathComponent() // Tests
                .deletingLastPathComponent() // apple
                .appendingPathComponent("Sources/Ganymede/AppModel.swift"),
            encoding: .utf8)
        // Comments don't count: a commented-out call must fail this, whether
        // by `//` lines or a `/* ... */` span.
        let uncommented = source.replacingOccurrences(
            of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
        let lines = uncommented.split(whereSeparator: \.isNewline).map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        let code = lines.filter { !$0.hasPrefix("//") }
        XCTAssertTrue(code.contains { $0.hasPrefix("thisMacChecks.configureStaleServerHandling") })
        XCTAssertTrue(code.contains { $0.contains("mcpSettings.restartForUpdate(") })
        XCTAssertTrue(code.contains { $0.hasPrefix("assert(thisMacChecks.isStaleServerHandlingConfigured") })
    }

    // MARK: A background server with no kernel provider socket (ganymede#1302)

    private func providerlessServer(pid: Int32 = 5151) -> StaleBackgroundServer {
        var stale = staleServer(pid: pid)
        stale.runningVersion = "0.21.0"
        stale.reason = .kernelProvidersOff
        return stale
    }

    /// The job's server is current and has no provider socket.
    @MainActor
    private func providerlessWorld() -> FakeWorld {
        let world = FakeWorld()
        world.isBackgroundServerEnabled = true
        world.stale = .notStale(jobPID: 5151)
        world.providersOff = .stale(providerlessServer())
        return world
    }

    @MainActor
    private func check(_ checks: ThisMacChecks, times: Int = 1) async {
        for _ in 0..<times {
            checks.refresh()
            await checks.waitForChecks()
        }
    }

    @MainActor
    func testAServerWithNoProviderSocketIsLeftAloneWhenNoRestartIsOwed() async {
        let world = providerlessWorld()
        let log = StaleLog()
        log.kernels = 0
        let checks = staleChecks(world, log)

        await check(checks)
        XCTAssertEqual(world.staleWants, [false])
        XCTAssertEqual(log.restarts, 0)
    }

    @MainActor
    func testAnOwedRestartHappensAtOnceWithNoKernelsAndOnlyOnce() async {
        let world = providerlessWorld()
        let log = StaleLog()
        log.kernels = 0
        let checks = staleChecks(world, log)
        // The new server can't open the socket either.
        checks.restartBackgroundServer = { stillNeeded in
            guard await stillNeeded() else { return false }
            log.restarts += 1
            world.stale = .notStale(jobPID: 6262)
            world.providersOff = .stale(self.providerlessServer(pid: 6262))
            return true
        }
        checks.providerRestart.owe()

        await check(checks, times: 3)
        XCTAssertEqual(log.restarts, 1)
        XCTAssertTrue(log.prompts.isEmpty)
        XCTAssertFalse(checks.providerRestart.isOwed)
        XCTAssertEqual(world.staleWants.last, false)
    }

    @MainActor
    func testAServerWithKernelsIsAskedAboutAndLaterSettlesTheRestart() async {
        let world = providerlessWorld()
        let log = StaleLog()
        log.kernels = 2
        log.answer = false
        let checks = staleChecks(world, log)
        checks.providerRestart.owe()

        await check(checks, times: 3)
        XCTAssertEqual(log.prompts.map { $0.pid }, [5151])
        XCTAssertEqual(log.restarts, 0)
        XCTAssertFalse(checks.providerRestart.isOwed)
    }

    @MainActor
    func testAYesChecksAgainAsTheFirstCheckAskedWhateverIsOwedByThen() async {
        let world = providerlessWorld()
        let log = StaleLog()
        log.kernels = 2
        let checks = staleChecks(world, log)
        checks.askToRestart = { _, _ in
            checks.providerRestart.settle()
            return true
        }
        checks.providerRestart.owe()

        await check(checks)
        XCTAssertEqual(log.restarts, 1)
        XCTAssertEqual(Array(world.staleWants.prefix(2)), [true, true])
    }

    @MainActor
    func testACheckThatCouldntTellKeepsTheRestartOwed() async {
        let world = providerlessWorld()
        world.providersOff = .unknown
        let log = StaleLog()
        log.kernels = 0
        let checks = staleChecks(world, log)
        checks.providerRestart.owe()

        await check(checks)
        XCTAssertTrue(checks.providerRestart.isOwed)
        XCTAssertEqual(log.restarts, 0)

        world.providersOff = .stale(providerlessServer())
        await check(checks)
        XCTAssertEqual(log.restarts, 1)
        XCTAssertFalse(checks.providerRestart.isOwed)
    }

    @MainActor
    func testARecheckThatCouldntTellTriesTheSameProcessAgainAtTheNextCheck() async {
        let world = providerlessWorld()
        let log = StaleLog()
        log.kernels = 0
        let checks = staleChecks(world, log)
        var recheckFails = true
        checks.restartBackgroundServer = { stillNeeded in
            if recheckFails { world.providersOff = .unknown }
            guard await stillNeeded() else { return false }
            log.restarts += 1
            return true
        }
        checks.providerRestart.owe()

        await check(checks)
        XCTAssertEqual(log.restarts, 0)
        XCTAssertTrue(checks.providerRestart.isOwed)
        XCTAssertTrue(checks.handledStalePIDs.isEmpty)
        // The check and its recheck: no other is asked for on the spot.
        XCTAssertEqual(world.staleAsked, 2)

        recheckFails = false
        world.providersOff = .stale(providerlessServer())
        await check(checks)
        XCTAssertEqual(log.restarts, 1)
        XCTAssertFalse(checks.providerRestart.isOwed)
    }

    @MainActor
    func testARestartAlreadyQueuedCoversTheOwedOne() async {
        let world = providerlessWorld()
        let log = StaleLog()
        log.kernels = 0
        let checks = staleChecks(world, log)
        // Refused without asking whether it is still needed.
        checks.restartBackgroundServer = { _ in false }
        checks.providerRestart.owe()

        await check(checks)
        XCTAssertFalse(checks.providerRestart.isOwed)
    }

    @MainActor
    func testARecheckThatFindsNoRunningJobKeepsTheRestartOwed() async {
        let world = providerlessWorld()
        let log = StaleLog()
        log.kernels = 0
        let checks = staleChecks(world, log)
        checks.restartBackgroundServer = { stillNeeded in
            world.providersOff = .notStale(jobPID: nil)
            return await stillNeeded()
        }
        checks.providerRestart.owe()

        await check(checks)
        XCTAssertTrue(checks.providerRestart.isOwed)
    }

    @MainActor
    func testOnlyACheckThatSeesTheJobsSocketSettlesTheRestart() async {
        let world = providerlessWorld()
        let checks = staleChecks(world, StaleLog())
        checks.providerRestart.owe()

        // No running job, then a job with no socket that isn't this app's.
        for answer: StaleBackgroundServerCheck in [.notStale(jobPID: nil), .notStale(jobPID: 5151)] {
            world.providersOff = answer
            await check(checks)
            XCTAssertTrue(checks.providerRestart.isOwed, "\(answer)")
        }
        world.providersOff = .notStale(jobPID: 5151, hasKernelProvidersSocket: true)
        await check(checks)
        XCTAssertFalse(checks.providerRestart.isOwed)
    }

    @MainActor
    func testAnUpdatesRestartOrLaterSettlesTheOwedOne() async {
        for answer in [true, false] {
            let world = FakeWorld()
            world.isBackgroundServerEnabled = true
            world.stale = .stale(staleServer())
            let log = StaleLog()
            log.kernels = 2
            log.answer = answer
            let checks = staleChecks(world, log)
            checks.providerRestart.owe()

            await check(checks)
            XCTAssertEqual(log.restarts, answer ? 1 : 0)
            XCTAssertFalse(checks.providerRestart.isOwed, "\(answer)")
        }
    }

    private func restartDefaults() throws -> UserDefaults {
        let suite = "this-mac-checks-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        return defaults
    }

    @MainActor
    func testARestartOwedSurvivesAQuitWhileThePersonIsAsked() async throws {
        let defaults = try restartDefaults()
        let world = providerlessWorld()
        let log = StaleLog()
        log.kernels = 2
        let checks = staleChecks(world, log, restart: KernelProviderRestart(defaults: defaults))
        var question: CheckedContinuation<Bool, Never>?
        checks.askToRestart = { _, _ in await withCheckedContinuation { question = $0 } }
        checks.providerRestart.owe()
        checks.refresh()
        await eventually("the question") { question != nil }
        XCTAssertTrue(KernelProviderRestart(defaults: defaults).isOwed)

        // The next launch, the question never answered: asked again.
        let relaunched = StaleLog()
        relaunched.kernels = 2
        relaunched.answer = true
        let again = staleChecks(world, relaunched, restart: KernelProviderRestart(defaults: defaults))
        await check(again)
        XCTAssertEqual(relaunched.prompts.count, 1)
        XCTAssertEqual(relaunched.restarts, 1)

        question?.resume(returning: false)
        await checks.waitForChecks()
    }

    @MainActor
    func testARestartedServerWithNoSocketIsNotRestartedAgainAfterARelaunch() async throws {
        let defaults = try restartDefaults()
        let world = providerlessWorld()
        let log = StaleLog()
        log.kernels = 0
        let checks = staleChecks(world, log, restart: KernelProviderRestart(defaults: defaults))
        checks.providerRestart.owe()
        await check(checks)
        XCTAssertEqual(log.restarts, 1)

        world.stale = .notStale(jobPID: 6262)
        world.providersOff = .stale(providerlessServer(pid: 6262))
        let relaunched = staleChecks(world, log, restart: KernelProviderRestart(defaults: defaults))
        await check(relaunched, times: 2)
        XCTAssertEqual(log.restarts, 1)
    }

    @MainActor
    func testARestartOwedWhileACheckIsOutGetsACheckOfItsOwn() async {
        let world = providerlessWorld()
        world.staleHeld = true
        let log = StaleLog()
        log.kernels = 0
        let checks = staleChecks(world, log)
        checks.refresh()
        await eventually("the stale check to reach the world") { world.staleGates.count == 1 }

        // Owed now: the check that is out asked without it. No other scan is
        // asked for.
        checks.providerRestart.owe()
        world.staleHeld = false
        world.staleGates.removeFirst().resume()
        await checks.waitForChecks()

        XCTAssertEqual(Array(world.staleWants.prefix(2)), [false, true])
        XCTAssertEqual(log.restarts, 1)
        XCTAssertFalse(checks.providerRestart.isOwed)
    }

    /// The restart's own status callback can write the setting and owe a
    /// restart: settling the one that ran must not drop it.
    @MainActor
    func testARestartOwedDuringAnotherRestartGetsACheckOfItsOwn() async {
        let world = providerlessWorld()
        world.stale = .stale(staleServer())
        let log = StaleLog()
        log.kernels = 0
        let checks = staleChecks(world, log)
        checks.restartBackgroundServer = { stillNeeded in
            guard await stillNeeded() else { return false }
            log.restarts += 1
            if log.restarts == 1 {
                world.stale = .notStale(jobPID: 6262)
                world.providersOff = .stale(self.providerlessServer(pid: 6262))
                checks.providerRestart.owe()
            } else {
                world.providersOff = .notStale(jobPID: 7373, hasKernelProvidersSocket: true)
            }
            return true
        }

        await check(checks)
        XCTAssertEqual(log.restarts, 2)
        XCTAssertFalse(checks.providerRestart.isOwed)
    }

    @MainActor
    func testTheBackgroundServerBeingOffSettlesTheRestart() async {
        let world = providerlessWorld()
        world.isBackgroundServerEnabled = false
        let log = StaleLog()
        let checks = staleChecks(world, log)
        checks.providerRestart.owe()

        await check(checks)
        XCTAssertFalse(checks.providerRestart.isOwed)
        XCTAssertEqual(world.staleAsked, 0)
    }

    func testThePromptForTheKernelProvidersDoesNotSpeakOfAnUpdate() {
        let stale = providerlessServer()
        let title = StaleServerPrompt.title(for: stale)
        let message = StaleServerPrompt.message(for: stale, kernelCount: 1)
        XCTAssertEqual(title, "Restart the background server to offer the in-app kernels?")
        XCTAssertEqual(
            message,
            "The background server started before Ganymede turned on the in-app kernels "
                + "(TypeScript and Python) in ganymede.toml. 1 kernel is running on it; restarting "
                + "stops it and clears its variables. Saved notebooks are not affected.")
        XCTAssertFalse((title + message).localizedCaseInsensitiveContains("updat"))
        XCTAssertEqual(
            StaleServerPrompt.title(for: staleServer()),
            "Restart the background server to finish updating?")
    }

    /// `AppModel` and Settings aren't in the test target: their wiring is read
    /// from the source (ganymede#1302). What the calls do is tested in
    /// `KernelProviderSettingsTests`.
    func testTheAppForwardsToTheKernelProviderSettings() throws {
        func code(_ file: String) throws -> [String] {
            let source = try String(
                contentsOf: URL(fileURLWithPath: #filePath)
                    .deletingLastPathComponent() // GanymedeTests
                    .deletingLastPathComponent() // Tests
                    .deletingLastPathComponent() // apple
                    .appendingPathComponent("Sources/Ganymede/\(file)"),
                encoding: .utf8)
            // Comments don't count, `//` lines or `/* ... */` spans.
            return source
                .replacingOccurrences(of: #"/\*[\s\S]*?\*/"#, with: "", options: .regularExpression)
                .split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.hasPrefix("//") }
        }
        /// Whether `lines` has `block` in one piece.
        func has(_ lines: [String], _ block: [String]) -> Bool {
            lines.indices.contains { lines[$0...].starts(with: block) }
        }
        let model = try code("AppModel.swift")
        XCTAssertTrue(has(model, [
            "func prepareBackgroundServer() {",
            "kernelProviderSettings.serverTurningOn()",
            "}",
        ]))
        XCTAssertTrue(model.contains("kernelProviderSettings.serverStatusChanged(backgroundServerStatus)"))
        XCTAssertTrue(has(model, [
            "kernelProviderSettings.serverStatusChanged(updated)",
            "refreshThisMac()",
        ]))
        XCTAssertTrue(has(model, [
            "kernelProviderSettings = KernelProviderSettings(",
            "store: configStore, restart: thisMacChecks.providerRestart)",
        ]))
        XCTAssertTrue(has(model, [
            "@ObservationIgnored private let thisMacChecks = ThisMacChecks(",
            "providerRestart: KernelProviderRestart(defaults: UITestHarness.defaults))",
        ]))

        let settings = try code("SettingsWindow.swift")
        let prepare = try XCTUnwrap(settings.firstIndex(of: "if $0 { model.prepareBackgroundServer() }"))
        let enable = try XCTUnwrap(settings.firstIndex(of: "controller.setEnabled($0)"))
        XCTAssertLessThan(prepare, enable)
        XCTAssertTrue(has(settings, [
            "if controller.isEnabled, let error = model.kernelProviderError {",
            #"Text("Ganymede couldn’t set up the in-app kernels in ganymede.toml: \(error)")"#,
        ]))
        // The restart's error, under Background Server and under MCP.
        XCTAssertEqual(
            settings.filter { $0 == "if let error = model.backgroundRestartError {" }.count, 2)
    }

    func testRestartOrAskFollowsTheKernelCount() {
        XCTAssertEqual(StaleServerAction.decide(kernelCount: 0), .restart)
        XCTAssertEqual(StaleServerAction.decide(kernelCount: 1), .ask)
        XCTAssertEqual(StaleServerAction.decide(kernelCount: 5), .ask)
        XCTAssertEqual(StaleServerAction.decide(kernelCount: nil), .ask)
    }

    func testTheKernelCountReadsAJSONArrayFromA2xxOnly() {
        func count(_ json: String, _ status: Int = 200) -> Int? {
            StaleBackgroundServerKernels.kernelCount(from: Data(json.utf8), status: status)
        }
        XCTAssertEqual(count("[]"), 0)
        XCTAssertEqual(count(#"[{"id":"a"},{"id":"b"}]"#), 2)
        XCTAssertNil(count("[]", 401))
        XCTAssertNil(count(#"{"message":"no"}"#))
        XCTAssertNil(count("<html>"))
    }

    func testTheKernelCountAsksTheServerWithItsToken() async {
        final class Seen: @unchecked Sendable {
            var request: URLRequest?
        }
        let seen = Seen()
        let count = await StaleBackgroundServerKernels.count(of: staleServer()) { request in
            seen.request = request
            return (Data("[{},{},{}]".utf8), 200)
        }
        XCTAssertEqual(count, 3)
        XCTAssertEqual(seen.request?.url?.absoluteString, "http://127.0.0.1:62026/api/kernels")
        XCTAssertEqual(seen.request?.value(forHTTPHeaderField: "Authorization"), "token old-token")
        XCTAssertEqual(seen.request?.timeoutInterval, 3)

        let failed = await StaleBackgroundServerKernels.count(of: staleServer()) { _ in
            throw URLError(.timedOut)
        }
        XCTAssertNil(failed)
    }

    func testThePromptNamesTheOldVersionAndTheKernels() {
        let stale = staleServer()
        let prefix = "The background server is still running Ganymede 0.20.0 from before the update. "
        XCTAssertEqual(
            StaleServerPrompt.message(for: stale, kernelCount: 2),
            prefix + "2 kernels are running on it; restarting stops them and clears their variables."
                + " Saved notebooks are not affected.")
        XCTAssertEqual(
            StaleServerPrompt.message(for: stale, kernelCount: 1),
            prefix + "1 kernel is running on it; restarting stops it and clears its variables."
                + " Saved notebooks are not affected.")
        XCTAssertEqual(
            StaleServerPrompt.message(for: stale, kernelCount: nil),
            prefix + "Kernels may be running on it; restarting stops them and clears their variables."
                + " Saved notebooks are not affected.")
        var rebuilt = stale
        rebuilt.reason = .helperReplaced
        XCTAssertTrue(
            StaleServerPrompt.message(for: rebuilt, kernelCount: 1)
                .hasPrefix("The background server is still running an earlier build from before the update."))
    }
}
#endif
