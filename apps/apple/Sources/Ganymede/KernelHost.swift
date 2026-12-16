import DeviceBridge
import WebKit

/// A notebook page's side of the app's kernels and `device` (ganymede-ui#99,
/// #383). The kernels themselves run in `AppKernels`, one kernel web view
/// for the app, as kernels of its server; the page reaches them through the
/// server's API like any other kernel.
///
/// What stays per page: the page's messages for the permission ledger
/// (`kernelRelay`: renames, a notebook's declared capabilities), and the
/// `device` calls of its server kernels' comm (#568): the
/// page answers that comm and posts to the bridge's `deviceRemote` handler,
/// which takes only the methods that need no permission, and only from the
/// page's main frame at the server's origin. Only main-frame messages are
/// taken, since WebKit gives subframes, the UI's sandboxed output frames
/// among them, the same message handlers.
@MainActor
final class KernelHost: NSObject {
    static let relayHandler = "kernelRelay"

    /// ganymede-device's bridge, for the page's remote calls.
    private let device: DeviceBridge
    /// The folders notebooks picked, in the store the bridge and Settings
    /// share: a rename moves them even for a notebook with no kept answer.
    private let folders: FolderGrants
    /// Shared named secrets, in the store the bridge and Settings share:
    /// a rename moves read-time keys and last-changer metadata with the ledger.
    private let secrets: SharedSecrets
    /// The kernels the page's notebooks run on: told of renames.
    private let kernels: AppKernels
    /// Optional App Group widget refresh copies store override for tests; nil
    /// uses `WidgetNotebooks.shared()`.
    private let widgetCopies: WidgetNotebooks?
    private weak var ui: WKWebView?
    private var pageURL: URL?
    /// The permission ledger's prompt (#383); the bridge holds it weakly.
    let prompter: AppLedgerPrompter
    /// What notebook paths from the UI page are under: the app server's
    /// root folder (single-root mode), so the ledger keeps each notebook by its
    /// absolute path, which stays the same across launches. Paths are used as
    /// given without one.
    var notebookRoot: URL? {
        didSet { syncShownNotebook() }
    }
    /// Active named mounts when the server runs in multi-root mode (iOS, #465).
    /// Takes precedence over `notebookRoot` when non-nil.
    var mountTable: MountTable? {
        didSet { syncShownNotebook() }
    }

    /// Updates both `notebookRoot` and `mountTable` from a `PageRoot`.
    func setPageRoot(_ pageRoot: PageRoot) {
        notebookRoot = pageRoot.url
        mountTable = pageRoot.mounts
    }
    private var attachedToDevice = false
    private var shownNotebook: String?
    /// Open-time prompts queued or showing, so a notebook opened twice
    /// asks once.
    private struct OpenAsk: Hashable {
        let notebook: String
        let capability: String
    }
    private var openAsks: Set<OpenAsk> = []

    /// `device` is the bridge the page's remote calls reach (the system's
    /// when nil); tests pass one with a fake presenter, `prompts`, a
    /// presenter for the ledger's prompts, `folders`, the grants that
    /// bridge was given, and `kernels`, the app's kernels.
    init(
        device: DeviceBridge? = nil, prompts: DialogPresenter? = nil, folders: FolderGrants? = nil,
        secrets: SharedSecrets? = nil, kernels: AppKernels? = nil, widgetCopies: WidgetNotebooks? = nil
    ) {
        // Every window's bridge keeps its answers in one store, which
        // Settings reads too (ganymede-device#86).
        let folders = folders ?? FolderGrants()
        let secrets = secrets ?? AppGroup.sharedSecrets()
        self.folders = folders
        self.secrets = secrets
        self.device = device ?? Self.systemBridge(folders: folders, secrets: secrets)
        self.kernels = kernels ?? AppKernels.shared
        self.widgetCopies = widgetCopies
        prompter = AppLedgerPrompter(presenter: prompts, ledger: self.device.ledger, secrets: secrets, host: { nil })
        super.init()
        prompter.host = { [weak self] in self?.ui }
        // Every window's bridge mutes from, and refuses by, one list
        // (ganymede-ui#1222). A test's bridge that brought its own keeps it.
        if self.device.mutes == nil {
            self.device.mutes = Self.mutes
        }
        if self.device.ledgerPrompter == nil {
            self.device.ledgerPrompter = prompter
        }
    }

    /// The remote hosts muted for this session (ganymede-ui#1222), one list
    /// for the app: every window's bridge, the notebook toolbars' Unmute and
    /// Settings › Device read it. Never saved, so a new launch has none.
    /// Under `-UITesting`, `--uitest-mute-this-device <name>` starts with
    /// this device's own server muted under that name, so a UI test can
    /// find its Unmute buttons without a remote kernel's dialog.
    static let mutes: RemoteMutes = {
        let mutes = RemoteMutes()
        if let name = UITestHarness.active?.muteThisDevice {
            mutes.mute(RemoteHost(key: Place.thisDevice.deviceMuteKey, name: name))
        }
        return mutes
    }()

    /// The host a window of `place` mutes from its dialogs
    /// (ganymede-ui#1222): kept by the place, so every window of one server
    /// shares the mute, and named as the app names the machine.
    static func remoteHost(_ place: Place, name: (String) -> String?, deviceName: String) -> RemoteHost {
        RemoteHost(key: place.deviceMuteKey, name: place.deviceMuteName(name: name, deviceName: deviceName))
    }

    /// One scheduler for every window: the first one made becomes the
    /// notification center's (weak) delegate, which shows notifications
    /// while the app is in front, so it must outlive any one window.
    private static let notifications = SystemNotificationScheduler()

    /// The Shortcuts `device.shortcuts.run` started and waits on
    /// (ganymede-device#40), one for every bridge: the Shortcuts app calls
    /// back to a `ganymede://device-callback/shortcuts/...` URL, which the
    /// app hands to `shortcuts.handle(_:)` before anything else sees it.
    static let shortcuts = ShortcutCalls(callback: URL(string: "ganymede://\(AppURL.shortcutsCallbackHost)/shortcuts")!)

    /// The bridge cells get by default: every namespace ganymede-device
    /// has, with the permissioned ones (#569, #422) turned
    /// on, host events (`device.on`), and folders the person picks
    /// (`device.folders`). Each permissioned one asks the
    /// app's ledger, then the system, on first use; one the device lacks
    /// (motion and the camera on a Mac) stays out of `hello`.
    static func systemBridge(folders: FolderGrants, secrets: SharedSecrets? = nil) -> DeviceBridge {
        // The ledger is shared with the share extension (#449).
        let bridge = DeviceBridge(ledger: PermissionLedger(store: AppGroup.ledgerStore()))
        // The notification center throws outside an app bundle, such as
        // the unit tests' runner.
        if Bundle.main.bundleURL.pathExtension == "app" {
            bridge.addNotifications(notifications)
        }
        bridge.addLocation()
        bridge.addMaps()
        bridge.addMotion()
        bridge.addPhotoSaving()
        bridge.addCameraCapture()
        bridge.addContacts()
        bridge.addReminders()
        bridge.addCalendar()
        bridge.addBluetooth()
        bridge.addFolders(folders)
        bridge.addHostEvents()
        bridge.addShortcuts(shortcuts)
        bridge.addVision()
        bridge.addSecrets(secrets ?? AppGroup.sharedSecrets())
        // Notebook widgets (#436), off until Settings › Device turns them
        // on: what a run publishes goes to the App Group, where the
        // widget reads it. The switch is read on each call (#494), so it
        // applies to notebooks already open.
        if let group = AppGroup.defaults() {
            bridge.addWidgets(
                PublishedWidgets(store: UserDefaultsWidgetStore(defaults: group, widgetKind: AppGroup.widgetKind)),
                enabled: { group.bool(forKey: AppGroup.widgetsKey) }
            )
        }
        return bridge
    }

    /// Takes `ui`'s messages for the app, answers its remote `device`
    /// calls, and lends it to the app's kernels, whose web view must be in
    /// a window to keep running.
    /// `host` is the server the page's kernels run on, which its dialogs
    /// can mute for the session (ganymede-ui#1222).
    func attach(to ui: WKWebView, host: RemoteHost? = nil) {
        self.ui = ui
        attachedToDevice = true
        ui.configuration.userContentController.add(WeakHandler(self), name: Self.relayHandler)
        device.registerRemote(in: ui.configuration.userContentController, RemoteOptions(host: host)) { [weak self, weak ui] message in
            guard let self, let ui, message.webView === ui else { return false }
            return self.fromPage(message)
        }
        kernels.lend(ui)
        syncShownNotebook()
    }

    /// Takes `ui`'s remote `device` calls for a machine's kernels (#877),
    /// and nothing else of this device's. The ledger's messages aren't
    /// taken: it keeps this device's notebooks by their absolute paths, and
    /// a machine's notebooks aren't this device's to keep. Nor is the web
    /// view lent to `AppKernels`, which a machine's window doesn't run its
    /// kernels in. Every dialog and clipboard prompt says `asker`, the
    /// machine's name, because what a call reads leaves this device.
    func attachRemote(to ui: WKWebView, asker: String?, host: RemoteHost? = nil) {
        self.ui = ui
        attachedToDevice = false
        let options = RemoteOptions(asker: asker, confirmClipboardReads: true, host: host)
        device.registerRemote(in: ui.configuration.userContentController, options) { [weak self, weak ui] message in
            guard let self, let ui, message.webView === ui else { return false }
            return self.fromPage(message)
        }
    }

    /// Attaches the device handlers a window of `place` gets (#877): this
    /// device's `kernelRelay`, the full bridge and the lend (`attach`), or
    /// a machine's `deviceRemote` alone when its remote's setting says so
    /// (`attachRemote`), and neither with that setting off. The one
    /// decision a window's place makes about them, so `WindowWiringTests`
    /// builds a page and asks this.
    /// `host` is what a mute from the window's dialogs keys and names
    /// (`KernelHost.remoteHost`, ganymede-ui#1222).
    func attach(to ui: WKWebView, place: Place, settings: PlaceSettings, asker: String?, host: RemoteHost? = nil) {
        if place.allows(.deviceLedger, settings) {
            attach(to: ui, host: host)
        } else if place.allows(.deviceRemote, settings) {
            attachRemote(to: ui, asker: asker, host: host)
        }
    }

    /// As `attach(to:place:settings:asker:host:)`, for a window: its
    /// dialogs' asker and the server they mute (ganymede-ui#1222) both
    /// come from `place`, `name` being the app's name for a machine and
    /// `deviceName` this device's. `WebViewCoordinator` calls this, so
    /// `WindowWiringTests` asks it what a window's dialogs mute.
    func attach(
        to ui: WKWebView, place: Place, settings: PlaceSettings,
        name: (String) -> String?, deviceName: String
    ) {
        attach(
            to: ui, place: place, settings: settings, asker: place.asker(name: name),
            host: Self.remoteHost(place, name: name, deviceName: deviceName))
    }

    /// As `downgrade(to:place:settings:asker:host:)`, with the asker and
    /// host from `place`, as `attach(to:place:settings:name:deviceName:)`.
    func downgrade(
        to ui: WKWebView, place: Place, settings: PlaceSettings,
        name: (String) -> String?, deviceName: String
    ) {
        downgrade(
            to: ui, place: place, settings: settings, asker: place.asker(name: name),
            host: Self.remoteHost(place, name: name, deviceName: deviceName))
    }

    /// This Mac's server is gone from this window (#883): the trust it
    /// earned goes without the page being loaded again, which would drop
    /// its unsaved edits. The ledger's relay and the full bridge go, and
    /// the window gets what a machine's window of `place` gets: the
    /// bridge's remote handler only when the remote's "use this device"
    /// setting is on (#877), answering as a machine's — every dialog names
    /// the machine, and a clipboard read asks first — and no device
    /// handler at all with it off, since what the page asks leaves this
    /// device for a server the app no longer checked. The window's other
    /// handlers (`openFile`, `state`, `document`, `agentKeys`, `settings`)
    /// are a machine's too and stay.
    func downgrade(to ui: WKWebView, place: Place, settings: PlaceSettings, asker: String?, host: RemoteHost? = nil) {
        // The page's calls that were in flight are the old bridge's.
        reset()
        if attachedToDevice {
            attachedToDevice = false
            kernels.unlend(ui)
        }
        let controller = ui.configuration.userContentController
        // Both were added in the page's content world, which is what the
        // name-only removal takes (#883).
        controller.removeScriptMessageHandler(forName: Self.relayHandler)
        // A second handler of one name in a world is an error: the remote
        // one goes before the machine's comes.
        controller.removeScriptMessageHandler(forName: DeviceBridge.remoteHandlerName)
        if place.allows(.deviceRemote, settings) {
            attachRemote(to: ui, asker: asker, host: host)
        }
    }

    /// Updates which notebook `ui` shows (`PageState.path`), so `AppKernels`
    /// can direct permission prompts to its window (#469).
    func showing(notebook path: String?) {
        shownNotebook = path
        syncShownNotebook()
    }

    /// Detaches this host when its web view leaves its window/scene.
    func detach() {
        guard attachedToDevice, let ui else { return }
        attachedToDevice = false
        kernels.unlend(ui)
    }

    private func syncShownNotebook() {
        guard attachedToDevice, let ui else { return }
        let resolved = shownNotebook.flatMap { $0.isEmpty ? nil : resolve($0) }
        kernels.showing(resolved, in: ui)
    }

    /// The UI page is `url`.
    func uiWillLoad(_ url: URL) {
        pageURL = url
        reset()
    }

    /// The UI page navigated: what it asked for server kernels has no one
    /// to answer it. The kernels are the server's and keep running.
    func reset() {
        device.dropRemote()
    }

    /// The UI page's process died: no one answers what it asked for server
    /// kernels.
    func uiPageEnded() {
        device.dropRemote()
    }

    /// The message comes from a page of ours: the main frame, at the UI
    /// page's server.
    private func fromPage(_ message: WKScriptMessage) -> Bool {
        message.frameInfo.isMainFrame
            && message.frameInfo.securityOrigin.host == pageURL?.host
            && message.frameInfo.securityOrigin.port == pageURL?.port ?? 0
    }

    fileprivate func received(_ message: WKScriptMessage) {
        guard fromPage(message), message.name == Self.relayHandler, message.webView === ui,
              let m = message.body as? [String: Any]
        else { return }
        // The page's messages for the permission ledger (#383) and widgets
        // (#494): renames, deletes, and a notebook's declared capabilities.
        switch m["op"] as? String {
        case "moved":
            if let from = m["from"] as? String, let to = m["to"] as? String {
                moved(from: from, to: to)
            }
        case "deleted":
            if let path = m["path"] as? String {
                deleted(path)
            }
        case "declared":
            if let path = m["path"] as? String, let declared = m["capabilities"] as? [String],
               let resolved = resolve(path) {
                askAtOpen(declared, notebook: resolved)
            }
        default:
            break
        }
    }

    /// A server path from the UI page as the ledger keeps it, or `nil` in
    /// multi-root mode when the path does not stay inside any active mount.
    private func resolve(_ path: String) -> String? {
        if let mountTable {
            return mountTable.resolveNotebookPath(path)
        }
        guard let notebookRoot else { return path }
        let relative = path.hasPrefix("/") ? String(path.dropFirst()) : path
        return notebookRoot.appendingPathComponent(relative).standardizedFileURL.path
    }

    /// A file or folder moved: every notebook at or under `old` follows,
    /// with its kept answers, its folders, its published widgets, its
    /// background-refresh copy, and its kernels. Refuses empty paths, `"/"`,
    /// `notebookRoot` / mount roots themselves, and paths climbing outside
    /// `notebookRoot` / active mounts so a malformed message can never rewrite
    /// every grant or widget.
    private func moved(from rawOld: String, to rawNew: String) {
        guard !rawOld.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              !rawNew.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let old = resolve(rawOld),
              let new = resolve(rawNew),
              old != new,
              Self.isMutablePath(old, notebookRoot: notebookRoot, mountTable: mountTable),
              Self.isMutablePath(new, notebookRoot: notebookRoot, mountTable: mountTable)
        else { return }
        let rename: (String) -> String? = { path in
            if path == old { return new }
            if path.hasPrefix(old + "/") { return new + path.dropFirst(old.count) }
            return nil
        }
        let paths = Set(device.ledger.grants.map(\.notebook))
            .union(folders.grants.map(\.notebook))
            .union(secrets.trackedNotebooks())
            .union(device.publishedWidgetNotebooks)
        for path in paths.sorted() {
            if let to = rename(path) { device.notebookMoved(from: path, to: to) }
        }
        WidgetCleanup.copiesMoved(from: old, to: new, copies: widgetCopies)
        kernels.moved(from: old, to: new)
    }

    /// A file or folder was deleted: drop its published widgets and any
    /// background-refresh copy (#494). Refuses empty paths, `"/"`, and
    /// `notebookRoot` / mount roots themselves (or paths climbing outside
    /// `notebookRoot` / active mounts) so a malformed message can never wipe
    /// every widget.
    private func deleted(_ rawPath: String) {
        guard !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let resolved = resolve(rawPath),
              Self.isMutablePath(resolved, notebookRoot: notebookRoot, mountTable: mountTable)
        else { return }
        device.notebookDeleted(resolved)
        WidgetCleanup.copiesDeleted(path: resolved, copies: widgetCopies)
        kernels.deleted(resolved)
    }

    static func isMutablePath(_ resolved: String, notebookRoot: URL?, mountTable: MountTable? = nil) -> Bool {
        guard !resolved.isEmpty else { return false }
        let normalized = WidgetNotebooks.normalizedDarwinPath(resolved)
        if normalized == "/" { return false }
        if let mountTable {
            return mountTable.entries.contains { entry in
                let mountNorm = WidgetNotebooks.normalizedDarwinPath(entry.url.standardizedFileURL.path)
                return normalized != mountNorm
                    && PublishedWidgets.path(normalized, isAtOrUnder: mountNorm)
            }
        }
        if let root = notebookRoot {
            let rootNorm = WidgetNotebooks.normalizedDarwinPath(root.standardizedFileURL.path)
            if normalized == rootNorm { return false }
            if rootNorm != "/", !PublishedWidgets.path(normalized, isAtOrUnder: rootNorm) {
                return false
            }
        }
        return true
    }

    /// Asks, one at a time, about each declared capability this app has
    /// and nothing has decided.
    private func askAtOpen(_ declared: [String], notebook: String) {
        for capability in device.undecided(declared, notebook: notebook) {
            // Opened again (another tab, a reload) before the person
            // answered: the prompt already up or waiting covers it.
            let key = OpenAsk(notebook: notebook, capability: capability)
            guard openAsks.insert(key).inserted else { continue }
            // The file as the person is asked about it: an answer is kept
            // only if it is still that file when they answer (#584).
            let seen = device.ledger.currentStamp(ofNotebook: notebook)
            prompter.askAtOpen(capability, notebook: notebook) { [weak self] answer in
                self?.openAsks.remove(key)
                guard let self, let answer, answer != .once,
                      // Answered meanwhile, by a call's prompt.
                      self.device.ledger.answer(notebook: notebook, capability: capability) == nil
                else { return }
                self.device.ledger.record(answer, notebook: notebook, capability: capability, unlessChangedSince: seen)
            }
        }
    }
}

/// WKUserContentController keeps its handlers alive; this keeps the host
/// from keeping itself alive through them.
@MainActor
private final class WeakHandler: NSObject, WKScriptMessageHandler {
    weak var host: KernelHost?

    init(_ host: KernelHost) {
        self.host = host
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        host?.received(message)
    }
}
