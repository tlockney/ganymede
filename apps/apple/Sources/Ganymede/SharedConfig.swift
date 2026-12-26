import Foundation
import GanymedeFFI
import Observation
#if os(macOS)
import ServiceManagement
#endif

/// Reading and updating `ganymede.toml` through ganymede-ffi's C ABI
/// (`ganymede_config_read` and `ganymede_config_set`, ganymede#995).
/// Swift never parses or writes TOML directly.
enum GanymedeConfig {
    struct ConfigError: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    /// Secrets that the app must never write into `ganymede.toml` (#902):
    /// `token` and `mcp_token` stay out of the config file.
    static let forbiddenKeys: Set<String> = ["token", "mcp_token"]

    /// Reads `ganymede.toml` in `directory` (`nil`: Ganymede's default config
    /// dir, falling back to the legacy Jupyter config dir as `ganymede serve`
    /// does) and returns its keys as a JSON object (`[:]` when there is no
    /// file).
    static func read(in directory: String? = nil) throws -> [String: Any] {
        var error: UnsafeMutablePointer<CChar>?
        let raw: UnsafeMutablePointer<CChar>? = directory.map { dir in
            dir.withCString { ganymede_config_read($0, &error) }
        } ?? ganymede_config_read(nil, &error)
        guard let raw else {
            let message = error.map { String(cString: $0) } ?? "could not read ganymede.toml"
            ganymede_string_free(error)
            throw ConfigError(message: message)
        }
        let json = String(cString: raw)
        ganymede_string_free(raw)
        guard let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else {
            throw ConfigError(message: "ganymede_config_read did not return a JSON object")
        }
        return object
    }

    /// Applies `patch` to `ganymede.toml` in `directory` (`nil`: Ganymede's
    /// default config dir). Refuses to write `token` or `mcp_token`.
    /// Comments, key order and untouched keys are preserved by the C library;
    /// invalid edits and a legacy file in the Jupyter config dir return an
    /// error leaving the file untouched.
    static func set(_ patch: [String: Any], in directory: String? = nil) throws {
        try assertNoSecrets(in: patch)
        let data = try JSONSerialization.data(withJSONObject: patch)
        let json = String(decoding: data, as: UTF8.self)
        var error: UnsafeMutablePointer<CChar>?
        let status: Int32 = json.withCString { jsonPtr in
            if let directory {
                return directory.withCString { dirPtr in
                    ganymede_config_set(dirPtr, jsonPtr, &error)
                }
            }
            return ganymede_config_set(nil, jsonPtr, &error)
        }
        if status != 0 {
            let message = error.map { String(cString: $0) } ?? "could not write ganymede.toml"
            ganymede_string_free(error)
            throw ConfigError(message: message)
        }
    }

    /// Rejects any patch containing `token` or `mcp_token` at any nesting depth.
    static func assertNoSecrets(in patch: [String: Any]) throws {
        for (key, value) in patch {
            if forbiddenKeys.contains(key) {
                throw ConfigError(message: "Ganymede never writes \(key) to ganymede.toml.")
            }
            if let nested = value as? [String: Any] {
                try assertNoSecrets(in: nested)
            }
        }
    }

    /// Reads a JSON boolean strictly, without coercing numeric `0`/`1`.
    static func boolValue(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber,
              CFGetTypeID(number) == CFBooleanGetTypeID()
        else { return nil }
        return number.boolValue
    }

    /// Converts a JSON object from `JSONSerialization` into a strictly
    /// `Sendable` dictionary for passing to `ServerHost` off the main actor.
    static func sendableDictionary(_ dict: [String: Any]) -> [String: any Sendable] {
        var out: [String: any Sendable] = [:]
        out.reserveCapacity(dict.count)
        for (key, value) in dict {
            if let converted = sendableValue(value) {
                out[key] = converted
            }
        }
        return out
    }

    private static func sendableValue(_ value: Any) -> (any Sendable)? {
        if let string = value as? String { return string }
        if let number = value as? NSNumber {
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return number.boolValue
            }
            if CFNumberIsFloatType(number) {
                return number.doubleValue
            }
            return number.int64Value
        }
        if let dict = value as? [String: Any] {
            return sendableDictionary(dict)
        }
        if let array = value as? [Any] {
            return array.compactMap(sendableValue)
        }
        return nil
    }
}

/// Backing store for `ganymede.toml`, behind a protocol so unit tests can use
/// a temporary directory or inject errors without touching `~/.config/ganymede`.
protocol GanymedeConfigStore: Sendable {
    func read() throws -> [String: Any]
    func set(_ patch: [String: Any]) throws
}

/// Real store backed by `ganymede_config_read` and `ganymede_config_set`.
struct SystemGanymedeConfigStore: GanymedeConfigStore {
    let directory: String?

    init(directory: String? = nil) {
        self.directory = directory
    }

    func read() throws -> [String: Any] {
        try GanymedeConfig.read(in: directory)
    }

    func set(_ patch: [String: Any]) throws {
        try GanymedeConfig.set(patch, in: directory)
    }
}

#if os(macOS)
/// Mac app settings stored in `ganymede.toml` so the embedded server and
/// `ganymede serve` share one config file (#902):
/// - `mcp_enabled`, `mcp_read_only`, `mcp_no_execute`, `mcp_images`
/// - `[tailscale] allow`
/// - `[host]` defaults (`read` from Settings › Spotlight, plus any other
///   `[host]` keys in the file)
///
/// Secrets (`token`, `mcp_token`) are never written to the file.
enum SharedConfig {
    /// UserDefaults flag recording that legacy settings were migrated once
    /// into `ganymede.toml` and removed from UserDefaults.
    static let migratedKey = "sharedConfigMigrated"

    /// The Mac app's shared settings read from `ganymede.toml`.
    struct Settings: Equatable {
        /// Edit and run when no choice is recorded (#1297).
        var mcpMode: MCPMode = .full
        var mcpImages: Bool = false
        /// Whether a choice of MCP mode is recorded (`hasMCPChoice`), in the
        /// file or, unmigrated, in `UserDefaults`. False shows the default.
        var mcpChoiceRecorded: Bool = false
        var tailnetAllow: [String] = []
        var hostFolders: [URL] = []
    }

    /// Loaded settings plus any read or migration error to show in Settings.
    struct LoadResult: Equatable {
        var settings: Settings
        var error: String?
    }

    /// Whether `ganymede.toml` records a choice of MCP mode, Off included
    /// (which is `mcp_enabled = false`). Ganymede's rule (`mcp_unset` in its
    /// config.rs): none when `mcp_enabled` is absent and `mcp_read_only` and
    /// `mcp_no_execute` are not true. A `false` on either of those two is no
    /// choice.
    static func hasMCPChoice(in config: [String: Any]) -> Bool {
        config["mcp_enabled"] != nil
            || GanymedeConfig.boolValue(config["mcp_read_only"]) == true
            || GanymedeConfig.boolValue(config["mcp_no_execute"]) == true
    }

    /// Derives `MCPMode` from `ganymede.toml`'s MCP keys. With none of them
    /// set, nobody chose, and the mode is Edit and run (#1297).
    static func mcpMode(from config: [String: Any]) -> MCPMode {
        guard hasMCPChoice(in: config) else { return .full }
        guard GanymedeConfig.boolValue(config["mcp_enabled"]) == true else { return .off }
        if GanymedeConfig.boolValue(config["mcp_read_only"]) == true { return .readOnly }
        if GanymedeConfig.boolValue(config["mcp_no_execute"]) == true { return .editOnly }
        return .full
    }

    /// Whether picking `mode` and `images` in Settings writes
    /// `ganymede.toml`: when it changes what is shown, and also when no
    /// choice is recorded yet, so picking the shown default records it (#1297).
    static func shouldWriteMCP(
        mode: MCPMode, images: Bool, current: MCPMode, currentImages: Bool, recorded: Bool
    ) -> Bool {
        !recorded || mode != current || images != currentImages
    }

    /// JSON patch for MCP settings in `ganymede.toml`. Never contains `mcp_token`.
    static func mcpPatch(mode: MCPMode, images: Bool) -> [String: Any] {
        [
            "mcp_enabled": mode != .off,
            "mcp_read_only": mode == .readOnly,
            "mcp_no_execute": mode == .editOnly,
            "mcp_images": images,
        ]
    }

    /// JSON patch for `[tailscale] allow` in `ganymede.toml`.
    static func tailnetPatch(allow: [String]) -> [String: Any] {
        ["tailscale": ["allow": allow]]
    }

    /// JSON patch for `[host] read` in `ganymede.toml`.
    static func hostReadPatch(folders: [URL]) -> [String: Any] {
        ["host": HostDefaults.serverConfig(folders: folders)]
    }

    /// Reads the Mac app's shared settings from a decoded `ganymede.toml` object.
    static func settings(from config: [String: Any]) -> Settings {
        let tailscale = config["tailscale"] as? [String: Any]
        let allow = (tailscale?["allow"] as? [String]) ?? []
        let host = config["host"] as? [String: Any]
        let readPaths = (host?["read"] as? [String]) ?? []
        return Settings(
            mcpMode: mcpMode(from: config),
            mcpImages: GanymedeConfig.boolValue(config["mcp_images"]) ?? false,
            mcpChoiceRecorded: hasMCPChoice(in: config),
            tailnetAllow: allow,
            hostFolders: HostDefaults.folders(fromRead: readPaths)
        )
    }

    /// One-time migration of legacy `UserDefaults` values into `ganymede.toml`,
    /// removing them from `UserDefaults` once written. Keys already set in
    /// `ganymede.toml` are kept as-is. Returns an error string if reading or
    /// writing fails, leaving `UserDefaults` intact so migration retries once
    /// the problem is fixed.
    @discardableResult
    static func migrateIfNeeded(
        defaults: UserDefaults = .standard,
        store: any GanymedeConfigStore = SystemGanymedeConfigStore()
    ) -> String? {
        guard !defaults.bool(forKey: migratedKey) else { return nil }

        let hasMCPMode = defaults.object(forKey: AppMCP.modeKey) != nil
        let hasMCPImages = defaults.object(forKey: AppMCP.imagesKey) != nil
        let hasTailnetAllow = defaults.object(forKey: AppTailnet.allowKey) != nil
        let hasHostFolders = defaults.object(forKey: SpotlightKeys.folders) != nil

        guard hasMCPMode || hasMCPImages || hasTailnetAllow || hasHostFolders else {
            defaults.set(true, forKey: migratedKey)
            return nil
        }

        let existing: [String: Any]
        do {
            existing = try store.read()
        } catch {
            return error.localizedDescription
        }

        var patch: [String: Any] = [:]
        if hasMCPMode, !hasMCPChoice(in: existing) {
            // A saved string that names no mode records no choice: it is
            // left for the default to fill in, not turned into Off.
            let mode = defaults.string(forKey: AppMCP.modeKey).flatMap(MCPMode.init(rawValue:))
            if let mode {
                patch["mcp_enabled"] = mode != .off
                patch["mcp_read_only"] = mode == .readOnly
                patch["mcp_no_execute"] = mode == .editOnly
            }
        }
        if hasMCPImages, existing["mcp_images"] == nil {
            patch["mcp_images"] = defaults.bool(forKey: AppMCP.imagesKey)
        }
        if hasTailnetAllow, (existing["tailscale"] as? [String: Any])?["allow"] == nil {
            let allow = defaults.stringArray(forKey: AppTailnet.allowKey) ?? []
            patch["tailscale"] = ["allow": allow]
        }
        if hasHostFolders, (existing["host"] as? [String: Any])?["read"] == nil {
            let folders = (defaults.stringArray(forKey: SpotlightKeys.folders) ?? [])
                .map { URL(fileURLWithPath: $0, isDirectory: true) }
            patch["host"] = HostDefaults.serverConfig(folders: folders)
        }

        if !patch.isEmpty {
            do {
                try store.set(patch)
            } catch {
                return error.localizedDescription
            }
        }

        defaults.removeObject(forKey: AppMCP.modeKey)
        defaults.removeObject(forKey: AppMCP.imagesKey)
        defaults.removeObject(forKey: AppTailnet.allowKey)
        defaults.removeObject(forKey: SpotlightKeys.folders)
        defaults.set(true, forKey: migratedKey)
        return nil
    }

    /// Migrates once if needed, then loads settings from `ganymede.toml`.
    /// When reading or migration fails, returns the error (for Settings to
    /// display) and falls back to any unmigrated `UserDefaults` values so the
    /// app can still open Settings.
    static func load(
        defaults: UserDefaults = .standard,
        store: any GanymedeConfigStore = SystemGanymedeConfigStore()
    ) -> LoadResult {
        let migrationError = migrateIfNeeded(defaults: defaults, store: store)
        do {
            let file = try store.read()
            var loaded = settings(from: file)
            if migrationError != nil {
                applyUnmigratedFallbacks(to: &loaded, file: file, defaults: defaults)
            }
            return LoadResult(settings: loaded, error: migrationError)
        } catch {
            // An unreadable file may hold a choice, Off included: MCP stays
            // off until it reads (#1297).
            var fallback = Settings()
            fallback.mcpMode = .off
            applyUnmigratedFallbacks(to: &fallback, file: [:], defaults: defaults)
            return LoadResult(settings: fallback, error: migrationError ?? error.localizedDescription)
        }
    }

    /// Read-only view of `ganymede.toml` settings without performing migration
    /// writes (#1092). Used by headless `Ganymede --service-control status` so
    /// the standalone menu bar helper reads the migrated MCP mode without
    /// linking `GanymedeFFI` or mutating config files on status queries.
    static func readOnlySettings(
        defaults: UserDefaults = .standard,
        store: any GanymedeConfigStore = SystemGanymedeConfigStore()
    ) -> Settings {
        do {
            let file = try store.read()
            // No keys: `.full`, what the bundled ganymede's background server
            // does (tlockney/ganymede#1114: `--role background` serves MCP
            // unless `mcp_enabled = false`).
            var loaded = settings(from: file)
            if !defaults.bool(forKey: migratedKey) {
                applyUnmigratedFallbacks(to: &loaded, file: file, defaults: defaults)
            }
            return loaded
        } catch {
            // Unreadable: it may hold a choice, Off included, so report Off.
            var fallback = Settings()
            fallback.mcpMode = .off
            if !defaults.bool(forKey: migratedKey) {
                applyUnmigratedFallbacks(to: &fallback, file: [:], defaults: defaults)
            }
            return fallback
        }
    }

    private static func applyUnmigratedFallbacks(
        to result: inout Settings,
        file: [String: Any],
        defaults: UserDefaults
    ) {
        if !hasMCPChoice(in: file),
           let raw = defaults.string(forKey: AppMCP.modeKey),
           let mode = MCPMode(rawValue: raw) {
            result.mcpMode = mode
            result.mcpChoiceRecorded = true
        }
        if file["mcp_images"] == nil, defaults.object(forKey: AppMCP.imagesKey) != nil {
            result.mcpImages = defaults.bool(forKey: AppMCP.imagesKey)
        }
        if (file["tailscale"] as? [String: Any])?["allow"] == nil,
           let allow = defaults.stringArray(forKey: AppTailnet.allowKey) {
            result.tailnetAllow = allow
        }
        if (file["host"] as? [String: Any])?["read"] == nil,
           let paths = defaults.stringArray(forKey: SpotlightKeys.folders) {
            result.hostFolders = paths.map { URL(fileURLWithPath: $0, isDirectory: true) }
        }
    }

    /// Reads `ganymede.toml` and merges the Mac app's launch-only keys
    /// (`root_dir`, `static_dir`, `quiet`, optional `cookie_secret_file`,
    /// gateway remote, and in-memory keychain `mcp_token`) for
    /// `ganymede_server_start`. Never writes to `ganymede.toml`.
    static func launchConfig(
        store: any GanymedeConfigStore = SystemGanymedeConfigStore(),
        rootDir: String,
        staticDir: String,
        cookieSecretFile: String? = nil,
        gatewayURL: String? = nil,
        gatewayToken: String? = nil,
        gatewayName: String? = nil,
        mcpMode: MCPMode,
        mcpImages: Bool,
        mcpToken: String?,
        fallbackHostFolders: [URL]
    ) -> (config: [String: any Sendable], error: String?) {
        var config: [String: any Sendable]
        var readError: String?
        do {
            config = GanymedeConfig.sendableDictionary(try store.read())
        } catch {
            config = [:]
            readError = error.localizedDescription
        }

        // Launch-only keys for the embedded server: always bind loopback with
        // remote access off and a fresh per-launch random token (never let a
        // `ganymede.toml` `ip`, `allow_remote_access`, or `token` expose `/`
        // or bypass session auth), and never open a second kernel provider
        // socket on the embedded server.
        config["root_dir"] = rootDir
        config["static_dir"] = staticDir
        config["quiet"] = true
        config["ip"] = "127.0.0.1"
        config["allow_remote_access"] = false
        config["trust_xheaders"] = false
        config.removeValue(forKey: "token")
        config.removeValue(forKey: "kernel_providers")
        if var tailscale = config["tailscale"] as? [String: any Sendable] {
            // `mergeTailnet` activates `[tailscale] allow` and `trust_xheaders`
            // only when embedded tailnet sharing is on; `whois` requires a
            // tailnet `ip` and would refuse to start on 127.0.0.1.
            tailscale["allow"] = [String]()
            tailscale["whois"] = false
            config["tailscale"] = tailscale
        }
        if let cookieSecretFile {
            config["cookie_secret_file"] = cookieSecretFile
        }

        if let gatewayURL {
            config["gateway_url"] = gatewayURL
            if let gatewayToken {
                config["gateway_token"] = gatewayToken
            } else {
                config.removeValue(forKey: "gateway_token")
            }
            if let trimmedName = gatewayName?.trimmingCharacters(in: .whitespaces), !trimmedName.isEmpty {
                config["gateway_name"] = trimmedName
            } else {
                config.removeValue(forKey: "gateway_name")
            }
        }

        if mcpMode != .off, let mcpToken, !mcpToken.isEmpty {
            config.merge(AppMCP.serverConfig(mode: mcpMode, images: mcpImages, token: mcpToken)) { $1 }
        } else {
            config["mcp_enabled"] = false
            config.removeValue(forKey: "mcp_token")
        }

        // The Mac embedded server is rooted at `/`: if `ganymede.toml` does not
        // set `[host] read`, default it to `[]` (or fallback folders on read
        // error) rather than letting Ganymede's `[""]` default expose the whole
        // disk, while keeping any `[host] edit_self` / `[host] run` from the file.
        var host = (config["host"] as? [String: any Sendable]) ?? [:]
        if host["read"] == nil {
            host["read"] = readError != nil
                ? fallbackHostFolders.map { FolderEntry.serverPath($0) }
                : [String]()
        }
        config["host"] = host

        // Cross-origin isolate `/kernel.html` and its module Workers so in-app
        // Pyodide gets `SharedArrayBuffer` for interrupts and DriveFS (#292).
        AppKernels.mergeStaticHeaders(into: &config)

        return (config, readError)
    }

    /// Merges active `tailscale serve` launch settings (`local_hostnames`,
    /// `trust_xheaders`, `[tailscale] allow`) into a launch config while
    /// preserving any other `local_hostnames` or `[tailscale]` keys from
    /// `ganymede.toml`.
    static func mergeTailnet(
        into config: [String: any Sendable],
        dnsName: String,
        allow: [String]
    ) -> [String: any Sendable] {
        var merged = config
        var hostnames = (merged["local_hostnames"] as? [any Sendable])?.compactMap { $0 as? String }
            ?? (merged["local_hostnames"] as? [String])
            ?? ["localhost"]
        if !hostnames.contains("localhost") { hostnames.insert("localhost", at: 0) }
        if !hostnames.contains(dnsName) { hostnames.append(dnsName) }
        merged["local_hostnames"] = hostnames
        merged["trust_xheaders"] = true
        var tailscale = (merged["tailscale"] as? [String: any Sendable]) ?? [:]
        tailscale["allow"] = allow
        merged["tailscale"] = tailscale
        return merged
    }
}

/// Whether the background server is still owed a restart to read
/// `[kernel_providers]` (ganymede#1302). `KernelProviderSettings` sets it with
/// the write and `ThisMacChecks` clears it. Kept in `defaults`, so it survives
/// a quit; in memory with none.
@MainActor
final class KernelProviderRestart {
    static let key = "kernelProviderRestartOwed"
    private let defaults: UserDefaults?
    private var inMemory = false
    /// How many times `owe` ran in this process: a check that was out when it
    /// did asked without it, so another check follows.
    private(set) var writes = 0

    init(defaults: UserDefaults? = nil) {
        self.defaults = defaults
    }

    var isOwed: Bool { defaults?.bool(forKey: Self.key) ?? inMemory }

    func owe() {
        set(true)
        writes += 1
    }

    /// Nothing is owed any more. `writes` is the count when the caller began:
    /// a restart owed since then stays owed.
    func settle(ifWrites writes: Int? = nil) {
        if let writes, writes != self.writes { return }
        set(false)
    }

    private func set(_ owed: Bool) {
        inMemory = owed
        defaults?.set(owed, forKey: Self.key)
    }
}

/// Turns `[kernel_providers]` on in `ganymede.toml` for the background
/// server, which opens the socket the in-app kernels register over only with
/// it (ganymede#1302). It writes only as the background server is turned on,
/// or while it is on.
@MainActor
@Observable
final class KernelProviderSettings {
    /// Why the last write, or the read before it, failed.
    private(set) var error: String?
    @ObservationIgnored private let store: any GanymedeConfigStore
    @ObservationIgnored private let restart: KernelProviderRestart
    @ObservationIgnored private let identity: () -> KernelProviderReservation.AppIdentity?

    init(
        store: any GanymedeConfigStore,
        restart: KernelProviderRestart,
        identity: @escaping () -> KernelProviderReservation.AppIdentity? = {
            KernelProviderReservation.currentIdentity()
        }
    ) {
        self.store = store
        self.restart = restart
        self.identity = identity
    }

    /// Before Settings turns the background server on: writes, so the server
    /// starts with the setting and no restart is owed. A failure stays in
    /// `error`, and the server is turned on all the same.
    func serverTurningOn() {
        _ = write()
    }

    /// At app start and when the background server's status is read again:
    /// nothing unless it is enabled. A server that was on may have started
    /// without what is written here, so a write owes it a restart.
    func serverStatusChanged(_ status: SMAppService.Status) {
        guard status == .enabled else { return }
        if write() { restart.owe() }
    }

    /// Writes what `KernelProviderReservation.missingPatch` says is missing,
    /// and whether it wrote.
    private func write() -> Bool {
        do {
            let config = try store.read()
            guard let patch = KernelProviderReservation.missingPatch(in: config, identity: identity)
            else {
                error = nil
                // Turned off since: a restart would open no socket.
                if !KernelProviderReservation.opensSocket(config) { restart.settle() }
                return false
            }
            try store.set(patch)
            error = nil
            return true
        } catch {
            self.error = error.localizedDescription
            return false
        }
    }
}

/// Records a change of the MCP mode in `ganymede.toml` and restarts the
/// background server for it (#1297): the decision `AppModel.setMCP` makes,
/// apart from the model so tests drive the real code path with a fake config
/// store, status and backend.
@MainActor
@Observable
final class MCPSettingsController {
    /// Whether `ganymede.toml` records an MCP choice. Until it does, Settings
    /// shows the default, and picking any mode writes it.
    @ObservationIgnored private(set) var choiceRecorded: Bool
    /// The last background server restart's error, shown in Settings › MCP
    /// and under Background Server. Cleared when a change starts.
    private(set) var restartError: String?
    @ObservationIgnored private let store: any GanymedeConfigStore
    @ObservationIgnored private let backgroundStatus: @Sendable () -> SMAppService.Status
    @ObservationIgnored private let backend: any ServiceControlBackend
    /// Queues at most one waiting restart of the background server.
    @ObservationIgnored private var gate = BackgroundServerRestartGate()
    /// Restarts run one at a time, in the order asked for.
    @ObservationIgnored private var restartTask: Task<Void, Never>?

    init(
        choiceRecorded: Bool,
        store: any GanymedeConfigStore,
        backgroundStatus: @escaping @Sendable () -> SMAppService.Status,
        backend: any ServiceControlBackend
    ) {
        self.choiceRecorded = choiceRecorded
        self.store = store
        self.backgroundStatus = backgroundStatus
        self.backend = backend
    }

    /// Writes `mode` and `images` to `ganymede.toml` when that changes what is
    /// shown or no choice is recorded yet (`SharedConfig.shouldWriteMCP`), and
    /// clears the restart error. Returns whether it wrote; throws the store's
    /// error, leaving the choice as it was.
    func record(
        mode: MCPMode, images: Bool, current: MCPMode, currentImages: Bool
    ) throws -> Bool {
        guard SharedConfig.shouldWriteMCP(
            mode: mode, images: images, current: current, currentImages: currentImages,
            recorded: choiceRecorded
        ) else { return false }
        restartError = nil
        try store.set(SharedConfig.mcpPatch(mode: mode, images: images))
        choiceRecorded = true
        return true
    }

    /// Clears the restart error, as when the background server is no longer
    /// enabled and there is no restart to have failed.
    func clearRestartError() {
        restartError = nil
    }

    /// Restarts the background server, if it is enabled, since it reads the
    /// MCP settings in `ganymede.toml` only when it starts. Its kernels restart
    /// with it. Runs off the main thread, as unregistering waits for launchd.
    /// `finished` runs on the main actor with whether a restart ran or failed
    /// (so the status may have changed), before an error is set. A restart
    /// already waiting covers a later change (`BackgroundServerRestartGate`).
    /// Returns whether a restart was queued: when not (the server isn't
    /// enabled, or one is already waiting), `finished` never runs.
    @discardableResult
    func restartBackgroundServer(finished: @escaping @MainActor (Bool) -> Void = { _ in }) -> Bool {
        queueRestart(stillNeeded: nil, finished: finished)
    }

    /// Restarts a background server left over from before an update (#1424)
    /// through the same gate and queue as `restartBackgroundServer`, and
    /// returns whether it restarted or failed to (so the status may have
    /// changed). `stillNeeded` is asked when the queued restart's turn comes,
    /// after any restart ahead of it finished: when it answers no, nothing
    /// restarts and this returns false. `finished` runs as
    /// `restartBackgroundServer`'s does. False, without asking or running
    /// either, when the server isn't enabled or a restart is already waiting
    /// (which covers this one).
    func restartForUpdate(
        stillNeeded: @escaping @MainActor () async -> Bool,
        finished: @escaping @MainActor (Bool) -> Void = { _ in }
    ) async -> Bool {
        await withCheckedContinuation { continuation in
            let queued = queueRestart(
                stillNeeded: stillNeeded,
                finished: { changed in
                    finished(changed)
                    continuation.resume(returning: changed)
                },
                skipped: { continuation.resume(returning: false) })
            if !queued { continuation.resume(returning: false) }
        }
    }

    /// Queues one restart behind the ones asked for before. `skipped` runs
    /// instead of `finished` when `stillNeeded` says no or the controller is
    /// gone before the restart finishes.
    private func queueRestart(
        stillNeeded: (@MainActor () async -> Bool)?,
        finished: @escaping @MainActor (Bool) -> Void,
        skipped: @escaping @MainActor () -> Void = {}
    ) -> Bool {
        guard gate.request(status: backgroundStatus()) else { return false }
        let previous = restartTask
        let backend = self.backend
        restartTask = Task { [weak self] in
            await previous?.value
            self?.gate.started()
            if let stillNeeded, !(await stillNeeded()) {
                skipped()
                return
            }
            let result = await Task.detached(priority: .userInitiated) { () -> (restarted: Bool, error: String?) in
                do {
                    return (try ServiceControlCLI.restartServerIfEnabled(backend: backend), nil)
                } catch {
                    return (false, error.localizedDescription)
                }
            }.value
            guard let self else {
                skipped()
                return
            }
            finished(result.restarted || result.error != nil)
            // After `finished`, whose status refresh clears the error when the
            // server is no longer enabled: a failed restart shows its error.
            self.restartError = result.error
        }
        return true
    }

    /// Waits for the restarts asked for so far (tests).
    func waitForRestarts() async {
        await restartTask?.value
    }
}
#endif
