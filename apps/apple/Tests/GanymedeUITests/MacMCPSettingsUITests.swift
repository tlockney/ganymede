#if os(macOS)
import XCTest

/// #1204's Mac hand checks of Settings › General › MCP (#304, #399) as UI
/// tests: in Read only, the "Claude Code, without the ganymede command"
/// config's token gets 403 from the Jupyter API and still opens `/mcp`,
/// where the notebooks list; turning MCP off and on again gives a new token
/// and the old one gets 403. The app's config and runtime folders are the
/// UI test harness's own, and its MCP token store is the harness's too.
@MainActor
final class MacMCPSettingsUITests: GanymedeUITestCase {
    // MARK: Helpers

    private static let settingsID = "com_apple_SwiftUI_Settings_window"

    private func openGeneralSettings() throws -> XCUIElement {
        try writeNotebook(relativePath: "alpha.ipynb", cells: [codeCell("1 + 1")])
        launchApp(openPath: "alpha.ipynb", windowSize: "1000x700")
        waitForNotebookOpen(timeout: 30)
        app.typeKey(",", modifierFlags: .command)
        let window = app.windows.matching(identifier: Self.settingsID).firstMatch
        waitFor(window, timeout: 10)
        window.toolbars.buttons["General"].firstMatch.click()
        return window
    }

    /// Scrolls the form until `element` is in its frame.
    private func reveal(_ element: XCUIElement, in window: XCUIElement) {
        let form = window.scrollViews.firstMatch
        for delta in [-300.0, 300.0] {
            var tries = 0
            while !(element.exists && form.frame.contains(CGPoint(x: element.frame.midX, y: element.frame.midY))), tries < 20 {
                form.scroll(byDeltaX: 0, deltaY: delta)
                tries += 1
            }
        }
    }

    /// The MCP picker. The form's controls have no label of their own:
    /// the title, "Agents may", is a text beside it, on the same row.
    private func modePicker(in window: XCUIElement) -> XCUIElement {
        let text = window.scrollViews.staticTexts.matching(NSPredicate(format: "value == 'Agents may'")).firstMatch
        reveal(text, in: window)
        guard text.exists else { return window.popUpButtons.matching(identifier: "no-such-picker").firstMatch }
        let row = text.frame.midY
        return window.popUpButtons.allElementsBoundByIndex.first { abs($0.frame.midY - row) < 12 }
            ?? window.popUpButtons.matching(identifier: "no-such-picker").firstMatch
    }

    private func setMode(_ title: String, in window: XCUIElement) {
        let picker = modePicker(in: window)
        waitFor(picker, timeout: 10)
        picker.click()
        let item = picker.menuItems[title].firstMatch
        waitFor(item, timeout: 5)
        item.click()
        XCTAssertTrue(waitUntil(timeout: 10) { (picker.value as? String) == title }, "MCP is \(title)")
    }

    /// The "Claude Code, without the ganymede command" config: its endpoint
    /// and token, read from the text Settings shows.
    private func httpConfig(in window: XCUIElement) -> (url: URL, token: String)? {
        let config = window.staticTexts.matching(
            NSPredicate(format: "value BEGINSWITH 'claude mcp add --scope user --transport http'")).firstMatch
        guard waitUntil(timeout: 15, condition: { config.exists }) else { return nil }
        reveal(config, in: window)
        let text = config.value as? String ?? ""
        let parts = text.split(separator: " ").map(String.init)
        guard let index = parts.firstIndex(of: "ganymede"), index + 1 < parts.count,
              let url = URL(string: parts[index + 1]),
              let tokenRange = text.range(of: "Authorization: token ")
        else { return nil }
        let token = text[tokenRange.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: "\" "))
        return (url, token)
    }

    /// A request with `token`; its status and body.
    private func send(_ url: URL, token: String, method: String = "GET", json: [String: Any]? = nil,
                      session: String? = nil) throws -> (status: Int, session: String?, body: String) {
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 15
        request.setValue("token \(token)", forHTTPHeaderField: "Authorization")
        if let json {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
        }
        if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        let sem = DispatchSemaphore(value: 0)
        var status = 0, body = "", sessionID: String?
        URLSession.shared.dataTask(with: request) { data, response, _ in
            let http = response as? HTTPURLResponse
            status = http?.statusCode ?? 0
            sessionID = http?.value(forHTTPHeaderField: "Mcp-Session-Id")
            body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 17)
        return (status, sessionID, body)
    }

    /// Starts an MCP session at `url` with `token`; nil if refused.
    private func initialize(_ url: URL, token: String) throws -> (status: Int, session: String?) {
        let answer = try send(url, token: token, method: "POST", json: [
            "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
                "protocolVersion": "2025-06-18", "capabilities": [String: Any](),
                "clientInfo": ["name": "uitest", "version": "1"],
            ],
        ])
        if let session = answer.session {
            _ = try send(url, token: token, method: "POST",
                         json: ["jsonrpc": "2.0", "method": "notifications/initialized"], session: session)
        }
        return (answer.status, answer.session)
    }

    // MARK: Tests

    /// #1204: in Read only, the HTTP config's token gets 403 from
    /// `/api/contents`, and its `/mcp` still connects and lists notebooks.
    func testReadOnlyHTTPTokenOpensOnlyMCP() throws {
        let settings = try openGeneralSettings()
        setMode("Read only", in: settings)
        let config = try XCTUnwrap(httpConfig(in: settings), "The HTTP config shows")

        var contents = URLComponents(url: config.url, resolvingAgainstBaseURL: false)!
        contents.path = "/api/contents"
        let api = try send(try XCTUnwrap(contents.url), token: config.token)
        XCTAssertEqual(api.status, 403, "The MCP token gets 403 from /api/contents: \(api.body.prefix(200))")

        let start = try initialize(config.url, token: config.token)
        XCTAssertEqual(start.status, 200, "The token opens /mcp")
        let session = try XCTUnwrap(start.session, "An MCP session")
        let tools = try send(config.url, token: config.token, method: "POST",
                             json: ["jsonrpc": "2.0", "id": 2, "method": "tools/list"], session: session)
        XCTAssertTrue(tools.body.contains("notebooks_list"), "tools/list has notebooks_list: \(tools.body.prefix(300))")
        let list = try send(config.url, token: config.token, method: "POST", json: [
            "jsonrpc": "2.0", "id": 3, "method": "tools/call",
            // The app's embedded server is rooted at `/` (#1204's
            // `/`-rooted lines): the test's folder is its path less the `/`.
            "params": ["name": "notebooks_list", "arguments": ["dir": String(rootDir!.resolvingSymlinksInPath().path.dropFirst())]],
        ], session: session)
        XCTAssertTrue(list.body.contains("alpha.ipynb"), "The notebooks list (\(list.status)): \(list.body)")
    }

    /// #1204: turning MCP off and on again shows a new token, and the old
    /// one gets 403 from `/mcp`.
    func testTurningMCPOffAndOnGivesANewToken() throws {
        let settings = try openGeneralSettings()
        setMode("Edit and run", in: settings)
        let before = try XCTUnwrap(httpConfig(in: settings), "The HTTP config shows")
        XCTAssertEqual(try initialize(before.url, token: before.token).status, 200, "The token opens /mcp")

        setMode("Off", in: settings)
        setMode("Edit and run", in: settings)
        var after: (url: URL, token: String)?
        XCTAssertTrue(waitUntil(timeout: 15) {
            after = self.httpConfig(in: settings)
            return after != nil && after?.token != before.token
        }, "Settings shows a new token")
        let new = try XCTUnwrap(after)
        XCTAssertEqual(try initialize(new.url, token: before.token).status, 403, "The old token gets 403")
        XCTAssertEqual(try initialize(new.url, token: new.token).status, 200, "The new token opens /mcp")
    }
}
#endif
