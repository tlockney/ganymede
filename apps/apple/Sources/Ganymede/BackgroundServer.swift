#if os(macOS)
import Foundation
import Observation
import ServiceManagement

/// The Mac app's optional background server LaunchAgent (#912): runs the
/// bundled `Contents/Helpers/ganymede` under launchd via `SMAppService` so
/// the server stays running between app launches. Off by default.
enum BackgroundServer {
    /// The LaunchAgent plist bundled under `Contents/Library/LaunchAgents/`.
    static let plistName = "com.ganymede-server.Ganymede.server.plist"
    /// The `Label` inside `plistName`.
    static let label = "com.ganymede-server.Ganymede.server"
    /// The stable code-signing identifier applied to `Contents/Helpers/ganymede`
    /// (`apps/apple/project.yml` and `apps/apple/scripts/release-app.sh`) so signature
    /// verification can match the helper across app updates.
    static let helperIdentifier = "com.ganymede-server.Ganymede.helper"
    /// Synthetic mount id on the embedded server for the verified background
    /// server when local notebooks route through it (#954).
    static let mountID = ThisMacServer.backgroundMountID
    /// Default log file path written by the background server LaunchAgent
    /// (`com.ganymede-server.Ganymede.server.plist`, #912, #1092).
    static func defaultLogFileURL(
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        home.appendingPathComponent("Library/Logs/Ganymede/server.log")
    }

    /// Whether the background server owns tailnet serving for this Mac (#954):
    /// when enabled, the background server reads `[tailscale]` from the shared
    /// `ganymede.toml` and the embedded server does not run its own tailnet
    /// listener alongside it.
    static func backgroundOwnsTailnet(_ status: SMAppService.Status) -> Bool {
        status == .enabled
    }

    /// Picks the verified background server to mount for local routing:
    /// prefers the server covering `preferredRoot` with the deepest root path,
    /// else falls back to the verified server with the broadest root.
    static func selectPrimaryServer(
        from verified: [ThisMacServer],
        preferredRoot: URL? = nil,
        fileManager: FileManager = .default
    ) -> ThisMacServer? {
        guard !verified.isEmpty else { return nil }
        if let preferredRoot {
            let resolvedPreferred = resolvedFileURL(preferredRoot, fileManager: fileManager).path
            let covering = verified.filter { server in
                let rootPath = resolvedFileURL(server.root, fileManager: fileManager).path
                if rootPath == "/" { return true }
                return resolvedPreferred == rootPath || resolvedPreferred.hasPrefix(rootPath + "/")
            }
            if let best = covering.max(by: { $0.root.standardizedFileURL.path.count < $1.root.standardizedFileURL.path.count }) {
                return best
            }
        }
        return verified.min(by: { $0.root.standardizedFileURL.path.count < $1.root.standardizedFileURL.path.count })
    }

    /// Canonicalizes `url` by resolving `.`, `..`, and symlinks through the
    /// deepest existing ancestor (including dangling symlinks).
    static func resolvedFileURL(
        _ url: URL, fileManager: FileManager = .default, linksFollowed: Int = 0
    ) -> URL {
        url.resolvedFileURL(fileManager: fileManager, linksFollowed: linksFollowed)
    }
}

/// The `SMAppService` calls the background server setting makes (#912),
/// behind a protocol so unit tests never touch launchd or Login Items.
protocol BackgroundServerService: Sendable {
    /// The current LaunchAgent registration status reported by macOS.
    var status: SMAppService.Status { get }
    /// Registers the LaunchAgent with launchd.
    func register() throws
    /// Unregisters the LaunchAgent from launchd.
    func unregister() throws
    /// Opens System Settings › General › Login Items & Extensions.
    func openLoginItemsSettings()
}

/// The real `SMAppService` implementation for `BackgroundServer.plistName`.
struct SystemBackgroundServerService: BackgroundServerService {
    let plistName: String

    init(plistName: String = BackgroundServer.plistName) {
        self.plistName = plistName
    }

    private var service: SMAppService {
        SMAppService.agent(plistName: plistName)
    }

    var status: SMAppService.Status { service.status }

    func register() throws {
        try service.register()
    }

    func unregister() throws {
        try service.unregister()
    }

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }
}

/// No-op LaunchAgent service used under `-UITesting` so UI tests never query
/// or mutate the real system LaunchAgent.
struct DisabledBackgroundServerService: BackgroundServerService {
    var status: SMAppService.Status { .notRegistered }
    func register() throws {}
    func unregister() throws {}
    func openLoginItemsSettings() {}

    static func defaultService(plistName: String = BackgroundServer.plistName) -> any BackgroundServerService {
        #if DEBUG && !GANYMEDE_MENUBAR
        if UITestHarness.isActive { return DisabledBackgroundServerService() }
        #elseif DEBUG
        if ProcessInfo.processInfo.arguments.contains("-UITesting") {
            return DisabledBackgroundServerService()
        }
        #endif
        return SystemBackgroundServerService(plistName: plistName)
    }
}

/// Drives Settings › General › "Keep Ganymede running in the background"
/// (#912): registers and unregisters the LaunchAgent through
/// `BackgroundServerService`, surfaces approval status, and keeps any
/// register/unregister error visible rather than dropping it.
@MainActor
@Observable
final class BackgroundServerController {
    /// The last status read from `service`.
    private(set) var serviceStatus: SMAppService.Status
    /// The error from the last register or unregister call, if it threw.
    private(set) var error: String?
    @ObservationIgnored private let service: any BackgroundServerService

    init(service: any BackgroundServerService = SystemBackgroundServerService()) {
        self.service = service
        serviceStatus = service.status
    }

    /// Whether the LaunchAgent is currently registered (either enabled or
    /// awaiting the person's approval in System Settings › Login Items).
    var isEnabled: Bool {
        serviceStatus == .enabled || serviceStatus == .requiresApproval
    }

    /// Whether macOS needs the person to approve the agent in System Settings
    /// › Login Items.
    var needsApproval: Bool {
        serviceStatus == .requiresApproval
    }

    /// The status line shown under the toggle, or nil when off.
    var statusText: String? {
        switch serviceStatus {
        case .enabled:
            "Enabled"
        case .requiresApproval:
            "Needs approval in System Settings › Login Items"
        case .notFound:
            "Background server configuration was not found in the app bundle."
        case .notRegistered:
            nil
        @unknown default:
            nil
        }
    }

    /// Turns the LaunchAgent on or off. Errors are always captured in `error`
    /// and shown under the toggle.
    func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
        serviceStatus = service.status
    }

    /// Re-reads the service status from macOS, for example when the app
    /// returns to the foreground after a visit to System Settings.
    func refresh() {
        let updated = service.status
        if updated != serviceStatus {
            serviceStatus = updated
            if updated == .enabled { error = nil }
        }
    }

    /// Opens System Settings › Login Items so the person can approve the agent.
    func openLoginItemsSettings() {
        service.openLoginItemsSettings()
    }
}
#endif
