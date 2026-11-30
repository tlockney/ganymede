import AppIntents
import DeviceBridge
import SwiftUI
import WidgetKit

// The notebook widget (#436, #494, a spike, off until Settings › Device turns
// it on): shows what a notebook published with `device.widget.update`, and
// optionally reruns an App Group copy headless in `ScriptRunner` when the
// widget opts in to background refresh.

@main
struct GanymedeWidgets: WidgetBundle {
    var body: some Widget {
        NotebookWidget()
    }
}

struct NotebookWidget: Widget {
    private static var families: [WidgetFamily] {
        #if os(iOS)
        [.systemSmall, .systemMedium, .accessoryRectangular, .accessoryInline]
        #else
        [.systemSmall, .systemMedium]
        #endif
    }

    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: AppGroup.widgetKind, intent: SelectPublishedWidget.self, provider: Provider()) { entry in
            NotebookWidgetView(state: entry.state)
        }
        .configurationDisplayName("Notebook")
        .description("Shows what a notebook published with device.widget.update.")
        .supportedFamilies(Self.families)
    }
}

extension WidgetRefreshInterval: AppEnum {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Refresh Interval"
    static let caseDisplayRepresentations: [WidgetRefreshInterval: DisplayRepresentation] = [
        .fifteenMinutes: "15 minutes",
        .thirtyMinutes: "30 minutes",
        .hourly: "1 hour",
        .threeHours: "3 hours",
        .sixHours: "6 hours",
    ]
}

/// One notebook and kind someone could pick.
struct PublishedEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Published Widget"
    static let defaultQuery = PublishedQuery()

    let id: String
    let notebook: String
    let kind: String

    init(_ widget: PublishedWidget) {
        id = WidgetState.id(notebook: widget.notebook, kind: widget.kind)
        notebook = widget.notebook
        kind = widget.kind
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(WidgetState.name(notebook)): \(kind)", subtitle: "\(notebook)")
    }
}

struct PublishedQuery: EntityQuery {
    func entities(for identifiers: [String]) async throws -> [PublishedEntity] {
        WidgetState.published(in: AppGroup.defaults()).map(PublishedEntity.init).filter { identifiers.contains($0.id) }
    }

    func suggestedEntities() async throws -> [PublishedEntity] {
        WidgetState.published(in: AppGroup.defaults()).map(PublishedEntity.init)
    }
}

struct SelectPublishedWidget: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Notebook"
    static let description = IntentDescription("Pick what a notebook published with device.widget.update.")

    @Parameter(title: "Widget")
    var widget: PublishedEntity?

    @Parameter(title: "Refresh in Background", default: false)
    var refreshInBackground: Bool

    @Parameter(title: "Refresh Every", default: .hourly)
    var refreshInterval: WidgetRefreshInterval
}

struct Entry: TimelineEntry {
    let date: Date
    let state: WidgetState
}

struct Provider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> Entry {
        Entry(date: .now, state: .unset)
    }

    /// Snapshots (gallery previews and quick updates) never run notebook code;
    /// they show the last published state immediately.
    func snapshot(for configuration: SelectPublishedWidget, in context: Context) async -> Entry {
        let defaults = AppGroup.defaults()
        let state = WidgetState.resolve(
            enabled: defaults?.bool(forKey: AppGroup.widgetsKey) ?? false,
            published: WidgetState.published(in: defaults),
            selection: configuration.widget?.id
        )
        return Entry(date: .now, state: state)
    }

    /// When background refresh is off (the default), the app reloads this kind
    /// whenever a notebook publishes and the timeline policy stays `.never`.
    /// When opted in with an App Group copy, runs the copy headless and asks
    /// WidgetKit to refresh after the chosen interval.
    func timeline(for configuration: SelectPublishedWidget, in context: Context) async -> Timeline<Entry> {
        let outcome = await WidgetRefresher.resolveTimeline(
            defaults: AppGroup.defaults(),
            selection: configuration.widget?.id,
            refreshInBackground: configuration.refreshInBackground,
            interval: configuration.refreshInterval,
            notebooks: WidgetNotebooks.shared()
        )
        let entry = Entry(date: .now, state: outcome.state)
        let policy: TimelineReloadPolicy = switch outcome.policy {
        case .never: .never
        case let .after(date): .after(date)
        }
        return Timeline(entries: [entry], policy: policy)
    }
}

struct NotebookWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let state: WidgetState

    private var presentation: WidgetState.Presentation {
        #if os(iOS)
        switch family {
        case .accessoryRectangular: .accessoryRectangular
        case .accessoryInline: .accessoryInline
        default: .standard
        }
        #else
        .standard
        #endif
    }

    var body: some View {
        Group {
            switch presentation {
            case .accessoryInline:
                Text(state.inlineSummary)
                    .lineLimit(1)
            case .accessoryRectangular:
                if case let .shown(widget) = state {
                    RectangularPublishedView(widget: widget)
                } else {
                    rectangularMessage(state.message(for: .accessoryRectangular) ?? "")
                }
            case .standard:
                if case let .shown(widget) = state {
                    PublishedView(widget: widget)
                } else {
                    message(state.message(for: .standard) ?? "")
                }
            }
        }
        .containerBackground(for: .widget) { Color.clear }
        .widgetURL(state.url)
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func rectangularMessage(_ text: String) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(3)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Compact lock-screen layout for `.accessoryRectangular`: bold title plus
/// the top 1–2 rows, no sparkline.
struct RectangularPublishedView: View {
    let widget: PublishedWidget

    var body: some View {
        let summary = WidgetState.rectangular(for: widget)
        VStack(alignment: .leading, spacing: 2) {
            Text(summary.title)
                .font(.headline)
                .widgetAccentable()
                .lineLimit(1)
            ForEach(Array(summary.rows.enumerated()), id: \.offset) { _, row in
                RowView(row: row, compact: true)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct PublishedView: View {
    let widget: PublishedWidget

    var body: some View {
        let content = widget.content
        VStack(alignment: .leading, spacing: 4) {
            Text(WidgetState.displayTitle(for: widget))
                .font(.headline)
                .foregroundStyle(tint)
                .lineLimit(1)
            ForEach(Array(content.rows.enumerated()), id: \.offset) { _, row in
                RowView(row: row)
            }
            Spacer(minLength: 0)
            if content.sparkline.count > 1 {
                Sparkline(values: content.sparkline)
                    .stroke(tint, style: StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                    .frame(maxHeight: 28)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private var tint: Color {
        switch widget.content.tint {
        case "red": .red
        case "orange": .orange
        case "yellow": .yellow
        case "green": .green
        case "mint": .mint
        case "teal": .teal
        case "cyan": .cyan
        case "blue": .blue
        case "indigo": .indigo
        case "purple": .purple
        case "pink": .pink
        case "brown": .brown
        case "gray": .gray
        default: .primary
        }
    }
}

struct RowView: View {
    let row: WidgetContent.Row
    var compact = false

    var body: some View {
        if let value = row.value {
            HStack(alignment: .firstTextBaseline) {
                if let label = row.label {
                    Text(label).foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text(WidgetState.formatValue(value, unit: row.unit))
                    .monospacedDigit()
            }
            .font(compact ? .caption2 : .caption)
            .lineLimit(1)
        } else {
            Text(row.text ?? "")
                .font(compact ? .caption2 : .caption)
                .lineLimit(compact ? 1 : 2)
        }
    }
}

/// The values as a line, lowest at the bottom.
struct Sparkline: Shape {
    let values: [Double]

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard values.count > 1, let low = values.min(), let high = values.max() else { return path }
        let span = high > low ? high - low : 1
        for (index, value) in values.enumerated() {
            let point = CGPoint(
                x: rect.minX + rect.width * CGFloat(index) / CGFloat(values.count - 1),
                y: rect.maxY - rect.height * CGFloat((value - low) / span)
            )
            if index == 0 { path.move(to: point) } else { path.addLine(to: point) }
        }
        return path
    }
}
