import XCTest

/// The apps' Settings › Shortcuts pane loads the page's list alone, with
/// `chrome=native` so it leaves out the rows that are a browser's (#1166).
final class ShortcutsPaneTests: XCTestCase {
    func testAddsTheViewAndNativeChrome() {
        let url = ShortcutsPane.url(server: URL(string: "http://127.0.0.1:8888/?token=abc")!)
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        XCTAssertEqual(parts.queryItems?.first { $0.name == "token" }?.value, "abc")
        XCTAssertEqual(parts.queryItems?.first { $0.name == "view" }?.value, "shortcuts")
        XCTAssertEqual(parts.queryItems?.first { $0.name == "chrome" }?.value, "native")
    }

    func testReplacesAnExistingViewAndChrome() {
        // The server's own URL may already name a view, as the phone's does.
        let url = ShortcutsPane.url(
            server: URL(string: "http://127.0.0.1:8888/?view=notebook&chrome=browser")!
        )
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        XCTAssertEqual(parts.queryItems?.filter { $0.name == "view" }.count, 1)
        XCTAssertEqual(parts.queryItems?.filter { $0.name == "chrome" }.count, 1)
        XCTAssertEqual(parts.queryItems?.first { $0.name == "view" }?.value, "shortcuts")
        XCTAssertEqual(parts.queryItems?.first { $0.name == "chrome" }?.value, "native")
    }
}
