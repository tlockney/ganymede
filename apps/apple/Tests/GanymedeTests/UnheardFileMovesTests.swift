import JavaScriptCore
import WebKit
import XCTest

/// The sidebar moves kept until a page says it applied them (#1232).
@MainActor
final class UnheardFileMovesTests: XCTestCase {
    private let thisMac = Place.thisMac("this-mac")
    private let usualPort = 8123

    /// A suite of its own, removed after the test.
    private func makeDefaults() throws -> UserDefaults {
        let suite = "UnheardFileMovesTests-\(UUID().uuidString)"
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defaults.set(usualPort, forKey: ServerPorts.usualKey)
        return defaults
    }

    private func makeStore() throws -> UnheardFileMoves {
        UnheardFileMoves(defaults: try makeDefaults())
    }

    @discardableResult
    private func record(
        _ store: UnheardFileMoves, _ from: String, _ to: String?,
        place: Place = .thisDevice, root: String? = nil, at seconds: Double = 5
    ) -> String? {
        store.record(
            place: place, root: root, from: from, to: to,
            at: Date(timeIntervalSince1970: seconds))
    }

    private func froms(
        _ store: UnheardFileMoves, _ place: Place = .thisDevice, root: String? = nil
    ) -> [String] {
        store.moves(for: place, root: root).map(\.from)
    }

    func testMovesAreKeptInOrderWithTheirIDsAcrossAQuit() throws {
        let defaults = try makeDefaults()
        let store = UnheardFileMoves(defaults: defaults)
        let ids = [
            record(store, "a", "b", at: 1.5),
            record(store, "b", "c", at: 2),
            record(store, "d", nil, at: 3),
        ]
        let moves = UnheardFileMoves(defaults: defaults).moves(for: .thisDevice, root: nil)
        XCTAssertEqual(moves.map(\.from), ["a", "b", "d"])
        XCTAssertEqual(moves.map(\.to), ["b", "c", nil])
        XCTAssertEqual(moves.map(\.atMs), [1500, 2000, 3000])
        XCTAssertEqual(moves.map(\.id), ids.compactMap { $0 })
        XCTAssertEqual(Set(moves.map(\.id)).count, 3)
        XCTAssertNotNil(UUID(uuidString: moves[0].id))
    }

    func testEachPlaceHasItsOwn() throws {
        let store = try makeStore()
        record(store, "a", "b")
        record(store, "c", "d", place: thisMac, root: "/Users/me")
        XCTAssertEqual(froms(store), ["a"])
        XCTAssertEqual(froms(store, thisMac, root: "/Users/me"), ["c"])
    }

    /// Nothing is stored: the data itself, not what `moves` would hand out.
    func testAMachinesMoveAndOneToTheSamePathAreNotRecorded() throws {
        let defaults = try makeDefaults()
        let store = UnheardFileMoves(defaults: defaults)
        XCTAssertNil(record(store, "a", "b", place: .machine("mini-1")))
        XCTAssertNil(record(store, "a", "a"))
        XCTAssertNil(defaults.data(forKey: UnheardFileMoves.defaultsKey))
    }

    func testAMachinesStoredMoveIsNotHandedOut() throws {
        let defaults = try makeDefaults()
        let machine = Place.machine("mini-1")
        let stored = UnheardFileMove(
            place: machine, root: nil, from: "a", to: "b", at: Date(timeIntervalSince1970: 1))
        defaults.set(try JSONEncoder().encode([stored]), forKey: UnheardFileMoves.defaultsKey)
        let store = UnheardFileMoves(defaults: defaults)
        XCTAssertEqual(store.moves(for: machine, root: nil), [])
    }

    func testHeardRemovesThoseIDsAloneForGood() throws {
        let defaults = try makeDefaults()
        let store = UnheardFileMoves(defaults: defaults)
        let first = try XCTUnwrap(record(store, "a", "b"))
        record(store, "a", "b")
        let third = try XCTUnwrap(record(store, "c", "d"))
        store.heard(["another"], onPort: usualPort)
        XCTAssertEqual(froms(store), ["a", "a", "c"])
        store.heard([first, third], onPort: usualPort)
        XCTAssertEqual(froms(store), ["a"])
        XCTAssertEqual(froms(UnheardFileMoves(defaults: defaults)), ["a"])
    }

    func testAPageOnAnotherPortLeavesThemForTheUsualOne() throws {
        let store = try makeStore()
        let id = try XCTUnwrap(record(store, "a", "b"))
        store.heard([id], onPort: usualPort + 1)
        store.heard([id], onPort: nil)
        XCTAssertEqual(froms(store), ["a"])
        store.heard([id], onPort: usualPort)
        XCTAssertEqual(froms(store), [])
    }

    func testAnUnknownRootKeepsThisMacsMovesAndAnotherRootDropsThem() throws {
        let store = try makeStore()
        record(store, "a", "b", place: thisMac, root: "/Users/me")
        XCTAssertEqual(froms(store, thisMac), [])
        XCTAssertEqual(froms(store, thisMac, root: "/Users/me"), ["a"])
        XCTAssertEqual(froms(store, thisMac, root: "/Users/me/other"), [])
        XCTAssertEqual(froms(store, thisMac, root: "/Users/me"), [], "gone for good")
    }

    func testTheOldestGoPastTheLimit() throws {
        let store = try makeStore()
        for i in 0...UnheardFileMoves.limit { record(store, "\(i)", nil) }
        let moves = froms(store)
        XCTAssertEqual(moves.count, UnheardFileMoves.limit)
        XCTAssertEqual(moves.first, "1")
        XCTAssertEqual(moves.last, "\(UnheardFileMoves.limit)")
    }

    func testDataThatCannotBeReadCountsAsNone() throws {
        let defaults = try makeDefaults()
        defaults.set(Data("not json".utf8), forKey: UnheardFileMoves.defaultsKey)
        let store = UnheardFileMoves(defaults: defaults)
        XCTAssertEqual(froms(store), [])
        record(store, "a", "b")
        XCTAssertEqual(froms(store), ["a"])
    }

    /// The script's source, run, gives back the names it was made of, a
    /// trash's `to` as null and each time as a whole number of ms.
    func testTheScriptSetsTheMovesAsTheyAre() throws {
        let odd = "it's \"quoted\"/</script>/line\u{2028}and\u{2029}/back\\slash\nnewline.ipynb"
        let moves = [
            UnheardFileMove(
                place: .thisDevice, root: nil, from: odd, to: odd + ".new",
                at: Date(timeIntervalSince1970: 1_766_000_000.125)),
            UnheardFileMove(
                place: .thisDevice, root: nil, from: "gone", to: nil,
                at: Date(timeIntervalSince1970: 2)),
        ]
        let context = try XCTUnwrap(JSContext())
        context.evaluateScript("var window = {};")
        context.evaluateScript(moves.pageScriptSource)
        XCTAssertNil(context.exception)
        func value(_ js: String) -> Bool { context.evaluateScript(js)?.toBool() == true }
        XCTAssertTrue(value("Array.isArray(window.ganymedeUnheardMoves)"))
        XCTAssertTrue(value("window.ganymedeUnheardMoves.length === 2"))
        XCTAssertEqual(context.evaluateScript("window.ganymedeUnheardMoves[0].id")?.toString(), moves[0].id)
        XCTAssertEqual(context.evaluateScript("window.ganymedeUnheardMoves[1].id")?.toString(), moves[1].id)
        XCTAssertEqual(context.evaluateScript("window.ganymedeUnheardMoves[0].from")?.toString(), odd)
        XCTAssertEqual(context.evaluateScript("window.ganymedeUnheardMoves[0].to")?.toString(), odd + ".new")
        XCTAssertTrue(value("window.ganymedeUnheardMoves[0].at === 1766000000125"))
        XCTAssertTrue(value("window.ganymedeUnheardMoves[1].to === null"))
        XCTAssertTrue(moves.pageScript.isForMainFrameOnly)
        XCTAssertEqual(moves.pageScript.injectionTime, .atDocumentStart)
    }

    private func installed(_ moves: [UnheardFileMove]) -> Bool {
        let view = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        PageScripts.install(
            on: view, loaded: nil, place: .thisDevice,
            settings: PlaceSettings(sharesName: false, usesDevice: false),
            unheard: moves, localRoot: nil)
        return view.configuration.userContentController.userScripts
            .contains { $0.source.hasPrefix("window.ganymedeUnheardMoves = ") }
    }

    func testTheScriptIsInstalledOnlyWithMoves() throws {
        let store = try makeStore()
        XCTAssertFalse(installed(store.moves(for: .thisDevice, root: nil)))
        record(store, "a", "b")
        XCTAssertTrue(installed(store.moves(for: .thisDevice, root: nil)))
    }

    /// The hops between the store, the sidebar and the web view, which the
    /// unit tests don't compile. Each is one line that could go with every
    /// behaviour test still passing, so the sources are checked for them.
    func testTheWebViewAndTheSidebarUseTheStore() throws {
        let sources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/Ganymede", isDirectory: true)
        func source(_ path: String) throws -> String {
            try String(contentsOf: sources.appendingPathComponent(path), encoding: .utf8)
        }
        let webView = try source("WebView.swift")
        // The load takes the moves before it installs the scripts.
        XCTAssertTrue(webView.contains("""
                unheard = UnheardFileMoves.shared.moves(
                    for: place, root: AppModel.shared.thisMacRoot(for: place)?.path)
                // The person's name, for this server's origin only (#606).
                installPageScripts(on: view, loaded: url, place: place, settings: settings)
        """))
        XCTAssertTrue(webView.contains("unheard: unheard,"))
        XCTAssertTrue(webView.contains("if let ids = state.heardMoves { UnheardFileMoves.shared.heard(ids, onPort: loaded?.port) }"))
        // A window that lost this Mac's trust reinstalls them without.
        XCTAssertTrue(webView.contains("""
                unheard = []
                installPageScripts(on: view, loaded: loaded, place: place, settings: settings)
        """))
        XCTAssertTrue(try source("NativeChrome.swift").contains(
            "SidebarFileMoves(place: place, root: thisMacRoot, controllers: tabControllers(), store: .shared)"))
    }

    func testReadsTheIDsThePageApplied() {
        var body: [String: Any] = [
            "dirty": false, "kernelMissing": false, "trusted": true, "kernels": [Any](),
        ]
        XCTAssertNotNil(PageState(body: body))
        XCTAssertNil(PageState(body: body)?.heardMoves)
        body["heardMoves"] = ["one", "two"]
        XCTAssertEqual(PageState(body: body)?.heardMoves, ["one", "two"])
    }

    func testTheCommandCarriesTheIDWhenThereIsOne() throws {
        func fields(_ arg: String) throws -> [String: Any] {
            try XCTUnwrap(JSONSerialization.jsonObject(with: Data(arg.utf8)) as? [String: Any])
        }
        XCTAssertEqual(try fields(PageState.fileMoved(from: "a", to: "b", id: "one"))["id"] as? String, "one")
        XCTAssertNil(try fields(PageState.fileMoved(from: "a", to: "b"))["id"])
    }
}
