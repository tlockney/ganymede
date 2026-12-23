import CoreGraphics
import Foundation
import Observation

/// Type-erased handle to a live iPad tab's `WKWebView` + coordinator store so
/// `IPadTabStore` stays free of UIKit/WebKit view dependencies and compiles in
/// both `GanymedeTests` (macOS) and `GanymedeTests-iOS` (iOS Simulator).
@MainActor
protocol IPadWebViewRetiring: AnyObject {
    func retire()
}

/// What one iPad `.page` tab opens on its place's server.
enum IPadTabTarget: Codable, Equatable, Hashable {
    /// Start screen on `place`, optionally rooted at a default server folder.
    case blank(place: Place, folder: String? = nil)
    /// Notebook or data file at server-relative `path` on `place`.
    case notebook(path: String, place: Place)
    /// DuckDB console on `folder` with a stable `sessionID` on `place`.
    case console(folder: String, sessionID: UUID, place: Place)
    /// Connected machine landing view on `place`, optionally at `folder`.
    case machine(place: Place, folder: String? = nil)

    var place: Place {
        switch self {
        case .blank(let place, _),
             .notebook(_, let place),
             .console(_, _, let place),
             .machine(let place, _):
            return place
        }
    }

    var isBlankThisDevice: Bool {
        if case .blank(let place, _) = self { return place.isThisDevice }
        return false
    }

    var isMachineLanding: Bool {
        if case .machine = self { return true }
        return false
    }

    var notebookPath: String? {
        if case .notebook(let path, _) = self { return path }
        return nil
    }

    var consoleSessionID: UUID? {
        if case .console(_, let id, _) = self { return id }
        return nil
    }

    /// Normalizes a server-relative path (strips leading/trailing slashes and
    /// collapses repeated slashes). Rejects `.`, `..`, percent-encoded dot
    /// segments (`%2e`), and backslashes (matching `src/lib/launch.ts` and
    /// `Place.relativeMachinePath`), returning `""`.
    static func cleanPath(_ raw: String) -> String {
        guard !raw.contains("\\"), !raw.lowercased().contains("%5c") else { return "" }
        let parts = raw.split(separator: "/").map(String.init)
        for segment in parts {
            let decoded = segment.lowercased().replacingOccurrences(of: "%2e", with: ".")
            if decoded == "." || decoded == ".." {
                return ""
            }
        }
        return parts.joined(separator: "/")
    }

    /// Builds the in-app server URL that loads this target in a `WKWebView`,
    /// matching `src/lib/launch.ts` (`open`, `dir`, `console`, `session`,
    /// `machine`, `machine_name`, `kernels`, `chrome`).
    func pageURL(
        server: URL,
        kernels: String = "server",
        nativeChrome: Bool = true,
        machineName: String? = nil,
        defaultFolder: String = MountedFolders.appFolderName
    ) -> URL {
        guard var parts = URLComponents(url: server, resolvingAgainstBaseURL: false) else {
            return server
        }
        var added: [(String, String)] = [("kernels", kernels)]
        switch self {
        case .blank(let place, let folder):
            let dir = folder.map(Self.cleanPath)
            if let dir, !dir.isEmpty {
                added.append(("dir", dir))
            } else if place.isThisDevice, !defaultFolder.isEmpty {
                added.append(("dir", defaultFolder))
            }
        case .notebook(let path, _):
            let clean = Self.cleanPath(path)
            if !clean.isEmpty {
                added.append(("open", clean))
            }
        case .console(let folder, let sessionID, _):
            let clean = Self.cleanPath(folder)
            added.append(("dir", clean.isEmpty ? defaultFolder : clean))
            added.append(("console", "duckdb"))
            added.append(("session", sessionID.uuidString.lowercased()))
        case .machine(_, let folder):
            let dir = folder.map(Self.cleanPath)
            added.append(("dir", (dir?.isEmpty == false) ? dir! : "/"))
        }

        added += place.pageQuery(name: machineName)
        if nativeChrome {
            added.append(("chrome", "native"))
        }

        let encoded = added.map { name, value in "\(name)=\(Self.encodeQueryValue(value))" }
        parts.percentEncodedQuery = ([parts.percentEncodedQuery].compactMap { $0 } + encoded)
            .filter { !$0.isEmpty }
            .joined(separator: "&")
        return parts.url ?? server
    }

    private static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&+=?")
        return set
    }()

    private static func encodeQueryValue(_ value: String) -> String {
        value.addingPercentEncoding(withAllowedCharacters: queryValueAllowed) ?? value
    }
}

/// Per-tab state for one iPad WebView tab (notebook, DuckDB console, connected
/// machine, or blank start tab). Supports hibernation so background tabs can
/// release their `WKWebView` under pool limits or iOS memory warnings while
/// keeping their strip metadata intact.
@MainActor
@Observable
final class IPadPageTabState: Identifiable {
    let id: UUID
    var target: IPadTabTarget
    let page: PageModel
    /// Whether this tab currently owns a mounted `WKWebView` in `IPadTabHost`.
    var isHydrated: Bool
    /// Monotonic focus counter used for deterministic LRU eviction.
    var lastFocusedAt: Int
    /// Last known notebook/console display title preserved across hibernation.
    var cachedTitle: String?
    /// Last known kernel language preserved across hibernation.
    var cachedLanguage: String?
    /// Whether the notebook last showed editable cells, not the journal and
    /// not read-only (#839), kept across hibernation (#1211): a notebook
    /// reopens in the view it was left in. Nil until it has opened.
    var cachedEditsCells: Bool?
    /// Last known machine display name preserved across hibernation.
    var cachedMachineName: String?
    /// Optional live `WKWebView` store owned while hydrated (iOS only).
    @ObservationIgnored var webViewStore: (any IPadWebViewRetiring)?
    /// The `Place` this tab's live WebView was created with. Changing places
    /// retires any existing WebView so handlers match the new place.
    @ObservationIgnored var loadedPlace: Place
    /// The initial target the current `WKWebView` was loaded with, kept
    /// separate from `target` so in-place `open` / `new-notebook` / `rename`
    /// commands inside an already-live page never trigger a redundant full
    /// page reload. Refreshed on re-hydration, server restart, or termination
    /// reload.
    @ObservationIgnored var loadedTarget: IPadTabTarget
    /// Server-relative path whose `open` is currently in flight (either via
    /// launch URL or an in-place `open` command), preventing an initial blank
    /// `PageState` from wiping `target` back to `.blank` before the file opens.
    @ObservationIgnored var pendingOpenPath: String?

    init(
        id: UUID = UUID(),
        target: IPadTabTarget,
        page: PageModel? = nil,
        isHydrated: Bool = true,
        lastFocusedAt: Int = 0,
        cachedTitle: String? = nil,
        cachedLanguage: String? = nil,
        cachedMachineName: String? = nil,
        cachedEditsCells: Bool? = nil
    ) {
        self.id = id
        self.target = target
        self.page = page ?? PageModel()
        self.isHydrated = isHydrated
        self.lastFocusedAt = lastFocusedAt
        self.cachedTitle = cachedTitle
        self.cachedLanguage = cachedLanguage
        self.cachedMachineName = cachedMachineName
        self.cachedEditsCells = cachedEditsCells
        self.loadedPlace = target.place
        self.loadedTarget = target
        self.pendingOpenPath = target.notebookPath
    }

    var place: Place { target.place }

    /// Synchronizes `target` and cached strip metadata from live `page.state`.
    func syncFromPageState(machineName: String? = nil) {
        if let machineName, !machineName.isEmpty {
            cachedMachineName = machineName
        }
        let state = page.state
        if (state.hasNotebook || state.showsData), let rawPath = state.path, !rawPath.isEmpty {
            let clean = IPadTabTarget.cleanPath(rawPath)
            if !clean.isEmpty {
                pendingOpenPath = nil
                switch target {
                case .notebook(let existing, let p) where existing == clean && p == place:
                    break
                default:
                    target = .notebook(path: clean, place: place)
                    cachedEditsCells = nil
                }
            }
            if state.hasNotebook {
                if let title = state.title, !title.isEmpty {
                    cachedTitle = title
                }
                if let lang = state.kernelLanguage, !lang.isEmpty {
                    cachedLanguage = lang
                }
                if state.notebookHasOpened {
                    cachedEditsCells = state.editsCells
                }
            } else {
                // Data files (.csv, .parquet, .json) don't carry notebook titles or kernels.
                cachedTitle = nil
                cachedLanguage = nil
                cachedEditsCells = nil
            }
        } else if let console = state.console {
            pendingOpenPath = nil
            let folder: String = switch target {
            case .console(let existing, _, _): existing
            case .blank(_, let f), .machine(_, let f): f.map(IPadTabTarget.cleanPath) ?? (place.isThisDevice ? MountedFolders.appFolderName : "")
            case .notebook: place.isThisDevice ? MountedFolders.appFolderName : ""
            }
            let sessionID = UUID(uuidString: console.id) ?? target.consoleSessionID ?? id
            target = .console(folder: folder, sessionID: sessionID, place: place)
            if !console.name.isEmpty {
                cachedTitle = console.name
            }
            cachedLanguage = "sql"
            cachedEditsCells = nil
        } else if page.ready,
                  !state.hasNotebook,
                  !state.showsData,
                  state.console == nil,
                  page.pendingCount == 0,
                  pendingOpenPath == nil {
            if case .notebook(_, let p) = target {
                target = p.isMachine ? .machine(place: p, folder: nil) : .blank(place: p, folder: nil)
                cachedTitle = nil
                cachedLanguage = nil
                cachedEditsCells = nil
            }
        }
    }

    /// Whether the reference's Insert can go to this tab (#1186, #1211): a
    /// live notebook whose page takes the example, or a sleeping notebook
    /// whose remembered kernel language is TypeScript and that wasn't left
    /// in the journal or read-only. Waking it opens the notebook, and the
    /// insert waits for that (`commandWhenNotebookOpens`), which answers
    /// false if the notebook opens taking no edits after all.
    var takesReferenceExample: Bool {
        if isHydrated { return page.state.takesReferenceExample }
        guard target.notebookPath != nil, cachedEditsCells != false else { return false }
        return PageState.isReferenceExampleLanguage(cachedLanguage)
    }

    /// Releases the live `WKWebView` while keeping the tab and its metadata in
    /// the strip so tapping it later reloads cleanly.
    func hibernate() {
        syncFromPageState()
        retireWebView()
        page.forgetPage()
        loadedTarget = target
        pendingOpenPath = target.notebookPath
        isHydrated = false
    }

    /// Stops and detaches any live `WKWebView` held by this tab.
    func retireWebView() {
        webViewStore?.retire()
        webViewStore = nil
    }
}

/// Per-tab state for one text file open in the iPad tab strip.
@MainActor
@Observable
final class IPadEditorTabState: Identifiable {
    let id: UUID
    var request: EditorRequest
    let place: Place
    let document: EditorDocument

    init(
        id: UUID = UUID(),
        request: EditorRequest,
        document: EditorDocument
    ) {
        self.id = id
        self.request = request
        self.place = request.machine.map(Place.machine) ?? .thisDevice
        self.document = document
    }
}

/// Per-tab state for the bundled API reference on iPad (#1160). It holds no
/// document and no kernel: `page` and `anchor` say where the reference opens,
/// and `place` keeps the scene's place while the tab is selected, so the
/// sidebar goes on listing the folder it listed.
@MainActor
@Observable
final class IPadReferenceTabState: Identifiable {
    let id: UUID
    /// The reference page to open, or nil for the reference's own start.
    var page: String?
    /// The heading to scroll to in `page`, when one was picked.
    var anchor: String?
    /// The place the scene was on when the tab opened; nothing in the
    /// reference belongs to a place, but the sidebar does. It moves to
    /// `.thisDevice` if that machine goes away (#1160).
    var place: Place
    /// Bumped by every pick, even one that names the page and anchor the tab
    /// already shows (#1160). The page navigates itself with `pushState` and
    /// scrolling, so the URL alone cannot say whether a pick needs acting on.
    var requestToken: Int

    init(
        id: UUID = UUID(),
        page: String? = nil,
        anchor: String? = nil,
        place: Place = .thisDevice
    ) {
        self.id = id
        self.page = page
        self.anchor = anchor
        self.place = place
        self.requestToken = 0
    }

    /// Where the tab is, as `page#anchor` (either may be empty): the value
    /// the reference view exposes to accessibility (#1187).
    var locationDescription: String { "\(page ?? "")#\(anchor ?? "")" }

    /// Points the tab at `page`/`anchor` and asks the web view to navigate
    /// there — loading the page again when that is where it already was.
    func retarget(page: String?, anchor: String?) {
        self.page = page
        self.anchor = anchor
        requestToken &+= 1
    }

    /// Records where the page the user browsed to is (#1180), so relaunch
    /// restores it (the iPad has no detach or merge). Unlike `retarget` it leaves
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
}

/// Uniform session entry held by `IPadTabStore`.
struct IPadTabSession: Identifiable {
    enum Payload {
        case page(IPadPageTabState)
        case editor(IPadEditorTabState)
        case reference(IPadReferenceTabState)
    }

    let id: UUID
    let payload: Payload

    init(_ page: IPadPageTabState) {
        self.id = page.id
        self.payload = .page(page)
    }

    init(_ editor: IPadEditorTabState) {
        self.id = editor.id
        self.payload = .editor(editor)
    }

    init(_ reference: IPadReferenceTabState) {
        self.id = reference.id
        self.payload = .reference(reference)
    }

    var pageTab: IPadPageTabState? {
        if case .page(let tab) = payload { return tab }
        return nil
    }

    var editorTab: IPadEditorTabState? {
        if case .editor(let tab) = payload { return tab }
        return nil
    }

    var referenceTab: IPadReferenceTabState? {
        if case .reference(let tab) = payload { return tab }
        return nil
    }

    @MainActor
    var place: Place {
        switch payload {
        case .page(let tab): return tab.place
        case .editor(let tab): return tab.place
        case .reference(let tab): return tab.place
        }
    }

    @MainActor
    var group: WorkspaceTabGroup {
        switch payload {
        case .page(let tab):
            return tab.target.isMachineLanding ? .environment : .document
        case .editor, .reference:
            return .document
        }
    }

    @MainActor
    var isBlankStartTab: Bool {
        guard let pageTab else { return false }
        return pageTab.target.isBlankThisDevice
            && !pageTab.page.state.hasNotebook
            && !pageTab.page.state.showsData
            && pageTab.page.state.console == nil
    }

    @MainActor
    var isDirty: Bool {
        switch payload {
        case .page(let tab): return tab.page.state.dirty
        case .editor(let tab): return tab.document.dirty
        case .reference: return false
        }
    }
}

/// View-independent description of one tab rendered by `IPadTabStrip`.
struct IPadTabDescriptor: Identifiable, Equatable {
    let id: UUID
    var kind: WorkspaceTabKind
    var title: String
    var badge: TabLanguageBadge?
    var kernelKind: HeaderStatus.ChipKind?
    var kernelLabel: String?
    var machineSymbol: String
    var isSelected: Bool
    var isCloseable: Bool
    var isDirty: Bool
    var isHydrated: Bool
    var isRunning: Bool

    var group: WorkspaceTabGroup {
        switch kind {
        case .notebook, .editor, .reference: .document
        case .machine, .terminal: .environment
        }
    }

    var topEdgeTone: WorkspaceTabTone {
        switch kind {
        case .notebook, .editor: .orange
        case .machine: .blue
        case .terminal, .reference: .neutral
        }
    }

    var accessibilityLabel: String {
        switch kind {
        case .notebook: title
        case .machine: "Machine \(title)"
        case .terminal: "Terminal \(title)"
        case .editor: "File \(title)"
        case .reference: title
        }
    }

    var accessibilityValue: String {
        if let kernelLabel { return kernelLabel }
        if isRunning { return "Kernel running" }
        if isDirty { return "Unsaved edits" }
        return ""
    }
}

/// Serializable snapshot of an iPad scene's open tabs and selected index for
/// `@SceneStorage("ipad.tabs")`.
struct IPadRestorableTabSet: Codable, Equatable {
    enum SavedTab: Codable, Equatable {
        /// `editsCells` is the tab's `cachedEditsCells` (#1211), so a
        /// sleeping notebook left in the journal or read-only stays out of
        /// Insert's reach after a relaunch; absent from older builds' JSON.
        case page(
            target: IPadTabTarget,
            title: String?,
            language: String?,
            machineName: String?,
            editsCells: Bool? = nil
        )
        case editor(request: EditorRequest)
        /// The bundled API reference (#1160): the page and heading it showed.
        /// Nothing in it belongs to a place, so the tab reopens on this device.
        case reference(page: String?, anchor: String?)
    }

    var tabs: [SavedTab]
    var selectedIndex: Int

    init(tabs: [SavedTab], selectedIndex: Int) {
        self.tabs = tabs
        self.selectedIndex = selectedIndex
    }

    var clampedSelectedIndex: Int {
        guard !tabs.isEmpty else { return 0 }
        return max(0, min(selectedIndex, tabs.count - 1))
    }

    func encoded() -> String {
        guard !tabs.isEmpty, let data = try? JSONEncoder().encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Decodes from `@SceneStorage` JSON one tab at a time, as the Mac's
    /// `RestorableTabSet` does, through `LenientTabRestoration` (#1160): a
    /// tab of a kind a future build adds and this one doesn't know is
    /// dropped, and the rest, with the selection moved to a surviving tab,
    /// still restore. That covers a downgrade to this build; v0.19.0 and
    /// earlier still decode the set strictly, so they lose all of it then.
    init?(saved: String) {
        guard let restored: LenientTabRestoration.Restored<SavedTab> =
                LenientTabRestoration.decode(saved) else { return nil }
        self = IPadRestorableTabSet(tabs: restored.tabs, selectedIndex: restored.selectedIndex)
    }
}

/// Per-scene iPad tab store managing real multi-WebView tabs (notebooks,
/// DuckDB consoles, connected machines, and text files) with a bounded LRU
/// live WebView pool and iOS memory-warning hibernation.
@MainActor
@Observable
final class IPadTabStore {
    static let defaultMaxLiveWebViews = 4

    /// Live scene stores tracked weakly so folder removal (`AppModel.requestRemoveFolder`)
    /// can evict open and hibernated tabs under a removed mount across scenes.
    private static let liveStores = NSHashTable<IPadTabStore>.weakObjects()

    /// Closes open and hibernated `.thisDevice` tabs under `mountName` across
    /// every live iPad scene store.
    static func evictAllThisDevice(under mountName: String) {
        for store in liveStores.allObjects {
            store.handleMountRemoved(mountName)
        }
    }

    /// Selects the tab, in whichever live scene, that shows `page`; false when
    /// no tab does (a hibernated tab's page has no web view) (#1391).
    @discardableResult
    static func selectTab(owning page: PageModel) -> Bool {
        for store in liveStores.allObjects {
            if let session = store.sessions.first(where: { $0.pageTab?.page === page }) {
                store.select(session.id)
                return true
            }
        }
        return false
    }

    /// Whether an iOS `WKWebView` should register the `openTab` bridge handler:
    /// enabled on iPad with native chrome whenever `openFile` is allowed, and
    /// disabled on iPhone (#1082).
    static func shouldRegisterOpenTabHandler(
        isPhone: Bool,
        drawsNativeChrome: Bool,
        handlerNames: [String]
    ) -> Bool {
        !isPhone && drawsNativeChrome && handlerNames.contains("openFile")
    }

    let maxLiveWebViews: Int
    private(set) var sessions: [IPadTabSession]
    private(set) var selectedID: UUID

    @ObservationIgnored private var focusClock = 1
    @ObservationIgnored private let pageModelFactory: @MainActor () -> PageModel
    @ObservationIgnored private let editorDocumentFactory: @MainActor (EditorRequest) -> EditorDocument

    init(
        maxLiveWebViews: Int = IPadTabStore.defaultMaxLiveWebViews,
        initialTarget: IPadTabTarget = .blank(place: .thisDevice, folder: nil),
        pageModelFactory: @escaping @MainActor () -> PageModel = { PageModel() },
        editorDocumentFactory: @escaping @MainActor (EditorRequest) -> EditorDocument
    ) {
        self.maxLiveWebViews = max(1, maxLiveWebViews)
        self.pageModelFactory = pageModelFactory
        self.editorDocumentFactory = editorDocumentFactory
        let first = IPadPageTabState(
            target: initialTarget,
            page: pageModelFactory(),
            isHydrated: true,
            lastFocusedAt: 1
        )
        self.sessions = [IPadTabSession(first)]
        self.selectedID = first.id
        Self.liveStores.add(self)
    }

    // MARK: - Active Tab Queries

    /// Whether the toolbar shows the notebook's controls (Run, Share, trust,
    /// access, journal picker, inspector, the More menu's notebook items) for
    /// the `selected` tab: not on the reference tab, which has no notebook.
    static func showsNotebookControls(selected: IPadTabSession?) -> Bool {
        selected?.referenceTab == nil
    }

    var selectedSession: IPadTabSession? {
        sessions.first { $0.id == selectedID } ?? sessions.first
    }

    var activePageTab: IPadPageTabState? {
        selectedSession?.pageTab
    }

    /// Whether replacing the tabs would discard something of the person's: a
    /// tab with unsaved edits, or a page they have run a command on (#1225).
    var holdsPersonsWork: Bool {
        sessions.contains { $0.isDirty || $0.pageTab?.page.usedByPerson == true }
    }

    var activeEditorTab: IPadEditorTabState? {
        selectedSession?.editorTab
    }

    var activeReferenceTab: IPadReferenceTabState? {
        selectedSession?.referenceTab
    }

    var activePlace: Place {
        selectedSession?.place ?? .thisDevice
    }

    var allPageTabs: [IPadPageTabState] {
        sessions.compactMap(\.pageTab)
    }

    var allEditorTabs: [IPadEditorTabState] {
        sessions.compactMap(\.editorTab)
    }

    /// The tab Insert into notebook goes to (#1186): the scene's most recently
    /// focused page tab whose notebook edits cells in TypeScript, the
    /// language the reference's examples are written in. The
    /// reference and editor tabs take no insert, and with no such notebook
    /// there is none — Insert stays disabled.
    func referenceInsertTarget() -> UUID? {
        allPageTabs
            .filter(\.takesReferenceExample)
            .max(by: { $0.lastFocusedAt < $1.lastFocusedAt })?
            .id
    }

    /// The notebook the reference tab's Insert goes to (#1186), resolved when
    /// it runs so it follows tabs opening, closing and focusing.
    func referenceInsertPage() -> PageModel? {
        guard let id = referenceInsertTarget() else { return nil }
        return allPageTabs.first { $0.id == id }?.page
    }

    /// Shows the notebook that took the reference's Insert (#1186).
    func showReferenceInsertedPage() {
        guard let id = referenceInsertTarget() else { return }
        select(id)
    }

    /// Wakes the reference's Insert target if the iPad put it to sleep
    /// (#1211), without selecting it: its notebook loads behind the reference
    /// tab, the insert waits for it, and the tab shows only if it took the
    /// example. The pool makes room by putting another tab to sleep, never
    /// the one just woken, even when every other live tab is dirty or busy.
    func wakeReferenceInsertTarget() {
        guard let id = referenceInsertTarget(),
              let tab = allPageTabs.first(where: { $0.id == id }),
              !tab.isHydrated
        else { return }
        hydrate(tab)
        evictIfNeeded(sparing: id)
    }

    /// The reference tab's example wiring (#1186), which `IPadTabHost` hands
    /// to `APIReferenceView`: Insert goes to the scene's most recently focused
    /// TypeScript notebook tab, waking it first (#1211), and the view then
    /// shows that notebook.
    var referenceExampleInsertion: (
        insertTarget: () -> PageModel?,
        prepareInsert: () -> Void,
        onInserted: () -> Void
    ) {
        (
            insertTarget: { [weak self] in self?.referenceInsertPage() },
            prepareInsert: { [weak self] in self?.wakeReferenceInsertTarget() },
            onInserted: { [weak self] in self?.showReferenceInsertedPage() }
        )
    }

    var livePageTabs: [IPadPageTabState] {
        allPageTabs.filter(\.isHydrated)
    }

    var hydratedCount: Int {
        livePageTabs.count
    }

    /// All open local text file paths (for `OpenTextFiles.shared`).
    var openThisDeviceEditorPaths: [String] {
        Array(Set(allEditorTabs.compactMap { $0.request.thisDevicePath })).sorted()
    }

    /// Whether the tab strip should be visible for the current scene state.
    /// Shows whenever more than one tab exists, or the single tab is not a
    /// blank this-device start screen.
    var showsTabStrip: Bool {
        if sessions.count > 1 { return true }
        guard let only = sessions.first else { return false }
        return !only.isBlankStartTab
    }

    /// Whether `id` can be closed. A lone blank start tab cannot be closed
    /// into nothingness; closing the last real tab resets cleanly to a blank
    /// start tab.
    func canClose(id: UUID) -> Bool {
        guard let session = sessions.first(where: { $0.id == id }) else { return false }
        if sessions.count == 1, session.isBlankStartTab {
            return false
        }
        return true
    }

    var canCloseActiveTab: Bool {
        canClose(id: selectedID)
    }

    func session(id: UUID) -> IPadTabSession? {
        sessions.first { $0.id == id }
    }

    // MARK: - Selection & Navigation

    func select(_ id: UUID) {
        guard let session = sessions.first(where: { $0.id == id }) else { return }
        selectedID = session.id
        if let pageTab = session.pageTab {
            hydrate(pageTab)
            evictIfNeeded()
        }
    }

    func selectNext() {
        guard sessions.count > 1,
              let index = sessions.firstIndex(where: { $0.id == selectedID })
        else { return }
        let next = sessions[(index + 1) % sessions.count]
        select(next.id)
    }

    func selectPrevious() {
        guard sessions.count > 1,
              let index = sessions.firstIndex(where: { $0.id == selectedID })
        else { return }
        let prev = sessions[(index - 1 + sessions.count) % sessions.count]
        select(prev.id)
    }

    /// Selects a page tab of this device, opening one if there is none, for
    /// a parked link to be delivered to (#1225): a text file's tab and the
    /// reference's have no page.
    func showThisDevicePageTab() {
        if let active = activePageTab, active.place.isThisDevice { return }
        if let recent = allPageTabs
            .filter({ $0.place.isThisDevice })
            .max(by: { $0.lastFocusedAt < $1.lastFocusedAt }) {
            select(recent.id)
        } else {
            openBlankTab(place: .thisDevice)
        }
    }

    // MARK: - Opening Tabs

    /// Opens `path` on `place` in a new tab (or focuses an existing tab already
    /// showing it when `reuseExisting` is true). Reuses the active blank start
    /// tab on the same place instead of leaving an unused blank tab behind.
    @discardableResult
    func openNotebook(
        path rawPath: String,
        place: Place,
        machineName: String? = nil,
        reuseExisting: Bool = true
    ) -> UUID {
        let clean = IPadTabTarget.cleanPath(rawPath)
        guard !clean.isEmpty else {
            return openBlankTab(place: place, machineName: machineName)
        }

        if reuseExisting, let existing = findPageTab(notebookPath: clean, place: place) {
            select(existing.id)
            return existing.id
        }

        if let active = activePageTab,
           active.place == place,
           !active.page.state.hasNotebook,
           !active.page.state.showsData,
           active.page.state.console == nil,
           active.pendingOpenPath == nil,
           (active.target.isBlankThisDevice || active.target.isMachineLanding) {
            let nextTarget = IPadTabTarget.notebook(path: clean, place: place)
            active.target = nextTarget
            active.pendingOpenPath = clean
            if let machineName { active.cachedMachineName = machineName }
            if active.isHydrated && (active.page.ready || active.webViewStore != nil) {
                active.page.run("open", arg: clean)
            } else {
                active.loadedTarget = nextTarget
            }
            hydrate(active)
            evictIfNeeded()
            return active.id
        }

        let tab = IPadPageTabState(
            target: .notebook(path: clean, place: place),
            page: pageModelFactory(),
            isHydrated: true,
            lastFocusedAt: nextFocusStamp(),
            cachedMachineName: machineName
        )
        insertSession(IPadTabSession(tab))
        selectedID = tab.id
        evictIfNeeded()
        return tab.id
    }

    /// Creates a new notebook in `folder` on `place`: reuses an empty blank
    /// tab on the same place if active, otherwise opens a new tab and queues
    /// `new-notebook` so the currently open notebook stays untouched.
    @discardableResult
    func openNewNotebook(
        in rawFolder: String,
        place: Place,
        machineName: String? = nil
    ) -> UUID {
        let cleanFolder = IPadTabTarget.cleanPath(rawFolder)
        let folder = cleanFolder.isEmpty && place.isThisDevice ? MountedFolders.appFolderName : cleanFolder
        if let active = activePageTab,
           active.place == place,
           !active.page.state.hasNotebook,
           !active.page.state.showsData,
           active.page.state.console == nil,
           active.pendingOpenPath == nil,
           (active.target.isBlankThisDevice || active.target.isMachineLanding) {
            hydrate(active)
            active.page.run("new-notebook", arg: folder)
            evictIfNeeded()
            return active.id
        }
        let id = openBlankTab(place: place, folder: folder, machineName: machineName)
        if let tab = allPageTabs.first(where: { $0.id == id }) {
            tab.page.run("new-notebook", arg: folder)
        }
        return id
    }

    /// Opens a DuckDB console tab on `folder` (focusing an existing console
    /// with the same `sessionID` when `reuseExisting` is true).
    @discardableResult
    func openConsole(
        folder rawFolder: String = MountedFolders.appFolderName,
        sessionID: UUID? = nil,
        place: Place = .thisDevice,
        reuseExisting: Bool = true
    ) -> UUID {
        let cleanFolder = IPadTabTarget.cleanPath(rawFolder)
        let folder = cleanFolder.isEmpty && place.isThisDevice ? MountedFolders.appFolderName : cleanFolder

        if reuseExisting, let sessionID,
           let existing = allPageTabs.first(where: { $0.place == place && $0.target.consoleSessionID == sessionID }) {
            select(existing.id)
            return existing.id
        }

        let resolvedID = sessionID ?? UUID()
        let tab = IPadPageTabState(
            target: .console(folder: folder, sessionID: resolvedID, place: place),
            page: pageModelFactory(),
            isHydrated: true,
            lastFocusedAt: nextFocusStamp(),
            cachedLanguage: "sql"
        )
        insertSession(IPadTabSession(tab))
        selectedID = tab.id
        evictIfNeeded()
        return tab.id
    }

    /// Opens or focuses a connected machine tab, or focuses this device's most
    /// recent tab (creating a blank tab if none exists).
    @discardableResult
    func openPlace(
        _ place: Place,
        folder: String? = nil,
        machineName: String? = nil,
        reuseExisting: Bool = true
    ) -> UUID {
        if place.isThisDevice {
            if reuseExisting {
                // Not the reference tab: it keeps a place but isn't this
                // device's page, so picking This iPad from it lands on a page.
                if let active = selectedSession, active.place.isThisDevice, active.referenceTab == nil {
                    return active.id
                }
                if let recentLocal = allPageTabs
                    .filter({ $0.place.isThisDevice })
                    .max(by: { $0.lastFocusedAt < $1.lastFocusedAt }) {
                    select(recentLocal.id)
                    return recentLocal.id
                }
                if let anyLocal = sessions.first(where: {
                    $0.place.isThisDevice && $0.referenceTab == nil
                }) {
                    select(anyLocal.id)
                    return anyLocal.id
                }
            }
            return openBlankTab(place: .thisDevice, folder: folder)
        }

        if reuseExisting {
            if let landing = allPageTabs.first(where: { $0.place == place && $0.target.isMachineLanding }) {
                select(landing.id)
                return landing.id
            }
            if let existing = allPageTabs
                .filter({ $0.place == place })
                .max(by: { $0.lastFocusedAt < $1.lastFocusedAt }) {
                select(existing.id)
                return existing.id
            }
        }

        let tab = IPadPageTabState(
            target: .machine(place: place, folder: folder),
            page: pageModelFactory(),
            isHydrated: true,
            lastFocusedAt: nextFocusStamp(),
            cachedMachineName: machineName
        )
        sessions.append(IPadTabSession(tab))
        selectedID = tab.id
        evictIfNeeded()
        return tab.id
    }

    /// Opens or focuses a text file tab in the document group.
    @discardableResult
    func openEditor(request: EditorRequest, reuseExisting: Bool = true) -> UUID {
        if reuseExisting,
           let existing = allEditorTabs.first(where: { $0.request == request }) {
            select(existing.id)
            return existing.id
        }
        let doc = editorDocumentFactory(request)
        let tab = IPadEditorTabState(request: request, document: doc)
        insertSession(IPadTabSession(tab))
        selectedID = tab.id
        return tab.id
    }

    /// Opens the scene's API reference tab at `page`, scrolled to `anchor`,
    /// creating it the first time and reusing it after (#1160): picking
    /// another page or entry replaces what it shows rather than stacking
    /// tabs, and bumps its request token even when the pick names the same
    /// page and anchor. `nil` for both — Help › API Reference, or Settings ›
    /// Help — leaves the page it shows alone and only selects it.
    @discardableResult
    func openReference(page: String?, anchor: String? = nil) -> UUID {
        if let existing = sessions.first(where: { $0.referenceTab != nil }),
           let tab = existing.referenceTab {
            if page != nil || anchor != nil {
                tab.retarget(page: page, anchor: anchor)
            }
            // The tab follows the scene's place, so selecting it doesn't
            // switch the scene back to the place it was first opened on.
            tab.place = activePlace
            select(existing.id)
            return existing.id
        }
        let tab = IPadReferenceTabState(page: page, anchor: anchor, place: activePlace)
        insertSession(IPadTabSession(tab))
        selectedID = tab.id
        return tab.id
    }

    /// Opens a fresh blank start tab (for `⌘T` or creating a new notebook in a
    /// new tab).
    @discardableResult
    func openBlankTab(
        place: Place = .thisDevice,
        folder: String? = nil,
        machineName: String? = nil
    ) -> UUID {
        let target: IPadTabTarget = place.isMachine
            ? .machine(place: place, folder: folder)
            : .blank(place: place, folder: folder)
        let tab = IPadPageTabState(
            target: target,
            page: pageModelFactory(),
            isHydrated: true,
            lastFocusedAt: nextFocusStamp(),
            cachedMachineName: machineName
        )
        if target.isMachineLanding {
            sessions.append(IPadTabSession(tab))
        } else {
            insertSession(IPadTabSession(tab))
        }
        selectedID = tab.id
        evictIfNeeded()
        return tab.id
    }

    // MARK: - Closing Tabs

    /// Unconditionally closes `id` and retires any live WebView. Callers check
    /// unsaved edits (`SwitchSaveCoordinator` / editor save dialog) before
    /// invoking this.
    func closeTab(_ id: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        if sessions.count == 1 {
            if sessions[0].isBlankStartTab { return }
            sessions[0].pageTab?.retireWebView()
            let replacement = IPadPageTabState(
                target: .blank(place: .thisDevice, folder: nil),
                page: pageModelFactory(),
                isHydrated: true,
                lastFocusedAt: nextFocusStamp()
            )
            sessions = [IPadTabSession(replacement)]
            selectedID = replacement.id
            return
        }

        let removed = sessions.remove(at: index)
        removed.pageTab?.retireWebView()

        if selectedID == id {
            let nextIndex = min(index, sessions.count - 1)
            selectedID = sessions[nextIndex].id
            if let pageTab = sessions[nextIndex].pageTab {
                hydrate(pageTab)
                evictIfNeeded()
            }
        }
    }

    /// Closes every tab except `keptID`. Callers guard dirty tabs first.
    func closeOtherTabs(keeping keptID: UUID) {
        guard let kept = sessions.first(where: { $0.id == keptID }) else { return }
        for session in sessions where session.id != keptID {
            session.pageTab?.retireWebView()
        }
        sessions = [kept]
        selectedID = kept.id
        if let pageTab = kept.pageTab {
            hydrate(pageTab)
        }
    }

    /// Hibernates and retires every live WebView cleanly so `isHydrated`,
    /// `PageModel`, and `loadedTarget` remain consistent if any tab is later
    /// re-hydrated.
    func retireAll() {
        for tab in allPageTabs {
            tab.hibernate()
        }
    }

    // MARK: - LRU WebView Pool & Memory Pressure

    /// Hibernates background page tabs so no more than `maxLiveWebViews` stay
    /// hydrated. Never evicts the selected tab, `sparing` (a tab woken in
    /// the background, #1211) or tabs with unsaved edits; evicts idle tabs
    /// before busy tabs in oldest-focused order.
    func evictIfNeeded(sparing: UUID? = nil) {
        while hydratedCount > maxLiveWebViews {
            let candidates = livePageTabs.filter { tab in
                tab.id != selectedID && tab.id != sparing && !tab.page.state.dirty
            }
            guard let victim = candidates.min(by: { lhs, rhs in
                let lhsBusy = lhs.page.state.isBusy
                let rhsBusy = rhs.page.state.isBusy
                if lhsBusy != rhsBusy { return !lhsBusy }
                return lhs.lastFocusedAt < rhs.lastFocusedAt
            }) else {
                return
            }
            victim.hibernate()
        }
    }

    /// Releases all background `WKWebView`s in response to an iOS memory
    /// warning, preserving dirty tabs by default so unsaved edits aren't lost.
    func hibernateBackgroundTabs(preservingDirty: Bool = true) {
        for tab in livePageTabs where tab.id != selectedID {
            if preservingDirty && tab.page.state.dirty { continue }
            tab.hibernate()
        }
    }

    /// Marks a terminated background tab hibernated so foregrounding only
    /// reloads the active tab instead of stampeding every background WebView.
    func noteWebContentProcessTerminated(tabID: UUID) {
        guard tabID != selectedID,
              let tab = allPageTabs.first(where: { $0.id == tabID }),
              !tab.page.state.dirty
        else { return }
        tab.hibernate()
    }

    /// Refreshes `loadedTarget` from live state before an active or dirty tab
    /// reloads after WebContent process termination so in-place opens, new
    /// notebooks, and renames reload their current document instead of a stale
    /// blank or old path.
    func prepareTabForReload(tabID: UUID) {
        guard let tab = allPageTabs.first(where: { $0.id == tabID }) else { return }
        tab.syncFromPageState()
        tab.loadedTarget = tab.target
        tab.pendingOpenPath = tab.target.notebookPath
    }

    /// Resets every page tab's `PageModel` and refreshes `loadedTarget` when
    /// the in-app server restarts so reloaded tabs reopen their current
    /// notebook, data file, or console rather than a stale initial target.
    func resetForServerStart(_ start: Int) {
        for tab in allPageTabs {
            tab.syncFromPageState()
            tab.loadedTarget = tab.target
            tab.pendingOpenPath = tab.target.notebookPath
            tab.page.reset(forStart: start)
        }
    }

    /// Returns live hydrated page tabs that should save when the scene enters
    /// `.background`: every ready dirty live tab plus the ready active page tab.
    func pageTabsForBackgroundSave(requireWebView: Bool = true) -> [IPadPageTabState] {
        livePageTabs.filter { tab in
            guard tab.page.ready else { return false }
            if requireWebView && tab.page.webView == nil { return false }
            return tab.page.state.dirty || tab.id == selectedID
        }
    }

    // MARK: - File System & Place Synchronization

    /// Whether any open tab (active or background, notebook/data or editor) on
    /// `place` holds a file at or inside `serverPath`.
    func hasOpenPath(_ serverPath: String, in place: Place) -> Bool {
        let clean = IPadTabTarget.cleanPath(serverPath)
        guard !clean.isEmpty else { return false }
        return sessions.contains { session in
            guard session.place == place else { return false }
            switch session.payload {
            case .page(let tab):
                if let p = tab.page.state.path ?? tab.target.notebookPath,
                   FolderEntry.path(p, isAt: clean) {
                    return true
                }
                if case .console(let folder, _, _) = tab.target,
                   FolderEntry.path(folder, isAt: clean) {
                    return true
                }
                return false
            case .editor(let tab):
                return FolderEntry.path(tab.request.path, isAt: clean)
            case .reference:
                return false
            }
        }
    }

    /// Whether any dirty open tab on `place` holds a file at or inside `serverPath`.
    func hasDirtyOpenPath(_ serverPath: String, in place: Place) -> Bool {
        let clean = IPadTabTarget.cleanPath(serverPath)
        guard !clean.isEmpty else { return false }
        return sessions.contains { session in
            guard session.place == place, session.isDirty else { return false }
            switch session.payload {
            case .page(let tab):
                let p = tab.page.state.path ?? tab.target.notebookPath
                return FolderEntry.path(p, isAt: clean)
            case .editor(let tab):
                return FolderEntry.path(tab.request.path, isAt: clean)
            case .reference:
                return false
            }
        }
    }

    /// Updates open and hibernated tabs after a sidebar rename (`to != nil`)
    /// or delete (`to == nil`) on `place`.
    func handleFileMoved(from rawFrom: String, to rawTo: String?, in place: Place, at: Date = Date()) {
        let from = IPadTabTarget.cleanPath(rawFrom)
        let to = rawTo.map(IPadTabTarget.cleanPath)
        guard !from.isEmpty else { return }
        if rawTo != nil, to?.isEmpty == true { return }

        let moveArg = PageState.fileMoved(from: from, to: to, at: at)
        var toClose: [UUID] = []

        for session in sessions where session.place == place {
            switch session.payload {
            case .page(let tab):
                if tab.isHydrated {
                    tab.page.run("file-moved", arg: moveArg)
                }
                if case .console(let folder, let sessionID, _) = tab.target {
                    if let to {
                        if let moved = FolderEntry.path(folder, movedFrom: from, to: to) {
                            let cleanMoved = IPadTabTarget.cleanPath(moved)
                            if !cleanMoved.isEmpty {
                                tab.target = .console(folder: cleanMoved, sessionID: sessionID, place: place)
                            }
                        }
                    } else if FolderEntry.path(folder, isAt: from) {
                        toClose.append(tab.id)
                    }
                    continue
                }
                let currentPath = tab.page.state.path ?? tab.target.notebookPath
                if let to {
                    if let moved = FolderEntry.path(currentPath, movedFrom: from, to: to) {
                        let cleanMoved = IPadTabTarget.cleanPath(moved)
                        if !cleanMoved.isEmpty {
                            tab.target = .notebook(path: cleanMoved, place: place)
                            tab.pendingOpenPath = cleanMoved
                            if tab.isHydrated {
                                tab.page.run("open", arg: cleanMoved)
                            } else {
                                tab.loadedTarget = tab.target
                            }
                        }
                    }
                } else if FolderEntry.path(currentPath, isAt: from) {
                    toClose.append(tab.id)
                }
            case .editor(let tab):
                if let to {
                    if let moved = FolderEntry.path(tab.request.path, movedFrom: from, to: to) {
                        let cleanMoved = IPadTabTarget.cleanPath(moved)
                        if !cleanMoved.isEmpty {
                            tab.request = EditorRequest(path: cleanMoved, machine: tab.request.machine)
                            tab.document.relocate(to: cleanMoved)
                        }
                    }
                } else if FolderEntry.path(tab.request.path, isAt: from) {
                    toClose.append(tab.id)
                }
            case .reference:
                // The reference is bundled: no file of the folder's is in it.
                continue
            }
        }

        for id in toClose {
            closeTab(id)
        }
    }

    /// Closes open and hibernated `.thisDevice` tabs (notebooks, data files,
    /// consoles, and text editors) under a removed mounted folder.
    func handleMountRemoved(_ rawMountName: String) {
        let mountName = IPadTabTarget.cleanPath(rawMountName)
        guard !mountName.isEmpty else { return }
        var doomed: [UUID] = []
        for session in sessions where session.place.isThisDevice {
            switch session.payload {
            case .page(let tab):
                if let path = tab.page.state.path ?? tab.target.notebookPath,
                   FolderEntry.path(path, isAt: mountName) {
                    doomed.append(tab.id)
                } else if case .console(let folder, _, _) = tab.target,
                          FolderEntry.path(folder, isAt: mountName) {
                    doomed.append(tab.id)
                }
            case .editor(let tab):
                if FolderEntry.path(tab.request.path, isAt: mountName) {
                    doomed.append(tab.id)
                }
            case .reference:
                // Nothing of a folder's is in the bundled reference.
                continue
            }
        }
        for id in doomed {
            closeTab(id)
        }
    }

    /// Closes this device's tabs in a folder that is no longer among
    /// `folders`, the app's mount names (#1225): a folder removed since the
    /// tabs were saved.
    func pruneRemovedFolders(keeping folders: [String]) {
        let paths: [String] = sessions.filter { $0.place.isThisDevice }.compactMap { session in
            switch session.payload {
            case .page(let tab):
                if case .console(let folder, _, _) = tab.target { return folder }
                return tab.target.notebookPath
            case .editor(let tab):
                return tab.request.path
            case .reference:
                return nil
            }
        }
        let used = Set(paths.compactMap { $0.split(separator: "/").first.map(String.init) })
        for folder in used.subtracting(folders) {
            handleMountRemoved(folder)
        }
    }

    /// Closes tabs belonging to a disconnected/removed machine. The bundled
    /// reference belongs to no place, though it keeps the scene's while it
    /// shows, so it stays — rehomed to this device when it showed the
    /// removed machine (#1160), or the sidebar would go on listing it.
    func handlePlaceRemoved(_ removed: Place) {
        for session in sessions {
            if let reference = session.referenceTab, reference.place == removed {
                reference.place = .thisDevice
            }
        }
        let doomed = sessions
            .filter { $0.place == removed && $0.referenceTab == nil }
            .map(\.id)
        for id in doomed {
            closeTab(id)
        }
    }

    /// Closes tabs belonging to any machine place not present in `valid` (e.g.
    /// remotes deleted while the scene was closed or while running).
    func pruneRemovedPlaces(valid: Set<Place>) {
        let removed = Set(sessions.map(\.place).filter { $0.isMachine && !valid.contains($0) })
        for place in removed {
            handlePlaceRemoved(place)
        }
    }

    // MARK: - Descriptors & Scene Restoration

    /// Builds the ordered strip descriptors for `IPadTabStrip`.
    func descriptors(
        machineNameResolver: (Place) -> String?,
        runningSessions: [PageState.Session] = []
    ) -> [IPadTabDescriptor] {
        sessions.map { session in
            let isSelected = session.id == selectedID
            let closeable = canClose(id: session.id)
            switch session.payload {
            case .page(let tab):
                return descriptor(
                    for: tab,
                    isSelected: isSelected,
                    isCloseable: closeable,
                    machineName: machineNameResolver(tab.place) ?? tab.cachedMachineName,
                    runningSessions: runningSessions
                )
            case .editor(let tab):
                let ext = (tab.request.path as NSString).pathExtension
                let badge = TabLanguageBadge.resolve(
                    language: nil,
                    isConsole: false,
                    pathExtension: ext.isEmpty ? nil : ext
                )
                return IPadTabDescriptor(
                    id: tab.id,
                    kind: .editor,
                    title: tab.document.name,
                    badge: badge,
                    kernelKind: nil,
                    kernelLabel: nil,
                    machineSymbol: "doc.text",
                    isSelected: isSelected,
                    isCloseable: closeable,
                    isDirty: tab.document.dirty,
                    isHydrated: true,
                    isRunning: false
                )
            case .reference(let tab):
                // The bundled reference (#1160): no document, no kernel, and
                // never dirty. Its web view is its own, outside the page
                // pool: there is one per scene, it loads once, and it goes
                // when the tab closes.
                return IPadTabDescriptor(
                    id: tab.id,
                    kind: .reference,
                    title: APIReferenceResources.title,
                    badge: nil,
                    kernelKind: nil,
                    kernelLabel: nil,
                    machineSymbol: "books.vertical",
                    isSelected: isSelected,
                    isCloseable: closeable,
                    isDirty: false,
                    isHydrated: true,
                    isRunning: false
                )
            }
        }
    }

    /// Computes which descriptors stay visible in the strip and which fold
    /// into `+N tabs ⌄` in narrow Split View (`< 600pt`).
    static func layout(
        tabs: [IPadTabDescriptor],
        availableWidth: CGFloat
    ) -> IPadTabDescriptorSnapshot {
        guard !tabs.isEmpty else {
            return IPadTabDescriptorSnapshot(visibleTabs: [], foldedTabs: [])
        }
        if IPadLayout.isNarrowSplitView(width: availableWidth) {
            let activeIndex = tabs.firstIndex(where: \.isSelected) ?? 0
            let active = tabs[activeIndex]
            let rest = tabs.enumerated().compactMap { $0.offset == activeIndex ? nil : $0.element }
            return IPadTabDescriptorSnapshot(visibleTabs: [active], foldedTabs: rest)
        }
        return IPadTabDescriptorSnapshot(visibleTabs: tabs, foldedTabs: [])
    }

    /// Serializable snapshot for `@SceneStorage("ipad.tabs")`.
    var restorableTabSet: IPadRestorableTabSet {
        let saved: [IPadRestorableTabSet.SavedTab] = sessions.map { session in
            switch session.payload {
            case .page(let tab):
                return .page(
                    target: tab.target,
                    title: tab.page.state.title ?? tab.page.state.console?.name ?? tab.cachedTitle,
                    language: tab.page.state.kernelLanguage ?? tab.cachedLanguage,
                    machineName: tab.cachedMachineName,
                    editsCells: tab.cachedEditsCells
                )
            case .editor(let tab):
                return .editor(request: tab.request)
            case .reference(let tab):
                return .reference(page: tab.page, anchor: tab.anchor)
            }
        }
        let selectedIndex = sessions.firstIndex { $0.id == selectedID } ?? 0
        return IPadRestorableTabSet(tabs: saved, selectedIndex: selectedIndex)
    }

    /// Restores what the app kept at launch, without the tabs of a machine
    /// or folder removed since (#1225).
    func restore(from saved: IPadRestorableTabSet, places: Set<Place>, folders: [String]) {
        restore(from: saved)
        pruneRemovedPlaces(valid: places)
        pruneRemovedFolders(keeping: folders)
    }

    /// Restores tabs from `@SceneStorage("ipad.tabs")`. Only the selected tab
    /// starts hydrated so cold launch stays fast and low-memory; all other
    /// restored tabs hydrate lazily when tapped.
    func restore(from saved: IPadRestorableTabSet) {
        guard !saved.tabs.isEmpty else { return }
        retireAll()
        let selectedIndex = saved.clampedSelectedIndex
        var restored: [IPadTabSession] = []
        for (index, item) in saved.tabs.enumerated() {
            let isSelected = index == selectedIndex
            switch item {
            case .page(let target, let title, let language, let machineName, let editsCells):
                let tab = IPadPageTabState(
                    target: target,
                    page: pageModelFactory(),
                    isHydrated: isSelected,
                    lastFocusedAt: isSelected ? nextFocusStamp() : 0,
                    cachedTitle: title,
                    cachedLanguage: language,
                    cachedMachineName: machineName,
                    cachedEditsCells: editsCells
                )
                restored.append(IPadTabSession(tab))
            case .editor(let request):
                let tab = IPadEditorTabState(request: request, document: editorDocumentFactory(request))
                restored.append(IPadTabSession(tab))
            case .reference(let page, let anchor):
                let tab = IPadReferenceTabState(page: page, anchor: anchor)
                restored.append(IPadTabSession(tab))
            }
        }
        sessions = restored
        selectedID = restored[selectedIndex].id
    }

    // MARK: - Private Helpers

    private func nextFocusStamp() -> Int {
        focusClock += 1
        return focusClock
    }

    private func hydrate(_ tab: IPadPageTabState) {
        if !tab.isHydrated {
            tab.loadedTarget = tab.target
        }
        tab.isHydrated = true
        tab.lastFocusedAt = nextFocusStamp()
    }

    private func findPageTab(notebookPath clean: String, place: Place) -> IPadPageTabState? {
        allPageTabs.first { tab in
            guard tab.place == place else { return false }
            if let livePath = tab.page.state.path, IPadTabTarget.cleanPath(livePath) == clean {
                return true
            }
            if let targetPath = tab.target.notebookPath, IPadTabTarget.cleanPath(targetPath) == clean {
                return true
            }
            return false
        }
    }

    /// Inserts a document tab right after the active document tab, or at the
    /// end of the document group (before environment/machine tabs).
    private func insertSession(_ session: IPadTabSession) {
        if let selectedIndex = sessions.firstIndex(where: { $0.id == selectedID }),
           sessions[selectedIndex].group == .document {
            sessions.insert(session, at: selectedIndex + 1)
        } else if let lastDocIndex = sessions.lastIndex(where: { $0.group == .document }) {
            sessions.insert(session, at: lastDocIndex + 1)
        } else {
            sessions.insert(session, at: 0)
        }
    }

    private func descriptor(
        for tab: IPadPageTabState,
        isSelected: Bool,
        isCloseable: Bool,
        machineName: String?,
        runningSessions: [PageState.Session]
    ) -> IPadTabDescriptor {
        let state = tab.page.state
        let isMachineLanding = tab.target.isMachineLanding
            && !state.hasNotebook
            && !state.showsData
            && state.console == nil

        if isMachineLanding {
            let trimmed = machineName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name = (trimmed?.isEmpty == false) ? trimmed! : "Machine"
            return IPadTabDescriptor(
                id: tab.id,
                kind: .machine,
                title: name,
                badge: nil,
                kernelKind: nil,
                kernelLabel: nil,
                machineSymbol: WorkspaceTabDescriptor.machineSymbol(for: name),
                isSelected: isSelected,
                isCloseable: isCloseable,
                isDirty: false,
                isHydrated: tab.isHydrated,
                isRunning: false
            )
        }

        let isConsole: Bool = {
            if case .console = tab.target { return true }
            return state.console != nil
        }()

        let activePath = state.path ?? tab.target.notebookPath
        let title: String = {
            if isConsole {
                if let name = state.console?.name.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                    return name
                }
                if let cached = tab.cachedTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !cached.isEmpty {
                    return cached
                }
                return "DuckDB Console"
            }
            if let path = activePath, !path.isEmpty {
                let url = URL(fileURLWithPath: path)
                if url.pathExtension.lowercased() == "ipynb" {
                    let stem = url.deletingPathExtension().lastPathComponent
                    return WindowTarget.displayName(fileStem: stem, metadataTitle: state.title ?? tab.cachedTitle)
                }
                return url.lastPathComponent
            }
            return MountedFolders.appFolderName
        }()

        let hasDocument = activePath != nil || isConsole
        let runningMatch: PageState.Session? = {
            guard let path = activePath else { return nil }
            let clean = IPadTabTarget.cleanPath(path)
            if let own = state.sessions.first(where: { IPadTabTarget.cleanPath($0.path) == clean }) {
                return own
            }
            return runningSessions.first { IPadTabTarget.cleanPath($0.path) == clean }
        }()

        let badge: TabLanguageBadge? = {
            guard hasDocument else { return nil }
            let ext = activePath.map { ($0 as NSString).pathExtension }
            let language = state.kernelLanguage
                ?? tab.cachedLanguage
                ?? IPadTabStripModel.inferLanguage(fromKernelDisplayName: runningMatch?.kernel)
            return TabLanguageBadge.resolve(
                language: language,
                isConsole: isConsole,
                pathExtension: (ext?.isEmpty == false) ? ext : "ipynb"
            )
        }()

        let (kernelKind, kernelLabel, isRunning): (HeaderStatus.ChipKind?, String?, Bool) = {
            if state.hasNotebook, let header = HeaderStatus.make(state: state, savedOn: "", runsOn: nil) {
                let kind: HeaderStatus.ChipKind = state.kernelMissing ? .missing : header.chipKind
                let running = activePath.map { state.isRunning($0) } ?? (runningMatch != nil)
                return (kind, header.dotLabel, running)
            }
            if isConsole, let status = state.status {
                let header = HeaderStatus(
                    savedOn: "",
                    runsOn: nil,
                    dirty: false,
                    locked: false,
                    kernel: state.kernelDisplayName,
                    language: state.kernelLanguage,
                    kernelMissing: state.kernelMissing,
                    status: status
                )
                return (header.chipKind, header.dotLabel, status == "busy" || status == "idle")
            }
            if let runningMatch {
                let busy = runningMatch.state == "busy"
                return (busy ? .working : .idle, busy ? "Kernel busy" : "Kernel running", true)
            }
            return (nil, nil, false)
        }()

        return IPadTabDescriptor(
            id: tab.id,
            kind: .notebook,
            title: title,
            badge: badge,
            kernelKind: kernelKind,
            kernelLabel: kernelLabel,
            machineSymbol: "desktopcomputer",
            isSelected: isSelected,
            isCloseable: isCloseable,
            isDirty: state.dirty,
            isHydrated: tab.isHydrated,
            isRunning: isRunning
        )
    }
}

/// Visible vs folded real iPad tab descriptors at a given width.
struct IPadTabDescriptorSnapshot: Equatable {
    let visibleTabs: [IPadTabDescriptor]
    let foldedTabs: [IPadTabDescriptor]

    var foldedCount: Int { foldedTabs.count }
    var isFolded: Bool { !foldedTabs.isEmpty }

    var foldedMenuTitle: String? {
        guard !foldedTabs.isEmpty else { return nil }
        return "+\(foldedTabs.count) \(foldedTabs.count == 1 ? "tab" : "tabs")"
    }
}
