import Foundation

/// A server info file the app has checked is this Mac's own Ganymede
/// (#883): `ThisMacVerifier` makes one from `jpserver-<pid>.json` only when
/// the process behind it is the app's own bundled helper. A place reads it
/// to know a remote is this Mac's, and where its notebooks are.
struct ThisMacServer: Equatable, Sendable {
    /// Synthetic mount id on the embedded server for the verified background
    /// server when local notebooks route through it (#954). Valid per
    /// `Place.isValidMachineID` and never collides with a `Remote`'s UUID.
    static let backgroundMountID = "this-mac"

    /// The server's process, `pid`.
    var pid: Int32
    /// Its `url`: `127.0.0.1` or `::1`, the literal the check accepted.
    var url: URL
    /// Its `token`, which the app sends the server.
    var token: String
    /// Its `root_dir`: the folder its notebooks' paths are under.
    var root: URL
    /// Its `ganymede_version`, which must be the app's own bundled one.
    var version: String
    /// Its `kernel_providers_socket`, when `[kernel_providers] enabled = true`
    /// is set on the background server (#941, tlockney/ganymede#983).
    var kernelProvidersSocket: String? = nil
    /// Optional server role from `jpserver-<pid>.json` (e.g. `"background"`
    /// when started with `--role background`, tlockney/ganymede#1059, #1091).
    var role: String? = nil

    /// The port the server listens on: its `url`'s.
    var port: Int? { url.port }

    /// Whether `host` is an address a server the app trusts may listen on,
    /// written as the literal it is: `127.0.0.1` or `::1` (with or without
    /// the brackets an IPv6 literal may have). A name is refused,
    /// `localhost` included: the app's token must go to the address whose
    /// socket the check looked at, and what a name resolves to is the
    /// system's to say (#883).
    static func isTrustedAddress(_ host: String) -> Bool {
        ["127.0.0.1", "::1"].contains(normalize(host))
    }

    /// Whether `host` is the `localhost` name (in any case, with or without a
    /// trailing dot), which points at this Mac but isn't a literal loopback
    /// address the verifier accepts (#887).
    static func isLocalhostName(_ host: String) -> Bool {
        let normalized = normalize(host)
        return normalized == "localhost" || normalized == "localhost."
    }

    /// Whether `host` points at this Mac (`127.0.0.1`, `::1`, or `localhost`):
    /// a remote on another computer returns false and shows no trust notice
    /// (#887).
    static func isLoopbackHost(_ host: String) -> Bool {
        isTrustedAddress(host) || isLocalhostName(host)
    }

    /// Whether `host` is a wildcard bind address (`0.0.0.0` or `::`), which
    /// listens on every interface (#887).
    static func isWildcardAddress(_ host: String) -> Bool {
        ["0.0.0.0", "::"].contains(normalize(host))
    }

    /// `host` as written, with the brackets an IPv6 literal may keep off
    /// and its case gone: `[::1]` and `::1` are one address, and a name is
    /// the same name in any case.
    static func normalize(_ host: String) -> String {
        var host = host.lowercased()
        if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
        return host
    }
}

/// Why a remote on a loopback address (`127.0.0.1`, `::1`, or `localhost`)
/// wasn't trusted as This Mac (#887): each case names the failed check in
/// `ThisMacVerifier` (or in matching the remote to a verified server) and
/// produces a one-line notice naming the failed check and what to do.
enum ThisMacTrustFailure: Equatable, Hashable, Sendable {
    /// The running app has no team in its code signature (a debug or ad-hoc
    /// build), so it trusts no server.
    case unsignedApp
    /// The running app has no signed bundled `ganymede` helper to verify
    /// against.
    case missingBundledHelper
    /// The remote's URL uses `localhost` instead of the literal loopback
    /// address (`127.0.0.1` or `[::1]`).
    case localhostURL
    /// No `jpserver-<pid>.json` info file in the Jupyter runtime directory
    /// matches this loopback port.
    case noServerInfo
    /// The matching info file's `pid` is no longer running.
    case processNotRunning
    /// The server process is not running from this app's bundled `ganymede`
    /// helper path (`Contents/Helpers/ganymede`).
    case wrongExecutablePath
    /// The server process isn't signed as this app's bundled `ganymede`
    /// helper (e.g. a `cargo install` or Homebrew `ganymede`).
    case wrongSignature
    /// The server listens on every interface (`0.0.0.0` or `::`) rather than
    /// `127.0.0.1` or `::1`.
    case wildcardBind
    /// The server's info file names `localhost` rather than a literal loopback
    /// address.
    case infoFileUsesLocalhost
    /// The server's info file names a non-loopback address.
    case nonLoopbackAddress
    /// The server process isn't holding a listening TCP socket on the expected
    /// loopback address and port.
    case notListening
    /// The server's info file has no token (e.g. started with `--no-token`).
    case missingToken
    /// The server's info file is missing `ganymede_version` or `root_dir`.
    case incompleteServerInfo
    /// The app couldn't read its bundled `ganymede` helper's version.
    case bundledVersionUnavailable
    /// The server's `ganymede_version` differs from the app's bundled helper.
    case versionMismatch(server: String, app: String)
    /// A verified server listens on the other loopback literal (`127.0.0.1`
    /// vs `[::1]`) on this port.
    case addressMismatch(serverHost: String)
    /// The remote's saved token doesn't match the local server's token.
    case tokenMismatch

    /// One-line notice for a machine window, naming the failed check and what
    /// to do (#887).
    var notice: String {
        switch self {
        case .unsignedApp:
            "Not trusted as This Mac: this app build isn’t signed — use a signed release build."
        case .missingBundledHelper:
            "Not trusted as This Mac: the bundled ganymede helper is missing — reinstall Ganymede."
        case .localhostURL:
            "Not trusted as This Mac: URL uses localhost — change it to 127.0.0.1 or [::1] in Settings › Remotes."
        case .noServerInfo:
            "Not trusted as This Mac: no local Ganymede server info file matches this port — start the bundled ganymede serve."
        case .processNotRunning:
            "Not trusted as This Mac: the local server process isn’t running — restart ganymede serve."
        case .wrongExecutablePath:
            "Not trusted as This Mac: server isn’t running from this app’s bundled helper — run the bundled ganymede."
        case .wrongSignature:
            "Not trusted as This Mac: server isn’t the app’s bundled ganymede — run the bundled helper instead."
        case .wildcardBind:
            "Not trusted as This Mac: server listens on every interface — restart it with --ip 127.0.0.1."
        case .infoFileUsesLocalhost:
            "Not trusted as This Mac: server info uses localhost instead of a literal address — restart with --ip 127.0.0.1."
        case .nonLoopbackAddress:
            "Not trusted as This Mac: server info names a non-loopback address — restart with --ip 127.0.0.1."
        case .notListening:
            "Not trusted as This Mac: server process isn’t listening on this loopback port — restart ganymede serve."
        case .missingToken:
            "Not trusted as This Mac: server has no token — restart ganymede serve with token auth enabled."
        case .incompleteServerInfo:
            "Not trusted as This Mac: server info is incomplete — update and restart ganymede serve."
        case .bundledVersionUnavailable:
            "Not trusted as This Mac: couldn’t read the bundled ganymede version — restart or reinstall Ganymede."
        case .versionMismatch(let server, let app):
            "Not trusted as This Mac: server is Ganymede \(server), app bundles \(app) — update or restart the server."
        case .addressMismatch(let serverHost):
            "Not trusted as This Mac: server listens on \(Self.displayHost(serverHost)) — update the URL in Settings › Remotes."
        case .tokenMismatch:
            "Not trusted as This Mac: remote token doesn’t match the local server — update it in Settings › Remotes."
        }
    }

    private static func displayHost(_ host: String) -> String {
        let normalized = ThisMacServer.normalize(host)
        return normalized.contains(":") ? "[\(normalized)]" : normalized
    }
}

/// One `jpserver-<pid>.json` file evaluated by `ThisMacVerifier` (#887):
/// either a verified `ThisMacServer`, or the failure reason and enough of the
/// file's fields to match it to a loopback remote on the same port.
struct ThisMacScanEntry: Equatable, Sendable {
    var verified: ThisMacServer?
    var url: URL
    var hostname: String?
    var port: Int
    var token: String
    var isRunning: Bool
    var failure: ThisMacTrustFailure?

    /// A verified server as a scan entry.
    init(verified server: ThisMacServer, hostname: String? = nil) {
        self.verified = server
        self.url = server.url
        self.hostname = hostname
        self.port = server.port ?? 0
        self.token = server.token
        self.isRunning = true
        self.failure = nil
    }

    /// An unverified info file with why it failed.
    init(
        url: URL, hostname: String? = nil, port: Int, token: String, isRunning: Bool,
        failure: ThisMacTrustFailure
    ) {
        self.verified = nil
        self.url = url
        self.hostname = hostname
        self.port = port
        self.token = token
        self.isRunning = isRunning
        self.failure = failure
    }

    /// Whether this entry could belong to a loopback remote at `remoteHost`
    /// (already normalized to `127.0.0.1` or `::1`): same host, `localhost`,
    /// or a wildcard bind.
    func matchesLoopbackHost(_ normalizedRemoteHost: String) -> Bool {
        if let host = url.host {
            let normalized = ThisMacServer.normalize(host)
            if normalized == normalizedRemoteHost
                || ThisMacServer.isLocalhostName(host)
                || ThisMacServer.isWildcardAddress(host)
            {
                return true
            }
        }
        if let hostname {
            return ThisMacServer.isWildcardAddress(hostname)
                || ThisMacServer.isLocalhostName(hostname)
                || ThisMacServer.normalize(hostname) == normalizedRemoteHost
        }
        return false
    }
}

/// What one scan of the Jupyter runtime directory found (#883, #912, #887):
/// any app-level failure (unsigned build, missing bundled helper), every
/// evaluated `jpserver-<pid>.json` entry (verified servers and per-file
/// failure reasons), and verified bundled helpers whose version differs from
/// the app's so launchd can restart them.
struct ThisMacScanResult: Equatable, Sendable {
    var appFailure: ThisMacTrustFailure?
    var entries: [ThisMacScanEntry]
    /// Verified bundled helpers whose version differs from the app's (#912).
    var mismatched: [ThisMacServer]

    init(
        verified: [ThisMacServer] = [],
        mismatched: [ThisMacServer] = [],
        appFailure: ThisMacTrustFailure? = nil,
        entries: [ThisMacScanEntry]? = nil
    ) {
        self.appFailure = appFailure
        self.entries = entries ?? verified.map { ThisMacScanEntry(verified: $0) }
        self.mismatched = mismatched
    }

    /// The servers that passed every check.
    var verified: [ThisMacServer] { entries.compactMap(\.verified) }
}
