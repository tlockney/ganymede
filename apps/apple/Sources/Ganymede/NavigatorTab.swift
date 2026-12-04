import SwiftUI

/// The sidebar's navigator tabs: the Mac's (#246, #879) and the iPad's
/// (#251).
enum NavigatorTab: String, CaseIterable, Identifiable {
    case files, search, running, outline, find, recents, journals, reference

    var id: String { rawValue }

    var title: String {
        switch self {
        case .files: "Files"
        case .search: "Search"
        case .running: "Running"
        case .journals: "Journals"
        case .outline: "Outline"
        case .find: "Find"
        case .recents: "Recents"
        case .reference: "Reference"
        }
    }

    var symbol: String {
        switch self {
        case .files: "folder"
        case .search: "magnifyingglass"
        case .running: "bolt"
        case .journals: "text.book.closed"
        case .outline: "list.bullet.indent"
        case .find: "magnifyingglass"
        case .recents: "clock"
        case .reference: "books.vertical"
        }
    }

    /// Shortcut digit in tab order: `⌥⌘1`–`⌥⌘7` on Mac (freeing `⌘1`–`⌘9`
    /// for workspace tabs, #905) and `⌘1`–`⌘6` on iPad; Journals takes 6 and
    /// the Mac's Reference takes 7, so no existing key moves.
    var shortcut: KeyEquivalent {
        switch self {
        case .files: "1"
        case .search: "2"
        case .running: "3"
        case .outline: "4"
        case .find: "2"
        case .recents: "5"
        case .journals: "6"
        case .reference: "7"
        }
    }

    /// Shortcut modifiers per platform: `⌥⌘` on Mac (#905), `⌘` on iPad.
    static func shortcutModifiers(for platform: SidebarPlatform = NavigatorTab.platform) -> EventModifiers {
        switch platform {
        case .mac: [.command, .option]
        case .iPad: .command
        }
    }

    /// The tab's tooltip (#873, #905): its name and the key that shows it, as
    /// `"Files (⌥⌘1)"` on Mac and `"Files (⌘1)"` on iPad.
    func help(for platform: SidebarPlatform = NavigatorTab.platform) -> String {
        let prefix = platform == .mac ? "⌥⌘" : "⌘"
        return "\(title) (\(prefix)\(String(shortcut.character)))"
    }

    var help: String { help(for: Self.platform) }

    /// What the Running tab's accessibility value says (#873): "2 running",
    /// or nothing while nothing runs.
    static func runningValue(_ count: Int) -> String {
        count > 0 ? "\(count) running" : ""
    }

    /// The platform whose sidebar this is (#879, #905): Mac uses `⌥⌘`
    /// shortcuts while iPad uses `⌘`.
    enum SidebarPlatform {
        case mac, iPad
    }

    /// The running app's own.
    static var platform: SidebarPlatform {
        #if os(macOS)
        .mac
        #else
        .iPad
        #endif
    }

    /// The tabs a window of `place` shows (#758, #879): Find replaces the
    /// old separate Search and Outline tabs on both Mac and iPad; every tab,
    /// but not Recents for a machine, whose notebooks aren't in them
    /// (`Place.indexesLocally`). Journals is for every place. The Reference
    /// index is the Mac's alone for now (#1160): the iPad and iPhone take it
    /// in a later step, so it is appended last only for `.mac`.
    static func tabs(for place: Place, on platform: SidebarPlatform = NavigatorTab.platform) -> [NavigatorTab] {
        let recents: [NavigatorTab] = place.indexesLocally ? [.recents] : []
        let reference: [NavigatorTab] = platform == .mac ? [.reference] : []
        return [.files, .find, .running] + recents + [.journals] + reference
    }

    /// The tab a window shows (#879): `stored` while it has it; a stored
    /// Search or Outline maps to Find; else Files.
    static func shown(_ stored: NavigatorTab, in tabs: [NavigatorTab]) -> NavigatorTab {
        if tabs.contains(stored) { return stored }
        if tabs.contains(.find), stored == .search || stored == .outline { return .find }
        return .files
    }

    /// Whether the journals are wanted now (#758): the iPad's (`tabbed`)
    /// Journals tab shows, or the iPhone's list does (its Journals
    /// section). Either stops while the list is hidden (`listShown`); the
    /// iPad's also while its split view's sidebar column is (`columnShown`,
    /// #762), since a collapsed column stays in the view tree.
    static func showsJournals(tabbed: Bool, tab: NavigatorTab, listShown: Bool, columnShown: Bool) -> Bool {
        tabbed ? listShown && columnShown && tab == .journals : listShown
    }

    /// Whether the iPad's split view shows its sidebar column (#762):
    /// not when collapsed to the notebook, nor in portrait's `.automatic`,
    /// which shows the notebook alone. A compact window (Split View,
    /// Slide Over, a narrow window) makes the split view one stack, where
    /// the sidebar's own appear and disappear (`listShown`) say whether it
    /// shows, so the column counts as shown there.
    static func sidebarColumnShown(_ columns: SidebarColumns, portrait: Bool, compact: Bool) -> Bool {
        switch columns {
        case .hidden: compact
        case .automatic: compact || !portrait
        case .shown: true
        }
    }
}

/// What the Find tab shows (#879): the open notebook's outline while its
/// field is empty, else the notebook's matches and then the folder's files.
/// Pure, so the view's sections are tested without a window.
enum FindLayout {
    enum Section: Equatable {
        case outline, notebook, files
    }

    /// What the list says over no rows (#879): "Searching…" while an
    /// answer is still on its way, else that nothing matched.
    enum Status: Equatable {
        /// Nothing to say: the field is empty, or rows show.
        case none
        /// The page or the files are still being asked.
        case searching
        /// Nothing matched; `stoppedEarly` for a scan of the files that
        /// gave up before it had looked everywhere.
        case nothing(stoppedEarly: Bool)
    }

    /// The trimmed query: what the page is asked to find, and what the
    /// query of its answer (`PageState.notebookFind`) must be to show.
    static func normalized(_ query: String) -> String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The sections, in order: the outline alone while the query is empty;
    /// otherwise the notebook's matches when one is open, then the folder's.
    static func sections(query: String, hasNotebook: Bool) -> [Section] {
        guard !normalized(query).isEmpty else { return [.outline] }
        return (hasNotebook ? [Section.notebook] : []) + [.files]
    }

    /// The page's answer that may show for `query` (#879): nil while it is
    /// another query's, which the page has yet to replace.
    static func answer(for query: String, in find: PageState.NotebookFind?) -> PageState.NotebookFind? {
        guard let find, find.query == normalized(query) else { return nil }
        return find
    }

    /// Whether the page must be asked again (#879): a page loaded again
    /// forgets the query it was asked, as it forgets `inspect-variables`,
    /// so a field with a query is asked again while the answer is gone or
    /// another query's.
    static func shouldReask(query: String, find: PageState.NotebookFind?) -> Bool {
        !normalized(query).isEmpty && answer(for: query, in: find) == nil
    }

    /// The page's file search answer that may show for `query` (iPad Find):
    /// nil while the field is empty or the answer belongs to another query.
    static func fileAnswer(for query: String, in search: PageState.Search?) -> PageState.Search? {
        let trimmed = normalized(query)
        guard !trimmed.isEmpty, let search, normalized(search.query) == trimmed else { return nil }
        return search
    }

    /// Whether the page must be asked for file search results again after a
    /// reload or returning to Find while a query is present.
    static func shouldReaskFiles(query: String, search: PageState.Search?) -> Bool {
        !normalized(query).isEmpty && fileAnswer(for: query, in: search) == nil
    }

    /// Section title for folder/files matches in the Find tab.
    static func filesSectionTitle(folderName: String, multipleRoots: Bool = false) -> String {
        if multipleRoots { return "In all folders" }
        return "In \(folderName.isEmpty ? "/" : folderName)"
    }

    /// Pure presentation flags for the iPad Find tab's non-empty query sections
    /// so every combination of notebook matches, file matches, loading, errors,
    /// and truncation is covered by unit tests.
    struct ResultsPresentation: Equatable {
        var showsNotebookSection: Bool
        var showsFilesSection: Bool
        var showsFilesSearchingRow: Bool
        var showsFilesTruncatedNote: Bool
        var status: Status
        var showsNoMatchesRow: Bool
    }

    static func resultsPresentation(
        query: String,
        hasNotebook: Bool,
        notebookFind: PageState.NotebookFind?,
        fileSearch: PageState.Search?
    ) -> ResultsPresentation {
        let foundNotebook = answer(for: query, in: notebookFind)
        let matchedFiles = fileAnswer(for: query, in: fileSearch)
        let notebookCount = hasNotebook ? (foundNotebook?.matches.count ?? 0) : 0
        let notebookMore = hasNotebook ? (foundNotebook?.more ?? 0) : 0
        let hasNotebookRows = notebookCount > 0 || notebookMore > 0
        let fileCount = matchedFiles?.matches.count ?? 0
        let searchingFiles = matchedFiles?.searching ?? true
        let truncated = matchedFiles?.truncated ?? false
        let hasFileError = matchedFiles?.error != nil
        let status = status(
            query: query,
            hasNotebook: hasNotebook,
            find: notebookFind,
            searchingFiles: searchingFiles,
            fileMatches: fileCount,
            stoppedEarly: truncated
        )
        let showsFilesSearchingRow = searchingFiles && (hasNotebookRows || fileCount > 0)
        let showsFilesTruncatedNote = truncated && (fileCount > 0 || hasNotebookRows)
        let showsFilesSection = fileCount > 0 || showsFilesSearchingRow || hasFileError || showsFilesTruncatedNote
        let showsNoMatchesRow: Bool
        if case .nothing = status, !hasFileError {
            showsNoMatchesRow = true
        } else {
            showsNoMatchesRow = false
        }
        return ResultsPresentation(
            showsNotebookSection: hasNotebookRows,
            showsFilesSection: showsFilesSection,
            showsFilesSearchingRow: showsFilesSearchingRow,
            showsFilesTruncatedNote: showsFilesTruncatedNote,
            status: status,
            showsNoMatchesRow: showsNoMatchesRow
        )
    }

    /// What the list says while it shows no rows (#879): still searching
    /// while the page hasn't answered for the field's query, so "No
    /// matches" doesn't flash before it does. The files' search no longer
    /// speaks for the notebook, whose rows may yet arrive.
    static func status(
        query: String, hasNotebook: Bool, find: PageState.NotebookFind?,
        searchingFiles: Bool, fileMatches: Int, stoppedEarly: Bool
    ) -> Status {
        guard !normalized(query).isEmpty else { return .none }
        let found = answer(for: query, in: find)
        let notebookMatches = hasNotebook ? found?.matches.count ?? 0 : 0
        if notebookMatches > 0 || fileMatches > 0 { return .none }
        if hasNotebook, found == nil { return .searching }
        return searchingFiles ? .searching : .nothing(stoppedEarly: stoppedEarly)
    }
}

/// A scene-level sidebar keyboard shortcut dispatched from `iPadRoot` so
/// `⌘4` and `⌘⇧F` fire even when the `NavigationSplitView` sidebar column is
/// collapsed (#1073).
struct IPadSidebarAction: Equatable {
    let id: UUID
    let tab: NavigatorTab
    let focusFind: Bool
    /// Whether the sidebar column was collapsed when the shortcut fired
    /// (captured before `showIPadSidebar()` mutates `columns`).
    let sidebarWasHidden: Bool

    init(id: UUID = UUID(), tab: NavigatorTab, focusFind: Bool, sidebarWasHidden: Bool = false) {
        self.id = id
        self.tab = tab
        self.focusFind = focusFind
        self.sidebarWasHidden = sidebarWasHidden
    }
}

/// Pure focus-request state machine for the iPad Find field (`⌘⇧F`, #1073):
/// avoids leaving a pending flag stuck when already focused, handles tab
/// switches and collapsed-sidebar reveals cleanly, and clears on `⌘4`, tab
/// switch, focus confirmation, or disappear.
struct IPadFindFocusState: Equatable {
    enum RequestOutcome: Equatable {
        case none
        case focusNow
        case focusDeferred
        case waitForAppear
    }

    private(set) var pending = false

    /// Handles `⌘⇧F`:
    /// - Already on `.find` with column visible and not revealing: focuses immediately (unless already focused).
    /// - Already on `.find` while revealing a collapsed column: defers focus async if `columnShown` already flipped,
    ///   or waits for `columnShown` to become `true`.
    /// - Switching from another tab: marks `pending = true` until `TextField.onAppear` and `columnShown` are ready.
    mutating func requestFocus(
        shownTab: NavigatorTab,
        columnShown: Bool,
        sidebarWasHidden: Bool,
        isFocused: Bool
    ) -> RequestOutcome {
        if shownTab == .find {
            if !sidebarWasHidden && columnShown {
                pending = false
                return isFocused ? .none : .focusNow
            }
            if columnShown {
                pending = false
                return .focusDeferred
            }
            pending = true
            return .none
        }
        pending = true
        return .waitForAppear
    }

    /// Consumes a pending focus request once the field is mounted on `.find`
    /// and the sidebar column is visible.
    mutating func consumeIfReady(shownTab: NavigatorTab, columnShown: Bool) -> Bool {
        guard pending, shownTab == .find, columnShown else { return false }
        pending = false
        return true
    }

    /// Clears any pending focus request.
    mutating func clear() {
        pending = false
    }
}

/// Pure state machine coordinating the iPad Find tab's `find-in-notebook` and
/// file `search` commands across tab switches, query edits, folder/mount
/// changes, page reloads, and sidebar disappearance (#1073).
struct IPadFindSync: Equatable {
    enum NotebookAction: Equatable {
        case none
        case clearImmediately
        case searchAfterDebounce(String)
        case searchImmediately(String)
    }

    enum FileAction: Equatable {
        case none
        case search(String)
        case clearStaleSearch
    }

    private(set) var hasActiveNotebookFind = false

    /// Decides what to do for `find-in-notebook` when `shownTab` or `query` changes.
    mutating func notebookAction(tabbed: Bool, shownTab: NavigatorTab, query: String) -> NotebookAction {
        guard tabbed else { return .none }
        let trimmed = FindLayout.normalized(query)
        guard shownTab == .find, !trimmed.isEmpty else {
            if hasActiveNotebookFind {
                hasActiveNotebookFind = false
                return .clearImmediately
            }
            return .none
        }
        return .searchAfterDebounce(trimmed)
    }

    /// Records that a debounced `find-in-notebook` command was sent (not called
    /// if the debounce sleep was cancelled first).
    mutating func markNotebookFindSent() {
        hasActiveNotebookFind = true
    }

    /// Re-asks `find-in-notebook` when a reloaded page becomes ready.
    mutating func notePageReady(
        tabbed: Bool,
        shownTab: NavigatorTab,
        ready: Bool,
        query: String,
        notebookFind: PageState.NotebookFind?
    ) -> NotebookAction {
        guard tabbed, shownTab == .find, ready,
              FindLayout.shouldReask(query: query, find: notebookFind) else {
            return .none
        }
        hasActiveNotebookFind = true
        return .searchImmediately(FindLayout.normalized(query))
    }

    /// Clears an active notebook find when the sidebar disappears.
    mutating func noteDisappear(tabbed: Bool) -> NotebookAction {
        guard tabbed, hasActiveNotebookFind else { return .none }
        hasActiveNotebookFind = false
        return .clearImmediately
    }

    /// Decides the file-search action when `folder` or `mountsVersion` changes.
    static func fileActionOnScopeChange(
        tabbed: Bool,
        shownTab: NavigatorTab,
        query: String
    ) -> FileAction {
        let trimmed = FindLayout.normalized(query)
        guard !trimmed.isEmpty else { return .none }
        if !tabbed || shownTab == .find {
            return .search(trimmed)
        }
        return .clearStaleSearch
    }

    /// Decides whether switching to a tab must re-ask file search.
    static func fileActionOnTabChange(
        tabbed: Bool,
        shownTab: NavigatorTab,
        query: String,
        search: PageState.Search?
    ) -> FileAction {
        guard tabbed, shownTab == .find,
              FindLayout.shouldReaskFiles(query: query, search: search) else {
            return .none
        }
        return .search(FindLayout.normalized(query))
    }
}

/// The iPad's split view columns, as `ContentView` keeps them (#762).
/// Its own type because `NavigationSplitViewVisibility` can't be told
/// apart by `==` on iPadOS: on the iPad simulator `.automatic ==
/// .detailOnly` held (#772's CI).
enum SidebarColumns: Equatable {
    /// The system's choice: the sidebar in landscape, the notebook alone
    /// in portrait.
    case automatic
    /// The notebook alone (`.detailOnly`).
    case hidden
    /// The sidebar beside the notebook.
    case shown

    /// What the split view is given.
    var visibility: NavigationSplitViewVisibility {
        switch self {
        case .automatic: .automatic
        case .hidden: .detailOnly
        case .shown: .all
        }
    }

    /// What the split view sets when the person shows or hides the
    /// sidebar: `.all` or `.doubleColumn` to show it, `.detailOnly` to
    /// hide it. CI showed `.automatic == .detailOnly` on iPadOS, so
    /// anything but the two that show counts as hidden
    /// (`NavigatorTabTests.testTheSplitViewsShowAndHideAreReadBack`).
    init(_ visibility: NavigationSplitViewVisibility) {
        self = visibility == .all || visibility == .doubleColumn ? .shown : .hidden
    }
}
