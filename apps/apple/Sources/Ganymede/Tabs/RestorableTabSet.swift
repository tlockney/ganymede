import Foundation

/// Serializable snapshot of a workspace window's ordered tabs, active tab
/// index, and per-tab sidebar root stored in `@SceneStorage("window.tabs")`
/// across macOS relaunches (#905), with backward-compatible fallback to legacy
/// `@SceneStorage("window.target")` and `@SceneStorage("window.sidebar")`.
struct RestorableTabSet: Codable, Equatable {
    enum SavedTab: Codable, Equatable {
        case page(target: WindowTarget, sidebarRoot: String)
        case editor(request: EditorRequest, sidebarRoot: String)
        case terminal(target: TerminalTarget, sidebarRoot: String)
        /// The bundled API reference (#1160): the page and heading it showed,
        /// and the window's sidebar root, which it keeps while selected.
        case reference(page: String?, anchor: String?, sidebarRoot: String)
    }

    var tabs: [SavedTab]
    var selectedIndex: Int

    init(tabs: [SavedTab], selectedIndex: Int) {
        self.tabs = tabs
        self.selectedIndex = selectedIndex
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

    /// Decodes from `@SceneStorage` JSON one tab at a time (#1160): a tab of a
    /// kind this build doesn't know is dropped, and the rest — with the
    /// selection moved to a surviving tab — still restores. Returns `nil` on
    /// empty input, corrupt JSON, or no decodable tab.
    init?(saved: String) {
        guard !saved.isEmpty else { return nil }
        /// Decodes each element of `tabs` on its own, keeping the ones this
        /// build understands and `nil` for the ones it doesn't.
        struct Lenient: Decodable {
            struct Tab: Decodable {
                let value: SavedTab?
                init(from decoder: Decoder) throws {
                    value = try? SavedTab(from: decoder)
                }
            }
            var tabs: [Tab]
            var selectedIndex: Int?
        }
        guard let decoded = try? JSONDecoder().decode(Lenient.self, from: Data(saved.utf8)) else {
            return nil
        }
        let survivors = decoded.tabs.enumerated().compactMap { offset, tab in
            tab.value.map { (offset, $0) }
        }
        guard !survivors.isEmpty else { return nil }
        // The selected tab's position among the tabs kept; when it did not
        // decode, the first kept tab after it. Clamped to the last kept tab.
        let wanted = decoded.selectedIndex ?? 0
        let atOrBefore = survivors.prefix { $0.0 <= wanted }.count
        let index = survivors.contains { $0.0 == wanted } ? atOrBefore - 1 : atOrBefore
        self = RestorableTabSet(
            tabs: survivors.map(\.1),
            selectedIndex: min(index, survivors.count - 1)
        )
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
