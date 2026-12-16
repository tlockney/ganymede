import JavaScriptCore
import XCTest

#if os(macOS)
    import WebKit
#endif

/// The JupyterHub sign-in's pure logic (#1271), and the minting script run in
/// JavaScriptCore against a stub `fetch`. The controller's decisions are pure
/// functions tested here; the web view flow and the real-Hub checks are lines
/// on ganymede-ui#1199 ("Automate checks: remote machines").
final class HubSignInTests: XCTestCase {
    private func hub(_ url: String, file: StaticString = #filePath, line: UInt = #line) throws -> HubServer {
        try XCTUnwrap(HubServer.parse(url), url, file: file, line: line)
    }

    func testDefaultServer() throws {
        let h = try hub("https://hub.example/user/alice/")
        XCTAssertEqual(h.origin, "https://hub.example")
        XCTAssertEqual(h.prefix, "/")
        XCTAssertEqual(h.user, "alice")
        XCTAssertEqual(h.serverName, "")
    }

    func testNoTrailingSlash() throws {
        XCTAssertEqual(try hub("https://hub.example/user/alice"), try hub("https://hub.example/user/alice/"))
    }

    func testNamedServer() throws {
        let h = try hub("https://hub.example/user/alice/gpu/")
        XCTAssertEqual(h.user, "alice")
        XCTAssertEqual(h.serverName, "gpu")
        XCTAssertEqual(h.prefix, "/")
    }

    func testPrefix() throws {
        let h = try hub("https://example.org/jupyter/user/alice/")
        XCTAssertEqual(h.prefix, "/jupyter/")
        XCTAssertEqual(h.user, "alice")
        XCTAssertEqual(h.serverName, "")
        let named = try hub("https://example.org/a/b/user/alice/gpu")
        XCTAssertEqual(named.prefix, "/a/b/")
        XCTAssertEqual(named.serverName, "gpu")
    }

    func testPortIsKept() throws {
        let h = try hub("http://127.0.0.1:8000/user/alice/")
        XCTAssertEqual(h.origin, "http://127.0.0.1:8000")
    }

    func testSchemeAndHostAreLowercased() throws {
        XCTAssertEqual(try hub("HTTPS://Hub.Example/user/alice/").origin, "https://hub.example")
    }

    func testUserIsDecoded() throws {
        let h = try hub("https://hub.example/user/a%40b.c/")
        XCTAssertEqual(h.user, "a@b.c")
        XCTAssertEqual(h.scope, "access:servers!server=a@b.c/")
    }

    func testUserNamedUser() throws {
        let h = try hub("https://hub.example/user/user/")
        XCTAssertEqual(h.user, "user")
        XCTAssertEqual(h.serverName, "")
    }

    func testServerNamedUser() throws {
        let h = try hub("https://hub.example/user/alice/user/")
        XCTAssertEqual(h.user, "alice")
        XCTAssertEqual(h.serverName, "user")
    }

    func testNotAHubServerURL() {
        for url in [
            "https://hub.example/", "https://host:8888/", "https://hub.example/user/",
            "https://hub.example/user/alice/lab/tree/x", "ftp://hub.example/user/alice/",
            "hub.example/user/alice/", "", "   ", "https://hub.example/lab/tree/x",
            "https://hub.example/user/alice/lab", "https://hub.example/user/alice/tree",
            "https://hub.example/user/alice/api/", "https://hub.example/user/alice/terminals/1",
        ] {
            XCTAssertNil(HubServer.parse(url), url)
        }
    }

    func testWhitespaceIsTrimmed() throws {
        XCTAssertEqual(try hub("  https://hub.example/user/alice/\n").user, "alice")
    }

    func testQueryAndFragmentAreIgnored() throws {
        XCTAssertEqual(try hub("https://hub.example/user/alice/?token=x"), try hub("https://hub.example/user/alice/"))
        XCTAssertEqual(try hub("https://hub.example/user/alice/#x"), try hub("https://hub.example/user/alice/"))
        XCTAssertEqual(try hub("https://hub.example/user/alice/gpu?token=x").serverName, "gpu")
    }

    func testTokenPageURL() throws {
        XCTAssertEqual(try hub("https://hub.example/user/alice/").tokenPageURL.absoluteString, "https://hub.example/hub/token")
        XCTAssertEqual(
            try hub("https://example.org:8443/jupyter/user/alice/").tokenPageURL.absoluteString,
            "https://example.org:8443/jupyter/hub/token")
    }

    func testScope() throws {
        XCTAssertEqual(try hub("https://hub.example/user/alice/").scope, "access:servers!server=alice/")
        XCTAssertEqual(try hub("https://hub.example/user/alice/gpu/").scope, "access:servers!server=alice/gpu")
    }

    func testIsTokenPage() throws {
        let h = try hub("https://hub.example/user/alice/")
        func url(_ s: String) -> URL { URL(string: s)! }
        XCTAssertTrue(h.isTokenPage(url("https://hub.example/hub/token")))
        XCTAssertTrue(h.isTokenPage(url("https://hub.example/hub/token/")))
        XCTAssertTrue(h.isTokenPage(url("https://HUB.example/hub/token")))
        XCTAssertTrue(h.isTokenPage(url("https://hub.example:443/hub/token")))
        XCTAssertTrue(h.isTokenPage(url("https://hub.example/hub/token?next=%2F")))
        XCTAssertFalse(h.isTokenPage(url("https://other.example/hub/token")))
        XCTAssertFalse(h.isTokenPage(url("https://hub.example:8443/hub/token")))
        XCTAssertFalse(h.isTokenPage(url("http://hub.example/hub/token")))
        XCTAssertFalse(h.isTokenPage(url("https://hub.example/hub/token/x")))
        XCTAssertFalse(h.isTokenPage(url("https://hub.example/hub/tokens")))
        XCTAssertFalse(h.isTokenPage(url("https://hub.example/hub/login")))
        XCTAssertFalse(h.isTokenPage(url("https://hub.example/jupyter/hub/token")))
    }

    func testOnlyTheTokenPagesErrorStopsSignIn() throws {
        let h = try hub("https://example.org/jupyter/user/alice/")
        func url(_ s: String) -> URL { URL(string: s)! }
        XCTAssertTrue(h.stopsSignIn(responseURL: url("https://example.org/jupyter/hub/token"), status: 404))
        XCTAssertTrue(h.stopsSignIn(responseURL: url("https://example.org/jupyter/hub/token/"), status: 500))
        XCTAssertFalse(h.stopsSignIn(responseURL: url("https://example.org/jupyter/hub/token"), status: 200))
        XCTAssertFalse(h.stopsSignIn(responseURL: url("https://example.org/jupyter/hub/token"), status: 302))
        // A wrong password: JupyterHub's login form answers 403 and shows again.
        XCTAssertFalse(h.stopsSignIn(
            responseURL: url("https://example.org/jupyter/hub/login?next=%2Fjupyter%2Fhub%2Ftoken"), status: 403))
        XCTAssertFalse(h.stopsSignIn(responseURL: url("https://example.org/jupyter/hub/oauth_callback"), status: 400))
        XCTAssertFalse(h.stopsSignIn(responseURL: url("https://accounts.example/hub/token"), status: 404))
    }

    func testIsOnHub() throws {
        let h = try hub("https://hub.example/user/alice/")
        func url(_ s: String) -> URL { URL(string: s)! }
        XCTAssertTrue(h.isOnHub(url("https://hub.example/")))
        XCTAssertTrue(h.isOnHub(url("https://hub.example/hub/login?next=%2F")))
        XCTAssertTrue(h.isOnHub(url("https://HUB.example:443/anything")))
        XCTAssertFalse(h.isOnHub(url("https://hub.example:8443/hub/login")))
        XCTAssertFalse(h.isOnHub(url("http://hub.example/hub/login")))
        XCTAssertFalse(h.isOnHub(url("https://accounts.example/o/oauth2")))
        XCTAssertFalse(h.isOnHub(url("https://sub.hub.example/")))
        let local = try hub("http://127.0.0.1:8000/jupyter/user/alice/")
        XCTAssertTrue(local.isOnHub(url("http://127.0.0.1:8000/other")))
        XCTAssertFalse(local.isOnHub(url("http://127.0.0.1/other")))
        let v6 = try hub("http://[::1]:8000/user/alice/")
        XCTAssertTrue(v6.isOnHub(url("http://[::1]:8000/hub/login")))
        XCTAssertFalse(v6.isOnHub(url("http://[::1]:8001/hub/login")))
    }

    func testIsTokenPageWithPrefixAndPort() throws {
        let h = try hub("http://127.0.0.1:8000/jupyter/user/alice/")
        XCTAssertTrue(h.isTokenPage(URL(string: "http://127.0.0.1:8000/jupyter/hub/token")!))
        XCTAssertFalse(h.isTokenPage(URL(string: "http://127.0.0.1:8000/hub/token")!))
        XCTAssertFalse(h.isTokenPage(URL(string: "http://127.0.0.1/jupyter/hub/token")!))
        let plain = try hub("http://hub.example/user/alice/")
        XCTAssertTrue(plain.isTokenPage(URL(string: "http://hub.example:80/hub/token")!))
    }

    func testNote() {
        XCTAssertEqual(
            HubServer.note(deviceName: "Ada's iPad", tag: "3f2a9c8d41be"), "Ganymede on Ada's iPad (3f2a9c8d41be)")
        XCTAssertTrue(HubServer.note(deviceName: "Mac", tag: "000000000000").hasPrefix("Ganymede on "))
    }

    func testMakeTagIsTwelveLowercaseHexCharacters() {
        var seen = Set<String>()
        for _ in 0..<20 {
            let tag = HubSignInController.makeTag()
            XCTAssertEqual(tag.count, 12, tag)
            XCTAssertTrue(tag.allSatisfy { "0123456789abcdef".contains($0) }, tag)
            seen.insert(tag)
        }
        XCTAssertEqual(seen.count, 20, "tags don't repeat")
    }

    /// The controller's wiring of the note: every mint and the Cancel sweep
    /// of one sheet use `mintNote`, which is the same on every read and
    /// differs between sheets. (`init` doesn't touch the lazy `webView`, so
    /// nothing loads here. The decisions that drive a delete or a sweep are
    /// pure functions, tested below; the real-Hub run of them is a line on
    /// ganymede-ui#1199.)
    @MainActor
    func testMintNoteIsStablePerSheetAndDiffersBetweenSheets() throws {
        let server = try hub("https://hub.example/user/alice/")
        let first = HubSignInController(server: server)
        let second = HubSignInController(server: server)
        XCTAssertEqual(first.phase, .loading)
        XCTAssertEqual(first.state.generation, 0)
        XCTAssertNil(first.currentURL)
        let note = first.mintNote
        XCTAssertEqual(first.mintNote, note)
        XCTAssertNotNil(
            note.range(of: #"^Ganymede on .+ \([0-9a-f]{12}\)$"#, options: .regularExpression), note)
        XCTAssertNotEqual(second.mintNote, note)
        XCTAssertEqual(second.mintNote, second.mintNote)
    }

    // MARK: What the controller decides (pure, #1290)

    func testScriptsRunOnlyOnAHubPage() throws {
        let h = try hub("https://hub.example/user/alice/")
        XCTAssertTrue(h.canRunTokenScript(onPage: URL(string: "https://hub.example/hub/token")))
        XCTAssertTrue(h.canRunTokenScript(onPage: URL(string: "https://hub.example/hub/login")))
        XCTAssertFalse(h.canRunTokenScript(onPage: nil), "no page has committed")
        XCTAssertFalse(h.canRunTokenScript(onPage: URL(string: "https://accounts.example/login")))
        XCTAssertFalse(h.canRunTokenScript(onPage: URL(string: "http://hub.example/hub/token")))
        XCTAssertFalse(h.canRunTokenScript(onPage: URL(string: "https://hub.example:8443/hub/token")))
        XCTAssertFalse(h.canRunTokenScript(onPage: URL(string: "https://hub.example.evil.test/hub/token")))
    }

    func testCancelSweepsWhenOpenAfterAMintOnTheHub() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertTrue(state.sweepsOnCancel(onHub: true))
        var timedOut = state
        XCTAssertTrue(timedOut.timedOut(generation: 1))
        XCTAssertTrue(timedOut.sweepsOnCancel(onHub: true), "a timed out mint may have made a token")
    }

    func testCancelDoesNotSweepOffTheHub() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertFalse(state.sweepsOnCancel(onHub: false))
    }

    func testCancelDoesNotSweepBeforeAnyMint() {
        var state = HubSignInState()
        XCTAssertEqual(state.generation, 0)
        XCTAssertFalse(state.sweepsOnCancel(onHub: true))
        XCTAssertFalse(state.pageFinished(isTokenPage: false))
        XCTAssertFalse(state.sweepsOnCancel(onHub: true))
    }

    func testCancelDoesNotSweepWhenClosed() {
        var cancelled = HubSignInState()
        XCTAssertTrue(cancelled.pageFinished(isTokenPage: true))
        cancelled.cancel()
        XCTAssertFalse(cancelled.sweepsOnCancel(onHub: true), "a second Cancel starts no second sweep")
        var done = HubSignInState()
        XCTAssertTrue(done.pageFinished(isTokenPage: true))
        XCTAssertEqual(done.mintFinished(lateToken, generation: 1), .use("secret"))
        XCTAssertFalse(done.sweepsOnCancel(onHub: true), "the mint already swept")
    }

    func testCancelStopsLoadingUnlessASweepRuns() {
        XCTAssertTrue(HubSignInState.stopsLoadingOnCancel(sweepRunning: false))
        XCTAssertFalse(HubSignInState.stopsLoadingOnCancel(sweepRunning: true))
    }

    func testOnlyADiscardedTokenIsDeleted() {
        XCTAssertEqual(HubSignInState.MintOutcome.discard(id: "t1", user: "alice").tokenToDelete?.id, "t1")
        XCTAssertEqual(HubSignInState.MintOutcome.discard(id: "t1", user: "alice").tokenToDelete?.user, "alice")
        XCTAssertNil(HubSignInState.MintOutcome.none.tokenToDelete)
        XCTAssertNil(HubSignInState.MintOutcome.use("secret").tokenToDelete)
    }

    func testDeleteAnswerMapsToDoneOrFailed() {
        XCTAssertEqual(HubDeleteResult.from(["ok": true] as [String: Any]), .done)
        XCTAssertEqual(HubDeleteResult.from(["ok": false, "status": 404] as [String: Any]), .done, "already gone")
        XCTAssertEqual(
            HubDeleteResult.from(["ok": false, "status": 500] as [String: Any]),
            .failed("the Hub answered 500"))
        XCTAssertEqual(
            HubDeleteResult.from(["ok": false, "status": 403] as [String: Any]),
            .failed("the Hub answered 403"))
        XCTAssertEqual(HubDeleteResult.from(["ok": false] as [String: Any]), .failed("the request failed"))
        XCTAssertEqual(HubDeleteResult.from(nil), .failed("the request failed"))
        XCTAssertEqual(HubDeleteResult.from("nonsense"), .failed("the request failed"))
        struct Boom: LocalizedError { var errorDescription: String? { "boom" } }
        XCTAssertEqual(HubDeleteResult.from(error: Boom()), .failed("boom"))
    }

    func testResultToken() {
        XCTAssertEqual(HubTokenResult.from(["token": "abc"] as [String: Any]), .token("abc"))
    }

    func testResultTokenReadsIdAndUser() {
        let full: [String: Any] = ["token": "abc", "id": "t1", "user": "alice"]
        XCTAssertEqual(HubTokenResult.from(full), .token("abc", id: "t1", user: "alice"))
        // Absent, empty or of another type: nil.
        XCTAssertEqual(HubTokenResult.from(["token": "abc"] as [String: Any]), .token("abc", id: nil, user: nil))
        let wrong: [String: Any] = ["token": "abc", "id": 7, "user": ["alice"]]
        XCTAssertEqual(HubTokenResult.from(wrong), .token("abc", id: nil, user: nil))
        let empty: [String: Any] = ["token": "abc", "id": "", "user": ""]
        XCTAssertEqual(HubTokenResult.from(empty), .token("abc", id: nil, user: nil))
        // Each on its own.
        XCTAssertEqual(HubTokenResult.from(["token": "abc", "id": "t1"] as [String: Any]), .token("abc", id: "t1", user: nil))
        XCTAssertEqual(HubTokenResult.from(["token": "abc", "user": "a"] as [String: Any]), .token("abc", id: nil, user: "a"))
        // An id and user without a token are no token.
        XCTAssertEqual(
            HubTokenResult.from(["id": "t1", "user": "alice"] as [String: Any]),
            .failed(status: nil, message: HubTokenResult.genericMessage))
    }

    func testResultFailureWithStatusAndMessage() {
        let value: [String: Any] = ["status": NSNumber(value: 403), "message": "no"]
        XCTAssertEqual(HubTokenResult.from(value), .failed(status: 403, message: "no"))
        XCTAssertEqual(HubTokenResult.from(["status": 404.0] as [String: Any]), .failed(status: 404, message: ""))
    }

    func testResultStep() {
        for (name, step) in [("user", HubTokenResult.Step.user), ("token", .token)] {
            let value: [String: Any] = ["status": NSNumber(value: 403), "message": "no", "step": name]
            XCTAssertEqual(HubTokenResult.from(value), .failed(status: 403, message: "no", step: step))
        }
        let unknown: [String: Any] = ["status": NSNumber(value: 403), "step": "other"]
        XCTAssertEqual(HubTokenResult.from(unknown), .failed(status: 403, message: "", step: nil))
    }

    func testResultEmptyTokenIsAFailure() {
        XCTAssertEqual(
            HubTokenResult.from(["token": "", "status": 500, "message": "x"] as [String: Any]),
            .failed(status: 500, message: "x"))
    }

    func testResultMessageOnly() {
        XCTAssertEqual(HubTokenResult.from(["message": "offline"] as [String: Any]), .failed(status: nil, message: "offline"))
    }

    func testResultUnexpected() {
        let generic = HubTokenResult.failed(status: nil, message: HubTokenResult.genericMessage)
        XCTAssertEqual(HubTokenResult.from(nil), generic)
        XCTAssertEqual(HubTokenResult.from("token"), generic)
        XCTAssertEqual(HubTokenResult.from([String: Any]()), generic)
        XCTAssertEqual(HubTokenResult.from(["token": 5] as [String: Any]), generic)
        XCTAssertNil(HubTokenResult.token("a").failureText)
    }

    func testFailureTextByStep() {
        let refused = "The Hub refused a token for this server. Is it your server, and may you make tokens?"
        let notAccepted = "The Hub didn't accept this sign-in. Try Again."
        XCTAssertEqual(HubTokenResult.failureText(status: 403, message: "x", step: .token), refused)
        XCTAssertEqual(HubTokenResult.failureText(status: 403, message: "x", step: nil), refused)
        XCTAssertEqual(HubTokenResult.failureText(status: 403, message: "x", step: .user), notAccepted)
        XCTAssertEqual(HubTokenResult.failureText(status: 401, message: "x", step: .user), notAccepted)
        XCTAssertEqual(HubTokenResult.failureText(status: 401, message: "x", step: .token), "The Hub answered 401: x")
        XCTAssertEqual(HubTokenResult.failureText(status: 401, message: "", step: nil), "The Hub answered 401.")
        XCTAssertEqual(
            HubTokenResult.failureText(status: 404, message: "", step: .user),
            "This doesn't look like a JupyterHub (no /hub/api).")
        XCTAssertEqual(HubTokenResult.failureText(status: 500, message: "boom", step: .user), "The Hub answered 500: boom")
        XCTAssertEqual(
            HubTokenResult.failed(status: 403, message: "", step: .user).failureText, notAccepted)
    }

    func testFailureText() {
        XCTAssertEqual(
            HubTokenResult.failureText(status: 403, message: "x"),
            "The Hub refused a token for this server. Is it your server, and may you make tokens?")
        XCTAssertEqual(
            HubTokenResult.failureText(status: 404, message: ""),
            "This doesn't look like a JupyterHub (no /hub/api).")
        XCTAssertEqual(HubTokenResult.failureText(status: 500, message: "boom"), "The Hub answered 500: boom")
        XCTAssertEqual(HubTokenResult.failureText(status: 502, message: ""), "The Hub answered 502.")
        XCTAssertEqual(HubTokenResult.failureText(status: nil, message: "offline"), "offline")
        XCTAssertEqual(HubTokenResult.failureText(status: nil, message: ""), HubTokenResult.genericMessage)
        XCTAssertEqual(
            HubTokenResult.failed(status: 403, message: "").failureText,
            HubTokenResult.failureText(status: 403, message: ""))
    }

    func testUserNamedUserWithServer() throws {
        let h = try hub("https://hub.example/user/user/gpu/")
        XCTAssertEqual(h.user, "user")
        XCTAssertEqual(h.serverName, "gpu")
        XCTAssertEqual(h.prefix, "/")
    }

    func testPageNamesAreNotServers() {
        for name in ["lab", "tree", "notebooks", "doc", "edit", "api", "terminals", "files", "view", "consoles"] {
            XCTAssertNil(HubServer.parse("https://hub.example/user/alice/\(name)"), name)
            XCTAssertNil(HubServer.parse("https://hub.example/user/alice/\(name)/"), name)
        }
    }

    func testIPv6() throws {
        let h = try hub("http://[::1]:8000/user/alice/")
        XCTAssertEqual(h.origin, "http://[::1]:8000")
        XCTAssertEqual(h.prefix, "/")
        XCTAssertEqual(h.user, "alice")
        XCTAssertEqual(h.tokenPageURL.absoluteString, "http://[::1]:8000/hub/token")
        XCTAssertTrue(h.isTokenPage(URL(string: "http://[::1]:8000/hub/token")!))
        XCTAssertTrue(h.isTokenPage(URL(string: "http://[::1]:8000/hub/token/")!))
        XCTAssertFalse(h.isTokenPage(URL(string: "http://[::1]:8001/hub/token")!))
        XCTAssertFalse(h.isTokenPage(URL(string: "http://[::2]:8000/hub/token")!))
        XCTAssertEqual(try hub("https://[2001:DB8::1]/jupyter/user/alice/").origin, "https://[2001:db8::1]")
    }

    func testResultScopeNotHonoured() {
        let value: [String: Any] = ["status": NSNumber(value: 0), "message": "This Hub can't limit a token to one server."]
        XCTAssertEqual(
            HubTokenResult.from(value),
            .failed(status: 0, message: "This Hub can't limit a token to one server."))
        XCTAssertEqual(
            HubTokenResult.failureText(status: 0, message: "This Hub can't limit a token to one server."),
            "This Hub can't limit a token to one server.")
        XCTAssertEqual(HubTokenResult.failureText(status: 0, message: ""), HubTokenResult.genericMessage)
    }

    func testMintScriptUsesItsArgumentsNotInterpolation() {
        let script = HubServer.mintScript
        XCTAssertTrue(script.contains("prefix + \"hub/api/user\""))
        XCTAssertTrue(script.contains("scopes: [scope]"))
        XCTAssertTrue(script.contains("note: note"))
        XCTAssertFalse(script.contains("expires_in"))
        XCTAssertFalse(script.contains("\\("))
    }

    func testMintScriptTakesBackAFullAccountToken() {
        let script = HubServer.mintScript
        XCTAssertTrue(script.contains("made.scopes.includes(scope)"))
        XCTAssertTrue(script.contains("method: \"DELETE\""))
        XCTAssertTrue(script.contains("status: 0"))
    }

    // MARK: The minting script, run in JavaScriptCore

    private static let note = "Ganymede on Test"
    private static let scope = "access:servers!server=alice/"
    private static let generic = "This Hub can't limit a token to one server. Paste an API token from its Token page instead."
    private static let revokeByHand =
        "This Hub can't limit a token to one server, and the token it made couldn't be taken back: "
        + "revoke the one named \u{201C}Ganymede on Test\u{201D} on its Token page, then paste a token instead."

    /// What the stub `fetch` answers for `"<METHOD> <url>"`.
    private func route(_ status: Int, _ body: Any = [String: Any]()) -> [String: Any] {
        ["status": status, "body": body]
    }

    private func throwing(_ message: String) -> [String: Any] { ["throws": message] }

    private struct MintRun {
        let raw: Any?
        let result: HubTokenResult
        let calls: [[String: Any]]
        func url(_ index: Int) -> String? { calls[index]["url"] as? String }
        func method(_ index: Int) -> String? { calls[index]["method"] as? String }
        func header(_ index: Int, _ name: String) -> String? {
            (calls[index]["headers"] as? [String: Any])?[name] as? String
        }
        func body(_ index: Int) -> [String: Any]? {
            guard let text = calls[index]["body"] as? String,
                  let data = text.data(using: .utf8)
            else { return nil }
            return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        }
    }

    /// Runs `HubServer.mintScript` as `callAsyncJavaScript` would (a function
    /// body with `prefix`, `note` and `scope` as arguments) with a stub
    /// `document.cookie` and a stub `fetch` that records its calls.
    private func runMint(
        routes: [String: Any], cookie: String = "_xsrf=tok", prefix: String = "/",
        file: StaticString = #filePath, line: UInt = #line
    ) -> MintRun {
        runScript(
            HubServer.mintScript, variables: ["prefix": prefix, "note": Self.note, "scope": Self.scope],
            routes: routes, cookie: cookie, file: file, line: line)
    }

    /// Runs `HubServer.deleteScript` the same way, with `prefix`, `user` and `id`.
    private func runDelete(
        routes: [String: Any], cookie: String = "_xsrf=tok", prefix: String = "/", user: String = "alice",
        id: String = "t1", file: StaticString = #filePath, line: UInt = #line
    ) -> MintRun {
        runScript(
            HubServer.deleteScript, variables: ["prefix": prefix, "user": user, "id": id],
            routes: routes, cookie: cookie, file: file, line: line)
    }

    /// Runs `HubServer.sweepScript` the same way, with `prefix` and `note`.
    private func runSweepScript(
        routes: [String: Any], cookie: String = "_xsrf=tok", prefix: String = "/",
        file: StaticString = #filePath, line: UInt = #line
    ) -> MintRun {
        runScript(
            HubServer.sweepScript, variables: ["prefix": prefix, "note": Self.note],
            routes: routes, cookie: cookie, file: file, line: line)
    }

    private func runScript(
        _ script: String, variables: [String: String], routes: [String: Any], cookie: String,
        file: StaticString, line: UInt
    ) -> MintRun {
        let context = JSContext()!
        context.exceptionHandler = { _, exception in
            XCTFail("JavaScript exception: \(String(describing: exception))", file: file, line: line)
        }
        context.setObject(["cookie": cookie], forKeyedSubscript: "document" as NSString)
        context.setObject(routes, forKeyedSubscript: "routes" as NSString)
        let names = variables.keys.sorted()
        for name in names {
            context.setObject(variables[name], forKeyedSubscript: name as NSString)
        }
        context.evaluateScript(#"""
        var calls = [];
        var fetch = function (url, init) {
          init = init || {};
          var method = init.method || "GET";
          calls.push({ url: url, method: method, headers: init.headers || {}, body: init.body === undefined ? null : init.body });
          var route = routes[method + " " + url];
          if (!route) return Promise.reject(new Error("no route for " + method + " " + url));
          if (route.throws) return Promise.reject(new Error(route.throws));
          return Promise.resolve({
            ok: route.status >= 200 && route.status < 300,
            status: route.status,
            json: function () { return Promise.resolve(route.body === undefined ? {} : route.body); },
          });
        };
        var finished = false;
        var outcome = null;
        """#)
        let parameters = names.joined(separator: ", ")
        context.evaluateScript("var mint = (async function(\(parameters)) {\n" + script + "\n});")
        context.evaluateScript(
            "mint(\(parameters)).then(function (v) { outcome = v; finished = true; },"
                + " function (e) { outcome = { rejected: String(e) }; finished = true; });")
        // Microtasks run when evaluateScript returns; one more pass in case not.
        if context.objectForKeyedSubscript("finished").toBool() == false {
            context.evaluateScript("0")
        }
        XCTAssertTrue(context.objectForKeyedSubscript("finished").toBool(), "the script did not finish", file: file, line: line)
        let raw = context.objectForKeyedSubscript("outcome")?.toObject()
        let calls = context.objectForKeyedSubscript("calls")?.toArray() as? [[String: Any]] ?? []
        return MintRun(raw: raw, result: HubTokenResult.from(raw), calls: calls)
    }

    func testMintScriptSuccess() {
        let run = runMint(routes: [
            "GET /hub/api/user": route(200, ["name": "alice"]),
            "POST /hub/api/users/alice/tokens": route(201, ["id": "t1", "token": "secret", "scopes": [Self.scope]]),
        ])
        XCTAssertEqual(run.result, .token("secret", id: "t1", user: "alice"))
        XCTAssertEqual(run.calls.count, 3, "a token that honours the scope is not taken back; it lists the tokens")
        XCTAssertEqual(run.method(2), "GET")
        XCTAssertEqual(run.url(2), "/hub/api/users/alice/tokens")
        XCTAssertEqual(run.header(2, "X-XSRFToken"), "tok")
        XCTAssertEqual(run.method(0), "GET")
        XCTAssertEqual(run.url(0), "/hub/api/user")
        XCTAssertEqual(run.header(0, "X-XSRFToken"), "tok")
        XCTAssertEqual(run.method(1), "POST")
        XCTAssertEqual(run.url(1), "/hub/api/users/alice/tokens")
        XCTAssertEqual(run.header(1, "X-XSRFToken"), "tok")
        XCTAssertEqual(run.header(1, "Content-Type"), "application/json")
        let body = run.body(1)
        XCTAssertEqual(body?["scopes"] as? [String], [Self.scope])
        XCTAssertEqual(body?["note"] as? String, Self.note)
        XCTAssertNil(body?["expires_in"])
    }

    func testMintScriptReturnsTheIdAndUser() {
        let run = runMint(routes: [
            "GET /hub/api/user": route(200, ["name": "alice"]),
            "POST /hub/api/users/alice/tokens": route(201, ["id": "t1", "token": "secret", "scopes": [Self.scope]]),
        ])
        let raw = run.raw as? [String: Any]
        XCTAssertEqual(raw?["id"] as? String, "t1")
        XCTAssertEqual(raw?["user"] as? String, "alice")
        // An answer without an id (or with one that isn't a non-empty string) gives none.
        for id in [nil, "", 7] as [Any?] {
            var made: [String: Any] = ["token": "secret", "scopes": [Self.scope]]
            if let id { made["id"] = id }
            let noID = runMint(routes: [
                "GET /hub/api/user": route(200, ["name": "alice"]),
                "POST /hub/api/users/alice/tokens": route(201, made),
            ])
            XCTAssertEqual(noID.result, .token("secret", id: nil, user: "alice"), "\(String(describing: id))")
        }
    }

    func testMintScriptUsesThePrefix() {
        let run = runMint(
            routes: [
                "GET /jupyter/hub/api/user": route(200, ["name": "alice"]),
                "POST /jupyter/hub/api/users/alice/tokens": route(201, ["id": "t1", "token": "secret", "scopes": [Self.scope]]),
            ], prefix: "/jupyter/")
        XCTAssertEqual(run.result, .token("secret", id: "t1", user: "alice"))
        XCTAssertEqual(run.url(1), "/jupyter/hub/api/users/alice/tokens")
    }

    func testMintScriptMintsForWhoIsSignedIn() {
        // An admin signed in as bob opened alice's server: the token is bob's.
        let run = runMint(routes: [
            "GET /hub/api/user": route(200, ["name": "bob"]),
            "POST /hub/api/users/bob/tokens": route(201, ["id": "t1", "token": "bobs", "scopes": [Self.scope]]),
        ])
        XCTAssertEqual(run.result, .token("bobs", id: "t1", user: "bob"))
        XCTAssertEqual(run.url(1), "/hub/api/users/bob/tokens")
    }

    func testMintScriptEncodesTheUserName() {
        let run = runMint(routes: [
            "GET /hub/api/user": route(200, ["name": "a@b.c/d"]),
            "POST /hub/api/users/a%40b.c%2Fd/tokens": route(201, ["id": "t1", "token": "x", "scopes": [Self.scope]]),
        ])
        XCTAssertEqual(run.result, .token("x", id: "t1", user: "a@b.c/d"))
    }

    func testMintScriptSendsNoXSRFHeaderWithoutTheCookie() {
        let routes: [String: Any] = [
            "GET /hub/api/user": route(200, ["name": "alice"]),
            "POST /hub/api/users/alice/tokens": route(201, ["id": "t1", "token": "secret", "scopes": [Self.scope]]),
        ]
        let run = runMint(routes: routes, cookie: "session=abc; other=1")
        XCTAssertEqual(run.result, .token("secret", id: "t1", user: "alice"))
        XCTAssertNil(run.header(0, "X-XSRFToken"))
        XCTAssertNil(run.header(1, "X-XSRFToken"))
        // Only a cookie named exactly `_xsrf` counts.
        let lookalike = runMint(routes: routes, cookie: "not_xsrf=zzz")
        XCTAssertNil(lookalike.header(1, "X-XSRFToken"))
        // Among other cookies it is found.
        let among = runMint(routes: routes, cookie: "a=1; _xsrf=2|abc; b=2")
        XCTAssertEqual(among.header(1, "X-XSRFToken"), "2|abc")
    }

    func testMintScriptRefusal() {
        let run = runMint(routes: [
            "GET /hub/api/user": route(200, ["name": "alice"]),
            "POST /hub/api/users/alice/tokens": route(403, ["message": "no tokens for you"]),
        ])
        XCTAssertEqual(run.result, .failed(status: 403, message: "no tokens for you", step: .token))
        XCTAssertEqual(run.calls.count, 2)
    }

    func testMintScriptWhoAmIFailure() {
        let run = runMint(routes: ["GET /hub/api/user": route(500)])
        XCTAssertEqual(run.result, .failed(status: 500, message: "", step: .user))
        XCTAssertEqual(run.calls.count, 1, "no token is asked for")
        let signedOut = runMint(routes: ["GET /hub/api/user": route(403, ["message": "Forbidden"])])
        XCTAssertEqual(signedOut.result, .failed(status: 403, message: "Forbidden", step: .user))
        XCTAssertEqual(signedOut.result.failureText, "The Hub didn't accept this sign-in. Try Again.")
    }

    func testMintScriptUnreadableWhoAmI() {
        let run = runMint(routes: ["GET /hub/api/user": route(200, ["kind": "service"])])
        XCTAssertEqual(run.result, .failed(status: nil, message: "The Hub did not say who is signed in."))
        XCTAssertEqual(run.calls.count, 1)
    }

    func testMintScriptTakesBackATokenThatIgnoresTheScope() {
        // An old Hub ignores `scopes`: its answer has none, or other ones.
        let variants: [Any?] = [nil, ["inherit"], [String]()]
        for scopes in variants {
            var made: [String: Any] = ["id": "t1", "token": "full-account"]
            if let scopes { made["scopes"] = scopes }
            let run = runMint(routes: [
                "GET /hub/api/user": route(200, ["name": "alice"]),
                "POST /hub/api/users/alice/tokens": route(201, made),
                "DELETE /hub/api/users/alice/tokens/t1": route(204),
            ])
            XCTAssertEqual(run.result, .failed(status: 0, message: Self.generic), "\(String(describing: scopes))")
            XCTAssertEqual(run.calls.count, 3, "the take-back path makes no list request")
            XCTAssertEqual(run.method(2), "DELETE")
            XCTAssertEqual(run.url(2), "/hub/api/users/alice/tokens/t1")
            XCTAssertEqual(run.header(2, "X-XSRFToken"), "tok")
            // Never the token itself.
            XCTAssertNotEqual(run.result, .token("full-account"))
        }
    }

    func testMintScriptSaysWhichTokenToRevokeWhenTheTakeBackFails() {
        let made: [String: Any] = ["id": "t1", "token": "full-account", "scopes": ["inherit"]]
        let post = "POST /hub/api/users/alice/tokens"
        let who = "GET /hub/api/user"
        // The delete answers an error status.
        let refused = runMint(routes: [
            who: route(200, ["name": "alice"]), post: route(201, made),
            "DELETE /hub/api/users/alice/tokens/t1": route(500),
        ])
        XCTAssertEqual(refused.result, .failed(status: 0, message: Self.revokeByHand))
        XCTAssertEqual(refused.method(2), "DELETE")
        // The delete throws.
        let thrown = runMint(routes: [
            who: route(200, ["name": "alice"]), post: route(201, made),
            "DELETE /hub/api/users/alice/tokens/t1": throwing("offline"),
        ])
        XCTAssertEqual(thrown.result, .failed(status: 0, message: Self.revokeByHand))
        // The answer has no id to delete.
        let noID = runMint(routes: [
            who: route(200, ["name": "alice"]),
            post: route(201, ["token": "full-account", "scopes": ["inherit"]]),
        ])
        XCTAssertEqual(noID.result, .failed(status: 0, message: Self.revokeByHand))
        XCTAssertEqual(noID.calls.count, 2, "nothing to delete")
        XCTAssertNil(noID.calls.first { ($0["url"] as? String) == "/hub/api/users/alice/tokens" && ($0["method"] as? String) == "GET" },
                     "the take-back path makes no list request")
        XCTAssertEqual(
            refused.result.failureText, Self.revokeByHand, "status 0 shows the script's message as it is")
    }

    func testMintScriptAnswerWithoutTokenIsAFailure() {
        let run = runMint(routes: [
            "GET /hub/api/user": route(200, ["name": "alice"]),
            "POST /hub/api/users/alice/tokens": route(201, ["id": "t1", "scopes": [Self.scope]]),
        ])
        XCTAssertEqual(run.result, .failed(status: 201, message: "The Hub's answer had no token."))
    }

    func testMintScriptFetchThrowing() {
        let first = runMint(routes: ["GET /hub/api/user": throwing("network down")])
        XCTAssertEqual(first.result, .failed(status: nil, message: "network down"))
        let second = runMint(routes: [
            "GET /hub/api/user": route(200, ["name": "alice"]),
            "POST /hub/api/users/alice/tokens": throwing("reset"),
        ])
        XCTAssertEqual(second.result, .failed(status: nil, message: "reset"))
    }

    // MARK: The sweep of the sheet's earlier tokens

    private let listURL = "/hub/api/users/alice/tokens"

    /// A mint that succeeds, with `listRoute` as the answer to the list.
    private func runSweep(list: Any?, extra: [String: Any] = [:]) -> MintRun {
        var routes: [String: Any] = [
            "GET /hub/api/user": route(200, ["name": "alice"]),
            "POST /hub/api/users/alice/tokens": route(201, ["id": "new", "token": "secret", "scopes": [Self.scope]]),
        ]
        if let list { routes["GET " + listURL] = list }
        for (key, value) in extra { routes[key] = value }
        return runMint(routes: routes)
    }

    private func entry(_ id: String, _ note: String) -> [String: Any] { ["id": id, "note": note] }

    func testMintScriptSweepsOnlyTheSameNoteAndAnotherID() {
        let list: [String: Any] = [
            "api_tokens": [
                entry("old1", Self.note), entry("new", Self.note), entry("other", "Ganymede on Test (abc123)"),
                entry("hand", "my own"), entry("old2", Self.note), ["id": "nonote"],
                // Same note, but no valid string id, or not an entry: never deleted.
                ["id": 7, "note": Self.note] as [String: Any], entry("", Self.note),
                ["id": NSNull(), "note": Self.note] as [String: Any], ["note": Self.note], NSNull(),
            ],
            "oauth_tokens": [entry("oauth1", Self.note)],
        ]
        let run = runSweep(list: route(200, list), extra: [
            "DELETE " + listURL + "/old1": route(204), "DELETE " + listURL + "/old2": route(204),
        ])
        XCTAssertEqual(run.result, .token("secret", id: "new", user: "alice"))
        XCTAssertEqual(run.calls.count, 5)
        XCTAssertEqual(run.method(2), "GET")
        XCTAssertEqual(run.url(2), listURL)
        XCTAssertEqual(run.method(3), "DELETE")
        XCTAssertEqual(run.url(3), listURL + "/old1")
        XCTAssertEqual(run.header(3, "X-XSRFToken"), "tok")
        XCTAssertEqual(run.method(4), "DELETE")
        XCTAssertEqual(run.url(4), listURL + "/old2")
        let raw = run.raw as? [String: Any]
        XCTAssertEqual((raw?["swept"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((raw?["sweepFailed"] as? NSNumber)?.intValue, 0)
    }

    func testMintScriptSweepsWithThePrefixAndEncodesTheID() {
        let run = runMint(
            routes: [
                "GET /jupyter/hub/api/user": route(200, ["name": "alice"]),
                "POST /jupyter/hub/api/users/alice/tokens": route(201, ["id": "new", "token": "s", "scopes": [Self.scope]]),
                "GET /jupyter/hub/api/users/alice/tokens": route(200, ["api_tokens": [entry("a/b", Self.note)]]),
                "DELETE /jupyter/hub/api/users/alice/tokens/a%2Fb": route(204),
            ], prefix: "/jupyter/")
        XCTAssertEqual(run.url(3), "/jupyter/hub/api/users/alice/tokens/a%2Fb")
        XCTAssertEqual(run.method(3), "DELETE")
    }

    func testMintScriptSweepWithNothingToDeleteMakesOnlyTheList() {
        let run = runSweep(list: route(200, ["api_tokens": [entry("new", Self.note), entry("x", "other")]]))
        XCTAssertEqual(run.result, .token("secret", id: "new", user: "alice"))
        XCTAssertEqual(run.calls.count, 3)
    }

    func testMintScriptSweepFailuresStillReturnTheToken() {
        let token = HubTokenResult.token("secret", id: "new", user: "alice")
        // The list answers an error status.
        let refused = runSweep(list: route(500))
        XCTAssertEqual(refused.result, token)
        XCTAssertEqual(refused.calls.count, 3)
        XCTAssertEqual(((refused.raw as? [String: Any])?["sweepFailed"] as? NSNumber)?.intValue, 1)
        // The list throws.
        let thrown = runSweep(list: throwing("offline"))
        XCTAssertEqual(thrown.result, token)
        XCTAssertEqual(((thrown.raw as? [String: Any])?["sweepFailed"] as? NSNumber)?.intValue, 1)
        // The list has no route at all (the stub rejects it).
        XCTAssertEqual(runSweep(list: nil).result, token)
        // Answers of another shape: no sweep, no delete.
        let shapes: [Any] = [
            ["api_tokens": "nope"], ["oauth_tokens": [entry("x", Self.note)]], [Any](), "text",
            ["api_tokens": [5, "x", [String: Any]()]],
        ]
        for shape in shapes {
            let run = runSweep(list: route(200, shape))
            XCTAssertEqual(run.result, token, "\(shape)")
            XCTAssertEqual(run.calls.count, 3, "\(shape)")
        }
    }

    func testMintScriptSweepDeleteFailuresStillReturnTheToken() {
        let list = route(200, ["api_tokens": [entry("a", Self.note), entry("b", Self.note), entry("c", Self.note)]])
        let run = runSweep(list: list, extra: [
            "DELETE " + listURL + "/a": route(500), "DELETE " + listURL + "/b": throwing("reset"),
            "DELETE " + listURL + "/c": route(204),
        ])
        XCTAssertEqual(run.result, .token("secret", id: "new", user: "alice"))
        XCTAssertEqual(run.calls.count, 6, "a failed delete doesn't stop the others")
        let raw = run.raw as? [String: Any]
        XCTAssertEqual((raw?["swept"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual((raw?["sweepFailed"] as? NSNumber)?.intValue, 2)
    }

    func testMintScriptWithoutANewIDDoesNotSweep() {
        let run = runMint(routes: [
            "GET /hub/api/user": route(200, ["name": "alice"]),
            "POST /hub/api/users/alice/tokens": route(201, ["token": "secret", "scopes": [Self.scope]]),
        ])
        XCTAssertEqual(run.result, .token("secret", id: nil, user: "alice"))
        XCTAssertEqual(run.calls.count, 2, "it couldn't tell the new token from the old ones")
    }

    func testMintScriptSweepCountsA404DeleteAsGone() {
        let list = route(200, ["api_tokens": [entry("a", Self.note), entry("b", Self.note)]])
        let run = runSweep(list: list, extra: [
            "DELETE " + listURL + "/a": route(404), "DELETE " + listURL + "/b": route(500),
        ])
        let raw = run.raw as? [String: Any]
        XCTAssertEqual((raw?["swept"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual((raw?["sweepFailed"] as? NSNumber)?.intValue, 1, "only the 500 failed")
    }

    // MARK: sweepScript (the Cancel sweep)

    private func sweepRoutes(list: Any?, extra: [String: Any] = [:]) -> [String: Any] {
        var routes: [String: Any] = ["GET /hub/api/user": route(200, ["name": "alice"])]
        if let list { routes["GET " + listURL] = list }
        for (key, value) in extra { routes[key] = value }
        return routes
    }

    func testSweepScriptDeletesOnlyTheSheetsTokens() {
        let list: [String: Any] = [
            "api_tokens": [
                entry("a", Self.note), entry("other", "Ganymede on Test (abc123)"), entry("hand", "my own"),
                entry("b", Self.note), ["id": "nonote"],
            ],
            "oauth_tokens": [entry("oauth1", Self.note)],
        ]
        let run = runSweepScript(routes: sweepRoutes(list: route(200, list), extra: [
            "DELETE " + listURL + "/a": route(204), "DELETE " + listURL + "/b": route(204),
        ]))
        XCTAssertEqual(run.calls.count, 4)
        XCTAssertEqual(run.method(0), "GET")
        XCTAssertEqual(run.url(0), "/hub/api/user")
        XCTAssertEqual(run.url(1), listURL)
        XCTAssertEqual(run.method(2), "DELETE")
        XCTAssertEqual(run.url(2), listURL + "/a")
        XCTAssertEqual(run.header(2, "X-XSRFToken"), "tok")
        XCTAssertEqual(run.method(3), "DELETE")
        XCTAssertEqual(run.url(3), listURL + "/b")
        let raw = run.raw as? [String: Any]
        XCTAssertEqual(raw?["ok"] as? Bool, true)
        XCTAssertEqual((raw?["swept"] as? NSNumber)?.intValue, 2)
        XCTAssertEqual((raw?["sweepFailed"] as? NSNumber)?.intValue, 0)
    }

    func testSweepScriptDeletesEveryTokenOfTheNoteAndSkipsInvalidIDs() {
        let list: [String: Any] = [
            "api_tokens": [
                entry("new", Self.note),
                ["id": 7, "note": Self.note] as [String: Any], entry("", Self.note),
                ["id": NSNull(), "note": Self.note] as [String: Any], ["note": Self.note], NSNull(),
            ],
        ]
        let run = runSweepScript(routes: sweepRoutes(
            list: route(200, list), extra: ["DELETE " + listURL + "/new": route(204)]))
        // No id is kept (there is no new token), so "new" goes; the others have no valid id.
        XCTAssertEqual(run.calls.count, 3)
        XCTAssertEqual(run.url(2), listURL + "/new")
        let raw = run.raw as? [String: Any]
        XCTAssertEqual((raw?["swept"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual((raw?["sweepFailed"] as? NSNumber)?.intValue, 0)
    }

    func testSweepScriptUsesThePrefixAndEncodesTheNames() {
        let run = runSweepScript(
            routes: [
                "GET /jupyter/hub/api/user": route(200, ["name": "a@b/c"]),
                "GET /jupyter/hub/api/users/a%40b%2Fc/tokens": route(200, ["api_tokens": [entry("x/y", Self.note)]]),
                "DELETE /jupyter/hub/api/users/a%40b%2Fc/tokens/x%2Fy": route(204),
            ], prefix: "/jupyter/")
        XCTAssertEqual((run.raw as? [String: Any])?["ok"] as? Bool, true)
        XCTAssertEqual(run.calls.count, 3)
    }

    func testSweepScriptSendsNoXSRFHeaderWithoutTheCookie() {
        let run = runSweepScript(routes: sweepRoutes(list: route(200, ["api_tokens": [Any]()])), cookie: "session=abc")
        XCTAssertEqual((run.raw as? [String: Any])?["ok"] as? Bool, true)
        XCTAssertNil(run.header(0, "X-XSRFToken"))
        XCTAssertNil(run.header(1, "X-XSRFToken"))
    }

    func testSweepScriptReturnsWithoutThrowingWhenTheUserRequestFails() {
        let refused = runSweepScript(routes: ["GET /hub/api/user": route(403)])
        let raw = refused.raw as? [String: Any]
        XCTAssertEqual(raw?["ok"] as? Bool, false)
        XCTAssertEqual((raw?["status"] as? NSNumber)?.intValue, 403)
        XCTAssertEqual(refused.calls.count, 1)
        let thrown = runSweepScript(routes: ["GET /hub/api/user": throwing("offline")])
        XCTAssertEqual((thrown.raw as? [String: Any])?["ok"] as? Bool, false)
        XCTAssertNil((thrown.raw as? [String: Any])?["rejected"])
        for body in [[String: Any](), ["name": ""], ["name": 5]] as [[String: Any]] {
            let nameless = runSweepScript(routes: ["GET /hub/api/user": route(200, body)])
            XCTAssertEqual((nameless.raw as? [String: Any])?["ok"] as? Bool, false, "\(body)")
            XCTAssertEqual(nameless.calls.count, 1, "\(body)")
        }
    }

    func testSweepScriptReturnsWithoutThrowingWhenTheListOrADeleteFails() {
        let refused = runSweepScript(routes: sweepRoutes(list: route(500)))
        XCTAssertEqual((refused.raw as? [String: Any])?["ok"] as? Bool, true)
        XCTAssertEqual(((refused.raw as? [String: Any])?["sweepFailed"] as? NSNumber)?.intValue, 1)
        let thrown = runSweepScript(routes: sweepRoutes(list: throwing("offline")))
        XCTAssertEqual(((thrown.raw as? [String: Any])?["sweepFailed"] as? NSNumber)?.intValue, 1)
        XCTAssertNil((thrown.raw as? [String: Any])?["rejected"])
        let shaped = runSweepScript(routes: sweepRoutes(list: route(200, ["api_tokens": "nope"])))
        XCTAssertEqual(((shaped.raw as? [String: Any])?["sweepFailed"] as? NSNumber)?.intValue, 0)
        XCTAssertEqual(shaped.calls.count, 2)
        // A failed delete doesn't stop the others; a 404 means gone, not failed.
        let list = route(200, ["api_tokens": [
            entry("a", Self.note), entry("b", Self.note), entry("c", Self.note), entry("d", Self.note),
        ]])
        let run = runSweepScript(routes: sweepRoutes(list: list, extra: [
            "DELETE " + listURL + "/a": route(500), "DELETE " + listURL + "/b": throwing("reset"),
            "DELETE " + listURL + "/c": route(204), "DELETE " + listURL + "/d": route(404),
        ]))
        XCTAssertEqual(run.calls.count, 6)
        let raw = run.raw as? [String: Any]
        XCTAssertEqual((raw?["swept"] as? NSNumber)?.intValue, 1)
        XCTAssertEqual((raw?["sweepFailed"] as? NSNumber)?.intValue, 2)
    }

    func testBothScriptsShareTheSweepFunction() {
        XCTAssertTrue(HubServer.mintScript.hasPrefix(HubServer.sweepFunctionSource))
        XCTAssertTrue(HubServer.sweepScript.hasPrefix(HubServer.sweepFunctionSource))
    }

    // MARK: deleteScript

    func testDeleteScriptDeletesTheToken() {
        let run = runDelete(routes: ["DELETE /hub/api/users/alice/tokens/t1": route(204)])
        XCTAssertEqual((run.raw as? [String: Any])?["ok"] as? Bool, true)
        XCTAssertEqual(run.calls.count, 1)
        XCTAssertEqual(run.method(0), "DELETE")
        XCTAssertEqual(run.url(0), "/hub/api/users/alice/tokens/t1")
        XCTAssertEqual(run.header(0, "X-XSRFToken"), "tok")
    }

    func testDeleteScriptUsesThePrefixAndEncodesTheNames() {
        let run = runDelete(
            routes: ["DELETE /jupyter/hub/api/users/a%40b.c%2Fd/tokens/x%2Fy": route(204)],
            prefix: "/jupyter/", user: "a@b.c/d", id: "x/y")
        XCTAssertEqual((run.raw as? [String: Any])?["ok"] as? Bool, true)
    }

    func testDeleteScriptSendsNoXSRFHeaderWithoutTheCookie() {
        let run = runDelete(routes: ["DELETE /hub/api/users/alice/tokens/t1": route(204)], cookie: "session=abc")
        XCTAssertEqual((run.raw as? [String: Any])?["ok"] as? Bool, true)
        XCTAssertNil(run.header(0, "X-XSRFToken"))
    }

    func testDeleteScriptReportsAnErrorAnswerOrAThrow() {
        let refused = runDelete(routes: ["DELETE /hub/api/users/alice/tokens/t1": route(403)])
        let raw = refused.raw as? [String: Any]
        XCTAssertEqual(raw?["ok"] as? Bool, false)
        XCTAssertEqual((raw?["status"] as? NSNumber)?.intValue, 403)
        let thrown = runDelete(routes: ["DELETE /hub/api/users/alice/tokens/t1": throwing("offline")])
        let thrownRaw = thrown.raw as? [String: Any]
        XCTAssertEqual(thrownRaw?["ok"] as? Bool, false)
        XCTAssertNil(thrownRaw?["status"])
    }

    // MARK: The editor's button and caption

    func testSignInTarget() {
        let url = "https://hub.example/user/alice/"
        XCTAssertEqual(
            HubServer.signInTarget(serverURL: url, usesDirectServer: true, passwordSelected: false),
            HubServer.parse(url))
        XCTAssertNotNil(HubServer.signInTarget(serverURL: url, usesDirectServer: true, passwordSelected: false))
        XCTAssertNil(HubServer.signInTarget(serverURL: url, usesDirectServer: true, passwordSelected: true))
        XCTAssertNil(HubServer.signInTarget(serverURL: url, usesDirectServer: false, passwordSelected: false))
        XCTAssertNil(
            HubServer.signInTarget(serverURL: "https://hub.example/", usesDirectServer: true, passwordSelected: false))
    }

    func testSignedInCaption() {
        let url = "https://hub.example/user/alice/"
        func shows(token: String = "t", minted: String? = "t", signedIn: String? = url, current: String = url) -> Bool {
            HubServer.showsSignedInCaption(token: token, mintedToken: minted, signedInURL: signedIn, currentURL: current)
        }
        XCTAssertTrue(shows())
        XCTAssertTrue(shows(current: "https://HUB.example/user/alice"))
        XCTAssertFalse(shows(token: "typed"))
        XCTAssertFalse(shows(token: ""))
        XCTAssertFalse(shows(minted: nil))
        XCTAssertFalse(shows(token: "", minted: ""))
        XCTAssertFalse(shows(signedIn: nil))
        XCTAssertFalse(shows(current: "https://hub.example/user/bob/"))
    }

    // MARK: HubSignInState

    private let ok = HubTokenResult.token("secret")

    func testSecondPageFinishedWhileMintingStartsNone() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.phase, .minting)
        XCTAssertFalse(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.generation, 1)
    }

    func testOtherPageShowsSignInButNotWhileMinting() {
        var state = HubSignInState()
        XCTAssertFalse(state.pageFinished(isTokenPage: false))
        XCTAssertEqual(state.phase, .signingIn)
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertFalse(state.pageFinished(isTokenPage: false))
        XCTAssertEqual(state.phase, .minting)
    }

    func testResultAfterCancelIsDropped() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        state.cancel()
        XCTAssertEqual(state.mintFinished(ok, generation: 1), .none)
        XCTAssertFalse(state.pageFinished(isTokenPage: true))
    }

    func testTokenIsHandedOverOnce() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.mintFinished(ok, generation: 1), .use("secret"))
        XCTAssertEqual(state.mintFinished(ok, generation: 1), .none)
        XCTAssertFalse(state.pageFinished(isTokenPage: true))
    }

    func testFailedMintShowsItsTextAndAllowsRetry() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.mintFinished(.failed(status: 403, message: ""), generation: 1), .none)
        XCTAssertEqual(state.phase, .failed(HubTokenResult.failureText(status: 403, message: "")))
        XCTAssertFalse(state.minting)
        XCTAssertTrue(state.retry())
        XCTAssertEqual(state.phase, .loading)
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.generation, 2)
        XCTAssertEqual(state.mintFinished(ok, generation: 2), .use("secret"))
    }

    func testCancelledNavigationIsNotAnError() {
        var state = HubSignInState()
        state.loadFailed(cancelled: true, code: nil, description: "cancelled")
        XCTAssertEqual(state.phase, .loading)
        state.loadFailed(cancelled: false, code: nil, description: "offline")
        XCTAssertEqual(state.phase, .failed("offline"))
    }

    func testLoadFailureWhileMintingIsIgnored() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        state.loadFailed(cancelled: false, code: nil, description: "offline")
        XCTAssertEqual(state.phase, .minting)
    }

    func testRetryWhileMintingStartsANewMint() {
        // The sheet appearing twice calls retry() with a mint in flight.
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertTrue(state.retry())
        XCTAssertEqual(state.phase, .loading)
        XCTAssertTrue(state.pageFinished(isTokenPage: true), "not stuck loading behind the old mint")
        XCTAssertEqual(state.generation, 2)
        XCTAssertEqual(state.mintFinished(ok, generation: 1), .none, "the old mint's answer is dropped")
        XCTAssertEqual(state.mintFinished(ok, generation: 2), .use("secret"))
    }

    func testAppTransportSecurityFailureSaysWhatToDo() {
        var state = HubSignInState()
        state.loadFailed(
            cancelled: false, code: NSURLErrorAppTransportSecurityRequiresSecureConnection,
            description: "The resource could not be loaded because the App Transport Security policy requires the use of a secure connection.")
        XCTAssertEqual(state.phase, .failed(HubSignInState.insecureHubMessage))
        XCTAssertEqual(
            HubSignInState.insecureHubMessage,
            "The app opens only https Hubs, or local addresses, to sign in. Paste an API token from the Hub's Token page instead.")
        // Another code keeps the system's text.
        var other = HubSignInState()
        other.loadFailed(cancelled: false, code: NSURLErrorNotConnectedToInternet, description: "offline")
        XCTAssertEqual(other.phase, .failed("offline"))
        // Not while minting, after close, or when cancelled.
        var minting = HubSignInState()
        XCTAssertTrue(minting.pageFinished(isTokenPage: true))
        minting.loadFailed(cancelled: false, code: NSURLErrorAppTransportSecurityRequiresSecureConnection, description: "x")
        XCTAssertEqual(minting.phase, .minting)
        var cancelled = HubSignInState()
        cancelled.loadFailed(cancelled: true, code: NSURLErrorAppTransportSecurityRequiresSecureConnection, description: "x")
        XCTAssertEqual(cancelled.phase, .loading)
    }

    func testAddressLine() throws {
        let h = try hub("https://hub.example:8443/user/alice/")
        XCTAssertEqual(h.addressLine(for: nil), "https://hub.example:8443")
        XCTAssertEqual(h.addressLine(for: URL(string: "https://hub.example:8443/hub/login")!), "https · hub.example:8443")
        XCTAssertEqual(h.addressLine(for: URL(string: "https://GitHub.com/login/oauth/authorize?x=1")!), "https · github.com")
        XCTAssertEqual(h.addressLine(for: URL(string: "http://hub.local:8000/hub/token")!), "http · hub.local:8000")
        XCTAssertEqual(h.addressLine(for: URL(string: "https://[2001:DB8::1]/x")!), "https · [2001:db8::1]")
        XCTAssertEqual(h.addressLine(for: URL(string: "about:blank")!), "https://hub.example:8443")
        XCTAssertEqual(h.addressLine(for: URL(string: "ftp://files.example/x")!), "https://hub.example:8443")
    }

    func testRetryAfterCloseDoesNothing() {
        var state = HubSignInState()
        state.cancel()
        XCTAssertFalse(state.retry())
    }

    func testTimeoutWhileMintingFailsAndAllowsRetry() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertTrue(state.timedOut(generation: 1))
        XCTAssertEqual(state.phase, .failed("The Hub didn't answer. Try Again, or paste a token."))
        XCTAssertFalse(state.minting)
        XCTAssertTrue(state.retry())
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.mintFinished(ok, generation: 2), .use("secret"))
    }

    func testTimeoutAfterTheResultIsIgnored() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.mintFinished(.failed(status: 500, message: "x"), generation: 1), .none)
        XCTAssertFalse(state.timedOut(generation: 1))
        XCTAssertEqual(state.phase, .failed("The Hub answered 500: x"))
        var done = HubSignInState()
        XCTAssertTrue(done.pageFinished(isTokenPage: true))
        XCTAssertEqual(done.mintFinished(ok, generation: 1), .use("secret"))
        XCTAssertFalse(done.timedOut(generation: 1))
    }

    func testOldTimerDoesNotFailANewerMint() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.mintFinished(.failed(status: 500, message: ""), generation: 1), .none)
        XCTAssertTrue(state.retry())
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertFalse(state.timedOut(generation: 1))
        XCTAssertEqual(state.phase, .minting)
        XCTAssertTrue(state.timedOut(generation: 2))
    }

    // MARK: A token that arrives late (#1290)

    private let lateToken = HubTokenResult.token("secret", id: "t1", user: "alice")

    func testTokenInFlightIsUsedOnce() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.mintFinished(lateToken, generation: 1), .use("secret"))
        XCTAssertTrue(state.closed)
        XCTAssertEqual(state.mintFinished(lateToken, generation: 1), .none)
    }

    func testFailureInFlightShowsItsText() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.mintFinished(.failed(status: 500, message: "boom"), generation: 1), .none)
        XCTAssertEqual(state.phase, .failed("The Hub answered 500: boom"))
        XCTAssertFalse(state.closed)
    }

    func testTokenAfterTheTimeoutIsUsedWhileTheSheetIsOpen() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertTrue(state.timedOut(generation: 1))
        XCTAssertEqual(state.mintFinished(lateToken, generation: 1), .use("secret"))
        XCTAssertTrue(state.closed)
        XCTAssertEqual(state.mintFinished(lateToken, generation: 1), .none, "used once")
    }

    func testFailureAfterTheTimeoutKeepsTheTimeoutMessage() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertTrue(state.timedOut(generation: 1))
        XCTAssertEqual(state.mintFinished(.failed(status: 500, message: "late"), generation: 1), .none)
        XCTAssertEqual(state.phase, .failed(HubSignInState.timeoutMessage))
        XCTAssertFalse(state.closed)
        // Try Again is still offered.
        XCTAssertTrue(state.retry())
    }

    func testTokenOfATimedOutMintAfterTryAgainIsDiscardedAndTheNewMintCarriesOn() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertTrue(state.timedOut(generation: 1))
        XCTAssertTrue(state.retry())
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.mintFinished(lateToken, generation: 1), .discard(id: "t1", user: "alice"))
        XCTAssertTrue(state.minting, "the newer mint is still in flight")
        XCTAssertEqual(state.phase, .minting)
        XCTAssertFalse(state.closed)
        XCTAssertEqual(state.mintFinished(ok, generation: 2), .use("secret"))
    }

    func testOldTokenWithoutAnIdOrUserCannotBeTakenBack() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertTrue(state.timedOut(generation: 1))
        XCTAssertTrue(state.retry())
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.mintFinished(.token("old"), generation: 1), .none)
        XCTAssertEqual(state.mintFinished(.token("old", id: "t1"), generation: 1), .none)
        XCTAssertEqual(state.mintFinished(.token("old", user: "alice"), generation: 1), .none)
        XCTAssertEqual(state.phase, .minting)
        XCTAssertEqual(state.mintFinished(ok, generation: 2), .use("secret"))
    }

    func testOldTokenAfterTryAgainBeforeTheNewMintStartsIsDiscarded() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertTrue(state.timedOut(generation: 1))
        XCTAssertTrue(state.retry())
        // The token page has not finished loading again: no newer mint yet.
        XCTAssertEqual(state.generation, 1)
        XCTAssertEqual(state.mintFinished(lateToken, generation: 1), .discard(id: "t1", user: "alice"))
        XCTAssertFalse(state.closed)
        XCTAssertEqual(state.phase, .loading)
    }

    func testTokenOfAMintInFlightWhenTryAgainWasPressedIsDiscarded() {
        // Try Again while minting (the sheet appearing twice) replaces that mint too.
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertTrue(state.retry())
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.mintFinished(lateToken, generation: 1), .discard(id: "t1", user: "alice"))
        XCTAssertEqual(state.mintFinished(ok, generation: 2), .use("secret"))
    }

    func testLateTokenAfterCancelIsDropped() {
        // Not timed out.
        var inFlight = HubSignInState()
        XCTAssertTrue(inFlight.pageFinished(isTokenPage: true))
        inFlight.cancel()
        XCTAssertEqual(inFlight.mintFinished(lateToken, generation: 1), .none)
        // Timed out, then cancelled.
        var timedOut = HubSignInState()
        XCTAssertTrue(timedOut.pageFinished(isTokenPage: true))
        XCTAssertTrue(timedOut.timedOut(generation: 1))
        timedOut.cancel()
        XCTAssertEqual(timedOut.mintFinished(lateToken, generation: 1), .none)
        // Timed out, retried, then cancelled: not deleted either.
        var retried = HubSignInState()
        XCTAssertTrue(retried.pageFinished(isTokenPage: true))
        XCTAssertTrue(retried.timedOut(generation: 1))
        XCTAssertTrue(retried.retry())
        retried.cancel()
        XCTAssertEqual(retried.mintFinished(lateToken, generation: 1), .none)
    }

    func testOldTokenAfterATokenWasHandedOverIsDropped() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertTrue(state.timedOut(generation: 1))
        XCTAssertTrue(state.retry())
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.mintFinished(ok, generation: 2), .use("secret"))
        XCTAssertEqual(state.mintFinished(lateToken, generation: 1), .none, "closed: stays on the Hub")
    }

    // A late result of an older mint must not finish a newer one.
    func testLateResultOfAnOlderMintIsDropped() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertTrue(state.timedOut(generation: 1))
        XCTAssertTrue(state.retry())
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.generation, 2)
        XCTAssertEqual(state.mintFinished(.failed(status: 500, message: "late"), generation: 1), .none)
        XCTAssertEqual(state.phase, .minting)
        XCTAssertEqual(state.mintFinished(ok, generation: 1), .none)
        XCTAssertEqual(state.phase, .minting)
        XCTAssertEqual(state.mintFinished(ok, generation: 2), .use("secret"))
    }

    func testTokenPageLoadingAgainAfterTheTimeoutSupersedesTheTimedOutMint() {
        // No Try Again: the token page loads again by itself (a refresh, the
        // Hub's Token link) and starts mint 2 while mint 1 may still finish.
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertTrue(state.timedOut(generation: 1))
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.generation, 2)
        XCTAssertEqual(state.mintFinished(lateToken, generation: 1), .discard(id: "t1", user: "alice"))
        XCTAssertTrue(state.minting, "mint 2 carries on")
        XCTAssertFalse(state.closed)
        XCTAssertEqual(state.mintFinished(ok, generation: 2), .use("secret"))
    }

    func testTokenPageLoadingAgainAfterAFailedMintSupersedesIt() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.mintFinished(.failed(status: 500, message: "x"), generation: 1), .none)
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.mintFinished(lateToken, generation: 1), .discard(id: "t1", user: "alice"))
        XCTAssertEqual(state.mintFinished(ok, generation: 2), .use("secret"))
    }

    func testPageTimeoutRetryThenOldFailureLeavesTheNewMintRunning() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertTrue(state.timedOut(generation: 1))
        XCTAssertTrue(state.retry())
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.mintFinished(.failed(status: nil, message: "old"), generation: 1), .none)
        XCTAssertEqual(state.phase, .minting)
        XCTAssertEqual(state.mintFinished(.token("secret"), generation: 2), .use("secret"))
    }

    func testLoadFailureAfterCancelOrTokenIsIgnored() {
        var cancelled = HubSignInState()
        XCTAssertFalse(cancelled.pageFinished(isTokenPage: false))
        cancelled.cancel()
        cancelled.loadFailed(cancelled: false, code: nil, description: "offline")
        XCTAssertEqual(cancelled.phase, .signingIn)
        var done = HubSignInState()
        XCTAssertTrue(done.pageFinished(isTokenPage: true))
        XCTAssertEqual(done.mintFinished(ok, generation: 1), .use("secret"))
        done.loadFailed(cancelled: false, code: nil, description: "offline")
        XCTAssertEqual(done.phase, .minting)
    }

    func testTimeoutAfterCancelIsIgnored() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        state.cancel()
        XCTAssertFalse(state.timedOut(generation: 1))
        XCTAssertEqual(state.phase, .minting)
    }

    // MARK: Error answers from the Hub

    func testResponseFailedShowsWhatTheHubAnswered() {
        var state = HubSignInState()
        state.responseFailed(status: 404, path: "/hub/token")
        XCTAssertEqual(
            state.phase,
            .failed("The Hub answered 404 for /hub/token. Is the URL the server's /user/<name>/ address?"))
    }

    func testResponseFailureStaysUntilTryAgain() {
        var state = HubSignInState()
        state.responseFailed(status: 502, path: "/hub/login")
        let failed = state.phase
        // The error page finishing loading doesn't replace the message or start a mint.
        XCTAssertFalse(state.pageFinished(isTokenPage: false))
        XCTAssertEqual(state.phase, failed)
        XCTAssertFalse(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.phase, failed)
        XCTAssertEqual(state.generation, 0)
        XCTAssertTrue(state.retry())
        XCTAssertEqual(state.phase, .loading)
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.phase, .minting)
    }

    func testResponseFailedIsIgnoredWhileMinting() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        state.responseFailed(status: 500, path: "/hub/x")
        XCTAssertEqual(state.phase, .minting)
        XCTAssertEqual(state.mintFinished(ok, generation: 1), .use("secret"))
    }

    func testResponseFailedIsIgnoredAfterCloseOrToken() {
        var cancelled = HubSignInState()
        cancelled.cancel()
        cancelled.responseFailed(status: 500, path: "/")
        XCTAssertEqual(cancelled.phase, .loading)
        var done = HubSignInState()
        XCTAssertTrue(done.pageFinished(isTokenPage: true))
        XCTAssertEqual(done.mintFinished(ok, generation: 1), .use("secret"))
        done.responseFailed(status: 500, path: "/")
        XCTAssertEqual(done.phase, .minting)
    }

    // MARK: Google's sign-in (#1283)

    func testGoogleSignInHostMatcher() throws {
        let cases: [(String, Bool)] = [
            ("https://accounts.google.com/o/oauth2/auth?client_id=x", true),
            ("https://ACCOUNTS.Google.com/signin", true),
            ("https://accounts.google.com:443/signin", true),
            ("https://accounts.google.com./signin", true),
            ("https://sub.accounts.google.com/signin", true),
            ("https://accounts.google.com:8443/signin", false),
            ("http://accounts.google.com/signin", false),
            ("https://accounts.google.com.evil.test/signin", false),
            ("https://notaccounts.google.com/signin", false),
            ("https://google.com/", false),
            ("https://www.google.com/", false),
            ("https://evil.test/accounts.google.com", false),
            ("https://accounts.google.com@evil.test/", false),
            ("https://hub.example/hub/login", false),
            ("about:blank", false),
        ]
        for (text, expected) in cases {
            let url = try XCTUnwrap(URL(string: text), text)
            XCTAssertEqual(HubServer.isGoogleSignIn(url), expected, text)
        }
    }

    func testMainFrameToGoogleIsRefused() throws {
        var state = HubSignInState()
        XCTAssertTrue(state.retry())
        let google = try XCTUnwrap(URL(string: "https://accounts.google.com/signin"))
        XCTAssertFalse(state.navigationAllowed(to: google, isMainFrame: true))
        XCTAssertEqual(state.phase, .googleRefused)
    }

    func testSubframeToGoogleAndOtherPagesAreAllowed() throws {
        var state = HubSignInState()
        XCTAssertTrue(state.retry())
        let google = try XCTUnwrap(URL(string: "https://accounts.google.com/signin"))
        let hub = try XCTUnwrap(URL(string: "https://hub.example/hub/login"))
        XCTAssertTrue(state.navigationAllowed(to: google, isMainFrame: false))
        XCTAssertTrue(state.navigationAllowed(to: hub, isMainFrame: true))
        XCTAssertEqual(state.phase, .loading)
    }

    func testNothingMintsAfterGoogleRefused() throws {
        var state = HubSignInState()
        XCTAssertTrue(state.retry())
        let google = try XCTUnwrap(URL(string: "https://accounts.google.com/signin"))
        XCTAssertFalse(state.navigationAllowed(to: google, isMainFrame: true))
        // The page before it finishing, or the Token page loading, mints nothing.
        XCTAssertFalse(state.pageFinished(isTokenPage: true))
        XCTAssertFalse(state.pageFinished(isTokenPage: false))
        state.loadFailed(cancelled: false, code: nil, description: "interrupted")
        state.responseFailed(status: 500, path: "/x")
        XCTAssertEqual(state.phase, .googleRefused)
        XCTAssertEqual(state.generation, 0)
        // Cancel after it has nothing to sweep: no token was made.
        XCTAssertFalse(state.sweepsOnCancel(onHub: true))
    }

    func testGoogleRefusedReplacesAMintInFlight() throws {
        var state = HubSignInState()
        XCTAssertTrue(state.retry())
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        let google = try XCTUnwrap(URL(string: "https://accounts.google.com/signin"))
        XCTAssertFalse(state.navigationAllowed(to: google, isMainFrame: true))
        // A token the mint makes late is deleted, not used, and a failure
        // doesn't replace the refused state.
        XCTAssertEqual(
            state.mintFinished(.token("t", id: "i", user: "u"), generation: 1), .discard(id: "i", user: "u"))
        XCTAssertEqual(state.mintFinished(.failed(status: 500, message: ""), generation: 1), .none)
        XCTAssertEqual(state.phase, .googleRefused)
        XCTAssertFalse(state.timedOut(generation: 1), "the 30 second timer of the replaced mint does nothing")
        XCTAssertEqual(state.phase, .googleRefused)
        // It made a token, so Cancel sweeps.
        XCTAssertTrue(state.sweepsOnCancel(onHub: true))
    }

    func testGoogleIsAllowedAfterClose() throws {
        var state = HubSignInState()
        state.cancel()
        let google = try XCTUnwrap(URL(string: "https://accounts.google.com/signin"))
        XCTAssertTrue(state.navigationAllowed(to: google, isMainFrame: true))
        XCTAssertNotEqual(state.phase, .googleRefused)
    }

    #if os(macOS)
        /// The controller's `decidePolicyFor navigationAction`: a page whose
        /// script sends the main frame to Google's sign-in is cancelled and
        /// the sheet shows `googleRefused`. The navigation is cancelled before
        /// any request, so nothing contacts Google. macOS only: an iOS test
        /// host has no window for a web view to run scripts in.
        @MainActor
        func testControllerCancelsAScriptNavigationToGoogle() async throws {
            let server = try hub("https://hub.example/user/alice/")
            let controller = HubSignInController(server: server)
            let page = "<html><body><script>location = 'https://accounts.google.com/x';</script></body></html>"
            controller.webView.loadHTMLString(page, baseURL: server.tokenPageURL)
            let deadline = Date().addingTimeInterval(20)
            while controller.phase != .googleRefused, Date() < deadline {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            XCTAssertEqual(controller.phase, .googleRefused)
            controller.cancel()
        }
    #endif
}
