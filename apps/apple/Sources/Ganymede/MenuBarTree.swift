#if os(macOS)
import Foundation
import ServiceManagement

/// Complete input state needed to build the `GanymedeMenuBar.app` `NSMenu`
/// tree (#1092). Pure value type so unit tests assert every menu item,
/// visibility rule, disabled state, submenu, and action without AppKit.
struct MenuBarPresentation: Equatable, Sendable {
    var snapshot: MenuBarSnapshot
    var primaryServer: MenuBarDiscoveredServer?
    var isMainAppRunning: Bool
    var isServerTransitioning: Bool
    var logFileURL: URL
    var homeDirectory: URL
    var bundledVersion: String?
    var serviceError: String?

    init(
        snapshot: MenuBarSnapshot,
        primaryServer: MenuBarDiscoveredServer? = nil,
        isMainAppRunning: Bool = false,
        isServerTransitioning: Bool = false,
        logFileURL: URL = BackgroundServer.defaultLogFileURL(),
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        bundledVersion: String? = nil,
        serviceError: String? = nil
    ) {
        self.snapshot = snapshot
        self.primaryServer = primaryServer
        self.isMainAppRunning = isMainAppRunning
        self.isServerTransitioning = isServerTransitioning
        self.logFileURL = logFileURL
        self.homeDirectory = homeDirectory
        self.bundledVersion = bundledVersion
        self.serviceError = serviceError
    }

    /// The primary server when it predates the installed app (#1424).
    var staleServer: StaleBackgroundServer? { primaryServer?.stale }

    /// Whether the menu says the background server has an update ready: it
    /// is running, and either launchd's job process is stale or the snapshot
    /// says so.
    var isUpdateReady: Bool {
        snapshot.serverMode == .backgroundRunning && (staleServer != nil || snapshot.isUpdateReady)
    }
}

/// Every user-invocable action in the persistent menu bar menu (#1092).
enum MenuBarAction: Equatable, Sendable {
    case openApp
    case openSettings
    case startBackgroundServer
    case restartBackgroundServer
    case stopBackgroundServer
    case openLoginItems
    case viewServerLog
    case openNotebook(URL)
    case kernelAction(MenuBarKernelAction, MenuBarKernel)
    case openServerInBrowser(URL)
    case stopOtherServer(MenuBarDiscoveredServer)
    case quitMainApp
    case quitMenuBar
}

/// Pure, AppKit-independent representation of a menu row in `GanymedeMenuBar.app`.
enum MenuBarMenuItem: Equatable, Sendable {
    case header(String)
    case info(String)
    case action(title: String, action: MenuBarAction, isEnabled: Bool = true)
    case submenu(title: String, items: [MenuBarMenuItem])
    case separator
}

/// Builds the full menu hierarchy for `GanymedeMenuBar.app` (#1092).
enum MenuBarMenuBuilder {
    static func build(from presentation: MenuBarPresentation) -> [MenuBarMenuItem] {
        let snapshot = presentation.snapshot
        var items: [MenuBarMenuItem] = []

        // 1. App launcher
        items.append(.action(title: "Open Ganymede", action: .openApp))
        items.append(.action(title: "Settings…", action: .openSettings))
        items.append(.separator)

        // 2. Background Server section
        items.append(.header(backgroundServerHeader(for: presentation)))
        if let serviceError = presentation.serviceError, !serviceError.isEmpty {
            items.append(.info(serviceError))
        }
        switch snapshot.serverMode {
        case .backgroundNeedsApproval:
            items.append(.action(title: "Open Login Items…", action: .openLoginItems))
            items.append(.action(
                title: "Stop Server",
                action: .stopBackgroundServer,
                isEnabled: !presentation.isServerTransitioning
            ))
        case .backgroundRunning, .backgroundEnabled:
            items.append(.action(
                title: presentation.staleServer?.restartTitle ?? (
                    presentation.isUpdateReady ? "Restart to Update" : "Restart Server"
                ),
                action: .restartBackgroundServer,
                isEnabled: !presentation.isServerTransitioning
            ))
            items.append(.action(
                title: "Stop Server",
                action: .stopBackgroundServer,
                isEnabled: !presentation.isServerTransitioning
            ))
        case .embeddedRunning, .failed, .stopped:
            items.append(.action(
                title: "Start Server",
                action: .startBackgroundServer,
                isEnabled: !presentation.isServerTransitioning
            ))
        }
        items.append(.action(title: "View Server Log", action: .viewServerLog))
        if snapshot.serverMode == .backgroundRunning || snapshot.serverMode == .embeddedRunning {
            items.append(.info(snapshot.mcpLine))
            items.append(.info(snapshot.tailnetLine))
        }

        // 3. Running Kernels (primary background server)
        items.append(.separator)
        items.append(.header(snapshot.kernelsHeader))
        if let actionError = snapshot.actionError, !actionError.isEmpty {
            items.append(.info(actionError))
        }
        if snapshot.kernels.isEmpty {
            items.append(.info(snapshot.emptyKernelsLine))
        } else {
            for kernel in snapshot.kernels {
                items.append(kernelSubmenu(
                    kernel: kernel,
                    serverRoot: presentation.primaryServer?.root
                ))
            }
        }

        // 4. Recent Executions (hidden when server returns 404 / unsupported)
        if snapshot.showRecentExecutions {
            items.append(.separator)
            items.append(.header("Recent Executions"))
            if let executions = snapshot.executions, !executions.isEmpty {
                for execution in executions {
                    items.append(.info(execution.label()))
                }
            } else {
                items.append(.info(snapshot.emptyExecutionsLine))
            }
        }

        // 5. Other Servers (N) (hidden when empty)
        if !snapshot.otherServers.isEmpty {
            items.append(.separator)
            items.append(.header("Other Servers (\(snapshot.otherServers.count))"))
            for instance in snapshot.otherServers {
                items.append(otherServerSubmenu(instance, presentation: presentation))
            }
        }

        // 6. Quit controls
        items.append(.separator)
        if presentation.isMainAppRunning {
            items.append(.action(title: "Quit Ganymede", action: .quitMainApp))
        }
        items.append(.action(title: "Quit Menu Bar", action: .quitMenuBar))

        return items
    }

    static func backgroundServerHeader(for presentation: MenuBarPresentation) -> String {
        if presentation.isServerTransitioning {
            return "Background Server · Updating…"
        }
        if presentation.serviceError != nil {
            return "Background Server · Error"
        }
        // A running server that predates the installed app (#1424).
        if presentation.isUpdateReady {
            return "Background Server · Update Ready"
        }
        switch presentation.snapshot.serverMode {
        case .backgroundRunning:
            return "Background Server · Running"
        case .backgroundEnabled:
            return "Background Server · Starting…"
        case .backgroundNeedsApproval:
            return "Background Server · Needs Approval"
        case .embeddedRunning:
            return "Background Server · Stopped"
        case .failed:
            return "Background Server · Error"
        case .stopped:
            return "Background Server · Stopped"
        }
    }

    private static func kernelSubmenu(
        kernel: MenuBarKernel, serverRoot: URL?
    ) -> MenuBarMenuItem {
        var subItems: [MenuBarMenuItem] = []
        if let serverRoot, let notebookURL = kernel.openNotebookURL(serverRoot: serverRoot) {
            subItems.append(.action(title: "Open Notebook", action: .openNotebook(notebookURL)))
            subItems.append(.separator)
        }
        subItems.append(.action(title: "Interrupt", action: .kernelAction(.interrupt, kernel)))
        subItems.append(.action(title: "Restart", action: .kernelAction(.restart, kernel)))
        subItems.append(.separator)
        subItems.append(.action(title: "Shut Down", action: .kernelAction(.shutDown, kernel)))
        return .submenu(title: kernel.label, items: subItems)
    }

    private static func otherServerSubmenu(
        _ instance: MenuBarServerInstance,
        presentation: MenuBarPresentation
    ) -> MenuBarMenuItem {
        var subItems: [MenuBarMenuItem] = [
            .info(instance.server.subtitle(
                homeDirectory: presentation.homeDirectory,
                bundledVersion: presentation.bundledVersion
            )),
            .separator,
        ]
        if let kernelsError = instance.kernelsError {
            subItems.append(.info("Couldn’t load kernels: \(kernelsError)"))
        } else if instance.kernels.isEmpty {
            subItems.append(.info("No running kernels"))
        } else {
            for kernel in instance.kernels {
                subItems.append(kernelSubmenu(kernel: kernel, serverRoot: instance.server.root))
            }
        }
        if instance.server.kind != .embeddedApp {
            subItems.append(.separator)
            subItems.append(.action(
                title: "Open in Browser",
                action: .openServerInBrowser(instance.server.openHTMLURL ?? instance.server.url)
            ))
            if instance.canStop {
                subItems.append(.action(
                    title: "Stop Server",
                    action: .stopOtherServer(instance.server)
                ))
            }
        }
        return .submenu(
            title: instance.summaryLabel(homeDirectory: presentation.homeDirectory),
            items: subItems
        )
    }
}

/// What triggered a refresh inside `GanymedeMenuBar.app` (#1092).
///
/// Only lifecycle and user-driven triggers spawn `Ganymede --service-control status`
/// or re-scan `~/Library/Jupyter/runtime/`. Periodic timer ticks refresh live
/// HTTP kernel/execution state on already-discovered servers with zero
/// subprocess launches.
enum MenuBarRefreshTrigger: Equatable, Sendable {
    case launch
    case menuOpen
    case statusNotification
    case runtimeDirectoryChange
    case processExit
    case postAction
    case appLifecycle
    case timer

    /// Whether this trigger invokes `Ganymede --service-control status`.
    var queriesServiceControl: Bool {
        self != .timer && self != .appLifecycle
    }

    /// Whether this trigger re-scans `~/Library/Jupyter/runtime/` for servers.
    var scansDiscovery: Bool {
        self != .timer && self != .appLifecycle
    }

    /// Coalescing priority: full lifecycle/user triggers (2) preempt
    /// `.appLifecycle` (1), which preempts `.timer` (0) so a `Ganymede.app`
    /// launch/quit notification is never silently dropped behind a timer tick.
    var coalescingPriority: Int {
        switch self {
        case .timer: 0
        case .appLifecycle: 1
        default: 2
        }
    }
}

/// Coalesces overlapping refresh requests while a refresh is already running
/// so a periodic `.timer` tick never drops or downgrades a pending trigger
/// that needs `--service-control status`, runtime-directory discovery, or
/// app-lifecycle state (#1092, #1093).
struct MenuBarRefreshCoalescer: Equatable, Sendable {
    private(set) var isRefreshing = false
    private(set) var pending: MenuBarRefreshTrigger?

    /// Returns `trigger` to run immediately if idle, or `nil` if a refresh is
    /// already in flight (recording/upgrading `pending`).
    mutating func request(_ trigger: MenuBarRefreshTrigger) -> MenuBarRefreshTrigger? {
        if !isRefreshing {
            isRefreshing = true
            return trigger
        }
        if let existing = pending {
            if trigger.coalescingPriority > existing.coalescingPriority {
                pending = trigger
            }
        } else {
            pending = trigger
        }
        return nil
    }

    /// Marks the active refresh finished and returns the next coalesced trigger
    /// to execute immediately, if any.
    mutating func finishCurrent() -> MenuBarRefreshTrigger? {
        if let next = pending {
            pending = nil
            return next
        }
        isRefreshing = false
        return nil
    }
}

/// Adaptive polling interval for `GanymedeMenuBar.app`'s lightweight HTTP-only
/// background loop (#1092).
enum MenuBarRefreshPolicy {
    static func pollInterval(
        menuIsOpen: Bool,
        hasRunningServers: Bool,
        hasActiveKernels: Bool
    ) -> Duration {
        if menuIsOpen { return .seconds(2) }
        if hasActiveKernels { return .seconds(5) }
        if hasRunningServers { return .seconds(15) }
        return .seconds(30)
    }

    /// Whether a refresh cycle should call `MenuBarController.refresh` to update
    /// live kernel/execution state (including clearing stale embedded entries
    /// after `Ganymede.app` exits) (#1093).
    static func shouldRefreshLiveState(
        hasDiscoveredServers: Bool,
        isMainAppRunning: Bool,
        hasOtherServers: Bool,
        trigger: MenuBarRefreshTrigger
    ) -> Bool {
        hasDiscoveredServers
            || isMainAppRunning
            || hasOtherServers
            || trigger.scansDiscovery
            || trigger == .appLifecycle
    }
}
#endif
