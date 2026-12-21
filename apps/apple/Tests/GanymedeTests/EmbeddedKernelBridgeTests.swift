#if os(macOS)
import Darwin
import Foundation
import Security
import ServiceManagement
import XCTest

/// Unit and loopback-socket integration tests for the Phase 3 authenticated App
/// Group Unix socket bridge (`EmbeddedKernelBridge.swift`, #1093):
/// - `sun_path`-safe deterministic socket path resolution
/// - Same-UID + same-Team-ID + `GanymedeMenuBar` code-signature peer verification
///   (and unsigned-build fail-closed behavior)
/// - Bounded JSON-lines wire framing and token non-exposure
/// - Real temp Unix socket server/client round-trip (mode `0600`, in-app kernel
///   filtering, `interrupt`/`restart`/`shutDown`, socket unlink cleanup, and
///   graceful behavior when `Ganymede.app` is not running)
/// - `MenuBarController` + `MenuBarMenuBuilder` integration for
///   `Ganymede App (Embedded)` under **Other Servers (N)**
final class EmbeddedKernelBridgeTests: XCTestCase {
    private var shortTempDir: URL!

    override func setUpWithError() throws {
        // Use `/tmp` so temp socket paths comfortably fit macOS's 103-byte
        // `sun_path` limit even when `NSTemporaryDirectory()` is long.
        let name = "gny-br-\(UInt32.random(in: 10000...99999))"
        shortTempDir = URL(fileURLWithPath: "/tmp/\(name)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: shortTempDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    override func tearDownWithError() throws {
        if let shortTempDir {
            try? FileManager.default.removeItem(at: shortTempDir)
        }
    }

    // MARK: Fakes

    private struct FakeError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private final class FakePeerVerifier: EmbeddedBridgePeerVerifier, @unchecked Sendable {
        var isEnabled: Bool
        var result: Result<Void, EmbeddedBridgePeerRejection>
        private let lock = NSLock()
        private var _calls = 0
        var calls: Int { lock.withLock { _calls } }

        init(isEnabled: Bool = true, result: Result<Void, EmbeddedBridgePeerRejection> = .success(())) {
            self.isEnabled = isEnabled
            self.result = result
        }

        func verifyPeer(fileDescriptor fd: Int32) -> Result<Void, EmbeddedBridgePeerRejection> {
            lock.withLock { _calls += 1 }
            return result
        }
    }

    private final class FakeBridgeClient: EmbeddedKernelBridgeClientProtocol, @unchecked Sendable {
        private let lock = NSLock()
        private var _payload: EmbeddedBridgeListPayload?
        private var _fetchCalls = 0
        private var _actions: [(MenuBarKernelAction, String)] = []
        private var _actionError: Error?
        var onPerform: (@Sendable (MenuBarKernelAction, String) async -> Void)?
        var onFetch: (@Sendable () async -> Void)?

        init(payload: EmbeddedBridgeListPayload? = nil) {
            self._payload = payload
        }

        var payload: EmbeddedBridgeListPayload? {
            get { lock.withLock { _payload } }
            set { lock.withLock { _payload = newValue } }
        }
        var fetchCalls: Int { lock.withLock { _fetchCalls } }
        var actions: [(MenuBarKernelAction, String)] { lock.withLock { _actions } }
        var actionError: Error? {
            get { lock.withLock { _actionError } }
            set { lock.withLock { _actionError = newValue } }
        }

        func fetchEmbedded() async -> EmbeddedBridgeListPayload? {
            lock.withLock { _fetchCalls += 1 }
            await onFetch?()
            return lock.withLock { _payload }
        }

        func perform(_ action: MenuBarKernelAction, kernelID: String) async throws {
            let err: Error? = lock.withLock {
                _actions.append((action, kernelID))
                return _actionError
            }
            if let err { throw err }
            await onPerform?(action, kernelID)
        }
    }

    private final class FakeService: BackgroundServerService, @unchecked Sendable {
        var status: SMAppService.Status = .notRegistered
        func register() throws {}
        func unregister() throws {}
        func openLoginItemsSettings() {}
    }

    // MARK: Path resolution & App Group lookup

    func testSocketPathSelectionRespectsSunPathLimitAndAppGroupContainer() {
        // Unsigned / missing / bare-bundle-ID App Group returns nil.
        // Exercise `id != bundleIdentifier` and `!id.hasPrefix("com.")` independently:
        // 1) Unsigned helper (`...MenuBar`) where `GanymedeAppGroup` starts with `com.` but != bundleIdentifier.
        XCTAssertNil(EmbeddedKernelBridgePath.appGroupContainerURL(
            infoDictionary: ["GanymedeAppGroup": "com.ganymede-server.Ganymede"],
            bundleIdentifier: "com.ganymede-server.Ganymede.MenuBar",
            containerLookup: { _ in URL(fileURLWithPath: "/tmp/unused") }
        ))
        // 2) Unprefixed non-`com.` identifier equal to `bundleIdentifier`.
        XCTAssertNil(EmbeddedKernelBridgePath.appGroupContainerURL(
            infoDictionary: ["GanymedeAppGroup": "org.example.Ganymede"],
            bundleIdentifier: "org.example.Ganymede",
            containerLookup: { _ in URL(fileURLWithPath: "/tmp/unused") }
        ))
        XCTAssertNil(EmbeddedKernelBridgePath.appGroupContainerURL(
            infoDictionary: ["GanymedeAppGroup": ""],
            bundleIdentifier: "com.ganymede-server.Ganymede",
            containerLookup: { _ in URL(fileURLWithPath: "/tmp/unused") }
        ))
        let validContainer = EmbeddedKernelBridgePath.appGroupContainerURL(
            infoDictionary: ["GanymedeAppGroup": "TEAM123456.com.ganymede-server.Ganymede"],
            bundleIdentifier: "com.ganymede-server.Ganymede",
            containerLookup: { URL(fileURLWithPath: "/Users/alice/Library/Group Containers/\($0)", isDirectory: true) }
        )
        XCTAssertEqual(
            validContainer?.path,
            "/Users/alice/Library/Group Containers/TEAM123456.com.ganymede-server.Ganymede"
        )

        // Short username (alice): preferred filename fits inside 103-byte sun_path.
        let shortURL = EmbeddedKernelBridgePath.socketURL(
            containerURL: validContainer,
            fallbackDirectory: URL(fileURLWithPath: "/Users/alice/Library/Jupyter/runtime", isDirectory: true)
        )
        XCTAssertEqual(shortURL?.lastPathComponent, EmbeddedKernelBridgePath.preferredFileName)
        XCTAssertLessThanOrEqual(shortURL?.path.utf8.count ?? 999, EmbeddedKernelBridgePath.maxSunPathBytes)

        // 8-character username (e.g. tlockney): preferred filename is 105 bytes (> 103),
        // so deterministic fallback uses compact `bridge.sock` inside the App Group container.
        let mediumContainer = URL(
            fileURLWithPath: "/Users/tlockney/Library/Group Containers/TEAM123456.com.ganymede-server.Ganymede",
            isDirectory: true
        )
        let mediumURL = EmbeddedKernelBridgePath.socketURL(
            containerURL: mediumContainer,
            fallbackDirectory: URL(fileURLWithPath: "/Users/tlockney/Library/Jupyter/runtime", isDirectory: true)
        )
        XCTAssertEqual(mediumURL?.deletingLastPathComponent().path, mediumContainer.path)
        XCTAssertEqual(mediumURL?.lastPathComponent, EmbeddedKernelBridgePath.compactFileName)
        XCTAssertLessThanOrEqual(mediumURL?.path.utf8.count ?? 999, EmbeddedKernelBridgePath.maxSunPathBytes)

        // 86-byte directory: `bridge.sock` final path is 98 bytes (<= 103),
        // but atomic staging path (`dir + "/" + 18` = 105 > 103) exceeds sun_path,
        // so `fittingURL` rejects it and falls back cleanly.
        let stagingTightDir = URL(
            fileURLWithPath: "/" + String(repeating: "d", count: 85),
            isDirectory: true
        )
        XCTAssertEqual(stagingTightDir.path.utf8.count, 86)
        XCTAssertNil(EmbeddedKernelBridgePath.socketURL(
            containerURL: stagingTightDir,
            fallbackDirectory: nil
        ))
        let shortFallback = URL(fileURLWithPath: "/tmp/rt", isDirectory: true)
        XCTAssertEqual(
            EmbeddedKernelBridgePath.socketURL(
                containerURL: stagingTightDir,
                fallbackDirectory: shortFallback
            )?.deletingLastPathComponent().path,
            shortFallback.path
        )

        // Very long username where even compact container path exceeds 103 bytes -> falls back to runtime dir.
        let longContainer = URL(
            fileURLWithPath: "/Users/very_long_username_here/Library/Group Containers/TEAM123456.com.ganymede-server.Ganymede",
            isDirectory: true
        )
        let runtimeDir = URL(fileURLWithPath: "/Users/very_long_username_here/Library/Jupyter/runtime", isDirectory: true)
        let fallbackURL = EmbeddedKernelBridgePath.socketURL(
            containerURL: longContainer,
            fallbackDirectory: runtimeDir
        )
        XCTAssertEqual(fallbackURL?.deletingLastPathComponent().path, runtimeDir.path)
        XCTAssertLessThanOrEqual(fallbackURL?.path.utf8.count ?? 999, EmbeddedKernelBridgePath.maxSunPathBytes)

        // Both directories too long -> returns nil rather than truncating sun_path.
        let hugeDir = URL(fileURLWithPath: "/" + String(repeating: "a", count: 120), isDirectory: true)
        XCTAssertNil(EmbeddedKernelBridgePath.socketURL(containerURL: hugeDir, fallbackDirectory: hugeDir))
    }

    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value
        init(_ value: Value) { storage = value }
        var value: Value {
            get { lock.withLock { storage } }
            set { lock.withLock { storage = newValue } }
        }
        func update(_ body: (inout Value) -> Void) {
            lock.withLock { body(&storage) }
        }
    }

    private func assertPeerResult(
        _ result: Result<Void, EmbeddedBridgePeerRejection>,
        equals expectedRejection: EmbeddedBridgePeerRejection?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        switch (result, expectedRejection) {
        case (.success, nil):
            break
        case (.failure(let actual), let expected?):
            XCTAssertEqual(actual, expected, file: file, line: line)
        case (.success, let expected?):
            XCTFail("Expected rejection \(expected), got success", file: file, line: line)
        case (.failure(let actual), nil):
            XCTFail("Expected success, got rejection \(actual)", file: file, line: line)
        }
    }

    // MARK: Peer verification (unsigned, wrong UID, wrong bundle ID, wrong Team ID)

    func testPeerVerifierRejectsUnsignedWrongUIDAndExercisesRealSocketPeerChecks() throws {
        // Unsigned / ad-hoc host -> disabled and fails closed.
        let unsignedVerifier = CodeSignatureBridgePeerVerifier(
            expectedUID: 501,
            expectedBundleIdentifier: MenuBarAgent.bundleIdentifier,
            expectedTeamIdentifier: nil,
            readPeerUID: { _ in 501 },
            validatePeerCode: { _, _ in errSecSuccess }
        )
        XCTAssertFalse(unsignedVerifier.isEnabled)
        assertPeerResult(unsignedVerifier.verifyPeer(fileDescriptor: 0), equals: .unsignedHost)

        // Requirement-injection characters fail closed.
        let injectedVerifier = CodeSignatureBridgePeerVerifier(
            expectedUID: 501,
            expectedBundleIdentifier: "com.evil\" or true",
            expectedTeamIdentifier: "TEAM123456",
            readPeerUID: { _ in 501 },
            validatePeerCode: { _, _ in errSecSuccess }
        )
        XCTAssertFalse(injectedVerifier.isEnabled)
        assertPeerResult(injectedVerifier.verifyPeer(fileDescriptor: 0), equals: .unsignedHost)

        // Wrong UID is rejected before touching Security.framework.
        let codeValidationCalled = LockedBox(false)
        let wrongUIDVerifier = CodeSignatureBridgePeerVerifier(
            expectedUID: 501,
            expectedBundleIdentifier: MenuBarAgent.bundleIdentifier,
            expectedTeamIdentifier: "TEAM123456",
            readPeerUID: { _ in 502 },
            validatePeerCode: { _, _ in
                codeValidationCalled.value = true
                return errSecSuccess
            }
        )
        XCTAssertTrue(wrongUIDVerifier.isEnabled)
        assertPeerResult(
            wrongUIDVerifier.verifyPeer(fileDescriptor: 0),
            equals: .wrongUID(expected: 501, actual: 502)
        )
        XCTAssertFalse(codeValidationCalled.value)

        // Unavailable peer UID fails closed.
        let missingUIDVerifier = CodeSignatureBridgePeerVerifier(
            expectedUID: 501,
            expectedBundleIdentifier: MenuBarAgent.bundleIdentifier,
            expectedTeamIdentifier: "TEAM123456",
            readPeerUID: { _ in nil },
            validatePeerCode: { _, _ in errSecSuccess }
        )
        assertPeerResult(
            missingUIDVerifier.verifyPeer(fileDescriptor: 0),
            equals: .peerIdentityUnavailable
        )

        // Code-signature failure (e.g. wrong bundle ID or wrong Team ID) rejects with OSStatus.
        let capturedRequirement = LockedBox<String?>(nil)
        let untrustedVerifier = CodeSignatureBridgePeerVerifier(
            expectedUID: 501,
            expectedBundleIdentifier: MenuBarAgent.bundleIdentifier,
            expectedTeamIdentifier: "TEAM123456",
            readPeerUID: { _ in 501 },
            validatePeerCode: { _, req in
                capturedRequirement.value = req
                return errSecCSReqFailed
            }
        )
        assertPeerResult(
            untrustedVerifier.verifyPeer(fileDescriptor: 0),
            equals: .untrustedPeerSignature(errSecCSReqFailed)
        )
        XCTAssertEqual(
            capturedRequirement.value,
            "identifier \"com.ganymede-server.Ganymede.MenuBar\" and anchor apple generic and certificate leaf[subject.OU] = \"TEAM123456\""
        )

        // Matching UID + valid code signature succeeds.
        let matchingVerifier = CodeSignatureBridgePeerVerifier(
            expectedUID: 501,
            expectedBundleIdentifier: MenuBarAgent.bundleIdentifier,
            expectedTeamIdentifier: "TEAM123456",
            readPeerUID: { _ in 501 },
            validatePeerCode: { _, _ in errSecSuccess }
        )
        assertPeerResult(matchingVerifier.verifyPeer(fileDescriptor: 0), equals: nil)

        // Real local Unix socketpair exercises `getpeereid` (`systemPeerUID`) and
        // `LOCAL_PEERTOKEN` + `SecCodeCopyGuestWithAttributes` + `SecCodeCheckValidity`
        // (`systemValidatePeerCode`) against the live test runner process.
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        defer {
            if fds[0] >= 0 { close(fds[0]) }
            if fds[1] >= 0 { close(fds[1]) }
        }
        XCTAssertEqual(CodeSignatureBridgePeerVerifier.systemPeerUID(for: fds[0]), getuid())
        let devIDReq = try XCTUnwrap(CodeSigningIdentity.developerIDRequirement(
            bundleIdentifier: MenuBarAgent.bundleIdentifier,
            teamIdentifier: "TEAM123456"
        ))
        XCTAssertNotEqual(
            CodeSignatureBridgePeerVerifier.systemValidatePeerCode(fd: fds[0], requirementString: devIDReq),
            errSecSuccess,
            "ad-hoc test process must not satisfy Developer ID MenuBar requirement"
        )
        XCTAssertEqual(
            CodeSignatureBridgePeerVerifier.systemValidatePeerCode(
                fd: fds[0],
                requirementString: "not valid requirement syntax !!!"
            ),
            errSecCSReqInvalid
        )
    }

    // MARK: Codec framing

    func testCodecFramingRoundTripOversizeAndInvalidRequests() throws {
        // List and all three kernel actions round-trip cleanly.
        for req: EmbeddedBridgeRequest in [
            .list,
            .action(action: .interrupt, kernelID: "k-1"),
            .action(action: .restart, kernelID: "k-2"),
            .action(action: .shutDown, kernelID: "k-3"),
        ] {
            let line = try EmbeddedBridgeCodec.encodeRequest(req)
            XCTAssertEqual(line.last, UInt8(ascii: "\n"))
            let decoded = try EmbeddedBridgeCodec.decodeRequest(line.dropLast())
            XCTAssertEqual(decoded, req)
        }

        // Invalid kernel IDs fail on both encode and decode.
        for badID in ["", "..", ".", "a/b", String(repeating: "x", count: 129)] {
            XCTAssertThrowsError(try EmbeddedBridgeCodec.encodeRequest(.action(action: .interrupt, kernelID: badID)))
            let raw = Data("{\"op\":\"action\",\"action\":\"interrupt\",\"kernel_id\":\"\(badID)\"}".utf8)
            XCTAssertThrowsError(try EmbeddedBridgeCodec.decodeRequest(raw))
        }

        // Unknown op, unknown action, invalid JSON, and oversize frames are rejected.
        XCTAssertThrowsError(try EmbeddedBridgeCodec.decodeRequest(Data("{\"op\":\"token\"}".utf8)))
        XCTAssertThrowsError(try EmbeddedBridgeCodec.decodeRequest(
            Data("{\"op\":\"action\",\"action\":\"kill\",\"kernel_id\":\"k1\"}".utf8)
        ))
        XCTAssertThrowsError(try EmbeddedBridgeCodec.decodeRequest(Data("not-json".utf8)))
        let oversized = Data(repeating: UInt8(ascii: "a"), count: EmbeddedBridgeCodec.maxLineBytes + 1)
        XCTAssertThrowsError(try EmbeddedBridgeCodec.decodeRequest(oversized)) { err in
            XCTAssertEqual(err as? EmbeddedBridgeError, .frameTooLarge(maxBytes: EmbeddedBridgeCodec.maxLineBytes))
        }
        XCTAssertThrowsError(try EmbeddedBridgeCodec.decodeResponse(oversized)) { err in
            XCTAssertEqual(err as? EmbeddedBridgeError, .frameTooLarge(maxBytes: EmbeddedBridgeCodec.maxLineBytes))
        }

        // Streaming `readLine` enforces `maxBytes` BOTH when a newline is present
        // in the chunk and when an unbounded stream arrives with NO newline.
        var noNewlineFDs: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &noNewlineFDs), 0)
        defer {
            if noNewlineFDs[0] >= 0 { close(noNewlineFDs[0]) }
            if noNewlineFDs[1] >= 0 { close(noNewlineFDs[1]) }
        }
        EmbeddedBridgeCodec.configureSocketTimeouts(noNewlineFDs[0], seconds: 2)
        try EmbeddedBridgeCodec.writeAll(Data(repeating: UInt8(ascii: "z"), count: 130), to: noNewlineFDs[1])
        XCTAssertThrowsError(try EmbeddedBridgeCodec.readLine(from: noNewlineFDs[0], maxBytes: 128)) { err in
            XCTAssertEqual(err as? EmbeddedBridgeError, .frameTooLarge(maxBytes: 128))
        }

        var withNewlineFDs: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &withNewlineFDs), 0)
        defer {
            if withNewlineFDs[0] >= 0 { close(withNewlineFDs[0]) }
            if withNewlineFDs[1] >= 0 { close(withNewlineFDs[1]) }
        }
        EmbeddedBridgeCodec.configureSocketTimeouts(withNewlineFDs[0], seconds: 2)
        var overWithNL = Data(repeating: UInt8(ascii: "y"), count: 129)
        overWithNL.append(UInt8(ascii: "\n"))
        try EmbeddedBridgeCodec.writeAll(overWithNL, to: withNewlineFDs[1])
        XCTAssertThrowsError(try EmbeddedBridgeCodec.readLine(from: withNewlineFDs[0], maxBytes: 128)) { err in
            XCTAssertEqual(err as? EmbeddedBridgeError, .frameTooLarge(maxBytes: 128))
        }

        var exactFDs: [Int32] = [-1, -1]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &exactFDs), 0)
        defer {
            if exactFDs[0] >= 0 { close(exactFDs[0]) }
            if exactFDs[1] >= 0 { close(exactFDs[1]) }
        }
        var exactLine = Data(repeating: UInt8(ascii: "w"), count: 128)
        exactLine.append(UInt8(ascii: "\n"))
        try EmbeddedBridgeCodec.writeAll(exactLine, to: exactFDs[1])
        let exactRead = try EmbeddedBridgeCodec.readLine(from: exactFDs[0], maxBytes: 128)
        XCTAssertEqual(exactRead.count, 128)
    }

    // MARK: Real Unix socket integration (server + client + loopback handler)

    func testUnixSocketBridgeEndToEndInAppFilteringActionsNoTokenLeakAndCleanup() async throws {
        let socketURL = shortTempDir.appendingPathComponent("bridge.sock")
        let embeddedSecret = "embedded-session-token-never-on-wire"
        let endpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:41234/")!, token: embeddedSecret)

        // Unsigned verifier refuses to start and leaves no socket behind.
        let disabledVerifier = FakePeerVerifier(isEnabled: false, result: .failure(.unsignedHost))
        let dummyHandler = EmbeddedLoopbackBridgeHandler(
            endpoint: endpoint, rootDir: "/Users/me", version: "0.20.0", pid: 4321
        )
        let disabledServer = EmbeddedKernelBridgeServer(
            socketURL: socketURL, peerVerifier: disabledVerifier, handler: dummyHandler
        )
        XCTAssertThrowsError(try disabledServer.start()) { err in
            XCTAssertEqual(err as? EmbeddedBridgeError, .bridgeDisabled)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.path))

        // Record HTTP actions dispatched internally inside Ganymede.app.
        final class ActionRecorder: @unchecked Sendable {
            private let lock = NSLock()
            var requests: [(method: String, path: String, auth: String?)] = []
            var nextError: Error?
            var nextDelayNs: UInt64 = 0
            func takeDelayNs() -> UInt64 {
                lock.withLock {
                    let delay = nextDelayNs
                    nextDelayNs = 0
                    return delay
                }
            }
            func record(_ req: URLRequest) throws {
                let err: Error? = lock.withLock {
                    if let nextError {
                        self.nextError = nil
                        return nextError
                    }
                    requests.append((
                        req.httpMethod ?? "",
                        req.url?.path ?? "",
                        req.value(forHTTPHeaderField: "Authorization")
                    ))
                    return nil
                }
                if let err { throw err }
            }
            func setNextError(_ err: Error?) { lock.withLock { nextError = err } }
            func setNextDelayNs(_ delay: UInt64) { lock.withLock { nextDelayNs = delay } }
        }
        let recorder = ActionRecorder()

        let sessionsJSON = Data("""
        [
          {"id":"s1","path":"notes/orbits.ipynb","kernel":{"id":"k-py","name":"python3","execution_state":"busy"}},
          {"id":"s2","path":"notes/web.ipynb","kernel":{"id":"k-ts","name":"cdp-browser","execution_state":"idle"}}
        ]
        """.utf8)
        let kernelsJSON = Data("""
        [
          {"id":"k-py","name":"python3","execution_state":"busy"},
          {"id":"k-ts","name":"cdp-browser","execution_state":"idle"},
          {"id":"k-node","name":"cdp-node","execution_state":"idle"}
        ]
        """.utf8)
        let kernelspecsJSON = Data("""
        {
          "kernelspecs": {
            "python3": {"name":"python3","spec":{"argv":["/usr/bin/python3"],"display_name":"Python 3"}},
            "cdp-node": {"name":"cdp-node","spec":{"argv":["/usr/local/bin/cdp-kernel"],"display_name":"TypeScript (Node)"}},
            "cdp-browser": {"name":"cdp-browser","spec":{"argv":[],"display_name":"TypeScript (cdp-kernel, in app)"}}
          }
        }
        """.utf8)
        let sampleExecution = MenuBarExecution(
            executionID: "exec-1",
            kernelID: "k-py",
            notebook: "notes/orbits.ipynb",
            cellID: "cell-1",
            runBy: "user",
            startedAt: "2026-12-01T10:00:00Z",
            finishedAt: "2026-12-01T10:00:01Z",
            status: .ok
        )

        let handler = EmbeddedLoopbackBridgeHandler(
            endpoint: endpoint,
            rootDir: "/Users/me",
            version: "0.20.0",
            pid: 4321,
            loadKernels: { ep in
                try await MenuBarController.loadKernels(from: [ep]) { req in
                    let path = req.url?.path ?? ""
                    if path.hasSuffix("/api/sessions") { return (sessionsJSON, 200) }
                    if path.hasSuffix("/api/kernels") { return (kernelsJSON, 200) }
                    if path.hasSuffix("/api/kernelspecs") { return (kernelspecsJSON, 200) }
                    return (Data(), 404)
                }
            },
            loadExecutions: { _ in .loaded([sampleExecution]) },
            sendAction: { req in
                let delay = recorder.takeDelayNs()
                if delay > 0 {
                    try await Task.sleep(nanoseconds: delay)
                }
                try recorder.record(req)
            }
        )

        let verifier = FakePeerVerifier(isEnabled: true, result: .success(()))
        let server = EmbeddedKernelBridgeServer(
            socketURL: socketURL, peerVerifier: verifier, handler: handler
        )
        try server.start()
        defer { server.stop() }

        // Socket exists, is a Unix socket, mode 0600, and no staging subdir remains.
        var st = stat()
        XCTAssertEqual(lstat(socketURL.path, &st), 0)
        XCTAssertEqual(st.st_mode & S_IFMT, S_IFSOCK)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)
        let entries = try FileManager.default.contentsOfDirectory(atPath: shortTempDir.path)
        XCTAssertEqual(entries, ["bridge.sock"])

        // Authorized client fetches kernels and executions: cdp-browser is excluded, OS kernels
        // and recent executions round-trip, and the embedded session token NEVER appears on wire.
        let client = UnixSocketEmbeddedBridgeClient(socketURLProvider: { socketURL })
        XCTAssertEqual(client.pollTimeoutSeconds, 3)
        XCTAssertGreaterThanOrEqual(client.actionTimeoutSeconds, 9)
        let fetched = await client.fetchEmbedded()
        let payload = try XCTUnwrap(fetched)
        XCTAssertEqual(payload.pid, 4321)
        XCTAssertEqual(payload.rootDir, "/Users/me")
        XCTAssertEqual(payload.version, "0.20.0")
        XCTAssertEqual(payload.kernels.map(\.id), ["k-node", "k-py"])
        XCTAssertEqual(payload.executions, [sampleExecution])
        let wireBytes = try EmbeddedBridgeCodec.encodeResponse(EmbeddedBridgeResponse(ok: true, list: payload))
        let wireText = String(decoding: wireBytes, as: UTF8.self)
        XCTAssertFalse(wireText.contains(embeddedSecret), "embedded token must never cross the bridge")

        // All three kernel actions route internally with Ganymede.app's token header.
        try await client.perform(.interrupt, kernelID: "k-py")
        try await client.perform(.restart, kernelID: "k-py")
        try await client.perform(.shutDown, kernelID: "k-node")
        XCTAssertEqual(recorder.requests.count, 3)
        XCTAssertEqual(recorder.requests[0].method, "POST")
        XCTAssertEqual(recorder.requests[0].path, "/api/kernels/k-py/interrupt")
        XCTAssertEqual(recorder.requests[0].auth, "token \(embeddedSecret)")
        XCTAssertEqual(recorder.requests[1].method, "POST")
        XCTAssertEqual(recorder.requests[1].path, "/api/kernels/k-py/restart")
        XCTAssertEqual(recorder.requests[2].method, "DELETE")
        XCTAssertEqual(recorder.requests[2].path, "/api/kernels/k-node")

        // `perform` uses `actionTimeoutSeconds` (not `pollTimeoutSeconds`): a 1.3s
        // slow kernel action succeeds when `pollTimeoutSeconds == 1` and `actionTimeoutSeconds == 3`.
        let slowActionClient = UnixSocketEmbeddedBridgeClient(
            socketURLProvider: { socketURL },
            pollTimeoutSeconds: 1,
            actionTimeoutSeconds: 3
        )
        recorder.setNextDelayNs(1_300_000_000)
        try await slowActionClient.perform(.restart, kernelID: "k-py")
        XCTAssertEqual(recorder.requests.count, 4)

        // Real-socket server error propagation: handler throws -> server returns ok: false
        // -> client.perform throws EmbeddedBridgeError.serverError(...).
        recorder.setNextError(FakeError(message: "kernel restart failed"))
        do {
            try await client.perform(.restart, kernelID: "k-py")
            XCTFail("expected client.perform to throw serverError when handler throws")
        } catch let err as EmbeddedBridgeError {
            XCTAssertEqual(err, .serverError("kernel restart failed"))
        }

        // Real-socket malformed JSON and oversize (> 64 KiB, with NO trailing newline)
        // raw requests receive structured `{"ok":false,...}` responses immediately
        // from `readLine`'s streaming cap without taking down the listener.
        let malformedResp = try sendRawLine(Data("not-json\n".utf8), to: socketURL)
        XCTAssertFalse(malformedResp.ok)
        XCTAssertNotNil(malformedResp.error)

        let oversizeNoNewline = Data(repeating: UInt8(ascii: "x"), count: EmbeddedBridgeCodec.maxLineBytes + 16)
        let oversizeResp = try sendRawLine(oversizeNoNewline, to: socketURL)
        XCTAssertFalse(oversizeResp.ok)
        XCTAssertNotNil(oversizeResp.error)

        // Rejected peer (wrong UID or untrusted signature) gets closed with no data returned.
        verifier.result = .failure(.untrustedPeerSignature(errSecCSReqFailed))
        let rejectedFetch = await client.fetchEmbedded()
        XCTAssertNil(rejectedFetch)
        do {
            try await client.perform(.interrupt, kernelID: "k-py")
            XCTFail("rejected peer must not succeed on perform")
        } catch {
            // Expected I/O close without processing action.
        }
        XCTAssertEqual(recorder.requests.count, 4, "rejected peer must not invoke handler")

        // Socket cleanup on stop removes the file; subsequent fetch gracefully returns nil.
        server.stop()
        XCTAssertFalse(FileManager.default.fileExists(atPath: socketURL.path))
        let afterStop = await client.fetchEmbedded()
        XCTAssertNil(afterStop)

        // Inode ownership guard on stop(): if another instance replaces socketURL with
        // a different inode, stopping the older server must NOT unlink the newer file.
        verifier.result = .success(())
        let inodeSocketURL = shortTempDir.appendingPathComponent("inode.sock")
        let olderServer = EmbeddedKernelBridgeServer(
            socketURL: inodeSocketURL, peerVerifier: verifier, handler: handler
        )
        try olderServer.start()
        let replacementURL = shortTempDir.appendingPathComponent("replacement.tmp")
        try Data("newer".utf8).write(to: replacementURL)
        XCTAssertEqual(rename(replacementURL.path, inodeSocketURL.path), 0)
        olderServer.stop()
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: inodeSocketURL.path),
            "stop() must not unlink a path whose inode no longer belongs to this server"
        )
    }

    private func sendRawLine(_ bytes: Data, to socketURL: URL) throws -> EmbeddedBridgeResponse {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        EmbeddedBridgeCodec.configureSocketTimeouts(fd, seconds: 3)
        var addr = try EmbeddedBridgeCodec.makeSockAddrUn(path: socketURL.path)
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(rc, 0)
        try? EmbeddedBridgeCodec.writeAll(bytes, to: fd)
        let line = try EmbeddedBridgeCodec.readLine(from: fd)
        return try EmbeddedBridgeCodec.decodeResponse(line)
    }

    func testClientAndServerRejectInsecureSocketPermissionsAndSymlink() throws {
        // Symlinked socket is rejected by client before connect().
        let target = shortTempDir.appendingPathComponent("real.sock")
        let link = shortTempDir.appendingPathComponent("link.sock")
        try Data().write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try UnixSocketEmbeddedBridgeClient.roundTrip(.list, socketURL: link)) { err in
            XCTAssertEqual(err as? EmbeddedBridgeError, .insecureSocket)
        }

        // Real bound Unix domain socket owned by current UID with group/other bits (0644)
        // is rejected by `isPrivateSocket` and `roundTrip`, then accepted once `0600`.
        let looseSockURL = shortTempDir.appendingPathComponent("loose.sock")
        let sfd = socket(AF_UNIX, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(sfd, 0)
        defer {
            close(sfd)
            _ = unlink(looseSockURL.path)
        }
        var addr = try EmbeddedBridgeCodec.makeSockAddrUn(path: looseSockURL.path)
        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(sfd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        XCTAssertEqual(bindRC, 0)
        XCTAssertEqual(chmod(looseSockURL.path, 0o644), 0)
        XCTAssertFalse(EmbeddedKernelBridgePath.isPrivateSocket(looseSockURL))
        XCTAssertThrowsError(try UnixSocketEmbeddedBridgeClient.roundTrip(.list, socketURL: looseSockURL)) { err in
            XCTAssertEqual(err as? EmbeddedBridgeError, .insecureSocket)
        }
        XCTAssertEqual(chmod(looseSockURL.path, 0o600), 0)
        XCTAssertTrue(EmbeddedKernelBridgePath.isPrivateSocket(looseSockURL))

        // World-writable parent directory is rejected by both client AND server.start().
        let worldWritable = shortTempDir.appendingPathComponent("open", isDirectory: true)
        try FileManager.default.createDirectory(at: worldWritable, withIntermediateDirectories: true)
        XCTAssertEqual(chmod(worldWritable.path, 0o777), 0)
        let badSocket = worldWritable.appendingPathComponent("bridge.sock")
        XCTAssertThrowsError(try UnixSocketEmbeddedBridgeClient.roundTrip(.list, socketURL: badSocket)) { err in
            XCTAssertEqual(err as? EmbeddedBridgeError, .insecureDirectory)
        }
        let dummyEndpoint = ServerEndpoint(base: URL(string: "http://127.0.0.1:41234/")!, token: "tok")
        let insecureServer = EmbeddedKernelBridgeServer(
            socketURL: badSocket,
            peerVerifier: FakePeerVerifier(isEnabled: true, result: .success(())),
            handler: EmbeddedLoopbackBridgeHandler(endpoint: dummyEndpoint, rootDir: "/", version: nil)
        )
        XCTAssertThrowsError(try insecureServer.start()) { err in
            XCTAssertEqual(err as? EmbeddedBridgeError, .insecureDirectory)
        }
    }

    // MARK: MenuBarController & MenuBarMenuBuilder integration

    @MainActor
    func testEmbeddedServerAppearsUnderOtherServersOnlyWithOSKernelsAndRoutesActions() async throws {
        let home = URL(fileURLWithPath: "/Users/me", isDirectory: true)
        let bridge = FakeBridgeClient(payload: EmbeddedBridgeListPayload(
            pid: 7777,
            rootDir: "/",
            version: "0.20.0",
            kernels: [],
            executions: nil
        ))
        let httpActions = LockedBox(0)
        let signalsSent = LockedBox(0)
        let controller = MenuBarController(
            service: FakeService(),
            fetchKernels: { _ in [] },
            fetchExecutions: { _ in .unsupported },
            fetchStatus: { _ in nil },
            performAction: { _ in httpActions.update { $0 += 1 } },
            sendSignal: { _ in signalsSent.update { $0 += 1 } },
            verifyListening: { _, _, _ in true },
            embeddedBridge: bridge
        )

        // 1. Ganymede.app not running -> bridge is not queried.
        await controller.refresh(discovery: MenuBarDiscoveryResult(), includeEmbedded: false)
        XCTAssertEqual(bridge.fetchCalls, 0)
        XCTAssertTrue(controller.otherServers.isEmpty)

        // 2. Ganymede.app running with 0 non-in-app kernels -> omitted from Other Servers.
        await controller.refresh(discovery: MenuBarDiscoveryResult(), includeEmbedded: true)
        XCTAssertEqual(bridge.fetchCalls, 1)
        XCTAssertTrue(controller.otherServers.isEmpty)

        // 3. Ganymede.app running with 1 OS kernel (macOS embedded server rootDir = "/") ->
        // shown as "Ganymede App (Embedded)" with canStop == false and Open Notebook + kernel actions.
        let sampleExec = MenuBarExecution(
            executionID: "emb-e1",
            kernelID: "emb-k1",
            notebook: "Users/me/notes/work.ipynb",
            cellID: nil,
            runBy: nil,
            startedAt: "2026-12-01T10:00:00Z",
            finishedAt: nil,
            status: .running
        )
        bridge.payload = EmbeddedBridgeListPayload(
            pid: 7777,
            rootDir: "/",
            version: "0.20.0",
            kernels: [
                EmbeddedBridgeKernel(
                    id: "emb-k1", name: "python3", notebook: "work",
                    sessionPath: "Users/me/notes/work.ipynb", state: "busy"
                ),
            ],
            executions: [sampleExec]
        )
        await controller.refresh(discovery: MenuBarDiscoveryResult(), includeEmbedded: true)
        XCTAssertEqual(controller.otherServers.count, 1)
        let embeddedInstance = try XCTUnwrap(controller.otherServers.first)
        XCTAssertEqual(embeddedInstance.server.kind, .embeddedApp)
        XCTAssertEqual(embeddedInstance.server.token, "")
        XCTAssertFalse(embeddedInstance.canStop)
        XCTAssertEqual(embeddedInstance.summaryLabel(homeDirectory: home), "Ganymede App (Embedded) · 1 kernel")
        XCTAssertEqual(embeddedInstance.server.subtitle(homeDirectory: home), "Ganymede.app · v0.20.0")

        // Menu tree includes Other Servers (1) -> Ganymede App (Embedded) -> kernel submenu
        // with Open Notebook (/Users/me/notes/work.ipynb) + Interrupt/Restart/Shut Down,
        // and omits both Stop Server and Open in Browser.
        let snapshot = controller.snapshot(
            backgroundRunning: false,
            embeddedRunning: false,
            embeddedError: nil,
            mcpMode: .off,
            tailnetShare: false,
            tailnetURL: nil,
            tailnetError: nil
        )
        XCTAssertEqual(snapshot.iconState, .stoppedWithOtherServers)
        let items = MenuBarMenuBuilder.build(from: MenuBarPresentation(
            snapshot: snapshot,
            primaryServer: nil,
            isMainAppRunning: true,
            isServerTransitioning: false,
            homeDirectory: home
        ))
        XCTAssertTrue(items.contains(.header("Other Servers (1)")))
        let embeddedMenu = items.first {
            if case .submenu(let title, _) = $0 { return title == "Ganymede App (Embedded) · 1 kernel" }
            return false
        }
        guard case .submenu(_, let subItems) = embeddedMenu else {
            return XCTFail("expected Ganymede App (Embedded) submenu")
        }
        XCTAssertTrue(subItems.contains(.info("Ganymede.app · v0.20.0")))
        XCTAssertFalse(subItems.contains {
            if case .action(let title, _, _) = $0 {
                return title == "Stop Server" || title == "Open in Browser"
            }
            return false
        })
        let kernelSubmenu = subItems.first {
            if case .submenu(let title, _) = $0 { return title.contains("work") }
            return false
        }
        guard case .submenu(_, let kernelActions) = kernelSubmenu else {
            return XCTFail("expected embedded kernel submenu for 'work'")
        }
        let expectedNotebookURL = URL(string: "ganymede://open?path=/Users/me/notes/work.ipynb")!
        XCTAssertTrue(kernelActions.contains {
            if case .action(let title, .openNotebook(let url), _) = $0 {
                return title == "Open Notebook" && url == expectedNotebookURL
            }
            return false
        })
        for expectedTitle in ["Interrupt", "Restart", "Shut Down"] {
            XCTAssertTrue(kernelActions.contains {
                if case .action(let title, .kernelAction, _) = $0 { return title == expectedTitle }
                return false
            }, "missing kernel action \(expectedTitle)")
        }

        // 4. stopServer refuses .embeddedApp without signaling any PID.
        await controller.stopServer(embeddedInstance.server, homeDirectory: home)
        XCTAssertEqual(signalsSent.value, 0)
        XCTAssertNotNil(controller.actionError)

        // 5. Kernel action routes through the bridge (never HTTP) and removes the
        // embedded entry once its last kernel shuts down.
        let kernel = try XCTUnwrap(embeddedInstance.kernels.first)
        bridge.onPerform = { [weak bridge] action, _ in
            if action == .shutDown {
                bridge?.payload?.kernels = []
            }
        }
        await controller.perform(.interrupt, on: kernel)
        XCTAssertNil(controller.actionError)
        XCTAssertEqual(httpActions.value, 0)
        XCTAssertEqual(bridge.actions.count, 1)
        XCTAssertEqual(bridge.actions[0].0, .interrupt)
        XCTAssertEqual(bridge.actions[0].1, "emb-k1")
        XCTAssertEqual(controller.otherServers.count, 1)

        // 5b. Pre-fetch concurrent removal guard: if `.embeddedApp` is cleared
        // during `bridge.perform(...)`, `refreshEmbeddedServerAfterAction` skips
        // `fetchEmbedded()` altogether (fetchCalls stays unchanged) and keeps
        // `otherServers` empty.
        let fetchCallsBefore5b = bridge.fetchCalls
        bridge.onPerform = { _, _ in
            await controller.refresh(discovery: MenuBarDiscoveryResult(), includeEmbedded: false)
        }
        await controller.perform(.interrupt, on: kernel)
        XCTAssertEqual(
            bridge.fetchCalls,
            fetchCallsBefore5b,
            "pre-fetch guard must skip fetchEmbedded() when .embeddedApp was already removed"
        )
        XCTAssertTrue(controller.otherServers.isEmpty)

        // 5c. Post-fetch concurrent removal guard: if `.embeddedApp` is still
        // present when `fetchEmbedded()` starts, then cleared while `fetchEmbedded()`
        // is suspended, `refreshEmbeddedServerAfterAction` must NOT re-append it.
        bridge.onPerform = nil
        await controller.refresh(discovery: MenuBarDiscoveryResult(), includeEmbedded: true)
        XCTAssertEqual(controller.otherServers.count, 1)
        let fetchCallsBefore5c = bridge.fetchCalls
        bridge.onFetch = { [weak bridge] in
            bridge?.onFetch = nil
            await controller.refresh(discovery: MenuBarDiscoveryResult(), includeEmbedded: false)
        }
        await controller.perform(.interrupt, on: kernel)
        XCTAssertEqual(bridge.fetchCalls, fetchCallsBefore5c + 1)
        XCTAssertTrue(
            controller.otherServers.isEmpty,
            "post-fetch guard must not re-append .embeddedApp removed while fetchEmbedded() was suspended"
        )

        // Re-populate for shutDown and error checks.
        await controller.refresh(discovery: MenuBarDiscoveryResult(), includeEmbedded: true)
        XCTAssertEqual(controller.otherServers.count, 1)
        bridge.onPerform = { [weak bridge] action, _ in
            if action == .shutDown {
                bridge?.payload?.kernels = []
            }
        }
        await controller.perform(.shutDown, on: kernel)
        XCTAssertNil(controller.actionError)
        XCTAssertEqual(bridge.actions.count, 4)
        XCTAssertEqual(bridge.actions[3].0, .shutDown)
        XCTAssertTrue(controller.otherServers.isEmpty, "embedded server should disappear once 0 kernels remain")

        // 6. Bridge action errors surface cleanly in actionError.
        bridge.actionError = FakeError(message: "kernel already dead")
        await controller.perform(.restart, on: kernel)
        XCTAssertEqual(controller.actionError, "Couldn’t restart work: kernel already dead")
    }
}
#endif
