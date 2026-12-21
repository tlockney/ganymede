#if os(macOS)
import AppKit
import Darwin
import Foundation
import ServiceManagement

/// Entry point for the standalone, persistent `GanymedeMenuBar.app` helper
/// (`LSUIElement = true`, managed by `launchd` via
/// `com.ganymede-server.Ganymede.menubar.plist`, #1089, #1092).
@main
@MainActor
enum GanymedeMenuBarMain {
    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = MenuBarAppDelegate()
        app.delegate = delegate
        withExtendedLifetime(delegate) {
            app.run()
        }
    }
}

/// Bridges `MenuBarController`, `MenuBarServerDiscovery`, and
/// `ServiceControlClient` to an AppKit `NSStatusItem` + `NSMenu` (#1092).
@MainActor
final class MenuBarAppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private final class ActionBox: NSObject {
        let action: MenuBarAction
        init(_ action: MenuBarAction) { self.action = action }
    }

    private let cachedService = CachedBackgroundServerService()
    private let serviceControl: any ServiceControlClient = SubprocessServiceControl()
    private let controller: MenuBarController
    private let discovery: MenuBarServerDiscovery
    private let runtimeDirectory: URL
    private let homeDirectory: URL
    private let logFileURL: URL
    private let launchBundleIdentity: MenuBarBundleIdentity?

    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private var lastRenderedItems: [MenuBarMenuItem] = []
    private var menuIsOpen = false

    private var lastDiscovery = MenuBarDiscoveryResult()
    private var bundledVersion: String?
    private var cachedMCPMode: MCPMode = .off
    private var cachedTailnetShare = false
    private var isServerTransitioning = false
    private var serviceError: String?
    private var lastMainAppRunning = false

    private var runtimeWatch: DispatchSourceFileSystemObject?
    private var parentWatch: DispatchSourceFileSystemObject?
    private var debounceTask: Task<Void, Never>?
    private var processWatches: [Int32: DispatchSourceProcess] = [:]
    private var pollTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var refreshCoalescer = MenuBarRefreshCoalescer()

    override init() {
        self.controller = MenuBarController(
            service: cachedService,
            embeddedBridge: UnixSocketEmbeddedBridgeClient()
        )
        self.discovery = MenuBarServerDiscovery()
        self.runtimeDirectory = AppMCP.runtimeDirectory()
        self.homeDirectory = FileManager.default.homeDirectoryForCurrentUser
        self.logFileURL = BackgroundServer.defaultLogFileURL(home: homeDirectory)
        self.launchBundleIdentity = MenuBarBundleIdentity.read(from: Bundle.main.bundleURL)
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.menu = menu
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem = item

        installObservers()
        installRuntimeWatch()
        renderUI(forceMenuRebuild: true)
        scheduleRefresh(.launch)
    }

    func applicationWillTerminate(_ notification: Notification) {
        pollTask?.cancel()
        refreshTask?.cancel()
        debounceTask?.cancel()
        runtimeWatch?.cancel()
        parentWatch?.cancel()
        for watch in processWatches.values { watch.cancel() }
        processWatches.removeAll()
        DistributedNotificationCenter.default().removeObserver(self)
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }

    // MARK: NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        menuIsOpen = true
        renderUI(forceMenuRebuild: true)
        scheduleRefresh(.menuOpen)
        startPollLoop()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
        startPollLoop()
    }

    // MARK: Observers & Watches

    private func installObservers() {
        DistributedNotificationCenter.default().addObserver(
            self,
            selector: #selector(serviceStatusDidChange(_:)),
            name: MenuBarAgent.statusChangedNotification,
            object: nil
        )
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(
            self,
            selector: #selector(runningAppsDidChange(_:)),
            name: NSWorkspace.didLaunchApplicationNotification,
            object: nil
        )
        workspaceCenter.addObserver(
            self,
            selector: #selector(runningAppsDidChange(_:)),
            name: NSWorkspace.didTerminateApplicationNotification,
            object: nil
        )
        workspaceCenter.addObserver(
            self,
            selector: #selector(accessibilityDidChange(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil
        )
    }

    @objc private func serviceStatusDidChange(_ notification: Notification) {
        scheduleRefresh(.statusNotification)
    }

    @objc private func runningAppsDidChange(_ notification: Notification) {
        if exitIfUpdatedOnDisk() { return }
        let mainRunning = isMainAppRunning()
        if mainRunning != lastMainAppRunning {
            lastMainAppRunning = mainRunning
            scheduleRefresh(.appLifecycle)
            startPollLoop()
        }
        renderUI(forceMenuRebuild: false)
    }

    @objc private func accessibilityDidChange(_ notification: Notification) {
        renderStatusButton()
    }

    private func installRuntimeWatch() {
        runtimeWatch?.cancel()
        runtimeWatch = nil
        parentWatch?.cancel()
        parentWatch = nil

        if let watch = makeDirectoryWatch(at: runtimeDirectory) {
            runtimeWatch = watch
            return
        }
        // Runtime directory may not exist yet before the first server starts:
        // watch its parent so we attach as soon as it is created.
        let parent = runtimeDirectory.deletingLastPathComponent()
        parentWatch = makeDirectoryWatch(at: parent)
    }

    private func makeDirectoryWatch(at url: URL) -> DispatchSourceFileSystemObject? {
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .rename, .delete],
            queue: .main
        )
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.runtimeDirectoryChanged()
            }
        }
        source.setCancelHandler { close(fd) }
        source.resume()
        return source
    }

    private func runtimeDirectoryChanged() {
        if runtimeWatch == nil, FileManager.default.fileExists(atPath: runtimeDirectory.path) {
            installRuntimeWatch()
        }
        debounceTask?.cancel()
        debounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled else { return }
            self?.scheduleRefresh(.runtimeDirectoryChange)
        }
    }

    private func updateProcessWatches(for result: MenuBarDiscoveryResult) {
        var livePIDs = Set<Int32>()
        if let primary = result.primaryBackground {
            livePIDs.insert(primary.pid)
        }
        for other in result.otherServers {
            livePIDs.insert(other.pid)
        }
        for (pid, watch) in processWatches where !livePIDs.contains(pid) {
            watch.cancel()
            processWatches.removeValue(forKey: pid)
        }
        for pid in livePIDs where processWatches[pid] == nil {
            let source = DispatchSource.makeProcessSource(
                identifier: pid, eventMask: .exit, queue: .main
            )
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated {
                    self?.processWatches.removeValue(forKey: pid)?.cancel()
                    self?.scheduleRefresh(.processExit)
                }
            }
            source.resume()
            processWatches[pid] = source
        }
    }

    // MARK: Polling & Refresh

    /// Exits cleanly when `GanymedeMenuBar.app` on disk was replaced in place
    /// (e.g. a Sparkle update) while managed by `launchd` (`KeepAlive: true`
    /// immediately relaunches the updated binary).
    private func exitIfUpdatedOnDisk() -> Bool {
        guard getppid() == 1,
              let launchBundleIdentity,
              launchBundleIdentity.hasChangedOnDisk(at: Bundle.main.bundleURL)
        else {
            return false
        }
        NSApp.terminate(nil)
        return true
    }

    private func startPollLoop() {
        pollTask?.cancel()
        pollTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let hasRunningServers = !(self?.lastDiscovery.allServers.isEmpty ?? true)
                    || (self?.isMainAppRunning() == true)
                let hasActiveKernels = self.map {
                    !$0.controller.kernels.isEmpty
                        || $0.controller.otherServers.contains { !$0.kernels.isEmpty }
                } ?? false
                let interval = MenuBarRefreshPolicy.pollInterval(
                    menuIsOpen: self?.menuIsOpen == true,
                    hasRunningServers: hasRunningServers,
                    hasActiveKernels: hasActiveKernels
                )
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled else { break }
                self?.scheduleRefresh(.timer)
            }
        }
    }

    private func scheduleRefresh(_ trigger: MenuBarRefreshTrigger) {
        guard let initialTrigger = refreshCoalescer.request(trigger) else {
            return
        }
        refreshTask = Task { @MainActor [weak self] in
            guard let self else { return }
            var current: MenuBarRefreshTrigger? = initialTrigger
            while let next = current, !Task.isCancelled {
                await self.performRefresh(trigger: next)
                current = self.refreshCoalescer.finishCurrent()
            }
            self.refreshTask = nil
        }
    }

    private func applyServiceControlResponse(_ response: ServiceControlResponse) {
        let previousStatus = cachedService.status
        cachedService.updateStatus(response.server.smStatus)
        if let mcpMode = response.mcpMode {
            cachedMCPMode = mcpMode
        }
        if let tailnetShare = response.tailnetShare {
            cachedTailnetShare = tailnetShare
        }
        // Clear a stale service error only when the background server actually
        // transitions to `.enabled` (never on an unchanged read-only status poll).
        if previousStatus != .enabled && response.server == .enabled {
            serviceError = nil
        }
    }

    private func performRefresh(trigger: MenuBarRefreshTrigger) async {
        if exitIfUpdatedOnDisk() { return }

        // 1. Refresh SMAppService status and shared config via enclosing
        // `Ganymede --service-control status` only on lifecycle/user events —
        // never on the periodic background timer.
        if trigger.queriesServiceControl {
            do {
                let response = try await serviceControl.run(.status)
                applyServiceControlResponse(response)
            } catch {
                // Keep the last known status if Ganymede.app couldn't be queried
                // (for example when running standalone from Xcode during development).
            }
            controller.refreshBackgroundStatus()
        }

        // 2. Scan ~/Library/Jupyter/runtime/ off the main thread on lifecycle
        // events (or once if the directory just appeared before a watch attached).
        let runtimeJustAppeared = runtimeWatch == nil
            && FileManager.default.fileExists(atPath: runtimeDirectory.path)
        if trigger.scansDiscovery || runtimeJustAppeared {
            if runtimeJustAppeared {
                installRuntimeWatch()
            }
            let discovery = self.discovery
            let runtimeDirectory = self.runtimeDirectory
            let homeDirectory = self.homeDirectory
            let needsBundledVersion = self.bundledVersion == nil
            let scanned = await Task.detached(priority: .utility) {
                let version = needsBundledVersion ? discovery.probe.bundledVersion : nil
                let result = discovery.scan(in: runtimeDirectory, homeDirectory: homeDirectory)
                return (result, version)
            }.value

            lastDiscovery = scanned.0
            if let version = scanned.1 {
                bundledVersion = version
            }
            updateProcessWatches(for: lastDiscovery)
        }

        // 3. Refresh live kernels + recent executions for discovered servers
        // and (when Ganymede.app is running) its foreground embedded server
        // over the authenticated App Group bridge (#1093). Also refresh if
        // `controller.otherServers` still holds a stale embedded entry after
        // `Ganymede.app` exits so it is always cleared.
        let mainRunning = isMainAppRunning()
        lastMainAppRunning = mainRunning
        if MenuBarRefreshPolicy.shouldRefreshLiveState(
            hasDiscoveredServers: !lastDiscovery.allServers.isEmpty,
            isMainAppRunning: mainRunning,
            hasOtherServers: !controller.otherServers.isEmpty,
            trigger: trigger
        ) {
            await controller.refresh(discovery: lastDiscovery, includeEmbedded: mainRunning)
        }

        renderUI(forceMenuRebuild: false)
        if pollTask == nil {
            startPollLoop()
        }
    }

    // MARK: Presentation & NSMenu Rendering

    private func currentPresentation() -> MenuBarPresentation {
        let snapshot = controller.snapshot(
            backgroundRunning: lastDiscovery.primaryBackground != nil,
            embeddedRunning: false,
            embeddedError: serviceError,
            mcpMode: cachedMCPMode,
            tailnetShare: cachedTailnetShare,
            tailnetURL: nil,
            tailnetError: nil
        )
        return MenuBarPresentation(
            snapshot: snapshot,
            primaryServer: lastDiscovery.primaryBackground,
            isMainAppRunning: isMainAppRunning(),
            isServerTransitioning: isServerTransitioning,
            logFileURL: logFileURL,
            homeDirectory: homeDirectory,
            bundledVersion: bundledVersion,
            serviceError: serviceError
        )
    }

    private func renderUI(forceMenuRebuild: Bool) {
        let presentation = currentPresentation()
        renderStatusButton(with: presentation.snapshot)

        let items = MenuBarMenuBuilder.build(from: presentation)
        if forceMenuRebuild || items != lastRenderedItems {
            lastRenderedItems = items
            populate(menu, with: items)
        }
    }

    private func renderStatusButton(with snapshot: MenuBarSnapshot? = nil) {
        guard let button = statusItem?.button else { return }
        let snap = snapshot ?? currentPresentation().snapshot
        button.image = MenuBarIconRenderer.image(for: snap.iconState)
        button.imagePosition = .imageOnly
        button.toolTip = snap.statusTooltip
        button.setAccessibilityLabel(snap.accessibilityLabel)
        button.setAccessibilityValue(snap.accessibilityValue)
    }

    private func populate(_ targetMenu: NSMenu, with items: [MenuBarMenuItem]) {
        targetMenu.removeAllItems()
        for entry in items {
            switch entry {
            case .separator:
                targetMenu.addItem(.separator())
            case .header(let title):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.isEnabled = false
                item.attributedTitle = NSAttributedString(
                    string: title,
                    attributes: [
                        .font: NSFont.systemFont(ofSize: NSFont.smallSystemFontSize, weight: .semibold),
                        .foregroundColor: NSColor.secondaryLabelColor,
                    ]
                )
                targetMenu.addItem(item)
            case .info(let title):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                item.isEnabled = false
                targetMenu.addItem(item)
            case .action(let title, let action, let isEnabled):
                let item = NSMenuItem(
                    title: title,
                    action: #selector(handleMenuAction(_:)),
                    keyEquivalent: ""
                )
                item.target = self
                item.isEnabled = isEnabled
                item.representedObject = ActionBox(action)
                targetMenu.addItem(item)
            case .submenu(let title, let subItems):
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                let subMenu = NSMenu(title: title)
                subMenu.autoenablesItems = false
                populate(subMenu, with: subItems)
                item.submenu = subMenu
                targetMenu.addItem(item)
            }
        }
    }

    // MARK: Actions

    @objc private func handleMenuAction(_ sender: NSMenuItem) {
        guard let box = sender.representedObject as? ActionBox else { return }
        let action = box.action
        Task { @MainActor [weak self] in
            await self?.perform(action)
        }
    }

    private func perform(_ action: MenuBarAction) async {
        switch action {
        case .openApp:
            openMainApp()

        case .openSettings:
            if let url = URL(string: "\(MenuBarKernel.urlScheme)://settings") {
                openURLInMainApp(url)
            }

        case .startBackgroundServer:
            await runServerControl(.startServer)

        case .restartBackgroundServer:
            if confirmIfNeeded(
                action: .restart,
                serverTitle: "Background Server",
                kernels: controller.kernels
            ) {
                await runServerControl(.restartServer)
            }

        case .stopBackgroundServer:
            if confirmIfNeeded(
                action: .stop,
                serverTitle: "Background Server",
                kernels: controller.kernels
            ) {
                await runServerControl(.stopServer)
            }

        case .openLoginItems:
            SMAppService.openSystemSettingsLoginItems()

        case .viewServerLog:
            openServerLog()

        case .openNotebook(let url):
            openURLInMainApp(url)

        case .kernelAction(let kernelAction, let kernel):
            await controller.perform(kernelAction, on: kernel)
            renderUI(forceMenuRebuild: true)

        case .openServerInBrowser(let url):
            NSWorkspace.shared.open(url)

        case .stopOtherServer(let server):
            let instance = controller.otherServers.first { $0.server.id == server.id }
            let kernels = instance?.kernels ?? []
            let title = server.menuTitle(homeDirectory: homeDirectory)
            if confirmIfNeeded(action: .stop, serverTitle: title, kernels: kernels) {
                await controller.stopServer(server, homeDirectory: homeDirectory)
                scheduleRefresh(.postAction)
                renderUI(forceMenuRebuild: true)
            }

        case .quitMainApp:
            quitMainApp()

        case .quitMenuBar:
            quitMenuBar()
        }
    }

    private func runServerControl(_ action: ServiceControlAction) async {
        isServerTransitioning = true
        serviceError = nil
        renderUI(forceMenuRebuild: true)
        defer {
            isServerTransitioning = false
            scheduleRefresh(.postAction)
            renderUI(forceMenuRebuild: true)
        }
        do {
            let response = try await serviceControl.run(action)
            applyServiceControlResponse(response)
            controller.refreshBackgroundStatus()
        } catch {
            serviceError = error.localizedDescription
        }
    }

    private func confirmIfNeeded(
        action: MenuBarServerAction,
        serverTitle: String,
        kernels: [MenuBarKernel]
    ) -> Bool {
        guard let prompt = MenuBarServerConfirmation.make(
            action: action,
            serverTitle: serverTitle,
            kernels: kernels
        ) else {
            return true
        }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = prompt.title
        alert.informativeText = prompt.message
        alert.addButton(withTitle: prompt.confirmButtonTitle)
        alert.addButton(withTitle: prompt.cancelButtonTitle)
        return alert.runModal() == .alertFirstButtonReturn
    }

    private func openMainApp() {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        if let appURL = ServiceControlLocator.enclosingMainAppURL() {
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, _ in }
            return
        }
        if let appURL = NSWorkspace.shared.urlForApplication(
            withBundleIdentifier: MenuBarAgent.mainAppBundleIdentifier
        ) {
            NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, _ in }
        }
    }

    private func openURLInMainApp(_ url: URL) {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        if let appURL = ServiceControlLocator.enclosingMainAppURL() {
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: config) { _, _ in }
            return
        }
        NSWorkspace.shared.open(url)
    }

    private func openServerLog() {
        let fm = FileManager.default
        if fm.fileExists(atPath: logFileURL.path) {
            NSWorkspace.shared.open(logFileURL)
            return
        }
        let logDir = logFileURL.deletingLastPathComponent()
        if fm.fileExists(atPath: logDir.path) {
            NSWorkspace.shared.open(logDir)
            return
        }
        serviceError = "No server log file yet (\(logFileURL.lastPathComponent))."
        renderUI(forceMenuRebuild: true)
    }

    private func runningMainApps() -> [NSRunningApplication] {
        let candidates = NSRunningApplication.runningApplications(
            withBundleIdentifier: MenuBarAgent.mainAppBundleIdentifier
        )
        if let expected = ServiceControlLocator.enclosingMainAppURL()?.resolvingSymlinksInPath().standardizedFileURL {
            let matching = candidates.filter {
                $0.bundleURL?.resolvingSymlinksInPath().standardizedFileURL == expected
            }
            if !matching.isEmpty { return matching }
        }
        return candidates
    }

    private func isMainAppRunning() -> Bool {
        !runningMainApps().isEmpty
    }

    private func quitMainApp() {
        for app in runningMainApps() {
            app.terminate()
        }
    }

    private func quitMenuBar() {
        do {
            try serviceControl.spawnDetachedStopMenuBar()
        } catch {
            serviceError = error.localizedDescription
            renderUI(forceMenuRebuild: true)
            return
        }
        // When launched directly outside launchd (e.g. via the Xcode scheme),
        // launchd won't send SIGTERM to terminate us, so exit cleanly after a
        // brief pause for the detached child to run.
        if getppid() != 1 {
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(300)) {
                NSApp.terminate(nil)
            }
        }
    }
}
#endif
