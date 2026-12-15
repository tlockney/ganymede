/// Which of the iPad toolbar's notebook-only items show (#1337). The
/// reference tab (`showsNotebookControls` false) shows none of them; a
/// pure value so a unit test fails when one of these guards goes. It sits
/// in its own file because the unit test targets don't build
/// `IPadToolbar.swift`, whose views need `AppModel`, `JournalViewPicker`,
/// `RunMenuItems` and other app views.
struct IPadToolbarNotebookItems: Equatable {
    /// The Trust Notebook button.
    var trust: Bool
    /// The Notebook Access button.
    var access: Bool
    /// The Notebook | Journal picker.
    var journalPicker: Bool
    /// The More menu's Keyboard Shortcuts item.
    var keyboardShortcuts: Bool

    init(
        showsNotebookControls: Bool,
        isCompact: Bool,
        isEditorActive: Bool,
        trusted: Bool,
        accessWanted: [String]?,
        showsJournalPicker: Bool,
        hasNotebook: Bool
    ) {
        trust = showsNotebookControls && !isCompact && !trusted
        access = showsNotebookControls && !isCompact && !(accessWanted ?? []).isEmpty
        journalPicker = showsJournalPicker && showsNotebookControls
        keyboardShortcuts = !isEditorActive && showsNotebookControls && hasNotebook
    }
}
