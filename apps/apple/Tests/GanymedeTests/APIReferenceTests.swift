#if os(iOS)
import UIKit
#endif
import WebKit
import XCTest

/// Offline cell API reference resource resolution, URL builder, safe navigation
/// policy, scheme handler, sheet coordination, and live offline WebView rendering (#423).
final class APIReferenceTests: XCTestCase {
    private var root: URL!

    /// The hops between the tab hosts, the reference view and its web view's
    /// coordinator (#1186). Each is one line that could go without any
    /// behaviour test failing, and Insert would silently stay disabled, so
    /// the sources are checked for them.
    func testReferenceExampleWiringReachesTheCoordinator() throws {
        let sourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/Ganymede", isDirectory: true)
        func source(_ path: String) throws -> String {
            try String(contentsOf: sourcesDir.appendingPathComponent(path), encoding: .utf8)
        }

        let macHost = try source("Tabs/WorkspaceTabHost.swift")
        XCTAssertTrue(macHost.contains("let insertion = controller.referenceExampleInsertion"))
        XCTAssertTrue(macHost.contains("insertTarget: insertion.insertTarget"))
        XCTAssertTrue(macHost.contains("onInserted: insertion.onInserted"))

        let iPadHost = try source("Touch/IPadTabHost.swift")
        XCTAssertTrue(iPadHost.contains("insertTarget: tabStore.referenceExampleInsertion.insertTarget"))
        XCTAssertTrue(iPadHost.contains("prepareInsert: tabStore.referenceExampleInsertion.prepareInsert"))
        XCTAssertTrue(iPadHost.contains("onInserted: tabStore.referenceExampleInsertion.onInserted"))

        let reference = try source("APIReference.swift")
        // The reference's own window inserts into a notebook window (#1211).
        XCTAssertTrue(reference.contains("insertTarget: { WorkspaceTabs.referenceWindowInsertion()?.controller.referenceInsertPage() }"))
        XCTAssertTrue(reference.contains("onInserted: { WorkspaceTabs.showReferenceWindowInsertion() }"))
        XCTAssertTrue(
            reference.contains("let insertEnabled = insertTarget.map { $0() != nil } ?? false"),
            "APIReferenceView must enable Insert from its target"
        )
        let configure = """
        context.coordinator.configure(
                    insertEnabled: insertEnabled,
                    insertTarget: insertTarget,
                    prepareInsert: prepareInsert,
                    onInserted: onInserted
                )
        """
        // make and update, on each of macOS and iOS.
        XCTAssertEqual(reference.components(separatedBy: configure).count - 1, 4)
        XCTAssertTrue(reference.contains(
            "static func dismantleNSView(_ view: WKWebView, coordinator: APIReferenceWebCoordinator) {\n        coordinator.teardown()"
        ))
        XCTAssertTrue(reference.contains(
            "static func dismantleUIView(_ view: WKWebView, coordinator: APIReferenceWebCoordinator) {\n        coordinator.teardown()"
        ))

        // The browsed location (#1180): the hosts record it on the tab, the
        // view passes it down, and every representable hands it to the
        // coordinator (make and update, on macOS and iOS).
        XCTAssertTrue(macHost.contains("onLocationChange: { tab.recordLocation(page: $0, anchor: $1) }"))
        XCTAssertTrue(iPadHost.contains("onLocationChange: { tab.recordLocation(page: $0, anchor: $1) }"))
        XCTAssertTrue(reference.contains("onLocationChange: onLocationChange,\n"))
        XCTAssertEqual(
            reference.components(separatedBy: "context.coordinator.onLocationChange = onLocationChange").count - 1,
            4
        )
    }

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

    /// The inverse of the builder (#1180): the page and heading a URL shows.
    func testLocationOfAReferenceURLReadsPageAndAnchor() throws {
        typealias Location = APIReferenceResources.Location
        func location(_ string: String) -> Location? {
            URL(string: string).flatMap(APIReferenceResources.location(of:))
        }
        XCTAssertEqual(location("ganymede-reference://app/reference.html"), Location(page: nil, anchor: nil), "the start page")
        XCTAssertEqual(location("ganymede-reference://app/reference.html?page=device"), Location(page: "device", anchor: nil))
        XCTAssertEqual(
            location("ganymede-reference://app/reference.html?page=widgets#widget-model"),
            Location(page: "widgets", anchor: "widget-model")
        )
        XCTAssertEqual(
            location("ganymede-reference://app/reference.html#widget-model"),
            Location(page: nil, anchor: "widget-model")
        )
        XCTAssertEqual(
            location("ganymede-reference://app/reference.html?page=api%2Fthreads#a%20b%C3%A9"),
            Location(page: "api/threads", anchor: "a bé"),
            "percent-encoding is decoded, as the builder encodes it"
        )
        XCTAssertEqual(location("ganymede-reference://app/reference.html?page=&other=1#"), Location(page: nil, anchor: nil))

        // Round trip through the builder.
        for (page, anchor) in [(nil, nil), ("device", nil), ("widgets", "widget-model"), ("api/threads", "a bé"), (nil, "top")] as [(String?, String?)] {
            let url = APIReferenceResources.pageURL(page: page, anchor: anchor)
            XCTAssertEqual(APIReferenceResources.location(of: url), Location(page: page, anchor: anchor), url.absoluteString)
        }

        // Anything that is not the bundled reference page is ignored.
        XCTAssertNil(location("https://example.com/reference.html?page=device"))
        XCTAssertNil(location("about:blank"))
        XCTAssertNil(location("ganymede-reference://other/reference.html?page=device"))
        XCTAssertNil(location("ganymede-reference://app/other.html?page=device"))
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

    /// A location the page reports reaches the hook, and the re-render that
    /// follows (the URL built from it, the same token) is not a reload
    /// (#1180); a later pick, with a new token, still navigates.
    @MainActor
    func testCoordinatorReportsALocationWithoutReloadingForTheRerender() {
        let coordinator = APIReferenceWebCoordinator(root: root)
        let webView = SpyWebView(frame: .zero, configuration: WKWebViewConfiguration())
        var reported: [APIReferenceResources.Location] = []
        coordinator.onLocationChange = { reported.append(.init(page: $0, anchor: $1)) }

        let picked = APIReferenceResources.pageURL(page: "jupyter", anchor: "jupyter-table")
        coordinator.load(picked, token: 3, in: webView)
        XCTAssertEqual(webView.loadedRequests.count, 1)

        // The user browses: the page pushes a new location.
        coordinator.reportLocation(of: APIReferenceResources.pageURL(page: "device", anchor: "device-info"))
        XCTAssertEqual(reported, [.init(page: "device", anchor: "device-info")])

        // SwiftUI re-renders with the tab's page and anchor, same token.
        let rerender = APIReferenceResources.pageURL(page: "device", anchor: "device-info")
        coordinator.load(rerender, token: 3, in: webView)
        XCTAssertEqual(webView.loadedRequests.count, 1, "the re-render is a no-op")

        // A pick of the page the tab now shows carries a new token.
        coordinator.load(rerender, token: 4, in: webView)
        XCTAssertEqual(webView.loadedRequests.map(\.url), [picked, rerender])

        // Browsing back to the start page reports nils, and is not a reload.
        coordinator.reportLocation(of: APIReferenceResources.pageURL)
        XCTAssertEqual(reported.last, .init(page: nil, anchor: nil))
        coordinator.load(APIReferenceResources.pageURL(), token: 4, in: webView)
        XCTAssertEqual(webView.loadedRequests.count, 2)

        // A URL that isn't the reference page is not a location.
        coordinator.reportLocation(of: URL(string: "https://example.com/"))
        coordinator.reportLocation(of: nil)
        XCTAssertEqual(reported.count, 2)
    }

    /// A view that doesn't record locations (the dedicated window, iPhone, a
    /// second iPad scene) keeps asking for its fixed URL: browsing must not
    /// move `loadedURL`, or the next re-render would reload the start page
    /// (#1180).
    @MainActor
    func testCoordinatorWithoutAHookDoesNotReloadAfterBrowsing() {
        let coordinator = APIReferenceWebCoordinator(root: root)
        let webView = SpyWebView(frame: .zero, configuration: WKWebViewConfiguration())
        let start = APIReferenceResources.pageURL()

        coordinator.load(start, token: 0, in: webView)
        coordinator.reportLocation(of: APIReferenceResources.pageURL(page: "device", anchor: "device-info"))
        XCTAssertEqual(coordinator.loadedURL, start)

        coordinator.load(start, token: 0, in: webView)
        XCTAssertEqual(webView.loadedRequests.map(\.url), [start], "no second request after browsing")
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

    func testIOSSheetCoordinatorQueuesSettingsUntilDismissAndDropsItBehindACover() {
        var state = IOSSheetCoordinator()
        XCTAssertTrue(state.rootAlertsEnabled(coverShown: false))
        XCTAssertEqual(state.grantPickerTarget(coverShown: false), .root)

        // Idle dismisses leave the flags clean and don't block presentation.
        state.dismissSettings()
        XCTAssertFalse(state.settings)
        XCTAssertFalse(state.dismissingSettings)
        state.requestSettings(coverShown: false)
        XCTAssertTrue(state.settings)
        XCTAssertEqual(state.grantPickerTarget(coverShown: false), .settings)
        XCTAssertFalse(state.rootAlertsEnabled(coverShown: false))

        // A Done-button dismissal queues a request made before onDismiss runs.
        state.dismissSettings()
        XCTAssertFalse(state.settings)
        XCTAssertTrue(state.dismissingSettings)
        state.requestSettings(coverShown: false)
        XCTAssertFalse(state.settings, "must wait for UIKit dismiss before presenting again")
        XCTAssertTrue(state.pendingSettings)
        state.settingsDismissed(coverShown: false)
        XCTAssertTrue(state.settings)
        XCTAssertFalse(state.dismissingSettings)
        XCTAssertFalse(state.pendingSettings)

        // A cover clears the pending request and keeps the sheet closed.
        state.dismissSettings()
        state.requestSettings(coverShown: false)
        XCTAssertTrue(state.pendingSettings)
        state.requestSettings(coverShown: true)
        XCTAssertFalse(state.pendingSettings)
        XCTAssertFalse(state.settings)
        state.settingsDismissed(coverShown: false)
        XCTAssertFalse(state.settings, "the cover dropped the pending Settings")
        XCTAssertFalse(state.rootAlertsEnabled(coverShown: true))
        XCTAssertEqual(state.grantPickerTarget(coverShown: true), .cover)
    }

    /// After the iPhone's reference inserts an example (#1211), the notebook
    /// that took it shows: the screens over it go, and a reference opened
    /// from the list pushes the notebook.
    func testPhoneInsertShowsTheNotebook() {
        XCTAssertEqual(phonePathAfterReferenceInsert([.notebook, .reference(page: nil, anchor: nil)]), [.notebook])
        XCTAssertEqual(
            phonePathAfterReferenceInsert([.notebook, .referenceIndex, .reference(page: "jupyter", anchor: nil)]),
            [.notebook]
        )
        XCTAssertEqual(phonePathAfterReferenceInsert([.referenceIndex, .reference(page: "jupyter", anchor: nil)]), [.notebook])
        XCTAssertEqual(phonePathAfterReferenceInsert([]), [.notebook])
    }

    /// The iPhone's reference passes its notebook as the Insert target
    /// (#1211): the page the list's notebook screen shows, when it takes one.
    func testPhoneReferenceWiresInsertToItsNotebook() throws {
        let content = try String(
            contentsOf: URL(fileURLWithPath: #filePath)
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .deletingLastPathComponent()
                .appendingPathComponent("Sources/Ganymede/ContentView.swift"),
            encoding: .utf8
        )
        XCTAssertTrue(content.contains("insertTarget: { pageModel.state.takesReferenceExample ? pageModel : nil }"))
        XCTAssertTrue(content.contains("onInserted: { phonePath = phonePathAfterReferenceInsert(phonePath) }"))
    }

    func testPhoneReferencePushAppendsOnceAndKeepsATopReference() {
        XCTAssertEqual(
            phonePathAfterOpeningReference([]),
            [.reference(page: nil, anchor: nil)]
        )
        XCTAssertEqual(
            phonePathAfterOpeningReference([.notebook]),
            [.notebook, .reference(page: nil, anchor: nil)]
        )

        // Help or Settings while a reference page shows keeps that screen.
        let showing: [PhoneScreen] = [
            .notebook, .referenceIndex,
            .reference(page: "jupyter", anchor: "jupyter-display-obj-options"),
        ]
        XCTAssertEqual(phonePathAfterOpeningReference(showing), showing)
    }

    /// A parked page returns to the notebook screen only when nothing covers
    /// it and there is a view to hold it (#1209).
    func testPhonePageRehostsOnlyWhenParkedUncoveredAndHosted() {
        XCTAssertTrue(phonePageShouldRehost(parked: true, coveredByReference: false, hostInWindow: true))
        XCTAssertFalse(phonePageShouldRehost(parked: false, coveredByReference: false, hostInWindow: true))
        XCTAssertFalse(phonePageShouldRehost(parked: true, coveredByReference: true, hostInWindow: true))
        // A host out of a window (the covered screen's views) would suspend it.
        XCTAssertFalse(phonePageShouldRehost(parked: true, coveredByReference: false, hostInWindow: false))
    }

    /// The covered flag is sticky (#1209): a plain park (the server's start
    /// reloads the page while a reference still covers it) must not clear it;
    /// only a rehost does.
    func testReferenceCoverStaysUntilRehost() {
        var cover = PhoneReferenceCover()
        XCTAssertFalse(cover.covered)
        cover.park(coveredByReference: true)
        XCTAssertTrue(cover.covered)
        cover.park(coveredByReference: false)
        XCTAssertTrue(cover.covered)
        cover.rehost()
        XCTAssertFalse(cover.covered)
        cover.park(coveredByReference: false)
        XCTAssertFalse(cover.covered)
    }

    /// The page must wait in `parking` while a reference covers the notebook
    /// screen (#1185): UIKit takes a covered screen's views out of the window,
    /// and WebKit suspends a page in none.
    func testPhoneReferenceCoveringTheNotebookScreenAsksForTheParkingSpot() {
        // No notebook to cover.
        XCTAssertFalse(phoneReferenceCoversNotebook([]))
        XCTAssertFalse(phoneReferenceCoversNotebook([.reference(page: nil, anchor: nil)]))
        XCTAssertFalse(phoneReferenceCoversNotebook([.referenceIndex]))

        // The notebook's own screen, uncovered.
        XCTAssertFalse(phoneReferenceCoversNotebook([.notebook]))

        // Help › API Reference, or Settings › Help › API Reference, from the
        // notebook: the page is pushed over it, and the index is too.
        XCTAssertTrue(phoneReferenceCoversNotebook([.notebook, .reference(page: nil, anchor: nil)]))
        XCTAssertTrue(phoneReferenceCoversNotebook([.notebook, .referenceIndex]))
        XCTAssertTrue(
            phoneReferenceCoversNotebook([
                .notebook, .referenceIndex,
                .reference(page: "jupyter", anchor: "jupyter-table-value-options"),
            ])
        )

        // Back to the notebook: its screen shows again.
        XCTAssertFalse(phoneReferenceCoversNotebook([.notebook]))
    }

    /// A cover dismissed behind a Settings request that waits for UIKit leaves
    /// nothing pending (#1185): the request was for a sheet the cover took.
    func testIOSSheetCoordinatorDropsPendingSettingsWhenItsCoverDismisses() {
        var state = IOSSheetCoordinator()
        state.requestSettings(coverShown: false)
        XCTAssertTrue(state.settings)

        state.dismissSettings()
        state.requestSettings(coverShown: false)
        XCTAssertFalse(state.settings)
        XCTAssertTrue(state.pendingSettings)

        state.settingsDismissed(coverShown: true)
        XCTAssertFalse(state.settings)
        XCTAssertFalse(state.pendingSettings)
        XCTAssertFalse(state.dismissingSettings)
        XCTAssertFalse(state.rootAlertsEnabled(coverShown: true))
    }

    // MARK: - iPhone parking rule (#1185)

    /// UIKit takes a covered screen's views out of the window while SwiftUI
    /// still counts the screen the page's host (#1185), so parking on the
    /// host count alone leaves the page in no window, where WebKit suspends
    /// it. A reference over the notebook screen must ask for `parking` too.
    func testACoveredPhonePageAsksForTheParkingSpot() {
        XCTAssertTrue(phonePageShouldPark(hostedCount: 0, coveredByReference: false))
        XCTAssertTrue(phonePageShouldPark(hostedCount: 1, coveredByReference: true))
        XCTAssertTrue(phonePageShouldPark(hostedCount: 3, coveredByReference: true))
        XCTAssertFalse(phonePageShouldPark(hostedCount: 1, coveredByReference: false))
    }

    /// The two say the same thing: a reference over the notebook screen is
    /// what asks for the parking spot, and Settings or Help opening a
    /// reference from the notebook screen is exactly that.
    func testAReferenceOverTheNotebookAsksForTheParkingSpot() {
        let covered: [[PhoneScreen]] = [
            [.notebook, .referenceIndex],
            [.notebook, .reference(page: nil, anchor: nil)],
            [.notebook, .referenceIndex, .reference(page: "cells", anchor: "jupyter.table")],
        ]
        for path in covered {
            XCTAssertTrue(
                phonePageShouldPark(hostedCount: 1, coveredByReference: phoneReferenceCoversNotebook(path)),
                "\(path) covers the notebook screen"
            )
        }
        XCTAssertFalse(
            phonePageShouldPark(hostedCount: 1, coveredByReference: phoneReferenceCoversNotebook([.notebook])),
            "a notebook screen alone is hosting the page"
        )
    }

    // MARK: - Example Copy and Insert messages (#1186)

    func testExampleMessagesParseCopyAndInsert() throws {
        let copy = try XCTUnwrap(APIReferenceExampleMessage(body: [
            "action": "copy", "code": "1 + 1", "language": "typescript",
        ]))
        XCTAssertEqual(copy.action, .copy)
        XCTAssertEqual(copy.code, "1 + 1")
        XCTAssertEqual(copy.language, "typescript")

        let insert = try XCTUnwrap(APIReferenceExampleMessage(body: [
            "action": "insert",
            "code": "const view = new CellView()\nview.render()",
            "language": "typescript",
        ]))
        XCTAssertEqual(insert.action, .insert)
        XCTAssertEqual(insert.code, "const view = new CellView()\nview.render()")
        XCTAssertEqual(insert.language, "typescript")
        XCTAssertNil(insert.request, "a page that doesn't number its Inserts")
        let numbered = try XCTUnwrap(APIReferenceExampleMessage(body: [
            "action": "insert", "code": "go()", "language": "typescript", "request": 7,
        ]))
        XCTAssertEqual(numbered.request, 7)

        // The argument is the JSON the page's `insert-snippet` parses, with the
        // code's own quotes, newlines and backslashes escaped.
        let tricky = try XCTUnwrap(APIReferenceExampleMessage(body: [
            "action": "insert", "code": "print(\"a\\b\")\n", "language": "python",
        ]))
        let data = try XCTUnwrap(tricky.insertArgument.data(using: .utf8))
        let parsed = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: String])
        XCTAssertEqual(parsed["code"], "print(\"a\\b\")\n")
        XCTAssertEqual(parsed["language"], "python")
    }

    func testExampleMessagesRejectWrongTypesUnknownActionsAndOversizeCode() {
        let rejected: [Any] = [
            // An action the app doesn't know, and one that isn't a string.
            ["action": "delete", "code": "x", "language": "typescript"],
            ["action": 1, "code": "x", "language": "typescript"],
            // Anything that isn't a string, or is missing.
            ["action": "copy", "code": 42, "language": "typescript"],
            ["action": "insert", "code": ["x"], "language": "typescript"],
            ["action": "copy", "code": "x", "language": true],
            ["action": "copy", "code": "x"],
            ["action": "copy", "language": "typescript"],
            ["code": "x", "language": "typescript"],
            // Nothing to copy or insert.
            ["action": "copy", "code": "", "language": "typescript"],
            // Not a message at all.
            "copy",
            [["action": "copy"]],
            NSNull(),
        ]
        for body in rejected {
            XCTAssertNil(APIReferenceExampleMessage(body: body), "\(body)")
        }

        // The limit is bytes of code: exactly 100 KB passes, one more doesn't,
        // and four-byte characters count four.
        let limit = APIReferenceExampleMessage.maximumCodeBytes
        XCTAssertNotNil(APIReferenceExampleMessage(body: [
            "action": "copy",
            "code": String(repeating: "a", count: limit),
            "language": "typescript",
        ]))
        XCTAssertNil(APIReferenceExampleMessage(body: [
            "action": "copy",
            "code": String(repeating: "a", count: limit + 1),
            "language": "typescript",
        ]))
        XCTAssertNil(APIReferenceExampleMessage(body: [
            "action": "copy",
            "code": String(repeating: "🙂", count: limit / 4 + 1),
            "language": "typescript",
        ]))
    }

    /// Insert runs `insert-snippet` with the example's JSON on the page the
    /// view names, then tells the view to show that notebook (#1186). It
    /// runs once the page shows a notebook: a sleeping iPad tab opens its
    /// notebook only after it wakes (#1211).
    @MainActor
    func testConfiguredInsertRunsInsertSnippetOnTheTargetsPage() async throws {
        let page = PageModel()
        var open = PageState()
        open.backend = PageState.Backend(label: "Ganymede", detail: "local server")
        open.path = "Ganymede/alpha.ipynb"
        open.notebookOpen = true
        page.update(open)
        var sent: [(String, String?)] = []
        var answer = true
        page.commandCall = { id, arg in sent.append((id, arg)); return answer }
        var prepared = 0
        let inserted = expectation(description: "the notebook took the example")
        let coordinator = APIReferenceWebCoordinator(root: root)
        coordinator.reportInsertRefused = { _ in XCTFail("not refused") }
        coordinator.configure(
            insertEnabled: true,
            insertTarget: { page },
            prepareInsert: { prepared += 1 },
            onInserted: { inserted.fulfill() }
        )

        coordinator.onInsert("x = 1", "python", 1)
        await fulfillment(of: [inserted], timeout: 5)

        XCTAssertEqual(prepared, 1, "the target is readied first (a sleeping iPad tab wakes)")
        XCTAssertEqual(sent.map(\.0), ["insert-snippet"])
        XCTAssertEqual(
            sent.first?.1,
            APIReferenceExampleMessage.insertArgument(code: "x = 1", language: "python")
        )

        // A refusal stays on the reference and says so on the page (#1211).
        answer = false
        let refused = expectation(description: "the page is told the insert was refused")
        var refusedRequest: Int?
        coordinator.reportInsertRefused = { refusedRequest = $0; refused.fulfill() }
        coordinator.configure(
            insertEnabled: true,
            insertTarget: { page },
            onInserted: { XCTFail("a refused insert doesn't show the notebook") }
        )
        coordinator.onInsert("x = 1", "python", 2)
        await fulfillment(of: [refused], timeout: 5)
        XCTAssertEqual(refusedRequest, 2, "the refusal names the click it answers")

        // With no notebook to insert into there is no command, whatever the
        // page posts.
        let lonely = APIReferenceWebCoordinator(root: root)
        var lonelyInserts = 0
        lonely.configure(
            insertEnabled: false,
            insertTarget: nil,
            onInserted: { lonelyInserts += 1 }
        )
        lonely.onInsert("x = 1", "python", nil)
        XCTAssertFalse(lonely.insertEnabled)
        XCTAssertEqual(lonelyInserts, 0)
        // ...and the page is told so, rather than asked to open a notebook.
        XCTAssertTrue(lonely.insertUnavailable)
        XCTAssertFalse(coordinator.insertUnavailable)
        XCTAssertEqual(
            APIReferenceWebCoordinator.insertEnabledCall(enabled: false, unavailable: true),
            "window.__ganymedeReference?.setInsertEnabled(false, \"Insert isn't available here\")"
        )
        XCTAssertEqual(
            APIReferenceWebCoordinator.insertEnabledCall(enabled: false, unavailable: false),
            "window.__ganymedeReference?.setInsertEnabled(false)"
        )
        XCTAssertEqual(
            APIReferenceWebCoordinator.insertEnabledCall(enabled: true, unavailable: false),
            "window.__ganymedeReference?.setInsertEnabled(true)"
        )
    }

    // MARK: - Reference example wiring (#1186)

    /// A copy message puts the example's code on the pasteboard, as every
    /// presentation of the reference does (#1186).
    #if os(macOS)
    @MainActor
    func testReceivedCopyWritesThePasteboard() {
        let pasteboard = NSPasteboard.general
        let saved = pasteboard.string(forType: .string)
        defer {
            pasteboard.clearContents()
            if let saved { pasteboard.setString(saved, forType: .string) }
        }
        pasteboard.clearContents()

        let coordinator = APIReferenceWebCoordinator(root: root)
        coordinator.handle(
            referenceExample: ["action": "copy", "code": "const view = new CellView()", "language": "typescript"],
            isMainFrame: true
        )

        XCTAssertEqual(pasteboard.string(forType: .string), "const view = new CellView()")
    }
    #endif

    /// Insert runs only when the app says a notebook can take it, and only
    /// for the reference page itself — a message from a subframe is ignored.
    @MainActor
    func testReceivedInsertRequiresAnEnabledInsertAndAMainFrame() {
        let coordinator = APIReferenceWebCoordinator(root: root)
        var inserted: [(String, String)] = []
        coordinator.onInsert = { code, language, _ in inserted.append((code, language)) }
        let body: [String: Any] = ["action": "insert", "code": "inserted()", "language": "typescript"]

        coordinator.handle(referenceExample: body, isMainFrame: true)
        XCTAssertTrue(inserted.isEmpty, "Insert must do nothing while it is disabled")

        coordinator.insertEnabled = true
        coordinator.handle(referenceExample: body, isMainFrame: false)
        XCTAssertTrue(inserted.isEmpty, "a message from a subframe must be ignored")

        coordinator.handle(referenceExample: body, isMainFrame: true)
        XCTAssertEqual(inserted.count, 1)
        XCTAssertEqual(inserted.first?.0, "inserted()")
        XCTAssertEqual(inserted.first?.1, "typescript")
    }

    #if os(macOS)
    /// The page reassigns `window.__ganymedeReference` on every render and
    /// in-page navigation. A later value must reach the new bridge rather than
    /// the stale one the app recorded before a bridge existed (#1186).
    @MainActor
    func testInsertEnabledStateSurvivesThePagesBridgeBeingReplaced() async throws {
        let coordinator = APIReferenceWebCoordinator(root: root)
        let webView = try await loadStubPage(coordinator)

        // False while no bridge exists: the stub records it.
        _ = try await webView.evaluateJavaScript("window.__ganymedeReference.setInsertEnabled(false)")
        _ = try await webView.evaluateJavaScript(
            "window.__testBridge = { calls: [], setInsertEnabled(v) { this.calls.push(v) } };"
                + "window.__ganymedeReference = window.__testBridge"
        )
        // True reaches the page's bridge directly and is recorded too.
        _ = try await webView.evaluateJavaScript("window.__ganymedeReference.setInsertEnabled(true)")
        let firstBridge = try await webView.evaluateJavaScript(
            "JSON.stringify(window.__testBridge.calls)"
        ) as? String
        XCTAssertEqual(firstBridge, "[false,true]")

        // Clicking to another reference page reassigns the bridge; it gets the
        // current state, not the false from before the first bridge existed.
        _ = try await webView.evaluateJavaScript(
            "window.__testBridge = { calls: [], setInsertEnabled(v) { this.calls.push(v) } };"
                + "window.__ganymedeReference = window.__testBridge"
        )
        let secondBridge = try await webView.evaluateJavaScript(
            "JSON.stringify(window.__testBridge.calls)"
        ) as? String
        XCTAssertEqual(secondBridge, "[true]", "a new bridge must receive the current Insert state")
    }

    /// With no notebook to insert into (`insertTarget: nil`) the page must
    /// get the reason along with `false`, from both native hops: the
    /// coordinator's push (`pushInsertEnabled` building the call with the
    /// reason) and the `WKUserScript` stub that holds the value until the page
    /// assigns its bridge and hands it to each new bridge (#1211). The test
    /// bridge records `[value, reason]`, so a boolean-only push, or a stub that
    /// drops `pending.reason`, records `[false, null]` and fails the asserts.
    @MainActor
    func testInsertUnavailableReasonReachesTheBridgeThroughThePushAndTheStub() async throws {
        let reason = APIReferenceWebCoordinator.insertUnavailableReason
        XCTAssertEqual(reason, "Insert isn't available here")
        let coordinator = APIReferenceWebCoordinator(root: root)
        coordinator.configure(insertEnabled: false, insertTarget: nil, onInserted: nil)
        XCTAssertTrue(coordinator.insertUnavailable)
        // `loadStubPage` waits for `didFinish` to push before returning; no
        // bridge exists yet, so the stub holds the value and the reason.
        let webView = try await loadStubPage(coordinator)

        let makeBridge =
            "window.__testBridge = { calls: [], setInsertEnabled(v, reason) {"
            + " this.calls.push([v, reason === undefined ? null : reason]) } };"
            + " window.__ganymedeReference = window.__testBridge; 'assigned'"

        // The stub hands the first bridge the value and the reason it recorded.
        _ = try await webView.evaluateJavaScript(makeBridge)
        let expected = "[[false,\"\(reason)\"]]"
        let first = try await calls(in: webView)
        XCTAssertEqual(first, expected, "the stub must pass pending.reason to the first bridge")

        // A push with the bridge in place is forwarded live, reason included.
        coordinator.webView(webView, didFinish: nil)
        let live = "[[false,\"\(reason)\"],[false,\"\(reason)\"]]"
        try await waitForCalls(live, in: webView)

        // A replaced bridge (another reference page) gets the reason too.
        _ = try await webView.evaluateJavaScript(makeBridge)
        let second = try await calls(in: webView)
        XCTAssertEqual(second, expected, "a new bridge must receive the reason with the value")

        // Enabled again, the push carries no reason and the stub forgets it.
        coordinator.insertEnabled = true
        try await waitForCalls("[[false,\"\(reason)\"],[true,null]]", in: webView)
        _ = try await webView.evaluateJavaScript(makeBridge)
        let third = try await calls(in: webView)
        XCTAssertEqual(third, "[[true,null]]", "the reason must not outlive the disabled state")
    }

    /// `insertEnabled` changes push to the page, `didFinish` pushes again, and
    /// `teardown()` removes the page's message handler (#1186).
    @MainActor
    func testInsertEnabledPushesAndTeardownRemovesTheHandler() async throws {
        let coordinator = APIReferenceWebCoordinator(root: root)
        let webView = try await loadStubPage(coordinator)
        let attached = try await handlerType(in: webView)
        XCTAssertEqual(attached, "object")

        _ = try await webView.evaluateJavaScript(
            "window.__testBridge = { pushes: [], setInsertEnabled(v) { this.pushes.push(v) } };"
                + "window.__ganymedeReference = window.__testBridge"
        )
        // The bridge took the value the page's `didFinish` pushed.
        let initial = try await pushes(in: webView)
        XCTAssertEqual(initial, "[false]")

        coordinator.insertEnabled = true
        try await waitForPushes("[false,true]", in: webView)

        coordinator.insertEnabled = false
        try await waitForPushes("[false,true,false]", in: webView)

        // A page load's `didFinish` pushes the state again.
        coordinator.webView(webView, didFinish: nil)
        try await waitForPushes("[false,true,false,false]", in: webView)

        coordinator.teardown()
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if try await handlerType(in: webView) == "undefined" { break }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        let removed = try await handlerType(in: webView)
        XCTAssertEqual(removed, "undefined")
    }

    /// The whole native hop: the page's `postMessage` reaches the registered
    /// script handler, then the coordinator's Copy and Insert paths (#1186).
    @MainActor
    func testPageMessagesReachCopyAndInsertThroughTheWebView() async throws {
        let coordinator = APIReferenceWebCoordinator(root: root)
        var copied: [String] = []
        var inserted: [(String, String)] = []
        coordinator.onCopy = { copied.append($0) }
        coordinator.onInsert = { code, language, _ in inserted.append((code, language)) }
        let webView = try await loadStubPage(coordinator)

        // The script ends in a value: WebKit's async `evaluateJavaScript`
        // fails (InvalidTransition) on a script whose result is undefined.
        func post(_ action: String) async throws {
            let result = try await webView.evaluateJavaScript(
                "window.webkit.messageHandlers.referenceExample.postMessage("
                    + "{action:'\(action)',code:'x()',language:'typescript'}); 'posted'"
            )
            XCTAssertEqual(result as? String, "posted")
        }
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline, !condition() {
                try await Task.sleep(nanoseconds: 30_000_000)
            }
        }

        try await post("copy")
        try await waitUntil { !copied.isEmpty }
        XCTAssertEqual(copied, ["x()"])

        // Insert is ignored while disabled; the Copy after it proves the
        // earlier message was already delivered.
        coordinator.insertEnabled = false
        try await post("insert")
        try await post("copy")
        try await waitUntil { copied.count == 2 }
        XCTAssertEqual(copied.count, 2)
        XCTAssertTrue(inserted.isEmpty, "Insert must not run while disabled")

        coordinator.insertEnabled = true
        try await post("insert")
        try await waitUntil { !inserted.isEmpty }
        XCTAssertEqual(inserted.count, 1)
        XCTAssertEqual(inserted.first?.0, "x()")
        XCTAssertEqual(inserted.first?.1, "typescript")
    }

    /// The real proof (#1180; macOS only: on the iOS simulator a web view
    /// with no window never loads the stub page, so the iPad's path is a
    /// by-hand line in #1206): the page navigates itself with `pushState`
    /// and a hash change, the web view's `url` follows, the hook gets the
    /// page and anchor, and loading the URL built from them with the same
    /// token leaves the document alone. After `teardown()` it reports nothing.
    @MainActor
    func testCoordinatorReportsThePagesOwnNavigationAndDoesNotReloadIt() async throws {
        let coordinator = APIReferenceWebCoordinator(root: root)
        var reported: [APIReferenceResources.Location] = []
        coordinator.onLocationChange = { reported.append(.init(page: $0, anchor: $1)) }
        let webView = try await loadStubPage(coordinator)
        func waitUntil(_ condition: () -> Bool) async throws {
            let deadline = Date().addingTimeInterval(5)
            while Date() < deadline, !condition() {
                try await Task.sleep(nanoseconds: 30_000_000)
            }
        }

        _ = try await webView.evaluateJavaScript("window.__survives = 'yes'; true")
        _ = try await webView.evaluateJavaScript("history.pushState(null, '', '?page=device#device-info'); true")
        try await waitUntil { reported.contains(.init(page: "device", anchor: "device-info")) }
        XCTAssertTrue(reported.contains(.init(page: "device", anchor: "device-info")))
        XCTAssertEqual(
            coordinator.loadedURL,
            APIReferenceResources.pageURL(page: "device", anchor: "device-info")
        )

        // The owner re-renders with the recorded location and the token it
        // loaded with (0): no navigation.
        coordinator.load(
            APIReferenceResources.pageURL(page: "device", anchor: "device-info"),
            token: 0,
            in: webView
        )
        try await Task.sleep(nanoseconds: 400_000_000)
        let survived = try await webView.evaluateJavaScript("window.__survives || 'reloaded'") as? String
        XCTAssertEqual(survived, "yes", "the re-render must not reload the page")

        // A hash change is a location too.
        _ = try await webView.evaluateJavaScript("location.hash = 'other'; true")
        try await waitUntil { reported.contains(.init(page: "device", anchor: "other")) }
        XCTAssertTrue(reported.contains(.init(page: "device", anchor: "other")))

        coordinator.teardown()
        let count = reported.count
        _ = try await webView.evaluateJavaScript("history.pushState(null, '', '?page=widgets'); true")
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(reported.count, count, "teardown stops the observation")
    }

    private enum StubPageError: Error {
        case didNotLoad
    }

    @MainActor
    private func loadStubPage(_ coordinator: APIReferenceWebCoordinator) async throws -> WKWebView {
        let webView = coordinator.makeWebView()
        webView.frame = CGRect(x: 0, y: 0, width: 640, height: 480)
        coordinator.load(APIReferenceResources.pageURL, in: webView)
        let deadline = Date().addingTimeInterval(10)
        while Date() < deadline {
            if let title = try? await webView.evaluateJavaScript("document.title") as? String,
               title == "Ref" {
                // Let `didFinish` push its state before a test assigns a bridge.
                try await Task.sleep(nanoseconds: 250_000_000)
                return webView
            }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        XCTFail("the stub reference page did not load")
        throw StubPageError.didNotLoad
    }

    @MainActor
    private func handlerType(in webView: WKWebView) async throws -> String {
        let script = "typeof (window.webkit && window.webkit.messageHandlers"
            + " && window.webkit.messageHandlers.referenceExample)"
        return try await webView.evaluateJavaScript(script) as? String ?? "missing"
    }

    @MainActor
    private func pushes(in webView: WKWebView) async throws -> String {
        try await webView.evaluateJavaScript("JSON.stringify(window.__testBridge.pushes)") as? String ?? "missing"
    }

    @MainActor
    private func calls(in webView: WKWebView) async throws -> String {
        try await webView.evaluateJavaScript("JSON.stringify(window.__testBridge.calls)") as? String ?? "missing"
    }

    @MainActor
    private func waitForCalls(_ expected: String, in webView: WKWebView) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if try await calls(in: webView) == expected { break }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        let actual = try await calls(in: webView)
        XCTAssertEqual(actual, expected)
    }

    @MainActor
    private func waitForPushes(_ expected: String, in webView: WKWebView) async throws {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if try await pushes(in: webView) == expected { break }
            try await Task.sleep(nanoseconds: 30_000_000)
        }
        let actual = try await pushes(in: webView)
        XCTAssertEqual(actual, expected)
    }
    #endif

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
            throw XCTSkip("apps/apple/build/web/reference.html not built yet")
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
