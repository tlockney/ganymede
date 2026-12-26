#if os(macOS)
import Darwin
import Foundation

/// Reads `launchctl print gui/<uid>/<label>` (#1424).
enum LaunchctlPrint {
    /// The job's running process: the first line whose trimmed text is
    /// `pid = <digits>`, as the job's own lines come before any nested
    /// dictionary's. Nil when there is no such line (the job is loaded but
    /// not running, or launchctl said `Could not find service`), or when it
    /// names pid 0. Nothing else is read: the output of a bundled
    /// (`SMAppService`) job may have no `program =` line, only `program
    /// identifier = Contents/Helpers/ganymede (mode: 2)`.
    static func pid(from output: String) -> Int32? {
        let prefix = "pid = "
        for line in output.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix(prefix) else { continue }
            let value = trimmed.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            guard !value.isEmpty, value.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { continue }
            if let parsed = Int32(value), parsed > 0 { return parsed }
            return nil
        }
        return nil
    }
}

/// What `launchctl print` said about the background server's job (#1441).
enum BackgroundServerJobState: Equatable, Sendable {
    /// `launchctl` completed and named the job's process.
    case running(pid: Int32)
    /// `launchctl` completed with status 0 and named no process, or with 113
    /// (`Could not find service`): the job is loaded with no process, or is
    /// not loaded.
    case notRunning
    /// `launchctl` couldn't run, timed out, was killed by a signal, or
    /// exited with a status other than 0 or 113: nothing is known.
    case unknown

    /// `launchctl print` exits 113 when the service isn't loaded, the normal
    /// not-loaded case.
    static let serviceNotFoundStatus: Int32 = 113

    /// The state a completed `launchctl print` run gives: status 0 reads the
    /// output; 113 is `.notRunning`; any other status, or a termination by
    /// signal, is `.unknown` (it says nothing about the job).
    init(exitStatus: Int32, reason: Process.TerminationReason, output: String) {
        guard reason == .exit else {
            self = .unknown
            return
        }
        switch exitStatus {
        case 0: self.init(launchctlOutput: output)
        case Self.serviceNotFoundStatus: self = .notRunning
        default: self = .unknown
        }
    }

    /// The state a successful `launchctl print` run's output gives.
    init(launchctlOutput output: String) {
        if let pid = LaunchctlPrint.pid(from: output) {
            self = .running(pid: pid)
        } else {
            self = .notRunning
        }
    }
}

/// What the background server's launchd job says about whether the running
/// process predates the installed app (#1424), behind a protocol so tests
/// answer without launchd or processes.
protocol BackgroundServerJobProbe: Sendable {
    /// The process launchd runs the background server job as, or that it runs
    /// none (`launchctl` exited 0 or 113), or that it couldn't be asked
    /// (`.unknown`: `launchctl` failed to run, timed out, was killed by a
    /// signal or exited with another status). Blocks (runs
    /// `launchctl`): call it off the main thread.
    func jobState() -> BackgroundServerJobState
    /// The path `pid` was launched from (`KERN_PROCARGS2`, standardized and
    /// symlink-resolved), or nil when it can't be read.
    func launchedPath(of pid: Int32) -> String?
    /// The path of the file `pid` runs now (`proc_pidpath`, standardized and
    /// symlink-resolved), or nil when the system can't give one: the file
    /// was unlinked.
    func livePath(of pid: Int32) -> String?
}

/// The system's answers: `launchctl print`, `KERN_PROCARGS2` and
/// `proc_pidpath`.
struct SystemBackgroundServerJobProbe: BackgroundServerJobProbe {
    /// How long `launchctl print` may run.
    var timeout: TimeInterval = 2
    /// The program that prints the job; tests substitute their own.
    var executable = URL(fileURLWithPath: "/bin/launchctl")
    /// Its arguments; nil means `print gui/<uid>/<label>`.
    var arguments: [String]? = nil

    func jobState() -> BackgroundServerJobState {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments ?? ["print", "gui/\(getuid())/\(BackgroundServer.label)"]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in exited.signal() }
        do {
            try process.run()
        } catch {
            return .unknown
        }
        // Read while it runs, so a full pipe can't stall it until the timeout.
        let collected = Collected()
        let reading = DispatchGroup()
        DispatchQueue.global().async(group: reading) {
            collected.set(output.fileHandleForReading.readDataToEndOfFile())
        }
        if exited.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            _ = reading.wait(timeout: .now() + 1)
            return .unknown
        }
        reading.wait()
        return BackgroundServerJobState(
            exitStatus: process.terminationStatus, reason: process.terminationReason,
            output: String(decoding: collected.get(), as: UTF8.self))
    }

    /// Bytes read on another thread.
    private final class Collected: @unchecked Sendable {
        private let lock = NSLock()
        private var data = Data()
        func set(_ value: Data) { lock.withLock { data = value } }
        func get() -> Data { lock.withLock { data } }
    }

    func launchedPath(of pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        return SystemThisMacProbe.launchedPath(pid)
    }

    func livePath(of pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        return SystemThisMacProbe.pidPath(pid)
    }
}

/// A live loopback server that could be the background server job's process
/// (#1424).
struct BackgroundServerStaleCandidate: Equatable, Sendable {
    var pid: Int32
    var url: URL
    var token: String
    var root: URL
    var version: String
    /// Whether its info file names a `kernel_providers_socket`.
    var hasKernelProvidersSocket: Bool
}

/// The background server's process when it predates the installed app
/// (#1424), or the setting that opens its kernel provider socket
/// (ganymede#1302).
struct StaleBackgroundServer: Equatable, Sendable {
    enum Reason: Equatable, Sendable {
        /// The server's version differs from the bundled tool's.
        case versionChanged
        /// Same version, but the process no longer runs the file at the
        /// bundled tool's path: an update or rebuild moved it aside or
        /// replaced it.
        case helperReplaced
        /// The process is current but has no kernel provider socket, and the
        /// app has just turned `[kernel_providers]` on (ganymede#1302).
        case kernelProvidersOff
    }

    var pid: Int32
    var url: URL
    var token: String
    var root: URL
    var runningVersion: String
    var bundledVersion: String?
    var reason: Reason

    /// The menu bar's restart item: `Restart to Update (v0.20.0 → v0.21.0)`,
    /// or `Restart to Update` when the versions don't tell the person
    /// anything.
    var restartTitle: String {
        switch reason {
        case .versionChanged:
            if let bundledVersion, !bundledVersion.isEmpty {
                return "Restart to Update (v\(runningVersion) → v\(bundledVersion))"
            }
            return "Restart to Update"
        case .helperReplaced:
            return "Restart to Update"
        // The menu bar's own scan never gives this reason.
        case .kernelProvidersOff:
            return "Restart Server"
        }
    }
}

/// The answer to "is the background server stale?" (#1441): a check that
/// couldn't tell is not the same as one that found it current.
enum StaleBackgroundServerCheck: Equatable, Sendable {
    case stale(StaleBackgroundServer)
    /// A completed check: launchd named this job pid (or none) and the
    /// process isn't stale. `hasKernelProvidersSocket` when the job's info
    /// file was read and names a provider socket (ganymede#1302).
    case notStale(jobPID: Int32?, hasKernelProvidersSocket: Bool = false)
    /// Couldn't tell: `launchctl` failed or timed out, or the job's info
    /// file or live server didn't pass.
    case unknown

    var stale: StaleBackgroundServer? {
        if case .stale(let server) = self { return server }
        return nil
    }
}

/// Whether the background server job's process is stale (#1424): launchd,
/// not the process's path or signature, names the job's process, since after
/// an app update the old process fails those checks.
enum BackgroundServerStaleness {
    /// Nil unless the job is this app's own helper: `hasTeam` (an unsigned or
    /// ad-hoc build never acts), `helperPath` is not empty, `jobPID` is among
    /// `candidates`' pids, and the process was launched from
    /// `helperPath` (another copy of the app, or a build elsewhere, never
    /// matches). Then `.versionChanged` when `bundledVersion` is known and
    /// differs from the candidate's, else `.helperReplaced` when the file the
    /// process runs now is not at `helperPath` (`livePath` differs or is nil:
    /// the update or rebuild moved the old binary aside or unlinked it),
    /// else `.kernelProvidersOff` when `wantsKernelProviders` and the
    /// candidate has no provider socket, else nil. An unknown bundled version
    /// never makes a server stale by itself.
    static func evaluate(
        jobPID: Int32?,
        candidates: [BackgroundServerStaleCandidate],
        bundledVersion: String?,
        helperPath: String?,
        hasTeam: Bool,
        launchedPath: String?,
        livePath: String?,
        wantsKernelProviders: Bool
    ) -> StaleBackgroundServer? {
        guard hasTeam, let helperPath, !helperPath.isEmpty,
              let jobPID, let candidate = candidates.first(where: { $0.pid == jobPID }),
              launchedPath == helperPath
        else { return nil }
        let running = candidate.version.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundled = bundledVersion?.trimmingCharacters(in: .whitespacesAndNewlines)
        let reason: StaleBackgroundServer.Reason
        if let bundled, !bundled.isEmpty, bundled != running {
            reason = .versionChanged
        } else if livePath != helperPath {
            reason = .helperReplaced
        } else if wantsKernelProviders, !candidate.hasKernelProvidersSocket {
            reason = .kernelProvidersOff
        } else {
            return nil
        }
        return StaleBackgroundServer(
            pid: candidate.pid, url: candidate.url, token: candidate.token, root: candidate.root,
            runningVersion: running,
            bundledVersion: (bundled?.isEmpty == false) ? bundled : nil,
            reason: reason)
    }
}

/// What the app does with a stale background server (#1424).
enum StaleServerAction: Equatable, Sendable {
    /// Restart it now: no kernel runs on it.
    case restart
    /// Ask first: kernels run on it, or the kernel list couldn't be read.
    case ask

    /// `kernelCount` is nil when the kernels couldn't be listed.
    static func decide(kernelCount: Int?) -> StaleServerAction {
        kernelCount == 0 ? .restart : .ask
    }
}
#endif
