import Foundation

/// The remote a server runs kernels on, from `/api/kernelspecs`
/// (ganymede#969, #832): its name, whether it answers, and why it doesn't.
/// Absent from a server older than that, and one whose kernels run here.
struct KernelsRemote: Decodable, Equatable {
    var name: String
    var reachable: Bool
    /// An empty error is no more than a missing one.
    var error: String?

    /// The one line a kernel list shows when the remote isn't answering
    /// (#832), or nil while it answers, before the server's first check, or
    /// without one. `name` is the app's own name for the remote, where it
    /// has one; in a machine's window `machine` names the machine whose
    /// kernels those are: "m5air runs kernels on workmbp, which isn't
    /// answering".
    func notAnswering(name: String? = nil, machine: String? = nil) -> String? {
        guard !reachable, let error, !error.isEmpty else { return nil }
        let remote = name ?? self.name
        if let machine, !machine.isEmpty {
            return "\(machine) runs kernels on \(remote), which isn’t answering"
        }
        return "\(remote) isn’t answering: \(error)"
    }
}

/// What the page posts to the app's `state` message handler whenever it
/// changes (ganymede-ui's `src/lib/native.ts`, `PageState`, #205): enough
/// for native toolbars and menus to show and enable themselves.
struct PageState: Decodable, Equatable {
    struct Kernel: Decodable, Equatable, Hashable {
        var name: String
        var displayName: String
        /// Whether the kernelspec declares `capabilities.device` (#648);
        /// absent from a page older than that.
        var device: Bool?
        /// The remote this kernel runs on, by the server's name for it
        /// (#832); absent for this server's own, and from a page older than
        /// that.
        var gateway: String?

        /// Its name where it runs: "Python 3 · workmbp" for a remote's.
        var place: String { gateway.map { "\(displayName) · \($0)" } ?? displayName }
        /// The name in a picker: marked when the kernel offers `device`.
        var pickerName: String { device == true ? place + Self.deviceMark : place }
        /// What a screen reader says for it.
        var pickerLabel: String { device == true ? place + Self.deviceLabel : place }

        /// What `pickerName` ends with when the kernel offers `device`, and
        /// what `pickerLabel` says in its place.
        static let deviceMark = " ◆"
        static let deviceLabel = ", offers the device API"

        /// The `pickerLabel` for a marked `pickerName`; nil when it has no mark.
        static func label(forPickerName name: String) -> String? {
            name.hasSuffix(deviceMark) ? String(name.dropLast(deviceMark.count)) + deviceLabel : nil
        }
    }

    /// The remote kernels run on, from `/api/kernelspecs` (ganymede#969):
    /// its name, whether it answers, and why it doesn't (#832). Absent from
    /// a page older than that, and one whose kernels run here.
    typealias Remote = KernelsRemote

    struct Backend: Decodable, Equatable {
        var label: String
        var detail: String
    }

    /// A notebook with a running kernel on the page's backend (#225).
    struct Session: Decodable, Equatable, Identifiable {
        var id: String
        /// The notebook's server path.
        var path: String
        /// The kernel's display name.
        var kernel: String?
        /// The kernel's execution state as the server last reported it.
        var state: String?
        /// The kernel's id; absent from a page older than #248.
        var kernelID: String?
        /// The kernel's memory in bytes, while the Running list asks the
        /// page for it (`watch-memory`, #241); nil when the server can't say.
        var memory: Double?

        enum CodingKeys: String, CodingKey {
            case id, path, kernel, state, memory
            case kernelID = "kernelId"
        }

        /// The memory as Activity Monitor shows it ("61.9 MB"), or nil.
        var memoryLabel: String? {
            guard let memory, memory.isFinite, memory >= 0 else { return nil }
            return ByteCountFormatter.string(fromByteCount: Int64(memory), countStyle: .memory)
        }

        /// The notebook's name without `.ipynb`.
        var title: String {
            let name = path.split(separator: "/").last.map(String.init) ?? path
            return name.hasSuffix(".ipynb") ? String(name.dropLast(6)) : name
        }
    }

    /// The app's sidebar search and what it found (#240).
    struct Search: Decodable, Equatable {
        struct Match: Decodable, Equatable, Identifiable {
            var path: String
            var name: String
            var type: String
            /// The line that matched, for a content match.
            var snippet: String?

            var id: String { path + "\n" + (snippet ?? "") }
            var isNotebook: Bool { type == "notebook" }
            var isDirectory: Bool { type == "directory" }
            /// A CSV, TSV, JSON or Parquet file: the page shows it as data (#671).
            var isData: Bool {
                !isDirectory && !isNotebook
                    && FolderEntry.dataExtensions.contains((name as NSString).pathExtension.lowercased())
            }
            /// Opened by the page, as notebooks and data files are.
            var opensInPage: Bool { isNotebook || isData }
            /// The name without `.ipynb`.
            var title: String { isNotebook && name.hasSuffix(".ipynb") ? String(name.dropLast(6)) : name }
            /// The folder it is in, for the row's second line; "" at the root.
            var folder: String {
                guard let slash = path.lastIndex(of: "/") else { return "" }
                return String(path[..<slash])
            }
        }

        var query: String
        var matches: [Match]
        var searching: Bool
        /// A limit stopped the search short.
        var truncated: Bool
        var error: String?
        /// Whether a file that isn't a notebook opens in the app's editor:
        /// on the app's own server, or its mount of a connected machine
        /// (#855).
        var opensFiles: Bool?

        /// Whether tapping `match` opens it.
        func opens(_ match: Match) -> Bool {
            match.opensInPage || (!match.isDirectory && opensFiles == true)
        }
    }

    /// The DuckDB console the page shows (#735): its record's id, which is
    /// the console tab's own id, and its name.
    struct Console: Decodable, Equatable {
        var id: String
        var name: String
    }

    /// A recent DuckDB console, for File > Open Recent Console (#735).
    struct RecentConsole: Decodable, Equatable, Identifiable {
        var id: String
        var name: String
        /// Its folder, a server path; "" for the root.
        var folder: String

        /// The menu item: the name, and the folder that tells two of one name apart.
        var menuTitle: String { "\(name) · \(folder.isEmpty ? "/" : folder)" }
    }

    /// A heading of the open notebook, for the Outline (#212).
    struct Heading: Decodable, Equatable {
        /// 1 to 6, as `#` to `######`.
        var level: Int
        var text: String
        /// The index of the cell it is in: the `go-to-cell` command's argument.
        var cell: Int
        /// Whether every code cell in this heading's section has run (#913);
        /// nil when the section has no code cells or from a page older than #913.
        var ran: Bool? = nil
    }

    /// A section's progress state in the Outline (#913).
    enum SectionStatus: Equatable {
        case ran
        case current
        case notRun

        var accessibilityLabel: String {
            switch self {
            case .ran: "Section ran"
            case .current: "Current section"
            case .notRun: "Section not run"
            }
        }
    }

    /// The open notebook's matches for the Mac and iPad apps' Find tab (#879):
    /// what `find-in-notebook` found, posted while its field has a query.
    struct NotebookFind: Decodable, Equatable {
        /// A cell whose source holds the query.
        struct Match: Decodable, Equatable, Identifiable {
            /// The index of the cell: the `go-to-cell` command's argument.
            var cell: Int
            /// The nearest heading at or above the cell, or nil above any.
            var heading: String?
            /// The matching line, one line around the match.
            var snippet: String

            var id: Int { cell }
        }

        /// The trimmed query that was searched for.
        var query: String
        var matches: [Match]
        /// How many more cells matched than `matches` lists.
        var more: Int
    }

    /// The kernel's variables, as the inspector's Variables view shows
    /// them (#249, #1085, #1087): rows in order, members under their object, with
    /// optional inline paging, Focus drill-in breadcrumbs, filter/sort query state,
    /// read-only expression results, pinned watches, and capabilities.
    struct Variables: Decodable, Equatable {
        struct Pager: Decodable, Equatable {
            /// The container's path from the top: `page-variable` takes this with `start`.
            var path: [String]
            var start: Int
            var count: Int
            var total: Int
            var pageSize: Int
            var unfilteredTotal: Int? = nil
            var truncated: Bool? = nil

            var totalPages: Int {
                let size = max(1, pageSize)
                return max(1, (total + size - 1) / size)
            }

            var currentPage: Int {
                let size = max(1, pageSize)
                return min(totalPages - 1, max(0, start) / size)
            }

            var hasPrev: Bool { currentPage > 0 }
            var hasNext: Bool { currentPage + 1 < totalPages }

            var rangeLabel: String {
                let filteredSuffix: String
                if let unfilteredTotal, unfilteredTotal != total {
                    filteredSuffix = " (\(unfilteredTotal.formatted()) total)"
                } else {
                    filteredSuffix = ""
                }
                if total == 0 {
                    if let unfilteredTotal, unfilteredTotal > 0 {
                        return "0 of \(unfilteredTotal.formatted()) matched"
                    }
                    return "0 items"
                }
                let suffix = truncated == true ? "+" : ""
                if count <= 0 { return "0 of \(total.formatted())\(suffix)\(filteredSuffix)" }
                let from = start + 1
                let to = min(start + count, total)
                return "\(from.formatted())–\(to.formatted()) of \(total.formatted())\(suffix)\(filteredSuffix)"
            }
        }

        struct Capabilities: Decodable, Equatable {
            var paging: Bool
            var filter: Bool
            var sort: Bool
            var pureEvaluate: Bool
        }

        struct Query: Decodable, Equatable {
            var rootFilter: String
            var rootSort: String
            var hideFunctions: Bool
            var collectionFilter: String
            var collectionSortBy: String
            var collectionSortDir: String
            var hiddenFunctionCount: Int? = nil
            var collectionClientFallback: Bool? = nil
        }

        struct EvalResult: Decodable, Equatable {
            /// `"loading"`, `"result"`, or `"error"`.
            var kind: String
            var expression: String
            var rows: [Row]? = nil
            var message: String? = nil
            var hint: String? = nil
            var sideEffect: Bool? = nil
        }

        struct Pinned: Decodable, Equatable, Identifiable {
            var id: String
            var expression: String
            var loading: Bool? = nil
            var rows: [Row]? = nil
            var error: String? = nil
            var hint: String? = nil
            var sideEffect: Bool? = nil
        }

        struct Row: Decodable, Equatable, Identifiable {
            var name: String
            var type: String
            var value: String
            /// Its names from the top: the `toggle-variable` command's argument.
            var path: [String]
            var depth: Int
            var expandable: Bool
            var expanded: Bool
            /// `"variable"` (default when absent) or `"pager"` for an inline pager row (#1085).
            var rowKind: String? = nil
            /// Compact container count badge (`[5]`, `Map(5,000)`, `{6}`, `DF`).
            var badge: String? = nil
            /// Compact preview text omitting redundant type/size wrappers.
            var displayValue: String? = nil
            /// Semantic value tone (`string`, `number`, `boolean`, `null`, `function`, `container`, `plain`).
            var tone: String? = nil
            var collectionKind: String? = nil
            var entryKind: String? = nil
            var evaluateName: String? = nil
            var loading: Bool? = nil
            var pager: Pager? = nil

            var isPager: Bool { rowKind == "pager" }
            var shownValue: String { displayValue ?? value }

            var id: String {
                "\(isPager ? "p" : "v")\u{0}\(path.joined(separator: "\u{0}"))"
            }
        }

        /// `no-kernel`, `unsupported`, `loading`, `error` or `ready`.
        var state: String
        var message: String?
        var rows: [Row]
        /// Focused container's breadcrumb path from the top; absent or empty at Globals (#1085).
        var focusPath: [String]? = nil
        /// Pager pinned to the footer when focused on a multi-page collection (#1085).
        var focusPager: Pager? = nil
        /// True while the focused container's current page is loading (#1085).
        var focusLoading: Bool? = nil
        /// Optional inspector capabilities advertised by the kernel (#1085).
        var capabilities: Capabilities? = nil
        /// Active filter, sort, and function-visibility state (#1087).
        var query: Query? = nil
        /// Ephemeral read-only expression bar result (#1087).
        var evalResult: EvalResult? = nil
        /// Pinned watch expressions (#1087).
        var pinned: [Pinned]? = nil
        /// A shown row or pinned watch can be expanded and Expand All isn't running (#1195).
        /// Absent from an older page, which leaves the buttons disabled. The page
        /// sends `expandingAll` too; nothing here reads it.
        var canExpandAll: Bool? = nil
        /// A shown row, a descendant, or a pinned tree has an expanded row (#1195).
        var canCollapseAll: Bool? = nil
    }

    /// Encodes a variable path as JSON, for `toggle-variable` and `focus-variable` (#1085).
    static func variablePath(_ path: [String]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: path) else { return "[]" }
        return String(decoding: data, as: UTF8.self)
    }

    /// The `toggle-variable` command's argument: `row`'s path as JSON.
    static func variablePath(_ row: Variables.Row) -> String {
        variablePath(row.path)
    }

    /// The `page-variable` command's argument: `{ path, start, count? }` as JSON (#1085).
    static func variablePageRequest(path: [String], start: Int, count: Int? = nil) -> String {
        var request: [String: Any] = ["path": path, "start": max(0, start)]
        if let count, count > 0 {
            request["count"] = count
        }
        guard let data = try? JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// The `query-variables` command's argument: partial filter/sort/hide-functions update as JSON (#1087).
    static func variableQueryRequest(
        rootFilter: String? = nil,
        rootSort: String? = nil,
        hideFunctions: Bool? = nil,
        collectionFilter: String? = nil,
        collectionSortBy: String? = nil,
        collectionSortDir: String? = nil
    ) -> String {
        var request: [String: Any] = [:]
        if let rootFilter { request["rootFilter"] = rootFilter }
        if let rootSort { request["rootSort"] = rootSort }
        if let hideFunctions { request["hideFunctions"] = hideFunctions }
        if let collectionFilter { request["collectionFilter"] = collectionFilter }
        if let collectionSortBy { request["collectionSortBy"] = collectionSortBy }
        if let collectionSortDir { request["collectionSortDir"] = collectionSortDir }
        guard let data = try? JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// The `file-moved` command's argument: a file or folder the app
    /// renamed (`to`) or deleted (`to` nil) itself, for the page's Recents.
    /// `at` is when: a page still loading hears of it late, and must leave
    /// alone what has come to `from` since (#1226). `id`: the move's in
    /// `UnheardFileMoves`, which the page confirms (#1232); left out when nil.
    static func fileMoved(from: String, to: String?, at: Date = Date(), id: String? = nil) -> String {
        var move: [String: Any] = [
            "from": from, "to": to ?? NSNull(), "at": Int64(at.timeIntervalSince1970 * 1000),
        ]
        if let id { move["id"] = id }
        guard let data = try? JSONSerialization.data(withJSONObject: move, options: [.sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// The `search` command's argument: what to look for, in which folder
    /// (a server path, "" for the root), and whether to read notebooks.
    static func searchRequest(_ query: String, in folder: String = "", contents: Bool = false) -> String {
        let request: [String: Any] = ["query": query, "dir": folder, "contents": contents]
        guard let data = try? JSONSerialization.data(withJSONObject: request, options: [.sortedKeys]) else {
            return "{}"
        }
        return String(decoding: data, as: UTF8.self)
    }

    /// The open notebook's server path; nil when none is open.
    var path: String?
    /// The ids of the sidebar moves the page has applied (#1232); absent
    /// with none.
    var heardMoves: [String]?
    /// The open notebook's `metadata.title`, when it has one (#867): what
    /// the window calls it, where the file's name isn't the title. Nil
    /// otherwise, and from a page older than that.
    var title: String?
    var dirty = false
    /// The kernel's state (`idle`, `busy`, `none`, …); nil with no notebook.
    var status: String?
    var kernel: String?
    var kernelDisplayName: String?
    /// The notebook's language (#867): the running kernel's kernelspec's,
    /// else the file's `metadata.kernelspec.language` or
    /// `metadata.language_info.name`; absent from a page older than that,
    /// and one that names none.
    var kernelLanguage: String?
    /// The running kernel's implementation and version, such as
    /// "cdp-kernel 0.14.0 · node 24.11.0"; nil with none running, and from
    /// a page older than #693.
    var kernelVersionLine: String?
    var kernelMissing = false
    /// Saving is locked because the file changed on disk (#367), for the
    /// status line's "Locked" (#812); absent from a page older than that.
    var locked: Bool?
    /// Read-only because another Ganymede server on this machine owns the
    /// notebook (#839); absent from a page older than that.
    var readOnly: Bool?
    /// Room save failed or a server recovery copy needs review (#831).
    var saveAttention: Bool?
    /// A save write is currently in flight (#808, #1030); absent from a page
    /// older than #1004.
    var saving: Bool?
    /// Offline/disconnected with unsaved or local-recovery edits not yet
    /// synced (#808, #1030); absent from a page older than #1004.
    var offlineEdits: Bool?
    /// What the open notebook's or journal's room says of its machine's
    /// server (#1383, #1464): `true` = stopped, as the page's banner says
    /// (shut down, or unreachable for 30 s); `false` = the room is live;
    /// absent = no news (no room, down but not yet stopped, a closed room, or
    /// a page older than #1464). `PageModel` acts on changes of the last
    /// non-nil value.
    var serverStopped: Bool?
    /// A save attempt timed out or dropped before confirmation, until a later
    /// save succeeds (#808, #1030); absent from a page older than #1004.
    var saveUnconfirmed: Bool?
    var trusted = true
    /// Whether Notebook Access works on this backend; absent before #479.
    var hostGrants: Bool?
    /// Whether Publish as Web Page and Export As work on this backend (a
    /// server, which makes them from the file); absent before #563.
    var publish: Bool?
    /// Whether Run with Parameters works on this backend (a Ganymede
    /// server that runs the kernels); absent before #592.
    var runParams: Bool?
    /// What the notebook asks for that its grant doesn't give, such as
    /// `notebooks.run`; the toolbar offers Notebook Access while there is
    /// any. Absent before #504.
    var accessWanted: [String]?
    /// The active cell's type: `code`, `markdown` or `raw`.
    var cellType: String?
    /// Whether a cell's editor has the focus in edit mode and the page's key
    /// row can show for it, not pinch zoomed (ganymede#1241), when the iPhone
    /// hides its bars under an on-screen keyboard; absent from a page older
    /// than that.
    var editingCell: Bool?
    /// The 0-based active cell index in Notebook view, or the current reading
    /// cell index in Journal view (#913); absent from a page older than that.
    var activeCell: Int?
    /// Total number of cells in the open notebook (#913); absent from older pages.
    var cellCount: Int?
    /// Whether the notebook at `path` has opened (#1211): false while it is
    /// still opening, when `path` is already set; absent from older pages.
    var notebookOpen: Bool?
    /// Count of code cells with a non-null execution count (#913); absent from older pages.
    var ranCellCount: Int?
    /// Whether the open notebook shows as a journal (#184); absent from a
    /// page older than #724.
    var journal: Bool?
    /// Whether the open notebook is a journal (`metadata.ganymede.journal`
    /// or any cell with `metadata.ganymede.agent`); absent from older pages.
    var isJournal: Bool?
    /// Whether Live Markdown preview is enabled (#672, #673); absent from
    /// pages older than #673.
    var liveMarkdown: Bool?
    var kernels: [Kernel] = []
    /// The remote the server runs kernels on (#832); absent from a page
    /// whose kernels run here, one older than that, or before it asks.
    var kernelsRemote: Remote?
    var backend: Backend?
    /// Running sessions; absent from a page older than #225.
    var running: [Session]?
    /// The notebooks opened last, newest first; absent before #240.
    var recents: [String]?
    /// The DuckDB console the page shows, or nil (#735); absent from a page
    /// older than that.
    var console: Console?
    /// The recent DuckDB consoles, most recent first (#735).
    var consoles: [RecentConsole]?
    /// The sidebar search, while there is one (#240).
    var search: Search?
    /// The open notebook's headings; absent from a page older than #212.
    var outline: [Heading]?
    /// The open notebook's matches for the Find tab (#879); absent from a
    /// page older than that, and nil while its field is empty.
    var notebookFind: NotebookFind?
    /// The kernel's variables while the inspector asks for them
    /// (`inspect-variables`, #249); nil otherwise and from older pages.
    var variables: Variables?

    init() {}

    var sessions: [Session] { running ?? [] }
    var headings: [Heading] { outline ?? [] }
    /// Whether a kernel runs for the notebook at `path`.
    func isRunning(_ path: String) -> Bool { sessions.contains { $0.path == path } }
    /// The open notebook's kernel id, for its log (#248).
    var kernelID: String? { sessions.first { $0.path == path }?.kernelID }
    /// Sessions other than the open notebook's.
    var otherSessions: [Session] { sessions.filter { $0.path != path } }

    /// From a message body as WebKit hands it over (dictionaries, arrays,
    /// strings, numbers, NSNull); nil for anything else.
    init?(body: Any) {
        guard JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(withJSONObject: body),
              let state = try? JSONDecoder().decode(PageState.self, from: data)
        else { return nil }
        self = state
    }

    /// A CSV, TSV, JSON or Parquet file is open in the page's data view
    /// (#671): it has no kernel, cells or notebook commands.
    var showsData: Bool {
        guard let path else { return false }
        return FolderEntry.dataExtensions.contains((path as NSString).pathExtension.lowercased())
    }

    /// A notebook is open: what the notebook menus and toolbar act on.
    var hasNotebook: Bool { path != nil && !showsData }

    /// Whether the open notebook has unsaved edits or an unconfirmed save
    /// that can be saved (#808, #1030).
    var canSave: Bool { hasNotebook && readOnly != true && (dirty || saveUnconfirmed == true) }

    /// File > Rename… has something to name: the notebook (when writable), or the console (#735, #839).
    var canRename: Bool { (hasNotebook && readOnly != true) || console != nil }

    /// Whether the notebook's cells can be edited or run: not while the
    /// journal shows (#184, #724) or another server owns the notebook (#839).
    var editsCells: Bool { hasNotebook && journal != true && readOnly != true }

    /// Whether the notebook at `path` has opened (#1211), which a page that
    /// has just set `path` may not have yet. A command held for the notebook
    /// (`PageModel.commandWhenNotebookOpens`) is settled then: it runs if the
    /// notebook's cells can be edited, and is dropped if it opened as the
    /// journal or read-only.
    var notebookHasOpened: Bool { hasNotebook && notebookOpen == true }

    /// Whether the API reference's Insert can add a cell here (#1186): the
    /// notebook edits cells, and its kernel runs TypeScript, the language
    /// every bundled example is written in (JavaScript kernels can't parse
    /// their type annotations). A page that hasn't said its language yet
    /// takes none.
    var takesReferenceExample: Bool {
        guard editsCells else { return false }
        return Self.isReferenceExampleLanguage(kernelLanguage)
    }

    /// Whether a kernel language runs the reference's examples (#1186):
    /// TypeScript. Also asked of a sleeping iPad tab's remembered language
    /// (#1211).
    static func isReferenceExampleLanguage(_ language: String?) -> Bool {
        guard let language = language?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        else { return false }
        return ["typescript", "ts"].contains(language)
    }

    /// Whether the toolbar or header shows the `Notebook | Journal` switch:
    /// shown for journals (`metadata.ganymede.journal` or agent cells), or
    /// while Journal view is active (for instance after View › View as Journal
    /// or the Command Palette on a basic notebook).
    var showsJournalPicker: Bool { hasNotebook && (isJournal == true || journal == true) }

    /// What the journal toggle offers: back to the notebook while the
    /// journal shows, otherwise the journal (#724).
    var journalToggleTitle: String { journal == true ? "Open as Notebook" : "View as Journal" }
    var journalToggleSymbol: String { journal == true ? "square.grid.2x2" : "text.page" }
    /// What View › Live Markdown Preview offers (#673).
    var liveMarkdownToggleTitle: String {
        liveMarkdown == true ? "Hide Live Markdown Preview" : "Show Live Markdown Preview"
    }

    static func statusLabel(_ status: String?) -> String {
        switch status {
        case "idle": "Idle"
        case "busy": "Running"
        case "starting": "Starting"
        case "restarting", "autorestarting": "Restarting"
        case "connecting": "Connecting"
        case "dead": "Stopped"
        case "terminating": "Stopping"
        case "none", nil: "Starts when you run a cell"
        case let other?: other.capitalized
        }
    }
    var isBusy: Bool { status == "busy" }
    /// Whether there is a kernel to restart: one has started, even if it
    /// has since died (when Restart is most needed).
    var hasKernel: Bool { status != nil && status != "none" }

    /// The index into `headings` of the last heading at or before `activeCell`
    /// (#913); nil when there are no headings, `activeCell` is nil, or the
    /// active cell precedes the first heading.
    var currentHeadingIndex: Int? {
        guard let activeCell else { return nil }
        return headings.lastIndex { $0.cell <= activeCell }
    }

    /// The heading enclosing `activeCell`, if any (#913).
    var currentHeading: Heading? {
        currentHeadingIndex.map { headings[$0] }
    }

    /// Progress state for the heading at `index` in `headings` (#913).
    func sectionStatus(at index: Int) -> SectionStatus {
        guard headings.indices.contains(index) else { return .notRun }
        if index == currentHeadingIndex { return .current }
        return headings[index].ran == true ? .ran : .notRun
    }

    /// 1-based cell position label such as `"3 / 14"` for the phone stepper (#913).
    var cellStepperLabel: String? {
        guard let count = cellCount, count > 0,
              let active = activeCell, (0..<count).contains(active)
        else { return nil }
        return "\(active + 1) / \(count)"
    }

    /// Previous cell index for the phone stepper, or nil at the first cell (#913).
    var previousCellIndex: Int? {
        guard let active = activeCell, active > 0 else { return nil }
        if let count = cellCount, active >= count { return nil }
        return active - 1
    }

    /// Next cell index for the phone stepper, or nil at the last cell (#913).
    var nextCellIndex: Int? {
        guard let active = activeCell, active >= 0,
              let count = cellCount, active + 1 < count
        else { return nil }
        return active + 1
    }

    private static func outlineKernelSummary(_ status: String?) -> String? {
        switch status {
        case nil: nil
        case "none": "no kernel"
        default: "kernel \(statusLabel(status).lowercased())"
        }
    }

    /// Compact summary for the Outline sheet header, e.g.
    /// `"14 cells · 12 ran · kernel idle"` (#913).
    var outlineSummary: String? {
        guard let count = cellCount, count > 0 else { return nil }
        var parts = [count == 1 ? "1 cell" : "\(count) cells"]
        if let ran = ranCellCount, ran >= 0 {
            parts.append("\(ran) ran")
        }
        if let kernelSummary = Self.outlineKernelSummary(status) {
            parts.append(kernelSummary)
        }
        return parts.joined(separator: " · ")
    }

    /// The one line a kernel list shows when kernels run on a remote that
    /// isn't answering (#832), or nil while it answers, before the server's
    /// first check, or without a remote. In a machine's window `machine`
    /// names the machine whose kernels those are: "m5air runs kernels on
    /// workmbp, which isn't answering".
    func notAnswering(machine: String? = nil) -> String? {
        kernelsRemote?.notAnswering(machine: machine)
    }
}

/// How many views want the kernels' memory from a page (#241): the
/// Running list and the kernel popover. The page is told `watch-memory on`
/// when the first starts and `off` when the last stops.
struct MemoryWatch: Equatable {
    private(set) var watchers = 0

    /// A view starts or stops watching; the `watch-memory` argument to
    /// send, or nil when the page needn't hear of it.
    mutating func change(watching: Bool) -> String? {
        if watching {
            watchers += 1
            return watchers == 1 ? "on" : nil
        }
        guard watchers > 0 else { return nil }
        watchers -= 1
        return watchers == 0 ? "off" : nil
    }

    /// What a page loaded again needs to hear: nothing when nobody watches.
    var onReload: String? { watchers > 0 ? "on" : nil }
}

/// The page's commands, as `window.ganymede.command(id, arg)` runs them
/// (`PAGE_COMMANDS` and the shortcuts table's ids in `src/`).
enum PageCommand {
    /// The script that runs `id` with `arg`; the result is the page's
    /// answer, true when it ran. Both are JSON-encoded, so any string is safe.
    static func script(_ id: String, arg: String? = nil) -> String {
        let args = [id] + (arg.map { [$0] } ?? [])
        let data = (try? JSONSerialization.data(withJSONObject: args)) ?? Data("[]".utf8)
        let list = String(decoding: data, as: UTF8.self)
        return "window.ganymede ? window.ganymede.command(...\(list)) : false"
    }
}
