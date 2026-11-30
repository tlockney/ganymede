import DeviceBridge
import Foundation

// What a notebook widget shows (#436, #494), apart from WidgetKit so the unit
// tests can check it: a run publishes content per notebook and kind with
// `device.widget.update`, the app keeps it in the App Group's defaults,
// and the widget shows the one it was configured with across home screen,
// desktop, and lock screen accessory families.

enum WidgetState: Equatable {
    /// Widget layout family, decoupled from WidgetKit so macOS unit tests
    /// can exercise iOS lock screen accessory layouts too (#494).
    enum Presentation: Equatable, Sendable {
        case standard
        case accessoryRectangular
        case accessoryInline
    }

    /// Compact title + top rows shown in `.accessoryRectangular`.
    struct RectangularSummary: Equatable, Sendable {
        let title: String
        let rows: [WidgetContent.Row]
    }

    /// Settings › Device › Notebook Widgets is off.
    case off
    /// The widget hasn't been given a notebook and kind yet.
    case unset
    /// The configured notebook and kind aren't published (any more).
    case missing(notebook: String, kind: String)
    case shown(PublishedWidget)

    /// Opens Settings › Device in Ganymede so the person can turn Notebook
    /// Widgets on (#494).
    static let deviceSettingsURL = URL(string: "ganymede://settings?tab=device")!

    /// Maximum rows shown in `.accessoryRectangular` so the lock screen
    /// slot stays legible without clipping.
    static let accessoryRectangularMaxRows = 2

    /// One published widget's identity, for the widget's configuration.
    static func id(notebook: String, kind: String) -> String {
        "\(kind)\n\(notebook)"
    }

    /// The notebook and kind an `id` names. A kind has no newline.
    static func parse(_ id: String) -> (notebook: String, kind: String)? {
        guard let split = id.firstIndex(of: "\n") else { return nil }
        return (String(id[id.index(after: split)...]), String(id[..<split]))
    }

    static func resolve(enabled: Bool, published: [PublishedWidget], selection: String?) -> WidgetState {
        guard enabled else { return .off }
        guard let selection, let (notebook, kind) = parse(selection) else { return .unset }
        if let widget = published.first(where: { $0.notebook == notebook && $0.kind == kind }) {
            return .shown(widget)
        }
        return .missing(notebook: notebook, kind: kind)
    }

    /// What the App Group holds, newest first, from any thread.
    static func published(in defaults: UserDefaults?) -> [PublishedWidget] {
        guard let defaults else { return [] }
        return UserDefaultsWidgetStore.read(defaults).sorted { $0.updated > $1.updated }
    }

    /// The link a tap on a widget follows (#494): `ganymede://open?path=`
    /// the notebook, through the app's usual link handling and its
    /// checks. Always `open`, never `run`: a tap on a widget shouldn't run
    /// code. Nil unless the path is absolute.
    static func openURL(notebook: String) -> URL? {
        // Absolute only: Run Script on Device publishes under pseudo-paths
        // such as "shortcuts/foo.ipynb", which no link can open.
        guard notebook.hasPrefix("/") else { return nil }
        // Everything but unreserved characters is escaped, so `&`, `=`,
        // `+`, `#` and spaces in a path can't change what the link means.
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~/")
        guard let path = notebook.addingPercentEncoding(withAllowedCharacters: allowed) else { return nil }
        return URL(string: "ganymede://open?path=\(path)")
    }

    /// What a tap on the widget opens: the notebook it shows, the notebook
    /// that hasn't published what it was set to show (so it can be rerun),
    /// or Settings › Device when Notebook Widgets are off (#494).
    var url: URL? {
        switch self {
        case let .shown(widget): return Self.openURL(notebook: widget.notebook)
        case let .missing(notebook, _): return Self.openURL(notebook: notebook)
        case .off: return Self.deviceSettingsURL
        case .unset: return nil
        }
    }

    /// The notebook's file name, without `.ipynb`.
    static func name(_ notebook: String) -> String {
        let file = URL(fileURLWithPath: notebook).lastPathComponent
        return file.hasSuffix(".ipynb") ? String(file.dropLast(6)) : file
    }

    /// Display title for a published widget: its trimmed non-empty content
    /// title, falling back to the notebook's name.
    static func displayTitle(for widget: PublishedWidget) -> String {
        if let title = widget.content.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty {
            return title
        }
        return name(widget.notebook)
    }

    /// Formats a numeric row value with up to 2 fraction digits and an
    /// optional unit.
    static func formatValue(_ value: Double, unit: String?) -> String {
        let number = value.formatted(.number.precision(.fractionLength(0...2)))
        if let unit = unit?.trimmingCharacters(in: .whitespacesAndNewlines), !unit.isEmpty {
            return "\(number) \(unit)"
        }
        return number
    }

    /// Concise title and top 1–2 rows for `.accessoryRectangular`.
    static func rectangular(for widget: PublishedWidget) -> RectangularSummary {
        RectangularSummary(
            title: displayTitle(for: widget),
            rows: Array(widget.content.rows.prefix(accessoryRectangularMaxRows))
        )
    }

    /// Single-line `title: value` summary for `.accessoryInline`.
    static func inlineText(for widget: PublishedWidget) -> String {
        let title = displayTitle(for: widget)
        for row in widget.content.rows {
            if let value = row.value {
                let formatted = formatValue(value, unit: row.unit)
                let label = row.label?.trimmingCharacters(in: .whitespacesAndNewlines)
                if let label, !label.isEmpty, label.caseInsensitiveCompare(title) != .orderedSame {
                    return "\(title): \(label) \(formatted)"
                }
                return "\(title): \(formatted)"
            }
            if let text = row.text?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return "\(title): \(text)"
            }
        }
        return title
    }

    /// Status message for non-`.shown` states in each widget family.
    /// Returns nil for `.shown` in `.standard` / `.accessoryRectangular`
    /// (which render structured views).
    func message(for presentation: Presentation) -> String? {
        switch (self, presentation) {
        case (.off, .standard):
            return "Turn on Notebook Widgets in Ganymede's Settings › Device."
        case (.off, .accessoryRectangular):
            return "Turn on Notebook Widgets in Settings › Device."
        case (.off, .accessoryInline):
            return "Ganymede: Widgets off"
        case (.unset, .standard):
            return "Edit this widget to pick what a notebook published."
        case (.unset, .accessoryRectangular):
            return "Edit widget to pick a notebook."
        case (.unset, .accessoryInline):
            return "Ganymede: Pick a widget"
        case let (.missing(notebook, kind), .standard):
            return "\(Self.name(notebook)) hasn't published “\(kind)”."
        case let (.missing(notebook, kind), .accessoryRectangular):
            return "\(Self.name(notebook)): no “\(kind)” yet."
        case let (.missing(notebook, kind), .accessoryInline):
            return "\(Self.name(notebook)): no \(kind)"
        case let (.shown(widget), .accessoryInline):
            return Self.inlineText(for: widget)
        case (.shown, .standard), (.shown, .accessoryRectangular):
            return nil
        }
    }

    /// Single-line summary for `.accessoryInline` across every widget state.
    var inlineSummary: String {
        message(for: .accessoryInline) ?? ""
    }
}
