#if os(iOS)
import UIKit
#endif
import WebKit
import XCTest

/// Offline cell API reference resource resolution, URL builder, safe navigation
/// policy, scheme handler, sheet coordination, and live offline WebView rendering (#423).
final class APIReferenceTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ganymede-api-ref-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("assets", isDirectory: true),
            withIntermediateDirectories: true
        )
        try FileManager.default.createDirectory(
            at: root.appendingPathComponent("reference-images/widgets", isDirectory: true),
            withIntermediateDirectories: true
        )
        try Data("<!doctype html><title>Ref</title>".utf8)
            .write(to: root.appendingPathComponent("reference.html"))
        try Data("export const ok = true;".utf8)
            .write(to: root.appendingPathComponent("assets/reference-1.js"))
        try Data([0x89, 0x50, 0x4E, 0x47])
            .write(to: root.appendingPathComponent("reference-images/widgets/counter.png"))
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    // MARK: - URL builder

    func testPageURLBuilderFormatsDefaultPageAndAnchor() {
        XCTAssertEqual(
            APIReferenceResources.pageURL().absoluteString,
            "ganymede-reference://app/reference.html"
        )
        XCTAssertEqual(
            APIReferenceResources.pageURL(page: "device").absoluteString,
            "ganymede-reference://app/reference.html?page=device"
        )
        XCTAssertEqual(
            APIReferenceResources.pageURL(page: "widgets", anchor: "widget-model").absoluteString,
            "ganymede-reference://app/reference.html?page=widgets#widget-model"
        )
        XCTAssertEqual(
            APIReferenceResources.pageURL(page: " device ", anchor: " #device-info-options ").absoluteString,
            "ganymede-reference://app/reference.html?page=device#device-info-options"
        )
        XCTAssertEqual(
            APIReferenceResources.pageURL(page: "   ", anchor: "#").absoluteString,
            "ganymede-reference://app/reference.html"
        )
    }

    // MARK: - Offline availability & bundled file containment

    func testServesBundledReferenceAndAssetsOffline() throws {
        XCTAssertTrue(APIReferenceResources.isAvailable(in: root))

        let page = try XCTUnwrap(APIReferenceResources.file(for: APIReferenceResources.pageURL, in: root))
        XCTAssertEqual(page.lastPathComponent, "reference.html")

        let deepLink = APIReferenceResources.pageURL(page: "device", anchor: "device-info-options")
        let resolvedDeepLink = try XCTUnwrap(APIReferenceResources.file(for: deepLink, in: root))
        XCTAssertEqual(resolvedDeepLink.lastPathComponent, "reference.html")

        let script = try XCTUnwrap(APIReferenceResources.file(
            for: URL(string: "ganymede-reference://app/assets/reference-1.js?v=1")!,
            in: root
        ))
        XCTAssertEqual(try String(contentsOf: script, encoding: .utf8), "export const ok = true;")

        let image = try XCTUnwrap(APIReferenceResources.file(
            for: URL(string: "ganymede-reference://app/reference-images/widgets/counter.png")!,
            in: root
        ))
        XCTAssertEqual(image.lastPathComponent, "counter.png")
    }

    func testAvailabilityReturnsFalseWhenReferenceIsMissingOrDirectory() throws {
        XCTAssertFalse(APIReferenceResources.isAvailable(in: nil))

        let empty = FileManager.default.temporaryDirectory
            .appendingPathComponent("ganymede-empty-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: empty) }
        XCTAssertFalse(APIReferenceResources.isAvailable(in: empty))

        // A directory named reference.html must not count as an available HTML file.
        try FileManager.default.createDirectory(
            at: empty.appendingPathComponent("reference.html", isDirectory: true),
            withIntermediateDirectories: true
        )
        XCTAssertFalse(APIReferenceResources.isAvailable(in: empty))
    }

    func testRefusesTraversalDirectoriesForeignOriginsAndSymlinkEscapes() throws {
        for raw in [
            "ganymede-reference://app/../secret",
            "ganymede-reference://app/assets/%2E%2E/%2E%2E/secret",
            "ganymede-reference://app/assets/..%2F..%2Fsecret",
            "ganymede-reference://app/./reference.html",
            "ganymede-reference://app/",
            "ganymede-reference://app//etc/passwd",
            "ganymede-reference://app/assets",
            "ganymede-reference://app/missing.html",
            "ganymede-reference://app/assets%5Creference-1.js",
            "ganymede-reference://app/reference.html%00.txt",
            "ganymede-reference://other/reference.html",
            "ganymede-reference://app:8080/reference.html",
            "https://app/reference.html",
            "http://127.0.0.1:8888/reference.html",
            "file:///etc/passwd",
        ] {
            let url = try XCTUnwrap(URL(string: raw), raw)
            XCTAssertNil(APIReferenceResources.file(for: url, in: root), raw)
        }

        // Symlink inside root escaping to /etc must be rejected.
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("escape"),
            withDestinationURL: URL(fileURLWithPath: "/etc")
        )
        let escaped = URL(string: "ganymede-reference://app/escape/hosts")!
        XCTAssertNil(APIReferenceResources.file(for: escaped, in: root))
    }

    /// Isolates each containment guard in `file(for:in:)` against real existing
    /// files so removing any single guard causes a test failure.
    func testPathContainmentGuardsEachIsolateRealExistingFiles() throws {
        // 1. Backslash guard (`!rawPath.contains("\\")`) against an existing in-root file.
        let backslashFile = root.appendingPathComponent("back\\slash.txt")
        try Data("ok".utf8).write(to: backslashFile)
        XCTAssertNil(
            APIReferenceResources.file(for: URL(string: "ganymede-reference://app/back%5Cslash.txt")!, in: root),
            "backslash guard must reject existing file containing \\"
        )

        // 2. Control-byte guard (`< 0x20 || == 0x7f`) against existing in-root files.
        let newlineFile = root.appendingPathComponent("line\nbreak.txt")
        try Data("ok".utf8).write(to: newlineFile)
        XCTAssertNil(
            APIReferenceResources.file(for: URL(string: "ganymede-reference://app/line%0Abreak.txt")!, in: root),
            "control-byte guard must reject existing file containing \\n"
        )
        let delFile = root.appendingPathComponent("del\u{7f}file.txt")
        try Data("ok".utf8).write(to: delFile)
        XCTAssertNil(
            APIReferenceResources.file(for: URL(string: "ganymede-reference://app/del%7Ffile.txt")!, in: root),
            "control-byte guard must reject existing file containing DEL (0x7f)"
        )

        // 3. `..` segment guard targeting an existing in-root file (`assets/../reference.html`).
        XCTAssertNil(
            APIReferenceResources.file(for: URL(string: "ganymede-reference://app/assets/%2E%2E/reference.html")!, in: root),
            "`..` guard must reject in-root parent traversal to existing reference.html"
        )

        // 4. `.` segment guard targeting an existing in-root file.
        XCTAssertNil(
            APIReferenceResources.file(for: URL(string: "ganymede-reference://app/%2E/reference.html")!, in: root),
            "`.` guard must reject in-root dot segment to existing reference.html"
        )

        // 5. Empty segment guard (`$0.isEmpty`) targeting existing in-root files.
        XCTAssertNil(
            APIReferenceResources.file(for: URL(string: "ganymede-reference://app//reference.html")!, in: root),
            "empty-segment guard must reject leading double-slash to existing reference.html"
        )
        XCTAssertNil(
            APIReferenceResources.file(for: URL(string: "ganymede-reference://app/assets//reference-1.js")!, in: root),
            "empty-segment guard must reject internal double-slash to existing asset"
        )

        // 6. Trailing `/` on `prefix`: sibling directory sharing `root.path` as a string prefix.
        let siblingDir = URL(fileURLWithPath: root.path + "-sibling", isDirectory: true)
        try FileManager.default.createDirectory(at: siblingDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: siblingDir) }
        try Data("secret".utf8).write(to: siblingDir.appendingPathComponent("secret.txt"))
        try FileManager.default.createSymbolicLink(
            at: root.appendingPathComponent("sibling"),
            withDestinationURL: siblingDir
        )
        XCTAssertNil(
            APIReferenceResources.file(for: URL(string: "ganymede-reference://app/sibling/secret.txt")!, in: root),
            "trailing-slash prefix guard must reject symlink into <root>-sibling"
        )
    }

    func testMimeTypesAndResponseHeaders() throws {
        XCTAssertEqual(APIReferenceResources.mimeType(for: URL(fileURLWithPath: "/a/reference.html")), "text/html; charset=utf-8")
        XCTAssertEqual(APIReferenceResources.mimeType(for: URL(fileURLWithPath: "/a/app.js")), "text/javascript; charset=utf-8")
        XCTAssertEqual(APIReferenceResources.mimeType(for: URL(fileURLWithPath: "/a/app.mjs")), "text/javascript; charset=utf-8")
        XCTAssertEqual(APIReferenceResources.mimeType(for: URL(fileURLWithPath: "/a/app.css")), "text/css; charset=utf-8")
        XCTAssertEqual(APIReferenceResources.mimeType(for: URL(fileURLWithPath: "/a/icon.svg")), "image/svg+xml")
        XCTAssertEqual(APIReferenceResources.mimeType(for: URL(fileURLWithPath: "/a/pic.png")), "image/png")
        XCTAssertEqual(APIReferenceResources.mimeType(for: URL(fileURLWithPath: "/a/font.woff2")), "font/woff2")
        XCTAssertEqual(APIReferenceResources.mimeType(for: URL(fileURLWithPath: "/a/manifest.webmanifest")), "application/manifest+json; charset=utf-8")

        let url = URL(string: "ganymede-reference://app/assets/reference-1.js")!
        let response = try XCTUnwrap(APIReferenceResources.response(for: url, file: url, byteCount: 23))
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Type"), "text/javascript; charset=utf-8")
        XCTAssertEqual(response.value(forHTTPHeaderField: "Content-Length"), "23")
        XCTAssertEqual(response.value(forHTTPHeaderField: "X-Content-Type-Options"), "nosniff")
    }

    // MARK: - Scheme handler enforcement

    @MainActor
    func testSchemeHandlerEnforcesGetHeadAndHandlesMissingFiles() throws {
        let handler = APIReferenceSchemeHandler(root: root)
        let webView = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let expectedBody = Data("<!doctype html><title>Ref</title>".utf8)

        // GET returns 200 with full body and security headers.
        var getReq = URLRequest(url: APIReferenceResources.pageURL)
        getReq.httpMethod = "GET"
        let getTask = MockURLSchemeTask(request: getReq)
        handler.webView(webView, start: getTask)
        let getResponse = try XCTUnwrap(getTask.receivedResponse as? HTTPURLResponse)
        XCTAssertEqual(getResponse.statusCode, 200)
        XCTAssertEqual(getResponse.value(forHTTPHeaderField: "Content-Type"), "text/html; charset=utf-8")
        XCTAssertEqual(getResponse.value(forHTTPHeaderField: "X-Content-Type-Options"), "nosniff")
        XCTAssertEqual(getTask.receivedData, expectedBody)
        XCTAssertTrue(getTask.didFinishCalled)
        XCTAssertNil(getTask.failedError)

        // HEAD returns 200 with Content-Length header but zero body bytes.
        var headReq = URLRequest(url: APIReferenceResources.pageURL)
        headReq.httpMethod = "HEAD"
        let headTask = MockURLSchemeTask(request: headReq)
        handler.webView(webView, start: headTask)
        let headResponse = try XCTUnwrap(headTask.receivedResponse as? HTTPURLResponse)
        XCTAssertEqual(headResponse.statusCode, 200)
        XCTAssertEqual(headResponse.value(forHTTPHeaderField: "Content-Length"), String(expectedBody.count))
        XCTAssertTrue(headTask.receivedData.isEmpty, "HEAD must not send response body bytes")
        XCTAssertTrue(headTask.didFinishCalled)
        XCTAssertNil(headTask.failedError)

        // Non-GET/HEAD methods (POST, PUT, DELETE) are rejected with HTTP 405.
        for method in ["POST", "PUT", "DELETE"] {
            var req = URLRequest(url: APIReferenceResources.pageURL)
            req.httpMethod = method
            let task = MockURLSchemeTask(request: req)
            handler.webView(webView, start: task)
            let response = try XCTUnwrap(task.receivedResponse as? HTTPURLResponse, method)
            XCTAssertEqual(response.statusCode, 405, method)
            XCTAssertEqual(response.value(forHTTPHeaderField: "Allow"), "GET, HEAD", method)
            XCTAssertTrue(task.receivedData.isEmpty, method)
            XCTAssertTrue(task.didFinishCalled, method)
            XCTAssertNil(task.failedError, method)
        }

        // Missing file fails with URLError.fileDoesNotExist and sends no response.
        let missingReq = URLRequest(url: URL(string: "ganymede-reference://app/missing.html")!)
        let missingTask = MockURLSchemeTask(request: missingReq)
        handler.webView(webView, start: missingTask)
        XCTAssertNil(missingTask.receivedResponse)
        XCTAssertTrue(missingTask.receivedData.isEmpty)
        XCTAssertFalse(missingTask.didFinishCalled)
        XCTAssertEqual((missingTask.failedError as? URLError)?.code, .fileDoesNotExist)
    }

    // MARK: - Safe navigation policy

    func testNavigationPolicyKeepsBundledReferenceInWebViewAndBlocksOtherLocalPages() throws {
        let allowed = [
            APIReferenceResources.pageURL,
            APIReferenceResources.pageURL(page: "device"),
            APIReferenceResources.pageURL(page: "widgets", anchor: "widget-model"),
            APIReferenceResources.pageURL(anchor: "device-info-options"),
        ]
        for url in allowed {
            XCTAssertEqual(
                APIReferenceResources.navigationDecision(for: url, isLinkActivated: false, isMainFrame: true),
                .allow,
                url.absoluteString
            )
            XCTAssertEqual(
                APIReferenceResources.navigationDecision(for: url, isLinkActivated: true, isMainFrame: true),
                .allow,
                url.absoluteString
            )
            // Subframe loads are always rejected.
            XCTAssertEqual(
                APIReferenceResources.navigationDecision(for: url, isLinkActivated: false, isMainFrame: false),
                .cancel,
                "subframe \(url.absoluteString)"
            )
        }

        // Other bundled pages and wrong hosts/ports must not load in the reference view.
        for raw in [
            "ganymede-reference://app/index.html",
            "ganymede-reference://app/kernel.html",
            "ganymede-reference://app/assets/reference-1.js",
            "ganymede-reference://other/reference.html",
            "ganymede-reference://app:8888/reference.html",
        ] {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertEqual(
                APIReferenceResources.navigationDecision(for: url, isLinkActivated: true, isMainFrame: true),
                .cancel,
                raw
            )
        }

        // Internal WebKit about:blank is allowed only when not link-activated.
        let aboutBlank = URL(string: "about:blank")!
        XCTAssertEqual(
            APIReferenceResources.navigationDecision(for: aboutBlank, isLinkActivated: false, isMainFrame: true),
            .allow
        )
        XCTAssertEqual(
            APIReferenceResources.navigationDecision(for: aboutBlank, isLinkActivated: true, isMainFrame: true),
            .cancel
        )
        XCTAssertEqual(
            APIReferenceResources.navigationDecision(for: URL(string: "about:srcdoc")!, isLinkActivated: false, isMainFrame: true),
            .cancel
        )
    }

    func testNavigationPolicyOpensClickedExternalLinksAndRejectsUnsafeSchemes() throws {
        let external = [
            "https://ganymede-server.com/docs/cell-api/",
            "https://github.com/tlockney/ganymede-ui",
            "http://example.com/guide",
            "mailto:support@ganymede-server.com",
        ]
        for raw in external {
            let url = try XCTUnwrap(URL(string: raw))
            XCTAssertEqual(
                APIReferenceResources.navigationDecision(for: url, isLinkActivated: true, isMainFrame: true),
                .openExternally(url),
                raw
            )
            // Unclicked/scripted navigations must never pop open the external browser.
            XCTAssertEqual(
                APIReferenceResources.navigationDecision(for: url, isLinkActivated: false, isMainFrame: true),
                .cancel,
                "unclicked \(raw)"
            )
        }

        let blocked = [
            "javascript:alert(1)",
            "file:///etc/passwd",
            "data:text/html,<script>alert(1)</script>",
            "blob:ganymede-reference://app/00000000-0000-0000-0000-000000000000",
            "ganymede://run?path=/tmp/evil.ipynb",
            "ganymede://open?path=/tmp/a.ipynb",
            "ftp://example.com/file",
            "tel:+15551234567",
            "https://",
            "http://",
            "mailto:",
        ]
        for raw in blocked {
            let url = URL(string: raw)
            XCTAssertEqual(
                APIReferenceResources.navigationDecision(for: url, isLinkActivated: true, isMainFrame: true),
                .cancel,
                raw
            )
            XCTAssertEqual(
                APIReferenceResources.navigationDecision(for: url, isLinkActivated: false, isMainFrame: true),
                .cancel,
                "unclicked \(raw)"
            )
        }
        XCTAssertEqual(
            APIReferenceResources.navigationDecision(for: nil, isLinkActivated: true, isMainFrame: true),
            .cancel
        )
    }

    func testNewWindowPolicyHandlesTargetBlankExternalAndSamePageLinks() throws {
        let samePage = APIReferenceResources.pageURL(page: "widgets", anchor: "widget-model")
        XCTAssertEqual(
            APIReferenceResources.newWindowDecision(for: samePage, isLinkActivated: true),
            .loadInSelf(samePage)
        )
        XCTAssertEqual(
            APIReferenceResources.newWindowDecision(
                for: URL(string: "ganymede-reference://app/index.html")!,
                isLinkActivated: true
            ),
            .cancel
        )

        let docs = URL(string: "https://ganymede-server.com/docs/")!
        XCTAssertEqual(
            APIReferenceResources.newWindowDecision(for: docs, isLinkActivated: true),
            .openExternally(docs)
        )
        XCTAssertEqual(
            APIReferenceResources.newWindowDecision(for: docs, isLinkActivated: false),
            .cancel
        )

        for raw in ["javascript:alert(1)", "file:///etc/passwd", "ganymede://run?path=/tmp/a.ipynb"] {
            XCTAssertEqual(
                APIReferenceResources.newWindowDecision(for: URL(string: raw), isLinkActivated: true),
                .cancel,
                raw
            )
        }
    }

    // MARK: - Coordinator live delegate & termination wiring

    #if os(macOS)
    // Live WKWebView page loads and JS clicks run on macOS; GanymedeTests-iOS
    // executes hostless without a UIApplication, where launching an iOS
    // WebContent process hangs until idle exit.
    @MainActor
    func testCoordinatorDecidePolicyForAndCreateWebViewWithWiring() async throws {
        // Write a minimal interactive reference.html plus an index.html that
        // must remain blocked by the coordinator's navigation policy.
        let html = """
        <!doctype html>
        <html>
        <head><title>Ref</title></head>
        <body>
          <a id="ext-same" href="https://ganymede-server.com/docs/">Docs</a>
          <a id="ext-blank" href="https://ganymede-server.com/docs/blank" target="_blank">Blank</a>
          <a id="ref-blank" href="/reference.html?page=widgets" target="_blank">Widgets</a>
          <a id="blocked-index" href="/index.html">Index</a>
          <a id="blocked-file" href="file:///etc/passwd" target="_blank">File</a>
        </body>
        </html>
        """
        try Data(html.utf8).write(to: root.appendingPathComponent("reference.html"))
        try Data("<!doctype html><title>Index</title>".utf8)
            .write(to: root.appendingPathComponent("index.html"))

        var openedExternally: [URL] = []
        let coordinator = APIReferenceWebCoordinator(root: root) { openedExternally.append($0) }
        let webView = coordinator.makeWebView()
        webView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        coordinator.load(APIReferenceResources.pageURL, in: webView)

        let readyDeadline = Date().addingTimeInterval(10)
        while Date() < readyDeadline {
            if let title = try? await webView.evaluateJavaScript("document.title") as? String, title == "Ref" {
                break
            }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        let initialTitle = try await webView.evaluateJavaScript("document.title") as? String
        XCTAssertEqual(initialTitle, "Ref")

        // 1. Clicking an in-root /index.html link must be cancelled by decidePolicyFor.
        _ = try await webView.evaluateJavaScript("document.getElementById('blocked-index').click()")
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertEqual(webView.url?.path, APIReferenceResources.pagePath)
        let titleAfterBlocked = try await webView.evaluateJavaScript("document.title") as? String
        XCTAssertEqual(titleAfterBlocked, "Ref", "decidePolicyFor must cancel navigation to /index.html")
        XCTAssertTrue(openedExternally.isEmpty)

        // 2. Clicking an external https:// link (same frame) opens externally and keeps page loaded.
        _ = try await webView.evaluateJavaScript("document.getElementById('ext-same').click()")
        let extSameDeadline = Date().addingTimeInterval(5)
        while Date() < extSameDeadline, openedExternally.count < 1 {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertEqual(openedExternally, [URL(string: "https://ganymede-server.com/docs/")!])
        XCTAssertEqual(webView.url?.path, APIReferenceResources.pagePath)

        // 3. Clicking a target="_blank" external https:// link opens externally without navigating away.
        _ = try await webView.evaluateJavaScript("document.getElementById('ext-blank').click()")
        let extBlankDeadline = Date().addingTimeInterval(5)
        while Date() < extBlankDeadline, openedExternally.count < 2 {
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertEqual(
            openedExternally,
            [
                URL(string: "https://ganymede-server.com/docs/")!,
                URL(string: "https://ganymede-server.com/docs/blank")!,
            ]
        )

        // 4. Clicking a target="_blank" file:// link must NOT open externally or navigate.
        _ = try await webView.evaluateJavaScript("document.getElementById('blocked-file').click()")
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(openedExternally.count, 2)
        XCTAssertEqual(webView.url?.path, APIReferenceResources.pagePath)

        // 5. Clicking a target="_blank" bundled /reference.html?page=widgets link exercises
        // WKUIDelegate createWebViewWith -> loadInSelf inside the existing WebView.
        _ = try await webView.evaluateJavaScript("document.getElementById('ref-blank').click()")
        let widgetsDeadline = Date().addingTimeInterval(5)
        while Date() < widgetsDeadline {
            if webView.url?.absoluteString == "ganymede-reference://app/reference.html?page=widgets" {
                break
            }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertEqual(webView.url?.absoluteString, "ganymede-reference://app/reference.html?page=widgets")
    }
    #endif

    /// A new pick of the page the tab already shows loads it again (#1160):
    /// the page moves itself with `pushState`, so an unchanged URL does not
    /// mean the pick is on screen. The same token with the same URL does not.
    @MainActor
    func testCoordinatorReloadsTheSameURLOnlyForANewToken() {
        let url = APIReferenceResources.pageURL(page: "jupyter", anchor: "jupyter-table")
        let coordinator = APIReferenceWebCoordinator(root: root)
        let webView = SpyWebView(frame: .zero, configuration: WKWebViewConfiguration())

        coordinator.load(url, token: 0, in: webView)
        coordinator.load(url, token: 0, in: webView)
        XCTAssertEqual(webView.loadedRequests.map(\.url), [url], "same URL and token: one load")

        coordinator.load(url, token: 1, in: webView)
        XCTAssertEqual(webView.loadedRequests.map(\.url), [url, url], "a new token loads the same URL again")
    }

    @MainActor
    func testCoordinatorRecoveryURLAndTerminationHandling() {
        let deviceURL = APIReferenceResources.pageURL(page: "device")
        let widgetsURL = APIReferenceResources.pageURL(page: "widgets", anchor: "widget-model")

        // recoveryURL rejects about:blank and non-reference URLs.
        XCTAssertEqual(
            APIReferenceWebCoordinator.recoveryURL(currentURL: URL(string: "about:blank"), loadedURL: deviceURL),
            deviceURL
        )
        XCTAssertEqual(
            APIReferenceWebCoordinator.recoveryURL(currentURL: URL(string: "https://example.com"), loadedURL: nil),
            APIReferenceResources.pageURL
        )
        XCTAssertEqual(
            APIReferenceWebCoordinator.recoveryURL(currentURL: widgetsURL, loadedURL: deviceURL),
            widgetsURL
        )

        // Foreground termination reloads immediately and ignores about:blank.
        var backgrounded = false
        let coordinator = APIReferenceWebCoordinator(root: root, isBackgrounded: { backgrounded })
        let webView = SpyWebView(frame: .zero, configuration: WKWebViewConfiguration())
        coordinator.load(deviceURL, in: webView)
        webView.loadedRequests.removeAll()
        webView.stubbedURL = URL(string: "about:blank")

        coordinator.webViewWebContentProcessDidTerminate(webView)
        XCTAssertFalse(coordinator.needsReloadAfterTermination)
        XCTAssertEqual(webView.loadedRequests.map(\.url), [deviceURL])

        // Background termination defers reload until reloadIfTerminated() runs on foreground.
        backgrounded = true
        webView.loadedRequests.removeAll()
        webView.stubbedURL = widgetsURL
        coordinator.webViewWebContentProcessDidTerminate(webView)
        XCTAssertTrue(coordinator.needsReloadAfterTermination)
        XCTAssertTrue(webView.loadedRequests.isEmpty, "must not reload while backgrounded")

        backgrounded = false
        coordinator.reloadIfTerminated()
        XCTAssertFalse(coordinator.needsReloadAfterTermination)
        XCTAssertEqual(webView.loadedRequests.map(\.url), [widgetsURL])

        // Second reloadIfTerminated() is a no-op once recovered.
        coordinator.reloadIfTerminated()
        XCTAssertEqual(webView.loadedRequests.map(\.url), [widgetsURL])
    }

    @MainActor
    private func verifyForegroundNotificationReload(
        coordinator: APIReferenceWebCoordinator,
        setBackgrounded: (Bool) -> Void,
        postNotification: () -> Void
    ) async throws {
        let widgetsURL = APIReferenceResources.pageURL(page: "widgets")
        // Exercises makeWebView() delegate, scheme-handler, and ForegroundObserver
        // registration without launching a WebContent process (safe in hostless
        // GanymedeTests-iOS as well as macOS).
        let configuredWebView = coordinator.makeWebView()
        XCTAssertTrue(configuredWebView.navigationDelegate === coordinator)
        XCTAssertTrue(configuredWebView.uiDelegate === coordinator)
        XCTAssertTrue(
            configuredWebView.configuration.urlSchemeHandler(forURLScheme: APIReferenceResources.scheme)
                is APIReferenceSchemeHandler
        )

        let spy = SpyWebView(frame: .zero, configuration: WKWebViewConfiguration())
        spy.stubbedURL = widgetsURL
        defer { _ = configuredWebView }

        // Background termination defers reload until the foreground notification arrives.
        setBackgrounded(true)
        coordinator.webViewWebContentProcessDidTerminate(spy)
        XCTAssertTrue(coordinator.needsReloadAfterTermination)
        XCTAssertTrue(spy.loadedRequests.isEmpty, "must not reload while backgrounded")

        // Posting the foreground notification triggers the deferred reload via ForegroundObserver.
        setBackgrounded(false)
        postNotification()

        let reloadDeadline = Date().addingTimeInterval(5)
        while Date() < reloadDeadline, coordinator.needsReloadAfterTermination {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertFalse(coordinator.needsReloadAfterTermination)
        XCTAssertEqual(
            spy.loadedRequests.map(\.url),
            [widgetsURL],
            "foreground notification did not trigger deferred WebView reload"
        )
    }

    @MainActor
    func testForegroundObserverNotificationTriggersDeferredReloadAndUnregistersOnDeinit() async throws {
        let center = NotificationCenter()
        let name = Notification.Name("GanymedeAPIReferenceTestForeground")
        var backgrounded = false
        let coordinator = APIReferenceWebCoordinator(
            root: root,
            isBackgrounded: { backgrounded },
            notificationCenter: center,
            foregroundNotification: name
        )

        try await verifyForegroundNotificationReload(
            coordinator: coordinator,
            setBackgrounded: { backgrounded = $0 },
            postNotification: { center.post(name: name, object: nil) }
        )

        // Verify ForegroundObserver removes its token from the center on deinit.
        var fireCount = 0
        var observer: ForegroundObserver? = ForegroundObserver(name: name, center: center) {
            fireCount += 1
        }
        _ = observer
        center.post(name: name, object: nil)
        let fireDeadline = Date().addingTimeInterval(5)
        while Date() < fireDeadline, fireCount == 0 {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertEqual(fireCount, 1)

        observer = nil
        center.post(name: name, object: nil)
        try await Task.sleep(nanoseconds: 60_000_000)
        XCTAssertEqual(fireCount, 1, "ForegroundObserver must unregister on deinit")
    }

    #if os(iOS)
    @MainActor
    func testIOSDidBecomeActiveNotificationTriggersDeferredReload() async throws {
        var backgrounded = false
        // Uses production defaults (NotificationCenter.default + UIApplication.didBecomeActiveNotification).
        let coordinator = APIReferenceWebCoordinator(root: root, isBackgrounded: { backgrounded })
        try await verifyForegroundNotificationReload(
            coordinator: coordinator,
            setBackgrounded: { backgrounded = $0 },
            postNotification: {
                NotificationCenter.default.post(name: UIApplication.didBecomeActiveNotification, object: nil)
            }
        )
    }
    #endif

    // MARK: - iOS sheet / full-screen cover state machine

    #if os(iOS)
    /// Help › API Reference's focused value (#1159): equal within one scene, so
    /// the menu item re-renders only when the scene changes or the value goes
    /// nil, and unequal across scenes, so the item takes the focused scene's action.
    func testAPIReferenceActionEqualityFollowsSceneID() {
        let scene = UUID()
        let first = APIReferenceAction(id: scene) {}
        let second = APIReferenceAction(id: scene) {}
        let other = APIReferenceAction(id: UUID()) {}
        XCTAssertEqual(first, second)
        XCTAssertNotEqual(first, other)
    }
    #endif

    func testIOSSheetCoordinatorPreventsOverlappingSheetsAndClearsStalePendingFlags() {
        var state = IOSSheetCoordinator()
        XCTAssertTrue(state.rootAlertsEnabled(coverShown: false))
        XCTAssertEqual(state.grantPickerTarget(coverShown: false), .root)

        // Open API Reference -> press ⌘, (requestSettings): closes API Reference, queues Settings.
        state.requestAPIReference(coverShown: false)
        XCTAssertTrue(state.apiReference)
        XCTAssertFalse(state.settings)
        XCTAssertFalse(state.rootAlertsEnabled(coverShown: false))
        XCTAssertEqual(state.grantPickerTarget(coverShown: false), .apiReference)

        state.requestSettings(coverShown: false)
        XCTAssertFalse(state.apiReference)
        XCTAssertFalse(state.settings, "must wait for UIKit dismiss before presenting Settings")
        XCTAssertTrue(state.dismissingAPIReference)
        XCTAssertTrue(state.pendingSettings)
        XCTAssertFalse(state.pendingAPIReference)

        // Repeated requestSettings while API Reference is still dismissing must stay queued.
        state.requestSettings(coverShown: false)
        XCTAssertFalse(state.settings, "repeated requestSettings must not collide with in-flight dismissal")
        XCTAssertTrue(state.dismissingAPIReference)
        XCTAssertTrue(state.pendingSettings)

        state.apiReferenceDismissed(coverShown: false)
        XCTAssertTrue(state.settings)
        XCTAssertFalse(state.dismissingAPIReference)
        XCTAssertFalse(state.pendingSettings)
        XCTAssertEqual(state.grantPickerTarget(coverShown: false), .settings)

        // Open Settings -> Help › API Reference: closes Settings, queues API Reference.
        state.requestAPIReference(coverShown: false)
        XCTAssertFalse(state.settings)
        XCTAssertFalse(state.apiReference)
        XCTAssertTrue(state.dismissingSettings)
        XCTAssertTrue(state.pendingAPIReference)
        XCTAssertFalse(state.pendingSettings)

        // Repeated requestAPIReference while Settings is still dismissing must stay queued.
        state.requestAPIReference(coverShown: false)
        XCTAssertFalse(state.apiReference, "repeated requestAPIReference must not collide with in-flight dismissal")
        XCTAssertTrue(state.dismissingSettings)
        XCTAssertTrue(state.pendingAPIReference)

        state.settingsDismissed(coverShown: false)
        XCTAssertTrue(state.apiReference)
        XCTAssertFalse(state.dismissingSettings)
        XCTAssertFalse(state.pendingAPIReference)

        // Opposite transition before onDismiss clears stale pendingSettings and waits for dismiss.
        state.requestSettings(coverShown: false)
        XCTAssertTrue(state.dismissingAPIReference)
        XCTAssertTrue(state.pendingSettings)
        state.requestAPIReference(coverShown: false)
        XCTAssertFalse(state.pendingSettings, "requestAPIReference must clear stale pendingSettings")
        XCTAssertTrue(state.pendingAPIReference)
        XCTAssertFalse(state.apiReference, "must wait for API Reference dismissal to finish before re-presenting")
        state.apiReferenceDismissed(coverShown: false)
        XCTAssertTrue(state.apiReference)
        XCTAssertFalse(state.settings, "stale Settings sheet must not present after dismiss")
        XCTAssertFalse(state.dismissingAPIReference)
        state.dismissAPIReference()
        XCTAssertTrue(state.dismissingAPIReference)
        state.apiReferenceDismissed(coverShown: false)
        XCTAssertFalse(state.apiReference)
        XCTAssertFalse(state.dismissingAPIReference)

        // Symmetric reverse: Settings -> requestAPIReference -> requestSettings before onDismiss.
        state.requestSettings(coverShown: false)
        XCTAssertTrue(state.settings)
        state.requestAPIReference(coverShown: false)
        XCTAssertTrue(state.dismissingSettings)
        XCTAssertTrue(state.pendingAPIReference)
        state.requestSettings(coverShown: false)
        XCTAssertFalse(state.pendingAPIReference, "requestSettings must clear stale pendingAPIReference")
        XCTAssertTrue(state.pendingSettings)
        XCTAssertFalse(state.settings, "must wait for Settings dismissal to finish before re-presenting")
        state.settingsDismissed(coverShown: false)
        XCTAssertTrue(state.settings)
        XCTAssertFalse(state.apiReference)
        XCTAssertFalse(state.dismissingSettings)

        // Done-button dismissal followed by immediate request stays queued until onDismiss.
        state.dismissSettings()
        XCTAssertFalse(state.settings)
        XCTAssertTrue(state.dismissingSettings)
        state.requestAPIReference(coverShown: false)
        XCTAssertFalse(state.apiReference)
        XCTAssertTrue(state.pendingAPIReference)
        state.settingsDismissed(coverShown: false)
        XCTAssertTrue(state.apiReference)
        state.dismissAPIReference()
        XCTAssertTrue(state.dismissingAPIReference)
        state.requestSettings(coverShown: false)
        XCTAssertFalse(state.settings)
        XCTAssertTrue(state.pendingSettings)
        state.apiReferenceDismissed(coverShown: false)
        XCTAssertTrue(state.settings)
        state.dismissSettings()
        state.settingsDismissed(coverShown: false)

        // Full-screen cover guards: neither sheet opens behind a cover and root alerts stay off.
        state.requestAPIReference(coverShown: true)
        XCTAssertFalse(state.apiReference)
        XCTAssertFalse(state.pendingAPIReference)
        state.requestSettings(coverShown: true)
        XCTAssertFalse(state.settings)
        XCTAssertFalse(state.pendingSettings)
        XCTAssertFalse(state.rootAlertsEnabled(coverShown: true))
        XCTAssertEqual(state.grantPickerTarget(coverShown: true), .cover)

        // Cover requests clear already-dirty pending flags in all four combinations.
        state.requestAPIReference(coverShown: false)
        state.requestSettings(coverShown: false)
        XCTAssertTrue(state.pendingSettings)
        state.requestSettings(coverShown: true)
        XCTAssertFalse(state.pendingSettings, "requestSettings(coverShown: true) must clear dirty pendingSettings")
        XCTAssertFalse(state.settings)
        state.apiReferenceDismissed(coverShown: false)
        XCTAssertFalse(state.settings)

        state.requestAPIReference(coverShown: false)
        state.requestSettings(coverShown: false)
        XCTAssertTrue(state.pendingSettings)
        state.requestAPIReference(coverShown: true)
        XCTAssertFalse(state.pendingSettings, "requestAPIReference(coverShown: true) must clear dirty pendingSettings")
        XCTAssertFalse(state.pendingAPIReference)
        state.apiReferenceDismissed(coverShown: false)
        XCTAssertFalse(state.settings)
        XCTAssertFalse(state.apiReference)

        state.requestSettings(coverShown: false)
        state.requestAPIReference(coverShown: false)
        XCTAssertTrue(state.pendingAPIReference)
        state.requestAPIReference(coverShown: true)
        XCTAssertFalse(state.pendingAPIReference, "requestAPIReference(coverShown: true) must clear dirty pendingAPIReference")
        XCTAssertFalse(state.apiReference)
        state.settingsDismissed(coverShown: false)
        XCTAssertFalse(state.apiReference)

        state.requestSettings(coverShown: false)
        state.requestAPIReference(coverShown: false)
        XCTAssertTrue(state.pendingAPIReference)
        state.requestSettings(coverShown: true)
        XCTAssertFalse(state.pendingAPIReference, "requestSettings(coverShown: true) must clear dirty pendingAPIReference")
        XCTAssertFalse(state.pendingSettings)
        state.settingsDismissed(coverShown: false)
        XCTAssertFalse(state.settings)
        XCTAssertFalse(state.apiReference)

        // Pending transition dropped if a cover appeared before onDismiss completed (both directions).
        state.requestSettings(coverShown: false)
        state.requestAPIReference(coverShown: false)
        XCTAssertTrue(state.pendingAPIReference)
        state.settingsDismissed(coverShown: true)
        XCTAssertFalse(state.apiReference)
        XCTAssertFalse(state.pendingAPIReference)
        XCTAssertFalse(state.dismissingSettings)

        state.requestAPIReference(coverShown: false)
        state.requestSettings(coverShown: false)
        XCTAssertTrue(state.pendingSettings)
        state.apiReferenceDismissed(coverShown: true)
        XCTAssertFalse(state.settings)
        XCTAssertFalse(state.pendingSettings)
        XCTAssertFalse(state.dismissingAPIReference)
    }

    func testIOSSheetCoordinatorIdleDismissLeavesFlagsCleanAndDoesNotBlockPresentation() {
        // Calling dismissSettings() when idle must not arm dismissingSettings or block later presentations.
        var idleSettings = IOSSheetCoordinator()
        idleSettings.dismissSettings()
        XCTAssertFalse(idleSettings.settings)
        XCTAssertFalse(idleSettings.dismissingSettings, "idle dismissSettings must leave dismissingSettings clean")
        XCTAssertFalse(idleSettings.apiReference)
        XCTAssertFalse(idleSettings.dismissingAPIReference)
        XCTAssertFalse(idleSettings.pendingSettings)
        XCTAssertFalse(idleSettings.pendingAPIReference)

        idleSettings.requestSettings(coverShown: false)
        XCTAssertTrue(idleSettings.settings, "idle dismissSettings must not block subsequent requestSettings")
        XCTAssertFalse(idleSettings.pendingSettings)
        XCTAssertFalse(idleSettings.dismissingSettings)

        idleSettings.dismissSettings()
        idleSettings.settingsDismissed(coverShown: false)
        idleSettings.dismissSettings()
        XCTAssertFalse(idleSettings.dismissingSettings, "repeated idle dismissSettings after dismissal must stay clean")
        idleSettings.requestAPIReference(coverShown: false)
        XCTAssertTrue(idleSettings.apiReference, "idle dismissSettings must not block subsequent requestAPIReference")
        XCTAssertFalse(idleSettings.pendingAPIReference)

        // Calling dismissSettings() while only API Reference is open leaves API Reference active and flags clean.
        idleSettings.dismissSettings()
        XCTAssertTrue(idleSettings.apiReference)
        XCTAssertFalse(idleSettings.settings)
        XCTAssertFalse(idleSettings.dismissingSettings)
        XCTAssertFalse(idleSettings.dismissingAPIReference)

        // Calling dismissAPIReference() when idle must not arm dismissingAPIReference or block later presentations.
        var idleAPIReference = IOSSheetCoordinator()
        idleAPIReference.dismissAPIReference()
        XCTAssertFalse(idleAPIReference.apiReference)
        XCTAssertFalse(idleAPIReference.dismissingAPIReference, "idle dismissAPIReference must leave dismissingAPIReference clean")
        XCTAssertFalse(idleAPIReference.settings)
        XCTAssertFalse(idleAPIReference.dismissingSettings)
        XCTAssertFalse(idleAPIReference.pendingSettings)
        XCTAssertFalse(idleAPIReference.pendingAPIReference)

        idleAPIReference.requestAPIReference(coverShown: false)
        XCTAssertTrue(idleAPIReference.apiReference, "idle dismissAPIReference must not block subsequent requestAPIReference")
        XCTAssertFalse(idleAPIReference.pendingAPIReference)
        XCTAssertFalse(idleAPIReference.dismissingAPIReference)

        idleAPIReference.dismissAPIReference()
        idleAPIReference.apiReferenceDismissed(coverShown: false)
        idleAPIReference.dismissAPIReference()
        XCTAssertFalse(idleAPIReference.dismissingAPIReference, "repeated idle dismissAPIReference after dismissal must stay clean")
        idleAPIReference.requestSettings(coverShown: false)
        XCTAssertTrue(idleAPIReference.settings, "idle dismissAPIReference must not block subsequent requestSettings")
        XCTAssertFalse(idleAPIReference.pendingSettings)

        // Calling dismissAPIReference() while only Settings is open leaves Settings active and flags clean.
        idleAPIReference.dismissAPIReference()
        XCTAssertTrue(idleAPIReference.settings)
        XCTAssertFalse(idleAPIReference.apiReference)
        XCTAssertFalse(idleAPIReference.dismissingAPIReference)
        XCTAssertFalse(idleAPIReference.dismissingSettings)
    }

    func testIOSSheetCoordinatorIgnoresOutOfOrderDismissWhileOppositeSheetIsDismissingOrPresented() {
        // 1. Out-of-order settingsDismissed while API Reference is still dismissing must not present Settings early.
        var dismissingAPI = IOSSheetCoordinator()
        dismissingAPI.requestAPIReference(coverShown: false)
        dismissingAPI.requestSettings(coverShown: false)
        XCTAssertTrue(dismissingAPI.dismissingAPIReference)
        XCTAssertTrue(dismissingAPI.pendingSettings)
        XCTAssertFalse(dismissingAPI.settings)
        XCTAssertFalse(dismissingAPI.apiReference)

        dismissingAPI.settingsDismissed(coverShown: false)
        XCTAssertFalse(dismissingAPI.settings, "out-of-order settingsDismissed must not present Settings while API Reference is dismissing")
        XCTAssertFalse(dismissingAPI.apiReference)
        XCTAssertTrue(dismissingAPI.dismissingAPIReference)
        XCTAssertTrue(dismissingAPI.pendingSettings, "pendingSettings must stay queued until API Reference finishes dismissing")

        dismissingAPI.apiReferenceDismissed(coverShown: false)
        XCTAssertTrue(dismissingAPI.settings)
        XCTAssertFalse(dismissingAPI.dismissingAPIReference)
        XCTAssertFalse(dismissingAPI.pendingSettings)

        // 2. Out-of-order apiReferenceDismissed while Settings is still dismissing must not present API Reference early.
        var dismissingSettings = IOSSheetCoordinator()
        dismissingSettings.requestSettings(coverShown: false)
        dismissingSettings.requestAPIReference(coverShown: false)
        XCTAssertTrue(dismissingSettings.dismissingSettings)
        XCTAssertTrue(dismissingSettings.pendingAPIReference)
        XCTAssertFalse(dismissingSettings.settings)
        XCTAssertFalse(dismissingSettings.apiReference)

        dismissingSettings.apiReferenceDismissed(coverShown: false)
        XCTAssertFalse(dismissingSettings.apiReference, "out-of-order apiReferenceDismissed must not present API Reference while Settings is dismissing")
        XCTAssertFalse(dismissingSettings.settings)
        XCTAssertTrue(dismissingSettings.dismissingSettings)
        XCTAssertTrue(dismissingSettings.pendingAPIReference, "pendingAPIReference must stay queued until Settings finishes dismissing")

        dismissingSettings.settingsDismissed(coverShown: false)
        XCTAssertTrue(dismissingSettings.apiReference)
        XCTAssertFalse(dismissingSettings.dismissingSettings)
        XCTAssertFalse(dismissingSettings.pendingAPIReference)

        // 3. Out-of-order settingsDismissed while API Reference is presented must not overlap sheets.
        var presentingAPI = IOSSheetCoordinator()
        presentingAPI.requestAPIReference(coverShown: false)
        presentingAPI.pendingSettings = true
        presentingAPI.settingsDismissed(coverShown: false)
        XCTAssertTrue(presentingAPI.apiReference)
        XCTAssertFalse(presentingAPI.settings, "out-of-order settingsDismissed must not present Settings while API Reference is presented")
        XCTAssertTrue(presentingAPI.pendingSettings)
        XCTAssertFalse(presentingAPI.dismissingSettings)

        presentingAPI.dismissAPIReference()
        presentingAPI.apiReferenceDismissed(coverShown: false)
        XCTAssertFalse(presentingAPI.apiReference)
        XCTAssertTrue(presentingAPI.settings)
        XCTAssertFalse(presentingAPI.pendingSettings)

        // 4. Out-of-order apiReferenceDismissed while Settings is presented must not overlap sheets.
        var presentingSettings = IOSSheetCoordinator()
        presentingSettings.requestSettings(coverShown: false)
        presentingSettings.pendingAPIReference = true
        presentingSettings.apiReferenceDismissed(coverShown: false)
        XCTAssertTrue(presentingSettings.settings)
        XCTAssertFalse(presentingSettings.apiReference, "out-of-order apiReferenceDismissed must not present API Reference while Settings is presented")
        XCTAssertTrue(presentingSettings.pendingAPIReference)
        XCTAssertFalse(presentingSettings.dismissingAPIReference)

        presentingSettings.dismissSettings()
        presentingSettings.settingsDismissed(coverShown: false)
        XCTAssertFalse(presentingSettings.settings)
        XCTAssertTrue(presentingSettings.apiReference)
        XCTAssertFalse(presentingSettings.pendingAPIReference)
    }

    // MARK: - Theme sync bridge

    func testAppThemeBridgeScriptsIncludeCuratedThemeAndAppearance() {
        let nordDark = AppThemeSetting(theme: "nord", appearance: .dark)
        let pageScript = AppTheme.pageScript(for: nordDark)
        XCTAssertTrue(pageScript.source.contains("\"theme\":\"nord\""))
        XCTAssertTrue(pageScript.source.contains("\"appearance\":\"dark\""))

        let update = AppTheme.updateScript(for: AppThemeSetting(theme: "solarized", appearance: .light))
        XCTAssertTrue(update.contains("window.ganymedeSetTheme?."))
        XCTAssertTrue(update.contains("\"theme\":\"solarized\""))
        XCTAssertTrue(update.contains("\"appearance\":\"light\""))
    }

    // MARK: - Live offline WKWebView verification (macOS)

    #if os(macOS)
    @MainActor
    func testOfflineWebViewRendersBundledReferenceAndSyncsThemeLive() async throws {
        let buildWeb = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // GanymedeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // apple
            .appendingPathComponent("build/web", isDirectory: true)
        guard APIReferenceResources.isAvailable(in: buildWeb) else {
            throw XCTSkip("apple/build/web/reference.html not built yet")
        }

        let suiteName = "ganymede.api-ref-test.\(UUID().uuidString)"
        let testDefaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let catalog = try ThemeTestSupport.loadCatalog()
        let testStore = ThemeStore(
            defaults: testDefaults,
            catalog: catalog,
            updatesGlobalSnapshot: true
        )
        defer {
            testDefaults.removePersistentDomain(forName: suiteName)
            AppTheme.setThemeSnapshot(ThemeStore.shared.currentTheme)
            ThemeStore.shared.applyAppearance()
        }
        testStore.setting = AppThemeSetting(theme: "ganymede", appearance: .light)

        let coordinator = APIReferenceWebCoordinator(root: buildWeb, themeStore: testStore)
        let webView = coordinator.makeWebView()
        webView.frame = NSRect(x: 0, y: 0, width: 960, height: 720)
        coordinator.load(APIReferenceResources.pageURL, in: webView)

        // Wait for reference.html's module script to render the bundled device reference offline.
        let deadline = Date().addingTimeInterval(15)
        var headingText: String?
        while Date() < deadline {
            if let text = try? await webView.evaluateJavaScript(
                "document.querySelector('#reference-root .ref-content h1')?.textContent ?? ''"
            ) as? String, !text.isEmpty {
                headingText = text
                break
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let renderedHeading = try XCTUnwrap(headingText, "reference.html did not render offline in WKWebView")
        XCTAssertTrue(
            renderedHeading.lowercased().contains("reference"),
            "unexpected rendered heading: \(renderedHeading)"
        )

        // Drive live #1003 theme + appearance updates through ThemeStore.setting
        // so `observeAppTheme` wiring in APIReferenceWebCoordinator is proven end to end.
        testStore.setting = AppThemeSetting(theme: "nord", appearance: .dark)
        let nordDeadline = Date().addingTimeInterval(5)
        var nordTheme: String?
        var nordScheme: String?
        var nordBg: String?
        while Date() < nordDeadline {
            nordTheme = try? await webView.evaluateJavaScript("document.documentElement.dataset.appTheme") as? String
            nordScheme = try? await webView.evaluateJavaScript("document.documentElement.dataset.theme") as? String
            nordBg = try? await webView.evaluateJavaScript(
                "document.documentElement.style.getPropertyValue('--window-bg')"
            ) as? String
            if nordTheme == "nord" && nordScheme == "dark" && !(nordBg ?? "").isEmpty {
                break
            }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertEqual(nordTheme, "nord")
        XCTAssertEqual(nordScheme, "dark")
        XCTAssertFalse((nordBg ?? "").isEmpty)

        testStore.setting = AppThemeSetting(theme: "solarized", appearance: .light)
        let solarizedDeadline = Date().addingTimeInterval(5)
        var solarizedTheme: String?
        var solarizedScheme: String?
        var solarizedBg: String?
        while Date() < solarizedDeadline {
            solarizedTheme = try? await webView.evaluateJavaScript("document.documentElement.dataset.appTheme") as? String
            solarizedScheme = try? await webView.evaluateJavaScript("document.documentElement.dataset.theme") as? String
            solarizedBg = try? await webView.evaluateJavaScript(
                "document.documentElement.style.getPropertyValue('--window-bg')"
            ) as? String
            if solarizedTheme == "solarized" && solarizedScheme == "light" && solarizedBg != nordBg {
                break
            }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTAssertEqual(solarizedTheme, "solarized")
        XCTAssertEqual(solarizedScheme, "light")
        XCTAssertNotEqual(solarizedBg, nordBg)
    }
    #endif
}

// MARK: - Test doubles

private final class MockURLSchemeTask: NSObject, WKURLSchemeTask {
    let request: URLRequest
    var receivedResponse: URLResponse?
    var receivedData = Data()
    var didFinishCalled = false
    var failedError: Error?

    init(request: URLRequest) {
        self.request = request
    }

    func didReceive(_ response: URLResponse) {
        receivedResponse = response
    }

    func didReceive(_ data: Data) {
        receivedData.append(data)
    }

    func didFinish() {
        didFinishCalled = true
    }

    func didFailWithError(_ error: Error) {
        failedError = error
    }
}

private final class SpyWebView: WKWebView {
    var loadedRequests: [URLRequest] = []
    var stubbedURL: URL?

    override var url: URL? { stubbedURL ?? super.url }

    @discardableResult
    override func load(_ request: URLRequest) -> WKNavigation? {
        loadedRequests.append(request)
        return nil
    }
}
