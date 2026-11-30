import DeviceBridge
import XCTest

final class WidgetStateTests: XCTestCase {
    /// What `UserDefaultsWidgetStore` writes, as the widget reads it.
    private func published(_ json: String) throws -> [PublishedWidget] {
        try JSONDecoder().decode([PublishedWidget].self, from: Data(json.utf8))
    }

    private let two = """
    [{"notebook": "/n/Weather.ipynb", "kind": "today", "updated": 10,
      "content": {"title": "Today", "rows": [{"label": "High", "value": 21, "unit": "°C"}], "sparkline": [1, 2]}},
     {"notebook": "/n/Weather.ipynb", "kind": "week", "updated": 20,
      "content": {"rows": [], "sparkline": []}}]
    """

    func testAnIDNamesItsNotebookAndKind() throws {
        let id = WidgetState.id(notebook: "/n/a\nb.ipynb", kind: "today")
        let parsed = try XCTUnwrap(WidgetState.parse(id))
        XCTAssertEqual(parsed.notebook, "/n/a\nb.ipynb")
        XCTAssertEqual(parsed.kind, "today")
        XCTAssertNil(WidgetState.parse("no newline"))
    }

    func testATapOpensTheNotebook() throws {
        let path = "/Users/me/My Notebooks/Wéather & Wind+1 #2.ipynb"
        let widgets = try published(two.replacingOccurrences(of: "/n/Weather.ipynb", with: path))
        let id = WidgetState.id(notebook: path, kind: "today")
        let url = try XCTUnwrap(WidgetState.resolve(enabled: true, published: widgets, selection: id).url)
        XCTAssertEqual(url.scheme, "ganymede")
        XCTAssertEqual(try AppURL(url).command, .open(path: path))
    }

    func testATapNeverRuns() throws {
        let url = try XCTUnwrap(WidgetState.openURL(notebook: "/n/a.ipynb"))
        XCTAssertEqual(url.host, "open")
        if case .run = try AppURL(url).command { XCTFail("a widget tap must not run") }
    }

    func testNoTapWithoutANotebook() throws {
        let widgets = try published(two)
        XCTAssertNil(WidgetState.resolve(enabled: true, published: widgets, selection: nil).url)
        XCTAssertNil(WidgetState.openURL(notebook: "  "))
    }

    func testOffLinksToDeviceSettings() throws {
        let widgets = try published(two)
        let id = WidgetState.id(notebook: "/n/Weather.ipynb", kind: "today")
        let off = WidgetState.resolve(enabled: false, published: widgets, selection: id)
        XCTAssertEqual(off, .off)
        let url = try XCTUnwrap(off.url)
        XCTAssertEqual(url, WidgetState.deviceSettingsURL)
        XCTAssertEqual(url.absoluteString, "ganymede://settings?tab=device")
        let parsed = try AppURL(url)
        XCTAssertEqual(parsed.command, .settings(tab: .device))
        XCTAssertFalse(parsed.runsCode)
    }

    func testAMissingWidgetOpensItsNotebook() throws {
        let missing = WidgetState.resolve(enabled: true, published: [], selection: WidgetState.id(notebook: "/n/x.ipynb", kind: "k"))
        XCTAssertEqual(try AppURL(try XCTUnwrap(missing.url)).command, .open(path: "/n/x.ipynb"))
    }

    func testOnlyAnAbsolutePathHasALink() {
        XCTAssertNil(WidgetState.openURL(notebook: "shortcuts/a.ipynb"))
        XCTAssertNil(WidgetState.openURL(notebook: "~/a.ipynb"))
    }

    func testOffShowsNothing() throws {
        let widgets = try published(two)
        let id = WidgetState.id(notebook: "/n/Weather.ipynb", kind: "today")
        XCTAssertEqual(WidgetState.resolve(enabled: false, published: widgets, selection: id), .off)
    }

    func testShowsTheConfiguredWidget() throws {
        let widgets = try published(two)
        let id = WidgetState.id(notebook: "/n/Weather.ipynb", kind: "today")
        guard case let .shown(widget) = WidgetState.resolve(enabled: true, published: widgets, selection: id) else {
            return XCTFail("not shown")
        }
        XCTAssertEqual(widget.content.title, "Today")
        XCTAssertEqual(widget.content.rows.first?.value, 21)
    }

    func testUnsetAndMissing() throws {
        let widgets = try published(two)
        XCTAssertEqual(WidgetState.resolve(enabled: true, published: widgets, selection: nil), .unset)
        let gone = WidgetState.id(notebook: "/n/Weather.ipynb", kind: "month")
        XCTAssertEqual(
            WidgetState.resolve(enabled: true, published: widgets, selection: gone),
            .missing(notebook: "/n/Weather.ipynb", kind: "month")
        )
    }

    func testPublishedIsNewestFirst() throws {
        let suite = "WidgetStateTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(Data(two.utf8), forKey: "ganymede.device.widgets")
        XCTAssertEqual(WidgetState.published(in: defaults).map(\.kind), ["week", "today"])
        XCTAssertEqual(WidgetState.published(in: nil), [])
    }

    func testName() {
        XCTAssertEqual(WidgetState.name("/n/Weather.ipynb"), "Weather")
        XCTAssertEqual(WidgetState.name("/n/notes.txt"), "notes.txt")
    }

    func testDisplayTitleAndValueFormatting() throws {
        let widgets = try published("""
        [{"notebook": "/n/Weather.ipynb", "kind": "a", "updated": 1, "content": {"title": "  Today  ", "rows": [], "sparkline": []}},
         {"notebook": "/n/Weather.ipynb", "kind": "b", "updated": 2, "content": {"title": "   ", "rows": [], "sparkline": []}},
         {"notebook": "/n/Weather.ipynb", "kind": "c", "updated": 3, "content": {"rows": [], "sparkline": []}}]
        """)
        XCTAssertEqual(WidgetState.displayTitle(for: widgets[0]), "Today")
        XCTAssertEqual(WidgetState.displayTitle(for: widgets[1]), "Weather")
        XCTAssertEqual(WidgetState.displayTitle(for: widgets[2]), "Weather")
        XCTAssertEqual(WidgetState.formatValue(21, unit: "°C"), "21 °C")
        XCTAssertEqual(WidgetState.formatValue(21, unit: "  °C  "), "21 °C")
        XCTAssertEqual(WidgetState.formatValue(21, unit: "   "), "21")
        XCTAssertEqual(WidgetState.formatValue(21, unit: ""), "21")
        XCTAssertEqual(WidgetState.formatValue(21, unit: nil), "21")
    }

    func testAccessoryRectangularTruncatesToTwoRows() throws {
        let widgets = try published("""
        [{"notebook": "/n/Metrics.ipynb", "kind": "summary", "updated": 1,
          "content": {"title": "Metrics",
                      "rows": [
                        {"label": "CPU", "value": 12, "unit": "%"},
                        {"label": "Mem", "value": 4.5, "unit": "GB"},
                        {"label": "Disk", "value": 80, "unit": "%"}
                      ],
                      "sparkline": [1, 2, 3]}}]
        """)
        let summary = WidgetState.rectangular(for: widgets[0])
        XCTAssertEqual(summary.title, "Metrics")
        XCTAssertEqual(summary.rows.count, 2)
        XCTAssertEqual(summary.rows.map(\.label), ["CPU", "Mem"])

        let empty = try published("""
        [{"notebook": "/n/Empty.ipynb", "kind": "k", "updated": 1, "content": {"rows": [], "sparkline": []}}]
        """)
        XCTAssertEqual(WidgetState.rectangular(for: empty[0]).title, "Empty")
        XCTAssertTrue(WidgetState.rectangular(for: empty[0]).rows.isEmpty)
    }

    func testAccessoryInlineSummaries() throws {
        let numericWithLabel = try published("""
        [{"notebook": "/n/Weather.ipynb", "kind": "today", "updated": 1,
          "content": {"title": "Today", "rows": [{"label": "High", "value": 21, "unit": "°C"}], "sparkline": []}}]
        """)[0]
        XCTAssertEqual(WidgetState.inlineText(for: numericWithLabel), "Today: High 21 °C")

        let sameLabelAsTitle = try published("""
        [{"notebook": "/n/Weather.ipynb", "kind": "today", "updated": 1,
          "content": {"title": "High", "rows": [{"label": "high", "value": 21, "unit": "°C"}], "sparkline": []}}]
        """)[0]
        XCTAssertEqual(WidgetState.inlineText(for: sameLabelAsTitle), "High: 21 °C")

        let numericNoLabel = try published("""
        [{"notebook": "/n/Weather.ipynb", "kind": "today", "updated": 1,
          "content": {"title": "Steps", "rows": [{"value": 420}], "sparkline": []}}]
        """)[0]
        XCTAssertEqual(WidgetState.inlineText(for: numericNoLabel), "Steps: 420")

        let textRowAfterBlank = try published("""
        [{"notebook": "/n/Notes.ipynb", "kind": "note", "updated": 1,
          "content": {"title": "Status", "rows": [{"text": "   "}, {"text": "All clear"}], "sparkline": []}}]
        """)[0]
        XCTAssertEqual(WidgetState.inlineText(for: textRowAfterBlank), "Status: All clear")

        let titleOnly = try published("""
        [{"notebook": "/n/Weather.ipynb", "kind": "week", "updated": 1,
          "content": {"rows": [], "sparkline": []}}]
        """)[0]
        XCTAssertEqual(WidgetState.inlineText(for: titleOnly), "Weather")
    }

    func testMessagesForEveryPresentationFamily() throws {
        let widgets = try published(two)
        let shown = WidgetState.shown(widgets[0])
        let missing = WidgetState.missing(notebook: "/n/Weather.ipynb", kind: "month")

        XCTAssertEqual(WidgetState.off.message(for: .standard), "Turn on Notebook Widgets in Ganymede's Settings › Device.")
        XCTAssertEqual(WidgetState.off.message(for: .accessoryRectangular), "Turn on Notebook Widgets in Settings › Device.")
        XCTAssertEqual(WidgetState.off.message(for: .accessoryInline), "Ganymede: Widgets off")
        XCTAssertEqual(WidgetState.off.inlineSummary, "Ganymede: Widgets off")

        XCTAssertEqual(WidgetState.unset.message(for: .standard), "Edit this widget to pick what a notebook published.")
        XCTAssertEqual(WidgetState.unset.message(for: .accessoryRectangular), "Edit widget to pick a notebook.")
        XCTAssertEqual(WidgetState.unset.inlineSummary, "Ganymede: Pick a widget")

        XCTAssertEqual(missing.message(for: .standard), "Weather hasn't published “month”.")
        XCTAssertEqual(missing.message(for: .accessoryRectangular), "Weather: no “month” yet.")
        XCTAssertEqual(missing.inlineSummary, "Weather: no month")

        XCTAssertNil(shown.message(for: .standard))
        XCTAssertNil(shown.message(for: .accessoryRectangular))
        XCTAssertEqual(shown.inlineSummary, "Today: High 21 °C")
    }
}
