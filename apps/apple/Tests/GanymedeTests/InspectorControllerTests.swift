import XCTest

@MainActor
final class InspectorControllerTests: XCTestCase {
    func testShowsAndHides() {
        let inspector = InspectorController()
        XCTAssertFalse(inspector.isShown)
        inspector.toggle()
        XCTAssertTrue(inspector.isShown)
        XCTAssertEqual(inspector.tab, .variables)
        inspector.toggle()
        XCTAssertFalse(inspector.isShown)
    }

    func testShowsATab() {
        let inspector = InspectorController()
        inspector.show(.variables)
        XCTAssertTrue(inspector.isShown)
        XCTAssertEqual(inspector.tab, .variables)
    }

    func testAsksForVariablesOnlyWhileShowingThem() {
        let inspector = InspectorController()
        XCTAssertFalse(inspector.wantsVariables, "hidden")
        inspector.isShown = true
        XCTAssertTrue(inspector.wantsVariables)
        inspector.isShown = false
        XCTAssertFalse(inspector.wantsVariables, "hidden again")
    }

    func testAsksForAgentOnlyWhileShowingIt() {
        let inspector = InspectorController()
        inspector.tab = .agent
        XCTAssertFalse(inspector.wantsAgent, "hidden")
        inspector.isShown = true
        XCTAssertTrue(inspector.wantsAgent)
        inspector.available = false
        XCTAssertFalse(inspector.wantsAgent, "unavailable on non-notebook tab")
        inspector.available = true
        inspector.tab = .variables
        XCTAssertFalse(inspector.wantsAgent, "on Variables")
    }

    func testKeepsItsWidthWithinLimits() {
        let inspector = InspectorController()
        XCTAssertEqual(inspector.width, InspectorController.defaultWidth)
        inspector.resize(to: 100, available: 1200)
        XCTAssertEqual(inspector.width, InspectorController.minWidth)
        inspector.resize(to: 900, available: 1200)
        XCTAssertEqual(inspector.width, InspectorController.maxWidth)
        // A narrow window leaves the notebook its room.
        inspector.resize(to: 400, available: 700)
        XCTAssertEqual(inspector.width, 700 - InspectorController.notebookRoom)
        // Never under the minimum, however narrow.
        inspector.resize(to: 400, available: 300)
        XCTAssertEqual(inspector.width, InspectorController.minWidth)
        inspector.resize(to: 300, available: .infinity)
        XCTAssertEqual(inspector.width, 300)
    }

    func testTabsKeepTheirStoredNames() {
        // `@SceneStorage("inspector.tab")` keeps the raw value; legacy "outline"
        // no longer exists and falls back to `.variables` on restore.
        XCTAssertEqual(InspectorTab(rawValue: "variables"), .variables)
        XCTAssertEqual(InspectorTab(rawValue: "agent"), .agent)
        XCTAssertNil(InspectorTab(rawValue: "outline"))
        XCTAssertNil(InspectorTab(rawValue: "unknown"))
        XCTAssertEqual(InspectorTab.restored(from: "variables"), .variables)
        XCTAssertEqual(InspectorTab.restored(from: "agent"), .agent)
        XCTAssertEqual(InspectorTab.restored(from: "outline"), .variables)
        XCTAssertEqual(InspectorTab.restored(from: ""), .variables)
    }

    // MARK: Only on a notebook tab (#729)

    private func state(path: String?) -> PageState {
        var state = PageState()
        state.path = path
        return state
    }

    func testAnUnavailableInspectorKeepsTheChoiceAndStaysOffScreen() {
        let inspector = InspectorController()
        inspector.show(.variables)
        XCTAssertTrue(inspector.isVisible)
        XCTAssertTrue(inspector.wantsVariables)
        // A console tab: hidden, and the page isn't asked for variables.
        inspector.available = false
        XCTAssertTrue(inspector.isShown, "the choice is kept for the notebook tab")
        XCTAssertFalse(inspector.isVisible)
        XCTAssertFalse(inspector.wantsVariables)
        // Back on a notebook it comes back as it was.
        inspector.available = true
        XCTAssertTrue(inspector.isVisible)
        XCTAssertEqual(inspector.tab, .variables)
    }

    func testAnInspectorThatWasHiddenStaysHiddenOnANotebook() {
        let inspector = InspectorController()
        inspector.available = true
        XCTAssertFalse(inspector.isVisible)
    }

    func testOnlyANotebookTabHasAnInspector() {
        let notebook = WindowTarget.file(URL(fileURLWithPath: "/tmp/a.ipynb"))
        let console = WindowTarget.console(folder: URL(fileURLWithPath: "/tmp", isDirectory: true), id: UUID())
        let folder = WindowTarget.folder(URL(fileURLWithPath: "/tmp", isDirectory: true))
        func shows(_ state: PageState, _ reported: Bool, _ target: WindowTarget) -> Bool {
            InspectorController.showsNotebook(state: state, pageReported: reported, target: target)
        }
        // Once the page has posted its state, it says.
        XCTAssertTrue(shows(state(path: "tmp/a.ipynb"), true, notebook))
        XCTAssertFalse(shows(state(path: nil), true, folder), "the start screen")
        XCTAssertFalse(shows(state(path: nil), true, console))
        XCTAssertFalse(shows(state(path: "tmp/data.csv"), true, notebook), "a data file")
        // The state wins over the target, which follows the page late.
        XCTAssertFalse(shows(state(path: nil), true, notebook))
    }

    func testAWindowOpenedOnANotebookKeepsItsInspectorWhileThePageLoads() {
        let loading = PageState()
        func shows(_ target: WindowTarget) -> Bool {
            InspectorController.showsNotebook(state: loading, pageReported: false, target: target)
        }
        XCTAssertTrue(shows(.file(URL(fileURLWithPath: "/tmp/a.ipynb"))))
        XCTAssertFalse(shows(.file(URL(fileURLWithPath: "/tmp/data.CSV"))))
        XCTAssertFalse(shows(.file(URL(fileURLWithPath: "/tmp/data.parquet"))))
        XCTAssertFalse(shows(.folder(URL(fileURLWithPath: "/tmp", isDirectory: true))))
        XCTAssertFalse(shows(.console(folder: URL(fileURLWithPath: "/tmp", isDirectory: true), id: UUID())))
    }

    // MARK: Native Command Palette routing & fill-aware variable polling (#249, #276)

    func testInspectorTabParsesMessageBody() {
        XCTAssertEqual(InspectorTab(message: "variables"), .variables)
        XCTAssertEqual(InspectorTab(message: "agent"), .agent)
        XCTAssertNil(InspectorTab(message: "outline"))
        XCTAssertNil(InspectorTab(message: "unknown"))
        XCTAssertNil(InspectorTab(message: ""))
        XCTAssertNil(InspectorTab(message: 42))
    }

    func testToggleTabShowsHidesAndRestoresFoldedLayout() {
        let inspector = InspectorController()
        var layout = WindowLayout()

        // Hidden -> shows on .variables.
        inspector.toggle(.variables, in: &layout)
        XCTAssertTrue(inspector.isShown)
        XCTAssertEqual(inspector.tab, .variables)
        XCTAssertNil(layout.filled)

        // Shown on .variables -> hides.
        inspector.toggle(.variables, in: &layout)
        XCTAssertFalse(inspector.isShown)

        // Shown on .variables -> switches to .agent without hiding, and back.
        inspector.show(.variables)
        inspector.toggle(.agent, in: &layout)
        XCTAssertTrue(inspector.isShown)
        XCTAssertEqual(inspector.tab, .agent)
        inspector.toggle(.variables, in: &layout)
        XCTAssertTrue(inspector.isShown)
        XCTAssertEqual(inspector.tab, .variables)

        // Folded behind a filled notebook -> restores layout and keeps .variables visible.
        layout.toggle(.notebook)
        XCTAssertTrue(layout.folds(.inspector))
        inspector.toggle(.variables, in: &layout)
        XCTAssertNil(layout.filled)
        XCTAssertTrue(inspector.isShown)
        XCTAssertEqual(inspector.tab, .variables)

        // Filled with the inspector itself on .variables -> hides and restores layout.
        layout.toggle(.inspector)
        inspector.toggle(.variables, in: &layout)
        XCTAssertFalse(inspector.isShown)
        XCTAssertNil(layout.filled)

        // Unavailable (e.g. non-notebook tab) -> no-op.
        inspector.available = false
        inspector.toggle(.variables, in: &layout)
        XCTAssertFalse(inspector.isShown)
    }

    func testToggleTabOnIPadShowsHidesAndClearsConflictingFill() {
        let inspector = InspectorController()
        var layout = IPadWorkspaceLayout()

        // Hidden -> shows on .variables.
        inspector.toggle(.variables, in: &layout, onScreen: false)
        XCTAssertTrue(inspector.isShown)
        XCTAssertEqual(inspector.tab, .variables)
        XCTAssertNil(layout.filled)

        // Shown on .variables and on screen -> hides.
        inspector.toggle(.variables, in: &layout, onScreen: true)
        XCTAssertFalse(inspector.isShown)

        // Shown on .variables and on screen -> switches to .agent without hiding, and back.
        inspector.show(.variables)
        inspector.toggle(.agent, in: &layout, onScreen: true)
        XCTAssertTrue(inspector.isShown)
        XCTAssertEqual(inspector.tab, .agent)
        inspector.toggle(.variables, in: &layout, onScreen: true)
        XCTAssertTrue(inspector.isShown)
        XCTAssertEqual(inspector.tab, .variables)

        // Hidden behind a filled notebook -> clears fill and keeps .variables shown.
        layout.toggleMainFill()
        XCTAssertFalse(layout.isInspectorOnScreen(inspectorVisible: inspector.isVisible, mode: .column))
        inspector.toggle(.variables, in: &layout, onScreen: false)
        XCTAssertNil(layout.filled)
        XCTAssertTrue(inspector.isShown)
        XCTAssertEqual(inspector.tab, .variables)

        // Filling the screen with the inspector on .variables -> hides and clears fill.
        layout.toggleInspectorFill(inspectorVisible: inspector.isVisible, mode: .column)
        XCTAssertEqual(layout.filled, .inspector)
        inspector.toggle(.variables, in: &layout, onScreen: true)
        XCTAssertFalse(inspector.isShown)
        XCTAssertNil(layout.filled)

        // Unavailable (e.g. non-notebook or editor over notebook) -> no-op.
        inspector.available = false
        inspector.toggle(.variables, in: &layout, onScreen: false)
        XCTAssertFalse(inspector.isShown)
    }

    func testWantsVariablesStopsWhenFoldedUnderFilledArea() {
        let inspector = InspectorController()
        var layout = WindowLayout()
        inspector.show(.variables)

        XCTAssertTrue(inspector.wantsVariables(showsNotebook: true, in: layout))
        XCTAssertFalse(inspector.wantsVariables(showsNotebook: false, in: layout))

        // Filling the window with notebook or panel folds the inspector -> stop polling.
        layout.toggle(.notebook)
        XCTAssertFalse(inspector.wantsVariables(showsNotebook: true, in: layout))

        layout.toggle(.panel)
        XCTAssertFalse(inspector.wantsVariables(showsNotebook: true, in: layout))

        // Filling with the inspector itself keeps variables active.
        layout.toggle(.inspector)
        XCTAssertTrue(inspector.wantsVariables(showsNotebook: true, in: layout))

        // Switching to Agent stops polling even while filling.
        inspector.tab = .agent
        XCTAssertFalse(inspector.wantsVariables(showsNotebook: true, in: layout))

        // Restoring with Variables selected resumes polling.
        inspector.tab = .variables
        layout.restore()
        XCTAssertTrue(inspector.wantsVariables(showsNotebook: true, in: layout))
    }

    func testWantsAgentStopsWhenFoldedUnderFilledArea() {
        let inspector = InspectorController()
        var layout = WindowLayout()
        inspector.show(.agent)

        XCTAssertTrue(inspector.wantsAgent(showsNotebook: true, in: layout))
        XCTAssertFalse(inspector.wantsAgent(showsNotebook: false, in: layout))

        // Filling the window with notebook or panel folds the inspector -> pause bridge snapshots.
        layout.toggle(.notebook)
        XCTAssertFalse(inspector.wantsAgent(showsNotebook: true, in: layout))

        layout.toggle(.panel)
        XCTAssertFalse(inspector.wantsAgent(showsNotebook: true, in: layout))

        // Filling with the inspector itself keeps agent snapshots active.
        layout.toggle(.inspector)
        XCTAssertTrue(inspector.wantsAgent(showsNotebook: true, in: layout))

        // Switching to Variables pauses snapshots even while filling.
        inspector.tab = .variables
        XCTAssertFalse(inspector.wantsAgent(showsNotebook: true, in: layout))

        // Restoring with Agent selected resumes snapshots.
        inspector.tab = .agent
        layout.restore()
        XCTAssertTrue(inspector.wantsAgent(showsNotebook: true, in: layout))
    }

    func testIPadWantsVariablesPausesWhileNotebookOrPanelFillsScreen() {
        let inspector = InspectorController()
        var layout = IPadWorkspaceLayout()
        inspector.show(.variables)

        XCTAssertTrue(inspector.wantsVariables(in: layout))

        layout.toggleMainFill()
        XCTAssertFalse(inspector.wantsVariables(in: layout))

        layout.setPanelFills(true)
        XCTAssertFalse(inspector.wantsVariables(in: layout))

        layout.restore()
        layout.toggleInspectorFill(inspectorVisible: inspector.isVisible, mode: .column)
        XCTAssertTrue(inspector.wantsVariables(in: layout))

        inspector.available = false
        XCTAssertFalse(inspector.wantsVariables(in: layout))
    }

    func testIPadWantsAgentPausesWhileNotebookOrPanelFillsScreen() {
        let inspector = InspectorController()
        var layout = IPadWorkspaceLayout()
        inspector.show(.agent)

        XCTAssertTrue(inspector.wantsAgent(in: layout))

        layout.toggleMainFill()
        XCTAssertFalse(inspector.wantsAgent(in: layout))

        layout.setPanelFills(true)
        XCTAssertFalse(inspector.wantsAgent(in: layout))

        layout.restore()
        layout.toggleInspectorFill(inspectorVisible: inspector.isVisible, mode: .column)
        XCTAssertTrue(inspector.wantsAgent(in: layout))

        inspector.available = false
        XCTAssertFalse(inspector.wantsAgent(in: layout))
    }

    // MARK: Width clamping, messages, and variables sync (#276)

    func testClampEnforcesMinMaxAndNotebookRoom() {
        XCTAssertEqual(InspectorController.clamp(100, available: 1200), InspectorController.minWidth)
        XCTAssertEqual(InspectorController.clamp(900, available: 1200), InspectorController.maxWidth)
        XCTAssertEqual(InspectorController.clamp(400, available: 700), 700 - InspectorController.notebookRoom)
        XCTAssertEqual(
            InspectorController.clamp(300, available: InspectorController.notebookRoom + InspectorController.minWidth),
            InspectorController.minWidth
        )
        XCTAssertEqual(InspectorController.clamp(400, available: 300), InspectorController.minWidth)
        XCTAssertEqual(InspectorController.clamp(340, available: .infinity), 340)
    }

    func testVariablesMessagesCoverEveryState() {
        XCTAssertEqual(InspectorController.variablesMessage(for: nil), "Reading variables…")
        XCTAssertEqual(
            InspectorController.variablesMessage(for: PageState.Variables(state: "loading", message: nil, rows: [])),
            "Reading variables…"
        )
        XCTAssertEqual(
            InspectorController.variablesMessage(for: PageState.Variables(state: "no-kernel", message: nil, rows: [])),
            "Run a cell to see its variables."
        )
        XCTAssertEqual(
            InspectorController.variablesMessage(for: PageState.Variables(state: "unsupported", message: nil, rows: [])),
            "This kernel can’t list variables."
        )
        XCTAssertEqual(
            InspectorController.variablesMessage(for: PageState.Variables(state: "error", message: "timeout", rows: [])),
            "Couldn’t read the variables: timeout"
        )
        XCTAssertEqual(
            InspectorController.variablesMessage(for: PageState.Variables(state: "error", message: nil, rows: [])),
            "Couldn’t read the variables: "
        )
        XCTAssertEqual(
            InspectorController.variablesMessage(for: PageState.Variables(state: "ready", message: nil, rows: [])),
            "No variables yet."
        )
        XCTAssertEqual(
            InspectorController.variablesMessage(
                for: PageState.Variables(state: "ready", message: nil, rows: [], focusPath: ["flights"])
            ),
            "No entries in flights."
        )
        XCTAssertEqual(
            InspectorController.variablesMessage(
                for: PageState.Variables(
                    state: "ready", message: nil, rows: [], focusPath: ["flights"], focusLoading: true
                )
            ),
            "Reading flights…"
        )
        XCTAssertEqual(
            InspectorController.variablesMessage(
                for: PageState.Variables(
                    state: "ready",
                    message: nil,
                    rows: [],
                    focusPath: ["flights"],
                    query: PageState.Variables.Query(
                        rootFilter: "", rootSort: "name-asc", hideFunctions: true,
                        collectionFilter: "SEA", collectionSortBy: "natural", collectionSortDir: "asc"
                    )
                )
            ),
            "No matches for “SEA” in flights."
        )
        XCTAssertEqual(
            InspectorController.variablesMessage(
                for: PageState.Variables(
                    state: "ready",
                    message: nil,
                    rows: [],
                    query: PageState.Variables.Query(
                        rootFilter: "moon", rootSort: "name-asc", hideFunctions: true,
                        collectionFilter: "", collectionSortBy: "natural", collectionSortDir: "asc"
                    )
                )
            ),
            "No variables matching “moon”."
        )
        XCTAssertEqual(
            InspectorController.variablesMessage(
                for: PageState.Variables(
                    state: "ready",
                    message: nil,
                    rows: [],
                    query: PageState.Variables.Query(
                        rootFilter: "", rootSort: "name-asc", hideFunctions: true,
                        collectionFilter: "", collectionSortBy: "natural", collectionSortDir: "asc",
                        hiddenFunctionCount: 1
                    )
                )
            ),
            "1 function hidden."
        )
        XCTAssertEqual(
            InspectorController.variablesMessage(
                for: PageState.Variables(
                    state: "ready",
                    message: nil,
                    rows: [],
                    query: PageState.Variables.Query(
                        rootFilter: "", rootSort: "name-asc", hideFunctions: true,
                        collectionFilter: "", collectionSortBy: "natural", collectionSortDir: "asc",
                        hiddenFunctionCount: 3
                    )
                )
            ),
            "3 functions hidden."
        )
    }

    func testFunctionsTogglePresentationHighlightsWhenShown() {
        let hiddenWithCount = InspectorController.functionsTogglePresentation(
            hideFunctions: true,
            hiddenCount: 2
        )
        XCTAssertFalse(hiddenWithCount.isActive)
        XCTAssertEqual(hiddenWithCount.help, "Show functions (2 hidden)")
        XCTAssertEqual(hiddenWithCount.accessibilityLabel, "Show functions (2 hidden)")
        XCTAssertEqual(hiddenWithCount.accessibilityValue, "Hidden")

        let hiddenNone = InspectorController.functionsTogglePresentation(
            hideFunctions: true,
            hiddenCount: 0
        )
        XCTAssertFalse(hiddenNone.isActive)
        XCTAssertEqual(hiddenNone.help, "Show functions")
        XCTAssertEqual(hiddenNone.accessibilityLabel, "Show functions")
        XCTAssertEqual(hiddenNone.accessibilityValue, "Hidden")

        let shown = InspectorController.functionsTogglePresentation(
            hideFunctions: false,
            hiddenCount: 0
        )
        XCTAssertTrue(shown.isActive)
        XCTAssertEqual(shown.help, "Hide functions")
        XCTAssertEqual(shown.accessibilityLabel, "Show functions")
        XCTAssertEqual(shown.accessibilityValue, "Shown")

        let shownWithStaleCount = InspectorController.functionsTogglePresentation(
            hideFunctions: false,
            hiddenCount: 2
        )
        XCTAssertTrue(shownWithStaleCount.isActive)
        XCTAssertEqual(shownWithStaleCount.help, "Hide functions")
        XCTAssertEqual(shownWithStaleCount.accessibilityLabel, "Show functions")
        XCTAssertEqual(shownWithStaleCount.accessibilityValue, "Shown")
    }

    func testVariablesInspectionSyncTracksInspectorLifecycleAndReloads() {
        let inspector = InspectorController()
        let page = PageModel()
        var sync = VariablesInspectionSync()

        let onScript = PageCommand.script("inspect-variables", arg: "on")
        let offScript = PageCommand.script("inspect-variables", arg: "off")

        // Hidden: no commands sent.
        XCTAssertNil(sync.sync(wantsVariables: inspector.wantsVariables, page: page))
        XCTAssertEqual(page.pendingCommands, [])

        // Opening the inspector sends `inspect-variables on` once.
        inspector.toggle()
        XCTAssertEqual(sync.sync(wantsVariables: inspector.wantsVariables, page: page), "on")
        XCTAssertNil(sync.sync(wantsVariables: inspector.wantsVariables, page: page))
        XCTAssertEqual(page.pendingCommands, [onScript])

        // Hiding the inspector sends `inspect-variables off`.
        inspector.toggle()
        XCTAssertEqual(sync.sync(wantsVariables: inspector.wantsVariables, page: page), "off")
        XCTAssertEqual(page.pendingCommands, [onScript, offScript])

        // Reopening, then notebook closes (`available = false`): sends `off`
        // while keeping the shown choice; reopening notebook sends `on`.
        inspector.toggle()
        XCTAssertEqual(sync.sync(wantsVariables: inspector.wantsVariables, page: page), "on")
        inspector.available = false
        XCTAssertEqual(sync.sync(wantsVariables: inspector.wantsVariables, page: page), "off")
        inspector.available = true
        XCTAssertEqual(sync.sync(wantsVariables: inspector.wantsVariables, page: page), "on")
        XCTAssertEqual(page.pendingCommands, [onScript, offScript, onScript, offScript, onScript])

        // Page reload (`ready: true -> false -> true`) while active re-asks once,
        // without double-sending when variables are also seen as cleared.
        XCTAssertFalse(sync.noteVariablesPresence(hasVariables: true, wantsVariables: inspector.wantsVariables, page: page))
        XCTAssertFalse(sync.notePageReady(false, wantsVariables: inspector.wantsVariables, page: page))
        XCTAssertTrue(sync.notePageReady(true, wantsVariables: inspector.wantsVariables, page: page))
        XCTAssertFalse(sync.noteVariablesPresence(hasVariables: false, wantsVariables: inspector.wantsVariables, page: page))
        XCTAssertEqual(page.pendingCommands.count, 6)
        XCTAssertEqual(page.pendingCommands.last, onScript)

        // Silent reload clearing variables without a readiness flip still re-asks once.
        XCTAssertFalse(sync.noteVariablesPresence(hasVariables: true, wantsVariables: inspector.wantsVariables, page: page))
        XCTAssertTrue(sync.noteVariablesPresence(hasVariables: false, wantsVariables: inspector.wantsVariables, page: page))
        XCTAssertFalse(sync.noteVariablesPresence(hasVariables: false, wantsVariables: inspector.wantsVariables, page: page))
        XCTAssertEqual(page.pendingCommands.count, 7)
        XCTAssertEqual(page.pendingCommands.last, onScript)

        // Place switch (`forgetPage` + `reset`): drops pending without queuing stale `off`,
        // then sends `on` cleanly on the new page.
        page.forgetPage()
        sync.reset()
        XCTAssertFalse(sync.active)
        XCTAssertEqual(page.pendingCommands, [])
        XCTAssertEqual(sync.sync(wantsVariables: inspector.wantsVariables, page: page), "on")
        XCTAssertEqual(page.pendingCommands, [onScript])

        // Reload while inactive sends nothing.
        inspector.toggle()
        XCTAssertEqual(sync.sync(wantsVariables: inspector.wantsVariables, page: page), "off")
        XCTAssertFalse(sync.notePageReady(false, wantsVariables: inspector.wantsVariables, page: page))
        XCTAssertFalse(sync.notePageReady(true, wantsVariables: inspector.wantsVariables, page: page))
        XCTAssertEqual(page.pendingCommands, [onScript, offScript])
    }

    func testVariablesInspectionSyncClearsReloadFlagsOnSyncAndReset() {
        let onScript = PageCommand.script("inspect-variables", arg: "on")
        let offScript = PageCommand.script("inspect-variables", arg: "off")

        // 1. Turning off and back on clears `reloadedWhileActive` so a late
        // `notePageReady(true)` never sends a duplicate `inspect-variables on`.
        do {
            let page = PageModel()
            var sync = VariablesInspectionSync()
            XCTAssertEqual(sync.sync(wantsVariables: true, page: page), "on")
            XCTAssertFalse(sync.notePageReady(false, wantsVariables: true, page: page))
            XCTAssertEqual(sync.sync(wantsVariables: false, page: page), "off")
            XCTAssertEqual(sync.sync(wantsVariables: true, page: page), "on")
            XCTAssertFalse(sync.notePageReady(true, wantsVariables: true, page: page))
            XCTAssertEqual(page.pendingCommands, [onScript, offScript, onScript])
        }

        // 2. Switching away and back clears `sawVariables` so the delayed nil
        // variables update from the previous `off` doesn't emit a duplicate `on`.
        do {
            let page = PageModel()
            var sync = VariablesInspectionSync()
            XCTAssertEqual(sync.sync(wantsVariables: true, page: page), "on")
            XCTAssertFalse(sync.noteVariablesPresence(hasVariables: true, wantsVariables: true, page: page))
            XCTAssertEqual(sync.sync(wantsVariables: false, page: page), "off")
            XCTAssertEqual(sync.sync(wantsVariables: true, page: page), "on")
            XCTAssertFalse(sync.noteVariablesPresence(hasVariables: false, wantsVariables: true, page: page))
            XCTAssertEqual(page.pendingCommands, [onScript, offScript, onScript])
        }

        // 3. `reset()` while both `sawVariables` and `reloadedWhileActive` are true
        // clears all tracked state without leaking into the next page.
        do {
            let page = PageModel()
            var sync = VariablesInspectionSync()
            XCTAssertEqual(sync.sync(wantsVariables: true, page: page), "on")
            XCTAssertFalse(sync.noteVariablesPresence(hasVariables: true, wantsVariables: true, page: page))
            XCTAssertFalse(sync.notePageReady(false, wantsVariables: true, page: page))

            page.forgetPage()
            sync.reset()
            XCTAssertFalse(sync.active)
            XCTAssertFalse(sync.notePageReady(true, wantsVariables: true, page: page))
            XCTAssertFalse(sync.noteVariablesPresence(hasVariables: false, wantsVariables: true, page: page))
            XCTAssertEqual(page.pendingCommands, [])

            XCTAssertEqual(sync.sync(wantsVariables: true, page: page), "on")
            XCTAssertFalse(sync.notePageReady(true, wantsVariables: true, page: page))
            XCTAssertFalse(sync.noteVariablesPresence(hasVariables: false, wantsVariables: true, page: page))
            XCTAssertEqual(page.pendingCommands, [onScript])
        }
    }

    func testVariablesInspectionSyncGuardsNonNilVariablesAndReverseReloadOrder() {
        let onScript = PageCommand.script("inspect-variables", arg: "on")

        // 1. `notePageReady(true)` skips re-sending when `page.state.variables` is
        // already populated (non-nil).
        do {
            let page = PageModel()
            var state = PageState()
            state.variables = PageState.Variables(state: "ready", message: nil, rows: [])
            page.update(state)

            var sync = VariablesInspectionSync()
            XCTAssertEqual(sync.sync(wantsVariables: true, page: page), "on")
            XCTAssertFalse(sync.notePageReady(false, wantsVariables: true, page: page))
            XCTAssertFalse(sync.notePageReady(true, wantsVariables: true, page: page))
            XCTAssertEqual(page.pendingCommands, [onScript])
        }

        // 2. `noteVariablesPresence(hasVariables: true)` clears `reloadedWhileActive`
        // so a subsequent `notePageReady(true)` does not re-ask.
        do {
            let page = PageModel()
            var sync = VariablesInspectionSync()
            XCTAssertEqual(sync.sync(wantsVariables: true, page: page), "on")
            XCTAssertFalse(sync.notePageReady(false, wantsVariables: true, page: page))
            XCTAssertFalse(sync.noteVariablesPresence(hasVariables: true, wantsVariables: true, page: page))
            XCTAssertFalse(sync.notePageReady(true, wantsVariables: true, page: page))
            XCTAssertEqual(page.pendingCommands, [onScript])
        }

        // 3. Reverse `.onChange` delivery order on reload: `noteVariablesPresence(false)`
        // arrives before `notePageReady(true)` — re-sends `on` once, not twice.
        do {
            let page = PageModel()
            var sync = VariablesInspectionSync()
            XCTAssertEqual(sync.sync(wantsVariables: true, page: page), "on")
            XCTAssertFalse(sync.noteVariablesPresence(hasVariables: true, wantsVariables: true, page: page))
            XCTAssertFalse(sync.notePageReady(false, wantsVariables: true, page: page))
            XCTAssertTrue(sync.noteVariablesPresence(hasVariables: false, wantsVariables: true, page: page))
            XCTAssertFalse(sync.notePageReady(true, wantsVariables: true, page: page))
            XCTAssertEqual(page.pendingCommands, [onScript, onScript])
        }
    }

    // MARK: iPad Agent inspection sync (#123, #276)

    func testAgentInspectionSyncTracksInspectorLifecycleAndReloads() {
        let inspector = InspectorController()
        let page = PageModel()
        var sync = AgentInspectionSync()

        let onScript = PageCommand.script("agent-open", arg: "on")
        let offScript = PageCommand.script("agent-open", arg: "off")

        // Hidden or on Variables: no commands sent.
        XCTAssertNil(sync.sync(wantsAgent: inspector.wantsAgent, page: page))
        inspector.toggle()
        XCTAssertNil(sync.sync(wantsAgent: inspector.wantsAgent, page: page))
        XCTAssertEqual(page.pendingCommands, [])

        // Switching to Agent sends `agent-open on` once.
        inspector.tab = .agent
        XCTAssertEqual(sync.sync(wantsAgent: inspector.wantsAgent, page: page), "on")
        XCTAssertNil(sync.sync(wantsAgent: inspector.wantsAgent, page: page))
        XCTAssertEqual(page.pendingCommands, [onScript])

        // Switching to Variables sends `agent-open off`.
        inspector.tab = .variables
        XCTAssertEqual(sync.sync(wantsAgent: inspector.wantsAgent, page: page), "off")
        XCTAssertEqual(page.pendingCommands, [onScript, offScript])

        // Back to Agent, then notebook closes (`available = false`): sends `off`
        // while keeping the tab and shown choice; reopening sends `on`.
        inspector.tab = .agent
        XCTAssertEqual(sync.sync(wantsAgent: inspector.wantsAgent, page: page), "on")
        inspector.available = false
        XCTAssertEqual(sync.sync(wantsAgent: inspector.wantsAgent, page: page), "off")
        inspector.available = true
        XCTAssertEqual(sync.sync(wantsAgent: inspector.wantsAgent, page: page), "on")
        XCTAssertEqual(page.pendingCommands, [onScript, offScript, onScript, offScript, onScript])

        // Page reload (`ready: true -> false -> true`) while active re-asks once,
        // without double-sending when snapshot is also seen as cleared.
        XCTAssertFalse(sync.noteSnapshotPresence(hasSnapshot: true, wantsAgent: inspector.wantsAgent, page: page))
        XCTAssertFalse(sync.notePageReady(false, wantsAgent: inspector.wantsAgent, page: page))
        XCTAssertTrue(sync.notePageReady(true, wantsAgent: inspector.wantsAgent, page: page))
        XCTAssertFalse(sync.noteSnapshotPresence(hasSnapshot: false, wantsAgent: inspector.wantsAgent, page: page))
        XCTAssertEqual(page.pendingCommands.count, 6)
        XCTAssertEqual(page.pendingCommands.last, onScript)

        // Silent reload clearing snapshot without a readiness flip still re-asks once.
        XCTAssertFalse(sync.noteSnapshotPresence(hasSnapshot: true, wantsAgent: inspector.wantsAgent, page: page))
        XCTAssertTrue(sync.noteSnapshotPresence(hasSnapshot: false, wantsAgent: inspector.wantsAgent, page: page))
        XCTAssertFalse(sync.noteSnapshotPresence(hasSnapshot: false, wantsAgent: inspector.wantsAgent, page: page))
        XCTAssertEqual(page.pendingCommands.count, 7)
        XCTAssertEqual(page.pendingCommands.last, onScript)

        // Place switch (`forgetPage` + `reset`): drops pending without queuing stale `off`,
        // then sends `on` cleanly on the new page.
        page.forgetPage()
        sync.reset()
        XCTAssertFalse(sync.active)
        XCTAssertEqual(page.pendingCommands, [])
        XCTAssertEqual(sync.sync(wantsAgent: inspector.wantsAgent, page: page), "on")
        XCTAssertEqual(page.pendingCommands, [onScript])

        // Reload while inactive sends nothing.
        inspector.toggle()
        XCTAssertEqual(sync.sync(wantsAgent: inspector.wantsAgent, page: page), "off")
        XCTAssertFalse(sync.notePageReady(false, wantsAgent: inspector.wantsAgent, page: page))
        XCTAssertFalse(sync.notePageReady(true, wantsAgent: inspector.wantsAgent, page: page))
        XCTAssertEqual(page.pendingCommands, [onScript, offScript])
    }

    func testAgentInspectionSyncGuardsNonNilSnapshotAndReverseReloadOrder() {
        let onScript = PageCommand.script("agent-open", arg: "on")

        // 1. `notePageReady(true)` skips re-sending when `page.agent.snapshot` is
        // already populated (non-nil).
        do {
            let page = PageModel()
            page.updateAgent(AgentSnapshot(enabled: true))

            var sync = AgentInspectionSync()
            XCTAssertEqual(sync.sync(wantsAgent: true, page: page), "on")
            XCTAssertFalse(sync.notePageReady(false, wantsAgent: true, page: page))
            XCTAssertFalse(sync.notePageReady(true, wantsAgent: true, page: page))
            XCTAssertEqual(page.pendingCommands, [onScript])
        }

        // 2. `noteSnapshotPresence(hasSnapshot: true)` clears `reloadedWhileActive`
        // so a subsequent `notePageReady(true)` does not re-ask.
        do {
            let page = PageModel()
            var sync = AgentInspectionSync()
            XCTAssertEqual(sync.sync(wantsAgent: true, page: page), "on")
            XCTAssertFalse(sync.notePageReady(false, wantsAgent: true, page: page))
            XCTAssertFalse(sync.noteSnapshotPresence(hasSnapshot: true, wantsAgent: true, page: page))
            XCTAssertFalse(sync.notePageReady(true, wantsAgent: true, page: page))
            XCTAssertEqual(page.pendingCommands, [onScript])
        }

        // 3. Reverse `.onChange` delivery order on reload: `noteSnapshotPresence(false)`
        // arrives before `notePageReady(true)` — re-sends `on` once, not twice.
        do {
            let page = PageModel()
            var sync = AgentInspectionSync()
            XCTAssertEqual(sync.sync(wantsAgent: true, page: page), "on")
            XCTAssertFalse(sync.noteSnapshotPresence(hasSnapshot: true, wantsAgent: true, page: page))
            XCTAssertFalse(sync.notePageReady(false, wantsAgent: true, page: page))
            XCTAssertTrue(sync.noteSnapshotPresence(hasSnapshot: false, wantsAgent: true, page: page))
            XCTAssertFalse(sync.notePageReady(true, wantsAgent: true, page: page))
            XCTAssertEqual(page.pendingCommands, [onScript, onScript])
        }
    }

    func testAgentInspectionSyncSwitchTabHandsOffBetweenPages() {
        let onScript = PageCommand.script("agent-open", arg: "on")
        let offScript = PageCommand.script("agent-open", arg: "off")

        let pageA = PageModel()
        let pageB = PageModel()
        var sync = AgentInspectionSync()

        // Start on pageA with Agent open.
        XCTAssertEqual(sync.sync(wantsAgent: true, page: pageA), "on")
        XCTAssertEqual(pageA.pendingCommands, [onScript])

        // Switch to pageB while Agent remains wanted: turns pageA off and pageB on.
        XCTAssertEqual(sync.switchTab(from: pageA, to: pageB, wantsAgent: true), "on")
        XCTAssertEqual(pageA.pendingCommands, [onScript, offScript])
        XCTAssertEqual(pageB.pendingCommands, [onScript])
        XCTAssertTrue(sync.active)

        // Switch to a non-page (e.g. editor) tab: turns pageB off and clears active.
        XCTAssertNil(sync.switchTab(from: pageB, to: nil, wantsAgent: false))
        XCTAssertEqual(pageB.pendingCommands, [onScript, offScript])
        XCTAssertFalse(sync.active)

        // Switch back to pageA while Agent is closed: sends nothing.
        XCTAssertNil(sync.switchTab(from: nil, to: pageA, wantsAgent: false))
        XCTAssertEqual(pageA.pendingCommands, [onScript, offScript])
        XCTAssertFalse(sync.active)
    }

    // MARK: Expanded variable modal (#1105)

    func testExpandModalLayoutActionForMacAndIPad() {
        // Side-by-side Mac or iPad column inspector leaves layout unchanged.
        XCTAssertEqual(InspectorController.expandModalLayoutAction(fills: false), .none)
        XCTAssertEqual(
            InspectorController.expandModalLayoutAction(fills: false, isSheet: false),
            .none
        )
        // Filled Mac or iPad column inspector exits fill so the WebView modal shows.
        XCTAssertEqual(InspectorController.expandModalLayoutAction(fills: true), .exitFill)
        XCTAssertEqual(
            InspectorController.expandModalLayoutAction(fills: true, isSheet: false),
            .exitFill
        )
        // iPad portrait sheet dismisses at both medium and large detents.
        XCTAssertEqual(
            InspectorController.expandModalLayoutAction(fills: false, isSheet: true),
            .dismissSheet
        )
        XCTAssertEqual(
            InspectorController.expandModalLayoutAction(fills: true, isSheet: true),
            .dismissSheet
        )
    }

    func testExpandVariableDispatchesPageCommandAndRunsLayoutCallback() {
        let page = PageModel()
        var callbackCount = 0

        // Empty path is ignored without queuing a command or invoking the layout callback.
        XCTAssertNil(
            InspectorController.expandVariable(path: [], in: page) { callbackCount += 1 }
        )
        XCTAssertEqual(page.pendingCommands, [])
        XCTAssertEqual(callbackCount, 0)

        // Regular, nested, and synthetic eval/pin paths dispatch `expand-variable` JSON paths.
        let paths: [[String]] = [
            ["records"],
            ["bag", "inner"],
            ["\u{0001}eval"],
            ["\u{0001}pin:p1"],
        ]
        var expectedScripts: [String] = []
        for path in paths {
            let expectedArg = PageState.variablePath(path)
            let sent = InspectorController.expandVariable(path: path, in: page) {
                callbackCount += 1
            }
            XCTAssertEqual(sent, expectedArg)
            expectedScripts.append(PageCommand.script("expand-variable", arg: expectedArg))
        }
        XCTAssertEqual(page.pendingCommands, expectedScripts)
        XCTAssertEqual(callbackCount, paths.count)
    }
}
