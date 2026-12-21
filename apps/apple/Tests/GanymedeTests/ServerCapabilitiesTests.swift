import Foundation
import XCTest

/// Capability probing, transport hygiene, presentation formatting, and
/// `RemoteCapabilitiesStore` lifecycle for Ganymede vs standard `jupyter_server`
/// connected machines (#706), matching `src/lib/server-capabilities.test.ts`.
final class ServerCapabilitiesTests: XCTestCase {
    private final class RecordedRequests: @unchecked Sendable {
        private let lock = NSLock()
        private var items: [URLRequest] = []

        func append(_ request: URLRequest) {
            lock.withLock { items.append(request) }
        }

        var all: [URLRequest] {
            lock.withLock { items }
        }

        var paths: [String] {
            all.compactMap { $0.url?.path }
        }
    }

    private func response(
        for request: URLRequest,
        status: Int,
        body: Data = Data(),
        headers: [String: String]? = nil
    ) -> (Data, URLResponse) {
        let http = HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        return (body, http)
    }

    private func jsonResponse(
        for request: URLRequest,
        status: Int = 200,
        json: String
    ) -> (Data, URLResponse) {
        response(
            for: request,
            status: status,
            body: Data(json.utf8),
            headers: ["Content-Type": "application/json"]
        )
    }

    private func notFound(for request: URLRequest) -> (Data, URLResponse) {
        jsonResponse(for: request, status: 404, json: #"{"message":"Not Found","reason":null}"#)
    }

    // MARK: - Mount URL detection

    func testIsMountedBaseURLRecognizesMachineMountsAndIgnoresDirectOrInvalidPaths() {
        XCTAssertTrue(ServerCapabilities.isMountedBaseURL(URL(string: "http://127.0.0.1:8123/machines/mini-1/")!))
        XCTAssertTrue(ServerCapabilities.isMountedBaseURL(URL(string: "http://127.0.0.1:8123/machines/mini-1")!))
        XCTAssertTrue(ServerCapabilities.isMountedBaseURL(
            URL(string: "https://host.local/machines/3f2b8c1e-aaaa-4bbb-8ccc-0123456789ab/")!
        ))
        XCTAssertFalse(ServerCapabilities.isMountedBaseURL(URL(string: "http://127.0.0.1:8888/")!))
        XCTAssertFalse(ServerCapabilities.isMountedBaseURL(URL(string: "http://127.0.0.1:8888/lab/")!))
        XCTAssertFalse(ServerCapabilities.isMountedBaseURL(URL(string: "https://hub.example/user/alice/")!))
        XCTAssertFalse(ServerCapabilities.isMountedBaseURL(URL(string: "http://127.0.0.1:8123/machines/")!))
        XCTAssertFalse(ServerCapabilities.isMountedBaseURL(URL(string: "http://127.0.0.1:8123/machines/mini-1/sub/")!))
        XCTAssertFalse(ServerCapabilities.isMountedBaseURL(URL(string: "http://127.0.0.1:8123/machines/a.b/")!))
    }

    // MARK: - Probe classification

    func testIdentifiesCurrentGanymedeWithOnlyTwoCleanGETRequests() async {
        let endpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:8888/")!, token: "tok")
        let recorded = RecordedRequests()

        let caps = await ServerCapabilities.probe(endpoint: endpoint) { request in
            recorded.append(request)
            switch request.url?.path {
            case "/api/collaboration/rooms":
                return self.jsonResponse(for: request, json: #"{"rooms":[]}"#)
            case "/api/metrics/v1":
                return self.jsonResponse(for: request, json: #"{"rss":1024,"limits":{},"cpu_percent":0}"#)
            default:
                return self.notFound(for: request)
            }
        }

        XCTAssertEqual(caps, ServerCapabilities(
            serverKind: .ganymede,
            roomsList: true,
            collaboration: true,
            resourceUsage: true
        ))
        XCTAssertTrue(recorded.all.allSatisfy { $0.httpMethod == "GET" })
        XCTAssertEqual(recorded.paths.sorted(), ["/api/collaboration/rooms", "/api/metrics/v1"])
    }

    func testIdentifiesStockJupyterWithoutExtensionsViaReadOnlyGETs() async {
        let endpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:8888/")!, token: "tok")
        let recorded = RecordedRequests()

        let caps = await ServerCapabilities.probe(endpoint: endpoint) { request in
            recorded.append(request)
            return self.notFound(for: request)
        }

        XCTAssertEqual(caps, ServerCapabilities(
            serverKind: .jupyter,
            roomsList: false,
            collaboration: false,
            resourceUsage: false
        ))
        XCTAssertTrue(recorded.all.allSatisfy { $0.httpMethod == "GET" })
        XCTAssertEqual(
            Set(recorded.paths),
            Set(["/api/collaboration/rooms", "/api/metrics/v1", "/api/collaboration/session/_probe"])
        )
        XCTAssertFalse(recorded.paths.contains("/api/notebooks/run"))
    }

    func testIdentifiesStockJupyterWithCollaborationExtension() async {
        let endpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:8888/")!, token: "tok")
        let recorded = RecordedRequests()

        let caps = await ServerCapabilities.probe(endpoint: endpoint) { request in
            recorded.append(request)
            if request.url?.path == "/api/collaboration/session/_probe" {
                return self.response(for: request, status: 405, body: Data("Method Not Allowed".utf8))
            }
            return self.notFound(for: request)
        }

        XCTAssertEqual(caps, ServerCapabilities(
            serverKind: .jupyter,
            roomsList: false,
            collaboration: true,
            resourceUsage: false
        ))
        XCTAssertTrue(recorded.all.allSatisfy { $0.httpMethod == "GET" })
        XCTAssertTrue(recorded.paths.contains("/api/notebooks/run"))
    }

    func testIdentifiesStockJupyterWithCollaborationAndResourceUsage() async {
        let endpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:8888/")!, token: "tok")

        let caps = await ServerCapabilities.probe(endpoint: endpoint) { request in
            switch request.url?.path {
            case "/api/collaboration/session/_probe":
                return self.response(for: request, status: 405)
            case "/api/metrics/v1":
                return self.jsonResponse(for: request, json: #"{"rss":4096,"limits":{"memory":{"rss":0}}}"#)
            default:
                return self.notFound(for: request)
            }
        }

        XCTAssertEqual(caps, ServerCapabilities(
            serverKind: .jupyter,
            roomsList: false,
            collaboration: true,
            resourceUsage: true
        ))
    }

    func testIdentifiesOlderGanymedeLackingRoomsList() async {
        let endpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:8888/")!, token: "tok")

        let caps = await ServerCapabilities.probe(endpoint: endpoint) { request in
            switch request.url?.path {
            case "/api/collaboration/session/_probe", "/api/notebooks/run":
                return self.response(for: request, status: 405)
            case "/api/metrics/v1":
                return self.jsonResponse(for: request, json: #"{"rss":2048}"#)
            default:
                return self.notFound(for: request)
            }
        }

        XCTAssertEqual(caps, ServerCapabilities(
            serverKind: .ganymede,
            roomsList: false,
            collaboration: true,
            resourceUsage: true
        ))
    }

    func testSkipsMetricsThroughMachineMountAndDetectsServerKind() async {
        let ganymedeMount = ServerEndpoint(base: URL(string: "http://127.0.0.1:8123/machines/m1/")!, token: "app-tok")
        let ganymedeSeen = RecordedRequests()
        let ganymedeCaps = await ServerCapabilities.probe(endpoint: ganymedeMount) { request in
            ganymedeSeen.append(request)
            if request.url?.path == "/machines/m1/api/collaboration/rooms" {
                return self.jsonResponse(for: request, json: #"{"rooms":[]}"#)
            }
            return self.notFound(for: request)
        }
        XCTAssertEqual(ganymedeCaps, ServerCapabilities(
            serverKind: .ganymede,
            roomsList: true,
            collaboration: true,
            resourceUsage: nil
        ))
        XCTAssertEqual(ganymedeSeen.paths, ["/machines/m1/api/collaboration/rooms"])

        let jupyterMount = ServerEndpoint(base: URL(string: "http://127.0.0.1:8123/machines/m2/")!, token: "app-tok")
        let jupyterSeen = RecordedRequests()
        let jupyterCaps = await ServerCapabilities.probe(endpoint: jupyterMount) { request in
            jupyterSeen.append(request)
            return self.notFound(for: request)
        }
        XCTAssertEqual(jupyterCaps, ServerCapabilities(
            serverKind: .jupyter,
            roomsList: false,
            collaboration: false,
            resourceUsage: nil
        ))
        XCTAssertEqual(jupyterSeen.paths, [
            "/machines/m2/api/collaboration/rooms",
            "/machines/m2/api/collaboration/session/_probe",
        ])
    }

    func testUnmountedMachine404StaysUnknownInRoomsAndMethodProbes() async {
        let mount = ServerEndpoint(base: URL(string: "http://127.0.0.1:8123/machines/m1/")!, token: "app-tok")
        let notMountedBody = #"{"message":"No machine m1 is mounted"}"#

        // 1. Rooms probe returns unmounted-machine 404.
        let roomsCaps = await ServerCapabilities.probe(endpoint: mount) { request in
            self.jsonResponse(for: request, status: 404, json: notMountedBody)
        }
        XCTAssertEqual(roomsCaps, .unknown)

        // 2. Rooms returned plain 404, then machine unmounted before session/_probe.
        let sessionCaps = await ServerCapabilities.probe(endpoint: mount) { request in
            if request.url?.path == "/machines/m1/api/collaboration/session/_probe" {
                return self.jsonResponse(for: request, status: 404, json: notMountedBody)
            }
            return self.notFound(for: request)
        }
        XCTAssertEqual(sessionCaps, ServerCapabilities(
            serverKind: .unknown,
            roomsList: false,
            collaboration: nil,
            resourceUsage: nil
        ))

        // 3. Rooms returned plain 404, session/_probe returned 405, then machine unmounted before notebooks/run.
        let runCaps = await ServerCapabilities.probe(endpoint: mount) { request in
            switch request.url?.path {
            case "/machines/m1/api/collaboration/session/_probe":
                return self.response(for: request, status: 405)
            case "/machines/m1/api/notebooks/run":
                return self.jsonResponse(for: request, status: 404, json: notMountedBody)
            default:
                return self.notFound(for: request)
            }
        }
        XCTAssertEqual(runCaps, ServerCapabilities(
            serverKind: .unknown,
            roomsList: false,
            collaboration: true,
            resourceUsage: nil
        ))
    }

    func testRoomsListAndMetricsTreat405And501AsUnsupported() async {
        let endpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:8888/")!, token: "tok")

        for status in [405, 501] {
            let caps = await ServerCapabilities.probe(endpoint: endpoint) { request in
                switch request.url?.path {
                case "/api/collaboration/rooms", "/api/metrics/v1":
                    return self.response(for: request, status: status)
                case "/api/collaboration/session/_probe":
                    return self.response(for: request, status: status == 501 ? 501 : 404)
                default:
                    return self.notFound(for: request)
                }
            }
            XCTAssertEqual(caps, ServerCapabilities(
                serverKind: .jupyter,
                roomsList: false,
                collaboration: false,
                resourceUsage: false
            ), "status \(status) on rooms/metrics must classify as unsupported")
        }
    }

    // MARK: - Custom base paths, SSH tunnels, and auth headers

    func testHonorsCustomBasePathsSSHTunnelEndpointsAndAuthHeaders() async throws {
        // Custom base path without trailing slash + non-empty token.
        let custom = try XCTUnwrap(ServerEndpoint(string: "https://jupyter.example/custom/base", token: "secret-123"))
        let customSeen = RecordedRequests()
        let customCaps = await ServerCapabilities.probe(endpoint: custom) { request in
            customSeen.append(request)
            if request.url?.path == "/custom/base/api/collaboration/rooms" {
                return self.jsonResponse(for: request, json: #"{"rooms":[]}"#)
            }
            if request.url?.path == "/custom/base/api/metrics/v1" {
                return self.jsonResponse(for: request, json: #"{"rss":512}"#)
            }
            return self.notFound(for: request)
        }
        XCTAssertEqual(customCaps.serverKind, .ganymede)
        XCTAssertEqual(
            customSeen.paths.sorted(),
            ["/custom/base/api/collaboration/rooms", "/custom/base/api/metrics/v1"]
        )
        for req in customSeen.all {
            XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "token secret-123")
            XCTAssertEqual(req.value(forHTTPHeaderField: ServerEndpoint.clientHeader.name), ServerEndpoint.clientHeader.value)
            XCTAssertEqual(req.timeoutInterval, ServerCapabilities.probeTimeoutSeconds)
            XCTAssertFalse(req.httpShouldHandleCookies)
            XCTAssertEqual(req.cachePolicy, .reloadIgnoringLocalCacheData)
        }

        // SSH tunnel endpoint with custom base path and no token (e.g. auth disabled / tailnet).
        let tunnel = SSHTunnelEndpoint(
            localPort: 54321,
            remoteHost: "127.0.0.1",
            remotePort: 8888,
            basePath: "/lab/",
            token: ""
        )
        let tunnelEndpoint = try XCTUnwrap(ServerEndpoint(string: tunnel.localURL, token: tunnel.token))
        let tunnelSeen = RecordedRequests()
        let tunnelCaps = await ServerCapabilities.probe(endpoint: tunnelEndpoint) { request in
            tunnelSeen.append(request)
            return self.notFound(for: request)
        }
        XCTAssertEqual(tunnelCaps.serverKind, .jupyter)
        XCTAssertEqual(
            Set(tunnelSeen.paths),
            Set(["/lab/api/collaboration/rooms", "/lab/api/metrics/v1", "/lab/api/collaboration/session/_probe"])
        )
        for req in tunnelSeen.all {
            XCTAssertEqual(req.url?.host, "127.0.0.1")
            XCTAssertEqual(req.url?.port, 54321)
            XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
            XCTAssertEqual(req.value(forHTTPHeaderField: ServerEndpoint.clientHeader.name), ServerEndpoint.clientHeader.value)
        }
    }

    // MARK: - Error, auth, redirect, and unexpected response handling

    func testNon2xxAuthErrorsNetworkErrorsAndUnexpectedBodiesStayUnknown() async {
        let endpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:8888/")!, token: "tok")

        let netCaps = await ServerCapabilities.probe(endpoint: endpoint) { _ in
            throw URLError(.cannotConnectToHost)
        }
        XCTAssertEqual(netCaps, .unknown)

        for status in [302, 401, 403, 500, 502] {
            let caps = await ServerCapabilities.probe(endpoint: endpoint) { request in
                self.response(for: request, status: status, body: Data("err".utf8))
            }
            XCTAssertEqual(caps, .unknown, "status \(status) must stay unknown")
        }

        // 200 HTML SPA fallback on rooms & metrics stays indeterminate.
        let htmlCaps = await ServerCapabilities.probe(endpoint: endpoint) { request in
            self.response(
                for: request,
                status: 200,
                body: Data("<html>login</html>".utf8),
                headers: ["Content-Type": "text/html"]
            )
        }
        XCTAssertEqual(htmlCaps, .unknown)

        // JSON boolean `"rss": true` must NOT pass numeric check (Swift NSNumber pitfall).
        let boolRssCaps = await ServerCapabilities.probe(endpoint: endpoint) { request in
            switch request.url?.path {
            case "/api/collaboration/rooms":
                return self.jsonResponse(for: request, json: #"{"rooms":[]}"#)
            case "/api/metrics/v1":
                return self.jsonResponse(for: request, json: #"{"rss":true}"#)
            default:
                return self.notFound(for: request)
            }
        }
        XCTAssertEqual(boolRssCaps, ServerCapabilities(
            serverKind: .ganymede,
            roomsList: true,
            collaboration: true,
            resourceUsage: nil
        ))

        // 200 HTML on PUT-only session/_probe must be indeterminate (`nil`), never `true`.
        let spaSessionCaps = await ServerCapabilities.probe(endpoint: endpoint) { request in
            if request.url?.path == "/api/collaboration/session/_probe" {
                return self.response(
                    for: request,
                    status: 200,
                    body: Data("<html>login</html>".utf8),
                    headers: ["Content-Type": "text/html"]
                )
            }
            return self.notFound(for: request)
        }
        XCTAssertEqual(spaSessionCaps, ServerCapabilities(
            serverKind: .unknown,
            roomsList: false,
            collaboration: nil,
            resourceUsage: false
        ))

        // 200 HTML on POST-only api/notebooks/run must be indeterminate (`nil`), never `true`.
        let spaRunCaps = await ServerCapabilities.probe(endpoint: endpoint) { request in
            switch request.url?.path {
            case "/api/collaboration/session/_probe":
                return self.response(for: request, status: 405)
            case "/api/notebooks/run":
                return self.response(
                    for: request,
                    status: 200,
                    body: Data("<html>login</html>".utf8),
                    headers: ["Content-Type": "text/html"]
                )
            default:
                return self.notFound(for: request)
            }
        }
        XCTAssertEqual(spaRunCaps, ServerCapabilities(
            serverKind: .unknown,
            roomsList: false,
            collaboration: true,
            resourceUsage: false
        ))
    }

    func testRejectsNonHTTPSchemesAndMissingHostWithoutSendingRequests() async {
        for raw in ["file:///etc/passwd", "ftp://example.com/", "ws://127.0.0.1:8888/", "http:///api", "https:///"] {
            let endpoint = ServerEndpoint(base: URL(string: raw)!, token: "tok")
            XCTAssertFalse(ServerCapabilities.isAllowedEndpoint(endpoint), "\(raw) must be rejected")
            let seen = RecordedRequests()
            let caps = await ServerCapabilities.probe(endpoint: endpoint) { request in
                seen.append(request)
                return self.notFound(for: request)
            }
            XCTAssertEqual(caps, .unknown)
            XCTAssertTrue(seen.all.isEmpty, "endpoint \(raw) must not send any request")
        }
    }

    // MARK: - Redirect blocking & response size cap (real URLSession + URLProtocol)

    private final class MockProbeURLProtocol: URLProtocol {
        nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, [String: String], Data))?
        static let lock = NSLock()
        nonisolated(unsafe) static var seenURLs: [URL] = []

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            if let url = request.url {
                Self.lock.withLock { Self.seenURLs.append(url) }
            }
            guard let handler = Self.handler else {
                client?.urlProtocol(self, didFailWithError: URLError(.unknown))
                return
            }
            let (status, headers, body) = handler(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: headers
            )!
            if (300..<400).contains(status), let location = headers["Location"], let target = URL(string: location) {
                var redirected = URLRequest(url: target)
                redirected.httpMethod = "GET"
                client?.urlProtocol(self, wasRedirectedTo: redirected, redirectResponse: response)
                return
            }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !body.isEmpty {
                client?.urlProtocol(self, didLoad: body)
            }
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    func testRealURLSessionBlocksRedirectsAndCapsResponseSize() async throws {
        let config = ServerCapabilities.makeSessionConfiguration()
        config.protocolClasses = [MockProbeURLProtocol.self]
        let session = URLSession(configuration: config)
        defer {
            MockProbeURLProtocol.handler = nil
            MockProbeURLProtocol.lock.withLock { MockProbeURLProtocol.seenURLs = [] }
            session.invalidateAndCancel()
        }

        // 1. Redirect is never followed (no SSRF to redirected loopback/metadata host)
        //    and the raw 302 response is returned immediately without timing out.
        MockProbeURLProtocol.lock.withLock { MockProbeURLProtocol.seenURLs = [] }
        MockProbeURLProtocol.handler = { request in
            if request.url?.host == "169.254.169.254" {
                return (200, ["Content-Type": "application/json"], Data(#"{"rooms":[]}"#.utf8))
            }
            return (302, ["Location": "http://169.254.169.254/latest/meta-data/"], Data())
        }
        let endpoint = ServerEndpoint(base: URL(string: "https://remote.example/")!, token: "secret-tok")
        let redirectReq = ServerCapabilities.makeRequest(for: endpoint, path: "api/collaboration/rooms")
        let (redirectData, redirectResp) = try await ServerCapabilities.send(redirectReq, using: session, maxBytes: 1024)
        XCTAssertEqual((redirectResp as? HTTPURLResponse)?.statusCode, 302)
        XCTAssertTrue(redirectData.isEmpty)
        let redirectCaps = await ServerCapabilities.probe(endpoint: endpoint) { request in
            try await ServerCapabilities.send(request, using: session, maxBytes: 1024)
        }
        XCTAssertEqual(redirectCaps, .unknown)
        let seen = MockProbeURLProtocol.lock.withLock { MockProbeURLProtocol.seenURLs }
        XCTAssertFalse(seen.isEmpty)
        XCTAssertTrue(seen.allSatisfy { $0.host == "remote.example" }, "must never follow redirect to another host: \(seen)")

        // 2. Declared Content-Length exceeding `maxBytes` fast-fails in `didReceive response`
        //    even when no oversized body chunks are ever delivered.
        MockProbeURLProtocol.handler = { _ in
            (200, ["Content-Type": "application/json", "Content-Length": "4096"], Data())
        }
        let headerCapReq = ServerCapabilities.makeRequest(for: endpoint, path: "api/collaboration/rooms")
        do {
            _ = try await ServerCapabilities.send(headerCapReq, using: session, maxBytes: 512)
            XCTFail("expected Content-Length > maxBytes to fast-fail")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .dataLengthExceedsMaximum)
        }

        // 3. Oversized streaming body without Content-Length exceeding `maxBytes` is rejected in `didReceive chunk`.
        MockProbeURLProtocol.handler = { _ in
            let huge = Data(repeating: 0x41, count: 4096)
            return (200, ["Content-Type": "application/json"], huge)
        }
        let req = ServerCapabilities.makeRequest(for: endpoint, path: "api/collaboration/rooms")
        do {
            _ = try await ServerCapabilities.send(req, using: session, maxBytes: 512)
            XCTFail("expected oversized response to throw")
        } catch let error as URLError {
            XCTAssertEqual(error.code, .dataLengthExceedsMaximum)
        }
    }

    private final class HangingProbeURLProtocol: URLProtocol {
        static let lock = NSLock()
        nonisolated(unsafe) static var startedCount = 0
        nonisolated(unsafe) static var onStart: (() -> Void)?
        nonisolated(unsafe) static var onStop: (() -> Void)?

        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let callback = Self.lock.withLock { () -> (() -> Void)? in
                Self.startedCount += 1
                return Self.onStart
            }
            callback?()
        }

        override func stopLoading() {
            let callback = Self.lock.withLock { Self.onStop }
            callback?()
        }
    }

    func testRealURLSessionCancelsUnderlyingTaskOnSwiftTaskCancellationAndPreCancellation() async {
        let config = ServerCapabilities.makeSessionConfiguration()
        config.protocolClasses = [HangingProbeURLProtocol.self]
        let session = URLSession(configuration: config)
        defer {
            HangingProbeURLProtocol.lock.withLock {
                HangingProbeURLProtocol.startedCount = 0
                HangingProbeURLProtocol.onStart = nil
                HangingProbeURLProtocol.onStop = nil
            }
            session.invalidateAndCancel()
        }

        let endpoint = ServerEndpoint(base: URL(string: "https://remote.example/")!, token: "tok")
        let req = ServerCapabilities.makeRequest(for: endpoint, path: "api/collaboration/rooms")

        // 1. Pre-cancelled Swift Task throws CancellationError immediately without starting URLProtocol.
        HangingProbeURLProtocol.lock.withLock { HangingProbeURLProtocol.startedCount = 0 }
        let preCancelled = Task<Bool, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                _ = try await ServerCapabilities.send(req, using: session)
                return false
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        let threwCancel = await preCancelled.value
        XCTAssertTrue(threwCancel)
        XCTAssertEqual(HangingProbeURLProtocol.lock.withLock { HangingProbeURLProtocol.startedCount }, 0)

        // 2. Cancelling an in-flight Swift Task cancels the underlying URLSessionDataTask promptly.
        let started = expectation(description: "request started loading")
        let stopped = expectation(description: "URLSessionDataTask cancelled via stopLoading")
        HangingProbeURLProtocol.lock.withLock {
            HangingProbeURLProtocol.onStart = { started.fulfill() }
            HangingProbeURLProtocol.onStop = { stopped.fulfill() }
        }
        let inFlight = Task<Error?, Never> {
            do {
                _ = try await ServerCapabilities.send(req, using: session)
                return nil
            } catch {
                return error
            }
        }
        await fulfillment(of: [started], timeout: 2)
        inFlight.cancel()
        await fulfillment(of: [stopped], timeout: 2)
        let err = await inFlight.value
        XCTAssertNotNil(err, "cancelled send must throw")
    }

    // MARK: - ATS fallback & task cancellation

    func testATSErrorFallsBackToMountedEndpointWhileOtherErrorsDoNot() async {
        let direct = ServerEndpoint(base: URL(string: "http://100.64.0.5:8888/")!, token: "tok")
        let mount = ServerEndpoint(base: URL(string: "http://127.0.0.1:8123/machines/m1/")!, token: "app-tok")

        // ATS block falls back through mount and detects stock Jupyter cleanly.
        let atsSeen = RecordedRequests()
        let atsCaps = await ServerCapabilities.probe(endpoint: direct, fallbackMounted: mount) { request in
            atsSeen.append(request)
            if request.url?.host == "100.64.0.5" {
                throw URLError(.appTransportSecurityRequiresSecureConnection)
            }
            return self.notFound(for: request)
        }
        XCTAssertEqual(atsCaps, ServerCapabilities(
            serverKind: .jupyter,
            roomsList: false,
            collaboration: false,
            resourceUsage: nil
        ))
        XCTAssertTrue(atsSeen.paths.contains("/machines/m1/api/collaboration/rooms"))
        XCTAssertFalse(atsSeen.paths.contains("/machines/m1/api/metrics/v1"))

        // Plain connection refused does NOT fall back.
        let offlineSeen = RecordedRequests()
        let offlineCaps = await ServerCapabilities.probe(endpoint: direct, fallbackMounted: mount) { request in
            offlineSeen.append(request)
            throw URLError(.cannotConnectToHost)
        }
        XCTAssertEqual(offlineCaps, .unknown)
        XCTAssertFalse(offlineSeen.paths.contains { $0.hasPrefix("/machines/") })
    }

    func testHonorsTaskCancellationBeforeAndDuringProbing() async {
        let endpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:8888/")!, token: "tok")

        // Pre-cancelled task issues zero requests.
        let preSeen = RecordedRequests()
        let preTask = Task<ServerCapabilities, Never> {
            withUnsafeCurrentTask { $0?.cancel() }
            return await ServerCapabilities.probe(endpoint: endpoint) { request in
                preSeen.append(request)
                return self.notFound(for: request)
            }
        }
        let preResult = await preTask.value
        XCTAssertEqual(preResult, .unknown)
        XCTAssertTrue(preSeen.all.isEmpty)

        // Mid-probe cancellation after rooms 404 stops before probing session/_probe.
        let midSeen = RecordedRequests()
        var handle: Task<ServerCapabilities, Never>?
        let started = expectation(description: "rooms requested")
        handle = Task {
            await ServerCapabilities.probe(endpoint: endpoint) { request in
                midSeen.append(request)
                if request.url?.path == "/api/collaboration/rooms" {
                    started.fulfill()
                    try? await Task.sleep(for: .milliseconds(50))
                }
                return self.notFound(for: request)
            }
        }
        await fulfillment(of: [started], timeout: 2)
        handle?.cancel()
        let midResult = await handle!.value
        XCTAssertEqual(midResult, .unknown)
        XCTAssertFalse(midSeen.paths.contains("/api/collaboration/session/_probe"))
    }

    // MARK: - Presentation formatting (RemotesView & RemoteEditor)

    func testPresentationFormattingForAllServerCombinations() {
        // 1. Current Ganymede: badge only, quiet row & editor note.
        let ganymede = ServerCapabilities(
            serverKind: .ganymede,
            roomsList: true,
            collaboration: true,
            resourceUsage: true
        )
        XCTAssertEqual(ganymede.kindBadge, "Ganymede")
        XCTAssertNil(ganymede.rowNote)
        XCTAssertNil(ganymede.detailNote)
        XCTAssertEqual(ganymede.detailRows.map(\.title), ["Live editing", "Journals", "Kernel usage"])
        XCTAssertEqual(ganymede.detailRows.map(\.value), ["Available", "Available", "Available"])

        // 2. Stock Jupyter without extensions.
        let stockJupyter = ServerCapabilities(
            serverKind: .jupyter,
            roomsList: false,
            collaboration: false,
            resourceUsage: false
        )
        XCTAssertEqual(stockJupyter.kindBadge, "Jupyter Server")
        XCTAssertEqual(
            stockJupyter.rowNote,
            "Live editing and journals aren’t available; notebooks save directly."
        )
        XCTAssertEqual(
            stockJupyter.detailNote,
            "Live editing needs jupyter-collaboration; notebooks open and save directly. "
                + "Journals aren’t available on this server."
        )
        XCTAssertEqual(stockJupyter.detailRows.map(\.value), ["Not available", "Not available", "Not available"])

        // 3. Stock Jupyter with jupyter-collaboration only (no resource usage).
        let jupyterCollab = ServerCapabilities(
            serverKind: .jupyter,
            roomsList: false,
            collaboration: true,
            resourceUsage: false
        )
        XCTAssertEqual(jupyterCollab.kindBadge, "Jupyter Server")
        XCTAssertEqual(jupyterCollab.rowNote, "Journals aren’t available on this server.")
        XCTAssertEqual(jupyterCollab.detailNote, "Journals aren’t available on this server.")
        XCTAssertEqual(jupyterCollab.detailRows.map(\.value), ["Available", "Not available", "Not available"])

        // 4. Mounted stock Jupyter (resourceUsage == nil omitted from detailRows).
        let mountedJupyter = ServerCapabilities(
            serverKind: .jupyter,
            roomsList: false,
            collaboration: false,
            resourceUsage: nil
        )
        XCTAssertEqual(mountedJupyter.detailRows.map(\.title), ["Live editing", "Journals"])
        XCTAssertEqual(mountedJupyter.rowNote, "Live editing and journals aren’t available; notebooks save directly.")

        // 5. Older Ganymede lacking rooms list.
        let oldGanymede = ServerCapabilities(
            serverKind: .ganymede,
            roomsList: false,
            collaboration: true,
            resourceUsage: true
        )
        XCTAssertEqual(oldGanymede.kindBadge, "Ganymede")
        XCTAssertEqual(oldGanymede.rowNote, "Journals aren’t available on this server.")
        XCTAssertEqual(oldGanymede.detailNote, "Journals aren’t available on this server.")

        // 6. Ganymede server lacking resource usage metrics only.
        let ganymedeNoMetrics = ServerCapabilities(
            serverKind: .ganymede,
            roomsList: true,
            collaboration: true,
            resourceUsage: false
        )
        XCTAssertEqual(ganymedeNoMetrics.kindBadge, "Ganymede")
        XCTAssertEqual(ganymedeNoMetrics.rowNote, "Kernel memory usage isn’t available on this server.")
        XCTAssertEqual(
            ganymedeNoMetrics.detailNote,
            "Kernel memory usage isn’t reported because jupyter-resource-usage isn’t installed on this server."
        )
        XCTAssertEqual(ganymedeNoMetrics.detailRows.map(\.value), ["Available", "Available", "Not available"])

        // 7. Identified Jupyter server with collaboration == false and roomsList indeterminate.
        let jupyterNoCollabOnly = ServerCapabilities(
            serverKind: .jupyter,
            roomsList: nil,
            collaboration: false,
            resourceUsage: nil
        )
        XCTAssertEqual(jupyterNoCollabOnly.rowNote, "Live editing isn’t available; notebooks save directly.")
        XCTAssertEqual(
            jupyterNoCollabOnly.detailNote,
            "Live editing needs jupyter-collaboration; notebooks open and save directly."
        )

        // 8. Fully `.unknown` AND partial `.unknown` probe results stay quiet (no misleading
        //    feature-limitation messages or partial capability rows when serverKind is unknown).
        let unknownVariants: [ServerCapabilities] = [
            .unknown,
            ServerCapabilities(serverKind: .unknown, roomsList: nil, collaboration: nil, resourceUsage: false),
            ServerCapabilities(serverKind: .unknown, roomsList: false, collaboration: nil, resourceUsage: false),
            ServerCapabilities(serverKind: .unknown, roomsList: false, collaboration: true, resourceUsage: false),
        ]
        for caps in unknownVariants {
            XCTAssertNil(caps.kindBadge, "\(caps) must have nil badge")
            XCTAssertNil(caps.rowNote, "\(caps) must have nil rowNote")
            XCTAssertNil(caps.detailNote, "\(caps) must have nil detailNote")
            XCTAssertTrue(caps.detailRows.isEmpty, "\(caps) must omit partial detailRows")
        }
    }

    // Polls `condition` on the main actor until it holds or `timeout` passes.
    // A fixed number of `Task.yield()`s is not enough on a loaded CI
    // simulator: the probe task may not have run yet (#1156).
    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(5),
        _ condition: @MainActor () -> Bool
    ) async {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - RemoteCapabilitiesStore lifecycle

    @MainActor
    func testRemoteCapabilitiesStoreCachesInvalidatesOnEndpointChangeAndBlocksStaleOverwrite() async {
        let id = UUID()
        let ep1 = ServerEndpoint(base: URL(string: "http://host1:8888/")!, token: "t1")
        let ep2 = ServerEndpoint(base: URL(string: "http://host2:8888/")!, token: "t2")
        let ep2NewToken = ServerEndpoint(base: URL(string: "http://host2:8888/")!, token: "t3")

        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var continuations: [URL: CheckedContinuation<ServerCapabilities, Never>] = [:]
            var probeCount = 0

            func wait(for target: RemoteProbeTarget) async -> ServerCapabilities {
                await withCheckedContinuation { cont in
                    lock.withLock {
                        probeCount += 1
                        continuations[target.endpoint.base] = cont
                    }
                }
            }

            func isWaiting(_ base: URL) -> Bool {
                lock.withLock { continuations[base] != nil }
            }

            func resolve(_ base: URL, with caps: ServerCapabilities) {
                let cont = lock.withLock { continuations.removeValue(forKey: base) }
                cont?.resume(returning: caps)
            }
        }

        let gate = Gate()
        let store = RemoteCapabilitiesStore { target in
            await gate.wait(for: target)
        }

        // Start probe for ep1.
        let t1 = RemoteProbeTarget(endpoint: ep1, fallbackMounted: nil)
        store.sync(targets: [id: t1], startProbing: true)
        XCTAssertEqual(store.state(for: id, matching: ep1), .probing)
        await waitUntil { gate.isWaiting(ep1.base) }

        // Switch to ep2 while ep1 probe is still in flight: stale entry clears immediately.
        let t2 = RemoteProbeTarget(endpoint: ep2, fallbackMounted: nil)
        store.sync(targets: [id: t2], startProbing: true)
        XCTAssertNil(store.state(for: id, matching: ep1))
        XCTAssertEqual(store.state(for: id, matching: ep2), .probing)
        // Resolving before the probe reaches the gate would drop the result.
        await waitUntil { gate.isWaiting(ep2.base) }

        // Late resolution for ep1 must NOT overwrite ep2's probing state.
        let ganymede = ServerCapabilities(serverKind: .ganymede, roomsList: true, collaboration: true, resourceUsage: true)
        gate.resolve(ep1.base, with: ganymede)
        await Task.yield()
        XCTAssertEqual(store.state(for: id, matching: ep2), .probing)

        // Resolve ep2 as stock Jupyter.
        let jupyter = ServerCapabilities(serverKind: .jupyter, roomsList: false, collaboration: false, resourceUsage: false)
        gate.resolve(ep2.base, with: jupyter)
        await waitUntil { store.capabilities(for: id, matching: ep2) != nil }
        XCTAssertEqual(store.capabilities(for: id, matching: ep2), jupyter)

        // Syncing again with the same endpoint reuses the cached result (no new probe).
        let countBefore = gate.probeCount
        store.sync(targets: [id: t2], startProbing: true)
        XCTAssertEqual(gate.probeCount, countBefore)
        XCTAssertEqual(store.capabilities(for: id, matching: ep2), jupyter)

        // Changing ONLY the token invalidates cached capabilities immediately.
        let t2NewToken = RemoteProbeTarget(endpoint: ep2NewToken, fallbackMounted: nil)
        store.sync(targets: [id: t2NewToken], startProbing: false)
        XCTAssertNil(store.state(for: id, matching: ep2NewToken))
        XCTAssertNil(store.state(for: id))

        // Recording a known result works directly and removing the remote clears it.
        store.record(ganymede, for: id, target: t2NewToken)
        XCTAssertEqual(store.capabilities(for: id, matching: ep2NewToken), ganymede)
        store.sync(targets: [:], startProbing: false)
        XCTAssertNil(store.state(for: id))
    }

    // MARK: - Password remotes (#706)

    func testAPasswordRemoteIsProbedThroughTheAppsMountAndATokenRemoteDirectly() throws {
        let direct = ServerEndpoint(base: URL(string: "https://lab:8888/")!, token: "")
        let mount = ServerEndpoint(base: URL(string: "http://127.0.0.1:8123/machines/lab/")!, token: "app")
        let password = Remote(name: "lab", serverURL: "https://lab:8888", signIn: .password)
        let token = Remote(name: "lab", serverURL: "https://lab:8888")

        let viaMount = try XCTUnwrap(RemoteProbeTarget.target(for: password, direct: direct, mount: mount))
        XCTAssertEqual(viaMount.endpoint, mount)
        XCTAssertNil(viaMount.fallbackMounted)
        XCTAssertEqual(viaMount.signIn, .password)
        XCTAssertTrue(ServerCapabilities.isMountedBaseURL(viaMount.endpoint.base))
        // No local server, no mount: nothing to probe through, so unknown.
        XCTAssertNil(RemoteProbeTarget.target(for: password, direct: direct, mount: nil))

        let probed = try XCTUnwrap(RemoteProbeTarget.target(for: token, direct: direct, mount: mount))
        XCTAssertEqual(probed.endpoint, direct)
        XCTAssertEqual(probed.fallbackMounted, mount)
        XCTAssertEqual(probed.signIn, .token)
        XCTAssertNotNil(RemoteProbeTarget.target(for: token, direct: direct, mount: nil))
        XCTAssertNotNil(RemoteProbeTarget.target(for: nil, direct: direct, mount: nil))
    }

    func testThePasswordIsPartOfTheCacheKeyAsADigestOnly() throws {
        let direct = ServerEndpoint(base: URL(string: "https://lab:8888/")!, token: "")
        let mount = ServerEndpoint(base: URL(string: "http://127.0.0.1:8123/machines/lab/")!, token: "app")
        let password = Remote(name: "lab", serverURL: "https://lab:8888", signIn: .password)
        let old = try XCTUnwrap(RemoteProbeTarget.target(for: password, direct: direct, mount: mount, secret: "hunter2"))
        let same = try XCTUnwrap(RemoteProbeTarget.target(for: password, direct: direct, mount: mount, secret: "hunter2"))
        let changed = try XCTUnwrap(RemoteProbeTarget.target(for: password, direct: direct, mount: mount, secret: "hunter3"))
        XCTAssertEqual(old.key, same.key)
        XCTAssertNotEqual(old.key, changed.key)
        XCTAssertEqual(old.secretDigest.count, 16)
        XCTAssertFalse(old.secretDigest.contains("hunter2"))
        XCTAssertEqual(RemoteProbeTarget.digest(of: ""), "")
        // SHA-256("abc") starts ba7816bf8f01cfea.
        XCTAssertEqual(RemoteProbeTarget.digest(of: "abc"), "ba7816bf8f01cfea")
    }

    @MainActor
    func testChangingAPasswordDropsTheCachedCapabilities() {
        let id = UUID()
        let mount = ServerEndpoint(base: URL(string: "http://127.0.0.1:8123/machines/lab/")!, token: "app")
        let jupyter = ServerCapabilities(serverKind: .jupyter, roomsList: false, collaboration: false, resourceUsage: nil)
        let store = RemoteCapabilitiesStore { _ in jupyter }
        let old = RemoteProbeTarget(
            endpoint: mount, fallbackMounted: nil, signIn: .password, serverURL: "https://lab:8888",
            secretDigest: RemoteProbeTarget.digest(of: "hunter2"))
        var changed = old
        changed.secretDigest = RemoteProbeTarget.digest(of: "hunter3")
        store.record(jupyter, for: id, target: old)
        XCTAssertNil(store.capabilities(for: id, matching: changed))
        store.sync(targets: [id: changed], startProbing: false)
        XCTAssertNil(store.state(for: id))
    }

    @MainActor
    func testTheCapabilityCacheKeyIncludesTheSignInKindAndURL() async {
        let id = UUID()
        let mount = ServerEndpoint(base: URL(string: "http://127.0.0.1:8123/machines/lab/")!, token: "app")
        let jupyter = ServerCapabilities(serverKind: .jupyter, roomsList: false, collaboration: false, resourceUsage: nil)
        let store = RemoteCapabilitiesStore { _ in jupyter }
        let asPassword = RemoteProbeTarget(
            endpoint: mount, fallbackMounted: nil, signIn: .password, serverURL: "https://lab:8888")
        store.record(jupyter, for: id, target: asPassword)
        XCTAssertEqual(store.capabilities(for: id, matching: asPassword), jupyter)

        // The same mount endpoint with another kind, or another URL behind it,
        // is another result.
        var asToken = asPassword
        asToken.signIn = .token
        var moved = asPassword
        moved.serverURL = "https://lab2:8888"
        XCTAssertNotEqual(asPassword.key, asToken.key)
        XCTAssertNil(store.capabilities(for: id, matching: asToken))
        XCTAssertNil(store.capabilities(for: id, matching: moved))

        // Syncing with the other kind drops the cached result.
        store.sync(targets: [id: asToken], startProbing: false)
        XCTAssertNil(store.state(for: id))
    }

    @MainActor
    func testRemoteCapabilitiesStoreRetriesUnknownResultWhenSettingsReopens() async {
        let id = UUID()
        let ep = ServerEndpoint(base: URL(string: "http://host1:8888/")!, token: "t1")
        let target = RemoteProbeTarget(endpoint: ep, fallbackMounted: nil)

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            var calls = 0
            func next() -> Int {
                lock.withLock {
                    calls += 1
                    return calls
                }
            }
        }

        let counter = Counter()
        let store = RemoteCapabilitiesStore { _ in
            let attempt = counter.next()
            if attempt == 1 { return .unknown }
            return ServerCapabilities(serverKind: .jupyter, roomsList: false, collaboration: false, resourceUsage: false)
        }

        store.sync(targets: [id: target], startProbing: true)
        await waitUntil { store.capabilities(for: id) != nil }
        XCTAssertEqual(store.capabilities(for: id), .unknown)

        // Reopening Settings (`sync(startProbing: true)`) retries the previously `.unknown` server.
        store.sync(targets: [id: target], startProbing: true)
        await waitUntil { store.capabilities(for: id)?.serverKind == .jupyter }
        XCTAssertEqual(store.capabilities(for: id)?.serverKind, .jupyter)
        XCTAssertEqual(counter.calls, 2)
    }

    @MainActor
    func testRemoteCapabilitiesStoreRefreshReplacesCacheAndBlocksSameEndpointStaleOverwrite() async {
        let id = UUID()
        let ep = ServerEndpoint(base: URL(string: "http://host1:8888/")!, token: "t1")
        let target = RemoteProbeTarget(endpoint: ep, fallbackMounted: nil)
        let ganymede = ServerCapabilities(serverKind: .ganymede, roomsList: true, collaboration: true, resourceUsage: true)
        let jupyter = ServerCapabilities(serverKind: .jupyter, roomsList: false, collaboration: false, resourceUsage: false)

        final class QueueGate: @unchecked Sendable {
            private let lock = NSLock()
            private var continuations: [CheckedContinuation<ServerCapabilities, Never>] = []

            func wait() async -> ServerCapabilities {
                await withCheckedContinuation { cont in
                    lock.withLock { continuations.append(cont) }
                }
            }

            var pendingCount: Int {
                lock.withLock { continuations.count }
            }

            func resolve(at index: Int, with caps: ServerCapabilities) {
                let cont: CheckedContinuation<ServerCapabilities, Never>? = lock.withLock {
                    guard index < continuations.count else { return nil }
                    return continuations[index]
                }
                cont?.resume(returning: caps)
            }
        }

        let gate = QueueGate()
        let store = RemoteCapabilitiesStore { _ in
            await gate.wait()
        }

        // Seed cache with `.ganymede`.
        store.record(ganymede, for: id, target: target)
        XCTAssertEqual(store.capabilities(for: id, matching: ep), ganymede)

        // 1. `refresh` on the same endpoint replaces a cached non-unknown result.
        store.refresh(id: id, target: target)
        XCTAssertEqual(store.state(for: id, matching: ep), .probing)
        await waitUntil { gate.pendingCount >= 1 }
        XCTAssertEqual(gate.pendingCount, 1)
        gate.resolve(at: 0, with: jupyter)
        await waitUntil { store.capabilities(for: id, matching: ep) == jupyter }
        XCTAssertEqual(store.capabilities(for: id, matching: ep), jupyter)

        // 2. Concurrent same-endpoint `refresh` race: generation guard blocks probe #1 from
        //    overwriting probe #2 even when probe #1 ignores cancellation and finishes last.
        store.refresh(id: id, target: target) // index 1 (generation A)
        await waitUntil { gate.pendingCount >= 2 }
        XCTAssertEqual(gate.pendingCount, 2)
        store.refresh(id: id, target: target) // index 2 (generation B, same endpoint)
        await waitUntil { gate.pendingCount >= 3 }
        XCTAssertEqual(gate.pendingCount, 3)

        // Resolve newer generation B first with `.ganymede`.
        gate.resolve(at: 2, with: ganymede)
        await waitUntil { store.capabilities(for: id, matching: ep) == ganymede }
        XCTAssertEqual(store.capabilities(for: id, matching: ep), ganymede)

        // Now resolve stale generation A late with `.jupyter` — must NOT overwrite `.ganymede`.
        gate.resolve(at: 1, with: jupyter)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertEqual(store.capabilities(for: id, matching: ep), ganymede)
    }

    @MainActor
    func testRemoteCapabilitiesStoreCancelAllCancelsAndClearsInFlightProbes() async {
        let id1 = UUID()
        let id2 = UUID()
        let t1 = RemoteProbeTarget(
            endpoint: ServerEndpoint(base: URL(string: "http://host1:8888/")!, token: "t1"),
            fallbackMounted: nil
        )
        let t2 = RemoteProbeTarget(
            endpoint: ServerEndpoint(base: URL(string: "http://host2:8888/")!, token: "t2"),
            fallbackMounted: nil
        )

        final class CancelTracker: @unchecked Sendable {
            private let lock = NSLock()
            private var continuations: [CheckedContinuation<ServerCapabilities, Never>] = []
            var cancelled = 0

            func wait() async -> ServerCapabilities {
                await withTaskCancellationHandler {
                    await withCheckedContinuation { cont in
                        lock.withLock { continuations.append(cont) }
                    }
                } onCancel: {
                    lock.withLock { cancelled += 1 }
                }
            }

            var pendingCount: Int { lock.withLock { continuations.count } }
            var cancelledCount: Int { lock.withLock { cancelled } }

            func resolveAll(with caps: ServerCapabilities) {
                let all = lock.withLock {
                    let copy = continuations
                    continuations.removeAll()
                    return copy
                }
                for cont in all { cont.resume(returning: caps) }
            }
        }

        let tracker = CancelTracker()
        let store = RemoteCapabilitiesStore { _ in
            await tracker.wait()
        }

        store.sync(targets: [id1: t1, id2: t2], startProbing: true)
        XCTAssertEqual(store.state(for: id1), .probing)
        XCTAssertEqual(store.state(for: id2), .probing)
        await waitUntil { tracker.pendingCount >= 2 }

        store.cancelAll()
        XCTAssertNil(store.state(for: id1))
        XCTAssertNil(store.state(for: id2))
        XCTAssertEqual(tracker.cancelledCount, 2)

        // Late resolution after cancelAll must not populate entries.
        let ganymede = ServerCapabilities(serverKind: .ganymede, roomsList: true, collaboration: true, resourceUsage: true)
        tracker.resolveAll(with: ganymede)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertNil(store.state(for: id1))
        XCTAssertNil(store.state(for: id2))
    }

    @MainActor
    func testRemoteCapabilitiesStorePreservesUpdatedFallbackMountedAndRetriesPreMountUnknown() async {
        let id = UUID()
        let ep = ServerEndpoint(base: URL(string: "http://100.64.0.5:8888/")!, token: "t1")
        let mount = ServerEndpoint(base: URL(string: "http://127.0.0.1:8123/machines/m1/")!, token: "app-tok")
        let ganymede = ServerCapabilities(serverKind: .ganymede, roomsList: true, collaboration: true, resourceUsage: true)
        let jupyter = ServerCapabilities(serverKind: .jupyter, roomsList: false, collaboration: false, resourceUsage: nil)

        final class MountGate: @unchecked Sendable {
            private let lock = NSLock()
            private var continuations: [(RemoteProbeTarget, CheckedContinuation<ServerCapabilities, Never>)] = []

            func wait(for target: RemoteProbeTarget) async -> ServerCapabilities {
                await withCheckedContinuation { cont in
                    lock.withLock { continuations.append((target, cont)) }
                }
            }

            var count: Int { lock.withLock { continuations.count } }
            func target(at index: Int) -> RemoteProbeTarget? {
                lock.withLock { index < continuations.count ? continuations[index].0 : nil }
            }
            func resolve(at index: Int, with caps: ServerCapabilities) {
                let cont: CheckedContinuation<ServerCapabilities, Never>? = lock.withLock {
                    guard index < continuations.count else { return nil }
                    return continuations[index].1
                }
                cont?.resume(returning: caps)
            }
        }

        // Case 1: `fallbackMounted` arrives mid-flight while direct probe succeeds — updated
        // `fallbackMounted` is preserved (not overwritten back to `nil`).
        let gate1 = MountGate()
        let store1 = RemoteCapabilitiesStore { target in await gate1.wait(for: target) }
        store1.sync(targets: [id: RemoteProbeTarget(endpoint: ep, fallbackMounted: nil)], startProbing: true)
        await waitUntil { gate1.count >= 1 }
        XCTAssertEqual(gate1.count, 1)
        store1.sync(targets: [id: RemoteProbeTarget(endpoint: ep, fallbackMounted: mount)], startProbing: false)
        gate1.resolve(at: 0, with: ganymede)
        await waitUntil { store1.capabilities(for: id) == ganymede }
        XCTAssertEqual(store1.target(for: id)?.fallbackMounted, mount)

        // Case 2: `fallbackMounted` arrives mid-flight while ATS-blocked pre-mount probe returns
        // `.unknown` — store automatically retries with the newly available `fallbackMounted`.
        let gate2 = MountGate()
        let store2 = RemoteCapabilitiesStore { target in await gate2.wait(for: target) }
        store2.sync(targets: [id: RemoteProbeTarget(endpoint: ep, fallbackMounted: nil)], startProbing: true)
        await waitUntil { gate2.count >= 1 }
        XCTAssertEqual(gate2.count, 1)
        XCTAssertNil(gate2.target(at: 0)?.fallbackMounted)

        // Local server finishes starting mid-flight.
        store2.sync(targets: [id: RemoteProbeTarget(endpoint: ep, fallbackMounted: mount)], startProbing: false)
        gate2.resolve(at: 0, with: .unknown)

        // Store immediately launches retry probe with `fallbackMounted == mount`.
        await waitUntil { gate2.count >= 2 }
        XCTAssertEqual(gate2.count, 2)
        XCTAssertEqual(gate2.target(at: 1)?.fallbackMounted, mount)
        gate2.resolve(at: 1, with: jupyter)
        await waitUntil { store2.capabilities(for: id) == jupyter }
        XCTAssertEqual(store2.capabilities(for: id), jupyter)
        XCTAssertEqual(store2.target(for: id)?.fallbackMounted, mount)
    }

    func testStockJupyterSessionWithoutMetricsHidesMemoryCleanly() {
        let session = PageState.Session(
            id: "s1",
            path: "nb.ipynb",
            kernel: "Python 3",
            state: "idle",
            memory: nil
        )
        XCTAssertNil(session.memoryLabel)
        var pageState = PageState()
        pageState.path = "nb.ipynb"
        pageState.running = [session]
        let bar = StatusBarContent.make(header: nil, state: pageState)
        XCTAssertNil(bar.memory)
    }
}
