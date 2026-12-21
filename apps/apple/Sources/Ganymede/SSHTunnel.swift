import CoreFoundation
import Foundation
import Observation
import SwiftUI

/// Configuration for connecting to a remote machine's Ganymede server over an
/// SSH tunnel (#707). Equality drives reconnect decisions when a remote is
/// edited (non-transport fields like display name do not restart a live tunnel).
struct SSHTunnelConfig: Equatable, Hashable, Sendable {
    var remoteID: UUID
    var host: String
    var user: String
    var port: Int?
    var autoStartServer: Bool
    var startFolder: String?

    init(
        remoteID: UUID,
        host: String,
        user: String = "",
        port: Int? = nil,
        autoStartServer: Bool = false,
        startFolder: String? = nil
    ) {
        self.remoteID = remoteID
        self.host = host.trimmingCharacters(in: .whitespaces)
        self.user = user.trimmingCharacters(in: .whitespaces)
        self.port = port
        self.autoStartServer = autoStartServer
        self.startFolder = startFolder.flatMap(Remote.startFolderSetting)
    }

    init?(remote: Remote) {
        guard remote.usesSSHTunnel,
              let ssh = remote.ssh,
              ssh.isValid,
              let tunnel = remote.sshTunnel
        else { return nil }
        self.init(
            remoteID: remote.id,
            host: ssh.host,
            user: ssh.user,
            port: ssh.port,
            autoStartServer: tunnel.autoStartServer,
            startFolder: remote.resolvedStartFolder
        )
    }

    var isValid: Bool {
        Remote.SSH(host: host, user: user, port: port).isValid
            && Remote.isValidStartFolder(startFolder ?? "")
    }
}

/// A live local `127.0.0.1` port forward to a remote machine's loopback
/// `ganymede serve`, kept strictly in memory (#707). Never logs or formats
/// `token` in string descriptions.
struct SSHTunnelEndpoint: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Local loopback listener port on `127.0.0.1`.
    var localPort: Int
    /// Validated loopback host on the remote (`"127.0.0.1"` or `"::1"`).
    var remoteHost: String
    /// Loopback port of `ganymede serve` on the remote.
    var remotePort: Int
    /// Validated base path on the remote server (`"/"` or `"/prefix/"`).
    var basePath: String
    /// Auth token read over SSH; kept in memory only and passed to `ServerHost.addMachine`.
    var token: String
    /// Remote server's `root_dir`, if reported.
    var rootDir: String?
    /// Remote user's `$HOME` directory, if reported during discovery.
    var remoteHome: String? = nil

    /// The loopback URL mounted under `/machines/{id}/`. Always `127.0.0.1`.
    var localURL: String {
        if basePath == "/" || basePath.isEmpty {
            return "http://127.0.0.1:\(localPort)"
        }
        let trimmed = basePath.hasSuffix("/") ? String(basePath.dropLast()) : basePath
        return "http://127.0.0.1:\(localPort)\(trimmed)"
    }

    var description: String {
        "SSHTunnelEndpoint(127.0.0.1:\(localPort) -> \(remoteHost):\(remotePort), basePath: \(basePath), token: <redacted>)"
    }

    var debugDescription: String { description }
}

/// A running remote loopback Ganymede/Jupyter server discovered over SSH (#707).
/// Never exposes `token` in `description` or `debugDescription`.
struct SSHTunnelDiscoveredServer: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    /// Loopback host on the remote (`"127.0.0.1"` or `"::1"`).
    var remoteHost: String
    /// Loopback port on the remote (`1...65535`).
    var remotePort: Int
    /// Normalized base URL path starting with `"/"`.
    var basePath: String
    /// Auth token discovered over SSH (empty string when server has auth disabled).
    var token: String
    /// Remote `root_dir`, when reported.
    var rootDir: String?
    /// Remote user's `$HOME` directory, when reported.
    var remoteHome: String? = nil
    /// Remote server PID, when reported.
    var pid: Int?
    /// Remote `ganymede_version`, when reported.
    var ganymedeVersion: String?
    /// Remote `hostname` field from `jpserver-<pid>.json`, when reported.
    var hostname: String?

    var description: String {
        "SSHTunnelDiscoveredServer(\(remoteHost):\(remotePort)\(basePath), pid: \(pid.map(String.init) ?? "nil"), token: <redacted>)"
    }

    var debugDescription: String { description }
}

/// Result of running a fixed command over an SSH session.
struct SSHTunnelExecResult: Equatable, Sendable {
    var exitCode: Int
    var stdout: String
    var stderr: String
}

/// Live status of one SSH tunnel, shown in Settings › Remotes. Never holds tokens.
enum SSHTunnelStatus: Equatable, Sendable {
    case idle
    case connecting
    case startingServer
    case connected(localPort: Int)
    case reconnecting(attempt: Int, error: String?)
    case paused

    var summary: String {
        switch self {
        case .idle:
            return "Tunnel idle"
        case .connecting:
            return "Connecting over SSH…"
        case .startingServer:
            return "Starting ganymede serve…"
        case .connected:
            return "Tunnel connected"
        case .reconnecting(let attempt, let error):
            if let error, !error.isEmpty {
                return "Reconnecting (attempt \(attempt)): \(error)"
            }
            return "Reconnecting (attempt \(attempt))…"
        case .paused:
            return "Tunnel paused while in background"
        }
    }
}

/// Errors produced during SSH tunnel setup, discovery, or forwarding.
/// All messages are guaranteed free of server tokens.
enum SSHTunnelError: LocalizedError, Equatable, Sendable {
    case invalidConfig(String)
    case ganymedeNotFound
    case noRunningServer
    case serverStartFailed(String)
    case serverStartTimedOut
    case invalidDiscoveryOutput(String)
    case nonLoopbackServer(String)
    case connectionFailed(String)
    case forwardingFailed(String)
    case disconnected(String)

    var errorDescription: String? {
        switch self {
        case .invalidConfig(let detail):
            return "Invalid SSH tunnel configuration: \(detail)"
        case .ganymedeNotFound:
            return "ganymede was not found on the remote host. Install ganymede there or add it to PATH."
        case .noRunningServer:
            return "No running ganymede serve was found on the remote host."
        case .serverStartFailed(let detail):
            return detail.isEmpty
                ? "Could not start ganymede serve on the remote host."
                : "Could not start ganymede serve on the remote host: \(detail)"
        case .serverStartTimedOut:
            return "Started ganymede serve on the remote host, but it did not become ready in time."
        case .invalidDiscoveryOutput(let detail):
            return "Could not read remote server info: \(detail)"
        case .nonLoopbackServer(let host):
            return "Refused remote server on non-loopback address “\(host)”; SSH tunnels only forward to loopback."
        case .connectionFailed(let detail):
            return detail.isEmpty ? "Could not connect over SSH." : detail
        case .forwardingFailed(let detail):
            return detail.isEmpty ? "Could not open local SSH port forward." : detail
        case .disconnected(let detail):
            return detail.isEmpty ? "SSH tunnel disconnected." : detail
        }
    }
}

/// Fixed, shell-injection-safe commands executed on the remote over SSH (#707).
enum SSHTunnelCommands {
    /// Separator printed between `ganymede info --json` and each live
    /// `jpserver-<pid>.json` payload. Plain ASCII on its own line cannot appear
    /// inside valid JSON strings (which escape newlines).
    static let serverSeparator = "---GANYMEDE-SERVER-INFO---"

    /// Separator printed between `ganymede info --json` and the remote `$HOME`
    /// directory so `effectiveStartFolder` can match exact `--root-dir` paths.
    static let homeSeparator = "---GANYMEDE-HOME---"

    /// Standard user install locations appended to PATH for non-interactive SSH
    /// sessions (which often omit `~/.local/bin` and Homebrew paths) without
    /// shadowing binaries already present in the user's explicit `$PATH` and
    /// without adding a leading `:` (`.` search entry) when `$PATH` is empty.
    private static let pathExport =
        #"PATH="${PATH:+$PATH:}$HOME/.local/bin:/opt/homebrew/bin:/usr/local/bin:$HOME/.cargo/bin:/Applications/Ganymede.app/Contents/Helpers:/usr/bin:/bin"; export PATH"#

    /// Fixed read-only discovery command with zero dynamic interpolation, no
    /// embedded single quotes, no `!` (avoids `csh`/`tcsh` history expansion),
    /// and single-line POSIX `sh` syntax (safe across sh, bash, zsh, dash, csh,
    /// tcsh, and fish).
    ///
    /// Runs `ganymede info --json`, prints `$HOME`, then reads every live
    /// `jpserver-*.json` file in `runtime_dir` (checking `kill -0 "$pid"` so
    /// stale files are skipped).
    static let discoverCommand: String = {
        let loopBody = [
            #"[ -f "$f" ] || continue"#,
            #"base=${f##*/}"#,
            #"pid=${base#jpserver-}"#,
            #"pid=${pid%.json}"#,
            #"[ "$pid" -gt 0 ] 2>/dev/null || continue"#,
            #"kill -0 "$pid" 2>/dev/null || continue"#,
            #"printf "\n\#(serverSeparator)\n""#,
            #"cat "$f""#,
            #"printf "\n""#,
        ].joined(separator: "; ")
        let body = [
            pathExport,
            #"command -v ganymede >/dev/null 2>&1 || exit 127"#,
            #"info=$(ganymede info --json) || exit $?"#,
            #"printf "%s\n" "$info""#,
            #"printf "\n\#(homeSeparator)\n%s\n" "$HOME""#,
            #"rdir=$(ganymede info | sed -n "s/^runtime dir[[:space:]]*//p" | head -n 1)"#,
            #"if [ -n "$rdir" ] && [ -d "$rdir" ]; then for f in "$rdir"/jpserver-*.json; do \#(loopBody); done; fi"#,
        ].joined(separator: "; ")
        return "sh -c '\(body)'"
    }()

    /// Fixed detached `ganymede serve` starter. When `startFolder` is provided,
    /// it is strictly validated and passed as positional argument `$1` (never
    /// interpolated into the script body and never `eval`ed). Single-line POSIX
    /// `sh` with no `!` or embedded single quotes (safe across sh, bash, zsh,
    /// dash, csh, tcsh, and fish).
    static func startServerCommand(startFolder: String?) throws -> String {
        let body = [
            pathExport,
            #"command -v ganymede >/dev/null 2>&1 || exit 127"#,
            #"if [ -n "$1" ] && [ -d "$HOME/$1" ]; then nohup ganymede serve --ip 127.0.0.1 --port 0 --root-dir "$HOME/$1" </dev/null >/dev/null 2>&1 & else nohup ganymede serve --ip 127.0.0.1 --port 0 </dev/null >/dev/null 2>&1 & fi"#,
        ].joined(separator: "; ")
        let raw = startFolder?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if raw.isEmpty {
            return "sh -c '\(body)'"
        }
        guard Remote.isValidStartFolder(raw),
              let clean = Remote.startFolderSetting(raw),
              !containsControlCharacters(clean)
        else {
            throw SSHTunnelError.invalidConfig("Invalid start folder for remote auto-start.")
        }
        let escaped = try shellEscapeSingleQuoted(clean)
        return "sh -c '\(body)' _ \(escaped)"
    }

    /// Quotes `value` as a single literal argument safe in sh, bash, zsh, dash,
    /// csh, tcsh, and fish. Rejects control characters, backslashes, and `!`
    /// (which triggers history expansion inside single quotes in `csh`/`tcsh`).
    static func shellEscapeSingleQuoted(_ value: String) throws -> String {
        guard !containsControlCharacters(value),
              !value.contains("\\"),
              !value.contains("!")
        else {
            throw SSHTunnelError.invalidConfig("Value contains unsafe characters.")
        }
        let escaped = value.replacingOccurrences(of: "'", with: #"'"'"'"#)
        return "'\(escaped)'"
    }

    private static func containsControlCharacters(_ value: String) -> Bool {
        value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7F }
    }
}

/// Strictly parses `ganymede info --json` and `jpserver-*.json` payloads
/// returned over SSH, enforcing loopback-only targets and scrubbing secrets (#707).
enum SSHTunnelDiscovery {
    /// Marker written by the Mac app's embedded server info file (`AppMCP.appMarker`, #934),
    /// skipped on all platforms because it does not expose the embedded server's full token.
    static let embeddedAppMarker = "ganymede_app"

    /// Parses stdout from `SSHTunnelCommands.discoverCommand` (or a standalone
    /// `ganymede info --json` object that embeds server details directly).
    ///
    /// Returns `nil` when `ganymede info --json` parsed cleanly and no running
    /// server was reported. Throws on malformed JSON or when only non-loopback
    /// servers were advertised.
    static func parseDiscoveryOutput(_ output: String) throws -> SSHTunnelDiscoveredServer? {
        let normalized = output.replacingOccurrences(of: "\r\n", with: "\n")
        let parsed = splitOutput(normalized)
        let firstSegment = parsed.infoSegment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !firstSegment.isEmpty else {
            throw SSHTunnelError.invalidDiscoveryOutput("empty output from ganymede info")
        }
        guard let infoData = firstSegment.data(using: .utf8),
              let infoObject = try? JSONSerialization.jsonObject(with: infoData) as? [String: Any]
        else {
            throw SSHTunnelError.invalidDiscoveryOutput("ganymede info did not return a JSON object")
        }

        let remoteHome = parsed.remoteHome
        var validCandidates: [SSHTunnelDiscoveredServer] = []
        var rejectedNonLoopbackHost: String?

        func consider(_ dict: [String: Any]) {
            if strictBool(dict[embeddedAppMarker]) == true { return }
            switch parseServerObject(dict, remoteHome: remoteHome) {
            case .valid(let server):
                validCandidates.append(server)
            case .nonLoopback(let host):
                if rejectedNonLoopbackHost == nil { rejectedNonLoopbackHost = host }
            case .notAServer, .invalid:
                break
            }
        }

        // 1. Direct server info inside `ganymede info --json` (top-level or `server`/`servers`).
        if infoObject["url"] is String {
            consider(infoObject)
        }
        if let server = infoObject["server"] as? [String: Any] {
            consider(server)
        }
        if let servers = infoObject["servers"] as? [[String: Any]] {
            for entry in servers {
                consider(entry)
            }
        }

        // 2. Live `jpserver-<pid>.json` payloads appended after `serverSeparator`.
        for segment in parsed.serverSegments {
            let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty,
                  let data = trimmed.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else { continue }
            consider(object)
        }

        if let best = selectBestCandidate(from: validCandidates) {
            return best
        }
        if let host = rejectedNonLoopbackHost {
            throw SSHTunnelError.nonLoopbackServer(host)
        }
        return nil
    }

    /// Normalizes a loopback host (`127.0.0.1`, `localhost`, `::1`, `[::1]`)
    /// to the literal address to dial on the remote (`"127.0.0.1"` or `"::1"`).
    /// Returns `nil` for wildcard (`0.0.0.0`, `::`) or any non-loopback host.
    static func normalizeLoopbackHost(_ rawHost: String) -> String? {
        let lowered = ThisMacServer.normalize(rawHost.trimmingCharacters(in: .whitespaces))
        switch lowered {
        case "127.0.0.1", "localhost", "localhost.":
            return "127.0.0.1"
        case "::1":
            return "::1"
        default:
            return nil
        }
    }

    /// Validates and normalizes `base_url` (or URL path): must start with `"/"`,
    /// contain no query/fragment/backslash/control/whitespace characters, and
    /// contain no `.` or `..` segments.
    static func validateBasePath(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return "/" }
        guard raw.hasPrefix("/") else { return nil }
        guard !raw.contains("?"), !raw.contains("#"), !raw.contains("\\") else { return nil }
        guard raw.unicodeScalars.allSatisfy({ $0.value > 0x20 && $0.value != 0x7F }) else { return nil }
        let segments = raw.split(separator: "/", omittingEmptySubsequences: true)
        guard !segments.contains(where: { FolderEntry.isDotSegment(String($0)) }) else { return nil }
        if segments.isEmpty { return "/" }
        return "/" + segments.joined(separator: "/") + "/"
    }

    /// Scrubs any known secret tokens and URL/header token patterns from
    /// diagnostic strings so remote tokens can never leak to logs or UI alerts.
    static func scrub(_ text: String, tokens: [String] = []) -> String {
        var result = text
        for token in tokens where !token.isEmpty {
            result = result.replacingOccurrences(of: token, with: "<redacted>")
        }
        let patterns: [(String, String)] = [
            (#"(?i)([?&]token=)[^&\s'"`)]+"#, "$1<redacted>"),
            (#"(?i)(authorization:\s*token\s+)[^\s'"`)]+"#, "$1<redacted>"),
            (#"(?i)("token"\s*:\s*")[^"]+(")"#, "$1<redacted>$2"),
        ]
        for (pattern, replacement) in patterns {
            result = result.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count > 240 {
            return String(trimmed.prefix(240)) + "…"
        }
        return trimmed
    }

    private enum CandidateOutcome {
        case valid(SSHTunnelDiscoveredServer)
        case nonLoopback(String)
        case notAServer
        case invalid
    }

    private static func parseServerObject(
        _ dict: [String: Any], remoteHome: String?
    ) -> CandidateOutcome {
        guard let urlString = dict["url"] as? String, !urlString.isEmpty else {
            return .notAServer
        }
        if strictBool(dict["secure"]) == true {
            return .invalid
        }
        guard let components = URLComponents(string: urlString),
              components.scheme?.lowercased() == "http",
              let rawHost = components.host, !rawHost.isEmpty
        else {
            return .invalid
        }
        guard let remoteHost = normalizeLoopbackHost(rawHost) else {
            return .nonLoopback(rawHost)
        }
        let port = components.port ?? strictInt(dict["port"])
        guard let port, (1...65535).contains(port) else {
            return .invalid
        }
        let rawBasePath: String? = (dict["base_url"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? (components.path.isEmpty ? nil : components.path)
        guard let basePath = validateBasePath(rawBasePath) else {
            return .invalid
        }
        let tokenFromField = dict["token"] as? String
        let tokenFromQuery = components.queryItems?.first(where: { $0.name == "token" })?.value
        let token = (tokenFromField?.isEmpty == false ? tokenFromField : nil)
            ?? (tokenFromQuery?.isEmpty == false ? tokenFromQuery : nil)
            ?? ""
        let rootDir = (dict["root_dir"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let pid = strictInt(dict["pid"])
        let ganymedeVersion = (dict["ganymede_version"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let hostname = (dict["hostname"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return .valid(SSHTunnelDiscoveredServer(
            remoteHost: remoteHost,
            remotePort: port,
            basePath: basePath,
            token: token,
            rootDir: rootDir,
            remoteHome: remoteHome,
            pid: pid,
            ganymedeVersion: ganymedeVersion,
            hostname: hostname
        ))
    }

    /// Extracts a strict integer from a `JSONSerialization` value, rejecting
    /// JSON booleans (`true`/`false`) which Foundation bridges as `NSNumber`.
    private static func strictInt(_ value: Any?) -> Int? {
        guard let number = value as? NSNumber else { return nil }
        guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite, doubleValue.rounded() == doubleValue,
              doubleValue >= Double(Int.min), doubleValue <= Double(Int.max)
        else { return nil }
        return number.intValue
    }

    /// Extracts a strict JSON boolean, rejecting numeric `0`/`1`.
    private static func strictBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber else { return nil }
        guard CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func selectBestCandidate(
        from candidates: [SSHTunnelDiscoveredServer]
    ) -> SSHTunnelDiscoveredServer? {
        candidates.max { lhs, rhs in
            candidateSortKey(lhs) < candidateSortKey(rhs)
        }
    }

    private static func candidateSortKey(
        _ server: SSHTunnelDiscoveredServer
    ) -> (Int, Int, Int, Int) {
        let isGanymede = server.ganymedeVersion != nil ? 1 : 0
        let explicitLoopback: Int
        if let hostname = server.hostname {
            explicitLoopback = normalizeLoopbackHost(hostname) != nil ? 1 : 0
        } else {
            explicitLoopback = 1
        }
        let hasToken = server.token.isEmpty ? 0 : 1
        let pid = server.pid ?? 0
        return (isGanymede, explicitLoopback, hasToken, pid)
    }

    private struct SplitDiscoveryOutput {
        var infoSegment: String
        var remoteHome: String?
        var serverSegments: [String]
    }

    private static func splitOutput(_ output: String) -> SplitDiscoveryOutput {
        enum Section { case info, home, server }
        var section: Section = .info
        var infoLines: [String] = []
        var homeLines: [String] = []
        var serverSegments: [String] = []
        var currentServer: [String] = []

        for line in output.split(separator: "\n", omittingEmptySubsequences: false) {
            if line == SSHTunnelCommands.homeSeparator {
                if section == .server {
                    serverSegments.append(currentServer.joined(separator: "\n"))
                    currentServer = []
                }
                section = .home
            } else if line == SSHTunnelCommands.serverSeparator {
                if section == .server {
                    serverSegments.append(currentServer.joined(separator: "\n"))
                    currentServer = []
                }
                section = .server
            } else {
                switch section {
                case .info:
                    infoLines.append(String(line))
                case .home:
                    homeLines.append(String(line))
                case .server:
                    currentServer.append(String(line))
                }
            }
        }
        if section == .server {
            serverSegments.append(currentServer.joined(separator: "\n"))
        }
        let rawHome = homeLines
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
        return SplitDiscoveryOutput(
            infoSegment: infoLines.joined(separator: "\n"),
            remoteHome: rawHome,
            serverSegments: serverSegments
        )
    }
}

/// Capped exponential backoff schedule for SSH tunnel reconnects (#707).
enum SSHTunnelBackoff {
    static let firstRetrySeconds = 1.0
    static let maxBackoffSeconds = 30.0
    /// How long a tunnel must stay up before consecutive reconnect failures reset.
    static let stableResetDuration: Duration = .seconds(10)

    /// Wait duration after `failures` consecutive failures: 1s, 2s, 4s, 8s, 16s, 30s, 30s…
    static func delay(afterFailures failures: Int) -> Duration {
        guard failures > 0 else { return .seconds(firstRetrySeconds) }
        let steps = min(failures - 1, 6)
        let seconds = min(maxBackoffSeconds, firstRetrySeconds * Double(1 << steps))
        return .milliseconds(Int64((seconds * 1000).rounded()))
    }
}

/// An open SSH session capable of running discovery/start commands and opening
/// a local `127.0.0.1` port forward on the same SSH connection (#707).
protocol SSHTunnelSession: AnyObject, Sendable {
    /// Runs `command` over this SSH session and returns its exit code and output.
    func exec(_ command: String) async throws -> SSHTunnelExecResult
    /// Binds a local `127.0.0.1` ephemeral port forwarding to `remoteHost:remotePort`
    /// over this same SSH session, returning the bound local port.
    func startForward(remoteHost: String, remotePort: Int) async throws -> Int
    /// Invoked once when the underlying SSH session drops unexpectedly.
    var onDisconnect: (@Sendable (String?) -> Void)? { get set }
    /// Tears down the local listener and SSH session synchronously and idempotently.
    func close()
}

/// Opens SSH sessions for `SSHTunnelManager`; replaced by a fake in unit tests.
protocol SSHTunnelConnector: Sendable {
    func openSession(config: SSHTunnelConfig) async throws -> any SSHTunnelSession
}

/// Monotonic time and cancellable sleep; replaced by a deterministic fake in tests.
protocol SSHTunnelClock: Sendable {
    func now() -> Duration
    func sleep(for duration: Duration) async throws
}

struct SystemSSHTunnelClock: SSHTunnelClock {
    private static let origin = ContinuousClock.now

    func now() -> Duration {
        Self.origin.duration(to: ContinuousClock.now)
    }

    func sleep(for duration: Duration) async throws {
        try await Task.sleep(for: duration)
    }
}

/// Thread-safe one-shot signal for unexpected tunnel disconnects, preventing
/// lost wakeups if a session drops before `wait()` starts.
private final class DisconnectSignal: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    private var reason: String?
    private var continuation: CheckedContinuation<String?, Never>?

    func fire(_ reason: String?) {
        let cont: CheckedContinuation<String?, Never>? = lock.withLock {
            guard !fired else { return nil }
            fired = true
            self.reason = reason
            let c = continuation
            continuation = nil
            return c
        }
        cont?.resume(returning: reason)
    }

    func wait() async -> String? {
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
                let existing: (Bool, String?) = lock.withLock {
                    if fired {
                        return (true, reason)
                    }
                    continuation = cont
                    return (false, nil)
                }
                if existing.0 {
                    cont.resume(returning: existing.1)
                }
            }
        } onCancel: {
            self.fire(nil)
        }
    }
}

/// Manages active SSH tunnels for all remotes configured with `Remote.SSHTunnel`
/// (#707): discovery, optional auto-start, local `127.0.0.1` forwarding,
/// exponential-backoff reconnection, clean teardown before port release, and
/// iOS background pause/resume.
@MainActor
@Observable
final class SSHTunnelManager {
    /// Active local `127.0.0.1` tunnel endpoints by remote ID (strictly in memory).
    private(set) var endpoints: [UUID: SSHTunnelEndpoint] = [:]
    /// Live status per remote ID (never contains tokens).
    private(set) var statuses: [UUID: SSHTunnelStatus] = [:]
    /// Whether tunnels are paused (iOS background lifecycle).
    private(set) var isPaused = false

    /// Called synchronously on the main actor whenever `endpoints` changes.
    /// Always called with the dropped endpoint already cleared BEFORE the old
    /// local listening port is closed, so `ServerHost.removeMachine` runs first.
    @ObservationIgnored var onEndpointsChanged: (() -> Void)?
    /// Called when a tunnel becomes ready and mounted (so reachability rechecks immediately).
    @ObservationIgnored var onTunnelConnected: ((UUID) -> Void)?
    /// Called when a live tunnel drops unexpectedly (so reachability marks offline immediately).
    @ObservationIgnored var onTunnelDropped: ((UUID) -> Void)?

    @ObservationIgnored private let connector: any SSHTunnelConnector
    @ObservationIgnored private let clock: any SSHTunnelClock
    @ObservationIgnored private let autoStartPollInterval: Duration
    @ObservationIgnored private let autoStartTimeout: Duration
    @ObservationIgnored private let stableResetDuration: Duration
    @ObservationIgnored private let unhealthyGraceDuration: Duration

    private final class Worker {
        var config: SSHTunnelConfig
        var generation: Int
        var task: Task<Void, Never>?
        var session: (any SSHTunnelSession)?
        var disconnectSignal: DisconnectSignal?
        var connectedAt: Duration?
        var retryWaiter: CheckedContinuation<Void, Never>?

        init(config: SSHTunnelConfig, generation: Int) {
            self.config = config
            self.generation = generation
        }

        func wakeRetry() {
            let waiter = retryWaiter
            retryWaiter = nil
            waiter?.resume()
        }
    }

    @ObservationIgnored private var workers: [UUID: Worker] = [:]
    @ObservationIgnored private var nextGeneration = 0

    init(
        connector: any SSHTunnelConnector,
        clock: any SSHTunnelClock = SystemSSHTunnelClock(),
        autoStartPollInterval: Duration = .milliseconds(250),
        autoStartTimeout: Duration = .seconds(15),
        stableResetDuration: Duration = SSHTunnelBackoff.stableResetDuration,
        unhealthyGraceDuration: Duration = .seconds(5),
        initiallyPaused: Bool = false
    ) {
        self.connector = connector
        self.clock = clock
        self.autoStartPollInterval = autoStartPollInterval
        self.autoStartTimeout = autoStartTimeout
        self.stableResetDuration = stableResetDuration
        self.unhealthyGraceDuration = unhealthyGraceDuration
        self.isPaused = initiallyPaused
    }

    func endpoint(for id: UUID) -> SSHTunnelEndpoint? {
        endpoints[id]
    }

    func status(for id: UUID) -> SSHTunnelStatus {
        statuses[id] ?? .idle
    }

    /// The start folder for a tunneled remote's Files tab: `nil` when the
    /// discovered remote server is already rooted at `$HOME/<startFolder>`
    /// (for instance after auto-start with `--root-dir`), otherwise the
    /// configured relative `startFolder`.
    func effectiveStartFolder(for remote: Remote) -> String? {
        guard let configured = remote.resolvedStartFolder else { return nil }
        guard remote.usesSSHTunnel,
              let endpoint = endpoints[remote.id],
              let rootDir = endpoint.rootDir,
              let remoteHome = endpoint.remoteHome
        else { return configured }
        let normalizedRoot = Self.trimTrailingSlash(rootDir)
        let normalizedHome = Self.trimTrailingSlash(remoteHome)
        let expectedRoot = normalizedHome == "/" ? "/\(configured)" : "\(normalizedHome)/\(configured)"
        if normalizedRoot == expectedRoot {
            return nil
        }
        return configured
    }

    private static func trimTrailingSlash(_ path: String) -> String {
        var result = path
        while result.count > 1 && result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    /// Reconciles active tunnels with `remotes`: starts new tunnels, restarts
    /// tunnels whose SSH/tunnel config changed, tears down removed or disabled
    /// ones, and leaves unchanged live tunnels alone.
    func sync(remotes: [Remote]) {
        var desired: [UUID: SSHTunnelConfig] = [:]
        for remote in remotes {
            if let config = SSHTunnelConfig(remote: remote) {
                desired[remote.id] = config
            }
        }

        // Remove tunnels no longer configured.
        let removedIDs = workers.keys.filter { desired[$0] == nil }
        for id in removedIDs {
            teardownWorker(id, removeEntry: true)
        }

        // Start new tunnels or restart those whose transport config changed.
        for (id, config) in desired {
            if let existing = workers[id] {
                if existing.config == config {
                    if !isPaused && existing.task == nil {
                        nextGeneration += 1
                        let fresh = Worker(config: config, generation: nextGeneration)
                        workers[id] = fresh
                        startWorkerTask(fresh)
                    }
                    continue
                }
                teardownWorker(id, removeEntry: true)
            }
            nextGeneration += 1
            let worker = Worker(config: config, generation: nextGeneration)
            workers[id] = worker
            if isPaused {
                statuses[id] = .paused
            } else {
                startWorkerTask(worker)
            }
        }
    }

    /// Pauses all tunnels (iOS app entered background): unmounts every tunneled
    /// machine first, closes all active SSH sessions and local listeners, and
    /// cancels pending reconnect timers.
    func pauseAll() {
        guard !isPaused else { return }
        isPaused = true
        for id in Array(workers.keys) {
            teardownWorker(id, removeEntry: false)
            statuses[id] = .paused
        }
    }

    /// Resumes all configured tunnels (iOS app became active), resetting backoff.
    /// Allocates fresh `Worker` instances so stale tasks from before `pauseAll()`
    /// can never mutate live worker state.
    func resumeAll() {
        guard isPaused else { return }
        isPaused = false
        for (id, old) in workers {
            nextGeneration += 1
            let fresh = Worker(config: old.config, generation: nextGeneration)
            workers[id] = fresh
            startWorkerTask(fresh)
        }
    }

    /// Stops and cleans up all tunnels immediately (app quit or server stop).
    /// Preserves `isPaused` so a failed headless server start while backgrounded
    /// never unpauses tunnels without an active foreground scene (#1035).
    func stopAll() {
        for id in Array(workers.keys) {
            teardownWorker(id, removeEntry: true)
        }
    }

    /// Called when reachability checks see a mounted tunneled machine stop
    /// answering (e.g. remote `ganymede serve` restarted on a new port while
    /// SSH stayed up). Triggers a reconnect if outside the startup grace window.
    func reportUnhealthy(remoteID: UUID) {
        guard !isPaused,
              let worker = workers[remoteID],
              endpoints[remoteID] != nil,
              let connectedAt = worker.connectedAt
        else { return }
        let elapsed = clock.now() - connectedAt
        guard elapsed >= unhealthyGraceDuration else { return }
        worker.disconnectSignal?.fire("The remote Ganymede server stopped answering.")
    }

    /// Wakes a single tunnel out of backoff sleep so it retries immediately.
    func retryNow(remoteID: UUID) {
        guard !isPaused, let worker = workers[remoteID] else { return }
        worker.wakeRetry()
    }

    /// Wakes all backing-off tunnels (for example after adding an SSH key on iOS).
    func retryWaiting() {
        guard !isPaused else { return }
        for worker in workers.values {
            worker.wakeRetry()
        }
    }

    // MARK: - Private lifecycle

    private func teardownWorker(_ id: UUID, removeEntry: Bool) {
        guard let worker = workers[id] else {
            if removeEntry {
                statuses[id] = nil
                clearEndpoint(id)
            }
            return
        }
        nextGeneration += 1
        worker.generation = nextGeneration
        worker.task?.cancel()
        worker.task = nil
        worker.wakeRetry()
        worker.disconnectSignal?.fire(nil)
        worker.disconnectSignal = nil
        worker.connectedAt = nil
        // CRITICAL: unmount from ServerHost BEFORE closing the local listener
        // so the ephemeral local port can never be reused while still mounted.
        clearEndpoint(id)
        let session = worker.session
        worker.session = nil
        session?.close()
        if removeEntry {
            workers[id] = nil
            statuses[id] = nil
        }
    }

    private func clearEndpoint(_ id: UUID) {
        guard endpoints[id] != nil else { return }
        endpoints[id] = nil
        onEndpointsChanged?()
    }

    private func startWorkerTask(_ worker: Worker) {
        worker.task?.cancel()
        let generation = worker.generation
        let config = worker.config
        worker.task = Task { [weak self] in
            await self?.runLoop(worker: worker, config: config, generation: generation)
        }
    }

    private func isCurrent(_ worker: Worker, generation: Int) -> Bool {
        !Task.isCancelled && !isPaused && workers[worker.config.remoteID] === worker && worker.generation == generation
    }

    private func runLoop(worker: Worker, config: SSHTunnelConfig, generation: Int) async {
        let id = config.remoteID
        var consecutiveFailures = 0

        while isCurrent(worker, generation: generation) {
            statuses[id] = .connecting
            var session: (any SSHTunnelSession)?
            var discoveredToken = ""

            do {
                guard config.isValid else {
                    throw SSHTunnelError.invalidConfig("Invalid SSH host, user, port, or start folder.")
                }

                let opened = try await connector.openSession(config: config)
                session = opened
                guard isCurrent(worker, generation: generation) else {
                    opened.close()
                    return
                }
                worker.session = opened

                let signal = DisconnectSignal()
                worker.disconnectSignal = signal
                opened.onDisconnect = { reason in
                    signal.fire(reason)
                }

                // 1. Discover running server (or optionally start `ganymede serve`).
                let discovered = try await discoverOrStartServer(
                    session: opened,
                    config: config,
                    worker: worker,
                    generation: generation
                )
                discoveredToken = discovered.token
                guard isCurrent(worker, generation: generation) else {
                    opened.close()
                    return
                }

                // 2. Open local 127.0.0.1 port forward over the same SSH session.
                let localPort = try await opened.startForward(
                    remoteHost: discovered.remoteHost,
                    remotePort: discovered.remotePort
                )
                guard (1...65535).contains(localPort) else {
                    throw SSHTunnelError.forwardingFailed("SSH forward returned an invalid local port.")
                }
                guard isCurrent(worker, generation: generation) else {
                    opened.close()
                    return
                }

                // 3. Publish endpoint so AppModel mounts `/machines/{id}/`.
                let endpoint = SSHTunnelEndpoint(
                    localPort: localPort,
                    remoteHost: discovered.remoteHost,
                    remotePort: discovered.remotePort,
                    basePath: discovered.basePath,
                    token: discovered.token,
                    rootDir: discovered.rootDir,
                    remoteHome: discovered.remoteHome
                )
                let connectedAt = clock.now()
                worker.connectedAt = connectedAt
                endpoints[id] = endpoint
                statuses[id] = .connected(localPort: localPort)
                onEndpointsChanged?()
                onTunnelConnected?(id)

                // 4. Wait until the tunnel drops, reports unhealthy, or is torn down.
                let dropReason = await signal.wait()
                let elapsed = clock.now() - connectedAt

                // Unmount BEFORE closing local forward! Guard every worker mutation
                // with `isCurrent` so a stale generation can never affect a live worker.
                let wasCurrent = isCurrent(worker, generation: generation)
                if wasCurrent {
                    worker.connectedAt = nil
                    worker.disconnectSignal = nil
                    clearEndpoint(id)
                    onTunnelDropped?(id)
                }
                if worker.session === opened {
                    worker.session = nil
                }
                opened.close()
                session = nil

                guard wasCurrent else { return }

                if elapsed >= stableResetDuration {
                    consecutiveFailures = 0
                }
                consecutiveFailures += 1
                let scrubbedReason = dropReason.map {
                    SSHTunnelDiscovery.scrub($0, tokens: [discoveredToken])
                }
                statuses[id] = .reconnecting(attempt: consecutiveFailures, error: scrubbedReason)
                await sleepBackoff(
                    worker: worker,
                    generation: generation,
                    failures: consecutiveFailures
                )
            } catch {
                let stillCurrent = isCurrent(worker, generation: generation)
                if let active = session {
                    if stillCurrent {
                        clearEndpoint(id)
                    }
                    if worker.session === active {
                        worker.session = nil
                    }
                    active.close()
                }
                if stillCurrent {
                    worker.disconnectSignal = nil
                    worker.connectedAt = nil
                }

                guard stillCurrent else { return }

                consecutiveFailures += 1
                let message = SSHTunnelDiscovery.scrub(
                    error.localizedDescription,
                    tokens: [discoveredToken]
                )
                statuses[id] = .reconnecting(attempt: consecutiveFailures, error: message)
                await sleepBackoff(
                    worker: worker,
                    generation: generation,
                    failures: consecutiveFailures
                )
            }
        }
    }

    private func discoverOrStartServer(
        session: any SSHTunnelSession,
        config: SSHTunnelConfig,
        worker: Worker,
        generation: Int
    ) async throws -> SSHTunnelDiscoveredServer {
        if let found = try await discoverOnce(session: session) {
            return found
        }
        guard config.autoStartServer else {
            throw SSHTunnelError.noRunningServer
        }
        guard isCurrent(worker, generation: generation) else {
            throw CancellationError()
        }
        statuses[config.remoteID] = .startingServer
        let startCmd = try SSHTunnelCommands.startServerCommand(startFolder: config.startFolder)
        let startResult = try await session.exec(startCmd)
        if startResult.exitCode == 127 {
            throw SSHTunnelError.ganymedeNotFound
        }
        if startResult.exitCode != 0 {
            let detail = SSHTunnelDiscovery.scrub(startResult.stderr)
            throw SSHTunnelError.serverStartFailed(detail)
        }

        let deadline = clock.now() + autoStartTimeout
        while isCurrent(worker, generation: generation) {
            if let found = try await discoverOnce(session: session) {
                return found
            }
            let remaining = deadline - clock.now()
            if remaining <= .zero {
                throw SSHTunnelError.serverStartTimedOut
            }
            let wait = remaining < autoStartPollInterval ? remaining : autoStartPollInterval
            try await clock.sleep(for: wait)
        }
        throw CancellationError()
    }

    private func discoverOnce(
        session: any SSHTunnelSession
    ) async throws -> SSHTunnelDiscoveredServer? {
        let result = try await session.exec(SSHTunnelCommands.discoverCommand)
        if result.exitCode == 127 {
            throw SSHTunnelError.ganymedeNotFound
        }
        if result.exitCode != 0 {
            let detail = SSHTunnelDiscovery.scrub(result.stderr)
            throw SSHTunnelError.connectionFailed(
                detail.isEmpty ? "ganymede info exited with status \(result.exitCode)." : detail
            )
        }
        return try SSHTunnelDiscovery.parseDiscoveryOutput(result.stdout)
    }

    /// Sleeps for the exponential backoff delay, waking early on `retryNow` or cancellation.
    private func sleepBackoff(worker: Worker, generation: Int, failures: Int) async {
        let delay = SSHTunnelBackoff.delay(afterFailures: failures)
        var sleeper: Task<Void, Never>?
        await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                guard self.isCurrent(worker, generation: generation) else {
                    cont.resume()
                    return
                }
                worker.retryWaiter = cont
                sleeper = Task { [weak self, clock] in
                    try? await clock.sleep(for: delay)
                    await MainActor.run {
                        guard let self, self.isCurrent(worker, generation: generation) else { return }
                        worker.wakeRetry()
                    }
                }
            }
        } onCancel: {
            Task { @MainActor in
                // Safe because each generation owns a distinct `Worker` instance.
                worker.wakeRetry()
            }
        }
        sleeper?.cancel()
    }
}

/// Thread-safe lifecycle coordinator for an in-process SSH tunnel session
/// (used by `IOSSSHTunnelSession` on iOS, #707).
///
/// Guarantees:
/// - `handleParentClosed(reason:)` signals disconnect and aborts active `exec`
///   calls while keeping the local `127.0.0.1` listener bound until `close()`
///   is called (which `SSHTunnelManager` invokes strictly *after* unmounting
///   `/machines/{id}/` from `ServerHost`).
/// - New local connections immediately observe `isParentActive == false` and
///   are rejected without releasing the bound ephemeral port prematurely.
/// - Active `exec` abort handlers are unregistered upon completion rather than
///   accumulating on the parent channel's `closeFuture`.
final class IOSSessionLifecycle: @unchecked Sendable {
    private let lock = NSLock()
    private var parentClosed = false
    private var closed = false
    private var disconnectHandler: (@Sendable (String?) -> Void)?
    private var releaseListener: (@Sendable () -> Void)?
    private var nextExecID: UInt64 = 0
    private var activeExecs: [UInt64: @Sendable (Error) -> Void] = [:]

    var onDisconnect: (@Sendable (String?) -> Void)? {
        get { lock.withLock { disconnectHandler } }
        set { lock.withLock { disconnectHandler = newValue } }
    }

    var isParentActive: Bool {
        lock.withLock { !parentClosed && !closed }
    }

    var isClosed: Bool {
        lock.withLock { closed }
    }

    var activeExecCount: Int {
        lock.withLock { activeExecs.count }
    }

    /// Registers an in-flight `exec` abort callback. Returns `nil` if the
    /// session or parent SSH channel is already closed.
    func registerExec(_ abort: @escaping @Sendable (Error) -> Void) -> UInt64? {
        lock.withLock {
            guard !parentClosed, !closed else { return nil }
            nextExecID += 1
            activeExecs[nextExecID] = abort
            return nextExecID
        }
    }

    func unregisterExec(_ id: UInt64) {
        lock.withLock {
            _ = activeExecs.removeValue(forKey: id)
        }
    }

    /// Stores the closure that closes the bound `127.0.0.1` listener. Returns
    /// `false` if the parent channel or session already closed (caller should
    /// immediately release the new listener).
    func setListener(_ release: @escaping @Sendable () -> Void) -> Bool {
        let (accepted, previous): (Bool, (@Sendable () -> Void)?) = lock.withLock {
            guard !parentClosed, !closed else { return (false, nil) }
            let old = releaseListener
            releaseListener = release
            return (true, old)
        }
        guard accepted else { return false }
        previous?()
        return true
    }

    /// Called when the underlying SSH TCP channel closes unexpectedly. Keeps
    /// `releaseListener` bound until `close(closeParent:)` runs after unmount.
    func handleParentClosed(reason: String?) {
        let (execs, handler): ([@Sendable (Error) -> Void], (@Sendable (String?) -> Void)?) = lock.withLock {
            guard !parentClosed else { return ([], nil) }
            parentClosed = true
            let pending = Array(activeExecs.values)
            activeExecs.removeAll()
            let h = closed ? nil : disconnectHandler
            disconnectHandler = nil
            return (pending, h)
        }
        let scrubbed = reason.map { SSHTunnelDiscovery.scrub($0) }
        let error = SSHTunnelError.connectionFailed(scrubbed ?? "Disconnected.")
        for abort in execs {
            abort(error)
        }
        handler?(scrubbed)
    }

    /// Tears down the local listener and parent SSH channel idempotently.
    /// Called by `SSHTunnelManager` strictly after unmounting `/machines/{id}/`.
    func close(closeParent: () -> Void) {
        let (release, execs): ((@Sendable () -> Void)?, [@Sendable (Error) -> Void]) = lock.withLock {
            guard !closed else { return (nil, []) }
            closed = true
            disconnectHandler = nil
            let r = releaseListener
            releaseListener = nil
            let pending = Array(activeExecs.values)
            activeExecs.removeAll()
            return (r, pending)
        }
        let error = SSHTunnelError.disconnected("SSH session closed.")
        for abort in execs {
            abort(error)
        }
        release?()
        closeParent()
    }
}

/// Coordinates multi-window iPad background saves before suspending shared
/// SSH tunnels (#707): defers suspension until every in-flight scene save
/// finishes (including sibling scenes entering `.background` in the same
/// runloop turn) and skips suspension if any scene becomes `.active` first.
@MainActor
final class BackgroundTunnelSuspendCoordinator {
    private var pendingSaves = 0
    private var suspendRequested = false
    private var drainScheduled = false
    private let hasActiveScene: () -> Bool
    private let suspendTunnels: () -> Void
    private let scheduleDrain: (@escaping @MainActor () -> Void) -> Void

    init(
        hasActiveScene: @escaping () -> Bool,
        suspendTunnels: @escaping () -> Void,
        scheduleDrain: @escaping (@escaping @MainActor () -> Void) -> Void = { work in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { work() }
            }
        }
    ) {
        self.hasActiveScene = hasActiveScene
        self.suspendTunnels = suspendTunnels
        self.scheduleDrain = scheduleDrain
    }

    /// Marks the start of one scene's background save pass. Must be paired with
    /// exactly one `endBackgroundSave()` call.
    func beginBackgroundSave() {
        pendingSaves += 1
        suspendRequested = true
    }

    /// Marks the completion of one scene's background save pass. Schedules a
    /// next-turn drain when `pendingSaves` hits 0 so sibling scenes entering
    /// `.background` in the same runloop pass can register their saves first.
    func endBackgroundSave() {
        guard pendingSaves > 0 else { return }
        pendingSaves -= 1
        scheduleDrainIfReady()
    }

    /// Requests suspending shared SSH tunnels when a scene without its own
    /// notebook save pass (such as an iPad auxiliary `TerminalScene` or
    /// `EditorScene`) enters `.background` (#1066). Defers to the next runloop
    /// turn so sibling scenes entering `.background` in the same pass (or a
    /// dirty `EditorWindow` save in the same scene) can register their saves
    /// first, and waits if any save is already in flight.
    func sceneEnteredBackground() {
        suspendRequested = true
        scheduleDrainIfReady()
    }

    /// Cancels any pending tunnel suspension when any scene returns to `.active`.
    func sceneBecameActive() {
        suspendRequested = false
    }

    private func scheduleDrainIfReady() {
        guard pendingSaves == 0, suspendRequested, !drainScheduled else { return }
        drainScheduled = true
        scheduleDrain { [weak self] in
            self?.drain()
        }
    }

    private func drain() {
        drainScheduled = false
        guard pendingSaves == 0, suspendRequested else { return }
        suspendRequested = false
        if !hasActiveScene() {
            suspendTunnels()
        }
    }
}

/// Coordinates iOS foreground scene activation, background save suspension,
/// and headless local-server liveness checks (`AppModel.readyServer()`) so
/// background Shortcuts / App Intents can wake or restart the local server
/// without activating foreground scenes, cancelling pending background tunnel
/// suspension, or resuming SSH tunnels (#707, #1002, #1035).
@MainActor
final class IOSTunnelLifecycle {
    let tunnels: SSHTunnelManager
    let suspendCoordinator: BackgroundTunnelSuspendCoordinator
    let resumeGate: ServerResumeGate

    init(
        tunnels: SSHTunnelManager,
        resumeGate: ServerResumeGate? = nil,
        hasActiveScene: @escaping () -> Bool,
        scheduleDrain: @escaping (@escaping @MainActor () -> Void) -> Void = { work in
            DispatchQueue.main.async {
                MainActor.assumeIsolated { work() }
            }
        }
    ) {
        self.tunnels = tunnels
        self.resumeGate = resumeGate ?? ServerResumeGate()
        self.suspendCoordinator = BackgroundTunnelSuspendCoordinator(
            hasActiveScene: hasActiveScene,
            suspendTunnels: { [weak tunnels] in
                tunnels?.pauseAll()
            },
            scheduleDrain: scheduleDrain
        )
    }

    /// Marks the start of one scene's background save pass before tearing down
    /// shared SSH tunnels. Pair with `endBackgroundSave()`.
    func beginBackgroundSave() {
        suspendCoordinator.beginBackgroundSave()
    }

    /// Marks completion of one scene's background save pass; pauses shared SSH
    /// tunnels once every scene finishes saving and none is active.
    func endBackgroundSave() {
        suspendCoordinator.endBackgroundSave()
    }

    /// Requests pausing shared SSH tunnels when a scene without a notebook save
    /// pass (such as an iPad auxiliary `TerminalScene` or `EditorScene`) enters
    /// `.background` (#1066).
    func sceneEnteredBackground() {
        suspendCoordinator.sceneEnteredBackground()
    }

    /// Foreground scene activation (`scenePhase == .active`): cancels any
    /// pending background tunnel suspension and resumes paused SSH tunnels.
    func sceneBecameActive() {
        suspendCoordinator.sceneBecameActive()
        tunnels.resumeAll()
    }

    /// Foreground activation for an auxiliary iPad scene (`TerminalScene`,
    /// `EditorScene`): cancels pending background tunnel suspension, resumes
    /// paused SSH tunnels, ensures the local server is started if cold-launched
    /// directly into an auxiliary scene, and probes/restarts the local server if
    /// iOS closed its socket while suspended (#707, #1002, #1035, #1066).
    func auxiliarySceneBecameActive(
        startServerIfNeeded: @MainActor () -> Void,
        resumeServerIfNeeded: @escaping @MainActor () async -> Void
    ) {
        sceneBecameActive()
        startServerIfNeeded()
        Task { @MainActor in
            await resumeServerIfNeeded()
        }
    }

    /// Runs an asynchronous background save (such as a dirty `EditorWindow`
    /// document) while holding off shared SSH tunnel suspension until the save
    /// completes, times out, or its background task expires (#707, #1066).
    ///
    /// Calls `beginBackgroundSave()` synchronously before returning so a
    /// sibling or enclosing scene's `sceneEnteredBackground()` drain scheduled
    /// in the same runloop turn always observes the in-flight save.
    func runBackgroundSave(
        timeout: Duration = .seconds(4),
        beginTask: (@escaping @MainActor () -> Void) -> (@MainActor () -> Void) = { _ in {} },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        save: @escaping @MainActor () async -> Void
    ) {
        @MainActor
        final class BackgroundSaveGate {
            private var didComplete = false
            var timeoutTask: Task<Void, Never>?
            var endTask: (@MainActor () -> Void)?
            private weak var lifecycle: IOSTunnelLifecycle?

            init(lifecycle: IOSTunnelLifecycle) {
                self.lifecycle = lifecycle
            }

            var isCompleted: Bool { didComplete }

            func finish() {
                guard !didComplete else { return }
                didComplete = true
                timeoutTask?.cancel()
                timeoutTask = nil
                lifecycle?.endBackgroundSave()
                let cleanup = endTask
                endTask = nil
                cleanup?()
            }
        }

        beginBackgroundSave()
        let gate = BackgroundSaveGate(lifecycle: self)
        let cleanup = beginTask { gate.finish() }
        if gate.isCompleted {
            cleanup()
            return
        }
        gate.endTask = cleanup
        gate.timeoutTask = Task { @MainActor in
            try? await sleep(timeout)
            gate.finish()
        }
        Task { @MainActor in
            await save()
            gate.finish()
        }
    }

    /// Headless embedded-server liveness check: probes the running local server
    /// and restarts it if iOS closed its socket while suspended, WITHOUT
    /// cancelling pending background suspension or resuming SSH tunnels.
    func resumeServerIfNeeded(
        serverURL: @MainActor () -> URL?,
        startsRequested: @escaping @MainActor () -> Int,
        isIdle: @escaping @MainActor () -> Bool,
        probe: @escaping @Sendable (URL) async -> Bool,
        restart: @escaping @MainActor () -> Void
    ) async {
        await resumeGate.resumeIfNeeded(
            serverURL: serverURL,
            startsRequested: startsRequested,
            isIdle: isIdle,
            probe: probe,
            restart: restart
        )
    }
}

/// Observes `scenePhase` on auxiliary iPad scenes (`TerminalScene`,
/// `EditorScene`) that share the app's SSH tunnels and embedded server without
/// owning notebook background saves (#1066).
///
/// Kept platform-neutral so `GanymedeTests` exercises the exact SwiftUI
/// `ViewModifier` and `.onChange(of: phase, initial: true)` transition logic
/// on macOS as well as iOS.
struct AuxiliarySceneTunnelLifecycleModifier: ViewModifier {
    @Environment(\.scenePhase) private var phase
    let onBecomeActive: @MainActor () -> Void
    let onEnterBackground: @MainActor () -> Void

    func body(content: Content) -> some View {
        content.onChange(of: phase, initial: true) { oldPhase, newPhase in
            Self.handlePhaseChange(
                from: oldPhase,
                to: newPhase,
                onBecomeActive: onBecomeActive,
                onEnterBackground: onEnterBackground
            )
        }
    }

    @MainActor
    static func handlePhaseChange(
        from oldPhase: ScenePhase,
        to newPhase: ScenePhase,
        onBecomeActive: @MainActor () -> Void,
        onEnterBackground: @MainActor () -> Void
    ) {
        if newPhase == .background, oldPhase != .background {
            onEnterBackground()
        }
        if newPhase == .active {
            onBecomeActive()
        }
    }
}

extension View {
    /// Observes `scenePhase` on an auxiliary scene using explicit lifecycle
    /// callbacks (shared by production iPad scenes and unit tests, #1066).
    func auxiliarySceneTunnelLifecycle(
        onBecomeActive: @escaping @MainActor () -> Void,
        onEnterBackground: @escaping @MainActor () -> Void
    ) -> some View {
        modifier(AuxiliarySceneTunnelLifecycleModifier(
            onBecomeActive: onBecomeActive,
            onEnterBackground: onEnterBackground
        ))
    }

    #if os(iOS) && !GANYMEDE_TESTS
    /// Observes `scenePhase` on auxiliary iPad scenes (`TerminalScene`,
    /// `EditorScene`) so SSH tunnels and the local server stay synchronized
    /// when only an auxiliary window is foregrounded or last to background (#1066).
    func auxiliarySceneTunnelLifecycle(model: AppModel) -> some View {
        auxiliarySceneTunnelLifecycle(
            onBecomeActive: {
                model.auxiliarySceneBecameActive()
            },
            onEnterBackground: {
                model.sceneEnteredBackground()
            }
        )
    }
    #endif
}

/// Observes `scenePhase` on `EditorWindow` to save a dirty `EditorDocument`
/// when entering `.background` (`oldPhase != .background`) through
/// `runBackgroundSave`, keeping shared SSH tunnels open until the write
/// completes or times out (#1066).
///
/// Kept platform-neutral so `GanymedeTests` exercises the exact `ViewModifier`
/// and guards against a real `EditorDocument` on both macOS and iOS.
struct EditorBackgroundSaveModifier: ViewModifier {
    @Environment(\.scenePhase) private var phase
    let document: EditorDocument
    let runBackgroundSave: (@escaping @MainActor () async -> Void) -> Void

    func body(content: Content) -> some View {
        content.onChange(of: phase) { oldPhase, newPhase in
            Self.handlePhaseChange(
                from: oldPhase,
                to: newPhase,
                document: document,
                runBackgroundSave: runBackgroundSave
            )
        }
    }

    @MainActor
    static func handlePhaseChange(
        from oldPhase: ScenePhase,
        to newPhase: ScenePhase,
        document: EditorDocument,
        runBackgroundSave: (@escaping @MainActor () async -> Void) -> Void
    ) {
        guard newPhase == .background, oldPhase != .background, document.dirty else { return }
        runBackgroundSave {
            _ = await document.save()
        }
    }
}

extension View {
    /// Saves a dirty `EditorDocument` when its scene enters `.background` using
    /// an explicit background-save runner (shared by `EditorWindow` and tests, #1066).
    func editorBackgroundSave(
        document: EditorDocument,
        runBackgroundSave: @escaping (@escaping @MainActor () async -> Void) -> Void
    ) -> some View {
        modifier(EditorBackgroundSaveModifier(
            document: document,
            runBackgroundSave: runBackgroundSave
        ))
    }

    #if os(iOS) && !GANYMEDE_TESTS
    /// Saves a dirty `EditorDocument` on iOS background transitions while
    /// holding off shared SSH tunnel teardown until the write completes or
    /// times out (#1066).
    func editorBackgroundSave(document: EditorDocument, model: AppModel) -> some View {
        editorBackgroundSave(document: document) { save in
            model.runBackgroundSave(name: "SaveEditorDocument", save: save)
        }
    }
    #endif
}

/// Bridges Swift `Task` cancellation into one or more concurrent in-flight
/// connection attempts (such as SwiftNIO's `HappyEyeballsConnector`, which
/// invokes `channelInitializer` once per concurrent IPv6/IPv4 attempt on
/// dual-stack hosts) (#707).
final class MultiChannelConnectCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var closeHandlers: [@Sendable () -> Void] = []

    var isCancelled: Bool { lock.withLock { cancelled } }
    var registeredCount: Int { lock.withLock { closeHandlers.count } }

    /// Registers a connecting channel's close closure. Returns `false` if
    /// cancellation already fired (the caller must close the channel at once).
    func register(_ close: @escaping @Sendable () -> Void) -> Bool {
        lock.withLock {
            guard !cancelled else { return false }
            closeHandlers.append(close)
            return true
        }
    }

    /// Marks cancelled and closes every registered channel outside the lock.
    func cancel() {
        let handlers: [@Sendable () -> Void] = lock.withLock {
            cancelled = true
            let existing = closeHandlers
            closeHandlers.removeAll()
            return existing
        }
        for close in handlers {
            close()
        }
    }

    /// Drops retained close closures once a connection succeeds.
    func clear() {
        lock.withLock {
            closeHandlers.removeAll()
        }
    }
}

/// Bridges Swift `Task` cancellation into an in-flight SSH `exec` channel (#707).
final class SSHExecCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    private var abortHandler: (@Sendable () -> Void)?

    var isCancelled: Bool { lock.withLock { cancelled } }

    /// Installs the abort callback. Returns `false` if cancellation already fired.
    func setAbort(_ abort: @escaping @Sendable () -> Void) -> Bool {
        lock.withLock {
            guard !cancelled else { return false }
            abortHandler = abort
            return true
        }
    }

    /// Marks cancelled and invokes the registered abort callback once.
    func cancel() {
        let fn: (@Sendable () -> Void)? = lock.withLock {
            cancelled = true
            let existing = abortHandler
            abortHandler = nil
            return existing
        }
        fn?()
    }

    /// Drops the abort callback once `exec` finishes normally.
    func clear() {
        lock.withLock { abortHandler = nil }
    }
}
