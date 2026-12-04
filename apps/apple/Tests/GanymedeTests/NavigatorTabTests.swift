import XCTest

/// The navigator's tabs for a place (#758): the Mac's and the iPad's.
final class NavigatorTabTests: XCTestCase {
    private let id = "3F2B8C1E-AAAA-4BBB-8CCC-0123456789AB"

    func testBothMacAndIPadHaveFindInPlaceOfSearchAndOutline() {
        // Both list the API reference last (#1160).
        XCTAssertEqual(
            NavigatorTab.tabs(for: .thisDevice, on: .mac),
            [.files, .find, .running, .recents, .journals, .reference])
        XCTAssertEqual(
            NavigatorTab.tabs(for: .machine(id), on: .mac),
            [.files, .find, .running, .journals, .reference])
        for platform in [NavigatorTab.SidebarPlatform.mac, .iPad] {
            let tabs = NavigatorTab.tabs(for: .thisDevice, on: platform)
            XCTAssertFalse(tabs.contains(.search), "\(platform)")
            XCTAssertFalse(tabs.contains(.outline), "\(platform)")
        }
        XCTAssertEqual(
            NavigatorTab.tabs(for: .thisDevice, on: .iPad),
            [.files, .find, .running, .recents, .journals, .reference])
        XCTAssertEqual(
            NavigatorTab.tabs(for: .machine(id), on: .iPad),
            [.files, .find, .running, .journals, .reference])
    }

    /// The Reference tab comes last on both (#1160), with its own name, symbol
    /// and key; the iPhone's untabbed list leaves it out.
    func testTheReferenceTabComesLastOnMacAndIPad() {
        XCTAssertEqual(NavigatorTab.tabs(for: .thisDevice, on: .mac).last, .reference)
        XCTAssertEqual(NavigatorTab.tabs(for: .machine(id), on: .mac).last, .reference)
        XCTAssertEqual(NavigatorTab.tabs(for: .thisDevice, on: .iPad).last, .reference)
        XCTAssertEqual(NavigatorTab.tabs(for: .machine(id), on: .iPad).last, .reference)

        XCTAssertEqual(NavigatorTab.reference.title, "Reference")
        XCTAssertEqual(NavigatorTab.reference.symbol, "books.vertical")
        XCTAssertEqual(NavigatorTab.reference.shortcut, "7")
        XCTAssertEqual(NavigatorTab.reference.help(for: .mac), "Reference (⌥⌘7)")
        XCTAssertEqual(NavigatorTab.reference.help(for: .iPad), "Reference (⌘7)")
    }

    func testAMachineHasNoRecents() {
        for platform in [NavigatorTab.SidebarPlatform.mac, .iPad] {
            XCTAssertFalse(NavigatorTab.tabs(for: .machine(id), on: platform).contains(.recents), "\(platform)")
        }
    }

    func testAStoredSearchOrOutlineShowsAsFindOnMacAndIPad() {
        for platform in [NavigatorTab.SidebarPlatform.mac, .iPad] {
            let tabs = NavigatorTab.tabs(for: .thisDevice, on: platform)
            XCTAssertEqual(NavigatorTab.shown(.search, in: tabs), .find, "\(platform)")
            XCTAssertEqual(NavigatorTab.shown(.outline, in: tabs), .find, "\(platform)")
            XCTAssertEqual(NavigatorTab.shown(.files, in: tabs), .files, "\(platform)")
            // A machine's window has no Recents: the stored tab falls back to Files.
            XCTAssertEqual(
                NavigatorTab.shown(.recents, in: NavigatorTab.tabs(for: .machine(id), on: platform)),
                .files, "\(platform)")
        }
    }

    /// The Find tab's sections (#879).
    func testFindShowsTheOutlineUntilTheFieldHasAQuery() {
        XCTAssertEqual(FindLayout.sections(query: "", hasNotebook: true), [.outline])
        XCTAssertEqual(FindLayout.sections(query: "  \n ", hasNotebook: true), [.outline])
        XCTAssertEqual(FindLayout.sections(query: "plume", hasNotebook: true), [.notebook, .files])
        XCTAssertEqual(FindLayout.sections(query: "plume", hasNotebook: false), [.files])
        XCTAssertEqual(FindLayout.normalized("  plume  "), "plume")
    }

    /// The page's answer (#879): only the field's own query's may show.
    func testAFindAnswerShowsOnlyUnderItsOwnQuery() {
        let plume = find("plume", cells: [1])
        XCTAssertEqual(FindLayout.answer(for: "  plume ", in: plume), plume)
        XCTAssertNil(FindLayout.answer(for: "volcano", in: plume))
        XCTAssertNil(FindLayout.answer(for: "plume", in: nil))
        XCTAssertNil(FindLayout.answer(for: "  ", in: plume), "an empty field shows the outline")
    }

    /// A page loaded again forgets what it was asked, as it forgets
    /// `inspect-variables`: the field's query goes to it again.
    func testAPageLoadedAgainIsAskedTheFieldsQueryAgain() {
        XCTAssertFalse(FindLayout.shouldReask(query: "  plume  ", find: find("plume", cells: [1])))
        XCTAssertFalse(FindLayout.shouldReask(query: "", find: nil))
        XCTAssertFalse(FindLayout.shouldReask(query: " \n ", find: find("plume", cells: [1])))
        // The reloaded page's state has no answer; nor has one that still
        // has to answer a newer query.
        XCTAssertTrue(FindLayout.shouldReask(query: "plume", find: nil))
        XCTAssertTrue(FindLayout.shouldReask(query: "plume", find: find("volcano", cells: [])))
    }

    func testFileSearchAnswerMatchesNormalizedQueryAndSectionTitles() {
        let plume = PageState.Search(
            query: "plume", matches: [], searching: false, truncated: false, error: nil, opensFiles: true)
        let paddedPlume = PageState.Search(
            query: "  plume \n", matches: [], searching: false, truncated: false, error: nil, opensFiles: true)
        let blankSearch = PageState.Search(
            query: "  ", matches: [], searching: false, truncated: false, error: nil, opensFiles: true)
        XCTAssertEqual(FindLayout.fileAnswer(for: "  plume ", in: plume), plume)
        XCTAssertEqual(FindLayout.fileAnswer(for: "plume", in: paddedPlume), paddedPlume)
        XCTAssertNil(FindLayout.fileAnswer(for: "volcano", in: plume))
        XCTAssertNil(FindLayout.fileAnswer(for: "plume", in: nil))
        XCTAssertNil(FindLayout.fileAnswer(for: "  ", in: plume))
        XCTAssertNil(FindLayout.fileAnswer(for: "  ", in: blankSearch), "empty query must never match blank search")

        XCTAssertFalse(FindLayout.shouldReaskFiles(query: "", search: nil))
        XCTAssertFalse(FindLayout.shouldReaskFiles(query: "  plume  ", search: plume))
        XCTAssertFalse(FindLayout.shouldReaskFiles(query: "plume", search: paddedPlume))
        XCTAssertTrue(FindLayout.shouldReaskFiles(query: "plume", search: nil))
        XCTAssertTrue(FindLayout.shouldReaskFiles(query: "volcano", search: plume))

        XCTAssertEqual(FindLayout.filesSectionTitle(folderName: "Ganymede"), "In Ganymede")
        XCTAssertEqual(FindLayout.filesSectionTitle(folderName: ""), "In /")
        XCTAssertEqual(FindLayout.filesSectionTitle(folderName: "Ganymede", multipleRoots: true), "In all folders")
    }

    func testResultsPresentationCoordinatesNotebookAndFileSections() {
        let nbMatch = find("plume", cells: [1])
        let nbMoreOnly = PageState.NotebookFind(query: "plume", matches: [], more: 3)
        let nbEmpty = find("plume", cells: [])
        let fileMatch = PageState.Search.Match(path: "io.ipynb", name: "io.ipynb", type: "notebook", snippet: nil)

        // Both still searching -> one Searching status row, no empty sections.
        let bothPending = FindLayout.resultsPresentation(
            query: "plume", hasNotebook: true, notebookFind: nil, fileSearch: nil)
        XCTAssertFalse(bothPending.showsNotebookSection)
        XCTAssertFalse(bothPending.showsFilesSection)
        XCTAssertEqual(bothPending.status, .searching)
        XCTAssertFalse(bothPending.showsNoMatchesRow)

        // No notebook open with a stale notebookFind -> ignore notebookFind completely.
        let staleNotebookWithNoNotebook = FindLayout.resultsPresentation(
            query: "plume",
            hasNotebook: false,
            notebookFind: nbMatch,
            fileSearch: PageState.Search(
                query: "plume", matches: [], searching: false, truncated: false, error: nil, opensFiles: true)
        )
        XCTAssertFalse(staleNotebookWithNoNotebook.showsNotebookSection)
        XCTAssertFalse(staleNotebookWithNoNotebook.showsFilesSection)
        XCTAssertEqual(staleNotebookWithNoNotebook.status, .nothing(stoppedEarly: false))
        XCTAssertTrue(staleNotebookWithNoNotebook.showsNoMatchesRow)

        let staleMoreWithNoNotebook = FindLayout.resultsPresentation(
            query: "plume", hasNotebook: false, notebookFind: nbMoreOnly, fileSearch: nil)
        XCTAssertFalse(staleMoreWithNoNotebook.showsNotebookSection)
        XCTAssertEqual(staleMoreWithNoNotebook.status, .searching)

        // Notebook matches arrived while file search is still in flight -> show notebook + searching files section.
        let nbReadyFilesPending = FindLayout.resultsPresentation(
            query: "plume", hasNotebook: true, notebookFind: nbMatch, fileSearch: nil)
        XCTAssertTrue(nbReadyFilesPending.showsNotebookSection)
        XCTAssertTrue(nbReadyFilesPending.showsFilesSection)
        XCTAssertTrue(nbReadyFilesPending.showsFilesSearchingRow)
        XCTAssertEqual(nbReadyFilesPending.status, .none)

        // Notebook matches arrived and file search finished empty -> hide files section completely.
        let nbReadyFilesEmpty = FindLayout.resultsPresentation(
            query: "plume",
            hasNotebook: true,
            notebookFind: nbMatch,
            fileSearch: PageState.Search(
                query: "plume", matches: [], searching: false, truncated: false, error: nil, opensFiles: true)
        )
        XCTAssertTrue(nbReadyFilesEmpty.showsNotebookSection)
        XCTAssertFalse(nbReadyFilesEmpty.showsFilesSection)
        XCTAssertFalse(nbReadyFilesEmpty.showsFilesSearchingRow)
        XCTAssertFalse(nbReadyFilesEmpty.showsFilesTruncatedNote)
        XCTAssertEqual(nbReadyFilesEmpty.status, .none)
        XCTAssertFalse(nbReadyFilesEmpty.showsNoMatchesRow)

        // Progressive content search: filename/early matches arrived with searching == true and no notebook matches.
        for hasNotebook in [false, true] {
            let progressiveFiles = FindLayout.resultsPresentation(
                query: "plume",
                hasNotebook: hasNotebook,
                notebookFind: hasNotebook ? nbEmpty : nil,
                fileSearch: PageState.Search(
                    query: "plume", matches: [fileMatch], searching: true, truncated: false, error: nil, opensFiles: true)
            )
            XCTAssertFalse(progressiveFiles.showsNotebookSection)
            XCTAssertTrue(progressiveFiles.showsFilesSection)
            XCTAssertTrue(progressiveFiles.showsFilesSearchingRow)
            XCTAssertEqual(progressiveFiles.status, .none)
            XCTAssertFalse(progressiveFiles.showsNoMatchesRow)
        }

        // Notebook empty, file search returned error -> show files error section, suppress "No matches".
        let fileErrored = FindLayout.resultsPresentation(
            query: "plume",
            hasNotebook: true,
            notebookFind: nbEmpty,
            fileSearch: PageState.Search(
                query: "plume", matches: [], searching: false, truncated: false, error: "offline", opensFiles: true)
        )
        XCTAssertFalse(fileErrored.showsNotebookSection)
        XCTAssertTrue(fileErrored.showsFilesSection)
        XCTAssertFalse(fileErrored.showsNoMatchesRow)

        // Both empty and truncated -> single "No matches in the files searched" row, no duplicate truncated note.
        let emptyTruncated = FindLayout.resultsPresentation(
            query: "plume",
            hasNotebook: true,
            notebookFind: nbEmpty,
            fileSearch: PageState.Search(
                query: "plume", matches: [], searching: false, truncated: true, error: nil, opensFiles: true)
        )
        XCTAssertFalse(emptyTruncated.showsFilesSection)
        XCTAssertFalse(emptyTruncated.showsFilesTruncatedNote)
        XCTAssertEqual(emptyTruncated.status, .nothing(stoppedEarly: true))
        XCTAssertTrue(emptyTruncated.showsNoMatchesRow)

        // File matches with truncation -> show files section and truncated note.
        let filesTruncated = FindLayout.resultsPresentation(
            query: "plume",
            hasNotebook: true,
            notebookFind: nbEmpty,
            fileSearch: PageState.Search(
                query: "plume", matches: [fileMatch], searching: false, truncated: true, error: nil, opensFiles: true)
        )
        XCTAssertFalse(filesTruncated.showsNotebookSection)
        XCTAssertTrue(filesTruncated.showsFilesSection)
        XCTAssertTrue(filesTruncated.showsFilesTruncatedNote)
        XCTAssertEqual(filesTruncated.status, .none)
        XCTAssertFalse(filesTruncated.showsNoMatchesRow)

        // Notebook matches with empty truncated file scan -> keep files section so truncation is still reported.
        let nbReadyFilesTruncated = FindLayout.resultsPresentation(
            query: "plume",
            hasNotebook: true,
            notebookFind: nbMatch,
            fileSearch: PageState.Search(
                query: "plume", matches: [], searching: false, truncated: true, error: nil, opensFiles: true)
        )
        XCTAssertTrue(nbReadyFilesTruncated.showsNotebookSection)
        XCTAssertTrue(nbReadyFilesTruncated.showsFilesSection)
        XCTAssertTrue(nbReadyFilesTruncated.showsFilesTruncatedNote)
        XCTAssertEqual(nbReadyFilesTruncated.status, .none)
    }

    func testIPadFindFocusStateAvoidsStickingAndHandlesCollapsedSidebar() {
        var focus = IPadFindFocusState()

        // Already on Find, column visible, already focused -> no-op and clears any prior pending flag.
        _ = focus.requestFocus(shownTab: .files, columnShown: true, sidebarWasHidden: false, isFocused: false)
        XCTAssertTrue(focus.pending)
        XCTAssertEqual(
            focus.requestFocus(shownTab: .find, columnShown: true, sidebarWasHidden: false, isFocused: true),
            .none)
        XCTAssertFalse(focus.pending)
        XCTAssertFalse(focus.consumeIfReady(shownTab: .find, columnShown: true))

        // Already on Find, column visible, unfocused -> focuses immediately and clears any prior pending flag.
        _ = focus.requestFocus(shownTab: .files, columnShown: true, sidebarWasHidden: false, isFocused: false)
        XCTAssertTrue(focus.pending)
        XCTAssertEqual(
            focus.requestFocus(shownTab: .find, columnShown: true, sidebarWasHidden: false, isFocused: false),
            .focusNow)
        XCTAssertFalse(focus.pending)

        // Already on Find with column not yet visible (even if sidebarWasHidden is false) -> waits for columnShown.
        XCTAssertEqual(
            focus.requestFocus(shownTab: .find, columnShown: false, sidebarWasHidden: false, isFocused: false),
            .none)
        XCTAssertTrue(focus.pending)
        XCTAssertFalse(focus.consumeIfReady(shownTab: .find, columnShown: false))
        XCTAssertTrue(focus.pending)
        XCTAssertTrue(focus.consumeIfReady(shownTab: .find, columnShown: true))
        XCTAssertFalse(focus.pending)

        // Switching from Files while column is visible -> waits for TextField.onAppear, consumes once.
        XCTAssertEqual(
            focus.requestFocus(shownTab: .files, columnShown: true, sidebarWasHidden: false, isFocused: false),
            .waitForAppear)
        XCTAssertTrue(focus.pending)
        XCTAssertFalse(focus.consumeIfReady(shownTab: .files, columnShown: true))
        XCTAssertTrue(focus.pending)
        XCTAssertTrue(focus.consumeIfReady(shownTab: .find, columnShown: true))
        XCTAssertFalse(focus.pending)
        XCTAssertFalse(focus.consumeIfReady(shownTab: .find, columnShown: true))

        // Already on Find with sidebar collapsed when column hasn't flipped yet -> waits until columnShown becomes true.
        XCTAssertEqual(
            focus.requestFocus(shownTab: .find, columnShown: false, sidebarWasHidden: true, isFocused: false),
            .none)
        XCTAssertTrue(focus.pending)
        XCTAssertFalse(focus.consumeIfReady(shownTab: .find, columnShown: false))
        XCTAssertTrue(focus.consumeIfReady(shownTab: .find, columnShown: true))
        XCTAssertFalse(focus.pending)

        // Already on Find while sidebar was hidden and SwiftUI already flipped columnShown -> deferred focus and clears pending.
        _ = focus.requestFocus(shownTab: .files, columnShown: false, sidebarWasHidden: true, isFocused: false)
        XCTAssertTrue(focus.pending)
        XCTAssertEqual(
            focus.requestFocus(shownTab: .find, columnShown: true, sidebarWasHidden: true, isFocused: false),
            .focusDeferred)
        XCTAssertFalse(focus.pending)

        // Clear cancels a pending focus request (e.g. ⌘4, tab tap, disappear).
        _ = focus.requestFocus(shownTab: .files, columnShown: false, sidebarWasHidden: true, isFocused: false)
        XCTAssertTrue(focus.pending)
        focus.clear()
        XCTAssertFalse(focus.pending)
        XCTAssertFalse(focus.consumeIfReady(shownTab: .find, columnShown: true))
    }

    func testIPadFindSyncTracksNotebookAndFileLifecycle() {
        var sync = IPadFindSync()

        // iPhone (!tabbed) never sends find-in-notebook commands.
        XCTAssertEqual(sync.notebookAction(tabbed: false, shownTab: .find, query: "plume"), .none)
        XCTAssertEqual(sync.noteDisappear(tabbed: false), .none)
        XCTAssertEqual(
            sync.notePageReady(tabbed: false, shownTab: .find, ready: true, query: "plume", notebookFind: nil),
            .none)
        XCTAssertFalse(sync.hasActiveNotebookFind)

        // Blank/whitespace queries on Find while inactive do not search or clear.
        XCTAssertEqual(sync.notebookAction(tabbed: true, shownTab: .find, query: ""), .none)
        XCTAssertEqual(sync.notebookAction(tabbed: true, shownTab: .find, query: "  \n"), .none)
        XCTAssertFalse(sync.hasActiveNotebookFind)

        // Cancelled debounce before send does not trigger a spurious clear on tab switch or disappear.
        XCTAssertEqual(sync.notebookAction(tabbed: true, shownTab: .find, query: "  plume "), .searchAfterDebounce("plume"))
        XCTAssertFalse(sync.hasActiveNotebookFind)
        XCTAssertEqual(sync.notebookAction(tabbed: true, shownTab: .files, query: "plume"), .none)
        XCTAssertEqual(sync.noteDisappear(tabbed: true), .none)

        // Once sent, clearing the field on Find emits clearImmediately once.
        XCTAssertEqual(sync.notebookAction(tabbed: true, shownTab: .find, query: "plume"), .searchAfterDebounce("plume"))
        sync.markNotebookFindSent()
        XCTAssertTrue(sync.hasActiveNotebookFind)
        XCTAssertEqual(sync.notebookAction(tabbed: true, shownTab: .find, query: "   "), .clearImmediately)
        XCTAssertFalse(sync.hasActiveNotebookFind)
        XCTAssertEqual(sync.notebookAction(tabbed: true, shownTab: .find, query: ""), .none)

        // Once sent, leaving Find also emits clearImmediately once, while !tabbed is a no-op even if active.
        XCTAssertEqual(sync.notebookAction(tabbed: true, shownTab: .find, query: "plume"), .searchAfterDebounce("plume"))
        sync.markNotebookFindSent()
        XCTAssertTrue(sync.hasActiveNotebookFind)
        XCTAssertEqual(sync.notebookAction(tabbed: false, shownTab: .files, query: ""), .none)
        XCTAssertTrue(sync.hasActiveNotebookFind)
        XCTAssertEqual(sync.notebookAction(tabbed: true, shownTab: .files, query: "plume"), .clearImmediately)
        XCTAssertFalse(sync.hasActiveNotebookFind)
        XCTAssertEqual(sync.notebookAction(tabbed: true, shownTab: .files, query: "plume"), .none)

        // Reload while on Find re-asks immediately when answer is missing or stale, not when current, blank, or not ready.
        XCTAssertEqual(
            sync.notePageReady(tabbed: true, shownTab: .find, ready: false, query: "plume", notebookFind: nil),
            .none)
        XCTAssertEqual(
            sync.notePageReady(tabbed: true, shownTab: .files, ready: true, query: "plume", notebookFind: nil),
            .none)
        XCTAssertEqual(
            sync.notePageReady(tabbed: true, shownTab: .find, ready: true, query: "  ", notebookFind: nil),
            .none)
        XCTAssertEqual(
            sync.notePageReady(tabbed: true, shownTab: .find, ready: true, query: "plume", notebookFind: find("plume", cells: [0])),
            .none)
        XCTAssertFalse(sync.hasActiveNotebookFind)
        XCTAssertEqual(
            sync.notePageReady(tabbed: true, shownTab: .find, ready: true, query: "  plume ", notebookFind: find("other", cells: [0])),
            .searchImmediately("plume"))
        XCTAssertTrue(sync.hasActiveNotebookFind)
        XCTAssertEqual(
            sync.notePageReady(tabbed: true, shownTab: .find, ready: true, query: "  plume ", notebookFind: nil),
            .searchImmediately("plume"))
        XCTAssertTrue(sync.hasActiveNotebookFind)

        // Sidebar disappear clears active notebook find only when tabbed, and only once.
        XCTAssertEqual(sync.noteDisappear(tabbed: false), .none)
        XCTAssertTrue(sync.hasActiveNotebookFind)
        XCTAssertEqual(sync.noteDisappear(tabbed: true), .clearImmediately)
        XCTAssertFalse(sync.hasActiveNotebookFind)
        XCTAssertEqual(sync.noteDisappear(tabbed: true), .none)

        // File search on folder/mount scope changes: runs when on Find or iPhone, clears stale search off Find, skips blank.
        XCTAssertEqual(IPadFindSync.fileActionOnScopeChange(tabbed: true, shownTab: .find, query: "  "), .none)
        XCTAssertEqual(IPadFindSync.fileActionOnScopeChange(tabbed: true, shownTab: .files, query: "  "), .none)
        XCTAssertEqual(IPadFindSync.fileActionOnScopeChange(tabbed: false, shownTab: .files, query: "  "), .none)
        XCTAssertEqual(IPadFindSync.fileActionOnScopeChange(tabbed: true, shownTab: .find, query: " io "), .search("io"))
        XCTAssertEqual(IPadFindSync.fileActionOnScopeChange(tabbed: false, shownTab: .files, query: " io "), .search("io"))
        XCTAssertEqual(IPadFindSync.fileActionOnScopeChange(tabbed: true, shownTab: .files, query: "io"), .clearStaleSearch)

        // Returning to Find re-asks file search only when stale or missing for a non-blank query.
        let ioSearch = PageState.Search(
            query: "io", matches: [], searching: false, truncated: false, error: nil, opensFiles: true)
        let otherSearch = PageState.Search(
            query: "europa", matches: [], searching: false, truncated: false, error: nil, opensFiles: true)
        XCTAssertEqual(IPadFindSync.fileActionOnTabChange(tabbed: true, shownTab: .files, query: "io", search: nil), .none)
        XCTAssertEqual(IPadFindSync.fileActionOnTabChange(tabbed: false, shownTab: .find, query: "io", search: nil), .none)
        XCTAssertEqual(IPadFindSync.fileActionOnTabChange(tabbed: true, shownTab: .find, query: "  ", search: nil), .none)
        XCTAssertEqual(IPadFindSync.fileActionOnTabChange(tabbed: true, shownTab: .find, query: "io", search: ioSearch), .none)
        XCTAssertEqual(IPadFindSync.fileActionOnTabChange(tabbed: true, shownTab: .find, query: " io ", search: otherSearch), .search("io"))
        XCTAssertEqual(IPadFindSync.fileActionOnTabChange(tabbed: true, shownTab: .find, query: " io ", search: nil), .search("io"))
    }

    /// What the list says over no rows (#879): "No matches" waits for the
    /// page, which may still have rows to send.
    func testTheListSaysSearchingUntilTheNotebookHasAnswered() {
        let nothing = find("plume", cells: [])
        let row = find("plume", cells: [2])
        // An empty field shows the outline: nothing to say.
        XCTAssertEqual(status(query: "  ", hasNotebook: true, find: nil, searchingFiles: true), .none)
        // The page hasn't answered for this query yet.
        XCTAssertEqual(status(query: "plume", hasNotebook: true, find: nil, searchingFiles: false), .searching)
        XCTAssertEqual(
            status(query: "plume", hasNotebook: true, find: find("volcano", cells: []), searchingFiles: false),
            .searching, "another query's answer")
        // Files that matched are rows, so nothing is said over them.
        XCTAssertEqual(status(query: "plume", hasNotebook: true, find: nil, searchingFiles: false, fileMatches: 2), .none)
        XCTAssertEqual(status(query: "plume", hasNotebook: true, find: row, searchingFiles: true), .none)
        // Answered with nothing, and the files still going: still searching.
        XCTAssertEqual(status(query: "plume", hasNotebook: true, find: nothing, searchingFiles: true), .searching)
        XCTAssertEqual(status(query: "plume", hasNotebook: true, find: nothing, searchingFiles: false), .nothing(stoppedEarly: false))
        XCTAssertEqual(
            status(query: "plume", hasNotebook: false, find: nil, searchingFiles: false, stoppedEarly: true),
            .nothing(stoppedEarly: true), "no notebook: the files alone answer")
    }

    /// The page's answer for `query`, matching the cells in `cells`.
    private func find(_ query: String, cells: [Int]) -> PageState.NotebookFind {
        PageState.NotebookFind(
            query: query,
            matches: cells.map { .init(cell: $0, heading: nil, snippet: "plume") }, more: 0)
    }

    private func status(
        query: String, hasNotebook: Bool, find: PageState.NotebookFind?,
        searchingFiles: Bool, fileMatches: Int = 0, stoppedEarly: Bool = false
    ) -> FindLayout.Status {
        FindLayout.status(
            query: query, hasNotebook: hasNotebook, find: find,
            searchingFiles: searchingFiles, fileMatches: fileMatches, stoppedEarly: stoppedEarly)
    }

    func testJournalsIsInEveryPlacesTabs() {
        for place in [Place.thisDevice, .machine(id)] {
            XCTAssertTrue(NavigatorTab.tabs(for: place).contains(.journals), "\(place)")
        }
    }

    // MARK: Journals poll (#762)

    func testTheIPadPollsJournalsOnlyOnItsTabWithTheSidebarAndColumnShown() {
        XCTAssertTrue(NavigatorTab.showsJournals(tabbed: true, tab: .journals, listShown: true, columnShown: true))
        XCTAssertFalse(
            NavigatorTab.showsJournals(tabbed: true, tab: .journals, listShown: true, columnShown: false),
            "column collapsed")
        XCTAssertFalse(
            NavigatorTab.showsJournals(tabbed: true, tab: .journals, listShown: false, columnShown: true),
            "sidebar gone")
        XCTAssertFalse(NavigatorTab.showsJournals(tabbed: true, tab: .files, listShown: true, columnShown: true))
    }

    func testTheIPhonePollsJournalsWhileItsListShowsWhateverTheTabOrColumn() {
        for tab in NavigatorTab.allCases {
            for column in [true, false] {
                XCTAssertTrue(
                    NavigatorTab.showsJournals(tabbed: false, tab: tab, listShown: true, columnShown: column), "\(tab)")
                XCTAssertFalse(
                    NavigatorTab.showsJournals(tabbed: false, tab: tab, listShown: false, columnShown: column), "\(tab)")
            }
        }
    }

    func testTheIPadsSidebarColumnIsHiddenWhenCollapsedOrAutomaticInPortrait() {
        XCTAssertFalse(NavigatorTab.sidebarColumnShown(.hidden, portrait: false, compact: false))
        XCTAssertFalse(NavigatorTab.sidebarColumnShown(.hidden, portrait: true, compact: false))
        XCTAssertFalse(NavigatorTab.sidebarColumnShown(.automatic, portrait: true, compact: false))
        XCTAssertTrue(NavigatorTab.sidebarColumnShown(.automatic, portrait: false, compact: false))
        XCTAssertTrue(NavigatorTab.sidebarColumnShown(.shown, portrait: true, compact: false))
        XCTAssertTrue(NavigatorTab.sidebarColumnShown(.shown, portrait: false, compact: false))
    }

    func testACompactIPadWindowLeavesItToTheSidebar() {
        // One stack: the sidebar's own appear and disappear say whether it shows.
        XCTAssertTrue(NavigatorTab.sidebarColumnShown(.hidden, portrait: true, compact: true))
        XCTAssertTrue(NavigatorTab.sidebarColumnShown(.automatic, portrait: true, compact: true))
    }

    /// The capsule's tooltips and shortcuts (#873, #905): Mac uses `⌥⌘1`–`⌥⌘7`
    /// so `⌘1`–`⌘9` switch workspace tabs, while iPad keeps `⌘1`–`⌘7`.
    func testEachTabNamesItselfAndItsKey() {
        XCTAssertEqual(NavigatorTab.files.help(for: .mac), "Files (⌥⌘1)")
        XCTAssertEqual(NavigatorTab.find.help(for: .mac), "Find (⌥⌘2)")
        XCTAssertEqual(NavigatorTab.running.help(for: .mac), "Running (⌥⌘3)")
        XCTAssertEqual(NavigatorTab.recents.help(for: .mac), "Recents (⌥⌘5)")
        XCTAssertEqual(NavigatorTab.journals.help(for: .mac), "Journals (⌥⌘6)")
        XCTAssertEqual(NavigatorTab.reference.help(for: .mac), "Reference (⌥⌘7)")
        XCTAssertEqual(NavigatorTab.shortcutModifiers(for: .mac), [.command, .option])

        XCTAssertEqual(NavigatorTab.files.help(for: .iPad), "Files (⌘1)")
        XCTAssertEqual(NavigatorTab.find.help(for: .iPad), "Find (⌘2)")
        XCTAssertEqual(NavigatorTab.running.help(for: .iPad), "Running (⌘3)")
        XCTAssertEqual(NavigatorTab.recents.help(for: .iPad), "Recents (⌘5)")
        XCTAssertEqual(NavigatorTab.journals.help(for: .iPad), "Journals (⌘6)")
        XCTAssertEqual(NavigatorTab.reference.help(for: .iPad), "Reference (⌘7)")
        XCTAssertEqual(NavigatorTab.shortcutModifiers(for: .iPad), .command)

        #if os(macOS)
        XCTAssertEqual(NavigatorTab.files.help, "Files (⌥⌘1)")
        XCTAssertEqual(NavigatorTab.find.help, "Find (⌥⌘2)")
        XCTAssertEqual(NavigatorTab.running.help, "Running (⌥⌘3)")
        XCTAssertEqual(NavigatorTab.journals.help, "Journals (⌥⌘6)")
        #else
        XCTAssertEqual(NavigatorTab.files.help, "Files (⌘1)")
        XCTAssertEqual(NavigatorTab.find.help, "Find (⌘2)")
        XCTAssertEqual(NavigatorTab.running.help, "Running (⌘3)")
        XCTAssertEqual(NavigatorTab.journals.help, "Journals (⌘6)")
        #endif
    }

    func testTheRunningTabsValueSaysHowManyRun() {
        XCTAssertEqual(NavigatorTab.runningValue(0), "")
        XCTAssertEqual(NavigatorTab.runningValue(1), "1 running")
        XCTAssertEqual(NavigatorTab.runningValue(2), "2 running")
    }

    func testTheSplitViewsShowAndHideAreReadBack() {
        XCTAssertEqual(SidebarColumns(.all), .shown)
        XCTAssertEqual(SidebarColumns(.doubleColumn), .shown)
        XCTAssertEqual(SidebarColumns(.detailOnly), .hidden)
        XCTAssertEqual(SidebarColumns.shown.visibility, .all)
        XCTAssertEqual(SidebarColumns.hidden.visibility, .detailOnly)
        // On iPadOS `.automatic == .detailOnly` holds, so only the Mac's
        // run of this test tells these two apart.
        XCTAssertEqual(SidebarColumns.automatic.visibility, .automatic)
    }
}
