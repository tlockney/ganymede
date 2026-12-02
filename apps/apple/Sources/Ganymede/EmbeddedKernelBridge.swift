#if os(macOS)
import Darwin
import Foundation
import Security

// MARK: - Code Signing Identity & Requirement Helpers (#941, #1093)

/// Shared macOS code-signing identity and `csreq` requirement helpers used by
/// both `KernelProviderReservation` (#941) and `EmbeddedKernelBridge` (#1093)
/// without depending on `GanymedeFFI` or `DeviceBridge`.
enum CodeSigningIdentity {
    struct AppIdentity: Equatable, Sendable {
        let bundleIdentifier: String
        let teamIdentifier: String
    }

    /// Reads the running binary's signing identifier and Apple Developer team
    /// ID from `SecCodeCopySelf`. Returns `nil` on unsigned or ad-hoc-signed
    /// builds (which carry no team ID).
    static func current() -> AppIdentity? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else {
            return nil
        }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info
        ) == errSecSuccess,
              let dict = info as? [String: Any],
              let team = dict[kSecCodeInfoTeamIdentifier as String] as? String, !team.isEmpty,
              let identifier = dict[kSecCodeInfoIdentifier as String] as? String, !identifier.isEmpty
        else { return nil }
        return AppIdentity(bundleIdentifier: identifier, teamIdentifier: team)
    }

    /// Formats a macOS `csreq` code requirement matching a Developer ID signed
    /// app with `bundleIdentifier` and `teamIdentifier`. Returns `nil` when
    /// either value is absent, empty, or contains characters that are not
    /// valid in an identifier or team ID (preventing requirement injection).
    static func developerIDRequirement(
        bundleIdentifier: String?, teamIdentifier: String?
    ) -> String? {
        guard let bundleIdentifier, isValidIdentifier(bundleIdentifier),
              let teamIdentifier, isValidTeamIdentifier(teamIdentifier)
        else { return nil }
        return "identifier \"\(bundleIdentifier)\" and anchor apple generic"
            + " and certificate leaf[subject.OU] = \"\(teamIdentifier)\""
    }

    static func isValidIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "a" && scalar <= "z")
                || (scalar >= "A" && scalar <= "Z")
                || (scalar >= "0" && scalar <= "9")
                || scalar == "." || scalar == "-" || scalar == "_"
        }
    }

    static func isValidTeamIdentifier(_ value: String) -> Bool {
        guard !value.isEmpty else { return false }
        return value.unicodeScalars.allSatisfy { scalar in
            (scalar >= "A" && scalar <= "Z")
                || (scalar >= "a" && scalar <= "z")
                || (scalar >= "0" && scalar <= "9")
        }
    }
}

// MARK: - Socket Path & Directory Hygiene (#1093)

/// Deterministic, `sun_path`-safe socket path resolution shared by both
/// `Ganymede.app` (server) and `GanymedeMenuBar.app` (client) (#1093).
enum EmbeddedKernelBridgePath {
    /// macOS `sockaddr_un.sun_path` holds 104 bytes including the trailing NUL.
    static let maxSunPathBytes = 103
    /// Preferred socket filename inside the shared App Group container.
    static let preferredFileName = "ganymede-app-bridge.sock"
    /// Compact fallback filename inside the shared App Group container when a
    /// longer macOS username pushes `preferredFileName` past `maxSunPathBytes`.
    static let compactFileName = "bridge.sock"
    /// Upper bound on the private temp staging path (`".b-<pid>-<tag>/s"`)
    /// relative to the socket's parent directory, kept identical across both
    /// processes so server and client always resolve the exact same path.
    static let maxTempStagingRelativeBytes = 18

    /// Resolves the shared macOS App Group container URL from `Info.plist`'s
    /// `GanymedeAppGroup` key (pure `Foundation`, no `DeviceBridge` import).
    /// Returns `nil` in unsigned/test builds with no team prefix.
    static func appGroupContainerURL(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary,
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        containerLookup: (String) -> URL? = {
            FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
        }
    ) -> URL? {
        guard let id = infoDictionary?["GanymedeAppGroup"] as? String,
              !id.isEmpty,
              id != bundleIdentifier,
              !id.hasPrefix("com.")
        else { return nil }
        return containerLookup(id)
    }

    /// Computes the bridge socket path deterministically for both server and
    /// client, respecting macOS's 103-byte `sun_path` limit for both the final
    /// socket path and its private atomic staging path.
    ///
    /// Order:
    /// 1. `<containerURL>/ganymede-app-bridge.sock` if it fits in `sun_path`.
    /// 2. `<containerURL>/bridge.sock` if it fits in `sun_path`.
    /// 3. `<fallbackDirectory>/ganymede-app-bridge.sock` if provided and fits.
    /// 4. `nil` (refuse rather than silently truncating `sun_path`).
    static func socketURL(
        containerURL: URL?,
        fallbackDirectory: URL? = nil
    ) -> URL? {
        if let containerURL {
            if let preferred = fittingURL(in: containerURL, fileName: preferredFileName) {
                return preferred
            }
            if let compact = fittingURL(in: containerURL, fileName: compactFileName) {
                return compact
            }
        }
        if let fallbackDirectory {
            if let fallback = fittingURL(in: fallbackDirectory, fileName: preferredFileName) {
                return fallback
            }
            if let compactFallback = fittingURL(in: fallbackDirectory, fileName: compactFileName) {
                return compactFallback
            }
        }
        return nil
    }

    /// Default socket path for production `Ganymede.app` and `GanymedeMenuBar.app`.
    /// Requires a signed App Group container; falls back to `AppMCP.runtimeDirectory()`
    /// only when the App Group container path itself exceeds macOS's `sun_path` limit.
    static func defaultSocketURL() -> URL? {
        guard let container = appGroupContainerURL() else { return nil }
        return socketURL(containerURL: container, fallbackDirectory: AppMCP.runtimeDirectory())
    }

    /// Verifies that `directory` exists (not a symlink), is owned by `expectedUID`,
    /// and has no group or other write bits (`(mode & 0o022) == 0`).
    static func isPrivateDirectory(_ directory: URL, expectedUID: uid_t = getuid()) -> Bool {
        var st = stat()
        guard lstat(directory.path, &st) == 0 else { return false }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { return false }
        guard st.st_uid == expectedUID else { return false }
        guard (st.st_mode & 0o022) == 0 else { return false }
        return true
    }

    /// Verifies that `socketURL` is a Unix domain socket (not a symlink), owned
    /// by `expectedUID`, with owner-only permissions (`0600`, no group/other bits).
    static func isPrivateSocket(_ socketURL: URL, expectedUID: uid_t = getuid()) -> Bool {
        var st = stat()
        guard lstat(socketURL.path, &st) == 0 else { return false }
        guard (st.st_mode & S_IFMT) == S_IFSOCK else { return false }
        guard st.st_uid == expectedUID else { return false }
        guard (st.st_mode & 0o077) == 0 else { return false }
        return true
    }

    private static func fittingURL(in directory: URL, fileName: String) -> URL? {
        let cleanDir = directory.standardizedFileURL
        let candidate = cleanDir.appendingPathComponent(fileName)
        let dirBytes = cleanDir.path.utf8.count
        let finalBytes = candidate.path.utf8.count
        let stagingBytes = dirBytes + 1 + maxTempStagingRelativeBytes
        guard finalBytes <= maxSunPathBytes, stagingBytes <= maxSunPathBytes else {
            return nil
        }
        return candidate
    }
}

// MARK: - Peer Verification (#1093)

/// Why an incoming connection to the embedded kernel bridge was rejected (#1093).
enum EmbeddedBridgePeerRejection: Error, Equatable, LocalizedError, Sendable {
    case unsignedHost
    case peerIdentityUnavailable
    case wrongUID(expected: uid_t, actual: uid_t)
    case invalidCodeRequirement
    case untrustedPeerSignature(OSStatus)

    var errorDescription: String? {
        switch self {
        case .unsignedHost:
            "Embedded kernel bridge is disabled on unsigned or ad-hoc builds."
        case .peerIdentityUnavailable:
            "Could not verify the connecting process identity."
        case .wrongUID(let expected, let actual):
            "Rejected bridge peer with UID \(actual) (expected \(expected))."
        case .invalidCodeRequirement:
            "Could not build macOS code requirement for bridge peer verification."
        case .untrustedPeerSignature(let status):
            "Rejected bridge peer whose code signature did not match (\(status))."
        }
    }
}

/// Verifies every accepted client on `EmbeddedKernelBridgeServer` before any
/// protocol bytes are read or written (#1093). Behind a protocol so unit tests
/// exercise wrong-UID, signature failure, and unsigned rejections cleanly.
protocol EmbeddedBridgePeerVerifier: Sendable {
    /// False on unsigned/ad-hoc builds where the bridge must stay disabled.
    var isEnabled: Bool { get }
    func verifyPeer(fileDescriptor fd: Int32) -> Result<Void, EmbeddedBridgePeerRejection>
}

/// Production macOS peer verifier using `getpeereid` + `LOCAL_PEERTOKEN` +
/// `SecCodeCopyGuestWithAttributes` + `SecCodeCheckValidity` against a
/// `SecRequirement` matching `Ganymede.app`'s Team ID and
/// `com.ganymede-server.Ganymede.MenuBar` (#1093).
struct CodeSignatureBridgePeerVerifier: EmbeddedBridgePeerVerifier {
    let expectedUID: uid_t
    let expectedBundleIdentifier: String
    let expectedTeamIdentifier: String?
    let readPeerUID: @Sendable (Int32) -> uid_t?
    let validatePeerCode: @Sendable (Int32, String) -> OSStatus

    init(
        expectedUID: uid_t = getuid(),
        expectedBundleIdentifier: String = MenuBarAgent.bundleIdentifier,
        expectedTeamIdentifier: String? = CodeSigningIdentity.current()?.teamIdentifier,
        readPeerUID: @escaping @Sendable (Int32) -> uid_t? = { CodeSignatureBridgePeerVerifier.systemPeerUID(for: $0) },
        validatePeerCode: @escaping @Sendable (Int32, String) -> OSStatus = {
            CodeSignatureBridgePeerVerifier.systemValidatePeerCode(fd: $0, requirementString: $1)
        }
    ) {
        self.expectedUID = expectedUID
        self.expectedBundleIdentifier = expectedBundleIdentifier
        self.expectedTeamIdentifier = expectedTeamIdentifier
        self.readPeerUID = readPeerUID
        self.validatePeerCode = validatePeerCode
    }

    var isEnabled: Bool {
        CodeSigningIdentity.developerIDRequirement(
            bundleIdentifier: expectedBundleIdentifier,
            teamIdentifier: expectedTeamIdentifier
        ) != nil
    }

    func verifyPeer(fileDescriptor fd: Int32) -> Result<Void, EmbeddedBridgePeerRejection> {
        guard let requirementString = CodeSigningIdentity.developerIDRequirement(
            bundleIdentifier: expectedBundleIdentifier,
            teamIdentifier: expectedTeamIdentifier
        ) else {
            return .failure(.unsignedHost)
        }
        guard let peerUID = readPeerUID(fd) else {
            return .failure(.peerIdentityUnavailable)
        }
        guard peerUID == expectedUID else {
            return .failure(.wrongUID(expected: expectedUID, actual: peerUID))
        }
        let status = validatePeerCode(fd, requirementString)
        guard status == errSecSuccess else {
            if status == errSecCSReqInvalid {
                return .failure(.invalidCodeRequirement)
            }
            return .failure(.untrustedPeerSignature(status))
        }
        return .success(())
    }

    static func systemPeerUID(for fd: Int32) -> uid_t? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0 else { return nil }
        return uid
    }

    /// Reads the peer's kernel `audit_token_t` via `LOCAL_PEERTOKEN` (avoiding
    /// PID-reuse races) and validates its live code signature against
    /// `requirementString` via `SecCodeCopyGuestWithAttributes` +
    /// `SecCodeCheckValidity`.
    static func systemValidatePeerCode(fd: Int32, requirementString: String) -> OSStatus {
        var token = audit_token_t()
        var tokenSize = socklen_t(MemoryLayout<audit_token_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERTOKEN, &token, &tokenSize) == 0,
              tokenSize == socklen_t(MemoryLayout<audit_token_t>.size)
        else {
            return errSecCSNoSuchCode
        }
        var requirement: SecRequirement?
        let reqStatus = SecRequirementCreateWithString(requirementString as CFString, [], &requirement)
        guard reqStatus == errSecSuccess, let requirement else {
            return errSecCSReqInvalid
        }
        let tokenData = withUnsafeBytes(of: &token) { Data($0) }
        let attributes = [kSecGuestAttributeAudit as String: tokenData] as CFDictionary
        var guestCode: SecCode?
        let guestStatus = SecCodeCopyGuestWithAttributes(nil, attributes, [], &guestCode)
        guard guestStatus == errSecSuccess, let guestCode else {
            return guestStatus
        }
        return SecCodeCheckValidity(guestCode, [], requirement)
    }
}

// MARK: - Wire Protocol & Framing (#1093)

/// Minimal non-secret kernel metadata returned over the embedded bridge.
/// Never carries the embedded server's session token or URL (#1093).
struct EmbeddedBridgeKernel: Codable, Equatable, Sendable {
    var id: String
    var name: String
    var notebook: String?
    var sessionPath: String?
    var state: String?

    init(
        id: String,
        name: String,
        notebook: String? = nil,
        sessionPath: String? = nil,
        state: String? = nil
    ) {
        self.id = id
        self.name = name
        self.notebook = notebook
        self.sessionPath = sessionPath
        self.state = state
    }

    init(from kernel: MenuBarKernel) {
        self.id = kernel.id
        self.name = kernel.name
        self.notebook = kernel.notebook
        self.sessionPath = kernel.sessionPath
        self.state = kernel.state
    }

    func toMenuBarKernel() -> MenuBarKernel {
        MenuBarKernel(
            id: id,
            name: name,
            notebook: notebook,
            sessionPath: sessionPath,
            state: state,
            endpoint: nil,
            isEmbeddedBridge: true
        )
    }
}

/// Snapshot of `Ganymede.app`'s foreground embedded server returned by `{"op":"list"}`.
/// Never contains any API token or secret (#1093).
struct EmbeddedBridgeListPayload: Codable, Equatable, Sendable {
    var pid: Int32
    var rootDir: String
    var version: String?
    var kernels: [EmbeddedBridgeKernel]
    var executions: [MenuBarExecution]?
}

/// Request sent by `GanymedeMenuBar.app` over the embedded bridge.
enum EmbeddedBridgeRequest: Equatable, Sendable {
    case list
    case action(action: MenuBarKernelAction, kernelID: String)
}

/// Response returned by `Ganymede.app` over the embedded bridge.
struct EmbeddedBridgeResponse: Codable, Equatable, Sendable {
    var ok: Bool
    var list: EmbeddedBridgeListPayload?
    var error: String?

    init(ok: Bool, list: EmbeddedBridgeListPayload? = nil, error: String? = nil) {
        self.ok = ok
        self.list = list
        self.error = error
    }
}

/// Errors raised while framing, decoding, or executing embedded bridge requests.
enum EmbeddedBridgeError: Error, Equatable, LocalizedError, Sendable {
    case frameTooLarge(maxBytes: Int)
    case invalidJSON
    case invalidRequest(String)
    case socketPathTooLong
    case insecureDirectory
    case insecureSocket
    case bridgeDisabled
    case ioFailed(String)
    case serverError(String)

    var errorDescription: String? {
        switch self {
        case .frameTooLarge(let maxBytes):
            "Embedded bridge frame exceeded \(maxBytes) bytes."
        case .invalidJSON:
            "Embedded bridge received invalid JSON."
        case .invalidRequest(let detail):
            "Invalid embedded bridge request: \(detail)"
        case .socketPathTooLong:
            "Embedded bridge socket path exceeds macOS sun_path limit."
        case .insecureDirectory:
            "Embedded bridge directory is missing or writable by other users."
        case .insecureSocket:
            "Embedded bridge socket failed ownership or permission checks."
        case .bridgeDisabled:
            "Embedded kernel bridge is disabled on unsigned builds."
        case .ioFailed(let detail):
            "Embedded kernel bridge I/O failed: \(detail)"
        case .serverError(let detail):
            detail
        }
    }
}

/// Bounded JSON-lines encoder/decoder for `EmbeddedKernelBridge` (#1093).
enum EmbeddedBridgeCodec {
    /// Maximum allowed byte length of a single JSON line (64 KiB).
    static let maxLineBytes = 64 * 1024

    private struct RawRequest: Codable {
        var op: String
        var action: String?
        var kernelID: String?

        enum CodingKeys: String, CodingKey {
            case op
            case action
            case kernelID = "kernel_id"
        }
    }

    static func encodeRequest(_ request: EmbeddedBridgeRequest) throws -> Data {
        let raw: RawRequest
        switch request {
        case .list:
            raw = RawRequest(op: "list", action: nil, kernelID: nil)
        case .action(let action, let kernelID):
            guard isValidKernelID(kernelID) else {
                throw EmbeddedBridgeError.invalidRequest("invalid kernel_id")
            }
            let actionName: String
            switch action {
            case .interrupt: actionName = "interrupt"
            case .restart: actionName = "restart"
            case .shutDown: actionName = "shut_down"
            }
            raw = RawRequest(op: "action", action: actionName, kernelID: kernelID)
        }
        return try encodeLine(raw)
    }

    static func decodeRequest(_ data: Data) throws -> EmbeddedBridgeRequest {
        guard data.count <= maxLineBytes else {
            throw EmbeddedBridgeError.frameTooLarge(maxBytes: maxLineBytes)
        }
        guard let raw = try? JSONDecoder().decode(RawRequest.self, from: data) else {
            throw EmbeddedBridgeError.invalidJSON
        }
        switch raw.op {
        case "list":
            return .list
        case "action":
            guard let kernelID = raw.kernelID, isValidKernelID(kernelID) else {
                throw EmbeddedBridgeError.invalidRequest("missing or invalid kernel_id")
            }
            let action: MenuBarKernelAction
            switch raw.action {
            case "interrupt": action = .interrupt
            case "restart": action = .restart
            case "shut_down": action = .shutDown
            default:
                throw EmbeddedBridgeError.invalidRequest("unknown action \(raw.action ?? "<none>")")
            }
            return .action(action: action, kernelID: kernelID)
        default:
            throw EmbeddedBridgeError.invalidRequest("unknown op \(raw.op)")
        }
    }

    static func encodeResponse(_ response: EmbeddedBridgeResponse) throws -> Data {
        try encodeLine(response)
    }

    static func decodeResponse(_ data: Data) throws -> EmbeddedBridgeResponse {
        guard data.count <= maxLineBytes else {
            throw EmbeddedBridgeError.frameTooLarge(maxBytes: maxLineBytes)
        }
        guard let decoded = try? JSONDecoder().decode(EmbeddedBridgeResponse.self, from: data) else {
            throw EmbeddedBridgeError.invalidJSON
        }
        return decoded
    }

    static func isValidKernelID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= 128 && !id.contains("/") && id != "." && id != ".."
    }

    private static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var data = try encoder.encode(value)
        data.append(UInt8(ascii: "\n"))
        guard data.count <= maxLineBytes else {
            throw EmbeddedBridgeError.frameTooLarge(maxBytes: maxLineBytes)
        }
        return data
    }

    /// Reads one newline-delimited frame from `fd` up to `maxBytes`.
    static func readLine(from fd: Int32, maxBytes: Int = maxLineBytes) throws -> Data {
        var result = Data()
        var chunk = [UInt8](repeating: 0, count: 1024)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                if let nlIndex = chunk.prefix(n).firstIndex(of: UInt8(ascii: "\n")) {
                    let needed = nlIndex
                    if result.count + needed > maxBytes {
                        throw EmbeddedBridgeError.frameTooLarge(maxBytes: maxBytes)
                    }
                    result.append(contentsOf: chunk[0..<needed])
                    return result
                }
                if result.count + n > maxBytes {
                    throw EmbeddedBridgeError.frameTooLarge(maxBytes: maxBytes)
                }
                result.append(contentsOf: chunk.prefix(n))
            } else if n == 0 {
                if result.isEmpty {
                    throw EmbeddedBridgeError.ioFailed("peer closed connection before sending a frame")
                }
                return result
            } else if errno == EINTR {
                continue
            } else {
                throw EmbeddedBridgeError.ioFailed(String(cString: strerror(errno)))
            }
        }
    }

    /// Writes all bytes in `data` to `fd`.
    static func writeAll(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let base = rawBuffer.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let n = Darwin.write(fd, base.advanced(by: offset), data.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    throw EmbeddedBridgeError.ioFailed(String(cString: strerror(errno)))
                }
            }
        }
    }

    static func configureSocketTimeouts(_ fd: Int32, seconds: Int = 3) {
        var nosigpipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }

    static func makeSockAddrUn(path: String) throws -> sockaddr_un {
        let utf8 = Array(path.utf8)
        guard utf8.count <= EmbeddedKernelBridgePath.maxSunPathBytes else {
            throw EmbeddedBridgeError.socketPathTooLong
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &addr.sun_path) { dest in
            dest.initializeMemory(as: UInt8.self, repeating: 0)
            for (idx, byte) in utf8.enumerated() {
                dest[idx] = byte
            }
        }
        return addr
    }
}

// MARK: - Bridge Server (hosted by Ganymede.app) (#1093)

/// Async request handler invoked by `EmbeddedKernelBridgeServer` inside
/// `Ganymede.app` after peer verification succeeds.
protocol EmbeddedKernelBridgeHandler: Sendable {
    func list() async throws -> EmbeddedBridgeListPayload
    func perform(_ action: MenuBarKernelAction, kernelID: String) async throws
}

/// Production handler that queries `Ganymede.app`'s embedded loopback server
/// internally (keeping the full embedded API token strictly inside `Ganymede.app`
/// and never transmitting it over the Unix socket) (#1093).
struct EmbeddedLoopbackBridgeHandler: EmbeddedKernelBridgeHandler {
    let endpoint: ServerEndpoint
    let rootDir: String
    let version: String?
    let pid: Int32
    let loadKernels: @Sendable (ServerEndpoint) async throws -> [MenuBarKernel]
    let loadExecutions: @Sendable (ServerEndpoint) async throws -> MenuBarExecutionsResult
    let sendAction: @Sendable (URLRequest) async throws -> Void

    init(
        endpoint: ServerEndpoint,
        rootDir: String,
        version: String?,
        pid: Int32 = getpid(),
        loadKernels: @escaping @Sendable (ServerEndpoint) async throws -> [MenuBarKernel] = {
            try await MenuBarController.loadKernels(from: [$0])
        },
        loadExecutions: @escaping @Sendable (ServerEndpoint) async throws -> MenuBarExecutionsResult = {
            try await MenuBarController.loadExecutions(
                from: [$0], limit: MenuBarController.defaultExecutionsLimit
            )
        },
        sendAction: @escaping @Sendable (URLRequest) async throws -> Void = {
            try await MenuBarController.sendAction($0)
        }
    ) {
        self.endpoint = endpoint
        self.rootDir = rootDir
        self.version = version
        self.pid = pid
        self.loadKernels = loadKernels
        self.loadExecutions = loadExecutions
        self.sendAction = sendAction
    }

    func list() async throws -> EmbeddedBridgeListPayload {
        // `MenuBarController.loadKernels` excludes in-app WKWebView kernels
        // (`cdp-browser`, Pyodide `python`, and `"provider": true`), and
        // `EmbeddedBridgeKernel(from:)` strips `endpoint` so the embedded token
        // never crosses the bridge.
        let kernels = try await loadKernels(endpoint).map(EmbeddedBridgeKernel.init(from:))
        let executions: [MenuBarExecution]?
        if case .loaded(let records) = try? await loadExecutions(endpoint) {
            executions = records
        } else {
            executions = nil
        }
        return EmbeddedBridgeListPayload(
            pid: pid,
            rootDir: rootDir,
            version: version,
            kernels: kernels,
            executions: executions
        )
    }

    func perform(_ action: MenuBarKernelAction, kernelID: String) async throws {
        guard EmbeddedBridgeCodec.isValidKernelID(kernelID) else {
            throw EmbeddedBridgeError.invalidRequest("invalid kernel_id")
        }
        let request = try MenuBarKernelAction.request(for: action, kernelID: kernelID, on: endpoint)
        try await sendAction(request)
    }
}

/// Authenticated mode-`0600` Unix domain socket server hosted by `Ganymede.app`
/// while its embedded server is running (#1093).
final class EmbeddedKernelBridgeServer: @unchecked Sendable {
    let socketURL: URL
    private let peerVerifier: any EmbeddedBridgePeerVerifier
    private let handler: any EmbeddedKernelBridgeHandler
    private let acceptQueue = DispatchQueue(label: "com.ganymede-server.Ganymede.embeddedBridge.accept")
    private let ioQueue = DispatchQueue(
        label: "com.ganymede-server.Ganymede.embeddedBridge.io",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let connectionLimit = DispatchSemaphore(value: 8)
    private let stateLock = NSLock()

    private var acceptSource: DispatchSourceRead?
    private var boundInode: (dev: dev_t, ino: ino_t)?
    private var isStopped = true

    init(
        socketURL: URL,
        peerVerifier: any EmbeddedBridgePeerVerifier = CodeSignatureBridgePeerVerifier(),
        handler: any EmbeddedKernelBridgeHandler
    ) {
        self.socketURL = socketURL.standardizedFileURL
        self.peerVerifier = peerVerifier
        self.handler = handler
    }

    deinit {
        stop()
    }

    /// Creates the socket atomically inside a `0700` private temp directory,
    /// sets mode `0600`, renames it to `socketURL`, and begins accepting
    /// peer-verified connections.
    func start() throws {
        stop()
        guard peerVerifier.isEnabled else {
            throw EmbeddedBridgeError.bridgeDisabled
        }

        let parentDir = socketURL.deletingLastPathComponent()
        let fm = FileManager.default
        if !fm.fileExists(atPath: parentDir.path) {
            try fm.createDirectory(
                at: parentDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
        guard EmbeddedKernelBridgePath.isPrivateDirectory(parentDir) else {
            throw EmbeddedBridgeError.insecureDirectory
        }

        // Stage inside a private 0700 temp subdirectory so the socket is never
        // visible at `socketURL` with wider permissions before `chmod 0600`.
        let nonce = String(format: "%04x", UInt16.random(in: 0...UInt16.max))
        let stagingDir = parentDir.appendingPathComponent(".b-\(getpid())-\(nonce)", isDirectory: true)
        let stagingSocket = stagingDir.appendingPathComponent("s")
        guard stagingSocket.path.utf8.count <= EmbeddedKernelBridgePath.maxSunPathBytes,
              socketURL.path.utf8.count <= EmbeddedKernelBridgePath.maxSunPathBytes
        else {
            throw EmbeddedBridgeError.socketPathTooLong
        }

        try fm.createDirectory(
            at: stagingDir,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? fm.removeItem(at: stagingDir) }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw EmbeddedBridgeError.ioFailed(String(cString: strerror(errno)))
        }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        let listenFlags = fcntl(fd, F_GETFL, 0)
        if listenFlags >= 0 {
            _ = fcntl(fd, F_SETFL, listenFlags | O_NONBLOCK)
        }
        var nosigpipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))

        var bound = false
        defer {
            if !bound {
                close(fd)
            }
        }

        var addr = try EmbeddedBridgeCodec.makeSockAddrUn(path: stagingSocket.path)
        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bindResult == 0 else {
            throw EmbeddedBridgeError.ioFailed(String(cString: strerror(errno)))
        }
        guard chmod(stagingSocket.path, 0o600) == 0 else {
            throw EmbeddedBridgeError.ioFailed(String(cString: strerror(errno)))
        }
        guard Darwin.listen(fd, 8) == 0 else {
            throw EmbeddedBridgeError.ioFailed(String(cString: strerror(errno)))
        }
        var st = stat()
        let inode: (dev: dev_t, ino: ino_t)? = lstat(stagingSocket.path, &st) == 0
            ? (st.st_dev, st.st_ino)
            : nil
        guard rename(stagingSocket.path, socketURL.path) == 0 else {
            throw EmbeddedBridgeError.ioFailed(String(cString: strerror(errno)))
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: acceptQueue)
        source.setEventHandler { [weak self] in
            self?.acceptPending(listenFD: fd)
        }
        source.setCancelHandler {
            close(fd)
        }

        stateLock.withLock {
            isStopped = false
            boundInode = inode
            acceptSource = source
        }
        bound = true
        source.resume()
    }

    /// Stops accepting connections and removes `socketURL` if it still matches
    /// this listener's inode.
    func stop() {
        let (source, inode): (DispatchSourceRead?, (dev: dev_t, ino: ino_t)?) = stateLock.withLock {
            if isStopped { return (nil, nil) }
            isStopped = true
            let s = acceptSource
            acceptSource = nil
            let i = boundInode
            boundInode = nil
            return (s, i)
        }
        source?.cancel()

        if let inode {
            var st = stat()
            if lstat(socketURL.path, &st) == 0, st.st_dev == inode.dev, st.st_ino == inode.ino {
                _ = unlink(socketURL.path)
            }
        }
    }

    private func acceptPending(listenFD: Int32) {
        while true {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR {
                    continue
                }
                break
            }
            _ = fcntl(clientFD, F_SETFD, FD_CLOEXEC)
            // Ensure accepted client socket is blocking with bounded timeouts.
            let cflags = fcntl(clientFD, F_GETFL, 0)
            if cflags >= 0, (cflags & O_NONBLOCK) != 0 {
                _ = fcntl(clientFD, F_SETFL, cflags & ~O_NONBLOCK)
            }
            EmbeddedBridgeCodec.configureSocketTimeouts(clientFD, seconds: 3)

            // Enforce concurrency cap so a local DoS cannot exhaust worker threads.
            guard connectionLimit.wait(timeout: .now()) == .success else {
                close(clientFD)
                continue
            }

            let verifier = peerVerifier
            let handler = self.handler
            let limit = connectionLimit
            let ioQueue = self.ioQueue
            // Perform blocking peer verification and socket read on the dedicated
            // GCD I/O queue so Swift's cooperative concurrency pool is never blocked.
            ioQueue.async {
                Self.handleConnection(
                    fd: clientFD,
                    verifier: verifier,
                    handler: handler,
                    ioQueue: ioQueue,
                    connectionLimit: limit
                )
            }
        }
    }

    private static func handleConnection(
        fd: Int32,
        verifier: any EmbeddedBridgePeerVerifier,
        handler: any EmbeddedKernelBridgeHandler,
        ioQueue: DispatchQueue,
        connectionLimit: DispatchSemaphore
    ) {
        let finish: @Sendable () -> Void = {
            close(fd)
            connectionLimit.signal()
        }

        // Authenticate peer BEFORE reading or writing any bytes.
        switch verifier.verifyPeer(fileDescriptor: fd) {
        case .success:
            break
        case .failure:
            finish()
            return
        }

        let request: EmbeddedBridgeRequest
        do {
            let line = try EmbeddedBridgeCodec.readLine(from: fd)
            request = try EmbeddedBridgeCodec.decodeRequest(line)
        } catch {
            if let errorData = try? EmbeddedBridgeCodec.encodeResponse(
                EmbeddedBridgeResponse(ok: false, error: error.localizedDescription)
            ) {
                try? EmbeddedBridgeCodec.writeAll(errorData, to: fd)
            }
            finish()
            return
        }

        // Dispatch async handler without blocking any GCD or cooperative thread,
        // bounded by an 8-second timeout, then write the response on `ioQueue`.
        Task.detached(priority: .userInitiated) {
            let response = await Self.executeWithTimeout(
                request: request, handler: handler, seconds: 8
            )
            ioQueue.async {
                defer { finish() }
                if let responseData = try? EmbeddedBridgeCodec.encodeResponse(response) {
                    try? EmbeddedBridgeCodec.writeAll(responseData, to: fd)
                }
            }
        }
    }

    private static func executeWithTimeout(
        request: EmbeddedBridgeRequest,
        handler: any EmbeddedKernelBridgeHandler,
        seconds: UInt64
    ) async -> EmbeddedBridgeResponse {
        await withTaskGroup(of: EmbeddedBridgeResponse?.self) { group in
            group.addTask {
                do {
                    switch request {
                    case .list:
                        let payload = try await handler.list()
                        return EmbeddedBridgeResponse(ok: true, list: payload)
                    case .action(let action, let kernelID):
                        try await handler.perform(action, kernelID: kernelID)
                        return EmbeddedBridgeResponse(ok: true)
                    }
                } catch {
                    return EmbeddedBridgeResponse(ok: false, error: error.localizedDescription)
                }
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
                return EmbeddedBridgeResponse(ok: false, error: "Request timed out.")
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first ?? EmbeddedBridgeResponse(ok: false, error: "Request timed out.")
        }
    }
}

// MARK: - Bridge Client (used by GanymedeMenuBar.app) (#1093)

/// Client interface used by `MenuBarController` / `GanymedeMenuBar.app` to
/// query and control non-in-app kernels on `Ganymede.app`'s embedded server.
protocol EmbeddedKernelBridgeClientProtocol: Sendable {
    /// Returns the embedded server's current payload, or `nil` when
    /// `Ganymede.app` is not running or the bridge socket is unavailable.
    func fetchEmbedded() async -> EmbeddedBridgeListPayload?
    /// Executes a kernel action on `Ganymede.app`'s embedded server via the bridge.
    func perform(_ action: MenuBarKernelAction, kernelID: String) async throws
}

/// Production Unix domain socket client for `EmbeddedKernelBridgeServer` (#1093).
struct UnixSocketEmbeddedBridgeClient: EmbeddedKernelBridgeClientProtocol {
    private static let ioQueue = DispatchQueue(
        label: "com.ganymede-server.Ganymede.embeddedBridge.clientIO",
        qos: .utility,
        attributes: .concurrent
    )

    let socketURLProvider: @Sendable () -> URL?
    let pollTimeoutSeconds: Int
    let actionTimeoutSeconds: Int

    init(
        socketURLProvider: @escaping @Sendable () -> URL? = { EmbeddedKernelBridgePath.defaultSocketURL() },
        pollTimeoutSeconds: Int = 3,
        actionTimeoutSeconds: Int = 9
    ) {
        self.socketURLProvider = socketURLProvider
        self.pollTimeoutSeconds = pollTimeoutSeconds
        self.actionTimeoutSeconds = actionTimeoutSeconds
    }

    func fetchEmbedded() async -> EmbeddedBridgeListPayload? {
        guard let url = socketURLProvider() else { return nil }
        let timeout = pollTimeoutSeconds
        return await withCheckedContinuation { continuation in
            Self.ioQueue.async {
                guard let response = try? Self.roundTrip(
                    .list, socketURL: url, timeoutSeconds: timeout
                ), response.ok else {
                    continuation.resume(returning: nil)
                    return
                }
                continuation.resume(returning: response.list)
            }
        }
    }

    func perform(_ action: MenuBarKernelAction, kernelID: String) async throws {
        guard let url = socketURLProvider() else {
            throw EmbeddedBridgeError.bridgeDisabled
        }
        let timeout = actionTimeoutSeconds
        let response: EmbeddedBridgeResponse = try await withCheckedThrowingContinuation { continuation in
            Self.ioQueue.async {
                do {
                    let result = try Self.roundTrip(
                        .action(action: action, kernelID: kernelID),
                        socketURL: url,
                        timeoutSeconds: timeout
                    )
                    continuation.resume(returning: result)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
        guard response.ok else {
            throw EmbeddedBridgeError.serverError(
                response.error ?? "Embedded server rejected kernel action."
            )
        }
    }

    static func roundTrip(
        _ request: EmbeddedBridgeRequest,
        socketURL: URL,
        timeoutSeconds: Int = 3
    ) throws -> EmbeddedBridgeResponse {
        let parentDir = socketURL.deletingLastPathComponent()
        guard EmbeddedKernelBridgePath.isPrivateDirectory(parentDir) else {
            throw EmbeddedBridgeError.insecureDirectory
        }
        guard EmbeddedKernelBridgePath.isPrivateSocket(socketURL) else {
            throw EmbeddedBridgeError.insecureSocket
        }

        let payload = try EmbeddedBridgeCodec.encodeRequest(request)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw EmbeddedBridgeError.ioFailed(String(cString: strerror(errno)))
        }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
        EmbeddedBridgeCodec.configureSocketTimeouts(fd, seconds: timeoutSeconds)

        var addr = try EmbeddedBridgeCodec.makeSockAddrUn(path: socketURL.path)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else {
            throw EmbeddedBridgeError.ioFailed(String(cString: strerror(errno)))
        }

        try EmbeddedBridgeCodec.writeAll(payload, to: fd)
        let responseLine = try EmbeddedBridgeCodec.readLine(from: fd)
        return try EmbeddedBridgeCodec.decodeResponse(responseLine)
    }
}
#endif
