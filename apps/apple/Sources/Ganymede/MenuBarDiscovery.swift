#if os(macOS)
import Darwin
import Foundation

/// Why a candidate `jpserver-<pid>.json` file in the Jupyter runtime directory
/// was skipped during menu bar discovery (#1091).
enum MenuBarInfoFileRejection: Error, Equatable, Sendable {
    case symlink
    case notRegularFile
    case wrongOwner
    case insecurePermissions
    case fileTooLarge
    case unreadable
    case invalidJSON
    case appEmbeddedServer
    case notGanymede
    case incompleteServerInfo
    case deadProcess
    case wildcardBind
    case nonLoopbackAddress
    case notListening
}

/// One rejected candidate info file recorded during a scan (#1091).
struct MenuBarDiscoveryRejection: Equatable, Sendable {
    var file: URL
    var reason: MenuBarInfoFileRejection
}

/// Filesystem hygiene checks for reading `jpserver-<pid>.json` and locating
/// companion `jpserver-<pid>-open.html` files (#1091), behind a protocol so
/// unit tests can also exercise ownership/permission edge cases deterministically.
protocol MenuBarFileSystem: Sendable {
    /// Reads a private server info file after verifying it is a regular file
    /// (not a symlink), owned by the current user, mode `0600` (no group/other
    /// bits), and within `MenuBarServerDiscovery.maxInfoFileBytes`.
    func readPrivateInfoFile(at url: URL) -> Result<Data, MenuBarInfoFileRejection>
    /// Returns `url` if it is a private regular companion file (e.g.
    /// `jpserver-<pid>-open.html`), else `nil`.
    func privateCompanionFile(at url: URL) -> URL?
}

/// POSIX implementation of `MenuBarFileSystem` using `open(..., O_NOFOLLOW |
/// O_NONBLOCK)` + `fstat` so symlink-swap and FIFO blocking cannot occur (#1091).
struct SystemMenuBarFileSystem: MenuBarFileSystem {
    var expectedUID: uid_t
    var maxBytes: Int64

    init(
        expectedUID: uid_t = getuid(),
        maxBytes: Int64 = MenuBarServerDiscovery.maxInfoFileBytes
    ) {
        self.expectedUID = expectedUID
        self.maxBytes = maxBytes
    }

    func readPrivateInfoFile(at url: URL) -> Result<Data, MenuBarInfoFileRejection> {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fd < 0 {
            if errno == ELOOP { return .failure(.symlink) }
            return .failure(.unreadable)
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0 else { return .failure(.unreadable) }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return .failure(.notRegularFile) }
        guard st.st_uid == expectedUID else { return .failure(.wrongOwner) }
        guard (st.st_mode & 0o077) == 0 else { return .failure(.insecurePermissions) }
        guard st.st_size <= maxBytes else { return .failure(.fileTooLarge) }

        var data = Data()
        let limit = Int(maxBytes)
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let remaining = (limit + 1) - data.count
            let chunk = min(buffer.count, remaining)
            let count = Darwin.read(fd, &buffer, chunk)
            if count > 0 {
                data.append(contentsOf: buffer.prefix(count))
                if data.count > limit {
                    return .failure(.fileTooLarge)
                }
            } else if count == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                return .failure(.unreadable)
            }
        }
        return .success(data)
    }

    func privateCompanionFile(at url: URL) -> URL? {
        var st = stat()
        guard lstat(url.path, &st) == 0 else { return nil }
        guard (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        guard st.st_uid == expectedUID else { return nil }
        guard (st.st_mode & 0o077) == 0 else { return nil }
        guard st.st_size > 0, st.st_size <= maxBytes else { return nil }
        return url
    }
}

/// One live local Ganymede server discovered from `~/Library/Jupyter/runtime/`
/// for the Mac menu bar (#1091).
struct MenuBarDiscoveredServer: Equatable, Identifiable, Sendable {
    enum Kind: Equatable, Sendable {
        /// The verified bundled LaunchAgent background server.
        case primaryBackground
        /// Another live local Ganymede server (manual CLI, Homebrew/cargo,
        /// or version-mismatched bundled helper).
        case otherLocal
        /// `Ganymede.app`'s foreground embedded server queried over the
        /// authenticated App Group Unix socket bridge (#1093).
        case embeddedApp
    }

    var pid: Int32
    var url: URL
    var token: String
    var root: URL
    var version: String
    var role: String?
    var kind: Kind
    /// True when the server passed full `ThisMacVerifier` checks (signed
    /// bundled helper matching the app's bundled version).
    var isVerifiedBundled: Bool
    /// True when the server is a verified bundled helper running another
    /// version (awaiting restart after an app update).
    var isVersionMismatched: Bool
    /// Optional validated companion `jpserver-<pid>-open.html` for Open in Browser.
    var openHTMLURL: URL?

    var id: String { "\(pid):\(url.absoluteString)" }
    var port: Int? { url.port }
    var endpoint: ServerEndpoint { ServerEndpoint(base: url, token: token) }

    /// Short folder name for the server's `root_dir` (`~` for home, `/` for root,
    /// otherwise the last path component).
    func displayName(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        let standardizedRoot = root.standardizedFileURL.path
        let standardizedHome = homeDirectory.standardizedFileURL.path
        if standardizedRoot == standardizedHome { return "~" }
        if standardizedRoot == "/" { return "/" }
        let last = root.standardizedFileURL.lastPathComponent
        return last.isEmpty ? standardizedRoot : last
    }

    /// Root path with the user's home directory shortened to `~`.
    func abbreviatedRoot(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        let standardizedRoot = root.standardizedFileURL.path
        let standardizedHome = homeDirectory.standardizedFileURL.path
        if standardizedRoot == standardizedHome { return "~" }
        let prefix = standardizedHome.hasSuffix("/") ? standardizedHome : standardizedHome + "/"
        if standardizedRoot.hasPrefix(prefix) {
            return "~/" + standardizedRoot.dropFirst(prefix.count)
        }
        return standardizedRoot
    }

    /// Concise title for Other Servers menus, e.g. `fremont (:8891)` or
    /// `Ganymede App (Embedded)`.
    func menuTitle(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        if kind == .embeddedApp {
            return "Ganymede App (Embedded)"
        }
        let base = displayName(homeDirectory: homeDirectory)
        if let port {
            return "\(base) (:\(port))"
        }
        return base
    }

    /// Detail subtitle showing the shortened root path and version (noting
    /// when a bundled server's version differs from the app's bundled version).
    func subtitle(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        bundledVersion: String? = nil
    ) -> String {
        if kind == .embeddedApp {
            return version.isEmpty ? "Ganymede.app" : "Ganymede.app · v\(version)"
        }
        let path = abbreviatedRoot(homeDirectory: homeDirectory)
        if isVersionMismatched, let bundledVersion, !bundledVersion.isEmpty {
            return "\(path) · v\(version) (app v\(bundledVersion))"
        }
        return "\(path) · v\(version)"
    }
}

/// Output of one multi-server scan of the Jupyter runtime directory (#1091).
struct MenuBarDiscoveryResult: Equatable, Sendable {
    var primaryBackground: MenuBarDiscoveredServer?
    var otherServers: [MenuBarDiscoveredServer]
    var mismatchedBundled: [ThisMacServer]
    var thisMacScan: ThisMacScanResult
    var rejected: [MenuBarDiscoveryRejection]

    init(
        primaryBackground: MenuBarDiscoveredServer? = nil,
        otherServers: [MenuBarDiscoveredServer] = [],
        mismatchedBundled: [ThisMacServer] = [],
        thisMacScan: ThisMacScanResult = ThisMacScanResult(),
        rejected: [MenuBarDiscoveryRejection] = []
    ) {
        self.primaryBackground = primaryBackground
        self.otherServers = otherServers
        self.mismatchedBundled = mismatchedBundled
        self.thisMacScan = thisMacScan
        self.rejected = rejected
    }

    /// Every discovered server (primary background first, followed by other servers).
    var allServers: [MenuBarDiscoveredServer] {
        [primaryBackground].compactMap { $0 } + otherServers
    }
}

/// Scans `~/Library/Jupyter/runtime/jpserver-*.json` for all live local
/// Ganymede servers, enforcing file hygiene and loopback socket ownership, and
/// classifying the persistent LaunchAgent background server apart from other
/// local Ganymede instances (#1091).
struct MenuBarServerDiscovery: Sendable {
    /// Largest `jpserver-*.json` file we will read (matches `attach.rs`: 64 KiB).
    static let maxInfoFileBytes: Int64 = 64 * 1024
    /// Explicit `"role"` value written by `ganymede serve --role background`
    /// (tlockney/ganymede#1059).
    static let backgroundRole = "background"

    let probe: any ThisMacProbe
    let fileSystem: any MenuBarFileSystem

    init(
        probe: any ThisMacProbe = SystemThisMacProbe(
            bundledTool: SystemThisMacProbe.enclosingAppBundledTool()
        ),
        fileSystem: any MenuBarFileSystem = SystemMenuBarFileSystem()
    ) {
        self.probe = probe
        self.fileSystem = fileSystem
    }

    func scan(
        in directory: URL = AppMCP.runtimeDirectory(),
        preferredRoot: URL? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> MenuBarDiscoveryResult {
        let files = probe.infoFiles(in: directory)
        var rejected: [MenuBarDiscoveryRejection] = []
        var cleanFiles: [URL] = []
        var validatedData: [URL: Data] = [:]
        var parsedCandidates: [ParsedCandidate] = []

        for file in files {
            switch fileSystem.readPrivateInfoFile(at: file) {
            case .failure(let reason):
                rejected.append(MenuBarDiscoveryRejection(file: file, reason: reason))
            case .success(let data):
                switch parseCandidate(data: data, file: file) {
                case .failure(let reason):
                    rejected.append(MenuBarDiscoveryRejection(file: file, reason: reason))
                case .success(let candidate):
                    cleanFiles.append(file)
                    validatedData[file] = data
                    parsedCandidates.append(candidate)
                }
            }
        }

        // Run `ThisMacVerifier` only across hygiene-passing files using the
        // already-validated bytes from `MenuBarFileSystem` (no TOCTOU disk
        // re-read, and works identically with in-memory fake file systems).
        let filteredProbe = FilteredInfoFilesProbe(base: probe, allowedFiles: cleanFiles)
        let thisMacScan = ThisMacVerifier(probe: filteredProbe).scan(
            in: directory,
            readFile: { validatedData[$0] }
        )

        let verifiedKeys = Set(thisMacScan.verified.map { ServerKey(pid: $0.pid, url: $0.url) })
        let mismatchedKeys = Set(thisMacScan.mismatched.map { ServerKey(pid: $0.pid, url: $0.url) })

        var liveValidated: [ParsedCandidate] = []
        var seenServers: Set<ServerKey> = []

        for candidate in parsedCandidates {
            if let rejection = validateLiveLoopback(candidate) {
                rejected.append(MenuBarDiscoveryRejection(file: candidate.file, reason: rejection))
                continue
            }
            let key = ServerKey(pid: candidate.pid, url: candidate.url)
            guard seenServers.insert(key).inserted else { continue }
            liveValidated.append(candidate)
        }

        let primaryKey = selectPrimaryBackgroundKey(
            from: liveValidated,
            verifiedKeys: verifiedKeys,
            preferredRoot: preferredRoot
        )

        var primaryBackground: MenuBarDiscoveredServer?
        var otherServers: [MenuBarDiscoveredServer] = []

        for candidate in liveValidated {
            let key = ServerKey(pid: candidate.pid, url: candidate.url)
            let isVerified = verifiedKeys.contains(key)
            let isMismatched = mismatchedKeys.contains(key)
            let isPrimary = key == primaryKey
            let openHTML = companionOpenHTML(for: candidate.file, pid: candidate.pid)
            let discovered = MenuBarDiscoveredServer(
                pid: candidate.pid,
                url: candidate.url,
                token: candidate.token,
                root: candidate.root,
                version: candidate.version,
                role: candidate.role,
                kind: isPrimary ? .primaryBackground : .otherLocal,
                isVerifiedBundled: isVerified,
                isVersionMismatched: isMismatched,
                openHTMLURL: openHTML
            )
            if isPrimary {
                primaryBackground = discovered
            } else {
                otherServers.append(discovered)
            }
        }

        otherServers.sort { lhs, rhs in
            let lKey = (lhs.displayName(homeDirectory: homeDirectory).lowercased(), lhs.port ?? 0, lhs.pid)
            let rKey = (rhs.displayName(homeDirectory: homeDirectory).lowercased(), rhs.port ?? 0, rhs.pid)
            return lKey < rKey
        }

        return MenuBarDiscoveryResult(
            primaryBackground: primaryBackground,
            otherServers: otherServers,
            mismatchedBundled: thisMacScan.mismatched,
            thisMacScan: thisMacScan,
            rejected: rejected
        )
    }

    // MARK: - Internals

    private struct ServerKey: Hashable {
        var pid: Int32
        var host: String
        var port: Int

        init(pid: Int32, url: URL) {
            self.pid = pid
            self.host = ThisMacServer.normalize(url.host ?? "")
            self.port = url.port ?? 0
        }
    }

    private struct ParsedCandidate {
        var file: URL
        var pid: Int32
        var url: URL
        var hostname: String?
        var port: Int
        var token: String
        var root: URL
        var version: String
        var role: String?
    }

    private func parseCandidate(data: Data, file: URL) -> Result<ParsedCandidate, MenuBarInfoFileRejection> {
        guard !data.isEmpty,
              let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .failure(.invalidJSON) }

        if ThisMacVerifier.strictBool(fields[AppMCP.appMarker]) == true {
            return .failure(.appEmbeddedServer)
        }

        guard let version = (fields["ganymede_version"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !version.isEmpty
        else { return .failure(.notGanymede) }

        guard let rawURL = fields["url"] as? String,
              let url = URL(string: rawURL),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil,
              let pidInt = ThisMacVerifier.strictInt(fields["pid"]),
              let pid = Int32(exactly: pidInt), pid > 0,
              let rootPath = fields["root_dir"] as? String, !rootPath.isEmpty
        else { return .failure(.incompleteServerInfo) }

        guard let port = url.port, (1...65535).contains(port) else {
            return .failure(.incompleteServerInfo)
        }
        if let rawDeclaredPort = fields["port"] {
            guard let declaredPort = ThisMacVerifier.strictInt(rawDeclaredPort), declaredPort == port else {
                return .failure(.incompleteServerInfo)
            }
        }

        let hostname = (fields["hostname"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let token = fields["token"] as? String ?? ""
        let role = (fields["role"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        let root = URL(fileURLWithPath: rootPath, isDirectory: true)

        return .success(ParsedCandidate(
            file: file,
            pid: pid,
            url: url,
            hostname: hostname,
            port: port,
            token: token,
            root: root,
            version: version,
            role: role
        ))
    }

    private func validateLiveLoopback(_ candidate: ParsedCandidate) -> MenuBarInfoFileRejection? {
        guard probe.isRunning(candidate.pid) else { return .deadProcess }

        if candidate.hostname.map(ThisMacServer.isWildcardAddress) == true
            || candidate.url.host.map(ThisMacServer.isWildcardAddress) == true
        {
            return .wildcardBind
        }

        guard let host = candidate.url.host else { return .nonLoopbackAddress }
        if !ThisMacServer.isTrustedAddress(host) {
            if ThisMacServer.isLocalhostName(host),
               probe.isListeningOnWildcard(pid: candidate.pid, port: candidate.port)
            {
                return .wildcardBind
            }
            return .nonLoopbackAddress
        }

        if probe.isListeningOnWildcard(pid: candidate.pid, port: candidate.port) {
            return .wildcardBind
        }
        guard probe.isListening(pid: candidate.pid, port: candidate.port, host: host) else {
            return .notListening
        }
        return nil
    }

    /// Selects the single LaunchAgent background server from verified bundled
    /// candidates:
    /// 1. Explicit `role == "background"` (tlockney/ganymede#1059).
    /// 2. `launchd`-owned process (`PPID == 1`), distinguishing the LaunchAgent
    ///    from a manually run `~/.local/bin/ganymede serve --own-server` whose
    ///    parent is a user shell (`PPID != 1`).
    /// 3. Fallback via `BackgroundServerRouting.selectPrimaryServer` only for
    ///    verified candidates whose `parentPID` could not be read (`nil`).
    private func selectPrimaryBackgroundKey(
        from liveValidated: [ParsedCandidate],
        verifiedKeys: Set<ServerKey>,
        preferredRoot: URL?
    ) -> ServerKey? {
        let verified = liveValidated.filter { verifiedKeys.contains(ServerKey(pid: $0.pid, url: $0.url)) }
        guard !verified.isEmpty else { return nil }

        func pickBest(from subset: [ParsedCandidate]) -> ServerKey? {
            let models = subset.map {
                ThisMacServer(
                    pid: $0.pid, url: $0.url, token: $0.token, root: $0.root,
                    version: $0.version, role: $0.role
                )
            }
            guard let chosen = BackgroundServer.selectPrimaryServer(
                from: models, preferredRoot: preferredRoot
            ) else { return nil }
            return ServerKey(pid: chosen.pid, url: chosen.url)
        }

        let byRole = verified.filter { $0.role?.lowercased() == Self.backgroundRole }
        if !byRole.isEmpty {
            return pickBest(from: byRole)
        }

        let withParent = verified.map { ($0, probe.parentPID(of: $0.pid)) }
        let launchdOwned = withParent.compactMap { candidate, ppid in ppid == 1 ? candidate : nil }
        if !launchdOwned.isEmpty {
            return pickBest(from: launchdOwned)
        }

        let unknownParent = withParent.compactMap { candidate, ppid in ppid == nil ? candidate : nil }
        if !unknownParent.isEmpty {
            return pickBest(from: unknownParent)
        }

        // Every verified bundled server had a known non-launchd parent PID (e.g.
        // a terminal shell): keep them in Other Servers rather than falsely
        // claiming the persistent LaunchAgent background server is running.
        return nil
    }

    private func companionOpenHTML(for infoFile: URL, pid: Int32) -> URL? {
        let directory = infoFile.deletingLastPathComponent()
        let openFile = directory.appendingPathComponent("jpserver-\(pid)-open.html")
        return fileSystem.privateCompanionFile(at: openFile)
    }

    /// Wraps a `ThisMacProbe` so `ThisMacVerifier` scans only files that passed
    /// `MenuBarFileSystem` hygiene checks.
    private struct FilteredInfoFilesProbe: ThisMacProbe {
        let base: any ThisMacProbe
        let allowedFiles: [URL]

        func infoFiles(in directory: URL) -> [URL] { allowedFiles }
        var teamIdentifier: String? { base.teamIdentifier }
        var helperIdentifier: String? { base.helperIdentifier }
        var helperPath: String? { base.helperPath }
        var bundledVersion: String? { base.bundledVersion }
        func isRunning(_ pid: Int32) -> Bool { base.isRunning(pid) }
        func executablePath(of pid: Int32) -> String? { base.executablePath(of: pid) }
        func hasSignature(pid: Int32, team: String, identifier: String) -> Bool {
            base.hasSignature(pid: pid, team: team, identifier: identifier)
        }
        func isListening(pid: Int32, port: Int, host: String) -> Bool {
            base.isListening(pid: pid, port: port, host: host)
        }
        func isListeningOnWildcard(pid: Int32, port: Int) -> Bool {
            base.isListeningOnWildcard(pid: pid, port: port)
        }
        func parentPID(of pid: Int32) -> Int32? { base.parentPID(of: pid) }
    }
}
#endif
