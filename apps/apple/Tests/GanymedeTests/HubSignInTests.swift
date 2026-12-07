import JavaScriptCore
import XCTest

/// The JupyterHub sign-in's pure logic (#1271), and the minting script run in
/// JavaScriptCore against a stub `fetch`. The web view flow is checked by hand
/// (ganymede-ui#1205 on a Mac, ganymede-ui#1206 on iPad and iPhone).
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
        XCTAssertEqual(HubServer.note(deviceName: "Ada's iPad"), "Ganymede on Ada's iPad")
    }

    func testResultToken() {
        XCTAssertEqual(HubTokenResult.from(["token": "abc"] as [String: Any]), .token("abc"))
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
        let context = JSContext()!
        context.exceptionHandler = { _, exception in
            XCTFail("JavaScript exception: \(String(describing: exception))", file: file, line: line)
        }
        context.setObject(["cookie": cookie], forKeyedSubscript: "document" as NSString)
        context.setObject(routes, forKeyedSubscript: "routes" as NSString)
        context.setObject(prefix, forKeyedSubscript: "prefix" as NSString)
        context.setObject(Self.note, forKeyedSubscript: "note" as NSString)
        context.setObject(Self.scope, forKeyedSubscript: "scope" as NSString)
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
        context.evaluateScript("var mint = (async function(prefix, note, scope) {\n" + HubServer.mintScript + "\n});")
        context.evaluateScript(
            "mint(prefix, note, scope).then(function (v) { outcome = v; finished = true; },"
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
        XCTAssertEqual(run.result, .token("secret"))
        XCTAssertEqual(run.calls.count, 2, "a token that honours the scope is not taken back")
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

    func testMintScriptUsesThePrefix() {
        let run = runMint(
            routes: [
                "GET /jupyter/hub/api/user": route(200, ["name": "alice"]),
                "POST /jupyter/hub/api/users/alice/tokens": route(201, ["id": "t1", "token": "secret", "scopes": [Self.scope]]),
            ], prefix: "/jupyter/")
        XCTAssertEqual(run.result, .token("secret"))
        XCTAssertEqual(run.url(1), "/jupyter/hub/api/users/alice/tokens")
    }

    func testMintScriptMintsForWhoIsSignedIn() {
        // An admin signed in as bob opened alice's server: the token is bob's.
        let run = runMint(routes: [
            "GET /hub/api/user": route(200, ["name": "bob"]),
            "POST /hub/api/users/bob/tokens": route(201, ["id": "t1", "token": "bobs", "scopes": [Self.scope]]),
        ])
        XCTAssertEqual(run.result, .token("bobs"))
        XCTAssertEqual(run.url(1), "/hub/api/users/bob/tokens")
    }

    func testMintScriptEncodesTheUserName() {
        let run = runMint(routes: [
            "GET /hub/api/user": route(200, ["name": "a@b.c/d"]),
            "POST /hub/api/users/a%40b.c%2Fd/tokens": route(201, ["id": "t1", "token": "x", "scopes": [Self.scope]]),
        ])
        XCTAssertEqual(run.result, .token("x"))
    }

    func testMintScriptSendsNoXSRFHeaderWithoutTheCookie() {
        let routes: [String: Any] = [
            "GET /hub/api/user": route(200, ["name": "alice"]),
            "POST /hub/api/users/alice/tokens": route(201, ["id": "t1", "token": "secret", "scopes": [Self.scope]]),
        ]
        let run = runMint(routes: routes, cookie: "session=abc; other=1")
        XCTAssertEqual(run.result, .token("secret"))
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
            XCTAssertEqual(run.calls.count, 3)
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
        XCTAssertNil(state.mintFinished(ok, generation: 1))
        XCTAssertFalse(state.pageFinished(isTokenPage: true))
    }

    func testTokenIsHandedOverOnce() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.mintFinished(ok, generation: 1), "secret")
        XCTAssertNil(state.mintFinished(ok, generation: 1))
        XCTAssertFalse(state.pageFinished(isTokenPage: true))
    }

    func testFailedMintShowsItsTextAndAllowsRetry() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertNil(state.mintFinished(.failed(status: 403, message: ""), generation: 1))
        XCTAssertEqual(state.phase, .failed(HubTokenResult.failureText(status: 403, message: "")))
        XCTAssertFalse(state.minting)
        XCTAssertTrue(state.retry())
        XCTAssertEqual(state.phase, .loading)
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.generation, 2)
        XCTAssertEqual(state.mintFinished(ok, generation: 2), "secret")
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
        XCTAssertNil(state.mintFinished(ok, generation: 1), "the old mint's answer is dropped")
        XCTAssertEqual(state.mintFinished(ok, generation: 2), "secret")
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
        // The late answer of the timed out mint is dropped.
        XCTAssertNil(state.mintFinished(ok, generation: 1))
        XCTAssertTrue(state.retry())
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.mintFinished(ok, generation: 2), "secret")
    }

    func testTimeoutAfterTheResultIsIgnored() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertNil(state.mintFinished(.failed(status: 500, message: "x"), generation: 1))
        XCTAssertFalse(state.timedOut(generation: 1))
        XCTAssertEqual(state.phase, .failed("The Hub answered 500: x"))
        var done = HubSignInState()
        XCTAssertTrue(done.pageFinished(isTokenPage: true))
        XCTAssertEqual(done.mintFinished(ok, generation: 1), "secret")
        XCTAssertFalse(done.timedOut(generation: 1))
    }

    func testOldTimerDoesNotFailANewerMint() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertNil(state.mintFinished(.failed(status: 500, message: ""), generation: 1))
        XCTAssertTrue(state.retry())
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertFalse(state.timedOut(generation: 1))
        XCTAssertEqual(state.phase, .minting)
        XCTAssertTrue(state.timedOut(generation: 2))
    }

    // A late result of an older mint must not finish a newer one.
    func testLateResultOfAnOlderMintIsDropped() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertTrue(state.timedOut(generation: 1))
        XCTAssertTrue(state.retry())
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertEqual(state.generation, 2)
        XCTAssertNil(state.mintFinished(.failed(status: 500, message: "late"), generation: 1))
        XCTAssertEqual(state.phase, .minting)
        XCTAssertNil(state.mintFinished(ok, generation: 1))
        XCTAssertEqual(state.phase, .minting)
        XCTAssertEqual(state.mintFinished(ok, generation: 2), "secret")
    }

    func testPageTimeoutRetryThenOldFailureLeavesTheNewMintRunning() {
        var state = HubSignInState()
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertTrue(state.timedOut(generation: 1))
        XCTAssertTrue(state.retry())
        XCTAssertTrue(state.pageFinished(isTokenPage: true))
        XCTAssertNil(state.mintFinished(.failed(status: nil, message: "old"), generation: 1))
        XCTAssertEqual(state.phase, .minting)
        XCTAssertEqual(state.mintFinished(.token("secret"), generation: 2), "secret")
    }

    func testLoadFailureAfterCancelOrTokenIsIgnored() {
        var cancelled = HubSignInState()
        XCTAssertFalse(cancelled.pageFinished(isTokenPage: false))
        cancelled.cancel()
        cancelled.loadFailed(cancelled: false, code: nil, description: "offline")
        XCTAssertEqual(cancelled.phase, .signingIn)
        var done = HubSignInState()
        XCTAssertTrue(done.pageFinished(isTokenPage: true))
        XCTAssertEqual(done.mintFinished(ok, generation: 1), "secret")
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
        XCTAssertEqual(state.mintFinished(ok, generation: 1), "secret")
    }

    func testResponseFailedIsIgnoredAfterCloseOrToken() {
        var cancelled = HubSignInState()
        cancelled.cancel()
        cancelled.responseFailed(status: 500, path: "/")
        XCTAssertEqual(cancelled.phase, .loading)
        var done = HubSignInState()
        XCTAssertTrue(done.pageFinished(isTokenPage: true))
        XCTAssertEqual(done.mintFinished(ok, generation: 1), "secret")
        done.responseFailed(status: 500, path: "/")
        XCTAssertEqual(done.phase, .minting)
    }
}
