import CoreSpotlight
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Environment(AppModel.self) private var model
    #if os(macOS)
    /// The notebook or folder the active page tab shows, following the page; nil
    /// for a window opened on nothing until its page opens a notebook.
    @Binding var target: WindowTarget?
    /// Window-owned tab store holding every tab (`.page`, `.terminal`,
    /// `.editor`) uniformly with no Tab 0 special-casing (#904).
    @State private var tabController: WorkspaceTabController
    @Environment(\.openWindow) private var openWindow
    /// This window, for the Finder's open requests (#228).
    @State private var windowID = UUID()
    /// File › New Tab or New Window, when this window is the one they
    /// opened (#247): its folder, and whether it stands alone.
    @State private var request: WorkspaceTabs.Request?
    /// Live session(s) handed off when detaching a tab to a new window or
    /// opening a standalone terminal window (#905).
    @State private var handoff: WorkspaceTabHandoff.PendingWindow?
    @State private var didRestoreTabs = false
    /// The wait for what was saved of this window (#1224). While it holds,
    /// none of the saved values below nor `target` is written, and the
    /// layout isn't read (`restoreLayout`).
    @State private var tabsWait = SavedTabsWait()
    /// The bottom panel's terminals (#248), and whether it shows and how
    /// tall it is, kept with the window across launches.
    @State private var panel = PanelController()
    /// Ordered tabs, active index, and per-tab sidebar roots kept across launches (#905).
    @SceneStorage("window.tabs") private var savedTabs = ""
    /// Legacy single-tab target kept for backward-compatible fallback (#268).
    @SceneStorage("window.target") private var savedTarget = ""
    /// The sidebar's folder, kept likewise: it can differ from the
    /// notebook's own folder.
    @SceneStorage("window.sidebar") private var savedSidebar = ""
    /// Which windows may come back as they were (`ReopenWindows.stamp`).
    @SceneStorage("window.stamp") private var savedStamp = ""
    @AppStorage(ReopenWindows.key, store: UITestHarness.defaults) private var reopenSetting = true
    @SceneStorage("panel.shown") private var panelShown = false
    @SceneStorage("panel.height") private var panelHeight = PanelController.defaultHeight
    /// Whether the sidebar shows, kept with the window across launches (#207).
    @SceneStorage("sidebar.shown") private var sidebarShown = true
    /// The palette's request for a sidebar tab on the Mac (#1193).
    @State private var sidebarTabRequest: IPadSidebarAction?
    /// The right inspector (#249), and whether it shows, on which tab and
    /// how wide, kept with the window across launches.
    @State private var inspector = InspectorController()
    @SceneStorage("inspector.shown") private var inspectorShown = false
    @SceneStorage("inspector.tab") private var inspectorTab = InspectorTab.variables.rawValue
    @SceneStorage("inspector.width") private var inspectorWidth = InspectorController.defaultWidth
    /// The area filling the window, if any (#250). Not kept across
    /// launches: a window comes back with its usual layout.
    @State private var layout = WindowLayout()
    /// Whether a fresh `-UITesting` window has already enforced its default split layout.
    @State private var didEnsureUITestLayout = false
    /// Whether the bottom status bar shows, kept across launches (#882).
    @AppStorage(StatusBarContent.shownKey, store: UITestHarness.defaults) private var statusBarShown = true
    /// Whether the window's toolbar shows (#1173), kept with the window.
    @SceneStorage("toolbar.shown") private var toolbarShown = true
    /// Zen mode (#1173): the layout from before, as JSON, while the window
    /// is in it; `""` when it isn't. Kept so a window that quit in Zen mode
    /// can put its layout back when it opens.
    @SceneStorage("zen.snapshot") private var zenSnapshot = ""
    /// Settings › General's "Hide status bar in Zen mode" (#1173).
    @AppStorage(ZenMode.hidesStatusBarKey, store: UITestHarness.defaults) private var zenHidesStatusBar = true
    /// A fill to put back once leaving Zen mode has shown its panels (#1173).
    @State private var zenRefill: WindowArea?
    /// Whether this window has had its restored layout, and so left any Zen
    /// mode it was restored in.
    @State private var didExitZenOnLaunch = false
    /// A newer release, once a check found it (#411).
    private let updater = AppUpdater.shared

    init(target: Binding<WindowTarget?>) {
        _target = target
        // Read on every init, but `@State` keeps only the first: the one
        // made as this window opens.
        let pendingHandoff = target.wrappedValue == nil ? WorkspaceTabHandoff.shared.pending : nil
        if let pendingHandoff {
            _tabController = State(initialValue: WorkspaceTabController(
                sessions: pendingHandoff.sessions,
                selectedID: pendingHandoff.selectedID,
                pageDocumentFactory: { PageDocument() },
                editorDocumentFactory: { EditorDocument($0) }
            ))
            _handoff = State(initialValue: pendingHandoff)
            _request = State(initialValue: nil)
            return
        }
        let request = target.wrappedValue == nil ? WorkspaceTabs.pending : nil
        let initialOpen = (target.wrappedValue == nil && request == nil) ? UITestHarness.peekInitialOpenURL() : nil
        let rawLoaded = initialOpen.map(WindowTarget.init(opening:))
            ?? WindowTarget.opening(target.wrappedValue, requested: request?.target, root: AppModel.shared.root)
        // A restored window's machine — or a local window when the background
        // server is enabled (#954) — is checked once, here, before its first
        // load (#883): the page is loaded with the place the check finds, as
        // this Mac's own server's window or a machine's, and is not made again
        // by a check that answers after it. SwiftUI makes a window's
        // `ContentView` more than once and keeps only the first;
        // `AppModel.verifyThisMacNow` sees that, and checks for the first of
        // them in a turn.
        let model = AppModel.shared
        if rawLoaded.place.isMachine || model.backgroundServerStatus == .enabled {
            model.verifyThisMacNow()
        }
        let loaded = model.routeLocalTarget(rawLoaded)
        let place = model.place(for: loaded)
        let initialPage = PageTabState(
            target: initialOpen != nil ? loaded : target.wrappedValue,
            loaded: loaded,
            loadedPlace: place,
            pagePlace: WorkspacePagePlace(place: place, root: model.thisMacRoot(for: place)?.path),
            sidebarRoot: loaded.folder,
            document: PageDocument()
        )
        _tabController = State(initialValue: WorkspaceTabController(
            initialPage: initialPage,
            pageDocumentFactory: { PageDocument() },
            editorDocumentFactory: { EditorDocument($0) }
        ))
        _handoff = State(initialValue: nil)
        _request = State(initialValue: request)
    }
    #endif
    #if os(iOS)
    @Environment(\.scenePhase) private var phase
    @State private var picking = false
    /// The folder picker for a link, from the Settings sheet or from a
    /// terminal or editor cover, which the window's picker can't show over.
    @State private var settingsPicking = false
    @State private var coverPicking = false
    /// What the folder picker is for (#640).
    @State private var pickPurpose = FolderPick.openFolder
    /// `ganymede://open` links (#640).
    @State private var links = LinkOpener(later: ContentView.afterPresentationEnds)
    /// Saves unsaved edits before switching places (#808).
    @State private var placeSwitchGuard = SwitchSaveCoordinator()
    /// This window, in `OpenTextFiles`.
    @State private var windowID = UUID()
    /// Mutually exclusive Settings sheet state (#423, #1185).
    @State private var sheetState = IOSSheetCoordinator()
    /// The place this scene shows (#701): this device, or a connected
    /// machine, whose files and notebooks come through the app's mount. Both
    /// have the app's own sidebar and toolbar (#758); `switchPlace` changes it.
    @State private var place: Place = .thisDevice
    /// Current machine folder shown in the Files sidebar (#827).
    @State private var machineFolder: URL?
    /// Configured start folder captured when switching to the current machine (#827).
    @State private var machineStartFolder: String?
    /// One-time notice shown when a machine's start folder was missing (#827).
    @State private var startFolderNotice: String?
    /// What Settings shows over its first screen: the Agent or Keyboard
    /// Shortcuts, when the page asked for them (#332).
    @State private var settingsPath: [SettingsTab] = []
    /// A terminal shown full screen, where the app has one scene.
    @State private var terminal: TerminalRequest?
    /// A text file being edited full screen, where the app has one scene.
    @State private var editing: EditorRequest?
    /// What the page shows, for the native toolbar and menus (#205).
    @State private var pageModel = PageModel()
    /// The iPad's sidebar and notebook columns (#208).
    @State private var columns = SidebarColumns.automatic
    /// Scene-level iPad sidebar keyboard shortcut (`⌘4`, `⌘⇧F`) dispatched from `iPadRoot` (#1073).
    @State private var iPadSidebarAction: IPadSidebarAction?
    /// The iPhone's page, kept while the folder list shows (#209). A store
    /// is for one place: `switchPlace` makes another.
    @State private var phonePage = WebViewStore(place: .thisDevice, sharesName: true, usesDevice: false)
    /// The iPhone's screens over the folder list: the notebook, the API
    /// Reference's index and pages, or none.
    @State private var phonePath: [PhoneScreen] = []
    /// A reference page's request token: a new value reloads the page even
    /// when the index picks the same one twice.
    @State private var referenceRequest = 0
    /// The reference as a sheet, on the idiom with neither the iPad's tab nor
    /// the iPhone's screen (#1209).
    @State private var referenceSheetShown = false
    /// The iPad's bottom panel (#251): terminals on remotes. The iPhone
    /// has none; its sidebar lists this one's (empty) terminals.
    @State private var panel = PanelController()
    @SceneStorage("panel.height") private var panelHeight = PanelController.defaultHeight
    /// The iPad's right inspector (#276, #123): Variables and Agent, kept per scene.
    @State private var inspector = InspectorController()
    @SceneStorage("inspector.shown") private var inspectorShown = false
    @SceneStorage("inspector.tab") private var inspectorTab = InspectorTab.variables.rawValue
    @SceneStorage("inspector.width") private var inspectorWidth = InspectorController.defaultWidth
    /// Synchronizes `inspect-variables` commands with the iPad's page (#276).
    @State private var variablesSync = VariablesInspectionSync()
    /// Whether the scene's toolbar (its navigation bar) shows (#1173), kept per scene.
    @SceneStorage("toolbar.shown") private var toolbarShown = true
    /// Zen mode (#1173): the layout from before, as JSON, while the scene is
    /// in it; `""` when it isn't. Kept so a scene that quit in Zen mode
    /// can put its layout back when it opens.
    @SceneStorage("zen.snapshot") private var zenSnapshot = ""
    /// A fill to put back once leaving Zen mode has shown its panels (#1173).
    @State private var zenRefill: WindowArea?
    /// Whether this scene has already left a Zen mode it was restored in.
    @State private var didExitZenOnLaunch = false
    /// Synchronizes `agent-open` commands with the iPad's page (#123, #276).
    @State private var agentSync = AgentInspectionSync()
    /// Multi-WebView tab store for iPad scenes (notebooks, DuckDB consoles,
    /// connected machines, and text files) with bounded LRU WebView pooling.
    @State private var iPadTabStore = IPadTabStore(
        maxLiveWebViews: UITestHarness.active?.maxLiveWebViews ?? IPadTabStore.defaultMaxLiveWebViews,
        editorDocumentFactory: { EditorDocument($0) }
    )
    @SceneStorage("ipad.tabs") private var savedIPadTabs = ""
    @State private var didRestoreIPadTabs = false
    /// Whether this scene's own saved tabs may still arrive (#1225).
    @State private var sceneStart = IPadSceneStart()
    /// This iPad scene's session, for the claim on the last tabs (#1225).
    @State private var sceneSessionID: String?
    /// Guards closing dirty iPad notebook tabs (save / download / discard).
    @State private var tabCloseGuard = SwitchSaveCoordinator()
    /// Pending confirmation dialog when closing a dirty iPad editor tab.
    @State private var pendingEditorClose: PendingIPadEditorClose? = nil
    /// Text files over the notebook in the iPad's detail area (#251, legacy/unused on tabbed iPad).
    @State private var openFiles = IPadOpenFiles()
    /// Fill-screen state for the iPad workspace (notebook, panel, or inspector).
    @State private var workspaceLayout = IPadWorkspaceLayout()
    /// Whether the iPad's window is taller than wide or narrow Split View.
    @State private var portrait = false
    /// Measured window size of the iPad scene (for inspector column vs sheet).
    @State private var windowSize: CGSize = .zero
    /// Measured detail area width (for inspector column room).
    @State private var detailWidth: CGFloat = 0
    #if os(iOS)
    /// Compact in Split View, Slide Over or a narrow window, where the
    /// split view is one stack (#762).
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif
    /// The ⋯ menu's Rename… is asking for a name (#209).
    @State private var renaming = false
    @State private var newName = ""
    /// The iPhone's Outline sheet (#915).
    @State private var phoneOutlineShown = false
    /// Initial `-UITesting --uitest-open` notebook path, applied once on launch.
    @State private var initialOpenPath: String? = nil
    @State private var didApplyInitialOpen = false
    #endif

    #if os(macOS)
    /// The window: split view, toolbar, open requests, tabs. Split into small
    /// sub-expressions so SwiftUI's type checker stays well within budget (#356).
    private var macDetailColumn: some View {
        VStack(spacing: 0) {
            WorkspaceTabStrip(
                tabs: tabController.descriptors,
                selectedID: tabController.selectedID,
                newMenu: tabNewMenuItems,
                controller: tabController,
                onSelect: { tabController.select($0) },
                onClose: { tabController.closeTab($0, in: tabController.hostWindow) },
                onCloseOthers: { tabController.closeOthers(keeping: $0, in: tabController.hostWindow) },
                onMoveToNewWindow: { sessionID in
                    WorkspaceTabHandoff.shared.detachToNewWindow(
                        sessionID: sessionID,
                        from: tabController
                    )
                }
            )
            ZStack {
                workspace
                if tabController.isShowingOverview {
                    TabOverviewOverlay(
                        controller: tabController,
                        newMenu: tabNewMenuItems,
                        dismiss: { tabController.isShowingOverview = false }
                    )
                }
            }
        }
    }

    private var macSplitView: some View {
        // The app draws the sidebar, toolbar and menus; the page shows the
        // notebook (#206, #207).
        NavigationSplitView(columnVisibility: Binding(
            // An area filling the window folds the sidebar (#250);
            // showing it again brings the layout back.
            get: { sidebarShown && layout.filled == nil ? .all : .detailOnly },
            set: { visibility in
                if layout.filled != nil {
                    guard visibility != .detailOnly else { return }
                    layout.restore()
                    sidebarShown = true
                } else {
                    sidebarShown = visibility != .detailOnly
                }
            }
        )) {
            sidebar
                .navigationSplitViewColumnWidth(min: 180, ideal: 240, max: 400)
        } detail: {
            macDetailColumn
        }
        .toolbar {
            WorkspaceToolbar(mode: activeToolbarMode, update: updater.available)
        }
        // The status line (#812). The system draws it and it isn't
        // clickable: the kernel button's popover opens the details. A
        // notebook's window has none: its save part is beside the chip
        // (#867), and `.toolbar(removing: .title)` takes the system title
        // and subtitle away. A machine's window with no notebook keeps
        // "on <machine>".
        .navigationSubtitle(activeSubtitle)
        .frame(minWidth: 720, minHeight: 480)
        // A console's tab is titled with its name (#735), a notebook with
        // its title, or its file's (#867).
        .navigationTitle(activeWindowTitle)
        .modifier(WindowSceneValues(
            place: activePlace,
            folder: activeSidebarRoot,
            panel: activeIsTerminal ? nil : panel,
            enabled: true
        ))
        // A notebook's toolbar item draws the title (#867), so the system's
        // title and subtitle go; its tab keeps the display title, from
        // `.navigationTitle` above. One modifier with an optional kind, not
        // an `if`: two branches would be two views, and switching between
        // them would rebuild the window's web view when a notebook opens or
        // closes in place.
        .toolbar(removing: showsNotebook ? .title : nil)
        // Zen mode and View › Hide Toolbar (#1173): the title bar stays.
        .toolbar(toolbarShown ? .automatic : .hidden, for: .windowToolbar)
        // The toolbar's band takes the page's own window colour from frame 0
        // for notebook, folder, loading, and editor tabs (#892, #905), so the
        // toolbar, custom tab strip, and detail canvas read as one continuous
        // surface; terminal and machine tabs keep their distinct chrome.
        .modifier(NotebookSurface(notebook: usesPageSurface))
        .modifier(KeychainAlert(model: model))
    }

    private var macTabSync: some View {
        macSplitView
        // Notebooks opened from the Finder (#228): the first window to see
        // them takes them. Each opens in a new tab (or brings forward
        // the one showing it), except that the window the app opened on
        // nothing at launch shows the first itself. Later, so the change
        // to `pending` is not made while views update.
        .onChange(of: model.openRequests.pending, initial: true) { _, pending in
            guard !pending.isEmpty, activePlace.isLocalPlace, activePage != nil else { return }
            DispatchQueue.main.async(execute: takeOpenRequests)
        }
        .onAppear(perform: handleWindowAppear)
        .onChange(of: restorableSnapshot) { _, snapshot in
            if !tabsWait.isHolding { savedTabs = snapshot }
        }
        .onChange(of: target) { _, newTarget in
            handleTargetChange(newTarget)
        }
        .onChange(of: tabController.selectedID) { _, _ in
            handleSelectedTabChange()
        }
        .onChange(of: tabController.sessions.count) { _, _ in
            noteOpenRequests()
            if let window = tabController.hostWindow { noteWindow(window) }
        }
        .onChange(of: activePage?.target) { _, newPageTarget in
            if !tabsWait.isHolding, let activePage {
                if target != activePage.target { target = newPageTarget }
                savedTarget = WindowTarget.saved(activePage.target)
            }
            noteOpenRequests()
            if let window = tabController.hostWindow { noteWindow(window) }
        }
        .onChange(of: activePage?.sidebarRoot) { _, newRoot in
            guard let newRoot else { return }
            if !tabsWait.isHolding { savedSidebar = FolderEntry.storageKey(newRoot) }
            if let window = tabController.hostWindow { noteWindow(window) }
        }
    }

    /// `macTabSync` with the wait for the window's saved values (#1224),
    /// which arrive after it appears. The window's own value is noted in
    /// `handleTargetChange`.
    private var macRestoreSync: some View {
        macTabSync
        .onChange(of: [savedTabs, savedSidebar, savedTarget]) { _, _ in
            tabsWait.valueArrived(hasTabs: !savedTabs.isEmpty)
        }
        .onChange(of: reopenSetting) { _, _ in
            if !tabsWait.isHolding { savedStamp = ReopenWindows.stamp(in: UITestHarness.defaults) }
        }
        .onChange(of: tabsWait.state) { _, _ in
            if tabsWait.settle() { restoreAfterWaiting() }
        }
        // The last window stopped waiting: what was asked to open meanwhile.
        .onChange(of: model.openRequests.isHeld) { _, held in
            guard !held, !model.openRequests.pending.isEmpty else { return }
            DispatchQueue.main.async(execute: takeOpenRequests)
        }
    }

    private var macWindow: some View {
        macRestoreSync
        .onChange(of: showsNotebook) { _, _ in
            syncVariablesInspection()
        }
        .onChange(of: usesPageSurface) { _, _ in
            if let window = tabController.hostWindow { noteSurface(window) }
        }
        .onChange(of: ThemeStore.shared.setting.theme) { _, _ in
            if let window = tabController.hostWindow { noteSurface(window) }
        }
        .onChange(of: activePage?.document.dirty ?? false) { _, _ in
            tabController.syncWindowChrome()
        }
        .onChange(of: activePage?.document.file) { _, _ in
            tabController.syncWindowChrome()
        }
        .onChange(of: activeEditor?.document.dirty ?? false) { _, _ in
            tabController.syncWindowChrome()
        }
        // Back from Terminal, where a kernelspec may have been installed
        // or removed: the page asks the server for its kernels again
        // (#350). A page still loading fetches them anyway.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            tabController.refreshKernels()
        }
        // Brought forward after launch: restored windows can come back in
        // front of a notebook opened from the Finder (#268).
        .onChange(of: model.openRequests.front, initial: true) { _, front in
            guard let front, front == target, let window = tabController.hostWindow else { return }
            bringForward(window)
        }
        .onDisappear {
            tabsWait.cancel()
            model.openRequests.unregister(windowID)
            model.openRequests.release(windowID)
            if let window = tabController.hostWindow {
                tabController.detachAll(from: window, retireResources: true)
                WorkspaceTabs.unregisterController(tabController, for: window)
            }
        }
        // Notebook windows are tabs too (#247, #905).
        .background(WindowReader(onWindow: attachHostWindow))
        .focusedSceneValue(\.pageDocument, activePage?.document)
        .focusedSceneValue(\.pageModel, activePage?.page)
        .focusedSceneValue(\.editorDocument, activeEditor?.document)
        .focusedSceneValue(\.workspaceTabController, tabController)
        .focusedSceneValue(\.openReferenceTab, ReferenceTabAction(id: windowID) {
            openReferenceFromHelp()
        })
        // Settings › Help's button lives in another window, which has no tab
        // store; the frontmost notebook window takes it (#1160).
        .onReceive(NotificationCenter.default.publisher(for: .openAPIReferenceTab)) { _ in
            guard WorkspaceTabs.frontController() === tabController else { return }
            openReferenceFromHelp()
        }
    }

    /// Help › API Reference (#423, #1160): the reference opens as a tab of
    /// this window beside the notebooks: the window's reference tab is selected
    /// as it is, or one opens at the reference's first page. The
    /// dedicated window stays for when no notebook window is open.
    private func openReferenceFromHelp() {
        NSApp.activate()
        if let window = tabController.hostWindow {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
        }
        _ = tabController.openReference(page: nil, anchor: nil, sidebarRoot: activeSidebarRoot)
    }

    private func handleWindowAppear() {
        if let handoff {
            WorkspaceTabHandoff.shared.take(handoff)
            didRestoreTabs = true
            if let activePage {
                target = activePage.target
            }
        } else if let request {
            let isFirstAppear = !didRestoreTabs
            WorkspaceTabs.take(request)
            didRestoreTabs = true
            if let initialTab = tabController.sessions.first?.pageTab {
                let resolved = request.resolvedAppearance(loaded: initialTab.loaded)
                if target == nil {
                    target = resolved.target
                    initialTab.target = resolved.target
                }
                if isFirstAppear, let folder = resolved.newNotebookFolder {
                    initialTab.page.run("new-notebook", arg: folder)
                }
            }
        } else if !didRestoreTabs {
            UITestHarness.markInitialOpenConsumed()
            didRestoreTabs = true
            if UITestHarness.shouldSkipTabRestore {
                sidebarShown = true
                inspectorShown = false
                panelShown = false
                if target == nil, let activeTarget = activePage?.target {
                    target = activeTarget
                }
            } else {
                tabsWait.start(restoration: .shared, hasTabs: !savedTabs.isEmpty)
                if tabsWait.isHolding {
                    model.openRequests.hold(windowID)
                } else if ReopenWindows.reopens(stamp: savedStamp, in: UITestHarness.defaults) {
                    restoreSavedState()
                }
            }
        }
        if !tabsWait.isHolding {
            restoreLayout(reopens: true)
            saveWindowState()
        }
        noteOpenRequests()
        model.openRequests.openWindow = { [openWindow] nextTarget in
            WorkspaceTabs.openTarget(nextTarget) { openWindow(value: $0) }
        }
    }

    /// Writes what the window is restored from.
    private func saveWindowState() {
        savedTabs = restorableSnapshot
        savedSidebar = FolderEntry.storageKey(activeSidebarRoot)
        savedTarget = WindowTarget.saved(target)
        savedStamp = ReopenWindows.stamp(in: UITestHarness.defaults)
    }

    /// Restores from the saved values. Returns whether tabs were restored.
    @discardableResult
    private func restoreSavedState() -> Bool {
        if let saved = RestorableTabSet.resolve(
            savedTabs: savedTabs,
            legacyTarget: savedTarget,
            legacySidebar: savedSidebar
        ), (!savedTabs.isEmpty || target == nil) {
            return restoreTabs(saved)
        }
        if let initialTab = tabController.sessions.first?.pageTab,
           WindowTarget(saved: savedTarget) == target {
            // Legacy restored window whose value already matched savedTarget.
            restoreSidebar(in: initialTab)
        }
        return false
    }

    /// Reads what the window kept of its layout, once that is in (#1224): the
    /// panel, then Zen mode, which puts back what it hid, then the inspector.
    /// With `reopens` false the window is left as a new one is, out of Zen
    /// mode, keeping what was opened in it while it waited.
    private func restoreLayout(reopens: Bool) {
        if reopens {
            // Chosen by the person while the window waited, or on screen already.
            let inspectorChosen = inspector.isShown
            restorePanel()
            if !didExitZenOnLaunch, inZen { exitZen(onLaunch: true) }
            restoreInspector(keepingTab: inspectorChosen)
        } else {
            zenSnapshot = ""
            sidebarShown = true
            toolbarShown = true
        }
        didExitZenOnLaunch = true
        saveLayoutState()
        syncVariablesInspection()
    }

    /// UI tests keep the panel and inspector in their own defaults, as macOS
    /// restores nothing for them; a test of restoration (#1224) reads what
    /// the app does.
    private var readsUITestLayout: Bool {
        UITestHarness.isActive && !UserDefaults.standard.bool(forKey: ReopenWindows.systemKey)
    }

    private func restorePanel() {
        let savedHeight = readsUITestLayout
            ? UITestHarness.defaults.double(forKey: "uitest.panel.height")
            : 0
        let initialHeight = savedHeight > 0 ? savedHeight : panelHeight
        let initialShown = readsUITestLayout
            ? (UITestHarness.defaults.object(forKey: "uitest.panel.shown") as? Bool ?? panelShown)
            : panelShown
        panel.resize(to: initialHeight, available: .infinity)
        // Shells don't outlive the app: a panel that was showing comes
        // back with a new one, as ⌃` would start.
        if initialShown { panel.show(startingOn: activeWindowTerminal) }
    }

    private func restoreInspector(keepingTab: Bool) {
        let initialShown = readsUITestLayout
            ? (UITestHarness.defaults.object(forKey: "uitest.inspector.shown") as? Bool ?? inspectorShown)
            : inspectorShown
        let initialTab = readsUITestLayout
            ? (UITestHarness.defaults.string(forKey: "uitest.inspector.tab") ?? inspectorTab)
            : inspectorTab
        let savedWidth = readsUITestLayout
            ? UITestHarness.defaults.double(forKey: "uitest.inspector.width")
            : 0
        let initialWidth = savedWidth > 0 ? savedWidth : inspectorWidth
        inspector.isShown = inspector.isShown || initialShown
        if !keepingTab { inspector.tab = InspectorTab.restored(from: initialTab) }
        inspector.resize(to: initialWidth, available: .infinity)
    }

    /// Writes what the panel and inspector are restored from.
    private func saveLayoutState() {
        panelShown = panel.isShown
        panelHeight = panel.height
        inspectorShown = inspector.isShown
        inspectorTab = inspector.tab.rawValue
        inspectorWidth = inspector.width
    }

    /// The saved values are in, or won't come (#1224): the window restores
    /// them, or shows the start folder if they aren't to come back, and then
    /// saves and takes what was asked to open meanwhile.
    private func restoreAfterWaiting() {
        let reopens = ReopenWindows.reopens(stamp: savedStamp, in: UITestHarness.defaults)
        // One start window is enough of the windows that aren't to come back.
        // One with something opened in it meanwhile stays.
        if !reopens, tabController.isUntouched,
           let window = tabController.hostWindow, WorkspaceTabs.windows.anyBesides(window) {
            model.openRequests.release(windowID)
            window.close()
            return
        }
        switch SettledWindow.after(reopens: reopens, arrived: target, restore: { restoreSavedState() }) {
        case .startFolder:
            showStartFolder()
        case .showArrived(let arrived):
            showArrivedTarget(arrived)
        case .restored, .asItIs:
            break
        }
        if let activePage, target != activePage.target { target = activePage.target }
        restoreLayout(reopens: reopens)
        saveWindowState()
        noteOpenRequests()
        if let window = tabController.hostWindow { noteWindow(window) }
        // After registering as blank or not: what is opened here goes by it.
        model.openRequests.release(windowID)
        takeOpenRequests()
    }

    /// Leaves the window as a new one is. Only a page that arrived with the
    /// window's value, and that nobody has used, has to load again.
    private func showStartFolder() {
        guard let page = tabController.onlyUnusedPage, page.target != nil else { return }
        show(.folder(model.root), in: page)
        page.target = nil
    }

    /// The window's value, arrived after the view was made and before the
    /// page said anything: shows it, not what the page was loaded for.
    private func showArrivedTarget(_ newTarget: WindowTarget) {
        guard let onlyPage = tabController.onlyUnusedPage,
              newTarget != onlyPage.loaded,
              newTarget != onlyPage.target
        else { return }
        // As `init` does for a value it has: before the place is read.
        if newTarget.place.isMachine { model.verifyThisMacNow() }
        let restored = WindowTarget(saved: savedTarget) == newTarget
        show(newTarget, in: onlyPage)
        if restored { restoreSidebar(in: onlyPage) }
    }

    /// Restores the window's tabs as they can be shown now (#1224). Returns
    /// false when none of them can.
    private func restoreTabs(_ saved: RestorableTabSet) -> Bool {
        // As `init` does for a machine's window (#883): these values may
        // arrive after it, and each tab's place and file depend on the check.
        if saved.hasMachineTab { model.verifyThisMacNow() }
        let restored = RestoredTabs.restore(saved, in: RestoredTabs.Environment(
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            resolveBookmark: { RestoredTabs.resolveBookmark($0) },
            isKnownMachine: { id in
                if id == ThisMacServers.backgroundMountID {
                    return BackgroundServerRouting.keepsBackgroundTabs(model.backgroundServerStatus)
                }
                return model.remotes.contains {
                    $0.hasMachine && $0.id.uuidString.caseInsensitiveCompare(id) == .orderedSame
                }
            },
            isSSHHost: { id in model.remotes.contains { $0.id == id && $0.ssh != nil } },
            isVerifiedThisMac: { id in
                WindowTarget.machine(id, path: "/", isFolder: true)
                    .map { model.place(for: $0).isThisMac } ?? false
            },
            routeLocal: { model.routeLocalTarget($0) }
        ))
        if let tabSet = restored.tabSet {
            tabController.restore(
                from: tabSet,
                placeResolver: { model.place(for: $0) },
                machineNameResolver: { $0.machineID.flatMap(model.machineName(_:)) },
                thisMacRootResolver: { model.thisMacRoot(for: $0) },
                fallbackRoot: model.root,
                movedFrom: restored.movedFrom
            )
            target = activePage?.target
            return true
        }
        if let target, restored.droppedTargets.contains(target), let page = activePage {
            // Nothing is left, and the window's own page is one left out.
            show(.folder(model.root), in: page)
        }
        return false
    }

    private func handleTargetChange(_ newTarget: WindowTarget?) {
        noteOpenRequests()
        if tabsWait.isHolding {
            tabsWait.valueArrived(hasTabs: !savedTabs.isEmpty)
            return
        }
        if let newTarget, handoff == nil, savedTabs.isEmpty {
            showArrivedTarget(newTarget)
        }
        savedTarget = WindowTarget.saved(newTarget)
        if let window = tabController.hostWindow { noteWindow(window) }
    }

    private func handleSelectedTabChange() {
        if !tabsWait.isHolding, let activePage {
            if target != activePage.target { target = activePage.target }
            savedTarget = WindowTarget.saved(activePage.target)
            savedSidebar = FolderEntry.storageKey(activePage.sidebarRoot)
        }
        if activeIsTerminal && layout.filled != nil {
            layout.restore()
        }
        noteOpenRequests()
        syncVariablesInspection()
        if let window = tabController.hostWindow {
            noteWindow(window)
            WorkspaceTabs.markBusy(window, activePage?.page.state.isBusy ?? false)
            tabController.syncWindowChrome(window)
        }
    }

    private func attachHostWindow(_ window: NSWindow) {
        tabController.attach(to: window)
        WorkspaceTabs.registerController(tabController, for: window)
        // So a terminal tab can move into this panel (#248).
        panel.attach(to: window)
        WorkspaceTabs.join(window, alone: request?.alone ?? false)
        if !tabController.didPositionHandoff, let dropPoint = handoff?.dropPoint {
            tabController.didPositionHandoff = true
            let screen = NSScreen.screens.first(where: { $0.frame.contains(dropPoint) })
                ?? window.screen
                ?? NSScreen.main
            if let visible = screen?.visibleFrame {
                let origin = TabDragGeometry.detachedWindowOrigin(
                    dropPoint: dropPoint,
                    windowSize: window.frame.size,
                    visibleFrame: visible
                )
                window.setFrameOrigin(origin)
            }
        } else if let size = UITestHarness.takeInitialWindowSize() {
            window.setContentSize(size)
            window.center()
            DispatchQueue.main.async {
                window.setContentSize(size)
                window.center()
            }
        }
        if UITestHarness.shouldSkipTabRestore, !didEnsureUITestLayout {
            didEnsureUITestLayout = true
            // A test of restoration (#1224) asks for it, with the system key
            // in its launch arguments; its first launch starts clean too.
            window.isRestorable = UserDefaults.standard.bool(forKey: ReopenWindows.systemKey)
            ensureUITestSidebarOpen(in: window)
            DispatchQueue.main.async {
                ensureUITestSidebarOpen(in: window)
            }
        }
        noteWindow(window)
        // A page already running when the window arrives gets its dot.
        WorkspaceTabs.markBusy(window, activePage?.page.state.isBusy ?? false)
        // A window opened as launch ended may get its NSWindow only
        // after `front` was published.
        if let front = model.openRequests.front, front == target {
            DispatchQueue.main.async { bringForward(window) }
        }
    }

    private func ensureUITestSidebarOpen(in window: NSWindow) {
        sidebarShown = true
        inspectorShown = false
        panelShown = false
        guard let rootView = window.contentView?.superview ?? window.contentView,
              let splitView = firstSidebarSplitView(in: rootView),
              splitView.arrangedSubviews.count >= 2,
              let sidebarPane = splitView.arrangedSubviews.first,
              splitView.isSubviewCollapsed(sidebarPane) || sidebarPane.frame.width < 50
        else { return }
        splitView.setPosition(240, ofDividerAt: 0)
    }

    private func firstSidebarSplitView(in view: NSView) -> NSSplitView? {
        if let splitView = view as? NSSplitView,
           splitView.identifier?.rawValue.contains("SidebarNavigationSplitView") == true
            || splitView.isVertical {
            return splitView
        }
        for subview in view.subviews {
            if let found = firstSidebarSplitView(in: subview) {
                return found
            }
        }
        return nil
    }

    /// `macWindow` with the bottom panel and the keyboard kept in step.
    private var macPanelSync: some View {
        macWindow
        .onChange(of: panel.isShown) { _, shown in
            if !tabsWait.isHolding {
                panelShown = shown
                if UITestHarness.isActive {
                    UITestHarness.defaults.set(shown, forKey: "uitest.panel.shown")
                }
            }
            layout.noteChange(of: .panel, shown: shown)
        }
        .onChange(of: panel.height) { _, new in
            guard !tabsWait.isHolding else { return }
            panelHeight = new
            if UITestHarness.isActive {
                UITestHarness.defaults.set(new, forKey: "uitest.panel.height")
            }
        }
        // The keyboard follows the fill: the notebook under a filled panel
        // or inspector is out of sight, so it mustn't keep the keys
        // (command mode would edit cells unseen). A panel terminal or
        // inspector that has them keeps them; restoring gives them back
        // to the notebook.
        .onChange(of: layout.filled) { _, filled in
            syncVariablesInspection()
            guard let window = tabController.hostWindow else { return }
            switch filled {
            case .panel?:
                if !terminalHasKeyboard(in: window) { window.makeFirstResponder(nil) }
            case .inspector?:
                if !inspectorHasKeyboard(in: window) { window.makeFirstResponder(nil) }
            case .notebook?:
                break
            case nil:
                if window.firstResponder == nil || window.firstResponder === window {
                    returnKeyboardToPage(in: window)
                }
            }
        }
        // A dot on the tab while its kernel runs (#247).
        .onChange(of: activePage?.page.state.isBusy ?? false) { _, busy in
            if let window = tabController.hostWindow { WorkspaceTabs.markBusy(window, busy) }
        }
    }
    #endif

    #if os(macOS)
    /// `macPanelSync` with Zen mode: its View menu items and the fill it puts
    /// back (#1173). `restoreLayout` leaves it when a window opens in it.
    private var macZenSync: some View {
        macPanelSync
        .focusedSceneValue(\.zenToggles, ZenToggles(
            zen: inZen,
            toolbarShown: toolbarShown,
            toggleZen: toggleZen,
            toggleToolbar: { toolbarShown.toggle() }
        ))
        // After this update's other handlers: showing the panel or inspector
        // restores a layout, so the fill goes back once they have run.
        .onChange(of: zenRefill) { _, area in
            guard let area else { return }
            zenRefill = nil
            DispatchQueue.main.async { applyZenFill(area) }
        }
    }
    #endif

    var body: some View {
        #if os(macOS)
        // In three parts: as one expression the type checker gave up
        // (#356).
        macZenSync
        .menuKeysReadout()
        .focusedSceneValue(\.inspectorController, activePage != nil ? inspector : nil)
        .modifier(InspectorAvailability(
            inspector: inspector, shows: showsNotebook, fillsWindow: layout.filled == .inspector
        ) { layout.restore() })
        .focusedSceneValue(\.windowFill, activeIsTerminal ? nil : WindowFill(filled: layout.filled) {
            // The area with the keyboard: a panel terminal, the inspector, or the notebook.
            if layout.filled != nil {
                layout.restore()
            } else if panel.isShown, let window = tabController.hostWindow, terminalHasKeyboard(in: window) {
                layout.toggle(.panel)
            } else if inspector.isVisible, let window = tabController.hostWindow, inspectorHasKeyboard(in: window) {
                layout.toggle(.inspector)
            } else {
                layout.toggle(.notebook)
            }
        })
        .onChange(of: inspector.isShown) { _, shown in
            if !tabsWait.isHolding {
                inspectorShown = shown
                if UITestHarness.isActive {
                    UITestHarness.defaults.set(shown, forKey: "uitest.inspector.shown")
                }
            }
            layout.noteChange(of: .inspector, shown: shown)
            syncVariablesInspection()
        }
        .onChange(of: inspector.tab) { _, new in
            if !tabsWait.isHolding {
                inspectorTab = new.rawValue
                if UITestHarness.isActive {
                    UITestHarness.defaults.set(new.rawValue, forKey: "uitest.inspector.tab")
                }
            }
            syncVariablesInspection()
        }
        .onChange(of: inspector.width) { _, new in
            guard !tabsWait.isHolding else { return }
            inspectorWidth = new
            if UITestHarness.isActive {
                UITestHarness.defaults.set(new, forKey: "uitest.inspector.width")
            }
        }
        // A page loaded again forgets it was asked.
        .onChange(of: activePage?.page.state.variables == nil) { _, _ in
            tabController.ensureVariablesInspectionOnReload(wantsVariables: wantsVariables)
        }
        .onChange(of: activePage?.page.agent.snapshot == nil) { _, _ in
            tabController.ensureAgentInspectionOnReload(wantsAgent: wantsAgent)
        }
        // The app's commands in the page's palette (#1166): its sidebar and
        // inspector are the window's, so the page is told what they say, and
        // told again when a freshly loaded page first posts its state.
        .onChange(of: appCommandState) { _, _ in sendAppCommands() }
        .onAppear { sendAppCommands() }
        #else
        // Broken into helper properties so SwiftUI's type checker checks each
        // layer independently (same pattern as `macWindow` / `macPanelSync` above).
        iOSPresentations
        #endif
    }

    #if os(iOS)
    /// The iPhone's navigation stack: folder list root with the notebook pushed
    /// onto it (#209). The page lives in `phonePage` so it keeps running while
    /// the list shows and the list can open notebooks in it.
    private var iPhoneRoot: some View {
        NavigationStack(path: $phonePath) {
            // The index is a screen from this list (#1185); the row lives in
            // its Help section, beside Settings.
            sidebar(
                opened: { phonePath = [.notebook] },
                openReferenceIndex: { phonePath.append(.referenceIndex) }
            )
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarLeading) { appButtons }
            }
            .overlay {
                // The server didn't start: said here, not only on
                // the notebook screen.
                if model.url == nil, model.error != nil {
                    startProblem.background(Color(uiColor: .systemBackground))
                }
            }
            // Keeps the page in the window while the list shows.
            .background(ParkedPage(store: phonePage).frame(width: 1, height: 1))
            .onAppear {
                phonePage.park()
                // The iPhone sends no app commands; the test asks what it would (#1350).
                if UITestHarness.phoneAppCommands { UITestHarness.recordAppCommands(iPadAppCommandsJSON) }
            }
            .navigationDestination(for: PhoneScreen.self) { screen in
                switch screen {
                case .notebook:
                    notebook
                        // A reference pushed over this screen takes its views
                        // out of the window while SwiftUI still counts it host
                        // (#1185): the page waits in `parking`, which is in a
                        // window, and comes back here on Back, still running.
                        .onChange(of: phonePath) { _, path in
                            if phoneReferenceCoversNotebook(path) {
                                phonePage.park(coveredByReference: true)
                            } else if path.last == .notebook {
                                phonePage.rehost()
                            }
                        }
                        .onDisappear {
                            phonePage.park(coveredByReference: phoneReferenceCoversNotebook(phonePath))
                        }
                        .onAppear { phonePage.rehost() }
                case .referenceIndex:
                    // The index lists; a pick pushes the page (#1160, #1185).
                    ReferenceNavigator { page, anchor in
                        referenceRequest += 1
                        phonePath.append(.reference(page: page, anchor: anchor))
                    }
                    .navigationTitle(APIReferenceResources.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .modifier(PhoneReferenceChrome())
                case .reference(let page, let anchor):
                    // Insert goes to the notebook the list last opened, when
                    // it takes one, and then shows it (#1211).
                    APIReferenceView(
                        url: APIReferenceResources.pageURL(page: page, anchor: anchor),
                        token: referenceRequest,
                        insertTarget: { pageModel.state.takesReferenceExample ? pageModel : nil },
                        onInserted: { phonePath = phonePathAfterReferenceInsert(phonePath) }
                    )
                    .navigationTitle(APIReferenceResources.title)
                    .navigationBarTitleDisplayMode(.inline)
                    .modifier(PhoneReferenceChrome())
                }
            }
        }
        // Another place is another page, and another list (#758).
        .id(place)
        .task { model.startIfNeeded() }
        // Each start too: a quick restart can bring the same URL
        // back without `url` being seen to go nil (#640).
        .task(id: "\(model.serverStart) \(page?.absoluteString ?? "") \(place.mountPath)") {
            if let url = page {
                phonePage.load(url, page: pageModel, pageRoot: pageRoot, onOpenFile: openEditor)
            } else {
                // Stopped, to restart (Try Again, remotes, resume):
                // load the new server's page.
                phonePage.forget()
            }
        }
        .onChange(of: model.mountsVersion) {
            phonePage.update(pageRoot: pageRoot)
        }
    }

    /// The iPad's `NavigationSplitView` and window-size sidebar auto-hiding (#208).
    private var iPadSplitView: some View {
        GeometryReader { window in
            NavigationSplitView(columnVisibility: Binding(
                get: { columns.visibility },
                set: { visibility in
                    let next = SidebarColumns(visibility)
                    if next != .hidden, workspaceLayout.hidesSidebar {
                        workspaceLayout.restore()
                    }
                    columns = next
                })
            ) {
                sidebar(
                    opened: {
                        openFiles.showNotebook()
                        workspaceLayout.noteContentOpened()
                        // In portrait the sidebar covers the notebook:
                        // it gets out of the way once one is opened.
                        if portrait { columns = .hidden }
                    },
                    tabbed: true,
                    showTerminal: { id in
                        panel.selection = id
                        panel.isShown = true
                        workspaceLayout.notePanelVisibilityChange(shown: true)
                        if portrait { columns = .hidden }
                    })
            } detail: {
                iPadWorkspace
            }
            .onAppear {
                windowSize = window.size
                portrait = IPadLayout.shouldAutoHideSidebar(
                    width: window.size.width, height: window.size.height)
                if portrait, !workspaceLayout.hidesSidebar { columns = .hidden }
            }
            // Hide the sidebar in portrait or narrow Split View (< 600pt);
            // back in wide landscape, restore it unless Fill Screen is on.
            .onChange(of: window.size) { _, size in
                windowSize = size
                let shouldHide = IPadLayout.shouldAutoHideSidebar(
                    width: size.width, height: size.height)
                guard shouldHide != portrait else { return }
                portrait = shouldHide
                columns = ZenMode.iPadColumns(
                    inZen: inZen, portrait: shouldHide, hidesSidebar: workspaceLayout.hidesSidebar)
            }
        }
    }

    /// `iPadRoot` with Zen mode: its View menu items, the fill it puts back,
    /// and leaving it when a scene opens in it (#1173).
    private var iPadZenRoot: some View {
        iPadRoot
        .focusedSceneValue(\.zenToggles, UITestHarness.withholdsFocusedMenuValues ? nil : zenToggles)
        // The same toggles for the View menu while the focused value hasn't
        // reached it (#1219).
        .background {
            KeySceneProbe(zen: zenToggles, tabs: iPadTabCommandsValue, page: scenePage)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        // After this update's other handlers: showing the inspector clears a
        // fill, so the fill goes back once they have run.
        .onChange(of: zenRefill) { _, area in
            guard let area else { return }
            zenRefill = nil
            DispatchQueue.main.async { applyZenFill(area) }
        }
        .onAppear {
            guard !didExitZenOnLaunch else { return }
            didExitZenOnLaunch = true
            if inZen { exitZen(onLaunch: true) }
        }
    }

    /// The scene's active page, for the menus (#205, #1348).
    private var scenePage: PageModel? {
        isIPadTabbed ? iPadTabStore.activePageTab?.page : currentPageModel
    }

    /// This scene's Zen mode and toolbar, for the View menu (#1173).
    private var zenToggles: ZenToggles {
        ZenToggles(
            zen: inZen,
            toolbarShown: toolbarShown,
            toggleZen: toggleZen,
            toggleToolbar: { toolbarShown.toggle() }
        )
    }

    /// The iPad's split view with its focused scene values, inspector sync,
    /// tab commands, memory-warning hibernation, and bottom-panel state (#208, #276, #914).
    private var iPadRoot: some View {
        iPadSplitView
        // Keep ⌘, (Settings), ⌘4 (Find) and ⌘⇧F (Find in Notebook) active even
        // when the sidebar column is collapsed (#914, #1073).
        .background {
            Group {
                Button("Settings") { openSettingsSheet(tab: nil) }
                    .keyboardShortcut(AppMenuShortcut.settings)
                Button("Find") { triggerIPadSidebar(.find, focusFind: false) }
                    .keyboardShortcut(AppMenuShortcut.findTabIPad)
                Button("Find in Notebook") { triggerIPadSidebar(.find, focusFind: true) }
                    .keyboardShortcut(AppMenuShortcut.findInNotebook)
                // No ⌃⌘Z or ⌥⌘T here: a second button with a menu item's key
                // takes the key from the item, and the View menu showed no
                // key beside Enter Zen Mode and Hide Toolbar (#1219). The
                // items run in any scene state through `KeyScene`.
                // ⌘W when no command has it (#1242): the system's Close
                // Window would take it, closing the scene and the app with it.
                if UserMenuKeys.closeKeyIsFree(user: UserMenuKeyStore.shared.keys) {
                    Button("Close Window Guard") {}
                        .keyboardShortcut(IPadMenuShortcut.closeTab)
                }
            }
            .buttonStyle(.plain)
            .opacity(0)
            .accessibilityHidden(true)
            .frame(width: 0, height: 0)
        }
        // Every scene has the panel: a machine's terminals run on
        // the machine (#858), the rest on remotes.
        .focusedSceneValue(\.iPadPanel, IPadPanelToggle(shown: panelShown, toggle: togglePanel))
        .focusedSceneValue(
            \.iPadInspector,
            IPadInspectorToggle(
                available: iPadShowsNotebook,
                shown: inspectorOnScreen,
                toggle: toggleInspector
            )
        )
        .focusedSceneValue(
            \.iPadFill,
            IPadFillToggle(filled: workspaceLayout.filled, toggle: toggleIPadFill)
        )
        // Withheld under the test hook too, so the menus run their fallback to
        // `KeyScene.tabCommands` (#1456).
        .focusedSceneValue(\.iPadTabCommands, iPadFocusedTabCommands)
        .focusedSceneValue(\.iPadEditorDocument, iPadTabStore.activeEditorTab?.document)
        .modifier(IPadInspectorSync(
            inspector: inspector,
            page: currentPageModel,
            activeTabID: iPadTabStore.selectedID,
            pageForID: { id in iPadTabStore.session(id: id)?.pageTab?.page },
            showsNotebook: iPadShowsNotebook,
            mode: inspectorMode,
            inspectorShown: $inspectorShown,
            inspectorTab: $inspectorTab,
            inspectorWidth: $inspectorWidth,
            variablesSync: $variablesSync,
            agentSync: $agentSync,
            workspaceLayout: $workspaceLayout
        ))
        .onChange(of: workspaceLayout.hidesSidebar) { _, hides in
            if let next = ZenMode.iPadColumnsOnFillChange(
                inZen: inZen, portrait: portrait, hidesSidebar: hides
            ) {
                columns = next
            }
        }
        .onAppear {
            panel.resize(to: panelHeight, available: .infinity)
            sendAppCommands()
        }
        // The app's commands in the page's palette (#1166): its sidebar and
        // inspector are the scene's, so the page is told what they say, and
        // told again when a freshly loaded page first posts its state.
        .onChange(of: iPadAppCommandState) { _, _ in sendAppCommands() }
        // The iPad menu's commands in it too (#1167).
        .onChange(of: iPadMenuState) { _, _ in sendAppCommands() }
        .onChange(of: panel.height) { _, new in panelHeight = new }
        // However the last terminal closed, the next one opens
        // under the notebook, not filling the screen.
        .onChange(of: panel.terminals.isEmpty) { _, empty in
            if empty { workspaceLayout.setPanelFills(false) }
        }
        .onChange(of: iPadTabStore.selectedID) { _, _ in
            syncMachineFolderForCurrentPlace()
            deliverParkedLinkIfReady()
        }
        .onChange(of: model.places.map(\.place)) { _, currentPlaces in
            iPadTabStore.pruneRemovedPlaces(valid: Set(currentPlaces))
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            iPadTabStore.hibernateBackgroundTabs(preservingDirty: true)
        }
        .confirmationDialog(
            pendingEditorClose.map { "Save the changes to “\($0.document.name)”?" } ?? "",
            isPresented: Binding(
                get: { pendingEditorClose != nil },
                set: { if !$0 { pendingEditorClose = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingEditorClose
        ) { pending in
            Button("Save") {
                Task { @MainActor in
                    if await pending.document.save() {
                        completePendingEditorClose(pending)
                    }
                }
            }
            Button("Don’t Save", role: .destructive) {
                completePendingEditorClose(pending)
            }
        }
    }

    private var rootAlertsEnabled: Bool {
        sheetState.rootAlertsEnabled(coverShown: coverShown)
    }

    /// Opens the API Reference on the iPhone (#1185): Settings closes first,
    /// as the Mac's and iPad's do, then the page is pushed as a screen — the
    /// index's pick or the reference's own start. A reference screen already
    /// on top is kept, not stacked under another.
    private func openReferenceOnPhone() {
        sheetState.pendingSettings = false
        sheetState.dismissSettings()
        guard isPhone else {
            // The third root's sheet waits for Settings' sheet to finish
            // closing: one presented during that is dropped (#1209).
            Self.afterPresentationEnds { referenceSheetShown = true }
            return
        }
        let next = phonePathAfterOpeningReference(phonePath)
        if next != phonePath {
            referenceRequest += 1
            phonePath = next
        }
    }

    private func openSettingsSheet(tab: SettingsTab?) {
        if !coverShown {
            settingsPath = SettingsTab.iosPath(for: tab)
        }
        sheetState.requestSettings(coverShown: coverShown)
    }

    /// The iOS scene root with shared focused values and top-level alerts.
    private var iOSRoot: some View {
        Group {
            if isPhone {
                iPhoneRoot
            } else if drawsNativeChrome {
                iPadZenRoot
            } else {
                // Neither pad nor phone (no other idiom in this target, whose
                // family is iPhone and iPad): this stack has no reference
                // screen to push onto, so Help and Settings › Help show the
                // reference as a sheet, as a secondary scene's do (#1209).
                NavigationStack { notebook }
                    .sheet(isPresented: $referenceSheetShown) {
                        APIReferenceSheet { referenceSheetShown = false }
                    }
            }
        }
        .focusedSceneValue(
            \.pageModel,
            UITestHarness.withholdsFocusedMenuValues ? nil : scenePage)
        .focusedSceneValue(\.iPadPlace, currentPlace)
        .focusedSceneValue(
            \.iPadServerFolder,
            currentPlace.isMachine ? sidebarScope.map { FolderEntry.serverPath($0.folder) } : MountedFolders.appFolderName
        )
        // Help › API Reference (#423, #1160, #1185): on the iPad it opens the
        // scene's reference tab, beside the notebooks; on the iPhone, the
        // page as a screen from the list.
        .focusedSceneValue(
            \.showAPIReference,
            coverShown ? nil : APIReferenceAction(id: windowID, open: openAPIReference)
        )
        .modifier(KeychainAlert(model: model))
        // A link's alert shows on the topmost thing presented: the window,
        // the Settings sheet, or a cover. Only one of them takes it.
        .modifier(LinkAlert(
            links: links, isEnabled: rootAlertsEnabled, grant: startGrant, change: changeFolder
        ))
        .modifier(SwitchSaveAlert(coordinator: placeSwitchGuard, isEnabled: rootAlertsEnabled))
        .modifier(SwitchSaveAlert(coordinator: tabCloseGuard, isEnabled: rootAlertsEnabled))
        .onAppear {
            UITestHarness.applyAppearance()
            if isIPadTabbed {
                if !didRestoreIPadTabs {
                    didRestoreIPadTabs = true
                    restoreIPadTabs()
                }
            } else if !didApplyInitialOpen {
                didApplyInitialOpen = true
                if let path = UITestHarness.takeInitialOpenRelativePath() {
                    initialOpenPath = path
                    if isPhone { phonePath = [.notebook] }
                } else if isPhone, !UITestHarness.shouldSkipTabRestore {
                    reopenPhoneNotebook()
                }
            }
        }
        .background {
            Color.clear.modifier(
                SwitchSaveAlert(coordinator: model.kernelSwitchGuard, isEnabled: rootAlertsEnabled)
            )
            Color.clear.modifier(
                SwitchSaveAlert(coordinator: model.folderRemoveGuard, isEnabled: rootAlertsEnabled)
            )
            Color.clear.modifier(
                FolderErrorAlert(model: model, isEnabled: rootAlertsEnabled)
            )
        }
    }

    /// Spotlight indexing, Shortcuts/deep links, server start resets, and open
    /// text file tracking for iOS scenes.
    private var iOSSpotlightAndLinks: some View {
        iOSRoot
        // Spotlight (#305): the page's recents are indexed, a save updates
        // its entry, and a result opens here.
        .onChange(of: currentPageModel.state.recents, initial: true) { _, recents in
            // nil until the page reports: syncing then would drop every
            // entry, to index them all again a moment later. A machine's
            // notebooks have no files here: not in Spotlight (#758).
            guard recents != nil, currentPlace.indexesLocally else { return }
            SpotlightSettings.shared.sync(recents: recentFiles)
        }
        .onChange(of: model.mountsVersion) {
            guard currentPageModel.state.recents != nil, currentPlace.indexesLocally else { return }
            SpotlightSettings.shared.sync(recents: recentFiles)
        }
        .onChange(of: IPadDirtyObservation(
            tabID: isIPadTabbed ? iPadTabStore.selectedID : nil,
            dirty: currentPageModel.state.dirty
        )) { was, now in
            guard was.tabID == now.tabID else { return }
            DocumentEffects.notifyLocalSave(
                wasDirty: was.dirty, isDirty: now.dirty, path: currentPageModel.state.path,
                in: currentPlace, pageRoot: currentPageRoot
            ) { url in
                // The page's paths are from its own server's root / mounts (#883, #465).
                SpotlightSettings.shared.saved(url)
                _ = try? ShareNotebooks.shared()?.refresh(at: url)
            }
        }
        .onContinueUserActivity(CSSearchableItemActionType) { activity in
            _ = SpotlightSettings.shared.open(activity, with: openFromSpotlight)
        }
        // Notebooks asked to open by `OpenNotebookIntent` or `NewNotebookIntent` (#1002).
        // Gate on `phase == .active` so an inactive/background iPad scene never
        // steals the open or presents a folder-switch alert off-screen.
        .onChange(of: model.pendingIntentOpens, initial: true) { _, pending in
            guard !pending.isEmpty, phase == .active else { return }
            DispatchQueue.main.async(execute: drainPendingIntentOpensIfActive)
        }
        // A Shortcut a cell ran, calling back (ganymede-device#40), or a
        // link to open a notebook (#640) or Settings (#494).
        .onOpenURL { url in
            if LinkOpener.isShortcutsCallback(url) {
                KernelHost.shortcuts.handle(url)
            } else {
                // Nothing closes for a link: it may be from any web page,
                // and a shell, an SSH session or an edit would be lost.
                links.handle(
                    url,
                    root: model.serverRootFolder,
                    served: model.servedRoot,
                    mounts: model.mountTable,
                    openFiles: { OpenTextFiles.shared.all },
                    openSettings: { tab in
                        openSettingsSheet(tab: tab)
                    },
                    remotes: model.remotes,
                    openMachine: showMachineNotebook,
                    show: showNotebook
                )
                showThisDeviceForParkedLink()
            }
        }
        // A notebook waiting for another folder's server (#640).
        // The page ready, checked against the folder its server was
        // started on. Only on the transition: a page from before the
        // restart isn't the new folder's.
        .onChange(of: currentPageModel.ready) { _, ready in
            if ready {
                deliverParkedLinkIfReady()
            }
        }
        // The page goes with its server, on every layout: commands and a
        // waiting notebook wait for the next page's state, not the old
        // page's.
        .onChange(of: model.startsRequested, initial: true) { _, start in
            pageModel.reset(forStart: start)
            if isIPadTabbed {
                iPadTabStore.resetForServerStart(start)
            }
        }
        .onChange(of: openTextFiles, initial: true) { _, paths in
            OpenTextFiles.shared.set(paths, for: windowID)
        }
        .onDisappear { OpenTextFiles.shared.set([], for: windowID) }
        .onChange(of: model.serverRootFolder) { _, root in links.rootChanged(to: root) }
        .onChange(of: model.startFailures) {
            links.startFailed(on: model.failedRoot, reason: model.error)
        }
    }

    private var iOSSettingsSheet: some View {
        NavigationStack(path: $settingsPath) {
            SettingsScreen(
                page: currentPageModel,
                done: { sheetState.dismissSettings() },
                // Settings › Help › API Reference (#1160, #1185): the sheet
                // closes and the scene opens its reference — the iPad's tab
                // beside the notebooks, the iPhone's page as a screen.
                openReference: {
                    if isIPadTabbed {
                        sheetState.dismissSettings()
                        iPadTabStore.openReference(page: nil, anchor: nil)
                        workspaceLayout.noteContentOpened()
                    } else {
                        openReferenceOnPhone()
                    }
                }
            )
        }
        .environment(model)
        .modifier(LinkAlert(links: links, isEnabled: !coverShown, grant: startGrant, change: changeFolder))
        .modifier(SwitchSaveAlert(coordinator: placeSwitchGuard, isEnabled: !coverShown))
        .modifier(FolderErrorAlert(model: model, isEnabled: !coverShown))
        .fileImporter(isPresented: $settingsPicking, allowedContentTypes: [.folder], onCompletion: linkFolderPicked)
    }

    private func iOSTerminalCover(for request: TerminalRequest) -> some View {
        NavigationStack {
            TerminalWindow(target: request.target)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Close") { terminal = nil }
                    }
                }
        }
        .environment(model)
        .modifier(LinkAlert(links: links, grant: startGrant, change: changeFolder))
        .modifier(SwitchSaveAlert(coordinator: placeSwitchGuard))
        .modifier(FolderErrorAlert(model: model, isEnabled: true))
        .fileImporter(isPresented: $coverPicking, allowedContentTypes: [.folder], onCompletion: linkFolderPicked)
    }

    private func iOSEditorCover(for request: EditorRequest) -> some View {
        // A link closes nothing: an editor may have unsaved edits. Its
        // alert, and the folder picker a grant needs, are its own.
        NavigationStack {
            EditorWindow(request: request) { editing = nil }
        }
        .environment(model)
        .modifier(LinkAlert(links: links, isEnabled: terminal == nil, grant: startGrant, change: changeFolder))
        .modifier(SwitchSaveAlert(coordinator: placeSwitchGuard, isEnabled: terminal == nil))
        .modifier(FolderErrorAlert(model: model, isEnabled: terminal == nil))
        .fileImporter(isPresented: $coverPicking, allowedContentTypes: [.folder], onCompletion: linkFolderPicked)
    }

    /// What was open (#1225): kept as it changes, and the iPad scene's own
    /// saved tabs taken when they arrive late.
    private var iOSLastOpen: some View {
        iOSSpotlightAndLinks
        .onChange(of: iPadRestorableSnapshot) { _, snapshot in keepIPadTabs(snapshot) }
        .onChange(of: savedIPadTabs) { _, saved in restoreArrivedIPadTabs(saved) }
        .onChange(of: phoneShown) { old, new in keepPhoneNotebook(from: old, to: new) }
        .onChange(of: phase) { old, new in keepIPadTabs(from: old, to: new) }
        .onChange(of: sceneSessionID) { _, _ in noteNotebookScene() }
        .modifier(SceneSessionTracking(isEnabled: isIPadTabbed, sessionID: $sceneSessionID))
    }

    /// Top-level iOS presentations (Settings sheet, full-screen covers, folder
    /// picker) and scene-phase lifecycle hooks.
    private var iOSPresentations: some View {
        iOSLastOpen
        // Opened again from the root, not where the last visit ended.
        .sheet(isPresented: $sheetState.settings, onDismiss: {
            let reopensSettings = sheetState.pendingSettings
            sheetState.settingsDismissed(coverShown: coverShown)
            if !reopensSettings || !sheetState.settings {
                settingsPath = []
            }
        }) {
            iOSSettingsSheet
        }
        .onReceive(NotificationCenter.default.publisher(for: .showAppSettings)) { note in
            let sender = note.object as? PageModel
            let matches = (sender === currentPageModel)
                || (isIPadTabbed && iPadTabStore.allPageTabs.contains { $0.page === sender })
            guard matches else { return }
            let tab = note.userInfo?["tab"] as? SettingsTab
            if inspectorSheetShown {
                closeInspector()
                Self.afterPresentationEnds { openSettingsSheet(tab: tab) }
            } else {
                openSettingsSheet(tab: tab)
            }
        }
        .fullScreenCover(item: $terminal) { request in
            iOSTerminalCover(for: request)
        }
        .fullScreenCover(item: $editing) { request in
            iOSEditorCover(for: request)
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            switch pickPurpose {
            case .openFolder:
                switch result {
                case .success(let folder):
                    Task { @MainActor in
                        _ = await model.addFolder(folder, afterDismiss: true)
                    }
                case .failure(let error):
                    if (error as? CocoaError)?.code != .userCancelled {
                        model.setFolderError(
                            "Ganymede couldn’t add the folder: \(error.localizedDescription)",
                            afterDismiss: true
                        )
                    }
                }
            case .grantForLink:
                linkFolderPicked(result)
            }
        }
        .onChange(of: phase, initial: true) { oldPhase, phase in
            // Files with edits but no screen of their own (a save on the
            // way back to the notebook failed): iOS may end the scene.
            // Tear down SSH tunnels once background saving finishes so local
            // forwards live only while the app is active (#707).
            if phase == .background, oldPhase != .background {
                openFiles.saveHidden()
                // Open iPad editor tabs are mounted in `IPadTabHost` as
                // `EditorWindow(document:embeddedInTab: true)`, whose own
                // `.editorBackgroundSave(document:model:)` coordinates saves
                // with `UIBackgroundTask` and SSH tunnel teardown (#1066).
                model.beginBackgroundSave()
                saveNotebookOnBackground {
                    model.endBackgroundSave()
                }
            }
            if phase == .active {
                model.sceneBecameActive()
                if isIPadTabbed {
                    for tab in iPadTabStore.livePageTabs {
                        (tab.page.webView?.navigationDelegate as? WebViewCoordinator)?.reloadIfTerminated()
                    }
                } else {
                    (currentPageModel.webView?.navigationDelegate as? WebViewCoordinator)?.reloadIfTerminated()
                }
                Task { await model.resumeServerIfNeeded() }
                SpotlightSettings.shared.syncIfStale()
                LinkFolderStore.shared.withAccess { _ in
                    _ = WidgetCleanup.pruneMissing()
                }
                if !model.pendingIntentOpens.isEmpty {
                    DispatchQueue.main.async(execute: drainPendingIntentOpensIfActive)
                }
            }
        }
    }
    #endif

    #if os(macOS)
    private var activePage: PageTabState? { tabController.activePage }
    private var activeEditor: EditorTabState? { tabController.activeEditor }
    private var activeTerminal: TerminalTabState? { tabController.activeTerminal }
    private var activeIsTerminal: Bool { activeTerminal != nil }
    private var restorableSnapshot: String { tabController.restorableTabSet.encoded() }

    private var activePlace: Place {
        tabController.activePlace(using: { model.place(for: $0) })
    }

    private var activeSidebarRoot: URL {
        activePage?.sidebarRoot
            ?? activeEditor?.sidebarRoot
            ?? tabController.activeReference?.sidebarRoot
            ?? activeTerminal?.sidebarRoot
            ?? model.root
    }

    private var wantsVariables: Bool {
        inspector.wantsVariables(showsNotebook: showsNotebook, in: layout)
    }

    private var wantsAgent: Bool {
        inspector.wantsAgent(showsNotebook: showsNotebook, in: layout)
    }

    private func syncVariablesInspection() {
        tabController.syncVariablesInspection(wantsVariables: wantsVariables)
        tabController.syncAgentInspection(wantsAgent: wantsAgent)
    }

    /// What the app's commands in the page's palette depend on (#1166): the
    /// window sends its active page a new list whenever any of it changes.
    private var appCommandState: AppCommandState {
        AppCommandState(
            page: activePage?.id,
            ready: activePage?.page.ready ?? false,
            sidebarShown: sidebarShown && layout.filled == nil,
            sidebarAvailable: true,
            filled: layout.filled,
            inspectorShown: inspector.isVisible,
            inspectorAvailable: showsNotebook,
            zen: inZen,
            toolbarShown: toolbarShown
        )
    }

    /// Sends the active page the app's commands (#1166), for its palette: a
    /// filled area folds the sidebar away, so it counts as hidden.
    private func sendAppCommands() {
        guard let page = activePage?.page else { return }
        var items = AppCommandList.items(
            sidebarShown: appCommandState.sidebarShown,
            sidebarAvailable: appCommandState.sidebarAvailable,
            inspectorShown: appCommandState.inspectorShown,
            inspectorAvailable: appCommandState.inspectorAvailable,
            zen: appCommandState.zen,
            toolbarShown: appCommandState.toolbarShown,
            userKeys: UserMenuKeyStore.shared.keys
        )
        // The menu bar's own items, with their current titles and state (#1167).
        if let menu = NSApp.mainMenu { items += MenuCommands.items(in: menu) }
        // Their other fixed keys, for the conflict check (#1169).
        items += FixedMenuKeys.items(FixedMenuKeys.mac)
        // One row per sidebar navigator tab (#1193).
        items += NavigatorTabCommands.items(tabs: NavigatorTab.tabs(for: activePlace), platform: .mac)
        page.run("app-commands", arg: AppCommandList.json(items))
    }

    /// Runs one of the app's commands from the page's palette (#1166), as the
    /// View menu item it stands for does.
    private func runAppCommand(_ id: String) {
        let view: String
        switch AppCommandRoute.route(id) {
        case .menu(let id):
            // A menu item runs as the menu runs it (#1167), after this
            // WebKit callback returns: Close or Open… would otherwise run
            // inside it.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let menu = NSApp.mainMenu { _ = MenuCommands.run(id: id, in: menu) }
                }
            }
            return
        case .resend:
            // The page asks for a fresh list when its palette opens, as the
            // menus' state may have changed without the window's (#1167).
            sendAppCommands()
            return
        case .view(let id):
            view = id
        }
        switch view {
        case "toggle-sidebar": toggleSidebarFromCommand()
        case ZenMenu.zenID: toggleZen()
        case ZenMenu.toolbarID: toolbarShown.toggle()
        case "toggle-inspector":
            // As `InspectorCommands` disables View › Show/Hide Inspector for
            // a tab without a notebook (#729).
            guard inspector.available else { return }
            inspector.toggle()
        default:
            // A navigator tab (#1193), as its key shows it.
            if let tab = NavigatorTabCommands.tab(for: view, in: NavigatorTab.tabs(for: activePlace)) {
                showNavigatorTab(tab)
            }
        }
    }

    /// Brings the sidebar back when it is folded or an area fills over it, as
    /// the sidebar's own keys do (#879).
    private func showSidebarColumn() {
        layout.restore()
        sidebarShown = true
    }

    /// Shows the sidebar's `tab` (#1193): the sidebar first, then the request
    /// `NavigatorSidebar` takes, which it also takes on mounting.
    private func showNavigatorTab(_ tab: NavigatorTab) {
        showSidebarColumn()
        sidebarTabRequest = IPadSidebarAction(tab: tab, focusFind: false)
    }

    /// Shows or hides the sidebar as the split view's binding setter does
    /// (#1166): a filled area folds it away, so showing it restores the
    /// layout first.
    private func toggleSidebarFromCommand() {
        switch SidebarToggle.action(shown: sidebarShown, foldedByFill: layout.filled != nil) {
        case .hide:
            sidebarShown = false
        case .show:
            sidebarShown = true
        case .restoreAndShow:
            layout.restore()
            sidebarShown = true
        }
    }

    /// Whether the window is in Zen mode (#1173).
    private var inZen: Bool { !zenSnapshot.isEmpty }

    /// The window's layout as it is now, as Zen mode saves and compares it.
    private var currentZenSnapshot: ZenSnapshot {
        ZenSnapshot(
            sidebar: sidebarShown,
            inspector: inspector.isShown,
            panel: panel.isShown,
            toolbar: toolbarShown,
            filled: layout.filled
        )
    }

    /// View › Enter / Exit Zen Mode (⌃⌘Z), and the palette's row (#1173).
    /// Not while the window waits for what it saved (#1224).
    private func toggleZen() {
        guard !tabsWait.isHolding else { return }
        if inZen { exitZen() } else { enterZen() }
    }

    /// Saves the layout, then hides the sidebar, inspector, panel and
    /// toolbar, and restores a filled layout. The status bar goes by the
    /// setting, as `inZen` says.
    private func enterZen() {
        let plan = ZenMode.enter(current: currentZenSnapshot)
        zenSnapshot = plan.snapshot
        applyZenLayout(plan.layout)
    }

    /// Puts back the layout from before Zen mode, keeping what was shown
    /// during it. A window opening in Zen mode has not read its saved
    /// inspector yet, so it compares with what it stored, and with what was
    /// opened while it waited.
    private func exitZen(onLaunch: Bool = false) {
        let now = onLaunch
            ? ZenSnapshot(
                sidebar: sidebarShown, inspector: inspectorShown || inspector.isShown,
                panel: panelShown || panel.isShown, toolbar: toolbarShown, filled: nil)
            : currentZenSnapshot
        let plan = ZenMode.exit(stored: zenSnapshot, now: now, onLaunch: onLaunch)
        zenSnapshot = plan.snapshot
        applyZenLayout(plan.layout)
    }

    /// Applies what a plan says the window shows.
    private func applyZenLayout(_ shown: ZenSnapshot) {
        sidebarShown = shown.sidebar
        toolbarShown = shown.toolbar
        // Also what the window stored, which its first appearance reads.
        inspectorShown = shown.inspector
        inspector.isShown = shown.inspector
        panelShown = shown.panel
        if shown.panel {
            panel.show(startingOn: activeWindowTerminal)
        } else {
            panel.isShown = false
        }
        layout.restore()
        zenRefill = shown.filled
    }

    private func applyZenFill(_ area: WindowArea) {
        layout.restore()
        layout.toggle(area)
    }

    private var isBlankWindow: Bool {
        handoff == nil && tabController.sessions.count == 1 && activePage != nil && activePage?.target == nil
    }

    /// Only this Mac's local windows (embedded or routed through the
    /// background server, #954) take the Finder's open requests, and only
    /// single blank page windows count as blank (#740, #904). A window still
    /// waiting for its saved tabs takes none (#1224).
    private func noteOpenRequests() {
        if !tabsWait.isHolding && activePlace.isLocalPlace && activePage != nil {
            model.openRequests.register(windowID, blank: isBlankWindow)
        } else {
            model.openRequests.unregister(windowID)
        }
    }

    private func takeOpenRequests() {
        guard activePlace.isLocalPlace, let activePage else { return }
        let (shown, others) = model.openRequests.take(blank: isBlankWindow)
        if let shown { show(shown, in: activePage) }
        for other in others {
            WorkspaceTabs.openOrFocusTab(model.routeLocalTarget(other), preferredWindow: tabController.hostWindow) {
                openWindow(value: $0)
            }
        }
    }

    /// Shows `shown` in `pageTab`: the page loads it.
    private func show(_ shown: WindowTarget, in pageTab: PageTabState) {
        let routed = model.routeLocalTarget(shown)
        pageTab.show(
            routed,
            placeResolver: { model.place(for: $0) },
            thisMacRoot: { model.thisMacRoot(for: $0) }
        )
        if pageTab.id == tabController.selectedID, !tabsWait.isHolding {
            target = routed
        }
    }

    /// The sidebar's folder as this window last had it, if it was saved.
    /// Only a location of this window's own place.
    private func restoreSidebar(in pageTab: PageTabState) {
        let tabPlace = pageTab.place(using: { model.place(for: $0) })
        guard let saved = FolderEntry.location(storageKey: savedSidebar),
              FolderEntry.isLocation(saved, in: tabPlace)
        else { return }
        pageTab.sidebarRoot = saved
    }

    /// What a new terminal in this window runs on (#858), as File > New
    /// Terminal and the panel's + ask.
    private var activeWindowTerminal: TerminalTarget? {
        if let activePage {
            return activePage.windowTerminal(
                place: activePlace, remotes: model.remotes,
                thisMacRoot: model.thisMacRoot(for: activePlace))
        }
        if let activeEditor {
            return WindowScope(place: activePlace, serverFolder: FolderEntry.serverPath(activeEditor.sidebarRoot))
                .terminalTarget(
                    notebook: nil, remotes: model.remotes,
                    thisMacRoot: model.thisMacRoot(for: activePlace))
        }
        if let activeTerminal {
            return activeTerminal.target
        }
        return nil
    }

    /// A machine's name, for its window's title and subtitle.
    private var activeMachineName: String? {
        activePlace.machineID.flatMap(model.machineName(_:))
    }

    /// The notebook's status line (#812): where it is saved and runs, from
    /// the window's place and the kernel location setting, not the page's
    /// own words; nil with no notebook open.
    private var activeHeaderStatus: HeaderStatus? {
        activePage?.headerStatus(place: activePlace, machineName: activeMachineName, locations: model.kernelLocations)
    }

    /// This window's files: this Mac's disk, or the machine's through the
    /// app's mount. Nil for a machine until the server listens.
    private var fileSource: (any FileSource)? {
        guard let id = activePlace.machineID else { return LocalFileSource() }
        let localRoot = MachineFileSource.localRoot(for: activePlace, thisMacRoot: model.thisMacRoot(for: activePlace))
        return model.serverURL.map { MachineFileSource(id: id, server: $0, localRoot: localRoot) }
    }

    private var sidebar: some View {
        Group {
            if let source = fileSource {
                NavigatorSidebar(
                    folder: activeSidebarRoot,
                    source: source,
                    place: activePlace,
                    page: activePage?.page,
                    tabControllers: { SidebarFileMoves.everyWindow(first: tabController) },
                    panel: activeIsTerminal ? nil : panel,
                    startFolderNotice: activePage?.startFolderNotice,
                    onDismissStartFolderNotice: { activePage?.startFolderNotice = nil },
                    onChangeFolder: { newFolder in
                        setActiveSidebarRoot(newFolder)
                    },
                    onMissingStartFolder: { root, notice in
                        setActiveSidebarRoot(root, fallenBackToRoot: true)
                        activePage?.startFolderNotice = notice
                    },
                    // The column the sidebar's keys bring back (#879): the
                    // window folds it, or an area fills over it.
                    showSidebar: showSidebarColumn,
                    tabRequest: sidebarTabRequest,
                    onConsumeTabRequest: { sidebarTabRequest = nil },
                    onOpenNotebook: openNotebookFromSidebar,
                    onNewNotebook: newNotebookFromSidebar,
                    onOpenReference: { page, anchor in
                        openReferenceFromSidebar(page: page, anchor: anchor)
                    }
                ) { path in
                    openFile(path, in: activePlace)
                }
                // Tint the system's sidebar glass directly (#896) rather than
                // laying `.background(Color("SidebarTint").ignoresSafeArea())`
                // inside `contentView`: an unclipped SwiftUI background paints
                // over the rounded floating panel on macOS 26 and the top
                // `NSScrollPocket` on macOS 27. The lists hide their own
                // background so the tinted glass shows behind their rows.
                .background(SidebarGlassTint())
                // A restarted server has a new address and token, and switching
                // between machines resets machine-scoped navigator state.
                .id(activePlace.isMachine ? "\(activePlace.mountPath)|\(model.serverURL?.absoluteString ?? "")" : nil)
            } else {
                ProgressView()
            }
        }
    }

    private var tabNewMenuItems: TabNewMenuItems {
        let machines = model.places.filter { !$0.place.isLocalPlace }
        return TabNewMenuItems(
            machines: machines,
            onNewNotebook: {
                let nextTarget = model.routeLocalTarget(
                    WindowTarget.newTab(
                        place: activePlace, folder: activeSidebarRoot, root: model.root,
                        startFolder: model.startFolder(for: activePlace))
                )
                let nextPlace = model.place(for: nextTarget)
                let nextMachine = nextPlace.machineID.flatMap(model.machineName(_:))
                tabController.addPageTab(
                    target: nextTarget,
                    place: nextPlace,
                    machineName: nextMachine,
                    thisMacRoot: model.thisMacRoot(for: nextPlace)?.path,
                    reuseExisting: false
                )
            },
            onNewConsole: {
                let localFolder = activePlace.isThisDevice
                    ? activeSidebarRoot
                    : (model.thisMacRoot(for: activePlace) ?? model.root)
                let consoleTarget = WindowTarget.console(folder: localFolder, id: UUID())
                tabController.addPageTab(
                    target: consoleTarget,
                    place: .thisDevice,
                    machineName: nil,
                    reuseExisting: false
                )
            },
            onNewTerminal: {
                let fallbackFolder = activePlace.isThisDevice
                    ? activeSidebarRoot
                    : (model.thisMacRoot(for: activePlace) ?? model.root)
                let terminalTarget = activeWindowTerminal ?? .local(folder: fallbackFolder)
                tabController.addTerminalTab(target: terminalTarget, sidebarRoot: activeSidebarRoot)
            },
            onOpenMachine: { entry in
                guard let machineTarget = WindowTarget.root(
                    of: entry.place, device: model.root, startFolder: model.startFolder(for: entry.place)
                ) else { return }
                tabController.addPageTab(
                    target: machineTarget,
                    place: entry.place,
                    machineName: entry.title,
                    thisMacRoot: model.thisMacRoot(for: entry.place)?.path,
                    reuseExisting: true
                )
            }
        )
    }

    private func openNotebookFromSidebar(_ serverPath: String) {
        let target: WindowTarget?
        if let id = activePlace.machineID {
            target = WindowTarget.machine(id, path: serverPath, isFolder: false)
        } else {
            let path = "/" + serverPath.drop { $0 == "/" }
            target = WindowTarget(opening: URL(fileURLWithPath: path))
        }
        guard let target else { return }
        let routed = model.routeLocalTarget(target)
        let resolvedPlace = model.place(for: routed)
        let resolvedMachine = resolvedPlace.machineID.flatMap(model.machineName(_:))
        tabController.addPageTab(
            target: routed,
            place: resolvedPlace,
            machineName: resolvedMachine,
            thisMacRoot: model.thisMacRoot(for: resolvedPlace)?.path,
            reuseExisting: true
        )
    }

    /// A page or an entry picked in the sidebar's Reference tab (#1160):
    /// opens, or reuses, this window's reference tab in the main view.
    private func openReferenceFromSidebar(page: String?, anchor: String?) {
        _ = tabController.openReference(
            page: page,
            anchor: anchor,
            sidebarRoot: activeSidebarRoot
        )
    }

    /// New Notebook / New Notebook Here from the sidebar while an editor or
    /// terminal tab is active: resolves the tab and folder the same way as
    /// ⌘N, so a folder rerouted onto the background server gets that
    /// server's root-relative path instead of a `/`-relative one (#1115).
    private func newNotebookFromSidebar(_ serverPath: String) {
        tabController.openNewNotebookTab(
            requestedFolder: serverPath,
            defaultRoot: model.root,
            placeResolver: { model.place(for: $0) },
            startFolder: { model.startFolder(for: $0) },
            routeLocal: { model.routeLocalTarget($0) },
            machineName: { $0.machineID.flatMap(model.machineName(_:)) },
            thisMacRoot: { model.thisMacRoot(for: $0)?.path }
        )
    }

    /// Updates the active tab's sidebar folder when stepping up to a machine
    /// parent folder or falling back from a missing start folder (#827).
    private func setActiveSidebarRoot(_ newFolder: URL, fallenBackToRoot: Bool = false) {
        let serverPath = FolderEntry.serverPath(newFolder)
        if let activePage {
            activePage.sidebarRoot = newFolder
            if case .machineFolder(let id, _) = activePage.effectiveTarget,
               !activePage.page.state.hasNotebook,
               let next = WindowTarget.machine(id, path: serverPath, isFolder: true) {
                activePage.target = next
                if !activePage.page.ready {
                    activePage.loaded = next
                } else {
                    activePage.page.run("set-dir", arg: serverPath)
                }
                if !tabsWait.isHolding { target = next }
                tabController.syncPageTab(id: activePage.id, place: activePlace, machineName: activeMachineName)
            } else {
                activePage.page.run("set-dir", arg: serverPath)
            }
            _ = fallenBackToRoot
        } else if let activeEditor {
            activeEditor.sidebarRoot = newFolder
        } else if let reference = tabController.activeReference {
            reference.sidebarRoot = newFolder
        } else if let activeTerminal {
            activeTerminal.sidebarRoot = newFolder
        }
    }

    private func openFile(_ path: String, in place: Place) {
        let request = EditorRequest(path: path, place: place)
        WorkspaceTabs.openEditor(request, preferredWindow: tabController.hostWindow) {
            openWindow(value: $0)
        }
    }

    private func canMoveTerminalToPanel(_ terminalTab: TerminalTabState) -> Bool {
        guard terminalTab.canMoveToPanel, TerminalHandoff.shared.canMove(terminalTab.handoffID) else {
            return false
        }
        if tabController.sessions.count > 1 { return true }
        if let window = tabController.hostWindow {
            return PanelController.nearest(to: window) != nil
        }
        return false
    }

    private func moveTerminalTabToPanel(_ terminalTab: TerminalTabState) {
        let handoff = terminalTab.handoffID
        if tabController.sessions.count > 1 {
            let terminal = PanelTerminal(id: handoff, target: terminalTab.target)
            let panel = self.panel
            let moving = TerminalHandoff.shared.move(handoff) {
                panel.adopt(terminal)
            }
            guard moving else { NSSound.beep(); return }
            _ = tabController.removeSession(terminalTab.id)
            return
        }
        guard let window = tabController.hostWindow,
              let nearest = PanelController.nearest(to: window)
        else {
            NSSound.beep()
            return
        }
        let terminal = PanelTerminal(id: handoff, target: terminalTab.target)
        let targetPanel = nearest.panel
        let moving = TerminalHandoff.shared.move(handoff) { [weak host = nearest.window] in
            targetPanel.adopt(terminal)
            host?.makeKeyAndOrderFront(nil)
        }
        guard moving else { NSSound.beep(); return }
        window.performClose(nil)
    }

    /// Its folder, and whether it shows the start screen (no notebook),
    /// for the window that opens after the last one closes (#416).
    private func noteWindow(_ window: NSWindow) {
        let shown = activePage?.effectiveTarget
        var start = false
        if tabController.sessions.count == 1, let shown {
            start = true
            switch shown {
            case .file, .console, .machineFile: start = false
            default: break
            }
        }
        // A machine's folder is no folder for a start window on this Mac.
        WorkspaceTabs.note(
            window, target: shown, folder: activePlace.isThisDevice ? activeSidebarRoot : nil, start: start)
        noteSurface(window)
    }

    /// A notebook's window is one surface (#892): the window behind the
    /// toolbar and the title-bar band above it take the page's own window
    /// colour, so no strip of the system's near-black or grey sits between
    /// the top edge and the page. A console's, a folder's and a machine's
    /// window go back to the system's window colour.
    ///
    /// Set once per window and state, never on every layout pass: assigning a
    /// window's background colour from a layout or render pass sent AppKit
    /// round in circles, the main thread redrawing the window forever (the
    /// toolbar read the assignment back as a preference change). The set
    /// below is what makes "once" possible — two dynamic catalog colours
    /// never compare equal, so the colour alone can't tell whether this
    /// window already has it.
    private func noteSurface(_ window: NSWindow) {
        NotebookSurfaceTracker.shared.apply(
            to: window,
            usesPageSurface: usesPageSurface,
            theme: ThemeStore.shared.currentTheme
        )
    }

    private func bringForward(_ window: NSWindow) {
        window.makeKeyAndOrderFront(nil)
        model.openRequests.broughtForward()
    }

    /// Whether the active tab shows a notebook, which the inspector is for
    /// (#729): not a console, a data file, an editor, a terminal, or the start screen.
    private var showsNotebook: Bool {
        activePage?.showsNotebook ?? false
    }

    /// Whether the window's toolbar and backdrop use `Color("WindowBackground")`
    /// from frame 0 (#892, #905) so notebook, folder, loading, and editor tabs
    /// never flash plain system grey before the page finishes loading.
    private var usesPageSurface: Bool {
        activeEditor != nil || (activePage != nil && !activePlace.isMachine)
    }

    /// What the window and its tab are called.
    private var activeWindowTitle: String {
        if let activePage {
            return activePage.windowTitle(machineName: activeMachineName)
        }
        if let activeEditor {
            return activeEditor.windowTitle(machineName: activeMachineName)
        }
        if let activeTerminal {
            return activeTerminal.windowTitle(defaultTitle: model.title(for: activeTerminal.target))
        }
        return tabController.activeSession?.descriptor.title ?? "Ganymede"
    }

    private var activeSubtitle: String {
        guard activePage != nil else { return "" }
        return showsNotebook ? "" : WindowTarget.subtitle(header: activeHeaderStatus, machineName: activeMachineName)
    }

    private var activeToolbarMode: WorkspaceToolbar.Mode {
        switch tabController.activeSession?.payload {
        case .page(let tab):
            return .page(
                page: tab.page,
                document: tab.document,
                panel: activePlace.isThisDevice ? panel : nil,
                place: activePlace,
                header: activeHeaderStatus,
                title: showsNotebook ? activeWindowTitle : nil,
                inspectorShown: showsNotebook ? inspector.isShown : nil,
                toggleInspector: { inspector.toggle() },
                panelShown: panel.isShown,
                toggleTerminalPanel: { panel.toggle(startingOn: activeWindowTerminal) }
            )
        case .editor(let tab):
            return .editor(document: tab.document)
        case .terminal(let tab):
            return .terminal(canMoveToPanel: canMoveTerminalToPanel(tab)) {
                moveTerminalTabToPanel(tab)
            }
        case .reference:
            // The reference has no toolbar of its own: the strip and the
            // status bar remain (#1160).
            return .empty
        case nil:
            return .empty
        }
    }

    /// The page asks for a tab (`openTab`): a notebook or data file, or a
    /// new DuckDB console. Local places resolve paths against their active
    /// root (embedded `/` or the background server's `root_dir`, #954); a
    /// connected machine opens its own `.machineFile` target.
    private func openTab(_ request: TabRequest, in place: Place) {
        let root = place.isLocalPlace ? model.pageRoot(for: place).url : model.serverRootFolder
        guard let base = request.target(root: root, place: place) else { return }
        let next = place.isLocalPlace ? model.routeLocalTarget(base) : base
        WorkspaceTabs.openOrFocusTab(next, preferredWindow: tabController.hostWindow) {
            openWindow(value: $0)
        }
    }

    /// Why this window's loopback server wasn't trusted as This Mac (#887),
    /// or why a local window fell back to the embedded server while the
    /// background server is enabled (#954); nil for non-loopback servers and
    /// windows running on a verified This Mac server.
    private var thisMacNotice: String? {
        model.thisMacNotice(for: activePlace, target: activePage?.effectiveTarget ?? target)
    }

    /// The active tab content, with the bottom panel under it (#248), and the status
    /// bar under the workspace (#882). The panel stays in the view tree
    /// while hidden, so its terminals keep running.
    private var workspace: some View {
        GeometryReader { whole in
            VStack(spacing: 0) {
                if let notice = thisMacNotice {
                    ThisMacNoticeBar(message: notice)
                }
                HStack(spacing: 0) {
                    // Areas folded by another filling the window (#250): one
                    // click brings the layout back with that area showing.
                    if layout.filled != nil, !leadingStrip.isEmpty {
                        FoldedStrip(items: leadingStrip, axis: .vertical)
                        Divider()
                    }
                    ZStack {
                        notebookAndPanel
                            .opacity(layout.filled == .inspector ? 0 : 1)
                            .allowsHitTesting(layout.filled != .inspector)
                            .accessibilityHidden(layout.filled == .inspector)
                        if layout.filled == .inspector, let activePage {
                            Inspector(
                                inspector: inspector, page: activePage.page, available: whole.size.width,
                                fills: true, toggleFill: { layout.toggle(.inspector) }
                            )
                        }
                    }
                    if layout.filled == nil, inspector.isShown, showsNotebook, let activePage {
                        Inspector(
                            inspector: inspector, page: activePage.page, available: whole.size.width,
                            fills: false, toggleFill: { layout.toggle(.inspector) }
                        )
                    } else if layout.folds(.inspector), showsNotebook {
                        Divider()
                        FoldedStrip(
                            items: InspectorTab.allCases.map { tab in
                                FoldedStrip.Item(title: tab.title, systemImage: tab.systemImage) {
                                    layout.restore()
                                    inspector.show(tab)
                                }
                            },
                            axis: .vertical
                        )
                    }
                }
                let barDrawn = ZenMode.showsStatusBar(
                    preference: statusBarShown, zen: inZen, hideInZen: zenHidesStatusBar)
                if barDrawn {
                    let activeBar = StatusBarContent.showsContent(
                        barShown: barDrawn, showsNotebook: showsNotebook, filled: layout.filled)
                    let barContent = activePage.map {
                        StatusBarContent.make(header: activeHeaderStatus, state: $0.page.state)
                    } ?? StatusBarContent()
                    StatusBar(
                        active: activeBar,
                        content: barContent,
                        page: activePage?.page
                    )
                }
            }
        }
    }

    /// The notebook's title for its strip while another area fills the
    /// window (#250, #867): the window's own, so a notebook the page
    /// titled says that, not its file's name.
    private var notebookTitle: String {
        activePage?.notebookTitle(machineName: activeMachineName) ?? activeWindowTitle
    }

    /// The leading strip while an area fills the window: the sidebar, and
    /// the notebook when it is folded.
    private var leadingStrip: [FoldedStrip.Item] {
        var items: [FoldedStrip.Item] = []
        if sidebarShown {
            items.append(.init(title: "Sidebar", systemImage: "sidebar.left") { layout.restore() })
        }
        // A filled panel has the notebook's row over it instead.
        if layout.filled == .inspector {
            items.append(.init(title: notebookTitle, systemImage: "doc.text") { layout.restore() })
            if panel.isShown {
                items.append(.init(title: "Terminal Panel", systemImage: "rectangle.bottomthird.inset.filled") {
                    layout.restore()
                })
            }
        }
        return items
    }

    /// The unified tab host ZStack, with the bottom panel under it.
    private var notebookAndPanel: some View {
        GeometryReader { area in
            let showsPanel = !activeIsTerminal
            let panelShows = showsPanel && layout.shows(.panel, normally: panel.isShown)
            let panelFills = showsPanel && layout.filled == .panel
            VStack(spacing: 0) {
                WorkspaceTabHost(
                    controller: tabController,
                    onOpenFile: openFile,
                    onOpenTabRequest: openTab,
                    onInspector: { inspectorTab in
                        inspector.toggle(inspectorTab, in: &layout)
                    },
                    onAppCommand: runAppCommand
                )
                    .frame(maxHeight: panelFills ? FoldedStrip.thickness : .infinity)
                    .overlay {
                        if panelFills {
                            FoldedStrip(
                                items: [.init(title: notebookTitle, systemImage: "doc.text") { layout.restore() }],
                                axis: .horizontal
                            )
                            .background(.bar)
                        }
                    }
                BottomPanel(
                    panel: panel,
                    newTerminal: activeWindowTerminal,
                    available: area.size.height,
                    kernelID: activePage?.page.state.kernelID,
                    server: model.serverURL.flatMap(ServerEndpoint.init(serverURL:)),
                    // A machine's kernel is the machine's, whose log this
                    // Mac's server doesn't keep (#858).
                    kernelLog: activePlace.isThisDevice,
                    shown: panelShows,
                    fills: panelFills,
                    toggleFill: { layout.toggle(.panel) },
                    onMoveToTab: { request in
                        tabController.addTerminalTab(
                            target: request.target,
                            handoffID: request.id,
                            sidebarRoot: activeSidebarRoot
                        )
                    }
                )
                    // Top-aligned, so a hidden panel's views (AppKit cursor
                    // rects included) sit below the window, not over the notebook.
                    .frame(height: panelShows ? nil : 0, alignment: .top)
                    .clipped()
                    .opacity(panelShows ? 1 : 0)
                    .allowsHitTesting(panelShows)
                    .accessibilityHidden(!panelShows)
                if showsPanel && layout.filled == .notebook {
                    Divider()
                    FoldedStrip(
                        items: [.init(title: "Terminal Panel", systemImage: "rectangle.bottomthird.inset.filled") {
                            layout.restore()
                            panel.show(startingOn: activeWindowTerminal)
                        }],
                        axis: .horizontal
                    )
                }
            }
        }
    }
    #else
    /// Whether this scene uses the multi-WebView iPad tab strip.
    private var isIPadTabbed: Bool { !isPhone && drawsNativeChrome }

    /// Active page model: the selected iPad page tab's model on iPad, or the
    /// scene's single `pageModel` on iPhone.
    private var currentPageModel: PageModel {
        isIPadTabbed ? (iPadTabStore.activePageTab?.page ?? pageModel) : pageModel
    }

    /// Active place: follows the selected tab on iPad, or `place` on iPhone.
    private var currentPlace: Place {
        isIPadTabbed ? iPadTabStore.activePlace : place
    }

    /// Active page root for the current place.
    private var currentPageRoot: PageRoot {
        model.pageRoot(for: currentPlace)
    }

    /// Active machine's display name for `currentPlace`.
    private var currentMachineName: String? {
        currentPlace.machineID.flatMap(model.machineName(_:))
    }

    /// The page this scene loads on iPhone / non-tabbed iOS: the app's own, or
    /// the machine's (#701), with the app's chrome around either (#758). Nil
    /// until the server listens.
    private var page: URL? {
        guard place.isMachine else {
            if let initialOpenPath, let opened = model.url(opening: initialOpenPath) {
                return opened
            }
            return model.url
        }
        return WindowTarget.root(of: place, device: model.root, startFolder: machineStartFolder)
            .flatMap { model.page(for: $0) }
    }

    /// A machine's name, for the title and the subtitle (iPhone path).
    private var machineName: String? { place.machineID.flatMap(model.machineName(_:)) }

    /// The notebook's status line (#812): where it is saved and runs, from
    /// the active tab's place and the kernel location setting, not the page's
    /// own words; nil with no notebook open or when an editor tab is active.
    private var headerStatus: HeaderStatus? {
        if isIPadTabbed,
           iPadTabStore.activeEditorTab != nil || iPadTabStore.activeReferenceTab != nil {
            return nil
        }
        let names = HeaderStatus.places(
            place: currentPlace, machineName: currentMachineName, deviceName: Places.deviceName,
            locations: model.kernelLocations, kernel: currentPageModel.state.kernel)
        return HeaderStatus.make(state: currentPageModel.state, savedOn: names.savedOn, runsOn: names.runsOn)
    }

    /// The sidebar's folder and files (#758): this device's notebook folder
    /// (its source is the sidebar's own default), or a machine's start folder
    /// (or root) through `MachineFileSource`. Nil for a machine until the
    /// server listens.
    private var sidebarScope: (folder: URL, source: (any FileSource)?)? {
        guard let id = currentPlace.machineID else { return (model.root, nil) }
        guard let root = machineFolder
            ?? WindowTarget.root(of: currentPlace, device: model.root, startFolder: machineStartFolder)?.folder,
              let server = model.serverURL
        else { return nil }
        return (root, MachineFileSource(id: id, server: server))
    }

    /// The sidebar of both layouts; a progress view for a machine until the
    /// server listens, as the Mac's.
    @ViewBuilder
    private func sidebar(
        opened: @escaping () -> Void, tabbed: Bool = false,
        openReferenceIndex: (() -> Void)? = nil,
        showTerminal: @escaping (PanelTerminal.ID) -> Void = { _ in }
    ) -> some View {
        let activePlace = currentPlace
        if let scope = sidebarScope {
            IPadSidebar(
                folder: scope.folder,
                fileSource: scope.source,
                mountedFolders: activePlace.isThisDevice ? model.mountedFolders : [],
                onAddFolder: activePlace.isThisDevice ? {
                    pickPurpose = .openFolder
                    picking = true
                } : nil,
                onRemoveFolder: activePlace.isThisDevice ? { mount in
                    Task { @MainActor in
                        _ = await model.requestRemoveFolder(mount.id, afterDismiss: true)
                    }
                } : nil,
                place: activePlace,
                page: currentPageModel,
                startFolder: machineStartFolder,
                startFolderNotice: startFolderNotice,
                onDismissStartFolderNotice: { startFolderNotice = nil },
                onChangeFolder: { newFolder in setIOSMachineFolder(newFolder) },
                onMissingStartFolder: { root, notice in
                    setIOSMachineFolder(root, fallenBackToRoot: true)
                    startFolderNotice = notice
                },
                openFile: openEditor,
                onOpenNotebook: tabbed ? { notebookPath in
                    iPadTabStore.openNotebook(
                        path: notebookPath,
                        place: activePlace,
                        machineName: currentMachineName
                    )
                } : nil,
                onNewNotebook: tabbed ? { serverDir in
                    iPadTabStore.openNewNotebook(
                        in: serverDir,
                        place: activePlace,
                        machineName: currentMachineName
                    )
                } : nil,
                onOpenReference: tabbed ? { page, anchor in
                    iPadTabStore.openReference(page: page, anchor: anchor)
                    // A pick opens content in a tab too: the sidebar gets
                    // out of the way in portrait, and a terminal panel or
                    // inspector doesn't hide the tab (#1160).
                    workspaceLayout.noteContentOpened()
                    if portrait { columns = .hidden }
                } : nil,
                onOpenReferenceIndex: openReferenceIndex,
                onFileMoved: tabbed ? { from, to in
                    iPadTabStore.handleFileMoved(from: from, to: to, in: activePlace)
                } : nil,
                hasOpenFile: tabbed ? { serverPath in
                    iPadTabStore.hasOpenPath(serverPath, in: activePlace)
                } : nil,
                hasDirtyOpenFile: tabbed ? { serverPath in
                    iPadTabStore.hasDirtyOpenPath(serverPath, in: activePlace)
                } : nil,
                opened: opened, tabbed: tabbed,
                showSidebar: showIPadSidebar,
                shortcutAction: tabbed ? iPadSidebarAction : nil,
                onConsumeShortcutAction: { iPadSidebarAction = nil },
                panel: panel,
                showTerminal: showTerminal,
                columnShown: NavigatorTab.sidebarColumnShown(
                    columns, portrait: portrait, compact: sizeClass == .compact),
                onPlace: { new in
                    if tabbed {
                        openIPadPlace(new)
                    } else {
                        Task { @MainActor in await switchPlace(new) }
                    }
                }
            )
            // Another place is another list, and a restarted server has a
            // new address and token (the split view and its panel stay).
            .id("\(activePlace.mountPath)|\(activePlace.isMachine ? model.serverURL?.absoluteString ?? "" : "")")
        } else {
            ProgressView()
        }
    }

    private func showIPadSidebar() {
        if workspaceLayout.hidesSidebar {
            workspaceLayout.restore()
        }
        if !NavigatorTab.sidebarColumnShown(
            columns, portrait: portrait, compact: sizeClass == .compact
        ) {
            columns = .shown
        }
    }

    private func triggerIPadSidebar(_ tab: NavigatorTab, focusFind: Bool) {
        let wasHidden = !NavigatorTab.sidebarColumnShown(
            columns, portrait: portrait, compact: sizeClass == .compact
        )
        showIPadSidebar()
        iPadSidebarAction = IPadSidebarAction(
            tab: tab, focusFind: focusFind, sidebarWasHidden: wasHidden
        )
    }

    private func setIOSMachineFolder(_ newFolder: URL, fallenBackToRoot: Bool = false) {
        machineFolder = newFolder
        let serverPath = FolderEntry.serverPath(newFolder)
        let activePage = currentPageModel
        if fallenBackToRoot && !activePage.state.hasNotebook && !activePage.ready {
            machineStartFolder = nil
        } else {
            activePage.run("set-dir", arg: serverPath)
        }
    }

    /// Opens or focuses a tab on `newPlace` in the iPad tab strip without
    /// retiring tabs on the previous place.
    @MainActor
    private func openIPadPlace(_ newPlace: Place) {
        let start = model.startFolder(for: newPlace)
        let name = newPlace.machineID.flatMap(model.machineName(_:))
        iPadTabStore.openPlace(newPlace, folder: start, machineName: name)
        syncMachineFolderForCurrentPlace()
    }

    /// Keeps `machineStartFolder` and `machineFolder` aligned with the active
    /// iPad tab's `Place`.
    private func syncMachineFolderForCurrentPlace() {
        let active = currentPlace
        guard active.isMachine else {
            machineStartFolder = nil
            machineFolder = nil
            startFolderNotice = nil
            return
        }
        let start = model.startFolder(for: active)
        let expectedRoot = WindowTarget.root(of: active, device: model.root, startFolder: start)?.folder
        if machineFolder == nil || machineFolder?.host != expectedRoot?.host {
            machineStartFolder = start
            machineFolder = expectedRoot
            startFolderNotice = nil
        }
    }

    /// Shows `new` in this scene on iPhone (#758): saves the open notebook
    /// first (#808), then drops the old web view and forgets the old page's
    /// state before switching `place`. On save failure or timeout, asks the
    /// user before retiring or switching.
    @MainActor
    private func switchPlace(
        _ new: Place,
        onCancel: @escaping @MainActor () -> Void = {},
        then afterSwitch: @escaping @MainActor () -> Void = {}
    ) async {
        if isIPadTabbed {
            openIPadPlace(new)
            afterSwitch()
            return
        }
        guard new != place else {
            afterSwitch()
            return
        }
        await placeSwitchGuard.guardSwitch(
            notebookName: { pageModel.notebookDisplayName },
            save: { await pageModel.save() },
            download: { await pageModel.downloadCopy() },
            onCancel: onCancel,
            commit: {
                guard new != place else {
                    afterSwitch()
                    return
                }
                showPlace(new)
                afterSwitch()
            }
        )
    }

    /// Drops the old place's page and shows `new`: `switchPlace` once the
    /// notebook is saved, and the iPhone's reopen at launch, with none to save.
    private func showPlace(_ new: Place) {
        // Text files saved on the way, as when the notebook comes back; the
        // old place's, so a machine's file isn't left over this device's
        // notebook (#855).
        openFiles.showNotebook()
        initialOpenPath = nil
        phonePath = []
        workspaceLayout.restore()
        variablesSync.reset()
        agentSync.reset()
        if isPhone {
            phonePage.retire()
            phonePage = WebViewStore(
                place: new, sharesName: sharesName(for: new), usesDevice: usesDevice(for: new))
        }
        pageModel.forgetPage()
        let start = model.startFolder(for: new)
        machineStartFolder = start
        machineFolder = WindowTarget.root(of: new, device: model.root, startFolder: start)?.folder
        startFolderNotice = nil
        place = new
    }

    /// The iPad's detail area (#251, #276): the multi-tab notebook/editor
    /// workspace, the bottom panel under it, and the right inspector beside it
    /// in wide landscape (or as a sheet in portrait / compact Split View). The
    /// active tabs and panel terminals stay in the view tree while hidden or
    /// filled over, so pages and shells keep running.
    private var iPadWorkspace: some View {
        GeometryReader { area in
            let fillingColumn = inspectorFillingColumn
            let notebookWidth = IPadInspectorLayout.notebookWidth(
                detailWidth: area.size.width,
                inspectorWidth: inspector.width,
                columnShown: inspectorColumnShown,
                fills: fillingColumn
            )
            ZStack {
                HStack(spacing: 0) {
                    VStack(spacing: 0) {
                        NavigationStack {
                            iPadNotebook(detailWidth: notebookWidth)
                        }
                        .frame(maxHeight: notebookHidden ? 0 : .infinity)
                        .opacity(notebookHidden ? 0 : 1)
                        .allowsHitTesting(!notebookHidden)
                        .accessibilityHidden(notebookHidden)
                        IPadPanel(
                            panel: panel, newTerminal: terminalTarget,
                            available: area.size.height, shown: panelShown, filling: panelFillsBinding
                        )
                        .frame(height: panelShown ? nil : 0, alignment: .top)
                        .clipped()
                        .opacity(panelShown ? 1 : 0)
                        .allowsHitTesting(panelShown)
                        .accessibilityHidden(!panelShown)
                    }
                    .opacity(fillingColumn ? 0 : 1)
                    .allowsHitTesting(!fillingColumn)
                    .accessibilityHidden(fillingColumn)

                    if inspectorColumnShown, !fillingColumn {
                        IPadInspectorColumn(
                            inspector: inspector,
                            page: currentPageModel,
                            available: Double(area.size.width),
                            fills: false,
                            onToggleFill: toggleInspectorFill,
                            onClose: closeInspector
                        )
                    }
                }

                if fillingColumn {
                    IPadInspectorColumn(
                        inspector: inspector,
                        page: currentPageModel,
                        available: Double(area.size.width),
                        fills: true,
                        onToggleFill: toggleInspectorFill,
                        onClose: closeInspector
                    )
                }
            }
            .onAppear { detailWidth = area.size.width }
            .onChange(of: area.size.width) { _, width in detailWidth = width }
        }
        .sheet(isPresented: inspectorSheetBinding) {
            IPadInspectorSheet(
                inspector: inspector,
                page: currentPageModel,
                onClose: closeInspector
            )
        }
    }

    /// The redesigned iPad multi-tab workspace (#914): real multi-WebView tab
    /// strip above `IPadTabHost`, display title + kernel chip, orange Run
    /// capsule, editor Save bar, and Split View folding below 600pt wide.
    /// Separate from `notebook` so the iPhone path stays independent.
    private func iPadNotebook(detailWidth: CGFloat) -> some View {
        let activePage = currentPageModel
        let activeEditor = iPadTabStore.activeEditorTab?.document
        return VStack(spacing: 0) {
            if iPadTabStore.showsTabStrip {
                IPadTabStrip(
                    tabs: iPadTabDescriptors,
                    availableWidth: detailWidth,
                    machines: model.places,
                    canCreateConsole: currentPlace.isThisDevice,
                    onSelect: { id in
                        workspaceLayout.noteContentOpened()
                        iPadTabStore.select(id)
                    },
                    onClose: requestCloseIPadTab,
                    onCloseOthers: requestCloseOtherIPadTabs(keeping:),
                    onNewNotebook: {
                        workspaceLayout.noteContentOpened()
                        let folder = currentPlace.isMachine
                            ? (sidebarScope.map { FolderEntry.serverPath($0.folder) } ?? "")
                            : MountedFolders.appFolderName
                        iPadTabStore.openNewNotebook(
                            in: folder,
                            place: currentPlace,
                            machineName: currentMachineName
                        )
                    },
                    onNewConsole: {
                        workspaceLayout.noteContentOpened()
                        iPadTabStore.openConsole(folder: MountedFolders.appFolderName, place: .thisDevice)
                    },
                    onNewBlankTab: {
                        workspaceLayout.noteContentOpened()
                        iPadTabStore.openBlankTab(
                            place: currentPlace,
                            folder: currentPlace.isThisDevice ? MountedFolders.appFolderName : machineStartFolder,
                            machineName: currentMachineName
                        )
                    },
                    onOpenMachine: { entry in
                        workspaceLayout.noteContentOpened()
                        openIPadPlace(entry.place)
                    }
                )
            }
            IPadTabHost(
                tabStore: iPadTabStore,
                onOpenFile: { path, filePlace in
                    iPadTabStore.openEditor(request: EditorRequest(path: path, place: filePlace))
                    workspaceLayout.noteContentOpened()
                    if portrait { columns = .hidden }
                },
                onOpenTabRequest: { request, tabPlace in
                    handleIPadOpenTabRequest(request, in: tabPlace)
                },
                onInspector: { inspectorTab in
                    inspector.toggle(inspectorTab, in: &workspaceLayout, onScreen: inspectorOnScreen)
                },
                onAppCommand: runAppCommand
            )
        }
        .ignoresSafeArea(.container, edges: .bottom)
        .navigationTitle(iPadDisplayTitle)
        .navigationBarTitleDisplayMode(.inline)
        .modifier(IPadNotebookBarSurface(hasNotebook: activeEditor != nil || activePage.state.hasNotebook))
        // Zen mode and View › Hide Toolbar (#1173): the iPad's own toolbar.
        .toolbar(toolbarShown ? .automatic : .hidden, for: .navigationBar)
        .toolbar {
            IPadRedesignedToolbar(
                width: detailWidth,
                title: iPadDisplayTitle,
                header: headerStatus,
                machineName: currentMachineName,
                page: activePage,
                activeEditor: activeEditor,
                place: currentPlace,
                model: model,
                newTerminal: terminalTarget,
                panelShown: panelShown,
                mainFills: workspaceLayout.mainFills,
                inspectorShown: inspectorOnScreen,
                onRename: {
                    newName = title
                    renaming = true
                },
                onOpenTerminal: { request in
                    panel.add(request.target)
                    workspaceLayout.notePanelVisibilityChange(shown: true)
                },
                onTogglePanel: togglePanel,
                onToggleMainFill: toggleMainFill,
                onToggleInspector: toggleInspector,
                onCloseTab: iPadTabStore.canCloseActiveTab ? { requestCloseIPadTab(iPadTabStore.selectedID) } : nil,
                onOpenSettings: { openSettingsSheet(tab: nil) },
                onOpenFolder: {
                    pickPurpose = .openFolder
                    picking = true
                },
                showsNotebookControls: IPadTabStore.showsNotebookControls(selected: iPadTabStore.selectedSession)
            )
        }
        .alert("Rename Notebook", isPresented: $renaming) {
            TextField("Name", text: $newName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Rename") {
                let name = newName.trimmingCharacters(in: .whitespaces)
                if !name.isEmpty { currentPageModel.run("rename", arg: name) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    /// Short display title for the iPad toolbar and window (#867, #914).
    private var iPadDisplayTitle: String {
        if iPadTabStore.activeReferenceTab != nil {
            return APIReferenceResources.title
        }
        if let editor = iPadTabStore.activeEditorTab {
            return editor.document.name
        }
        if let console = currentPageModel.state.console, !console.name.isEmpty {
            return console.name
        }
        return IPadLayout.displayTitle(
            path: currentPageModel.state.path ?? iPadTabStore.activePageTab?.target.notebookPath,
            metadataTitle: currentPageModel.state.title ?? iPadTabStore.activePageTab?.cachedTitle,
            isMachine: currentPlace.isMachine,
            machineName: currentMachineName,
            folderName: MountedFolders.appFolderName
        )
    }

    /// Real open-tab descriptors for `IPadTabStrip`.
    private var iPadTabDescriptors: [IPadTabDescriptor] {
        iPadTabStore.descriptors(
            machineNameResolver: { $0.machineID.flatMap(model.machineName(_:)) },
            runningSessions: currentPageModel.state.sessions
        )
    }

    /// Encoded restorable tab set for `@SceneStorage("ipad.tabs")`.
    private var iPadRestorableSnapshot: String {
        isIPadTabbed ? iPadTabStore.restorableTabSet.encoded() : ""
    }

    private var lastOpen: LastOpen { LastOpen(defaults: UITestHarness.defaults) }

    /// An iPad scene's first tabs (#1225): its own saved ones, else, for the
    /// first scene of this launch, the last used window's.
    private func restoreIPadTabs() {
        var provisional = false
        if let path = UITestHarness.takeInitialOpenRelativePath() {
            let resolved = model.mountTable.resolveInitialOpenPath(path)
            iPadTabStore.openNotebook(path: resolved, place: .thisDevice)
        } else if !UITestHarness.shouldSkipTabRestore {
            let own = UITestHarness.dropsSceneTabs ? "" : savedIPadTabs
            // Not `connectedScenes`, which leaves out a window iPadOS has
            // disconnected to save memory.
            let open = Set(UIApplication.shared.openSessions.map { $0.persistentIdentifier })
            if let saved = IPadSceneStart.tabs(
                own: own, last: lastOpen.tabs, claim: &IPadSceneStart.claim, open: open
            ) {
                showSavedIPadTabs(saved)
            }
            if own.isEmpty {
                sceneStart.awaitSaved(showing: iPadRestorableSnapshot)
                provisional = true
            }
        }
        syncMachineFolderForCurrentPlace()
        // Not over saved tabs that haven't arrived yet.
        if !provisional {
            savedIPadTabs = iPadRestorableSnapshot
        }
        keepForApp(active: phase == .active)
        noteNotebookScene()
        // A link that arrived before the tabs did.
        showThisDeviceForParkedLink()
    }

    private func noteNotebookScene() {
        guard didRestoreIPadTabs, let sceneSessionID else { return }
        IPadSceneStart.claim.scenes.insert(sceneSessionID)
    }

    /// Shows saved tabs, without those of a removed machine or folder.
    private func showSavedIPadTabs(_ saved: String) {
        guard let restored = IPadRestorableTabSet(saved: saved) else { return }
        iPadTabStore.restore(
            from: restored,
            places: Set(model.places.map(\.place)),
            folders: model.mountedFolders.map(\.name))
    }

    private func restoreArrivedIPadTabs(_ saved: String) {
        guard !UITestHarness.dropsSceneTabs else { return }
        switch sceneStart.arrived(
            saved, showing: iPadRestorableSnapshot, used: iPadTabStore.holdsPersonsWork
        ) {
        case .ignore:
            break
        case .keepShown:
            savedIPadTabs = iPadRestorableSnapshot
            keepForApp(active: phase == .active)
        case .restore:
            showSavedIPadTabs(saved)
            syncMachineFolderForCurrentPlace()
            showThisDeviceForParkedLink()
        }
    }

    private func keepIPadTabs(_ snapshot: String) {
        guard didRestoreIPadTabs, sceneStart.shouldSave(snapshot) else { return }
        savedIPadTabs = snapshot
        keepForApp(active: phase == .active)
    }

    /// The app-wide copy of this scene's tabs, when it is this scene's to write.
    private func keepForApp(active: Bool) {
        if let copy = sceneStart.appCopy(of: iPadRestorableSnapshot, active: active) {
            lastOpen.tabs = copy
        }
    }

    /// The window used last wins: a scene becoming active keeps its tabs for
    /// the app. One leaving the screen saves what it still holds back.
    private func keepIPadTabs(from old: ScenePhase, to new: ScenePhase) {
        guard isIPadTabbed, didRestoreIPadTabs else { return }
        if new == .active {
            keepForApp(active: true)
        } else if old == .active, sceneStart.settle() {
            savedIPadTabs = iPadRestorableSnapshot
        }
    }

    /// Opens what the iPhone had open when the app last ran (#1225). Nothing
    /// here waits, as no page has edits yet: a link, Shortcut, widget or
    /// notification that opens something comes after, and so wins.
    private func reopenPhoneNotebook() {
        let reopen = PhoneReopen.decide(
            lastOpen.notebook,
            askedElsewhere: links.pending != nil || !model.pendingIntentOpens.isEmpty,
            remotes: model.remotes
        ) { path in
            model.mountTable.fileURL(for: path)
                .map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        }
        // Before whatever was asked for opens, and writes its own record.
        if reopen.clearsRecord { lastOpen.notebook = nil }
        switch reopen {
        case .list, .dropped:
            break
        case .thisDevice(let path):
            pageModel.openUntilShown(path)
            phonePath = [.notebook]
        case .machine(let remote, let path):
            guard let opening = MachineOpening.decide(remote, path: path, tabbed: false) else { return }
            showPlace(opening.place)
            pageModel.openUntilShown(opening.path)
            phonePath = [.notebook]
        }
    }

    private var phoneShown: PhoneShown {
        guard isPhone else {
            return PhoneShown(notebook: false, machine: nil, path: nil, asked: nil, ready: false)
        }
        return PhoneShown(
            notebook: phonePath.contains(.notebook), machine: place.machineID,
            path: pageModel.state.path, asked: pageModel.askedOpen, ready: pageModel.ready)
    }

    private func keepPhoneNotebook(from old: PhoneShown, to new: PhoneShown) {
        guard isPhone else { return }
        switch PhoneRecordChange.between(old, new) {
        case .keep: break
        case .clear: lastOpen.notebook = nil
        case .write(let notebook): lastOpen.notebook = notebook
        }
    }

    /// The tab commands `iPadRoot` publishes as its focused value: nil under
    /// `--uitest-no-focused-menu-values` (#1456). A property of its own, as
    /// a ternary inside `iPadRoot`'s modifier chain was more than the
    /// compiler could type-check in reasonable time.
    private var iPadFocusedTabCommands: IPadTabCommands? {
        UITestHarness.withholdsFocusedMenuValues ? nil : iPadTabCommandsValue
    }

    /// Focused scene tab commands for `IPadCommands` (`⌘T`, `⌘W`, `⌃Tab`, etc.).
    private var iPadTabCommandsValue: IPadTabCommands {
        // The closures read live state when the menu runs them: `==` ignores
        // them, so SwiftUI may keep an older value (#1164), and anything
        // computed here in the body would be stale by then.
        return IPadTabCommands(
            id: windowID,
            canClose: iPadTabStore.canCloseActiveTab,
            canCycle: iPadTabStore.sessions.count > 1,
            canCreateConsole: currentPlace.isThisDevice,
            newTab: {
                workspaceLayout.noteContentOpened()
                iPadTabStore.openBlankTab(
                    place: currentPlace,
                    folder: currentPlace.isThisDevice ? MountedFolders.appFolderName : machineStartFolder,
                    machineName: currentMachineName
                )
            },
            newNotebook: {
                let folder = currentPlace.isMachine
                    ? (sidebarScope.map { FolderEntry.serverPath($0.folder) } ?? "")
                    : MountedFolders.appFolderName
                workspaceLayout.noteContentOpened()
                iPadTabStore.openNewNotebook(
                    in: folder,
                    place: currentPlace,
                    machineName: currentMachineName
                )
            },
            newConsole: {
                workspaceLayout.noteContentOpened()
                iPadTabStore.openConsole(folder: MountedFolders.appFolderName, place: .thisDevice)
            },
            closeTab: { requestCloseIPadTab(iPadTabStore.selectedID) },
            nextTab: { iPadTabStore.selectNext() },
            previousTab: { iPadTabStore.selectPrevious() }
        )
    }

    /// Handles a web page's `openTab` message (`{ path }` or DuckDB console)
    /// on iPad by opening or focusing a sibling tab in `iPadTabStore`.
    private func handleIPadOpenTabRequest(_ request: TabRequest, in tabPlace: Place) {
        let name = tabPlace.machineID.flatMap(model.machineName(_:))
        switch request {
        case .file(let path):
            let clean = IPadTabTarget.cleanPath(path)
            guard !clean.isEmpty else { return }
            workspaceLayout.noteContentOpened()
            iPadTabStore.openNotebook(path: clean, place: tabPlace, machineName: name)
        case .duckdbConsole(let folder, let session):
            // DuckDB consoles are local-only (matching `canCreateConsole: currentPlace.isThisDevice`).
            guard tabPlace.isThisDevice else { return }
            workspaceLayout.noteContentOpened()
            iPadTabStore.openConsole(folder: folder, sessionID: session, place: tabPlace)
        }
    }

    /// Closes one iPad tab, guarding unsaved edits on dirty notebook or editor tabs.
    private func requestCloseIPadTab(_ id: UUID) {
        guard iPadTabStore.canClose(id: id), let session = iPadTabStore.session(id: id) else { return }
        switch session.payload {
        case .page(let tab):
            guard tab.isHydrated, tab.page.state.dirty else {
                iPadTabStore.closeTab(id)
                return
            }
            iPadTabStore.select(id)
            Task { @MainActor in
                await tabCloseGuard.guardSwitch(
                    targets: [SwitchSaveTarget(
                        name: { tab.page.notebookDisplayName },
                        save: { await tab.page.save() },
                        download: { await tab.page.downloadCopy() }
                    )],
                    action: .closingTab,
                    commit: { iPadTabStore.closeTab(id) }
                )
            }
        case .editor(let tab):
            guard tab.document.dirty else {
                iPadTabStore.closeTab(id)
                return
            }
            iPadTabStore.select(id)
            pendingEditorClose = PendingIPadEditorClose(tabID: id, document: tab.document, closeOthers: nil)
        case .reference:
            // Nothing to lose: the page it shows is restored from the bundled
            // copy (#1160).
            iPadTabStore.closeTab(id)
        }
    }

    /// Closes every iPad tab except `keptID`, saving or confirming any dirty
    /// notebook or editor tabs first.
    private func requestCloseOtherIPadTabs(keeping keptID: UUID) {
        continueCloseOtherIPadTabs(keeping: keptID, approvedIDs: [])
    }

    /// Sequentially saves or confirms every dirty notebook and editor tab other
    /// than `keptID` before closing any tab, re-verifying `keptID` still exists
    /// after every async pause.
    private func continueCloseOtherIPadTabs(keeping keptID: UUID, approvedIDs: Set<UUID>) {
        guard iPadTabStore.session(id: keptID) != nil else { return }
        let others = iPadTabStore.sessions.filter { $0.id != keptID }
        guard !others.isEmpty else { return }

        if let nextDirtyPage = others.first(where: { session in
            !approvedIDs.contains(session.id)
                && session.pageTab.map { $0.isHydrated && $0.page.state.dirty } == true
        }), let tab = nextDirtyPage.pageTab {
            let tabID = nextDirtyPage.id
            Task { @MainActor in
                var presentedAlert = false
                await tabCloseGuard.guardSwitch(
                    targets: [SwitchSaveTarget(
                        name: { tab.page.notebookDisplayName },
                        save: {
                            let outcome = await tab.page.save()
                            if outcome != .saved {
                                presentedAlert = true
                                iPadTabStore.select(tabID)
                            }
                            return outcome
                        },
                        download: { await tab.page.downloadCopy() }
                    )],
                    action: .closingTab,
                    commit: {
                        var nextApproved = approvedIDs
                        nextApproved.insert(tabID)
                        if presentedAlert {
                            Self.afterPresentationEnds {
                                continueCloseOtherIPadTabs(keeping: keptID, approvedIDs: nextApproved)
                            }
                        } else {
                            continueCloseOtherIPadTabs(keeping: keptID, approvedIDs: nextApproved)
                        }
                    }
                )
            }
            return
        }

        if let nextDirtyEditor = others.first(where: { session in
            !approvedIDs.contains(session.id) && session.editorTab?.document.dirty == true
        }), let editor = nextDirtyEditor.editorTab {
            iPadTabStore.select(nextDirtyEditor.id)
            pendingEditorClose = PendingIPadEditorClose(
                tabID: nextDirtyEditor.id,
                document: editor.document,
                closeOthers: PendingIPadEditorClose.CloseOthers(
                    keptID: keptID,
                    approvedIDs: approvedIDs
                )
            )
            return
        }

        guard iPadTabStore.session(id: keptID) != nil else { return }
        iPadTabStore.closeOtherTabs(keeping: keptID)
    }

    private func completePendingEditorClose(_ pending: PendingIPadEditorClose) {
        pendingEditorClose = nil
        if let closeOthers = pending.closeOthers {
            var nextApproved = closeOthers.approvedIDs
            nextApproved.insert(pending.tabID)
            Self.afterPresentationEnds {
                continueCloseOtherIPadTabs(keeping: closeOthers.keptID, approvedIDs: nextApproved)
            }
        } else {
            iPadTabStore.closeTab(pending.tabID)
        }
    }

    /// Whether the iPad currently shows a notebook (not a data file, DuckDB
    /// console, start screen, or a text editor tab).
    private var iPadShowsNotebook: Bool {
        iPadTabStore.activeEditorTab == nil && currentPageModel.state.hasNotebook
    }

    private var hasMeasuredIPadGeometry: Bool {
        IPadInspectorLayout.hasMeasuredSize(windowSize: windowSize, detailWidth: detailWidth)
    }

    private var inspectorMode: IPadInspectorMode {
        IPadInspectorLayout.mode(
            size: windowSize,
            availableWidth: detailWidth,
            horizontalSizeClass: sizeClass
        )
    }

    private var inspectorColumnShown: Bool {
        workspaceLayout.showsInspectorColumn(
            inspectorVisible: inspector.isVisible,
            mode: inspectorMode,
            measured: hasMeasuredIPadGeometry
        )
    }

    private var inspectorFillingColumn: Bool {
        workspaceLayout.isInspectorFillingColumn(
            inspectorVisible: inspector.isVisible,
            mode: inspectorMode,
            measured: hasMeasuredIPadGeometry
        )
    }

    private var inspectorSheetShown: Bool {
        workspaceLayout.showsInspectorSheet(
            inspectorVisible: inspector.isVisible,
            mode: inspectorMode,
            measured: hasMeasuredIPadGeometry
        )
    }

    private var inspectorOnScreen: Bool {
        workspaceLayout.isInspectorOnScreen(
            inspectorVisible: inspector.isVisible,
            mode: inspectorMode,
            measured: hasMeasuredIPadGeometry
        )
    }

    private var inspectorSheetBinding: Binding<Bool> {
        Binding(
            get: { inspectorSheetShown },
            set: { presented in
                if !presented, IPadInspectorLayout.shouldHideOnSheetDismiss(
                    mode: inspectorMode,
                    available: inspector.available,
                    filled: workspaceLayout.filled
                ) {
                    inspector.isShown = false
                }
            }
        )
    }

    private var panelFillsBinding: Binding<Bool> {
        Binding(
            get: { workspaceLayout.panelFills },
            set: { workspaceLayout.setPanelFills($0) }
        )
    }

    /// Whether the iPad's bottom panel is on screen. Every scene has one:
    /// a machine's terminals run on the machine (#858).
    private var panelShown: Bool { workspaceLayout.showsPanel(panelShown: panel.isShown) }

    /// What a new terminal on this scene's own machine runs on (#858), the
    /// place deciding from the folder of the notebook it shows, as on the
    /// Mac: nil for this device, whose terminals are the remotes' in the
    /// panel, as before.
    private var terminalTarget: TerminalTarget? {
        guard currentPlace.isMachine else { return nil }
        let fallback = machineFolder.map(FolderEntry.serverPath) ?? machineStartFolder ?? ""
        return currentPlace.terminalTarget(
            notebook: currentPageModel.state.path, fallbackFolder: fallback, remotes: model.remotes)
    }

    /// Whether the panel fills the detail area over the notebook.
    private var notebookHidden: Bool { workspaceLayout.hidesNotebookForPanel(panelShown: panel.isShown) }

    /// The detail area fills the screen, or goes back to how it was.
    private func toggleMainFill() {
        workspaceLayout.toggleMainFill()
    }

    /// Shows or hides the iPad's right inspector (#276).
    private func toggleInspector() {
        guard inspector.available else { return }
        if inspectorOnScreen {
            inspector.isShown = false
            workspaceLayout.noteInspectorToggle(nowShown: false)
        } else {
            inspector.isShown = true
            workspaceLayout.noteInspectorToggle(nowShown: true)
        }
    }

    /// What the app's commands in the page's palette depend on (#1166), for
    /// the iPad: its sidebar column, fill and inspector. A filled layout
    /// folds the sidebar away, so it counts as hidden, as on the Mac.
    private var iPadAppCommandState: AppCommandState {
        AppCommandState(
            page: iPadTabStore.selectedID,
            ready: currentPageModel.ready,
            sidebarShown: sidebarColumnShown && !workspaceLayout.hidesSidebar,
            sidebarAvailable: sizeClass != .compact,
            filled: workspaceLayout.filled,
            inspectorShown: inspectorOnScreen,
            inspectorAvailable: iPadShowsNotebook,
            zen: inZen,
            toolbarShown: toolbarShown
        )
    }

    /// Whether the iPad's split view shows its sidebar column now.
    private var sidebarColumnShown: Bool {
        NavigatorTab.sidebarColumnShown(
            columns, portrait: portrait, compact: sizeClass == .compact
        )
    }

    /// Sends the active page the app's commands (#1166), for its palette.
    private func sendAppCommands() {
        let json = iPadAppCommandsJSON
        UITestHarness.recordAppCommands(json)
        currentPageModel.run("app-commands", arg: json)
    }

    /// What `sendAppCommands` sends; the iPhone's has no Keyboard Shortcuts
    /// item (#1345), which the iPhone UI test checks (#1350).
    private var iPadAppCommandsJSON: String {
        AppCommandList.json(
            IPadMenuCommands.sentItems(
                app: iPadAppCommandState, menu: iPadMenuState, userKeys: UserMenuKeyStore.shared.keys,
                phone: isPhone,
                sidebarTabs: isIPadTabbed ? NavigatorTab.tabs(for: currentPlace) : []))
    }

    /// What the iPad menu's commands in the page's palette depend on (#1167).
    private var iPadMenuState: IPadMenuState {
        IPadMenuState(
            panelShown: panelShown,
            filled: workspaceLayout.filled != nil,
            hasTabs: isIPadTabbed,
            canClose: iPadTabCommandsValue.canClose,
            canCycle: iPadTabCommandsValue.canCycle,
            apiReferenceAvailable: !coverShown
        )
    }

    /// Runs one of the app's commands from the page's palette (#1166), as the
    /// View menu item it stands for does.
    private func runAppCommand(_ id: String) {
        switch id {
        case "toggle-sidebar": toggleSidebarFromCommand()
        case "toggle-inspector": toggleInspector()
        case ZenMenu.zenID: toggleZen()
        case ZenMenu.toolbarID: toolbarShown.toggle()
        case "app-commands":
            // The page asks for a fresh list when its palette opens (#1167).
            sendAppCommands()
        case _ where NavigatorTabCommands.tab(for: id, in: NavigatorTab.tabs(for: currentPlace)) != nil:
            // A navigator tab (#1193), as its key shows it: the sidebar
            // column first when it is hidden. Only a tabbed sidebar has them.
            guard isIPadTabbed, sizeClass != .compact,
                let tab = NavigatorTabCommands.tab(for: id, in: NavigatorTab.tabs(for: currentPlace))
            else { break }
            triggerIPadSidebar(tab, focusFind: false)
        default:
            guard id.hasPrefix("menu:") else { break }
            // After this WebKit callback returns, as on the Mac: Close Tab
            // would otherwise close the web view whose callback is running.
            DispatchQueue.main.async { runIPadMenuCommand(id) }
        }
    }

    /// Runs an iPad menu command from the palette (#1167), as its menu item
    /// does; `IPadMenuCommands.action` is nil for an id that isn't listed or
    /// is disabled, which does nothing.
    private func runIPadMenuCommand(_ id: String) {
        guard let action = IPadMenuCommands.action(for: id, state: iPadMenuState) else { return }
        let tabs = iPadTabCommandsValue
        switch action {
        case .newTab: tabs.newTab()
        case .closeTab: tabs.closeTab()
        case .nextTab: tabs.nextTab()
        case .previousTab: tabs.previousTab()
        case .togglePanel: togglePanel()
        case .toggleFill: toggleIPadFill()
        case .codeFontBigger: CodeFont.adjustSize(by: 1)
        case .codeFontSmaller: CodeFont.adjustSize(by: -1)
        case .codeFontActualSize: CodeFont.resetSize()
        case .apiReference: openAPIReference()
        }
    }

    /// Whether the scene is in Zen mode (#1173).
    private var inZen: Bool { !zenSnapshot.isEmpty }

    /// The scene's layout as it is now, as Zen mode saves and compares it.
    private var currentZenSnapshot: ZenSnapshot {
        ZenSnapshot(
            sidebar: sidebarColumnShown,
            inspector: inspector.isShown,
            panel: panel.isShown,
            toolbar: toolbarShown,
            filled: workspaceLayout.filled
        )
    }

    /// View › Enter / Exit Zen Mode (⌃⌘Z), and the palette's row (#1173).
    private func toggleZen() {
        if inZen { exitZen() } else { enterZen() }
    }

    /// Saves the layout, then hides the sidebar column, inspector, panel and
    /// toolbar, and restores a filled layout. The iPad has no status bar.
    private func enterZen() {
        let plan = ZenMode.enter(current: currentZenSnapshot)
        zenSnapshot = plan.snapshot
        columns = ZenMode.iPadColumns(
            inZen: true, portrait: portrait, hidesSidebar: workspaceLayout.hidesSidebar)
        applyZenLayout(plan.layout, onLaunch: false)
        workspaceLayout.restore()
    }

    /// Puts back the layout from before Zen mode, keeping what was shown
    /// during it. A scene opening in Zen mode has no panel (terminals don't
    /// outlive the app) and a split view in its default state, so it
    /// compares with what it stored, and leaves the panel closed.
    private func exitZen(onLaunch: Bool = false) {
        let now = onLaunch
            ? ZenSnapshot(
                sidebar: false, inspector: inspectorShown, panel: false,
                toolbar: toolbarShown, filled: nil)
            : currentZenSnapshot
        let plan = ZenMode.exit(stored: zenSnapshot, now: now, onLaunch: onLaunch)
        zenSnapshot = plan.snapshot
        columns = ZenMode.iPadColumnsOnExit(sidebar: plan.layout.sidebar)
        applyZenLayout(plan.layout, onLaunch: onLaunch)
    }

    /// Applies what a plan says the scene shows, besides its columns.
    private func applyZenLayout(_ shown: ZenSnapshot, onLaunch: Bool) {
        toolbarShown = shown.toolbar
        // Also what the scene stored, which its first appearance reads.
        inspectorShown = shown.inspector
        inspector.isShown = shown.inspector
        if !onLaunch { panel.isShown = shown.panel }
        zenRefill = shown.filled
    }

    private func applyZenFill(_ area: WindowArea) {
        // The inspector fills only as a column, and only when it shows.
        if area == .inspector, !(inspector.isVisible && inspectorMode == .column) { return }
        workspaceLayout.setFilled(area)
    }

    /// Shows or hides the iPad's sidebar column (#1166): showing it restores
    /// a filled layout first, as the split view's binding setter does.
    private func toggleSidebarFromCommand() {
        switch SidebarToggle.action(
            shown: sidebarColumnShown, foldedByFill: workspaceLayout.hidesSidebar
        ) {
        case .hide:
            columns = .hidden
        case .show:
            columns = .shown
        case .restoreAndShow:
            workspaceLayout.restore()
            columns = .shown
        }
    }

    /// Fills the screen with the inspector column, or restores the layout.
    private func toggleInspectorFill() {
        workspaceLayout.toggleInspectorFill(
            inspectorVisible: inspector.isVisible,
            mode: inspectorMode
        )
    }

    /// Closes the inspector and clears inspector fill state if active.
    private func closeInspector() {
        inspector.isShown = false
        workspaceLayout.noteInspectorToggle(nowShown: false)
    }

    /// The page with its navigation bar: one title, the notebook's, and the
    /// app's own buttons beside the notebook's (on the iPhone, on the list).
    private var notebook: some View {
        content
            // Under the home indicator, except above the iPhone's bottom
            // glass bar.
            .ignoresSafeArea(.container, edges: isPhone ? [] : .bottom)
            .safeAreaInset(edge: .top, spacing: 0) {
                if phoneShowsBars {
                    PhoneHeaderStrip(header: headerStatus, page: pageModel, place: place)
                }
            }
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if phoneShowsBars {
                    PhoneBottomBar(page: pageModel) { phoneOutlineShown = true }
                }
            }
            .navigationTitle(isPhone ? phoneTitle : title)
            .navigationBarTitleDisplayMode(.inline)
            .modifier(PhoneHeaderBarBackground(hasNotebook: isPhone && pageModel.state.hasNotebook))
            .toolbar {
                if drawsNativeChrome {
                    ToolbarItem(placement: .principal) {
                        if isPhone {
                            PhoneHeaderTitle(
                                title: phoneTitle, header: headerStatus, machineName: machineName)
                        } else {
                            // The title over the status line (#812); tapping the line
                            // opens the file, kernel and where kernels run.
                            NotebookTitle(
                                title: title, header: headerStatus, machineName: machineName,
                                page: pageModel, place: place, phone: false)
                        }
                    }
                    IPadNotebookToolbar(page: pageModel, place: place, bottom: isPhone) {
                        newName = title
                        renaming = true
                    }
                }
                // On the iPhone these are on the folder list.
                if !isPhone {
                    ToolbarItemGroup(placement: .primaryAction) { appButtons }
                }
            }
            .sheet(isPresented: $phoneOutlineShown) {
                PhoneOutlineSheet(page: pageModel)
            }
            // The page renames the open notebook: it saves its edits first
            // and keeps the kernel, and adds `.ipynb`.
            .alert("Rename Notebook", isPresented: $renaming) {
                TextField("Name", text: $newName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Rename") {
                    // The page judges the name, with a notice for one it
                    // can't use.
                    let name = newName.trimmingCharacters(in: .whitespaces)
                    if !name.isEmpty { pageModel.run("rename", arg: name) }
                }
                Button("Cancel", role: .cancel) {}
            }
    }

    /// The iPhone's header strip and bottom bar, which make room for code
    /// while a cell is edited with the on-screen keyboard (ganymede#1241).
    private var phoneShowsBars: Bool { isPhone && pageModel.showsPhoneBars }

    /// Display title for the iPhone notebook navigation bar (#915): prefers
    /// `metadata.title` (or first level-1 heading), else the file name without
    /// a leading date prefix.
    private var phoneTitle: String {
        PhoneChromeState.displayTitle(
            path: drawsNativeChrome ? pageModel.state.path : nil,
            metadataTitle: pageModel.state.title,
            isMachine: place.isMachine,
            machineName: machineName,
            rootName: MountedFolders.appFolderName
        )
    }

    /// The app's own buttons: terminals, Settings, the notebook folder. A
    /// machine's scene has terminals, on the machine (#858), and no folder to
    /// open (#758).
    @ViewBuilder
    private var appButtons: some View {
        TerminalMenu(model: model, newTerminal: terminalTarget) { request in
            // In the bottom panel on iPad (#251), full screen on iPhone.
            if isPhone {
                terminal = request
            } else {
                panel.add(request.target)
                workspaceLayout.notePanelVisibilityChange(shown: true)
            }
        }
        .accessibilityIdentifier("terminal-menu")
        if !isPhone {
            Button(action: togglePanel) {
                Label(panelShown ? "Hide Terminal Panel" : "Show Terminal Panel", systemImage: "rectangle.bottomthird.inset.filled")
            }
            .accessibilityIdentifier("panel-toggle-button")
            Button(action: toggleMainFill) {
                Label(
                    workspaceLayout.mainFills ? "Restore" : "Fill the Screen",
                    systemImage: workspaceLayout.mainFills ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right"
                )
            }
            .accessibilityIdentifier("fill-screen-button")
        }
        Button {
            openSettingsSheet(tab: nil)
        } label: {
            Label("Settings", systemImage: "gearshape")
        }
        .keyboardShortcut(",")
        .accessibilityIdentifier("settings-button")
        if place.isThisDevice {
            Button {
                pickPurpose = .openFolder
                picking = true
            } label: {
                Label("Add Folder…", systemImage: "folder.badge.plus")
            }
            .accessibilityIdentifier("open-folder-button")
        }
    }

    private var title: String {
        if drawsNativeChrome, let path = currentPageModel.state.path {
            return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
        }
        return currentPlace.isMachine ? (currentMachineName ?? "Machine") : MountedFolders.appFolderName
    }

    /// View › Fill Screen / Restore Layout, and the palette's row (#1167).
    private func toggleIPadFill() {
        if workspaceLayout.filled != nil {
            workspaceLayout.restore()
        } else {
            workspaceLayout.toggleMainFill()
        }
    }

    /// Help › API Reference, and the palette's row (#1167): on the iPad it
    /// opens the scene's reference tab, on the iPhone the page as a screen.
    private func openAPIReference() {
        if isIPadTabbed {
            // Settings closes first, as Settings › Help does, so
            // the tab isn't selected under the sheet (#1160).
            sheetState.pendingSettings = false
            sheetState.dismissSettings()
            iPadTabStore.openReference(page: nil, anchor: nil)
            // A filling panel or inspector mustn't hide the tab
            // Help just asked for (#1160).
            workspaceLayout.noteContentOpened()
        } else {
            openReferenceOnPhone()
        }
    }

    /// Shows or hides the iPad's bottom panel. Shown, it leaves a filled
    /// screen, so it can be seen.
    private func togglePanel() {
        if panelShown {
            panel.isShown = false
            workspaceLayout.notePanelVisibilityChange(shown: false)
        } else {
            panel.isShown = true
            workspaceLayout.notePanelVisibilityChange(shown: true)
        }
    }

    /// A text file from the sidebar: as a tab on iPad, full screen on iPhone.
    /// The request names the active place, so a machine's file opens through
    /// its mount (#855).
    private func openEditor(_ path: String) {
        let request = EditorRequest(path: path, place: currentPlace)
        if isPhone {
            editing = request
        } else if isIPadTabbed {
            iPadTabStore.openEditor(request: request)
            workspaceLayout.noteContentOpened()
            if portrait { columns = .hidden }
        } else {
            openFiles.open(request)
            workspaceLayout.noteContentOpened()
            if portrait { columns = .hidden }
        }
    }

    /// A Spotlight result (#305): its notebook, when it is in any mounted
    /// folder the server serves (#465), opens as one picked in the sidebar would.
    private func openFromSpotlight(_ url: URL) {
        guard let path = model.mountTable.virtualPath(for: url) else { return }
        showNotebook(apiPath: path)
    }

    /// Drains pending Shortcuts notebook opens only in the active scene (#1002).
    private func drainPendingIntentOpensIfActive() {
        guard phase == .active, !model.pendingIntentOpens.isEmpty else { return }
        for url in model.takePendingIntentOpens() {
            openFromIntent(url)
        }
    }

    /// A notebook opened by `OpenNotebookIntent` or `NewNotebookIntent` (#1002).
    private func openFromIntent(_ url: URL) {
        links.openIntent(
            url,
            root: model.serverRootFolder,
            served: model.servedRoot,
            mounts: model.mountTable,
            documents: AppModel.documentsDirectory,
            openFiles: { OpenTextFiles.shared.all },
            show: showNotebook
        )
        showThisDeviceForParkedLink()
    }

    /// Opens the notebook at `path` in the folder the server serves, and
    /// shows it: from Spotlight (#305), a link (#640), or Shortcuts (#1002).
    private func showNotebook(apiPath path: String) {
        if isIPadTabbed {
            if let file = model.pageRoot(for: .thisDevice).resolveFile(path) {
                RecentNotebookStore.shared.note(file)
            }
            iPadTabStore.openNotebook(path: path, place: .thisDevice)
            workspaceLayout.noteContentOpened()
            if portrait { columns = .hidden }
            return
        }
        // A notebook of this device, whichever place the scene shows (#758):
        // a machine's page would look for it on the machine.
        Task { @MainActor in
            await switchPlace(.thisDevice, then: {
                if let file = model.pageRoot(for: .thisDevice).resolveFile(path) {
                    RecentNotebookStore.shared.note(file)
                }
                pageModel.run("open", arg: path)
                if isPhone {
                    // Behind a cover, if one is up: there when it closes.
                    phonePath = [.notebook]
                } else if drawsNativeChrome {
                    openFiles.showNotebook()
                    workspaceLayout.noteContentOpened()
                    if portrait { columns = .hidden }
                }
            })
        }
    }

    /// Opens the notebook at `apiPath` on the connected machine `remote`
    /// (`ganymede://open?server=`, #1385): a tab of the machine's place on
    /// iPad, the machine's page on iPhone.
    private func showMachineNotebook(_ remote: Remote, apiPath path: String) {
        guard let opening = MachineOpening.decide(remote, path: path, tabbed: isIPadTabbed) else { return }
        let machine = opening.place
        if opening.surface == .tab {
            iPadTabStore.openNotebook(
                path: opening.path, place: machine, machineName: model.machineName(opening.machineID)
            )
            workspaceLayout.noteContentOpened()
            if portrait { columns = .hidden }
            return
        }
        Task { @MainActor in
            await switchPlace(machine, then: {
                pageModel.run("open", arg: opening.path)
                if isPhone {
                    phonePath = [.notebook]
                } else if drawsNativeChrome {
                    openFiles.showNotebook()
                    workspaceLayout.noteContentOpened()
                    if portrait { columns = .hidden }
                }
            })
        }
    }

    /// A link needs a folder granted: the picker, on the topmost thing
    /// presented, after the alert that asked has gone.
    private func startGrant(_ request: AppURL) {
        links.beginGrant(for: request)
        pickPurpose = .grantForLink
        Self.afterPresentationEnds {
            switch sheetState.grantPickerTarget(coverShown: coverShown) {
            case .cover: coverPicking = true
            case .settings: settingsPicking = true
            case .root: picking = true
            }
        }
    }

    /// The folder picker answered for a link, wherever it was shown.
    private func linkFolderPicked(_ result: Result<URL, Error>) {
        links.picked(
            result, root: model.serverRootFolder, served: model.servedRoot, mounts: model.mountTable,
            openFiles: { OpenTextFiles.shared.all }, show: showNotebook
        )
        showThisDeviceForParkedLink()
    }

    /// A link parked for this device's server: it takes the place of the
    /// notebook reopened at launch (#1225), and needs a page of this device to
    /// open it once ready, so show this device while a machine shows (#762).
    /// On iPad multi-tab, a text file's or the reference's tab has no page
    /// (#1225), and an existing `.thisDevice` tab may already be ready (no
    /// `false -> true` transition), so check `deliverParkedLinkIfReady()`
    /// right after selecting.
    private func showThisDeviceForParkedLink() {
        guard links.pending != nil else { return }
        if isIPadTabbed {
            iPadTabStore.showThisDevicePageTab()
            syncMachineFolderForCurrentPlace()
            deliverParkedLinkIfReady()
            return
        }
        pageModel.cancelHeldOpen()
        guard links.waitsForThisDevice(showing: currentPlace) else { return }
        Task { @MainActor in
            await switchPlace(.thisDevice, onCancel: { links.cancelPending() }, then: {
                deliverParkedLinkIfReady()
            })
        }
    }

    /// Delivers any parked `ganymede://` link when a `.thisDevice` page is ready.
    private func deliverParkedLinkIfReady() {
        guard currentPlace.isThisDevice else { return }
        if isIPadTabbed {
            guard let activePage = iPadTabStore.activePageTab?.page, activePage.ready else { return }
        } else {
            guard currentPageModel.ready else { return }
        }
        links.pageReady(served: model.servedRoot, mounts: model.mountTable, show: showNotebook)
    }

    /// Whether a terminal or editor is over the window, and the sheet.
    private var coverShown: Bool { terminal != nil || editing != nil }

    /// The text files open for editing: the editor's, and the iPad's. Only
    /// this device's: a folder switch restarts this device's server, and a
    /// machine's file is the machine's, through the mount (#855).
    private var openTextFiles: [String] {
        let editor = editing?.thisDevicePath.map { [$0] } ?? []
        let tabEditors = isIPadTabbed ? iPadTabStore.openThisDeviceEditorPaths : openFiles.openThisDevicePaths
        return Array(Set(editor + tabEditors)).sorted()
    }

    /// The person said yes to adding a granted folder (multi-root, #465) or
    /// switching folders for a link.
    private func changeFolder(_ change: LinkOpener.FolderSwitch) {
        // The link's notebook is this device's: show this device's page, so
        // it opens in context and not in a machine's.
        Task { @MainActor in
            await switchPlace(.thisDevice, then: {
                if change.addsMount {
                    Task { @MainActor in
                        await links.confirmAddMount(
                            change,
                            addFolder: { await model.addFolder($0, reportDuplicate: false, afterDismiss: true) },
                            show: { showNotebook(apiPath: $0) }
                        )
                    }
                } else {
                    links.confirm(change) { model.open(folder: $0) }
                    showThisDeviceForParkedLink()
                }
            })
        }
    }

    /// Saves open notebook(s) before iOS suspends the scene (#808).
    private func saveNotebookOnBackground(after: @escaping @MainActor () -> Void = {}) {
        let pagesToSave: [PageModel]
        if isIPadTabbed {
            pagesToSave = iPadTabStore.pageTabsForBackgroundSave(requireWebView: true).map(\.page)
        } else if pageModel.ready, pageModel.webView != nil {
            pagesToSave = [pageModel]
        } else {
            pagesToSave = []
        }

        guard !pagesToSave.isEmpty else {
            after()
            return
        }
        var taskID: UIBackgroundTaskIdentifier = .invalid
        var didComplete = false
        let finish: @MainActor () -> Void = {
            if !didComplete {
                didComplete = true
                after()
            }
            if taskID != .invalid {
                UIApplication.shared.endBackgroundTask(taskID)
                taskID = .invalid
            }
        }
        taskID = UIApplication.shared.beginBackgroundTask(withName: "SaveNotebook") {
            Task { @MainActor in finish() }
        }
        Task { @MainActor in
            await withTaskGroup(of: Void.self) { group in
                for page in pagesToSave {
                    group.addTask { @MainActor in
                        _ = await page.save(timeout: .seconds(4))
                    }
                }
            }
            finish()
        }
    }

    /// Runs `work` once a sheet, cover, picker or alert that is closing is
    /// gone. SwiftUI has no signal for that (a binding going false comes
    /// before the animation ends), and an alert or picker shown during it
    /// may be dropped, so this waits a moment.
    private static func afterPresentationEnds(_ work: @escaping @MainActor () -> Void) {
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            work()
        }
    }

    /// The page's recents, as files, for Spotlight (#305): under the folder
    /// its paths are from, its own server's root (#883).
    private var recentFiles: [URL] {
        currentPageRoot.files(currentPageModel.state.recents ?? [])
    }
    #endif

    /// Whether a window of `place` gets the person's name (#842): this
    /// device always does; a machine, when its remote's setting says so.
    private func sharesName(for place: Place) -> Bool {
        model.sharesName(for: place)
    }

    /// Whether a window of `place` may use this device's `device` API
    /// (#877): this device always may; a machine, when its remote's setting
    /// says so. The handlers are made with the page, so a change applies to
    /// the machine's windows opened after it.
    private func usesDevice(for place: Place) -> Bool {
        model.usesDevice(for: place)
    }

    /// The folder a window of `place`'s page paths are from (#883): this
    /// Mac's own server's `root_dir`, else the app server's root.
    #if os(iOS)
    private var pageRoot: PageRoot { model.pageRoot(for: place) }

    private var content: some View {
        Group {
            if let url = page {
                // A page loaded for another place gets its own handlers: this
                // device's page is not a machine's (#758).
                WebView(
                    url: url, page: pageModel, onOpenFile: openEditor,
                    onInspector: isPhone ? nil : { inspectorTab in
                        inspector.toggle(inspectorTab, in: &workspaceLayout, onScreen: inspectorOnScreen)
                    },
                    store: isPhone ? phonePage : nil,
                    place: place, sharesName: sharesName(for: place), usesDevice: usesDevice(for: place),
                    pageRoot: pageRoot
                )
                .id(place)
            } else if model.error != nil {
                startProblem
            } else {
                ProgressView()
            }
        }
        .task { model.startIfNeeded() }
        // A check on every appearance keeps the app's answer current; it
        // upgrades the window on its next load and downgrades it at once
        // (#883).
        .onAppear { model.refreshThisMac() }
    }
    #endif

    /// The server didn't start, and why, with Try Again.
    @ViewBuilder
    private var startProblem: some View {
        VStack(spacing: 12) {
            Text("Ganymede could not start").font(.headline)
            Text(model.error ?? "")
                .textSelection(.enabled)
                .multilineTextAlignment(.center)
            Button("Try Again") { model.start() }
        }
        .padding()
    }
}

/// A keychain problem (remotes' tokens, the SSH key, the MCP token), on
/// the window or, on iOS,
/// the whole app's screen (not only the notebook's, #209).
private struct KeychainAlert: ViewModifier {
    var model: AppModel

    func body(content: Content) -> some View {
        content.alert(
            "Keychain",
            isPresented: Binding(
                get: { model.keychainError != nil },
                set: { if !$0 { model.keychainError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.keychainError ?? "")
        }
        .alert(
            "Connected Machine",
            isPresented: Binding(
                get: { model.machineError != nil },
                set: { if !$0 { model.machineError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.machineError ?? "")
        }
    }
}

#if os(iOS)
/// Presents `AppModel.folderError` on whichever presentation is currently
/// active (root, Settings sheet, or terminal/editor cover) so alerts aren't
/// occluded by covers or sheets (#465).
private struct FolderErrorAlert: ViewModifier {
    var model: AppModel
    var isEnabled: Bool = true

    func body(content: Content) -> some View {
        content.alert(
            "Folder",
            isPresented: Binding(
                get: { isEnabled && model.folderError != nil },
                set: { if !$0 { model.folderError = nil } }
            )
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.folderError ?? "")
        }
    }
}
#endif

#if os(macOS)
/// The focused window's values for the menus (#740): the place, its server
/// folder and the terminal panel for every window, since a machine's
/// terminals run in its own panel (#858); this Mac's folder only for a
/// window of this device, whose disk it is.
private struct WindowSceneValues: ViewModifier {
    var place: Place
    var folder: URL
    var panel: PanelController?
    var enabled: Bool = true

    func body(content: Content) -> some View {
        let scope = enabled ? WindowScope(place: place, serverFolder: FolderEntry.serverPath(folder)) : nil
        let windowFolder: URL? = (enabled && place.isThisDevice) ? folder : nil
        content
            .focusedSceneValue(\.panelController, panel)
            .focusedSceneValue(\.windowScope, scope)
            .focusedSceneValue(\.windowFolder, windowFolder)
    }
}

/// Keeps the inspector in step with whether the tab shows a notebook
/// (#729): `available` follows it, and an inspector filling the window
/// that goes away gives the layout back.
private struct InspectorAvailability: ViewModifier {
    var inspector: InspectorController
    var shows: Bool
    var fillsWindow: Bool
    var restore: () -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: shows, initial: true) { _, shows in
                inspector.available = shows
            }
            .onChange(of: inspector.isVisible) { _, visible in
                if !visible, fillsWindow { restore() }
            }
    }
}

/// The toolbar's band on a notebook window (#892): the page's own window
/// colour rather than the system's material, so the toolbar and the page
/// below it read as one surface. Other windows keep the system's toolbar,
/// under its own band and separator.
private struct NotebookSurface: ViewModifier {
    var notebook: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var appTheme

    func body(content: Content) -> some View {
        content
            .toolbarBackground(
                notebook ? AnyShapeStyle(appTheme.color(.windowBackground, for: colorScheme)) : AnyShapeStyle(.bar),
                for: .windowToolbar)
            .toolbarBackgroundVisibility(notebook ? .visible : .automatic, for: .windowToolbar)
    }
}
#endif

#if os(iOS)
private struct IPadNotebookBarSurface: ViewModifier {
    var hasNotebook: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var appTheme

    func body(content: Content) -> some View {
        content
            .toolbarBackground(
                hasNotebook ? AnyShapeStyle(appTheme.color(.windowBackground, for: colorScheme)) : AnyShapeStyle(.bar),
                for: .navigationBar
            )
            .toolbarBackgroundVisibility(
                hasNotebook ? .visible : .automatic,
                for: .navigationBar
            )
    }
}
#endif

#if os(iOS)
/// Pairs the selected iPad tab ID with its `dirty` flag so `DocumentEffects.notifyLocalSave`
/// ignores dirty -> clean transitions caused by switching tabs.
private struct IPadDirtyObservation: Equatable {
    let tabID: UUID?
    let dirty: Bool
}

/// Tracks a dirty iPad editor tab waiting on Save / Don't Save confirmation.
private struct PendingIPadEditorClose: Identifiable {
    struct CloseOthers {
        let keptID: UUID
        let approvedIDs: Set<UUID>
    }

    let id = UUID()
    let tabID: UUID
    let document: EditorDocument
    /// When set, resumes `Close Other Tabs` after approving this editor tab
    /// without closing any tabs until every dirty tab is resolved.
    let closeOthers: CloseOthers?
}

/// Keeps the iPad right inspector's persisted scene state, availability,
/// fill-screen transitions, and `inspect-variables` / `agent-open` commands
/// in step across tab switches (#276, #123).
private struct IPadInspectorSync: ViewModifier {
    var inspector: InspectorController
    var page: PageModel
    var activeTabID: UUID
    var pageForID: (UUID) -> PageModel?
    var showsNotebook: Bool
    var mode: IPadInspectorMode
    @Binding var inspectorShown: Bool
    @Binding var inspectorTab: String
    @Binding var inspectorWidth: Double
    @Binding var variablesSync: VariablesInspectionSync
    @Binding var agentSync: AgentInspectionSync
    @Binding var workspaceLayout: IPadWorkspaceLayout

    private var wantsVariables: Bool {
        inspector.wantsVariables(in: workspaceLayout)
    }

    private var wantsAgent: Bool {
        inspector.wantsAgent(in: workspaceLayout)
    }

    @MainActor
    private func syncSubscriptions() {
        variablesSync.sync(wantsVariables: wantsVariables, page: page)
        agentSync.sync(wantsAgent: wantsAgent, page: page)
    }

    func body(content: Content) -> some View {
        content
            .onAppear {
                if UITestHarness.shouldSkipTabRestore {
                    inspectorShown = false
                }
                inspector.isShown = inspectorShown
                inspector.tab = InspectorTab.restored(from: inspectorTab)
                inspectorTab = inspector.tab.rawValue
                inspector.resize(to: inspectorWidth, available: .infinity)
                inspector.available = showsNotebook
                syncSubscriptions()
            }
            .onChange(of: activeTabID) { oldID, newID in
                inspector.available = showsNotebook
                let oldPage = pageForID(oldID)
                let newPage = pageForID(newID)
                variablesSync.switchTab(
                    from: oldPage,
                    to: newPage,
                    wantsVariables: wantsVariables
                )
                agentSync.switchTab(
                    from: oldPage,
                    to: newPage,
                    wantsAgent: wantsAgent
                )
            }
            .onChange(of: showsNotebook, initial: true) { _, shows in
                inspector.available = shows
                syncSubscriptions()
            }
            .onChange(of: inspector.isShown) { _, shown in
                inspectorShown = shown
                workspaceLayout.noteInspectorToggle(nowShown: shown)
                syncSubscriptions()
            }
            .onChange(of: inspector.isVisible) { _, visible in
                workspaceLayout.noteInspectorVisibilityChange(visible: visible)
                syncSubscriptions()
            }
            .onChange(of: inspector.tab) { _, new in
                inspectorTab = new.rawValue
                syncSubscriptions()
            }
            .onChange(of: inspector.width) { _, new in
                inspectorWidth = new
            }
            .onChange(of: mode) { _, newMode in
                workspaceLayout.noteInspectorModeChange(to: newMode)
            }
            .onChange(of: workspaceLayout.filled) { _, _ in
                syncSubscriptions()
            }
            .onChange(of: page.ready) { _, ready in
                variablesSync.notePageReady(ready, wantsVariables: wantsVariables, page: page)
                agentSync.notePageReady(ready, wantsAgent: wantsAgent, page: page)
            }
            .onChange(of: page.state.variables != nil) { _, hasVariables in
                variablesSync.noteVariablesPresence(
                    hasVariables: hasVariables,
                    wantsVariables: wantsVariables,
                    page: page
                )
            }
            .onChange(of: page.agent.snapshot != nil) { _, hasSnapshot in
                agentSync.noteSnapshotPresence(
                    hasSnapshot: hasSnapshot,
                    wantsAgent: wantsAgent,
                    page: page
                )
            }
            .onChange(of: workspaceLayout.inspectorFills) { _, fills in
                if fills {
                    page.webView?.resignFirstResponder()
                }
            }
    }
}
#endif
