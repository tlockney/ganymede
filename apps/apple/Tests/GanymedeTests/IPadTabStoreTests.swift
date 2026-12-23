import Observation
import XCTest

@MainActor
final class IPadTabStoreTests: XCTestCase {
    private final class SpyWebViewStore: IPadWebViewRetiring {
        var retiredCount = 0
        func retire() { retiredCount += 1 }
    }

    private func makeStore(maxLiveWebViews: Int = 4) -> IPadTabStore {
        IPadTabStore(
            maxLiveWebViews: maxLiveWebViews,
            editorDocumentFactory: { EditorDocument($0, local: { nil }) }
        )
    }

    private func makeState(
        path: String? = nil,
        title: String? = nil,
        dirty: Bool = false,
        status: String? = "idle",
        language: String? = "typescript"
    ) -> PageState {
        var s = PageState()
        s.backend = PageState.Backend(label: "Local", detail: "")
        s.path = path
        s.title = title
        s.dirty = dirty
        s.status = status
        s.kernelLanguage = language
        return s
    }

    // MARK: - Opening, Focusing & Grouping

    func testFirstNotebookReusesBlankStartTabAndSecondOpensNewTab() {
        let store = makeStore()
        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertFalse(store.showsTabStrip)
        XCTAssertFalse(store.canCloseActiveTab)

        let initialID = store.selectedID
        let firstID = store.openNotebook(path: "Ganymede/alpha.ipynb", place: .thisDevice)
        XCTAssertEqual(firstID, initialID, "Opening first notebook reuses the initial blank start tab")
        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertTrue(store.showsTabStrip)
        XCTAssertTrue(store.canCloseActiveTab)

        let secondID = store.openNotebook(path: "Ganymede/beta.ipynb", place: .thisDevice)
        XCTAssertNotEqual(secondID, firstID)
        XCTAssertEqual(store.sessions.count, 2)
        XCTAssertEqual(store.selectedID, secondID)

        // Opening alpha again focuses the existing tab rather than duplicating.
        let refocused = store.openNotebook(path: "/Ganymede/alpha.ipynb", place: .thisDevice)
        XCTAssertEqual(refocused, firstID)
        XCTAssertEqual(store.sessions.count, 2)
        XCTAssertEqual(store.selectedID, firstID)
    }

    func testDocumentAndMachineGroupingAndEditorTabs() {
        let store = makeStore()
        let nbID = store.openNotebook(path: "Ganymede/a.ipynb", place: .thisDevice)
        let machineID = store.openPlace(.machine("studio"), machineName: "Studio Mac")
        let editorID = store.openEditor(request: EditorRequest(path: "Ganymede/notes.md", place: .thisDevice))
        let consoleID = store.openConsole(folder: "Ganymede", place: .thisDevice)

        // Document tabs stay grouped before machine tabs.
        XCTAssertEqual(store.sessions.map(\.id), [nbID, editorID, consoleID, machineID])
        XCTAssertEqual(store.openThisDeviceEditorPaths, ["Ganymede/notes.md"])

        // Re-opening the same editor focuses it without duplicating.
        let refocusedEditor = store.openEditor(request: EditorRequest(path: "Ganymede/notes.md", place: .thisDevice))
        XCTAssertEqual(refocusedEditor, editorID)
        XCTAssertEqual(store.sessions.count, 4)

        let descriptors = store.descriptors(machineNameResolver: { $0 == .machine("studio") ? "Studio Mac" : nil })
        XCTAssertEqual(descriptors.map(\.kind), [.notebook, .editor, .notebook, .machine])
        XCTAssertEqual(descriptors[1].title, "notes.md")
        XCTAssertEqual(descriptors[2].badge?.code, "SQL")
        XCTAssertEqual(descriptors[3].title, "Studio Mac")
        XCTAssertEqual(descriptors[3].topEdgeTone, .blue)
    }

    // MARK: - Closing Tabs

    func testCloseLastRealTabResetsToNonCloseableBlankStartTab() {
        let store = makeStore()
        let firstID = store.openNotebook(path: "Ganymede/only.ipynb", place: .thisDevice)
        let spy = SpyWebViewStore()
        store.activePageTab?.webViewStore = spy

        XCTAssertTrue(store.canClose(id: firstID))
        store.closeTab(firstID)

        XCTAssertEqual(spy.retiredCount, 1)
        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertNotEqual(store.selectedID, firstID)
        XCTAssertTrue(store.sessions[0].isBlankStartTab)
        XCTAssertFalse(store.canCloseActiveTab)
        XCTAssertFalse(store.showsTabStrip)

        // Closing the lone blank tab is a no-op.
        let blankID = store.selectedID
        store.closeTab(blankID)
        XCTAssertEqual(store.selectedID, blankID)
        XCTAssertEqual(store.sessions.count, 1)
    }

    func testCloseActiveTabSelectsNeighborAndCloseOthersRetiresSiblings() {
        let store = makeStore()
        let a = store.openNotebook(path: "Ganymede/a.ipynb", place: .thisDevice)
        let b = store.openNotebook(path: "Ganymede/b.ipynb", place: .thisDevice)
        let c = store.openNotebook(path: "Ganymede/c.ipynb", place: .thisDevice)

        let spyA = SpyWebViewStore()
        let spyB = SpyWebViewStore()
        let spyC = SpyWebViewStore()
        store.session(id: a)?.pageTab?.webViewStore = spyA
        store.session(id: b)?.pageTab?.webViewStore = spyB
        store.session(id: c)?.pageTab?.webViewStore = spyC

        store.select(b)
        store.closeTab(b)
        XCTAssertEqual(spyB.retiredCount, 1)
        XCTAssertEqual(store.selectedID, c)
        XCTAssertEqual(store.sessions.map(\.id), [a, c])

        store.closeOtherTabs(keeping: a)
        XCTAssertEqual(spyC.retiredCount, 1)
        XCTAssertEqual(spyA.retiredCount, 0)
        XCTAssertEqual(store.sessions.map(\.id), [a])
        XCTAssertEqual(store.selectedID, a)
    }

    func testSelectNextAndPreviousWrapAround() {
        let store = makeStore()
        let a = store.openNotebook(path: "Ganymede/a.ipynb", place: .thisDevice)
        let b = store.openNotebook(path: "Ganymede/b.ipynb", place: .thisDevice)
        let c = store.openNotebook(path: "Ganymede/c.ipynb", place: .thisDevice)

        XCTAssertEqual(store.selectedID, c)
        store.selectNext()
        XCTAssertEqual(store.selectedID, a)
        store.selectPrevious()
        XCTAssertEqual(store.selectedID, c)
        store.selectPrevious()
        XCTAssertEqual(store.selectedID, b)
    }

    // MARK: - Bounded LRU Live WebView Pool & Memory Pressure

    func testLRUEvictionRespectsPoolLimitAndPreservesDirtyAndBusyPriority() {
        let store = makeStore(maxLiveWebViews: 2)
        let a = store.openNotebook(path: "Ganymede/a.ipynb", place: .thisDevice)
        let b = store.openNotebook(path: "Ganymede/b.ipynb", place: .thisDevice)

        let spyA = SpyWebViewStore()
        let spyB = SpyWebViewStore()
        store.session(id: a)?.pageTab?.webViewStore = spyA
        store.session(id: b)?.pageTab?.webViewStore = spyB

        // Opening a 3rd tab evicts A (oldest LRU).
        let c = store.openNotebook(path: "Ganymede/c.ipynb", place: .thisDevice)
        XCTAssertEqual(store.hydratedCount, 2)
        XCTAssertFalse(store.session(id: a)?.pageTab?.isHydrated ?? true)
        XCTAssertEqual(spyA.retiredCount, 1)
        XCTAssertTrue(store.session(id: b)?.pageTab?.isHydrated ?? false)
        XCTAssertTrue(store.session(id: c)?.pageTab?.isHydrated ?? false)

        // Mark B dirty: re-selecting A must not evict dirty B, so C is evicted instead.
        store.session(id: b)?.pageTab?.page.update(makeState(path: "Ganymede/b.ipynb", dirty: true))
        let spyC = SpyWebViewStore()
        store.session(id: c)?.pageTab?.webViewStore = spyC

        store.select(a)
        XCTAssertEqual(store.hydratedCount, 2)
        XCTAssertTrue(store.session(id: a)?.pageTab?.isHydrated ?? false)
        XCTAssertTrue(store.session(id: b)?.pageTab?.isHydrated ?? false, "Dirty background tab must not be evicted")
        XCTAssertFalse(store.session(id: c)?.pageTab?.isHydrated ?? true)
        XCTAssertEqual(spyC.retiredCount, 1)
    }

    func testLRUEvictionPrefersIdleTabOverBusyTab() {
        let store = makeStore(maxLiveWebViews: 2)
        let busyTab = store.openNotebook(path: "Ganymede/busy.ipynb", place: .thisDevice)
        store.session(id: busyTab)?.pageTab?.page.update(
            makeState(path: "Ganymede/busy.ipynb", dirty: false, status: "busy")
        )
        let idleTab = store.openNotebook(path: "Ganymede/idle.ipynb", place: .thisDevice)
        store.session(id: idleTab)?.pageTab?.page.update(
            makeState(path: "Ganymede/idle.ipynb", dirty: false, status: "idle")
        )

        // Even though busyTab is older than idleTab, idleTab is evicted first.
        _ = store.openNotebook(path: "Ganymede/third.ipynb", place: .thisDevice)
        XCTAssertTrue(store.session(id: busyTab)?.pageTab?.isHydrated ?? false)
        XCTAssertFalse(store.session(id: idleTab)?.pageTab?.isHydrated ?? true)
    }

    func testMemoryWarningHibernatesCleanBackgroundTabsOnly() {
        let store = makeStore(maxLiveWebViews: 4)
        let cleanBg = store.openNotebook(path: "Ganymede/clean.ipynb", place: .thisDevice)
        let dirtyBg = store.openNotebook(path: "Ganymede/dirty.ipynb", place: .thisDevice)
        let active = store.openNotebook(path: "Ganymede/active.ipynb", place: .thisDevice)

        store.session(id: dirtyBg)?.pageTab?.page.update(makeState(path: "Ganymede/dirty.ipynb", dirty: true))
        let spyClean = SpyWebViewStore()
        let spyDirty = SpyWebViewStore()
        let spyActive = SpyWebViewStore()
        store.session(id: cleanBg)?.pageTab?.webViewStore = spyClean
        store.session(id: dirtyBg)?.pageTab?.webViewStore = spyDirty
        store.session(id: active)?.pageTab?.webViewStore = spyActive

        store.hibernateBackgroundTabs(preservingDirty: true)

        XCTAssertFalse(store.session(id: cleanBg)?.pageTab?.isHydrated ?? true)
        XCTAssertEqual(spyClean.retiredCount, 1)
        XCTAssertTrue(store.session(id: dirtyBg)?.pageTab?.isHydrated ?? false)
        XCTAssertEqual(spyDirty.retiredCount, 0)
        XCTAssertTrue(store.session(id: active)?.pageTab?.isHydrated ?? false)
        XCTAssertEqual(spyActive.retiredCount, 0)
    }

    func testBackgroundProcessTerminationHibernatesOnlyCleanBackgroundTabs() {
        let store = makeStore()
        let cleanBg = store.openNotebook(path: "Ganymede/bg.ipynb", place: .thisDevice)
        let dirtyBg = store.openNotebook(path: "Ganymede/dirty.ipynb", place: .thisDevice)
        let fg = store.openNotebook(path: "Ganymede/fg.ipynb", place: .thisDevice)

        store.session(id: dirtyBg)?.pageTab?.page.update(
            makeState(path: "Ganymede/dirty.ipynb", dirty: true)
        )

        let spyClean = SpyWebViewStore()
        let spyDirty = SpyWebViewStore()
        let spyFg = SpyWebViewStore()
        store.session(id: cleanBg)?.pageTab?.webViewStore = spyClean
        store.session(id: dirtyBg)?.pageTab?.webViewStore = spyDirty
        store.session(id: fg)?.pageTab?.webViewStore = spyFg

        store.noteWebContentProcessTerminated(tabID: fg)
        XCTAssertTrue(store.session(id: fg)?.pageTab?.isHydrated ?? false)
        XCTAssertEqual(spyFg.retiredCount, 0)

        store.noteWebContentProcessTerminated(tabID: dirtyBg)
        XCTAssertTrue(
            store.session(id: dirtyBg)?.pageTab?.isHydrated ?? false,
            "Dirty background tab must not be hibernated on WebContent process termination"
        )
        XCTAssertEqual(spyDirty.retiredCount, 0)

        store.noteWebContentProcessTerminated(tabID: cleanBg)
        XCTAssertFalse(store.session(id: cleanBg)?.pageTab?.isHydrated ?? true)
        XCTAssertEqual(spyClean.retiredCount, 1)
    }

    func testPrepareTabForReloadAndResetForServerStartRefreshLoadedTarget() {
        let store = makeStore()
        // Blank start tab is hydrated with webViewStore and reused via in-place `open`.
        let initialID = store.selectedID
        let initialTab = store.session(id: initialID)!.pageTab!
        initialTab.webViewStore = SpyWebViewStore()
        initialTab.page.update(makeState(path: nil))

        let reusedID = store.openNotebook(path: "Ganymede/reused.ipynb", place: .thisDevice)
        XCTAssertEqual(reusedID, initialID)
        XCTAssertEqual(initialTab.target, .notebook(path: "Ganymede/reused.ipynb", place: .thisDevice))
        XCTAssertEqual(initialTab.loadedTarget, .blank(place: .thisDevice, folder: nil))
        XCTAssertTrue(initialTab.page.pendingCommands.contains(PageCommand.script("open", arg: "Ganymede/reused.ipynb")))

        // On WebContent termination of an active/dirty tab, prepareTabForReload refreshes loadedTarget.
        store.prepareTabForReload(tabID: reusedID)
        XCTAssertEqual(initialTab.loadedTarget, .notebook(path: "Ganymede/reused.ipynb", place: .thisDevice))

        // Open a new notebook on a fresh tab and simulate the server naming it.
        let createdID = store.openNewNotebook(in: "Ganymede", place: .thisDevice)
        let createdTab = store.session(id: createdID)!.pageTab!
        XCTAssertTrue(createdTab.page.pendingCommands.contains(PageCommand.script("new-notebook", arg: "Ganymede")))
        createdTab.page.update(makeState(path: "Ganymede/Untitled.ipynb", title: "Untitled"))

        // Server restart refreshes loadedTarget for all tabs and resets PageModel readiness.
        store.resetForServerStart(2)
        XCTAssertEqual(createdTab.target, .notebook(path: "Ganymede/Untitled.ipynb", place: .thisDevice))
        XCTAssertEqual(createdTab.loadedTarget, .notebook(path: "Ganymede/Untitled.ipynb", place: .thisDevice))
        XCTAssertFalse(createdTab.page.ready)
    }

    func testRetireAllHibernatesTabsSoReselectRehydratesCleanly() {
        let store = makeStore()
        let a = store.openNotebook(path: "Ganymede/a.ipynb", place: .thisDevice)
        let spy = SpyWebViewStore()
        let tab = store.session(id: a)!.pageTab!
        tab.webViewStore = spy
        tab.page.update(makeState(path: "Ganymede/a.ipynb"))
        XCTAssertTrue(tab.isHydrated)
        XCTAssertTrue(tab.page.ready)

        store.retireAll()
        XCTAssertEqual(spy.retiredCount, 1)
        XCTAssertNil(tab.webViewStore)
        XCTAssertFalse(tab.isHydrated)
        XCTAssertFalse(tab.page.ready)

        store.select(a)
        XCTAssertTrue(tab.isHydrated)
        XCTAssertEqual(tab.loadedTarget, .notebook(path: "Ganymede/a.ipynb", place: .thisDevice))
    }

    // MARK: - PageState Synchronization & Data Files

    func testSyncFromPageStatePreservesDataFilesAndPendingOpens() {
        let store = makeStore()
        let tabID = store.openNotebook(path: "Ganymede/sales.csv", place: .thisDevice)
        let tab = store.session(id: tabID)!.pageTab!

        // Initial blank ready state arriving before the queued/launch open finishes must not wipe target.
        tab.page.update(makeState(path: nil))
        tab.syncFromPageState()
        XCTAssertEqual(tab.target, .notebook(path: "Ganymede/sales.csv", place: .thisDevice))

        // Data file loads (`showsData == true`, `hasNotebook == false`).
        let csvState = makeState(path: "Ganymede/sales.csv", title: nil, language: nil)
        XCTAssertTrue(csvState.showsData)
        XCTAssertFalse(csvState.hasNotebook)
        tab.page.update(csvState)
        tab.syncFromPageState()

        XCTAssertEqual(tab.target, .notebook(path: "Ganymede/sales.csv", place: .thisDevice))
        XCTAssertTrue(store.showsTabStrip)
        XCTAssertTrue(store.canClose(id: tabID))
        XCTAssertFalse(store.sessions[0].isBlankStartTab)

        let descriptors = store.descriptors(machineNameResolver: { _ in nil })
        XCTAssertEqual(descriptors.first?.title, "sales.csv")

        // Opening another notebook must NOT clobber the data file tab as if it were blank.
        let secondID = store.openNotebook(path: "Ganymede/analysis.ipynb", place: .thisDevice)
        XCTAssertNotEqual(secondID, tabID)
        XCTAssertEqual(store.sessions.count, 2)

        // Closing the document inside the page once it had loaded reverts to blank.
        tab.page.update(makeState(path: nil))
        tab.syncFromPageState()
        XCTAssertEqual(tab.target, .blank(place: .thisDevice, folder: nil))
    }

    func testSyncFromPageStatePreservesConsoleAndNotebookMetadataAcrossHibernation() {
        let store = makeStore(maxLiveWebViews: 1)
        let nbID = store.openNotebook(path: "Ganymede/report.ipynb", place: .thisDevice)
        let nbTab = store.session(id: nbID)!.pageTab!
        nbTab.page.update(makeState(path: "Ganymede/report.ipynb", title: "Quarterly Report", language: "python"))
        nbTab.syncFromPageState()

        var consoleState = makeState(path: nil, title: nil, language: "sql")
        consoleState.console = PageState.Console(
            id: "11111111-2222-3333-4444-555555555555",
            name: "Analytics DuckDB"
        )
        let blankID = store.openBlankTab(place: .thisDevice, folder: "Ganymede")
        let consoleTab = store.session(id: blankID)!.pageTab!
        consoleTab.page.update(consoleState)
        consoleTab.syncFromPageState()

        // First tab was hibernated when the second opened, keeping cached title & language.
        XCTAssertFalse(nbTab.isHydrated)
        XCTAssertEqual(nbTab.cachedTitle, "Quarterly Report")
        XCTAssertEqual(nbTab.cachedLanguage, "python")

        XCTAssertEqual(
            consoleTab.target,
            .console(
                folder: "Ganymede",
                sessionID: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
                place: .thisDevice
            )
        )
        XCTAssertEqual(consoleTab.cachedTitle, "Analytics DuckDB")
        XCTAssertEqual(consoleTab.cachedLanguage, "sql")
    }

    // MARK: - File Move, Folder Rename, Mount & Place Removal

    func testFileRenameAndDeleteSyncAcrossLiveAndHibernatedTabs() {
        let store = makeStore(maxLiveWebViews: 1)
        let first = store.openNotebook(path: "Ganymede/old.ipynb", place: .thisDevice)
        let second = store.openNotebook(path: "Ganymede/keep.ipynb", place: .thisDevice)
        let editor = store.openEditor(request: EditorRequest(path: "Ganymede/readme.md", place: .thisDevice))

        XCTAssertFalse(store.session(id: first)?.pageTab?.isHydrated ?? true)

        // Rename updates hibernated tab target so re-hydrating loads the new path.
        store.handleFileMoved(from: "Ganymede/old.ipynb", to: "Ganymede/renamed.ipynb", in: .thisDevice)
        XCTAssertEqual(store.session(id: first)?.pageTab?.target, .notebook(path: "Ganymede/renamed.ipynb", place: .thisDevice))

        // Re-hydrating refreshes loadedTarget to the renamed path.
        store.select(first)
        XCTAssertEqual(store.session(id: first)?.pageTab?.loadedTarget, .notebook(path: "Ganymede/renamed.ipynb", place: .thisDevice))

        // Hydrated rename sends both `file-moved` and `open` and updates `target`.
        let liveTab = store.session(id: first)!.pageTab!
        let at = Date(timeIntervalSince1970: 5)
        store.handleFileMoved(
            from: "Ganymede/renamed.ipynb", to: "Ganymede/final.ipynb", in: .thisDevice, at: at)
        XCTAssertEqual(liveTab.target, .notebook(path: "Ganymede/final.ipynb", place: .thisDevice))
        XCTAssertTrue(liveTab.page.pendingCommands.contains(PageCommand.script(
            "file-moved",
            arg: PageState.fileMoved(from: "Ganymede/renamed.ipynb", to: "Ganymede/final.ipynb", at: at)
        )))
        XCTAssertTrue(liveTab.page.pendingCommands.contains(PageCommand.script("open", arg: "Ganymede/final.ipynb")))

        // Deleting removes matching notebook and editor tabs.
        store.handleFileMoved(from: "Ganymede/final.ipynb", to: nil, in: .thisDevice)
        store.handleFileMoved(from: "Ganymede/readme.md", to: nil, in: .thisDevice)
        XCTAssertEqual(store.sessions.map(\.id), [second])
        XCTAssertNil(store.session(id: editor))
    }

    func testFolderRenameAndDeleteUpdateNotebooksEditorsAndConsoles() {
        let store = makeStore(maxLiveWebViews: 4)
        let nbID = store.openNotebook(path: "Ganymede/sub/work.ipynb", place: .thisDevice)
        let editorID = store.openEditor(request: EditorRequest(path: "Ganymede/sub/notes.txt", place: .thisDevice))
        let consoleID = store.openConsole(folder: "Ganymede/sub", place: .thisDevice)

        let editorDoc = store.session(id: editorID)!.editorTab!.document
        editorDoc.edited("unsaved text")

        store.handleFileMoved(from: "Ganymede/sub", to: "Ganymede/archive", in: .thisDevice)

        XCTAssertEqual(store.session(id: nbID)?.pageTab?.target, .notebook(path: "Ganymede/archive/work.ipynb", place: .thisDevice))
        XCTAssertEqual(store.session(id: editorID)?.editorTab?.request.path, "Ganymede/archive/notes.txt")
        XCTAssertEqual(editorDoc.path, "Ganymede/archive/notes.txt")
        XCTAssertTrue(editorDoc.dirty, "Editor rename must preserve unsaved edits")
        XCTAssertEqual(store.openThisDeviceEditorPaths, ["Ganymede/archive/notes.txt"])
        if case .console(let folder, _, _) = store.session(id: consoleID)?.pageTab?.target {
            XCTAssertEqual(folder, "Ganymede/archive")
        } else {
            XCTFail("Expected console tab target to update folder on rename")
        }

        // Open-path query sees background clean tabs too.
        XCTAssertTrue(store.hasOpenPath("Ganymede/archive/work.ipynb", in: .thisDevice))
        XCTAssertTrue(store.hasOpenPath("Ganymede/archive", in: .thisDevice))
        XCTAssertTrue(store.hasDirtyOpenPath("Ganymede/archive/notes.txt", in: .thisDevice))
        XCTAssertFalse(store.hasDirtyOpenPath("Ganymede/archive/work.ipynb", in: .thisDevice))

        // Deleting the renamed folder closes notebook, editor, and console tabs cleanly.
        store.handleFileMoved(from: "Ganymede/archive", to: nil, in: .thisDevice)
        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertTrue(store.sessions[0].isBlankStartTab)
    }

    func testHandlePlaceRemovedAndMountRemovedEvictLiveAndHibernatedTabs() {
        let store = makeStore(maxLiveWebViews: 1)
        let remoteA = Place.machine("studio")
        let localKeep = store.openNotebook(path: "Ganymede/keep.ipynb", place: .thisDevice)
        let mountedNb = store.openNotebook(path: "WorkMount/analysis.ipynb", place: .thisDevice)
        let mountedConsole = store.openConsole(folder: "WorkMount/sql", place: .thisDevice)
        let mountedEditor = store.openEditor(request: EditorRequest(path: "WorkMount/readme.md", place: .thisDevice))
        let remoteTab = store.openNotebook(path: "remote.ipynb", place: remoteA, machineName: "Studio")

        // `mountedNb` is hibernated because maxLiveWebViews == 1.
        XCTAssertFalse(store.session(id: mountedNb)?.pageTab?.isHydrated ?? true)

        // Removing the mounted folder evicts even hibernated notebooks, consoles, and editors under it.
        IPadTabStore.evictAllThisDevice(under: "WorkMount")
        XCTAssertNil(store.session(id: mountedNb))
        XCTAssertNil(store.session(id: mountedConsole))
        XCTAssertNil(store.session(id: mountedEditor))
        XCTAssertNotNil(store.session(id: localKeep))
        XCTAssertNotNil(store.session(id: remoteTab))

        // Removing the remote closes its tabs while keeping local tabs.
        store.handlePlaceRemoved(remoteA)
        XCTAssertNil(store.session(id: remoteTab))
        XCTAssertEqual(store.sessions.map(\.id), [localKeep])
    }

    // MARK: - Security, Background Save, Inspector Sync & Wiring

    func testCleanPathRejectsTraversalAndBackslashes() {
        XCTAssertEqual(IPadTabTarget.cleanPath("/Ganymede//a.ipynb/"), "Ganymede/a.ipynb")
        XCTAssertEqual(IPadTabTarget.cleanPath("."), "")
        XCTAssertEqual(IPadTabTarget.cleanPath(".."), "")
        XCTAssertEqual(IPadTabTarget.cleanPath("Ganymede/../secret.ipynb"), "")
        XCTAssertEqual(IPadTabTarget.cleanPath("Ganymede/./a.ipynb"), "")
        XCTAssertEqual(IPadTabTarget.cleanPath("%2e%2e/secret.ipynb"), "")
        XCTAssertEqual(IPadTabTarget.cleanPath("Ganymede/%2E/a.ipynb"), "")
        XCTAssertEqual(IPadTabTarget.cleanPath("Ganymede/.%2e/a.ipynb"), "")
        XCTAssertEqual(IPadTabTarget.cleanPath("Ganymede\\a.ipynb"), "")
        XCTAssertEqual(IPadTabTarget.cleanPath("Ganymede%5ca.ipynb"), "")
    }

    func testBackgroundSaveSelectsAllDirtyLiveTabsPlusActiveReadyTab() {
        let store = makeStore(maxLiveWebViews: 3)
        let hibernated = store.openNotebook(path: "Ganymede/hib.ipynb", place: .thisDevice)
        let cleanBg = store.openNotebook(path: "Ganymede/clean.ipynb", place: .thisDevice)
        let dirtyBg = store.openNotebook(path: "Ganymede/dirty.ipynb", place: .thisDevice)
        let active = store.openNotebook(path: "Ganymede/active.ipynb", place: .thisDevice)

        // `hibernated` was evicted when 4th tab opened.
        XCTAssertFalse(store.session(id: hibernated)?.pageTab?.isHydrated ?? true)

        store.session(id: cleanBg)?.pageTab?.page.update(makeState(path: "Ganymede/clean.ipynb", dirty: false))
        store.session(id: dirtyBg)?.pageTab?.page.update(makeState(path: "Ganymede/dirty.ipynb", dirty: true))
        store.session(id: active)?.pageTab?.page.update(makeState(path: "Ganymede/active.ipynb", dirty: false))

        let selected = store.pageTabsForBackgroundSave(requireWebView: false).map(\.id)
        XCTAssertEqual(Set(selected), Set([dirtyBg, active]))
        XCTAssertFalse(selected.contains(cleanBg))
        XCTAssertFalse(selected.contains(hibernated))
    }

    func testVariablesInspectionSyncSwitchesCleanlyBetweenTabs() {
        var sync = VariablesInspectionSync()
        let first = PageModel()
        let second = PageModel()

        XCTAssertEqual(sync.sync(wantsVariables: true, page: first), "on")
        XCTAssertTrue(sync.active)

        // Switching from first notebook to second disables variables on first and enables on second.
        XCTAssertEqual(sync.switchTab(from: first, to: second, wantsVariables: true), "on")
        XCTAssertTrue(first.pendingCommands.contains { $0.contains("inspect-variables") && $0.contains("off") })
        XCTAssertTrue(second.pendingCommands.contains { $0.contains("inspect-variables") && $0.contains("on") })

        // Switching to a nil page (e.g. editor tab) disables variables on second and leaves sync inactive.
        XCTAssertNil(sync.switchTab(from: second, to: nil, wantsVariables: false))
        XCTAssertFalse(sync.active)
        XCTAssertTrue(second.pendingCommands.contains { $0.contains("inspect-variables") && $0.contains("off") })
    }

    func testOpenTabHandlerRegistrationPolicyAndSourceWiring() throws {
        XCTAssertTrue(IPadTabStore.shouldRegisterOpenTabHandler(
            isPhone: false, drawsNativeChrome: true, handlerNames: ["openFile", "state"]
        ))
        XCTAssertFalse(IPadTabStore.shouldRegisterOpenTabHandler(
            isPhone: true, drawsNativeChrome: true, handlerNames: ["openFile", "state"]
        ))
        XCTAssertFalse(IPadTabStore.shouldRegisterOpenTabHandler(
            isPhone: false, drawsNativeChrome: false, handlerNames: ["openFile", "state"]
        ))
        XCTAssertFalse(IPadTabStore.shouldRegisterOpenTabHandler(
            isPhone: false, drawsNativeChrome: true, handlerNames: ["state"]
        ))

        let sourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/Ganymede", isDirectory: true)

        let webViewSource = try String(
            contentsOf: sourcesDir.appendingPathComponent("WebView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(webViewSource.contains("IPadTabStore.shouldRegisterOpenTabHandler("))
        XCTAssertTrue(webViewSource.contains("handlers.add(OpenTabHandler(self), name: \"openTab\")"))
        XCTAssertTrue(
            webViewSource.contains("if coordinator.hostedCount == 0 {\n                coordinator.onOpenFile = nil"),
            "WebView.dismantleUIView must clear SwiftUI closures when ownedByTabStore && hostedCount == 0"
        )

        let tabHostSource = try String(
            contentsOf: sourcesDir.appendingPathComponent("Touch/IPadTabHost.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(tabHostSource.contains("[weak tabStore, weak tab]"))
        XCTAssertTrue(tabHostSource.contains("[weak tab, weak model]"))

        let contentViewSource = try String(
            contentsOf: sourcesDir.appendingPathComponent("ContentView.swift"),
            encoding: .utf8
        )
        XCTAssertFalse(
            contentViewSource.contains("iPadTabStore.retireAll()"),
            "iPadRoot must not call retireAll() on transient onDisappear under fullScreenCover"
        )
        XCTAssertTrue(
            contentViewSource.contains("guard tabPlace.isThisDevice else { return }"),
            "handleIPadOpenTabRequest must restrict DuckDB consoles to thisDevice"
        )
        XCTAssertTrue(
            contentViewSource.contains(
                "places: Set(model.places.map(\\.place)),\n            folders: model.mountedFolders.map(\\.name))"),
            "Initial restore must leave out tabs of remotes and folders removed while the scene was closed"
        )
        XCTAssertTrue(
            contentViewSource.contains("let clean = IPadTabTarget.cleanPath(path)\n            guard !clean.isEmpty else { return }"),
            "handleIPadOpenTabRequest must ignore malformed/traversal paths"
        )
        XCTAssertTrue(
            contentViewSource.contains("Self.afterPresentationEnds {\n                continueCloseOtherIPadTabs("),
            "Close Other Tabs must defer next prompt until dismissing dialog animation finishes"
        )
    }

    func testPruneRemovedPlacesAfterRestoreRemovesDeletedRemotesOnly() {
        let store = makeStore()
        _ = store.openNotebook(path: "Ganymede/local.ipynb", place: .thisDevice)
        _ = store.openNotebook(path: "work.ipynb", place: .machine("kept-mac"), machineName: "Kept")
        _ = store.openNotebook(path: "gone.ipynb", place: .machine("deleted-mac"), machineName: "Gone")
        _ = store.openEditor(request: EditorRequest(path: "notes.md", place: .machine("deleted-mac")))

        let encoded = store.restorableTabSet.encoded()
        let decoded = IPadRestorableTabSet(saved: encoded)!

        let restored = makeStore()
        restored.restore(from: decoded)
        restored.pruneRemovedPlaces(valid: [.thisDevice, .machine("kept-mac")])

        XCTAssertEqual(restored.sessions.count, 2)
        XCTAssertTrue(restored.sessions.allSatisfy { $0.place == .thisDevice || $0.place == .machine("kept-mac") })
    }

    // MARK: - URL Building, Restoration & Narrow Folding

    func testTargetPageURLs() {
        let server = URL(string: "http://127.0.0.1:8888/?token=abc")!

        let nbURL = IPadTabTarget.notebook(path: "Ganymede/a+b.ipynb", place: .thisDevice)
            .pageURL(server: server, nativeChrome: true)
        XCTAssertTrue(nbURL.absoluteString.contains("token=abc"))
        XCTAssertTrue(nbURL.absoluteString.contains("open=Ganymede/a%2Bb.ipynb"))
        XCTAssertTrue(nbURL.absoluteString.contains("chrome=native"))

        let sessionID = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        let consoleURL = IPadTabTarget.console(folder: "Ganymede", sessionID: sessionID, place: .thisDevice)
            .pageURL(server: server, nativeChrome: true)
        XCTAssertTrue(consoleURL.absoluteString.contains("console=duckdb"))
        XCTAssertTrue(consoleURL.absoluteString.contains("session=11111111-2222-3333-4444-555555555555"))

        let machineURL = IPadTabTarget.machine(place: .machine("studio"), folder: "work")
            .pageURL(server: server, nativeChrome: true, machineName: "Studio Mac")
        XCTAssertTrue(machineURL.absoluteString.contains("machine=studio"))
        XCTAssertTrue(machineURL.absoluteString.contains("dir=work"))
    }

    func testRestorableTabSetRoundTripHydratesOnlySelectedTab() {
        let store = makeStore()
        _ = store.openNotebook(path: "Ganymede/one.ipynb", place: .thisDevice)
        let two = store.openNotebook(path: "Ganymede/two.ipynb", place: .thisDevice)
        store.session(id: two)?.pageTab?.page.update(
            makeState(path: "Ganymede/two.ipynb", title: "Second Notebook", language: "python")
        )
        _ = store.openEditor(request: EditorRequest(path: "Ganymede/script.py", place: .thisDevice))
        store.select(two)

        let encoded = store.restorableTabSet.encoded()
        let decoded = IPadRestorableTabSet(saved: encoded)
        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded?.tabs.count, 3)
        XCTAssertEqual(decoded?.selectedIndex, 1)

        let fresh = makeStore()
        fresh.restore(from: decoded!)
        XCTAssertEqual(fresh.sessions.count, 3)
        XCTAssertEqual(fresh.hydratedCount, 1, "Only the selected tab should hydrate immediately on launch")
        XCTAssertTrue(fresh.activePageTab?.isHydrated ?? false)
        XCTAssertEqual(fresh.activePageTab?.cachedTitle, "Second Notebook")
        XCTAssertEqual(fresh.activePageTab?.cachedLanguage, "python")
    }

    /// The reference tab (#1160): one per scene, retargeted rather than
    /// stacked, and its request token bumped on every pick — the page
    /// navigates itself, so the page and anchor alone can't say a pick is new.
    func testTheReferenceTabOpensOnceAndRetargetsItself() {
        let store = makeStore()
        _ = store.openNotebook(path: "Ganymede/a.ipynb", place: .thisDevice)
        let opened = store.sessions.count

        let first = store.openReference(page: "api/index", anchor: "cells")
        XCTAssertTrue(store.session(id: first)?.referenceTab != nil)
        XCTAssertEqual(store.sessions.count, opened + 1)
        XCTAssertEqual(store.activeReferenceTab?.page, "api/index")
        XCTAssertEqual(store.activeReferenceTab?.anchor, "cells")

        let token = store.activeReferenceTab?.requestToken
        XCTAssertEqual(store.openReference(page: "api/index", anchor: "cells"), first)
        XCTAssertEqual(store.sessions.count, opened + 1, "a second pick reuses the tab")
        XCTAssertNotEqual(store.activeReferenceTab?.requestToken, token, "the same page still needs acting on")

        XCTAssertEqual(store.openReference(page: "notebooks", anchor: nil), first)
        XCTAssertEqual(store.activeReferenceTab?.page, "notebooks")
        XCTAssertNil(store.activeReferenceTab?.anchor)

        // Help › API Reference and Settings › Help pass no page: the tab is
        // opened or selected, keeping whatever it shows.
        XCTAssertEqual(store.openReference(page: nil, anchor: nil), first)
        XCTAssertEqual(store.activeReferenceTab?.page, "notebooks")
    }

    /// The openReference case table (#1160): opened last and selected with no
    /// reference tab, retargeted and selected when it is open behind another
    /// tab, and only selected when Help names no page.
    func testOpenReferenceSelectsTheTabItRetargetsOrLeaves() {
        let store = makeStore()
        let notebook = store.openNotebook(path: "Ganymede/a.ipynb", place: .thisDevice)

        let reference = store.openReference(page: "api/index", anchor: "cells")
        XCTAssertEqual(store.sessions.last?.id, reference, "appended after the notebook")
        XCTAssertEqual(store.selectedSession?.id, reference, "and selected")

        store.select(notebook)
        XCTAssertEqual(store.selectedSession?.id, notebook)
        XCTAssertEqual(store.openReference(page: "notebooks", anchor: nil), reference)
        XCTAssertEqual(store.selectedSession?.id, reference, "a pick in the sidebar selects it")
        XCTAssertEqual(store.sessions.count, 2, "still one reference tab")

        store.select(notebook)
        XCTAssertEqual(store.openReference(page: nil, anchor: nil), reference)
        XCTAssertEqual(store.selectedSession?.id, reference, "Help selects it")
        XCTAssertEqual(store.session(id: reference)?.referenceTab?.page, "notebooks", "Help keeps the page")
        XCTAssertEqual(store.sessions.count, 2)
    }

    /// Closing it takes nothing with it: the page comes from the bundled copy.
    func testClosingTheReferenceTabSelectsItsNeighbour() {
        let store = makeStore()
        let notebook = store.openNotebook(path: "Ganymede/a.ipynb", place: .thisDevice)
        let reference = store.openReference(page: "api/index", anchor: nil)

        store.closeTab(reference)
        XCTAssertNil(store.session(id: reference))
        XCTAssertEqual(store.sessions.count, 1)
        XCTAssertEqual(store.selectedSession?.id, notebook)
    }

    /// The reference belongs to no place: it keeps the scene's so the sidebar
    /// still lists its folder, but a machine going away doesn't close it.
    func testTheReferenceTabOutlivesAPlaceRemoval() {
        let store = makeStore()
        _ = store.openReference(page: "api/index", anchor: nil)
        XCTAssertEqual(store.activeReferenceTab?.place, .thisDevice)

        store.handlePlaceRemoved(.thisDevice)
        XCTAssertNotNil(store.activeReferenceTab, "the bundled reference isn't the place's")
    }

    /// Opened while a machine was the place, it moves to this device when
    /// that machine goes away (#1160): it stays open, and the sidebar stops
    /// naming a place the scene no longer has.
    func testAReferenceTabOpenedOnAMachineRehomesWhenTheMachineIsRemoved() {
        let store = makeStore()
        let machine = Place.machine("studio")
        _ = store.openPlace(machine, machineName: "Studio Mac")
        let reference = store.openReference(page: "api/index", anchor: nil)
        XCTAssertEqual(store.session(id: reference)?.referenceTab?.place, machine)

        store.handlePlaceRemoved(machine)

        XCTAssertNotNil(store.session(id: reference), "the reference stays open")
        XCTAssertEqual(store.session(id: reference)?.referenceTab?.place, .thisDevice)
    }

    /// A scene whose only local tab is an editor selects it on a switch to
    /// this device (#1160). The reference tab keeps a place but belongs to
    /// none, so it isn't picked instead.
    func testSwitchingToThisDeviceSelectsItsLoneLocalEditorTab() {
        let store = makeStore()
        let blank = store.selectedID
        // This device's reference tab opens first, so it sits ahead of the
        // editor: without the guard, the switch would pick the reference.
        let reference = store.openReference(page: "api/index", anchor: nil)
        let editor = store.openEditor(request: EditorRequest(path: "Ganymede/notes.md", place: .thisDevice))
        let machine = Place.machine("studio")
        let machineTab = store.openPlace(machine, machineName: "Studio Mac")

        // Leave the machine as the active tab, with the reference and the
        // editor behind it: the blank start tab goes.
        store.closeTab(blank)
        store.select(machineTab)
        XCTAssertEqual(store.selectedSession?.id, machineTab)
        XCTAssertLessThan(
            store.sessions.firstIndex { $0.id == reference }!,
            store.sessions.firstIndex { $0.id == editor }!,
            "the reference must come first for this test to prove the guard"
        )

        XCTAssertEqual(store.openPlace(.thisDevice), editor, "the lone local editor is this device's")
        XCTAssertEqual(store.selectedSession?.id, editor)
    }

    /// Picking This iPad from the reference pane's place menu (#1187) never
    /// lands on the reference tab: it selects this device's most recent page
    /// tab.
    func testOpenPlaceThisDeviceFromTheReferenceTabSelectsTheLocalPageTab() {
        let store = makeStore()
        let page = store.selectedID
        let reference = store.openReference(page: "api/index", anchor: nil)
        XCTAssertEqual(store.selectedSession?.id, reference)

        XCTAssertEqual(store.openPlace(.thisDevice), page)
        XCTAssertEqual(store.selectedSession?.id, page)
        XCTAssertNil(store.selectedSession?.referenceTab)
    }

    /// With no local page tab it opens a new blank one.
    func testOpenPlaceThisDeviceFromTheReferenceTabOpensABlankTabWithoutAPageTab() {
        let store = makeStore()
        let blank = store.selectedID
        let reference = store.openReference(page: "api/index", anchor: nil)
        let machineTab = store.openPlace(.machine("studio"), machineName: "Studio Mac")
        store.closeTab(blank)
        store.select(reference)
        XCTAssertEqual(store.selectedSession?.id, reference)
        XCTAssertFalse(store.allPageTabs.contains { $0.place.isThisDevice })

        let opened = store.openPlace(.thisDevice)
        XCTAssertNotEqual(opened, reference)
        XCTAssertNotEqual(opened, machineTab)
        XCTAssertEqual(store.selectedSession?.id, opened)
        XCTAssertNotNil(store.selectedSession?.pageTab)
        XCTAssertTrue(store.selectedSession?.place.isThisDevice == true)
    }

    /// The toolbar's notebook controls (#1187): off on the reference tab only.
    func testNotebookControlsShowExceptOnTheReferenceTab() {
        let store = makeStore()
        XCTAssertTrue(IPadTabStore.showsNotebookControls(selected: store.selectedSession))
        let editor = store.openEditor(request: EditorRequest(path: "Ganymede/notes.md", place: .thisDevice))
        XCTAssertEqual(store.selectedSession?.id, editor)
        XCTAssertTrue(IPadTabStore.showsNotebookControls(selected: store.selectedSession))
        _ = store.openReference(page: "api/index", anchor: nil)
        XCTAssertFalse(IPadTabStore.showsNotebookControls(selected: store.selectedSession))
        XCTAssertTrue(IPadTabStore.showsNotebookControls(selected: nil))
    }

    /// The value the reference view exposes to UI tests (#1187): the tab's
    /// page and heading, following a retarget and a browse.
    func testTheReferenceTabDescribesItsLocation() {
        let tab = IPadReferenceTabState()
        XCTAssertEqual(tab.locationDescription, "#")
        tab.retarget(page: "jupyter", anchor: "jupyter-md")
        XCTAssertEqual(tab.locationDescription, "jupyter#jupyter-md")
        tab.recordLocation(page: "cells", anchor: nil)
        XCTAssertEqual(tab.locationDescription, "cells#")
    }

    func testReusingTheReferenceTabKeepsTheScenesPlace() {
        let store = makeStore()
        let local = store.selectedID
        _ = store.openPlace(.machine("studio"), machineName: "Studio Mac")
        _ = store.openReference(page: "api/index", anchor: nil)
        XCTAssertEqual(store.activePlace, .machine("studio"))

        store.select(local)
        XCTAssertEqual(store.activePlace, .thisDevice)
        _ = store.openReference(page: "api/cells", anchor: nil)

        XCTAssertEqual(store.activeReferenceTab?.page, "api/cells")
        XCTAssertEqual(store.activePlace, .thisDevice, "a pick mustn't switch the scene's place")
    }

    func testAReferenceTabRoundTripsThroughRestoration() {
        let store = makeStore()
        _ = store.openNotebook(path: "Ganymede/one.ipynb", place: .thisDevice)
        _ = store.openReference(page: "api/index", anchor: "cells")

        let decoded = IPadRestorableTabSet(saved: store.restorableTabSet.encoded())!
        XCTAssertEqual(decoded.tabs.count, 2)

        let fresh = makeStore()
        fresh.restore(from: decoded)
        XCTAssertEqual(fresh.sessions.count, 2)
        XCTAssertEqual(fresh.activeReferenceTab?.page, "api/index")
        XCTAssertEqual(fresh.activeReferenceTab?.anchor, "cells")
    }

    /// Browsing inside the reference records where the tab is without a new
    /// request (#1180): the token stays, and a later pick still navigates.
    func testRecordingTheReferenceLocationKeepsTheRequestToken() {
        let store = makeStore()
        _ = store.openReference(page: "api/index", anchor: "cells")
        let tab = store.activeReferenceTab
        let token = tab?.requestToken

        tab?.recordLocation(page: "notebooks", anchor: "running")
        XCTAssertEqual(tab?.page, "notebooks")
        XCTAssertEqual(tab?.anchor, "running")
        XCTAssertEqual(tab?.requestToken, token, "browsing is not a request to navigate")

        _ = store.openReference(page: "notebooks", anchor: "running")
        XCTAssertNotEqual(tab?.requestToken, token, "picking the page it shows still navigates")
    }

    /// A new page or anchor that the page reports is an observed change
    /// (#1280). Recording the location the tab already has isn't tested:
    /// Swift 6.2's `@Observable` setter skips an equal write by itself, so
    /// such a test passes with or without `recordLocation`'s guards.
    func testRecordingANewReferenceLocationIsAChange() throws {
        let store = makeStore()
        _ = store.openReference(page: "api/index", anchor: "cells")
        let tab = try XCTUnwrap(store.activeReferenceTab)

        let page = IPadObservedChange()
        withObservationTracking { _ = tab.page } onChange: { page.fired = true }
        tab.recordLocation(page: "notebooks", anchor: "cells")
        XCTAssertTrue(page.fired)

        let anchor = IPadObservedChange()
        withObservationTracking { _ = tab.anchor } onChange: { anchor.fired = true }
        tab.recordLocation(page: "notebooks", anchor: "running")
        XCTAssertTrue(anchor.fired)
    }

    /// Relaunch restores where the tab was browsed to, not the last pick
    /// (#1180).
    func testAReferenceTabSavesTheBrowsedLocationNotTheLastPick() {
        let store = makeStore()
        _ = store.openNotebook(path: "Ganymede/one.ipynb", place: .thisDevice)
        _ = store.openReference(page: "api/index", anchor: "cells")
        store.activeReferenceTab?.recordLocation(page: "notebooks", anchor: "running")

        let decoded = IPadRestorableTabSet(saved: store.restorableTabSet.encoded())!
        let fresh = makeStore()
        fresh.restore(from: decoded)
        XCTAssertEqual(fresh.activeReferenceTab?.page, "notebooks")
        XCTAssertEqual(fresh.activeReferenceTab?.anchor, "running")
    }

    /// A saved tab of a kind this build doesn't know — the reference in a
    /// build older than #1160, say — is skipped rather than failing the set,
    /// wherever it sits, and the selection stays on the same kept tab.
    func testASavedTabOfAnUnknownKindKeepsTheSelectionOnTheSameKeptTab() throws {
        let store = makeStore()
        _ = store.openNotebook(path: "Ganymede/one.ipynb", place: .thisDevice)
        _ = store.openNotebook(path: "Ganymede/two.ipynb", place: .thisDevice)
        _ = store.openReference(page: "api/index", anchor: nil)
        let saved = store.restorableTabSet
        let selected = saved.tabs[saved.clampedSelectedIndex]
        let root = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(saved.encoded().utf8)) as? [String: Any])

        for position in [0, 1, saved.tabs.count] {
            var tabs = try XCTUnwrap(root["tabs"] as? [Any])
            tabs.insert(["chapter": ["number": 3]], at: position)
            var shifted = root
            shifted["tabs"] = tabs
            // The selected tab moves along when a tab lands at or before it.
            shifted["selectedIndex"] = saved.selectedIndex + (position <= saved.selectedIndex ? 1 : 0)

            let json = String(decoding: try JSONSerialization.data(withJSONObject: shifted), as: UTF8.self)
            let decoded = try XCTUnwrap(IPadRestorableTabSet(saved: json), "position \(position)")
            XCTAssertEqual(decoded.tabs.count, saved.tabs.count, "position \(position): the unknown tab is dropped")
            XCTAssertEqual(decoded.tabs[decoded.selectedIndex], selected, "position \(position): selection kept")
        }
    }

    /// The selected tab itself of a kind this build doesn't know (#1160):
    /// the selection moves to the first kept tab after it, or back to the
    /// last kept tab when the unknown tab was last.
    func testAnUnknownSelectedTabKeepsTheSelectionOnAKeptTab() throws {
        let store = makeStore()
        _ = store.openNotebook(path: "Ganymede/one.ipynb", place: .thisDevice)
        _ = store.openNotebook(path: "Ganymede/two.ipynb", place: .thisDevice)
        _ = store.openNotebook(path: "Ganymede/three.ipynb", place: .thisDevice)
        let saved = store.restorableTabSet
        let root = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(saved.encoded().utf8)) as? [String: Any])
        let tabs = try XCTUnwrap(root["tabs"] as? [Any])
        XCTAssertEqual(tabs.count, 3)

        // In the middle, then at the end. A kept tab lands on the index the
        // unknown selected one had, or the last kept tab when it was last.
        for (position, expected) in [(1, 1), (tabs.count, 2)] {
            var withUnknown = tabs
            withUnknown.insert(["chapter": ["number": 3]], at: position)
            var shifted = root
            shifted["tabs"] = withUnknown
            shifted["selectedIndex"] = position

            let json = String(decoding: try JSONSerialization.data(withJSONObject: shifted), as: UTF8.self)
            let decoded = try XCTUnwrap(IPadRestorableTabSet(saved: json), "position \(position)")
            XCTAssertEqual(decoded.tabs.count, tabs.count, "position \(position): the unknown tab is dropped")
            XCTAssertEqual(decoded.selectedIndex, expected, "position \(position)")
            XCTAssertEqual(decoded.tabs[decoded.selectedIndex], saved.tabs[expected], "position \(position)")
        }
    }

    func testDescriptorLayoutFoldsBelow600pt() {
        let store = makeStore()
        _ = store.openNotebook(path: "Ganymede/a.ipynb", place: .thisDevice)
        _ = store.openNotebook(path: "Ganymede/b.ipynb", place: .thisDevice)
        _ = store.openPlace(.machine("studio"), machineName: "Studio Mac")

        let descriptors = store.descriptors(machineNameResolver: { $0 == .machine("studio") ? "Studio Mac" : nil })

        let wide = IPadTabStore.layout(tabs: descriptors, availableWidth: 820)
        XCTAssertFalse(wide.isFolded)
        XCTAssertEqual(wide.visibleTabs.count, 3)

        let narrow = IPadTabStore.layout(tabs: descriptors, availableWidth: 520)
        XCTAssertTrue(narrow.isFolded)
        XCTAssertEqual(narrow.visibleTabs.count, 1)
        XCTAssertEqual(narrow.foldedCount, 2)
        XCTAssertEqual(narrow.foldedMenuTitle, "+2 tabs")
    }

    func testClosingTabPromptCopy() {
        let failed = BlockedSwitchPrompt(
            id: UUID(),
            attempt: 1,
            notebookName: "analysis.ipynb",
            timedOut: false,
            action: .closingTab
        )
        XCTAssertEqual(failed.title, "Save “analysis.ipynb” before closing?")
        XCTAssertEqual(failed.discardButtonTitle, "Close Without Saving")
        XCTAssertTrue(failed.message.contains("Closing this tab"))

        let timedOut = BlockedSwitchPrompt(
            id: UUID(),
            attempt: 1,
            notebookName: "analysis.ipynb",
            timedOut: true,
            action: .closingTab
        )
        XCTAssertTrue(timedOut.message.contains("didn’t answer in time"))
    }

    // MARK: - Insert into notebook (#1186)

    /// Insert goes to the most recently focused notebook tab; the reference
    /// and editor tabs take none, and with no notebook there is no target.
    func testReferenceInsertTargetPicksTheMostRecentlyFocusedNotebookTab() {
        let store = makeStore()
        let alpha = store.openNotebook(path: "Ganymede/alpha.ipynb", place: .thisDevice)
        store.session(id: alpha)?.pageTab?.page.update(makeState(path: "Ganymede/alpha.ipynb"))
        let beta = store.openNotebook(path: "Ganymede/beta.ipynb", place: .thisDevice)
        store.session(id: beta)?.pageTab?.page.update(makeState(path: "Ganymede/beta.ipynb"))

        // The scene's reference tab is not a target: the notebook it was
        // opened from is.
        let reference = store.openReference(page: "api/cells")
        XCTAssertEqual(store.selectedID, reference)
        XCTAssertEqual(store.referenceInsertTarget(), beta)

        // Focus moves back to alpha, so alpha takes the insert.
        store.select(alpha)
        XCTAssertEqual(store.referenceInsertTarget(), alpha)
        store.select(beta)
        XCTAssertEqual(store.referenceInsertTarget(), beta)

        // An editor tab takes none either, and a page tab without a notebook
        // (a folder or console) is skipped.
        _ = store.openEditor(request: EditorRequest(path: "notes.md", machine: nil))
        XCTAssertNil(store.activePageTab)
        XCTAssertEqual(store.referenceInsertTarget(), beta)

        let console = store.openConsole(folder: "Ganymede", place: .thisDevice)
        store.session(id: console)?.pageTab?.page.update(makeState(path: nil))
        XCTAssertEqual(store.referenceInsertTarget(), beta)
    }

    /// A sleeping notebook tab still takes the reference's Insert (#1211): its
    /// remembered kernel language counts, so the most recently focused
    /// TypeScript notebook wins whether or not its web view was released.
    func testReferenceInsertTargetCountsSleepingTypeScriptNotebooks() {
        let store = makeStore()
        let alpha = store.openNotebook(path: "Ganymede/alpha.ipynb", place: .thisDevice)
        store.session(id: alpha)?.pageTab?.page.update(makeState(path: "Ganymede/alpha.ipynb"))
        let beta = store.openNotebook(path: "Ganymede/beta.ipynb", place: .thisDevice)
        store.session(id: beta)?.pageTab?.page.update(makeState(path: "Ganymede/beta.ipynb"))
        _ = store.openReference(page: "api/cells")

        // Beta was focused last; asleep, it is still the target, rather than
        // the older live alpha.
        store.session(id: beta)?.pageTab?.hibernate()
        XCTAssertFalse(store.session(id: beta)?.pageTab?.isHydrated ?? true)
        XCTAssertEqual(store.referenceInsertTarget(), beta)
        XCTAssertTrue(store.referenceInsertPage() === store.session(id: beta)?.pageTab?.page)

        // A sleeping notebook whose kernel isn't TypeScript takes none.
        store.session(id: beta)?.pageTab?.cachedLanguage = "python"
        XCTAssertEqual(store.referenceInsertTarget(), alpha)

        // Nor does a sleeping tab with no notebook.
        store.session(id: alpha)?.pageTab?.hibernate()
        store.session(id: alpha)?.pageTab?.target = .blank(place: .thisDevice, folder: nil)
        XCTAssertNil(store.referenceInsertTarget())
    }

    /// A notebook reopens in the view it was left in (#1211): asleep after
    /// it showed the journal, or read-only (#839), it takes no insert, which
    /// would otherwise wait unseen for a later Open as Notebook.
    func testReferenceInsertTargetSkipsASleepingNotebookLeftInTheJournalOrReadOnly() {
        let store = makeStore()
        /// Opens `name`, shows it the page's `states` in order, and puts it to sleep.
        func sleeping(_ name: String, _ states: [(inout PageState) -> Void]) -> IPadPageTabState? {
            let path = "Ganymede/\(name).ipynb"
            let id = store.openNotebook(path: path, place: .thisDevice)
            let tab = store.session(id: id)?.pageTab
            for change in states {
                var state = makeState(path: path)
                change(&state)
                tab?.page.update(state)
                // As the tab's host does on each state.
                tab?.syncFromPageState()
            }
            tab?.hibernate()
            return tab
        }
        let alpha = store.openNotebook(path: "Ganymede/alpha.ipynb", place: .thisDevice)
        var open = makeState(path: "Ganymede/alpha.ipynb")
        open.notebookOpen = true
        store.session(id: alpha)?.pageTab?.page.update(open)

        let beta = sleeping("beta", [{ $0.notebookOpen = true; $0.journal = true }])
        XCTAssertEqual(beta?.cachedEditsCells, false)
        let gamma = sleeping("gamma", [{ $0.notebookOpen = true; $0.readOnly = true }])
        XCTAssertEqual(gamma?.cachedEditsCells, false)
        _ = store.openReference(page: "api/cells")
        XCTAssertEqual(store.referenceInsertTarget(), alpha, "beta was left in the journal, gamma read-only")

        // Left editable, a sleeping notebook is the target; a later state
        // of a page still opening doesn't overwrite what it showed.
        let delta = sleeping("delta", [
            { $0.notebookOpen = true },
            { $0.notebookOpen = false; $0.journal = true },
        ])
        XCTAssertEqual(delta?.cachedEditsCells, true)
        XCTAssertEqual(store.referenceInsertTarget(), delta?.id)
    }

    /// A sleeping notebook left in the journal stays out of Insert's reach
    /// after a relaunch (#1211): the restored tab keeps `cachedEditsCells`,
    /// and a saved set from an older build, which has none, still decodes.
    func testRestoredTabKeepsWhetherItsNotebookTookEdits() throws {
        let store = makeStore()
        for (name, journal) in [("alpha", false), ("beta", true)] {
            let path = "Ganymede/\(name).ipynb"
            let id = store.openNotebook(path: path, place: .thisDevice)
            let tab = store.session(id: id)?.pageTab
            var state = makeState(path: path)
            state.notebookOpen = true
            state.journal = journal
            tab?.page.update(state)
            tab?.syncFromPageState()
        }
        _ = store.openReference(page: "api/cells")

        let saved = try XCTUnwrap(IPadRestorableTabSet(saved: store.restorableTabSet.encoded()))
        let relaunched = makeStore()
        relaunched.restore(from: saved)
        let restored = relaunched.allPageTabs
        let alpha = try XCTUnwrap(restored.first { $0.target.notebookPath == "Ganymede/alpha.ipynb" })
        let beta = try XCTUnwrap(restored.first { $0.target.notebookPath == "Ganymede/beta.ipynb" })
        XCTAssertFalse(beta.isHydrated)
        XCTAssertEqual(beta.cachedEditsCells, false)
        XCTAssertFalse(beta.takesReferenceExample, "beta was left in the journal")
        XCTAssertEqual(alpha.cachedEditsCells, true)
        XCTAssertTrue(alpha.takesReferenceExample)
        XCTAssertEqual(relaunched.referenceInsertTarget(), alpha.id)

        // An older build's saved page tab has no editsCells: nil, as before.
        let older = #"{"tabs":[{"page":{"target":"#
            + String(decoding: try JSONEncoder().encode(IPadTabTarget.notebook(path: "Ganymede/old.ipynb", place: .thisDevice)), as: UTF8.self)
            + #","language":"typescript"}}],"selectedIndex":0}"#
        let decoded = try XCTUnwrap(IPadRestorableTabSet(saved: older))
        guard case .page(_, _, let language, _, let editsCells) = try XCTUnwrap(decoded.tabs.first) else {
            return XCTFail("a page tab")
        }
        XCTAssertEqual(language, "typescript")
        XCTAssertNil(editsCells)
    }

    /// Insert wakes a sleeping target behind the reference tab (#1211): it
    /// is hydrated, not selected, and the pool doesn't put it straight back
    /// to sleep to make room, even when every other live tab is dirty, or
    /// busy.
    func testWakingTheReferenceInsertTargetKeepsItLiveBehindTheReference() {
        for (label, other) in [
            ("dirty", { (s: inout PageState) in s.dirty = true }),
            ("busy", { (s: inout PageState) in s.status = "busy" }),
        ] {
            let store = makeStore(maxLiveWebViews: 4)
            let target = store.openNotebook(path: "Ganymede/target.ipynb", place: .thisDevice)
            guard let targetTab = store.session(id: target)?.pageTab else { return XCTFail("no target tab") }
            var open = makeState(path: "Ganymede/target.ipynb")
            open.notebookOpen = true
            targetTab.page.update(open)
            targetTab.syncFromPageState()
            for name in ["a", "b", "c", "d"] {
                let path = "Ganymede/\(name).ipynb"
                let id = store.openNotebook(path: path, place: .thisDevice)
                var state = makeState(path: path, language: "python")
                other(&state)
                store.session(id: id)?.pageTab?.page.update(state)
            }
            XCTAssertFalse(targetTab.isHydrated, "\(label): the target went to sleep")
            _ = store.openReference(page: "api/cells")
            let reference = store.selectedID
            XCTAssertEqual(store.referenceInsertTarget(), target, label)

            store.wakeReferenceInsertTarget()
            XCTAssertTrue(targetTab.isHydrated, "\(label): the woken target stays live")
            XCTAssertEqual(store.selectedID, reference, "\(label): the reference stays selected")
        }
    }

    func testReferenceInsertTargetIsNilWithNoNotebook() {
        let store = makeStore()
        // The initial blank start tab has no notebook.
        XCTAssertNil(store.referenceInsertTarget())

        _ = store.openReference(page: "api/cells")
        XCTAssertNil(store.referenceInsertTarget(), "the reference tab takes no insert")

        _ = store.openEditor(request: EditorRequest(path: "notes.md", machine: nil))
        XCTAssertNil(store.referenceInsertTarget(), "no notebook is open")

        // A notebook whose page says it can't edit cells takes no insert.
        let notebook = store.openNotebook(path: "Ganymede/alpha.ipynb", place: .thisDevice)
        var readOnly = makeState(path: "Ganymede/alpha.ipynb")
        readOnly.readOnly = true
        store.session(id: notebook)?.pageTab?.page.update(readOnly)
        XCTAssertNil(store.referenceInsertTarget())

        // Nor one in the journal view.
        var journal = makeState(path: "Ganymede/alpha.ipynb")
        journal.journal = true
        store.session(id: notebook)?.pageTab?.page.update(journal)
        XCTAssertNil(store.referenceInsertTarget())
    }

    /// Only a notebook whose kernel runs the language the examples are written
    /// in takes the insert (#1186).
    func testReferenceInsertTargetSkipsANotebookInAnotherLanguage() {
        let store = makeStore()
        let typed = store.openNotebook(path: "Ganymede/typed.ipynb", place: .thisDevice)
        store.session(id: typed)?.pageTab?.page.update(makeState(path: "Ganymede/typed.ipynb"))
        let python = store.openNotebook(path: "Ganymede/python.ipynb", place: .thisDevice)
        store.session(id: python)?.pageTab?.page.update(
            makeState(path: "Ganymede/python.ipynb", language: "python")
        )

        let reference = store.openReference(page: "api/cells")
        XCTAssertEqual(store.selectedID, reference)
        XCTAssertEqual(store.referenceInsertTarget(), typed)

        store.session(id: python)?.pageTab?.page.update(
            makeState(path: "Ganymede/python.ipynb", language: nil)
        )
        XCTAssertEqual(store.referenceInsertTarget(), typed, "a page without a language is skipped")

        store.session(id: python)?.pageTab?.page.update(
            makeState(path: "Ganymede/python.ipynb", language: "JavaScript")
        )
        XCTAssertEqual(
            store.referenceInsertTarget(), typed,
            "JavaScript is skipped: the examples are TypeScript"
        )

        store.closeTab(typed)
        XCTAssertNil(store.referenceInsertTarget(), "only Python is open")
        store.closeTab(python)
        XCTAssertNil(store.referenceInsertTarget())
    }

    /// The handlers resolve the notebook's page when they run, and showing it
    /// selects that notebook (#1186).
    func testReferenceInsertHandlersResolveAndShowTheTargetNotebook() {
        let store = makeStore()
        let notebook = store.openNotebook(path: "Ganymede/alpha.ipynb", place: .thisDevice)
        store.session(id: notebook)?.pageTab?.page.update(makeState(path: "Ganymede/alpha.ipynb"))
        let page = store.session(id: notebook)?.pageTab?.page

        let reference = store.openReference(page: "api/cells")
        let insertion = store.referenceExampleInsertion
        XCTAssertTrue(insertion.insertTarget() === page)

        insertion.onInserted()
        XCTAssertEqual(store.selectedID, notebook)

        store.select(reference)
        store.closeTab(notebook)
        XCTAssertNil(insertion.insertTarget())
        insertion.onInserted()
        XCTAssertEqual(store.selectedID, reference)
    }
}

#if os(iOS)
extension IPadTabStoreTests {
    /// The iPad menu's tab items (#1164): equal for one scene with the same
    /// enabling state, unequal when the scene or any of that state differs.
    func testIPadTabCommandsEqualityFollowsSceneAndState() {
        func commands(
            _ id: UUID, close: Bool = true, cycle: Bool = true, console: Bool = true
        ) -> IPadTabCommands {
            IPadTabCommands(
                id: id, canClose: close, canCycle: cycle, canCreateConsole: console,
                newTab: {}, newNotebook: {}, newConsole: {},
                closeTab: {}, nextTab: {}, previousTab: {})
        }
        let scene = UUID()
        XCTAssertEqual(commands(scene), commands(scene))
        XCTAssertNotEqual(commands(scene), commands(UUID()))
        XCTAssertNotEqual(commands(scene), commands(scene, close: false))
        XCTAssertNotEqual(commands(scene), commands(scene, cycle: false))
        XCTAssertNotEqual(commands(scene), commands(scene, console: false))
    }
}
#endif

/// Set by an Observation `onChange`, which may run off the main actor.
private final class IPadObservedChange: @unchecked Sendable {
    var fired = false
}
