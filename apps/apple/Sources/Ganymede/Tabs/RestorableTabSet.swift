import Foundation

/// Serializable snapshot of a workspace window's ordered tabs, active tab
/// index, and per-tab sidebar root stored in `@SceneStorage("window.tabs")`
/// across macOS relaunches (#905), with backward-compatible fallback to legacy
/// `@SceneStorage("window.target")` and `@SceneStorage("window.sidebar")`.
struct RestorableTabSet: Codable, Equatable {
    enum SavedTab: Codable, Equatable {
        case page(target: WindowTarget, sidebarRoot: String, file: SavedFile? = nil)
        case editor(request: EditorRequest, sidebarRoot: String)
        case terminal(target: TerminalTarget, sidebarRoot: String)
        /// The bundled API reference (#1160): the page and heading it showed,
        /// and the window's sidebar root, which it keeps while selected.
        case reference(page: String?, anchor: String?, sidebarRoot: String)
    }

    /// The file on this Mac a page tab shows (#1224), so the tab follows it
    /// when it is moved. Absent in sets saved by earlier builds, which in
    /// turn ignore it.
    struct SavedFile: Codable, Equatable {
        /// Its absolute path.
        var path: String
        /// A bookmark without security scope (the app isn't sandboxed);
        /// nil when the file couldn't be read.
        var bookmark: Data?
        /// A move the page hasn't applied yet: the notebook's old path on
        /// the server the tab opens on (`PageTabState.movedFrom`).
        var movedFrom: String? = nil
        /// When that move was found. Absent too in sets saved before it was
        /// kept.
        var movedAt: Date? = nil

        /// The file `target` shows in a page made for `pagePlace`: a
        /// notebook or data file on this Mac, else nil. Reads the disk.
        static func of(_ target: WindowTarget, pagePlace: WorkspacePagePlace) -> SavedFile? {
            let url: URL
            switch target {
            case .file(let file):
                url = file.standardizedFileURL
            case .machineFile(let id, let path):
                guard case .thisMac(let verified) = pagePlace.place,
                      verified.caseInsensitiveCompare(id) == .orderedSame,
                      let root = pagePlace.root
                else { return nil }
                url = URL(fileURLWithPath: root, isDirectory: true)
                    .appendingPathComponent(String(path.drop { $0 == "/" }), isDirectory: false)
                    .standardizedFileURL
            case .folder, .console, .machineFolder:
                return nil
            }
            return SavedFile(path: url.path, bookmark: try? url.bookmarkData())
        }

        /// Whether this is the file `target` shows, by their paths alone.
        func names(_ target: WindowTarget) -> Bool {
            switch target {
            case .file(let url): path == url.standardizedFileURL.path
            case .machineFile(_, let machinePath): path.hasSuffix(machinePath)
            case .folder, .console, .machineFolder: false
            }
        }
    }

    var tabs: [SavedTab]
    var selectedIndex: Int

    init(tabs: [SavedTab], selectedIndex: Int) {
        self.tabs = tabs
        self.selectedIndex = selectedIndex
    }

    /// Whether any tab is a machine's, so restoring it asks whether that
    /// machine is this Mac's own.
    var hasMachineTab: Bool {
        tabs.contains { tab in
            switch tab {
            case .page(let target, _, _): target.place.isMachine
            case .editor(let request, _): request.machine != nil
            case .terminal(.server, _): true
            case .terminal: false
            case .reference(_, _, let sidebarRoot):
                FolderEntry.location(storageKey: sidebarRoot).flatMap(FolderEntry.machineLocation) != nil
            }
        }
    }

    /// Safe active index clamped to `0..<tabs.count`, or `0` when empty.
    var clampedSelectedIndex: Int {
        guard !tabs.isEmpty else { return 0 }
        return max(0, min(selectedIndex, tabs.count - 1))
    }

    /// Encodes as UTF-8 JSON for `@SceneStorage`, or `""` when empty.
    func encoded() -> String {
        guard !tabs.isEmpty, let data = try? JSONEncoder().encode(self) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Decodes from `@SceneStorage` JSON one tab at a time (#1160), through
    /// `LenientTabRestoration`: a tab of a kind a future build adds and this
    /// one doesn't know is dropped, and the rest still restores. That covers
    /// a downgrade to this build; v0.19.0 and earlier still decode the set
    /// strictly, so they lose all of it then.
    init?(saved: String) {
        guard let restored: LenientTabRestoration.Restored<SavedTab> =
                LenientTabRestoration.decode(saved) else { return nil }
        self.init(tabs: restored.tabs, selectedIndex: restored.selectedIndex)
    }

    /// Resolves a window's restorable tab set from `@SceneStorage("window.tabs")`,
    /// falling back cleanly to legacy `@SceneStorage("window.target")` +
    /// `@SceneStorage("window.sidebar")` when no multi-tab snapshot exists.
    static func resolve(
        savedTabs: String,
        legacyTarget: String,
        legacySidebar: String
    ) -> RestorableTabSet? {
        if let multi = RestorableTabSet(saved: savedTabs) {
            return multi
        }
        guard let legacy = WindowTarget(saved: legacyTarget) else { return nil }
        return RestorableTabSet(
            tabs: [.page(target: legacy, sidebarRoot: legacySidebar)],
            selectedIndex: 0
        )
    }
}
