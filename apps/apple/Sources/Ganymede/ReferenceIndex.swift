import Foundation

/// `reference-index.json`, built beside `reference.html` (#1160): every page of
/// the bundled offline reference, and the headings a sidebar can list.
///
/// The web build writes it from the same Markdown the page renders
/// (`scripts/reference-docs.ts`), so an entry's `anchor` is the `id` the page
/// gives its heading, and `?page=<id>#<anchor>` scrolls straight to it.
struct ReferenceIndex: Decodable, Equatable, Sendable {
    struct Entry: Decodable, Equatable, Identifiable, Sendable {
        /// The heading as the page renders it, without Markdown markup.
        let title: String
        /// The heading's `id`, and the `#fragment` that reaches it.
        let anchor: String
        /// 2 for a page's own sections, 3 for what sits under them.
        let level: Int

        var id: String { anchor }

        /// Whether this heading is one of the page's sections, not a
        /// subsection: a list indents the ones that are not.
        var isSubsection: Bool { level == 3 }
    }

    struct Page: Decodable, Equatable, Identifiable, Sendable {
        let id: String
        /// The name the reference's own page switcher shows.
        let label: String
        let title: String
        let packageName: String
        let packageVersion: String
        let entries: [Entry]
    }

    let pages: [Page]

    /// The name the web build emits into `web/`, beside `reference.html`.
    static let fileName = "reference-index.json"

    /// Reads the index directly under `root` (the app's bundled `web/`). Nil
    /// when there is no root, the build has no index, or it is unreadable or
    /// malformed: a caller shows the reference without its contents rather
    /// than guessing.
    static func load(from root: URL?) -> ReferenceIndex? {
        guard let root else { return nil }
        let file = root.appendingPathComponent(fileName, isDirectory: false)
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(ReferenceIndex.self, from: data)
    }

    /// The pages that hold `query`, each with only its matching entries; a page
    /// whose label matches keeps all of them. An empty query keeps every page.
    ///
    /// Matching ignores case and accents, and spaces and dots, so `host
    /// notebooks` finds `host.notebooks.run`.
    func filtered(_ query: String) -> [Page] {
        let needle = Self.normalized(query)
        guard !needle.isEmpty else { return pages }

        return pages.compactMap { page in
            if Self.matches(page.label, needle: needle) { return page }
            let entries = page.entries.filter { Self.matches($0.title, needle: needle) }
            guard !entries.isEmpty else { return nil }
            return Page(
                id: page.id,
                label: page.label,
                title: page.title,
                packageName: page.packageName,
                packageVersion: page.packageVersion,
                entries: entries
            )
        }
    }

    private static func matches(_ text: String, needle: String) -> Bool {
        normalized(text).contains(needle)
    }

    /// Folds case and accents, then drops whitespace and dots, so a query typed
    /// the way a name is spoken matches the way it is spelled.
    private static func normalized(_ text: String) -> String {
        text
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .filter { !$0.isWhitespace && $0 != "." }
    }
}
