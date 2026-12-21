import XCTest

/// The page asks for Settings at a tab, and the Shortcuts tab loads the
/// page's list alone (#332).
final class SettingsTabTests: XCTestCase {
    func testReadsTheTabThePageNames() {
        XCTAssertEqual(SettingsTab(message: "agent"), .agent)
        XCTAssertEqual(SettingsTab(message: "shortcuts"), .shortcuts)
        XCTAssertNil(SettingsTab(message: "everything"))
        XCTAssertNil(SettingsTab(message: ["tab": "agent"]))
    }

    func testDeveloperTabShowsOnlyWhileItIsOn() {
        XCTAssertEqual(SettingsTab.developer.shown(developer: true), .developer)
        // The tab kept from the last launch, with the switch since turned off.
        XCTAssertEqual(SettingsTab.developer.shown(developer: false), .general)
        for tab in SettingsTab.allCases where tab != .developer {
            XCTAssertEqual(tab.shown(developer: false), tab)
            XCTAssertEqual(tab.shown(developer: true), tab)
        }
    }

    func testThePageCannotOpenTheDeveloperTab() {
        XCTAssertNil(SettingsTab(message: "developer"))
    }

    func testURLTabAllowlistExcludesDeveloper() {
        for tab in SettingsTab.allCases where tab != .developer {
            XCTAssertEqual(SettingsTab(urlTab: tab.rawValue), tab)
            XCTAssertEqual(SettingsTab(urlTab: tab.rawValue.uppercased()), tab)
        }
        XCTAssertNil(SettingsTab(urlTab: "developer"))
        XCTAssertNil(SettingsTab(urlTab: "DEVELOPER"))
        XCTAssertNil(SettingsTab(urlTab: ""))
        XCTAssertNil(SettingsTab(urlTab: "other"))
    }

    func testIOSSettingsNavigationPath() {
        XCTAssertEqual(SettingsTab.iosPath(for: .device), [.device])
        XCTAssertEqual(SettingsTab.iosPath(for: .appearance), [.appearance])
        XCTAssertEqual(SettingsTab.iosPath(for: .agent), [.agent])
        XCTAssertEqual(SettingsTab.iosPath(for: .shortcuts), [.shortcuts])
        XCTAssertEqual(SettingsTab.iosPath(for: nil), [])
        XCTAssertEqual(SettingsTab.iosPath(for: .general), [])
        XCTAssertEqual(SettingsTab.iosPath(for: .kernels), [])
        XCTAssertEqual(SettingsTab.iosPath(for: .remotes), [])
        XCTAssertEqual(SettingsTab.iosPath(for: .developer), [])
    }

    @MainActor
    func testSettingsOpenCoordinatorQueuesColdLaunchOpen() {
        let coordinator = SettingsOpenCoordinator()
        var opened: [SettingsTab] = []
        coordinator.show(.device)
        XCTAssertEqual(opened, [], "queued until a SwiftUI view registers openSettings")
        coordinator.register { opened.append($0) }
        XCTAssertEqual(opened, [.device], "flushes pending tab upon register")
        coordinator.show(.agent)
        XCTAssertEqual(opened, [.device, .agent], "subsequent opens deliver immediately")
    }

    func testShortcutsPageKeepsTheServersQuery() throws {
        let server = try XCTUnwrap(URL(string: "http://127.0.0.1:8888/?token=abc"))
        let url = ShortcutsPane.url(server: server)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        XCTAssertEqual(url.host, "127.0.0.1")
        XCTAssertEqual(url.port, 8888)
        XCTAssertEqual(items.first { $0.name == "token" }?.value, "abc")
        XCTAssertEqual(items.filter { $0.name == "view" }.map(\.value), ["shortcuts"])
    }

    func testShortcutsPageReplacesAnEarlierView() throws {
        let server = try XCTUnwrap(URL(string: "http://127.0.0.1:8888/?view=other"))
        let items = URLComponents(url: ShortcutsPane.url(server: server), resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items?.filter { $0.name == "view" }.map(\.value), ["shortcuts"])
    }
}
