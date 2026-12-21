#if os(macOS)
import AppKit
import Darwin
import Foundation
import Observation
import ServiceManagement

/// Bundle path and process start time of a running `GanymedeMenuBar.app`
/// helper process observed by `Ganymede.app` on launch (#1092).
///
/// The start time is read from the kernel (`proc_pidinfo(PROC_PIDTBSDINFO)`)
/// with `NSRunningApplication.launchDate` as fallback because macOS returns
/// `launchDate == nil` for `launchd`-spawned LaunchAgents (`SMAppService.agent`).
/// Comparing it against the embedded helper's on-disk timestamp reliably
/// detects an in-place Sparkle update (where `bundleURL` stays identical and
/// the on-disk `Info.plist` already holds the new version).
struct RunningMenuBarHelper: Equatable, Sendable {
    var pid: Int32
    var bundleURL: URL?
    var launchDate: Date?
}

/// Expected canonical bundle path, version metadata, and on-disk update
/// timestamp of the `GanymedeMenuBar.app` embedded inside `Ganymede.app` (#1092).
struct ExpectedMenuBarHelper: Equatable, Sendable {
    var bundleURL: URL
    var shortVersion: String?
    var buildVersion: String?
    var hasLaunchAgentPlist: Bool
    /// Latest modification or inode status-change timestamp (`max(mtime, ctime)`)
    /// across the embedded helper executable and its `Info.plist`.
    var bundleUpdatedAt: Date?

    /// Reads metadata for `Contents/Helpers/GanymedeMenuBar.app` and
    /// `Contents/Library/LaunchAgents/com.ganymede-server.Ganymede.menubar.plist`
    /// inside `appBundleURL`. Returns `nil` if `GanymedeMenuBar.app` is absent.
    static func read(
        from appBundleURL: URL = Bundle.main.bundleURL,
        fileManager: FileManager = .default,
        fileTimestamp: (URL) -> Date? = ExpectedMenuBarHelper.defaultFileUpdatedAt
    ) -> ExpectedMenuBarHelper? {
        let helperURL = appBundleURL
            .appendingPathComponent(MenuBarAgent.helperRelativePath, isDirectory: true)
            .standardizedFileURL
        guard fileManager.fileExists(atPath: helperURL.path) else {
            return nil
        }
        let infoURL = helperURL.appendingPathComponent("Contents/Info.plist")
        let info = NSDictionary(contentsOf: infoURL) as? [String: Any]
        let shortVersion = info?["CFBundleShortVersionString"] as? String
        let buildVersion = info?["CFBundleVersion"] as? String
        let exeName = (info?["CFBundleExecutable"] as? String) ?? "GanymedeMenuBar"
        let exeURL = helperURL.appendingPathComponent("Contents/MacOS/\(exeName)")
        let bundleUpdatedAt = [fileTimestamp(exeURL), fileTimestamp(infoURL)]
            .compactMap { $0 }
            .max()
        let plistURL = appBundleURL
            .appendingPathComponent("Contents/Library/LaunchAgents/\(MenuBarAgent.plistName)")
        return ExpectedMenuBarHelper(
            bundleURL: helperURL.resolvingSymlinksInPath().standardizedFileURL,
            shortVersion: shortVersion,
            buildVersion: buildVersion,
            hasLaunchAgentPlist: fileManager.fileExists(atPath: plistURL.path),
            bundleUpdatedAt: bundleUpdatedAt
        )
    }

    /// Returns `max(st_mtimespec, st_ctimespec)` for `url` via `stat(2)`.
    /// Including `ctime` catches archive-extracted Sparkle replacements that
    /// preserve an older build `mtime` while replacing the file on disk.
    static func defaultFileUpdatedAt(_ url: URL) -> Date? {
        var st = stat()
        guard stat(url.path, &st) == 0 else { return nil }
        let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1_000_000_000
        let ctime = Double(st.st_ctimespec.tv_sec) + Double(st.st_ctimespec.tv_nsec) / 1_000_000_000
        return Date(timeIntervalSince1970: max(mtime, ctime))
    }

    /// Whether a running helper matches this embedded helper's canonical path
    /// and launched on or after `bundleUpdatedAt`.
    func matches(_ running: RunningMenuBarHelper) -> Bool {
        guard let runningURL = running.bundleURL?.resolvingSymlinksInPath().standardizedFileURL,
              runningURL == bundleURL
        else {
            return false
        }
        if let bundleUpdatedAt {
            guard let launchDate = running.launchDate, launchDate >= bundleUpdatedAt else {
                return false
            }
        }
        return true
    }
}

/// Drives **Settings › General › Show Ganymede in the menu bar**, first-launch
/// registration, and post-update helper re-registration for
/// `com.ganymede-server.Ganymede.menubar.plist` (#1089, #1092).
///
/// All system interactions are injected behind protocols/closures so unit tests
/// never touch real `launchd`, Login Items, running apps, or
/// `DistributedNotificationCenter`.
@MainActor
@Observable
final class MenuBarAgentController {
    /// The last status read from `service`.
    private(set) var serviceStatus: SMAppService.Status
    /// Error from the last register or unregister attempt, if any.
    private(set) var error: String?

    @ObservationIgnored private let service: any BackgroundServerService
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let expectedHelperProvider: () -> ExpectedMenuBarHelper?
    @ObservationIgnored private let runningHelpersProvider: @MainActor () -> [RunningMenuBarHelper]
    @ObservationIgnored private let restartHelperAction: () throws -> Void
    @ObservationIgnored private let notifyStatusChanged: () -> Void
    @ObservationIgnored private let isUITesting: Bool

    init(
        service: any BackgroundServerService = DisabledBackgroundServerService.defaultService(
            plistName: MenuBarAgent.plistName
        ),
        defaults: UserDefaults = .standard,
        expectedHelper: @escaping () -> ExpectedMenuBarHelper? = { ExpectedMenuBarHelper.read() },
        runningHelpers: @escaping @MainActor () -> [RunningMenuBarHelper] = {
            MenuBarAgentController.liveRunningHelpers()
        },
        restartHelper: @escaping () throws -> Void = {
            let backend = SystemServiceControlBackend()
            if backend.status(for: .menubar) == .enabled || backend.status(for: .menubar) == .requiresApproval {
                try backend.unregister(.menubar)
            }
            try backend.register(.menubar)
        },
        notifyStatusChanged: @escaping () -> Void = ServiceControlCLI.postStatusChangedNotification,
        isUITesting: Bool = MenuBarAgentController.defaultIsUITesting
    ) {
        self.service = service
        self.defaults = defaults
        self.expectedHelperProvider = expectedHelper
        self.runningHelpersProvider = runningHelpers
        self.restartHelperAction = restartHelper
        self.notifyStatusChanged = notifyStatusChanged
        self.isUITesting = isUITesting
        self.serviceStatus = service.status
    }

    /// Whether the current app bundle includes `GanymedeMenuBar.app` and its
    /// LaunchAgent plist.
    var isAvailable: Bool {
        expectedHelperProvider()?.hasLaunchAgentPlist == true
    }

    /// Whether the menu bar LaunchAgent is currently registered (enabled or
    /// awaiting approval in System Settings › Login Items).
    var isEnabled: Bool {
        serviceStatus == .enabled || serviceStatus == .requiresApproval
    }

    /// Whether macOS requires approval in System Settings › Login Items.
    var needsApproval: Bool {
        serviceStatus == .requiresApproval
    }

    /// Caption shown under the Settings › General toggle, or `nil` when off.
    ///
    /// Note: macOS BTM returns `.notFound` on a brand-new plist before its
    /// first `register()` (#1090). When the plist is verified present in the
    /// bundle (`isAvailable == true`), `.notFound` is treated cleanly as off
    /// rather than reporting a missing bundle resource.
    var statusText: String? {
        switch serviceStatus {
        case .enabled:
            "Enabled — stays in the menu bar after you quit Ganymede"
        case .requiresApproval:
            "Needs approval in System Settings › Login Items"
        case .notFound:
            isAvailable ? nil : "Menu bar helper configuration was not found in the app bundle."
        case .notRegistered:
            nil
        @unknown default:
            nil
        }
    }

    /// Turns the menu bar LaunchAgent on or off from Settings › General.
    func setEnabled(_ enabled: Bool) {
        // Explicit user choice supersedes first-launch auto-registration so
        // turning the toggle off is always respected on future launches.
        defaults.set(true, forKey: MenuBarAgent.didAutoRegisterKey)
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
            error = nil
            notifyStatusChanged()
        } catch {
            self.error = error.localizedDescription
        }
        serviceStatus = service.status
    }

    /// Re-reads the LaunchAgent status from macOS (e.g. after **Quit Menu Bar**
    /// or returning from System Settings).
    func refresh() {
        let updated = service.status
        if updated != serviceStatus {
            serviceStatus = updated
            if updated == .enabled { error = nil }
        }
    }

    /// Opens System Settings › General › Login Items & Extensions.
    func openLoginItemsSettings() {
        service.openLoginItemsSettings()
    }

    /// Performs one-time first-launch registration and post-update helper
    /// version/path reconciliation when `Ganymede.app` launches (#1092).
    ///
    /// - Under `-UITesting`, does nothing so UI tests never touch real `launchd`.
    /// - On first launch of a build bundling `GanymedeMenuBar.app` (when
    ///   `MenuBarAgent.didAutoRegisterKey` has never been set), registers the
    ///   LaunchAgent automatically unless it is already registered. If
    ///   registration fails (e.g. an unsigned local dev build), leaves
    ///   `didAutoRegisterKey` unset so a future signed build still registers.
    /// - When already `.enabled` and any running `GanymedeMenuBar.app` has a
    ///   different canonical path or started before the embedded helper bundle
    ///   was last updated on disk (e.g. after a Sparkle update), unregisters
    ///   and re-registers the LaunchAgent so `launchd` immediately spawns the
    ///   updated helper (#1090).
    @discardableResult
    func reconcileOnLaunch() -> LaunchReconcileOutcome {
        guard !isUITesting, let expected = expectedHelperProvider(), expected.hasLaunchAgentPlist else {
            return .skipped
        }

        refresh()

        if !defaults.bool(forKey: MenuBarAgent.didAutoRegisterKey) {
            if isEnabled {
                defaults.set(true, forKey: MenuBarAgent.didAutoRegisterKey)
            } else {
                do {
                    try service.register()
                    error = nil
                    serviceStatus = service.status
                    if isEnabled {
                        defaults.set(true, forKey: MenuBarAgent.didAutoRegisterKey)
                        notifyStatusChanged()
                        return .registeredOnFirstLaunch
                    }
                } catch {
                    // Do not persist didAutoRegisterKey on failure (e.g. unsigned
                    // local build) so a later signed install still auto-registers.
                    self.error = error.localizedDescription
                    serviceStatus = service.status
                    return .registrationFailed(error.localizedDescription)
                }
            }
        }

        guard serviceStatus == .enabled else {
            return .noChange
        }

        let running = runningHelpersProvider()
        let hasMismatch = running.contains { !expected.matches($0) }
        guard hasMismatch else {
            return .noChange
        }

        do {
            try restartHelperAction()
            error = nil
            serviceStatus = service.status
            notifyStatusChanged()
            return .restartedForUpdate
        } catch {
            self.error = error.localizedDescription
            serviceStatus = service.status
            return .updateRestartFailed(error.localizedDescription)
        }
    }

    enum LaunchReconcileOutcome: Equatable, Sendable {
        case skipped
        case noChange
        case registeredOnFirstLaunch
        case registrationFailed(String)
        case restartedForUpdate
        case updateRestartFailed(String)
    }

    nonisolated static var defaultIsUITesting: Bool {
        #if DEBUG && !GANYMEDE_MENUBAR
        return UITestHarness.isActive
        #elseif DEBUG
        return ProcessInfo.processInfo.arguments.contains("-UITesting")
        #else
        return false
        #endif
    }

    /// Kernel process start timestamp for `pid` via `proc_pidinfo(PROC_PIDTBSDINFO)`.
    /// Always populated for `launchd`-spawned LaunchAgents (unlike
    /// `NSRunningApplication.launchDate`, which macOS returns as `nil` for
    /// processes not launched through Launch Services).
    nonisolated static func processStartDate(pid: Int32) -> Date? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let got = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard got == size else { return nil }
        let seconds = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
        guard seconds > 0 else { return nil }
        return Date(timeIntervalSince1970: seconds)
    }

    static func liveRunningHelpers() -> [RunningMenuBarHelper] {
        NSRunningApplication.runningApplications(withBundleIdentifier: MenuBarAgent.bundleIdentifier).map { app in
            let pid = app.processIdentifier
            return RunningMenuBarHelper(
                pid: pid,
                bundleURL: app.bundleURL,
                launchDate: processStartDate(pid: pid) ?? app.launchDate
            )
        }
    }
}
#endif
