import XCTest

/// The app's own commands in the page's palette (#1166): the View menu's
/// sidebar and inspector toggles, as the page lists and asks the app to run
/// them.
final class AppCommandsTests: XCTestCase {
    func testShownCommandsSayHide() {
        let items = AppCommandList.items(
            sidebarShown: true,
            sidebarAvailable: true,
            inspectorShown: true,
            inspectorAvailable: true
        )
        XCTAssertEqual(items.map(\.id), ["toggle-sidebar", "toggle-inspector"])
        XCTAssertEqual(items[0].label, "Hide Sidebar")
        XCTAssertEqual(items[0].group, "View")
        XCTAssertEqual(items[0].keys, "⌃⌘S")
        XCTAssertTrue(items[0].enabled)
        XCTAssertEqual(items[1].label, "Hide Inspector")
        XCTAssertEqual(items[1].group, "View")
        XCTAssertEqual(items[1].keys, "⌥⌘0")
        XCTAssertTrue(items[1].enabled)
    }

    func testHiddenCommandsSayShow() {
        let items = AppCommandList.items(
            sidebarShown: false,
            sidebarAvailable: true,
            inspectorShown: false,
            inspectorAvailable: true
        )
        XCTAssertEqual(items[0].label, "Show Sidebar")
        XCTAssertEqual(items[1].label, "Show Inspector")
    }

    func testTheInspectorIsDisabledWithoutANotebook() {
        let noNotebook = AppCommandList.items(
            sidebarShown: true,
            sidebarAvailable: true,
            inspectorShown: false,
            inspectorAvailable: false
        )
        XCTAssertTrue(noNotebook[0].enabled, "the sidebar is always there")
        XCTAssertFalse(noNotebook[1].enabled, "a console or data file has no inspector")
    }

    func testACompactIPadHasNoSidebarItem() {
        // Its split view has no sidebar column: the page's own list shows
        // instead, so the app has no sidebar to show or hide (#1166).
        let items = AppCommandList.items(
            sidebarShown: false,
            sidebarAvailable: false,
            inspectorShown: false,
            inspectorAvailable: true
        )
        XCTAssertEqual(items.map(\.id), ["toggle-inspector"])
    }

    func testSidebarToggleAction() {
        // A filled area folds the sidebar away, so showing it restores first.
        XCTAssertEqual(
            SidebarToggle.action(shown: false, foldedByFill: true), .restoreAndShow
        )
        XCTAssertEqual(
            SidebarToggle.action(shown: true, foldedByFill: true), .restoreAndShow
        )
        XCTAssertEqual(SidebarToggle.action(shown: true, foldedByFill: false), .hide)
        XCTAssertEqual(SidebarToggle.action(shown: false, foldedByFill: false), .show)
    }

    func testJSONRoundTrip() throws {
        let items = AppCommandList.items(
            sidebarShown: false,
            sidebarAvailable: true,
            inspectorShown: true,
            inspectorAvailable: false
        )
        let json = AppCommandList.json(items)
        let data = try XCTUnwrap(json.data(using: .utf8))
        let decoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        )
        XCTAssertEqual(decoded.count, items.count)
        for (row, item) in zip(decoded, items) {
            XCTAssertEqual(row["id"] as? String, item.id)
            XCTAssertEqual(row["label"] as? String, item.label)
            XCTAssertEqual(row["group"] as? String, item.group)
            XCTAssertEqual(row["keys"] as? String, item.keys)
            XCTAssertEqual(row["enabled"] as? Bool, item.enabled)
        }
    }

    func testEmptyJSONIsAnEmptyArgument() {
        XCTAssertEqual(AppCommandList.json([]), "[]")
    }
}
