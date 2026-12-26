import Foundation
import Observation
import WebKit
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// What a window's page shows, and the commands it runs: the native
/// toolbar and menus read `state` and call `run` (#205).
@MainActor
@Observable
final class PageModel {
    /// Every page model currently attached to a `WKWebView`.
    static let attachedPages = NSHashTable<PageModel>.weakObjects()
    #if os(iOS)
    /// Active scenes' page models, checked before restarting the local kernel
    /// server (#808).
    static var openPages: [PageModel] { attachedPages.allObjects }

    /// The page shown in the key window, for a menu command whose scene's
    /// focused `pageModel` hasn't reached the menus: after a first launch
    /// that can stay nil until focus moves (#1345).
    static var keyWindowPage: PageModel? {
        openPages.first { page in
            guard let web = page.webView, let window = web.window else { return false }
            return window.isKeyWindow && !web.isHidden
        }
    }
    #endif

    /// The place of the window this page is in, kept by its web view's
    /// coordinator: where a journal notification's tap finds the window
    /// to open a machine's notebook in (#1391).
    @ObservationIgnored var place: Place?
    /// Told when the page's room says its machine's server stopped or is back
    /// (#1464); tests replace it.
    @ObservationIgnored var reachability: PlaceReachability = .shared
    /// The last non-nil `serverStopped` the page reported (#1464), kept apart
    /// from `state` so a reloaded page's first state, which carries none,
    /// changes nothing. `forgetPage` clears it.
    @ObservationIgnored private var reportedStopped: Bool?
    private(set) var state = PageState()
    /// Built-in agent inspector snapshots posted to the dedicated `agent` handler (#123, #249).
    let agent = AgentInspectorModel()
    @ObservationIgnored weak var webView: WKWebView? {
        didSet {
            if webView != nil { Self.attachedPages.add(self) }
            #if os(iOS)
            // Made after the tab's selection was set (while the server
            // starts, say), it starts with the tab's (#1347).
            (webView as? PageWebView)?.isSelectedTab = tabSelected
            #endif
            applyFormBar()
            watchWindowActivity()
            flush()
        }
    }

    /// Whether this page's tab is the window's selected one. The tab hosts
    /// keep an unselected tab's web view in the window and only hide it
    /// (`.opacity(0)`), so its window being key says nothing about the
    /// person seeing it: they set this as the selection changes (#1391). A
    /// page that is in no tab host is always selected.
    @ObservationIgnored var tabSelected = true {
        didSet {
            if tabSelected != oldValue { sendWindowActivity() }
            #if os(iOS)
            // The keyboard goes with the selected tab (#1217, #1347).
            (webView as? PageWebView)?.isSelectedTab = tabSelected
            #endif
        }
    }

    /// Whether the page is the one the person is looking at: its tab is the
    /// selected one, and its scene is in front on iOS, or the app is active
    /// and the window key on the Mac. A web view's `document.hasFocus()`
    /// follows its first responder instead, so the page is told this one
    /// (`window-active`, #1391).
    var windowIsActive: Bool {
        guard tabSelected else { return false }
        if let windowActivityProbe { return windowActivityProbe() }
        guard let window = webView?.window else { return false }
        #if os(macOS)
        return NSApp.isActive && window.isKeyWindow
        #else
        return window.windowScene?.activationState == .foregroundActive
        #endif
    }

    /// Replaces the window's own activity (not the tab's) in `windowIsActive`;
    /// tests set it, as a test host has no key window to rely on.
    @ObservationIgnored var windowActivityProbe: (@MainActor () -> Bool)?
    /// Runs a command script on the page; nil uses the web view. Tests
    /// replace it to see what is sent.
    @ObservationIgnored var scriptRunner: (@MainActor (String) -> Void)?

    /// The observers that tell the page when its window's activity changes,
    /// and, on the iPhone, when the on-screen keyboard comes and goes.
    @ObservationIgnored private var activityObservers: [NSObjectProtocol] = []

    /// Whether this page follows the on-screen keyboard: the iPhone's, which
    /// hides its bars under it (ganymede#1241). Tests set it.
    #if os(iOS)
    @ObservationIgnored var followsOnScreenKeyboard = UIDevice.current.userInterfaceIdiom == .phone
    #else
    @ObservationIgnored var followsOnScreenKeyboard = false
    #endif

    /// Whether the on-screen keyboard is up; nil until one has been seen to
    /// come or go, and always nil where the page isn't told (the iPad, the
    /// Mac), so the page measures for itself.
    private(set) var onScreenKeyboard: Bool?

    /// Whether the iPhone shows its header strip and bottom bar; the system's
    /// form bar follows (`applyFormBar`).
    var showsPhoneBars: Bool {
        PhoneEditingChrome.showsBars(
            keyboardUp: onScreenKeyboard == true,
            editingCell: state.editingCell == true,
            hasNotebook: state.hasNotebook,
            journal: state.journal == true
        )
    }

    /// The keyboard now covers `overlap` points of the window.
    func keyboardOverlapChanged(_ overlap: CGFloat) {
        guard followsOnScreenKeyboard, !changesFormBar else { return }
        let up = PhoneEditingChrome.keyboardUp(overlap: overlap)
        guard up != onScreenKeyboard else { return }
        onScreenKeyboard = up
        // Once the page is ready; until then, `update` sends it.
        if ready { run("on-screen-keyboard", arg: up ? "on" : "off") }
        applyFormBar()
    }

    /// Set while the form bar is reloaded: the keyboard's notifications sent
    /// meanwhile have frames of a moment, such as the bar alone, that would
    /// read as the keyboard going and change the bar again, without end.
    @ObservationIgnored private var changesFormBar = false

    /// The web view's system form bar goes with the app's bars, and comes
    /// back when the cell's editing ends, not when only the keyboard goes: a
    /// rotation takes the keyboard away and back, and a bar removed again
    /// while it shows leaves WebKit with the frame that had the bar.
    private func applyFormBar() {
        #if os(iOS)
        guard let web = webView as? PageWebView else { return }
        if web.hidesFormBar, state.editingCell == true, onScreenKeyboard == false { return }
        changesFormBar = true
        defer { changesFormBar = false }
        web.hidesFormBar = !showsPhoneBars
        #endif
    }

    /// Tells the page, once it is ready, whether it is in view; a page that
    /// has not heard falls back to its own focus.
    ///
    /// `leaving`: the scene is going out of front, but still reports itself
    /// active while `willDeactivate` is delivered, so the page is told off.
    func sendWindowActivity(leaving: Bool = false) {
        guard ready, webView != nil || scriptRunner != nil else { return }
        run("window-active", arg: !leaving && windowIsActive ? "on" : "off")
    }

    private func stopWatchingWindowActivity() {
        for token in activityObservers { NotificationCenter.default.removeObserver(token) }
        activityObservers = []
    }

    private func watchWindowActivity() {
        stopWatchingWindowActivity()
        guard webView != nil else { return }
        #if os(macOS)
        let names: [Notification.Name] = [
            NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
            NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
        ]
        activityObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sendWindowActivity() }
            }
        }
        #else
        // Another scene going away says nothing about this page's.
        let leaving: [Notification.Name] = [UIScene.willDeactivateNotification, UIScene.didEnterBackgroundNotification]
        let arriving: [Notification.Name] = [UIScene.didActivateNotification]
        activityObservers = (leaving + arriving).map { name in
            let goes = leaving.contains(name)
            return NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if let scene = note.object as? UIScene, scene !== self.webView?.window?.windowScene { return }
                    self.sendWindowActivity(leaving: goes)
                }
            }
        }
        if followsOnScreenKeyboard { watchKeyboard() }
        #endif
    }

    #if os(iOS)
    /// Follows the on-screen keyboard's end frame (ganymede#1241). Its
    /// observers are kept, and removed, with the window activity's.
    private func watchKeyboard() {
        let names: [Notification.Name] = [
            UIResponder.keyboardWillShowNotification,
            UIResponder.keyboardWillChangeFrameNotification,
            UIResponder.keyboardWillHideNotification,
        ]
        activityObservers += names.map { name in
            let hides = name == UIResponder.keyboardWillHideNotification
            return NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                let frame = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if hides {
                        self.keyboardOverlapChanged(0)
                    } else if let frame, let window = self.webView?.window {
                        // The frame is the screen's.
                        let inWindow = window.convert(frame, from: window.screen.coordinateSpace)
                        self.keyboardOverlapChanged(
                            PhoneEditingChrome.overlap(keyboard: inWindow, window: window.bounds))
                    }
                }
            }
        }
    }
    #endif

    // `webView` is weak, so it going away doesn't reach its `didSet`: the
    // observers are removed here, and a page that gets another web view
    // replaces them in `watchWindowActivity`.
    deinit {
        for token in activityObservers { NotificationCenter.default.removeObserver(token) }
    }

    var notebookDisplayName: String {
        if let path = state.path, !path.isEmpty {
            return path.split(separator: "/").last.map(String.init) ?? path
        }
        return state.title ?? "the notebook"
    }
    /// Whether the page has posted its state with a backend, so its
    /// commands and calls are ready.
    private(set) var ready = false
    /// The server start the page must have been loaded for (#640): the
    /// app's loads are numbered by `AppModel.serverStart`, and a restart
    /// raises this to `AppModel.startsRequested` (`reset(forStart:)`), and
    /// until the app's load for that start commits, a state the old page
    /// still posts makes nothing ready: on the iPhone the parked old page
    /// keeps running, and a load for the old server already under way may
    /// commit after the restart.
    @ObservationIgnored private var awaitedStart = 0
    /// The start the committed page was loaded for.
    @ObservationIgnored private var pageStart = 0
    /// The app's load that hasn't committed yet: its navigation and start.
    @ObservationIgnored private var started: (token: AnyObject, start: Int)?
    /// Commands run before then: the iPhone's list can be tapped while the
    /// page is still loading (#209).
    @ObservationIgnored private var pending: [String] = []
    /// The notebook the page was last asked to open (`open`), which the
    /// iPhone records before the page reports it (#1225).
    private(set) var askedOpen: String?
    /// A notebook asked for again each time the page connects, until it
    /// shows one (`openUntilShown`).
    @ObservationIgnored private(set) var heldOpen: String?
    /// How many commands wait for the page (for tests).
    var pendingCount: Int { pending.count }
    /// The queued command scripts waiting for the page (for tests).
    var pendingCommands: [String] { pending }

    /// Commands that need the page's notebook open, not only the page
    /// connected (#1211): an Insert for a sleeping iPad tab, sent before the
    /// tab wakes and opens its notebook. They wait for that one open only:
    /// each runs when it opens taking edits, and answers false if it opens
    /// as the journal or read-only, or the page is forgotten or the wait
    /// times out first.
    @ObservationIgnored private var awaitingNotebook: [AwaitingCommand] = []
    /// How many commands wait for a notebook (for tests).
    var awaitingNotebookCount: Int { awaitingNotebook.count }
    /// Runs one of the page's commands and answers whether the page took it.
    /// Nil uses the web view (`callAsyncJavaScript`); tests replace it.
    @ObservationIgnored var commandCall: (@MainActor (String, String?) async -> Bool)?

    private struct AwaitingCommand {
        let id: UUID
        let run: @MainActor () -> Void
        let drop: @MainActor () -> Void
    }

    /// Views that want the kernels' memory (#241).
    @ObservationIgnored private var memoryWatch = MemoryWatch()
    /// Number of views currently watching memory (for tests).
    var memoryWatchers: Int { memoryWatch.watchers }

    func update(_ state: PageState) {
        // After `forgetPage` until the new page's load commits: a page the
        // scene has dropped may still post.
        guard pageStart >= 0 else { return }
        let wasOpen = self.state.notebookHasOpened
        if state != self.state { self.state = state }
        applyFormBar()
        if pageStart >= awaitedStart, state.notebookHasOpened || state.showsData { heldOpen = nil }
        // The sidebar's caption follows the page's banner at once (#1464).
        // `true` marks the machine stopped; `false` only means "back" after
        // the page itself reported stopped, because the page reports `false`
        // for any live room and nil for no news (closed notebook, room down
        // but not yet stopped, a reloaded page's first state). nil changes
        // nothing, and only a change is passed on, so a page that keeps
        // posting other state doesn't keep marking a machine a poll has since
        // cleared.
        if let stopped = state.serverStopped {
            let last = reportedStopped
            reportedStopped = stopped
            if let id = place?.machineID {
                if stopped, last != true {
                    reachability.pageReported(serverStopped: true, for: id)
                } else if !stopped, last == true {
                    reachability.pageReported(serverStopped: false, for: id)
                }
            }
        }
        #if os(iOS)
        // A notebook opening on the iPad takes the keyboard when nothing has
        // it, so its keys work without a tap first (#1217).
        if state.notebookHasOpened, !wasOpen { (webView as? PageWebView)?.claimKeyboardSoon() }
        #endif
        // Ready once it is connected: before that, `open` and
        // `new-notebook` have no backend to act on.
        if !ready, pageStart >= awaitedStart, state.backend != nil {
            ready = true
            // A page loaded again before it showed the held notebook.
            if let heldOpen {
                let script = PageCommand.script("open", arg: heldOpen)
                if !pending.contains(script) { pending.insert(script, at: 0) }
            }
            // A page that was loaded after its window became active, or
            // inactive, learns which (#1391).
            if webView != nil || scriptRunner != nil {
                pending.append(PageCommand.script("window-active", arg: windowIsActive ? "on" : "off"))
            }
            // And whether the keyboard is up, on the iPhone (ganymede#1241):
            // `off` when none has been seen, which also tells the page this
            // is the iPhone app.
            if followsOnScreenKeyboard, webView != nil || scriptRunner != nil {
                let up = onScreenKeyboard ?? false
                pending.append(PageCommand.script("on-screen-keyboard", arg: up ? "on" : "off"))
            }
            // A page loaded again starts without being asked.
            if let arg = memoryWatch.onReload, !pending.contains(PageCommand.script("watch-memory", arg: arg)) {
                pending.append(PageCommand.script("watch-memory", arg: arg))
            }
            flush()
        }
        if ready, state.notebookHasOpened, !awaitingNotebook.isEmpty {
            let waiting = awaitingNotebook
            awaitingNotebook = []
            // A notebook that opened as the journal or read-only (#839) takes
            // no edits: answer false now rather than hold the commands until a
            // later Open as Notebook, long after the Insert was asked for.
            guard state.editsCells else {
                for command in waiting { command.drop() }
                return
            }
            for command in waiting { command.run() }
        }
    }

    /// Updates the built-in agent snapshot posted via `webkit.messageHandlers.agent` (#123).
    func updateAgent(_ snapshot: AgentSnapshot) {
        guard pageStart >= 0 else { return }
        agent.update(snapshot)
    }

    /// The Running list or kernel popover shows (or goes): the page reads
    /// each kernel's memory while any of them shows (#241).
    func watchMemory(_ watching: Bool) {
        if let arg = memoryWatch.change(watching: watching) { run("watch-memory", arg: arg) }
    }

    /// Whether the person has had a command queued or run on the page
    /// (#1224): a window that restores its tabs late then keeps this page.
    @ObservationIgnored private(set) var usedByPerson = false
    /// The commands the app sends on its own, or to keep the page in step
    /// with its chrome. Every other command counts as the person's.
    private static let appCommands: Set<String> = [
        "window-active", "on-screen-keyboard", "watch-memory", "refresh-kernels", "inspect-variables",
        "agent-open", "app-commands", "set-dir", "find-in-notebook", "file-moved",
    ]

    /// Runs one of the page's commands (`PageCommand`), once the page is
    /// ready for them.
    func run(_ id: String, arg: String? = nil) {
        if !Self.appCommands.contains(id) { usedByPerson = true }
        send(id, arg: arg)
    }

    /// Queues a command without counting it as the person's: `run`'s, and
    /// what the app asks for on its own.
    private func send(_ id: String, arg: String?) {
        // What else the page is asked to show takes a held notebook's place.
        switch id {
        case "open":
            askedOpen = arg
            heldOpen = nil
        case "new-notebook", "open-console", "new-duckdb-console":
            askedOpen = nil
            heldOpen = nil
        default:
            break
        }
        pending.append(PageCommand.script(id, arg: arg))
        flush()
    }

    /// Opens the notebook at `path`, and asks again after a restart or a
    /// reload until the page has shown a notebook (#1225): the iPhone's
    /// reopen at launch, which nobody would ask for a second time.
    func openUntilShown(_ path: String) {
        send("open", arg: path)
        heldOpen = path
    }

    /// Something else is to be opened: the held notebook isn't, even if its
    /// command still waits.
    func cancelHeldOpen() {
        guard let heldOpen else { return }
        let script = PageCommand.script("open", arg: heldOpen)
        pending.removeAll { $0 == script }
        self.heldOpen = nil
    }

    /// Tells the page that the app renamed (`to`) or deleted (`to` nil) a file
    /// or folder, so what it keeps by path, agent sessions above all, follows
    /// (#1226). Server paths of `place`; a machine's page is not told, as its
    /// files are not this Mac's. `id` is what the page confirms (#1232).
    func fileMoved(from: String, to: String?, in place: Place, at: Date = Date(), id: String? = nil) {
        guard place.indexesLocally else { return }
        run("file-moved", arg: PageState.fileMoved(from: from, to: to, at: at, id: id))
    }

    /// Runs a command that acts on the open notebook, such as the reference's
    /// `insert-snippet`, and answers whether the page took it (#1211): at once
    /// when the page's notebook has opened, else when it next does
    /// (`PageState.notebookHasOpened`). `ready` only says the page is
    /// connected, which a waking iPad tab is before its notebook has opened,
    /// and a page sets `path` as it starts to open it. False when the page
    /// refuses (in the journal, read-only, or its room not live in time), or
    /// the notebook opens taking no edits, or the page is forgotten first, or
    /// no notebook opens within `timeout`.
    func commandWhenNotebookOpens(
        _ id: String,
        arg: String? = nil,
        timeout: Duration = .seconds(30)
    ) async -> Bool {
        usedByPerson = true
        if ready, state.notebookHasOpened { return await command(id, arg: arg) }
        return await withCheckedContinuation { done in
            let once = AnswerOnce(done)
            let entry = AwaitingCommand(
                id: UUID(),
                run: { [weak self] in
                    Task { @MainActor in once.answer(await self?.command(id, arg: arg) ?? false) }
                },
                drop: { once.answer(false) }
            )
            awaitingNotebook.append(entry)
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: timeout)
                self?.awaitingNotebook.removeAll { $0.id == entry.id }
                once.answer(false)
            }
        }
    }

    /// Runs one of the page's commands now and answers whether it took it.
    func command(_ id: String, arg: String?) async -> Bool {
        if let commandCall { return await commandCall(id, arg) }
        guard ready, let webView else { return false }
        // The completion-handler form: the async one traps on a null answer.
        return await withCheckedContinuation { done in
            webView.callAsyncJavaScript(
                "return window.ganymede ? await window.ganymede.command(id, arg ?? undefined) : false",
                arguments: ["id": id, "arg": arg ?? NSNull()],
                in: nil,
                in: .page
            ) { result in
                switch result {
                case .success(let value): done.resume(returning: value as? Bool ?? false)
                case .failure: done.resume(returning: false)
                }
            }
        }
    }

    /// Resumes a continuation once, whichever answer comes first.
    private final class AnswerOnce {
        private var continuation: CheckedContinuation<Bool, Never>?
        init(_ continuation: CheckedContinuation<Bool, Never>) { self.continuation = continuation }
        func answer(_ value: Bool) {
            continuation?.resume(returning: value)
            continuation = nil
        }
    }

    /// Asks the page to list the server's kernels again (#350); nothing
    /// while it is loading, as a new page lists them itself.
    func refreshKernels() {
        guard ready else { return }
        run("refresh-kernels")
    }

    /// The server restarted: only a page the app loads for `start` or
    /// later counts. Called in any order with that page's load and commit,
    /// and more than once for the same start.
    func reset(forStart start: Int) {
        ready = false
        awaitedStart = max(awaitedStart, start)
    }

    /// The scene shows another place's page (#758): the old page's state,
    /// queued commands and load are forgotten, and nothing counts as ready
    /// until the app's own load of the new page commits (`pageStart` is below
    /// every start until then), so what a page of the old place posts
    /// meanwhile makes nothing ready. The views watching memory stay: the
    /// next page is told on its first state. The caller drops the old
    /// page's web view, and calls this before it loads the new page.
    func forgetPage() {
        state = PageState()
        agent.resetState()
        ready = false
        pending = []
        askedOpen = nil
        heldOpen = nil
        let waiting = awaitingNotebook
        awaitingNotebook = []
        for command in waiting { command.drop() }
        started = nil
        pageStart = -1
        // The new page hasn't reported stopped; its `false` isn't "back"
        // (#1464). Reachability isn't told: a poll answers for the machine.
        reportedStopped = nil
    }

    /// The app started loading its page for server start `start`;
    /// `token` is the navigation.
    func loadStarted(_ token: AnyObject?, start: Int) {
        started = token.map { ($0, start) }
    }

    /// Runs `load` and tells `page`, if there is one, its navigation. A
    /// machine's window has no page, and its page loads all the same: as
    /// `page?.loadStarted(load(), …)`, optional chaining would skip `load`.
    static func startLoad(_ load: () -> AnyObject?, on page: PageModel?, start: Int) {
        let token = load()
        page?.loadStarted(token, start: start)
    }

    /// A page committed, so commands wait for its state. The app's own
    /// load (`token` from `loadStarted`) sets the page's start; any other
    /// navigation (a reload, a link) keeps the page's start as it was.
    func committed(_ token: AnyObject?) {
        ready = false
        agent.resetState()
        if let token, let load = started, load.token === token {
            pageStart = load.start
            started = nil
        }
    }

    /// A navigation failed before it committed. True when it was the app's
    /// own load (another navigation, such as the old page reloading, can
    /// cancel it), which the caller loads again.
    func loadFailed(_ token: AnyObject?) -> Bool {
        guard let token, let load = started, load.token === token else { return false }
        started = nil
        return true
    }

    /// The web content process terminated; future commands wait until the
    /// reloaded page becomes ready again (#808).
    func webContentProcessDidTerminate() {
        ready = false
        agent.resetState()
        started = nil
    }

    /// Saves the open notebook through `window.ganymede.save()` (#808).
    /// When the page isn't ready, reports `.saved` if nothing is known dirty
    /// and `.failed` if unsaved edits are recorded.
    @MainActor
    func save(timeout: Duration = .seconds(15)) async -> SwitchSaveOutcome {
        guard ready, let webView else {
            return state.dirty ? .failed : .saved
        }
        return await SwitchSaveCoordinator.raceSave(timeout: timeout) {
            await withCheckedContinuation { done in
                webView.callAsyncJavaScript(
                    "return window.ganymede ? await window.ganymede.save() : true",
                    arguments: [:],
                    in: nil,
                    in: .page
                ) { result in
                    switch result {
                    case .success(let value): done.resume(returning: value as? Bool ?? false)
                    case .failure: done.resume(returning: false)
                    }
                }
            }
        }
    }

    /// Triggers downloading a copy of the open notebook (`download` command)
    /// and waits for the share sheet or save panel to dismiss (#808).
    @MainActor
    func downloadCopy() async {
        guard ready, let webView else { return }
        await DownloadWaiter.triggerDownload(in: webView)
    }

    enum CallError: LocalizedError {
        case notReady

        var errorDescription: String? { "The notebook page hasn't loaded." }
    }

    /// One of the page's calls (`window.ganymede.call`, #210), with its
    /// answer as JSON values. Throws when the page isn't ready, or with the
    /// page's error.
    @MainActor
    func call(_ id: String, arg: String? = nil) async throws -> Any? {
        guard ready, let webView else { throw CallError.notReady }
        // The completion-handler form: the async one traps on a null answer.
        return try await withCheckedThrowingContinuation { done in
            webView.callAsyncJavaScript(
                "return await window.ganymede.call(id, arg ?? undefined)",
                arguments: ["id": id, "arg": arg ?? NSNull()],
                in: nil,
                in: .page
            ) { result in
                switch result {
                case .success(let value): done.resume(returning: value)
                case .failure(let error): done.resume(throwing: error)
                }
            }
        }
    }

    private func flush() {
        guard ready, webView != nil || scriptRunner != nil, !pending.isEmpty else { return }
        let scripts = pending
        pending = []
        for script in scripts {
            if let scriptRunner { scriptRunner(script) } else { webView?.evaluateJavaScript(script, completionHandler: nil) }
        }
    }
}

/// Which page a web view has loaded, for which server start
/// (`AppModel.serverStart`), and whether a load that failed before it
/// committed was started again (#640).
struct PageLoads {
    private(set) var url: URL?
    private(set) var start: Int?
    private var retried = false

    /// Whether to load `url` for `start`: when the URL changed, or the
    /// server restarted even on the same URL. Records it if so.
    mutating func shouldLoad(_ url: URL, start: Int) -> Bool {
        guard url != self.url || start != self.start else { return false }
        self.url = url
        self.start = start
        retried = false
        return true
    }

    /// The app's load failed before it committed: the load to start
    /// again, or nil. `cancelled`: another navigation took its place,
    /// which happens only as often as something navigates, so it is
    /// always started again; any other failure once (a server that
    /// doesn't answer isn't asked forever).
    mutating func retry(cancelled: Bool = false) -> (url: URL, start: Int)? {
        guard let url, let start else { return nil }
        if cancelled { return (url, start) }
        guard !retried else { return nil }
        retried = true
        return (url, start)
    }

    /// The server stopped: the next `shouldLoad` loads.
    mutating func forget() {
        url = nil
        start = nil
    }
}

/// Coordinates waiting for a `WKDownload` (and any iOS share sheet or macOS
/// save panel) triggered by `PageModel.downloadCopy()` (#808).
@MainActor
protocol DownloadTracking: AnyObject {
    func runTrackedDownload(_ trigger: @MainActor () async -> Bool) async
}

/// Tracks a `WKDownload` started by `command('download')` until the user
/// finishes or cancels (#808).
@MainActor
final class DownloadWaiter {
    static func triggerDownload(in webView: WKWebView) async {
        let trigger: @MainActor () async -> Bool = {
            await withCheckedContinuation { done in
                webView.callAsyncJavaScript(
                    "return window.ganymede ? await window.ganymede.command('download') : false",
                    arguments: [:],
                    in: nil,
                    in: .page
                ) { result in
                    switch result {
                    case .success(let value): done.resume(returning: value as? Bool ?? false)
                    case .failure: done.resume(returning: false)
                    }
                }
            }
        }
        if let tracker = webView.navigationDelegate as? (any DownloadTracking) {
            await tracker.runTrackedDownload(trigger)
        } else {
            _ = await trigger()
        }
    }

    private var active: Set<ObjectIdentifier> = []
    private var started = false
    private var continuation: CheckedContinuation<Void, Never>?

    func track(_ download: WKDownload) {
        started = true
        active.insert(ObjectIdentifier(download))
    }

    func finish(_ id: ObjectIdentifier) {
        active.remove(id)
        if started, active.isEmpty { resume() }
    }

    private func resume() {
        let cont = continuation
        continuation = nil
        cont?.resume()
    }

    func wait(triggered: Bool) async {
        guard triggered else { return }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { @MainActor [self] in
                if self.started, self.active.isEmpty { return }
                await withCheckedContinuation { cont in
                    if self.started, self.active.isEmpty {
                        cont.resume()
                    } else {
                        self.continuation = cont
                    }
                }
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(3))
                await MainActor.run { [weak self] in
                    guard let self, !self.started else { return }
                    self.resume()
                }
            }
            await group.next()
            group.cancelAll()
        }
    }
}
