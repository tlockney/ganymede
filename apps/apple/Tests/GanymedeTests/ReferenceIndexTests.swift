import XCTest

/// The bundled reference's `reference-index.json` and the sidebar's filter over
/// it (#1160).
final class ReferenceIndexTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ganymede-reference-index-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private let fixture = """
        {
          "pages": [
            {
              "id": "device",
              "label": "device",
              "title": "device reference",
              "packageName": "@tlockney/ganymede-device",
              "packageVersion": "0.0.0",
              "entries": [
                { "title": "device", "anchor": "device", "level": 2 },
                { "title": "device.info(options?)", "anchor": "device-info-options", "level": 3 },
                { "title": "host.notebooks.run", "anchor": "hostnotebooksrun", "level": 3 },
                { "title": "Café display", "anchor": "cafe-display", "level": 3 }
              ]
            },
            {
              "id": "widgets",
              "label": "Widgets & comms",
              "title": "Widgets and comms reference",
              "packageName": "@tlockney/cdp-kernel",
              "packageVersion": "0.18.0",
              "entries": [
                { "title": "Comm", "anchor": "comm", "level": 2 },
                { "title": "Comm.open(options?)", "anchor": "comm-open-options", "level": 3 }
              ]
            },
            {
              "id": "jupyter",
              "label": "jupyter",
              "title": "jupyter reference",
              "packageName": "@tlockney/cdp-kernel",
              "packageVersion": "0.18.0",
              "entries": [
                { "title": "displays", "anchor": "displays", "level": 2 }
              ]
            }
          ]
        }
        """

    private func writeFixture(_ json: String) throws {
        try Data(json.utf8).write(to: root.appendingPathComponent(ReferenceIndex.fileName))
    }

    // MARK: - Decoding

    func testDecodesTheFixture() throws {
        try writeFixture(fixture)
        let index = try XCTUnwrap(ReferenceIndex.load(from: root))

        XCTAssertEqual(index.pages.map(\.id), ["device", "widgets", "jupyter"])
        let device = index.pages[0]
        XCTAssertEqual(device.label, "device")
        XCTAssertEqual(device.title, "device reference")
        XCTAssertEqual(device.packageName, "@tlockney/ganymede-device")
        XCTAssertEqual(device.packageVersion, "0.0.0")
        XCTAssertEqual(device.entries.map(\.title), [
            "device", "device.info(options?)", "host.notebooks.run", "Café display",
        ])
        XCTAssertEqual(device.entries.map(\.anchor), [
            "device", "device-info-options", "hostnotebooksrun", "cafe-display",
        ])
        XCTAssertEqual(device.entries.map(\.level), [2, 3, 3, 3])
        XCTAssertEqual(device.entries.map(\.isSubsection), [false, true, true, true])
        XCTAssertEqual(device.entries.first?.id, "device")
    }

    func testLoadsNothingWithoutARoot() {
        XCTAssertNil(ReferenceIndex.load(from: nil))
    }

    func testLoadsNothingWhenTheFileIsMissing() {
        XCTAssertNil(ReferenceIndex.load(from: root))
    }

    func testLoadsNothingFromMalformedJSON() throws {
        try writeFixture("{ \"pages\": [ { \"id\": ")
        XCTAssertNil(ReferenceIndex.load(from: root))
    }

    // MARK: - Filtering

    func testEmptyOrWhitespaceQueryKeepsEveryPage() throws {
        try writeFixture(fixture)
        let index = try XCTUnwrap(ReferenceIndex.load(from: root))

        for query in ["", "   ", "\n\t "] {
            XCTAssertEqual(index.filtered(query), index.pages, "query \(query.debugDescription)")
        }
    }

    func testQueryMatchesEntryTitlesCaseInsensitively() throws {
        try writeFixture(fixture)
        let index = try XCTUnwrap(ReferenceIndex.load(from: root))

        XCTAssertEqual(index.filtered("DISPLAY").map(\.id), ["device", "jupyter"])
        XCTAssertEqual(index.filtered("DISPLAY").first?.entries.map(\.anchor), ["cafe-display"])
        XCTAssertEqual(index.filtered("info").map(\.id), ["device"])
        XCTAssertEqual(index.filtered("info").first?.entries.map(\.title), ["device.info(options?)"])
    }

    func testQueryIgnoresAccents() throws {
        try writeFixture(fixture)
        let index = try XCTUnwrap(ReferenceIndex.load(from: root))

        XCTAssertEqual(index.filtered("cafe").first?.entries.map(\.title), ["Café display"])
        XCTAssertEqual(index.filtered("café").first?.entries.map(\.title), ["Café display"])
    }

    func testQueryIgnoresSpacesAndDots() throws {
        try writeFixture(fixture)
        let index = try XCTUnwrap(ReferenceIndex.load(from: root))

        XCTAssertEqual(index.filtered("host notebooks").first?.entries.map(\.title), ["host.notebooks.run"])
        XCTAssertEqual(index.filtered("host.notebooks.run").first?.entries.map(\.title), ["host.notebooks.run"])
    }

    func testPageLabelMatchKeepsAllItsEntries() throws {
        try writeFixture(fixture)
        let index = try XCTUnwrap(ReferenceIndex.load(from: root))

        let comms = index.filtered("comms")
        XCTAssertEqual(comms.map(\.id), ["widgets"])
        XCTAssertEqual(comms.first?.entries.map(\.anchor), ["comm", "comm-open-options"])
    }

    func testMatchingPageKeepsOnlyItsMatchingEntries() throws {
        try writeFixture(fixture)
        let index = try XCTUnwrap(ReferenceIndex.load(from: root))

        let open = index.filtered("open")
        XCTAssertEqual(open.map(\.id), ["widgets"])
        XCTAssertEqual(open.first?.entries.map(\.anchor), ["comm-open-options"])
    }

    func testPagesWithNoMatchDropOut() throws {
        try writeFixture(fixture)
        let index = try XCTUnwrap(ReferenceIndex.load(from: root))

        XCTAssertTrue(index.filtered("nothing here").isEmpty)
        XCTAssertTrue(index.filtered("zzz").isEmpty)
    }
}
