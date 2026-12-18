#if os(macOS)
import WebKit
import XCTest

/// `HubSignInController`'s web view flow (#1290, ganymede-ui#1199): a page
/// with the Hub's address loads in the controller's own web view, and a
/// stub `fetch` in the `.defaultClient` world, where the controller's
/// scripts run, plays the Hub. So Cancel's sweep and the take-back of a
/// token a replaced mint made late are each seen to send their `DELETE`.
@MainActor
final class HubSignInWebViewTests: XCTestCase {
    private let hubURL = "https://hub.example/user/alice/"

    /// The stub Hub, run before the page's scripts in the controller's
    /// world. It records each request in `window.hubCalls` ("METHOD path"),
    /// says Alice is signed in, lists `window.hubTokens` as her tokens, and
    /// holds each mint's `POST` until `window.hubRelease(answer)`.
    private static func stubHub(listing tokens: [[String: String]]) throws -> WKUserScript {
        let listed = String(decoding: try JSONSerialization.data(withJSONObject: tokens), as: UTF8.self)
        let source = """
        window.hubCalls = [];
        window.hubTokens = \(listed);
        window.hubPending = [];
        window.hubRelease = (answer) => { for (const done of window.hubPending.splice(0)) done(answer); };
        window.fetch = (url, options) => {
          const method = (options && options.method) || "GET";
          const path = new URL(String(url), location.href).pathname;
          window.hubCalls.push(method + " " + path);
          const json = (status, body) => new Response(JSON.stringify(body), {
            status: status, headers: { "Content-Type": "application/json" } });
          if (path.endsWith("/hub/api/user")) return Promise.resolve(json(200, { name: "alice" }));
          if (method === "POST") {
            return new Promise((done) => window.hubPending.push(done))
              .then((answer) => json(201, answer));
          }
          if (method === "DELETE") return Promise.resolve(new Response(null, { status: 204 }));
          return Promise.resolve(json(200, { api_tokens: window.hubTokens }));
        };
        """
        return WKUserScript(
            source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .defaultClient)
    }

    /// Loads the Hub's token page, as the controller's `load()` would, but
    /// from a string with the Hub's address: no network.
    private func loadTokenPage(_ controller: HubSignInController, stub: WKUserScript) {
        let view = controller.webView
        view.configuration.userContentController.addUserScript(stub)
        view.loadHTMLString("<html><body>Token page</body></html>", baseURL: controller.server.tokenPageURL)
    }

    /// The requests the stub Hub has had.
    private func calls(_ controller: HubSignInController) async -> [String] {
        let value = try? await controller.webView.evaluateJavaScript(
            "window.hubCalls || []", in: nil, contentWorld: .defaultClient)
        return (value as? [String]) ?? []
    }

    private func waitForCall(
        _ controller: HubSignInController, timeout: TimeInterval = 10, _ matches: (String) -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await calls(controller).contains(where: matches) { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return false
    }

    /// Cancel after a mint started on the Hub's page deletes the sheet's
    /// tokens there (the `if sweeps` block in `cancel()`), and only those.
    func testCancelSweepsTheSheetsTokensOnTheHub() async throws {
        let server = try XCTUnwrap(HubServer.parse(hubURL))
        let controller = HubSignInController(server: server)
        let stub = try Self.stubHub(listing: [
            ["id": "mine", "note": controller.mintNote],
            ["id": "someone-elses", "note": "Ganymede on Another Mac (000000000000)"],
        ])
        loadTokenPage(controller, stub: stub)
        let minting = await waitForCall(controller) { $0.hasPrefix("POST ") && $0.hasSuffix("/tokens") }
        let started = await calls(controller)
        XCTAssertTrue(minting, "The token page's load starts a mint: \(started)")

        controller.cancel()
        let swept = await waitForCall(controller) { $0 == "DELETE /hub/api/users/alice/tokens/mine" }
        let afterCancel = await calls(controller)
        XCTAssertTrue(swept, "Cancel deletes the sheet's token: \(afterCancel)")
        XCTAssertFalse(
            afterCancel.contains { $0.hasSuffix("/tokens/someone-elses") },
            "Cancel leaves a token with another note alone")
    }

    /// A mint replaced while its request was out (here by the page heading
    /// for Google's sign-in, which the sheet refuses) answers late with a
    /// token: the controller deletes that token on the Hub (`deleteToken`),
    /// not uses it.
    func testATokenFromAReplacedMintIsDeletedOnTheHub() async throws {
        let server = try XCTUnwrap(HubServer.parse(hubURL))
        let controller = HubSignInController(server: server)
        var used: String?
        controller.onToken = { used = $0 }
        loadTokenPage(controller, stub: try Self.stubHub(listing: []))
        let minting = await waitForCall(controller) { $0.hasPrefix("POST ") && $0.hasSuffix("/tokens") }
        let started = await calls(controller)
        XCTAssertTrue(minting, "The token page's load starts a mint: \(started)")

        _ = try await controller.webView.evaluateJavaScript(
            "location.href = 'https://accounts.google.com/o/oauth2/auth'; true")
        let refused = await waitUntil { controller.phase == .googleRefused }
        XCTAssertTrue(refused, "The sheet refuses Google's sign-in: \(controller.phase)")

        _ = try await controller.webView.evaluateJavaScript(
            "window.hubRelease({ token: 'late-secret', id: 'late', scopes: ['\(server.scope)'] }); true",
            in: nil, contentWorld: .defaultClient)
        let deleted = await waitForCall(controller) { $0.hasPrefix("DELETE ") && $0.hasSuffix("/tokens/late") }
        let afterRelease = await calls(controller)
        XCTAssertTrue(deleted, "The replaced mint's token is deleted on the Hub: \(afterRelease)")
        XCTAssertNil(used, "The replaced mint's token isn't used")
    }

    private func waitUntil(timeout: TimeInterval = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
        return condition()
    }
}
#endif
