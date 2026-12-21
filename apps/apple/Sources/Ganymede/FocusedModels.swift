import SwiftUI

/// The front window's models, for the menu commands (#357). They were
/// `@FocusedObject`s, which need `ObservableObject`.
extension FocusedValues {
    @Entry var pageModel: PageModel?
    #if os(macOS)
    @Entry var panelController: PanelController?
    @Entry var inspectorController: InspectorController?
    @Entry var editorDocument: EditorDocument?
    @Entry var pageDocument: PageDocument?
    @Entry var windowScope: WindowScope?
    @Entry var workspaceTabController: WorkspaceTabController?
    /// Opens the focused window's API reference tab, for Help › API
    /// Reference when a notebook window is frontmost (#1160).
    @Entry var openReferenceTab: ReferenceTabAction?
    #endif
    #if os(iOS)
    /// The iPad's scene's place, for the commands of this device's own (#758).
    @Entry var iPadPlace: Place?
    /// The iPad's scene's current server folder, for File › New Notebook (#827).
    @Entry var iPadServerFolder: String?
    /// The iPad scene's tab strip commands (⌘T, ⌘W, ⌃Tab, etc.).
    @Entry var iPadTabCommands: IPadTabCommands?
    /// Active text editor document in the focused iPad scene, for File › Save (⌘S).
    @Entry var iPadEditorDocument: EditorDocument?
    /// Opens the offline cell API reference in the focused iOS scene (#423):
    /// the main window's iPad tab or iPhone screen (#1160, #1185), or a
    /// secondary scene's sheet.
    var showAPIReference: APIReferenceAction? {
        get { self[APIReferenceActionKey.self] }
        set { self[APIReferenceActionKey.self] = newValue }
    }
    #endif
}

#if os(iOS)
/// Tab management actions exposed by the focused iPad scene to `IPadCommands`.
/// `id` names the scene that publishes it.
struct IPadTabCommands {
    var id: UUID
    var canClose: Bool
    var canCycle: Bool
    var canCreateConsole: Bool
    var newTab: () -> Void
    var newNotebook: () -> Void
    var newConsole: () -> Void
    var closeTab: () -> Void
    var nextTab: () -> Void
    var previousTab: () -> Void
}

/// Whether the File menu has New Tab and Close Tab (#1456). On the iPad
/// always: Close Tab must hold ⌘W even while the scene's focused tab commands
/// haven't reached the menus (#1348), or the system's Close Window takes the
/// key and ends the app. Elsewhere (the iPhone, which has no tabs) only
/// while a scene publishes them.
enum IPadTabMenu {
    static func shown(focused: IPadTabCommands?, isPad: Bool) -> Bool {
        isPad || focused != nil
    }
}

extension IPadTabCommands: Equatable {
    // Same shape as `APIReferenceAction`, which stayed stuck disabled until it
    // was `Equatable` (#1159), so the tab items get the same treatment (#1164).
    // Commands from one scene are equal while the state read from them is:
    // `canCreateConsole` (New DuckDB Console's `.disabled(...)` in
    // IPadChrome.swift), `canCycle` (the tab cycling items' disabled state off
    // the iPad; on the iPad they are never disabled, #1456) and `canClose`
    // (the palette's `iPadMenuState`; Close Tab itself is never disabled,
    // #1241). So a body pass's new closures don't count as a change; when
    // that state changes, or another scene's commands arrive, they differ and
    // the items refresh. Closures can't be compared, so they are left out,
    // and they must read live state when run rather than capture values
    // computed in the body.
    static func == (lhs: IPadTabCommands, rhs: IPadTabCommands) -> Bool {
        lhs.id == rhs.id
            && lhs.canClose == rhs.canClose
            && lhs.canCycle == rhs.canCycle
            && lhs.canCreateConsole == rhs.canCreateConsole
    }
}

/// Focused scene action for Help › API Reference in the iPadOS menu bar (#423).
/// `id` names the scene that publishes it.
struct APIReferenceAction {
    var id: UUID
    var open: () -> Void
}

extension APIReferenceAction: Equatable {
    // The menu item over this value disables itself while it's nil. In the
    // iPadOS 26 simulator, Help › API Reference stayed disabled after the scene
    // published the action until the value conformed to `Equatable` (#1159).
    // Actions from the same scene are equal (each body pass makes a new closure
    // over the same state); another scene's action differs, so the item takes
    // that scene's closure.
    static func == (lhs: APIReferenceAction, rhs: APIReferenceAction) -> Bool { lhs.id == rhs.id }
}

private struct APIReferenceActionKey: FocusedValueKey {
    typealias Value = APIReferenceAction
}
#endif

#if os(macOS)
/// The front window's place and its folder as its own server knows it (a
/// machine's path for a machine's window), for File > New Notebook and
/// Open Recent (#740).
struct WindowScope: Equatable {
    var place: Place
    var serverFolder: String
}

/// Focused scene action for Help › API Reference on the Mac (#1160): the
/// main window that publishes it opens the reference in its own tab, and the
/// dedicated window is kept for when no notebook window is open. `id` names
/// the window, so a new body pass does not look like a new action.
struct ReferenceTabAction {
    var id: UUID
    var open: () -> Void
}

extension ReferenceTabAction: Equatable {
    static func == (lhs: ReferenceTabAction, rhs: ReferenceTabAction) -> Bool { lhs.id == rhs.id }
}

extension WindowScope {
    /// The terminal a new one in this window opens (#858), which the place
    /// decides: a shell on this Mac, or on the machine the window shows. It
    /// starts in the folder of the notebook the window shows, when the page
    /// has one, else in the folder the window is on; both are paths on the
    /// window's server. Nil for a machine whose remote is gone or has no
    /// server.
    func terminalTarget(notebook: String?, remotes: [Remote], thisMacRoot: URL? = nil) -> TerminalTarget? {
        place.terminalTarget(
            notebook: notebook, fallbackFolder: serverFolder, remotes: remotes, thisMacRoot: thisMacRoot)
    }
}
#endif
