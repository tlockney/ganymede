#if os(macOS)
import AppKit
import Darwin
import Foundation
import Observation

/// Something a this-Mac check keeps watch on (#883): a verified server's
/// process, or the Jupyter runtime directory. Behind a protocol so the
/// tests fire an exit or a write without a process or a folder.
@MainActor
protocol ThisMacWatch: AnyObject {
    /// Stops the watch: nothing it would report comes after.
    func cancel()
}

/// What a this-Mac check asks of the world (#883, #912, #887), behind a
/// protocol so the tests answer with no info files, processes or folders: the
/// verifier's scan (verified servers, failure reasons, and any verified
/// bundled helper with a version mismatch), a pid's exit, the runtime
/// directory's writes, and the background server job's stale process.
@MainActor
protocol ThisMacCheckWorld {
    /// The verifier's scan of the runtime directory, read off the main
    /// thread, since reading the bundled tool's version runs it.
    func scan() async -> ThisMacScanResult
    /// The same scan, here and now: a window runs this before its first load,
    /// and its answer must be there before the page is.
    func scanNow() -> ThisMacScanResult
    /// Watches a verified server's process: `exit` runs when `pid` ends.
    func watch(pid: Int32, exit: @escaping @MainActor @Sendable () -> Void) -> any ThisMacWatch
    /// Watches the Jupyter runtime directory: `change` runs when a file in
    /// it is written, renamed or removed.
    func watchRuntimeDirectory(_ change: @escaping @MainActor @Sendable () -> Void) -> (any ThisMacWatch)?
    /// The `jpserver-*.json` files in the runtime directory, by name, with
    /// when each last changed. A kernel's own `kernel-*.json` write is no
    /// part of it, so a kernel's write sends no check.
    func infoFileDates() -> [String: Date]
    /// How long a runtime directory write waits for the writes that come
    /// with it before a check.
    var debounce: Duration { get }
    /// Whether the background server LaunchAgent is enabled (#912): only
    /// then is a stale background server restarted or offered a restart.
    var isBackgroundServerEnabled: Bool { get }
    /// The background server's process when it predates the installed app
    /// (#1424): launchd names the job's process, which is stale when its
    /// version differs from the bundled tool's or the update replaced its
    /// binary. `.notStale` is a completed check, `.unknown` one that couldn't
    /// tell (`launchctl` timed out, the job's info file was unreadable): the
    /// caller must not take it for "not stale" (#1441). With
    /// `wantsKernelProviders`, a current process with no kernel provider
    /// socket is stale too (ganymede#1302). Read off the main thread, since it
    /// runs `launchctl` and the bundled tool.
    func staleBackgroundServer(wantsKernelProviders: Bool) async -> StaleBackgroundServerCheck
}

/// The system's answers (#883, #912): `ThisMacVerifier` for the files and the
/// processes behind them, a dispatch process source per verified pid, a file
/// system source on the runtime directory, `SMAppService`, and launchd's own
/// account of the background server's process (#1424).
@MainActor
final class SystemThisMacCheckWorld: ThisMacCheckWorld {
    private let verifier: ThisMacVerifier
    private let directory: URL
    private let service: any BackgroundServerService
    private let discovery: MenuBarServerDiscovery

    init(
        verifier: ThisMacVerifier = ThisMacVerifier(),
        directory: URL = AppMCP.runtimeDirectory(),
        service: any BackgroundServerService = DisabledBackgroundServerService.defaultService(),
        discovery: MenuBarServerDiscovery = MenuBarServerDiscovery()
    ) {
        self.verifier = verifier
        self.directory = directory
        self.service = service
        self.discovery = discovery
    }

    func scan() async -> ThisMacScanResult {
        let verifier = verifier
        let directory = directory
        return await Task.detached(priority: .utility) { verifier.scan(in: directory) }.value
    }

    func scanNow() -> ThisMacScanResult { verifier.scan(in: directory) }

    var isBackgroundServerEnabled: Bool { service.status == .enabled }

    func staleBackgroundServer(wantsKernelProviders: Bool) async -> StaleBackgroundServerCheck {
        let discovery = discovery
        let directory = directory
        return await Task.detached(priority: .utility) {
            discovery.staleBackgroundServer(in: directory, wantsKernelProviders: wantsKernelProviders)
        }.value
    }

    /// A pid's exit, as `kill(pid, 0)` can't see it: a source that fires
    /// when the process ends, however it ends.
    func watch(pid: Int32, exit: @escaping @MainActor @Sendable () -> Void) -> any ThisMacWatch {
        ProcessWatch(pid: pid, exit: exit)
    }

    func watchRuntimeDirectory(
        _ change: @escaping @MainActor @Sendable () -> Void
    ) -> (any ThisMacWatch)? {
        let fd = open(directory.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: .write, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { change() } }
        source.setCancelHandler { close(fd) }
        source.resume()
        return SourceWatch(source)
    }

    func infoFileDates() -> [String: Date] { AppMCP.infoFileDates(in: directory) }

    /// A few writes come with one action (a file written, then renamed
    /// into place): one check follows them.
    var debounce: Duration { .milliseconds(500) }

    /// A verified server's process, watched on the main queue.
    private final class ProcessWatch: ThisMacWatch {
        private let source: DispatchSourceProcess

        init(pid: Int32, exit: @escaping @MainActor @Sendable () -> Void) {
            source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
            source.setEventHandler { MainActor.assumeIsolated { exit() } }
            source.resume()
        }

        func cancel() { source.cancel() }
    }

    /// The runtime directory, watched by a descriptor it opened.
    private final class SourceWatch: ThisMacWatch {
        private let source: DispatchSourceFileSystemObject

        init(_ source: DispatchSourceFileSystemObject) {
            self.source = source
        }

        func cancel() { source.cancel() }
    }
}

/// The app's this-Mac checks (#883): one out at a time, a check asked for
/// while one is out runs once more when that one ends, and a check that
/// began before the trust was dropped applies nothing. What it finds is
/// kept as the remotes whose server is this Mac's own, whose processes it
/// watches: a pid's exit ends that remote's trust at once, so a window's
/// elevated handlers never outlive the server they were given for.
@MainActor
@Observable
final class ThisMacChecks {
    /// The remotes whose server the last check verified, by remote id: what
    /// a window's place, its Recents and its ledger read.
    private(set) var servers = ThisMacServers()
    /// All verified bundled servers found by the last scan (#924, #941),
    /// whether or not saved as a remote: used by the menu bar to report
    /// background server status / running kernels and by `KernelProviderManager`
    /// to connect provider sockets.
    private(set) var verifiedServers: [ThisMacServer] = []
    /// Called whenever `verifiedServers` changes, so `KernelProviderManager`
    /// connects to or tears down provider sockets (#941).
    @ObservationIgnored var onVerifiedServersChanged: (([ThisMacServer]) -> Void)?
    /// The full output of the last scan (#954), used to surface why an enabled
    /// background server could not be verified.
    private(set) var lastScan = ThisMacScanResult()

    /// The verified background server currently registered for local routing
    /// under `ThisMacServers.backgroundMountID` (#954), if any.
    var backgroundServer: ThisMacServer? {
        servers.server(ThisMacServers.backgroundMountID)
    }

    /// The remotes saved now, and each one's token, read when a check's
    /// answer applies, so a remote added or edited meanwhile is matched as
    /// it is now. `AppModel` sets these; the tests answer with their own.
    @ObservationIgnored var remotes: () -> [Remote] = { [] }
    @ObservationIgnored var token: (UUID) -> String? = { _ in nil }
    /// The app's default notebook folder, used to choose which verified
    /// background server to mount for local routing (#954).
    @ObservationIgnored var appRoot: () -> URL = { FileManager.default.homeDirectoryForCurrentUser }
    /// Called on the main actor when the verified background server or remote
    /// set changes, so `AppModel` can update its `"this-mac"` mount (#954).
    @ObservationIgnored var onServersChanged: (() -> Void)?

    @ObservationIgnored private let world: any ThisMacCheckWorld
    /// The check that is out, if one is.
    @ObservationIgnored private var running: Task<Void, Never>?
    /// A check asked for while one was out: it runs once more when that one
    /// ends, since what it was asked for may have changed meanwhile.
    @ObservationIgnored private var pending = false
    /// How many times the trust was dropped: a check that began before one
    /// names mounts that are gone, and its answer is dropped with it.
    @ObservationIgnored private(set) var generation = 0
    /// The verified servers' processes, by remote id.
    @ObservationIgnored private var processes: [String: any ThisMacWatch] = [:]
    /// The runtime directory, and the info files it held when it was last
    /// read.
    @ObservationIgnored private var runtime: (any ThisMacWatch)?
    @ObservationIgnored private var infoFiles: [String: Date] = [:]
    /// The write in the runtime directory that is waiting for its fellows.
    @ObservationIgnored private var debouncing: Task<Void, Never>?
    /// The check for a stale background server that is out, if one is: one
    /// at a time, so a prompt that waits for an answer isn't asked again by
    /// the next scan (#1424).
    @ObservationIgnored private var staleCheck: Task<Void, Never>?
    /// Stale background server pids already restarted or asked about, so a
    /// process is handled once per app run (#1424). A pid is forgotten only
    /// by a completed check that doesn't find it stale (launchd names another
    /// job pid, or none, or the process is current); a check that couldn't
    /// tell leaves the set alone (#1441).
    @ObservationIgnored private(set) var handledStalePIDs: Set<Int32> = []
    /// Whether a server with no provider socket is owed a restart, since the
    /// app wrote `[kernel_providers]` for it (ganymede#1302). Cleared only when
    /// a restart ran or failed, the person chose `Later`, a check sees the job
    /// with a socket, or the background server is off. So it outlasts a quit
    /// and a check that couldn't tell, and a restarted server that can't open
    /// the socket is never restarted again for it.
    @ObservationIgnored let providerRestart: KernelProviderRestart
    /// How many kernels run on a stale background server, nil when they
    /// can't be listed (#1424). The default's request runs off the main
    /// thread.
    @ObservationIgnored var kernelCount: @MainActor (StaleBackgroundServer) async -> Int? = { stale in
        await StaleBackgroundServerKernels.count(of: stale)
    }
    /// Restarts the background server unless `stillNeeded` says no when the
    /// restart's turn comes; whether it did (#1424). `AppModel` sets it to
    /// the restart Settings and the MCP settings use, behind the same gate.
    /// Nil until set: nothing restarts.
    @ObservationIgnored var restartBackgroundServer:
        (@MainActor (_ stillNeeded: @escaping @MainActor () async -> Bool) async -> Bool)?
    /// Asks whether to restart a stale background server that has `count`
    /// kernels running (nil: unknown) (#1424). `AppModel` shows the alert.
    /// Nil until set: the answer is no.
    @ObservationIgnored var askToRestart: (@MainActor (StaleBackgroundServer, Int?) async -> Bool)?

    /// Whether `AppModel` has set what a stale background server needs: the
    /// restart and the question.
    var isStaleServerHandlingConfigured: Bool {
        restartBackgroundServer != nil && askToRestart != nil
    }

    /// Sets what a stale background server needs (#1424): the alert, and
    /// `restart` for the restart itself.
    func configureStaleServerHandling(
        restart: @escaping @MainActor (_ stillNeeded: @escaping @MainActor () async -> Bool) async -> Bool
    ) {
        askToRestart = { stale, kernelCount in
            StaleServerPrompt.ask(stale, kernelCount: kernelCount)
        }
        restartBackgroundServer = restart
    }

    /// `world` is the app's own unless a test passes a fake. `providerRestart`
    /// is kept in memory unless one is passed: the app's is persisted.
    init(
        world: (any ThisMacCheckWorld)? = nil, providerRestart: KernelProviderRestart? = nil
    ) {
        self.world = world ?? SystemThisMacCheckWorld()
        self.providerRestart = providerRestart ?? KernelProviderRestart()
    }

    // MARK: Checking

    /// Checks this Mac's servers again (#883): the info files `ganymede
    /// serve` writes and the processes behind them, off the main thread,
    /// since reading the bundled tool's version runs it. Runs at app start,
    /// when a mount connects, when a machine that was offline answers again,
    /// and when a window appears.
    func refresh() {
        guard running == nil else {
            pending = true
            return
        }
        pending = false
        let generation = generation
        running = Task { [weak self, world] in
            let found = await world.scan()
            guard let self else { return }
            self.finished(found, generation: generation)
        }
    }

    /// A check made here and now, on the caller's thread (#883): a window
    /// makes one before its first load, so the page it loads is this Mac's
    /// own place when the check finds that, rather than a machine's a later
    /// check makes again. Its answer applies at once, and a check that is
    /// out is dropped, this one being newer; nothing else of the single
    /// flight changes, since that check still ends and a check asked for
    /// meanwhile still runs once more.
    func checkNow() {
        generation += 1
        apply(world.scanNow())
    }

    /// Waits for the check that is out, and any it runs again: for the
    /// tests, since a check runs off the main thread.
    func waitForChecks() async {
        while running != nil || staleCheck != nil {
            if let running {
                await running.value
            } else if let staleCheck {
                await staleCheck.value
            }
        }
    }

    /// What a check found (#883, #912, #887), on the main actor: the remotes
    /// whose server it verified, the failure reason of any loopback remote
    /// that didn't, the processes whose exit ends a remote's trust, and any
    /// stale background server to restart or ask about (#1424).
    private func finished(_ found: ThisMacScanResult, generation: Int) {
        running = nil
        // A check that began before the trust was dropped names mounts that
        // are gone: it applies nothing. A check asked for meanwhile still
        // runs (`stopTrust` clears that, `checkNow` doesn't).
        if generation == self.generation { apply(found) }
        guard pending else { return }
        pending = false
        refresh()
    }

    /// Applies what a check found: the runtime directory is watched, a stale
    /// background server is restarted or offered a restart (#1424), and a new
    /// set of verified servers is watched from scratch, so an old pid's exit
    /// can't end a new server's trust.
    private func apply(_ found: ThisMacScanResult) {
        watchRuntimeDirectory()
        checkStaleBackgroundServer()
        if lastScan != found {
            lastScan = found
        }
        let verified = found.verified
        let verifiedChanged = verified != verifiedServers
        if verifiedChanged {
            verifiedServers = verified
        }
        let background = world.isBackgroundServerEnabled
            ? BackgroundServerRouting.selectPrimaryServer(from: verified, preferredRoot: appRoot())
            : nil
        let servers = ThisMacServers(
            scan: found, remotes: remotes(), token: token, backgroundServer: background)
        let serversChanged = servers != self.servers
        if serversChanged {
            self.servers = servers
        }
        if serversChanged || verifiedChanged {
            watchProcesses()
            onServersChanged?()
        }
        if verifiedChanged {
            onVerifiedServersChanged?(verified)
        }
    }

    /// Looks for a background server that predates the installed app (#1424),
    /// when the LaunchAgent is enabled: launchd names the job's process, since
    /// after an app update the old process fails the path and signature
    /// checks and is never "mismatched". One check is out at a time.
    private func checkStaleBackgroundServer() {
        guard world.isBackgroundServerEnabled else {
            handledStalePIDs.removeAll()
            // A server started later reads the setting as it starts.
            providerRestart.settle()
            return
        }
        guard staleCheck == nil else { return }
        let wants = providerRestart.isOwed
        let writes = providerRestart.writes
        staleCheck = Task { [weak self, world] in
            let check = await world.staleBackgroundServer(wantsKernelProviders: wants)
            guard let self else { return }
            await self.handle(check, wantsKernelProviders: wants, writes: writes)
            self.staleCheck = nil
            // Owed since this check was asked: it asked without it.
            if writes != self.providerRestart.writes {
                self.checkStaleBackgroundServer()
            }
        }
    }

    /// What the recheck answered when a restart's turn came; nil when it
    /// wasn't asked.
    @MainActor
    private final class Recheck {
        var answer: StaleBackgroundServerCheck?
    }

    /// Restarts `stale` at once when no kernel runs on it, else asks once:
    /// `Later` leaves it running. The menu bar keeps offering an update's
    /// restart; the in-app kernels appear at the server's next restart (the
    /// menu bar's Restart Server).
    /// A yes restarts only if the same process is still the job's stale one
    /// and the background server is still enabled, checked again when the
    /// restart's turn comes: the person may have taken minutes to answer, and
    /// a restart may be ahead of it.
    /// `writes` is `providerRestart.writes` from when the check began: a
    /// restart owed since then isn't settled by this one.
    private func handle(
        _ check: StaleBackgroundServerCheck, wantsKernelProviders: Bool, writes: Int
    ) async {
        let stale: StaleBackgroundServer
        switch check {
        case .unknown:
            return
        case .notStale(let jobPID, let hasKernelProvidersSocket):
            handledStalePIDs.formIntersection(jobPID.map { [$0] } ?? [])
            if hasKernelProvidersSocket { providerRestart.settle(ifWrites: writes) }
            return
        case .stale(let server):
            stale = server
            handledStalePIDs.formIntersection([server.pid])
        }
        guard world.isBackgroundServerEnabled,
              handledStalePIDs.insert(stale.pid).inserted
        else { return }
        let count = await kernelCount(stale)
        switch StaleServerAction.decide(kernelCount: count) {
        case .restart:
            break
        case .ask:
            guard let askToRestart else { return }
            guard await askToRestart(stale, count) else {
                providerRestart.settle(ifWrites: writes)
                return
            }
        }
        guard world.isBackgroundServerEnabled, let restartBackgroundServer else { return }
        let world = world
        let recheck = Recheck()
        let restarted = await restartBackgroundServer {
            // Asked as the first check was, whatever is owed by now.
            let answer = await world.staleBackgroundServer(
                wantsKernelProviders: wantsKernelProviders)
            recheck.answer = answer
            return answer.stale?.pid == stale.pid && world.isBackgroundServerEnabled
        }
        // False without the recheck: a restart already queued covers this one
        // (or the server is off).
        if !restarted, let answer = recheck.answer {
            switch answer {
            case .unknown:
                // The next check tries this process again. None is asked for
                // here, which could go round without end.
                handledStalePIDs.remove(stale.pid)
                return
            case .notStale(_, let hasKernelProvidersSocket):
                if hasKernelProvidersSocket { providerRestart.settle(ifWrites: writes) }
            case .stale:
                // Another process, or the server was turned off: the check
                // that follows handles it.
                break
            }
        } else {
            providerRestart.settle(ifWrites: writes)
        }
        refresh()
    }

    // MARK: Trust

    /// A verified server's process ended (#883): what it served isn't this
    /// Mac's own any more, so its windows are machines' from now on, and
    /// the runtime directory is read again for a server that took its place.
    func processExited(id: String, pid: Int32) {
        guard servers.server(id)?.pid == pid else { return }
        servers = servers.removing(id)
        let hadVerified = verifiedServers.contains { $0.pid == pid }
        if hadVerified {
            verifiedServers.removeAll { $0.pid == pid }
            onVerifiedServersChanged?(verifiedServers)
        }
        watchProcesses()
        onServersChanged?()
        refresh()
    }

    /// A verified background server advertising `kernel_providers_socket`
    /// exited (#941): drop it from `verifiedServers` so its provider socket
    /// disconnects immediately, then re-scan for a restarted server.
    func verifiedProcessExited(pid: Int32) {
        guard verifiedServers.contains(where: { $0.pid == pid }) else { return }
        verifiedServers.removeAll { $0.pid == pid }
        watchProcesses()
        onVerifiedServersChanged?(verifiedServers)
        refresh()
    }

    /// A remote's server isn't the one the check verified any more (#883):
    /// it was saved with another address or token, which is another server
    /// the app would send its token to. Its trust goes before the mount is
    /// made again, so nothing answers for the server that is gone.
    func forget(_ id: String) {
        guard servers.server(id) != nil || servers.failure(for: .machine(id)) != nil else { return }
        servers = servers.removing(id)
        watchProcesses()
    }

    /// The app's server stopped, so nothing is mounted and nothing the
    /// check verified is a place any more (#883): the trust goes with the
    /// mounts, as do the watches that kept it, and what a check that is out
    /// finds is dropped. `AppModel` calls this from `stopServer`,
    /// `stopForQuit`, a restart's `start()` and `syncMachines`' no-server
    /// path.
    func stopTrust() {
        if servers != ThisMacServers() { servers = ThisMacServers() }
        let hadVerified = !verifiedServers.isEmpty
        if hadVerified { verifiedServers = [] }
        if lastScan != ThisMacScanResult() { lastScan = ThisMacScanResult() }
        generation += 1
        watchProcesses()
        stopRuntimeWatch()
        pending = false
        if hadVerified { onVerifiedServersChanged?([]) }
    }

    // MARK: Watching

    /// Watches the verified servers' processes (#883, #941), each from scratch.
    private func watchProcesses() {
        for watch in processes.values { watch.cancel() }
        processes.removeAll()
        var watchedPids: Set<Int32> = []
        for (id, server) in servers.byID where server.pid > 0 {
            watchedPids.insert(server.pid)
            processes[id] = world.watch(pid: server.pid) { [weak self] in
                self?.processExited(id: id, pid: server.pid)
            }
        }
        for server in verifiedServers where server.pid > 0 && server.kernelProvidersSocket != nil {
            guard watchedPids.insert(server.pid).inserted else { continue }
            processes["provider:\(server.pid)"] = world.watch(pid: server.pid) { [weak self] in
                self?.verifiedProcessExited(pid: server.pid)
            }
        }
    }

    /// Watches the Jupyter runtime directory (#883): a server that starts
    /// or stops writes or removes its info file there, so the check reads
    /// it again rather than waiting for a window to.
    private func watchRuntimeDirectory() {
        guard runtime == nil else { return }
        infoFiles = world.infoFileDates()
        runtime = world.watchRuntimeDirectory { [weak self] in self?.runtimeChanged() }
    }

    /// A write in the runtime directory: after the writes that come with it
    /// (a file written, then renamed into place), a check — when the
    /// `jpserver-*.json` files or their dates changed. A kernel's own
    /// `kernel-*.json` write is no change, so a kernel running sends none.
    private func runtimeChanged() {
        debouncing?.cancel()
        debouncing = Task { [weak self, world] in
            try? await Task.sleep(for: world.debounce)
            guard !Task.isCancelled, let self else { return }
            let dates = world.infoFileDates()
            guard dates != self.infoFiles else { return }
            self.infoFiles = dates
            self.refresh()
        }
    }

    private func stopRuntimeWatch() {
        runtime?.cancel()
        runtime = nil
        infoFiles = [:]
        debouncing?.cancel()
        debouncing = nil
    }
}

/// What the app does about a stale background server (#1424), apart from
/// `ThisMacChecks`: counting its kernels.
enum StaleBackgroundServerKernels {
    /// A request's answer: the body and the HTTP status.
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)

    /// How many kernels the server lists at `GET /api/kernels`, with the
    /// token it wrote in its info file; nil on any error (no answer, not a
    /// 2xx, not a JSON array). `stale.url` is a trusted loopback address:
    /// `MenuBarServerDiscovery` checked it before naming the server.
    nonisolated static func count(
        of stale: StaleBackgroundServer,
        transport: Transport = { request in
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
            return (data, http.statusCode)
        }
    ) async -> Int? {
        var request = ServerEndpoint(base: stale.url, token: stale.token).request("api/kernels")
        request.timeoutInterval = 3
        do {
            let (data, status) = try await transport(request)
            return kernelCount(from: data, status: status)
        } catch {
            return nil
        }
    }

    /// The number of kernels in a `GET /api/kernels` answer, or nil when it
    /// isn't a 2xx with a JSON array.
    nonisolated static func kernelCount(from data: Data, status: Int) -> Int? {
        guard (200..<300).contains(status),
              let list = try? JSONSerialization.jsonObject(with: data) as? [Any]
        else { return nil }
        return list.count
    }
}

/// The alert that asks whether to restart a stale background server that may
/// have kernels running (#1424).
enum StaleServerPrompt {
    static func title(for stale: StaleBackgroundServer) -> String {
        switch stale.reason {
        case .versionChanged, .helperReplaced:
            "Restart the background server to finish updating?"
        case .kernelProvidersOff:
            "Restart the background server to offer the in-app kernels?"
        }
    }
    static let restartButton = "Restart Now"
    static let laterButton = "Later"

    /// The alert's text. `kernelCount` is nil when the kernels couldn't be
    /// listed.
    static func message(for stale: StaleBackgroundServer, kernelCount: Int?) -> String {
        let why: String
        switch stale.reason {
        case .versionChanged:
            why = "The background server is still running Ganymede \(stale.runningVersion) from before the update."
        case .helperReplaced:
            why = "The background server is still running an earlier build from before the update."
        case .kernelProvidersOff:
            why = "The background server started before Ganymede turned on the in-app kernels "
                + "(TypeScript and Python) in ganymede.toml."
        }
        let kernels: String
        switch kernelCount {
        case nil:
            kernels = "Kernels may be running on it; restarting stops them and clears their variables."
        case 1?:
            kernels = "1 kernel is running on it; restarting stops it and clears its variables."
        case let count?:
            kernels = "\(count) kernels are running on it; restarting stops them and clears their variables."
        }
        return why + " " + kernels + " Saved notebooks are not affected."
    }

    /// Shows the alert and answers whether to restart now. UI tests answer
    /// `Later` without showing it.
    @MainActor
    static func ask(_ stale: StaleBackgroundServer, kernelCount: Int?) -> Bool {
        if UITestHarness.isActive { return false }
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title(for: stale)
        alert.informativeText = message(for: stale, kernelCount: kernelCount)
        alert.addButton(withTitle: restartButton)
        alert.addButton(withTitle: laterButton)
        return alert.runModal() == .alertFirstButtonReturn
    }
}
#endif
