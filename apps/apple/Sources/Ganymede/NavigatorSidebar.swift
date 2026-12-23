#if os(macOS)
import AppKit
import SwiftUI

/// The Mac window's sidebar (#246): a strip of navigator tabs
/// (`NavigatorTab`), each using the sidebar's full height, as Xcode's
/// navigators do.
struct NavigatorSidebar: View {
    let folder: URL
    /// Where the files are; this Mac's disk for now (#737).
    var source: any FileSource = LocalFileSource()
    /// The window's place (#740): its own is the place menu's current one,
    /// and a machine's has no Recents (this Mac's notebooks), Reveal in
    /// Finder or text editor.
    var place: Place = .thisDevice
    var page: PageModel?
    /// `FolderSidebar.tabControllers`.
    let tabControllers: @MainActor () -> [WorkspaceTabController]
    /// The window's bottom panel, for terminals the foot's menu opens (a
    /// machine's window has one too, #858).
    var panel: PanelController?
    /// Missing start folder notice shown in Files (#827).
    var startFolderNotice: String? = nil
    var onDismissStartFolderNotice: () -> Void = {}
    var onChangeFolder: (URL) -> Void = { _ in }
    var onMissingStartFolder: (URL, String) -> Void = { _, _ in }
    /// Shows the window's sidebar column (#879): its keys bring it back
    /// when the window has it hidden, or an area fills over it.
    var showSidebar: () -> Void = {}
    /// The palette's request to show a tab (#1193), which the window sets
    /// after showing the column and this clears once taken, so mounting the
    /// sidebar never replays it.
    var tabRequest: IPadSidebarAction? = nil
    var onConsumeTabRequest: () -> Void = {}
    /// Opens a notebook/data server path when no `.page` tab is currently active
    /// (for example on a `.terminal` or `.editor` tab) (#904).
    var onOpenNotebook: (String) -> Void = { _ in }
    var onNewNotebook: (String) -> Void = { _ in }
    /// Opens a reference page, or one entry of it, in the window's reference
    /// tab: the page's id, and the heading's anchor when one is picked
    /// (#1160).
    var onOpenReference: (String?, String?) -> Void = { _, _ in }
    let openFile: (String) -> Void
    /// The selected tab, kept per window.
    @SceneStorage("navigator.tab") private var tab: NavigatorTab = .files
    /// ⌘⇧F's request that Find's field take the keyboard.
    @State private var findFocus = FindFocusRequest()
    private let terminals = OpenTerminals.shared
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 0) {
            // This Mac and each connected machine (#701); nothing to switch
            // to without a machine.
            if model.places.count > 1 {
                PlaceMenu(
                    entries: model.places, current: place, reachability: .shared
                ) { picked in
                    if picked != place,
                       let target = WindowTarget.root(
                           of: picked, device: model.root, startFolder: model.startFolder(for: picked)) {
                        WorkspaceTabs.openTarget(target) { openWindow(value: $0) }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.top, 8)
            }
            // The app's mark and name (#873): the window's own header, above
            // its navigators, as a Mac app's sidebar has. The icon is the
            // app's, so only the name is read.
            HStack(spacing: 8) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)
                Text("Ganymede")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(SidebarBrand())
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.top, 10)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            capsule
            Divider()
            switch shownTab {
            case .files:
                FolderSidebar(
                    folder: folder, source: source, place: place,
                    thisMacRoot: model.thisMacRoot(for: place),
                    machineName: place.machineID.flatMap(model.machineName(_:)),
                    startFolder: model.startFolder(for: place),
                    notice: startFolderNotice,
                    onDismissNotice: onDismissStartFolderNotice,
                    onChangeFolder: onChangeFolder,
                    onMissingStartFolder: onMissingStartFolder,
                    page: page,
                    tabControllers: tabControllers,
                    onOpenNotebook: onOpenNotebook,
                    onNewNotebook: onNewNotebook,
                    openFile: openFile)
            case .find, .search, .outline:
                // The Mac's one Find (#879): a stored Search or Outline
                // shows here, and its field's outline stands in while the
                // field is empty.
                FindNavigator(
                    folder: folder, source: source, place: place, page: page,
                    onOpenNotebook: onOpenNotebook,
                    openFile: openFile, focusRequest: $findFocus)
            case .running:
                RunningList(place: place, page: page, onOpenNotebook: onOpenNotebook)
            case .journals:
                JournalsNavigator(place: place, page: page, onOpenNotebook: onOpenNotebook)
            case .recents:
                // This Mac's own server's notebooks are the ones under its
                // `root_dir`, opened by their path in it (#883).
                RecentsNavigator(
                    page: page, place: place, root: model.thisMacRoot(for: place),
                    onOpenNotebook: onOpenNotebook)
            case .reference:
                // The index alone (#1160): a page or entry picked here opens
                // in the main view's reference tab, never beside this list.
                ReferenceNavigator(onOpen: onOpenReference)
            }
            Divider()
            ProjectLine(
                folder: folder,
                // A machine's home isn't this Mac's: its paths stay as its
                // server reports them (#873).
                home: place.isThisDevice ? projectHome : nil,
                placeName: placeName,
                showsInFinder: place.isThisDevice,
                panel: panel)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("navigator-sidebar")
        .background {
            // ⌥⌘4 and ⌘⇧F, and the capsule's own keys (#879, #905): a key shows
            // its navigator, so the column comes back first when the window
            // has it hidden. ⌥⌘4 was Outline's key (moved from ⌘4 when workspace
            // tabs took ⌘1–⌘9) and still opens Find; ⌘⇧F opens Find and puts the
            // cursor in its field, as a Mac app's Find does.
            Group {
                Button("Find") {
                    showSidebar()
                    findFocus.clear()
                    tab = .find
                }
                .keyboardShortcut(AppMenuShortcut.findTabMac)
                Button("Find in Notebook") {
                    showSidebar()
                    tab = .find
                    findFocus.trigger()
                }
                .keyboardShortcut(AppMenuShortcut.findInNotebook)
            }
            .buttonStyle(.plain)
            .opacity(0)
            .accessibilityHidden(true)
            .frame(width: 0, height: 0)
        }
        .onChange(of: tabRequest, initial: true) { _, request in
            guard let request else { return }
            onConsumeTabRequest()
            findFocus.clear()
            tab = request.tab
        }
    }

    /// The tabs in one capsule (#873): the shown tab draws its symbol and its
    /// name on a raised fill and takes the width the others leave; the rest
    /// draw the symbol alone. No segment's width depends on the Running
    /// badge — it is an overlay — so nothing moves as kernels come and go.
    private var capsule: some View {
        HStack(spacing: 2) {
            ForEach(tabs) { item in
                Button {
                    // The key shows its navigator, so the column comes
                    // back first when the window has it hidden (#879).
                    showSidebar()
                    findFocus.clear()
                    tab = item
                } label: {
                    segment(item)
                }
                .buttonStyle(.plain)
                .contentShape(Rectangle())
                .foregroundStyle(shownTab == item ? AnyShapeStyle(SidebarInk()) : AnyShapeStyle(SidebarCaption()))
                .help(item.help)
                .accessibilityLabel(item.title)
                .accessibilityIdentifier("sidebar-tab-\(item.rawValue)")
                // How many kernels and terminals run, said here: the badge
                // itself is hidden from VoiceOver.
                .accessibilityValue(item == .running ? NavigatorTab.runningValue(running) : "")
                .accessibilityAddTraits(shownTab == item ? .isSelected : [])
                .keyboardShortcut(item.shortcut, modifiers: NavigatorTab.shortcutModifiers(for: .mac))
                .overlay(alignment: .topTrailing) {
                    badge(item)
                        .allowsHitTesting(false)
                }
            }
        }
        // One tab group to VoiceOver (#873): each segment is a tab in it,
        // with its name and whether it is shown.
        .accessibilityElement(children: .contain)
        .accessibilityAddTraits(.isTabBar)
        .padding(3)
        // Draw the decorative capsule border behind the buttons (and outside hit
        // testing) so it cannot intercept pointer clicks or tooltips on macOS (#920).
        .background(
            ZStack {
                Capsule().fill(Color.primary.opacity(0.05))
                Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
            }
            .allowsHitTesting(false)
        )
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }

    @ViewBuilder
    private func segment(_ item: NavigatorTab) -> some View {
        if shownTab == item {
            // The name gives way to the symbol alone when the capsule is too
            // narrow for both: at the sidebar's 180pt the other five tabs
            // leave it about 28pt, and a truncated word reads worse than the
            // symbol on its own. The tooltip keeps the name to hand.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 5) {
                    Image(systemName: item.symbol)
                        .symbolVariant(.fill)
                    Text(item.title)
                        .lineLimit(1)
                        .fixedSize()
                }
                Image(systemName: item.symbol)
                    .symbolVariant(.fill)
            }
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, minHeight: 22)
            .background(
                RoundedRectangle(cornerRadius: 5)
                    .fill(colorScheme == .dark ? Color.primary.opacity(0.1) : Color.white.opacity(0.82))
            )
            .contentShape(Rectangle())
        } else {
            Image(systemName: item.symbol)
                .frame(width: 24, height: 22)
                .contentShape(Rectangle())
        }
    }

    /// How many kernels and terminals run, on the Running tab.
    @ViewBuilder
    private func badge(_ item: NavigatorTab) -> some View {
        if item == .running, running > 0 {
            Text("\(running)")
                .font(.system(size: 9, weight: .semibold))
                .padding(.horizontal, 3)
                .background(Capsule().fill(ThemeColor(.accentFill)))
                .foregroundStyle(ThemeColor(.onAccent))
                .offset(x: 2, y: -2)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// This Mac's home folder, which the foot abbreviates to "~".
    private var projectHome: URL { FileManager.default.homeDirectoryForCurrentUser }

    /// "This Mac", or the name of the machine whose window this is (#740).
    private var placeName: String {
        place.machineID.flatMap(model.machineName(_:)) ?? Places.deviceName
    }

    /// The tabs: not Recents for a machine, whose notebooks aren't in them.
    private var tabs: [NavigatorTab] {
        NavigatorTab.tabs(for: place)
    }

    /// The selected tab, or the one that stands for it here (#879).
    private var shownTab: NavigatorTab { NavigatorTab.shown(tab, in: tabs) }

    private var running: Int { (page?.state.sessions.count ?? 0) + terminals.entries.count }
}

// MARK: - Find

/// The Find tab (#879): one field over the open notebook's outline while it
/// is empty, and over the notebook's matching cells and then the folder's
/// files while it isn't. The notebook's matches come from the page, which
/// searches them on `find-in-notebook`; the files' from `FileSearch`, as the
/// old Search tab did (#246).
private struct FindNavigator: View {
    let folder: URL
    let source: any FileSource
    var place: Place = .thisDevice
    var page: PageModel?
    var onOpenNotebook: (String) -> Void = { _ in }
    let openFile: (String) -> Void
    /// Set by ⌘⇧F: `FindField` takes the keyboard and confirms ownership.
    @Binding var focusRequest: FindFocusRequest
    @Environment(\.openWindow) private var openWindow
    @SceneStorage("navigator.query") private var query = ""
    @SceneStorage("navigator.contents") private var contents = false
    @State private var results = FileSearch.Results()
    @State private var searching = false
    @State private var trackedPage: PageModel?
    @State private var lastQueryPageID: ObjectIdentifier?

    private var pageKey: String {
        page.map { String(UInt(bitPattern: ObjectIdentifier($0))) } ?? ""
    }

    var body: some View {
        VStack(spacing: 0) {
            field
            list
        }
        .onAppear {
            trackedPage = page
        }
        // When switching tabs while Find is visible, clear old highlights on the
        // deactivated page and re-run on the newly active page (#904).
        .onChange(of: page.map(ObjectIdentifier.init)) { _, _ in
            trackedPage?.run("find-in-notebook", arg: "")
            trackedPage = page
        }
        // The page searches the cells a moment after typing stops (#879).
        .task(id: "\(pageKey)|\(query)") { await find() }
        // A page loaded again forgets it was asked, as it forgets
        // `inspect-variables`: the field's query is asked again, so a
        // reloaded page shows its notebook's matches without the field
        // having to change.
        .onChange(of: page?.ready) { _, ready in
            guard ready == true, let page,
                  FindLayout.shouldReask(query: query, find: page.state.notebookFind) else { return }
            page.run("find-in-notebook", arg: FindLayout.normalized(query))
        }
        .task(id: "\(folder.absoluteString)|\(query)|\(contents)") { await search() }
        // The page has no reason to keep searching the notebook once the
        // tab goes; an empty query clears its matches.
        .onDisappear {
            focusRequest.clear()
            trackedPage?.run("find-in-notebook", arg: "")
            trackedPage = nil
        }
    }

    private var field: some View {
        VStack(alignment: .leading, spacing: 6) {
            FindField(prompt: "Find", text: $query, focusRequest: $focusRequest) {
                query = ""
            }
            .accessibilityIdentifier("find-field")
            Toggle("Contents", isOn: $contents)
                .toggleStyle(.checkbox)
                .font(.callout)
                .accessibilityIdentifier("find-contents-toggle")
                .help("Search the text of the notebooks, not only their names")
        }
        .padding(.horizontal, 10)
        .padding(.top, 8)
    }

    /// The page's answer that can show: while it is for the query the
    /// field holds, never another query's.
    private var found: PageState.NotebookFind? {
        page.flatMap { FindLayout.answer(for: query, in: $0.state.notebookFind) }
    }

    /// The sections in order (#879), each drawn by its own case: the
    /// outline alone needs the whole tab, as a list of its own.
    @ViewBuilder
    private var list: some View {
        let sections = FindLayout.sections(query: query, hasNotebook: page?.state.hasNotebook == true)
        if sections == [.outline] {
            OutlineNavigator(page: page)
        } else {
            List {
                ForEach(sections, id: \.self) { section in
                    switch section {
                    case .notebook: notebookSection
                    case .files: fileSection
                    // Only alone, above: a list can't hold the outline's.
                    case .outline: EmptyView()
                    }
                }
            }
            .listStyle(.sidebar)
            .scrollContentBackground(.hidden)
            .overlay { status }
        }
    }

    /// The notebook's matches, under the heading above each one (#879).
    private var notebookSection: some View {
        Section("In this notebook") {
            ForEach(found?.matches ?? []) { match in
                Button {
                    page?.run("go-to-cell", arg: String(match.cell))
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
                .buttonStyle(.plain)
                .help(match.heading.map { "\($0): \(match.snippet)" } ?? match.snippet)
            }
            if let more = found?.more, more > 0 {
                Text("and \(more) more")
                    .font(.caption)
                    .foregroundStyle(SidebarCaption())
            }
        }
    }

    /// The folder's files, names first, then what their notebooks say when
    /// "Contents" is ticked: the old Search tab's rows.
    private var fileSection: some View {
        let matches = results.names + results.contents
        return Section("In \(folderName)") {
            ForEach(Array(matches.enumerated()), id: \.offset) { _, match in row(match) }
        }
    }

    /// The window's folder's name, or "/" at the root.
    private var folderName: String {
        let name = folder.lastPathComponent
        return name.isEmpty ? "/" : name
    }

    /// What the list says while it has no rows (#879): the layout decides,
    /// so the notebook's late answer keeps "Searching…" up rather than
    /// letting the files' empty scan say "No matches" first.
    @ViewBuilder
    private var status: some View {
        switch FindLayout.status(
            query: query, hasNotebook: page?.state.hasNotebook == true, find: page?.state.notebookFind,
            searchingFiles: searching, fileMatches: results.names.count + results.contents.count,
            stoppedEarly: results.stoppedEarly) {
        case .none:
            EmptyView()
        case .searching:
            Text("Searching…").foregroundStyle(SidebarCaption())
        case .nothing(let stoppedEarly):
            Text(stoppedEarly ? "No matches in the files searched" : "No matches")
                .foregroundStyle(SidebarCaption())
        }
    }

    private func row(_ match: FileSearch.Match) -> some View {
        Button {
            open(match.entry)
        } label: {
            VStack(alignment: .leading, spacing: 2) {
                Label(match.entry.title, systemImage: symbol(match.entry))
                Text(relativeFolder(match.entry))
                    .font(.caption)
                    .foregroundStyle(SidebarCaption())
                    .lineLimit(1)
                if let snippet = match.snippet {
                    Text(snippet)
                        .font(.system(.caption, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!match.entry.isDirectory && !match.entry.canOpen(in: place))
        .contextMenu {
            Button("Open") { open(match.entry) }
                .disabled(!match.entry.isDirectory && !match.entry.canOpen(in: place))
            if match.entry.isNotebook || match.entry.isDirectory {
                Button("Open in New Tab") {
                    if let target = WindowTarget(opening: match.entry) {
                        WorkspaceTabs.openOrFocusTab(target) { openWindow(value: $0) }
                    }
                }
            }
            if place.isThisDevice {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([match.entry.url]) }
            }
        }
    }

    private func symbol(_ entry: FolderEntry) -> String {
        entry.isDirectory ? "folder" : entry.isNotebook ? "book.closed" : "doc"
    }

    /// The match's folder, relative to the window's.
    private func relativeFolder(_ entry: FolderEntry) -> String {
        FileSearch.relativeFolder(of: entry.url, in: folder)
    }

    private func open(_ entry: FolderEntry) {
        if entry.opensInPage {
            WorkspaceTabs.openOrFocus(
                WindowTarget(opening: entry),
                serverPath: entry.serverPath,
                in: page,
                fallback: onOpenNotebook
            )
        } else if entry.isDirectory {
            if let target = WindowTarget(opening: entry) {
                WorkspaceTabs.openOrFocusTab(target) { openWindow(value: $0) }
            }
        } else if entry.canOpen(in: place) {
            openFile(entry.serverPath)
        }
    }

    /// Runs as the view's task for the query: a newer query cancels it,
    /// and with it the scan. Only the latest search changes `results` and
    /// `searching`, so an older one never shows its matches or clears the
    /// flag under a newer query. The previous results stay until the new
    /// ones arrive.
    private func search() async {
        guard !FileSearch.normalized(query).isEmpty else {
            results = FileSearch.Results()
            searching = false
            return
        }
        searching = true
        // Wait for typing to stop.
        try? await Task.sleep(nanoseconds: 250_000_000)
        guard !Task.isCancelled else { return }
        let (query, folder, contents, source) = (query, folder, contents, source)
        // Off the main thread; a detached task doesn't inherit
        // cancellation, so pass it on, and the scan checks its own flag.
        let scan = Task.detached(priority: .userInitiated) {
            await FileSearch().run(query, in: folder, contents: contents, source: source)
        }
        let found = await withTaskCancellationHandler {
            await scan.value
        } onCancel: {
            scan.cancel()
        }
        guard !Task.isCancelled else { return }
        results = found
        searching = false
    }

    /// Asks the page for the notebook's matches (#879), a moment after
    /// typing stops, as the outline waits for its headings. A newer query
    /// cancels this one, and an empty field clears the page's matches.
    private func find() async {
        let query = FindLayout.normalized(query)
        guard !query.isEmpty else {
            page?.run("find-in-notebook", arg: "")
            return
        }
        let currentPageID = page.map(ObjectIdentifier.init)
        let switchedPage = currentPageID != lastQueryPageID
        lastQueryPageID = currentPageID
        if !switchedPage {
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
        }
        page?.run("find-in-notebook", arg: query)
    }
}

// MARK: - Journals

/// The notebooks an agent is in or last wrote, in the window's place (#705,
/// #740): the server's open rooms, asked again every few seconds while the
/// tab shows.
private struct JournalsNavigator: View {
    let place: Place
    var page: PageModel?
    var onOpenNotebook: (String) -> Void = { _ in }
    @Environment(AppModel.self) private var model
    @Environment(\.openWindow) private var openWindow
    @State private var result: Journals.Result?

    var body: some View {
        let journals: [Journals.Journal] = if case .rooms(let rooms)? = result { Journals.journalsOf(rooms) } else { [] }
        List {
            ForEach(journals) { journal in
                Button {
                    open(journal)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Label(journal.name, systemImage: "book.pages")
                                .lineLimit(1)
                            Text([journal.agent, Journals.status(journal)].compactMap { $0 }.joined(separator: " · "))
                                .font(.caption).foregroundStyle(SidebarCaption()).lineLimit(1)
                        }
                        Spacer()
                        if journal.running {
                            Circle().fill(ThemeColor(.ready)).frame(width: 6, height: 6)
                                .accessibilityLabel("An agent is in it")
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(journal.path)
                .contextMenu {
                    Button("Open") { open(journal) }
                    Button("Open in New Tab") { openInNewTab(journal) }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .accessibilityIdentifier("journals-navigator")
        .overlay { status(journals) }
        // Starts when the tab shows, and restarts when the place or server
        // (its address and token) changes.
        .task(id: pollID) { await poll() }
    }

    private var pollID: String {
        "\(model.serverURL?.absoluteString ?? "")|\(place.mountPath)"
    }

    @ViewBuilder
    private func status(_ journals: [Journals.Journal]) -> some View {
        if result == nil {
            ProgressView()
        } else if let text = Journals.statusMessage(result, journalCount: journals.count) {
            message(text)
        }
    }

    private func message(_ text: String) -> some View {
        Text(text).foregroundStyle(SidebarCaption()).multilineTextAlignment(.center).padding()
    }

    private func open(_ journal: Journals.Journal) {
        WorkspaceTabs.openOrFocus(
            WindowTarget.file(serverPath: journal.path, in: place),
            serverPath: journal.path,
            in: page,
            fallback: onOpenNotebook
        )
    }

    private func openInNewTab(_ journal: Journals.Journal) {
        if let target = WindowTarget.file(serverPath: journal.path, in: place) {
            WorkspaceTabs.openOrFocusTab(target) { openWindow(value: $0) }
        }
    }

    /// A server without the rooms list won't start answering, so it is not asked again.
    private func poll() async {
        result = nil
        guard let server = model.serverURL else { return }
        while !Task.isCancelled {
            let answer = await Journals.fetch(place: place, server: server)
            guard !Task.isCancelled else { return }
            result = answer
            if answer == .unsupported { return }
            try? await Task.sleep(for: .seconds(Journals.pollSeconds))
        }
    }
}

// MARK: - Outline

/// The open notebook's Markdown headings (#212, #249), indented by level;
/// highlights the current section with accessible contrast and clicking one
/// selects its cell and scrolls it to the top.
struct OutlineNavigator: View {
    var page: PageModel?
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var appTheme

    var body: some View {
        let headings = page?.state.headings ?? []
        // Indent from the outline's top level, not from `#`.
        let top = headings.map(\.level).min() ?? 1
        let currentIndex = page?.state.currentHeadingIndex
        List {
            ForEach(Array(headings.enumerated()), id: \.offset) { index, heading in
                let isCurrent = index == currentIndex
                Button {
                    page?.run("go-to-cell", arg: String(heading.cell))
                } label: {
                    Text(heading.text)
                        .fontWeight(isCurrent || heading.level == top ? .semibold : .regular)
                        .foregroundStyle(
                            isCurrent
                                ? AnyShapeStyle(IPadPalette.currentOutlineColor(for: colorScheme, theme: appTheme))
                                : AnyShapeStyle(Color.primary)
                        )
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.leading, CGFloat(max(0, heading.level - top)) * 12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(heading.text)
                .accessibilityAddTraits(isCurrent ? .isSelected : [])
                .accessibilityValue(isCurrent ? "Current section" : "")
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .accessibilityIdentifier("outline-navigator")
        .overlay {
            if headings.isEmpty {
                Text(page?.state.hasNotebook == true ? "No headings in this notebook" : "No notebook open")
                    .foregroundStyle(SidebarCaption())
                    .multilineTextAlignment(.center)
                    .padding()
            }
        }
    }
}

// MARK: - Recents

/// File › Open Recent's notebooks: in this window, or a new one.
private struct RecentsNavigator: View {
    var page: PageModel?
    /// The window's place (#883): this Mac's own server's window opens its
    /// notebooks by their path in that server's root.
    var place: Place = .thisDevice
    /// The folder a this-Mac window's server is rooted at (`root_dir`);
    /// nil for this device's windows, whose notebook paths are their own.
    var root: URL?
    var onOpenNotebook: (String) -> Void = { _ in }
    private let recents = Recents.shared
    @Environment(\.openWindow) private var openWindow

    private typealias Entry = RecentEntry

    /// The Recents this window can open (`RecentEntry.entries`).
    private var entries: [Entry] { RecentEntry.entries(recents.urls, root: root) }

    var body: some View {
        let entries = entries
        List {
            ForEach(entries) { entry in
                Button {
                    open(entry)
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Label(entry.url.deletingPathExtension().lastPathComponent, systemImage: "book.closed")
                        Text(ProjectLineText.abbreviate(entry.url.deletingLastPathComponent().path, home: NSHomeDirectory()))
                            .font(.caption)
                            .foregroundStyle(SidebarCaption())
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu {
                    Button("Open") { open(entry) }
                    Button("Open in New Tab") { openTab(entry) }
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([entry.url]) }
                }
            }
        }
        .listStyle(.sidebar)
        .scrollContentBackground(.hidden)
        .accessibilityIdentifier("recents-navigator")
        .overlay {
            if entries.isEmpty {
                Text("Notebooks you open show here").foregroundStyle(SidebarCaption())
            }
        }
        .safeAreaInset(edge: .bottom) {
            if !entries.isEmpty {
                Button("Clear Recents") { recents.clear() }
                    .buttonStyle(.borderless)
                    .padding(8)
            }
        }
    }

    private func open(_ entry: Entry) {
        WorkspaceTabs.openOrFocus(
            entry.tabTarget(in: place),
            serverPath: entry.path,
            in: page,
            fallback: onOpenNotebook
        )
    }

    /// A new window on the notebook: this Mac's own server's in a window of
    /// its place, so it opens through the mount as this one's does (#883).
    private func openTab(_ entry: Entry) {
        WorkspaceTabs.openOrFocusTab(entry.tabTarget(in: place)) { openWindow(value: $0) }
    }
}
#endif
