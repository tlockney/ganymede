import Foundation

/// Another machine the app can use: a Jupyter or Ganymede server for
/// kernels and terminals, SSH for shells, or both.
struct Remote: Codable, Identifiable, Hashable {
    var id = UUID()
    var name = ""
    /// The server's base URL; empty when the remote has no server. Its
    /// token is kept in the keychain (`RemoteStore.token(for:)`).
    var serverURL = ""
    var ssh: SSH?
    /// Whether a machine's windows get the person's name for their
    /// notebook rooms (#842). Nil means on: a remote saved by an older
    /// build has no key, so synthesized Codable decodes it as on.
    var sharesName: Bool?
    /// Whether a machine's notebooks may use this device's `device` API
    /// (#877). Nil means off: a remote saved by an older build has no key,
    /// and a machine's notebook can be written by other people and agents
    /// there, so its calls leave this device only when the person said so.
    var usesDevice: Bool?
    /// Optional start folder for a connected machine's Files tab (#827),
    /// relative to the server's root (contents API path). Nil means the
    /// server's root; an older saved remote has no key and decodes as nil.
    var startFolder: String?
    /// Connecting this remote's Ganymede server over an SSH tunnel (#707):
    /// opens a local `127.0.0.1` port forward to the remote's loopback
    /// `ganymede serve`, reads its port and token over the same SSH session,
    /// and mounts it under `/machines/{id}/`. Nil when off, so remotes saved
    /// by older builds decode unchanged.
    var sshTunnel: SSHTunnel?
    /// What the keychain item of a URL remote holds (#706): nil is a token,
    /// as a remote saved by an older build has no key; `.password` is a
    /// standard Jupyter server's password, which the app's own server signs
    /// in with (ganymede#1099).
    var signIn: SignIn?

    /// What a remote's secret is.
    enum SignIn: String, Codable, Hashable, CaseIterable, Sendable {
        case token
        case password

        /// A kind this build doesn't know (saved by a newer one) reads as a
        /// token, rather than failing the whole saved list.
        init(from decoder: Decoder) throws {
            let raw = try decoder.singleValueContainer().decode(String.self)
            self = SignIn(rawValue: raw) ?? .token
        }
    }

    /// What the editor does with kernels when a remote is saved: nothing, or
    /// moves them to this device or to the remote.
    enum KernelMove: Equatable {
        case none, toDevice, toRemote
    }

    /// The kernel move saving `saved` makes. `runsKernels` is the editor's
    /// toggle and `current` whether kernels run on this remote now. A remote
    /// that can't run kernels (no server, or a password) is never wanted, so
    /// saving the one kernels ran on as a password remote moves them to this
    /// device (#706).
    static func kernelMove(saved: Remote, runsKernels: Bool, current: Bool) -> KernelMove {
        let wanted = runsKernels && saved.canRunKernels
        if current && !wanted { return .toDevice }
        if wanted && !current { return .toRemote }
        return .none
    }

    /// How the secret signs in: a token unless the setting says password.
    var signInKind: SignIn { signIn ?? .token }

    /// The saved form of the editor's picker: a token stays nil, as a
    /// remote saved by an older build is.
    static func signInSetting(_ kind: SignIn) -> SignIn? { kind == .token ? nil : kind }

    /// Whether the secret is a password the app's server signs in with. Only
    /// a URL remote has one: an SSH tunnel's token is read over SSH.
    var usesPassword: Bool { signIn == .password && hasServer && !usesSSHTunnel }

    /// Whether kernels can run on this remote: it has a server, and doesn't
    /// sign in by password, which only the app's own server does while the
    /// kernel gateway signs in by token (#706).
    var canRunKernels: Bool { hasServer && !usesPassword }

    /// A machine's connection failure (`AppModel.machineFailure(for:)`) as
    /// a sentence, so the terminal window can put a hint after it and the
    /// editor can show it as its own line (#1277). The failure ends with the
    /// error's own description, which may or may not end in a period.
    static func failureSentence(_ failure: String) -> String {
        let text = failure.trimmingCharacters(in: .whitespacesAndNewlines)
        // A sentence end inside one closing quote or bracket counts too.
        guard var end = text.last else { return text }
        if "\"”’)]".contains(end), let inner = text.dropLast().last { end = inner }
        return ".!?…".contains(end) ? text : text + "."
    }

    /// What Edit says about a saved password remote that has no connection
    /// to check through (#1277): why its mount failed, or "yet" until a
    /// mount has been tried.
    static func passwordConnectionNote(failure: String?) -> String {
        failure.map(failureSentence) ?? "Not connected to this machine yet."
    }

    /// What a terminal window on a password machine says before the machine
    /// is mounted (#706, #1277): why its mount failed, followed by `hint`,
    /// or that it isn't connected yet.
    static func notMountedProblem(title: String, failure: String?, hint: String) -> String {
        if let failure { return "\(failureSentence(failure)) \(hint)" }
        return "Not connected to \(title) yet."
    }

    /// What a remote's server takes as its token: the keychain's `secret`,
    /// but not a password, which only the app's own server signs in with.
    /// Every place that sends a remote's secret as a token reads it here.
    static func bearerToken(for remote: Remote?, secret: String) -> String {
        remote?.usesPassword == true ? "" : secret
    }

    /// The server a terminal or a probe reaches for `remote`: an SSH tunnel's
    /// `tunnel` endpoint once it is connected, the app's own `mount` of the
    /// machine for a password remote (the mount signs in, and a password
    /// isn't a token; nil while the machine isn't mounted), and otherwise
    /// the remote's URL with its token (#706).
    static func serverEndpoint(
        for remote: Remote, secret: String, tunnel: ServerEndpoint?, mount: ServerEndpoint?
    ) -> ServerEndpoint? {
        if remote.usesSSHTunnel { return tunnel }
        guard remote.hasServer else { return nil }
        if remote.usesPassword { return mount }
        return ServerEndpoint(string: remote.serverURL, token: bearerToken(for: remote, secret: secret))
    }

    /// Whether the name goes to this machine's rooms: on unless the
    /// setting says off.
    var shares: Bool { sharesName ?? true }

    /// Whether a machine's notebooks get this device (#877): on only when
    /// the setting says so.
    var letsNotebooksUseDevice: Bool { usesDevice ?? false }

    /// The normalized relative start folder path (`nil` for root or unset).
    var resolvedStartFolder: String? {
        startFolder.flatMap(Self.startFolderSetting)
    }

    /// The saved form of the editor's toggle: on stays nil, as a remote
    /// saved by an older build is; off is `false` (#842).
    static func sharesNameSetting(_ on: Bool) -> Bool? { on ? nil : false }

    /// The saved form of the device toggle (#877): on is `true`, since a
    /// remote saved by an older build has no key and means off; off stays
    /// nil.
    static func usesDeviceSetting(_ on: Bool) -> Bool? { on ? true : nil }

    /// Whether `raw` can be saved as a start folder (#827): empty (meaning
    /// the server's root) or a relative contents-API path with no `.`, `..`,
    /// or `\` segments.
    static func isValidStartFolder(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        if trimmed.contains("\\") { return false }
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: true)
        return !segments.contains { FolderEntry.isDotSegment(String($0)) }
    }

    /// Normalizes a start folder input for saving (#827): trims whitespace
    /// and outer slashes, collapses empty or `/` into nil (server root),
    /// and returns nil when invalid.
    static func startFolderSetting(_ raw: String) -> String? {
        guard isValidStartFolder(raw) else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: true)
        let clean = segments.joined(separator: "/")
        return clean.isEmpty ? nil : clean
    }

    /// The configured start folder of `place` in `remotes` (#827), or nil
    /// when unset or the place isn't a remote with a machine server.
    static func startFolder(for place: Place, in remotes: [Remote]) -> String? {
        guard let id = place.machineID else { return nil }
        return remotes.first { $0.id.uuidString == id && $0.hasMachine }?.resolvedStartFolder
    }

    /// Whether a window of `place` gets the person's name (#842): this
    /// device always; a machine when the remote with its id and a server
    /// says so; an unknown or removed machine never.
    static func sharesName(for place: Place, in remotes: [Remote]) -> Bool {
        guard let id = place.machineID else { return true }
        return remotes.first { $0.id.uuidString == id && $0.hasMachine }?.shares ?? false
    }

    /// Whether a notebook of `place` may use this device's `device` API
    /// (#877): a machine when the remote with its id and a server says so,
    /// and never one that is gone. This device's own notebooks always may,
    /// which its place decides; `true` here says the same.
    static func usesDevice(for place: Place, in remotes: [Remote]) -> Bool {
        guard let id = place.machineID else { return true }
        return remotes.first { $0.id.uuidString == id && $0.hasMachine }?.letsNotebooksUseDevice ?? false
    }

    /// Settings for reaching a machine's Ganymede server over an SSH tunnel
    /// (#707): opt-in on a remote with SSH configured.
    struct SSHTunnel: Codable, Hashable, Sendable {
        /// Start `ganymede serve` detached on the remote over SSH when no
        /// running server is found.
        var autoStartServer = false
    }

    struct SSH: Codable, Hashable, Sendable {
        /// A host name, or an alias from ~/.ssh/config on the Mac.
        var host: String
        /// Empty for the default (ssh-config, or the local user name).
        var user = ""
        /// Nil for the default (ssh-config, or 22).
        var port: Int?

        /// Whether `raw` is a safe SSH host name, IP literal, or `~/.ssh/config`
        /// alias: non-empty, no leading `-`, no whitespace, control characters,
        /// or shell metacharacters.
        static func isValidHost(_ raw: String) -> Bool {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("-") else { return false }
            return trimmed.unicodeScalars.allSatisfy { scalar in
                let v = scalar.value
                return (v >= 0x30 && v <= 0x39) // 0-9
                    || (v >= 0x41 && v <= 0x5A) // A-Z
                    || (v >= 0x61 && v <= 0x7A) // a-z
                    || v == 0x2E || v == 0x2D || v == 0x5F || v == 0x3A // . - _ :
                    || v == 0x5B || v == 0x5D // [ ]
            }
        }

        /// Whether `raw` is a safe SSH username: empty (use default) or no
        /// leading `-`, no whitespace, control characters, or shell
        /// metacharacters.
        static func isValidUser(_ raw: String) -> Bool {
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty else { return true }
            guard !trimmed.hasPrefix("-") else { return false }
            return trimmed.unicodeScalars.allSatisfy { scalar in
                let v = scalar.value
                return (v >= 0x30 && v <= 0x39) // 0-9
                    || (v >= 0x41 && v <= 0x5A) // A-Z
                    || (v >= 0x61 && v <= 0x7A) // a-z
                    || v == 0x2E || v == 0x2D || v == 0x5F || v == 0x40 || v == 0x2B // . - _ @ +
            }
        }

        var isValid: Bool {
            guard Self.isValidHost(host), Self.isValidUser(user) else { return false }
            if let port, !(1...65535).contains(port) { return false }
            return true
        }

        /// Arguments for OpenSSH's `ssh`, which reads the rest from
        /// ~/.ssh/config. `--` keeps a host from being read as an option.
        var arguments: [String] {
            var result: [String] = []
            if let port { result += ["-p", String(port)] }
            if !user.isEmpty { result += ["-l", user] }
            return result + ["--", host]
        }
    }

    /// The name, or else the server's or SSH host.
    var title: String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if !trimmed.isEmpty { return trimmed }
        if let host = URL(string: serverURL)?.host { return host }
        if let host = ssh?.host, !host.isEmpty { return host }
        return "Remote"
    }

    /// Whether this remote has a direct HTTP(S) server URL (used for kernel
    /// gateway proxying and direct machine mounts).
    var hasServer: Bool { !serverURL.isEmpty }

    /// Whether this remote connects its Ganymede server over an SSH tunnel (#707).
    var usesSSHTunnel: Bool { ssh != nil && sshTunnel != nil }

    /// Whether this remote can be opened as a connected machine: either by a
    /// direct server URL or over an SSH tunnel (#707).
    var hasMachine: Bool { hasServer || usesSSHTunnel }

    /// Server config keys (`gateway_url`, `gateway_token`, `gateway_name`)
    /// for proxying kernels to `remote`, or empty when `remote` is nil or has
    /// no server (#851). `gateway_name` is `remote.title` so `/api/kernelspecs`
    /// labels remote kernels with the remote's title rather than falling back
    /// to the URL's host.
    static func gatewayServerConfig(for remote: Remote?, token: String?) -> [String: any Sendable] {
        guard let remote, remote.hasServer else { return [:] }
        var config: [String: any Sendable] = [
            "gateway_url": remote.serverURL,
            "gateway_name": remote.title,
        ]
        if let token {
            config["gateway_token"] = token
        }
        return config
    }

    /// The line Settings shows while the remote kernels run on isn't
    /// answering (#832), named as the app names it; nil while the running
    /// server isn't the chosen remote's (#854), and whenever
    /// `specs.notAnswering` is.
    static func notAnswering(in specs: KernelSpecs, chosen: Remote?, served: ServedKernels) -> String? {
        guard let remote = served.describing(chosen) else { return nil }
        return specs.notAnswering(name: remote.title)
    }

    /// The name Settings › Installed gives the remote a server's kernels
    /// run on (#832): the app's title when the running server is the
    /// chosen remote's, else the server's own name for it (#854); nil when
    /// the answer names no remote.
    static func kernelsLabel(in specs: KernelSpecs, chosen: Remote?, served: ServedKernels) -> String? {
        specs.remote.map { served.describing(chosen)?.title ?? $0.name }
    }

    /// Whether the remote can be saved: a valid http(s) server URL (with a
    /// valid start folder, if set), SSH with a valid host/user/port (with
    /// optional SSH tunnel and start folder), or both.
    var isValid: Bool {
        if let ssh {
            guard ssh.isValid else { return false }
        } else if sshTunnel != nil {
            return false
        }
        if hasMachine {
            guard Self.isValidStartFolder(startFolder ?? "") else { return false }
        }
        if serverURL.trimmingCharacters(in: .whitespaces).isEmpty { return ssh != nil }
        return ServerEndpoint(string: serverURL, token: "") != nil
    }
}

/// What the editor's secret field shows after the sign-in kind changes (#706).
enum SecretRefill {
    /// A secret typed in the editor and the server address it was typed for.
    struct Typed: Equatable {
        var url: String
        var secret: String
    }

    /// The secret to show for `kind` at `currentURL`: what was typed under
    /// that kind for the same server, else the saved remote's secret when it
    /// is for the same server and the same kind, else empty. Another
    /// server's token or password, typed or saved, is never refilled.
    static func secret(
        saved: Remote?, savedSecret: String, currentURL: String,
        kind: Remote.SignIn, typed: [Remote.SignIn: Typed]
    ) -> String {
        if let typed = typed[kind], RecentHosts.sameServer(typed.url, currentURL) {
            return typed.secret
        }
        if let saved, saved.signInKind == kind, RecentHosts.sameServer(saved.serverURL, currentURL) {
            return savedSecret
        }
        return ""
    }
}

/// Where kernels can run, for the controls that switch it (#473): this
/// device, then each remote with a server.
struct KernelLocations: Equatable {
    struct Choice: Identifiable, Equatable {
        /// The remote's id; nil for this device.
        var id: UUID?
        var title: String
    }

    #if os(macOS)
    static let thisDevice = "This Mac"
    #else
    static let thisDevice = "This Device"
    #endif

    var choices: [Choice]
    /// The chosen remote; nil for this device, also when the chosen id
    /// isn't a remote with a server.
    var selected: UUID?

    init(remotes: [Remote], selected: UUID?) {
        choices = [Choice(id: nil, title: Self.thisDevice)]
            // A password remote can't run kernels: the gateway signs in by token only.
            + remotes.filter(\.canRunKernels).map { Choice(id: $0.id, title: $0.title) }
        self.selected = choices.contains { $0.id == selected } ? selected : nil
    }

    /// The chosen location's name.
    var title: String {
        choices.first { $0.id == selected }?.title ?? Self.thisDevice
    }

    /// Whether there is anywhere but this device to choose.
    var hasRemotes: Bool { choices.count > 1 }
}

/// Where tokens are kept: the keychain in the app, memory in tests.
protocol SecretStore {
    func get(_ key: String) -> String?
    /// Stores `value`, or deletes it when empty.
    func set(_ key: String, _ value: String) throws
}

/// The list of remotes and which one runs kernels, kept in UserDefaults;
/// tokens go to the secret store, one item per remote.
struct RemoteStore {
    let defaults: UserDefaults
    let secrets: SecretStore

    func token(for id: UUID) -> String {
        if id == legacyRemote {
            return secrets.get(Keys.legacyServer) ?? ""
        }
        return secrets.get(Keys.token(id)) ?? ""
    }

    /// Stores the token of a remote. For the remote moved from the old
    /// kernel server, this replaces the old token, which is then removed.
    func setToken(_ token: String, for id: UUID) throws {
        try secrets.set(Keys.token(id), token)
        if id == legacyRemote {
            dropLegacy()
        }
    }

    /// The saved remotes and the id of the one kernels run on (nil for
    /// this device). `problem` says why saved remotes could not be read.
    struct Loaded {
        var remotes: [Remote] = []
        var kernels: UUID?
        var problem: String?
    }

    /// Reads the remotes. The single kernel server of earlier versions
    /// becomes the first remote, chosen for kernels; its token moves to
    /// the remote's keychain item now or, if the keychain refuses, on a
    /// later launch, and is read from the old item until then.
    func load() -> Loaded {
        var loaded = Loaded()
        if let data = defaults.data(forKey: Keys.remotes) {
            do {
                loaded.remotes = try JSONDecoder().decode([Remote].self, from: data)
            } catch {
                // Kept aside, so saving the list again doesn't lose it.
                defaults.set(data, forKey: Keys.unreadable)
                loaded.problem = "The saved remotes could not be read (\(error.localizedDescription)). "
                    + "They are kept under \"\(Keys.unreadable)\" in the app's defaults."
            }
            let kernels = defaults.string(forKey: Keys.kernels).flatMap(UUID.init(uuidString:))
            loaded.kernels = loaded.remotes.contains { $0.id == kernels && $0.canRunKernels } ? kernels : nil
            moveLegacyToken()
            return loaded
        }
        let old = defaults.string(forKey: Keys.legacyServer)?.trimmingCharacters(in: .whitespaces) ?? ""
        guard !old.isEmpty else { return loaded }
        let remote = Remote(serverURL: old)
        defaults.set(remote.id.uuidString, forKey: Keys.legacyRemote)
        try? save([remote], kernels: remote.id)
        moveLegacyToken()
        return Loaded(remotes: [remote], kernels: remote.id)
    }

    func save(_ remotes: [Remote], kernels: UUID?) throws {
        defaults.set(try JSONEncoder().encode(remotes), forKey: Keys.remotes)
        if let kernels {
            defaults.set(kernels.uuidString, forKey: Keys.kernels)
        } else {
            defaults.removeObject(forKey: Keys.kernels)
        }
    }

    /// The remote whose token is still in the old kernel server's item.
    private var legacyRemote: UUID? {
        defaults.string(forKey: Keys.legacyRemote).flatMap(UUID.init(uuidString:))
    }

    private func moveLegacyToken() {
        guard let id = legacyRemote else { return }
        let token = secrets.get(Keys.legacyServer) ?? ""
        guard (try? secrets.set(Keys.token(id), token)) != nil else { return }
        dropLegacy()
    }

    /// Ends the move: the remote's own item holds its token now. The old
    /// item is deleted if the keychain lets it be.
    private func dropLegacy() {
        defaults.removeObject(forKey: Keys.legacyServer)
        defaults.removeObject(forKey: Keys.legacyRemote)
        try? secrets.set(Keys.legacyServer, "")
    }

    enum Keys {
        static let remotes = "remotes"
        static let unreadable = "remotes.unreadable"
        static let kernels = "kernelRemote"
        /// The kernel server URL (UserDefaults) and token (keychain) before
        /// remotes.
        static let legacyServer = "kernelServer"
        /// The remote the kernel server became, until its token has moved.
        static let legacyRemote = "kernelServerRemote"
        static func token(_ id: UUID) -> String { "remote.\(id.uuidString)" }
    }
}

/// The remote the running server runs kernels on, as its start asked for
/// it (#854): `AppModel.servedKernels`. A start takes a ticket when it is
/// asked for and commits it once its server listens, so a start queued
/// behind a switch, from A to B, serves A and says so, even though B is
/// chosen by then.
struct ServedKernels: Equatable {
    /// What a start runs kernels on: the remote's id, its server URL then,
    /// and `edits` then, since editing the remote's URL or token restarts
    /// the server too.
    struct Ticket: Equatable {
        var id: UUID
        var serverURL: String
        var edits: Int
    }

    /// The running server's, or nil while none is up or kernels run on
    /// this device.
    private(set) var current: Ticket?
    /// Counts edits to the chosen remote that restart the server (its URL
    /// or token): a ticket taken before one is the old server's.
    private(set) var edits = 0

    /// The ticket a start takes when it is asked for.
    func ticket(for remote: Remote?) -> Ticket? {
        remote.map { Ticket(id: $0.id, serverURL: $0.serverURL, edits: edits) }
    }

    /// The chosen remote's URL or token was edited, and a restart asked for.
    mutating func edited() { edits += 1 }

    /// The start that took `ticket` has its server listening.
    mutating func listening(_ ticket: Ticket?) { current = ticket }

    /// No server is up, or a new start has begun.
    mutating func clear() { current = nil }

    /// `chosen` when the running server was started for it as it is now
    /// (same id, URL and edits), else nil: an answer from that server is
    /// about `chosen`.
    func describing(_ chosen: Remote?) -> Remote? {
        guard let chosen, current == ticket(for: chosen) else { return nil }
        return chosen
    }
}

/// What `AppModel.syncMachines` does to the machine mounts.
enum MachineMounts {
    /// The machine mounts wanted for the current `remotes`, active SSH tunnels,
    /// and optional verified background server (#701, #707, #954).
    ///
    /// A remote opted into an SSH tunnel is included only while its tunnel has
    /// an active local `127.0.0.1` endpoint; when the tunnel is connecting,
    /// dropped, reconnecting, or paused (iOS background), it is omitted so
    /// `syncMachines` unmounts `/machines/{id}/` and open notebooks go
    /// read-only with "Reconnecting…".
    static func wanted(
        remotes: [Remote],
        directToken: (UUID) -> String,
        tunnelEndpoint: (UUID) -> SSHTunnelEndpoint?,
        backgroundServer: (id: String, url: String, token: String)? = nil
    ) -> [String: (url: String, token: String)] {
        var result: [String: (url: String, token: String)] = [:]
        for remote in remotes {
            guard let id = Place(remote: remote)?.machineID else { continue }
            if remote.usesSSHTunnel {
                if let endpoint = tunnelEndpoint(remote.id) {
                    result[id] = (endpoint.localURL, endpoint.token)
                }
            } else if remote.hasServer {
                result[id] = (remote.serverURL, directToken(remote.id))
            }
        }
        if let backgroundServer {
            result[backgroundServer.id] = (backgroundServer.url, backgroundServer.token)
        }
        return result
    }

    /// How a machine is mounted (#706).
    enum Mount: Equatable {
        /// Signs in with the password, which the server keeps native.
        case password(String)
        /// Sends the token as a bearer token, or nothing.
        case token(String?)

        var isPassword: Bool {
            if case .password = self { return true }
            return false
        }
    }

    /// How each wanted mount is made: a password mount with a non-empty
    /// secret signs in; an empty password mounts as a token remote does
    /// (nothing sent); everything else, a tunnel's included, sends its token.
    /// `passwords` is `passwordMounts`.
    static func modes(
        wanted: [String: (url: String, token: String)], passwords: Set<String>
    ) -> [String: Mount] {
        wanted.reduce(into: [:]) { result, entry in
            let secret = entry.value.token
            if passwords.contains(entry.key) && !secret.isEmpty {
                result[entry.key] = .password(secret)
            } else {
                result[entry.key] = .token(secret.isEmpty ? nil : secret)
            }
        }
    }

    /// The ids of the remotes whose secret is a password (#706), which a
    /// mount signs in with instead of sending it as a token.
    static func passwordMounts(remotes: [Remote]) -> Set<String> {
        Set(remotes.filter(\.usesPassword).compactMap { Place(remote: $0)?.machineID })
    }

    /// The change-detection key of a mount: `url|token`, or for a password
    /// `password|url|secret`, so a token and a password with the same text
    /// are not the same mount. A password mount needs a secret: an empty one
    /// mounts as a token remote does (nothing sent).
    static func key(url: String, secret: String, password: Bool) -> String {
        password && !secret.isEmpty ? "password|\(url)|\(secret)" : "\(url)|\(secret)"
    }

    /// The ids whose remote is gone or has no server any more, whose mount
    /// goes, and the ids that are new or saved with another address, token
    /// or sign-in kind, which are mounted again (`passwords` is
    /// `passwordMounts`). `mounted` is each mount's `key`. Each loses any this-Mac trust it had first (#883):
    /// another address or token is another server, which the trust wasn't
    /// earned by.
    static func changes(
        mounted: [String: String], wanted: [String: (url: String, token: String)],
        passwords: Set<String> = []
    ) -> (removed: [String], remounted: [String]) {
        let removed = mounted.keys.filter { wanted[$0] == nil }.sorted()
        let remounted = wanted.filter {
            mounted[$0.key] != key(url: $0.value.url, secret: $0.value.token, password: passwords.contains($0.key))
        }
        .map(\.key).sorted()
        return (removed, remounted)
    }
}
