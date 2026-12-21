#if os(macOS)
import AppKit
import Observation
import WebKit
import XCTest

@MainActor
final class WorkspaceTabStoreTests: XCTestCase {
    private var readyPageState: PageState {
        var state = PageState()
        state.backend = PageState.Backend(label: "Ganymede", detail: "local server")
        return state
    }

    private func makeWindow() -> NSWindow {
        NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 800, height: 600),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
    }

    func testTabZeroIsUnifiedInSessionsAndClosableWhenMultipleTabsExist() {
        let root = URL(fileURLWithPath: "/Users/tester/Notebooks", isDirectory: true)
        let first = root.appendingPathComponent("Alpha.ipynb")
        let second = root.appendingPathComponent("Beta.ipynb")
        let controller = WorkspaceTabController(target: .file(first), root: root)

        XCTAssertEqual(controller.sessions.count, 1)
        XCTAssertEqual(controller.activeIndex, 0)
        XCTAssertFalse(controller.canCloseInPlace)
        XCTAssertFalse(controller.descriptors[0].isPrimary)
        XCTAssertTrue(controller.descriptors[0].isCloseable)

        let tab0ID = controller.sessions[0].id
        let tab1ID = controller.addPageTab(target: .file(second), place: .thisDevice, machineName: nil)

        XCTAssertEqual(controller.sessions.count, 2)
        XCTAssertEqual(controller.selectedID, tab1ID)
        XCTAssertEqual(controller.activeIndex, 1)
        XCTAssertTrue(controller.canCloseInPlace)

        // Tab 0 can be closed directly whenever another tab remains open.
        controller.closeTab(tab0ID)
        XCTAssertEqual(controller.sessions.count, 1)
        XCTAssertEqual(controller.sessions[0].id, tab1ID)
        XCTAssertEqual(controller.selectedID, tab1ID)
        XCTAssertFalse(controller.canCloseInPlace)
    }

    func testLastTabCloseDelegatesToWindowPerformClose() {
        final class CloseSpyWindow: NSWindow {
            var performCloseCount = 0
            override func performClose(_ sender: Any?) {
                performCloseCount += 1
            }
        }

        let root = URL(fileURLWithPath: "/Users/tester/Notebooks", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        let window = CloseSpyWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        let tab0ID = controller.sessions[0].id

        XCTAssertFalse(controller.removeSession(tab0ID))
        XCTAssertEqual(controller.sessions.count, 1)

        controller.closeTab(tab0ID, in: window)
        XCTAssertEqual(window.performCloseCount, 1)
        XCTAssertEqual(controller.sessions.count, 1)
    }

    func testSelectionNavigationReorderingAndCrossWindowTransfer() {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let notebookA = root.appendingPathComponent("A.ipynb")
        let notebookB = root.appendingPathComponent("B.ipynb")

        let source = WorkspaceTabController(target: .file(notebookA), root: root)
        let idA = source.sessions[0].id
        let idTerm = source.addTerminalTab(target: .local(folder: root), sidebarRoot: root)
        // Document tabs added later still insert ahead of trailing environment tabs.
        let idB = source.addPageTab(target: .file(notebookB), place: .thisDevice, machineName: nil)

        XCTAssertEqual(source.sessions.map { $0.id }, [idA, idB, idTerm])
        XCTAssertEqual(source.selectedID, idB)

        source.selectNext()
        XCTAssertEqual(source.selectedID, idTerm)
        source.selectNext()
        XCTAssertEqual(source.selectedID, idA)
        source.selectPrevious()
        XCTAssertEqual(source.selectedID, idTerm)
        source.select(at: 1)
        XCTAssertEqual(source.selectedID, idB)
        source.select(at: 99)
        XCTAssertEqual(source.selectedID, idB, "out-of-bounds index leaves selection unchanged")

        source.moveSession(id: idA, toIndex: 1)
        XCTAssertEqual(source.sessions.map { $0.id }, [idB, idA, idTerm])

        // Detach/adopt handoff preserves session identity and updates document attachment.
        let sourceWindow = makeWindow()
        let destWindow = makeWindow()
        source.attach(to: sourceWindow)

        let destination = WorkspaceTabController(target: .folder(root), root: root)
        destination.attach(to: destWindow)

        let detached = source.detachSession(idA)
        XCTAssertNotNil(detached)
        XCTAssertNil(detached?.pageTab?.document.window)
        XCTAssertEqual(source.sessions.map { $0.id }, [idB, idTerm])

        if let detached {
            destination.adoptSession(detached, at: 0)
        }
        XCTAssertEqual(destination.sessions.first?.id, idA)
        XCTAssertEqual(destination.selectedID, idA)
        XCTAssertTrue(detached?.pageTab?.document.window === destWindow)
        XCTAssertTrue(detached?.pageTab?.document.isActiveInWindow == true)

        source.detachAll(from: sourceWindow)
        destination.detachAll(from: destWindow)
    }

    func testTerminalAndEditorTabsShareStoreAndReuseEditorRequests() {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)

        let termID = controller.addTerminalTab(target: .local(folder: root), sidebarRoot: root)
        XCTAssertNotNil(controller.activeTerminal?.handoffID)
        XCTAssertFalse(controller.activeTerminal?.canMoveToPanel ?? true)

        controller.updateTerminalAvailability(id: termID, connected: true, ended: false)
        XCTAssertTrue(controller.activeTerminal?.canMoveToPanel ?? false)
        controller.updateTerminalTitle(id: termID, title: "  python3 -m http.server \n")
        XCTAssertEqual(controller.activeTerminal?.title, "python3 -m http.server")
        XCTAssertEqual(controller.sessions.first(where: { $0.id == termID })?.descriptor.title, "python3 -m http.server")

        let reqLocal = EditorRequest(path: "/Users/tester/Project/notes.md", machine: nil)
        let reqRemote = EditorRequest(path: "/Users/tester/Project/notes.md", machine: "mac-studio")
        let editorID1 = controller.addEditorTab(request: reqLocal, machineName: nil, sidebarRoot: root)
        let editorID2 = controller.addEditorTab(request: reqLocal, machineName: nil, sidebarRoot: root)
        let editorRemoteID = controller.addEditorTab(request: reqRemote, machineName: "Mac Studio", sidebarRoot: root)

        XCTAssertEqual(editorID1, editorID2, "duplicate EditorRequest selects existing editor tab")
        XCTAssertNotEqual(editorID1, editorRemoteID)
        XCTAssertEqual(controller.activeEditor?.windowTitle(machineName: "Mac Studio"), "notes.md · Mac Studio")
    }

    func testSingleCloseGuardAndBackgroundDocumentsDoNotClobberWindowChrome() {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let notebookURL = root.appendingPathComponent("Analysis.ipynb")
        let editorPath = "/Users/tester/Project/helpers.py"
        let editorURL = URL(fileURLWithPath: editorPath)

        let controller = WorkspaceTabController(target: .file(notebookURL), root: root)
        let window = makeWindow()
        controller.attach(to: window)

        guard let closeGuard = window.delegate as? WorkspaceWindowCloseGuard else {
            return XCTFail("Expected window delegate to be WorkspaceWindowCloseGuard")
        }
        XCTAssertTrue(closeGuard.windowShouldClose(window), "clean window closes immediately")

        let pageTabID = controller.sessions[0].id
        guard let pageTab = controller.activePage else {
            return XCTFail("Expected Tab 0 to be PageTabState")
        }
        pageTab.document.update(DocumentMessage(file: notebookURL, dirty: true), in: .thisDevice)
        XCTAssertTrue(pageTab.document.window === window)
        XCTAssertTrue(window.delegate === closeGuard, "document attach must not replace window close guard")
        XCTAssertTrue(window.isDocumentEdited)
        XCTAssertEqual(window.representedURL?.standardizedFileURL.path, notebookURL.standardizedFileURL.path)

        let editorTabID = controller.addEditorTab(
            request: EditorRequest(path: editorPath, machine: nil),
            machineName: nil,
            sidebarRoot: root
        )
        guard let editorTab = controller.activeEditor else {
            return XCTFail("Expected active tab to be EditorTabState")
        }
        XCTAssertFalse(pageTab.document.isActiveInWindow)
        XCTAssertTrue(editorTab.document.isActiveInWindow)
        XCTAssertFalse(window.isDocumentEdited, "clean editor tab must reset edited indicator")
        XCTAssertEqual(window.representedURL?.standardizedFileURL.path, editorURL.standardizedFileURL.path)

        // Updating a background page tab keeps dirty state without overwriting active window chrome.
        pageTab.document.update(DocumentMessage(file: notebookURL, dirty: false), in: .thisDevice)
        pageTab.document.update(DocumentMessage(file: notebookURL, dirty: true), in: .thisDevice)
        XCTAssertTrue(editorTab.document.isActiveInWindow)
        XCTAssertFalse(window.isDocumentEdited)
        XCTAssertEqual(window.representedURL?.standardizedFileURL.path, editorURL.standardizedFileURL.path)

        // Switching to a terminal clears document chrome cleanly.
        let termID = controller.addTerminalTab(target: .local(folder: root), sidebarRoot: root)
        XCTAssertFalse(editorTab.document.isActiveInWindow)
        XCTAssertFalse(window.isDocumentEdited)
        XCTAssertNil(window.representedURL)

        // Aggregated unsaved tracking spans all .page and .editor tabs in the window,
        // and PageDocument.openUnsaved includes background dirty page tabs (#938).
        window.isReleasedWhenClosed = false
        window.orderFront(nil)
        defer { window.close() }
        XCTAssertTrue(PageDocument.openUnsaved.contains(where: { $0 === pageTab.document }))
        editorTab.document.edited("print('unsaved')\n")
        XCTAssertEqual(controller.unsavedDocuments.count, 2)
        XCTAssertTrue(controller.hasUnsavedChanges)

        var promptedCount = 0
        controller.onWindowClosePrompt = { (_: NSWindow, unsaved: [WorkspaceTabController.UnsavedDocument]) in
            promptedCount = unsaved.count
        }
        XCTAssertFalse(closeGuard.windowShouldClose(window))
        XCTAssertEqual(promptedCount, 2)

        // Closing a dirty individual tab triggers the tab prompt hook before removal.
        var tabPrompted = false
        controller.onTabClosePrompt = { (_: NSWindow, _: WorkspaceTabController.UnsavedDocument, proceed: @MainActor @escaping () -> Void) in
            tabPrompted = true
            proceed()
        }
        controller.closeTab(editorTabID, in: window)
        XCTAssertTrue(tabPrompted)
        XCTAssertNil(editorTab.document.window, "closed tab document detaches from window")
        XCTAssertFalse(controller.sessions.contains(where: { $0.id == editorTabID }))

        controller.select(pageTabID)
        XCTAssertTrue(window.isDocumentEdited)
        XCTAssertEqual(window.representedURL?.standardizedFileURL.path, notebookURL.standardizedFileURL.path)

        controller.select(termID)
        controller.detachAll(from: window)
        XCTAssertNil(pageTab.document.window)
    }

    func testWindowRegistryActiveResponderAndFindFieldGuard() {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        let window = makeWindow()
        WorkspaceTabs.registerController(controller, for: window)
        defer { WorkspaceTabs.unregisterController(controller, for: window) }

        let webView0 = WKWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        let webView1 = WKWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        let sentinel = WKWebView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))

        controller.activePage?.page.webView = webView0
        XCTAssertTrue(WorkspaceTabs.activeWebView(for: window) === webView0)
        XCTAssertTrue(WorkspaceTabs.pageResponder(for: window, fallback: { sentinel }) === webView0)

        let tab1ID = controller.addPageTab(
            target: .file(root.appendingPathComponent("Two.ipynb")),
            place: .thisDevice,
            machineName: nil
        )
        controller.activePage?.page.webView = webView1
        XCTAssertTrue(WorkspaceTabs.activeWebView(for: window) === webView1)
        XCTAssertTrue(WorkspaceTabs.pageResponder(for: window, fallback: { sentinel }) === webView1)

        // Switching to terminal clears page responder so hidden ZStack web views never steal focus.
        _ = controller.addTerminalTab(target: .local(folder: root), sidebarRoot: root)
        XCTAssertNil(WorkspaceTabs.activeWebView(for: window))
        XCTAssertNil(WorkspaceTabs.pageResponder(for: window, fallback: { sentinel }))

        controller.select(tab1ID)
        WorkspaceTabs.unregisterController(controller, for: window)
        XCTAssertTrue(WorkspaceTabs.pageResponder(for: window, fallback: { sentinel }) === sentinel)

        // FindField responder check isolates FindNSTextField from other controls.
        let findField = FindNSTextField(frame: NSRect(x: 0, y: 0, width: 180, height: 22))
        let otherField = NSTextField(frame: NSRect(x: 0, y: 30, width: 180, height: 22))
        window.contentView?.addSubview(findField)
        window.contentView?.addSubview(otherField)

        XCTAssertTrue(window.makeFirstResponder(findField))
        XCTAssertTrue(WorkspaceTabs.isFindFieldResponder(in: window))
        XCTAssertTrue(window.makeFirstResponder(otherField))
        XCTAssertFalse(WorkspaceTabs.isFindFieldResponder(in: window))
    }

    func testVariablesInspectionAndKernelRefreshAcrossPageTabs() {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(
            target: .file(root.appendingPathComponent("One.ipynb")),
            root: root
        )
        guard let tab0 = controller.activePage else {
            return XCTFail("Expected initial PageTabState")
        }
        tab0.page.update(readyPageState)

        let tab1ID = controller.addPageTab(
            target: .file(root.appendingPathComponent("Two.ipynb")),
            place: .thisDevice,
            machineName: nil
        )
        guard let tab1 = controller.activePage else {
            return XCTFail("Expected second PageTabState")
        }
        tab1.page.update(readyPageState)

        // Activate variables inspector on Tab 1 first.
        controller.syncVariablesInspection(wantsVariables: true)
        XCTAssertTrue(controller.inspectedVariablesPage === tab1.page)
        XCTAssertEqual(tab1.page.pendingCount, 1)
        XCTAssertEqual(tab0.page.pendingCount, 0)

        // Switching to Tab 0 sends "off" to Tab 1 and "on" to Tab 0.
        controller.select(controller.sessions[0].id)
        controller.syncVariablesInspection(wantsVariables: true)
        XCTAssertTrue(controller.inspectedVariablesPage === tab0.page)
        XCTAssertEqual(tab1.page.pendingCount, 2)
        XCTAssertEqual(tab0.page.pendingCount, 1)

        // Switching to a terminal turns variables inspection off without sending to terminal.
        _ = controller.addTerminalTab(target: .local(folder: root), sidebarRoot: root)
        controller.syncVariablesInspection(wantsVariables: true)
        XCTAssertNil(controller.inspectedVariablesPage)
        XCTAssertEqual(tab0.page.pendingCount, 2)

        // Kernel refresh dispatches across all ready .page tabs.
        controller.select(tab1ID)
        controller.refreshKernels()
        XCTAssertEqual(tab0.page.pendingCount, 3)
        XCTAssertEqual(tab1.page.pendingCount, 3)

        // Built-in agent inspection tracks the active page tab the same way (#123).
        let agentOn = PageCommand.script("agent-open", arg: "on")
        let agentOff = PageCommand.script("agent-open", arg: "off")

        controller.syncAgentInspection(wantsAgent: true)
        XCTAssertTrue(controller.inspectedAgentPage === tab1.page)
        XCTAssertEqual(tab1.page.pendingCommands.last, agentOn)

        controller.select(controller.sessions[0].id)
        controller.syncAgentInspection(wantsAgent: true)
        XCTAssertTrue(controller.inspectedAgentPage === tab0.page)
        XCTAssertEqual(tab1.page.pendingCommands.last, agentOff)
        XCTAssertEqual(tab0.page.pendingCommands.last, agentOn)

        // Reload re-sync sends `agent-open on` when snapshot is nil...
        let countBeforeReload = tab0.page.pendingCount
        controller.ensureAgentInspectionOnReload(wantsAgent: true)
        XCTAssertEqual(tab0.page.pendingCount, countBeforeReload + 1)
        XCTAssertEqual(tab0.page.pendingCommands.last, agentOn)

        // ...and skips when the page already holds a live snapshot.
        tab0.page.updateAgent(AgentSnapshot(enabled: true, status: "idle", modelLabel: "Anthropic · claude-sonnet-5-5"))
        let countWithSnapshot = tab0.page.pendingCount
        controller.ensureAgentInspectionOnReload(wantsAgent: true)
        XCTAssertEqual(tab0.page.pendingCount, countWithSnapshot)

        // Detaching the inspected page tab clears `inspectedAgentPage`.
        let detachedTab0 = controller.detachSession(controller.sessions[0].id)
        XCTAssertNotNil(detachedTab0)
        XCTAssertNil(controller.inspectedAgentPage)

        // Re-syncing against the remaining active tab (tab1) works cleanly and turns off.
        controller.syncAgentInspection(wantsAgent: true)
        XCTAssertTrue(controller.inspectedAgentPage === tab1.page)
        XCTAssertEqual(tab1.page.pendingCommands.last, agentOn)

        controller.syncAgentInspection(wantsAgent: false)
        XCTAssertNil(controller.inspectedAgentPage)
        XCTAssertEqual(tab1.page.pendingCommands.last, agentOff)
    }

    func testVariablesInspectionStopsWhileInspectorIsFoldedAndResumesOnRestore() {
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
        let controller = WorkspaceTabController(
            target: .file(root.appendingPathComponent("One.ipynb")),
            root: root
        )
        guard let tab = controller.activePage else {
            return XCTFail("Expected initial PageTabState")
        }
        var state = PageState()
        state.path = "One.ipynb"
        state.backend = .init(label: "Ganymede", detail: "local")
        tab.page.update(state)

        let inspector = InspectorController()
        var layout = WindowLayout()
        inspector.show(.variables)

        // Visible inspector on Variables starts polling.
        controller.syncVariablesInspection(wantsVariables: inspector.wantsVariables(showsNotebook: true, in: layout))
        XCTAssertTrue(controller.inspectedVariablesPage === tab.page)
        XCTAssertEqual(tab.page.pendingCount, 1)

        // Filling the window with the notebook folds the inspector -> sends "off".
        layout.toggle(.notebook)
        controller.syncVariablesInspection(wantsVariables: inspector.wantsVariables(showsNotebook: true, in: layout))
        XCTAssertNil(controller.inspectedVariablesPage)
        XCTAssertEqual(tab.page.pendingCount, 2)

        // Filling with the panel still keeps inspector folded -> no extra command.
        layout.toggle(.panel)
        controller.syncVariablesInspection(wantsVariables: inspector.wantsVariables(showsNotebook: true, in: layout))
        XCTAssertNil(controller.inspectedVariablesPage)
        XCTAssertEqual(tab.page.pendingCount, 2)

        // Restoring the layout brings the inspector back -> sends "on".
        layout.restore()
        controller.syncVariablesInspection(wantsVariables: inspector.wantsVariables(showsNotebook: true, in: layout))
        XCTAssertTrue(controller.inspectedVariablesPage === tab.page)
        XCTAssertEqual(tab.page.pendingCount, 3)
    }

    func testAgentInspectionStopsWhileInspectorIsFoldedAndResumesOnRestore() {
        let root = URL(fileURLWithPath: "/tmp", isDirectory: true)
        let controller = WorkspaceTabController(
            target: .file(root.appendingPathComponent("One.ipynb")),
            root: root
        )
        guard let tab = controller.activePage else {
            return XCTFail("Expected initial PageTabState")
        }
        var state = PageState()
        state.path = "One.ipynb"
        state.backend = .init(label: "Ganymede", detail: "local")
        tab.page.update(state)

        let inspector = InspectorController()
        var layout = WindowLayout()
        inspector.show(.agent)

        // Visible inspector on Agent starts posting snapshots.
        controller.syncAgentInspection(wantsAgent: inspector.wantsAgent(showsNotebook: true, in: layout))
        XCTAssertTrue(controller.inspectedAgentPage === tab.page)
        XCTAssertEqual(tab.page.pendingCount, 1)

        // Filling the window with the notebook folds the inspector -> sends "off".
        layout.toggle(.notebook)
        controller.syncAgentInspection(wantsAgent: inspector.wantsAgent(showsNotebook: true, in: layout))
        XCTAssertNil(controller.inspectedAgentPage)
        XCTAssertEqual(tab.page.pendingCount, 2)

        // Filling with the panel still keeps inspector folded -> no extra command.
        layout.toggle(.panel)
        controller.syncAgentInspection(wantsAgent: inspector.wantsAgent(showsNotebook: true, in: layout))
        XCTAssertNil(controller.inspectedAgentPage)
        XCTAssertEqual(tab.page.pendingCount, 2)

        // Restoring the layout brings the inspector back -> sends "on".
        layout.restore()
        controller.syncAgentInspection(wantsAgent: inspector.wantsAgent(showsNotebook: true, in: layout))
        XCTAssertTrue(controller.inspectedAgentPage === tab.page)
        XCTAssertEqual(tab.page.pendingCount, 3)
    }

    func testCustomStripFocusesExistingInWindowTabAndFallsBackWhenNoPageActive() throws {
        let fm = FileManager.default
        let base = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let realDir = base.appendingPathComponent("real", isDirectory: true)
        let linkDir = base.appendingPathComponent("link", isDirectory: true)
        try fm.createDirectory(at: realDir, withIntermediateDirectories: true)
        try fm.createSymbolicLink(at: linkDir, withDestinationURL: realDir)
        defer { try? fm.removeItem(at: base) }

        let alpha = realDir.appendingPathComponent("Alpha.ipynb")
        let alphaViaLink = linkDir.appendingPathComponent("Alpha.ipynb")
        let beta = realDir.appendingPathComponent("Beta.ipynb")
        let gamma = realDir.appendingPathComponent("Gamma.ipynb")
        try Data("{}".utf8).write(to: alpha)
        try Data("{}".utf8).write(to: beta)

        let controller = WorkspaceTabController(target: .file(alpha), root: realDir)
        let alphaID = controller.sessions[0].id
        let betaID = controller.addPageTab(target: .file(beta), place: .thisDevice, machineName: nil)
        let termID = controller.addTerminalTab(target: .local(folder: realDir), sidebarRoot: realDir)

        let window = makeWindow()
        WorkspaceTabs.registerController(controller, for: window)
        defer { WorkspaceTabs.unregisterController(controller, for: window) }

        var openedFallbackPaths: [String] = []
        var openedWindowTargets: [WindowTarget] = []

        // While a terminal tab is active, opening an already-open notebook (even via symlink)
        // focuses its existing in-window tab instead of triggering fallback.
        WorkspaceTabs.openOrFocus(
            .file(alphaViaLink),
            serverPath: "tmp/Alpha.ipynb",
            in: nil,
            fallback: { openedFallbackPaths.append($0) }
        )
        XCTAssertEqual(controller.selectedID, alphaID)
        XCTAssertTrue(openedFallbackPaths.isEmpty)

        // Switching back to terminal and opening an unopened notebook routes to fallback.
        controller.select(termID)
        WorkspaceTabs.openOrFocus(
            .file(gamma),
            serverPath: "tmp/Gamma.ipynb",
            in: nil,
            fallback: { openedFallbackPaths.append($0) }
        )
        XCTAssertEqual(openedFallbackPaths, ["tmp/Gamma.ipynb"])
        XCTAssertEqual(controller.selectedID, termID)

        // openOrFocusTab focuses existing tab across controllers and never opens a duplicate window.
        WorkspaceTabs.openOrFocusTab(.file(beta)) { openedWindowTargets.append($0) }
        XCTAssertEqual(controller.selectedID, betaID)
        XCTAssertTrue(openedWindowTargets.isEmpty)
    }

    func testWindowAttachmentAndChromeSyncAreIdempotent() {
        final class ChromeWriteSpyWindow: NSWindow {
            var delegateWrites = 0
            var editedWrites = 0
            var representedURLWrites = 0

            override var delegate: (any NSWindowDelegate)? {
                get { super.delegate }
                set {
                    delegateWrites += 1
                    super.delegate = newValue
                }
            }

            override var isDocumentEdited: Bool {
                get { super.isDocumentEdited }
                set {
                    editedWrites += 1
                    super.isDocumentEdited = newValue
                }
            }

            override var representedURL: URL? {
                get { super.representedURL }
                set {
                    representedURLWrites += 1
                    super.representedURL = newValue
                }
            }
        }

        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let notebookURL = root.appendingPathComponent("Loop.ipynb")
        let editorPath = "/Users/tester/Project/notes.txt"

        let controller = WorkspaceTabController(target: .file(notebookURL), root: root)
        let spy = ChromeWriteSpyWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        spy.isReleasedWhenClosed = false
        guard let pageTab = controller.activePage else {
            return XCTFail("Expected initial PageTabState")
        }
        pageTab.document.update(DocumentMessage(file: notebookURL, dirty: true), in: .thisDevice)

        // Initial attach writes delegate, edited flag, and representedURL once each.
        controller.attach(to: spy)
        XCTAssertEqual(spy.delegateWrites, 1)
        XCTAssertEqual(spy.editedWrites, 1)
        XCTAssertEqual(spy.representedURLWrites, 1)

        // Repeated attach and syncWindowChrome calls (simulating WindowReader.updateNSView passes)
        // must not touch AppKit window properties when nothing changed.
        for _ in 0..<5 {
            controller.attach(to: spy)
            controller.syncWindowChrome(spy)
            WorkspaceTabs.registerController(controller, for: spy)
        }
        pageTab.document.isActiveInWindow = true
        pageTab.document.attach(to: spy, installCloseGuard: false)
        XCTAssertEqual(spy.delegateWrites, 1)
        XCTAssertEqual(spy.editedWrites, 1)
        XCTAssertEqual(spy.representedURLWrites, 1)

        // Switching to a clean editor tab updates edited + representedURL once, then stays silent.
        _ = controller.addEditorTab(
            request: EditorRequest(path: editorPath, machine: nil),
            machineName: nil,
            sidebarRoot: root
        )
        guard let editorTab = controller.activeEditor else {
            return XCTFail("Expected active EditorTabState")
        }
        let editsAfterEditorSwitch = spy.editedWrites
        let urlsAfterEditorSwitch = spy.representedURLWrites
        for _ in 0..<5 {
            controller.attach(to: spy)
            controller.syncWindowChrome(spy)
        }
        editorTab.document.isActiveInWindow = true
        editorTab.document.attach(to: spy, installCloseGuard: false)
        XCTAssertEqual(spy.editedWrites, editsAfterEditorSwitch)
        XCTAssertEqual(spy.representedURLWrites, urlsAfterEditorSwitch)

        // Switching to a terminal clears chrome once, then repeated syncs perform zero writes.
        _ = controller.addTerminalTab(target: .local(folder: root), sidebarRoot: root)
        let editsAfterTermSwitch = spy.editedWrites
        let urlsAfterTermSwitch = spy.representedURLWrites
        for _ in 0..<5 {
            controller.attach(to: spy)
            controller.syncWindowChrome(spy)
        }
        XCTAssertEqual(spy.editedWrites, editsAfterTermSwitch)
        XCTAssertEqual(spy.representedURLWrites, urlsAfterTermSwitch)

        WorkspaceTabs.unregisterController(controller, for: spy)
        controller.detachAll(from: spy)
    }

    func testClosingActiveTabReturnsToMostRecentlyActiveTab() {
        let root = URL(fileURLWithPath: "/Users/tester/Notebooks", isDirectory: true)
        let u1 = root.appendingPathComponent("Untitled.ipynb")
        let u2 = root.appendingPathComponent("Untitled2.ipynb")
        let u3 = root.appendingPathComponent("Untitled3.ipynb")

        // Repeated Cmd-N tabs followed by Cmd-W step back through previous tabs.
        let controller = WorkspaceTabController(target: .file(u1), root: root)
        let id1 = controller.sessions[0].id
        let id2 = controller.addPageTab(target: .file(u2), place: .thisDevice, machineName: nil)
        let id3 = controller.addPageTab(target: .file(u3), place: .thisDevice, machineName: nil)
        XCTAssertEqual(controller.selectedID, id3)

        controller.closeTab(id3)
        XCTAssertEqual(controller.selectedID, id2, "closing Untitled3 returns to Untitled2")

        controller.closeTab(id2)
        XCTAssertEqual(controller.selectedID, id1, "closing Untitled2 returns to Untitled")

        // When a terminal sits to the right of document tabs, closing a new
        // document tab returns to the previous notebook rather than jumping
        // right into the terminal tab.
        let termID = controller.addTerminalTab(target: .local(folder: root), sidebarRoot: root)
        controller.select(id1)
        let id2Again = controller.addPageTab(target: .file(u2), place: .thisDevice, machineName: nil)
        XCTAssertEqual(controller.sessions.map(\.id), [id1, id2Again, termID])
        XCTAssertEqual(controller.selectedID, id2Again)

        controller.closeTab(id2Again)
        XCTAssertEqual(controller.selectedID, id1, "returns to prior notebook, not adjacent terminal")

        // Returning to a non-adjacent tab after opening a new tab from it.
        let id3Again = controller.addPageTab(target: .file(u3), place: .thisDevice, machineName: nil)
        controller.select(termID)
        let id4 = controller.addPageTab(
            target: .file(root.appendingPathComponent("Untitled4.ipynb")),
            place: .thisDevice,
            machineName: nil
        )
        controller.closeTab(id4)
        XCTAssertEqual(controller.selectedID, termID, "returns to the tab active before opening the new tab")

        // Closing a background tab drops it from history without shifting focus.
        controller.closeTab(id3Again)
        XCTAssertEqual(controller.selectedID, termID)

        // Revisiting tabs deduplicates history so closing steps back in MRU order:
        // A -> B -> C -> A -> B -> close B -> A -> close A -> C.
        let a = root.appendingPathComponent("A.ipynb")
        let b = root.appendingPathComponent("B.ipynb")
        let c = root.appendingPathComponent("C.ipynb")
        let mru = WorkspaceTabController(target: .file(a), root: root)
        let idA = mru.sessions[0].id
        let idB = mru.addPageTab(target: .file(b), place: .thisDevice, machineName: nil)
        let idC = mru.addPageTab(target: .file(c), place: .thisDevice, machineName: nil)
        mru.select(idA)
        mru.select(idB)

        mru.closeTab(idB)
        XCTAssertEqual(mru.selectedID, idA, "closing B returns to most recently active A")
        mru.closeTab(idA)
        XCTAssertEqual(mru.selectedID, idC, "closing A steps back to C without duplicate B")
    }

    func testClosingActiveTabFallsBackToAdjacentWhenHistoryIsEmpty() {
        let root = URL(fileURLWithPath: "/Users/tester/Notebooks", isDirectory: true)
        let a = root.appendingPathComponent("A.ipynb")
        let b = root.appendingPathComponent("B.ipynb")
        let c = root.appendingPathComponent("C.ipynb")

        let controller = WorkspaceTabController(target: .file(a), root: root)
        let restored = RestorableTabSet(
            tabs: [
                .page(target: .file(a), sidebarRoot: root.path),
                .page(target: .file(b), sidebarRoot: root.path),
                .page(target: .file(c), sidebarRoot: root.path),
            ],
            selectedIndex: 1
        )
        controller.restore(
            from: restored,
            placeResolver: { $0.place },
            machineNameResolver: { _ in nil },
            thisMacRootResolver: { _ in nil },
            fallbackRoot: root
        )
        let idA = controller.sessions[0].id
        let idB = controller.sessions[1].id
        let idC = controller.sessions[2].id
        XCTAssertEqual(controller.selectedID, idB)

        controller.closeTab(idB)
        XCTAssertEqual(controller.selectedID, idC, "empty history falls back to right neighbor")
        controller.closeTab(idC)
        XCTAssertEqual(controller.selectedID, idA, "closing last tab in strip falls back to left neighbor")
    }

    /// The API reference is one tab per window: Help and the sidebar's
    /// Reference tab both open it, and picking another entry retargets the
    /// same tab rather than stacking a second one (#1160).
    func testReferenceTabReusesOneTabAndKeepsItsLastEntry() {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)

        let id = controller.openReference(page: "api/threads", anchor: "running", sidebarRoot: root)
        XCTAssertEqual(controller.selectedID, id)
        XCTAssertEqual(controller.activeSession?.descriptor.kind, .reference)
        XCTAssertEqual(controller.activeReference?.page, "api/threads")
        XCTAssertEqual(controller.activeReference?.anchor, "running")
        XCTAssertEqual(controller.activeReference?.sidebarRoot, root)

        let again = controller.openReference(page: "api/agents", anchor: nil, sidebarRoot: root)
        XCTAssertEqual(again, id)
        XCTAssertEqual(controller.sessions.filter { $0.descriptor.kind == .reference }.count, 1)
        XCTAssertEqual(controller.activeReference?.page, "api/agents")
        XCTAssertNil(controller.activeReference?.anchor, "a page without an anchor clears the old one")

        // Opening with no page keeps the tab's page, which is what the Help
        // menu does: the tab goes on showing the page it has.
        _ = controller.openReference(page: nil, anchor: nil, sidebarRoot: root)
        XCTAssertEqual(controller.activeReference?.page, "api/agents")
    }

    /// A pick names a page and anchor the tab may already show, and the page
    /// navigates itself with `pushState` and scrolling — so every pick bumps
    /// the tab's request token and the web view acts on it (#1160).
    func testPickingTheEntryTheTabAlreadyShowsBumpsItsRequestToken() throws {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        _ = controller.openReference(page: "api/tabs", anchor: "openReference", sidebarRoot: root)
        let first = try XCTUnwrap(controller.activeReference?.requestToken)

        _ = controller.openReference(page: "api/tabs", anchor: "openReference")
        XCTAssertEqual(controller.activeReference?.requestToken, first + 1, "the same page and anchor still asks to navigate")
        _ = controller.openReference(page: "api/tabs", anchor: "openReference")
        XCTAssertEqual(controller.activeReference?.requestToken, first + 2)
    }

    /// A reference tab keeps the sidebar root it was opened with, and restore
    /// derives its place from that saved key: a machine's root restores as
    /// that machine's, not this device's (#1160).
    func testRestoringAReferenceTabKeepsAMachineRootAndItsPlace() throws {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let machineID = "3F2B8C1E-AAAA-4BBB-8CCC-0123456789AB"
        let machineRoot = try XCTUnwrap(FolderEntry.machineURL(machineID, path: "Notebooks"))
        let resolve: (WindowTarget) -> Place = { target in
            if target.place.machineID == machineID { return .machine(machineID) }
            return target.place
        }

        let controller = WorkspaceTabController(target: .folder(root), root: root)
        controller.restore(
            from: RestorableTabSet(
                tabs: [.reference(
                    page: "api/tabs",
                    anchor: "openReference",
                    sidebarRoot: FolderEntry.storageKey(machineRoot)
                )],
                selectedIndex: 0
            ),
            placeResolver: resolve,
            machineNameResolver: { _ in nil },
            thisMacRootResolver: { _ in nil },
            fallbackRoot: root
        )

        XCTAssertEqual(controller.activeReference?.sidebarRoot, machineRoot)
        XCTAssertEqual(controller.activePlace(using: resolve), .machine(machineID))
    }

    /// A whole save round trip through a controller (#1160): what a controller
    /// opened, encoded for `@SceneStorage` and decoded again, restores into a
    /// new controller with the same page, anchor and selection.
    func testReferenceTabSurvivesASaveAndRestoreThroughAController() throws {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        _ = controller.openReference(page: "api/tabs", anchor: "openReference", sidebarRoot: root)
        let saved = controller.restorableTabSet.encoded()
        XCTAssertFalse(saved.isEmpty)

        let decoded = try XCTUnwrap(RestorableTabSet(saved: saved))
        XCTAssertEqual(decoded.tabs.count, 2)
        XCTAssertEqual(decoded.selectedIndex, 1)

        let restored = WorkspaceTabController(target: .folder(root), root: root)
        restored.restore(
            from: decoded,
            placeResolver: { $0.place },
            machineNameResolver: { _ in nil },
            thisMacRootResolver: { _ in nil },
            fallbackRoot: root
        )
        XCTAssertEqual(restored.sessions.count, 2)
        XCTAssertEqual(restored.activeSession?.descriptor.kind, .reference)
        XCTAssertEqual(restored.activeReference?.page, "api/tabs")
        XCTAssertEqual(restored.activeReference?.anchor, "openReference")
        XCTAssertEqual(restored.activeReference?.sidebarRoot, root)
    }

    /// Browsing inside the reference records where the tab is without a new
    /// request (#1180): the token stays, so the view doesn't navigate, and a
    /// later pick of the page it now shows still does.
    func testRecordingTheReferenceLocationKeepsTheRequestToken() throws {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        _ = controller.openReference(page: "api/tabs", anchor: "openReference", sidebarRoot: root)
        let tab = try XCTUnwrap(controller.activeReference)
        let token = tab.requestToken

        tab.recordLocation(page: "api/threads", anchor: "running")
        XCTAssertEqual(tab.page, "api/threads")
        XCTAssertEqual(tab.anchor, "running")
        XCTAssertEqual(tab.requestToken, token, "browsing is not a request to navigate")

        tab.recordLocation(page: nil, anchor: nil)
        XCTAssertNil(tab.page)
        XCTAssertNil(tab.anchor)
        XCTAssertEqual(tab.requestToken, token)

        tab.recordLocation(page: "api/threads", anchor: "running")
        _ = controller.openReference(page: "api/threads", anchor: "running", sidebarRoot: root)
        XCTAssertNotEqual(tab.requestToken, token, "picking the page it shows still navigates")
    }

    /// A new page or anchor that the page reports is an observed change
    /// (#1280). Recording the location the tab already has isn't tested:
    /// Swift 6.2's `@Observable` setter skips an equal write by itself, so
    /// such a test passes with or without `recordLocation`'s guards.
    func testRecordingANewReferenceLocationIsAChange() throws {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        _ = controller.openReference(page: "api/tabs", anchor: "openReference", sidebarRoot: root)
        let tab = try XCTUnwrap(controller.activeReference)

        let page = ObservedChange()
        withObservationTracking { _ = tab.page } onChange: { page.fired = true }
        tab.recordLocation(page: "api/threads", anchor: "openReference")
        XCTAssertTrue(page.fired)

        let anchor = ObservedChange()
        withObservationTracking { _ = tab.anchor } onChange: { anchor.fired = true }
        tab.recordLocation(page: "api/threads", anchor: "running")
        XCTAssertTrue(anchor.fired)
    }

    /// Quit and relaunch restore where the tab was browsed to, not the last
    /// sidebar pick (#1180).
    func testReferenceTabSavesTheBrowsedLocationNotTheLastPick() throws {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        _ = controller.openReference(page: "api/tabs", anchor: "openReference", sidebarRoot: root)
        controller.activeReference?.recordLocation(page: "api/threads", anchor: "running")

        let decoded = try XCTUnwrap(RestorableTabSet(saved: controller.restorableTabSet.encoded()))
        let restored = WorkspaceTabController(target: .folder(root), root: root)
        restored.restore(
            from: decoded,
            placeResolver: { $0.place },
            machineNameResolver: { _ in nil },
            thisMacRootResolver: { _ in nil },
            fallbackRoot: root
        )
        XCTAssertEqual(restored.activeReference?.page, "api/threads")
        XCTAssertEqual(restored.activeReference?.anchor, "running")
    }

    func testReferenceTabRoundTripsThroughTheRestorableTabSet() {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let reference = RestorableTabSet.SavedTab.reference(
            page: "api/tabs", anchor: "openReference", sidebarRoot: root.path)

        let controller = WorkspaceTabController(target: .folder(root), root: root)
        controller.restore(
            from: RestorableTabSet(tabs: [reference], selectedIndex: 0),
            placeResolver: { $0.place },
            machineNameResolver: { _ in nil },
            thisMacRootResolver: { _ in nil },
            fallbackRoot: root
        )

        XCTAssertEqual(controller.sessions.count, 1)
        XCTAssertEqual(controller.activeSession?.descriptor.kind, .reference)
        XCTAssertEqual(controller.activeReference?.page, "api/tabs")
        XCTAssertEqual(controller.activeReference?.anchor, "openReference")
        // `sidebarRoot` is a URL; restore rebuilds it from the saved key.
        XCTAssertEqual(controller.activeReference?.sidebarRoot, root)
    }

    // `openReference`'s case table (#1160), row by row: with no reference tab
    // yet, the sidebar's Reference tab and Help both append one.

    func testOpenReferenceAppendsASelectedTabWhenThereIsNone() {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        let pageID = controller.sessions[0].id

        let id = controller.openReference(page: "api/threads", anchor: nil, sidebarRoot: root)
        XCTAssertEqual(controller.sessions.map(\.id).last, id, "appended after the notebook tab")
        XCTAssertNotEqual(id, pageID)
        XCTAssertEqual(controller.selectedID, id)
        XCTAssertEqual(controller.activeReference?.page, "api/threads")
        XCTAssertNil(controller.activeReference?.anchor)
        XCTAssertEqual(controller.activeReference?.sidebarRoot, root)
    }

    /// Help with no reference tab opens the reference's own start, in the
    /// folder the window is showing.
    func testHelpWithoutAReferenceTabAppendsItAtTheWindowsFolder() {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)

        let id = controller.openReference(page: nil, anchor: nil)
        XCTAssertEqual(controller.sessions.map(\.id).last, id)
        XCTAssertEqual(controller.selectedID, id)
        XCTAssertNil(controller.activeReference?.page)
        XCTAssertNil(controller.activeReference?.anchor)
        XCTAssertEqual(controller.activeReference?.sidebarRoot, root)
    }

    /// A reference tab left in the background is retargeted, not duplicated:
    /// picking an entry selects it and changes what it shows.
    func testPickingInAReferenceTabInTheBackgroundRetargetsAndSelectsIt() {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        let pageID = controller.sessions[0].id
        let refID = controller.openReference(page: "api/threads", anchor: "running", sidebarRoot: root)
        controller.select(pageID)

        let again = controller.openReference(page: "api/agents", anchor: nil)
        XCTAssertEqual(again, refID)
        XCTAssertEqual(controller.selectedID, refID)
        XCTAssertEqual(controller.activeReference?.page, "api/agents")
        XCTAssertNil(controller.activeReference?.anchor, "a page without an anchor clears the old one")
        XCTAssertEqual(controller.sessions.filter { $0.referenceTab != nil }.count, 1)

        // An entry, with the tab in the background again.
        controller.select(pageID)
        _ = controller.openReference(page: "api/tabs", anchor: "openReference")
        XCTAssertEqual(controller.selectedID, refID)
        XCTAssertEqual(controller.activeReference?.page, "api/tabs")
        XCTAssertEqual(controller.activeReference?.anchor, "openReference")
        XCTAssertEqual(controller.sessions.filter { $0.referenceTab != nil }.count, 1)
    }

    /// Help with the reference tab in the background selects it and keeps
    /// the page and entry the tab holds.
    func testHelpFromABackgroundReferenceTabSelectsItAndKeepsItsEntry() {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        let pageID = controller.sessions[0].id
        let refID = controller.openReference(page: "api/tabs", anchor: "openReference", sidebarRoot: root)
        controller.select(pageID)

        _ = controller.openReference(page: nil, anchor: nil)
        XCTAssertEqual(controller.selectedID, refID)
        XCTAssertEqual(controller.activeReference?.page, "api/tabs")
        XCTAssertEqual(controller.activeReference?.anchor, "openReference")
    }

    /// Help with the reference tab already selected changes nothing.
    func testHelpWithTheReferenceTabSelectedChangesNothing() {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        let refID = controller.openReference(page: "api/tabs", anchor: "openReference", sidebarRoot: root)
        let order = controller.sessions.map(\.id)

        let again = controller.openReference(page: nil, anchor: nil)
        XCTAssertEqual(again, refID)
        XCTAssertEqual(controller.selectedID, refID)
        XCTAssertEqual(controller.sessions.map(\.id), order)
        XCTAssertEqual(controller.activeReference?.page, "api/tabs")
        XCTAssertEqual(controller.activeReference?.anchor, "openReference")
    }

    /// Closing a reference tab in the background removes it without asking
    /// anything, and leaves the selection where it was.
    func testClosingABackgroundReferenceTabAsksNothingAndKeepsTheSelection() {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        let pageID = controller.sessions[0].id
        let refID = controller.openReference(page: "api/threads", anchor: nil, sidebarRoot: root)
        controller.select(pageID)

        var prompts = 0
        controller.onTabClosePrompt = { _, _, _ in prompts += 1 }
        controller.closeTab(refID)

        XCTAssertEqual(prompts, 0, "a reference tab holds no document: nothing to save")
        XCTAssertFalse(controller.sessions.contains { $0.id == refID })
        XCTAssertEqual(controller.selectedID, pageID)
    }

    /// Closing the selected reference tab returns to its neighbour, as any
    /// other tab does.
    func testClosingTheSelectedReferenceTabSelectsItsNeighbour() {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        let pageID = controller.sessions[0].id
        let refID = controller.openReference(page: "api/threads", anchor: "running", sidebarRoot: root)
        XCTAssertEqual(controller.selectedID, refID)

        controller.closeTab(refID)
        XCTAssertFalse(controller.sessions.contains { $0.id == refID })
        XCTAssertEqual(controller.selectedID, pageID)
    }

    /// A restored tab set keeps a reference tab's entry even when another tab
    /// is selected; the existing selected case is covered above.
    func testRestoringATabSetKeepsABackgroundReferenceTabsEntry() {
        let root = URL(fileURLWithPath: "/Users/tester/Project", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        controller.restore(
            from: RestorableTabSet(
                tabs: [
                    .page(target: .folder(root), sidebarRoot: root.path),
                    .reference(page: "api/tabs", anchor: "openReference", sidebarRoot: root.path),
                ],
                selectedIndex: 0
            ),
            placeResolver: { $0.place },
            machineNameResolver: { _ in nil },
            thisMacRootResolver: { _ in nil },
            fallbackRoot: root
        )

        XCTAssertEqual(controller.sessions.count, 2)
        XCTAssertEqual(controller.selectedID, controller.sessions[0].id)
        XCTAssertEqual(controller.sessions[1].referenceTab?.page, "api/tabs")
        XCTAssertEqual(controller.sessions[1].referenceTab?.anchor, "openReference")
        XCTAssertEqual(controller.sessions[1].referenceTab?.sidebarRoot, root)
    }

    func testActivePlaceResolvesPageEditorTerminalAndBackgroundServerSidebar() throws {
        let root = URL(fileURLWithPath: "/Users/tester/Notebooks", isDirectory: true)
        let machineID = "3F2B8C1E-AAAA-4BBB-8CCC-0123456789AB"
        let machineUUID = try XCTUnwrap(UUID(uuidString: machineID))
        let bgID = ThisMacServers.backgroundMountID
        let bgSidebar = try XCTUnwrap(FolderEntry.machineURL(bgID, path: "Notebooks"))

        let resolve: (WindowTarget) -> Place = { target in
            if target.place.machineID == bgID {
                return .thisMac(bgID)
            }
            return target.place
        }

        let controller = WorkspaceTabController(target: .folder(root), root: root)
        XCTAssertEqual(controller.activePlace(using: resolve), .thisDevice)

        let machinePage = try XCTUnwrap(WindowTarget.machine(machineID, path: "/notes", isFolder: true))
        _ = controller.addPageTab(target: machinePage, place: .machine(machineID), machineName: "mini")
        XCTAssertEqual(controller.activePlace(using: resolve), .machine(machineID))

        _ = controller.addEditorTab(
            request: EditorRequest(path: "/Users/tester/Notebooks/readme.md", machine: nil),
            machineName: nil,
            sidebarRoot: root
        )
        XCTAssertEqual(controller.activePlace(using: resolve), .thisDevice)

        _ = controller.addEditorTab(
            request: EditorRequest(path: "notes/readme.md", machine: machineID),
            machineName: "mini",
            sidebarRoot: root
        )
        XCTAssertEqual(
            controller.activePlace(using: resolve),
            .machine(machineID),
            "machine editor resolves its machine place even with a local sidebarRoot"
        )

        _ = controller.addEditorTab(
            request: EditorRequest(path: "/Users/tester/Notebooks/bg.md", machine: nil),
            machineName: nil,
            sidebarRoot: bgSidebar
        )
        XCTAssertEqual(
            controller.activePlace(using: resolve),
            .thisMac(bgID),
            "local editor with background-server sidebarRoot resolves .thisMac"
        )

        _ = controller.addTerminalTab(target: .local(folder: root), sidebarRoot: root)
        XCTAssertEqual(controller.activePlace(using: resolve), .thisDevice)

        _ = controller.addTerminalTab(
            target: .server(machineUUID, folder: "notes"),
            sidebarRoot: root
        )
        XCTAssertEqual(
            controller.activePlace(using: resolve),
            .machine(machineID),
            "remote server terminal resolves its machine place even with a local sidebarRoot"
        )

        _ = controller.addTerminalTab(target: .local(folder: root), sidebarRoot: bgSidebar)
        XCTAssertEqual(controller.activePlace(using: resolve), .thisMac(bgID))

        // The reference tab (#1160): its sidebar root is the window's, so a
        // machine's root makes the reference tab's window that machine's —
        // and a new tab opens on that machine's root, not this device.
        let referenceSidebar = try XCTUnwrap(FolderEntry.machineURL(machineID, path: "Notebooks"))
        _ = controller.openReference(page: "api/tabs", anchor: nil, sidebarRoot: referenceSidebar)
        XCTAssertEqual(
            controller.activePlace(using: resolve),
            .machine(machineID),
            "reference tab with a machine sidebarRoot resolves that machine"
        )
        XCTAssertEqual(controller.activeReference?.sidebarRoot, referenceSidebar)
        // Through `resolveNewNotebookDestination`. The target is the machine's
        // root with or without the reference tab's `sidebarRoot`, but the
        // folder is not: without the `activeReference?.sidebarRoot` fallback
        // the base folder is the local default root, which is no location on
        // the machine, and the folder is not "Notebooks" (#1180).
        let newTab = controller.resolveNewNotebookDestination(
            requestedFolder: nil,
            defaultRoot: root,
            placeResolver: resolve,
            startFolder: { _ in nil },
            routeLocal: { $0 }
        )
        XCTAssertEqual(
            newTab.target,
            WindowTarget.machine(machineID, path: "/", isFolder: true),
            "New Tab with the reference tab selected opens at its machine's root"
        )
        XCTAssertEqual(
            newTab.serverFolder,
            "Notebooks",
            "and in the folder the reference tab's sidebar shows"
        )

        // A local sidebar folder: here the fallback decides the target too.
        let subfolder = root.appendingPathComponent("sub", isDirectory: true)
        let local = WorkspaceTabController(target: .folder(root), root: root)
        _ = local.openReference(page: nil, anchor: nil, sidebarRoot: subfolder)
        let localTab = local.resolveNewNotebookDestination(
            requestedFolder: nil,
            defaultRoot: root,
            placeResolver: resolve,
            startFolder: { _ in nil },
            routeLocal: { $0 }
        )
        XCTAssertEqual(localTab.target, WindowTarget.folder(subfolder))
        XCTAssertEqual(localTab.serverFolder, FolderEntry.serverPath(subfolder))
    }

    /// The sidebar's New Notebook / New Notebook Here from a local editor or
    /// terminal tab, rerouted onto the background server (#1115): the
    /// clicked folder keeps its subfolder under the server's root, and a
    /// folder outside that root falls back to the rerouted sidebar root.
    func testResolveNewNotebookDestinationReroutesSidebarFolderOntoBackgroundServer() {
        let defaultRoot = URL(fileURLWithPath: "/Users/tester/Notebooks", isDirectory: true)
        let proj = defaultRoot.appendingPathComponent("proj", isDirectory: true)
        let bgID = ThisMacServers.backgroundMountID
        let resolvePlace: (WindowTarget) -> Place = { target in
            if target.place.machineID == bgID { return .thisMac(bgID) }
            return target.place
        }
        let routeToBackground: (WindowTarget) -> WindowTarget = { target in
            if case .folder(let url) = target,
               let rel = NotebookActions.apiPath(for: url, root: defaultRoot),
               let routed = WindowTarget.machine(bgID, path: rel, isFolder: true) {
                return routed
            }
            return target
        }
        func resolve(_ controller: WorkspaceTabController, _ folder: String)
            -> WorkspaceTabController.NewNotebookDestination {
            controller.resolveNewNotebookDestination(
                requestedFolder: folder,
                defaultRoot: defaultRoot,
                placeResolver: resolvePlace,
                startFolder: { _ in nil },
                routeLocal: routeToBackground
            )
        }

        let terminal = WorkspaceTabController(target: .folder(defaultRoot), root: defaultRoot)
        _ = terminal.addTerminalTab(target: .local(folder: proj), sidebarRoot: proj)
        // New Notebook on the sidebar root.
        let atRoot = resolve(terminal, "Users/tester/Notebooks/proj")
        XCTAssertEqual(atRoot.target, .machineFolder(machine: bgID, path: "/proj"))
        XCTAssertEqual(atRoot.serverFolder, "proj")
        // New Notebook Here on a clicked subfolder.
        let atSub = resolve(terminal, "Users/tester/Notebooks/proj/sub")
        XCTAssertEqual(atSub.target, .machineFolder(machine: bgID, path: "/proj"))
        XCTAssertEqual(atSub.serverFolder, "proj/sub")
        // A clicked folder outside the background server's root.
        let outside = resolve(terminal, "Users/tester/Elsewhere")
        XCTAssertEqual(outside.serverFolder, "proj")

        let editor = WorkspaceTabController(target: .folder(defaultRoot), root: defaultRoot)
        _ = editor.addEditorTab(
            request: EditorRequest(path: proj.appendingPathComponent("a.md").path),
            machineName: nil,
            sidebarRoot: proj
        )
        let fromEditor = resolve(editor, "Users/tester/Notebooks/proj/sub/deeper")
        XCTAssertEqual(fromEditor.target, .machineFolder(machine: bgID, path: "/proj"))
        XCTAssertEqual(fromEditor.serverFolder, "proj/sub/deeper")
    }

    /// The tab the sidebar's New Notebook Here and ⌘N open (#1115): a new
    /// page tab on the background server's folder, whose first command is
    /// `new-notebook` in the clicked subfolder, relative to that server's root.
    func testOpenNewNotebookTabRunsNewNotebookInReroutedSubfolder() throws {
        let defaultRoot = URL(fileURLWithPath: "/Users/tester/Notebooks", isDirectory: true)
        let proj = defaultRoot.appendingPathComponent("proj", isDirectory: true)
        let bgID = ThisMacServers.backgroundMountID
        let controller = WorkspaceTabController(target: .folder(defaultRoot), root: defaultRoot)
        let terminalID = controller.addTerminalTab(target: .local(folder: proj), sidebarRoot: proj)
        var askedNames: [Place] = []
        var askedRoots: [Place] = []

        let id = controller.openNewNotebookTab(
            requestedFolder: "Users/tester/Notebooks/proj/sub",
            defaultRoot: defaultRoot,
            placeResolver: { target in
                target.place.machineID == bgID ? .thisMac(bgID) : target.place
            },
            startFolder: { _ in nil },
            routeLocal: { target in
                if case .folder(let url) = target,
                   let rel = NotebookActions.apiPath(for: url, root: defaultRoot),
                   let routed = WindowTarget.machine(bgID, path: rel, isFolder: true) {
                    return routed
                }
                return target
            },
            machineName: { askedNames.append($0); return "This Mac" },
            thisMacRoot: { askedRoots.append($0); return defaultRoot.path }
        )

        XCTAssertNotEqual(id, terminalID)
        XCTAssertEqual(controller.selectedID, id)
        let tab = try XCTUnwrap(controller.sessions.first(where: { $0.id == id })?.pageTab)
        XCTAssertEqual(tab.target, WindowTarget.machineFolder(machine: bgID, path: "/proj"))
        XCTAssertEqual(tab.page.pendingCommands, [PageCommand.script("new-notebook", arg: "proj/sub")])
        XCTAssertEqual(askedNames, [.thisMac(bgID)])
        XCTAssertEqual(askedRoots, [.thisMac(bgID)])
    }

    func testResolveNewNotebookDestinationHandlesRoutingMismatchAndNilFolder() throws {
        let defaultRoot = URL(fileURLWithPath: "/Users/tester/Notebooks", isDirectory: true)
        let proj = defaultRoot.appendingPathComponent("proj", isDirectory: true)
        let machineID = "3F2B8C1E-AAAA-4BBB-8CCC-0123456789AB"
        let bgID = ThisMacServers.backgroundMountID

        let resolvePlace: (WindowTarget) -> Place = { target in
            if target.place.machineID == bgID { return .thisMac(bgID) }
            return target.place
        }
        let noRoute: (WindowTarget) -> WindowTarget = { $0 }
        let routeToBackground: (WindowTarget) -> WindowTarget = { target in
            if case .folder(let url) = target,
               let rel = NotebookActions.apiPath(for: url, root: defaultRoot),
               let routed = WindowTarget.machine(bgID, path: rel, isFolder: true) {
                return routed
            }
            return target
        }

        // 1. Local terminal tab rerouted onto the background server replaces
        //    the caller's `/`-relative serverFolder with the background server's
        //    root-relative path.
        let rerouteController = WorkspaceTabController(target: .folder(defaultRoot), root: defaultRoot)
        _ = rerouteController.addTerminalTab(target: .local(folder: proj), sidebarRoot: proj)
        let rerouted = rerouteController.resolveNewNotebookDestination(
            requestedFolder: "Users/tester/Notebooks/proj",
            defaultRoot: defaultRoot,
            placeResolver: resolvePlace,
            startFolder: { _ in nil },
            routeLocal: routeToBackground
        )
        XCTAssertEqual(rerouted.target, .machineFolder(machine: bgID, path: "/proj"))
        XCTAssertEqual(rerouted.serverFolder, "proj")

        // 2. Local terminal tab without rerouting preserves an explicit
        //    same-place requestedFolder.
        let explicit = rerouteController.resolveNewNotebookDestination(
            requestedFolder: "Users/tester/Notebooks/custom",
            defaultRoot: defaultRoot,
            placeResolver: resolvePlace,
            startFolder: { _ in nil },
            routeLocal: noRoute
        )
        XCTAssertEqual(explicit.target, .folder(proj))
        XCTAssertEqual(explicit.serverFolder, "Users/tester/Notebooks/custom")

        // 3. Machine editor with a mismatched local sidebarRoot ignores the
        //    mismatched path and falls back to the machine's start folder.
        let mismatchController = WorkspaceTabController(target: .folder(defaultRoot), root: defaultRoot)
        _ = mismatchController.addEditorTab(
            request: EditorRequest(path: "notes/readme.md", machine: machineID),
            machineName: "mini",
            sidebarRoot: defaultRoot
        )
        let mismatched = mismatchController.resolveNewNotebookDestination(
            requestedFolder: "Users/tester/Notebooks",
            defaultRoot: defaultRoot,
            placeResolver: resolvePlace,
            startFolder: { $0 == .machine(machineID) ? "notes" : nil },
            routeLocal: noRoute
        )
        XCTAssertEqual(mismatched.target, .machineFolder(machine: machineID, path: "/notes"))
        XCTAssertEqual(mismatched.serverFolder, "notes")

        // 4. Non-workspace window (e.g. Settings) passes nil requestedFolder;
        //    a connected-machine host derives the folder from its own sidebarRoot.
        let machineTarget = try XCTUnwrap(WindowTarget.machine(machineID, path: "/notes/sub", isFolder: true))
        let machineController = WorkspaceTabController(target: machineTarget, root: defaultRoot)
        let fromSettings = machineController.resolveNewNotebookDestination(
            requestedFolder: nil,
            defaultRoot: defaultRoot,
            placeResolver: resolvePlace,
            startFolder: { $0 == .machine(machineID) ? "notes" : nil },
            routeLocal: noRoute
        )
        XCTAssertEqual(fromSettings.target, .machineFolder(machine: machineID, path: "/notes"))
        XCTAssertEqual(fromSettings.serverFolder, "notes/sub")

        // 5. Local editor tab with a subdirectory sidebarRoot (distinct from
        //    defaultRoot) uses activeEditor?.sidebarRoot both when kept local
        //    and when rerouted onto the background server.
        let editorController = WorkspaceTabController(target: .folder(defaultRoot), root: defaultRoot)
        _ = editorController.addEditorTab(
            request: EditorRequest(path: proj.appendingPathComponent("notes.md").path, machine: nil),
            machineName: nil,
            sidebarRoot: proj
        )
        let editorLocal = editorController.resolveNewNotebookDestination(
            requestedFolder: nil,
            defaultRoot: defaultRoot,
            placeResolver: resolvePlace,
            startFolder: { _ in nil },
            routeLocal: noRoute
        )
        XCTAssertEqual(editorLocal.target, .folder(proj))
        XCTAssertEqual(editorLocal.serverFolder, "Users/tester/Notebooks/proj")

        let editorRerouted = editorController.resolveNewNotebookDestination(
            requestedFolder: nil,
            defaultRoot: defaultRoot,
            placeResolver: resolvePlace,
            startFolder: { _ in nil },
            routeLocal: routeToBackground
        )
        XCTAssertEqual(editorRerouted.target, .machineFolder(machine: bgID, path: "/proj"))
        XCTAssertEqual(editorRerouted.serverFolder, "proj")
    }

    // MARK: - Insert into notebook (#1186)

    /// Insert goes to the window's most recently focused notebook tab — the
    /// reference and editor tabs take none — and only a notebook that edits
    /// cells; with none open there is no target.
    func testReferenceInsertTargetPicksTheMostRecentlyFocusedNotebookTab() {
        let root = URL(fileURLWithPath: "/Users/tester/Notebooks", isDirectory: true)
        let alphaTarget = WindowTarget.file(root.appendingPathComponent("Alpha.ipynb"))
        let controller = WorkspaceTabController(target: alphaTarget, root: root)
        let alpha = controller.sessions[0].id
        var alphaState = readyPageState
        alphaState.path = "Users/tester/Notebooks/Alpha.ipynb"
        alphaState.kernelLanguage = "typescript"
        controller.sessions[0].pageTab?.page.update(alphaState)

        let beta = controller.addPageTab(
            target: .file(root.appendingPathComponent("Beta.ipynb")),
            place: .thisDevice,
            machineName: nil
        )
        var betaState = readyPageState
        betaState.path = "Users/tester/Notebooks/Beta.ipynb"
        betaState.kernelLanguage = "typescript"
        controller.sessions.first { $0.id == beta }?.pageTab?.page.update(betaState)

        // The reference tab is not a target: the notebook it was opened from is.
        let reference = controller.openReference(page: "api/tabs", sidebarRoot: root)
        XCTAssertEqual(controller.selectedID, reference)
        XCTAssertEqual(controller.referenceInsertTarget(), beta)

        // Focus moves back to alpha, so alpha takes the insert; visiting the
        // reference again leaves alpha the most recent notebook.
        controller.select(alpha)
        XCTAssertEqual(controller.referenceInsertTarget(), alpha)
        controller.select(reference)
        XCTAssertEqual(controller.referenceInsertTarget(), alpha)
        controller.select(beta)
        XCTAssertEqual(controller.referenceInsertTarget(), beta)

        // An editor tab takes none either.
        _ = controller.addEditorTab(
            request: EditorRequest(path: root.appendingPathComponent("notes.md").path, machine: nil),
            machineName: nil,
            sidebarRoot: root
        )
        XCTAssertEqual(controller.referenceInsertTarget(), beta)
    }

    /// The reference's own window has no tabs: its Insert goes to the first
    /// notebook window, front to back, with a TypeScript notebook (#1211).
    func testReferenceWindowInsertGoesToTheFrontmostWindowWithATypeScriptNotebook() {
        let root = URL(fileURLWithPath: "/Users/tester/Notebooks", isDirectory: true)
        func notebookWindow(_ name: String, language: String) -> WorkspaceTabController {
            let controller = WorkspaceTabController(
                target: .file(root.appendingPathComponent("\(name).ipynb")),
                root: root
            )
            var state = readyPageState
            state.path = "Users/tester/Notebooks/\(name).ipynb"
            state.kernelLanguage = language
            controller.sessions[0].pageTab?.page.update(state)
            return controller
        }
        let folder = WorkspaceTabController(target: .folder(root), root: root)
        let python = notebookWindow("Py", language: "python")
        let typescript = notebookWindow("Ts", language: "typescript")
        let other = notebookWindow("Other", language: "typescript")

        XCTAssertTrue(WorkspaceTabs.firstReferenceInsertTarget(in: [folder, python, typescript]) === typescript)
        XCTAssertTrue(WorkspaceTabs.firstReferenceInsertTarget(in: [other, typescript]) === other)
        XCTAssertNil(WorkspaceTabs.firstReferenceInsertTarget(in: [folder, python]))
        XCTAssertNil(WorkspaceTabs.firstReferenceInsertTarget(in: []))
    }

    func testReferenceInsertTargetIsNilWithoutANotebookThatEditsCells() {
        let root = URL(fileURLWithPath: "/Users/tester/Notebooks", isDirectory: true)
        // A folder tab has no notebook.
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        XCTAssertNil(controller.referenceInsertTarget())

        _ = controller.openReference(page: "api/tabs", sidebarRoot: root)
        XCTAssertNil(controller.referenceInsertTarget(), "the reference tab takes no insert")

        // A notebook whose page can't edit cells takes no insert: read-only,
        // and the journal view.
        let notebook = controller.addPageTab(
            target: .file(root.appendingPathComponent("Alpha.ipynb")),
            place: .thisDevice,
            machineName: nil
        )
        var readOnly = readyPageState
        readOnly.path = "Users/tester/Notebooks/Alpha.ipynb"
        readOnly.kernelLanguage = "typescript"
        readOnly.readOnly = true
        controller.sessions.first { $0.id == notebook }?.pageTab?.page.update(readOnly)
        XCTAssertNil(controller.referenceInsertTarget())

        var journal = readyPageState
        journal.path = "Users/tester/Notebooks/Alpha.ipynb"
        journal.kernelLanguage = "typescript"
        journal.journal = true
        controller.sessions.first { $0.id == notebook }?.pageTab?.page.update(journal)
        XCTAssertNil(controller.referenceInsertTarget())

        // An editor tab takes none.
        _ = controller.addEditorTab(
            request: EditorRequest(path: root.appendingPathComponent("notes.md").path, machine: nil),
            machineName: nil,
            sidebarRoot: root
        )
        XCTAssertNil(controller.referenceInsertTarget())
    }

    /// The language rule ignores case and surrounding whitespace, and accepts
    /// the `ts` alias, but not JavaScript or an empty language (#1186).
    func testTakesReferenceExampleNormalizesTheKernelLanguage() {
        var state = readyPageState
        state.path = "Users/tester/Notebooks/Typed.ipynb"
        for language in ["typescript", "TypeScript", " ts ", "TS"] {
            state.kernelLanguage = language
            XCTAssertTrue(state.takesReferenceExample, "\(language) should take an example")
        }
        for language in ["javascript", "python", "", "  "] {
            state.kernelLanguage = language
            XCTAssertFalse(state.takesReferenceExample, "\(language) should not take an example")
        }
    }

    /// Only a notebook whose kernel runs the language the examples are written
    /// in takes the insert, whatever tab focus did (#1186).
    func testReferenceInsertTargetSkipsANotebookInAnotherLanguage() {
        let root = URL(fileURLWithPath: "/Users/tester/Notebooks", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)

        let typed = controller.addPageTab(
            target: .file(root.appendingPathComponent("Typed.ipynb")),
            place: .thisDevice,
            machineName: nil
        )
        var typedState = readyPageState
        typedState.path = "Users/tester/Notebooks/Typed.ipynb"
        typedState.kernelLanguage = "typescript"
        controller.sessions.first { $0.id == typed }?.pageTab?.page.update(typedState)

        // Most recently focused, but Python: it takes no TypeScript example.
        let python = controller.addPageTab(
            target: .file(root.appendingPathComponent("Python.ipynb")),
            place: .thisDevice,
            machineName: nil
        )
        var pythonState = readyPageState
        pythonState.path = "Users/tester/Notebooks/Python.ipynb"
        pythonState.kernelLanguage = "python"
        controller.sessions.first { $0.id == python }?.pageTab?.page.update(pythonState)

        let reference = controller.openReference(page: "api/tabs", sidebarRoot: root)
        XCTAssertEqual(controller.referenceInsertTarget(), typed)

        // A page that hasn't said its language yet is skipped too.
        pythonState.kernelLanguage = nil
        controller.sessions.first { $0.id == python }?.pageTab?.page.update(pythonState)
        XCTAssertEqual(controller.referenceInsertTarget(), typed)

        // JavaScript notebooks are skipped too: the examples are TypeScript.
        controller.select(python)
        pythonState.kernelLanguage = "javascript"
        controller.sessions.first { $0.id == python }?.pageTab?.page.update(pythonState)
        XCTAssertEqual(controller.referenceInsertTarget(), typed)

        // With no such notebook the reference has no target.
        pythonState.kernelLanguage = "python"
        controller.sessions.first { $0.id == python }?.pageTab?.page.update(pythonState)
        controller.closeTab(typed)
        XCTAssertNil(controller.referenceInsertTarget(), "only Python is open")
        controller.closeTab(python)
        XCTAssertNil(controller.referenceInsertTarget())
        XCTAssertNotNil(controller.sessions.first { $0.id == reference })
    }

    /// A restored window clears its visit history, so the selected reference
    /// tab still finds the notebook beside it (#1186).
    func testReferenceInsertTargetFindsANotebookAfterRestore() {
        let root = URL(fileURLWithPath: "/Users/tester/Notebooks", isDirectory: true)
        let alpha = root.appendingPathComponent("Alpha.ipynb")
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        controller.restore(
            from: RestorableTabSet(tabs: [
                .page(target: .file(alpha), sidebarRoot: root.path),
                .reference(page: "api/tabs", anchor: nil, sidebarRoot: root.path),
            ], selectedIndex: 1),
            placeResolver: { $0.place },
            machineNameResolver: { _ in nil },
            thisMacRootResolver: { _ in nil },
            fallbackRoot: root
        )
        let notebook = controller.sessions[0].id
        XCTAssertNotEqual(controller.selectedID, notebook)
        XCTAssertNil(controller.referenceInsertTarget(), "the page hasn't said its language yet")

        var state = readyPageState
        state.path = "Users/tester/Notebooks/Alpha.ipynb"
        state.kernelLanguage = "typescript"
        controller.sessions[0].pageTab?.page.update(state)
        XCTAssertEqual(controller.referenceInsertTarget(), notebook)
    }

    /// The handlers resolve the notebook's page when they run, so they follow
    /// tabs closing, and showing it selects that notebook (#1186).
    func testReferenceInsertHandlersResolveAndShowTheTargetNotebook() {
        let root = URL(fileURLWithPath: "/Users/tester/Notebooks", isDirectory: true)
        let controller = WorkspaceTabController(target: .folder(root), root: root)
        let notebook = controller.addPageTab(
            target: .file(root.appendingPathComponent("Alpha.ipynb")),
            place: .thisDevice,
            machineName: nil
        )
        var state = readyPageState
        state.path = "Users/tester/Notebooks/Alpha.ipynb"
        state.kernelLanguage = "typescript"
        let page = controller.sessions.first { $0.id == notebook }?.pageTab?.page
        page?.update(state)

        let reference = controller.openReference(page: "api/tabs", sidebarRoot: root)
        let insertion = controller.referenceExampleInsertion
        XCTAssertTrue(insertion.insertTarget() === page)

        insertion.onInserted()
        XCTAssertEqual(controller.selectedID, notebook)

        controller.select(reference)
        controller.closeTab(notebook)
        XCTAssertNil(insertion.insertTarget())
        insertion.onInserted()
        XCTAssertEqual(controller.selectedID, reference, "nothing to show leaves the reference selected")
    }
}
/// Set by an Observation `onChange`, which may run off the main actor.
private final class ObservedChange: @unchecked Sendable {
    var fired = false
}
#endif
