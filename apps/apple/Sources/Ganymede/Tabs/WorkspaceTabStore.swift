#if os(macOS)
import AppKit
import Observation
import WebKit

/// Type-erased handle to a `PageTabState`'s live macOS `PageWebViewStore`
/// (`WebView.swift`) so `WorkspaceTabStore` stays decoupled from `WebView`
/// and compiles cleanly in `GanymedeTests` (#905).
@MainActor
protocol PageWebViewRetiring: AnyObject {
    var pagePlace: WorkspacePagePlace { get }
    func retire()
}

/// Per-tab state for a notebook, console, folder, or machine page inside a
/// window's `WorkspaceTabController` (#904).
@MainActor
@Observable
final class PageTabState: Identifiable {
    let id: UUID
    /// The notebook, console, or folder this tab shows, following the page;
    /// nil only for a window's initial blank tab until its page opens something
    /// or `OpenRequests` takes it.
    var target: WindowTarget?
    /// What the page was loaded for.
    var loaded: WindowTarget
    /// The place this tab's page was loaded with (#883).
    var loadedPlace: Place?
    /// What this tab's web view is made for (#883).
    var pagePlace: WorkspacePagePlace
    /// The folder the sidebar lists and New Notebook uses when this tab is active.
    var sidebarRoot: URL
    /// The file on this Mac the tab shows, kept for the saved tab set
    /// (#1224), which views read and so must not touch the disk.
    var savedFile: RestorableTabSet.SavedFile?
    /// The restored notebook's move while the app was closed (#1224), for
    /// the page (`move`). Kept until the page has a notebook open
    /// (`pageOpened`), or `show` loads something else.
    var pendingMove: PendingMove?
    /// Its old path.
    var movedFrom: String? { pendingMove?.from }

    struct PendingMove: Equatable {
        var from: String
        /// When the tab was first restored with the move.
        var at: Date
    }
    /// One-time notice shown when a machine's start folder wasn't found (#827).
    var startFolderNotice: String? = nil
    /// Whether the page has said what it shows outside its initial load.
    var pageReported: Bool
    /// What the page shows, and the commands it runs.
    let page: PageModel
    /// The open notebook's file and unsaved edits.
    let document: PageDocument
    /// Live `WKWebView` + coordinator store preserved across cross-window tab transfers (#905).
    @ObservationIgnored var webViewStore: (any PageWebViewRetiring)?

    func retireWebView() {
        webViewStore?.retire()
        webViewStore = nil
    }

    init(
        id: UUID = UUID(),
        target: WindowTarget?,
        loaded: WindowTarget,
        loadedPlace: Place?,
        pagePlace: WorkspacePagePlace,
        sidebarRoot: URL,
        pageReported: Bool = false,
        page: PageModel? = nil,
        document: PageDocument? = nil
    ) {
        self.id = id
        self.target = target
        self.loaded = loaded
        self.loadedPlace = loadedPlace
        self.pagePlace = pagePlace
        self.sidebarRoot = sidebarRoot
        self.pageReported = pageReported
        self.page = page ?? PageModel()
        self.document = document ?? PageDocument(noteRecent: { _, _ in }, indexSaved: { _ in })
    }

    var effectiveTarget: WindowTarget { target ?? loaded }

    /// What the page is told before it loads: nil unless the notebook moved.
    var move: NotebookMove? {
        guard let pendingMove else { return nil }
        let (from, at) = (pendingMove.from, pendingMove.at)
        switch loaded {
        case .file(let url): return NotebookMove(from: from, to: url.path, at: at)
        case .machineFile(_, let path): return NotebookMove(from: from, to: path, at: at)
        case .folder, .console, .machineFolder: return nil
        }
    }

    /// What the page says it has open. It moves what it keeps by path before
    /// it opens a notebook (App.tsx), so with one open the move is done.
    func pageOpened(_ path: String?) {
        if path != nil, pendingMove != nil { pendingMove = nil }
    }

    /// Reads `savedFile` again: after the tab shows something else, and
    /// after a save, which replaces the file, so a bookmark to the old one
    /// stops following it. A file that can't be read now keeps the bookmark
    /// it had, as does a restored one whose server isn't verified yet. A
    /// remote's unverified file is dropped once the page saves (`saved`):
    /// its address may name another server now.
    func refreshSavedFile(saved: Bool = false) {
        let next = RestorableTabSet.SavedFile.of(effectiveTarget, pagePlace: pagePlace)
        var remote = false
        if case .machineFile(let id, _) = effectiveTarget { remote = id != ThisMacServer.backgroundMountID }
        if next == nil, !(saved && remote), savedFile?.names(effectiveTarget) == true { return }
        if let next, next.bookmark == nil, next.path == savedFile?.path { return }
        if next != savedFile { savedFile = next }
    }

    func currentPlace(using resolver: (WindowTarget) -> Place) -> Place {
        resolver(loaded)
    }

    func place(using resolver: (WindowTarget) -> Place) -> Place {
        Place.window(loaded: loadedPlace, current: currentPlace(using: resolver))
    }

    /// Shows `shown` in this tab: the page loads it.
    func show(
        _ shown: WindowTarget,
        placeResolver: (WindowTarget) -> Place,
        thisMacRoot: (Place) -> URL?
    ) {
        target = shown
        loaded = shown
        pendingMove = nil
        savedFile = nil
        let nextPlace = placeResolver(shown)
        loadedPlace = nextPlace
        pagePlace = WorkspacePagePlace(place: nextPlace, root: thisMacRoot(nextPlace)?.path)
        sidebarRoot = shown.folder
    }

    /// The page loaded (#883): its place is read again so a verified server
    /// applies on this load.
    func readPlace(currentPlace: Place, thisMacRoot: (Place) -> URL?) {
        if loadedPlace != currentPlace { loadedPlace = currentPlace }
        let made = WorkspacePagePlace(place: currentPlace, root: thisMacRoot(currentPlace)?.path)
        if pagePlace != made { pagePlace = made }
    }

    /// A downgrade applies immediately without rebuilding the web view (#883).
    func applyDowngradeIfNeeded(currentPlace: Place) {
        guard let held = loadedPlace, held.isThisMac, !currentPlace.isThisMac else { return }
        loadedPlace = currentPlace
    }

    /// The page opened another notebook, closed it, or moved to another folder.
    func follow(
        _ url: URL?,
        place: Place,
        placeResolver: (WindowTarget) -> Place
    ) {
        guard let url else { return }
        let shown = WindowTarget(page: url)
        if shown?.url.standardizedFileURL.path != loaded.url.standardizedFileURL.path {
            pageReported = true
        }
        guard let shown, placeResolver(shown) == place else { return }
        if let target, target.shows(shown) { return }
        if target == nil, case .folder = shown, shown.url.path == loaded.url.path { return }
        target = shown
    }

    var shownTitle: String? {
        WindowTarget.shownTitle(
            target: effectiveTarget,
            pagePath: page.state.path,
            metadataTitle: page.state.title
        )
    }

    func windowTitle(machineName: String?) -> String {
        effectiveTarget.tabTitle(
            consoleName: page.state.console?.name,
            machineName: machineName,
            metadataTitle: shownTitle
        )
    }

    func notebookTitle(machineName: String?) -> String {
        effectiveTarget.displayTitle(
            machineName: machineName,
            metadataTitle: page.state.title
        )
    }

    var showsNotebook: Bool {
        InspectorController.showsNotebook(
            state: page.state,
            pageReported: page.ready,
            target: effectiveTarget
        )
    }

    func headerStatus(place: Place, machineName: String?, locations: KernelLocations) -> HeaderStatus? {
        let names = HeaderStatus.places(
            place: place,
            machineName: machineName,
            deviceName: Places.deviceName,
            locations: locations,
            kernel: page.state.kernel
        )
        return HeaderStatus.make(state: page.state, savedOn: names.savedOn, runsOn: names.runsOn)
    }

    func windowTerminal(place: Place, remotes: [Remote], thisMacRoot: URL? = nil) -> TerminalTarget? {
        WindowScope(place: place, serverFolder: FolderEntry.serverPath(sidebarRoot))
            .terminalTarget(notebook: page.state.path, remotes: remotes, thisMacRoot: thisMacRoot)
    }

    func descriptor(place: Place, machineName: String?) -> WorkspaceTabDescriptor {
        WorkspaceTabDescriptor.fromTarget(
            id: id,
            target: effectiveTarget,
            state: page.state,
            place: place,
            machineName: machineName,
            metadataTitle: shownTitle,
            isPrimary: false,
            isCloseable: true
        )
    }
}

/// Per-tab state for a standalone terminal tab inside `WorkspaceTabController` (#904).
@MainActor
@Observable
final class TerminalTabState: Identifiable {
    let id: UUID
    let handoffID: UUID
    let target: TerminalTarget
    var title: String
    var sidebarRoot: URL
    var isConnected = false
    var isEnded = false

    init(
        id: UUID = UUID(),
        handoffID: UUID = UUID(),
        target: TerminalTarget,
        title: String = "",
        sidebarRoot: URL
    ) {
        self.id = id
        self.handoffID = handoffID
        self.target = target
        self.title = title
        self.sidebarRoot = sidebarRoot
    }

    var canMoveToPanel: Bool {
        isConnected && !isEnded
    }

    func updateTitle(_ raw: String) {
        title = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func windowTitle(defaultTitle: String) -> String {
        title.isEmpty ? defaultTitle : title
    }

    func descriptor() -> WorkspaceTabDescriptor {
        WorkspaceTabDescriptor.terminal(
            id: id,
            title: title,
            toolTip: title.isEmpty ? "Terminal: zsh" : "Terminal: \(title)"
        )
    }
}

/// Per-tab state for a text editor tab inside `WorkspaceTabController` (#904).
@MainActor
@Observable
final class EditorTabState: Identifiable {
    let id: UUID
    let request: EditorRequest
    let document: EditorDocument
    var sidebarRoot: URL

    init(
        id: UUID = UUID(),
        request: EditorRequest,
        document: EditorDocument,
        sidebarRoot: URL
    ) {
        self.id = id
        self.request = request
        self.document = document
        self.sidebarRoot = sidebarRoot
    }

    func windowTitle(machineName: String?) -> String {
        guard let machine = request.machine else { return document.name }
        return "\(document.name) · \(machineName ?? machine)"
    }

    func descriptor(machineName: String?) -> WorkspaceTabDescriptor {
        WorkspaceTabDescriptor.editor(
            id: id,
            path: request.path,
            machineName: machineName
        )
    }
}

/// Per-tab state for the bundled API reference tab inside
/// `WorkspaceTabController` (#1160). It holds no document: what it shows is
/// the bundled offline reference, and `page`/`anchor` say where it opens.
@MainActor
@Observable
final class ReferenceTabState: Identifiable {
    let id: UUID
    /// The reference page to open, or nil for the reference's own start.
    var page: String?
    /// The heading to scroll to in `page`, when one was picked.
    var anchor: String?
    /// The sidebar this window had when the tab opened, kept so the sidebar
    /// still lists the notebook's folder while the reference tab is selected.
    var sidebarRoot: URL
    /// Bumped by every pick, even one that names the page and anchor the tab
    /// already shows (#1160). The page navigates itself with `pushState` and
    /// scrolling, so the URL alone cannot say whether a pick needs acting on.
    var requestToken: Int

    init(
        id: UUID = UUID(),
        page: String? = nil,
        anchor: String? = nil,
        sidebarRoot: URL
    ) {
        self.id = id
        self.page = page
        self.anchor = anchor
        self.sidebarRoot = sidebarRoot
        self.requestToken = 0
    }

    /// Points the tab at `page`/`anchor` and asks the web view to navigate
    /// there — loading the page again when that is where it already was.
    func retarget(page: String?, anchor: String?) {
        self.page = page
        self.anchor = anchor
        requestToken &+= 1
    }

    /// Records where the page the user browsed to is (#1180), so detaching,
    /// merging and relaunch carry it. Unlike `retarget` it leaves
    /// `requestToken` alone: the web view already shows this location.
    func recordLocation(page: String?, anchor: String?) {
        // This can run synchronously inside `updateNSView`/`updateUIView` (via
        // `reportLocation`), where an @Observable write is a state change
        // during the view update. Swift 6.2's `@Observable` setter already
        // skips an equal write of an Equatable value, so the guards are belt
        // and braces: they keep the rule visible here and hold if the macro's
        // behaviour changes. No test can tell they are there (#1280).
        if self.page != page { self.page = page }
        if self.anchor != anchor { self.anchor = anchor }
    }

    func descriptor() -> WorkspaceTabDescriptor {
        WorkspaceTabDescriptor.reference(id: id)
    }
}

/// Unified window-owned tab store (#904). Holds every tab in `sessions` without
/// special-casing Tab 0, manages per-tab document attachment and window chrome,
/// installs a single window-level `WorkspaceWindowCloseGuard`, and exposes clean
/// selection/reordering/detach/adopt operations for cross-window tab actions.
@MainActor
@Observable
final class WorkspaceTabController {
    enum SessionPayload {
        case page(PageTabState)
        case terminal(TerminalTabState)
        case editor(EditorTabState)
        case reference(ReferenceTabState)
    }

    struct Session: Identifiable {
        let id: UUID
        var descriptor: WorkspaceTabDescriptor
        var payload: SessionPayload

        var pageTab: PageTabState? {
            if case .page(let tab) = payload { return tab }
            return nil
        }

        var terminalTab: TerminalTabState? {
            if case .terminal(let tab) = payload { return tab }
            return nil
        }

        var editorTab: EditorTabState? {
            if case .editor(let tab) = payload { return tab }
            return nil
        }

        var referenceTab: ReferenceTabState? {
            if case .reference(let tab) = payload { return tab }
            return nil
        }

        @MainActor
        var sidebarRoot: URL {
            switch payload {
            case .page(let tab): tab.sidebarRoot
            case .editor(let tab): tab.sidebarRoot
            case .terminal(let tab): tab.sidebarRoot
            case .reference(let tab): tab.sidebarRoot
            }
        }

        @MainActor
        var isDirty: Bool {
            switch payload {
            case .page(let tab): tab.document.dirty
            case .editor(let tab): tab.document.dirty
            case .terminal, .reference: false
            }
        }

        @MainActor
        func retireResources() {
            if case .page(let tab) = payload {
                tab.retireWebView()
            }
        }
    }

    @MainActor
    enum UnsavedDocument {
        case page(sessionID: UUID, document: PageDocument)
        case editor(sessionID: UUID, document: EditorDocument)

        var sessionID: UUID {
            switch self {
            case .page(let id, _), .editor(let id, _): id
            }
        }

        var name: String {
            switch self {
            case .page(_, let doc): doc.name
            case .editor(_, let doc): doc.name
            }
        }

        func save() async -> Bool {
            switch self {
            case .page(_, let doc): await doc.save()
            case .editor(_, let doc): await doc.save()
            }
        }

        func attach(to window: NSWindow, active: Bool) {
            switch self {
            case .page(_, let doc):
                doc.isActiveInWindow = active
                doc.attach(to: window, installCloseGuard: false)
            case .editor(_, let doc):
                doc.isActiveInWindow = active
                doc.attach(to: window, installCloseGuard: false)
            }
        }

        func detach(from window: NSWindow) {
            switch self {
            case .page(_, let doc): doc.detach(from: window)
            case .editor(_, let doc): doc.detach(from: window)
            }
        }
    }

    /// The window's first page as it was made, which `restore` may replace
    /// while nothing has been done with it (#1224).
    private struct InitialPage {
        let id: UUID
        let target: WindowTarget?
        let loaded: WindowTarget
    }

    private(set) var sessions: [Session] = []
    private(set) var selectedID: UUID
    @ObservationIgnored private let initialPage: InitialPage?
    /// Whether the in-window `Show All Tabs` (`⇧⌘\`) grid overlay is visible (#905).
    var isShowingOverview = false

    @ObservationIgnored private(set) weak var hostWindow: NSWindow?
    @ObservationIgnored var didPositionHandoff = false
    @ObservationIgnored private var closeGuard: WorkspaceWindowCloseGuard?
    /// Most-recently-visited tab order (oldest to newest, excluding `selectedID`),
    /// so closing the active tab returns to the last tab the user was on.
    @ObservationIgnored private var selectionHistory: [UUID] = []
    @ObservationIgnored private(set) weak var inspectedVariablesPage: PageModel?
    @ObservationIgnored private(set) weak var inspectedAgentPage: PageModel?
    @ObservationIgnored private let pageDocumentFactory: @MainActor () -> PageDocument
    @ObservationIgnored private let editorDocumentFactory: @MainActor (EditorRequest) -> EditorDocument

    /// Optional overrides for unit tests to inspect close prompts without running sheets.
    @ObservationIgnored var onWindowClosePrompt: ((NSWindow, [UnsavedDocument]) -> Void)?
    @ObservationIgnored var onTabClosePrompt: ((NSWindow, UnsavedDocument, @MainActor @escaping () -> Void) -> Void)?

    init(
        sessions: [Session],
        selectedID: UUID,
        pageDocumentFactory: @escaping @MainActor () -> PageDocument = {
            PageDocument(noteRecent: { _, _ in }, indexSaved: { _ in })
        },
        editorDocumentFactory: @escaping @MainActor (EditorRequest) -> EditorDocument = {
            EditorDocument($0, local: { nil })
        }
    ) {
        self.pageDocumentFactory = pageDocumentFactory
        self.editorDocumentFactory = editorDocumentFactory
        self.sessions = sessions
        initialPage = sessions.count == 1
            ? sessions[0].pageTab.map { InitialPage(id: $0.id, target: $0.target, loaded: $0.loaded) }
            : nil
        if sessions.contains(where: { $0.id == selectedID }) {
            self.selectedID = selectedID
        } else {
            self.selectedID = sessions.first?.id ?? selectedID
        }
    }

    convenience init(
        initialPage: PageTabState,
        pageDocumentFactory: @escaping @MainActor () -> PageDocument = {
            PageDocument(noteRecent: { _, _ in }, indexSaved: { _ in })
        },
        editorDocumentFactory: @escaping @MainActor (EditorRequest) -> EditorDocument = {
            EditorDocument($0, local: { nil })
        }
    ) {
        let descriptor = initialPage.descriptor(
            place: initialPage.loadedPlace ?? initialPage.effectiveTarget.place,
            machineName: nil
        )
        let session = Session(id: initialPage.id, descriptor: descriptor, payload: .page(initialPage))
        self.init(
            sessions: [session],
            selectedID: initialPage.id,
            pageDocumentFactory: pageDocumentFactory,
            editorDocumentFactory: editorDocumentFactory
        )
    }

    convenience init(
        target: WindowTarget? = nil,
        root: URL = FileManager.default.homeDirectoryForCurrentUser,
        pageDocumentFactory: @escaping @MainActor () -> PageDocument = {
            PageDocument(noteRecent: { _, _ in }, indexSaved: { _ in })
        },
        editorDocumentFactory: @escaping @MainActor (EditorRequest) -> EditorDocument = {
            EditorDocument($0, local: { nil })
        }
    ) {
        let loaded = target ?? .folder(root)
        let place = loaded.place
        let page = PageTabState(
            target: target,
            loaded: loaded,
            loadedPlace: place,
            pagePlace: WorkspacePagePlace(place: place, root: nil),
            sidebarRoot: loaded.folder,
            document: pageDocumentFactory()
        )
        self.init(
            initialPage: page,
            pageDocumentFactory: pageDocumentFactory,
            editorDocumentFactory: editorDocumentFactory
        )
    }

    var activeSession: Session? {
        sessions.first { $0.id == selectedID }
    }

    var activeIndex: Int? {
        sessions.firstIndex { $0.id == selectedID }
    }

    var activePage: PageTabState? {
        activeSession?.pageTab
    }

    var activeTerminal: TerminalTabState? {
        activeSession?.terminalTab
    }

    var activeEditor: EditorTabState? {
        activeSession?.editorTab
    }

    var activeReference: ReferenceTabState? {
        activeSession?.referenceTab
    }

    var activeWebView: WKWebView? {
        activePage?.page.webView
    }

    /// Where Insert into notebook goes (#1186): the most recently focused page
    /// tab whose notebook edits cells in TypeScript, the
    /// language the reference's examples are written in — the selected tab
    /// first, then the visit history newest first, then any such tab (which is
    /// what a restore leaves, with its selection history already cleared). The
    /// reference and editor tabs take no insert, and with no such notebook
    /// there is none — Insert stays disabled.
    func referenceInsertTarget() -> UUID? {
        for id in [selectedID] + Array(selectionHistory.reversed()) {
            if let tab = sessions.first(where: { $0.id == id })?.pageTab,
               tab.page.state.takesReferenceExample {
                return id
            }
        }
        return sessions.first { $0.pageTab?.page.state.takesReferenceExample == true }?.id
    }

    /// The notebook the reference tab's Insert goes to (#1186), resolved when
    /// it runs so it follows tabs opening, closing and focusing.
    func referenceInsertPage() -> PageModel? {
        guard let id = referenceInsertTarget() else { return nil }
        return sessions.first { $0.id == id }?.pageTab?.page
    }

    /// Shows the notebook that took the reference's Insert (#1186).
    func showReferenceInsertedPage() {
        guard let id = referenceInsertTarget() else { return }
        select(id)
    }

    /// The reference tab's example wiring (#1186), which `WorkspaceTabHost`
    /// hands to `APIReferenceView`: Insert goes to the window's most recently
    /// focused TypeScript notebook tab, and the view then shows that notebook.
    var referenceExampleInsertion: (insertTarget: () -> PageModel?, onInserted: () -> Void) {
        (
            insertTarget: { [weak self] in self?.referenceInsertPage() },
            onInserted: { [weak self] in self?.showReferenceInsertedPage() }
        )
    }

    /// Resolves the active tab's `Place` across page, editor, and terminal tabs,
    /// including machine-scoped sidebars for local background-server tabs (#954).
    func activePlace(using placeResolver: (WindowTarget) -> Place) -> Place {
        if let activePage {
            return activePage.place(using: placeResolver)
        }
        if let machine = activeEditor?.request.machine,
           let target = WindowTarget.machine(machine, path: "/", isFolder: true) {
            return placeResolver(target)
        }
        if case .server(let id, _) = activeTerminal?.target,
           let target = WindowTarget.machine(id.uuidString, path: "/", isFolder: true) {
            return placeResolver(target)
        }
        if let sidebarRoot = activeEditor?.sidebarRoot
            ?? activeReference?.sidebarRoot
            ?? activeTerminal?.sidebarRoot,
           let location = FolderEntry.machineLocation(sidebarRoot),
           let target = WindowTarget.machine(location.id, path: "/", isFolder: true) {
            return placeResolver(target)
        }
        return .thisDevice
    }

    struct NewNotebookDestination: Equatable {
        let target: WindowTarget
        let serverFolder: String
    }

    /// Resolves the target and server-relative folder for opening a new
    /// notebook tab in this window when `New Notebook` (`⌘N`) runs without a
    /// focused page (from an editor/terminal tab or a non-workspace window
    /// such as Settings), and for the sidebar's New Notebook and New Notebook
    /// Here (#1115). `requestedFolder` is the caller's server path: on this
    /// device it is `/`-relative, and when the base folder is rerouted onto
    /// the background server it is rerouted too.
    func resolveNewNotebookDestination(
        requestedFolder: String?,
        defaultRoot: URL,
        placeResolver: (WindowTarget) -> Place,
        startFolder: (Place) -> String?,
        routeLocal: (WindowTarget) -> WindowTarget
    ) -> NewNotebookDestination {
        let basePlace = activePlace(using: placeResolver)
        let baseFolder = activePage?.sidebarRoot
            ?? activeEditor?.sidebarRoot
            ?? activeReference?.sidebarRoot
            ?? activeTerminal?.sidebarRoot
            ?? defaultRoot
        let rawTarget = WindowTarget.newTab(
            place: basePlace,
            folder: baseFolder,
            root: defaultRoot,
            startFolder: startFolder(basePlace)
        )
        let routedTarget = routeLocal(rawTarget)
        let serverFolder: String
        if routedTarget != rawTarget {
            // `routeLocal` rerouted a local `.folder` onto the background
            // server's mount (`.machineFolder`), whose root differs from `/`.
            // A requested `/`-relative folder (the sidebar's New Notebook
            // Here) is rerouted too, so a subfolder under the background
            // server's root is kept (#1115); one outside it falls back to the
            // rerouted base folder.
            // `routeLocal` only reroutes a local `.folder`, so the base place
            // is this device and `requestedFolder` is `/`-relative here.
            if let requestedFolder {
                let requestedURL = URL(fileURLWithPath: "/" + requestedFolder, isDirectory: true)
                let requestedTarget = WindowTarget.folder(requestedURL)
                let routedRequest = routeLocal(requestedTarget)
                serverFolder = FolderEntry.serverPath(
                    routedRequest != requestedTarget ? routedRequest.folder : routedTarget.folder)
            } else {
                serverFolder = FolderEntry.serverPath(routedTarget.folder)
            }
        } else if !FolderEntry.isLocation(baseFolder, in: basePlace) {
            serverFolder = FolderEntry.serverPath(routedTarget.folder)
        } else if let requestedFolder {
            serverFolder = requestedFolder
        } else {
            serverFolder = FolderEntry.serverPath(baseFolder)
        }
        return NewNotebookDestination(target: routedTarget, serverFolder: serverFolder)
    }

    /// Opens a new page tab at `resolveNewNotebookDestination`'s target and
    /// runs `new-notebook` in its folder: shared by ⌘N without a focused
    /// page and the sidebar's New Notebook / New Notebook Here (#1115).
    @discardableResult
    func openNewNotebookTab(
        requestedFolder: String?,
        defaultRoot: URL,
        placeResolver: (WindowTarget) -> Place,
        startFolder: (Place) -> String?,
        routeLocal: (WindowTarget) -> WindowTarget,
        machineName: (Place) -> String?,
        thisMacRoot: (Place) -> String?
    ) -> UUID {
        let destination = resolveNewNotebookDestination(
            requestedFolder: requestedFolder,
            defaultRoot: defaultRoot,
            placeResolver: placeResolver,
            startFolder: startFolder,
            routeLocal: routeLocal
        )
        let place = placeResolver(destination.target)
        let id = addPageTab(
            target: destination.target,
            place: place,
            machineName: machineName(place),
            thisMacRoot: thisMacRoot(place),
            reuseExisting: false
        )
        if let page = sessions.first(where: { $0.id == id })?.pageTab?.page {
            page.run("new-notebook", arg: destination.serverFolder)
        }
        return id
    }

    var descriptors: [WorkspaceTabDescriptor] {
        sessions.map(\.descriptor)
    }

    var canCloseInPlace: Bool {
        sessions.count > 1
    }

    var unsavedDocuments: [UnsavedDocument] {
        sessions.compactMap { session in
            switch session.payload {
            case .page(let tab) where tab.document.dirty:
                return .page(sessionID: session.id, document: tab.document)
            case .editor(let tab) where tab.document.dirty:
                return .editor(sessionID: session.id, document: tab.document)
            default:
                return nil
            }
        }
    }

    var hasUnsavedChanges: Bool {
        !unsavedDocuments.isEmpty
    }

    // MARK: - Selection

    func select(_ id: UUID) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        if selectedID != id {
            let previous = selectedID
            selectionHistory.removeAll { $0 == previous || $0 == id }
            if sessions.contains(where: { $0.id == previous }) {
                selectionHistory.append(previous)
            }
            selectedID = id
        }
        syncWindowDocumentAttachments()
    }

    func select(at index: Int) {
        guard sessions.indices.contains(index) else { return }
        select(sessions[index].id)
    }

    func selectShortcutDigit(_ digit: Int) {
        guard let index = TabShortcutResolver.targetIndex(forDigit: digit, tabCount: sessions.count) else {
            return
        }
        isShowingOverview = false
        select(at: index)
    }

    func toggleOverview() {
        isShowingOverview.toggle()
    }

    var overviewItems: [TabOverviewItem] {
        sessions.enumerated().map { index, session in
            TabOverviewItem(
                id: session.id,
                descriptor: session.descriptor,
                isDirty: session.isDirty,
                isSelected: session.id == selectedID,
                index: index
            )
        }
    }

    /// Snapshot of all tabs in order for `@SceneStorage("window.tabs")` (#905).
    var restorableTabSet: RestorableTabSet {
        let saved: [RestorableTabSet.SavedTab] = sessions.map { session in
            switch session.payload {
            case .page(let tab):
                let target = tab.effectiveTarget
                return .page(
                    target: target,
                    sidebarRoot: FolderEntry.storageKey(tab.sidebarRoot),
                    // Not one left over from what the tab showed before.
                    file: tab.savedFile.flatMap { saved -> RestorableTabSet.SavedFile? in
                        guard saved.names(target) else { return nil }
                        var file = saved
                        file.movedFrom = tab.pendingMove?.from
                        file.movedAt = tab.pendingMove?.at
                        return file
                    }
                )
            case .editor(let tab):
                return .editor(
                    request: tab.request,
                    sidebarRoot: FolderEntry.storageKey(tab.sidebarRoot)
                )
            case .terminal(let tab):
                return .terminal(
                    target: tab.target,
                    sidebarRoot: FolderEntry.storageKey(tab.sidebarRoot)
                )
            case .reference(let tab):
                return .reference(
                    page: tab.page,
                    anchor: tab.anchor,
                    sidebarRoot: FolderEntry.storageKey(tab.sidebarRoot)
                )
            }
        }
        return RestorableTabSet(tabs: saved, selectedIndex: activeIndex ?? 0)
    }

    /// Replaces the controller's sessions with a restored `RestorableTabSet`
    /// across relaunch (#905), reusing an already-created initial blank/matching
    /// `PageTabState` when its target matches so it never loads twice. Tabs
    /// opened while the window waited for the set (#1224), and a first page
    /// that by then shows something else, are kept after the restored ones,
    /// one of them selected.
    /// `moves` is `RestoredTabs.Restored.moves`, and `movedAt` the time of
    /// those this launch found.
    func restore(
        from tabSet: RestorableTabSet,
        placeResolver: (WindowTarget) -> Place,
        machineNameResolver: (Place) -> String?,
        thisMacRootResolver: (Place) -> URL?,
        fallbackRoot: URL,
        moves: [Int: RestoredTabs.Move] = [:],
        movedAt: Date = Date()
    ) {
        guard !tabSet.tabs.isEmpty else { return }
        let existingInitial = untouchedInitialPage
        var reusedInitial = false
        var restored: [Session] = []

        func resolvedSidebar(_ key: String, in place: Place, fallback: URL) -> URL {
            if let loc = FolderEntry.location(storageKey: key),
               FolderEntry.isLocation(loc, in: place) {
                return loc
            }
            return fallback
        }

        for (index, saved) in tabSet.tabs.enumerated() {
            switch saved {
            case .page(let target, let sidebarKey, let file):
                let place = placeResolver(target)
                let machineName = machineNameResolver(place)
                let sidebarRoot = resolvedSidebar(sidebarKey, in: place, fallback: target.folder)
                // A window's page is loaded for its target routed (#954),
                // while its own value can still name the unrouted one.
                // Not for a moved notebook: a page already loading
                // wouldn't be told where it was.
                if !reusedInitial, moves[index] == nil, let initial = existingInitial,
                   initial.effectiveTarget == target || (initial.loaded == target && !initial.pageReported) {
                    reusedInitial = true
                    initial.target = target
                    initial.loaded = target
                    initial.loadedPlace = place
                    initial.pagePlace = WorkspacePagePlace(place: place, root: thisMacRootResolver(place)?.path)
                    initial.sidebarRoot = sidebarRoot
                    initial.savedFile = file
                    initial.pendingMove = nil
                    let descriptor = initial.descriptor(place: place, machineName: machineName)
                    restored.append(Session(id: initial.id, descriptor: descriptor, payload: .page(initial)))
                } else {
                    let pageTab = PageTabState(
                        target: target,
                        loaded: target,
                        loadedPlace: place,
                        pagePlace: WorkspacePagePlace(place: place, root: thisMacRootResolver(place)?.path),
                        sidebarRoot: sidebarRoot,
                        document: pageDocumentFactory()
                    )
                    pageTab.savedFile = file
                    pageTab.pendingMove = moves[index].map { .init(from: $0.from, at: $0.at ?? movedAt) }
                    let descriptor = pageTab.descriptor(place: place, machineName: machineName)
                    restored.append(Session(id: pageTab.id, descriptor: descriptor, payload: .page(pageTab)))
                }
            case .editor(let request, let sidebarKey):
                let place: Place = request.machine.flatMap {
                    WindowTarget.machine($0, path: "/", isFolder: true).map(placeResolver)
                } ?? .thisDevice
                let machineName = machineNameResolver(place)
                let sidebarRoot = resolvedSidebar(sidebarKey, in: place, fallback: fallbackRoot)
                let document = editorDocumentFactory(request)
                let editorTab = EditorTabState(
                    request: request,
                    document: document,
                    sidebarRoot: sidebarRoot
                )
                restored.append(Session(
                    id: editorTab.id,
                    descriptor: editorTab.descriptor(machineName: machineName),
                    payload: .editor(editorTab)
                ))
            case .terminal(let target, let sidebarKey):
                let place: Place = {
                    if case .server(let id, _) = target,
                       let machineTarget = WindowTarget.machine(id.uuidString, path: "/", isFolder: true) {
                        return placeResolver(machineTarget)
                    }
                    return .thisDevice
                }()
                let defaultFolder: URL = {
                    if case .local(let folder) = target, let folder { return folder }
                    return fallbackRoot
                }()
                let sidebarRoot = resolvedSidebar(sidebarKey, in: place, fallback: defaultFolder)
                let terminalTab = TerminalTabState(target: target, sidebarRoot: sidebarRoot)
                restored.append(Session(
                    id: terminalTab.id,
                    descriptor: terminalTab.descriptor(),
                    payload: .terminal(terminalTab)
                ))
            case .reference(let page, let anchor, let sidebarKey):
                // A reference tab keeps the sidebar root it was opened with
                // (#1160). Derive its place from that saved key, as the
                // editor and terminal arms do, so a machine's — or this
                // Mac's background server's — root keeps its place.
                let place: Place = {
                    guard let location = FolderEntry.location(storageKey: sidebarKey),
                          let machine = FolderEntry.machineLocation(location),
                          let target = WindowTarget.machine(machine.id, path: "/", isFolder: true)
                    else { return .thisDevice }
                    return placeResolver(target)
                }()
                let sidebarRoot = resolvedSidebar(sidebarKey, in: place, fallback: fallbackRoot)
                let referenceTab = ReferenceTabState(
                    page: page,
                    anchor: anchor,
                    sidebarRoot: sidebarRoot
                )
                restored.append(Session(
                    id: referenceTab.id,
                    descriptor: referenceTab.descriptor(),
                    payload: .reference(referenceTab)
                ))
            }
        }

        guard !restored.isEmpty else { return }
        let opened = sessions.filter { $0.id != existingInitial?.id }
        let openedSelection = opened.contains(where: { $0.id == selectedID }) ? selectedID : opened.last?.id
        let selection = openedSelection ?? restored[tabSet.clampedSelectedIndex].id
        let next = restored + opened
        if let window = hostWindow {
            // A reused first page is in both, under the same id.
            for old in sessions where !next.contains(where: { $0.id == old.id }) {
                detachSessionDocument(old, from: window)
                old.retireResources()
            }
        }
        sessions = next
        selectedID = selection
        selectionHistory.removeAll()
        syncWindowDocumentAttachments()
    }

    /// Whether the window has only its first page, as it was made.
    var isUntouched: Bool { sessions.count == 1 && untouchedInitialPage != nil }

    /// The window's only page, while it has reported nothing and the person
    /// has run no command on it: it can load something else (#1238).
    var onlyUnusedPage: PageTabState? {
        guard sessions.count == 1, let page = activePage,
              !page.pageReported, !page.page.usedByPerson
        else { return nil }
        return page
    }

    /// The first page, while it still shows what it was made with, has
    /// nothing unsaved and no command of the person's. Its first report may
    /// name the target it was routed to.
    private var untouchedInitialPage: PageTabState? {
        guard let made = initialPage,
              let page = sessions.first(where: { $0.id == made.id })?.pageTab,
              page.loaded == made.loaded,
              page.target == made.target || page.target == made.loaded,
              !page.document.dirty,
              !page.page.usedByPerson
        else { return nil }
        return page
    }

    func selectNext() {
        guard sessions.count > 1, let index = activeIndex else { return }
        select(sessions[(index + 1) % sessions.count].id)
    }

    func selectPrevious() {
        guard sessions.count > 1, let index = activeIndex else { return }
        select(sessions[(index - 1 + sessions.count) % sessions.count].id)
    }

    func select(pageDocument: PageDocument) {
        if let match = sessions.first(where: { $0.pageTab?.document === pageDocument }) {
            select(match.id)
        }
    }

    func select(editorDocument: EditorDocument) {
        if let match = sessions.first(where: { $0.editorTab?.document === editorDocument }) {
            select(match.id)
        }
    }

    // MARK: - Adding & Syncing Tabs

    @discardableResult
    func addPageTab(
        target: WindowTarget,
        place: Place,
        machineName: String?,
        thisMacRoot: String? = nil,
        reuseExisting: Bool = true
    ) -> UUID {
        if reuseExisting, let existing = sessions.first(where: {
            $0.pageTab?.effectiveTarget.matchesOpenTarget(target) == true
        }) {
            select(existing.id)
            return existing.id
        }
        let pageTab = PageTabState(
            target: target,
            loaded: target,
            loadedPlace: place,
            pagePlace: WorkspacePagePlace(place: place, root: thisMacRoot),
            sidebarRoot: target.folder,
            document: pageDocumentFactory()
        )
        let descriptor = pageTab.descriptor(place: place, machineName: machineName)
        let session = Session(id: pageTab.id, descriptor: descriptor, payload: .page(pageTab))
        insert(session, at: nil)
        select(pageTab.id)
        return pageTab.id
    }

    @discardableResult
    func addTerminalTab(
        target: TerminalTarget,
        handoffID: UUID = UUID(),
        sidebarRoot: URL
    ) -> UUID {
        let terminalTab = TerminalTabState(
            handoffID: handoffID,
            target: target,
            sidebarRoot: sidebarRoot
        )
        let session = Session(
            id: terminalTab.id,
            descriptor: terminalTab.descriptor(),
            payload: .terminal(terminalTab)
        )
        insert(session, at: nil)
        select(terminalTab.id)
        return terminalTab.id
    }

    @discardableResult
    func addEditorTab(
        request: EditorRequest,
        machineName: String?,
        sidebarRoot: URL
    ) -> UUID {
        if let existing = sessions.first(where: {
            $0.editorTab?.request == request
        }) {
            select(existing.id)
            return existing.id
        }
        let document = editorDocumentFactory(request)
        let editorTab = EditorTabState(
            request: request,
            document: document,
            sidebarRoot: sidebarRoot
        )
        let session = Session(
            id: editorTab.id,
            descriptor: editorTab.descriptor(machineName: machineName),
            payload: .editor(editorTab)
        )
        insert(session, at: nil)
        select(editorTab.id)
        return editorTab.id
    }

    /// Opens the window's API reference tab at `page`, scrolled to `anchor`,
    /// creating it the first time and reusing it after (#1160): picking
    /// another page or entry replaces what it shows rather than stacking
    /// tabs, and bumps its request token even when the pick names the same
    /// page and anchor. `nil` for both — Help › API Reference — leaves the
    /// page it shows alone and only selects it.
    @discardableResult
    func openReference(page: String?, anchor: String? = nil, sidebarRoot: URL? = nil) -> UUID {
        if let existing = sessions.first(where: { $0.referenceTab != nil }),
           let tab = existing.referenceTab {
            if page != nil || anchor != nil {
                tab.retarget(page: page, anchor: anchor)
            }
            select(existing.id)
            return existing.id
        }
        let referenceTab = ReferenceTabState(
            page: page,
            anchor: anchor,
            sidebarRoot: sidebarRoot
                ?? activeSession?.sidebarRoot
                ?? FileManager.default.homeDirectoryForCurrentUser
        )
        let session = Session(
            id: referenceTab.id,
            descriptor: referenceTab.descriptor(),
            payload: .reference(referenceTab)
        )
        insert(session, at: nil)
        select(referenceTab.id)
        return referenceTab.id
    }

    func syncPageTab(id: UUID, place: Place, machineName: String?) {
        guard let index = sessions.firstIndex(where: { $0.id == id }),
              let pageTab = sessions[index].pageTab
        else { return }
        let updated = pageTab.descriptor(place: place, machineName: machineName)
        if sessions[index].descriptor != updated {
            sessions[index].descriptor = updated
        }
    }

    func updateTerminalTitle(id: UUID, title: String) {
        guard let index = sessions.firstIndex(where: { $0.id == id }),
              let terminalTab = sessions[index].terminalTab
        else { return }
        terminalTab.updateTitle(title)
        let updated = terminalTab.descriptor()
        if sessions[index].descriptor != updated {
            sessions[index].descriptor = updated
        }
    }

    func updateTerminalAvailability(id: UUID, connected: Bool, ended: Bool) {
        guard let terminalTab = sessions.first(where: { $0.id == id })?.terminalTab else { return }
        terminalTab.isConnected = connected
        terminalTab.isEnded = ended
    }

    func syncEditorTab(id: UUID, machineName: String?) {
        guard let index = sessions.firstIndex(where: { $0.id == id }),
              let editorTab = sessions[index].editorTab
        else { return }
        let updated = editorTab.descriptor(machineName: machineName)
        if sessions[index].descriptor != updated {
            sessions[index].descriptor = updated
        }
    }

    func refreshKernels() {
        for session in sessions {
            session.pageTab?.page.refreshKernels()
        }
    }

    func syncVariablesInspection(wantsVariables: Bool) {
        let desired = wantsVariables ? activePage?.page : nil
        if inspectedVariablesPage !== desired {
            inspectedVariablesPage?.run("inspect-variables", arg: "off")
            desired?.run("inspect-variables", arg: "on")
            inspectedVariablesPage = desired
        }
    }

    func ensureVariablesInspectionOnReload(wantsVariables: Bool) {
        guard wantsVariables,
              let page = activePage?.page,
              page.state.variables == nil,
              inspectedVariablesPage === page
        else { return }
        page.run("inspect-variables", arg: "on")
    }

    func syncAgentInspection(wantsAgent: Bool) {
        let desired = wantsAgent ? activePage?.page : nil
        if inspectedAgentPage !== desired {
            inspectedAgentPage?.run("agent-open", arg: "off")
            desired?.run("agent-open", arg: "on")
            inspectedAgentPage = desired
        }
    }

    func ensureAgentInspectionOnReload(wantsAgent: Bool) {
        guard wantsAgent,
              let page = activePage?.page,
              page.agent.snapshot == nil,
              inspectedAgentPage === page
        else { return }
        page.run("agent-open", arg: "on")
    }

    // MARK: - Store Mutations (#905-ready)

    func insert(_ session: Session, at index: Int?) {
        guard !sessions.contains(where: { $0.id == session.id }) else { return }
        if let index {
            let clamped = max(0, min(index, sessions.count))
            sessions.insert(session, at: clamped)
        } else {
            insertOrdered(session)
        }
        if let window = hostWindow {
            attachSessionDocument(session, to: window, active: session.id == selectedID)
        }
    }

    func moveSession(id: UUID, toIndex targetIndex: Int) {
        guard let from = sessions.firstIndex(where: { $0.id == id }), sessions.count > 1 else { return }
        let clamped = max(0, min(targetIndex, sessions.count - 1))
        guard from != clamped else { return }
        let session = sessions.remove(at: from)
        sessions.insert(session, at: clamped)
    }

    @discardableResult
    func detachSession(_ id: UUID) -> Session? {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return nil }
        let removed = sessions.remove(at: index)
        if let page = removed.pageTab?.page {
            if inspectedVariablesPage === page {
                inspectedVariablesPage = nil
            }
            if inspectedAgentPage === page {
                inspectedAgentPage = nil
            }
        }
        if let window = hostWindow {
            detachSessionDocument(removed, from: window)
        }
        selectionHistory.removeAll { $0 == id }
        if selectedID == id, !sessions.isEmpty {
            if let lastVisited = selectionHistory.last(where: { candidate in
                sessions.contains(where: { $0.id == candidate })
            }) {
                selectionHistory.removeAll { $0 == lastVisited }
                selectedID = lastVisited
            } else {
                selectedID = sessions[min(index, sessions.count - 1)].id
            }
        }
        syncWindowDocumentAttachments()
        return removed
    }

    func adoptSession(_ session: Session, at index: Int? = nil) {
        insert(session, at: index)
        select(session.id)
    }

    // MARK: - Closing

    /// Removes `id` directly when more than one tab is open. Returns `false` on the last tab.
    @discardableResult
    func removeSession(_ id: UUID) -> Bool {
        guard sessions.count > 1, sessions.contains(where: { $0.id == id }) else {
            return false
        }
        if let removed = detachSession(id) {
            removed.retireResources()
        }
        return true
    }

    /// Closes `id` when more than one tab is open (prompting first if dirty), or
    /// falls back to `window.performClose(nil)` on the last tab.
    func closeTab(_ id: UUID, in window: NSWindow? = nil) {
        let targetWindow = window ?? hostWindow
        guard sessions.count > 1 else {
            targetWindow?.performClose(nil)
            return
        }
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        if let unsaved = unsavedDocument(for: session), let targetWindow {
            if let onTabClosePrompt {
                onTabClosePrompt(targetWindow, unsaved) { [weak self] in
                    _ = self?.removeSession(id)
                }
                return
            }
            confirmTabClose(unsaved, id: id, in: targetWindow)
            return
        }
        _ = removeSession(id)
    }

    func closeOthers(keeping id: UUID, in window: NSWindow? = nil) {
        guard sessions.contains(where: { $0.id == id }) else { return }
        let targetWindow = window ?? hostWindow
        let others = sessions.filter { $0.id != id }
        let dirtyOthers = others.compactMap(unsavedDocument(for:))
        if !dirtyOthers.isEmpty, let targetWindow {
            confirmMultipleClose(dirtyOthers, in: targetWindow, saveAllAction: { [weak self] in
                guard let self else { return }
                for other in others {
                    self.detachSession(other.id)?.retireResources()
                }
                self.select(id)
            }, discardAction: { [weak self] in
                guard let self else { return }
                for other in others {
                    self.detachSession(other.id)?.retireResources()
                }
                self.select(id)
            })
            return
        }
        for other in others {
            detachSession(other.id)?.retireResources()
        }
        select(id)
    }

    // MARK: - Window Attachment & Close Guard

    func attach(to window: NSWindow) {
        guard hostWindow !== window || closeGuard == nil || window.delegate !== closeGuard else {
            return
        }
        hostWindow = window
        if closeGuard == nil || window.delegate !== closeGuard {
            if let existing = window.delegate as? WorkspaceWindowCloseGuard,
               existing.controller === self {
                closeGuard = existing
            } else {
                let original = (window.delegate is WorkspaceWindowCloseGuard) ? nil : window.delegate
                let guardDelegate = WorkspaceWindowCloseGuard(controller: self, original: original)
                window.delegate = guardDelegate
                closeGuard = guardDelegate
            }
        }
        syncWindowDocumentAttachments()
    }

    func detachAll(from window: NSWindow, retireResources: Bool = false) {
        for session in sessions {
            detachSessionDocument(session, from: window)
            if retireResources {
                session.retireResources()
            }
        }
        if hostWindow === window {
            hostWindow = nil
        }
    }

    func syncWindowDocumentAttachments() {
        guard let window = hostWindow else { return }
        for session in sessions {
            attachSessionDocument(session, to: window, active: session.id == selectedID)
        }
        syncWindowChrome(window)
    }

    func syncWindowChrome(_ window: NSWindow? = nil) {
        guard let window = window ?? hostWindow else { return }
        switch activeSession?.payload {
        case .page(let tab):
            if !tab.document.isActiveInWindow {
                tab.document.isActiveInWindow = true
            } else {
                tab.document.syncWindow()
            }
        case .editor(let tab):
            if !tab.document.isActiveInWindow {
                tab.document.isActiveInWindow = true
            } else {
                tab.document.syncWindow()
            }
        case .terminal, .reference, nil:
            if window.isDocumentEdited { window.isDocumentEdited = false }
            if window.representedURL != nil { window.representedURL = nil }
        }
    }

    func confirmWindowClose(_ window: NSWindow) {
        let unsaved = unsavedDocuments
        guard !unsaved.isEmpty else {
            detachAll(from: window, retireResources: true)
            window.close()
            return
        }
        if let onWindowClosePrompt {
            onWindowClosePrompt(window, unsaved)
            return
        }
        if unsaved.count == 1 {
            let doc = unsaved[0]
            select(doc.sessionID)
            let alert = Self.savePrompt(
                "Do you want to save the changes you made to “\(doc.name)”?",
                save: "Save"
            )
            alert.beginSheetModal(for: window) { response in
                Task { @MainActor in
                    switch response {
                    case .alertFirstButtonReturn:
                        if await doc.save() {
                            self.detachAll(from: window, retireResources: true)
                            window.close()
                        }
                    case .alertThirdButtonReturn:
                        self.detachAll(from: window, retireResources: true)
                        window.close()
                    default:
                        break
                    }
                }
            }
            return
        }
        confirmMultipleClose(
            unsaved,
            in: window,
            saveAllAction: { [weak self] in
                self?.detachAll(from: window, retireResources: true)
                window.close()
            },
            discardAction: { [weak self] in
                self?.detachAll(from: window, retireResources: true)
                window.close()
            }
        )
    }

    // MARK: - Helpers

    private func insertOrdered(_ session: Session) {
        if session.descriptor.group == .document,
           let firstEnv = sessions.firstIndex(where: { $0.descriptor.group == .environment }) {
            sessions.insert(session, at: firstEnv)
        } else {
            sessions.append(session)
        }
    }

    private func unsavedDocument(for session: Session) -> UnsavedDocument? {
        switch session.payload {
        case .page(let tab) where tab.document.dirty:
            return .page(sessionID: session.id, document: tab.document)
        case .editor(let tab) where tab.document.dirty:
            return .editor(sessionID: session.id, document: tab.document)
        default:
            return nil
        }
    }

    private func attachSessionDocument(_ session: Session, to window: NSWindow, active: Bool) {
        switch session.payload {
        case .page(let tab):
            if tab.document.isActiveInWindow != active {
                tab.document.isActiveInWindow = active
            }
            if tab.document.window !== window {
                tab.document.attach(to: window, installCloseGuard: false)
            }
        case .editor(let tab):
            if tab.document.isActiveInWindow != active {
                tab.document.isActiveInWindow = active
            }
            if tab.document.window !== window {
                tab.document.attach(to: window, installCloseGuard: false)
            }
        case .terminal, .reference:
            break
        }
    }

    private func detachSessionDocument(_ session: Session, from window: NSWindow) {
        switch session.payload {
        case .page(let tab):
            tab.document.detach(from: window)
        case .editor(let tab):
            tab.document.detach(from: window)
        case .terminal, .reference:
            break
        }
    }

    private func confirmTabClose(_ doc: UnsavedDocument, id: UUID, in window: NSWindow) {
        let alert = Self.savePrompt(
            "Do you want to save the changes you made to “\(doc.name)”?",
            save: "Save"
        )
        alert.beginSheetModal(for: window) { response in
            Task { @MainActor in
                switch response {
                case .alertFirstButtonReturn:
                    if await doc.save() { _ = self.removeSession(id) }
                case .alertThirdButtonReturn:
                    _ = self.removeSession(id)
                default:
                    break
                }
            }
        }
    }

    private func confirmMultipleClose(
        _ unsaved: [UnsavedDocument],
        in window: NSWindow,
        saveAllAction: @escaping @MainActor () -> Void,
        discardAction: @escaping @MainActor () -> Void
    ) {
        let alert = unsaved.count == 1
            ? Self.savePrompt(
                "Do you want to save the changes you made to “\(unsaved[0].name)”?",
                save: "Save"
            )
            : Self.savePrompt(
                "You have \(unsaved.count) tabs with unsaved changes. Do you want to save them before closing?",
                save: "Save All"
            )
        alert.beginSheetModal(for: window) { response in
            Task { @MainActor in
                switch response {
                case .alertFirstButtonReturn:
                    for doc in unsaved {
                        if !(await doc.save()) {
                            self.select(doc.sessionID)
                            return
                        }
                    }
                    saveAllAction()
                case .alertThirdButtonReturn:
                    discardAction()
                default:
                    break
                }
            }
        }
    }

    private static func savePrompt(_ message: String, save: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = "Your changes will be lost if you don’t save them."
        alert.addButton(withTitle: save)
        alert.addButton(withTitle: "Cancel")
        let discard = alert.addButton(withTitle: "Don’t Save")
        discard.keyEquivalent = "d"
        discard.keyEquivalentModifierMask = [.command]
        return alert
    }
}

/// Window-level close guard checking all dirty `.page` and `.editor` tabs in a
/// `WorkspaceTabController` (#904), forwarding all other delegate methods to SwiftUI's delegate.
@MainActor
final class WorkspaceWindowCloseGuard: NSObject, NSWindowDelegate {
    weak var controller: WorkspaceTabController?
    nonisolated(unsafe) private weak var original: NSWindowDelegate?

    init(controller: WorkspaceTabController, original: NSWindowDelegate?) {
        self.controller = controller
        self.original = original
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let controller, controller.hasUnsavedChanges {
            controller.confirmWindowClose(sender)
            return false
        }
        return original?.windowShouldClose?(sender) ?? true
    }

    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || original?.responds(to: selector) == true
    }

    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
        original?.responds(to: selector) == true ? original : nil
    }
}
#endif
