#if os(macOS)
import Darwin
import Foundation
import Observation
import ServiceManagement

/// Constants for the persistent `GanymedeMenuBar.app` helper and its
/// `SMAppService` LaunchAgent (#1089, #1092).
enum MenuBarAgent {
    /// The LaunchAgent plist bundled in `Ganymede.app/Contents/Library/LaunchAgents/`.
    static let plistName = "com.ganymede-server.Ganymede.menubar.plist"
    /// The `Label` inside `plistName`.
    static let label = "com.ganymede-server.Ganymede.menubar"
    /// Bundle identifier of `GanymedeMenuBar.app`.
    static let bundleIdentifier = "com.ganymede-server.Ganymede.MenuBar"
    /// Bundle identifier of the enclosing `Ganymede.app`.
    static let mainAppBundleIdentifier = "com.ganymede-server.Ganymede"
    /// Relative path to `GanymedeMenuBar.app` inside `Ganymede.app`.
    static let helperRelativePath = "Contents/Helpers/GanymedeMenuBar.app"
    /// Relative path to the `Ganymede` executable inside `Ganymede.app`.
    static let mainExecutableRelativePath = "Contents/MacOS/Ganymede"
    /// `DistributedNotificationCenter` notification posted whenever either
    /// LaunchAgent's registration state changes so Settings and the menu bar
    /// helper stay synchronized in both directions.
    static let statusChangedNotification = Notification.Name(
        "com.ganymede-server.Ganymede.serviceStatusChanged"
    )
    /// `UserDefaults` flag set once the menu bar helper has been registered on
    /// first launch (or explicitly turned off by the user), preventing future
    /// launches of `Ganymede.app` from re-enabling it after **Quit Menu Bar**
    /// or toggling it off in Settings › General.
    static let didAutoRegisterKey = "menuBarAgentAutoRegistered"
}

/// The only LaunchAgents `--service-control` is permitted to inspect or manage.
/// Hardcoded so `--service-control` can never register or unregister arbitrary
/// plists (#1090, #1092).
enum ServiceAgentKind: String, CaseIterable, Equatable, Sendable {
    case server
    case menubar

    var plistName: String {
        switch self {
        case .server: BackgroundServer.plistName
        case .menubar: MenuBarAgent.plistName
        }
    }
}

/// Actions accepted by `Ganymede --service-control <action>` before AppKit
/// initializes (#1090, #1092).
enum ServiceControlAction: String, CaseIterable, Equatable, Sendable {
    case status = "status"
    case startServer = "start-server"
    case stopServer = "stop-server"
    case restartServer = "restart-server"
    case startMenuBar = "start-menubar"
    case stopMenuBar = "stop-menubar"
    case restartMenuBar = "restart-menubar"

    var isMutating: Bool {
        self != .status
    }
}

/// JSON-serializable representation of `SMAppService.Status`.
enum ServiceControlStatus: String, Codable, Equatable, Sendable {
    case enabled
    case requiresApproval
    case notRegistered
    case notFound
    case unknown

    init(_ status: SMAppService.Status) {
        switch status {
        case .enabled: self = .enabled
        case .requiresApproval: self = .requiresApproval
        case .notRegistered: self = .notRegistered
        case .notFound: self = .notFound
        @unknown default: self = .unknown
        }
    }

    var smStatus: SMAppService.Status {
        switch self {
        case .enabled: .enabled
        case .requiresApproval: .requiresApproval
        case .notRegistered: .notRegistered
        case .notFound: .notFound
        case .unknown: .notRegistered
        }
    }
}

/// Non-secret configuration summary read from `ganymede.toml` (via `GanymedeFFI`
/// inside `Ganymede.app`) and returned by `Ganymede --service-control` so
/// `GanymedeMenuBar.app` stays free of `GanymedeFFI` and never parses TOML (#1092).
struct ServiceControlConfigSummary: Equatable, Sendable {
    var mcpMode: MCPMode
    var tailnetShare: Bool
}

/// Structured JSON output printed by `Ganymede --service-control <action>`.
struct ServiceControlResponse: Codable, Equatable, Sendable {
    var action: String
    var ok: Bool
    var server: ServiceControlStatus
    var menubar: ServiceControlStatus
    var mcpMode: MCPMode?
    var tailnetShare: Bool?
    var error: String?

    init(
        action: String,
        ok: Bool,
        server: ServiceControlStatus,
        menubar: ServiceControlStatus,
        mcpMode: MCPMode? = nil,
        tailnetShare: Bool? = nil,
        error: String? = nil
    ) {
        self.action = action
        self.ok = ok
        self.server = server
        self.menubar = menubar
        self.mcpMode = mcpMode
        self.tailnetShare = tailnetShare
        self.error = error
    }
}

/// Low-level `SMAppService` operations behind a protocol so `--service-control`
/// and `MenuBarAgentController` are fully unit-testable without touching real
/// `launchd` or Login Items (#1092).
protocol ServiceControlBackend: Sendable {
    func status(for agent: ServiceAgentKind) -> SMAppService.Status
    func register(_ agent: ServiceAgentKind) throws
    /// Unregisters `agent` and waits for `launchd` teardown to complete so an
    /// immediate `register` (for `restart-server` / helper upgrades) does not
    /// race `launchd` or hit the 10-second `ThrottleInterval` (#1090).
    func unregister(_ agent: ServiceAgentKind) throws
}

/// Real `SMAppService` backend used by `Ganymede --service-control` and
/// `Ganymede.app`.
struct SystemServiceControlBackend: ServiceControlBackend {
    struct UnregisterTimeoutError: LocalizedError, Equatable {
        let plistName: String
        var errorDescription: String? {
            "Timed out waiting for launchd to unregister \(plistName)."
        }
    }

    private final class ErrorBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _error: Error?
        var error: Error? {
            get { lock.withLock { _error } }
            set { lock.withLock { _error = newValue } }
        }
    }

    let unregisterTimeout: TimeInterval

    init(unregisterTimeout: TimeInterval = 10) {
        self.unregisterTimeout = unregisterTimeout
    }

    private func service(for agent: ServiceAgentKind) -> SMAppService {
        SMAppService.agent(plistName: agent.plistName)
    }

    func status(for agent: ServiceAgentKind) -> SMAppService.Status {
        service(for: agent).status
    }

    func register(_ agent: ServiceAgentKind) throws {
        try service(for: agent).register()
    }

    func unregister(_ agent: ServiceAgentKind) throws {
        let svc = service(for: agent)
        let semaphore = DispatchSemaphore(value: 0)
        let box = ErrorBox()
        svc.unregister { error in
            box.error = error
            semaphore.signal()
        }
        let waitResult = semaphore.wait(timeout: .now() + unregisterTimeout)
        if waitResult == .timedOut {
            throw UnregisterTimeoutError(plistName: agent.plistName)
        }
        if let error = box.error {
            throw error
        }
    }
}

/// Headless CLI handler for `Ganymede --service-control <action>` (#1090, #1092).
///
/// Runs in `main.swift` before AppKit or SwiftUI initializes so the nested
/// `GanymedeMenuBar.app` helper can control `SMAppService` agents registered
/// under `Ganymede.app/Contents/Library/LaunchAgents/` with zero Dock bounce,
/// zero GUI window, and ~70 ms latency.
enum ServiceControlCLI {
    static let flag = "--service-control"

    enum ParseResult: Equatable, Sendable {
        case action(ServiceControlAction)
        case invalid(String)
    }

    /// Parses `CommandLine.arguments`.
    ///
    /// Returns `nil` when `flag` is not requested (normal GUI launch).
    /// When `flag` is present as `arguments[1]`, requires an exact valid
    /// `ServiceControlAction` with no extra unexpected arguments so malformed
    /// headless invocations fail closed rather than opening a GUI window.
    static func parse(arguments: [String]) -> ParseResult? {
        guard arguments.count >= 2, arguments[1] == flag else {
            return nil
        }
        guard arguments.count == 3 else {
            return .invalid(
                "Expected `\(flag) <action>` with one of: \(ServiceControlAction.allCases.map(\.rawValue).joined(separator: ", "))."
            )
        }
        guard let action = ServiceControlAction(rawValue: arguments[2]) else {
            return .invalid(
                "Unknown service-control action `\(arguments[2])`. Expected one of: \(ServiceControlAction.allCases.map(\.rawValue).joined(separator: ", "))."
            )
        }
        return .action(action)
    }

    /// Executes a parsed `--service-control` command against `backend`,
    /// returning the process exit code and JSON-encodable response.
    static func execute(
        _ parsed: ParseResult,
        backend: any ServiceControlBackend = SystemServiceControlBackend(),
        notify: () -> Void = postStatusChangedNotification,
        recordMenuBarOptOut: () -> Void = {
            UserDefaults.standard.set(true, forKey: MenuBarAgent.didAutoRegisterKey)
        },
        readConfig: () -> ServiceControlConfigSummary? = { nil }
    ) -> (exitCode: Int32, response: ServiceControlResponse) {
        switch parsed {
        case .invalid(let message):
            return (
                exitCode: 2,
                response: ServiceControlResponse(
                    action: "invalid",
                    ok: false,
                    server: ServiceControlStatus(backend.status(for: .server)),
                    menubar: ServiceControlStatus(backend.status(for: .menubar)),
                    error: message
                )
            )
        case .action(let action):
            do {
                switch action {
                case .status:
                    break
                case .startServer:
                    try backend.register(.server)
                case .stopServer:
                    try backend.unregister(.server)
                case .restartServer:
                    try restart(.server, backend: backend)
                case .startMenuBar:
                    try backend.register(.menubar)
                case .stopMenuBar:
                    try backend.unregister(.menubar)
                    // Mark explicit opt-out only after unregister succeeds so a
                    // later Ganymede.app launch respects Quit Menu Bar.
                    recordMenuBarOptOut()
                case .restartMenuBar:
                    try restart(.menubar, backend: backend)
                }
                if action.isMutating {
                    notify()
                }
                let config = readConfig()
                return (
                    exitCode: 0,
                    response: ServiceControlResponse(
                        action: action.rawValue,
                        ok: true,
                        server: ServiceControlStatus(backend.status(for: .server)),
                        menubar: ServiceControlStatus(backend.status(for: .menubar)),
                        mcpMode: config?.mcpMode,
                        tailnetShare: config?.tailnetShare,
                        error: nil
                    )
                )
            } catch {
                let config = readConfig()
                return (
                    exitCode: 1,
                    response: ServiceControlResponse(
                        action: action.rawValue,
                        ok: false,
                        server: ServiceControlStatus(backend.status(for: .server)),
                        menubar: ServiceControlStatus(backend.status(for: .menubar)),
                        mcpMode: config?.mcpMode,
                        tailnetShare: config?.tailnetShare,
                        error: error.localizedDescription
                    )
                )
            }
        }
    }

    /// Encodes `response` as compact UTF-8 JSON with sorted keys and a trailing newline.
    static func encode(_ response: ServiceControlResponse) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = (try? encoder.encode(response)) ?? Data("{\"ok\":false}".utf8)
        data.append(UInt8(ascii: "\n"))
        return data
    }

    /// Decodes a `ServiceControlResponse` from UTF-8 JSON bytes.
    static func decode(_ data: Data) -> ServiceControlResponse? {
        try? JSONDecoder().decode(ServiceControlResponse.self, from: data)
    }

    static func postStatusChangedNotification() {
        DistributedNotificationCenter.default().postNotificationName(
            MenuBarAgent.statusChangedNotification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }

    /// Restarts the background server so it reads `ganymede.toml` again (it
    /// reads it only when it starts), when its status is `.enabled`. Off or
    /// awaiting approval, there is no process to restart. Blocks while launchd
    /// tears the agent down, so call it off the main thread. Returns whether
    /// it restarted (#1297).
    static func restartServerIfEnabled(
        backend: any ServiceControlBackend = SystemServiceControlBackend()
    ) throws -> Bool {
        guard backend.status(for: .server) == .enabled else { return false }
        try restart(.server, backend: backend)
        return true
    }

    private static func restart(
        _ agent: ServiceAgentKind, backend: any ServiceControlBackend
    ) throws {
        let current = backend.status(for: agent)
        if current == .enabled || current == .requiresApproval {
            try backend.unregister(agent)
        }
        try backend.register(agent)
    }
}

/// Resolves the enclosing `Ganymede.app` bundle and executable from either
/// `Ganymede.app` itself or its nested `Contents/Helpers/GanymedeMenuBar.app`
/// helper (#1092).
enum ServiceControlLocator {
    /// Walks ancestor directories of `bundleURL` looking for a `.app` bundle
    /// that contains `Contents/MacOS/Ganymede` (excluding `GanymedeMenuBar.app`).
    static func enclosingMainAppURL(
        from bundleURL: URL = Bundle.main.bundleURL,
        fileManager: FileManager = .default
    ) -> URL? {
        var current = bundleURL.standardizedFileURL
        while true {
            if current.pathExtension == "app" {
                let executable = current.appendingPathComponent(
                    MenuBarAgent.mainExecutableRelativePath
                )
                if fileManager.isExecutableFile(atPath: executable.path) {
                    return current
                }
            }
            if current.path == "/" || current.path.isEmpty {
                return nil
            }
            let parent = current.deletingLastPathComponent().standardizedFileURL
            if parent.path == current.path {
                return nil
            }
            current = parent
        }
    }

    /// Resolves `Ganymede.app/Contents/MacOS/Ganymede` from `bundleURL`.
    static func enclosingMainAppExecutableURL(
        from bundleURL: URL = Bundle.main.bundleURL,
        fileManager: FileManager = .default
    ) -> URL? {
        guard let appURL = enclosingMainAppURL(from: bundleURL, fileManager: fileManager) else {
            return nil
        }
        return appURL.appendingPathComponent(MenuBarAgent.mainExecutableRelativePath)
    }
}

/// Client interface used by `GanymedeMenuBar.app` to delegate `SMAppService`
/// operations to `Ganymede.app/Contents/MacOS/Ganymede --service-control`
/// (#1090, #1092).
protocol ServiceControlClient: Sendable {
    func run(_ action: ServiceControlAction) async throws -> ServiceControlResponse
    /// Spawns `Ganymede --service-control stop-menubar` detached in its own
    /// process group so `launchd` terminating `GanymedeMenuBar.app`'s process
    /// group during `unregister` cannot race the child process (#1090).
    func spawnDetachedStopMenuBar() throws
}

/// Production `ServiceControlClient` that spawns the enclosing `Ganymede.app`
/// executable with `--service-control <action>`.
struct SubprocessServiceControl: ServiceControlClient {
    enum ClientError: LocalizedError, Equatable {
        case mainAppNotFound
        case timedOut(action: String)
        case launchFailed(String)
        case commandFailed(String)

        var errorDescription: String? {
            switch self {
            case .mainAppNotFound:
                "Could not locate Ganymede.app enclosing the menu bar helper."
            case .timedOut(let action):
                "Timed out waiting for Ganymede service control (\(action))."
            case .launchFailed(let message):
                "Couldn’t launch Ganymede service control: \(message)"
            case .commandFailed(let message):
                message
            }
        }
    }

    let executableURLProvider: @Sendable () -> URL?
    let timeoutSeconds: TimeInterval

    init(
        executableURLProvider: @escaping @Sendable () -> URL? = {
            ServiceControlLocator.enclosingMainAppExecutableURL()
        },
        timeoutSeconds: TimeInterval = 15
    ) {
        self.executableURLProvider = executableURLProvider
        self.timeoutSeconds = timeoutSeconds
    }

    func run(_ action: ServiceControlAction) async throws -> ServiceControlResponse {
        guard let executable = executableURLProvider() else {
            throw ClientError.mainAppNotFound
        }
        let timeout = timeoutSeconds
        return try await Task.detached(priority: .userInitiated) {
            try Self.runSync(executable: executable, action: action, timeoutSeconds: timeout)
        }.value
    }

    /// Spawns `Ganymede --service-control stop-menubar` in a new process group
    /// (`POSIX_SPAWN_SETPGROUP`, `pgroup = 0`) with stdio attached to `/dev/null`
    /// so `launchd` terminating this helper's process group cannot kill the
    /// unregister worker mid-flight (#1090).
    func spawnDetachedStopMenuBar() throws {
        guard let executable = executableURLProvider() else {
            throw ClientError.mainAppNotFound
        }
        try Self.posixSpawnDetached(
            executablePath: executable.path,
            arguments: [executable.path, ServiceControlCLI.flag, ServiceControlAction.stopMenuBar.rawValue]
        )
    }

    static func parseResponse(
        stdout: Data, stderr: Data, exitCode: Int32
    ) throws -> ServiceControlResponse {
        if let decoded = ServiceControlCLI.decode(stdout) {
            if exitCode == 0 && decoded.ok {
                return decoded
            }
            let message = decoded.error?.trimmingCharacters(in: .whitespacesAndNewlines)
            throw ClientError.commandFailed(
                (message?.isEmpty == false ? message! : nil)
                    ?? "Service control exited with status \(exitCode)."
            )
        }
        let errText = String(decoding: stderr, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let outText = String(decoding: stdout, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = !errText.isEmpty ? errText : (!outText.isEmpty ? outText : "exit status \(exitCode)")
        throw ClientError.commandFailed("Service control failed: \(detail)")
    }

    private final class DataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var _data = Data()
        var data: Data {
            get { lock.withLock { _data } }
            set { lock.withLock { _data = newValue } }
        }
    }

    private static func runSync(
        executable: URL, action: ServiceControlAction, timeoutSeconds: TimeInterval
    ) throws -> ServiceControlResponse {
        let process = Process()
        process.executableURL = executable
        process.arguments = [ServiceControlCLI.flag, action.rawValue]
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = outPipe
        process.standardError = errPipe

        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }

        do {
            try process.run()
        } catch {
            throw ClientError.launchFailed(error.localizedDescription)
        }

        // Drain stdout and stderr concurrently off the waiting thread so a full
        // pipe buffer can never deadlock the child process.
        let outBox = DataBox()
        let errBox = DataBox()
        let ioGroup = DispatchGroup()
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
            ioGroup.leave()
        }
        ioGroup.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            ioGroup.leave()
        }

        if done.wait(timeout: .now() + timeoutSeconds) == .timedOut {
            process.terminate()
            if done.wait(timeout: .now() + 2) == .timedOut, process.processIdentifier > 0 {
                _ = Darwin.kill(process.processIdentifier, SIGKILL)
                _ = done.wait(timeout: .now() + 1)
            }
            ioGroup.wait()
            throw ClientError.timedOut(action: action.rawValue)
        }
        ioGroup.wait()

        return try parseResponse(
            stdout: outBox.data,
            stderr: errBox.data,
            exitCode: process.terminationStatus
        )
    }

    private static func posixSpawnDetached(
        executablePath: String, arguments: [String]
    ) throws {
        var fileActions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&fileActions) == 0 else {
            throw ClientError.launchFailed("posix_spawn_file_actions_init failed")
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDOUT_FILENO, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&fileActions, STDERR_FILENO, "/dev/null", O_WRONLY, 0)

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            throw ClientError.launchFailed("posix_spawnattr_init failed")
        }
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)

        var cArgs: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs where ptr != nil { free(ptr) }
        }

        var pid: pid_t = 0
        let rc = executablePath.withCString { pathPtr in
            posix_spawn(&pid, pathPtr, &fileActions, &attr, &cArgs, environ)
        }
        guard rc == 0 else {
            throw ClientError.launchFailed(String(cString: strerror(rc)))
        }
    }
}

/// Cached `BackgroundServerService` adapter for `GanymedeMenuBar.app` (#1092).
///
/// Inside the nested helper, `SMAppService.agent(plistName:)` returns `.notFound`
/// because the plists live in the enclosing `Ganymede.app`. This adapter exposes
/// the last `SMAppService.Status` reported by `Ganymede --service-control status`
/// synchronously for `MenuBarController` while refreshes update it off the main thread.
final class CachedBackgroundServerService: BackgroundServerService, @unchecked Sendable {
    private let lock = NSLock()
    private var _status: SMAppService.Status

    init(initialStatus: SMAppService.Status = .notRegistered) {
        _status = initialStatus
    }

    var status: SMAppService.Status {
        lock.withLock { _status }
    }

    func updateStatus(_ newStatus: SMAppService.Status) {
        lock.withLock { _status = newStatus }
    }

    func register() throws {}
    func unregister() throws {}

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

/// Snapshot of a bundle's `Info.plist` version and executable inode captured at
/// process startup so `GanymedeMenuBar.app` can detect an in-place Sparkle
/// replacement on disk and exit cleanly for `launchd` (`KeepAlive: true`) to
/// relaunch the updated binary (#1092).
struct MenuBarBundleIdentity: Equatable, Sendable {
    var shortVersion: String?
    var buildVersion: String?
    var executableDevice: UInt64?
    var executableInode: UInt64?

    static func read(from bundleURL: URL = Bundle.main.bundleURL) -> MenuBarBundleIdentity? {
        let infoURL = bundleURL.appendingPathComponent("Contents/Info.plist")
        let info = NSDictionary(contentsOf: infoURL) as? [String: Any]
        let shortVersion = info?["CFBundleShortVersionString"] as? String
        let buildVersion = info?["CFBundleVersion"] as? String

        let exeName = (info?["CFBundleExecutable"] as? String) ?? "GanymedeMenuBar"
        let exeURL = bundleURL.appendingPathComponent("Contents/MacOS/\(exeName)")
        var st = stat()
        let hasStat = stat(exeURL.path, &st) == 0

        guard shortVersion != nil || buildVersion != nil || hasStat else {
            return nil
        }
        return MenuBarBundleIdentity(
            shortVersion: shortVersion,
            buildVersion: buildVersion,
            executableDevice: hasStat ? UInt64(UInt32(bitPattern: st.st_dev)) : nil,
            executableInode: hasStat ? UInt64(st.st_ino) : nil
        )
    }

    /// Returns `true` when the bundle on disk at `bundleURL` now differs in
    /// version or executable inode from this launch-time snapshot. Returns
    /// `false` if the bundle is temporarily unreadable mid-replacement.
    func hasChangedOnDisk(at bundleURL: URL = Bundle.main.bundleURL) -> Bool {
        guard let current = Self.read(from: bundleURL) else {
            return false
        }
        return current != self
    }
}

/// Decides when a change to the MCP settings queues a restart of the
/// background server (#1297). One restart waits at a time: asking again while
/// one is queued adds nothing, as the queued restart reads `ganymede.toml`
/// after the latest change. One already running has read it, so a request
/// then queues the next.
struct BackgroundServerRestartGate: Equatable {
    private(set) var queued = false

    /// Returns whether the caller should queue a restart: the background
    /// server is `.enabled` and none is queued yet.
    mutating func request(status: SMAppService.Status) -> Bool {
        guard status == .enabled, !queued else { return false }
        queued = true
        return true
    }

    /// The queued restart starts: later requests queue another.
    mutating func started() {
        queued = false
    }
}
#endif
