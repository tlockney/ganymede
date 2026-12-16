import XCTest

/// What the page's `notify` message becomes, and where a tap on the
/// notification goes (#1391).
final class JournalNotificationsTests: XCTestCase {
    private func message(
        id: String? = "Trend.ipynb#c1", title: String? = "Agent asks in Trend",
        body: String? = "Which file?", path: String? = "Trend.ipynb"
    ) -> [String: Any] {
        var fields: [String: Any] = [:]
        if let id { fields["id"] = id }
        if let title { fields["title"] = title }
        if let body { fields["body"] = body }
        if let path { fields["path"] = path }
        return fields
    }

    func testParsesThePagesMessage() throws {
        let n = try XCTUnwrap(JournalNotification(body: message()))
        XCTAssertEqual(
            n, JournalNotification(
                id: "Trend.ipynb#c1", title: "Agent asks in Trend", body: "Which file?", path: "Trend.ipynb"))
    }

    func testRefusesAMessageWithoutAnIdATitleOrAPath() {
        XCTAssertNil(JournalNotification(body: message(id: nil)))
        XCTAssertNil(JournalNotification(body: message(title: "")))
        XCTAssertNil(JournalNotification(body: message(path: nil)))
        XCTAssertNil(JournalNotification(body: message(path: "")))
        XCTAssertNil(JournalNotification(body: "not an object"))
    }

    func testAMissingBodyIsEmptyAndALongOneIsCut() throws {
        XCTAssertEqual(try XCTUnwrap(JournalNotification(body: message(body: nil))).body, "")
        let long = String(repeating: "x", count: 2_000)
        let n = try XCTUnwrap(JournalNotification(body: message(title: long, body: long)))
        XCTAssertEqual(n.title.count, JournalNotification.maxTitle)
        XCTAssertEqual(n.body.count, JournalNotification.maxBody)
    }

    // MARK: Routing a tap

    private let machine = Place.machine("m-1")
    private let background = Place.thisMac(ThisMacServers.backgroundMountID)

    private func route(_ path: String, in place: Place?) throws -> JournalNotification.Route {
        let n = try XCTUnwrap(JournalNotification(body: message(path: path), place: place ?? .thisDevice))
        return JournalNotification.route(userInfo: n.userInfo)
    }

    func testAPlainPlacesTapFollowsTheOpenLink() throws {
        let n = try XCTUnwrap(JournalNotification(body: message(path: "My Notes/Trend & fit.ipynb")))
        guard case .link(let url) = JournalNotification.route(userInfo: n.userInfo) else {
            return XCTFail("a this-device tap follows the link")
        }
        // The route is the existing `ganymede://open`, whatever the path holds.
        let request = try AppURL(url)
        XCTAssertEqual(request.command, .open(path: "My Notes/Trend & fit.ipynb"))
        XCTAssertFalse(request.runsCode)
    }

    func testTheBackgroundServersTapOpensOnItsServerNotOnThisMacsDisk() throws {
        // Its paths are from its `root_dir`; `AppURLHandler` would resolve
        // them against `/` and open the wrong file (#1391).
        XCTAssertEqual(
            try route("notes/Trend.ipynb", in: background), .machine(background, path: "notes/Trend.ipynb"))
        // The same rule as a click on the link in that window.
        let link = try XCTUnwrap(JournalNotification.openURL(path: "notes/Trend.ipynb"))
        XCTAssertEqual(background.linkAction(for: link, clicked: true), .openOnMachine(path: "notes/Trend.ipynb"))
    }

    func testAMachinesTapOpensOnThatMachine() throws {
        XCTAssertEqual(try route("a/b.ipynb", in: machine), .machine(machine, path: "a/b.ipynb"))
    }

    func testAPathAServersWindowCannotOpenIsRefused() throws {
        XCTAssertEqual(try route("../x.ipynb", in: machine), .refused)
        XCTAssertEqual(try route("/etc/x.ipynb", in: background), .refused)
    }

    func testTheOpenLinkKeepsNonASCIINamesAndReservedCharacters() throws {
        for path in ["Café.ipynb", "日本.ipynb", "a&b=c+d.ipynb", "Notes/Trend #2.ipynb"] {
            let url = try XCTUnwrap(JournalNotification.openURL(path: path), path)
            XCTAssertEqual(try AppURL(url).command, .open(path: path), path)
        }
    }

    func testANotificationWithoutAPathIsNotAJournal() {
        XCTAssertEqual(JournalNotification.route(userInfo: [:]), .notAJournal)
        XCTAssertEqual(JournalNotification.route(userInfo: [JournalNotification.pathKey: ""]), .notAJournal)
        XCTAssertEqual(JournalNotification.route(userInfo: [JournalNotification.pathKey: 3]), .notAJournal)
        // `device.notifications` carries its own key.
        XCTAssertEqual(JournalNotification.route(userInfo: ["ganymede.device.notebook": "a.ipynb"]), .notAJournal)
    }

    func testAMissingPlaceMeansThisDevice() {
        guard case .link = JournalNotification.route(userInfo: [JournalNotification.pathKey: "a.ipynb"]) else {
            return XCTFail("a notification from before places is this device's")
        }
    }
}
