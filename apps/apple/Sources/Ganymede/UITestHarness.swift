import CryptoKit
import Foundation
import SwiftUI
import WebKit
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

/// Isolated configuration for `-UITesting` launches (#919).
///
/// Only compiled in `DEBUG` builds; release builds return `nil` from `active`,
/// leave `UserDefaults.standard`, Keychain, `ganymede.toml`, Spotlight, Recents,
/// Sparkle, and LaunchAgents untouched.
enum UITestHarness {
    enum Appearance: String, Equatable {
        case dark
        case light

        var colorScheme: ColorScheme {
            switch self {
            case .dark: .dark
            case .light: .light
            }
        }
    }

    struct Config: Equatable {
        let root: URL
        let stateDirectory: URL
        let remoteURL: String?
        let remoteToken: String?
        let remoteName: String
        let remoteAllowDevice: Bool
        let appearance: Appearance?
        let openPath: String?
        let windowSize: CGSize?
        let keepState: Bool
        /// `--uitest-reopen-off`: starts with Settings › General's "Reopen
        /// notebooks" off (#1224).
        let reopenOff: Bool
        let includeExamples: Bool
        /// `--uitest-max-live-webviews N`: how many iPad tabs keep a live web
        /// view, so a test can put a tab to sleep with one more open (#1211).
        let maxLiveWebViews: Int?
        /// Keys for the app's commands, as the page's `app-command-keys`
        /// message would have set them (#1169): command id to Lumino keystroke.
        let userMenuKeys: [String: String]
        /// `--uitest-mute-this-device <name>`: this device's own server
        /// starts muted under that name (`KernelHost.mutes`,
        /// ganymede-ui#1222), so a test finds its Unmute buttons.
        let muteThisDevice: String?
        /// `--uitest-kernel-log <path>`: `KernelTrace` also appends its lines
        /// to this file, outside the root so it isn't in the sidebar (#1249).
        let kernelLog: URL?
        /// `--uitest-no-focused-menu-values`: the iPad scene publishes no
        /// focused page, Zen toggles or tab commands to the menus, as after a
        /// first launch (#1348, #1456), so a test runs the menu's fallbacks
        /// every time.
        var withholdsFocusedMenuValues = false
        /// `--uitest-drop-scene-tabs`: the iPad scene ignores its own saved
        /// tabs, as after the app was swiped away (#1225).
        var dropsSceneTabs = false
        /// `--uitest-late-park <seconds>`: how long after a notebook screen
        /// is dismantled the iPhone's second park of its page runs, in place
        /// of 0.6 s, so a test reopens the notebook before it (#1274).
        var latePark: TimeInterval?
        let suiteName: String

        var configDirectory: URL {
            stateDirectory.appendingPathComponent("config", isDirectory: true)
        }

        var runtimeDirectory: URL {
            stateDirectory.appendingPathComponent("runtime", isDirectory: true)
        }

        var secretsFile: URL {
            stateDirectory.appendingPathComponent("secrets.json", isDirectory: false)
        }
    }

    /// Parses `-UITesting` flags into a configuration. Returns `nil` unless
    /// `-UITesting` is present in `arguments`.
    static func parse(
        arguments: [String],
        temporaryDirectory: URL = FileManager.default.temporaryDirectory,
        processIdentifier: Int32 = ProcessInfo.processInfo.processIdentifier
    ) -> Config? {
        guard arguments.contains("-UITesting") else { return nil }

        func value(after flag: String) -> String? {
            guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count else {
                return nil
            }
            let next = arguments[index + 1]
            return next.hasPrefix("-") ? nil : next
        }

        let rootPath = value(after: "--uitest-root")
            ?? temporaryDirectory
                .appendingPathComponent("ganymede-uitest-\(processIdentifier)", isDirectory: true)
                .path
        let root = URL(fileURLWithPath: rootPath, isDirectory: true).standardizedFileURL
        let digest = shortDigest(of: root.path)

        let stateURL = value(after: "--uitest-state").map {
            URL(fileURLWithPath: $0, isDirectory: true).standardizedFileURL
        } ?? temporaryDirectory
            .appendingPathComponent("ganymede-uitest-state-\(digest)", isDirectory: true)
            .standardizedFileURL

        let appearance = value(after: "--uitest-appearance")
            .flatMap { Appearance(rawValue: $0.lowercased()) }

        let latePark = value(after: "--uitest-late-park")
            .flatMap { TimeInterval($0) }
            .flatMap { $0.isFinite && $0 > 0 ? $0 : nil }

        return Config(
            root: root,
            stateDirectory: stateURL,
            remoteURL: value(after: "--uitest-remote"),
            remoteToken: value(after: "--uitest-token"),
            remoteName: value(after: "--uitest-remote-name") ?? "Test Machine",
            remoteAllowDevice: arguments.contains("--uitest-remote-allow-device"),
            appearance: appearance,
            openPath: value(after: "--uitest-open"),
            windowSize: value(after: "--uitest-window-size").flatMap(parseSize),
            keepState: arguments.contains("--uitest-keep-state"),
            reopenOff: arguments.contains("--uitest-reopen-off"),
            includeExamples: arguments.contains("--uitest-examples"),
            maxLiveWebViews: value(after: "--uitest-max-live-webviews").flatMap(Int.init),
            // `--uitest-menu-keys '{"toggle-zen":"Accel Alt Y"}'`: the keys the
            // person would have set in Settings › Shortcuts.
            userMenuKeys: UserMenuKeys.decode(value(after: "--uitest-menu-keys").map { Data($0.utf8) }),
            muteThisDevice: value(after: "--uitest-mute-this-device"),
            kernelLog: value(after: "--uitest-kernel-log").map { URL(fileURLWithPath: $0, isDirectory: false) },
            withholdsFocusedMenuValues: arguments.contains("--uitest-no-focused-menu-values"),
            dropsSceneTabs: arguments.contains("--uitest-drop-scene-tabs"),
            latePark: latePark,
            suiteName: "com.ganymede-server.Ganymede.uitesting.\(digest)"
        )
    }

    /// Whether the iPad scene withholds its focused menu values (#1348).
    static var withholdsFocusedMenuValues: Bool { active?.withholdsFocusedMenuValues == true }

    /// Whether the iPad scene ignores its own saved tabs (#1225).
    static var dropsSceneTabs: Bool { active?.dropsSceneTabs == true }

    /// The delay of the iPhone's late park under `--uitest-late-park`
    /// (#1274); `nil` without it.
    static var latePark: TimeInterval? { active?.latePark }

    /// Writes `late-park.txt` in the test's root once the late park has run
    /// under `--uitest-late-park`: `shown` if it left the page on screen,
    /// else `hidden` (#1274). The test waits for the file, so a failed write
    /// fails it.
    static func recordLatePark(shown: Bool) {
        guard let root = active?.root else { return }
        try? Data((shown ? "shown" : "hidden").utf8).write(
            to: root.appendingPathComponent("late-park.txt", isDirectory: false), options: .atomic)
    }

    /// Under `-UITesting`, appends `line` to `menu-commands.log` in the
    /// test's root, which the simulator shares with the test: what a menu
    /// command found when it ran (#1348). A test diagnostic, so a failed
    /// write is dropped.
    static func logMenuCommand(_ line: String) {
        guard let root = active?.root else { return }
        let url = root.appendingPathComponent("menu-commands.log")
        let data = Data((line + "\n").utf8)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write(data)
            try? handle.close()
        } else {
            try? data.write(to: url)
        }
    }

    private static func shortDigest(of string: String) -> String {
        let digest = SHA256.hash(data: Data(string.utf8))
        return digest.prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private static func parseSize(_ raw: String) -> CGSize? {
        let parts = raw.lowercased().split(separator: "x")
        guard parts.count == 2,
              let width = Double(parts[0]), let height = Double(parts[1]),
              width > 0, height > 0
        else { return nil }
        return CGSize(width: width, height: height)
    }

    // MARK: Page data store (#1499)

    /// The keys, in the test's isolated defaults, of the page data store's
    /// and the kernel data store's identifiers.
    static let pageDataStoreKey = "uitest.pageDataStore"
    static let kernelDataStoreKey = "uitest.kernelDataStore"

    /// The first 4 bytes (8 hex digits, "GNYU" in ASCII) of every identifier
    /// of a test's data store. It tells those stores apart from any other
    /// the app has (the installed app's `AppKernels.kernelStore`, and
    /// whatever is added later), so the cleanup below never removes one of
    /// those.
    static let pageStoreMarker = "474E5955"

    /// A random UUID whose first 4 bytes are `pageStoreMarker`.
    static func makePageStoreIdentifier() -> UUID {
        let rest = UUID().uuidString.dropFirst(pageStoreMarker.count)
        return UUID(uuidString: pageStoreMarker + rest) ?? UUID()
    }

    /// Whether `id` was made by `makePageStoreIdentifier`.
    static func isPageStoreIdentifier(_ id: UUID) -> Bool {
        id.uuidString.hasPrefix(pageStoreMarker)
    }

    /// The identifier one of this launch's stores gets. A fresh launch
    /// (`keepState` false) always makes a new one, as the saved one went
    /// with the cleared defaults; a `--uitest-keep-state` relaunch reuses the
    /// saved one so the page keeps its storage, cookies and service worker.
    /// A saved value that isn't a marked identifier is not reused (the
    /// cleanup would never remove it). `save` says to write `id` back.
    static func pageStoreIdentifier(
        saved: String?,
        keepState: Bool,
        make: () -> UUID = makePageStoreIdentifier
    ) -> (id: UUID, save: Bool) {
        if keepState, let saved, let id = UUID(uuidString: saved), isPageStoreIdentifier(id) {
            return (id, false)
        }
        return (make(), true)
    }

    /// Decides the page store's and the kernel store's identifiers together,
    /// saves each one that is new under its own key in `defaults`, and then
    /// calls `cleanup` once with both, so the cleanup keeps both whichever
    /// store a launch asks for first (#1499).
    static func launchStoreIdentifiers(
        defaults: UserDefaults,
        keepState: Bool,
        make: () -> UUID = makePageStoreIdentifier,
        cleanup: (Set<UUID>) -> Void
    ) -> (page: UUID, kernel: UUID) {
        let page = pageStoreIdentifier(
            saved: defaults.string(forKey: pageDataStoreKey), keepState: keepState, make: make)
        let kernel = pageStoreIdentifier(
            saved: defaults.string(forKey: kernelDataStoreKey), keepState: keepState, make: make)
        if page.save { defaults.set(page.id.uuidString, forKey: pageDataStoreKey) }
        if kernel.save { defaults.set(kernel.id.uuidString, forKey: kernelDataStoreKey) }
        cleanup([page.id, kernel.id])
        return (page.id, kernel.id)
    }

    /// The test stores in `all` other than those in `keeping`: what the
    /// cleanup removes. Never the installed app's kernel store or any
    /// unmarked identifier.
    static func staleIdentifiers(all: [UUID], keeping: Set<UUID>) -> [UUID] {
        all.filter { !keeping.contains($0) && isPageStoreIdentifier($0) }
    }

    /// Removes the earlier launches' test stores: those `fetchAll` lists
    /// that `staleIdentifiers` picks. A cleanup, so a failed `remove` is
    /// skipped and the next launch tries again. WebKit only checks the
    /// stores in the calling process, so two `-UITesting` runs at once on one
    /// Mac can remove each other's store; UI Tests runs one at a time.
    static func removeStaleStores(
        keeping: Set<UUID>,
        fetchAll: () async -> [UUID],
        remove: (UUID) async throws -> Void
    ) async {
        for id in staleIdentifiers(all: await fetchAll(), keeping: keeping) {
            try? await remove(id)
        }
    }

    #if DEBUG
    private final class RuntimeState {
        let config: Config
        let defaults: UserDefaults
        let secrets: FileSecretStore
        private let lock = NSLock()
        private var consumedInitialOpen = false
        private var consumedInitialWindowSize = false

        init(config: Config) {
            self.config = config
            let defaults = UserDefaults(suiteName: config.suiteName) ?? .standard
            self.defaults = defaults
            self.secrets = FileSecretStore(fileURL: config.secretsFile)
            UITestHarness.prepare(config: config, defaults: defaults, secrets: secrets)
        }

        func peekInitialOpenPath() -> String? {
            lock.lock()
            defer { lock.unlock() }
            guard !consumedInitialOpen, let openPath = config.openPath, !openPath.isEmpty else {
                return nil
            }
            return openPath
        }

        func markInitialOpenConsumed() {
            lock.lock()
            defer { lock.unlock() }
            consumedInitialOpen = true
        }

        func takeInitialOpenPath() -> String? {
            lock.lock()
            defer { lock.unlock() }
            guard !consumedInitialOpen, let openPath = config.openPath, !openPath.isEmpty else {
                return nil
            }
            consumedInitialOpen = true
            return openPath
        }

        func takeInitialWindowSize() -> CGSize? {
            lock.lock()
            defer { lock.unlock() }
            guard !consumedInitialWindowSize, let size = config.windowSize else {
                return nil
            }
            consumedInitialWindowSize = true
            return size
        }
    }

    private static let runtime: RuntimeState? = {
        guard let config = parse(arguments: ProcessInfo.processInfo.arguments) else {
            return nil
        }
        return RuntimeState(config: config)
    }()

    static var active: Config? { runtime?.config }
    static var isActive: Bool { runtime != nil }

    /// This launch's two store identifiers, decided once, the first time
    /// either store is asked for.
    @MainActor private static var launchIdentifiers: (page: UUID, kernel: UUID)?
    @MainActor private static var cachedPageStore: WKWebsiteDataStore?
    @MainActor private static var cachedKernelStore: WKWebsiteDataStore?

    @MainActor
    private static func storeIdentifiers(_ runtime: RuntimeState) -> (page: UUID, kernel: UUID) {
        if let launchIdentifiers { return launchIdentifiers }
        // The cleanup runs on every launch, not only a fresh one: both
        // current stores are kept, so a keep-state launch removes nothing it
        // needs, and one after a crashed run still cleans up what that run
        // left.
        let ids = launchStoreIdentifiers(
            defaults: runtime.defaults,
            keepState: runtime.config.keepState,
            cleanup: { keeping in
                Task { @MainActor in
                    await removeStaleStores(
                        keeping: keeping,
                        // WebKit gives these completion handlers only (no
                        // async import of the fetch on the CI SDK).
                        fetchAll: {
                            await withCheckedContinuation { done in
                                WKWebsiteDataStore.fetchAllDataStoreIdentifiers { done.resume(returning: $0) }
                            }
                        },
                        remove: { id in
                            try await withCheckedThrowingContinuation { (done: CheckedContinuation<Void, Error>) in
                                WKWebsiteDataStore.remove(forIdentifier: id) { error in
                                    if let error { done.resume(throwing: error) } else { done.resume() }
                                }
                            }
                        })
                }
            })
        launchIdentifiers = ids
        return ids
    }

    /// The data store for a page that loads the app's own server (#1499).
    /// `.default()` outside `-UITesting`. Under it, a persistent store of the
    /// test's own, made once and shared by every page of the launch (they
    /// share the server's login cookie and storage, as they do through
    /// `.default()`), so the tests leave nothing in the installed app's
    /// website data: each fresh launch's new server port is a new origin,
    /// and its service worker caches the app again.
    @MainActor
    static func pageDataStore() -> WKWebsiteDataStore {
        guard let runtime else { return .default() }
        if let store = cachedPageStore { return store }
        let store = WKWebsiteDataStore(forIdentifier: storeIdentifiers(runtime).page)
        cachedPageStore = store
        return store
    }

    /// The kernel page's data store (#557, #1499): `AppKernels.kernelStore`
    /// outside `-UITesting`. Under it, a store of the test's own, like
    /// `pageDataStore()` but a different one, so the kernel page still has no
    /// login cookie, and the installed app's kernel store doesn't collect
    /// the kernel page's files under each launch's new port.
    @MainActor
    static func kernelDataStore() -> WKWebsiteDataStore {
        guard let runtime else { return WKWebsiteDataStore(forIdentifier: AppKernels.kernelStore) }
        if let store = cachedKernelStore { return store }
        let store = WKWebsiteDataStore(forIdentifier: storeIdentifiers(runtime).kernel)
        cachedKernelStore = store
        return store
    }
    static var defaults: UserDefaults { runtime?.defaults ?? .standard }
    static var preferredColorScheme: ColorScheme? { runtime?.config.appearance?.colorScheme }
    static var shouldSkipTabRestore: Bool {
        guard let config = active else { return false }
        return !config.keepState
    }

    static func secretStore(fallback: @autoclosure () -> any SecretStore) -> any SecretStore {
        runtime?.secrets ?? fallback()
    }

    static func fileSecretStore() -> (any SecretStore)? {
        runtime?.secrets
    }

    static func peekInitialOpenURL() -> URL? {
        guard let config = runtime?.config, let path = runtime?.peekInitialOpenPath() else {
            return nil
        }
        if path.hasPrefix("/") {
            return URL(fileURLWithPath: path, isDirectory: false).standardizedFileURL
        }
        return config.root.appendingPathComponent(path, isDirectory: false).standardizedFileURL
    }

    static func markInitialOpenConsumed() {
        runtime?.markInitialOpenConsumed()
    }

    static func takeInitialOpenURL() -> URL? {
        guard let url = peekInitialOpenURL() else { return nil }
        markInitialOpenConsumed()
        return url
    }

    static func takeInitialOpenRelativePath() -> String? {
        guard let config = runtime?.config, let path = runtime?.takeInitialOpenPath() else {
            return nil
        }
        if path.hasPrefix("/") {
            let rootPrefix = config.root.path.hasSuffix("/") ? config.root.path : config.root.path + "/"
            if path.hasPrefix(rootPrefix) {
                return String(path.dropFirst(rootPrefix.count))
            }
            return URL(fileURLWithPath: path).lastPathComponent
        }
        return path
    }

    static func takeInitialWindowSize() -> CGSize? {
        runtime?.takeInitialWindowSize()
    }

    @MainActor
    static func applyAppearance() {
        guard let appearance = active?.appearance else { return }
        #if canImport(AppKit)
        NSApp?.appearance = NSAppearance(named: appearance == .dark ? .darkAqua : .aqua)
        #elseif canImport(UIKit)
        let style: UIUserInterfaceStyle = appearance == .dark ? .dark : .light
        UIWindow.appearance().overrideUserInterfaceStyle = style
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for window in windowScene.windows {
                window.overrideUserInterfaceStyle = style
            }
        }
        #endif
    }

    #if os(macOS)
    /// Clears AppKit window and split-view persistence from the app domain so a
    /// collapsed sidebar or window frame in one `-UITesting` test cannot leak
    /// into subsequent launches.
    static func clearMacWindowState(
        standard: UserDefaults = .standard,
        domainName: String? = Bundle.main.bundleIdentifier,
        fm: FileManager = .default
    ) {
        if let domainName, domainName == Bundle.main.bundleIdentifier {
            for key in standard.dictionaryRepresentation().keys where isTransientWindowStateKey(key) {
                standard.removeObject(forKey: key)
            }
        }
        if let domainName, var domain = standard.persistentDomain(forName: domainName) {
            let staleKeys = domain.keys.filter(isTransientWindowStateKey)
            if !staleKeys.isEmpty {
                for key in staleKeys {
                    domain.removeValue(forKey: key)
                }
                standard.setPersistentDomain(domain, forName: domainName)
            }
        }
        standard.synchronize()
        if let domainName,
           domainName == Bundle.main.bundleIdentifier,
           let library = fm.urls(for: .libraryDirectory, in: .userDomainMask).first {
            let savedState = library
                .appendingPathComponent("Saved Application State")
                .appendingPathComponent("\(domainName).savedState")
            try? fm.removeItem(at: savedState)
        }
    }

    static func isTransientWindowStateKey(_ key: String) -> Bool {
        key.hasPrefix("NSSplitView")
            || key.hasPrefix("NSWindow ")
            || key.hasPrefix("NSWindow.")
            || key.hasPrefix("NSWindowAutosave")
            || key.hasPrefix("NSWindowRestorable")
            || key.hasPrefix("NSToolbar")
            || key.hasPrefix("com.apple.SwiftUI")
            || key.hasPrefix("SwiftUI.")
            || key.contains("SidebarNavigationSplitView")
            || key.contains("SidebarSplitView")
            || key.contains("workspace-AppWindow")
            || key == "NSQuitAlwaysKeepsWindows"
            || key == "ApplePersistenceIgnoreState"
    }
    #endif

    static func prepare(
        config: Config,
        defaults: UserDefaults,
        secrets: FileSecretStore,
        standard: UserDefaults = .standard,
        standardDomainName: String? = Bundle.main.bundleIdentifier
    ) {
        let fm = FileManager.default
        try? fm.createDirectory(at: config.root, withIntermediateDirectories: true)
        if !config.keepState {
            defaults.removePersistentDomain(forName: config.suiteName)
            try? fm.removeItem(at: config.stateDirectory)
            #if os(macOS)
            clearMacWindowState(standard: standard, domainName: standardDomainName, fm: fm)
            #endif
        }
        try? fm.createDirectory(
            at: config.stateDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.createDirectory(
            at: config.configDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try? fm.createDirectory(
            at: config.runtimeDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        // Skip first-launch crash reporting modal and automatic Examples copy
        // unless explicitly kept or requested.
        if defaults.object(forKey: "crashReports") == nil {
            defaults.set(false, forKey: "crashReports")
        }
        if !config.includeExamples {
            defaults.set(true, forKey: "examplesAdded")
        }
        defaults.set(false, forKey: "NSQuitAlwaysKeepsWindows")
        #if os(macOS)
        if config.reopenOff { ReopenWindows.set(false, in: defaults) }
        #endif
        // Keys for the app's commands (#1169), in the isolated defaults the
        // `UserMenuKeyStore` reads under `-UITesting`, never the real ones.
        if !config.userMenuKeys.isEmpty {
            defaults.set(UserMenuKeys.encode(config.userMenuKeys), forKey: UserMenuKeyStore.defaultsKey)
        }
        // Do not write ApplePersistenceIgnoreState or NSQuitAlwaysKeepsWindows to
        // the persistent app domain: UI tests share the app bundle ID on developer
        // Macs, so persisting them would alter window restoration for normal
        // launches. UITestCase passes both flags in the launch-argument domain instead.

        // Seed `--uitest-remote` / `--uitest-token` so connected-machine tests
        // can target a local `ganymede serve` without UI setup boilerplate.
        if let rawURL = config.remoteURL,
           let normalized = ServerEndpoint(string: rawURL, token: config.remoteToken ?? "")?.base.absoluteString {
            let store = RemoteStore(defaults: defaults, secrets: secrets)
            let existing = store.load()
            if !config.keepState || existing.remotes.isEmpty {
                let remote = Remote(
                    name: config.remoteName,
                    serverURL: normalized,
                    usesDevice: Remote.usesDeviceSetting(config.remoteAllowDevice)
                )
                try? store.save([remote], kernels: nil)
                if let token = config.remoteToken, !token.isEmpty {
                    try? store.setToken(token, for: remote.id)
                }
            }
        }
    }
    #else
    static let active: Config? = nil
    static let isActive = false
    static let defaults: UserDefaults = .standard
    static let preferredColorScheme: ColorScheme? = nil
    static let shouldSkipTabRestore = false

    @MainActor static func pageDataStore() -> WKWebsiteDataStore { .default() }
    @MainActor static func kernelDataStore() -> WKWebsiteDataStore {
        WKWebsiteDataStore(forIdentifier: AppKernels.kernelStore)
    }

    static func secretStore(fallback: @autoclosure () -> any SecretStore) -> any SecretStore {
        fallback()
    }

    static func fileSecretStore() -> (any SecretStore)? { nil }
    static func peekInitialOpenURL() -> URL? { nil }
    static func markInitialOpenConsumed() {}
    static func takeInitialOpenURL() -> URL? { nil }
    static func takeInitialOpenRelativePath() -> String? { nil }
    static func takeInitialWindowSize() -> CGSize? { nil }
    @MainActor static func applyAppearance() {}
    static let hardwareKeyboard = false
    static let phoneAppCommands = false
    static func recordAppCommands(_ json: String) {}
    #endif
}

#if DEBUG
/// JSON-backed secret store inside the `-UITesting` temp state directory so
/// UI tests never touch the login Keychain or share state across suites.
final class FileSecretStore: SecretStore, @unchecked Sendable {
    private let fileURL: URL
    private let lock = NSLock()

    init(fileURL: URL) {
        self.fileURL = fileURL
    }

    func get(_ key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return readMap()[key]
    }

    func set(_ key: String, _ value: String) throws {
        lock.lock()
        defer { lock.unlock() }
        var map = readMap()
        if value.isEmpty {
            map.removeValue(forKey: key)
        } else {
            map[key] = value
        }
        try writeMap(map)
    }

    private func readMap() -> [String: String] {
        guard let data = try? Data(contentsOf: fileURL),
              let decoded = try? JSONDecoder().decode([String: String].self, from: data)
        else { return [:] }
        return decoded
    }

    private func writeMap(_ map: [String: String]) throws {
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let data = try JSONEncoder().encode(map)
        try data.write(to: fileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}
#endif

#if DEBUG
extension UITestHarness {
    /// `--uitest-hardware-keyboard`: Settings lists Keyboard Shortcuts as if a
    /// hardware keyboard were connected, which the simulator doesn't report
    /// to `GCKeyboard` (#1350).
    static var hardwareKeyboard: Bool {
        isActive && ProcessInfo.processInfo.arguments.contains("--uitest-hardware-keyboard")
    }

    /// `--uitest-phone-app-commands` (#1350): the iPhone has no menu, so it
    /// sends the page no app commands and Settings › Shortcuts asks for none
    /// (the `phone:` flag of `IPadMenuCommands` never has to leave Keyboard
    /// Shortcuts out). This runs both, so a test can see that it does.
    static var phoneAppCommands: Bool {
        isActive && ProcessInfo.processInfo.arguments.contains("--uitest-phone-app-commands")
    }

    /// Writes the app commands the notebook's page was sent (or, on the
    /// iPhone under `--uitest-phone-app-commands`, would be) to
    /// `sent-app-commands.json` in the test's root.
    static func recordAppCommands(_ json: String) {
        guard let root = active?.root else { return }
        try? Data(json.utf8).write(
            to: root.appendingPathComponent("sent-app-commands.json", isDirectory: false), options: .atomic)
    }

    /// The page's own storage key for its shortcut overrides
    /// (`KEY` in `src/lib/shortcuts.ts`).
    static let pageShortcutsStorageKey = "ganymede-ui:shortcuts"

    /// The seeded ids whose page row isn't `app:<id>` (#1345): the iPad
    /// menu's Keyboard Shortcuts is the page's palette row.
    private static let pageRowIDs = ["menu:keyboard-shortcuts": "palette:show-shortcuts"]

    /// A document-start script that writes the seeded menu keys (command id
    /// to Lumino keystroke) into the page's shortcut overrides, as
    /// `app:<id>` rows holding one single-keystroke binding (`[["Accel Alt Y"]]`,
    /// the shape `load()` reads), merged over what is there. The page's
    /// first sync tells the app its overrides and resets the keys it has
    /// none for, so the seed must live in the page's storage (#1169). `nil`
    /// for no keys.
    static func menuKeysScriptSource(_ keys: [String: String]) -> String? {
        guard !keys.isEmpty else { return nil }
        var seeded: [String: [[String]]] = [:]
        for (id, keystroke) in keys {
            // The iPad menu's Keyboard Shortcuts is the page's palette row
            // (#1345): the page keeps its key under that row's id.
            seeded[pageRowIDs[id] ?? "app:" + id] = [[keystroke]]
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(seeded), let literal = String(data: data, encoding: .utf8) else {
            return nil
        }
        let storageKey = pageShortcutsStorageKey
        return """
        (function () {
          try {
            var seeded = \(literal);
            var current = {};
            try {
              var raw = JSON.parse(localStorage.getItem("\(storageKey)") || "{}");
              if (raw && typeof raw === "object" && !Array.isArray(raw)) { current = raw; }
            } catch (e) {}
            Object.keys(seeded).forEach(function (id) { current[id] = seeded[id]; });
            localStorage.setItem("\(storageKey)", JSON.stringify(current));
          } catch (e) {}
        })();
        """
    }

    /// The seed as a user script, under `-UITesting` with `--uitest-menu-keys`.
    @MainActor
    static func menuKeysPageScript() -> WKUserScript? {
        guard let keys = active?.userMenuKeys, let source = menuKeysScriptSource(keys) else { return nil }
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true)
    }
}
#endif

extension View {
    /// Applies isolated defaults and forced appearance when running under `-UITesting`.
    func uitestEnvironment() -> some View {
        modifier(UITestEnvironmentModifier())
    }
}

private struct UITestEnvironmentModifier: ViewModifier {
    func body(content: Content) -> some View {
        if let scheme = UITestHarness.preferredColorScheme {
            content
                .defaultAppStorage(UITestHarness.defaults)
                .preferredColorScheme(scheme)
        } else if UITestHarness.isActive {
            content.defaultAppStorage(UITestHarness.defaults)
        } else {
            content
        }
    }
}
