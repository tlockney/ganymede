import DeviceBridge
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// The kernels the app runs itself, as kernels of its own server
/// (ganymede#266): cdp-kernel's TypeScript kernel and Pyodide's Python kernel
/// (#292) in a hidden web view (`kernel.html`, `src/kernel-host.ts`),
/// registered with the embedded server, which starts, messages and stops them
/// like any kernel. The notebook page reaches them through the server's
/// ordinary API, so the execute endpoint, kernel lifetime and the kernel list
/// cover them too.
///
/// One kernel web view serves the whole app: kernels belong to the server,
/// not to a window, so they outlive a window's reload. Only this web view
/// registers ganymede-device's full `device` handler, so nothing a notebook
/// page renders can reach it.
///
/// Messages cross as Jupyter JSON strings. Each start gets a run number,
/// which the kernel page puts on everything it sends: a restart reuses the
/// kernel id, and a late message from the run before must not reach the
/// new one.
@MainActor
final class AppKernels: NSObject {
    static let shared = AppKernels()

    static let hostHandler = "kernelHost"

    /// The in-app TypeScript kernel's name: it runs in this app whichever
    /// server the other kernels run on (the header's "Runs on", #812).
    nonisolated static let inAppKernelName = "cdp-browser"

    /// The in-app Pyodide Python kernel's name (#292).
    nonisolated static let pyodideKernelName = "python"

    /// Every kernelspec name run inside `AppKernels`'s hidden web view, in
    /// registration order (TypeScript first so it remains the fallback default
    /// when no server kernels are installed, #292).
    nonisolated static let inAppKernelNames = [inAppKernelName, pyodideKernelName]

    /// Whether `name` is an in-app kernel served by this app's kernel web view.
    nonisolated static func isInAppKernel(_ name: String?) -> Bool {
        guard let name else { return false }
        let lowered = name.lowercased()
        return inAppKernelNames.contains(lowered)
    }

    /// The TypeScript kernelspec the app registers: cdp-kernel's browser
    /// kernel. Interrupts go over the control channel, which the server sets
    /// for every registered kernel.
    static let spec: [String: Any] = [
        "name": inAppKernelName,
        "display_name": "TypeScript (cdp-kernel, in app)",
        "language": "typescript",
        "argv": [] as [String],
        "metadata": ["capabilities": ["device": true]],
    ]

    /// The Python kernelspec the app registers: Pyodide running in the kernel
    /// web view's Web Worker (#292), on Mac as well as iPad and iPhone.
    static let pyodideSpec: [String: Any] = [
        "name": pyodideKernelName,
        "display_name": "Python (Pyodide, in app)",
        "language": "python",
        "argv": [] as [String],
        "metadata": [:] as [String: Any],
    ]

    /// All kernelspecs registered with the embedded server.
    static let specs: [[String: Any]] = [spec, pyodideSpec]

    /// Display-only TypeScript kernelspec fields sent over the background
    /// server's kernel provider socket (#941): omits `argv` and `env`.
    nonisolated static let providerSpec: [String: Any] = [
        "name": inAppKernelName,
        "display_name": "TypeScript (cdp-kernel, in app)",
        "language": "typescript",
        "metadata": ["capabilities": ["device": true]],
    ]

    /// Display-only Pyodide kernelspec fields sent over the background
    /// server's kernel provider socket (#292, #941).
    nonisolated static let pyodideProviderSpec: [String: Any] = [
        "name": pyodideKernelName,
        "display_name": "Python (Pyodide, in app)",
        "language": "python",
        "metadata": [:] as [String: Any],
    ]

    /// All display-only kernelspecs registered with a background server.
    nonisolated static let providerSpecs: [[String: Any]] = [providerSpec, pyodideProviderSpec]

    /// Static response headers for the embedded server (`static_headers`,
    /// ganymede#1015 / #292): cross-origin isolates `kernel.html` and its
    /// module Workers so Pyodide gets `SharedArrayBuffer` for in-place
    /// `KeyboardInterrupt` and synchronous DriveFS / `input()` without a
    /// service worker, while leaving `index.html` un-isolated.
    nonisolated static let staticHeaders: [String: [String: String]] = [
        "/kernel.html": [
            "Cross-Origin-Opener-Policy": "same-origin",
            "Cross-Origin-Embedder-Policy": "require-corp",
        ],
        "/assets/*": [
            "Cross-Origin-Embedder-Policy": "require-corp",
        ],
    ]

    /// Merges `AppKernels.staticHeaders` into a server config dictionary while
    /// preserving any user-configured `static_headers` entries in `ganymede.toml`.
    /// Removes case-insensitive matches for each required header name before
    /// inserting so a user's lowercase key (e.g. `cross-origin-embedder-policy`)
    /// cannot sort after uppercase keys in `ganymede-server`'s `BTreeMap` and
    /// overwrite COOP/COEP (#292).
    nonisolated static func mergeStaticHeaders(
        into config: inout [String: any Sendable]
    ) {
        var headers = (config["static_headers"] as? [String: any Sendable]) ?? [:]
        for (path, required) in staticHeaders {
            var existing = (headers[path] as? [String: any Sendable])
                ?? (headers[path] as? [String: String])
                ?? [:]
            for (name, value) in required {
                let lowered = name.lowercased()
                for key in Array(existing.keys) where key.lowercased() == lowered && key != name {
                    existing.removeValue(forKey: key)
                }
                existing[name] = value
            }
            headers[path] = existing
        }
        config["static_headers"] = headers
    }

    let webView: WKWebView
    /// ganymede-device's `device` handler, for cells.
    let device: DeviceBridge
    private let folders: FolderGrants
    private let secrets: SharedSecrets
    /// Offered share-sheet notebooks, updated alongside the ledger on rename (#476).
    private let shareNotebooks: ShareNotebooks?
    /// The permission ledger's prompt (#383); the bridge holds it weakly.
    let prompter: AppLedgerPrompter
    /// The notebook pages that can hold the kernel web view: WebKit
    /// suspends a web view in no window, so it lives in one of theirs.
    private var hosts: [WeakView] = []
    /// The server the kernel page loads from. Its token stays off the
    /// page's URL (`kernelPageURL`).
    private var serverURL: URL?
    private var loaded = false
    private var ready = false
    /// Messages for the kernel page sent before it said it was ready.
    private var pending: [[String: Any]] = []

    private struct Run {
        /// What the kernel page tags this run's messages with.
        let number: Int
        let server: any KernelSink
        /// The server's own number for this run, given on its thread, so
        /// a late message is refused there even before `.stop` reaches
        /// the main thread.
        let serverRun: Int
    }
    /// The run each running kernel is on, by kernel id.
    private var runs: [String: Run] = [:]
    private var lastRun = 0
    /// How many recent `lost` endings each kernel can trigger before
    /// `AppKernels` stops restarting it (#469).
    let maxLostRestarts: Int
    /// Window over which `lost` endings count toward `maxLostRestarts`.
    let lostRestartWindow: TimeInterval
    private let now: @MainActor () -> Date
    private var losses: [String: [Date]] = [:]
    /// Called on the main actor when `maxLostRestarts` stops a restart.
    var onLostRestartLimit: ((String) -> Void)?
    /// Also given every `KernelTrace` line, for unit tests.
    var onTrace: ((String) -> Void)?
    /// Whether newly started Pyodide kernels may install packages from the
    /// internet (#294); overridable in unit tests.
    var allowPackageInstalls: @MainActor () -> Bool = { PyodideSettings.allowPackageInstalls() }
    #if os(macOS)
    /// Offscreen host window keeping the kernel web view scheduled when all
    /// Mac notebook windows close while kernels remain running (#469).
    private var hostWindow: NSWindow?
    nonisolated(unsafe) private var runningActivity: NSObjectProtocol?
    #endif

    /// What notebook paths in `launch` are under when relative: the app
    /// server's root folder (single-root mode). The ledger keeps each notebook
    /// by absolute path.
    var notebookRoot: URL?
    /// Active named mounts when the embedded server runs in multi-root mode
    /// (iOS, #465). Takes precedence over `notebookRoot` when non-nil.
    var mountTable: MountTable?
    /// Each kernel's notebook, as an absolute path, and its `device` owner
    /// in the kernel page. The bridge needs both to know whose call is whose.
    private var notebooks: [String: String] = [:]
    private var owners: [String: Int] = [:]

    /// The kernel page's data store, apart from the notebook pages' default
    /// one (#557). Fixed, so its cache outlives a launch.
    static let kernelStore = UUID(uuidString: "6A1D3C2E-5B7F-4E81-9C0A-2F4D8B6E1A57")!

    /// `device` is the bridge cells reach (the system's when nil); tests
    /// pass one with a fake presenter, `prompts`, a presenter for the
    /// ledger's prompts, and `folders`, the grants that bridge was given.
    init(
        device: DeviceBridge? = nil,
        prompts: DialogPresenter? = nil,
        folders: FolderGrants? = nil,
        secrets: SharedSecrets? = nil,
        shareNotebooks: ShareNotebooks? = nil,
        maxLostRestarts: Int = 3,
        lostRestartWindow: TimeInterval = 300,
        now: @escaping @MainActor () -> Date = Date.init
    ) {
        self.maxLostRestarts = maxLostRestarts
        self.lostRestartWindow = lostRestartWindow
        self.now = now
        let config = WKWebViewConfiguration()
        // Not on screen, but cells must keep running at full speed.
        config.preferences.inactiveSchedulingPolicy = .none
        // Its own store, so not the notebook pages' login cookie (#557):
        // cells run on the server's origin, and with the cookie their
        // `fetch` and `WebSocket` could read any file and drive any kernel,
        // whatever the notebook's grant. `kernel.html` loads without the token
        // (`kernelPageURL`), and Pyodide's DriveFS authenticates its confined
        // `/api/contents/<folder>` requests with `Authorization: token …` and
        // `credentials: 'omit'` so WebKit never stores a login cookie in this
        // store. Persistent, so modules cells import stay in its disk cache
        // across launches and offline. `kernelStore`, except under
        // `-UITesting`, which has a store of its own (#1499).
        config.websiteDataStore = UITestHarness.kernelDataStore()
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 1, height: 1), configuration: config)
        let folders = folders ?? FolderGrants()
        let secrets = secrets ?? AppGroup.sharedSecrets()
        self.folders = folders
        self.secrets = secrets
        self.shareNotebooks = shareNotebooks ?? ShareNotebooks.shared()
        self.device = device ?? KernelHost.systemBridge(folders: folders, secrets: secrets)
        prompter = AppLedgerPrompter(presenter: prompts, ledger: self.device.ledger, secrets: secrets, host: { nil })
        super.init()
        if self.device.dialogHost == nil {
            self.device.dialogHost = { [weak self] owner in
                self?.host(forOwner: owner)
            }
        }
        prompter.host = { [weak self] in self?.frontHost() }
        prompter.hostForNotebook = { [weak self] notebook in
            self?.host(forKernel: nil, notebook: notebook) ?? self?.frontHost()
        }
        if self.device.ledgerPrompter == nil {
            self.device.ledgerPrompter = prompter
        }
        config.userContentController.add(KernelPageHandler(self), name: Self.hostHandler)
        // Here and nowhere else, so nothing a notebook page renders can
        // call it.
        self.device.register(in: config.userContentController)
        webView.navigationDelegate = self
        webView.isInspectable = true
        #if os(macOS)
        webView.alphaValue = 0
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
        #else
        webView.alpha = 0
        webView.isUserInteractionEnabled = false
        // Nothing here is for a person, and its page can be busy starting
        // or running kernels: VoiceOver and XCUITest read a web view's tree
        // from its web process, so each read of the app's tree waited on
        // this one's (#1230). `accessibilityElementsHidden` doesn't stick on
        // a `WKWebView` (it reads back false, #1227); no children does. It
        // is this view's own list, so the notebook page it is lent into
        // keeps its tree.
        webView.accessibilityElements = []
        #endif
    }

    deinit {
        #if os(macOS)
        NotificationCenter.default.removeObserver(self)
        if let activity = runningActivity {
            ProcessInfo.processInfo.endActivity(activity)
        }
        #endif
    }

    /// Registers the app's kernels with `server`, before its page loads.
    /// A server started on another port has another origin, so the kernel
    /// page loads again from it at the next start.
    func serve(_ server: ServerHost) throws {
        if let serverURL, serverURL.host != server.url.host || serverURL.port != server.url.port {
            unload()
        }
        serverURL = server.url
        for spec in Self.specs {
            try server.register(spec: spec) { [weak self] event, kernels in
                // In order: the server's calls for one kernel come in order,
                // and the main queue keeps it.
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self?.handle(event, from: kernels) }
                }
            }
        }
        if !pending.isEmpty && !loaded {
            load(server.url)
        }
    }

    /// `ui`, a notebook page, can hold the kernel web view.
    func lend(_ ui: WKWebView) {
        let existingNotebook = hosts.first(where: { $0.view === ui })?.notebook
        hosts.removeAll { $0.view == nil || $0.view === ui }
        hosts.append(WeakView(view: ui, notebook: existingNotebook))
        #if os(macOS)
        if ui.window != nil {
            if webView.window == nil || webView.window === hostWindow {
                ui.addSubview(webView)
                hostWindow?.orderOut(nil)
            }
        } else if webView.window == nil {
            ui.addSubview(webView)
        }
        #else
        if Self.iosLendShouldAttach(
            uiHasWindow: ui.window != nil,
            webViewHasWindow: webView.window != nil,
            webViewInFallbackWindow: webView.superview is UIWindow
        ) {
            ui.addSubview(webView)
        }
        #endif
    }

    /// `ui` no longer lends itself (closed, dismantled, or switched to a
    /// remote machine).
    func unlend(_ ui: WKWebView) {
        hosts.removeAll { $0.view == nil || $0.view === ui }
        if webView.superview === ui {
            webView.removeFromSuperview()
        }
        keepInWindow()
    }

    /// Records the resolved notebook path `ui` currently shows, so a kernel's
    /// `device` permission prompts target the window showing its notebook (#469).
    func showing(_ notebook: String?, in ui: WKWebView) {
        var isLent = false
        for i in hosts.indices where hosts[i].view === ui {
            hosts[i].notebook = notebook
            isLent = true
        }
        #if os(macOS)
        if isLent, ui.window != nil, webView.window == nil || webView.window === hostWindow {
            keepInWindow()
        }
        #else
        if Self.iosShowingShouldAttach(
            isLent: isLent,
            uiHasWindow: ui.window != nil,
            webViewHasWindow: webView.window != nil,
            webViewInFallbackWindow: webView.superview is UIWindow
        ) {
            ui.addSubview(webView)
        }
        #endif
    }

    /// The notebook pages the kernel web view was lent, for the tests: a
    /// machine's window lends nothing (#877).
    var lentPages: [WKWebView] { hosts.compactMap(\.view) }

    /// The last notebook page lent that is still in a live window, or any left.
    private func liveHost() -> WKWebView? {
        hosts.removeAll { $0.view == nil }
        return hosts.last { $0.view.map(isLiveHostView) ?? false }?.view
            ?? hosts.last { $0.view?.window != nil }?.view
            ?? hosts.last?.view
    }

    private func isLiveHostView(_ view: WKWebView) -> Bool {
        guard let window = view.window else { return false }
        #if os(macOS)
        return window.isVisible || window.isMiniaturized
        #else
        return true
        #endif
    }

    /// Back in a window if the one it was in closed. On macOS, falls back to
    /// an invisible offscreen `NSWindow` while kernels stay running so WebKit
    /// does not suspend the kernel web view when all notebook windows close (#469).
    #if os(macOS)
    private func keepInWindow(closing closingWindow: NSWindow? = nil) {
        hosts.removeAll { $0.view == nil }
        let openHosts = Array(hosts.compactMap(\.view).reversed().filter { view in
            guard let window = view.window, window !== closingWindow else { return false }
            return window.isVisible || window.isMiniaturized
        })
        if let host = frontmost(in: openHosts, matchTabSelection: true, windowOf: { $0.window }) {
            if webView.superview !== host { host.addSubview(webView) }
            hostWindow?.orderOut(nil)
            return
        }
        if !runs.isEmpty {
            let window = ensureHostWindow()
            if let content = window.contentView, webView.superview !== content {
                content.addSubview(webView)
            }
            window.orderBack(nil)
            return
        }
        if webView.window === closingWindow {
            webView.removeFromSuperview()
        }
        hostWindow?.orderOut(nil)
    }

    private func ensureHostWindow() -> NSWindow {
        if let hostWindow { return hostWindow }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1, height: 1),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.isExcludedFromWindowsMenu = true
        window.isRestorable = false
        window.canHide = false
        window.hidesOnDeactivate = false
        window.ignoresMouseEvents = true
        window.hasShadow = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.alphaValue = 0
        window.tabbingMode = .disallowed
        window.collectionBehavior = [.stationary, .ignoresCycle, .canJoinAllSpaces]
        hostWindow = window
        return window
    }

    @objc private func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              webView.window === window || hosts.contains(where: { $0.view?.window === window })
        else { return }
        keepInWindow(closing: window)
    }

    private func updateActivity() {
        if runs.isEmpty {
            if let activity = runningActivity {
                ProcessInfo.processInfo.endActivity(activity)
                runningActivity = nil
            }
            if hostWindow?.isVisible == true {
                keepInWindow()
            }
        } else if runningActivity == nil {
            runningActivity = ProcessInfo.processInfo.beginActivity(
                options: .userInitiatedAllowingIdleSystemSleep,
                reason: "Running in-app kernels"
            )
        }
    }
    #else
    /// Returns the active foreground `UIWindow` when hosting an in-app kernel
    /// without a windowed lent `WKWebView`; overridable in unit tests (#1002).
    var foregroundWindowProvider: @MainActor () -> UIWindow? = AppKernels.defaultForegroundWindow

    func keepInWindow() {
        guard webView.window == nil else { return }
        hosts.removeAll { $0.view == nil }
        let windowedHosts = Array(hosts.compactMap(\.view).reversed().filter { $0.window != nil })
        let windowedHost = frontmost(in: windowedHosts, matchTabSelection: true, windowOf: { $0.window })
        let window = foregroundWindowProvider()
        let windowlessHost = hosts.last?.view
        switch Self.iosKeepInWindowChoice(
            hasWindowedHost: windowedHost != nil,
            hasForegroundWindow: window != nil,
            hasWindowlessHost: windowlessHost != nil
        ) {
        case .windowedHost:
            if let windowedHost, windowedHost !== webView.superview {
                windowedHost.addSubview(webView)
            }
        case .foregroundWindow:
            if let window, window !== webView.superview {
                window.addSubview(webView)
            }
        case .windowlessHost:
            if let windowlessHost, windowlessHost !== webView.superview {
                windowlessHost.addSubview(webView)
            }
        case .none:
            break
        }
    }

    private static func defaultForegroundWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .filter { $0.activationState == .foregroundActive || $0.activationState == .foregroundInactive }
        return scenes.flatMap(\.windows).first(where: \.isKeyWindow)
            ?? scenes.flatMap(\.windows).first(where: { !$0.isHidden })
            ?? scenes.flatMap(\.windows).first
    }

    private func updateActivity() {}
    #endif

    /// Decision helper for iOS `lend(_:)` so unit tests on both platforms can
    /// verify `webView` is never reparented out of a live `UIWindow` into a
    /// windowless `WKWebView` (#1002).
    nonisolated static func iosLendShouldAttach(
        uiHasWindow: Bool,
        webViewHasWindow: Bool,
        webViewInFallbackWindow: Bool
    ) -> Bool {
        if uiHasWindow {
            return !webViewHasWindow || webViewInFallbackWindow
        }
        return !webViewHasWindow
    }

    /// Decision helper for iOS `showing(_:in:)` so unit tests on both platforms
    /// verify an unlent `WKWebView` never receives `webView` (#1033).
    nonisolated static func iosShowingShouldAttach(
        isLent: Bool,
        uiHasWindow: Bool,
        webViewHasWindow: Bool,
        webViewInFallbackWindow: Bool
    ) -> Bool {
        isLent && uiHasWindow && (!webViewHasWindow || webViewInFallbackWindow)
    }

    /// Which container iOS `keepInWindow()` attaches `webView` to (#1002):
    /// prefer a lent `WKWebView` that is already in a `UIWindow`, then a live
    /// foreground `UIWindow`, and only fall back to a windowless host if no
    /// foreground window exists.
    enum IOSKeepInWindowChoice: Equatable {
        case windowedHost
        case foregroundWindow
        case windowlessHost
        case none
    }

    nonisolated static func iosKeepInWindowChoice(
        hasWindowedHost: Bool,
        hasForegroundWindow: Bool,
        hasWindowlessHost: Bool
    ) -> IOSKeepInWindowChoice {
        if hasWindowedHost { return .windowedHost }
        if hasForegroundWindow { return .foregroundWindow }
        if hasWindowlessHost { return .windowlessHost }
        return .none
    }

    /// Resolves the UI web view whose window runs the kernel for `owner`, or
    /// `nil` when no matching notebook page is open (so dialogs fall back to
    /// the active window rather than whichever tab houses `webView`).
    private func host(forOwner owner: Int) -> WKWebView? {
        let kernel = owners.first { $0.value == owner }?.key
        let notebook = kernel.flatMap { notebooks[$0] } ?? device.ledger.notebook(for: owner)
        return host(forKernel: kernel, notebook: notebook)
    }

    /// Finds an open notebook page matching `kernel` or resolved `notebook`.
    private func host(forKernel kernel: String?, notebook: String?) -> WKWebView? {
        hosts.removeAll { $0.view == nil }
        let open = PageModel.attachedPages.allObjects.filter { page in
            guard let view = page.webView, isLiveHostView(view) else { return false }
            return hosts.isEmpty || hosts.contains { $0.view === view }
        }
        if let kernel {
            let byKernel = open.filter { $0.state.kernelID == kernel }
            if let match = preferredPage(in: byKernel)?.webView { return match }
        }
        if let notebook, let resolved = resolve(notebook) {
            let byPath = open.filter { $0.state.path.flatMap(resolve) == resolved }
            if let match = preferredPage(in: byPath)?.webView { return match }
            let byLent = hosts.compactMap { entry -> WKWebView? in
                guard let view = entry.view, entry.notebook == resolved, isLiveHostView(view) else { return nil }
                return view
            }
            if let match = frontmost(in: byLent, matchTabSelection: false, windowOf: { $0.window }) {
                return match
            }
        }
        return nil
    }

    /// Picks the frontmost matching page when multiple windows or tabs show it.
    private func preferredPage(in matches: [PageModel]) -> PageModel? {
        guard matches.count > 1 else { return matches.first }
        return frontmost(in: matches, matchTabSelection: false) { $0.webView?.window }
    }

    /// The lent notebook page in the frontmost visible window, or `liveHost()`.
    private func frontHost() -> WKWebView? {
        hosts.removeAll { $0.view == nil }
        let lent = Array(hosts.compactMap(\.view).reversed().filter { isLiveHostView($0) })
        return frontmost(in: lent, matchTabSelection: true) { $0.window } ?? liveHost()
    }

    #if os(macOS)
    private func frontmost<Item>(in items: [Item], matchTabSelection: Bool, windowOf: (Item) -> NSWindow?) -> Item? {
        if let key = NSApp?.keyWindow, let match = items.first(where: { windowOf($0) === key }) {
            return match
        }
        if let main = NSApp?.mainWindow, let match = items.first(where: { windowOf($0) === main }) {
            return match
        }
        for window in NSApp?.orderedWindows ?? [] {
            if matchTabSelection, let selected = window.tabGroup?.selectedWindow,
               let match = items.first(where: { windowOf($0) === selected }) {
                return match
            }
            if let match = items.first(where: { windowOf($0) === window }) { return match }
        }
        return items.first
    }
    #else
    private func frontmost<Item>(in items: [Item], matchTabSelection: Bool, windowOf: (Item) -> UIWindow?) -> Item? {
        if let match = items.first(where: { windowOf($0)?.isKeyWindow == true }) {
            return match
        }
        return items.first
    }
    #endif

    private func recentLosses(for kernel: String, at date: Date) -> [Date] {
        let cutoff = date.addingTimeInterval(-lostRestartWindow)
        let kept = (losses[kernel] ?? []).filter { $0 >= cutoff }
        if kept.isEmpty {
            losses.removeValue(forKey: kernel)
        } else {
            losses[kernel] = kept
        }
        return kept
    }

    func handle(_ event: KernelEvent, from server: any KernelSink, notebookRoot root: URL? = nil) {
        switch event {
        case .start(let kernel, let serverRun, let launch):
            if maxLostRestarts >= 0, recentLosses(for: kernel, at: now()).count > maxLostRestarts {
                let what = KernelTrace.describe(op: "start", kernel: kernel, run: nil, channel: nil, json: nil)
                tracePage("restart limit, refused: \(what)")
                server.ended(kernel, run: serverRun, reason: "lost")
                onLostRestartLimit?(kernel)
                return
            }
            lastRun += 1
            runs[kernel] = Run(number: lastRun, server: server, serverRun: serverRun)
            updateActivity()
            notebooks[kernel] = Self.notebook(in: launch).flatMap { path in
                if let root {
                    return Self.resolve(path, under: root)
                }
                return self.resolve(path)
            }
            tellBridge(kernel)
            let name = Self.kernelspecName(in: launch)
            var start: [String: Any] = [
                "kernel": kernel,
                "op": "start",
                "run": lastRun,
                "name": name,
            ]
            start["params"] = Self.params(in: launch)
            if name == Self.pyodideKernelName {
                start["allowPackageInstalls"] = allowPackageInstalls()
                let location = Self.contentsLocation(
                    in: launch,
                    mountTable: mountTable,
                    contentsRoot: notebookRoot,
                    launchRoot: root
                )
                start["location"] = location
                // Only pass the embedded server's contents settings (and token)
                // when the notebook resolves to a non-empty folder so DriveFS
                // never mounts macOS's `/` root or iOS's unmounted root (#292, #557).
                if !location.isEmpty, let serverURL, let contents = Self.contentsSettings(for: serverURL) {
                    start["contents"] = contents
                }
            }
            toPage(start)
        case .send(let kernel, let channel, let message):
            let send: [String: Any] = ["kernel": kernel, "op": "send", "channel": channel, "json": message]
            guard runs[kernel]?.server === server else {
                if let what = traced(send, owned: false) { trace("dropped", what) }
                return
            }
            toPage(send)
        case .stop(let kernel):
            guard runs[kernel]?.server === server else { return }
            losses[kernel] = nil
            runs[kernel] = nil
            notebooks[kernel] = nil
            owners[kernel] = nil
            updateActivity()
            toPage(["kernel": kernel, "op": "stop"])
        }
    }

    /// Stops every running kernel owned by `server` (such as a disconnected
    /// background server's provider socket, #941) without affecting kernels
    /// belonging to any other server.
    func detach(_ server: any KernelSink) {
        let owned = runs.compactMap { $0.value.server === server ? $0.key : nil }
        for kernel in owned.sorted() {
            losses[kernel] = nil
            runs[kernel] = nil
            notebooks[kernel] = nil
            owners[kernel] = nil
            toPage(["kernel": kernel, "op": "stop"])
        }
        updateActivity()
    }

    /// `kernelspec` in a start's launch JSON (ganymede-ffi#266), falling back
    /// to `inAppKernelName` when omitted.
    nonisolated static func kernelspecName(in launch: String) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: Data(launch.utf8)) as? [String: Any],
              let name = object["kernelspec"] as? String, !name.isEmpty
        else { return inAppKernelName }
        return name.lowercased()
    }

    /// `cwd` in a start's launch JSON, when present and non-empty.
    nonisolated static func cwd(in launch: String) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(launch.utf8)) as? [String: Any],
              let path = object["cwd"] as? String, !path.isEmpty
        else { return nil }
        return path
    }

    /// Computes the folder path relative to the embedded server's contents API
    /// root for Pyodide's DriveFS working directory (#292):
    /// - In multi-root mode (iOS, #465), maps the notebook's OS folder through
    ///   `mountTable.virtualPath(for:)` (e.g. `"Ganymede/trips"` or `"Picked"`).
    /// - In single-root mode (macOS), strips `contentsRoot` (the embedded
    ///   server's root, `"/"` on Mac) after canonicalization so symlinks like
    ///   `/var` → `/private/var` still resolve cleanly.
    nonisolated static func contentsLocation(
        in launch: String,
        mountTable: MountTable?,
        contentsRoot: URL?,
        launchRoot: URL? = nil
    ) -> String {
        var folder: String?
        if let dir = cwd(in: launch) {
            folder = dir
        } else if let nb = notebook(in: launch) {
            let parent = (nb as NSString).deletingLastPathComponent
            if parent != "." && !parent.isEmpty {
                folder = parent
            } else if let base = launchRoot ?? (mountTable == nil ? contentsRoot : nil) {
                folder = base.standardizedFileURL.path
            }
        } else if let base = launchRoot {
            folder = base.standardizedFileURL.path
        }
        guard var target = folder, !target.isEmpty else { return "" }
        if !target.hasPrefix("/"), let base = launchRoot ?? (mountTable == nil ? contentsRoot : nil) {
            let resolvedBase = AppURL.resolvedURL(base).path
            let candidate = base.appendingPathComponent(target, isDirectory: true).standardizedFileURL
            guard AppURL.contains(base: resolvedBase, AppURL.resolvedURL(candidate).path) else {
                return ""
            }
            target = candidate.path
        }
        if let mountTable {
            if target.hasPrefix("/") {
                return mountTable.virtualPath(for: URL(fileURLWithPath: target, isDirectory: true)) ?? ""
            }
            let trimmed = target.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard let resolved = mountTable.fileURL(for: trimmed) else { return "" }
            return mountTable.virtualPath(for: resolved) ?? ""
        }
        guard let contentsRoot else {
            return target.hasPrefix("/") ? "" : target.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        guard target.hasPrefix("/") else {
            return target.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        }
        let targetURL = URL(fileURLWithPath: target, isDirectory: true)
        let candidates = [
            (canonicalPath(targetURL), canonicalPath(contentsRoot)),
            (targetURL.standardizedFileURL.path, contentsRoot.standardizedFileURL.path),
        ]
        for (path, rootPath) in candidates {
            if rootPath == "/" {
                return path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            }
            if path == rootPath {
                return ""
            }
            let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
            if path.hasPrefix(prefix) {
                return String(path.dropFirst(prefix.count))
            }
        }
        return ""
    }

    /// In-process server `baseUrl` and `token` given to Pyodide's `ContentsManager`
    /// (#292). Sent inside the `start` payload only for `python` kernels; the
    /// kernel page authenticates via `Authorization: token …` with
    /// `credentials: 'omit'` so no login cookie is ever stored (#557).
    nonisolated static func contentsSettings(for server: URL) -> [String: String]? {
        guard var parts = URLComponents(url: server, resolvingAgainstBaseURL: false) else {
            return nil
        }
        let token = parts.queryItems?.first(where: { $0.name == "token" })?.value
        parts.path = "/"
        parts.query = nil
        parts.fragment = nil
        guard let baseUrl = parts.url?.absoluteString else { return nil }
        var result = ["baseUrl": baseUrl]
        if let token, !token.isEmpty {
            result["token"] = token
        }
        return result
    }

    /// `env.JPY_SESSION_NAME` in a start's launch JSON: the notebook's path.
    nonisolated static func notebook(in launch: String) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(launch.utf8)) as? [String: Any],
              let env = object["env"] as? [String: Any],
              let path = env["JPY_SESSION_NAME"] as? String, !path.isEmpty
        else { return nil }
        return path
    }

    /// `env.GANYMEDE_PARAMS` in a start's launch JSON: the run's
    /// parameters, as a JSON object's text, for `jupyter.params`
    /// (ganymede#652). The server sets it for every run it starts with
    /// parameters; nil when absent or empty.
    nonisolated static func params(in launch: String) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: Data(launch.utf8)) as? [String: Any],
              let env = object["env"] as? [String: Any],
              let params = env["GANYMEDE_PARAMS"] as? String, !params.isEmpty
        else { return nil }
        return params
    }

    private func toPage(_ message: [String: Any]) {
        keepInWindow()
        if !loaded, let url = serverURL {
            load(url)
        }
        if ready {
            deliver(message)
        } else {
            pending.append(message)
            if let what = traced(message) { trace("queued", what + windowNote) }
        }
    }

    private func load(_ server: URL) {
        loaded = true
        tracePage("page load started")
        webView.load(Self.kernelPageRequest(server))
    }

    private func deliver(_ message: [String: Any]) {
        let what = traced(message)
        if let what { trace("sent", what + windowNote) }
        // Not awaited, so queued messages keep their order. The result only
        // says in the trace whether the page had its host.
        webView.callAsyncJavaScript(
            "if (!window.ganymedeKernelHost) return false; window.ganymedeKernelHost.deliver(m); return true",
            arguments: ["m": message], in: nil, in: .page
        ) { [weak self] result in
            guard let what else { return }
            let outcome: String
            switch result {
            case .success(let value):
                outcome = value as? Bool == true ? "page took it" : "no kernel host in the page"
            case .failure(let error):
                let error = error as NSError
                outcome = "failed: \(error.domain) \(error.code)"
            }
            self?.trace(outcome, what)
        }
    }

    /// A message to the page as its trace lines name it; nil when no one
    /// would see them. One that isn't from the kernel's server (`owned`)
    /// names no run, as the current one isn't its.
    private func traced(_ message: [String: Any], owned: Bool = true) -> String? {
        guard KernelTrace.wantsMessages(hook: onTrace) else { return nil }
        let kernel = message["kernel"] as? String ?? ""
        return KernelTrace.describe(
            op: message["op"] as? String ?? "",
            kernel: kernel,
            run: message["run"] as? Int ?? (owned ? runs[kernel]?.number : nil),
            channel: message["channel"] as? String,
            json: KernelTrace.wantsType(hook: onTrace) ? message["json"] as? String : nil)
    }

    /// The same for a message from the page.
    private func traced(received body: [String: Any]) -> String? {
        guard KernelTrace.wantsMessages(hook: onTrace) else { return nil }
        return KernelTrace.describe(
            op: body["op"] as? String ?? "",
            kernel: body["kernel"] as? String ?? "",
            run: body["run"] as? Int,
            channel: body["channel"] as? String,
            json: KernelTrace.wantsType(hook: onTrace) ? body["json"] as? String : nil)
    }

    private func trace(_ step: String, _ what: String) {
        KernelTrace.message("\(step): \(what)", hook: onTrace)
    }

    private func tracePage(_ line: String) {
        KernelTrace.page(line, hook: onTrace)
    }

    /// WebKit suspends a web view in no window.
    private var windowNote: String {
        webView.window == nil ? ", web view in no window" : ""
    }

    /// kernel.html on the server, with no query. Loading without the token is
    /// what keeps the server from setting the login cookie in the kernel web
    /// view's data store (#557); Pyodide's DriveFS later sends its confined
    /// `/api/contents/<folder>` requests with `Authorization: token …` and
    /// `credentials: 'omit'` so no cookie is ever stored.
    nonisolated static func kernelPageURL(_ server: URL) -> URL {
        guard var parts = URLComponents(url: server, resolvingAgainstBaseURL: false) else { return server }
        parts.path = "/kernel.html"
        parts.query = nil
        parts.fragment = nil
        return parts.url ?? server
    }

    /// The request that loads the kernel page: it is always fetched from
    /// the server, never the cache (#647). The server's `ServeDir` sends `Last-Modified` but
    /// no `Cache-Control`, so WebKit may serve a cached `kernel.html` on
    /// heuristic freshness, and the app reuses its port, so after an update
    /// the first launch could run the old release's page against the new
    /// Swift. The page's hashed `/assets/*` are not requested this way and
    /// stay cached.
    nonisolated static func kernelPageRequest(_ server: URL) -> URLRequest {
        URLRequest(url: kernelPageURL(server), cachePolicy: .reloadIgnoringLocalCacheData)
    }

    fileprivate func received(_ message: WKScriptMessage) {
        guard message.webView === webView, message.frameInfo.isMainFrame,
              let serverURL,
              message.frameInfo.securityOrigin.host == serverURL.host,
              message.frameInfo.securityOrigin.port == serverURL.port ?? 0,
              let body = message.body as? [String: Any]
        else { return }
        switch body["op"] as? String {
        case "ready":
            ready = true
            tracePage("page ready, \(pending.count) queued")
            for message in pending { deliver(message) }
            pending = []
        case "owner":
            if let kernel = body["kernel"] as? String, let owner = body["owner"] as? Int {
                owners[kernel] = owner
                tellBridge(kernel)
            }
        case "message":
            guard let kernel = body["kernel"] as? String, let run = current(kernel, body),
                  let channel = body["channel"] as? String, let json = body["json"] as? String
            else { return }
            let what = traced(received: body)
            let taken = run.server.deliver(kernel, run: run.serverRun, channel: channel, message: json)
            // A background server's `true` means only that the message is
            // queued for its socket.
            if let what { trace(taken ? "answered" : "server refused", what) }
        case "closed":
            // Ended without the server asking (cdp-kernel ends a kernel
            // only on a shutdown_request, so not today): a crash, which
            // counts toward the restart limit.
            guard let kernel = body["kernel"] as? String, let run = current(kernel, body) else { return }
            // Not `traced`, which is nil when only the unified log listens.
            let what = KernelTrace.describe(op: "closed", kernel: kernel, run: run.number, channel: nil, json: nil)
            tracePage("kernel closed: \(what)")
            runs[kernel] = nil
            owners[kernel] = nil
            updateActivity()
            run.server.ended(kernel, run: run.serverRun, reason: "exited")
        default:
            break
        }
    }

    /// The run `body` names, if it is still kernel `kernel`'s.
    private func current(_ kernel: String, _ body: [String: Any]) -> Run? {
        guard let run = runs[kernel], body["run"] as? Int == run.number else {
            if let what = traced(received: body) { trace("dropped", what) }
            return nil
        }
        return run
    }

    /// The kernel page's process died, and every kernel in it: iOS ends it
    /// under memory pressure, more so with a Pyodide heap, and a suspended
    /// app's soon after (#293). The server restarts each without counting
    /// a crash (`reason` other than `lost` counts one); `AppKernels` also
    /// bounds repeated `lost` restarts (#469).
    func kernelPageEnded(reason: String = "lost") {
        device.dropPage()
        let lost = runs
        tracePage("page ended: \(reason), \(lost.count) runs lost")
        runs = [:]
        owners = [:]
        loaded = false
        ready = false
        pending = []
        let timestamp = now()
        for (kernel, run) in lost.sorted(by: { $0.key < $1.key }) {
            if reason == "lost" {
                var history = recentLosses(for: kernel, at: timestamp)
                history.append(timestamp)
                losses[kernel] = history
            }
            run.server.ended(kernel, run: run.serverRun, reason: reason)
        }
        updateActivity()
    }

    /// The kernel page goes, with any kernels left in it (none once their
    /// server stopped them).
    private func unload() {
        guard loaded else { return }
        loaded = false
        ready = false
        pending = []
        tracePage("page unloaded")
        webView.load(URLRequest(url: URL(string: "about:blank")!))
    }

    /// A file or folder moved: every notebook at or under `old` follows,
    /// in the bridge and in what each kernel runs.
    func moved(from old: String, to new: String) {
        guard old != new else { return }
        let rename: (String) -> String? = { path in
            if path == old { return new }
            if path.hasPrefix(old + "/") { return new + path.dropFirst(old.count) }
            return nil
        }
        let paths = Set(device.ledger.grants.map(\.notebook))
            .union(folders.grants.map(\.notebook))
            .union(secrets.trackedNotebooks())
            .union(device.publishedWidgetNotebooks)
            .union(notebooks.values)
        for path in paths.sorted() {
            if let to = rename(path) { device.notebookMoved(from: path, to: to) }
        }
        notebooks = notebooks.mapValues { rename($0) ?? $0 }
        for i in hosts.indices {
            if let path = hosts[i].notebook, let to = rename(path) {
                hosts[i].notebook = to
            }
        }
        _ = try? shareNotebooks?.move(from: old, to: new)
    }

    /// A file or folder was deleted: drop any published widget entries held
    /// by the kernel bridge (#494).
    func deleted(_ path: String) {
        device.notebookDeleted(path)
    }

    /// A notebook path from the server as the ledger keeps it, or `nil` in
    /// multi-root mode when the path does not lie inside any active mount.
    private func resolve(_ path: String) -> String? {
        if let mountTable {
            return mountTable.resolveNotebookPath(path)
        }
        return Self.resolve(path, under: notebookRoot)
    }

    /// `path` under `root` as the ledger keeps it: joined to `root` when
    /// relative, and moved back onto `root` when it is under `root`'s
    /// canonical path. The server canonicalizes its root, and on iOS the
    /// Documents folder's `/var` is a link to `/private/var`, while the
    /// page's renames and declarations are joined to `root` as given.
    nonisolated static func resolve(_ path: String, under root: URL?) -> String {
        guard let root else { return path }
        guard path.hasPrefix("/") else {
            return root.appendingPathComponent(path).standardizedFileURL.path
        }
        let given = root.standardizedFileURL.path
        let canonical = canonicalPath(root)
        guard canonical != given else { return path }
        if path == canonical { return given }
        if path.hasPrefix(canonical + "/") { return given + path.dropFirst(canonical.count) }
        return path
    }

    /// `url`'s path with every link resolved, as the server's root is.
    /// Not `resolvingSymlinksInPath`, which drops a leading `/private`.
    nonisolated static func canonicalPath(_ url: URL) -> String {
        FileStamp.canonical(url)
    }

    /// Once a kernel's notebook and owner are both known, the bridge
    /// learns which notebook its calls come from.
    private func tellBridge(_ kernel: String) {
        guard let owner = owners[kernel] else { return }
        device.setNotebook(notebooks[kernel], for: owner)
    }
}

extension AppKernels: WKNavigationDelegate {
    /// The kernel page is going away (a reload, another server): its
    /// device calls can no longer be answered, and the new page's call ids
    /// start over.
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        device.dropPage()
        owners = [:]
    }

    /// Again at commit: the old page ran until now, and a call it made
    /// after the navigation started would otherwise outlive it.
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        tracePage("navigation committed")
        device.dropPage()
        owners = [:]
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        kernelPageEnded()
    }

    /// The kernel page didn't load (the server stopped answering, say):
    /// its kernels can't start, which the server counts as failed starts,
    /// so the next start loads the page again and the restart limit ends
    /// a server that never serves it. One navigation replacing another
    /// (`unload`) is not a failure.
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        loadFailed(error)
    }

    private func loadFailed(_ error: Error) {
        let error = error as NSError
        guard loaded, !ready, !(error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled) else { return }
        tracePage("load failed: \(error.domain) \(error.code)")
        kernelPageEnded(reason: "failed")
    }
}

private struct WeakView {
    weak var view: WKWebView?
    var notebook: String?
}

/// WKUserContentController keeps its handlers alive; this keeps the
/// kernels from keeping themselves alive through them.
@MainActor
private final class KernelPageHandler: NSObject, WKScriptMessageHandler {
    weak var kernels: AppKernels?

    init(_ kernels: AppKernels) {
        self.kernels = kernels
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        kernels?.received(message)
    }
}
