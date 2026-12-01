import Foundation
import Observation

/// What the Mac and iPad right inspector shows (#249, #276, #123).
enum InspectorTab: String, CaseIterable, Identifiable {
    case variables, agent

    var id: String { rawValue }

    var title: String {
        switch self {
        case .variables: "Variables"
        case .agent: "Agent"
        }
    }

    var systemImage: String {
        switch self {
        case .variables: "x.squareroot"
        case .agent: "sparkles"
        }
    }

    /// A tab the page names (`inspector` message, `showNativeInspector` in
    /// `native.ts`), or nil for anything else (#249, #276).
    init?(message body: Any) {
        guard let name = body as? String, let tab = InspectorTab(rawValue: name) else {
            return nil
        }
        self = tab
    }

    /// Restores a persisted `@SceneStorage("inspector.tab")` value, migrating
    /// removed tabs (such as legacy `"outline"`) to `.variables`.
    static func restored(from rawValue: String) -> InspectorTab {
        InspectorTab(rawValue: rawValue) ?? .variables
    }
}

/// One window's right inspector (#249, #276): whether it shows, which tab, and
/// how wide it is. The window keeps all three across launches.
@MainActor
@Observable
final class InspectorController {
    nonisolated static let minWidth: Double = 220
    nonisolated static let defaultWidth: Double = 280
    nonisolated static let maxWidth: Double = 520
    /// Room the notebook keeps beside the inspector.
    nonisolated static let notebookRoom: Double = 360

    /// What the person chose: kept across launches, and left alone while
    /// the tab has no notebook (`available`), so it comes back with one.
    var isShown = false
    /// Whether the tab shows a notebook (#729): the inspector is for one,
    /// so a console, a data file or the start screen has none. The window
    /// sets it as the page changes.
    var available = true
    var tab = InspectorTab.variables
    private(set) var width = InspectorController.defaultWidth

    /// Whether it is on screen: chosen, and the tab has a notebook.
    var isVisible: Bool { isShown && available }

    /// Whether a tab shows a notebook, as the page's state says once it
    /// has posted one (`pageReported`). Before that a window opened on a
    /// notebook counts as showing one, so the inspector doesn't flash away
    /// as the page loads.
    static func showsNotebook(state: PageState, pageReported: Bool, target: WindowTarget) -> Bool {
        if pageReported { return state.hasNotebook }
        switch target {
        case .file, .machineFile:
            return !FolderEntry.dataExtensions.contains(target.url.pathExtension.lowercased())
        default:
            return false
        }
    }

    /// ⌥⌘0: shows or hides it.
    func toggle() {
        isShown.toggle()
    }

    /// Shows it on `tab`.
    func show(_ tab: InspectorTab) {
        self.tab = tab
        isShown = true
    }

    /// Toggles `tab` from a page command such as the Command Palette's
    /// `toggle-variables` (#249, #276): hides the inspector when it is already
    /// on screen on `tab`, otherwise shows it on `tab` (restoring a fill
    /// layout that had folded it away). Does nothing when unavailable.
    func toggle(_ tab: InspectorTab, in layout: inout WindowLayout) {
        guard available else { return }
        if layout.shows(.inspector, normally: isShown) && self.tab == tab {
            isShown = false
            layout.noteChange(of: .inspector, shown: false)
        } else {
            if layout.folds(.inspector) { layout.restore() }
            show(tab)
        }
    }

    /// Toggles `tab` on iPad from a page command such as the Command Palette's
    /// `toggle-variables` (#249, #276): hides the inspector when it is already
    /// on screen on `tab`, otherwise shows it on `tab` (clearing any notebook
    /// or bottom-panel fill that had hidden it). Does nothing when unavailable.
    func toggle(_ tab: InspectorTab, in workspaceLayout: inout IPadWorkspaceLayout, onScreen: Bool) {
        guard available else { return }
        if onScreen && self.tab == tab {
            isShown = false
            workspaceLayout.noteInspectorToggle(nowShown: false)
        } else {
            show(tab)
            workspaceLayout.noteInspectorToggle(nowShown: true)
        }
    }

    /// Sets the width, kept between `minWidth` and `maxWidth` and leaving
    /// the notebook `notebookRoom` of a window `available` wide.
    func resize(to width: Double, available: Double) {
        self.width = Self.clamp(width, available: available)
    }

    /// Clamps a proposed inspector width between `minWidth` and `maxWidth`
    /// while leaving at least `notebookRoom` inside an area `available` wide.
    nonisolated static func clamp(_ width: Double, available: Double) -> Double {
        let most = max(minWidth, min(maxWidth, available - notebookRoom))
        return min(max(width, minWidth), most)
    }

    /// Whether the page should read the variables for it: on screen, on
    /// Variables.
    var wantsVariables: Bool { isVisible && tab == .variables }

    /// Whether the page should post built-in agent snapshots for it: on
    /// screen, on Agent (#123, #249, #276).
    var wantsAgent: Bool { isVisible && tab == .agent }

    /// Whether the Mac page should read variables for this inspector given
    /// `showsNotebook` and the window's fill `layout` (#249): stops polling
    /// while another area fills the window over a folded inspector.
    func wantsVariables(showsNotebook: Bool, in layout: WindowLayout) -> Bool {
        showsNotebook && tab == .variables && layout.shows(.inspector, normally: isShown)
    }

    /// Whether the Mac page should post built-in agent snapshots for this
    /// inspector given `showsNotebook` and the window's fill `layout`
    /// (#123, #249): pauses bridge snapshots while another area fills the
    /// window over a folded inspector.
    func wantsAgent(showsNotebook: Bool, in layout: WindowLayout) -> Bool {
        showsNotebook && tab == .agent && layout.shows(.inspector, normally: isShown)
    }

    /// Whether the iPad page should read variables for this inspector given the
    /// scene's fill `workspaceLayout` (#249, #276): stops polling while the
    /// notebook or bottom panel fills the screen over the hidden inspector.
    func wantsVariables(in workspaceLayout: IPadWorkspaceLayout) -> Bool {
        wantsVariables && (workspaceLayout.filled == nil || workspaceLayout.filled == .inspector)
    }

    /// Whether the iPad page should post built-in agent snapshots for this
    /// inspector given the scene's fill `workspaceLayout` (#123, #249, #276):
    /// pauses bridge snapshots while the notebook or bottom panel fills the
    /// screen over the hidden inspector.
    func wantsAgent(in workspaceLayout: IPadWorkspaceLayout) -> Bool {
        wantsAgent && (workspaceLayout.filled == nil || workspaceLayout.filled == .inspector)
    }

    /// Empty/status copy shown in `VariablesInspector` when no rows are ready.
    nonisolated static func variablesMessage(for variables: PageState.Variables?) -> String {
        switch variables?.state {
        case "no-kernel":
            return "Run a cell to see its variables."
        case "unsupported":
            return "This kernel can’t list variables."
        case "error":
            return "Couldn’t read the variables: \(variables?.message ?? "")"
        case "ready":
            if let focused = variables?.focusPath?.last, !focused.isEmpty {
                if variables?.focusLoading == true {
                    return "Reading \(focused)…"
                }
                if let query = variables?.query?.collectionFilter.trimmingCharacters(in: .whitespacesAndNewlines),
                   !query.isEmpty {
                    return "No matches for “\(query)” in \(focused)."
                }
                return "No entries in \(focused)."
            }
            if let query = variables?.query?.rootFilter.trimmingCharacters(in: .whitespacesAndNewlines),
               !query.isEmpty {
                return "No variables matching “\(query)”."
            }
            if let hidden = variables?.query?.hiddenFunctionCount, hidden > 0 {
                return hidden == 1 ? "1 function hidden." : "\(hidden) functions hidden."
            }
            return "No variables yet."
        default:
            return "Reading variables…"
        }
    }

    nonisolated static func functionsTogglePresentation(
        hideFunctions: Bool,
        hiddenCount: Int
    ) -> FunctionsTogglePresentation {
        let isActive = !hideFunctions
        let showLabel = hiddenCount > 0
            ? "Show functions (\(hiddenCount) hidden)"
            : "Show functions"
        return FunctionsTogglePresentation(
            isActive: isActive,
            help: hideFunctions ? showLabel : "Hide functions",
            accessibilityLabel: hideFunctions ? showLabel : "Show functions",
            accessibilityValue: isActive ? "Shown" : "Hidden"
        )
    }

    /// Returns how the native inspector container should adjust when opening a
    /// variable in the full-window WebView modal (#1105): dismisses an iPad
    /// portrait sheet, exits fill mode when the inspector fills the window or
    /// column, or leaves a side-by-side split layout untouched.
    nonisolated static func expandModalLayoutAction(
        fills: Bool,
        isSheet: Bool = false
    ) -> ExpandModalLayoutAction {
        if isSheet { return .dismissSheet }
        if fills { return .exitFill }
        return .none
    }

    /// Dispatches the `expand-variable` page command for `path` and invokes
    /// `onExpandModal` so the enclosing Mac/iPad inspector exits fill or
    /// dismisses its sheet (#1105). Returns the JSON path argument sent, or
    /// `nil` when `path` is empty.
    @discardableResult
    static func expandVariable(
        path: [String],
        in page: PageModel,
        onExpandModal: (() -> Void)? = nil
    ) -> String? {
        guard !path.isEmpty else { return nil }
        let arg = PageState.variablePath(path)
        page.run("expand-variable", arg: arg)
        onExpandModal?()
        return arg
    }
}

/// Layout transition needed when opening a variable in the full-window WebView
/// modal from the Mac or iPad inspector (#1105).
enum ExpandModalLayoutAction: Equatable, Sendable {
    case none
    case exitFill
    case dismissSheet
}

/// Visual and accessibility presentation for the Variables toolbar `ƒ` toggle (#1102):
/// highlighted (`isActive == true`) when functions are shown, neutral when hidden.
struct FunctionsTogglePresentation: Equatable, Sendable {
    let isActive: Bool
    let help: String
    let accessibilityLabel: String
    let accessibilityValue: String
}

/// Synchronizes a single-page scene (iPad) with `inspect-variables on`/`off`
/// commands (#276), avoiding duplicate sends and re-requesting variables after
/// a page reload drops its state.
@MainActor
struct VariablesInspectionSync {
    private(set) var active = false
    private var reloadedWhileActive = false
    private var sawVariables = false

    /// Sends `inspect-variables on` or `off` when `wantsVariables` changes.
    /// Returns the argument sent, or `nil` when already in sync.
    @discardableResult
    mutating func sync(wantsVariables: Bool, page: PageModel) -> String? {
        guard wantsVariables != active else { return nil }
        active = wantsVariables
        reloadedWhileActive = false
        sawVariables = false
        let arg = wantsVariables ? "on" : "off"
        page.run("inspect-variables", arg: arg)
        return arg
    }

    /// Tracks page readiness transitions so a reload while active re-asks once
    /// the new page becomes ready. Returns `true` when `inspect-variables on`
    /// was re-sent.
    @discardableResult
    mutating func notePageReady(_ ready: Bool, wantsVariables: Bool, page: PageModel) -> Bool {
        if !ready {
            reloadedWhileActive = active
            return false
        }
        guard reloadedWhileActive else { return false }
        reloadedWhileActive = false
        guard wantsVariables, active, page.state.variables == nil else { return false }
        sawVariables = false
        page.run("inspect-variables", arg: "on")
        return true
    }

    /// Tracks `page.state.variables` presence so a reload that cleared
    /// variables without flipping readiness still re-asks once. Returns `true`
    /// when `inspect-variables on` was re-sent.
    @discardableResult
    mutating func noteVariablesPresence(hasVariables: Bool, wantsVariables: Bool, page: PageModel) -> Bool {
        if hasVariables {
            sawVariables = true
            reloadedWhileActive = false
            return false
        }
        guard sawVariables else { return false }
        sawVariables = false
        guard wantsVariables, active else { return false }
        reloadedWhileActive = false
        page.run("inspect-variables", arg: "on")
        return true
    }

    /// Resets tracked state when the scene drops its page (e.g. place switch).
    mutating func reset() {
        self = VariablesInspectionSync()
    }

    /// Disables variable inspection on `oldPage` when active, resets tracked
    /// reload state, and syncs `newPage` for the newly focused tab (#1082).
    @MainActor
    @discardableResult
    mutating func switchTab(
        from oldPage: PageModel?,
        to newPage: PageModel?,
        wantsVariables: Bool
    ) -> String? {
        if active, let oldPage, oldPage !== newPage {
            oldPage.run("inspect-variables", arg: "off")
        }
        reset()
        guard let newPage else { return nil }
        return sync(wantsVariables: wantsVariables, page: newPage)
    }
}

/// Synchronizes a single-page scene (iPad) with `agent-open on`/`off` commands
/// (#123, #276), avoiding duplicate sends and re-requesting agent snapshots
/// after a page reload drops `page.agent.snapshot`.
@MainActor
struct AgentInspectionSync {
    private(set) var active = false
    private var reloadedWhileActive = false
    private var sawSnapshot = false

    /// Sends `agent-open on` or `off` when `wantsAgent` changes.
    /// Returns the argument sent, or `nil` when already in sync.
    @discardableResult
    mutating func sync(wantsAgent: Bool, page: PageModel) -> String? {
        guard wantsAgent != active else { return nil }
        active = wantsAgent
        reloadedWhileActive = false
        sawSnapshot = false
        let arg = wantsAgent ? "on" : "off"
        page.run("agent-open", arg: arg)
        return arg
    }

    /// Tracks page readiness transitions so a reload while active re-asks once
    /// the new page becomes ready. Returns `true` when `agent-open on` was
    /// re-sent.
    @discardableResult
    mutating func notePageReady(_ ready: Bool, wantsAgent: Bool, page: PageModel) -> Bool {
        if !ready {
            reloadedWhileActive = active
            return false
        }
        guard reloadedWhileActive else { return false }
        reloadedWhileActive = false
        guard wantsAgent, active, page.agent.snapshot == nil else { return false }
        sawSnapshot = false
        page.run("agent-open", arg: "on")
        return true
    }

    /// Tracks `page.agent.snapshot` presence so a reload that cleared the
    /// snapshot without flipping readiness still re-asks once. Returns `true`
    /// when `agent-open on` was re-sent.
    @discardableResult
    mutating func noteSnapshotPresence(hasSnapshot: Bool, wantsAgent: Bool, page: PageModel) -> Bool {
        if hasSnapshot {
            sawSnapshot = true
            reloadedWhileActive = false
            return false
        }
        guard sawSnapshot else { return false }
        sawSnapshot = false
        guard wantsAgent, active else { return false }
        reloadedWhileActive = false
        page.run("agent-open", arg: "on")
        return true
    }

    /// Resets tracked state when the scene drops its page (e.g. place switch).
    mutating func reset() {
        self = AgentInspectionSync()
    }

    /// Disables agent snapshot posting on `oldPage` when active, resets tracked
    /// reload state, and syncs `newPage` for the newly focused tab (#123, #1082).
    @MainActor
    @discardableResult
    mutating func switchTab(
        from oldPage: PageModel?,
        to newPage: PageModel?,
        wantsAgent: Bool
    ) -> String? {
        if active, let oldPage, oldPage !== newPage {
            oldPage.run("agent-open", arg: "off")
        }
        reset()
        guard let newPage else { return nil }
        return sync(wantsAgent: wantsAgent, page: newPage)
    }
}
