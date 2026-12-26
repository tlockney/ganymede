import CryptoKit
import Foundation
import Observation
#if os(macOS)
import AppKit
import Darwin
import ServiceManagement
import UniformTypeIdentifiers
#else
import UIKit
#endif

/// Owns the app's server. On macOS one server, rooted at `/`, serves
/// every window: each opens a notebook or folder by its absolute path
/// (`WindowTarget`), so opening a file anywhere needs no restart and the
/// page keeps one origin. On iOS one multi-root server serves the app's own
/// `Ganymede` folder alongside every user-picked folder (#465).
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    /// The page for the default window (iOS, and terminals' restarts).
    private(set) var url: URL?
    /// The URL the server printed, with its token; windows build their
    /// page from it.
    private(set) var serverURL: URL?
    /// The folder the running server was started on: `root` changes as
    /// soon as a restart is asked for, this once the new server listens
    /// (#640). Nil while none is up.
    private(set) var servedRoot: URL?
    /// The remote the running server runs kernels on (`gateway_url`), as
    /// it was started: `kernelRemoteID` changes as soon as a switch is
    /// asked for, this once the new server listens, so an answer from the
    /// old server isn't read as the new remote's (#854).
    private(set) var servedKernels = ServedKernels()
    /// The folder the last failed start was for, set with `error`.
    private(set) var failedRoot: URL?
    private(set) var error: String?
    /// The number (`startsRequested`) of the latest start that has begun:
    /// the page loads again for each, even when the URL comes back the
    /// same, and views watch it rather than `url` going nil, which a quick
    /// start can skip (#640).
    private(set) var serverStart = 0
    /// Counts the starts asked for, and numbers them: once a window sees
    /// one, its page waits for that start's page, though the start may be
    /// queued behind another (#640).
    private(set) var startsRequested = 0
    /// Counts failed starts, set with `error` and `failedRoot`: each one is
    /// a change even with the same message (#640).
    private(set) var startFailures = 0
    /// The notebook folder: on macOS the last folder opened, which a window
    /// opened on nothing shows; on iOS the folder the server serves.
    private(set) var root: URL
    /// Other machines: servers for kernels and terminals, SSH for shells.
    private(set) var remotes: [Remote]
    /// The remote kernels run on; nil for this device.
    private(set) var kernelRemoteID: UUID?
    /// Coordinates saving unsaved notebooks before restarting the server on
    /// kernel location changes (#808).
    let kernelSwitchGuard = SwitchSaveCoordinator()
    /// Set when a token or the remotes could not be saved; the page shows
    /// it in an alert.
    var keychainError: String?
    /// Set when a connected machine couldn't be mounted (#701); the page
    /// shows it in its own alert, not under "Keychain".
    var machineError: String?
    /// Why each machine's mount last failed, by id: observed, so the remote
    /// editor's footer says why as soon as it fails (#1277). Written only
    /// when it changes, since every sync passes through here.
    private var machineFailures: [String: String] = [:]
    private let store: RemoteStore
    /// Tokens the keychain refused to store, used until the app quits.
    @ObservationIgnored private var unsavedTokens: [UUID: String] = [:]
    /// The machines mounted on the running server (#701): each id with the
    /// URL and token it was mounted with.
    @ObservationIgnored private var mounted: [String: String] = [:]
    /// Counts the times a machine's mount was made or taken away, which a
    /// password machine's terminal waits on (`server(of:)`, #706).
    private(set) var mountChanges = 0
    /// The remotes whose server the app verified is this Mac's own Ganymede
    /// (#883), by remote id: their windows are this Mac's place. Empty on
    /// iOS, where nothing verifies. The checks that find them, and the
    /// watches that keep them, are `ThisMacChecks`.
    var thisMac: ThisMacServers {
        #if os(macOS)
        thisMacChecks.servers
        #else
        ThisMacServers()
        #endif
    }
    #if os(macOS)
    @ObservationIgnored private let thisMacChecks = ThisMacChecks()
    @ObservationIgnored private let backgroundServerService: any BackgroundServerService =
        DisabledBackgroundServerService.defaultService()
    /// Controls the persistent `GanymedeMenuBar.app` LaunchAgent (#1092).
    let menuBarAgent: MenuBarAgentController
    /// Registers the in-app kernels (`AppKernels`) with any verified
    /// background server that advertises `kernel_providers_socket` (#941, #292).
    @ObservationIgnored private let kernelProviders = KernelProviderManager()
    /// All verified bundled servers found on this Mac (#924), whether or not
    /// added as a remote.
    var verifiedBackgroundServers: [ThisMacServer] { thisMacChecks.verifiedServers }
    /// The verified background server currently mounted for local routing
    /// (#954), when the background LaunchAgent is enabled and verified.
    var verifiedBackgroundServer: ThisMacServer? {
        backgroundServerStatus == .enabled ? thisMacChecks.backgroundServer : nil
    }
    /// The current LaunchAgent registration status (#954).
    private(set) var backgroundServerStatus: SMAppService.Status = .notRegistered
    /// Whether the background server LaunchAgent is enabled and owns tailnet
    /// sharing for this Mac (#954).
    var backgroundOwnsTailnet: Bool {
        BackgroundServerRouting.backgroundOwnsTailnet(backgroundServerStatus)
    }
    /// Whether a window's launch check was made this turn of the main
    /// runloop, so the rest of that turn's windows take its answer (#883).
    @ObservationIgnored private var windowCheckTaken = false
    #endif
    /// The app's SSH key, for SSH remotes on iOS (the Mac uses its own
    /// ssh and keys).
    private(set) var sshKey: Curve25519.Signing.PrivateKey?
    private let sshKeys = SSHKeyStore(secrets: UITestHarness.secretStore(fallback: KeychainStore()))
    /// Host keys trusted on first use, per remote.
    let hostKeys = HostKeyStore(defaults: UITestHarness.defaults)
    /// Manages local `127.0.0.1` SSH tunnels for remotes with `Remote.SSHTunnel` (#707).
    let sshTunnels: SSHTunnelManager
    /// Detected server kind and capabilities per connected machine remote (#706).
    let remoteCapabilities = RemoteCapabilitiesStore()
    #if os(macOS)
    /// Backing store for `ganymede.toml` (`ganymede_config_read` / `set`, #902).
    @ObservationIgnored private let configStore: any GanymedeConfigStore = SystemGanymedeConfigStore(
        directory: UITestHarness.active?.configDirectory.path
    )
    /// Error reading or migrating `ganymede.toml`, shown in Settings rather than dropped.
    private(set) var configError: String?
    /// Error saving MCP settings to `ganymede.toml`, shown in Settings › MCP.
    private(set) var mcpConfigError: String?
    /// Error restarting the background server after an MCP change, shown in Settings › MCP (#1297).
    var mcpRestartError: String? { mcpSettings.restartError }
    /// Decides whether an MCP change writes `ganymede.toml` and restarts the
    /// background server. Until a choice is recorded, Settings shows the
    /// default, and picking any mode writes it.
    @ObservationIgnored private let mcpSettings: MCPSettingsController
    /// Turns `[kernel_providers]` on for the background server
    /// (ganymede#1302).
    @ObservationIgnored private let kernelProviderSettings: KernelProviderSettings
    /// Why that setting couldn't be read or written, shown in Settings ›
    /// General under Background Server.
    var kernelProviderError: String? { kernelProviderSettings.error }
    /// Error saving `[tailscale] allow` to `ganymede.toml`, shown in Settings › Tailnet.
    private(set) var tailnetConfigError: String?
    /// What agents outside the app may do through the server's `/mcp`
    /// (#304).
    private(set) var mcpMode: MCPMode
    /// Whether `/mcp` sends images in outputs to the model.
    private(set) var mcpImages: Bool
    /// The MCP token (`mcp_token`, which only `/mcp` accepts) while MCP is
    /// on, kept in the keychain so the config agents were given keeps
    /// working; nil while it is off.
    private(set) var mcpToken: String?
    /// The `jpserver-<pid>.json` written while the embedded server runs (#934),
    /// so `ganymede serve`, `ui` and `mcp` can discover it (carrying `mcp_token`
    /// only while MCP is on).
    @ObservationIgnored private var serverInfoFile: URL?
    /// Authenticated App Group Unix socket bridge allowing `GanymedeMenuBar.app`
    /// to monitor and control non-in-app OS kernels on the embedded server
    /// without exposing the embedded session token on disk or over the wire (#1093).
    @ObservationIgnored private var embeddedBridge: EmbeddedKernelBridgeServer?
    /// Whether the server is shared on the tailnet through `tailscale
    /// serve` (`AppTailnet`); off by default.
    private(set) var tailnetShare: Bool
    /// The tailnet logins (or tags) let in without the token while shared.
    private(set) var tailnetAllow: [String]
    /// Where other devices open the server while it is shared.
    private(set) var tailnetURL: URL?
    /// Why sharing on the tailnet failed, if it did.
    private(set) var tailnetError: String?
    #endif

    @ObservationIgnored private var server: ServerHost?
    /// Server starts and stops, run one after another. Both block (a start
    /// until the server listens, a stop until its kernels are shut down),
    /// so they run off the main actor and only their results come back.
    @ObservationIgnored private var queue: Task<Void, Never>?
    @ObservationIgnored private var queued = 0
    #if os(macOS)
    /// Files the Finder asked to open, for the notebook windows (#228).
    let openRequests = OpenRequests()
    /// The login shell's PATH, which kernels need before the server starts.
    @ObservationIgnored private var pathReady: Task<Void, Never>?
    #endif
    private let defaults = UITestHarness.defaults
    /// Where the server is started and stopped: at the QoS of its own
    /// threads (#192).
    nonisolated private static let serverQueue = DispatchQueue(label: "ganymede.server", qos: .default)
    #if os(iOS)
    /// The app's own Documents folder, shown in the Files app under On My iPad/iPhone.
    static var documentsDirectory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }
    /// All folders listed in the iPad/iPhone sidebar (#465): the app's own
    /// `Ganymede` folder first, followed by every persisted picked folder.
    private(set) var mountedFolders: [FolderMount] = []
    /// Active multi-root mount table for server config and path translation.
    var mountTable: MountTable { MountTable(folders: mountedFolders) }
    /// Set when adding or removing a folder fails; shown in an alert.
    var folderError: String?
    /// Bumped whenever a folder mount is added or removed, so sidebars refresh.
    private(set) var mountsVersion = 0
    /// Coordinates saving unsaved notebooks before removing a mounted folder (#465, #808).
    let folderRemoveGuard = SwitchSaveCoordinator()
    /// Active security-scoped folder URLs, keyed by `FolderMount.id`. Each
    /// scope stays held until `ganymede_server_remove_mount` finishes draining.
    @ObservationIgnored private var activeScopes: [UUID: URL] = [:]
    @ObservationIgnored private let folderStore: MountedFolderStore
    /// While the examples are being added to the app's folder (#463).
    @ObservationIgnored private var addingExamples: Task<Void, Never>?
    /// Bumped when they were, so every window's sidebar lists again.
    private(set) var examplesCopied = 0
    /// Coalesces concurrent iOS server-liveness probes across `readyServer()`
    /// and `scenePhase == .active` (#1002).
    @ObservationIgnored private let resumeGate = ServerResumeGate()
    /// Notebooks asked to open by `OpenNotebookIntent` or `NewNotebookIntent` (#1002).
    private(set) var pendingIntentOpens: [URL] = []

    func enqueueIntentOpen(_ url: URL) {
        let standardized = url.standardizedFileURL
        guard !pendingIntentOpens.contains(standardized) else { return }
        pendingIntentOpens.append(standardized)
    }

    func takePendingIntentOpens() -> [URL] {
        let items = pendingIntentOpens
        pendingIntentOpens = []
        return items
    }
    #endif

    private init() {
        let defaults = UITestHarness.defaults
        let store = RemoteStore(
            defaults: defaults,
            secrets: UITestHarness.secretStore(fallback: KeychainStore())
        )
        let saved = store.load()
        self.store = store
        remotes = saved.remotes
        kernelRemoteID = saved.kernels
        keychainError = saved.problem
        sshKey = sshKeys.load()
        #if os(macOS)
        menuBarAgent = MenuBarAgentController(defaults: defaults)
        backgroundServerStatus = backgroundServerService.status
        let loadedConfig = SharedConfig.load(defaults: defaults, store: configStore)
        mcpMode = loadedConfig.settings.mcpMode
        mcpImages = loadedConfig.settings.mcpImages
        // With no choice recorded, `mcpMode` is Edit and run in memory only:
        // `ganymede.toml` is shared with hand-run servers, so the app doesn't
        // write the default there (#1297).
        let backgroundService = backgroundServerService
        mcpSettings = MCPSettingsController(
            choiceRecorded: loadedConfig.settings.mcpChoiceRecorded,
            store: configStore,
            backgroundStatus: { backgroundService.status },
            backend: SystemServiceControlBackend()
        )
        kernelProviderSettings = KernelProviderSettings(store: configStore)
        tailnetAllow = loadedConfig.settings.tailnetAllow
        configError = loadedConfig.error
        tailnetShare = defaults.bool(forKey: AppTailnet.shareKey)
        if let uitestRoot = UITestHarness.active?.root {
            root = uitestRoot
        } else if let path = defaults.string(forKey: Keys.root),
                  FileManager.default.fileExists(atPath: path) {
            root = URL(fileURLWithPath: path, isDirectory: true)
        } else {
            root = FileManager.default.homeDirectoryForCurrentUser
        }
        sshTunnels = SSHTunnelManager(connector: MacSSHTunnelConnector())
        #else
        let appFolder: URL
        if let uitestRoot = UITestHarness.active?.root {
            appFolder = uitestRoot
        } else {
            appFolder = Self.documentsDirectory
        }
        try? FileManager.default.createDirectory(at: appFolder, withIntermediateDirectories: true)
        root = appFolder
        let folderStore = MountedFolderStore(defaults: defaults)
        self.folderStore = folderStore
        final class WeakModelBox: @unchecked Sendable {
            weak var model: AppModel?
        }
        let modelBox = WeakModelBox()
        let hostKeysStore = HostKeyStore(defaults: defaults)
        // Start paused on iOS so a cold background App Intent launch never opens
        // SSH tunnels before an actual foreground scene becomes active (#1035).
        sshTunnels = SSHTunnelManager(
            connector: IOSSSHTunnelConnector(
                keyProvider: { modelBox.model?.sshKey },
                hostKeys: hostKeysStore
            ),
            initiallyPaused: true
        )
        #endif
        #if os(macOS)
        if mcpMode != .off { mcpToken = mcpKeychainToken() }
        // A crashed run's server info file holds the MCP token; clear it
        // whether or not MCP is on now.
        AppMCP.removeStaleServerInfo(in: AppMCP.runtimeDirectory())
        // A this-Mac check's answer is matched against the remotes as they
        // are when it applies: a remote added or edited meanwhile is read
        // as it is now (#883).
        thisMacChecks.remotes = { [weak self] in self?.remotes ?? [] }
        thisMacChecks.token = { [weak self] id in
            guard let self else { return nil }
            return ThisMacServers.bearerToken(for: id, in: self.remotes, secret: { self.token(for: $0) })
        }
        thisMacChecks.onVerifiedServersChanged = { [weak self] servers in
            self?.kernelProviders.sync(servers: servers)
        }
        thisMacChecks.appRoot = { [weak self] in
            self?.root ?? FileManager.default.homeDirectoryForCurrentUser
        }
        thisMacChecks.onServersChanged = { [weak self] in
            self?.syncMachines(refreshTrust: false)
        }
        // A background server left over from before an update is restarted
        // when no kernel runs on it, else the person is asked (#1424).
        thisMacChecks.configureStaleServerHandling { [weak self] stillNeeded in
            await self?.restartBackgroundServerForUpdate(stillNeeded: stillNeeded) ?? false
        }
        assert(thisMacChecks.isStaleServerHandlingConfigured, "stale background server handling not configured (#1441)")
        // Already on: it may have started without the setting. Before the
        // first check, which then restarts it (ganymede#1302).
        if backgroundServerStatus == .enabled { enableKernelProviders() }
        #else
        modelBox.model = self
        loadInitialMounts(appFolder: appFolder)
        #endif
        sshTunnels.onEndpointsChanged = { [weak self] in
            self?.syncMachines(refreshTrust: false, syncTunnels: false)
        }
        sshTunnels.onTunnelConnected = { id in
            PlaceReachability.shared.recheck(id.uuidString)
        }
        sshTunnels.onTunnelDropped = { id in
            PlaceReachability.shared.recorded(false, for: id.uuidString)
        }
    }

    #if os(macOS)
    /// Takes PATH from the login shell in the background (see LoginShell);
    /// servers wait for it.
    func adoptLoginShellPath() {
        pathReady = Task.detached(priority: .userInitiated) { LoginShell.adoptPath() }
    }
    #endif

    /// Starts the server unless it is running or about to.
    func startIfNeeded() {
        if server == nil && error == nil && queued == 0 {
            start()
        }
    }

    /// (Re)starts the server. Returns at once: `url` is set when it
    /// listens, `error` if it fails.
    func start() {
        url = nil
        serverURL = nil
        servedRoot = nil
        servedKernels.clear()
        failedRoot = nil
        error = nil
        #if os(macOS)
        removeServerInfo()
        // The server this start replaces stops below: nothing it verified is
        // mounted any more (#883). A first start replaces nothing, and keeps
        // what a window's check found before it came up.
        if server != nil { stopThisMacTrust() }
        #endif
        guard let web = Bundle.main.url(forResource: "web", withExtension: nil) else {
            error = "The app bundle has no web folder; build it with apps/apple/scripts/bootstrap.sh."
            return
        }
        #if os(macOS)
        let launch = SharedConfig.launchConfig(
            store: configStore,
            rootDir: Self.serverRoot(root),
            staticDir: web.path,
            gatewayURL: kernelRemote?.serverURL,
            gatewayToken: kernelRemote.map { bearerToken(for: $0.id) },
            gatewayName: kernelRemote?.title,
            mcpMode: mcpMode,
            mcpImages: mcpImages,
            mcpToken: mcpToken,
            fallbackHostFolders: SpotlightSettings.shared.folders
        )
        let settings = launch.config
        if let readError = launch.error {
            configError = readError
        } else if defaults.bool(forKey: SharedConfig.migratedKey) {
            configError = nil
        }
        #else
        var config: [String: any Sendable] = [
            "static_dir": web.path,
            "quiet": true,
        ]
        AppKernels.mergeStaticHeaders(into: &config)
        if let remote = kernelRemote {
            config.merge(Remote.gatewayServerConfig(for: remote, token: bearerToken(for: remote.id))) { $1 }
        }
        if let support = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
        ) {
            config["cookie_secret_file"] = support.appendingPathComponent("cookie_secret").path
        }
        let settings = config
        #endif
        #if os(macOS)
        let path = pathReady
        #endif
        #if os(macOS)
        let tailnetAllow = BackgroundServerRouting.embeddedTailnetAllow(
            backgroundStatus: backgroundServerStatus,
            tailnetShare: tailnetShare,
            tailnetAllow: self.tailnetAllow)
        #endif
        // The folder this start serves: `root` may change before it runs.
        let launchedRoot = serverRootFolder
        // The remote this start runs kernels on: the choice may change
        // before it runs (#854).
        let launchedKernels = servedKernels.ticket(for: kernelRemote)
        startsRequested += 1
        let number = startsRequested
        enqueue { [self] in
            // A start queued behind another that has since finished: its
            // page goes too, so the page loads again for this server even
            // on the same port (#640). An earlier start's failure goes
            // too: it isn't this start's (failures are counted in
            // `startFailures`).
            serverStart = number
            url = nil
            serverURL = nil
            servedRoot = nil
            servedKernels.clear()
            error = nil
            failedRoot = nil
            #if os(macOS)
            stopEmbeddedBridge()
            await path?.value
            let serverVersion = await Task.detached(priority: .utility) {
                SystemThisMacProbe().bundledVersion
            }.value
            // Shared on the tailnet: Tailscale names this Mac, and the
            // server lets that name and the listed logins in.
            var withTailnet = settings
            var tailnetName: String?
            tailnetURL = nil
            tailnetError = nil
            if tailnetAllow.isEmpty, let port = defaults.object(forKey: AppTailnet.servedPortKey) as? Int {
                // Sharing was turned off: remove the app's handler here, in
                // the queue, after any earlier start's `serve`.
                defaults.removeObject(forKey: AppTailnet.servedPortKey)
                await Task.detached(operation: { AppTailnet.unserve(port: port) }).value
            } else if !tailnetAllow.isEmpty {
                switch await Task.detached(operation: { AppTailnet.prepare(allow: tailnetAllow) }).value {
                case .success(let prepared):
                    withTailnet = SharedConfig.mergeTailnet(
                        into: withTailnet, dnsName: prepared.name, allow: tailnetAllow
                    )
                    tailnetName = prepared.name
                case .failure(let failure):
                    tailnetError = failure.message
                }
            }
            let launched = withTailnet
            #else
            let launched = settings
            #endif
            let old = server
            server = nil
            // The page's origin includes the port, and the web app's saved
            // state (local storage, agent sessions) belongs to the origin:
            // ask for the port it has been on (#1226).
            let ports = ServerPorts.candidates(in: defaults, replacing: old?.url.port)
            // On a Default-QoS queue, not in a task: the call waits on the
            // server's Rust threads, which run at Default, and a
            // user-initiated thread waiting on them is a priority
            // inversion (#192). A detached task would be escalated to
            // this main-actor task's priority as soon as it is awaited;
            // a continuation does not escalate the queue's work.
            #if os(macOS)
            let result: Result<ServerHost, Error> = await withCheckedContinuation { done in
                Self.serverQueue.async {
                    old?.stop()
                    done.resume(returning: Result { try AppModel.launch(launched, ports) })
                }
            }
            #else
            // Stop and drain `old` BEFORE releasing vanished security-scoped
            // resources or snapshotting `"mounts"` so queued add/remove folder
            // operations have already settled and scopes stay live until drained (#465).
            let result: Result<ServerHost, Error> = await MultiRootLifecycle.restart(
                stopOld: {
                    await withCheckedContinuation { done in
                        Self.serverQueue.async {
                            old?.stop()
                            done.resume()
                        }
                    }
                },
                refreshAndSnapshot: {
                    refreshPickedFolderAvailability()
                    return MountedFolders.serverConfigMounts(for: mountTable)
                },
                launch: { mounts in
                    var config = launched
                    config["mounts"] = mounts
                    return await withCheckedContinuation { done in
                        Self.serverQueue.async {
                            done.resume(returning: Result { try AppModel.launch(config, ports) })
                        }
                    }
                }
            )
            #endif
            switch result {
            case .success(let host):
                server = host
                // Before the page loads, so its first kernel list has it.
                #if os(macOS)
                AppKernels.shared.notebookRoot = serverRootFolder
                #else
                AppKernels.shared.notebookRoot = nil
                AppKernels.shared.mountTable = mountTable
                #endif
                do {
                    try AppKernels.shared.serve(host)
                } catch {
                    NSLog("Ganymede: the in-app kernel didn't register: %@", error.localizedDescription)
                }
                serverURL = host.url
                // A new server has no mounts; before the page loads.
                mounted = [:]
                syncMachines(fromStart: true)
                servedRoot = launchedRoot
                servedKernels.listening(launchedKernels)
                url = pageURL(host.url)
                #if os(macOS)
                writeServerInfo(host.url, settings: launched, version: serverVersion)
                startEmbeddedBridge(for: host.url, root: launchedRoot, version: serverVersion)
                #endif
                if let port = host.url.port {
                    ServerPorts.record(port, in: defaults)
                }
                #if os(macOS)
                if let name = tailnetName, let port = host.url.port {
                    let ours = defaults.object(forKey: AppTailnet.servedPortKey) as? Int
                    switch await Task.detached(operation: { AppTailnet.serve(name: name, port: port, ours: ours) }).value {
                    case .success(let shared):
                        defaults.set(port, forKey: AppTailnet.servedPortKey)
                        tailnetURL = shared
                    case .failure(let failure):
                        tailnetError = failure.message
                    }
                }
                #endif
            case .failure(let failure):
                sshTunnels.stopAll()
                #if os(macOS)
                removeServerInfo()
                stopEmbeddedBridge()
                #endif
                failedRoot = launchedRoot
                error = failure.localizedDescription
                startFailures += 1
            }
        }
    }

    /// Starts a server on the first of `ports` that is free (`ServerPorts`).
    private nonisolated static func launch(
        _ config: [String: any Sendable], _ ports: [Int]
    ) throws -> ServerHost {
        let host = try ServerPorts.open(onFirstOf: ports) { port in
            try ServerHost(config: config.merging(["port": port]) { $1 })
        }
        // A new server has no observer, so each start sets it. The server
        // listens from `ServerHost(config:)`, so a client on the saved port
        // could write before this line: that write isn't reported, and it
        // fails safe, since its answers are asked again.
        KeptAnswers.watch(host)
        return host
    }

    /// Runs `work` after whatever start is already queued.
    private func enqueue(_ work: @escaping @MainActor @Sendable () async -> Void) {
        let previous = queue
        queued += 1
        queue = Task { [self] in
            await previous?.value
            await work()
            queued -= 1
        }
    }

    #if os(iOS)
    /// Runs `work` after any queued server lifecycle operation and returns its result.
    private func enqueueResult<T: Sendable>(
        _ work: @escaping @MainActor @Sendable () async -> T
    ) async -> T {
        let previous = queue
        queued += 1
        let task = Task<T, Never> { @MainActor [self] in
            await previous?.value
            let value = await work()
            queued -= 1
            return value
        }
        queue = Task { _ = await task.value }
        return await task.value
    }
    #endif

    /// The page to open, saying where kernels run: the page remembers its
    /// last connection, so it is told every time. All of them are the
    /// server's: its own or a kernel server's, and the app's TypeScript
    /// kernel, which the app registers with it (`AppKernels`, ganymede#266)
    /// and which alone reaches the app's bridges, such as ganymede-device's
    /// `device` (#185).
    /// The page to open when a `-UITesting` `--uitest-open` notebook is asked for.
    func url(opening path: String) -> URL? {
        #if os(iOS)
        let resolved = mountTable.resolveInitialOpenPath(path)
        return serverURL.map { pageURL($0, opening: resolved) }
        #else
        return serverURL.map { pageURL($0, opening: path) }
        #endif
    }

    private func pageURL(_ url: URL, opening: String? = nil) -> URL {
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var items = [URLQueryItem(name: "kernels", value: kernels)]
        if let opening, !opening.isEmpty {
            items.append(URLQueryItem(name: "open", value: opening))
        }
        #if os(iOS)
        // The iPad and iPhone draw the sidebar, toolbar and key commands
        // (#208, #209).
        if drawsNativeChrome { items.append(URLQueryItem(name: "chrome", value: "native")) }
        // In multi-root mode the virtual root `""` is read-only; start the
        // page's default folder on the app's own writable mount (#465).
        if opening == nil || opening?.isEmpty == true {
            items.append(URLQueryItem(name: "dir", value: MountedFolders.appFolderName))
        }
        #endif
        parts.queryItems = (parts.queryItems ?? []) + items
        return parts.url ?? url
    }

    /// The page's `kernels=`: where its kernels run, the server.
    private var kernels: String { "server" }

    /// What the server serves: everything on macOS, where windows open
    /// files by absolute path; the notebook folder on iOS.
    private static func serverRoot(_ folder: URL) -> String {
        #if os(macOS)
        return "/"
        #else
        return folder.path
        #endif
    }

    /// The page a window loads for `target`; nil until the server listens.
    /// A machine's page is the app's own page with `machine=` (#701): the
    /// page reaches the machine through the mount.
    func page(for target: WindowTarget) -> URL? {
        guard let serverURL else { return nil }
        // The app draws the sidebar, toolbar and menus (#206, #207) of every
        // window, a machine's too (#740, #758): the Mac's, and the iPad's
        // and iPhone's scene.
        #if os(macOS)
        let native = target.place.drawsNativeChrome(onMac: true, iosDraws: false)
        #else
        let native = target.place.drawsNativeChrome(onMac: false, iosDraws: drawsNativeChrome)
        #endif
        return target.pageURL(
            server: serverURL, kernels: kernels, nativeChrome: native,
            machineName: target.place.machineID.flatMap(machineName(_:)))
    }

    // MARK: Connected machines (#701)

    /// This device and each machine, for the place switcher; this device
    /// alone where the server can't mount machines. A machine the app
    /// verified is this Mac's own server (#883) is listed as this Mac's
    /// place, with its remote's name.
    var places: [PlaceEntry] {
        #if os(macOS)
        let localPlace: Place = verifiedBackgroundServer != nil
            ? .thisMac(ThisMacServers.backgroundMountID) : .thisDevice
        #else
        let localPlace: Place = .thisDevice
        #endif
        return Places.entries(
            remotes: remotes, thisDevice: Places.deviceName,
            mounting: ServerHost.machinesSupported, verified: thisMac.ids,
            thisDevicePlace: localPlace)
    }

    /// What a window's target is, as a place (#883): a machine whose server
    /// the app verified is this Mac's own is `.thisMac`.
    func place(for target: WindowTarget) -> Place { thisMac.place(for: target) }

    /// The folder a `.thisMac` window's server is rooted at (#883), which
    /// the ledger keeps its notebooks under and its Recents point into; nil
    /// for every other place.
    func thisMacRoot(for place: Place) -> URL? { thisMac.root(for: place) }

    /// One-line notice explaining why a loopback machine window wasn't
    /// trusted as This Mac (#887), or why a local window fell back to the
    /// embedded server when the background server is enabled (#954); nil for
    /// non-loopback machines, when the background server is off, and for
    /// windows upgraded to This Mac.
    func thisMacNotice(for place: Place, target: WindowTarget? = nil) -> String? {
        #if os(macOS)
        if place == .thisDevice || place == .machine(ThisMacServers.backgroundMountID) {
            return BackgroundServerRouting.localWindowNotice(
                target: target ?? .folder(root),
                place: place,
                backgroundStatus: backgroundServerStatus,
                backgroundServer: verifiedBackgroundServer,
                lastScan: thisMacChecks.lastScan)
        }
        #endif
        return thisMac.notice(for: place)
    }

    #if os(macOS)
    /// Routes a local folder or notebook target through the verified
    /// background server as `.thisMac(BackgroundServer.mountID)` when the
    /// background server is enabled and verified (#954); otherwise returns
    /// `target` unchanged (never routing to an unverified server).
    func routeLocalTarget(_ target: WindowTarget) -> WindowTarget {
        BackgroundServerRouting.route(
            target,
            backgroundStatus: backgroundServerStatus,
            backgroundServer: verifiedBackgroundServer,
            lastScan: thisMacChecks.lastScan
        ).target
    }

    /// Writes `[kernel_providers]` before Settings turns the background server
    /// on, so the server starts with it and needs no restart (ganymede#1302).
    /// A failure shows in Settings and the server is turned on all the same.
    func prepareBackgroundServer() {
        kernelProviderSettings.ensureEnabled()
    }

    /// Writes the setting for a background server that is on, and when it did,
    /// has the next check restart one with no provider socket.
    private func enableKernelProviders() {
        if kernelProviderSettings.ensureEnabled() {
            thisMacChecks.kernelProvidersJustEnabled = true
        }
    }

    /// Re-reads the background LaunchAgent status after Settings toggles,
    /// helper notifications, or app activation (#954, #1092): updates routing
    /// status, refreshes This Mac checks and the background mount, and restarts
    /// the embedded server if embedded tailnet sharing needs to be torn down or
    /// restored.
    func backgroundServerStatusChanged() {
        let previous = backgroundServerStatus
        backgroundServerStatus = backgroundServerService.status
        let updated = backgroundServerStatus
        // Off or awaiting approval, there is no restart to have failed.
        if updated != .enabled, previous != updated { mcpSettings.clearRestartError() }
        // Before the check, so it restarts a server that started without the
        // setting (the menu bar helper turned it on, or it was just approved).
        if updated == .enabled { enableKernelProviders() }
        refreshThisMac()
        syncMachines(refreshTrust: false)
        if BackgroundServerRouting.shouldRestartEmbeddedForTailnetTransition(
            from: previous,
            to: updated,
            tailnetShare: tailnetShare,
            hasServedPort: defaults.object(forKey: AppTailnet.servedPortKey) != nil
        ), server != nil {
            start()
        }
    }
    #endif

    /// The folder (or named multi-root mount table on iOS, #465) a window of
    /// `place` reads its page's paths from (#883): this Mac's own server's
    /// `root_dir`, else the app server's root / mounts.
    func pageRoot(for place: Place) -> PageRoot {
        #if os(iOS)
        if place.isThisDevice {
            return PageRoot(url: root, mounts: mountTable)
        }
        #endif
        return place.pageRoot(thisMac: thisMacRoot(for: place), server: serverRootFolder)
    }

    /// Checks this Mac's servers again (#883): the info files `ganymede
    /// serve` writes and the processes behind them, off the main thread,
    /// since reading the bundled tool's version runs it. Runs when a mount
    /// connects, when a machine that was offline answers again, and when a
    /// window appears, so a server that stops verifying leaves its windows
    /// machines. A check asked for while one is out runs once more when
    /// that one ends, since what it was asked for may have changed meanwhile.
    func refreshThisMac() {
        #if os(macOS)
        thisMacChecks.refresh()
        #endif
    }

    #if os(macOS)
    /// Checks this Mac's servers here and now (#883), on the caller's
    /// thread: a window runs it before its first load, so the page it loads
    /// is this Mac's own place when the check says so, rather than a
    /// machine's that a later check rebuilds. Quick after the first check,
    /// which reads the bundled version once.
    ///
    /// SwiftUI makes a window's `ContentView` more than once and keeps only
    /// the first, so the check is made for the first one in a turn and the
    /// rest of that turn take its answer; a window that opens later checks
    /// again, and every window opened in one turn sees the same mounts. The
    /// answer applies without waiting on a check that is out, whose own
    /// answer is dropped instead, this one being newer.
    func verifyThisMacNow() {
        guard !windowCheckTaken else { return }
        windowCheckTaken = true
        // Cleared once the turn ends, when the window's views are made and
        // its page loads.
        DispatchQueue.main.async { [weak self] in self?.windowCheckTaken = false }
        thisMacChecks.checkNow()
    }
    #endif

    /// The app's server stopped, so nothing is mounted and nothing the check
    /// verified is a place any more (#883): the trust goes with the mounts,
    /// as do the watches that kept it.
    private func stopThisMacTrust() {
        #if os(macOS)
        thisMacChecks.stopTrust()
        #endif
    }

    /// A remote no longer names the server it was trusted for (#883): its
    /// trust goes before its mount is made again. The one call the syncing
    /// paths make, so a remote edited, removed or left without a server
    /// takes its trust with it.
    private func forgetThisMacTrust(_ id: String) {
        #if os(macOS)
        thisMacChecks.forget(id)
        #endif
    }

    /// The name of the machine with this id (a Remote's UUID string, or
    /// `"This Mac"` for the routed background server mount #954).
    func machineName(_ id: String) -> String? {
        if id == ThisMacServers.backgroundMountID { return Places.deviceName }
        return remotes.first { $0.id.uuidString == id && $0.hasMachine }?.title
    }

    /// Whether a window of `place` gets the person's name for its rooms
    /// (#842): `Remote.sharesName(for:in:)` over the saved remotes.
    func sharesName(for place: Place) -> Bool {
        Remote.sharesName(for: place, in: remotes)
    }

    /// Whether a notebook of `place` may use this device's `device` API
    /// (#877): `Remote.usesDevice(for:in:)` over the saved remotes.
    func usesDevice(for place: Place) -> Bool {
        Remote.usesDevice(for: place, in: remotes)
    }

    /// The configured start folder (relative to the server's root) for
    /// `place`, or nil for the root (#827). For an SSH-tunneled machine whose
    /// remote server is already rooted at `startFolder`, returns nil so the
    /// Files tab opens at `/` without double-prefixing (#707).
    func startFolder(for place: Place) -> String? {
        guard let id = place.machineID,
              let remote = remotes.first(where: { $0.id.uuidString == id && $0.hasMachine })
        else { return nil }
        return sshTunnels.effectiveStartFolder(for: remote)
    }

    /// Mounts each remote with a direct server URL or active SSH tunnel (plus
    /// the verified background server when enabled, #954) on the running server,
    /// and takes away the mounts of remotes that were removed, changed, or
    /// whose SSH tunnel dropped (#707). Runs when the server starts (a new
    /// server has none) and when remotes, tunnels, or the background server change.
    func syncMachines(fromStart: Bool = false, refreshTrust: Bool = true, syncTunnels: Bool = true) {
        guard ServerHost.machinesSupported, let server else {
            mounted = [:]
            // No server, no mount attempt: a past failure isn't why now (#1277).
            if !machineFailures.isEmpty { machineFailures = [:] }
            syncRemoteCapabilities(startProbing: false)
            #if os(macOS)
            // No server, no mounts: a server it verified isn't a place of
            // this Mac's without one (#883).
            stopThisMacTrust()
            #endif
            return
        }
        // Not while a restart is pending: it stops this server, and the new
        // one syncs when it listens. (A start's own sync is one of the
        // queued.)
        if queued > (fromStart ? 1 : 0) {
            syncRemoteCapabilities(startProbing: false)
            return
        }
        if syncTunnels {
            sshTunnels.sync(remotes: remotes)
        }
        syncRemoteCapabilities(startProbing: false)
        #if os(macOS)
        let backgroundEntry: (id: String, url: String, token: String)? =
            (backgroundServerStatus == .enabled ? verifiedBackgroundServer : nil).map {
                (ThisMacServers.backgroundMountID, $0.url.absoluteString, $0.token)
            }
        #else
        let backgroundEntry: (id: String, url: String, token: String)? = nil
        #endif
        let wanted = MachineMounts.wanted(
            remotes: remotes,
            directToken: { self.token(for: $0) },
            tunnelEndpoint: { self.sshTunnels.endpoint(for: $0) },
            backgroundServer: backgroundEntry
        )
        // A password remote's secret is signed in with, not sent as a token (#706).
        let passwords = MachineMounts.passwordMounts(remotes: remotes)
        let modes = MachineMounts.modes(wanted: wanted, passwords: passwords)
        let changes = MachineMounts.changes(mounted: mounted, wanted: wanted, passwords: passwords)
        for id in changes.removed {
            server.removeMachine(id: id)
            mounted[id] = nil
            // A remote that is gone, or lost its server, names no server
            // any more: the trust one earned is not its (#883).
            if id != ThisMacServers.backgroundMountID {
                forgetThisMacTrust(id)
            }
        }
        let keptFailures = machineFailures.filter { wanted[$0.key] != nil }
        if keptFailures.count != machineFailures.count { machineFailures = keptFailures }
        var fresh: [String] = []
        for id in changes.remounted {
            guard let entry = wanted[id], let mode = modes[id] else { continue }
            // Another address or token is another server, and the app's
            // token would go to it: the trust the old one earned goes now,
            // before the mount is made again, so nothing is answered for a
            // server that isn't there any more (#883).
            if id != ThisMacServers.backgroundMountID {
                forgetThisMacTrust(id)
            }
            do {
                switch mode {
                case .password(let secret):
                    try server.addMachine(id: id, url: entry.url, password: secret)
                case .token(let token):
                    try server.addMachine(id: id, url: entry.url, token: token)
                }
                mounted[id] = MachineMounts.key(url: entry.url, secret: entry.token, password: mode.isPassword)
                if machineFailures[id] != nil { machineFailures[id] = nil }
            } catch {
                mounted[id] = nil
                // Said once for each failure, not on every persist.
                let message = "Ganymede couldn’t connect to \(machineName(id) ?? "the machine"): "
                    + error.localizedDescription
                if machineFailures[id] != message {
                    machineFailures[id] = message
                    fresh.append(message)
                }
            }
        }
        if !fresh.isEmpty {
            machineError = ([machineError].compactMap { $0 } + fresh).joined(separator: "\n\n")
        }
        // A password remote is reached through its mount, which exists now.
        if !changes.removed.isEmpty || !changes.remounted.isEmpty { mountChanges += 1 }
        syncRemoteCapabilities(startProbing: false)
        // The mounts (re)connected: check again whether any of their
        // servers is this Mac's own (#883), and whenever one answers again.
        PlaceReachability.shared.onReachable = { [weak self] id in
            self?.refreshThisMac()
            if let self, let uuid = UUID(uuidString: id), let target = self.probeTarget(for: uuid) {
                self.remoteCapabilities.refresh(id: uuid, target: target)
            }
        }
        PlaceReachability.shared.onUnreachable = { [weak self] id in
            if let uuid = UUID(uuidString: id) {
                self?.sshTunnels.reportUnhealthy(remoteID: uuid)
            }
        }
        if refreshTrust {
            refreshThisMac()
        }
        PlaceReachability.shared.watch(places.map(\.place).filter(\.isMachine), on: serverURL)
    }

    /// The app's own server, for clients other than the page (terminals).
    var localServer: ServerEndpoint? {
        server.flatMap { ServerEndpoint(serverURL: $0.url) }
    }

    /// The folder the app's server serves, which its API paths are under:
    /// `/` on macOS, the notebook folder on iOS.
    var serverRootFolder: URL {
        URL(fileURLWithPath: Self.serverRoot(root), isDirectory: true)
    }

    /// The app's own server once it listens, started if it isn't, for
    /// Shortcuts (#302, #1002), which can run before any window has started it.
    func readyServer(timeout: Duration = .seconds(30)) async throws -> ServerEndpoint {
        #if os(iOS)
        // iOS may close the loopback socket while suspended: probe and
        // restart if the existing server no longer answers (#1002), without
        // activating foreground scenes or resuming SSH tunnels (#1035).
        if server != nil && error == nil && queued == 0 {
            await resumeServerIfNeeded()
        }
        #endif
        // A failed start is tried again: nothing else would, until a
        // window restarts the server.
        if error != nil && queued == 0 { start() } else { startIfNeeded() }
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            // Not while a restart is queued: it stops the server it replaces.
            if queued == 0, let localServer { return localServer }
            if queued == 0, let error { throw ServerHost.StartError(message: error) }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ServerHost.StartError(message: "Ganymede’s server didn’t start in time.")
    }

    /// The remote kernels run on, if one is chosen.
    var kernelRemote: Remote? {
        remotes.first { $0.id == kernelRemoteID && $0.canRunKernels }
    }

    /// Where kernels can run, and where they run now.
    var kernelLocations: KernelLocations {
        KernelLocations(remotes: remotes, selected: kernelRemoteID)
    }

    func remote(_ id: UUID) -> Remote? {
        remotes.first { $0.id == id }
    }

    /// A remote's server, for terminals, if it has one (or an active SSH
    /// tunnel). A password remote's is the app's own mount of it, which
    /// signs in (#706): nil until the machine is mounted.
    func server(of id: UUID) -> ServerEndpoint? {
        guard let remote = remote(id) else { return nil }
        let tunnel = sshTunnels.endpoint(for: id).flatMap {
            ServerEndpoint(string: $0.localURL, token: $0.token)
        }
        return Remote.serverEndpoint(
            for: remote, secret: token(for: id), tunnel: tunnel, mount: mountedEndpoint(of: id))
    }

    /// The app's own server's mount of machine `id`, once it is mounted.
    private func mountedEndpoint(of id: UUID) -> ServerEndpoint? {
        guard mounted[id.uuidString] != nil else { return nil }
        return localServer?.mounted(machine: id.uuidString)
    }

    /// Why mounting machine `id` failed the last time, as said to the
    /// person, or nil when it didn't (#706).
    func machineFailure(for id: UUID) -> String? {
        machineFailures[id.uuidString]
    }

    /// What a remote's server takes as its token (`Remote.bearerToken`).
    func bearerToken(for id: UUID) -> String {
        ThisMacServers.bearerToken(for: id, in: remotes, secret: { token(for: $0) })
    }

    /// Active capability-probe target for `id` (direct URL or connected SSH
    /// tunnel, with optional local mount fallback when ATS blocks plain HTTP).
    func probeTarget(for id: UUID) -> RemoteProbeTarget? {
        guard let endpoint = server(of: id) else { return nil }
        // For a password remote `endpoint` is the mount itself.
        return RemoteProbeTarget.target(
            for: remote(id), direct: endpoint, mount: localServer?.mounted(machine: id.uuidString),
            secret: token(for: id))
    }

    /// Probe targets for every configured machine remote that currently has a
    /// reachable endpoint (direct URL or connected SSH tunnel).
    func remoteProbeTargets() -> [UUID: RemoteProbeTarget] {
        var targets: [UUID: RemoteProbeTarget] = [:]
        for remote in remotes where remote.hasMachine {
            if let target = probeTarget(for: remote.id) {
                targets[remote.id] = target
            }
        }
        return targets
    }

    /// Syncs cached remote capabilities with current remote endpoints,
    /// optionally probing unprobed or previously unreachable servers (#706).
    func syncRemoteCapabilities(startProbing: Bool = false) {
        remoteCapabilities.sync(targets: remoteProbeTargets(), startProbing: startProbing)
    }

    func token(for id: UUID) -> String {
        unsavedTokens[id] ?? store.token(for: id)
    }

    /// Stops the server off the main thread, shutting down every kernel:
    /// the app's own kernels answer the shutdown through the main thread,
    /// which a blocking stop would hold up for the server's shutdown grace.
    func stopServer() async {
        remoteCapabilities.cancelAll()
        sshTunnels.stopAll()
        #if os(macOS)
        removeServerInfo()
        stopEmbeddedBridge()
        kernelProviders.disconnectAll(synchronous: false)
        // Its mounts go with it, and what they made this Mac's own (#883).
        stopThisMacTrust()
        #endif
        guard let old = server else { return }
        server = nil
        url = nil
        serverURL = nil
        servedRoot = nil
        servedKernels.clear()
        await withCheckedContinuation { done in
            Self.serverQueue.async {
                old.stop()
                done.resume()
            }
        }
    }

    /// Stops the server as the app quits, shutting down every kernel.
    /// Blocks: the process ends right after. A start still under way is
    /// not waited for; its server ends with the process. `stopServer`
    /// usually ran first.
    func stopForQuit() {
        sshTunnels.stopAll()
        #if os(macOS)
        removeServerInfo()
        stopEmbeddedBridge()
        kernelProviders.disconnectAll(synchronous: true)
        stopThisMacTrust()
        #endif
        server?.stop()
        server = nil
        url = nil
        serverURL = nil
        servedRoot = nil
        servedKernels.clear()
        #if os(iOS)
        // Safe after `server?.stop()` has drained every mount.
        for scope in activeScopes.values {
            scope.stopAccessingSecurityScopedResource()
        }
        activeScopes = [:]
        #endif
    }

    /// Makes `folder` the notebook folder on macOS, or adds it as a live mount
    /// on iOS (#465).
    func open(folder: URL) {
        #if os(macOS)
        defaults.set(folder.path, forKey: Keys.root)
        root = folder
        #else
        if AppURL.isSame(folder, root) { return }
        Task { @MainActor [weak self] in
            _ = await self?.addFolder(folder)
        }
        #endif
    }

    #if os(iOS)
    /// Resolves persisted picked-folder bookmarks at launch (migrating any
    /// legacy `rootFolderBookmark` once) beside the app's own `Ganymede` folder (#465).
    private func loadInitialMounts(appFolder: URL) {
        var loaded: [FolderMount] = [
            FolderMount(
                id: MountedFolders.appFolderID,
                name: MountedFolders.appFolderName,
                url: appFolder,
                isAppFolder: true
            ),
        ]
        var activeEntries = [MountTable.Entry(name: MountedFolders.appFolderName, url: appFolder)]
        var usedNames: Set<String> = [MountedFolders.appFolderName.lowercased()]
        let saved = folderStore.loadAndMigrate(appFolder: appFolder, legacyKey: Keys.bookmark)

        for item in saved {
            let cleanName: String
            if MountedFolders.isValidMountName(item.name), !usedNames.contains(item.name.lowercased()) {
                cleanName = item.name
            } else {
                cleanName = MountedFolders.uniqueName(from: item.name, existing: Array(usedNames))
            }
            usedNames.insert(cleanName.lowercased())

            var stale = false
            guard let resolved = try? URL(resolvingBookmarkData: item.bookmark, bookmarkDataIsStale: &stale) else {
                loaded.append(FolderMount(
                    id: item.id, name: cleanName, url: nil, isAppFolder: false,
                    unavailableReason: "Folder couldn’t be reached."
                ))
                continue
            }
            let accessed = resolved.startAccessingSecurityScopedResource()
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: resolved.path, isDirectory: &isDir) && isDir.boolValue
            guard exists else {
                if accessed { resolved.stopAccessingSecurityScopedResource() }
                loaded.append(FolderMount(
                    id: item.id, name: cleanName, url: nil, isAppFolder: false,
                    unavailableReason: "Folder is missing or offline."
                ))
                continue
            }
            if let overlap = MountedFolders.overlap(of: resolved, with: activeEntries) {
                if accessed { resolved.stopAccessingSecurityScopedResource() }
                loaded.append(FolderMount(
                    id: item.id, name: cleanName, url: nil, isAppFolder: false,
                    unavailableReason: overlap.message(for: cleanName)
                ))
                continue
            }
            if stale, let fresh = try? resolved.bookmarkData() {
                folderStore.updateBookmark(fresh, for: item.id)
            }
            if accessed {
                activeScopes[item.id] = resolved
            }
            activeEntries.append(MountTable.Entry(name: cleanName, url: resolved))
            loaded.append(FolderMount(id: item.id, name: cleanName, url: resolved, isAppFolder: false))
        }
        mountedFolders = loaded
    }

    /// Re-verifies that picked folders still exist on disk before starting the
    /// server so a vanished iCloud/external folder never blocks startup.
    private func refreshPickedFolderAvailability() {
        var changed = false
        for index in mountedFolders.indices where !mountedFolders[index].isAppFolder {
            guard let folder = mountedFolders[index].url else { continue }
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir) && isDir.boolValue
            if !exists {
                let id = mountedFolders[index].id
                activeScopes.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
                mountedFolders[index] = FolderMount(
                    id: id,
                    name: mountedFolders[index].name,
                    url: nil,
                    isAppFolder: false,
                    unavailableReason: "Folder is missing or offline."
                )
                changed = true
            }
        }
        if changed { mountsVersion += 1 }
    }

    /// Posts `folderError`, waiting briefly after a dismissing sheet/dialog/picker
    /// so UIKit doesn't drop the alert during its dismissal animation (#465).
    func setFolderError(_ message: String, afterDismiss: Bool = false) {
        if afterDismiss {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(350))
                self?.folderError = message
            }
        } else {
            folderError = message
        }
    }

    /// Attaches a user-picked folder as a live named mount alongside `Ganymede`
    /// without restarting the server or stopping running kernels (#465).
    /// Returns the assigned mount name on success, or `nil` on failure (setting
    /// `folderError` with a clear explanation).
    @discardableResult
    func addFolder(_ folder: URL, reportDuplicate: Bool = true, afterDismiss: Bool = false) async -> String? {
        guard folder.startAccessingSecurityScopedResource() else {
            setFolderError("Ganymede wasn’t allowed to open “\(folder.lastPathComponent)”.", afterDismiss: afterDismiss)
            return nil
        }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDir), isDir.boolValue else {
            folder.stopAccessingSecurityScopedResource()
            setFolderError("“\(folder.lastPathComponent)” isn’t a folder.", afterDismiss: afterDismiss)
            return nil
        }

        if let overlap = MountedFolders.overlap(of: folder, with: mountTable.entries) {
            folder.stopAccessingSecurityScopedResource()
            if case .duplicate(let existingName) = overlap, !reportDuplicate {
                return existingName
            }
            setFolderError(overlap.message(for: folder.lastPathComponent), afterDismiss: afterDismiss)
            return nil
        }

        let bookmark: Data
        do {
            bookmark = try folder.bookmarkData()
        } catch {
            folder.stopAccessingSecurityScopedResource()
            setFolderError(
                "Ganymede couldn’t remember “\(folder.lastPathComponent)”: \(error.localizedDescription)",
                afterDismiss: afterDismiss
            )
            return nil
        }

        return await enqueueResult { [self] in
            // Re-check overlap and derive a unique name after any queued operations.
            if let overlap = MountedFolders.overlap(of: folder, with: mountTable.entries) {
                folder.stopAccessingSecurityScopedResource()
                if case .duplicate(let existingName) = overlap, !reportDuplicate {
                    return existingName
                }
                setFolderError(overlap.message(for: folder.lastPathComponent), afterDismiss: afterDismiss)
                return nil
            }
            let name = MountedFolders.uniqueName(
                from: folder.lastPathComponent,
                existing: mountedFolders.map(\.name)
            )
            if let host = server {
                let result: Result<Void, Error> = await withCheckedContinuation { done in
                    Self.serverQueue.async {
                        done.resume(returning: Result {
                            try host.addMount(name: name, path: folder.path, readOnly: false)
                        })
                    }
                }
                if case .failure(let failure) = result {
                    folder.stopAccessingSecurityScopedResource()
                    setFolderError(
                        "Ganymede couldn’t add “\(folder.lastPathComponent)”: \(failure.localizedDescription)",
                        afterDismiss: afterDismiss
                    )
                    return nil
                }
            }
            let id = UUID()
            activeScopes[id] = folder
            folderStore.add(SavedFolderMount(id: id, name: name, bookmark: bookmark))
            mountedFolders.append(FolderMount(id: id, name: name, url: folder, isAppFolder: false))
            AppKernels.shared.mountTable = mountTable
            mountsVersion += 1
            return name
        }
    }

    /// Removes a picked folder mount from the sidebar and server (#465):
    /// refuses if a visible or hidden dirty text file in that folder is open,
    /// saves dirty notebooks first (prompting on failure/timeout via
    /// `folderRemoveGuard`), re-checks after awaiting and inside the serialized
    /// queue, drains `ganymede_server_remove_mount` off the main thread BEFORE
    /// closing pages or evicting cached editor documents, and stops
    /// security-scoped access ONLY AFTER `remove_mount` succeeds.
    @discardableResult
    func requestRemoveFolder(
        _ id: UUID,
        openTextFiles: [String]? = nil,
        afterDismiss: Bool = false
    ) async -> Bool {
        guard let initialMount = mountedFolders.first(where: { $0.id == id && !$0.isAppFolder }) else {
            return false
        }
        guard initialMount.url != nil else {
            mountedFolders.removeAll { $0.id == id }
            folderStore.remove(id: id)
            mountsVersion += 1
            return true
        }
        let mountName = initialMount.name

        return await MultiRootLifecycle.removeFolder(
            mountName: mountName,
            openTextFiles: {
                if let openTextFiles { return openTextFiles }
                return Array(Set(OpenTextFiles.shared.all + IPadOpenFiles.allOpenThisDevicePaths)).sorted()
            },
            openPages: {
                PageModel.openPages
                    .filter { Self.isThisDevicePage($0) }
                    .map { page in
                        MultiRootLifecycle.RemovalPage(
                            id: ObjectIdentifier(page),
                            path: { page.state.path },
                            isDirty: { page.state.dirty },
                            displayName: { page.notebookDisplayName },
                            save: { await page.save() },
                            download: { await page.downloadCopy() },
                            close: { page.run("close") }
                        )
                    }
            },
            guardDirty: { [self] targets in
                await folderRemoveGuard.guardSwitch(
                    targets: targets,
                    action: .removingFolder(mountName),
                    commit: {}
                )
            },
            serialize: { [self] work in
                await enqueueResult(work)
            },
            isStillMounted: { [self] in
                mountedFolders.contains { $0.id == id && !$0.isAppFolder }
            },
            removeFromServer: { [self] in
                guard let current = mountedFolders.first(where: { $0.id == id && !$0.isAppFolder }),
                      let host = server,
                      current.url != nil
                else { return .success(()) }
                let name = current.name
                return await withCheckedContinuation { done in
                    Self.serverQueue.async {
                        done.resume(returning: Result {
                            try host.removeMount(name: name)
                        })
                    }
                }
            },
            finishCleanup: { [self] affectedPages in
                for page in affectedPages {
                    page.close()
                }
                IPadOpenFiles.evictAllThisDevice(under: mountName)
                IPadTabStore.evictAllThisDevice(under: mountName)
                // Release security-scoped access ONLY after `remove_mount` finished draining.
                activeScopes.removeValue(forKey: id)?.stopAccessingSecurityScopedResource()
                mountedFolders.removeAll { $0.id == id }
                folderStore.remove(id: id)
                AppKernels.shared.mountTable = mountTable
                mountsVersion += 1
            },
            onError: { [self] message in
                setFolderError(message, afterDismiss: afterDismiss)
            }
        )
    }

    private static func isThisDevicePage(_ page: PageModel) -> Bool {
        guard let url = page.webView?.url else { return true }
        return Place.shown(by: url).isThisDevice
    }
    #endif

    /// Adds `remote`, or replaces the one with its id. `token` replaces
    /// the server's token unless nil. Restarts the server if kernels run
    /// on this remote and its server changed.
    func save(_ remote: Remote, token: String?) {
        var remote = remote
        remote.name = remote.name.trimmingCharacters(in: .whitespaces)
        remote.serverURL = remote.serverURL.trimmingCharacters(in: .whitespaces)
        remote.startFolder = remote.hasMachine ? remote.resolvedStartFolder : nil
        let oldURL = self.remote(remote.id)?.serverURL
        let oldToken = self.token(for: remote.id)
        let newToken = remote.hasServer ? (token ?? oldToken) : ""
        if let index = remotes.firstIndex(where: { $0.id == remote.id }) {
            remotes[index] = remote
        } else {
            remotes.append(remote)
        }
        if newToken != oldToken {
            do {
                try store.setToken(newToken, for: remote.id)
                unsavedTokens[remote.id] = nil
            } catch {
                unsavedTokens[remote.id] = newToken
                keychainError = "Ganymede uses the token for \(remote.title) until it quits, but could "
                    + "not save it in the keychain: " + error.localizedDescription
            }
        }
        var restart = false
        if kernelRemoteID == remote.id {
            // Kernels move to this device when the remote loses its server,
            // or signs in by password, which kernels can't (#706).
            if !remote.canRunKernels { kernelRemoteID = nil }
            restart = !remote.canRunKernels || oldURL != remote.serverURL || newToken != oldToken
        }
        // A start for the old URL or token may still be queued (#854).
        if restart { servedKernels.edited() }
        persist()
        if restart { start() }
    }

    #if os(macOS)
    /// The Settings folders changed: restarts the server, when it runs or
    /// is starting, so the default read grant follows them.
    func hostFoldersChanged() {
        if server != nil || queued > 0 { start() }
    }

    /// Sets what agents may do through `/mcp`, writes the change to
    /// `ganymede.toml` via `ganymede_config_set` (never writing `mcp_token`),
    /// and restarts the server with it: turning MCP off ends agents' sessions,
    /// and kernels restart as when they move to a remote. It writes also when
    /// no choice is recorded yet, so picking the shown default records it
    /// (`SharedConfig.shouldWriteMCP`).
    func setMCP(_ mode: MCPMode, images: Bool) {
        do {
            guard try mcpSettings.record(
                mode: mode, images: images, current: mcpMode, currentImages: mcpImages
            ) else { return }
            mcpConfigError = nil
            configError = nil
        } catch {
            mcpConfigError = error.localizedDescription
            return
        }
        mcpMode = mode
        mcpImages = images
        if mode == .off {
            // Off revokes the token: configs given out stop working.
            mcpToken = nil
            do {
                try Keychain.set(AppMCP.tokenKey, "")
            } catch {
                // The revoked token stays saved: never read it back.
                defaults.set(true, forKey: AppMCP.revokedKey)
                reportKeychain("Turning MCP off could not remove its token from the keychain; turning MCP "
                    + "on again makes a new one all the same: " + error.localizedDescription)
            }
        } else if mcpToken == nil {
            // On again after Off: a new token, never the revoked one, even
            // if removing it failed.
            mcpToken = storeMCPToken(AppMCP.newToken())
        }
        start()
        // Its kernels restart with it. This Mac's checks follow the server's
        // exit and its new info file, and the status notification refreshes the
        // menu bar helper and Settings.
        mcpSettings.restartBackgroundServer { [weak self] changed in
            guard changed else { return }
            if !UITestHarness.isActive { ServiceControlCLI.postStatusChangedNotification() }
            self?.backgroundServerStatusChanged()
        }
    }

    /// Restarts a background server left over from before an update, or one
    /// started without `[kernel_providers]` (ganymede#1302), through
    /// the same gate as the MCP settings' restart (#1424) unless
    /// `stillNeeded` says no when its turn comes, and whether it did. False
    /// when the server isn't enabled or a restart is already waiting, which
    /// covers this one.
    func restartBackgroundServerForUpdate(
        stillNeeded: @escaping @MainActor () async -> Bool
    ) async -> Bool {
        await mcpSettings.restartForUpdate(stillNeeded: stillNeeded) { [weak self] changed in
            guard changed else { return }
            if !UITestHarness.isActive { ServiceControlCLI.postStatusChangedNotification() }
            self?.backgroundServerStatusChanged()
        }
    }

    /// Shares the server on the tailnet, or stops, saves `[tailscale] allow`
    /// to `ganymede.toml` via `ganymede_config_set`, and restarts the server
    /// with the logins `allow` lets in without the token. Sharing needs at
    /// least one login. Stopping removes the app's `tailscale serve`
    /// handler, if it still points at the server, in the restart.
    func setTailnet(share: Bool, allow: [String]) {
        let share = share && !allow.isEmpty
        guard share != tailnetShare || allow != tailnetAllow else { return }
        if allow != tailnetAllow {
            do {
                try configStore.set(SharedConfig.tailnetPatch(allow: allow))
                tailnetConfigError = nil
                configError = nil
            } catch {
                tailnetConfigError = error.localizedDescription
                return
            }
        }
        let wasSharing = tailnetShare
        tailnetShare = share
        tailnetAllow = allow
        defaults.set(share, forKey: AppTailnet.shareKey)
        if !share {
            tailnetURL = nil
            tailnetError = nil
        }
        // The list reaches the embedded server only while sharing and while
        // the background server doesn't own tailnet serving (#954); the queued
        // start removes the `tailscale serve` handler when sharing stops.
        if !backgroundOwnsTailnet && (share || wasSharing) { start() }
    }

    /// A new MCP token, for when the old one leaked: agents given the old
    /// config must be given the new one, and running `ganymede mcp` agents
    /// restarted.
    func resetMCPToken() {
        guard mcpMode != .off else { return }
        mcpToken = storeMCPToken(AppMCP.newToken())
        start()
    }

    /// Writes the server info file for the running embedded server at
    /// `serverURL` launched with `settings` (#934). Includes `mcp_token` only
    /// when MCP was on in `settings` (otherwise `token` is `""`).
    private func writeServerInfo(
        _ serverURL: URL, settings: [String: any Sendable], version: String?
    ) {
        removeServerInfo()
        let pid = ProcessInfo.processInfo.processIdentifier
        guard let info = AppMCP.serverInfo(
            serverURL: serverURL, settings: settings, pid: pid, version: version
        ) else { return }
        let dir = AppMCP.runtimeDirectory()
        // A crashed run's file would stay otherwise.
        AppMCP.removeStaleServerInfo(in: dir)
        serverInfoFile = AppMCP.writeServerInfo(info, in: dir, pid: pid)
        if serverInfoFile == nil {
            NSLog("Ganymede: the server info file couldn't be written")
        }
    }

    private func removeServerInfo() {
        guard let file = serverInfoFile else { return }
        try? FileManager.default.removeItem(at: file)
        serverInfoFile = nil
    }

    /// Starts the same-team code-signature-verified App Group Unix socket
    /// bridge for `GanymedeMenuBar.app` (#1093). Skipped under `-UITesting` and
    /// on unsigned/ad-hoc builds with no team ID or App Group container.
    private func startEmbeddedBridge(for serverURL: URL, root: URL, version: String?) {
        stopEmbeddedBridge()
        guard !UITestHarness.isActive else { return }
        guard let endpoint = ServerEndpoint(serverURL: serverURL),
              let socketURL = EmbeddedKernelBridgePath.defaultSocketURL()
        else { return }
        let verifier = CodeSignatureBridgePeerVerifier()
        guard verifier.isEnabled else { return }
        let handler = EmbeddedLoopbackBridgeHandler(
            endpoint: endpoint,
            rootDir: root.path,
            version: version
        )
        let bridge = EmbeddedKernelBridgeServer(
            socketURL: socketURL,
            peerVerifier: verifier,
            handler: handler
        )
        do {
            try bridge.start()
            embeddedBridge = bridge
        } catch {
            NSLog("Ganymede: embedded kernel bridge didn't start: %@", error.localizedDescription)
        }
    }

    private func stopEmbeddedBridge() {
        embeddedBridge?.stop()
        embeddedBridge = nil
    }

    /// The token in the keychain, or a new one stored there. A token
    /// marked revoked (its delete or replace failed) is never used again.
    private func mcpKeychainToken() -> String {
        if defaults.bool(forKey: AppMCP.revokedKey) { return storeMCPToken(AppMCP.newToken()) }
        do {
            if let token = try Keychain.read(AppMCP.tokenKey), !token.isEmpty { return token }
        } catch {
            // Unreadable, not missing: keep the saved token for next time,
            // and use one for this session only.
            reportKeychain("Ganymede uses a new MCP token until it quits, because it could not read the "
                + "saved one from the keychain: " + error.localizedDescription)
            return AppMCP.newToken()
        }
        return storeMCPToken(AppMCP.newToken())
    }

    /// Stores `token`; if the keychain refuses, the app uses it until it
    /// quits and says so. Whatever is saved then is marked revoked, so a
    /// token turned off or reset can't come back at the next launch, even
    /// when the keychain can't be read to tell whether one is saved.
    private func storeMCPToken(_ token: String) -> String {
        do {
            try Keychain.set(AppMCP.tokenKey, token)
            defaults.removeObject(forKey: AppMCP.revokedKey)
        } catch {
            defaults.set(true, forKey: AppMCP.revokedKey)
            reportKeychain("Ganymede uses a new MCP token until it quits, but could not save it in the "
                + "keychain. Any token saved before stays there unused; Ganymede makes another at its "
                + "next launch, so agents will need a new config then: " + error.localizedDescription)
        }
        return token
    }

    /// Shows `message` in the keychain alert, after any problem already
    /// there, so one doesn't hide another.
    private func reportKeychain(_ message: String) {
        keychainError = keychainError.map { $0 + "\n\n" + message } ?? message
    }
    #endif

    /// The app's public key, for authorized_keys on SSH remotes.
    var sshPublicKey: String? {
        sshKey.map { SSHKeyStore.publicLine($0.publicKey, comment: "ganymede") }
    }

    func generateSSHKey() {
        do {
            sshKey = try sshKeys.generate()
            sshTunnels.retryWaiting()
        } catch {
            keychainError = "The SSH key could not be saved in the keychain: " + error.localizedDescription
        }
    }

    /// Imports an unencrypted OpenSSH ed25519 key; throws when it can't be
    /// read, for the import sheet to show.
    func importSSHKey(_ text: String) throws {
        sshKey = try sshKeys.importOpenSSH(text)
        sshTunnels.retryWaiting()
    }

    func removeSSHKey() {
        do {
            try sshKeys.remove()
            sshKey = nil
            sshTunnels.retryWaiting()
        } catch {
            keychainError = "The SSH key could not be removed from the keychain: " + error.localizedDescription
        }
    }

    /// Removes a remote and its token, after saving any unsaved notebooks if
    /// removing the active kernel remote would restart the server (#808).
    @discardableResult
    func requestDelete(remote id: UUID) async -> Bool {
        if kernelRemoteID == id {
            return await guardServerRestart {
                self.delete(remote: id)
            }
        }
        delete(remote: id)
        return true
    }

    /// Removes a remote and its token. Kernels move to this device if they
    /// ran there.
    func delete(remote id: UUID) {
        remotes.removeAll { $0.id == id }
        unsavedTokens[id] = nil
        hostKeys.forget(id)
        do {
            try store.setToken("", for: id)
        } catch {
            keychainError = "Its token could not be removed from the keychain: " + error.localizedDescription
        }
        let restart = kernelRemoteID == id
        if restart { kernelRemoteID = nil }
        persist()
        if restart { start() }
    }

    /// Saves open notebooks before switching kernel locations (#808), asking
    /// the person what to do if a save fails or times out.
    @discardableResult
    func requestUseForKernels(_ id: UUID?) async -> Bool {
        let id = id.flatMap { self.remote($0)?.canRunKernels == true ? $0 : nil }
        guard id != kernelRemoteID else { return true }
        return await guardServerRestart {
            self.useForKernels(id)
        }
    }

    /// Whether saving `remote` with `token` would restart the server because it
    /// is the active kernel remote and its server settings changed.
    func wouldRestartSaving(_ remote: Remote, token: String?) -> Bool {
        guard kernelRemoteID == remote.id, let old = self.remote(remote.id) else { return false }
        let oldToken = self.token(for: remote.id)
        let newToken = remote.hasServer ? (token ?? oldToken) : ""
        return !remote.canRunKernels || old.serverURL != remote.serverURL || newToken != oldToken
    }

    /// Saves open dirty notebooks before running `commit` to apply a kernel or
    /// server change that restarts the server (#808).
    @discardableResult
    func guardServerRestart(commit: @escaping @MainActor () -> Void) async -> Bool {
        let targets = dirtySaveTargets()
        guard !targets.isEmpty else {
            commit()
            return true
        }
        #if os(macOS)
        return await kernelSwitchGuard.guardSwitch(
            targets: targets,
            askChoice: { Self.askUnsavedKernelSwitch($0) },
            commit: commit
        )
        #else
        return await kernelSwitchGuard.guardSwitch(
            targets: targets,
            commit: commit
        )
        #endif
    }

    private func dirtySaveTargets() -> [SwitchSaveTarget] {
        #if os(macOS)
        PageDocument.openUnsaved.map { doc in
            SwitchSaveTarget(
                name: { doc.file?.lastPathComponent ?? doc.name },
                save: { await SwitchSaveCoordinator.raceSave { await doc.save() } },
                download: { await doc.downloadCopy() }
            )
        }
        #else
        PageModel.openPages
            .filter { $0.state.dirty || ($0.ready && $0.webView != nil) }
            .map { page in
                SwitchSaveTarget(
                    name: { page.notebookDisplayName },
                    save: { await page.save() },
                    download: { await page.downloadCopy() }
                )
            }
        #endif
    }

    #if os(macOS)
    private static func askUnsavedKernelSwitch(_ prompt: BlockedSwitchPrompt) -> UnsavedSwitchDecision {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = prompt.title
        alert.informativeText = prompt.message
        alert.addButton(withTitle: "Keep Editing")
        alert.addButton(withTitle: "Download a Copy")
        let switchButton = alert.addButton(withTitle: "Switch Without Saving")
        switchButton.hasDestructiveAction = true
        switch alert.runModal() {
        case .alertSecondButtonReturn: return .downloadCopy
        case .alertThirdButtonReturn: return .switchWithoutSaving
        default: return .keepEditing
        }
    }
    #endif

    /// Runs kernels on the remote's server, or on this device when nil.
    /// Restarts the server.
    func useForKernels(_ id: UUID?) {
        let id = id.flatMap { self.remote($0)?.canRunKernels == true ? $0 : nil }
        guard id != kernelRemoteID else { return }
        kernelRemoteID = id
        persist()
        start()
    }

    private func persist() {
        syncMachines()
        do {
            try store.save(remotes, kernels: kernelRemoteID)
        } catch {
            keychainError = "The remotes could not be saved: " + error.localizedDescription
        }
    }

    #if os(macOS)
    /// File > Open Folder…: the folder to open in a window, which also
    /// becomes the default folder.
    func chooseFolder() -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.directoryURL = root
        panel.prompt = "Open"
        panel.message = "Choose a folder of notebooks."
        guard panel.runModal() == .OK, let folder = panel.url else { return nil }
        open(folder: folder)
        return folder
    }

    /// File > Open…: notebooks to open, each in a new tab.
    func chooseNotebooks() -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        // Ours, and the one the system gives `.ipynb` when another app
        // exports its own.
        panel.allowedContentTypes = [.jupyterNotebook, DefaultApp.notebookType]
        panel.directoryURL = root
        guard panel.runModal() == .OK else { return [] }
        return panel.urls
    }
    #endif

    #if os(iOS)
    @ObservationIgnored private lazy var tunnelLifecycle = IOSTunnelLifecycle(
        tunnels: sshTunnels,
        resumeGate: resumeGate,
        hasActiveScene: {
            UIApplication.shared.connectedScenes.contains {
                $0.activationState == .foregroundActive
            }
        },
        scheduleDrain: { work in
            var taskID: UIBackgroundTaskIdentifier = .invalid
            var completed = false
            let finish: @MainActor () -> Void = {
                guard !completed else { return }
                completed = true
                work()
                if taskID != .invalid {
                    UIApplication.shared.endBackgroundTask(taskID)
                    taskID = .invalid
                }
            }
            taskID = UIApplication.shared.beginBackgroundTask(withName: "SuspendSSHTunnels") {
                Task { @MainActor in finish() }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { finish() }
            }
        }
    )

    /// Marks the start of a scene's background save before tearing down shared
    /// SSH tunnels (#707). Pair with `endBackgroundSave()`.
    func beginBackgroundSave() {
        tunnelLifecycle.beginBackgroundSave()
    }

    /// Marks completion of a scene's background save; tears down shared SSH
    /// tunnels once every scene has finished saving and none is active (#707).
    func endBackgroundSave() {
        tunnelLifecycle.endBackgroundSave()
    }

    /// Foreground scene activation (`scenePhase == .active`): cancels any
    /// pending background tunnel teardown and resumes paused SSH tunnels
    /// (#707, #1035).
    func sceneBecameActive() {
        tunnelLifecycle.sceneBecameActive()
    }

    /// Runs an asynchronous background save (such as a dirty `EditorWindow`
    /// document) while holding off shared SSH tunnel suspension until it
    /// completes, times out, or iOS expires the background task (#707, #1066).
    func runBackgroundSave(
        name: String,
        timeout: Duration = .seconds(4),
        save: @escaping @MainActor () async -> Void
    ) {
        tunnelLifecycle.runBackgroundSave(
            timeout: timeout,
            beginTask: { onExpire in
                var taskID: UIBackgroundTaskIdentifier = .invalid
                taskID = UIApplication.shared.beginBackgroundTask(withName: name) {
                    Task { @MainActor in onExpire() }
                }
                return {
                    if taskID != .invalid {
                        UIApplication.shared.endBackgroundTask(taskID)
                        taskID = .invalid
                    }
                }
            },
            save: save
        )
    }

    /// iOS may close the server's socket while the app is suspended.
    /// Probes the running embedded server and restarts it if it no longer
    /// answers, without activating foreground scenes or resuming SSH tunnels
    /// (shared by headless `readyServer()` and foreground scene activation,
    /// #1002, #1035). Coalesces concurrent calls and ignores stale probes if
    /// another start ran meanwhile.
    func resumeServerIfNeeded() async {
        await tunnelLifecycle.resumeServerIfNeeded(
            serverURL: { [self] in server?.url },
            startsRequested: { [self] in startsRequested },
            isIdle: { [self] in error == nil && queued == 0 },
            probe: { url in
                var request = URLRequest(url: url.appendingPathComponent("api/status"))
                request.timeoutInterval = 2
                return (try? await URLSession.shared.data(for: request)) != nil
            },
            restart: { [self] in start() }
        )
    }
    #endif

    #if os(iOS)
    /// Adds the example notebooks to the app's own `Ganymede` folder once, the
    /// first time the page is ready (#463, #465): on a fresh install, and on
    /// the first launch after an update that brings this. Always targets the
    /// app's own `"Ganymede"` mount even when picked folders are mounted
    /// alongside it, and never runs again after they are deleted.
    /// Every sidebar lists again when it copied them (`examplesCopied`).
    func addExamplesIfNeeded(page: PageModel) async {
        guard addingExamples == nil, !defaults.bool(forKey: Keys.examplesAdded) else {
            return
        }
        let adding = Task {
            do {
                // The folder's path, or null when an `Examples` folder is there.
                let added = try await page.call("add-examples", arg: MountedFolders.appFolderName)
                defaults.set(true, forKey: Keys.examplesAdded)
                if added is String { examplesCopied += 1 }
            } catch {
                // Tried again when the page is next ready: after a reload, a
                // server restart or the next launch.
            }
            // Before anyone waiting on it resumes.
            addingExamples = nil
        }
        addingExamples = adding
        await adding.value
    }
    #endif

    private enum Keys {
        static let root = "rootFolder"
        static let bookmark = "rootFolderBookmark"
        static let examplesAdded = "examplesAdded"
    }
}
