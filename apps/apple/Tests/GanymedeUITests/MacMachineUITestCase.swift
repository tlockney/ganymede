#if os(macOS)
import AppKit
import XCTest

/// What the Mac's machine-window tests (#1199) share: the test server that
/// `apps/apple/scripts/run-uitests.sh` starts outside the runner's sandbox (the
/// runner can't bind a port), its files through the contents API, and
/// stopping and starting it through the script's control folder.
///
/// Each test writes under a folder of its own, `folder`, so the server's
/// root, which every test shares, never holds two tests' files of one name.
@MainActor
class MacMachineUITestCase: GanymedeUITestCase {
    /// The machine's name in the app, as the seeded remote has it.
    static let machineName = "Lab Server"

    var remote: RemoteTestConfig!
    /// This test's folder on the machine.
    var folder = ""
    private var stopped = false

    override func setUpWithError() throws {
        try super.setUpWithError()
        remote = try RemoteTestConfig.fromEnvironment()
        folder = "t-" + UUID().uuidString.prefix(8).lowercased()
        try put(folder, ["type": "directory"])
    }

    override func tearDownWithError() throws {
        // The next test needs the server: start it again if this one
        // stopped it, even after a failure.
        if stopped { try? controlServer("start") }
        app?.terminate()
        app = nil
        if remote != nil, !folder.isEmpty { deleteTree(folder) }
        try super.tearDownWithError()
    }

    // MARK: The machine's files

    var base: String {
        remote.url.hasSuffix("/") ? String(remote.url.dropLast()) : remote.url
    }

    /// `path` inside this test's folder.
    func inFolder(_ path: String) -> String { "\(folder)/\(path)" }

    /// Another server `run-uitests.sh` started for #1199: a second machine
    /// whose kernels run on a remote that doesn't answer (`gateway`), or a
    /// stock `jupyter server` (`stock`).
    struct OtherServer {
        var url: String
        var token: String
    }

    /// The server under `TEST_RUNNER_UITEST_<prefix>_URL` and `_TOKEN`;
    /// the test skips without it.
    func otherServer(_ prefix: String) throws -> OtherServer {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["UITEST_\(prefix)_URL"], !url.isEmpty,
              let token = env["UITEST_\(prefix)_TOKEN"], !token.isEmpty
        else {
            throw XCTSkip("run-uitests.sh didn't start the \(prefix) server")
        }
        return OtherServer(url: url, token: token)
    }

    /// A contents API request to the machine, or to `server`.
    @discardableResult
    func request(
        _ method: String, _ path: String, body: [String: Any]? = nil, query: String = "",
        server: OtherServer? = nil
    ) throws -> (status: Int, json: Any?) {
        let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? path
        let root = server.map { $0.url.hasSuffix("/") ? String($0.url.dropLast()) : $0.url } ?? base
        let url = try XCTUnwrap(URL(string: "\(root)/api/contents/\(encoded)\(query)"))
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 10
        request.setValue("token \(server?.token ?? remote.token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        let sem = DispatchSemaphore(value: 0)
        var status = 0
        var json: Any?
        var failure: Error?
        URLSession.shared.dataTask(with: request) { data, response, error in
            failure = error
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 12)
        if let failure { throw failure }
        return (status, json)
    }

    /// GET `path` (from the server's base, such as `api/host/grants/x`) on
    /// the machine: its JSON, or nil.
    func apiJSON(_ path: String) -> [String: Any]? {
        guard let url = URL(string: "\(base)/\(path)") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("token \(remote.token)", forHTTPHeaderField: "Authorization")
        let sem = DispatchSemaphore(value: 0)
        var json: [String: Any]?
        URLSession.shared.dataTask(with: request) { data, _, _ in
            json = data.flatMap { try? JSONSerialization.jsonObject(with: $0) } as? [String: Any]
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 12)
        return json
    }

    func put(_ path: String, _ body: [String: Any], server: OtherServer? = nil) throws {
        let answer = try request("PUT", path, body: body, server: server)
        guard (200..<300).contains(answer.status) else {
            throw NSError(domain: "MacMachineUITestCase", code: answer.status, userInfo: [
                NSLocalizedDescriptionKey: "PUT \(path) answered \(answer.status)",
            ])
        }
    }

    /// Writes a notebook on the machine, inside this test's folder.
    func putNotebook(_ path: String, cells: [[String: Any]]) throws {
        try put(inFolder(path), ["type": "notebook", "format": "json", "content": notebookJSON(cells: cells)])
    }

    /// Writes a notebook for the in-app TypeScript kernel, which has
    /// `device`, in this test's folder, with `metadata` merged into its own.
    func putInApp(_ path: String, cells: [[String: Any]], metadata: [String: Any] = [:]) throws {
        let notebook = notebookJSON(
            cells: cells, kernelName: "cdp-browser", kernelDisplayName: "TypeScript (cdp-kernel)",
            metadataExtra: metadata)
        try put(inFolder(path), ["type": "notebook", "format": "json", "content": notebook])
    }

    /// Writes a text file on the machine, inside this test's folder.
    func putText(_ path: String, _ text: String) throws {
        try put(inFolder(path), ["type": "file", "format": "text", "content": text])
    }

    /// Makes a folder on the machine, inside this test's folder.
    func putFolder(_ path: String) throws {
        try put(inFolder(path), ["type": "directory"])
    }

    /// The names in a folder on the machine (a path from its root), or nil
    /// while it can't be listed.
    func names(in path: String) -> [String]? {
        guard let answer = try? request("GET", path, query: "?content=1"), answer.status == 200,
              let content = (answer.json as? [String: Any])?["content"] as? [[String: Any]]
        else { return nil }
        return content.compactMap { $0["name"] as? String }.sorted()
    }

    /// Whether `path` (from the machine's root) exists there.
    func exists(_ path: String) -> Bool {
        (try? request("GET", path, query: "?content=0"))?.status == 200
    }

    /// The text of a file on the machine, or nil while there is none.
    func text(_ path: String) -> String? {
        guard let answer = try? request("GET", path, query: "?content=1&type=file&format=text"),
              answer.status == 200
        else { return nil }
        return (answer.json as? [String: Any])?["content"] as? String
    }

    /// Deletes a folder and what it holds, leaves first: the contents API
    /// may refuse a folder that isn't empty.
    private func deleteTree(_ path: String) {
        guard let answer = try? request("GET", path, query: "?content=1"), answer.status == 200 else { return }
        for item in ((answer.json as? [String: Any])?["content"] as? [[String: Any]]) ?? [] {
            guard let child = item["path"] as? String else { continue }
            if item["type"] as? String == "directory" {
                deleteTree(child)
            } else {
                _ = try? request("DELETE", child)
            }
        }
        _ = try? request("DELETE", path)
    }

    // MARK: The Mac's pasteboard

    /// One pasteboard item's data by type, in `item.types`' order: an app
    /// may paste the first type it can read, so putting an item back keeps
    /// that order (#1223).
    typealias SavedPasteboardItem = [(type: NSPasteboard.PasteboardType, data: Data)]

    /// The general pasteboard's items, copied so a test can put them back.
    func savePasteboard() -> [SavedPasteboardItem] {
        (NSPasteboard.general.pasteboardItems ?? []).map { item in
            item.types.compactMap { type in item.data(forType: type).map { (type: type, data: $0) } }
        }
    }

    func restorePasteboard(_ saved: [SavedPasteboardItem]) {
        let board = NSPasteboard.general
        board.clearContents()
        let items = saved.map { entry -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in entry { item.setData(data, forType: type) }
            return item
        }
        if !items.isEmpty { board.writeObjects(items) }
    }

    // MARK: An agent on the machine

    /// Adds a Markdown cell to `path` (from the machine's root) as an agent
    /// named `agent`, through the server's MCP endpoint, so the notebook is
    /// that agent's journal (`run-uitests.sh` serves MCP).
    func writeAsAgent(_ path: String, agent: String, note: String) throws {
        let session = try agentSession(agent)
        let answer = try agentTool(session, "cell_add", ["path": path, "source": note, "cell_type": "markdown"])
        XCTAssertTrue(answer.contains("\"isError\":false"), "The agent's edit failed: \(answer)")
    }

    /// An MCP session on the machine as an agent named `agent`.
    func agentSession(_ agent: String) throws -> String {
        let session = try mcp(nil, ["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": [
            "protocolVersion": "2025-06-18", "capabilities": [String: Any](),
            "clientInfo": ["name": agent, "version": "1"],
        ]]).session
        let id = try XCTUnwrap(session, "The MCP endpoint gave no session")
        _ = try mcp(id, ["jsonrpc": "2.0", "method": "notifications/initialized"])
        return id
    }

    /// Calls the MCP tool `name` in `session`; the answer as it came.
    func agentTool(_ session: String, _ name: String, _ arguments: [String: Any]) throws -> String {
        try mcp(session, ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": [
            "name": name, "arguments": arguments,
        ]]).body
    }

    /// The text of a tool's answer, its `content` items' `text` joined,
    /// from the JSON or the event stream's `data:` line.
    func toolText(_ answer: String) -> String {
        let json = answer.split(separator: "\n").first { $0.hasPrefix("data: {") }
            .map { String($0.dropFirst(6)) } ?? answer
        guard let object = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
              let result = object["result"] as? [String: Any],
              let content = result["content"] as? [[String: Any]]
        else { return answer }
        return content.compactMap { $0["text"] as? String }.joined(separator: "\n")
    }

    private func mcp(_ session: String?, _ message: [String: Any]) throws -> (session: String?, body: String) {
        let url = try XCTUnwrap(URL(string: "\(base)/mcp"))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("token \(remote.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let session { request.setValue(session, forHTTPHeaderField: "Mcp-Session-Id") }
        request.httpBody = try JSONSerialization.data(withJSONObject: message)
        let sem = DispatchSemaphore(value: 0)
        var body = ""
        var sessionID: String?
        var failure: Error?
        URLSession.shared.dataTask(with: request) { data, response, error in
            failure = error
            sessionID = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Mcp-Session-Id")
            body = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 17)
        if let failure { throw failure }
        return (sessionID, body)
    }

    // MARK: Stopping and starting the machine

    /// Asks `run-uitests.sh` to stop (`"stop"`) or start (`"start"`) the
    /// test server, and waits until it has. A start brings it back on the
    /// same address, token and folders.
    func controlServer(_ action: String, file: StaticString = #filePath, line: UInt = #line) throws {
        let env = ProcessInfo.processInfo.environment
        guard let control = env["UITEST_SERVER_CONTROL_URL"], !control.isEmpty,
              let token = env["UITEST_SERVER_CONTROL_TOKEN"], !token.isEmpty,
              let url = URL(string: "\(control)/\(action)")
        else {
            throw XCTSkip("Run through apps/apple/scripts/run-uitests.sh to stop and start the machine's server")
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 45
        request.setValue("token \(token)", forHTTPHeaderField: "Authorization")
        let sem = DispatchSemaphore(value: 0)
        var status = 0
        URLSession.shared.dataTask(with: request) { _, response, _ in
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 47)
        XCTAssertEqual(status, 200, "run-uitests.sh didn't \(action) the server", file: file, line: line)
        stopped = action == "stop"
        if action == "start" {
            XCTAssertTrue(
                waitUntil(timeout: 15) { self.exists(self.folder) },
                "The server didn't answer after starting again", file: file, line: line)
        }
    }

    // MARK: The app

    @discardableResult
    func launchWithMachine(
        openPath: String? = nil, keepState: Bool = false, allowDevice: Bool = false,
        root: URL? = nil, extraArguments: [String] = []
    ) -> XCUIApplication {
        let application = launchApp(
            root: root,
            openPath: openPath,
            remoteURL: remote.url,
            remoteToken: remote.token,
            remoteName: Self.machineName,
            remoteAllowDevice: allowDevice,
            windowSize: "1000x700",
            keepState: keepState,
            extraArguments: extraArguments
        )
        if openPath == nil { waitFor(element("folder-sidebar"), timeout: 25) }
        return application
    }

    /// The place menu of the window in front.
    var placeMenu: XCUIElement { element("place-menu") }

    /// The place menu's text: its accessibility label ("Place: <name>, …,
    /// reachable"). macOS 27 reports it as the menu button's title, and its
    /// label is the chevron's ("go down"); macOS 26 leaves the title empty
    /// and gives the label, so read the title first.
    var placeText: String {
        let menu = placeMenu
        return menu.title.isEmpty ? menu.label : menu.title
    }

    /// The place menu's items' titles, read with the menu open, then closed.
    func placeMenuTitles() -> [String] {
        ensureForeground()
        let menu = waitFor(placeMenu, timeout: 15)
        menu.click()
        let items = menu.menuItems
        waitFor(items.firstMatch, timeout: 5)
        let titles = items.allElementsBoundByIndex.map(\.title)
        app.typeKey(.escape, modifierFlags: [])
        waitForDisappear(items.firstMatch, timeout: 5)
        return titles
    }

    /// Picks the machine in the place menu and waits for its window: the
    /// place menu names it.
    func openMachineWindow(file: StaticString = #filePath, line: UInt = #line) {
        ensureForeground()
        let menu = waitFor(placeMenu, timeout: 15, file: file, line: line)
        menu.click()
        let choice = menu.menuItems
            .matching(NSPredicate(format: "title BEGINSWITH %@", Self.machineName)).firstMatch
        waitFor(choice, timeout: 10, file: file, line: line)
        choice.click()
        waitForMachinePlace(file: file, line: line)
    }

    /// Waits until the front window's place menu names the machine.
    func waitForMachinePlace(timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(
            waitUntil(timeout: timeout) { self.placeText.contains(Self.machineName) },
            "The window should be on \(Self.machineName); its place menu reads \(placeText)",
            file: file, line: line)
    }

    /// This test's folder on the machine as a folder on this Mac, for This
    /// Mac's own server to serve: the runner's own folder may be one the
    /// app can't read, and the runner can't write outside it, so a test
    /// puts This Mac's notebooks there through the contents API.
    func folderOnThisMac() throws -> URL {
        let root = try XCTUnwrap(remote.rootDir, "run-uitests.sh gives the server's root")
        return root.appendingPathComponent(folder, isDirectory: true)
    }

    /// Opens `name` (in this test's folder) on This Mac, in `appearance`.
    /// `waitForRun` waits for Run to enable; a journal opening in its
    /// journal view leaves Run dimmed on macOS 26, so its test waits for
    /// the view control instead.
    func openOnThisMac(
        _ name: String, appearance: String? = nil, windowSize: String = "1000x700",
        keepState: Bool = false, waitForRun: Bool = true
    ) throws {
        launchApp(
            root: try folderOnThisMac(), appearance: appearance, openPath: name,
            windowSize: windowSize, keepState: keepState)
        if waitForRun { waitForNotebookOpen(timeout: 30) }
        ensureForeground()
    }

    /// This test's folder's row in the Files tab.
    var folderRow: XCUIElement { sidebarRow(folder, in: element("folder-sidebar")) }

    /// Expands this test's folder in the Files tab and waits for `child`.
    func expandFolder(showing child: String, file: StaticString = #filePath, line: UInt = #line) {
        let row = waitFor(folderRow, timeout: 20, file: file, line: line)
        let childRow = sidebarRow(child, in: element("folder-sidebar"))
        if !childRow.exists { row.click() }
        waitFor(childRow, timeout: 10, file: file, line: line)
    }

    /// Elements under `root` (the app by default) whose label, title or
    /// text contains `text`, or equals it with `exact`, read from one
    /// snapshot and matched here. On macOS 26 a `CONTAINS` query that meets
    /// a number (a checkbox's value, and others even behind type checks)
    /// throws in the app's accessibility server; on run 49996131436 it
    /// ended the app.
    func textSnapshots(_ text: String, in root: XCUIElement? = nil, exact: Bool = false) -> [XCUIElementSnapshot] {
        let base: XCUIElement = root ?? app
        guard let top = try? base.snapshot() else { return [] }
        func matches(_ field: String) -> Bool { exact ? field == text : field.contains(text) }
        var found: [XCUIElementSnapshot] = []
        var stack = [top]
        while let node = stack.popLast() {
            if matches(node.label) || matches(node.title) || matches(node.value as? String ?? "") {
                found.append(node)
            }
            stack.append(contentsOf: node.children)
        }
        return found
    }

    /// Whether a text shows under `root`, by part of its label, title or text.
    func hasText(_ text: String, in root: XCUIElement? = nil, exact: Bool = false) -> Bool {
        !textSnapshots(text, in: root, exact: exact).isEmpty
    }

    /// Adds a remote in Settings › Remotes, open in `settings`: its name,
    /// server URL and token, as a person types them.
    func addRemote(in settings: XCUIElement, name: String, url: String, token: String) {
        settings.buttons["Add Remote…"].click()
        // The editor's fields go by their placeholders: Name, then URL.
        let sheet = settings.sheets.firstMatch
        let nameField = sheet.textFields.element(boundBy: 0)
        waitFor(nameField, timeout: 10)
        nameField.click()
        nameField.typeText(name)
        let address = sheet.textFields.element(boundBy: 1)
        address.click()
        address.typeText(url)
        let secret = sheet.secureTextFields.firstMatch
        if secret.exists {
            secret.click()
            secret.typeText(token)
        }
        let add = sheet.buttons["Add"].firstMatch
        waitForEnabled(add, timeout: 5)
        add.click()
        waitForDisappear(nameField, timeout: 15)
    }

    /// The Settings window, opened with ⌘, on `pane`.
    @discardableResult
    func openSettings(_ pane: String) -> XCUIElement {
        app.typeKey(",", modifierFlags: .command)
        let window = app.windows.matching(identifier: "com_apple_SwiftUI_Settings_window").firstMatch
        waitFor(window, timeout: 10)
        window.toolbars.buttons[pane].firstMatch.click()
        return window
    }
}
/// Menu bar helpers, for every macOS UI test.
extension GanymedeUITestCase {
    /// Brings the app under test forward if another app took the front:
    /// its menus need it there.
    func ensureForeground() {
        if app.state != .runningForeground {
            app.activate()
            _ = app.wait(for: .runningForeground, timeout: 5)
        }
    }

    /// A menu bar menu's item, by title.
    func menuItem(_ menu: String, _ title: String) -> XCUIElement {
        app.menuBars.menuBarItems[menu].menuItems[title].firstMatch
    }

    /// Opens `menu` in the menu bar.
    func openMenu(_ menu: String) {
        ensureForeground()
        app.menuBars.menuBarItems[menu].click()
    }

    /// Opens `menu` and waits for its `title` item, opening it again if the
    /// menu didn't show it: a click on the menu bar can land while the app
    /// is busy (XCTest logs "Unable to monitor event loop") and open nothing.
    @discardableResult
    func openMenu(_ menu: String, showing title: String, timeout: TimeInterval = 5) -> XCUIElement {
        openMenu(menu, showing: menuItem(menu, title), named: title, timeout: timeout)
    }

    /// Opens `menu` and waits for `item`, as the title form does, for an
    /// item found another way, such as by its action's identifier.
    @discardableResult
    func openMenu(
        _ menu: String, showing item: XCUIElement, named name: String, timeout: TimeInterval = 5
    ) -> XCUIElement {
        for _ in 0..<3 {
            openMenu(menu)
            if item.waitForExistence(timeout: timeout) { return item }
            closeMenus()
        }
        XCTFail("\(menu) › \(name) never showed")
        return item
    }

    func closeMenus() {
        app.typeKey(.escape, modifierFlags: [])
        app.typeKey(.escape, modifierFlags: [])
    }
}

#endif
