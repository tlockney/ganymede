#if os(iOS)
import SwiftUI
import UIKit

// The iPad's own sidebar, toolbar and key commands (#208), as the Mac has
// (#206, #207). The page shows only the notebook (`chrome=native`); these
// read `PageModel.state` and run its commands. The iPhone uses the same
// sidebar as its root screen and pushes the notebook onto it (#209).

/// Whether this device draws the notebook's chrome natively: the iPad and
/// the iPhone.
@MainActor
var drawsNativeChrome: Bool { [.pad, .phone].contains(UIDevice.current.userInterfaceIdiom) }

/// Whether this is a phone: one column, the notebook pushed onto the list.
@MainActor
var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

// MARK: - Sidebar

/// The notebook folder as a tree: notebooks open in the page, other files
/// in the app's editor. Paths are relative to `folder`, where the iPad's
/// server is rooted. For a connected machine (#758) the folder is the
/// machine's root and its files come through `fileSource`; there is no
/// editor for its non-page files, and the items that belong to this device
/// are off, as in the Mac's machine windows.
struct IPadSidebar: View {
    let folder: URL
    /// Where the files are (#757). Nil: this device's disk, rooted at
    /// `mountedFolders` (multi-root, #465) or `folder`, deleting for good.
    var fileSource: (any FileSource)?
    /// All folders mounted on this device (#465): the app's own `Ganymede`
    /// folder first, followed by each picked folder. Empty for machines.
    var mountedFolders: [FolderMount] = []
    /// Opens the folder picker to add a folder to the sidebar (#465).
    var onAddFolder: (() -> Void)? = nil
    /// Removes a picked folder from the sidebar and server (#465).
    var onRemoveFolder: ((FolderMount) -> Void)? = nil
    /// The scene's place (#758): a machine's gets the Mac's gates.
    var place: Place = .thisDevice
    var page: PageModel
    /// Configured start folder relative to the server's root (#827).
    var startFolder: String? = nil
    /// Missing start folder notice shown in Files (#827).
    var startFolderNotice: String? = nil
    var onDismissStartFolderNotice: () -> Void = {}
    var onChangeFolder: (URL) -> Void = { _ in }
    var onMissingStartFolder: (URL, String) -> Void = { _, _ in }
    let openFile: (String) -> Void
    /// Opens a notebook or data file in a tab on iPad; nil on iPhone (falls back to `page.run("open", arg:)`).
    var onOpenNotebook: ((String) -> Void)? = nil
    /// Creates a new notebook in a tab on iPad; nil on iPhone (falls back to `page.run("new-notebook", arg:)`).
    var onNewNotebook: ((String) -> Void)? = nil
    /// Opens a reference page, or one of its entries, in the scene's reference
    /// tab: the page's id, and the heading's anchor when one is picked
    /// (#1160). Nil on the iPhone, whose list has no Reference tab.
    var onOpenReference: ((String?, String?) -> Void)? = nil
    /// The iPhone's API Reference row (#1185): pushes the reference's index
    /// as a screen from this list. Nil on the iPad, whose sidebar has the
    /// Reference tab instead.
    var onOpenReferenceIndex: (() -> Void)? = nil
    /// Notifies all tabs on this place after a sidebar rename or delete.
    var onFileMoved: ((String, String?) -> Void)? = nil
    /// Checks whether any open tab (active or background) at/inside `serverPath` is open.
    var hasOpenFile: ((String) -> Bool)? = nil
    /// Checks whether any open tab at/inside `serverPath` has unsaved edits.
    var hasDirtyOpenFile: ((String) -> Bool)? = nil
    /// After a notebook is opened from the sidebar.
    var opened: () -> Void = {}
    @Environment(\.scenePhase) private var phase
    /// Bumped to list the folders again after a change.
    @State private var generation = 0
    @State private var renaming: FolderEntry?
    @State private var newName = ""
    @State private var deleting: FolderEntry?
    @State private var removingFolder: FolderMount?
    @State private var failure: String?
    /// Whether a file operation is running: one at a time, as the Mac's.
    @State private var busy = false
    /// The selected Files row, which the arrow keys of a hardware keyboard
    /// move and Return, Right and Left act on (#787).
    @State private var selection: FolderEntry?
    /// The expanded folders of the Files tree, by file URL; here, not per
    /// folder, so the keys can expand any of them (#787).
    @State private var expandedFolders: Set<URL> = []
    /// The Files rows listed so far, by folder: Left finds a row's parent
    /// here, and a reload that drops the selected row clears it (#791).
    @State private var tree = SidebarTree()
    /// The search field's text, and whether it reads notebooks too (#240).
    @State private var query = ""
    @State private var searchContents = false
    /// Focus for the iPad Find tab's text field (`⌘⇧F`).
    @FocusState private var findFocused: Bool
    /// Deferred focus state machine for `⌘⇧F` across tab switches and collapsed sidebars (#1073).
    @State private var findFocus = IPadFindFocusState()
    /// The iPad's sidebar: one navigator tab at a time, as the Mac's
    /// (#251). The iPhone's list shows everything at once.
    var tabbed = false
    /// Brings the iPad's sidebar column back when a keyboard shortcut opens a tab.
    var showSidebar: () -> Void = {}
    /// Scene-level sidebar keyboard shortcut (`⌘4`, `⌘⇧F`) dispatched from `iPadRoot` (#1073).
    var shortcutAction: IPadSidebarAction? = nil
    /// Clears `shortcutAction` once handled so remounting the sidebar never replays it (#1073).
    var onConsumeShortcutAction: () -> Void = {}
    /// The bottom panel, whose terminals the Running tab lists (#251).
    var panel: PanelController
    /// The Running tab's terminal was tapped.
    var showTerminal: (PanelTerminal.ID) -> Void = { _ in }
    /// The selected navigator tab, kept per scene.
    @SceneStorage("navigator.tab") private var tab: NavigatorTab = .files
    /// The journals of the place, while the Journals tab shows (#758).
    @State private var journals: Journals.Result?
    /// Whether the list shows (the iPhone's goes under the notebook).
    @State private var listShown = true
    /// Whether the iPad's split view shows the sidebar column, which
    /// `ContentView` owns (`NavigatorTab.sidebarColumnShown`, #762).
    var columnShown = true
    /// Shows a connected machine in the scene (#701); without it the list
    /// has no places.
    var onPlace: ((Place) -> Void)? = nil
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var appTheme

    /// The Journals poll restarts on a new server or when the list shows or
    /// hides it. Its own property: inline, it is too much for the type
    /// checker in `body`.
    private var journalsPollID: String {
        let server: String = model.serverURL?.absoluteString ?? ""
        return server + "|" + place.mountPath + "|" + String(showsJournals)
    }

    /// Whether this sidebar renders multiple mounted folders on this device (#465).
    private var isMultiRoot: Bool {
        place.isThisDevice && !mountedFolders.isEmpty
    }

    /// Top-level local folder roots listed in Files.
    private var rootFolders: [URL] {
        isMultiRoot ? mountedFolders.compactMap(\.url) : [folder]
    }

    /// The primary folder (`Ganymede`) targeted by top-level `+` actions.
    private var primaryFolder: URL {
        guard isMultiRoot else { return folder }
        return mountedFolders.first(where: { $0.isAppFolder })?.url
            ?? mountedFolders.compactMap(\.url).first
            ?? folder
    }

    /// The toolbar's New menu.
    private var newMenu: some View {
        Menu {
            Button { newNotebook(in: primaryFolder) } label: { Label("New Notebook", systemImage: "doc.badge.plus") }
                .disabled(!reachable)
            Button { newFolder(in: primaryFolder) } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                .disabled(!canChange)
            if place.isThisDevice, let onAddFolder {
                Divider()
                Button { onAddFolder() } label: { Label("Add Folder…", systemImage: "folder.badge.plus") }
            }
            // The iPhone has no File menu or welcome screen: the
            // examples are here (#414). They are copied to this
            // device's folder, so a machine has none.
            if place.isThisDevice {
                Button { openExamples() } label: { Label("Open Example Notebooks", systemImage: "book") }
                    .disabled(page.state.backend == nil)
            }
        } label: {
            Label("New", systemImage: "plus")
        }
        .accessibilityIdentifier("sidebar-new-menu")
    }

    // `body` is split into steps: as one chain it is too much for the type
    // checker.
    var body: some View {
        watched
            .alert("Rename", isPresented: renamingShown, presenting: renaming) { entry in
                TextField("Name", text: $newName)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Rename") { rename(entry, to: newName) }
                Button("Cancel", role: .cancel) {}
            }
            .confirmationDialog(
                deleteAlert?.title ?? "", isPresented: deletingShown, titleVisibility: .visible, presenting: deleting
            ) { entry in
                Button("Delete", role: .destructive) { delete(entry) }
            } message: { _ in
                Text(deleteAlert?.message ?? "")
            }
            .confirmationDialog(
                removingFolder.map { "Remove “\($0.name)” from Ganymede?" } ?? "",
                isPresented: removingFolderShown,
                titleVisibility: .visible,
                presenting: removingFolder
            ) { mount in
                Button("Remove Folder", role: .destructive) { onRemoveFolder?(mount) }
            } message: { mount in
                Text("Your files stay on disk. Any kernels running in “\(mount.name)” will stop.")
            }
            .alert("Couldn't do that", isPresented: failureShown, presenting: failure) { _ in
                Button("OK", role: .cancel) {}
            } message: { Text($0) }
    }

    @ViewBuilder
    private var listContent: some View {
        placesSection
        if tabbed {
            navigator
        } else {
            if FindLayout.normalized(query).isEmpty {
                // Recents are this device's notebooks, not a machine's.
                if place.indexesLocally { recentsSection }
                filesSection
                journalsSection
            } else {
                searchResults
            }
            runningSection
            if let onOpenReferenceIndex {
                // The iPhone's way in (#1185): the reference's index is a
                // screen from this list, under Help as Settings' is.
                Section("Help") {
                    Button(action: onOpenReferenceIndex) {
                        Label(APIReferenceResources.title, systemImage: "books.vertical")
                    }
                    .accessibilityIdentifier("phone-api-reference")
                }
            }
        }
    }

    private var list: some View {
        // A ZStack, not a Group: a Group hands its modifiers to whichever
        // pane shows, so every switch to or from Reference would rebuild
        // the watchers and `onChange`s below. The ZStack keeps them.
        ZStack {
            if showsReferencePane {
                referencePane
            } else {
                filesList
            }
        }
        // Both panes share these: a selection made in Files mustn't take
        // Return in Find or Running, a shortcut must reach the list even
        // while the reference pane stands in for it (#1160), and another
        // folder's rows are gone whichever pane shows.
        .onChange(of: shownTab) { _, next in
            selection = nil
            if next != .find { findFocus.clear() }
        }
        .onChange(of: shortcutAction, initial: true) { _, action in
            guard tabbed, let action else { return }
            onConsumeShortcutAction()
            let previousTab = shownTab
            tab = action.tab
            if action.focusFind {
                switch findFocus.requestFocus(
                    shownTab: previousTab,
                    columnShown: columnShown,
                    sidebarWasHidden: action.sidebarWasHidden,
                    isFocused: findFocused
                ) {
                case .focusNow:
                    findFocused = true
                case .focusDeferred:
                    DispatchQueue.main.async { findFocused = true }
                case .waitForAppear, .none:
                    break
                }
            } else {
                findFocus.clear()
            }
        }
        .onChange(of: folder) {
            selection = nil
            tree = SidebarTree()
            invalidateOrRerunSearch()
        }
    }

    /// The Reference tab's index (#1160): the Mac's `ReferenceNavigator`,
    /// under this sidebar's brand header and capsule. It replaces the
    /// sidebar's own `List` rather than nesting in it — a `List` can't hold
    /// another — so the capsule stays on top, as the Mac's does. It wears
    /// the same chrome as the other tabs' list, so it matches in light and
    /// dark.
    private var referencePane: some View {
        ReferenceNavigator(onOpen: onOpenReference ?? { _, _ in })
            .background {
                Rectangle().fill(ThemeColor(.sidebarTint)).ignoresSafeArea()
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.hidden, for: .navigationBar)
            .safeAreaInset(edge: .top, spacing: 0) {
                // The list's place menu is gone with the list, so it sits
                // here, under the header, as it does above the other tabs.
                VStack(spacing: 0) {
                    sidebarHeader
                    if showsPlaceMenu, let onPlace {
                        placeMenu(onPlace)
                            .padding(.horizontal)
                            .padding(.vertical, 4)
                    }
                }
            }
    }

    /// The brand header and capsule tabs over whichever pane shows (#251,
    /// #914).
    @ViewBuilder
    private var sidebarHeader: some View {
        if tabbed {
            IPadSidebarHeader(
                tabs: tabs,
                shownTab: shownTab,
                runningCount: runningCount,
                select: {
                    findFocus.clear()
                    showSidebar()
                    tab = $0
                }
            )
        }
    }

    /// The selected navigator tab's list, the reference excepted.
    private var filesList: some View {
        // Without `List(selection:)` UIKit `UICollectionView` does not intercept
        // single taps on `.tag(entry)` cells, so tapping files opens them
        // reliably while `selection` still drives keyboard navigation (#787, #919).
        List { listContent }
            .accessibilityIdentifier("navigator-sidebar")
            // Pull to refresh relists files, so only this list has it; the
            // Reference pane's index isn't files.
            .refreshable { generation += 1 }
            .listStyle(.sidebar)
            .scrollContentBackground(tabbed ? .hidden : .automatic)
            .modifier(SidebarKeys(
                selection: filesShown ? selection : nil,
                isExpanded: { expandedFolders.contains($0.url) },
                setExpanded: { entry, expanded in
                    if expanded { expandedFolders.insert(entry.url) } else { expandedFolders.remove(entry.url) }
                },
                canOpen: { $0.canOpen(in: place) },
                open: open,
                parent: { tree.parent(of: $0, roots: Set(rootFolders)) },
                select: { if filesShown { selection = $0 } }
            ))
            .onKeyPress(keys: [.upArrow, .downArrow], phases: .down) { press in
                guard filesShown, press.modifiers.isEmpty else { return .ignored }
                let visible = rootFolders.flatMap { visibleFileEntries(in: $0) }
                guard !visible.isEmpty else { return .ignored }
                let nextIndex: Int
                if let selection, let current = visible.firstIndex(of: selection) {
                    nextIndex = press.key == .downArrow
                        ? min(visible.count - 1, current + 1)
                        : max(0, current - 1)
                } else {
                    nextIndex = press.key == .downArrow ? 0 : visible.count - 1
                }
                selection = visible[nextIndex]
                return .handled
            }
            // A selection made in Files mustn't take Return in Find or
            // Running: `list` clears it on a tab change, for both panes.
            .onChange(of: findFocused) { _, focused in
                if focused { findFocus.clear() }
            }
            .onChange(of: columnShown) { _, shown in
                if findFocus.consumeIfReady(shownTab: shownTab, columnShown: shown) {
                    DispatchQueue.main.async { findFocused = true }
                }
            }
            .navigationTitle(tabbed ? "" : "Notebooks")
            .navigationBarTitleDisplayMode(tabbed ? .inline : .automatic)
            .toolbarBackground(tabbed ? .hidden : .automatic, for: .navigationBar)
            // The iPad's brand header + capsule navigator tabs (#251, #914).
            .modifier(SidebarHeaderOnTop(tabbed: tabbed, header: sidebarHeader))
    }

    /// Whether the Files tab shows in the iPad's tabbed list: the only
    /// list with a selection. The iPhone's has none: there a row only
    /// opens, and nothing stays highlighted.
    private var filesShown: Bool { tabbed && shownTab == .files }

    private func visibleFileEntries(in dir: URL) -> [FolderEntry] {
        guard let entries = tree.entries(in: dir) else { return [] }
        var result: [FolderEntry] = []
        for entry in entries {
            result.append(entry)
            if entry.isDirectory, expandedFolders.contains(entry.url) {
                result.append(contentsOf: visibleFileEntries(in: entry.url))
            }
        }
        return result
    }

    /// A reloaded page has no search, and a keystroke before the page was
    /// ready went nowhere.
    private var searchLost: Bool { page.state.search == nil && page.state.backend != nil }

    private var searching: some View {
        list
            // The page searches (`src/lib/search.ts`), after typing pauses.
            // The iPad's Find tab has a field of its own.
            .modifier(SidebarSearch(enabled: !tabbed, query: $query))
            .onChange(of: query) {
                if !tabbed || shownTab == .find { search() }
            }
            .onChange(of: searchContents) {
                if !tabbed || shownTab == .find { search() }
            }
            // Ask again, or it says Searching… for good.
            .onChange(of: searchLost) { _, lost in
                if lost, (!tabbed || shownTab == .find), !FindLayout.normalized(query).isEmpty { search() }
            }
            .modifier(IPadFindWatchers(
                tabbed: tabbed,
                shownTab: shownTab,
                query: query,
                page: page,
                reaskFiles: { search() },
                onClearFocus: { findFocus.clear() }
            ))
            .toolbar {
                // The Reference index lists no files to create in.
                if !showsReferencePane {
                    ToolbarItem(placement: .primaryAction) { newMenu }
                }
            }
    }

    /// Whether the sidebar shows the Reference index in place of the list.
    private var showsReferencePane: Bool { tabbed && shownTab == .reference }

    private var watched: some View {
        searching
            // The machine answers again: list everything again (#753). The
            // Journals tab asks the place's server while it shows (#758).
            .modifier(SidebarWatchers(
                reachable: reachable, relist: { generation += 1 },
                pollID: journalsPollID,
                poll: pollJournals, shown: $listShown))
            // The examples show in the app's own folder from the start
            // (#463), never in a machine's.
            .modifier(AddsExamples(page: page, enabled: place.isThisDevice) { generation += 1 })
            .onChange(of: page.state.path) { old, _ in
                generation += 1
                // The page renamed or moved the open notebook: the row
                // selected under its old path is gone.
                if let old, let selected = selection, FolderEntry.path(path(selected), isAt: old) { selection = nil }
            }
            .onChange(of: phase) { _, phase in
                if phase == .active { generation += 1 }
            }
            .onChange(of: model.mountsVersion) {
                generation += 1
                if let selected = selection, !tree.lists(selected, roots: Set(rootFolders)) {
                    selection = nil
                }
                invalidateOrRerunSearch()
            }
    }

    // MARK: Navigator tabs (#251)

    /// The tabs of the place, as the Mac's (#251, #758, #879): Find replaces
    /// separate Search and Outline; Journals for every place, no Recents for a
    /// machine.
    private var tabs: [NavigatorTab] { NavigatorTab.tabs(for: place) }

    /// The selected tab, or the one that stands for it here (#879): a stored
    /// Search or Outline maps to Find; else Files (e.g. Recents on a machine).
    private var shownTab: NavigatorTab { NavigatorTab.shown(tab, in: tabs) }

    /// Kernels, and the panel's terminals: the panel is this scene's, and
    /// holds a machine's own terminals too (#858).
    private var runningCount: Int {
        page.state.sessions.count + panel.terminals.count
    }

    // MARK: Journals (#758)

    /// Whether the journals are wanted now: the iPad's tab shows, or the
    /// iPhone's list does (its Journals section); not while the list is
    /// hidden, nor while the iPad's split view hides the sidebar column
    /// (`columnShown`, #762).
    private var showsJournals: Bool {
        NavigatorTab.showsJournals(tabbed: tabbed, tab: shownTab, listShown: listShown, columnShown: columnShown)
    }

    /// Asks the place's server for its rooms every few seconds while they
    /// show, and not again once it says journals aren't available; cancelled
    /// when the tab hides or the server (its address and token) changes.
    private func pollJournals() async {
        journals = nil
        guard showsJournals, let server = model.serverURL else { return }
        while !Task.isCancelled {
            let answer = await Journals.fetch(place: place, server: server)
            guard !Task.isCancelled else { return }
            journals = answer
            if answer == .unsupported { return }
            try? await Task.sleep(for: .seconds(Journals.pollSeconds))
        }
    }

    /// The notebooks an agent is in or last wrote.
    private var journalList: [Journals.Journal] {
        if case .rooms(let rooms)? = journals { Journals.journalsOf(rooms) } else { [] }
    }

    /// The iPad's Journals tab.
    @ViewBuilder
    private var journalsTab: some View {
        let list = journalList
        journalRows(list)
        if journals == nil {
            HStack(spacing: 8) {
                ProgressView()
                Text("Loading…").foregroundStyle(SidebarCaption())
            }
        } else if let text = Journals.statusMessage(journals, journalCount: list.count) {
            Text(text).foregroundStyle(SidebarCaption())
        }
    }

    /// The iPhone's list: a Journals section when there are any.
    @ViewBuilder
    private var journalsSection: some View {
        let list = journalList
        if !list.isEmpty {
            Section("Journals") { journalRows(list) }
        }
    }

    @ViewBuilder
    private func journalRows(_ list: [Journals.Journal]) -> some View {
        ForEach(list) { journal in
            Button {
                openNotebookPath(journal.path)
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(journal.name, systemImage: "book.pages").lineLimit(1)
                        Text([journal.agent, Journals.status(journal)].compactMap { $0 }.joined(separator: " · "))
                            .font(.caption).foregroundStyle(SidebarCaption()).lineLimit(1)
                    }
                    Spacer()
                    if journal.running {
                        Circle().fill(ThemeColor(.ready)).frame(width: 6, height: 6)
                            .accessibilityLabel("An agent is in it")
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .listRowBackground(journal.path == page.state.path ? IPadPalette.openRowBackground(for: colorScheme, theme: appTheme) : nil)
        }
    }

    /// The iPad's place menu: the places, the current one marked, each
    /// answering `onPlace`. The list's section and the Reference pane's
    /// header both show it.
    private func placeMenu(_ onPlace: @escaping (Place) -> Void) -> some View {
        PlaceMenu(entries: model.places, current: place, reachability: .shared, pick: onPlace)
    }

    /// Whether the iPad's place menu shows: tabbed, with a way to pick
    /// (`onPlace`), and a machine to pick or one being shown. The list and
    /// the Reference pane both use it.
    private var showsPlaceMenu: Bool {
        tabbed && onPlace != nil && (model.places.contains { $0.place.isMachine } || place.isMachine)
    }

    /// The connected machines, above the files: the iPhone's Places list,
    /// and the iPad's place switcher (#701). Nothing without a machine. A
    /// machine's scene has it even when the machine was removed meanwhile,
    /// so the way back to this device stays.
    @ViewBuilder
    private var placesSection: some View {
        let machines = model.places.filter { $0.place.isMachine }
        if let onPlace, showsPlaceMenu {
            // The iPad: the current place's name, with a dot, as the Mac's.
            Section {
                placeMenu(onPlace)
            }
        } else if let onPlace, !machines.isEmpty || place.isMachine {
            Section("Places") {
                placeRow(PlaceEntry(place: .thisDevice, title: Places.deviceName), onPlace)
                ForEach(machines) { entry in placeRow(entry, onPlace) }
            }
        }
    }

    /// One place of the iPhone's list: the current one has a checkmark.
    @ViewBuilder
    private func placeRow(_ entry: PlaceEntry, _ onPlace: @escaping (Place) -> Void) -> some View {
        if entry.place == place {
            Label(entry.title, systemImage: "checkmark")
        } else {
            Button {
                onPlace(entry.place)
            } label: {
                HStack {
                    Label(entry.title, systemImage: entry.place.isMachine ? "desktopcomputer" : "iphone")
                    Spacer()
                    Circle()
                        .fill(PlaceReachability.shared.isReachable(entry.place) ? appTheme.color(.ready, for: colorScheme) : Color.red)
                        .frame(width: 8, height: 8)
                        .accessibilityLabel(PlaceReachability.shared.isReachable(entry.place) ? "Reachable" : "Offline")
                }
            }
        }
    }

    /// The selected tab's list.
    @ViewBuilder
    private var navigator: some View {
        switch shownTab {
        case .files:
            filesSection
        case .journals:
            journalsTab
        case .find, .search, .outline:
            iPadFindTab
        case .running:
            runningSection
            IPadPanelTerminalRows(panel: panel, show: showTerminal)
            if runningCount == 0 {
                Text("No kernels or terminals running").foregroundStyle(SidebarCaption())
            }
        case .recents:
            recentsSection
            if (page.state.recents ?? []).isEmpty {
                Text("Notebooks you open show here").foregroundStyle(SidebarCaption())
            }
        case .reference:
            // The reference tab's index is a pane of its own (`referencePane`,
            // #1160): it replaces this list, so there are no rows to return
            // here. The case stays for the switch's exhaustiveness.
            EmptyView()
        }
    }

    /// The iPad's unified Find tab (#879): one field over the open notebook's
    /// outline while it is empty, and over the notebook's matching cells and
    /// then the folder's files while it isn't.
    @ViewBuilder
    private var iPadFindTab: some View {
        Section {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(SidebarCaption())
                    .accessibilityHidden(true)
                TextField("Find", text: $query)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .focused($findFocused)
                    .accessibilityIdentifier("find-field")
                    .onAppear {
                        if findFocus.consumeIfReady(shownTab: shownTab, columnShown: columnShown) {
                            DispatchQueue.main.async { findFocused = true }
                        }
                    }
                if !query.isEmpty {
                    Button {
                        query = ""
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(SidebarCaption())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Clear Find")
                    .accessibilityIdentifier("find-clear-button")
                }
            }
            Toggle("Search notebook contents", isOn: $searchContents)
                .accessibilityIdentifier("find-contents-toggle")
        }
        let sections = FindLayout.sections(query: query, hasNotebook: page.state.hasNotebook)
        if sections == [.outline] {
            Section("Outline") {
                IPadOutlineRows(page: page, picked: opened)
                    .accessibilityIdentifier("outline-navigator")
            }
        } else {
            iPadFindResults(sections: sections)
        }
    }

    private var iPadFilesSectionTitle: String {
        let folderName: String
        if isMultiRoot {
            folderName = mountedFolders.first?.name ?? MountedFolders.appFolderName
        } else {
            folderName = folder.lastPathComponent
        }
        return FindLayout.filesSectionTitle(
            folderName: folderName,
            multipleRoots: isMultiRoot && mountedFolders.count > 1
        )
    }

    @ViewBuilder
    private func iPadFindResults(sections: [FindLayout.Section]) -> some View {
        let foundNotebook = FindLayout.answer(for: query, in: page.state.notebookFind)
        let fileSearch = FindLayout.fileAnswer(for: query, in: page.state.search)
        let notebookMatches = foundNotebook?.matches ?? []
        let fileMatches = fileSearch?.matches ?? []
        let presentation = FindLayout.resultsPresentation(
            query: query,
            hasNotebook: page.state.hasNotebook,
            notebookFind: page.state.notebookFind,
            fileSearch: page.state.search
        )
        ForEach(sections, id: \.self) { section in
            switch section {
            case .notebook:
                if presentation.showsNotebookSection {
                    Section("In this notebook") {
                        ForEach(notebookMatches) { match in
                            Button {
                                page.run("go-to-cell", arg: String(match.cell))
                                opened()
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    if let heading = match.heading {
                                        Text(heading)
                                            .font(.caption)
                                            .foregroundStyle(SidebarCaption())
                                            .lineLimit(1)
                                            .truncationMode(.tail)
                                    }
                                    Text(match.snippet)
                                        .font(.system(.caption, design: .monospaced))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                        }
                        if let more = foundNotebook?.more, more > 0 {
                            Text("and \(more) more")
                                .font(.caption)
                                .foregroundStyle(SidebarCaption())
                        }
                    }
                }
            case .files:
                if presentation.showsFilesSection {
                    Section(iPadFilesSectionTitle) {
                        if let fileSearch {
                            ForEach(fileMatches) { match in
                                fileMatchRow(match, in: fileSearch)
                            }
                            if presentation.showsFilesSearchingRow {
                                searchingRow
                            } else if let error = fileSearch.error {
                                Text(error).foregroundStyle(SidebarCaption()).font(.caption)
                            }
                            if presentation.showsFilesTruncatedNote {
                                Text("Stopped early: the folder has too many files to search.")
                                    .font(.caption)
                                    .foregroundStyle(SidebarCaption())
                            }
                        } else if presentation.showsFilesSearchingRow {
                            searchingRow
                        }
                    }
                }
            case .outline:
                EmptyView()
            }
        }
        switch presentation.status {
        case .none:
            EmptyView()
        case .searching:
            Section {
                searchingRow
            }
        case .nothing(let stoppedEarly):
            if presentation.showsNoMatchesRow {
                Section {
                    Text(stoppedEarly ? "No matches in the files searched" : "No matches")
                        .foregroundStyle(SidebarCaption())
                }
            }
        }
    }

    /// The mounted folders (on this device, #465) or single machine folder as
    /// trees, under the machine's offline line (#753).
    @ViewBuilder
    private var filesSection: some View {
        if !reachable {
            Text(MachineOfflineCaption.text(
                machineName: machineName,
                serverStopped: PlaceReachability.shared.isServerStopped(place)
            ))
                .foregroundStyle(SidebarCaption()).font(.caption)
        }
        if let startFolderNotice {
            StartFolderNoticeRow(message: startFolderNotice, dismiss: onDismissStartFolderNotice)
        }
        if isMultiRoot {
            ForEach(mountedFolders) { mount in
                Section {
                    if let url = mount.url {
                        IPadFolderContents(
                            folder: url, source: source, actions: actions, generation: generation
                        )
                    } else {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(mount.unavailableReason ?? "Folder is unavailable.")
                                .font(.caption)
                                .foregroundStyle(SidebarCaption())
                            if !mount.isAppFolder, onRemoveFolder != nil {
                                Button(role: .destructive) { removingFolder = mount } label: {
                                    Label("Remove Folder", systemImage: "folder.badge.minus")
                                        .font(.caption)
                                }
                            }
                        }
                    }
                } header: {
                    folderSectionHeader(for: mount)
                }
            }
            if let onAddFolder {
                Section {
                    Button { onAddFolder() } label: {
                        Label("Add Folder…", systemImage: "folder.badge.plus")
                    }
                    .accessibilityIdentifier("add-folder-button")
                }
            }
        } else {
            Section {
                IPadFolderContents(
                    folder: folder, source: source, actions: actions, generation: generation,
                    onError: handleRootError(_:)
                )
            } header: {
                FilesSectionHeader(
                    title: MachineFolder.sectionTitle(for: folder, in: place, showFullLocalPath: false),
                    parent: MachineFolder.parentFolder(of: folder, in: place),
                    preserveCase: place.isMachine,
                    onGoUp: onChangeFolder
                )
            }
        }
    }

    @ViewBuilder
    private func folderSectionHeader(for mount: FolderMount) -> some View {
        HStack(spacing: 6) {
            Text(mount.name)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer()
            if mount.url != nil || (!mount.isAppFolder && onRemoveFolder != nil) {
                Menu {
                    folderSectionMenuItems(for: mount)
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.caption)
                        .foregroundStyle(SidebarCaption())
                }
                .textCase(nil)
                .accessibilityLabel("Actions for \(mount.name)")
                .accessibilityIdentifier("folder-section-menu-\(mount.name)")
            }
        }
        .contextMenu {
            folderSectionMenuItems(for: mount)
        }
    }

    @ViewBuilder
    private func folderSectionMenuItems(for mount: FolderMount) -> some View {
        if let url = mount.url {
            Button { newNotebook(in: url) } label: { Label("New Notebook", systemImage: "doc.badge.plus") }
                .disabled(!reachable)
            Button { newFolder(in: url) } label: { Label("New Folder", systemImage: "folder.badge.plus") }
                .disabled(!canChange)
        }
        if !mount.isAppFolder, onRemoveFolder != nil {
            if mount.url != nil { Divider() }
            Button(role: .destructive) { removingFolder = mount } label: {
                Label("Remove Folder", systemImage: "folder.badge.minus")
            }
        }
    }

    /// Kernels keep running when their notebook is closed or another is
    /// opened; here they can be found and shut down (#225).
    @ViewBuilder
    private var runningSection: some View {
        if !page.state.sessions.isEmpty {
            Section(tabbed ? "Kernels" : "Running") {
                ForEach(page.state.sessions) { session in
                    Button {
                        openNotebookPath(session.path)
                    } label: {
                        HStack {
                            Label(session.title, systemImage: "bolt.fill")
                            Spacer()
                            if let kernel = session.kernel {
                                Text(kernel).foregroundStyle(SidebarCaption()).font(.caption)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    // A swipe only reveals the button: shutting down loses the
                    // kernel's state.
                    .swipeActions(allowsFullSwipe: false) {
                        Button("Shut Down") { page.run("shutdown-kernel", arg: session.id) }
                            .tint(.red)
                    }
                    .contextMenu {
                        Button { page.run("shutdown-kernel", arg: session.id) } label: {
                            Label("Shut Down Kernel", systemImage: "power")
                        }
                    }
                }
            }
        }
    }

    // MARK: Search and Recents (#240)

    private func search() {
        let dir = isMultiRoot ? "" : source.serverPath(folder)
        page.run("search", arg: PageState.searchRequest(FindLayout.normalized(query), in: dir, contents: searchContents))
    }

    private func invalidateOrRerunSearch() {
        switch IPadFindSync.fileActionOnScopeChange(tabbed: tabbed, shownTab: shownTab, query: query) {
        case .none:
            break
        case .search:
            search()
        case .clearStaleSearch:
            page.run("search", arg: PageState.searchRequest("", in: "", contents: searchContents))
        }
    }

    /// The notebooks opened last on this backend, as the page keeps them.
    @ViewBuilder
    private var recentsSection: some View {
        let recents = page.state.recents ?? []
        if !recents.isEmpty {
            Section {
                ForEach(recents, id: \.self) { path in
                    Button {
                        openNotebookPath(path)
                    } label: {
                        let parent = FolderEntry.parentPath(path)
                        VStack(alignment: .leading, spacing: 2) {
                            Label(Self.title(path), systemImage: "clock")
                            if isMultiRoot, !parent.isEmpty {
                                Text(parent)
                                    .font(.caption)
                                    .foregroundStyle(SidebarCaption())
                                    .lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .listRowBackground(path == page.state.path ? IPadPalette.openRowBackground(for: colorScheme, theme: appTheme) : nil)
                }
            } header: {
                HStack {
                    Text("Recents")
                    Spacer()
                    Button("Clear") { page.run("clear-recents") }
                        .font(.caption)
                        .textCase(nil)
                }
            }
        }
    }

    /// What the search found in the folder and below it.
    @ViewBuilder
    private var searchResults: some View {
        Section {
            Toggle("Search notebook contents", isOn: $searchContents)
            if let search = page.state.search {
                ForEach(search.matches) { match in
                    fileMatchRow(match, in: search)
                }
                if search.searching {
                    searchingRow
                } else if let error = search.error {
                    Text(error).foregroundStyle(SidebarCaption()).font(.caption)
                } else if search.matches.isEmpty {
                    Text("No matches").foregroundStyle(SidebarCaption())
                }
                if search.truncated {
                    Text("Stopped early: the folder has too many files to search.")
                        .font(.caption)
                        .foregroundStyle(SidebarCaption())
                }
            } else {
                searchingRow
            }
        } header: {
            Text("Results")
        }
    }

    private func fileMatchRow(_ match: PageState.Search.Match, in search: PageState.Search) -> some View {
        Button { openMatch(match) } label: {
            VStack(alignment: .leading, spacing: 2) {
                Label(match.title, systemImage: match.isDirectory ? "folder" : match.isNotebook ? "book.pages" : "doc.text")
                if !match.folder.isEmpty {
                    Text(match.folder).font(.caption).foregroundStyle(SidebarCaption()).lineLimit(1)
                }
                if let snippet = match.snippet {
                    Text(snippet).font(.caption.monospaced()).foregroundStyle(SidebarCaption()).lineLimit(2)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .disabled(!search.opens(match) || (!match.opensInPage && !place.allows(.openFile)))
    }

    private var searchingRow: some View {
        HStack(spacing: 8) {
            ProgressView()
            Text("Searching…").foregroundStyle(SidebarCaption())
        }
    }

    private func openNotebookPath(_ notebookPath: String) {
        if let onOpenNotebook {
            onOpenNotebook(notebookPath)
        } else {
            page.run("open", arg: notebookPath)
        }
        opened()
    }

    private func openMatch(_ match: PageState.Search.Match) {
        if match.opensInPage {
            openNotebookPath(match.path)
        } else if place.allows(.openFile), page.state.search?.opens(match) == true {
            openFile(match.path)
        }
    }

    /// A notebook path's name without `.ipynb`.
    private static func title(_ path: String) -> String {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        return name.hasSuffix(".ipynb") ? String(name.dropLast(6)) : name
    }

    private var actions: IPadFolderActions {
        IPadFolderActions(
            openPath: page.state.path,
            isRunning: { page.state.isRunning($0) },
            canChange: canChange,
            offline: !reachable,
            place: place,
            machineName: machineName,
            isExpanded: { url in
                Binding(
                    get: { expandedFolders.contains(url) },
                    set: { if $0 { expandedFolders.insert(url) } else { expandedFolders.remove(url) } }
                )
            },
            select: { if filesShown { selection = $0 } },
            listed: listed(_:in:),
            open: open,
            openByTap: { entry in
                open(entry)
                // The tap left a hardware keyboard in the list; a notebook
                // it opened should have it, so ↓ and Return go to the page
                // (#791), as the Mac's click does.
                if tabbed, entry.opensInPage { returnKeyboardToPage() }
            },
            newNotebook: newNotebook(in:),
            newFolder: newFolder(in:),
            rename: { entry in
                newName = entry.isNotebook ? entry.title : entry.name
                renaming = entry
            },
            duplicate: duplicate,
            delete: { deleting = $0 }
        )
    }

    private var renamingShown: Binding<Bool> {
        Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })
    }

    private var deletingShown: Binding<Bool> {
        Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })
    }

    private var removingFolderShown: Binding<Bool> {
        Binding(get: { removingFolder != nil }, set: { if !$0 { removingFolder = nil } })
    }

    private var failureShown: Binding<Bool> {
        Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
    }

    /// The delete alert's words for the item being deleted: this device's
    /// "This can't be undone.", or a machine's (#758).
    private var deleteAlert: (title: String, message: String)? {
        guard let deleting else { return nil }
        let targetPath = path(deleting)
        let dirty = hasDirtyOpenFile?(targetPath) ?? (FolderEntry.path(page.state.path, isAt: targetPath) && page.state.dirty)
        let holdsOpen = (hasOpenFile?(targetPath) ?? FolderEntry.path(page.state.path, isAt: targetPath)) || dirty
        return RemoveAction.deleteAlert(
            place: place, for: deleting,
            holdsOpen: holdsOpen, dirty: dirty)
    }

    // MARK: A machine's gates (#758)

    /// Whether the window's machine answers (always true for this device).
    private var reachable: Bool { PlaceReachability.shared.isReachable(place) }

    /// Whether the items that change files are enabled: not while one runs,
    /// and not while a machine doesn't answer (#753).
    private var canChange: Bool { FileChanges.allowed(place: place, reachable: reachable, busy: busy) }

    /// The machine's name, for words about it.
    private var machineName: String? { place.machineID.flatMap(model.machineName(_:)) }

    /// A file operation's or listing's error, in words for the place.
    private func words(_ error: Error) -> String {
        FileSourceError.message(error, place: place, machineName: machineName)
    }

    /// Falls back to the machine root when the configured start folder is
    /// missing on the server (#827).
    private func handleRootError(_ error: Error) -> Bool {
        guard let fallback = MachineFolder.fallbackIfMissingStartFolder(
            error: error, folder: folder, startFolder: startFolder,
            place: place, machineName: machineName
        ) else { return false }
        onMissingStartFolder(fallback.root, fallback.notice)
        return true
    }

    /// On this device, the server runs in multi-root mode over `mountedFolders`
    /// (#465). Nothing is trashed: the delete alert says it can't be undone.
    private var source: any FileSource {
        if let fileSource { return fileSource }
        if isMultiRoot { return LocalFileSource.multiRoot(MountTable(folders: mountedFolders)) }
        return LocalFileSource.notebookFolder(folder)
    }

    private func path(_ entry: FolderEntry) -> String {
        source.serverPath(entry.url)
    }

    /// Clears the selection when it is `entry` or inside it, as a renamed
    /// or deleted folder's rows go.
    private func dropSelection(at entry: FolderEntry) {
        if let selected = selection, selected.isAtOrInside(entry) { selection = nil }
    }

    /// A folder's contents listed `entries` (#791): a selected row the
    /// listing no longer has is cleared (`SidebarTree.listed`).
    private func listed(_ entries: [FolderEntry], in dir: URL) {
        let kept = tree.listed(entries, in: dir, keeping: selection, roots: Set(rootFolders))
        if kept != selection { selection = kept }
    }

    /// Gives a hardware keyboard to the page's web view (#791), as the
    /// Mac's `returnKeyboardToPage` does, on the next turn of the run loop
    /// as `TerminalSurface` does: the tap is still being handled, and
    /// `opened` has only just asked for the notebook to show. Nothing
    /// when the page isn't on screen.
    private func returnKeyboardToPage() {
        DispatchQueue.main.async {
            guard let webView = page.webView, webView.window != nil, !webView.isHidden else { return }
            _ = webView.becomeFirstResponder()
        }
    }

    private func open(_ entry: FolderEntry) {
        if entry.opensInPage {
            openNotebookPath(path(entry))
        } else if entry.canOpen(in: place) {
            // The app's editor opens this device's files, or a machine's
            // through its mount (#855).
            openFile(path(entry))
        }
    }

    private func newNotebook(in dir: URL) {
        let serverDir = source.serverPath(dir)
        if let onNewNotebook {
            onNewNotebook(serverDir)
        } else {
            page.run("new-notebook", arg: serverDir)
        }
        opened()
    }

    /// Copies the example notebooks into a new folder in the app's own
    /// `Ganymede` folder and opens the first (#414, #465).
    private func openExamples() {
        page.run("open-examples", arg: isMultiRoot ? MountedFolders.appFolderName : "")
        opened()
    }

    private func newFolder(in parent: URL) {
        let source = source
        exclusively { _ = try await source.newFolder(in: parent) }
    }

    private func rename(_ entry: FolderEntry, to input: String) {
        let name = input.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !name.contains("/") else { return }
        // The open notebook renames through the page, which saves its
        // edits first and keeps its kernel.
        if entry.isNotebook, page.state.path == path(entry) {
            page.run("rename", arg: name)
            return
        }
        let file = entry.isNotebook && !name.lowercased().hasSuffix(".ipynb") ? name + ".ipynb" : name
        guard file != entry.name else { return }
        let targetPath = path(entry)
        let hasDirty = hasDirtyOpenFile?(targetPath) ?? (FolderEntry.path(page.state.path, isAt: targetPath) && page.state.dirty)
        if hasDirty {
            failure = "Save the open notebook before renaming its folder."
            return
        }
        let source = source
        let from = targetPath
        exclusively {
            let target = try await source.rename(entry.url, to: file)
            let to = source.serverPath(target)
            Place.notifyLocalMove(
                in: place,
                from: entry.url, oldServerPath: from,
                to: target, newServerPath: to
            )
            // Its row, and any inside it, is gone under the old name.
            dropSelection(at: entry)
            if let onFileMoved {
                onFileMoved(from, to)
            } else {
                page.run("file-moved", arg: PageState.fileMoved(from: from, to: to))
                // From the page's path now, after the move returned.
                if let moved = FolderEntry.path(page.state.path, movedFrom: from, to: to) {
                    page.run("open", arg: moved)
                }
            }
        }
    }

    private func duplicate(_ entry: FolderEntry) {
        let source = source
        exclusively { _ = try await source.duplicate(entry.url) }
    }

    /// Deletes, after asking. The open notebook is closed after, or its
    /// next save would write it back.
    private func delete(_ entry: FolderEntry) {
        let source = source
        let from = path(entry)
        exclusively {
            try await source.delete(entry.url)
            dropSelection(at: entry)
            if let onFileMoved {
                onFileMoved(from, nil)
            } else {
                page.run("file-moved", arg: PageState.fileMoved(from: from, to: nil))
                // What the page shows now, not when the person confirmed.
                if FolderEntry.path(page.state.path, isAt: from) { page.run("close") }
            }
        }
    }

    /// Runs one file operation at a time through the source, then lists the
    /// folders again; a failure shows in the alert. A call while one is
    /// running is ignored.
    private func exclusively(_ work: @escaping @MainActor () async throws -> Void) {
        guard canChange else {
            // The machine went offline while a dialog asked: say so, not nothing.
            if !busy, !reachable { failure = words(FileSourceError.server(status: 502, message: nil)) }
            return
        }
        busy = true
        Task {
            do {
                try await work()
                generation += 1
            } catch {
                failure = words(error)
            }
            busy = false
        }
    }
}

/// What the sidebar watches: the machine answering again, the Journals poll
/// and whether the list shows. A modifier of its own for the type checker.
private struct SidebarWatchers: ViewModifier {
    var reachable: Bool
    let relist: @MainActor () -> Void
    var pollID: String
    let poll: @MainActor () async -> Void
    @Binding var shown: Bool

    func body(content: Content) -> some View {
        content
            .onChange(of: reachable) { if reachable { relist() } }
            .task(id: pollID) { await poll() }
            .onAppear { shown = true }
            .onDisappear { shown = false }
    }
}

/// Adds the examples to the app's own folder once the page is ready
/// (#463), and lists the folder again in every window once they are.
/// A modifier of its own: the sidebar's chain is long for the type checker.
private struct AddsExamples: ViewModifier {
    var page: PageModel
    /// Only this device's page: the examples are copied to its folder.
    var enabled = true
    let copied: () -> Void

    func body(content: Content) -> some View {
        content
            .task(id: page.ready) {
                if enabled, page.ready { await AppModel.shared.addExamplesIfNeeded(page: page) }
            }
            .onChange(of: AppModel.shared.examplesCopied) { copied() }
    }
}

/// Holds a weak reference to the previously observed `PageModel` so
/// `IPadFindWatchers` can clear `find-in-notebook` on tab switches without
/// retaining closed or hibernated iPad tabs (#1072, #1073).
private final class WeakPageBox {
    weak var page: PageModel?
}

/// Keeps the iPad Find tab's `find-in-notebook` requests in step with the
/// field, tab switches, iPad workspace-tab switches, page reloads, and
/// sidebar disappearance (#879, #1072, #1073).
private struct IPadFindWatchers: ViewModifier {
    var tabbed: Bool
    var shownTab: NavigatorTab
    var query: String
    var page: PageModel
    var reaskFiles: () -> Void
    var onClearFocus: () -> Void
    @State private var sync = IPadFindSync()
    @State private var lastPage = WeakPageBox()

    private var pageID: ObjectIdentifier { ObjectIdentifier(page) }

    private var taskID: String {
        tabbed ? "\(pageID)|\(shownTab == .find)|\(query)" : ""
    }

    func body(content: Content) -> some View {
        content
            .task(id: taskID) { await runFind() }
            .onAppear { lastPage.page = page }
            .onChange(of: pageID) { _, _ in
                let oldPage = lastPage.page
                lastPage.page = page
                if case .clearImmediately = sync.noteDisappear(tabbed: tabbed),
                   let oldPage, oldPage !== page {
                    oldPage.run("find-in-notebook", arg: "")
                }
                if case .search = IPadFindSync.fileActionOnTabChange(
                    tabbed: tabbed, shownTab: shownTab, query: query, search: page.state.search
                ) {
                    reaskFiles()
                }
            }
            .onChange(of: page.ready) { _, ready in
                let action = sync.notePageReady(
                    tabbed: tabbed,
                    shownTab: shownTab,
                    ready: ready,
                    query: query,
                    notebookFind: page.state.notebookFind
                )
                if case .searchImmediately(let trimmed) = action {
                    page.run("find-in-notebook", arg: trimmed)
                }
            }
            .onChange(of: shownTab) { _, next in
                if case .search = IPadFindSync.fileActionOnTabChange(
                    tabbed: tabbed, shownTab: next, query: query, search: page.state.search
                ) {
                    reaskFiles()
                }
            }
            .onDisappear {
                onClearFocus()
                lastPage.page = nil
                if case .clearImmediately = sync.noteDisappear(tabbed: tabbed) {
                    page.run("find-in-notebook", arg: "")
                }
            }
    }

    private func runFind() async {
        switch sync.notebookAction(tabbed: tabbed, shownTab: shownTab, query: query) {
        case .none:
            return
        case .clearImmediately:
            page.run("find-in-notebook", arg: "")
        case .searchImmediately(let trimmed):
            page.run("find-in-notebook", arg: trimmed)
        case .searchAfterDebounce(let trimmed):
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            sync.markNotebookFindSent()
            page.run("find-in-notebook", arg: trimmed)
        }
    }
}

/// The iPad's header above its list, not over it: the sidebar tint is
/// translucent, so rows scrolled under the header showed through (#1300).
/// The iPhone's list is left as the navigation root's scroll view, which its
/// large title and search need.
private struct SidebarHeaderOnTop<Header: View>: ViewModifier {
    let tabbed: Bool
    let header: Header

    func body(content: Content) -> some View {
        if tabbed {
            VStack(spacing: 0) {
                header
                // Cut at the top only: rows still run under the home
                // indicator, which `clipped()` would stop.
                content.mask {
                    Rectangle().ignoresSafeArea(edges: [.horizontal, .bottom])
                }
            }
            .background {
                Rectangle().fill(ThemeColor(.sidebarTint)).ignoresSafeArea()
            }
        } else {
            content
        }
    }
}

/// The iPhone's search field, in the navigation bar; the iPad's sidebar
/// has a Find tab instead.
private struct SidebarSearch: ViewModifier {
    let enabled: Bool
    @Binding var query: String

    func body(content: Content) -> some View {
        if enabled {
            content.searchable(text: $query, prompt: "Find files")
        } else {
            content
        }
    }
}

/// The bottom panel's terminals, in the Running tab (#251).
private struct IPadPanelTerminalRows: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var appTheme
    var panel: PanelController
    let show: (PanelTerminal.ID) -> Void

    var body: some View {
        if !panel.terminals.isEmpty {
            Section("Terminals") {
                ForEach(panel.terminals) { terminal in
                    Button {
                        show(terminal.id)
                    } label: {
                        Label(model.title(for: terminal.target), systemImage: "terminal")
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .listRowBackground(
                        terminal.id == panel.selection && panel.isShown
                            ? IPadPalette.openRowBackground(for: colorScheme, theme: appTheme) : nil
                    )
                    .swipeActions(allowsFullSwipe: false) {
                        Button("Close") { panel.close(terminal.id) }
                            .tint(.red)
                    }
                    .contextMenu {
                        Button(role: .destructive) { panel.close(terminal.id) } label: {
                            Label("Close Terminal", systemImage: "xmark")
                        }
                    }
                }
            }
        }
    }
}

/// What a sidebar row can do, handed down the tree.
struct IPadFolderActions {
    var openPath: String?
    /// Whether a notebook's kernel is running, by its server path.
    var isRunning: (String) -> Bool = { _ in false }
    /// Whether the items that change files are enabled: not while one runs
    /// or the machine is offline (#753).
    var canChange = true
    /// The machine doesn't answer: its listing errors are said once, by the
    /// sidebar's offline line.
    var offline = false
    var place: Place = .thisDevice
    var machineName: String?
    /// Whether a folder, by file URL, is expanded: the sidebar's one set.
    var isExpanded: (URL) -> Binding<Bool>
    /// A tap made this row the list's selection (#787).
    var select: (FolderEntry) -> Void
    /// A folder's contents were listed: the folder's URL as the contents
    /// were given it, and its rows (#791).
    var listed: ([FolderEntry], URL) -> Void
    var open: (FolderEntry) -> Void
    /// A tap opened the file: `open`, then the keyboard goes to the page (#791).
    var openByTap: (FolderEntry) -> Void
    var newNotebook: (URL) -> Void
    var newFolder: (URL) -> Void
    var rename: (FolderEntry) -> Void
    var duplicate: (FolderEntry) -> Void
    var delete: (FolderEntry) -> Void
}

/// One folder's items; subfolders list theirs when expanded.
private struct IPadFolderContents: View {
    let folder: URL
    let source: any FileSource
    let actions: IPadFolderActions
    let generation: Int
    var onError: ((Error) -> Bool)? = nil
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var appTheme
    @State private var entries: [FolderEntry] = []
    @State private var error: String?

    var body: some View {
        Group {
            ForEach(entries) { entry in
                if entry.isDirectory {
                    let isExpanded = actions.isExpanded(entry.url)
                    DisclosureGroup(isExpanded: isExpanded) {
                        IPadFolderContents(folder: entry.url, source: source, actions: actions, generation: generation)
                    } label: {
                        FolderRowLabel(name: entry.name, isExpanded: isExpanded, select: { actions.select(entry) })
                            .contextMenu { menu(for: entry) }
                            // The label's row is the folder's selectable
                            // row (#787).
                            .tag(entry)
                    }
                } else {
                    let canOpen = entry.canOpen(in: actions.place)
                    // A `Button` with `.buttonStyle(.plain)` fires reliably on
                    // iPadOS even when `List(selection:)` is active, while
                    // calling `actions.select(entry)` preserves row selection
                    // and hardware-keyboard navigation (#787, #919).
                    Button {
                        actions.select(entry)
                        if canOpen { actions.openByTap(entry) }
                    } label: {
                        HStack {
                            Label(entry.title, systemImage: entry.isNotebook ? "book.pages" : "doc.text")
                            Spacer()
                            if entry.isNotebook, actions.isRunning(source.serverPath(entry.url)) {
                                // Its kernel is running.
                                Circle()
                                    .fill(ThemeColor(.ready))
                                    .frame(width: 6, height: 6)
                                    .accessibilityLabel("Kernel running")
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    // Only a file that can't open here is dimmed: the rest keeps
                    // the list's own tint and selected-row colour.
                    .opacity(canOpen ? 1 : 0.5)
                    .accessibilityElement(children: .combine)
                    .accessibilityHint(canOpen ? "" : "Can't open here")
                    .listRowBackground(
                        source.serverPath(entry.url) == actions.openPath
                            ? IPadPalette.openRowBackground(for: colorScheme, theme: appTheme) : nil
                    )
                    .contextMenu { menu(for: entry) }
                    .tag(entry)
                }
            }
            if let error {
                // The sidebar's offline line says it once for all folders.
                if !actions.offline {
                    Text(error).foregroundStyle(SidebarCaption()).font(.caption)
                }
            } else if entries.isEmpty {
                Text("No files").foregroundStyle(SidebarCaption())
            }
        }
        .onChange(of: folder) {
            entries = []
            error = nil
        }
        .task(id: "\(folder.absoluteString)#\(generation)") { await load() }
    }

    /// Runs as the view's task: a newer folder or refresh cancels it, and
    /// a cancelled listing changes nothing.
    private func load() async {
        do {
            let listed = try await source.list(folder)
            guard !Task.isCancelled else { return }
            entries = listed
            error = nil
            actions.listed(listed, folder)
        } catch {
            guard !Task.isCancelled else { return }
            if onError?(error) == true { return }
            self.error = FileSourceError.message(error, place: actions.place, machineName: actions.machineName)
        }
    }

    @ViewBuilder
    private func menu(for entry: FolderEntry) -> some View {
        if entry.isDirectory {
            Button { actions.newNotebook(entry.url) } label: { Label("New Notebook Here", systemImage: "doc.badge.plus") }
                .disabled(actions.offline)
            Button { actions.newFolder(entry.url) } label: { Label("New Folder Here", systemImage: "folder.badge.plus") }
                .disabled(!actions.canChange)
        } else {
            Button { actions.open(entry) } label: { Label("Open", systemImage: "doc") }
                .disabled(!entry.canOpen(in: actions.place))
        }
        Group {
            Button { actions.rename(entry) } label: { Label("Rename…", systemImage: "pencil") }
            // A machine's contents API copies files, not folders.
            if actions.place.isThisDevice || !entry.isDirectory {
                Button { actions.duplicate(entry) } label: { Label("Duplicate", systemImage: "plus.square.on.square") }
            }
            Divider()
            Button(role: .destructive) { actions.delete(entry) } label: { Label("Delete…", systemImage: "trash") }
        }
        .disabled(!actions.canChange)
    }
}

// MARK: - Toolbar

/// The open notebook's Markdown headings (#212), indented by level; a tap
/// selects the heading's cell and scrolls it to the top, as the Mac's
/// Outline tab does (#288). Rows for the iPad sidebar's list.
struct IPadOutlineRows: View {
    var page: PageModel
    /// After a heading is tapped: the notebook comes into view.
    var picked: () -> Void = {}
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var appTheme

    var body: some View {
        let headings = page.state.headings
        // Indent from the outline's top level, not from `#`.
        let top = headings.map(\.level).min() ?? 1
        let currentIndex = page.state.currentHeadingIndex
        if headings.isEmpty {
            Text(page.state.hasNotebook ? "No headings in this notebook" : "No notebook open")
                .foregroundStyle(SidebarCaption())
        } else {
            ForEach(Array(headings.enumerated()), id: \.offset) { index, heading in
                let isCurrent = index == currentIndex
                Button {
                    page.run("go-to-cell", arg: String(heading.cell))
                    picked()
                } label: {
                    Text(heading.text)
                        .fontWeight(isCurrent || heading.level == top ? .semibold : .regular)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, CGFloat(max(0, heading.level - top)) * 16)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .foregroundStyle(
                    isCurrent
                        ? AnyShapeStyle(IPadPalette.currentOutlineColor(for: colorScheme, theme: appTheme))
                        : AnyShapeStyle(Color.primary)
                )
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
                .accessibilityValue(isCurrent ? "Current section" : "")
            }
        }
    }
}

/// The title and, under it, the status line (#812): where the file is
/// saved, where it runs and the kernel. Without a notebook, the title alone,
/// with "on <machine>" for a machine's scene.
struct NotebookTitle: View {
    let title: String
    let header: HeaderStatus?
    let machineName: String?
    var page: PageModel
    var place: Place = .thisDevice
    var phone = false

    var body: some View {
        VStack(spacing: 0) {
            Text(title).font(.headline).lineLimit(1)
            if let header {
                NotebookStatusMenu(header: header, page: page, place: place, phone: phone)
            } else if let machineName, !machineName.isEmpty {
                Text("on \(machineName)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

/// The status line as a menu (#812): tapping it shows the file, save status
/// and any warning detail or recovery/retry action, the kernel's version,
/// the kernels to change to and where kernels run. The iPad shows the line
/// in full and the iPhone its short form; the accessibility label is the
/// full text on both. It is red while the kernel is missing or the save
/// state needs attention (`locked`, `saveAttention`, `offlineEdits`, or an
/// unconfirmed save while not retrying).
struct NotebookStatusMenu: View {
    let header: HeaderStatus
    var page: PageModel
    var place: Place = .thisDevice
    var phone = false

    var body: some View {
        Menu {
            fileSection
            kernelSection
        } label: {
            HStack(spacing: 2) {
                Text(phone ? header.short : header.full)
                    .font(.caption)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .imageScale(.small)
            }
            .foregroundStyle(header.needsAttention ? Color.red : Color.secondary)
        }
        .accessibilityLabel(header.full)
        .accessibilityHint("Shows the file and the kernel")
    }

    @ViewBuilder
    private var fileSection: some View {
        if let path = page.state.path {
            Section("File") {
                Text(path)
                Text(header.save)
                if let detail = header.saveDetail {
                    Text(detail)
                }
                if let action = header.saveMenuAction {
                    Button(action.title) {
                        page.run(action.command)
                    }
                    .disabled(action.isDisabled)
                }
            }
        }
    }

    private var kernelSection: some View {
        Section("Kernel") {
            // Which kernel runs, from its own reply (#693).
            if let version = page.state.kernelVersionLine {
                Text(version)
            }
            ForEach(page.state.kernels, id: \.name) { kernel in
                kernelChoice(kernel)
            }
            // A remote that isn't answering (#832), named for this window
            // when it is a machine's (#740).
            if let line = page.state.notAnswering(machine: machine) {
                Text(line).font(.caption).foregroundStyle(.secondary)
            }
            // Where every notebook's kernels run (#473), with the connected
            // machines as places (#701).
            if place.allows(.kernelLocation), AppModel.shared.kernelLocations.hasRemotes {
                KernelLocationPicker(running: page.state.sessions.count)
                    .pickerStyle(.inline)
            }
        }
    }

    /// The machine whose window this is (#740), when it is one.
    private var machine: String? { place.machineID.flatMap(AppModel.shared.machineName(_:)) }

    private func kernelChoice(_ kernel: PageState.Kernel) -> some View {
        Button {
            page.run("change-kernel", arg: kernel.name)
        } label: {
            if kernel.name == page.state.kernel {
                Label(kernel.pickerName, systemImage: "checkmark")
            } else {
                Text(kernel.pickerName)
            }
        }
        .accessibilityLabel(kernel.pickerLabel)
    }
}

/// The notebook's controls in the navigation bar (#812), in a fixed order.
/// The iPad's trailing items: Trust and Notebook Access while they apply
/// (they come first, so the rest never move), the Notebook | Journal
/// picker (for journals or while Journal view is showing, #819, #1083), Run Cell with its run menu, Interrupt
/// (always there, enabled while busy), Share and More. The
/// iPhone's: More at the top, and the run bar at the bottom (Interrupt,
/// Outline, Run Cell), in thumb reach (#209); Share, Trust and Notebook
/// Access are in its More menu.
struct IPadNotebookToolbar: ToolbarContent {
    var page: PageModel
    /// The window's place, for Unmute while its server is muted
    /// (ganymede-ui#1222).
    var place: Place = .thisDevice
    /// In the bottom toolbar, in thumb reach: the iPhone (#209).
    var bottom = false
    /// Asks for the notebook's new name (#209).
    var rename: () -> Void = {}

    var body: some ToolbarContent {
        if bottom {
            phoneItems
        }
        if !bottom {
            padItems
        }
    }

    // MARK: iPhone

    @ToolbarContentBuilder
    private var phoneItems: some ToolbarContent {
        // The iPhone's floating glass bar (`PhoneBottomBar`, #915) replaces
        // the old system `.bottomBar`, while `moreMenu` stays at the top
        // trailing position keeping every existing iPhone action.
        ToolbarItem(placement: .navigationBarTrailing) {
            moreMenu
        }
    }

    // MARK: iPad

    @ToolbarContentBuilder
    private var padItems: some ToolbarContent {
        ToolbarItemGroup(placement: .navigationBarTrailing) {
            // Only while this window's server is muted for the session
            // (ganymede-ui#1222).
            UnmuteHostButton(key: place.deviceMuteKey)
            // Only while the notebook isn't trusted.
            if !page.state.trusted {
                Button { page.run("trust") } label: { Label("Trust Notebook", systemImage: "checkmark.shield") }
            }
            // Only while the notebook asks for something its grant doesn't give.
            if let wanted = page.state.accessWanted, !wanted.isEmpty {
                Button { page.run("notebook-access") } label: { Label("Notebook Access", systemImage: "lock.shield") }
                    .accessibilityHint("Asks for \(wanted.joined(separator: ", "))")
            }
            // The view the header names (#819), for journals or while Journal
            // view is showing; basic notebooks keep the View and ⋯ menu items.
            if page.state.showsJournalPicker {
                JournalViewPicker(page: page)
            }
            RunCellMenu(page: page)
            interruptButton
                .labelStyle(.titleAndIcon)
            shareMenu
            moreMenu
        }
    }

    // MARK: Pieces

    /// Always there, enabled only while the kernel is busy.
    private var interruptButton: some View {
        Button { page.run("interrupt") } label: { Label("Interrupt", systemImage: "stop.fill") }
            .disabled(!page.state.isBusy)
    }

    private var shareMenu: some View {
        Menu {
            shareItems
        } label: {
            Label("Share", systemImage: "square.and.arrow.up")
        }
        .disabled(!page.state.hasNotebook)
    }

    @ViewBuilder
    private var shareItems: some View {
        Button { page.run("download") } label: { Label("Download", systemImage: "arrow.down.doc") }
        Menu {
            Button("Markdown") { page.run("export", arg: "markdown") }
            Button("Script") { page.run("export", arg: "script") }
        } label: {
            Label("Export As", systemImage: "square.and.arrow.up.on.square")
        }
        .disabled(page.state.publish != true)
        Button { page.run("publish") } label: {
            Label("Publish as Web Page…", systemImage: "globe")
        }
        .disabled(page.state.publish != true)
    }

    /// The rest, in a fixed order.
    private var moreMenu: some View {
        Menu {
            // The iPhone's Unmute, while its server is muted (ganymede-ui#1222).
            if bottom {
                UnmuteHostButton(key: place.deviceMuteKey)
            }
            editItems
            Divider()
            Button { page.run("shutdown-others") } label: {
                Label("Shut Down Other Kernels", systemImage: "power")
            }
            .disabled(page.state.otherSessions.isEmpty)
            Divider()
            fileItems
            Divider()
            Button { page.run("show-shortcuts") } label: { Label("Keyboard Shortcuts", systemImage: "keyboard") }
            Button {
                NotificationCenter.default.post(name: .showAppSettings, object: page)
            } label: {
                Label("Settings", systemImage: "gearshape")
            }
        } label: {
            Label("More", systemImage: "ellipsis.circle")
        }
        .disabled(!page.state.hasNotebook)
    }

    @ViewBuilder
    private var editItems: some View {
        // The journal view and back (#724).
        Button { page.run("toggle-journal") } label: {
            Label(page.state.journalToggleTitle, systemImage: page.state.journalToggleSymbol)
        }
        Button { page.run("insert-code") } label: { Label("Insert Code Cell", systemImage: "plus.rectangle") }
            .disabled(!page.state.editsCells)
        Button { page.run("insert-markdown") } label: { Label("Insert Markdown Cell", systemImage: "text.badge.plus") }
            .disabled(!page.state.editsCells)
        Picker("Cell Type", selection: cellType) {
            Text("Code").tag("code")
            Text("Markdown").tag("markdown")
            Text("Raw").tag("raw")
        }
        .disabled(!page.state.editsCells)
    }

    /// Save and Rename, then what the iPhone's bar has no room for: Share,
    /// Trust and Notebook Access (the iPad has them as buttons while they
    /// apply, and here always).
    @ViewBuilder
    private var fileItems: some View {
        Button { page.run("save") } label: { Label("Save", systemImage: "square.and.arrow.down") }
            .disabled(!page.state.canSave)
        Button(action: rename) { Label("Rename…", systemImage: "pencil") }
            .disabled(!page.state.canRename)
        if bottom {
            Menu {
                shareItems
            } label: {
                Label("Share", systemImage: "square.and.arrow.up")
            }
        }
        Button { page.run("trust") } label: { Label("Trust Notebook", systemImage: "checkmark.shield") }
            .disabled(page.state.trusted)
        Button { page.run("notebook-access") } label: {
            Label("Notebook Access…", systemImage: "lock.shield")
        }
        .disabled(page.state.hostGrants != true)
    }

    private var cellType: Binding<String> {
        Binding(
            get: { page.state.cellType ?? "code" },
            set: { page.run("cell-type", arg: $0) }
        )
    }
}

// MARK: - Key commands

/// The iPad's menu commands, which holding ⌘ lists and the iPadOS menu
/// bar shows. They act on the focused scene's page. As on the Mac, keys
/// the page handles itself (⇧↩ to run, A and B to insert) are not key
/// equivalents, which would also fire while typing; so Run, Restart and
/// Insert are in the menu bar (iPadOS 26) but not the ⌘ overlay.
struct IPadCommands: Commands {
    var body: some Commands {
        // Show/Hide Sidebar (⌃⌘S).
        SidebarCommands()
        CommandGroup(after: .sidebar) {
            IPadPanelButton()
            IPadInspectorButton()
            IPadFillButton()
            ZenModeCommand()
            ToolbarToggleCommand()
            IPadJournalButton()
            Divider()
            IPadTabNavigationButtons()
            Divider()
            CodeFontSizeCommands()
        }
        CommandGroup(replacing: .newItem) { IPadNewNotebook() }
        CommandGroup(replacing: .saveItem) { IPadSaveButton() }
        CommandMenu("Cell") {
            IPadPageButton("Run Cell", "run") { $0.editsCells }
            IPadPageButton(
                "Run All Cells", "run-all", key: AppMenuShortcut.runAllCells.key,
                modifiers: AppMenuShortcut.runAllCells.modifiers) { $0.editsCells }
            IPadPageButton("Run with Parameters…", "run-with-params") {
                $0.hasNotebook && $0.runParams == true && $0.readOnly != true
            }
            IPadPageButton("Clear All Outputs", "clear-outputs") { $0.editsCells }
            IPadPageButton("Insert Cell Below", "insert-below") { $0.editsCells }
            IPadPageButton("Insert Markdown Cell Below", "insert-markdown") { $0.editsCells }
            IPadPageButton("Collapse All Code", "collapse-all-code") { $0.editsCells }
            IPadPageButton("Expand All Code", "expand-all-code") { $0.editsCells }
            IPadPageButton("Go to Definition", "go-to-definition")
            IPadPageButton("Rename Symbol…", "rename-symbol") { $0.editsCells }
            // In a text editor tab there's no page: ⌘F goes on to the
            // editor's own find bar, as it did while the item was disabled.
            IPadPageButton(
                "Find…", "find", key: AppMenuShortcut.find.key, modifiers: AppMenuShortcut.find.modifiers,
                withoutPage: IPadPageButton.findInFirstResponder)
        }
        CommandMenu("Kernel") {
            IPadPageButton(
                "Interrupt", "interrupt", key: AppMenuShortcut.interrupt.key,
                modifiers: AppMenuShortcut.interrupt.modifiers)
            IPadPageButton("Restart", "restart")
            IPadPageButton("Restart & Run All", "restart-run-all") { $0.editsCells }
            IPadPageButton("Shut Down Other Kernels", "shutdown-others") { !$0.otherSessions.isEmpty }
        }
        // The iPadOS 26 menu bar's Help menu (#409, #423).
        CommandGroup(replacing: .help) {
            IPadKeyboardShortcutsButton()
            IPadAPIReferenceButton()
            Divider()
            HelpLinkCommands()
        }
    }
}

/// Help › Keyboard Shortcuts (#1345, #1170): the page's read-only overlay of
/// every key, from ⌥⌘/ (or the person's key) as a native menu key, since
/// WebKit gives the page a hardware key only while a text input session is
/// active and a native key command wins before it. Pressing it again closes
/// the overlay, as the page's `show-shortcuts` does. The page leaves the key
/// alone once it lists this item (`appOwnsKey`), so the press runs once.
/// A page that hasn't loaded ignores the press: it would queue the command
/// and open the overlay long after it.
private struct IPadKeyboardShortcutsButton: View {
    @FocusedValue(\.pageModel) private var page

    var body: some View {
        // iPad only: the iPhone's page never gets the app-owned list, so its
        // rebinding wouldn't move this key and the page would act on it too.
        if !isPhone {
            button
        }
    }

    private var button: some View {
        Button(IPadMenuTitle.keyboardShortcuts) {
            guard let page = KeyScene.page(focused: page), page.ready else { return }
            // With focus in the sidebar, a terminal or a field that took the
            // keyboard from the web view, the overlay's filter would take DOM
            // focus while the web view isn't first responder: typing and Esc
            // would go to the native view.
            if let web = page.webView, web.window != nil, !web.isHidden {
                _ = web.becomeFirstResponder()
            }
            page.run("show-shortcuts")
        }
        .userMenuKey(IPadMenuCommands.keyboardShortcutsID, fixed: AppMenuShortcut.keyboardShortcuts)
        // Never disabled: SwiftUI doesn't rebuild the iPad menu on every
        // focused-value or `ready` change, so a state taken before the page
        // loaded stays and the item drops the key for good (seen on CI,
        // #1345). The action checks `ready` when pressed instead, and the
        // focused value can stay nil after a first launch, so it falls back
        // to the key window's page.
    }
}

/// Help › API Reference (#423): opens the offline cell API reference in-app
/// in the focused iPad scene.
private struct IPadAPIReferenceButton: View {
    @FocusedValue(\.showAPIReference) private var showAPIReference

    var body: some View {
        Button(APIReferenceResources.title) {
            showAPIReference?.open()
        }
        .userMenuKey("menu:api-reference", fixed: nil)
        .disabled(showAPIReference == nil)
    }
}

/// The front scene's bottom panel (#251): whether it shows, and how to
/// show or hide it.
struct IPadPanelToggle {
    var shown: Bool
    var toggle: () -> Void
}

private struct IPadPanelKey: FocusedValueKey {
    typealias Value = IPadPanelToggle
}

extension FocusedValues {
    var iPadPanel: IPadPanelToggle? {
        get { self[IPadPanelKey.self] }
        set { self[IPadPanelKey.self] = newValue }
    }
}

/// View › Show/Hide Terminal Panel (⌃`), as on the Mac.
private struct IPadPanelButton: View {
    @FocusedValue(\.iPadPanel) private var panel

    var body: some View {
        Button(ToolbarMenu.terminalPanelTitle(shown: panel?.shown == true)) { panel?.toggle() }
            .userMenuKey("menu:terminal-panel", fixed: IPadMenuShortcut.terminalPanel)
            .disabled(panel == nil)
    }
}

/// The front iPad scene's right inspector (#276): whether a notebook is open
/// (available), whether it currently shows on screen, and how to toggle it.
struct IPadInspectorToggle {
    var available: Bool
    var shown: Bool
    var toggle: () -> Void
}

private struct IPadInspectorKey: FocusedValueKey {
    typealias Value = IPadInspectorToggle
}

/// The front iPad scene's fill-screen state (#276), for View › Fill Screen /
/// Restore Layout in the iPadOS 26 menu bar.
struct IPadFillToggle {
    var filled: WindowArea?
    var toggle: () -> Void
}

private struct IPadFillKey: FocusedValueKey {
    typealias Value = IPadFillToggle
}

extension FocusedValues {
    var iPadInspector: IPadInspectorToggle? {
        get { self[IPadInspectorKey.self] }
        set { self[IPadInspectorKey.self] = newValue }
    }

    var iPadFill: IPadFillToggle? {
        get { self[IPadFillKey.self] }
        set { self[IPadFillKey.self] = newValue }
    }
}

/// View › Show/Hide Inspector (⌥⌘0), matching the Mac (#276). Disabled when
/// no notebook is open (or on iPhone, which sets no `iPadInspector`).
private struct IPadInspectorButton: View {
    @FocusedValue(\.iPadInspector) private var inspector

    var body: some View {
        Button(inspector?.shown == true ? "Hide Inspector" : "Show Inspector") {
            inspector?.toggle()
        }
        .userMenuKey("toggle-inspector", fixed: AppMenuShortcut.inspector)
        .disabled(inspector?.available != true)
    }
}

/// View › Fill Screen / Restore Layout for the front iPad scene (#276).
/// Leaves `⇧⌘↩` to Cell › Run All Cells on iPadOS.
private struct IPadFillButton: View {
    @FocusedValue(\.iPadFill) private var fill

    var body: some View {
        Button(fill?.filled == nil ? IPadMenuTitle.fillScreen : IPadMenuTitle.restoreLayout) {
            fill?.toggle()
        }
        // No key until the person gives one: ⇧⌘↩ is Cell › Run All Cells here.
        .userMenuKey("menu:fill-window", fixed: nil)
        .disabled(fill == nil)
    }
}

/// View › View as Journal / Open as Notebook (#702): mirrors Mac `JournalCommand`.
private struct IPadJournalButton: View {
    @FocusedValue(\.pageModel) private var page

    var body: some View {
        // As `IPadPageButton` (#1348): never disabled, and the key window's
        // page when the focused one is nil.
        Button(page?.state.journalToggleTitle ?? "View as Journal") {
            guard let page = KeyScene.page(focused: page), page.ready, page.state.hasNotebook else { return }
            page.run("toggle-journal")
        }
    }
}

/// View › Select Previous/Next Tab (`⌃⇧Tab` / `⌃Tab`) for the iPad tab strip.
private struct IPadTabNavigationButtons: View {
    @FocusedValue(\.iPadTabCommands) private var tabs

    var body: some View {
        // On the iPad never disabled (#1456): the menu isn't rebuilt on every
        // focused-value change, so an item built while `tabs` was nil could
        // stay disabled (#1444). The action asks the key scene's tab commands
        // when pressed; `IPadTabStore.selectNext`/`selectPrevious` cycle only
        // with another tab to go to. The iPhone has no tabs: its items stay
        // disabled.
        let isPad = UIDevice.current.userInterfaceIdiom == .pad
        Button(IPadMenuTitle.previousTab) {
            KeyScene.tabCommands(focused: tabs)?.previousTab()
        }
        .userMenuKey("menu:previous-tab", fixed: IPadMenuShortcut.previousTab)
        .disabled(!isPad && tabs?.canCycle != true)
        Button(IPadMenuTitle.nextTab) {
            KeyScene.tabCommands(focused: tabs)?.nextTab()
        }
        .userMenuKey("menu:next-tab", fixed: IPadMenuShortcut.nextTab)
        .disabled(!isPad && tabs?.canCycle != true)
    }
}

/// File › Save (⌘S): saves an active iPad text editor tab if open, else the
/// active notebook page.
private struct IPadSaveButton: View {
    @FocusedValue(\.pageModel) private var page
    @FocusedValue(\.iPadEditorDocument) private var editor

    var body: some View {
        if let editor {
            Button("Save") { Task { await editor.save() } }
                .keyboardShortcut(AppMenuShortcut.save)
                .disabled(!editor.dirty)
        } else {
            // As `IPadPageButton` (#1348): never disabled, and the key
            // window's page when the focused one is nil.
            Button("Save") {
                guard let page = KeyScene.page(focused: page), page.ready,
                    page.state.hasNotebook, page.state.readOnly != true
                else { return }
                page.run("save")
            }
            .keyboardShortcut(AppMenuShortcut.save)
        }
    }
}

/// File › New Notebook (⌘N), New Tab (⌘T), Close Tab (⌘W), and Open Example
/// Notebooks. A machine's scene (#758) has notebooks only, as the Mac's
/// machine windows: consoles and examples are this device's.
private struct IPadNewNotebook: View {
    @FocusedValue(\.pageModel) private var page
    @FocusedValue(\.iPadPlace) private var place
    @FocusedValue(\.iPadServerFolder) private var serverFolder
    @FocusedValue(\.iPadTabCommands) private var tabs

    var body: some View {
        let local = place?.isThisDevice ?? true
        let defaultFolder = serverFolder ?? (local ? MountedFolders.appFolderName : "")
        let showsTabItems = IPadTabMenu.shown(
            focused: tabs, isPad: UIDevice.current.userInterfaceIdiom == .pad)
        // Never disabled, and the key window's page when the focused values
        // are nil (#1348). The key scene's tab commands stand in for a nil
        // focused value when pressed (#1456).
        Button("New Notebook") {
            if let resolved = KeyScene.tabCommands(focused: tabs) {
                resolved.newNotebook()
            } else {
                KeyScene.page(focused: page)?.run("new-notebook", arg: defaultFolder)
            }
        }
        .keyboardShortcut(AppMenuShortcut.newNotebook)

        if showsTabItems {
            Button(IPadMenuTitle.newTab) { KeyScene.tabCommands(focused: tabs)?.newTab() }
                .userMenuKey("menu:new-tab", fixed: IPadMenuShortcut.newTab)
        }

        // A DuckDB prompt in the page, for the notebook folder (#679).
        Button("New DuckDB Console") {
            if let resolved = KeyScene.tabCommands(focused: tabs) {
                if resolved.canCreateConsole { resolved.newConsole() }
            } else {
                KeyScene.page(focused: page)?.run("new-duckdb-console", arg: defaultFolder)
            }
        }
        // Not for a nil page (#1348): the key window's page stands in.
        .disabled(tabs != nil ? !(tabs?.canCreateConsole ?? false) : !local)

        // A copy of the example notebooks in a new folder (#414, #465).
        Button("Open Example Notebooks") {
            KeyScene.page(focused: page)?.run("open-examples", arg: MountedFolders.appFolderName)
        }
        .disabled(!local)

        if showsTabItems {
            Divider()
            // Never disabled (#1241): a disabled Close Tab lets ⌘W through
            // to the system's Close Window, which closes the scene and so the
            // app. On the lone blank start tab `closeTab()` does nothing
            // (`requestCloseIPadTab` checks `canClose`). The menu also isn't
            // rebuilt each time `canClose` changes, so a disabled item could
            // stay disabled after a second tab opens. Always in the menu on
            // the iPad (#1456): left out while the focused tab commands were
            // nil, nothing held ⌘W (the hidden guard in `iPadRoot` exists
            // only when Close Tab has another key). Pressed, it asks the key
            // scene's tab commands, and with none does nothing.
            Button(IPadMenuTitle.closeTab) { KeyScene.tabCommands(focused: tabs)?.closeTab() }
                .userMenuKey("menu:close-tab", fixed: IPadMenuShortcut.closeTab)
        }
    }
}

/// A menu item that runs a page command.
private struct IPadPageButton: View {
    let title: String
    let id: String
    var key: KeyEquivalent?
    var modifiers: EventModifiers = .command
    /// When it can run; by default, while a notebook is open.
    var enabled: (PageState) -> Bool
    /// What the item does when the key scene has no page, as in a text
    /// editor tab, where the item (never disabled) has taken its key from
    /// the editor. By default, nothing.
    var withoutPage: (@MainActor () -> Void)?
    @FocusedValue(\.pageModel) private var page

    init(
        _ title: String, _ id: String, key: KeyEquivalent? = nil, modifiers: EventModifiers = .command,
        enabled: @escaping (PageState) -> Bool = { $0.hasNotebook },
        // After `enabled`, so a trailing closure still means `enabled`.
        withoutPage: (@MainActor () -> Void)? = nil
    ) {
        self.title = title
        self.id = id
        self.key = key
        self.modifiers = modifiers
        self.withoutPage = withoutPage
        self.enabled = enabled
    }

    /// Sends Find to the first responder: a text editor tab's
    /// `CodeTextView`, whose find interaction shows its find bar.
    static func findInFirstResponder() {
        let handled = UIApplication.shared.sendAction(
            #selector(UIResponderStandardEditActions.find(_:)), to: nil, from: nil, for: nil)
        UITestHarness.logMenuCommand("find sent to the first responder: handled=\(handled)")
    }

    var body: some View {
        // Never disabled, and the key window's page when the focused one
        // hasn't reached the menus (#1348): after a first launch the focused
        // value can stay nil, and SwiftUI doesn't rebuild the iPad menu on
        // every focused-value or state change, so a disabled item stayed
        // disabled. The action checks the page's state when pressed instead.
        let button = Button(title) {
            let found = KeyScene.page(focused: page)
            UITestHarness.logMenuCommand(
                "\(id) focused=\(page != nil) page=\(found != nil) ready=\(found?.ready == true) "
                    + "enabled=\(found.map { enabled($0.state) } == true)")
            guard let page = found else {
                withoutPage?()
                return
            }
            guard page.ready, enabled(page.state) else { return }
            page.run(id)
        }
        if let key {
            button.keyboardShortcut(key, modifiers: modifiers)
        } else {
            button
        }
    }
}
#endif
