#if os(macOS)
import Foundation
import ServiceManagement
import XCTest

/// Unit tests for the Mac menu bar extra's view-model formatting, kernel
/// parsing, and controller refresh logic (#924).
final class MenuBarTests: XCTestCase {
    private struct FakeError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private final class FakeService: BackgroundServerService, @unchecked Sendable {
        var status: SMAppService.Status = .notRegistered
        func register() throws {}
        func unregister() throws {}
        func openLoginItemsSettings() {}
    }

    // MARK: Server mode formatting

    func testServerStatusFormatsBackgroundAndEmbeddedStates() {
        let backgroundRunning = MenuBarSnapshot.make(
            backgroundStatus: .enabled,
            backgroundRunning: true,
            embeddedRunning: true,
            embeddedError: nil,
            mcpMode: .off,
            tailnetShare: false,
            tailnetURL: nil,
            tailnetError: nil,
            kernels: []
        )
        XCTAssertEqual(backgroundRunning.serverMode, .backgroundRunning)
        XCTAssertEqual(backgroundRunning.serverLine, "Server: Background (running)")

        let backgroundEnabled = MenuBarSnapshot.make(
            backgroundStatus: .enabled,
            backgroundRunning: false,
            embeddedRunning: true,
            embeddedError: nil,
            mcpMode: .off,
            tailnetShare: false,
            tailnetURL: nil,
            tailnetError: nil,
            kernels: []
        )
        XCTAssertEqual(backgroundEnabled.serverMode, .backgroundEnabled)
        XCTAssertEqual(backgroundEnabled.serverLine, "Server: Background (enabled)")

        let needsApproval = MenuBarSnapshot.make(
            backgroundStatus: .requiresApproval,
            backgroundRunning: false,
            embeddedRunning: true,
            embeddedError: nil,
            mcpMode: .off,
            tailnetShare: false,
            tailnetURL: nil,
            tailnetError: nil,
            kernels: []
        )
        XCTAssertEqual(needsApproval.serverMode, .backgroundNeedsApproval)
        XCTAssertEqual(needsApproval.serverLine, "Server: Background (needs approval)")

        let embedded = MenuBarSnapshot.make(
            backgroundStatus: .notRegistered,
            backgroundRunning: false,
            embeddedRunning: true,
            embeddedError: nil,
            mcpMode: .off,
            tailnetShare: false,
            tailnetURL: nil,
            tailnetError: nil,
            kernels: []
        )
        XCTAssertEqual(embedded.serverMode, .embeddedRunning)
        XCTAssertEqual(embedded.serverLine, "Server: Embedded (running)")

        let failed = MenuBarSnapshot.make(
            backgroundStatus: .notRegistered,
            backgroundRunning: false,
            embeddedRunning: false,
            embeddedError: "port in use",
            mcpMode: .off,
            tailnetShare: false,
            tailnetURL: nil,
            tailnetError: nil,
            kernels: []
        )
        XCTAssertEqual(failed.serverMode, .failed("port in use"))
        XCTAssertEqual(failed.serverLine, "Server: Error (port in use)")

        let stopped = MenuBarSnapshot.make(
            backgroundStatus: .notRegistered,
            backgroundRunning: false,
            embeddedRunning: false,
            embeddedError: nil,
            mcpMode: .off,
            tailnetShare: false,
            tailnetURL: nil,
            tailnetError: nil,
            kernels: []
        )
        XCTAssertEqual(stopped.serverMode, .stopped)
        XCTAssertEqual(stopped.serverLine, "Server: Stopped")
    }

    // MARK: MCP and Tailnet formatting

    func testMCPStatusFormatsEveryMode() {
        let cases: [(MCPMode, String)] = [
            (.off, "MCP: Off"),
            (.readOnly, "MCP: Read only"),
            (.editOnly, "MCP: Edit, don’t run"),
            (.full, "MCP: Edit and run"),
        ]
        for (mode, expected) in cases {
            let snapshot = MenuBarSnapshot.make(
                backgroundStatus: .notRegistered,
                backgroundRunning: false,
                embeddedRunning: true,
                embeddedError: nil,
                mcpMode: mode,
                tailnetShare: false,
                tailnetURL: nil,
                tailnetError: nil,
                kernels: []
            )
            XCTAssertEqual(snapshot.mcpLine, expected)
        }
    }

    func testTailnetStatusFormatsOffStartingSharedAndError() {
        let off = MenuBarSnapshot.make(
            backgroundStatus: .notRegistered,
            backgroundRunning: false,
            embeddedRunning: true,
            embeddedError: nil,
            mcpMode: .off,
            tailnetShare: false,
            tailnetURL: URL(string: "https://box.tail1234.ts.net/"),
            tailnetError: "ignored when off",
            kernels: []
        )
        XCTAssertEqual(off.tailnet, .off)
        XCTAssertEqual(off.tailnetLine, "Tailnet: Off")

        let starting = MenuBarSnapshot.make(
            backgroundStatus: .notRegistered,
            backgroundRunning: false,
            embeddedRunning: true,
            embeddedError: nil,
            mcpMode: .off,
            tailnetShare: true,
            tailnetURL: nil,
            tailnetError: nil,
            kernels: []
        )
        XCTAssertEqual(starting.tailnet, .starting)
        XCTAssertEqual(starting.tailnetLine, "Tailnet: Sharing…")

        let shared = MenuBarSnapshot.make(
            backgroundStatus: .notRegistered,
            backgroundRunning: false,
            embeddedRunning: true,
            embeddedError: nil,
            mcpMode: .off,
            tailnetShare: true,
            tailnetURL: URL(string: "https://box.tail1234.ts.net/"),
            tailnetError: nil,
            kernels: []
        )
        XCTAssertEqual(shared.tailnet, .shared("box.tail1234.ts.net"))
        XCTAssertEqual(shared.tailnetLine, "Tailnet: Shared (box.tail1234.ts.net)")

        let failed = MenuBarSnapshot.make(
            backgroundStatus: .notRegistered,
            backgroundRunning: false,
            embeddedRunning: true,
            embeddedError: nil,
            mcpMode: .off,
            tailnetShare: true,
            tailnetURL: nil,
            tailnetError: "tailscale not signed in",
            kernels: []
        )
        XCTAssertEqual(failed.tailnet, .error("tailscale not signed in"))
        XCTAssertEqual(failed.tailnetLine, "Tailnet: Error (tailscale not signed in)")

        // When the background server is enabled, it owns tailnet serving via ganymede.toml (#954).
        let backgroundManaged = MenuBarSnapshot.make(
            backgroundStatus: .enabled,
            backgroundRunning: true,
            embeddedRunning: true,
            embeddedError: nil,
            mcpMode: .off,
            tailnetShare: true,
            tailnetURL: nil,
            tailnetError: nil,
            kernels: []
        )
        XCTAssertEqual(backgroundManaged.tailnet, .backgroundManaged)
        XCTAssertEqual(backgroundManaged.tailnetLine, "Tailnet: Background server (ganymede.toml)")
    }

    // MARK: Running kernels formatting & parsing

    func testRunningKernelsFormattingForEmptyPopulatedAndErrorStates() {
        let empty = MenuBarSnapshot.make(
            backgroundStatus: .notRegistered,
            backgroundRunning: false,
            embeddedRunning: true,
            embeddedError: nil,
            mcpMode: .off,
            tailnetShare: false,
            tailnetURL: nil,
            tailnetError: nil,
            kernels: []
        )
        XCTAssertEqual(empty.kernelsHeader, "Running Kernels")
        XCTAssertEqual(empty.emptyKernelsLine, "No running kernels")

        let errored = MenuBarSnapshot.make(
            backgroundStatus: .notRegistered,
            backgroundRunning: false,
            embeddedRunning: true,
            embeddedError: nil,
            mcpMode: .off,
            tailnetShare: false,
            tailnetURL: nil,
            tailnetError: nil,
            kernels: [],
            kernelsError: "connection refused"
        )
        XCTAssertEqual(errored.emptyKernelsLine, "Kernels unavailable: connection refused")

        let kernels = [
            MenuBarKernel(id: "k1", name: "python3", notebook: "orbits", state: "busy"),
            MenuBarKernel(id: "k2", name: "cdp-node", notebook: nil, state: "idle"),
            MenuBarKernel(id: "k3", name: "julia", notebook: "scratch", state: nil),
        ]
        let populated = MenuBarSnapshot.make(
            backgroundStatus: .notRegistered,
            backgroundRunning: false,
            embeddedRunning: true,
            embeddedError: nil,
            mcpMode: .off,
            tailnetShare: false,
            tailnetURL: nil,
            tailnetError: nil,
            kernels: kernels
        )
        XCTAssertEqual(populated.kernelsHeader, "Running Kernels (3)")
        XCTAssertEqual(kernels[0].label, "orbits · python3 · Busy")
        XCTAssertEqual(kernels[1].label, "cdp-node · Idle")
        XCTAssertEqual(kernels[2].label, "scratch · julia")
    }

    func testParseKernelsCombinesSessionsAndStandaloneKernels() throws {
        let sessionsJSON = """
        [
          {
            "id": "s1",
            "path": "notes/Galilean moons.ipynb",
            "name": "Galilean moons.ipynb",
            "kernel": {
              "id": "k1",
              "name": "cdp-node",
              "execution_state": "idle"
            }
          },
          {
            "id": "s2",
            "path": "analysis.ipynb",
            "kernel": {
              "id": "k2",
              "name": "python3",
              "execution_state": "busy"
            }
          }
        ]
        """
        let kernelsJSON = """
        [
          { "id": "k1", "name": "cdp-node", "execution_state": "idle" },
          { "id": "k3", "name": "python3", "execution_state": "starting" }
        ]
        """
        let parsed = MenuBarSnapshot.parseKernels(
            sessionsData: Data(sessionsJSON.utf8),
            kernelsData: Data(kernelsJSON.utf8)
        )
        XCTAssertEqual(parsed, [
            MenuBarKernel(id: "k3", name: "python3", notebook: nil, sessionPath: nil, state: "starting"),
            MenuBarKernel(id: "k2", name: "python3", notebook: "analysis", sessionPath: "analysis.ipynb", state: "busy"),
            MenuBarKernel(
                id: "k1", name: "cdp-node", notebook: "Galilean moons",
                sessionPath: "notes/Galilean moons.ipynb", state: "idle"
            ),
        ])
        XCTAssertEqual(MenuBarSnapshot.parseKernels(sessionsData: Data("not json".utf8)), [])
    }

    // MARK: Controller refresh

    @MainActor
    func testControllerRefreshesKernelsAndBackgroundStatus() async {
        let service = FakeService()
        service.status = .notRegistered
        let sample = [
            MenuBarKernel(id: "k1", name: "python3", notebook: "demo", state: "idle"),
        ]
        let endpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:8888/")!, token: "tok")

        let controller = MenuBarController(
            service: service,
            fetchKernels: { endpoints in
                XCTAssertEqual(endpoints, [endpoint])
                return sample
            },
            fetchExecutions: { _ in .unsupported }
        )
        await controller.refresh(endpoints: [endpoint])
        XCTAssertEqual(controller.kernels, sample)
        XCTAssertNil(controller.kernelsError)
        XCTAssertEqual(controller.backgroundStatus, .notRegistered)

        // Updating background status is reflected immediately.
        service.status = .enabled
        controller.refreshBackgroundStatus()
        XCTAssertEqual(controller.backgroundStatus, .enabled)

        // No endpoints clears the list without calling the fetcher.
        await controller.refresh(endpoints: [])
        XCTAssertEqual(controller.kernels, [])
        XCTAssertNil(controller.kernelsError)
    }

    private final class ToggleFetcher: @unchecked Sendable {
        var shouldFail = false
        let sample = [
            MenuBarKernel(id: "k1", name: "python3", notebook: "demo", state: "idle"),
        ]
        func fetch(_ endpoints: [ServerEndpoint]) async throws -> [MenuBarKernel] {
            if shouldFail { throw FakeError(message: "server unreachable") }
            return sample
        }
    }

    @MainActor
    func testControllerSurfacesKernelFetchError() async {
        let service = FakeService()
        let endpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:8888/")!, token: "tok")
        let fetcher = ToggleFetcher()
        let controller = MenuBarController(
            service: service,
            fetchKernels: { endpoints in
                try await fetcher.fetch(endpoints)
            },
            fetchExecutions: { _ in .unsupported }
        )

        await controller.refresh(endpoints: [endpoint])
        XCTAssertEqual(controller.kernels, fetcher.sample)
        XCTAssertNil(controller.kernelsError)

        // A later failure clears stale kernels so the error line shows.
        fetcher.shouldFail = true
        await controller.refresh(endpoints: [endpoint])
        XCTAssertEqual(controller.kernels, [])
        XCTAssertEqual(controller.kernelsError, "server unreachable")
    }

    // MARK: Kernel control actions (#953)

    func testKernelActionRequestsUseExpectedMethodPathAndAuth() throws {
        let endpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:8888/")!, token: "secret-tok")

        let interrupt = try MenuBarKernelAction.request(for: .interrupt, kernelID: "k-123", on: endpoint)
        XCTAssertEqual(interrupt.httpMethod, "POST")
        XCTAssertEqual(interrupt.url?.absoluteString, "http://127.0.0.1:8888/api/kernels/k-123/interrupt")
        XCTAssertEqual(interrupt.value(forHTTPHeaderField: "Authorization"), "token secret-tok")

        let restart = try MenuBarKernelAction.request(for: .restart, kernelID: "k-123", on: endpoint)
        XCTAssertEqual(restart.httpMethod, "POST")
        XCTAssertEqual(restart.url?.absoluteString, "http://127.0.0.1:8888/api/kernels/k-123/restart")
        XCTAssertEqual(restart.value(forHTTPHeaderField: "Authorization"), "token secret-tok")

        let shutDown = try MenuBarKernelAction.request(for: .shutDown, kernelID: "k-123", on: endpoint)
        XCTAssertEqual(shutDown.httpMethod, "DELETE")
        XCTAssertEqual(shutDown.url?.absoluteString, "http://127.0.0.1:8888/api/kernels/k-123")
        XCTAssertEqual(shutDown.value(forHTTPHeaderField: "Authorization"), "token secret-tok")

        XCTAssertThrowsError(try MenuBarKernelAction.request(for: .interrupt, kernelID: "", on: endpoint))
        XCTAssertThrowsError(try MenuBarKernelAction.request(for: .shutDown, kernelID: "../bad", on: endpoint))
    }

    private final class ActionRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [URLRequest] = []
        var nextError: Error?

        func record(_ request: URLRequest) throws {
            lock.lock()
            defer { lock.unlock() }
            recorded.append(request)
            if let nextError { throw nextError }
        }

        var requests: [URLRequest] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }
    }

    private final class RefreshCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        func increment() {
            lock.lock()
            defer { lock.unlock() }
            count += 1
        }
        var value: Int {
            lock.lock()
            defer { lock.unlock() }
            return count
        }
    }

    @MainActor
    func testControllerPerformsKernelActionsRefreshesAndSurfacesErrors() async {
        let service = FakeService()
        let endpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:8888/")!, token: "tok-1")
        let kernel = MenuBarKernel(
            id: "kern-42", name: "python3", notebook: "orbits", state: "busy", endpoint: endpoint
        )
        let recorder = ActionRecorder()
        let refreshes = RefreshCounter()

        let controller = MenuBarController(
            service: service,
            fetchKernels: { _ in
                refreshes.increment()
                return []
            },
            fetchExecutions: { _ in .unsupported },
            performAction: { request in
                try recorder.record(request)
            }
        )

        // All three actions send the expected request and refresh immediately.
        await controller.perform(.interrupt, on: kernel)
        await controller.perform(.restart, on: kernel)
        await controller.perform(.shutDown, on: kernel)

        XCTAssertNil(controller.actionError)
        XCTAssertEqual(refreshes.value, 3)
        XCTAssertEqual(recorder.requests.map(\.httpMethod), ["POST", "POST", "DELETE"])
        XCTAssertEqual(
            recorder.requests.map { $0.url?.path },
            ["/api/kernels/kern-42/interrupt", "/api/kernels/kern-42/restart", "/api/kernels/kern-42"]
        )
        XCTAssertTrue(recorder.requests.allSatisfy {
            $0.value(forHTTPHeaderField: "Authorization") == "token tok-1"
        })

        // Errors are surfaced cleanly and never dropped.
        recorder.nextError = MenuBarController.HTTPFailure(statusCode: 500, message: "kernel gone")
        await controller.perform(.restart, on: kernel)
        XCTAssertEqual(controller.actionError, "Couldn’t restart orbits: HTTP 500: kernel gone")
        XCTAssertEqual(refreshes.value, 3)

        // A later successful action clears the error.
        recorder.nextError = nil
        await controller.perform(.shutDown, on: kernel)
        XCTAssertNil(controller.actionError)
        XCTAssertEqual(refreshes.value, 4)

        // Missing server endpoint surfaces an error instead of silently doing nothing.
        let detached = MenuBarKernel(id: "kern-99", name: "python3", notebook: nil, state: "idle")
        await controller.perform(.interrupt, on: detached)
        XCTAssertEqual(controller.actionError, "Couldn’t interrupt python3: no active server.")
    }

    // MARK: Recent executions decoding, formatting, and 404 fallback (#953)

    func testExecutionDecodingFormattingAndRequestURL() throws {
        let endpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:8888/")!, token: "tok-exec")
        let request = MenuBarExecution.request(on: endpoint, limit: 10)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:8888/api/executions?limit=10")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "token tok-exec")

        let json = """
        [
          {
            "execution_id": "req-4",
            "kernel_id": "5b140482-3d46-486f-8a0c-637e047675f2",
            "notebook": "reports/package-stats.ipynb",
            "cell_id": "cell-2",
            "run_by": "mcp-client",
            "started_at": "2026-11-28T17:10:04.120411Z",
            "finished_at": null,
            "status": "running"
          },
          {
            "execution_id": "req-3",
            "kernel_id": "5b140482-3d46-486f-8a0c-637e047675f2",
            "notebook": "reports/package-stats.ipynb",
            "cell_id": "cell-1",
            "run_by": "demo",
            "started_at": "2026-11-28T17:10:01.005000Z",
            "finished_at": "2026-11-28T17:10:01.215000Z",
            "status": "ok"
          },
          {
            "execution_id": "req-2",
            "kernel_id": "abcd1234-0000-0000-0000-000000000000",
            "notebook": null,
            "cell_id": null,
            "run_by": null,
            "started_at": "2026-11-28T17:09:00Z",
            "finished_at": "2026-11-28T17:09:01.5Z",
            "status": "error"
          },
          {
            "execution_id": "req-1",
            "kernel_id": "abcd1234-0000-0000-0000-000000000000",
            "notebook": "scratch.ipynb",
            "cell_id": "c9",
            "run_by": null,
            "started_at": "2026-11-28T17:05:00Z",
            "finished_at": "2026-11-28T17:07:05Z",
            "status": "aborted"
          }
        ]
        """
        let decoded = try MenuBarExecution.parse(json: Data(json.utf8))
        XCTAssertEqual(decoded.count, 4)
        let now = try XCTUnwrap(MenuBarExecution.parseISO8601("2026-11-28T17:10:08.120411Z"))
        XCTAssertEqual(decoded[0].label(now: now), "package-stats · Running · mcp-client · 4s")
        XCTAssertEqual(decoded[1].label(now: now), "package-stats · OK · demo · 210ms")
        XCTAssertEqual(decoded[2].label(now: now), "abcd1234 · Error · 1.5s")
        XCTAssertEqual(decoded[3].label(now: now), "scratch · Aborted · 2m 5s")
    }

    @MainActor
    func testLoadExecutionsHandles404AsUnsupportedAnd200AsLoaded() async throws {
        let endpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:8888/")!, token: "tok")

        // 404 from an older server -> .unsupported without throwing.
        let older = try await MenuBarController.loadExecutions(from: [endpoint], limit: 10) { _ in
            (Data(), 404)
        }
        XCTAssertEqual(older, .unsupported)

        // Controller omits the Recent Executions section on 404 with no error.
        let service = FakeService()
        let controller = MenuBarController(
            service: service,
            fetchKernels: { _ in [] },
            fetchExecutions: { _ in .unsupported }
        )
        await controller.refresh(endpoints: [endpoint])
        XCTAssertNil(controller.executions)
        XCTAssertNil(controller.executionsError)
        let hiddenSnapshot = controller.snapshot(
            backgroundRunning: false, embeddedRunning: true, embeddedError: nil,
            mcpMode: .off, tailnetShare: false, tailnetURL: nil, tailnetError: nil
        )
        XCTAssertFalse(hiddenSnapshot.showRecentExecutions)

        // 200 with records -> .loaded sorted newest-first and shown in snapshot.
        let body = """
        [
          {
            "execution_id": "e1",
            "kernel_id": "k1",
            "notebook": "a.ipynb",
            "cell_id": "c1",
            "run_by": "alice",
            "started_at": "2026-11-28T17:10:01Z",
            "finished_at": "2026-11-28T17:10:02Z",
            "status": "ok"
          },
          {
            "execution_id": "e2",
            "kernel_id": "k1",
            "notebook": "b.ipynb",
            "cell_id": "c2",
            "run_by": null,
            "started_at": "2026-11-28T17:10:05Z",
            "finished_at": null,
            "status": "running"
          }
        ]
        """
        let loaded = try await MenuBarController.loadExecutions(from: [endpoint], limit: 10) { _ in
            (Data(body.utf8), 200)
        }
        guard case .loaded(let records) = loaded else {
            return XCTFail("expected .loaded, got \(loaded)")
        }
        XCTAssertEqual(records.map(\.executionID), ["e2", "e1"])

        let activeController = MenuBarController(
            service: service,
            fetchKernels: { _ in [] },
            fetchExecutions: { _ in loaded }
        )
        await activeController.refresh(endpoints: [endpoint])
        let shownSnapshot = activeController.snapshot(
            backgroundRunning: false, embeddedRunning: true, embeddedError: nil,
            mcpMode: .off, tailnetShare: false, tailnetURL: nil, tailnetError: nil
        )
        XCTAssertTrue(shownSnapshot.showRecentExecutions)
        XCTAssertEqual(shownSnapshot.executions?.map(\.executionID), ["e2", "e1"])

        // Non-404 HTTP error throws instead of silently hiding.
        do {
            _ = try await MenuBarController.loadExecutions(from: [endpoint], limit: 10) { _ in
                (Data(#"{"message":"internal error"}"#.utf8), 500)
            }
            XCTFail("expected HTTP 500 to throw")
        } catch let failure as MenuBarController.HTTPFailure {
            XCTAssertEqual(failure, .init(statusCode: 500, message: "internal error"))
        }
    }

    // MARK: In-app kernel filtering (#1091)

    func testInAppKernelConstantsMatchAppKernelsAndAppURL() {
        XCTAssertEqual(MenuBarKernelFilter.inAppTypeScriptKernelName, AppKernels.inAppKernelName)
        let appDisplayNames = Set(
            AppKernels.providerSpecs.compactMap { ($0["display_name"] as? String)?.lowercased() }
        )
        XCTAssertEqual(MenuBarKernelFilter.inAppDisplayNames, appDisplayNames)
        XCTAssertEqual(MenuBarKernel.urlScheme, AppURL.scheme)
    }

    func testParseKernelsFiltersInAppKernelsWhilePreservingOSKernels() {
        let sessionsJSON = """
        [
          {
            "id": "s1",
            "path": "notes/ts-in-app.ipynb",
            "kernel": { "id": "k-ts", "name": "cdp-browser", "execution_state": "idle" }
          },
          {
            "id": "s2",
            "path": "notes/pyodide.ipynb",
            "kernel": { "id": "k-pyodide", "name": "python", "execution_state": "busy" }
          },
          {
            "id": "s3",
            "path": "notes/custom-provider.ipynb",
            "kernel": { "id": "k-prov", "name": "custom-in-app", "execution_state": "idle", "provider": true }
          },
          {
            "id": "s4",
            "path": "notes/real-python.ipynb",
            "kernel": { "id": "k-py3", "name": "python3", "execution_state": "idle" }
          }
        ]
        """
        let kernelsJSON = """
        [
          { "id": "k-standalone-ts", "name": "cdp-browser", "execution_state": "idle" },
          { "id": "k-standalone-prov", "name": "lua", "execution_state": "idle", "provider": true },
          { "id": "k-node", "name": "cdp-node", "execution_state": "busy", "provider": false }
        ]
        """
        let pyodideSpecsJSON = """
        {
          "kernelspecs": {
            "cdp-browser": {
              "name": "cdp-browser",
              "spec": { "display_name": "TypeScript (cdp-kernel, in app)", "language": "typescript" }
            },
            "python": {
              "name": "python",
              "spec": { "display_name": "Python (Pyodide, in app)", "language": "python", "argv": [] }
            },
            "python3": {
              "name": "python3",
              "spec": { "display_name": "Python 3", "language": "python", "argv": ["/usr/bin/python3", "-m", "ipykernel_launcher"] }
            },
            "cdp-node": {
              "name": "cdp-node",
              "spec": { "display_name": "TypeScript (Node)", "language": "typescript", "argv": ["cdp-kernel"] }
            }
          }
        }
        """

        let filtered = MenuBarSnapshot.parseKernels(
            sessionsData: Data(sessionsJSON.utf8),
            kernelsData: Data(kernelsJSON.utf8),
            kernelspecsData: Data(pyodideSpecsJSON.utf8)
        )
        XCTAssertEqual(filtered.map(\.id), ["k-node", "k-py3"])

        // When a real OS kernelspec is named `python` (with a non-empty argv
        // and non-in-app display name), it is preserved.
        let osPythonSpecsJSON = """
        {
          "kernelspecs": {
            "python": {
              "name": "python",
              "spec": { "display_name": "Python (venv)", "language": "python", "argv": ["/venv/bin/python", "-m", "ipykernel_launcher"] }
            }
          }
        }
        """
        let preserved = MenuBarSnapshot.parseKernels(
            sessionsData: Data(sessionsJSON.utf8),
            kernelsData: Data(kernelsJSON.utf8),
            kernelspecsData: Data(osPythonSpecsJSON.utf8)
        )
        XCTAssertEqual(preserved.map(\.id), ["k-node", "k-pyodide", "k-py3"])

        // Without kernelspecs, `cdp-browser` and `"provider": true` are still excluded.
        let withoutSpecs = MenuBarSnapshot.parseKernels(
            sessionsData: Data(sessionsJSON.utf8),
            kernelsData: Data(kernelsJSON.utf8),
            kernelspecsData: nil
        )
        XCTAssertEqual(withoutSpecs.map(\.id), ["k-node", "k-pyodide", "k-py3"])

        // A session kernel excluded via `"provider": true` does not sneak back in
        // from `/api/kernels` even when `/api/kernels` omits `"provider"`.
        let kernelsWithoutProviderFlag = """
        [
          { "id": "k-prov", "name": "custom-in-app", "execution_state": "idle" },
          { "id": "k-node", "name": "cdp-node", "execution_state": "busy" }
        ]
        """
        let deduped = MenuBarSnapshot.parseKernels(
            sessionsData: Data(sessionsJSON.utf8),
            kernelsData: Data(kernelsWithoutProviderFlag.utf8),
            kernelspecsData: Data(pyodideSpecsJSON.utf8)
        )
        XCTAssertEqual(deduped.map(\.id), ["k-node", "k-py3"])
    }

    func testInAppSpecNamesIsolatedEmptyArgvDisplayNameGatewayAndMissingSpec() {
        let specsJSON = """
        {
          "kernelspecs": {
            "remote-py": {
              "name": "remote-py",
              "gateway": true,
              "spec": { "display_name": "Remote Python", "language": "python", "argv": [] }
            },
            "malformed-entry": {
              "name": "malformed-entry"
            },
            "empty-argv-only": {
              "name": "empty-argv-only",
              "spec": { "display_name": "Custom Provider Kernel", "language": "ruby", "argv": [] }
            },
            "display-name-only": {
              "name": "display-name-only",
              "spec": { "display_name": "Python (Pyodide, in app)", "language": "python", "argv": ["/usr/bin/env", "python"] }
            },
            "os-python": {
              "name": "os-python",
              "spec": { "display_name": "Python 3", "language": "python", "argv": ["/usr/bin/python3", "-m", "ipykernel_launcher"] }
            }
          }
        }
        """
        let names = MenuBarKernelFilter.inAppSpecNames(from: Data(specsJSON.utf8))
        XCTAssertFalse(names.contains("remote-py"), "gateway specs with empty argv must be preserved")
        XCTAssertFalse(names.contains("malformed-entry"), "entries missing spec must not be classified as in-app")
        XCTAssertFalse(names.contains("os-python"))
        XCTAssertTrue(names.contains("empty-argv-only"), "empty argv alone classifies a non-gateway spec as in-app")
        XCTAssertTrue(names.contains("display-name-only"), "in-app display_name alone classifies a spec as in-app")
    }

    func testLoadKernelsFetchesKernelspecsToFilterPyodide() async throws {
        let endpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:8888/")!, token: "tok")
        let sessions = """
        [
          { "id": "s1", "path": "a.ipynb", "kernel": { "id": "k1", "name": "python", "execution_state": "idle" } },
          { "id": "s2", "path": "b.ipynb", "kernel": { "id": "k2", "name": "python3", "execution_state": "busy" } }
        ]
        """
        let specs = """
        {
          "kernelspecs": {
            "python": { "name": "python", "spec": { "display_name": "Python (Pyodide, in app)" } },
            "python3": { "name": "python3", "spec": { "display_name": "Python 3", "argv": ["python3"] } }
          }
        }
        """
        let loaded = try await MenuBarController.loadKernels(from: [endpoint]) { request in
            switch request.url?.path {
            case "/api/sessions": return (Data(sessions.utf8), 200)
            case "/api/kernels": return (Data("[]".utf8), 200)
            case "/api/kernelspecs": return (Data(specs.utf8), 200)
            default: return (Data(), 404)
            }
        }
        XCTAssertEqual(loaded.map(\.id), ["k2"])
        XCTAssertEqual(loaded.first?.sessionPath, "b.ipynb")
    }

    // MARK: Open Notebook URL builder (#1091)

    func testOpenNotebookURLResolvesRelativePathAndRejectsTraversal() throws {
        let root = URL(fileURLWithPath: "/Users/me/work", isDirectory: true)

        let nested = MenuBarKernel(
            id: "k1", name: "python3", notebook: "Galilean moons",
            sessionPath: "notes/Galilean moons.ipynb", state: "idle"
        )
        let url = try XCTUnwrap(nested.openNotebookURL(serverRoot: root))
        let parsed = try AppURL(url)
        XCTAssertEqual(parsed.command, .open(path: "/Users/me/work/notes/Galilean moons.ipynb"))

        // Standalone kernel without a session path has no notebook URL.
        let standalone = MenuBarKernel(id: "k2", name: "python3", notebook: nil, sessionPath: nil, state: "idle")
        XCTAssertNil(standalone.openNotebookURL(serverRoot: root))

        // Path traversal escaping serverRoot is rejected.
        let escaped = MenuBarKernel(
            id: "k3", name: "python3", notebook: "secret",
            sessionPath: "../../etc/passwd", state: "idle"
        )
        XCTAssertNil(escaped.openNotebookURL(serverRoot: root))

        // Absolute path outside serverRoot is rejected; inside serverRoot is allowed.
        let outsideAbs = MenuBarKernel(
            id: "k4", name: "python3", notebook: "other",
            sessionPath: "/Users/me/other/n.ipynb", state: "idle"
        )
        XCTAssertNil(outsideAbs.openNotebookURL(serverRoot: root))

        let insideAbs = MenuBarKernel(
            id: "k5", name: "python3", notebook: "inside",
            sessionPath: "/Users/me/work/sub/inside.ipynb", state: "idle"
        )
        let insideURL = try XCTUnwrap(insideAbs.openNotebookURL(serverRoot: root))
        XCTAssertEqual(try AppURL(insideURL).command, .open(path: "/Users/me/work/sub/inside.ipynb"))
    }

    func testOpenNotebookURLBlocksSymlinkEscapesAndHandlesSymlinkedRoot() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("menubar-open-url-\(UUID().uuidString)", isDirectory: true)
        let realRoot = base.appendingPathComponent("root", isDirectory: true)
        let outside = base.appendingPathComponent("outside", isDirectory: true)
        let notesDir = realRoot.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: notesDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let outsideFile = outside.appendingPathComponent("secret.ipynb")
        try Data("{}".utf8).write(to: outsideFile)
        let insideFile = notesDir.appendingPathComponent("ok.ipynb")
        try Data("{}".utf8).write(to: insideFile)

        // Symlink inside serverRoot pointing outside -> blocked.
        let escapeLink = realRoot.appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outside)
        let escapeKernel = MenuBarKernel(
            id: "k-esc", name: "python3", notebook: "secret",
            sessionPath: "escape/secret.ipynb", state: "idle"
        )
        XCTAssertNil(escapeKernel.openNotebookURL(serverRoot: realRoot))

        // Dangling symlink inside serverRoot pointing outside -> blocked.
        let danglingLink = realRoot.appendingPathComponent("dangling.ipynb")
        try FileManager.default.createSymbolicLink(
            at: danglingLink,
            withDestinationURL: outside.appendingPathComponent("future.ipynb")
        )
        let danglingKernel = MenuBarKernel(
            id: "k-dang", name: "python3", notebook: "dangling",
            sessionPath: "dangling.ipynb", state: "idle"
        )
        XCTAssertNil(danglingKernel.openNotebookURL(serverRoot: realRoot))

        // Symlinked serverRoot (like /var -> /private/var) still allows resolved
        // absolute paths inside the real root.
        let rootAlias = base.appendingPathComponent("root-alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: rootAlias, withDestinationURL: realRoot)
        let resolvedInsidePath = insideFile.resolvingSymlinksInPath().path
        let aliasedKernel = MenuBarKernel(
            id: "k-ok", name: "python3", notebook: "ok",
            sessionPath: resolvedInsidePath, state: "idle"
        )
        let aliasedURL = try XCTUnwrap(aliasedKernel.openNotebookURL(serverRoot: rootAlias))
        XCTAssertEqual(try AppURL(aliasedURL).command, .open(path: resolvedInsidePath))
    }

    // MARK: Icon status states & tooltips (#1091)

    func testIconStatesAndTooltipsCoverAllServerAndKernelConditions() {
        let idleKernel = MenuBarKernel(id: "k1", name: "python3", notebook: "a", state: "idle")
        let busyKernel = MenuBarKernel(id: "k2", name: "python3", notebook: "b", state: "busy")
        let otherServer = MenuBarDiscoveredServer(
            pid: 9000,
            url: URL(string: "http://127.0.0.1:8891/")!,
            token: "tok",
            root: URL(fileURLWithPath: "/Users/me/src/fremont", isDirectory: true),
            version: "0.18.0",
            role: nil,
            kind: .otherLocal,
            isVerifiedBundled: false,
            isVersionMismatched: false,
            openHTMLURL: nil
        )
        let otherIdle = MenuBarServerInstance(server: otherServer, kernels: [idleKernel])
        let otherBusy = MenuBarServerInstance(server: otherServer, kernels: [busyKernel])

        // 1. Background running, all idle.
        let runningIdle = MenuBarSnapshot.make(
            backgroundStatus: .enabled, backgroundRunning: true,
            embeddedRunning: false, embeddedError: nil,
            mcpMode: .off, tailnetShare: false, tailnetURL: nil, tailnetError: nil,
            kernels: [idleKernel]
        )
        XCTAssertEqual(runningIdle.iconState, .runningIdle)
        XCTAssertEqual(runningIdle.accessibilityLabel, "Ganymede")
        XCTAssertEqual(runningIdle.statusTooltip, "Ganymede — Background server running · 1 kernel")

        // 2. Background running with busy kernel.
        let runningBusy = MenuBarSnapshot.make(
            backgroundStatus: .enabled, backgroundRunning: true,
            embeddedRunning: false, embeddedError: nil,
            mcpMode: .off, tailnetShare: false, tailnetURL: nil, tailnetError: nil,
            kernels: [idleKernel, busyKernel]
        )
        XCTAssertEqual(runningBusy.iconState, .runningBusy)
        XCTAssertEqual(runningBusy.statusTooltip, "Ganymede — Background server running · 2 kernels (1 busy)")

        // 3. Needs approval and error states.
        let needsApproval = MenuBarSnapshot.make(
            backgroundStatus: .requiresApproval, backgroundRunning: false,
            embeddedRunning: false, embeddedError: nil,
            mcpMode: .off, tailnetShare: false, tailnetURL: nil, tailnetError: nil,
            kernels: []
        )
        XCTAssertEqual(needsApproval.iconState, .needsApprovalOrError)
        XCTAssertTrue(needsApproval.statusTooltip.contains("needs approval"))

        let failed = MenuBarSnapshot.make(
            backgroundStatus: .notRegistered, backgroundRunning: false,
            embeddedRunning: false, embeddedError: "port busy",
            mcpMode: .off, tailnetShare: false, tailnetURL: nil, tailnetError: nil,
            kernels: []
        )
        XCTAssertEqual(failed.iconState, .needsApprovalOrError)
        XCTAssertEqual(failed.statusTooltip, "Ganymede — Server error: port busy")

        // 4. Background stopped, other local servers active.
        let stoppedWithOthers = MenuBarSnapshot.make(
            backgroundStatus: .notRegistered, backgroundRunning: false,
            embeddedRunning: false, embeddedError: nil,
            mcpMode: .off, tailnetShare: false, tailnetURL: nil, tailnetError: nil,
            kernels: [],
            otherServers: [otherIdle, otherBusy]
        )
        XCTAssertEqual(stoppedWithOthers.iconState, .stoppedWithOtherServers)
        XCTAssertEqual(stoppedWithOthers.otherServersHeader, "Other Servers (2)")
        XCTAssertEqual(
            stoppedWithOthers.statusTooltip,
            "Ganymede — Background server stopped · 2 other servers (1 busy)"
        )

        // 5. All servers stopped.
        let allStopped = MenuBarSnapshot.make(
            backgroundStatus: .notRegistered, backgroundRunning: false,
            embeddedRunning: false, embeddedError: nil,
            mcpMode: .off, tailnetShare: false, tailnetURL: nil, tailnetError: nil,
            kernels: []
        )
        XCTAssertEqual(allStopped.iconState, .stopped)
        XCTAssertEqual(allStopped.statusTooltip, "Ganymede — Server stopped")

        // 6. Background running with idle primary kernel + busy Other Server kernels:
        // iconState turns `.runningBusy` and busy counts stay paired with their own server.
        let busyKernel2 = MenuBarKernel(id: "k3", name: "python3", notebook: "c", state: "busy")
        let otherTwoBusy = MenuBarServerInstance(server: otherServer, kernels: [busyKernel, busyKernel2])
        let idlePrimaryBusyOther = MenuBarSnapshot.make(
            backgroundStatus: .enabled, backgroundRunning: true,
            embeddedRunning: false, embeddedError: nil,
            mcpMode: .off, tailnetShare: false, tailnetURL: nil, tailnetError: nil,
            kernels: [idleKernel],
            otherServers: [otherTwoBusy]
        )
        XCTAssertEqual(idlePrimaryBusyOther.iconState, .runningBusy)
        XCTAssertEqual(
            idlePrimaryBusyOther.statusTooltip,
            "Ganymede — Background server running · 1 kernel · 1 other server (2 busy)"
        )

        // 7. Background running with 0 primary kernels + 1 busy Other Server kernel.
        let emptyPrimaryBusyOther = MenuBarSnapshot.make(
            backgroundStatus: .enabled, backgroundRunning: true,
            embeddedRunning: false, embeddedError: nil,
            mcpMode: .off, tailnetShare: false, tailnetURL: nil, tailnetError: nil,
            kernels: [],
            otherServers: [otherBusy]
        )
        XCTAssertEqual(emptyPrimaryBusyOther.iconState, .runningBusy)
        XCTAssertEqual(
            emptyPrimaryBusyOther.statusTooltip,
            "Ganymede — Background server running · 1 other server (1 busy)"
        )
    }

    // MARK: Active-kernel stop/restart confirmation prompts (#1091)

    func testServerConfirmationPromptForZeroOneAndManyKernels() throws {
        // 0 kernels -> no confirmation prompt needed.
        XCTAssertNil(MenuBarServerConfirmation.make(
            action: .stop, serverTitle: "the background server", kernels: []
        ))
        XCTAssertNil(MenuBarServerConfirmation.make(
            action: .restart, serverTitle: "the background server", kernels: []
        ))

        let k1 = MenuBarKernel(id: "k1", name: "python3", notebook: "orbits", state: "busy")
        let k2 = MenuBarKernel(id: "k2", name: "cdp-node", notebook: "analysis", state: "idle")
        let k3 = MenuBarKernel(id: "k3", name: "julia", notebook: nil, state: "idle")
        let k4 = MenuBarKernel(id: "k4", name: "python3", notebook: "report", state: "idle")
        let k5 = MenuBarKernel(id: "k5", name: "python3", notebook: "scratch", state: "idle")

        // 1 kernel -> singular phrasing.
        let oneStop = try XCTUnwrap(MenuBarServerConfirmation.make(
            action: .stop, serverTitle: "the background server", kernels: [k1]
        ))
        XCTAssertEqual(oneStop.title, "Stop the background server?")
        XCTAssertEqual(
            oneStop.message,
            "1 kernel is running (orbits). Notebooks are saved, but in-memory kernel variables will be lost."
        )
        XCTAssertEqual(oneStop.confirmButtonTitle, "Stop Server")
        XCTAssertEqual(oneStop.cancelButtonTitle, "Cancel")

        // 2 kernels -> lists both, restart phrasing.
        let twoRestart = try XCTUnwrap(MenuBarServerConfirmation.make(
            action: .restart, serverTitle: "the background server", kernels: [k1, k2]
        ))
        XCTAssertEqual(twoRestart.title, "Restart the background server?")
        XCTAssertEqual(
            twoRestart.message,
            "2 kernels are running (orbits, analysis). Notebooks are saved, but in-memory kernel variables will be lost."
        )
        XCTAssertEqual(twoRestart.confirmButtonTitle, "Restart Server")

        // 5 kernels -> lists first 3 + "and 2 more".
        let manyStop = try XCTUnwrap(MenuBarServerConfirmation.make(
            action: .stop, serverTitle: "fremont (:8891)", kernels: [k1, k2, k3, k4, k5]
        ))
        XCTAssertEqual(manyStop.title, "Stop fremont (:8891)?")
        XCTAssertEqual(
            manyStop.message,
            "5 kernels are running (orbits, analysis, julia, and 2 more). Notebooks are saved, but in-memory kernel variables will be lost."
        )
    }

    // MARK: Multi-server controller refresh and Stop Server (#1091)

    private final class SignalRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var recorded: [Int32] = []
        var nextError: Error?

        func send(_ pid: Int32) throws {
            lock.lock()
            defer { lock.unlock() }
            if let nextError { throw nextError }
            recorded.append(pid)
        }

        var pids: [Int32] {
            lock.lock()
            defer { lock.unlock() }
            return recorded
        }
    }

    @MainActor
    func testControllerRefreshesMultiServerDiscoveryAndStopsOtherServer() async throws {
        let service = FakeService()
        service.status = .enabled

        let primary = MenuBarDiscoveredServer(
            pid: 1001,
            url: URL(string: "http://127.0.0.1:8888/")!,
            token: "bg-tok",
            root: URL(fileURLWithPath: "/Users/me", isDirectory: true),
            version: "0.18.0",
            role: "background",
            kind: .primaryBackground,
            isVerifiedBundled: true,
            isVersionMismatched: false,
            openHTMLURL: nil
        )
        let otherHealthy = MenuBarDiscoveredServer(
            pid: 2002,
            url: URL(string: "http://127.0.0.1:8891/")!,
            token: "other-tok",
            root: URL(fileURLWithPath: "/Users/me/src/fremont", isDirectory: true),
            version: "0.18.0",
            role: nil,
            kind: .otherLocal,
            isVerifiedBundled: false,
            isVersionMismatched: false,
            openHTMLURL: nil
        )
        let otherFailing = MenuBarDiscoveredServer(
            pid: 3003,
            url: URL(string: "http://127.0.0.1:8892/")!,
            token: "fail-tok",
            root: URL(fileURLWithPath: "/Users/me/src/broken", isDirectory: true),
            version: "0.17.0",
            role: nil,
            kind: .otherLocal,
            isVerifiedBundled: false,
            isVersionMismatched: false,
            openHTMLURL: nil
        )

        let signals = SignalRecorder()
        let listeningBox = ListenerState()
        listeningBox.isListening = true
        let executionsRequested = EndpointRecorder()
        let otherKernelsBox = KernelState(kernels: [
            MenuBarKernel(
                id: "ok1", name: "cdp-node", notebook: "bridge", state: "busy",
                endpoint: otherHealthy.endpoint
            ),
        ])
        let primaryKernel = MenuBarKernel(
            id: "pk1", name: "python3", notebook: "main", state: "idle",
            endpoint: primary.endpoint
        )
        let actionRecorder = ActionRecorder()

        let controller = MenuBarController(
            service: service,
            fetchKernels: { endpoints in
                guard let base = endpoints.first?.base.absoluteString else { return [] }
                if base == primary.url.absoluteString {
                    return [primaryKernel]
                }
                if base == otherHealthy.url.absoluteString {
                    return otherKernelsBox.current
                }
                throw FakeError(message: "connection refused")
            },
            fetchExecutions: { endpoints in
                executionsRequested.record(endpoints)
                return .unsupported
            },
            performAction: { request in
                try actionRecorder.record(request)
                otherKernelsBox.current = []
            },
            sendSignal: { pid in try signals.send(pid) },
            verifyListening: { pid, port, host in
                listeningBox.record(pid: pid, port: port, host: host)
                return listeningBox.isListening
            }
        )

        let discovery = MenuBarDiscoveryResult(
            primaryBackground: primary,
            otherServers: [otherHealthy, otherFailing]
        )
        await controller.refresh(discovery: discovery)

        XCTAssertEqual(controller.primaryServer, primary)
        XCTAssertEqual(controller.kernels.map(\.id), ["pk1"])
        XCTAssertNil(controller.kernelsError)
        XCTAssertEqual(controller.otherServers.count, 2)
        XCTAssertEqual(controller.otherServers[0].kernels.map(\.id), ["ok1"])
        XCTAssertNil(controller.otherServers[0].kernelsError)
        XCTAssertEqual(controller.otherServers[1].kernels, [])
        XCTAssertEqual(controller.otherServers[1].kernelsError, "connection refused")

        // Acting on an Other Server kernel refreshes ONLY that Other Server
        // without overwriting primary kernels or querying executions on it.
        let otherKernel = try XCTUnwrap(controller.otherServers[0].kernels.first)
        await controller.perform(.shutDown, on: otherKernel)
        XCTAssertNil(controller.actionError)
        XCTAssertEqual(controller.kernels.map(\.id), ["pk1"])
        XCTAssertEqual(controller.otherServers[0].kernels, [])
        XCTAssertEqual(executionsRequested.calls, [[primary.endpoint]])

        // Refuses to raw-signal the primary background LaunchAgent server.
        let home = URL(fileURLWithPath: "/Users/me", isDirectory: true)
        await controller.stopServer(primary, homeDirectory: home)
        XCTAssertEqual(signals.pids, [])
        XCTAssertEqual(
            controller.actionError,
            "Couldn’t stop ~ (:8888): stop the background server via LaunchAgent controls."
        )

        // When re-verification finds the PID no longer owns the loopback socket
        // (already stopped or PID recycled), no signal is sent.
        listeningBox.isListening = false
        await controller.stopServer(otherHealthy, homeDirectory: home)
        XCTAssertEqual(signals.pids, [])
        XCTAssertNil(controller.actionError)
        XCTAssertEqual(listeningBox.lastChecked?.pid, 2002)
        XCTAssertEqual(listeningBox.lastChecked?.port, 8891)
        XCTAssertEqual(listeningBox.lastChecked?.host, "127.0.0.1")

        // Stopping a verified other server sends SIGTERM via the injected signaler.
        listeningBox.isListening = true
        await controller.stopServer(otherHealthy, homeDirectory: home)
        XCTAssertEqual(signals.pids, [2002])
        XCTAssertNil(controller.actionError)

        // Signal failures surface in actionError rather than being dropped.
        signals.nextError = FakeError(message: "Operation not permitted")
        await controller.stopServer(otherHealthy, homeDirectory: home)
        XCTAssertEqual(controller.actionError, "Couldn’t stop fremont (:8891): Operation not permitted")

        // Invalid targets (pid <= 0, missing port, non-loopback or wildcard host)
        // are rejected before socket verification or signaling.
        signals.nextError = nil
        listeningBox.isListening = true
        let invalidTargets: [MenuBarDiscoveredServer] = [
            MenuBarDiscoveredServer(
                pid: 0, url: otherHealthy.url, token: "t", root: otherHealthy.root,
                version: "0.18.0", role: nil, kind: .otherLocal,
                isVerifiedBundled: false, isVersionMismatched: false, openHTMLURL: nil
            ),
            MenuBarDiscoveredServer(
                pid: -5, url: otherHealthy.url, token: "t", root: otherHealthy.root,
                version: "0.18.0", role: nil, kind: .otherLocal,
                isVerifiedBundled: false, isVersionMismatched: false, openHTMLURL: nil
            ),
            MenuBarDiscoveredServer(
                pid: 2002, url: URL(string: "http://127.0.0.1/")!, token: "t", root: otherHealthy.root,
                version: "0.18.0", role: nil, kind: .otherLocal,
                isVerifiedBundled: false, isVersionMismatched: false, openHTMLURL: nil
            ),
            MenuBarDiscoveredServer(
                pid: 2002, url: URL(string: "http://localhost:8891/")!, token: "t", root: otherHealthy.root,
                version: "0.18.0", role: nil, kind: .otherLocal,
                isVerifiedBundled: false, isVersionMismatched: false, openHTMLURL: nil
            ),
            MenuBarDiscoveredServer(
                pid: 2002, url: URL(string: "http://0.0.0.0:8891/")!, token: "t", root: otherHealthy.root,
                version: "0.18.0", role: nil, kind: .otherLocal,
                isVerifiedBundled: false, isVersionMismatched: false, openHTMLURL: nil
            ),
        ]
        for invalid in invalidTargets {
            listeningBox.clearLastChecked()
            let signalCountBefore = signals.pids.count
            await controller.stopServer(invalid, homeDirectory: home)
            XCTAssertTrue(
                controller.actionError?.hasSuffix(": invalid server target.") == true,
                "expected invalid server target error for \(invalid.pid) \(invalid.url), got \(String(describing: controller.actionError))"
            )
            XCTAssertNil(listeningBox.lastChecked)
            XCTAssertEqual(signals.pids.count, signalCountBefore)
        }
    }

    private final class ListenerState: @unchecked Sendable {
        private let lock = NSLock()
        private var _isListening = true
        private var _lastChecked: (pid: Int32, port: Int, host: String)?

        var isListening: Bool {
            get { lock.withLock { _isListening } }
            set { lock.withLock { _isListening = newValue } }
        }

        var lastChecked: (pid: Int32, port: Int, host: String)? {
            lock.withLock { _lastChecked }
        }

        func clearLastChecked() {
            lock.withLock { _lastChecked = nil }
        }

        func record(pid: Int32, port: Int, host: String) {
            lock.withLock { _lastChecked = (pid, port, host) }
        }
    }

    private final class EndpointRecorder: @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [[ServerEndpoint]] = []
        var calls: [[ServerEndpoint]] { lock.withLock { _calls } }
        func record(_ endpoints: [ServerEndpoint]) {
            lock.withLock { _calls.append(endpoints) }
        }
        func reset() {
            lock.withLock { _calls = [] }
        }
    }

    private final class KernelState: @unchecked Sendable {
        private let lock = NSLock()
        private var _current: [MenuBarKernel]
        init(kernels: [MenuBarKernel]) { _current = kernels }
        var current: [MenuBarKernel] {
            get { lock.withLock { _current } }
            set { lock.withLock { _current = newValue } }
        }
    }

    private final class ActionGate: @unchecked Sendable {
        private let lock = NSLock()
        private var entered = false
        private var released = false
        private var enteredContinuation: CheckedContinuation<Void, Never>?
        private var releaseContinuation: CheckedContinuation<Void, Never>?

        func waitUntilEntered() async {
            await withCheckedContinuation { cont in
                let ready = lock.withLock { () -> Bool in
                    if entered { return true }
                    enteredContinuation = cont
                    return false
                }
                if ready { cont.resume() }
            }
        }

        func pauseUntilReleased() async {
            let enterCont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                entered = true
                let pending = enteredContinuation
                enteredContinuation = nil
                return pending
            }
            enterCont?.resume()
            await withCheckedContinuation { cont in
                let ready = lock.withLock { () -> Bool in
                    if released { return true }
                    releaseContinuation = cont
                    return false
                }
                if ready { cont.resume() }
            }
        }

        func release() {
            let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                released = true
                let pending = releaseContinuation
                releaseContinuation = nil
                return pending
            }
            cont?.resume()
        }
    }

    @MainActor
    func testPerformOnOtherServerRemovedInFlightDoesNotClobberPrimaryState() async throws {
        let service = FakeService()
        let other = MenuBarDiscoveredServer(
            pid: 2002,
            url: URL(string: "http://127.0.0.1:8891/")!,
            token: "other-tok",
            root: URL(fileURLWithPath: "/Users/me/src/fremont", isDirectory: true),
            version: "0.18.0",
            role: nil,
            kind: .otherLocal,
            isVerifiedBundled: false,
            isVersionMismatched: false,
            openHTMLURL: nil
        )
        let otherKernel = MenuBarKernel(
            id: "ok1", name: "cdp-node", notebook: "bridge", state: "busy",
            endpoint: other.endpoint
        )
        let actionGate = ActionGate()
        let kernelFetches = EndpointRecorder()
        let executionFetches = EndpointRecorder()

        let controller = MenuBarController(
            service: service,
            fetchKernels: { endpoints in
                kernelFetches.record(endpoints)
                return [otherKernel]
            },
            fetchExecutions: { endpoints in
                executionFetches.record(endpoints)
                return .loaded([])
            },
            performAction: { _ in
                await actionGate.pauseUntilReleased()
            }
        )

        // Primary server is stopped; only `other` is discovered.
        await controller.refresh(discovery: MenuBarDiscoveryResult(primaryBackground: nil, otherServers: [other]))
        XCTAssertNil(controller.primaryServer)
        XCTAssertEqual(controller.kernels, [])
        XCTAssertEqual(controller.otherServers.count, 1)
        kernelFetches.reset()
        executionFetches.reset()

        // Start a kernel action on `other`, then remove `other` in a concurrent
        // discovery refresh while `performAction` is suspended.
        let actionTask = Task { await controller.perform(.shutDown, on: otherKernel) }
        await actionGate.waitUntilEntered()
        await controller.refresh(discovery: MenuBarDiscoveryResult(primaryBackground: nil, otherServers: []))
        XCTAssertEqual(controller.otherServers, [])
        actionGate.release()
        await actionTask.value

        // Must NOT fall through to primary refresh using `other.endpoint`.
        XCTAssertNil(controller.actionError)
        XCTAssertEqual(controller.kernels, [])
        XCTAssertNil(controller.kernelsError)
        XCTAssertNil(controller.executions)
        XCTAssertEqual(kernelFetches.calls, [])
        XCTAssertEqual(executionFetches.calls, [])
    }

    @MainActor
    func testPerformFallsBackToPrimaryServerEndpointAndFollowsRotatedPrimary() async throws {
        let service = FakeService()
        service.status = .enabled

        let primary1 = MenuBarDiscoveredServer(
            pid: 1001, url: URL(string: "http://127.0.0.1:8888/")!, token: "bg-1",
            root: URL(fileURLWithPath: "/Users/me", isDirectory: true),
            version: "0.18.0", role: "background", kind: .primaryBackground,
            isVerifiedBundled: true, isVersionMismatched: false, openHTMLURL: nil
        )
        let primary2 = MenuBarDiscoveredServer(
            pid: 1002, url: URL(string: "http://127.0.0.1:8899/")!, token: "bg-2",
            root: URL(fileURLWithPath: "/Users/me", isDirectory: true),
            version: "0.18.0", role: "background", kind: .primaryBackground,
            isVerifiedBundled: true, isVersionMismatched: false, openHTMLURL: nil
        )
        let pk1 = MenuBarKernel(id: "pk1", name: "python3", notebook: "one", state: "idle", endpoint: primary1.endpoint)
        let pk2 = MenuBarKernel(id: "pk2", name: "python3", notebook: "two", state: "idle", endpoint: primary2.endpoint)
        let actionGate = ActionGate()
        let pauseAction = KernelState(kernels: []) // empty = don't pause, non-empty = pause
        let recordedRequests = ActionRecorder()
        let kernelFetches = EndpointRecorder()

        let controller = MenuBarController(
            service: service,
            fetchKernels: { endpoints in
                kernelFetches.record(endpoints)
                if endpoints.first == primary2.endpoint { return [pk2] }
                return [pk1]
            },
            fetchExecutions: { _ in .unsupported },
            performAction: { request in
                try recordedRequests.record(request)
                if !pauseAction.current.isEmpty {
                    await actionGate.pauseUntilReleased()
                }
            }
        )

        await controller.refresh(discovery: MenuBarDiscoveryResult(primaryBackground: primary1, otherServers: []))

        // Kernel with `endpoint == nil` falls back to `primaryServer?.endpoint`.
        let endpointlessPrimaryKernel = MenuBarKernel(id: "pk1", name: "python3", notebook: "one", state: "idle", endpoint: nil)
        await controller.perform(.interrupt, on: endpointlessPrimaryKernel)
        XCTAssertNil(controller.actionError)
        XCTAssertEqual(
            recordedRequests.requests.last?.url?.absoluteString,
            "http://127.0.0.1:8888/api/kernels/pk1/interrupt"
        )

        // When `primaryServer` rotates to a new port while `performAction` is in
        // flight, the post-action refresh uses the updated `primaryServer.endpoint`.
        pauseAction.current = [pk1]
        kernelFetches.reset()
        let task = Task { await controller.perform(.restart, on: pk1) }
        await actionGate.waitUntilEntered()
        await controller.refresh(discovery: MenuBarDiscoveryResult(primaryBackground: primary2, otherServers: []))
        kernelFetches.reset()
        actionGate.release()
        await task.value

        XCTAssertNil(controller.actionError)
        XCTAssertEqual(kernelFetches.calls, [[primary2.endpoint]])
        XCTAssertEqual(controller.kernels.map(\.id), ["pk2"])
    }

    @MainActor
    func testPerformOnPrimaryServerRemovedInFlightDoesNotHitDeadEndpoint() async {
        let service = FakeService()
        service.status = .enabled
        let primary = MenuBarDiscoveredServer(
            pid: 1001, url: URL(string: "http://127.0.0.1:8888/")!, token: "bg-1",
            root: URL(fileURLWithPath: "/Users/me", isDirectory: true),
            version: "0.18.0", role: "background", kind: .primaryBackground,
            isVerifiedBundled: true, isVersionMismatched: false, openHTMLURL: nil
        )
        let pk1 = MenuBarKernel(
            id: "pk1", name: "python3", notebook: "one", state: "idle", endpoint: primary.endpoint
        )
        let actionGate = ActionGate()
        let kernelFetches = EndpointRecorder()
        let executionFetches = EndpointRecorder()

        let controller = MenuBarController(
            service: service,
            fetchKernels: { endpoints in
                kernelFetches.record(endpoints)
                return [pk1]
            },
            fetchExecutions: { endpoints in
                executionFetches.record(endpoints)
                return .loaded([])
            },
            performAction: { _ in
                await actionGate.pauseUntilReleased()
            }
        )

        await controller.refresh(discovery: MenuBarDiscoveryResult(primaryBackground: primary, otherServers: []))
        kernelFetches.reset()
        executionFetches.reset()

        // Primary server stops while `performAction` is suspended.
        let actionTask = Task { await controller.perform(.shutDown, on: pk1) }
        await actionGate.waitUntilEntered()
        await controller.refresh(discovery: MenuBarDiscoveryResult(primaryBackground: nil, otherServers: []))
        actionGate.release()
        await actionTask.value

        // Must NOT fall through and query the stopped primary endpoint.
        XCTAssertNil(controller.actionError)
        XCTAssertEqual(controller.kernels, [])
        XCTAssertNil(controller.kernelsError)
        XCTAssertNil(controller.executions)
        XCTAssertEqual(kernelFetches.calls, [])
        XCTAssertEqual(executionFetches.calls, [])
    }

    @MainActor
    func testRefreshDiscoveryCancellationDoesNotTruncateOrOverwriteOtherServers() async {
        let service = FakeService()
        let server1 = MenuBarDiscoveredServer(
            pid: 2001, url: URL(string: "http://127.0.0.1:8891/")!, token: "t1",
            root: URL(fileURLWithPath: "/Users/me/src/one", isDirectory: true),
            version: "0.18.0", role: nil, kind: .otherLocal,
            isVerifiedBundled: false, isVersionMismatched: false, openHTMLURL: nil
        )
        let server2 = MenuBarDiscoveredServer(
            pid: 2002, url: URL(string: "http://127.0.0.1:8892/")!, token: "t2",
            root: URL(fileURLWithPath: "/Users/me/src/two", isDirectory: true),
            version: "0.18.0", role: nil, kind: .otherLocal,
            isVerifiedBundled: false, isVersionMismatched: false, openHTMLURL: nil
        )
        let server3 = MenuBarDiscoveredServer(
            pid: 2003, url: URL(string: "http://127.0.0.1:8893/")!, token: "t3",
            root: URL(fileURLWithPath: "/Users/me/src/three", isDirectory: true),
            version: "0.18.0", role: nil, kind: .otherLocal,
            isVerifiedBundled: false, isVersionMismatched: false, openHTMLURL: nil
        )
        let k1 = MenuBarKernel(id: "k1", name: "python3", notebook: "one", state: "idle", endpoint: server1.endpoint)
        let k2 = MenuBarKernel(id: "k2", name: "python3", notebook: "two", state: "busy", endpoint: server2.endpoint)
        let k3 = MenuBarKernel(id: "k3", name: "python3", notebook: "three", state: "idle", endpoint: server3.endpoint)
        let discovery = MenuBarDiscoveryResult(primaryBackground: nil, otherServers: [server1, server2, server3])

        let gate = CancelGate()
        let fetched = EndpointRecorder()
        let controller = MenuBarController(
            service: service,
            fetchKernels: { endpoints in
                fetched.record(endpoints)
                let base = endpoints.first?.base
                if gate.mode != .disabled, base == server2.url {
                    await gate.waitForCancel()
                    if gate.mode == .throwOnCancel {
                        throw CancellationError()
                    }
                    return []
                }
                switch base {
                case server1.url: return [k1]
                case server2.url: return [k2]
                case server3.url: return [k3]
                default: return []
                }
            },
            fetchExecutions: { _ in .unsupported }
        )

        // Initial refresh populates all three other servers with non-empty kernels.
        await controller.refresh(discovery: discovery)
        XCTAssertEqual(controller.otherServers.map(\.server.pid), [2001, 2002, 2003])
        XCTAssertEqual(controller.otherServers.map { $0.kernels.map(\.id) }, [["k1"], ["k2"], ["k3"]])

        // Case 1: Throwing `CancellationError()` mid-loop (matching URLSession)
        // must neither truncate `otherServers` to [2001] nor continue to `server3`.
        fetched.reset()
        gate.arm(.throwOnCancel)
        let throwingTask = Task { await controller.refresh(discovery: discovery) }
        await gate.waitUntilEntered()
        throwingTask.cancel()
        await throwingTask.value
        XCTAssertEqual(controller.otherServers.map(\.server.pid), [2001, 2002, 2003])
        XCTAssertEqual(controller.otherServers.map { $0.kernels.map(\.id) }, [["k1"], ["k2"], ["k3"]])
        XCTAssertFalse(fetched.calls.contains([server3.endpoint]))

        // Case 2: Non-throwing cancellation returning `[]` for `server2` must
        // neither overwrite `server2`'s kernels with `[]` nor continue to `server3`.
        fetched.reset()
        gate.arm(.returnEmptyOnCancel)
        let nonThrowingTask = Task { await controller.refresh(discovery: discovery) }
        await gate.waitUntilEntered()
        nonThrowingTask.cancel()
        await nonThrowingTask.value
        XCTAssertEqual(controller.otherServers.map(\.server.pid), [2001, 2002, 2003])
        XCTAssertEqual(controller.otherServers.map { $0.kernels.map(\.id) }, [["k1"], ["k2"], ["k3"]])
        XCTAssertFalse(fetched.calls.contains([server3.endpoint]))
    }

    private final class CancelGate: @unchecked Sendable {
        enum Mode: Equatable, Sendable {
            case disabled
            case throwOnCancel
            case returnEmptyOnCancel
        }

        private let lock = NSLock()
        private var _mode: Mode = .disabled
        private var entered = false
        private var enteredContinuation: CheckedContinuation<Void, Never>?

        var mode: Mode {
            lock.withLock { _mode }
        }

        func arm(_ newMode: Mode) {
            lock.withLock {
                _mode = newMode
                entered = false
                enteredContinuation = nil
            }
        }

        func waitUntilEntered() async {
            await withCheckedContinuation { cont in
                let shouldResume = lock.withLock { () -> Bool in
                    if entered { return true }
                    enteredContinuation = cont
                    return false
                }
                if shouldResume {
                    cont.resume()
                }
            }
        }

        func waitForCancel() async {
            let cont = lock.withLock { () -> CheckedContinuation<Void, Never>? in
                entered = true
                let pending = enteredContinuation
                enteredContinuation = nil
                return pending
            }
            cont?.resume()
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
    }
}
#endif
