import Foundation

/// Restores a window's saved tab set from `@SceneStorage` JSON one tab at a
/// time (#1160). A tab of a kind this build doesn't know is dropped, and the
/// rest — with the selection moved to a surviving tab — still restore.
///
/// Shared by the Mac's `RestorableTabSet` and the iPad's
/// `IPadRestorableTabSet`, whose saved tabs differ but whose restore rules
/// are the same.
enum LenientTabRestoration {
    struct Restored<Tab> {
        var tabs: [Tab]
        var selectedIndex: Int
    }

    /// Decodes each element of `tabs` on its own, keeping the ones this
    /// build understands and `nil` for the ones it doesn't. Returns `nil` on
    /// empty input, corrupt JSON, or no decodable tab.
    static func decode<Tab: Decodable>(_ saved: String) -> Restored<Tab>? {
        guard !saved.isEmpty else { return nil }
        guard let decoded = try? JSONDecoder().decode(Envelope<Tab>.self, from: Data(saved.utf8)) else {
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
        return Restored(
            tabs: survivors.map(\.1),
            selectedIndex: min(index, survivors.count - 1)
        )
    }

    private struct Envelope<Tab: Decodable>: Decodable {
        struct Item: Decodable {
            let value: Tab?
            init(from decoder: Decoder) throws {
                value = try? Tab(from: decoder)
            }
        }
        var tabs: [Item]
        var selectedIndex: Int?
    }
}
