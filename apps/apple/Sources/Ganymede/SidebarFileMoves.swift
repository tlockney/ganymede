#if os(macOS)
import Foundation

/// What a rename or trash in a Mac window's sidebar means for the page tabs
/// of its place, in every window and selected or not (#1226). With no such
/// page, nothing is told.
@MainActor
struct SidebarFileMoves {
    /// The sidebar's place: server paths mean nothing in another.
    let place: Place
    /// The sidebar's window first.
    let controllers: [WorkspaceTabController]

    static func everyWindow(first: WorkspaceTabController) -> [WorkspaceTabController] {
        [first] + WorkspaceTabs.allControllers.map(\.controller).filter { $0 !== first }
    }

    enum Rename {
        /// A page shows the notebook: its own `rename` saves its edits first
        /// and keeps its kernel.
        case throughPage(PageModel)
        /// A page would save its unsaved edits back to the old path.
        case blocked
        /// The sidebar renames the file, then calls `moved`.
        case direct
    }

    func renaming(_ entry: FolderEntry) -> Rename {
        if entry.isNotebook,
           let shower = tabs.first(where: { $0.tab.page.state.path == entry.serverPath }) {
            return .throughPage(shower.tab.page)
        }
        return openState(of: entry.serverPath).dirty ? .blocked : .direct
    }

    /// Whether a page shows `path` or something in it, whether one of those
    /// has unsaved edits, and whether all of them are in other windows.
    func openState(of path: String) -> (holdsOpen: Bool, dirty: Bool, otherWindow: Bool) {
        let holders = tabs.filter { FolderEntry.path(shownPath($0.tab), isAt: path) }
        return (
            !holders.isEmpty,
            holders.contains { $0.tab.page.state.dirty },
            !holders.isEmpty && !holders.contains { $0.controller === controllers.first }
        )
    }

    /// Tells each page of a rename and opens the new path in those that show
    /// the moved file, as `IPadTabStore.handleFileMoved` does. A tab whose
    /// web view isn't made yet loads the new path instead.
    func moved(from: String, to: String) {
        for (_, tab) in tabs {
            let moved = FolderEntry.path(shownPath(tab), movedFrom: from, to: to)
            let hydrated = tab.page.webView != nil
            // Before the `open`, which would find nothing kept for the new path.
            if hydrated { tab.page.fileMoved(from: from, to: to, in: place) }
            guard let moved else { continue }
            if let target = WindowTarget.file(serverPath: moved, in: place) {
                tab.target = target
                if !hydrated { tab.loaded = target }
            }
            if hydrated { tab.page.run("open", arg: moved) }
        }
    }

    /// Tells each page of a trash, and closes the file in those that show it.
    /// A tab whose web view isn't made yet is closed, unless it is its
    /// window's last.
    func trashed(_ path: String) {
        for (controller, tab) in tabs {
            let holds = FolderEntry.path(shownPath(tab), isAt: path)
            if tab.page.webView != nil {
                tab.page.fileMoved(from: path, to: nil, in: place)
                if holds { tab.page.run("close") }
            } else if holds, !controller.removeSession(tab.id) {
                tab.page.run("close")
            }
        }
    }

    /// Each window's selected tab comes before its others.
    private var tabs: [(controller: WorkspaceTabController, tab: PageTabState)] {
        controllers.flatMap { controller -> [(controller: WorkspaceTabController, tab: PageTabState)] in
            let selected = controller.activePage
            let others = controller.sessions.compactMap(\.pageTab).filter { $0 !== selected }
            return ([selected].compactMap { $0 } + others)
                .filter { ($0.loadedPlace ?? $0.effectiveTarget.place) == place }
                .map { (controller: controller, tab: $0) }
        }
    }

    /// The server path the tab's page shows, or will once it has loaded.
    private func shownPath(_ tab: PageTabState) -> String? {
        if let path = tab.page.state.path { return path }
        guard !tab.page.ready else { return nil }
        switch tab.effectiveTarget {
        case .file(let url): return FolderEntry.serverPath(url)
        case .machineFile(_, let path): return path
        default: return nil
        }
    }
}
#endif
