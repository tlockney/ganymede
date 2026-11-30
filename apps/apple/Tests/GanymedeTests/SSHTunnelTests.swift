#if os(macOS)
import AppKit
import Darwin
#endif
import CryptoKit
import Foundation
import Observation
import SwiftUI
import XCTest

/// Connecting to a machine over an SSH tunnel (#707):
/// discovery parsing, loopback enforcement, token scrubbing, shell escaping,
/// optional remote `ganymede serve` auto-start, exponential-backoff reconnect,
/// teardown ordering, iOS pause/resume lifecycle, `Remote` backwards
/// compatibility, `Place` / `MachineMounts` wiring, and macOS OpenSSH arguments.
final class SSHTunnelTests: XCTestCase {
    // MARK: - Test doubles

    private final class Locked<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: Value

        init(_ value: Value) {
            storage = value
        }

        func withLock<R>(_ body: (inout Value) -> R) -> R {
            lock.withLock { body(&storage) }
        }

        var value: Value {
            lock.withLock { storage }
        }
    }

    private final class FakeClock: SSHTunnelClock, @unchecked Sendable {
        private let lock = NSLock()
        private var current: Duration = .zero
        private(set) var recordedSleeps: [Duration] = []
        /// When true, `sleep` records the requested duration and advances `current`
        /// immediately; when false, sleeps suspend until `releaseOne()` or cancellation.
        var autoAdvance = true
        private var waiters: [CheckedContinuation<Void, Error>] = []

        func now() -> Duration {
            lock.withLock { current }
        }

        func advance(by delta: Duration) {
            lock.withLock { current += delta }
        }

        func sleep(for duration: Duration) async throws {
            let immediate: Bool = lock.withLock {
                recordedSleeps.append(duration)
                if autoAdvance {
                    current += duration
                    return true
                }
                return false
            }
            if immediate {
                await Task.yield()
                try Task.checkCancellation()
                return
            }
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    lock.withLock {
                        waiters.append(cont)
                    }
                }
            } onCancel: {
                self.cancelWaiters()
            }
        }

        func releaseOne(advancing delta: Duration = .zero) {
            let waiter: CheckedContinuation<Void, Error>? = lock.withLock {
                current += delta
                return waiters.isEmpty ? nil : waiters.removeFirst()
            }
            waiter?.resume()
        }

        private func cancelWaiters() {
            let pending: [CheckedContinuation<Void, Error>] = lock.withLock {
                let all = waiters
                waiters.removeAll()
                return all
            }
            for waiter in pending {
                waiter.resume(throwing: CancellationError())
            }
        }
    }

    private final class FakeSession: SSHTunnelSession, @unchecked Sendable {
        private let lock = NSLock()
        private let execHandler: @Sendable (String) async throws -> SSHTunnelExecResult
        private let forwardHandler: @Sendable (String, Int) async throws -> Int
        private let onCloseHook: (@Sendable () -> Void)?

        private var commands: [String] = []
        private var targets: [(host: String, port: Int)] = []
        private var closes = 0
        private var disconnectHandler: (@Sendable (String?) -> Void)?

        var executedCommands: [String] { lock.withLock { commands } }
        var forwardedTargets: [(host: String, port: Int)] { lock.withLock { targets } }
        var closeCount: Int { lock.withLock { closes } }

        var onDisconnect: (@Sendable (String?) -> Void)? {
            get { lock.withLock { disconnectHandler } }
            set { lock.withLock { disconnectHandler = newValue } }
        }

        init(
            exec: @escaping @Sendable (String) async throws -> SSHTunnelExecResult,
            forward: @escaping @Sendable (String, Int) async throws -> Int,
            onClose: (@Sendable () -> Void)? = nil
        ) {
            self.execHandler = exec
            self.forwardHandler = forward
            self.onCloseHook = onClose
        }

        func exec(_ command: String) async throws -> SSHTunnelExecResult {
            lock.withLock { commands.append(command) }
            return try await execHandler(command)
        }

        func startForward(remoteHost: String, remotePort: Int) async throws -> Int {
            lock.withLock { targets.append((remoteHost, remotePort)) }
            return try await forwardHandler(remoteHost, remotePort)
        }

        func simulateDrop(_ reason: String? = "connection reset by peer") {
            let handler = lock.withLock { disconnectHandler }
            handler?(reason)
        }

        func close() {
            let shouldNotify: Bool = lock.withLock {
                closes += 1
                disconnectHandler = nil
                return closes == 1
            }
            if shouldNotify {
                onCloseHook?()
            }
        }
    }

    private final class FakeConnector: SSHTunnelConnector, @unchecked Sendable {
        private let lock = NSLock()
        private let handler: @Sendable (SSHTunnelConfig, Int) async throws -> any SSHTunnelSession
        private var attempts: [SSHTunnelConfig] = []

        var openAttempts: [SSHTunnelConfig] { lock.withLock { attempts } }

        init(_ handler: @escaping @Sendable (SSHTunnelConfig, Int) async throws -> any SSHTunnelSession) {
            self.handler = handler
        }

        func openSession(config: SSHTunnelConfig) async throws -> any SSHTunnelSession {
            let attempt = lock.withLock { () -> Int in
                attempts.append(config)
                return attempts.count
            }
            return try await handler(config, attempt)
        }
    }

    private final class MemorySecrets: SecretStore {
        var items: [String: String] = [:]
        func get(_ key: String) -> String? { items[key] }
        func set(_ key: String, _ value: String) throws { items[key] = value.isEmpty ? nil : value }
    }

    private static func discoveryOutput(
        infoJSON: String = #"{"version":"0.19.0","runtime_dir":"/home/me/.local/share/jupyter/runtime"}"#,
        remoteHome: String? = "/home/me",
        servers: [String]
    ) -> String {
        var prefix = infoJSON
        if let remoteHome {
            prefix += "\n\(SSHTunnelCommands.homeSeparator)\n\(remoteHome)"
        }
        return ([prefix] + servers).joined(separator: "\n\(SSHTunnelCommands.serverSeparator)\n")
    }

    private static func jpserverJSON(
        url: String = "http://127.0.0.1:8888/",
        hostname: String = "127.0.0.1",
        port: Int = 8888,
        baseURL: String = "/",
        token: String = "tok-secret-123",
        rootDir: String = "/home/me",
        pid: Int = 4242,
        ganymedeVersion: String? = "0.19.0",
        ganymedeApp: Bool = false
    ) -> String {
        var parts = [
            #""url":"\#(url)""#,
            #""hostname":"\#(hostname)""#,
            #""port":\#(port)"#,
            #""secure":false"#,
            #""base_url":"\#(baseURL)""#,
            #""token":"\#(token)""#,
            #""root_dir":"\#(rootDir)""#,
            #""pid":\#(pid)"#,
        ]
        if let ganymedeVersion {
            parts.append(#""ganymede_version":"\#(ganymedeVersion)""#)
        }
        if ganymedeApp {
            parts.append(#""ganymede_app":true"#)
        }
        return "{\(parts.joined(separator: ","))}"
    }

    @MainActor
    private func waitUntil(
        timeout: Duration = .seconds(3),
        _ condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = ContinuousClock.now.advanced(by: timeout)
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    // MARK: - Discovery parsing & security

    func testParsesGanymedeInfoAndJpserverPayload() throws {
        let output = Self.discoveryOutput(servers: [
            Self.jpserverJSON(
                url: "http://127.0.0.1:9123/jupyter/",
                port: 9123,
                baseURL: "/jupyter/",
                token: "super-secret-token",
                rootDir: "/home/alice/work",
                pid: 9001
            ),
        ])
        let discovered = try XCTUnwrap(try SSHTunnelDiscovery.parseDiscoveryOutput(output))
        XCTAssertEqual(discovered.remoteHost, "127.0.0.1")
        XCTAssertEqual(discovered.remotePort, 9123)
        XCTAssertEqual(discovered.basePath, "/jupyter/")
        XCTAssertEqual(discovered.token, "super-secret-token")
        XCTAssertEqual(discovered.rootDir, "/home/alice/work")
        XCTAssertEqual(discovered.pid, 9001)
        // Token must never leak into string descriptions.
        XCTAssertFalse(String(describing: discovered).contains("super-secret-token"))
        XCTAssertFalse(String(reflecting: discovered).contains("super-secret-token"))
    }

    func testParsesDirectServerInGanymedeInfoJSON() throws {
        let direct = #"{"version":"0.19.0","url":"http://[::1]:8899/","port":8899,"token":"ipv6-tok","root_dir":"/srv/nb"}"#
        let discovered = try XCTUnwrap(try SSHTunnelDiscovery.parseDiscoveryOutput(direct))
        XCTAssertEqual(discovered.remoteHost, "::1")
        XCTAssertEqual(discovered.remotePort, 8899)
        XCTAssertEqual(discovered.basePath, "/")
        XCTAssertEqual(discovered.token, "ipv6-tok")
        XCTAssertEqual(discovered.rootDir, "/srv/nb")

        let nested = #"{"version":"0.19.0","server":{"url":"http://localhost:8888/?token=query-tok","port":8888}}"#
        let nestedDiscovered = try XCTUnwrap(try SSHTunnelDiscovery.parseDiscoveryOutput(nested))
        XCTAssertEqual(nestedDiscovered.remoteHost, "127.0.0.1")
        XCTAssertEqual(nestedDiscovered.remotePort, 8888)
        XCTAssertEqual(nestedDiscovered.token, "query-tok")
    }

    func testReturnsNilWhenNoServerIsRunning() throws {
        let infoOnly = #"{"version":"0.19.0","runtime_dir":"/tmp/runtime"}"#
        XCTAssertNil(try SSHTunnelDiscovery.parseDiscoveryOutput(infoOnly))

        // Embedded Mac app info files (`ganymede_app: true`) are skipped.
        let embeddedOnly = Self.discoveryOutput(servers: [
            Self.jpserverJSON(token: "", ganymedeApp: true),
        ])
        XCTAssertNil(try SSHTunnelDiscovery.parseDiscoveryOutput(embeddedOnly))
    }

    func testPrefersGanymedeLoopbackServerOverGenericOrWildcard() throws {
        let jupyter = Self.jpserverJSON(
            url: "http://127.0.0.1:8888/", port: 8888, token: "jup", pid: 9999, ganymedeVersion: nil
        )
        let wildcard = Self.jpserverJSON(
            url: "http://localhost:8889/", hostname: "0.0.0.0", port: 8889, token: "wild", pid: 8888
        )
        let loopback = Self.jpserverJSON(
            url: "http://127.0.0.1:8890/", hostname: "127.0.0.1", port: 8890, token: "gny", pid: 5000
        )
        let output = Self.discoveryOutput(servers: [jupyter, wildcard, loopback])
        let picked = try XCTUnwrap(try SSHTunnelDiscovery.parseDiscoveryOutput(output))
        XCTAssertEqual(picked.remotePort, 8890)
        XCTAssertEqual(picked.token, "gny")
    }

    func testRejectsNonLoopbackAndMalformedDiscoveryOutput() {
        let nonLoopback = Self.discoveryOutput(servers: [
            Self.jpserverJSON(url: "http://10.0.0.5:8888/", hostname: "10.0.0.5", port: 8888, token: "secret"),
        ])
        XCTAssertThrowsError(try SSHTunnelDiscovery.parseDiscoveryOutput(nonLoopback)) { error in
            XCTAssertEqual(error as? SSHTunnelError, .nonLoopbackServer("10.0.0.5"))
            XCTAssertFalse(error.localizedDescription.contains("secret"))
        }

        let wildcardURL = Self.discoveryOutput(servers: [
            Self.jpserverJSON(url: "http://0.0.0.0:8888/", hostname: "0.0.0.0", port: 8888, token: "secret"),
        ])
        XCTAssertThrowsError(try SSHTunnelDiscovery.parseDiscoveryOutput(wildcardURL)) { error in
            XCTAssertEqual(error as? SSHTunnelError, .nonLoopbackServer("0.0.0.0"))
        }

        let httpsServer = Self.discoveryOutput(servers: [
            Self.jpserverJSON(url: "https://127.0.0.1:8888/", port: 8888, token: "secret"),
        ])
        XCTAssertNil(try? SSHTunnelDiscovery.parseDiscoveryOutput(httpsServer))

        let badBaseURL = Self.discoveryOutput(servers: [
            Self.jpserverJSON(url: "http://127.0.0.1:8888/", port: 8888, baseURL: "/a/../b", token: "secret"),
        ])
        XCTAssertNil(try? SSHTunnelDiscovery.parseDiscoveryOutput(badBaseURL))

        XCTAssertThrowsError(try SSHTunnelDiscovery.parseDiscoveryOutput("not json token=leak123")) { error in
            guard case .invalidDiscoveryOutput = error as? SSHTunnelError else {
                return XCTFail("Expected invalidDiscoveryOutput, got \(error)")
            }
            XCTAssertFalse(error.localizedDescription.contains("leak123"))
        }
        XCTAssertThrowsError(try SSHTunnelDiscovery.parseDiscoveryOutput(""))
    }

    func testTokenScrubbingAndEndpointDescriptionNeverLeakTokens() {
        let endpoint = SSHTunnelEndpoint(
            localPort: 51234,
            remoteHost: "127.0.0.1",
            remotePort: 8888,
            basePath: "/",
            token: "my-secret-token-xyz",
            rootDir: "/home/me"
        )
        XCTAssertEqual(endpoint.localURL, "http://127.0.0.1:51234")
        XCTAssertFalse(endpoint.description.contains("my-secret-token-xyz"))
        XCTAssertFalse(endpoint.debugDescription.contains("my-secret-token-xyz"))

        let withPrefix = SSHTunnelEndpoint(
            localPort: 51234,
            remoteHost: "127.0.0.1",
            remotePort: 8888,
            basePath: "/jupyter/",
            token: "my-secret-token-xyz",
            rootDir: nil
        )
        XCTAssertEqual(withPrefix.localURL, "http://127.0.0.1:51234/jupyter")

        let scrubbed = SSHTunnelDiscovery.scrub(
            #"GET http://127.0.0.1:8888/?token=abc999 Authorization: token def888 {"token":"ghi777"} raw=my-secret-token-xyz"#,
            tokens: ["my-secret-token-xyz"]
        )
        XCTAssertFalse(scrubbed.contains("abc999"))
        XCTAssertFalse(scrubbed.contains("def888"))
        XCTAssertFalse(scrubbed.contains("ghi777"))
        XCTAssertFalse(scrubbed.contains("my-secret-token-xyz"))
        XCTAssertTrue(scrubbed.contains("<redacted>"))
    }

    // MARK: - Shell escaping & command construction

    func testStartServerCommandSafelyEscapesStartFolder() throws {
        let plain = try SSHTunnelCommands.startServerCommand(startFolder: nil)
        XCTAssertTrue(plain.hasPrefix("sh -c '"))
        XCTAssertTrue(plain.contains("ganymede serve --ip 127.0.0.1 --port 0"))
        XCTAssertFalse(plain.contains(" _ '"))

        let spaced = try SSHTunnelCommands.startServerCommand(startFolder: "My Notes/2026")
        XCTAssertTrue(spaced.hasSuffix(#" _ 'My Notes/2026'"#))

        // Injection payloads are strictly quoted as a single positional arg `$1`.
        let tricky = try SSHTunnelCommands.startServerCommand(startFolder: "Bob's; $(touch /tmp/pwn) `id`")
        XCTAssertTrue(tricky.hasSuffix(#" _ 'Bob'"'"'s; $(touch /tmp/pwn) `id`'"#))

        // Dot traversal, backslashes, `!` (csh/tcsh history expansion), and control characters are rejected.
        for bad in ["../etc", "a/./b", "a\\b", "work!1", "notes\nrm -rf /", "notes\0bad"] {
            XCTAssertThrowsError(try SSHTunnelCommands.startServerCommand(startFolder: bad), bad)
        }
        XCTAssertThrowsError(try SSHTunnelCommands.shellEscapeSingleQuoted("foo!bar"))
        XCTAssertFalse(SSHTunnelCommands.discoverCommand.contains("!"))
        XCTAssertFalse(plain.contains("!"))
    }

    func testDiscoveryValidationGuardsForSecureFlagBooleansAndBasePath() throws {
        // `"secure": true` must be rejected even on an `http://127.0.0.1` URL.
        let secureTrueHTTP = Self.discoveryOutput(servers: [
            #"{"url":"http://127.0.0.1:8888/","port":8888,"secure":true,"token":"tok"}"#,
        ])
        XCTAssertNil(try SSHTunnelDiscovery.parseDiscoveryOutput(secureTrueHTTP))

        let secureFalseHTTP = Self.discoveryOutput(servers: [
            #"{"url":"http://127.0.0.1:8888/","port":8888,"secure":false,"token":"tok"}"#,
        ])
        let accepted = try XCTUnwrap(try SSHTunnelDiscovery.parseDiscoveryOutput(secureFalseHTTP))
        XCTAssertEqual(accepted.remotePort, 8888)
        XCTAssertEqual(accepted.remoteHome, "/home/me")

        // JSON numeric `1` must NOT coerce to boolean `true` for `secure` or `ganymede_app` (`strictBool`).
        let numericSecure = Self.discoveryOutput(servers: [
            #"{"url":"http://127.0.0.1:8888/","port":8888,"secure":1,"token":"tok"}"#,
        ])
        let parsedNumericSecure = try XCTUnwrap(try SSHTunnelDiscovery.parseDiscoveryOutput(numericSecure))
        XCTAssertEqual(parsedNumericSecure.remotePort, 8888)

        let numericAppMarker = Self.discoveryOutput(servers: [
            #"{"url":"http://127.0.0.1:8888/","port":8888,"ganymede_app":1,"token":"tok"}"#,
        ])
        let parsedNumericApp = try XCTUnwrap(try SSHTunnelDiscovery.parseDiscoveryOutput(numericAppMarker))
        XCTAssertEqual(parsedNumericApp.remotePort, 8888)

        // JSON booleans must NOT coerce to `1`/`0` for `port` or `pid`.
        let boolPort = Self.discoveryOutput(servers: [
            #"{"url":"http://127.0.0.1/","port":true,"token":"tok"}"#,
        ])
        XCTAssertNil(try SSHTunnelDiscovery.parseDiscoveryOutput(boolPort))

        let floatPort = Self.discoveryOutput(servers: [
            #"{"url":"http://127.0.0.1/","port":8888.5,"token":"tok"}"#,
        ])
        XCTAssertNil(try SSHTunnelDiscovery.parseDiscoveryOutput(floatPort))

        let boolPid = Self.discoveryOutput(servers: [
            #"{"url":"http://127.0.0.1:8888/","port":8888,"pid":true,"token":"tok"}"#,
        ])
        let parsedBoolPid = try XCTUnwrap(try SSHTunnelDiscovery.parseDiscoveryOutput(boolPid))
        XCTAssertNil(parsedBoolPid.pid)

        // Each `validateBasePath` rejection rule has a dedicated negative input.
        XCTAssertEqual(SSHTunnelDiscovery.validateBasePath(nil), "/")
        XCTAssertEqual(SSHTunnelDiscovery.validateBasePath(""), "/")
        XCTAssertEqual(SSHTunnelDiscovery.validateBasePath("/"), "/")
        XCTAssertEqual(SSHTunnelDiscovery.validateBasePath("/jupyter"), "/jupyter/")
        XCTAssertEqual(SSHTunnelDiscovery.validateBasePath("/a/b/"), "/a/b/")
        XCTAssertNil(SSHTunnelDiscovery.validateBasePath("relative/path"))
        XCTAssertNil(SSHTunnelDiscovery.validateBasePath("/prefix?query=1"))
        XCTAssertNil(SSHTunnelDiscovery.validateBasePath("/prefix#fragment"))
        XCTAssertNil(SSHTunnelDiscovery.validateBasePath("/prefix\\sub"))
        XCTAssertNil(SSHTunnelDiscovery.validateBasePath("/has space"))
        XCTAssertNil(SSHTunnelDiscovery.validateBasePath("/ctrl\nnewline"))
        XCTAssertNil(SSHTunnelDiscovery.validateBasePath("/ctrl\0nul"))
        XCTAssertNil(SSHTunnelDiscovery.validateBasePath("/ctrl\u{7F}del"))
        XCTAssertNil(SSHTunnelDiscovery.validateBasePath("/a/./b"))
        XCTAssertNil(SSHTunnelDiscovery.validateBasePath("/a/../b"))
    }

    @MainActor
    func testEffectiveStartFolderMatchesExactRemoteHomePrefixOnly() async {
        // Home directory `/home/work` with `startFolder = "work"` must NOT be
        // mistaken for `--root-dir /home/work/work`.
        let clock = FakeClock()
        var remote = Remote(name: "box", ssh: .init(host: "box", user: "work"), sshTunnel: .init())
        remote.startFolder = "work"

        let rootMode = Locked<(home: String?, root: String)>(("/home/work", "/home/work"))
        let sessionBox = Locked<FakeSession?>(nil)
        let connector = FakeConnector { _, attempt in
            let current = rootMode.value
            let session = FakeSession(
                exec: { _ in
                    SSHTunnelExecResult(
                        exitCode: 0,
                        stdout: Self.discoveryOutput(
                            remoteHome: current.home,
                            servers: [
                                Self.jpserverJSON(port: 8880 + attempt, token: "t\(attempt)", rootDir: current.root),
                            ]
                        ),
                        stderr: ""
                    )
                },
                forward: { _, _ in 58000 + attempt }
            )
            sessionBox.withLock { $0 = session }
            return session
        }

        let manager = SSHTunnelManager(connector: connector, clock: clock)
        manager.sync(remotes: [remote])
        let firstUp = await waitUntil { manager.endpoint(for: remote.id)?.localPort == 58001 }
        XCTAssertTrue(firstUp)
        // Server rooted at `/home/work` (user's $HOME): Files tab must open `work` (`/home/work/work`).
        XCTAssertEqual(manager.effectiveStartFolder(for: remote), "work")

        // When rooted at `/home/work/work` (`$HOME/work`), Files tab opens `/` (nil).
        rootMode.withLock { $0 = ("/home/work", "/home/work/work") }
        sessionBox.value?.simulateDrop("restarted")
        let secondUp = await waitUntil { manager.endpoint(for: remote.id)?.localPort == 58002 }
        XCTAssertTrue(secondUp)
        XCTAssertNil(manager.effectiveStartFolder(for: remote))

        // When `remoteHome` is absent, never strip `startFolder` by basename heuristic.
        rootMode.withLock { $0 = (nil, "/home/work") }
        sessionBox.value?.simulateDrop("restarted-2")
        let thirdUp = await waitUntil { manager.endpoint(for: remote.id)?.localPort == 58003 }
        XCTAssertTrue(thirdUp)
        XCTAssertEqual(manager.effectiveStartFolder(for: remote), "work")

        manager.stopAll()
    }

    // MARK: - Auto-start behavior

    @MainActor
    func testAutoStartDisabledDoesNotLaunchServerWhenNoneRunning() async {
        let clock = FakeClock()
        clock.autoAdvance = false
        var remote = Remote(name: "box", ssh: .init(host: "box", user: "me"), sshTunnel: .init(autoStartServer: false))
        remote.startFolder = "projects"

        let createdSession = Locked<FakeSession?>(nil)
        let connector = FakeConnector { _, _ in
            let session = FakeSession(
                exec: { _ in
                    SSHTunnelExecResult(
                        exitCode: 0,
                        stdout: #"{"version":"0.19.0","runtime_dir":"/home/me/.local/share/jupyter/runtime"}"#,
                        stderr: ""
                    )
                },
                forward: { _, _ in 50001 }
            )
            createdSession.withLock { $0 = session }
            return session
        }

        let manager = SSHTunnelManager(connector: connector, clock: clock)
        manager.sync(remotes: [remote])

        let enteredReconnecting = await waitUntil {
            if case .reconnecting(let attempt, let error) = manager.status(for: remote.id) {
                return attempt == 1 && (error?.contains("No running ganymede serve") == true)
            }
            return false
        }
        XCTAssertTrue(enteredReconnecting)
        XCTAssertNil(manager.endpoint(for: remote.id))
        XCTAssertEqual(createdSession.value?.executedCommands, [SSHTunnelCommands.discoverCommand])
        XCTAssertEqual(createdSession.value?.forwardedTargets.count, 0)
        XCTAssertEqual(createdSession.value?.closeCount, 1)

        manager.stopAll()
    }

    @MainActor
    func testAutoStartLaunchesGanymedeServeWithEscapedStartFolderAndPollsUntilReady() async {
        let clock = FakeClock()
        var remote = Remote(name: "box", ssh: .init(host: "box", user: "me"), sshTunnel: .init(autoStartServer: true))
        remote.startFolder = "Bob's Lab"

        let state = Locked<(discoverCalls: Int, started: Bool, session: FakeSession?)>((0, false, nil))
        let connector = FakeConnector { _, _ in
            let session = FakeSession(
                exec: { cmd in
                    if cmd == SSHTunnelCommands.discoverCommand {
                        let snapshot = state.withLock { s -> (Int, Bool) in
                            s.discoverCalls += 1
                            return (s.discoverCalls, s.started)
                        }
                        if snapshot.1 && snapshot.0 >= 3 {
                            return SSHTunnelExecResult(
                                exitCode: 0,
                                stdout: Self.discoveryOutput(servers: [
                                    Self.jpserverJSON(
                                        url: "http://127.0.0.1:41234/",
                                        port: 41234,
                                        token: "auto-started-tok",
                                        rootDir: "/home/me/Bob's Lab",
                                        pid: 7777
                                    ),
                                ]),
                                stderr: ""
                            )
                        }
                        return SSHTunnelExecResult(
                            exitCode: 0,
                            stdout: #"{"version":"0.19.0","runtime_dir":"/home/me/.local/share/jupyter/runtime"}"#,
                            stderr: ""
                        )
                    }
                    state.withLock { $0.started = true }
                    return SSHTunnelExecResult(exitCode: 0, stdout: "", stderr: "")
                },
                forward: { host, port in
                    XCTAssertEqual(host, "127.0.0.1")
                    XCTAssertEqual(port, 41234)
                    return 55111
                }
            )
            state.withLock { $0.session = session }
            return session
        }

        let manager = SSHTunnelManager(
            connector: connector,
            clock: clock,
            autoStartPollInterval: .milliseconds(250),
            autoStartTimeout: .seconds(5)
        )
        manager.sync(remotes: [remote])

        let connected = await waitUntil {
            manager.status(for: remote.id) == .connected(localPort: 55111)
        }
        XCTAssertTrue(connected)
        let endpoint = manager.endpoint(for: remote.id)
        XCTAssertEqual(endpoint?.localPort, 55111)
        XCTAssertEqual(endpoint?.remotePort, 41234)
        XCTAssertEqual(endpoint?.token, "auto-started-tok")
        // Server was rooted at `/home/me/Bob's Lab`, so effectiveStartFolder avoids double-prefixing.
        XCTAssertNil(manager.effectiveStartFolder(for: remote))

        let expectedStartCmd = try? SSHTunnelCommands.startServerCommand(startFolder: "Bob's Lab")
        let commands = state.value.session?.executedCommands ?? []
        XCTAssertEqual(commands.count, 4)
        XCTAssertEqual(commands[0], SSHTunnelCommands.discoverCommand)
        XCTAssertEqual(commands[1], expectedStartCmd)
        XCTAssertEqual(commands[2], SSHTunnelCommands.discoverCommand)
        XCTAssertEqual(commands[3], SSHTunnelCommands.discoverCommand)

        manager.stopAll()
    }

    @MainActor
    func testAutoStartTimesOutAndReportsMissingGanymedeBinary() async {
        let clock = FakeClock()
        let remote = Remote(name: "box", ssh: .init(host: "box", user: "me"), sshTunnel: .init(autoStartServer: true))

        // Case 1: remote exits 127 (ganymede not found).
        let missingClock = FakeClock()
        missingClock.autoAdvance = false
        let missingConnector = FakeConnector { _, _ in
            FakeSession(
                exec: { _ in SSHTunnelExecResult(exitCode: 127, stdout: "", stderr: "ganymede: not found") },
                forward: { _, _ in 55000 }
            )
        }
        let missingManager = SSHTunnelManager(connector: missingConnector, clock: missingClock)
        missingManager.sync(remotes: [remote])
        let missingReported = await waitUntil {
            if case .reconnecting(_, let error) = missingManager.status(for: remote.id) {
                return error?.contains("ganymede was not found") == true
            }
            return false
        }
        XCTAssertTrue(missingReported)
        missingManager.stopAll()

        // Case 2: auto-start runs, but server never appears before timeout.
        let timeoutConnector = FakeConnector { _, _ in
            FakeSession(
                exec: { cmd in
                    if cmd == SSHTunnelCommands.discoverCommand {
                        return SSHTunnelExecResult(
                            exitCode: 0,
                            stdout: #"{"version":"0.19.0","runtime_dir":"/tmp/runtime"}"#,
                            stderr: ""
                        )
                    }
                    return SSHTunnelExecResult(exitCode: 0, stdout: "", stderr: "")
                },
                forward: { _, _ in 55001 }
            )
        }
        let timeoutManager = SSHTunnelManager(
            connector: timeoutConnector,
            clock: clock,
            autoStartPollInterval: .milliseconds(250),
            autoStartTimeout: .milliseconds(500)
        )
        timeoutManager.sync(remotes: [remote])
        let timedOut = await waitUntil {
            if case .reconnecting(_, let error) = timeoutManager.status(for: remote.id) {
                return error?.contains("did not become ready in time") == true
            }
            return false
        }
        XCTAssertTrue(timedOut)
        timeoutManager.stopAll()
    }

    @MainActor
    func testEffectiveStartFolderPreservedWhenRemoteServerRootIsHome() async {
        let clock = FakeClock()
        var remote = Remote(name: "box", ssh: .init(host: "box", user: "me"), sshTunnel: .init(autoStartServer: false))
        remote.startFolder = "work/notes"

        let connector = FakeConnector { _, _ in
            FakeSession(
                exec: { _ in
                    SSHTunnelExecResult(
                        exitCode: 0,
                        stdout: Self.discoveryOutput(servers: [
                            Self.jpserverJSON(url: "http://127.0.0.1:8888/", port: 8888, token: "t", rootDir: "/home/me"),
                        ]),
                        stderr: ""
                    )
                },
                forward: { _, _ in 52000 }
            )
        }

        let manager = SSHTunnelManager(connector: connector, clock: clock)
        manager.sync(remotes: [remote])
        let connected = await waitUntil { manager.endpoint(for: remote.id) != nil }
        XCTAssertTrue(connected)
        XCTAssertEqual(manager.effectiveStartFolder(for: remote), "work/notes")
        manager.stopAll()
    }

    // MARK: - Exponential backoff, drop recovery, teardown order

    func testBackoffScheduleDoublesAndCapsWithoutOverflow() {
        let delays = (1...8).map { SSHTunnelBackoff.delay(afterFailures: $0) }
        XCTAssertEqual(
            delays,
            [.seconds(1), .seconds(2), .seconds(4), .seconds(8), .seconds(16), .seconds(30), .seconds(30), .seconds(30)]
        )
        XCTAssertEqual(SSHTunnelBackoff.delay(afterFailures: 100_000), .seconds(30))
    }

    @MainActor
    func testTunnelDropUnmountsBeforeClosingAndReconnectsWithNewPortAndToken() async {
        let clock = FakeClock()
        clock.autoAdvance = false
        let remote = Remote(name: "lab", ssh: .init(host: "lab", user: "me"), sshTunnel: .init())

        let events = Locked<[String]>([])
        let sessions = Locked<[FakeSession]>([])

        let connector = FakeConnector { _, attempt in
            let remotePort = attempt == 1 ? 8888 : 9999
            let remoteToken = attempt == 1 ? "token-one" : "token-two"
            let localPort = attempt == 1 ? 51001 : 51002
            let session = FakeSession(
                exec: { _ in
                    SSHTunnelExecResult(
                        exitCode: 0,
                        stdout: Self.discoveryOutput(servers: [
                            Self.jpserverJSON(
                                url: "http://127.0.0.1:\(remotePort)/",
                                port: remotePort,
                                token: remoteToken
                            ),
                        ]),
                        stderr: ""
                    )
                },
                forward: { _, _ in localPort },
                onClose: {
                    events.withLock { $0.append("close-\(attempt)") }
                }
            )
            sessions.withLock { $0.append(session) }
            return session
        }

        let manager = SSHTunnelManager(
            connector: connector,
            clock: clock,
            stableResetDuration: .seconds(10)
        )
        var droppedIDs: [UUID] = []
        manager.onEndpointsChanged = {
            let mounted = manager.endpoint(for: remote.id)?.localPort
            events.withLock {
                $0.append(mounted.map { "mount-\($0)" } ?? "unmount")
            }
        }
        manager.onTunnelDropped = { droppedIDs.append($0) }

        manager.sync(remotes: [remote])
        let firstConnected = await waitUntil { manager.endpoint(for: remote.id)?.localPort == 51001 }
        XCTAssertTrue(firstConnected)
        XCTAssertEqual(manager.endpoint(for: remote.id)?.token, "token-one")

        // Stay healthy beyond stableResetDuration, then drop the tunnel.
        clock.advance(by: .seconds(15))
        sessions.value.first?.simulateDrop("broken pipe token=token-one")

        let reconnecting = await waitUntil {
            if case .reconnecting(let attempt, _) = manager.status(for: remote.id) {
                return attempt == 1 && clock.recordedSleeps.count == 1
            }
            return false
        }
        XCTAssertTrue(reconnecting)
        XCTAssertNil(manager.endpoint(for: remote.id))
        XCTAssertEqual(droppedIDs, [remote.id])
        XCTAssertEqual(clock.recordedSleeps, [.seconds(1)])
        // Secret token was scrubbed from the reconnect status error.
        XCTAssertFalse(manager.status(for: remote.id).summary.contains("token-one"))

        // Critical security ordering: unmount happened BEFORE local forward closed!
        XCTAssertEqual(events.value, ["mount-51001", "unmount", "close-1"])

        // Release backoff sleep -> reconnects and picks up new remote port & token.
        clock.releaseOne(advancing: .seconds(1))
        let secondConnected = await waitUntil { manager.endpoint(for: remote.id)?.localPort == 51002 }
        XCTAssertTrue(secondConnected)
        XCTAssertEqual(manager.endpoint(for: remote.id)?.remotePort, 9999)
        XCTAssertEqual(manager.endpoint(for: remote.id)?.token, "token-two")

        // Stop cleanly: unmounts before closing second session and stops retrying.
        manager.stopAll()
        XCTAssertNil(manager.endpoint(for: remote.id))
        XCTAssertEqual(events.value, ["mount-51001", "unmount", "close-1", "mount-51002", "unmount", "close-2"])
    }

    @MainActor
    func testConsecutiveFailuresBackOffAndResetAfterStableRecovery() async {
        let clock = FakeClock()
        clock.autoAdvance = false
        let remote = Remote(name: "flaky", ssh: .init(host: "flaky", user: "me"), sshTunnel: .init())

        let currentSession = Locked<FakeSession?>(nil)
        let connector = FakeConnector { _, attempt in
            if attempt <= 2 {
                throw SSHTunnelError.connectionFailed("network unreachable")
            }
            let session = FakeSession(
                exec: { _ in
                    SSHTunnelExecResult(
                        exitCode: 0,
                        stdout: Self.discoveryOutput(servers: [
                            Self.jpserverJSON(url: "http://127.0.0.1:8888/", port: 8888, token: "ok-\(attempt)"),
                        ]),
                        stderr: ""
                    )
                },
                forward: { _, _ in 53000 + attempt }
            )
            currentSession.withLock { $0 = session }
            return session
        }

        let manager = SSHTunnelManager(
            connector: connector,
            clock: clock,
            stableResetDuration: .seconds(10)
        )
        manager.sync(remotes: [remote])

        // Failure 1 -> 1s backoff.
        let fail1 = await waitUntil { clock.recordedSleeps.count == 1 }
        XCTAssertTrue(fail1)
        XCTAssertEqual(clock.recordedSleeps, [.seconds(1)])
        clock.releaseOne(advancing: .seconds(1))

        // Failure 2 -> 2s backoff.
        let fail2 = await waitUntil { clock.recordedSleeps.count == 2 }
        XCTAssertTrue(fail2)
        XCTAssertEqual(clock.recordedSleeps, [.seconds(1), .seconds(2)])
        clock.releaseOne(advancing: .seconds(2))

        // Attempt 3 succeeds -> stays up >= 10s -> backoff resets!
        let up3 = await waitUntil { manager.endpoint(for: remote.id)?.localPort == 53003 }
        XCTAssertTrue(up3)
        clock.advance(by: .seconds(12))
        currentSession.value?.simulateDrop("dropped after stable run")

        // Next failure after stable recovery starts back at 1s (NOT 4s!).
        let resetBackoff = await waitUntil { clock.recordedSleeps.count == 3 }
        XCTAssertTrue(resetBackoff)
        XCTAssertEqual(clock.recordedSleeps, [.seconds(1), .seconds(2), .seconds(1)])

        // Dropping attempt 4 BEFORE stableResetDuration (flapping) continues backing off to 2s!
        clock.releaseOne(advancing: .seconds(1))
        let up4 = await waitUntil { manager.endpoint(for: remote.id)?.localPort == 53004 }
        XCTAssertTrue(up4)
        clock.advance(by: .seconds(2))
        currentSession.value?.simulateDrop("flapped immediately")

        let flapBackoff = await waitUntil { clock.recordedSleeps.count == 4 }
        XCTAssertTrue(flapBackoff)
        XCTAssertEqual(clock.recordedSleeps, [.seconds(1), .seconds(2), .seconds(1), .seconds(2)])

        manager.stopAll()
    }

    @MainActor
    func testReportUnhealthyReconnectsToRestartedRemoteServer() async {
        let clock = FakeClock()
        let remote = Remote(name: "box", ssh: .init(host: "box", user: "me"), sshTunnel: .init())
        let connector = FakeConnector { _, attempt in
            let port = attempt == 1 ? 8888 : 8899
            return FakeSession(
                exec: { _ in
                    SSHTunnelExecResult(
                        exitCode: 0,
                        stdout: Self.discoveryOutput(servers: [
                            Self.jpserverJSON(url: "http://127.0.0.1:\(port)/", port: port, token: "tok-\(attempt)"),
                        ]),
                        stderr: ""
                    )
                },
                forward: { _, _ in 54000 + attempt }
            )
        }

        let manager = SSHTunnelManager(
            connector: connector,
            clock: clock,
            unhealthyGraceDuration: .seconds(5)
        )
        manager.sync(remotes: [remote])
        let firstUp = await waitUntil { manager.endpoint(for: remote.id)?.remotePort == 8888 }
        XCTAssertTrue(firstUp)

        // Ignored within grace window.
        clock.advance(by: .seconds(2))
        manager.reportUnhealthy(remoteID: remote.id)
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(manager.endpoint(for: remote.id)?.remotePort, 8888)

        // Past grace window -> tears down and discovers new remote port & token.
        clock.advance(by: .seconds(6))
        manager.reportUnhealthy(remoteID: remote.id)
        let secondUp = await waitUntil { manager.endpoint(for: remote.id)?.remotePort == 8899 }
        XCTAssertTrue(secondUp)
        XCTAssertEqual(manager.endpoint(for: remote.id)?.token, "tok-2")
        manager.stopAll()
    }

    @MainActor
    func testEditingNonTransportFieldsKeepsLiveTunnelAlive() async {
        let clock = FakeClock()
        var remote = Remote(name: "box", ssh: .init(host: "box", user: "me"), sshTunnel: .init())

        let connector = FakeConnector { _, attempt in
            FakeSession(
                exec: { _ in
                    SSHTunnelExecResult(
                        exitCode: 0,
                        stdout: Self.discoveryOutput(servers: [Self.jpserverJSON(port: 8888, token: "t")]),
                        stderr: ""
                    )
                },
                forward: { _, _ in 56000 + attempt }
            )
        }

        let manager = SSHTunnelManager(connector: connector, clock: clock)
        manager.sync(remotes: [remote])
        let connected = await waitUntil { manager.endpoint(for: remote.id)?.localPort == 56001 }
        XCTAssertTrue(connected)

        // Rename and toggle sharesName/usesDevice -> must NOT tear down the live tunnel.
        remote.name = "Renamed Box"
        remote.sharesName = false
        remote.usesDevice = true
        manager.sync(remotes: [remote])
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(connector.openAttempts.count, 1)
        XCTAssertEqual(manager.endpoint(for: remote.id)?.localPort, 56001)

        // Changing SSH port restarts the tunnel.
        remote.ssh?.port = 2222
        manager.sync(remotes: [remote])
        let restarted = await waitUntil { manager.endpoint(for: remote.id)?.localPort == 56002 }
        XCTAssertTrue(restarted)
        XCTAssertEqual(connector.openAttempts.count, 2)

        manager.stopAll()
    }

    // MARK: - iOS background pause & foreground resume lifecycle

    @MainActor
    func testBackgroundPauseTearsDownAndForegroundResumeReconnects() async {
        let clock = FakeClock()
        let remote = Remote(name: "gpu", ssh: .init(host: "gpu.local", user: "me"), sshTunnel: .init())

        let sessions = Locked<[FakeSession]>([])
        let connector = FakeConnector { _, attempt in
            let session = FakeSession(
                exec: { _ in
                    SSHTunnelExecResult(
                        exitCode: 0,
                        stdout: Self.discoveryOutput(servers: [
                            Self.jpserverJSON(url: "http://127.0.0.1:8888/", port: 8888, token: "tok-\(attempt)"),
                        ]),
                        stderr: ""
                    )
                },
                forward: { _, _ in 57000 + attempt }
            )
            sessions.withLock { $0.append(session) }
            return session
        }

        let manager = SSHTunnelManager(connector: connector, clock: clock)
        manager.sync(remotes: [remote])
        let upBeforeBg = await waitUntil { manager.endpoint(for: remote.id)?.localPort == 57001 }
        XCTAssertTrue(upBeforeBg)

        // App enters background: tears down active forward immediately.
        manager.pauseAll()
        XCTAssertTrue(manager.isPaused)
        XCTAssertNil(manager.endpoint(for: remote.id))
        XCTAssertEqual(manager.status(for: remote.id), .paused)
        XCTAssertEqual(sessions.value.first?.closeCount, 1)

        // Adding another tunneled remote while paused must NOT open a session yet.
        let addedWhilePaused = Remote(name: "mini", ssh: .init(host: "mini.local", user: "me"), sshTunnel: .init())
        manager.sync(remotes: [remote, addedWhilePaused])
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(connector.openAttempts.count, 1)
        XCTAssertEqual(manager.status(for: addedWhilePaused.id), .paused)

        // App returns to foreground: reconnects both tunnels cleanly.
        manager.resumeAll()
        XCTAssertFalse(manager.isPaused)
        let bothConnected = await waitUntil {
            manager.endpoint(for: remote.id) != nil && manager.endpoint(for: addedWhilePaused.id) != nil
        }
        XCTAssertTrue(bothConnected)
        XCTAssertEqual(connector.openAttempts.count, 3)

        manager.stopAll()
    }

    @MainActor
    func testPauseAndResumeStaleGenerationCannotCorruptLiveWorker() async {
        let clock = FakeClock()
        let remote = Remote(name: "gpu", ssh: .init(host: "gpu.local", user: "me"), sshTunnel: .init())

        let gen1Gate = Locked<CheckedContinuation<Void, Never>?>(nil)
        let gen1Entered = Locked(false)
        let connector = FakeConnector { _, attempt in
            if attempt == 1 {
                // Generation 1 blocks inside `openSession` and fails late after pause/resume.
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    gen1Gate.withLock { $0 = cont }
                    gen1Entered.withLock { $0 = true }
                }
                throw SSHTunnelError.connectionFailed("stale gen1 failure")
            }
            return FakeSession(
                exec: { _ in
                    SSHTunnelExecResult(
                        exitCode: 0,
                        stdout: Self.discoveryOutput(servers: [
                            Self.jpserverJSON(url: "http://127.0.0.1:888\(attempt)/", port: 8880 + attempt, token: "tok-\(attempt)"),
                        ]),
                        stderr: ""
                    )
                },
                forward: { _, _ in 57100 + attempt }
            )
        }

        let manager = SSHTunnelManager(
            connector: connector,
            clock: clock,
            unhealthyGraceDuration: .seconds(5)
        )
        manager.sync(remotes: [remote])
        let reachedGen1 = await waitUntil { gen1Entered.value }
        XCTAssertTrue(reachedGen1)

        // Rapid pause -> resume while gen 1 is still in flight.
        manager.pauseAll()
        manager.resumeAll()
        let gen2Connected = await waitUntil { manager.endpoint(for: remote.id)?.localPort == 57102 }
        XCTAssertTrue(gen2Connected)

        // Now release gen 1 to throw late; it must NOT clear gen 2's connectedAt / disconnectSignal.
        let gate = gen1Gate.withLock { cont -> CheckedContinuation<Void, Never>? in
            let c = cont
            cont = nil
            return c
        }
        gate?.resume()
        try? await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(manager.endpoint(for: remote.id)?.localPort, 57102)

        // Prove gen 2's connectedAt & disconnectSignal are still intact via reportUnhealthy.
        clock.advance(by: .seconds(10))
        manager.reportUnhealthy(remoteID: remote.id)
        let gen3Connected = await waitUntil { manager.endpoint(for: remote.id)?.localPort == 57103 }
        XCTAssertTrue(gen3Connected)

        manager.stopAll()
    }

    @MainActor
    func testRetryNowAndRetryWaitingWakeBackingOffTunnelsImmediately() async {
        let clock = FakeClock()
        clock.autoAdvance = false
        let remoteA = Remote(name: "a", ssh: .init(host: "a.local", user: "me"), sshTunnel: .init())
        let remoteB = Remote(name: "b", ssh: .init(host: "b.local", user: "me"), sshTunnel: .init())

        let shouldSucceed = Locked<[UUID: Bool]>([remoteA.id: false, remoteB.id: false])
        let connector = FakeConnector { config, attempt in
            guard shouldSucceed.value[config.remoteID] == true else {
                throw SSHTunnelError.connectionFailed("offline")
            }
            return FakeSession(
                exec: { _ in
                    SSHTunnelExecResult(
                        exitCode: 0,
                        stdout: Self.discoveryOutput(servers: [
                            Self.jpserverJSON(port: 8888, token: "tok-\(attempt)"),
                        ]),
                        stderr: ""
                    )
                },
                forward: { _, _ in 57200 + attempt }
            )
        }

        let manager = SSHTunnelManager(connector: connector, clock: clock)
        manager.sync(remotes: [remoteA, remoteB])
        let bothBackingOff = await waitUntil {
            if case .reconnecting(let a, _) = manager.status(for: remoteA.id),
               case .reconnecting(let b, _) = manager.status(for: remoteB.id) {
                return a == 1 && b == 1
            }
            return false
        }
        XCTAssertTrue(bothBackingOff)

        // `retryNow(remoteID:)` wakes ONLY remoteA while FakeClock stays stalled.
        shouldSucceed.withLock { $0[remoteA.id] = true }
        manager.retryNow(remoteID: remoteA.id)
        let aConnected = await waitUntil { manager.endpoint(for: remoteA.id) != nil }
        XCTAssertTrue(aConnected)
        XCTAssertNil(manager.endpoint(for: remoteB.id))

        // `retryWaiting()` wakes remoteB without advancing FakeClock.
        shouldSucceed.withLock { $0[remoteB.id] = true }
        manager.retryWaiting()
        let bConnected = await waitUntil { manager.endpoint(for: remoteB.id) != nil }
        XCTAssertTrue(bConnected)

        manager.stopAll()
    }

    @MainActor
    func testPlaceReachabilityRecheckAndUnhealthyRecoveryPastGraceWindow() async {
        let clock = FakeClock()
        let remote = Remote(name: "box", ssh: .init(host: "box", user: "me"), sshTunnel: .init())
        let id = remote.id.uuidString

        let probeCount = Locked(0)
        let probeResult = Locked(false)
        let sleepWaiters = Locked<[CheckedContinuation<Void, Never>]>([])
        let reachability = PlaceReachability(
            probe: { _, _ in
                probeCount.withLock { $0 += 1 }
                return probeResult.value
            },
            sleep: { _ in
                await withTaskCancellationHandler {
                    await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                        sleepWaiters.withLock { $0.append(cont) }
                    }
                } onCancel: {
                    let pending = sleepWaiters.withLock { list -> [CheckedContinuation<Void, Never>] in
                        let all = list
                        list.removeAll()
                        return all
                    }
                    for cont in pending { cont.resume() }
                }
            }
        )

        let connector = FakeConnector { _, attempt in
            FakeSession(
                exec: { _ in
                    SSHTunnelExecResult(
                        exitCode: 0,
                        stdout: Self.discoveryOutput(servers: [
                            Self.jpserverJSON(url: "http://127.0.0.1:889\(attempt)/", port: 8890 + attempt, token: "tok-\(attempt)"),
                        ]),
                        stderr: ""
                    )
                },
                forward: { _, _ in 57300 + attempt }
            )
        }

        let manager = SSHTunnelManager(
            connector: connector,
            clock: clock,
            unhealthyGraceDuration: .seconds(5)
        )
        let unreachableCalls = Locked(0)
        reachability.onUnreachable = { machineID in
            unreachableCalls.withLock { $0 += 1 }
            if let uuid = UUID(uuidString: machineID) {
                manager.reportUnhealthy(remoteID: uuid)
            }
        }

        manager.sync(remotes: [remote])
        let firstUp = await waitUntil { manager.endpoint(for: remote.id)?.localPort == 57301 }
        XCTAssertTrue(firstUp)

        func releaseNextPoll() {
            let cont = sleepWaiters.withLock { list -> CheckedContinuation<Void, Never>? in
                list.isEmpty ? nil : list.removeFirst()
            }
            cont?.resume()
        }

        // Start watching: failure #1 (T=0s) does NOT fire onUnreachable.
        reachability.watch([.machine(id)], on: URL(string: "http://127.0.0.1:9000/?token=app")!)
        let polled1 = await waitUntil { probeCount.value == 1 && !sleepWaiters.value.isEmpty }
        XCTAssertTrue(polled1)
        XCTAssertEqual(unreachableCalls.value, 0)

        // Failure #2 at T=1s (INSIDE the 5s grace window): fires onUnreachable,
        // suppressed by reportUnhealthy's grace window.
        clock.advance(by: .seconds(1))
        releaseNextPoll()
        let polled2 = await waitUntil { probeCount.value == 2 && !sleepWaiters.value.isEmpty }
        XCTAssertTrue(polled2)
        XCTAssertEqual(unreachableCalls.value, 1)
        XCTAssertEqual(manager.endpoint(for: remote.id)?.localPort, 57301)

        // Failure #3 at T=6s (PAST the 5s grace window): `failures >= 2` MUST fire
        // onUnreachable again so the tunnel is NOT permanently wedged!
        clock.advance(by: .seconds(5))
        releaseNextPoll()
        let recovered = await waitUntil {
            unreachableCalls.value >= 2 && manager.endpoint(for: remote.id)?.localPort == 57302
        }
        XCTAssertTrue(recovered)
        XCTAssertEqual(manager.endpoint(for: remote.id)?.token, "tok-2")

        // `recheck(id)` immediately interrupts backoff sleep and runs a fresh poll.
        probeResult.withLock { $0 = true }
        let beforeRecheck = probeCount.value
        reachability.recheck(id)
        let rechecked = await waitUntil { probeCount.value > beforeRecheck && reachability.isReachable(.machine(id)) }
        XCTAssertTrue(rechecked)

        reachability.watch([], on: nil)
        manager.stopAll()
    }

    @MainActor
    func testIOSSessionLifecycleKeepsListenerBoundUntilCloseAfterUnmount() async {
        let clock = FakeClock()
        let remote = Remote(name: "ios-box", ssh: .init(host: "ios.local", user: "me"), sshTunnel: .init())

        let events = Locked<[String]>([])
        let lifecycleBox = Locked<IOSSessionLifecycle?>(nil)

        final class LifecycleSession: SSHTunnelSession, @unchecked Sendable {
            let lifecycle = IOSSessionLifecycle()
            let events: Locked<[String]>
            let attempt: Int

            var onDisconnect: (@Sendable (String?) -> Void)? {
                get { lifecycle.onDisconnect }
                set { lifecycle.onDisconnect = newValue }
            }

            init(attempt: Int, events: Locked<[String]>) {
                self.attempt = attempt
                self.events = events
            }

            func exec(_ command: String) async throws -> SSHTunnelExecResult {
                let execID = lifecycle.registerExec { _ in }
                if let execID {
                    lifecycle.unregisterExec(execID)
                }
                return SSHTunnelExecResult(
                    exitCode: 0,
                    stdout: SSHTunnelTests.discoveryOutput(servers: [
                        SSHTunnelTests.jpserverJSON(port: 8888, token: "tok-\(attempt)"),
                    ]),
                    stderr: ""
                )
            }

            func startForward(remoteHost: String, remotePort: Int) async throws -> Int {
                let accepted = lifecycle.setListener { [events, attempt] in
                    events.withLock { $0.append("listener-closed-\(attempt)") }
                }
                guard accepted else { throw SSHTunnelError.disconnected("closed") }
                return 57400 + attempt
            }

            func close() {
                lifecycle.close { [events, attempt] in
                    events.withLock { $0.append("parent-closed-\(attempt)") }
                }
            }
        }

        let connector = FakeConnector { _, attempt in
            let session = LifecycleSession(attempt: attempt, events: events)
            if attempt == 1 {
                lifecycleBox.withLock { $0 = session.lifecycle }
            }
            return session
        }

        let manager = SSHTunnelManager(connector: connector, clock: clock)
        manager.onEndpointsChanged = { [weak manager] in
            guard let manager else { return }
            if manager.endpoint(for: remote.id) == nil {
                events.withLock { $0.append("unmounted") }
            }
        }

        manager.sync(remotes: [remote])
        let connected = await waitUntil { manager.endpoint(for: remote.id)?.localPort == 57401 }
        XCTAssertTrue(connected)

        let lifecycle = try? XCTUnwrap(lifecycleBox.value)
        // Completed exec calls must not accumulate in activeExecs.
        XCTAssertEqual(lifecycle?.activeExecCount, 0)
        // Register a mock in-flight exec to verify handleParentClosed aborts it too.
        let abortedExec = Locked(false)
        _ = lifecycle?.registerExec { _ in abortedExec.withLock { $0 = true } }
        XCTAssertEqual(lifecycle?.activeExecCount, 1)

        // Simulate unexpected parent SSH drop (as happens on iOS NIO EventLoop):
        // listener MUST stay bound until SSHTunnelManager unmounts and calls close().
        lifecycle?.handleParentClosed(reason: "connection reset")
        XCTAssertEqual(lifecycle?.isParentActive, false)
        XCTAssertEqual(lifecycle?.activeExecCount, 0)
        XCTAssertTrue(abortedExec.value)

        let reconnected = await waitUntil { manager.endpoint(for: remote.id)?.localPort == 57402 }
        XCTAssertTrue(reconnected)

        let recorded = events.value
        let unmountIdx = recorded.firstIndex(of: "unmounted")
        let listenerClosedIdx = recorded.firstIndex(of: "listener-closed-1")
        XCTAssertNotNil(unmountIdx)
        XCTAssertNotNil(listenerClosedIdx)
        if let u = unmountIdx, let l = listenerClosedIdx {
            XCTAssertLessThan(u, l, "ServerHost unmount MUST precede releasing the iOS local listener port")
        }

        manager.stopAll()
    }

    @MainActor
    func testMultiWindowBackgroundSaveCoordinatorWaitsForAllScenes() {
        var active = false
        var suspendCount = 0
        var scheduledDrains: [@MainActor () -> Void] = []

        let coordinator = BackgroundTunnelSuspendCoordinator(
            hasActiveScene: { active },
            suspendTunnels: { suspendCount += 1 },
            scheduleDrain: { work in scheduledDrains.append(work) }
        )

        // Same-turn race: Window B enters background with `!pageModel.ready` and finishes
        // synchronously BEFORE Window A's onChange(of: phase) runs in the same pass.
        coordinator.beginBackgroundSave() // Window B
        coordinator.endBackgroundSave()   // Window B finishes synchronously
        XCTAssertEqual(suspendCount, 0, "Must defer drain so sibling scenes can register their save")

        coordinator.beginBackgroundSave() // Window A starts async save in same pass
        // Run the drain scheduled by Window B -> Window A is still saving, so MUST NOT suspend.
        while !scheduledDrains.isEmpty {
            scheduledDrains.removeFirst()()
        }
        XCTAssertEqual(suspendCount, 0, "Must NOT suspend tunnels while Window A is still saving")

        // Window A finishes saving -> next drain suspends shared tunnels once.
        coordinator.endBackgroundSave()
        while !scheduledDrains.isEmpty {
            scheduledDrains.removeFirst()()
        }
        XCTAssertEqual(suspendCount, 1)

        // Returning to foreground before a save finishes cancels suspension even if
        // the scene later becomes `.foregroundInactive` (`hasActiveScene() == false`)
        // before the save drains.
        active = false
        coordinator.beginBackgroundSave()
        active = true
        coordinator.sceneBecameActive()
        active = false
        coordinator.endBackgroundSave()
        while !scheduledDrains.isEmpty {
            scheduledDrains.removeFirst()()
        }
        XCTAssertEqual(suspendCount, 1, "Must NOT suspend after sceneBecameActive() cleared pending suspend")
    }

    @MainActor
    func testIOSHeadlessServerReadinessLeavesTunnelsPausedUntilSceneBecomesActive() async {
        let clock = FakeClock()
        let remote = Remote(name: "gpu", ssh: .init(host: "gpu.local", user: "me"), sshTunnel: .init())
        let serverURL = URL(string: "http://127.0.0.1:8888/")!

        let connector = FakeConnector { _, attempt in
            FakeSession(
                exec: { _ in
                    SSHTunnelExecResult(
                        exitCode: 0,
                        stdout: Self.discoveryOutput(servers: [
                            Self.jpserverJSON(url: "http://127.0.0.1:8888/", port: 8888, token: "tok-\(attempt)"),
                        ]),
                        stderr: ""
                    )
                },
                forward: { _, _ in 58000 + attempt }
            )
        }

        var active = false
        var scheduledDrains: [@MainActor () -> Void] = []
        var startsRequested = 1
        var restarts = 0

        let tunnels = SSHTunnelManager(connector: connector, clock: clock, initiallyPaused: true)
        let lifecycle = IOSTunnelLifecycle(
            tunnels: tunnels,
            hasActiveScene: { active },
            scheduleDrain: { work in scheduledDrains.append(work) }
        )

        // 1. Cold background App Intent launch: tunnels start paused and stay paused
        // across initial `sync(remotes:)`, failed `stopAll()` + retry, and headless
        // `resumeServerIfNeeded()` server recovery.
        XCTAssertTrue(tunnels.isPaused)
        tunnels.sync(remotes: [remote])
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(connector.openAttempts.count, 0)
        XCTAssertEqual(tunnels.status(for: remote.id), .paused)
        XCTAssertNil(tunnels.endpoint(for: remote.id))

        tunnels.stopAll()
        XCTAssertTrue(tunnels.isPaused, "stopAll() must preserve pause state during headless background starts")
        tunnels.sync(remotes: [remote])
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(connector.openAttempts.count, 0)
        XCTAssertEqual(tunnels.status(for: remote.id), .paused)

        await lifecycle.resumeServerIfNeeded(
            serverURL: { serverURL },
            startsRequested: { startsRequested },
            isIdle: { true },
            probe: { _ in false },
            restart: {
                restarts += 1
                startsRequested += 1
                tunnels.sync(remotes: [remote])
            }
        )
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(restarts, 1, "Headless readiness must still restart a dead local server")
        XCTAssertTrue(tunnels.isPaused, "Headless server readiness must NOT resume SSH tunnels")
        XCTAssertEqual(connector.openAttempts.count, 0)
        XCTAssertEqual(tunnels.status(for: remote.id), .paused)

        // 2. Foreground scene becomes active: resumes paused tunnels and mounts endpoint.
        active = true
        lifecycle.sceneBecameActive()
        XCTAssertFalse(tunnels.isPaused)
        let firstUp = await waitUntil { tunnels.endpoint(for: remote.id)?.localPort == 58001 }
        XCTAssertTrue(firstUp)
        XCTAssertEqual(connector.openAttempts.count, 1)

        // 3. Background Shortcut running `resumeServerIfNeeded()` during an in-flight
        // background save must NOT cancel the pending tunnel suspension.
        active = false
        lifecycle.beginBackgroundSave()
        await lifecycle.resumeServerIfNeeded(
            serverURL: { serverURL },
            startsRequested: { startsRequested },
            isIdle: { true },
            probe: { _ in false },
            restart: {
                restarts += 1
                startsRequested += 1
            }
        )
        XCTAssertEqual(restarts, 2)
        lifecycle.endBackgroundSave()
        while !scheduledDrains.isEmpty {
            scheduledDrains.removeFirst()()
        }
        XCTAssertTrue(tunnels.isPaused, "Pending background save must still suspend tunnels after headless readyServer()")
        XCTAssertNil(tunnels.endpoint(for: remote.id))
        XCTAssertEqual(tunnels.status(for: remote.id), .paused)

        // 4. Another background Shortcut while paused restarts dead local server without
        // reopening SSH tunnels.
        await lifecycle.resumeServerIfNeeded(
            serverURL: { serverURL },
            startsRequested: { startsRequested },
            isIdle: { true },
            probe: { _ in false },
            restart: {
                restarts += 1
                startsRequested += 1
                tunnels.sync(remotes: [remote])
            }
        )
        try? await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(restarts, 3)
        XCTAssertTrue(tunnels.isPaused)
        XCTAssertEqual(connector.openAttempts.count, 1)
        XCTAssertNil(tunnels.endpoint(for: remote.id))

        // 5. Foreground scene returns: resumes tunnels and cancels any pending suspend.
        active = true
        lifecycle.sceneBecameActive()
        let secondUp = await waitUntil { tunnels.endpoint(for: remote.id)?.localPort == 58002 }
        XCTAssertTrue(secondUp)
        XCTAssertEqual(connector.openAttempts.count, 2)

        // Returning to foreground cancels pending background suspension even if
        // the scene transitions to `.foregroundInactive` (`hasActiveScene() == false`)
        // before `endBackgroundSave()` drains — dropping `suspendCoordinator.sceneBecameActive()`
        // from `IOSTunnelLifecycle.sceneBecameActive()` leaves `suspendRequested == true`
        // and wrongly pauses tunnels here.
        active = false
        lifecycle.beginBackgroundSave()
        active = true
        lifecycle.sceneBecameActive()
        active = false
        lifecycle.endBackgroundSave()
        while !scheduledDrains.isEmpty {
            scheduledDrains.removeFirst()()
        }
        XCTAssertFalse(
            tunnels.isPaused,
            "sceneBecameActive() must clear pending suspend even if hasActiveScene() later becomes false"
        )
        XCTAssertEqual(tunnels.endpoint(for: remote.id)?.localPort, 58002)

        tunnels.stopAll()
    }

    @MainActor
    func testIPadAuxiliarySceneLifecycleTransitionsAndMultiSceneCoordination() async {
        let clock = FakeClock()
        let remote = Remote(name: "gpu", ssh: .init(host: "gpu.local", user: "me"), sshTunnel: .init())
        let serverURL = URL(string: "http://127.0.0.1:8888/")!

        let connector = FakeConnector { _, attempt in
            FakeSession(
                exec: { _ in
                    SSHTunnelExecResult(
                        exitCode: 0,
                        stdout: Self.discoveryOutput(servers: [
                            Self.jpserverJSON(url: "http://127.0.0.1:8888/", port: 8888, token: "tok-\(attempt)"),
                        ]),
                        stderr: ""
                    )
                },
                forward: { _, _ in 58100 + attempt }
            )
        }

        var mainActive = false
        var auxActive = false
        var scheduledDrains: [@MainActor () -> Void] = []
        var serverRunning = false
        var serverAlive = true
        var startCalls = 0
        var startsRequested = 0
        var restarts = 0

        let tunnels = SSHTunnelManager(connector: connector, clock: clock, initiallyPaused: true)
        let lifecycle = IOSTunnelLifecycle(
            tunnels: tunnels,
            hasActiveScene: { mainActive || auxActive },
            scheduleDrain: { work in scheduledDrains.append(work) }
        )

        func drainAll() {
            while !scheduledDrains.isEmpty {
                scheduledDrains.removeFirst()()
            }
        }

        func driveAuxiliaryPhase(from oldPhase: ScenePhase, to newPhase: ScenePhase) {
            AuxiliarySceneTunnelLifecycleModifier.handlePhaseChange(
                from: oldPhase,
                to: newPhase,
                onBecomeActive: {
                    lifecycle.auxiliarySceneBecameActive(
                        startServerIfNeeded: {
                            if !serverRunning {
                                startCalls += 1
                                startsRequested += 1
                                serverRunning = true
                                serverAlive = true
                                tunnels.sync(remotes: [remote])
                            }
                        },
                        resumeServerIfNeeded: {
                            await lifecycle.resumeServerIfNeeded(
                                serverURL: { serverRunning ? serverURL : nil },
                                startsRequested: { startsRequested },
                                isIdle: { true },
                                probe: { _ in serverAlive },
                                restart: {
                                    restarts += 1
                                    startsRequested += 1
                                    serverAlive = true
                                    tunnels.sync(remotes: [remote])
                                }
                            )
                        }
                    )
                },
                onEnterBackground: {
                    lifecycle.sceneEnteredBackground()
                }
            )
        }

        // 1. Cold background mount of an auxiliary scene (oldPhase == .background,
        // newPhase == .background) must NOT resume tunnels, start the server, or
        // schedule a spurious background suspend.
        tunnels.sync(remotes: [remote])
        driveAuxiliaryPhase(from: .background, to: .background)
        XCTAssertTrue(tunnels.isPaused)
        XCTAssertEqual(startCalls, 0)
        XCTAssertTrue(scheduledDrains.isEmpty)

        // 2. Cold launch directly into an auxiliary TerminalScene / EditorScene
        // becoming `.active`: starts the server if needed, resumes SSH tunnels,
        // and mounts the endpoint.
        auxActive = true
        driveAuxiliaryPhase(from: .active, to: .active)
        XCTAssertEqual(startCalls, 1, "Cold auxiliary scene activation must call startServerIfNeeded")
        XCTAssertFalse(tunnels.isPaused)
        let firstUp = await waitUntil { tunnels.endpoint(for: remote.id)?.localPort == 58101 }
        XCTAssertTrue(firstUp)
        XCTAssertEqual(connector.openAttempts.count, 1)

        // 3. Main scene enters `.background` while auxiliary scene stays `.active`:
        // tunnels MUST NOT pause.
        mainActive = true
        mainActive = false
        lifecycle.beginBackgroundSave()
        lifecycle.endBackgroundSave()
        drainAll()
        XCTAssertFalse(tunnels.isPaused, "Tunnels must stay up while an auxiliary scene remains active")
        XCTAssertEqual(tunnels.endpoint(for: remote.id)?.localPort, 58101)

        // 4. Auxiliary scene entering `.inactive` (Control Center / App Switcher)
        // must NOT pause tunnels.
        auxActive = false
        driveAuxiliaryPhase(from: .active, to: .inactive)
        drainAll()
        XCTAssertFalse(tunnels.isPaused, "Inactive auxiliary scene must not suspend tunnels")
        XCTAssertEqual(tunnels.endpoint(for: remote.id)?.localPort, 58101)

        // 5. Auxiliary scene is the last scene to enter `.background`: tunnels pause
        // cleanly on the next drain without hanging waiting on a notebook save.
        driveAuxiliaryPhase(from: .inactive, to: .background)
        XCTAssertFalse(scheduledDrains.isEmpty, "Auxiliary scene entering .background must schedule drain")
        drainAll()
        XCTAssertTrue(tunnels.isPaused, "Last auxiliary scene entering .background must pause tunnels")
        XCTAssertNil(tunnels.endpoint(for: remote.id))
        XCTAssertEqual(tunnels.status(for: remote.id), .paused)

        // 6. App resumes from background directly into an auxiliary scene while the
        // embedded server's socket died in background: resumes SSH tunnels AND
        // restarts the dead local server.
        serverAlive = false
        auxActive = true
        driveAuxiliaryPhase(from: .background, to: .active)
        XCTAssertFalse(tunnels.isPaused)
        let secondUp = await waitUntil {
            tunnels.endpoint(for: remote.id)?.localPort == 58102 && restarts == 1
        }
        XCTAssertTrue(secondUp, "Auxiliary scene returning to .active must resume tunnels and restart dead server")

        // 7. Auxiliary scene activation cancels pending background suspension even
        // if the scene then transitions to `.foregroundInactive` (`hasActiveScene() == false`)
        // before the main scene's background save finishes draining.
        mainActive = false
        auxActive = false
        lifecycle.beginBackgroundSave()
        auxActive = true
        driveAuxiliaryPhase(from: .inactive, to: .active)
        auxActive = false
        lifecycle.endBackgroundSave()
        drainAll()
        XCTAssertFalse(
            tunnels.isPaused,
            "Auxiliary scene becoming active must clear pending suspend even if later .foregroundInactive"
        )
        XCTAssertEqual(tunnels.endpoint(for: remote.id)?.localPort, 58102)

        // 8a. Main scene backgrounds while saving AND auxiliary scene backgrounds
        // before save finishes: tunnels pause ONLY after the save completes.
        mainActive = true
        auxActive = true
        mainActive = false
        lifecycle.beginBackgroundSave()
        auxActive = false
        driveAuxiliaryPhase(from: .active, to: .background)
        drainAll()
        XCTAssertFalse(tunnels.isPaused, "Must NOT pause while main scene's notebook save is still in flight")
        XCTAssertEqual(tunnels.endpoint(for: remote.id)?.localPort, 58102)

        lifecycle.endBackgroundSave()
        drainAll()
        XCTAssertTrue(tunnels.isPaused, "Must pause once main scene's save completes and no scene is active")
        XCTAssertNil(tunnels.endpoint(for: remote.id))

        // 8b. Same-turn reverse order: auxiliary scene backgrounds FIRST in the
        // runloop pass (scheduling drain), then main scene calls beginBackgroundSave()
        // in the same pass before the drain runs.
        mainActive = true
        auxActive = true
        driveAuxiliaryPhase(from: .background, to: .active)
        let thirdUp = await waitUntil { tunnels.endpoint(for: remote.id)?.localPort == 58103 }
        XCTAssertTrue(thirdUp)

        auxActive = false
        driveAuxiliaryPhase(from: .active, to: .background)
        mainActive = false
        lifecycle.beginBackgroundSave()
        drainAll()
        XCTAssertFalse(
            tunnels.isPaused,
            "Drain scheduled by auxiliary scene must defer when main scene registers a save in the same turn"
        )
        lifecycle.endBackgroundSave()
        drainAll()
        XCTAssertTrue(tunnels.isPaused)
        XCTAssertNil(tunnels.endpoint(for: remote.id))

        // 8c. Main starts saving, auxiliary becomes active (clearing suspendRequested),
        // then auxiliary backgrounds BEFORE main's save finishes: sceneEnteredBackground()
        // must re-arm suspendRequested so tunnels still pause once main finishes saving.
        mainActive = true
        auxActive = false
        lifecycle.sceneBecameActive()
        let fourthUp = await waitUntil { tunnels.endpoint(for: remote.id)?.localPort == 58104 }
        XCTAssertTrue(fourthUp)

        mainActive = false
        lifecycle.beginBackgroundSave()
        auxActive = true
        driveAuxiliaryPhase(from: .inactive, to: .active)
        auxActive = false
        driveAuxiliaryPhase(from: .active, to: .background)
        drainAll()
        XCTAssertFalse(tunnels.isPaused, "Must wait for in-flight main save before pausing")
        lifecycle.endBackgroundSave()
        drainAll()
        XCTAssertTrue(
            tunnels.isPaused,
            "Auxiliary backgrounding after activation must re-arm suspension once in-flight save completes"
        )

        tunnels.stopAll()
    }

    @MainActor
    func testAuxiliarySceneDirtyEditorBackgroundSaveDefersSuspendAndRespectsTimeoutAndExpiry() async {
        let clock = FakeClock()
        let remote = Remote(name: "gpu", ssh: .init(host: "gpu.local", user: "me"), sshTunnel: .init())

        let connector = FakeConnector { _, attempt in
            FakeSession(
                exec: { _ in
                    SSHTunnelExecResult(
                        exitCode: 0,
                        stdout: Self.discoveryOutput(servers: [
                            Self.jpserverJSON(url: "http://127.0.0.1:8888/", port: 8888, token: "tok-\(attempt)"),
                        ]),
                        stderr: ""
                    )
                },
                forward: { _, _ in 58200 + attempt }
            )
        }

        var active = true
        var scheduledDrains: [@MainActor () -> Void] = []
        let tunnels = SSHTunnelManager(connector: connector, clock: clock, initiallyPaused: true)
        let lifecycle = IOSTunnelLifecycle(
            tunnels: tunnels,
            hasActiveScene: { active },
            scheduleDrain: { work in scheduledDrains.append(work) }
        )

        func drainAll() {
            while !scheduledDrains.isEmpty {
                scheduledDrains.removeFirst()()
            }
        }

        tunnels.sync(remotes: [remote])
        lifecycle.sceneBecameActive()
        let firstUp = await waitUntil { tunnels.endpoint(for: remote.id)?.localPort == 58201 }
        XCTAssertTrue(firstUp)

        // 1. Dirty EditorWindow save completes over the still-open SSH tunnel
        // even when EditorScene called sceneEnteredBackground() earlier in the same turn,
        // and cancels the pending timeout task immediately on completion.
        active = false
        lifecycle.sceneEnteredBackground()

        var saveContinuation: CheckedContinuation<Void, Never>?
        var endTaskCount = 0
        let sleepCancelled = Locked(false)
        let sleepStarted = Locked(false)
        let sleepContBox = Locked<CheckedContinuation<Void, Error>?>(nil)
        lifecycle.runBackgroundSave(
            timeout: .seconds(5),
            beginTask: { _ in { endTaskCount += 1 } },
            sleep: { _ in
                try await withTaskCancellationHandler {
                    try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                        let alreadyCancelled = sleepCancelled.value
                        if alreadyCancelled {
                            cont.resume(throwing: CancellationError())
                            return
                        }
                        sleepContBox.withLock { $0 = cont }
                        sleepStarted.withLock { $0 = true }
                    }
                } onCancel: {
                    sleepCancelled.withLock { $0 = true }
                    let cont = sleepContBox.withLock { c -> CheckedContinuation<Void, Error>? in
                        let existing = c
                        c = nil
                        return existing
                    }
                    cont?.resume(throwing: CancellationError())
                }
            },
            save: {
                await withCheckedContinuation { cont in
                    saveContinuation = cont
                }
            }
        )
        let saveStarted = await waitUntil { saveContinuation != nil && sleepStarted.value }
        XCTAssertTrue(saveStarted)
        drainAll()
        XCTAssertFalse(tunnels.isPaused, "Tunnel must stay open while dirty EditorWindow save is in flight")
        XCTAssertEqual(tunnels.endpoint(for: remote.id)?.localPort, 58201)
        XCTAssertEqual(endTaskCount, 0)
        XCTAssertFalse(sleepCancelled.value)

        saveContinuation?.resume()
        saveContinuation = nil
        let saveEnded = await waitUntil { endTaskCount == 1 && sleepCancelled.value }
        XCTAssertTrue(saveEnded, "Finishing save must end background task and cancel timeoutTask")
        drainAll()
        XCTAssertTrue(tunnels.isPaused, "Tunnel must pause after dirty EditorWindow save finishes")
        XCTAssertNil(tunnels.endpoint(for: remote.id))
        XCTAssertEqual(endTaskCount, 1)

        // 2. Stalled save releases via timeout so tunnels never wedge open, and
        // late save completion MUST NOT double-decrement `pendingSaves` while a
        // concurrent sibling scene save is still in flight (`pendingSaves == 2 -> 1`,
        // late completion must NOT decrement `1 -> 0`).
        active = true
        lifecycle.sceneBecameActive()
        let secondUp = await waitUntil { tunnels.endpoint(for: remote.id)?.localPort == 58202 }
        XCTAssertTrue(secondUp)

        active = false
        var stalledContinuation: CheckedContinuation<Void, Never>?
        var stalledSaveReturned = false
        var timeoutEndTaskCount = 0
        lifecycle.beginBackgroundSave() // Concurrent sibling scene save (`pendingSaves == 1`)
        lifecycle.sceneEnteredBackground()
        lifecycle.runBackgroundSave(
            timeout: .milliseconds(30),
            beginTask: { _ in { timeoutEndTaskCount += 1 } },
            save: {
                await withCheckedContinuation { cont in
                    stalledContinuation = cont
                }
                stalledSaveReturned = true
            }
        )
        let stalledStarted = await waitUntil { stalledContinuation != nil }
        XCTAssertTrue(stalledStarted)
        let timedOut = await waitUntil { timeoutEndTaskCount == 1 }
        XCTAssertTrue(timedOut, "Stalled background save must finish when timeout fires")
        drainAll()
        XCTAssertFalse(tunnels.isPaused, "Sibling scene save is still in flight after editor timeout")
        XCTAssertEqual(timeoutEndTaskCount, 1)

        // Late completion of the timed-out save must be ignored by `guard !didComplete else { return }`.
        stalledContinuation?.resume()
        stalledContinuation = nil
        let stalledReturned = await waitUntil { stalledSaveReturned }
        XCTAssertTrue(stalledReturned)
        try? await Task.sleep(for: .milliseconds(20))
        drainAll()
        XCTAssertFalse(
            tunnels.isPaused,
            "Late save completion after timeout must NOT double-decrement pendingSaves while sibling save is in flight"
        )
        XCTAssertEqual(tunnels.endpoint(for: remote.id)?.localPort, 58202)
        XCTAssertEqual(timeoutEndTaskCount, 1, "Late save completion must not double-end background task")

        // Now the sibling save finishes -> tunnels pause cleanly.
        lifecycle.endBackgroundSave()
        drainAll()
        XCTAssertTrue(tunnels.isPaused)
        XCTAssertNil(tunnels.endpoint(for: remote.id))

        // 3. Background task expiration handler releases this save once immediately,
        // and late save completion MUST NOT double-decrement `pendingSaves` while
        // an overlapping sibling save is still in flight.
        active = true
        lifecycle.sceneBecameActive()
        let thirdUp = await waitUntil { tunnels.endpoint(for: remote.id)?.localPort == 58203 }
        XCTAssertTrue(thirdUp)

        active = false
        var expiringContinuation: CheckedContinuation<Void, Never>?
        var expiringSaveReturned = false
        var expireHandler: (@MainActor () -> Void)?
        var expiryEndTaskCount = 0
        lifecycle.beginBackgroundSave() // Concurrent sibling scene save (`pendingSaves == 1`)
        lifecycle.sceneEnteredBackground()
        lifecycle.runBackgroundSave(
            timeout: .seconds(5),
            beginTask: { onExpire in
                expireHandler = onExpire
                return { expiryEndTaskCount += 1 }
            },
            save: {
                await withCheckedContinuation { cont in
                    expiringContinuation = cont
                }
                expiringSaveReturned = true
            }
        )
        let expiryStarted = await waitUntil { expiringContinuation != nil }
        XCTAssertTrue(expiryStarted)
        drainAll()
        XCTAssertFalse(tunnels.isPaused)

        expireHandler?()
        XCTAssertEqual(expiryEndTaskCount, 1)
        drainAll()
        XCTAssertFalse(tunnels.isPaused, "Sibling save must still hold tunnels open after editor task expiry")

        expiringContinuation?.resume()
        expiringContinuation = nil
        let expiringReturned = await waitUntil { expiringSaveReturned }
        XCTAssertTrue(expiringReturned)
        try? await Task.sleep(for: .milliseconds(20))
        drainAll()
        XCTAssertFalse(
            tunnels.isPaused,
            "Late save completion after expiration must NOT double-decrement pendingSaves while sibling save is in flight"
        )
        XCTAssertEqual(tunnels.endpoint(for: remote.id)?.localPort, 58203)
        XCTAssertEqual(expiryEndTaskCount, 1, "Late save completion after expiration must not double-end task")

        lifecycle.endBackgroundSave()
        drainAll()
        XCTAssertTrue(tunnels.isPaused, "Tunnels must pause once sibling save completes")
        XCTAssertNil(tunnels.endpoint(for: remote.id))

        // 4. Synchronous expiration inside `beginTask` before it returns cleanup
        // invokes `cleanup()` immediately and returns without launching `save` or
        // double-decrementing a concurrent sibling save.
        active = true
        lifecycle.sceneBecameActive()
        let fourthUp = await waitUntil { tunnels.endpoint(for: remote.id)?.localPort == 58204 }
        XCTAssertTrue(fourthUp)

        active = false
        var syncCleanupCount = 0
        var syncSaveRan = 0
        lifecycle.beginBackgroundSave() // Sibling save (`pendingSaves == 1`)
        lifecycle.runBackgroundSave(
            timeout: .milliseconds(20),
            beginTask: { onExpire in
                onExpire()
                return { syncCleanupCount += 1 }
            },
            save: {
                syncSaveRan += 1
            }
        )
        XCTAssertEqual(
            syncCleanupCount,
            1,
            "Synchronous expiry inside beginTask must invoke returned cleanup immediately"
        )
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(syncSaveRan, 0, "Synchronous expiry must return early without running save")
        drainAll()
        XCTAssertFalse(
            tunnels.isPaused,
            "Synchronous expiry must decrement only its own pendingSave, leaving sibling save protected"
        )
        XCTAssertEqual(tunnels.endpoint(for: remote.id)?.localPort, 58204)

        lifecycle.endBackgroundSave()
        drainAll()
        XCTAssertTrue(tunnels.isPaused)
        XCTAssertNil(tunnels.endpoint(for: remote.id))

        tunnels.stopAll()
    }

    @MainActor
    func testEditorBackgroundSaveModifierGuardsAndSavesDirtyDocument() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gny-editor-bg-save-\(UUID().uuidString)", isDirectory: true)
        let web = dir.appendingPathComponent("web", isDirectory: true)
        let files = dir.appendingPathComponent("files", isDirectory: true)
        try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "<!doctype html>".write(to: web.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        let file = files.appendingPathComponent("notes.txt")
        try "initial\n".write(to: file, atomically: true, encoding: .utf8)

        let host = try ServerHost(config: [
            "root_dir": files.path,
            "static_dir": web.path,
            "cookie_secret_file": dir.appendingPathComponent("cookie_secret").path,
            "port": 0,
        ])
        defer { host.stop() }
        let endpoint = try XCTUnwrap(ServerEndpoint(serverURL: host.url))

        let document = EditorDocument(EditorRequest(path: "notes.txt"), local: { endpoint })
        await document.load()
        XCTAssertTrue(document.loaded)
        XCTAssertFalse(document.dirty)

        var runCount = 0
        var pendingSave: (@MainActor () async -> Void)?

        // 1. Clean document entering `.background` must NOT start a background save.
        EditorBackgroundSaveModifier.handlePhaseChange(
            from: .active,
            to: .background,
            document: document,
            runBackgroundSave: { save in
                runCount += 1
                pendingSave = save
            }
        )
        XCTAssertEqual(runCount, 0, "Clean EditorDocument must not invoke runBackgroundSave on background")

        // 2. Dirty document already in `.background` (`.background -> .background`)
        // or moving to `.inactive` must NOT trigger a background save.
        document.edited("updated over background save\n")
        XCTAssertTrue(document.dirty)

        EditorBackgroundSaveModifier.handlePhaseChange(
            from: .background,
            to: .background,
            document: document,
            runBackgroundSave: { _ in runCount += 1 }
        )
        XCTAssertEqual(runCount, 0, "Repeated .background phase must not re-trigger runBackgroundSave")

        EditorBackgroundSaveModifier.handlePhaseChange(
            from: .active,
            to: .inactive,
            document: document,
            runBackgroundSave: { _ in runCount += 1 }
        )
        XCTAssertEqual(runCount, 0, ".inactive must not trigger runBackgroundSave")

        // 3. Dirty document transitioning `.inactive -> .background` invokes
        // `runBackgroundSave` and writes the updated content via `document.save()`.
        EditorBackgroundSaveModifier.handlePhaseChange(
            from: .inactive,
            to: .background,
            document: document,
            runBackgroundSave: { save in
                runCount += 1
                pendingSave = save
            }
        )
        XCTAssertEqual(runCount, 1, "Dirty EditorDocument entering .background must invoke runBackgroundSave")
        let saveWork = try XCTUnwrap(pendingSave)
        await saveWork()
        XCTAssertFalse(document.dirty, "runBackgroundSave closure must invoke document.save() and clear dirty")
        XCTAssertEqual(
            try String(contentsOf: file, encoding: .utf8),
            "updated over background save\n",
            "document.save() must persist dirty edits to the server"
        )
    }

    #if os(macOS)
    // Live hosted SwiftUI view tests run inside an NSWindow on macOS;
    // GanymedeTests-iOS executes hostless without a UIApplication or
    // UIWindowScene, while the platform-neutral transition logic itself is
    // covered cross-platform above.
    @MainActor
    func testAuxiliarySceneTunnelLifecycleModifierDrivesLiveSwiftUIScenePhaseTransitions() async {
        @MainActor
        func mount<V: View>(_ view: V) -> () -> Void {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 80, height: 80),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            let host = NSHostingView(rootView: view)
            host.frame = NSRect(x: 0, y: 0, width: 80, height: 80)
            window.contentView = host
            window.orderBack(nil)
            host.layoutSubtreeIfNeeded()
            return {
                window.contentView = nil
                window.orderOut(nil)
            }
        }

        // 1. Live SwiftUI view starting `.active`: `initial: true` fires onBecomeActive,
        // `.inactive` is ignored, `.background` fires onEnterBackground, and returning
        // to `.active` fires onBecomeActive again.
        let activeDriver = AuxiliaryPhaseDriver(.active)
        var events: [String] = []
        let teardownActive = mount(HostedAuxiliaryProbe(
            driver: activeDriver,
            onBecomeActive: { events.append("active") },
            onEnterBackground: { events.append("background") }
        ))
        defer { teardownActive() }

        let gotInitialActive = await waitUntil { events == ["active"] }
        XCTAssertTrue(gotInitialActive, "initial: true must fire onBecomeActive on mount when scene is .active; got \(events)")

        activeDriver.phase = .inactive
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(events, ["active"], ".inactive must not trigger active or background callbacks")

        activeDriver.phase = .background
        let gotBackground = await waitUntil { events == ["active", "background"] }
        XCTAssertTrue(gotBackground, "Transition to .background must fire onEnterBackground; got \(events)")

        activeDriver.phase = .active
        let gotSecondActive = await waitUntil { events == ["active", "background", "active"] }
        XCTAssertTrue(gotSecondActive, "Transition back to .active must fire onBecomeActive; got \(events)")

        // 2. Live SwiftUI view mounting initially in `.background` (`oldPhase == .background,
        // newPhase == .background`): must NOT trigger onEnterBackground or onBecomeActive.
        let backgroundDriver = AuxiliaryPhaseDriver(.background)
        var bgEvents: [String] = []
        let teardownBg = mount(HostedAuxiliaryProbe(
            driver: backgroundDriver,
            onBecomeActive: { bgEvents.append("active") },
            onEnterBackground: { bgEvents.append("background") }
        ))
        defer { teardownBg() }

        try? await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(bgEvents, [], "Initial mount in .background must not fire onEnterBackground or onBecomeActive")

        backgroundDriver.phase = .active
        let bgBecameActive = await waitUntil { bgEvents == ["active"] }
        XCTAssertTrue(bgBecameActive, "Transition from initial .background to .active must fire onBecomeActive; got \(bgEvents)")

        // 3. Live SwiftUI `EditorBackgroundSaveModifier`: dirty document triggers
        // `runBackgroundSave` on `.active -> .background` transition, clean does not.
        let editorDriver = AuxiliaryPhaseDriver(.active)
        let editorDoc = EditorDocument(EditorRequest(path: "live.txt"), local: { nil })
        var editorSaveTriggers = 0
        let teardownEditor = mount(HostedEditorSaveProbe(
            driver: editorDriver,
            document: editorDoc,
            runBackgroundSave: { _ in editorSaveTriggers += 1 }
        ))
        defer { teardownEditor() }

        editorDriver.phase = .background
        try? await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(editorSaveTriggers, 0, "Clean editor must not trigger runBackgroundSave on background")

        editorDriver.phase = .active
        try? await Task.sleep(for: .milliseconds(40))
        editorDoc.edited("dirty text")
        editorDriver.phase = .background
        let gotEditorSave = await waitUntil { editorSaveTriggers == 1 }
        XCTAssertTrue(gotEditorSave, "Dirty editor transitioning to .background must trigger runBackgroundSave")
    }
    #endif

    /// Verifies that production iPad auxiliary scenes (`TerminalScene`, `EditorScene`),
    /// `EditorWindow`, `ContentView.iOSEditorCover`, `GanymedeApp`, and `AppModel`
    /// actually wire the shared lifecycle modifiers and `.environment(model)` (#1066).
    func testTerminalSceneEditorSceneAndGanymedeAppWireAuxiliarySceneLifecycle() throws {
        let sourcesDir = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // GanymedeTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // apple
            .appendingPathComponent("Sources/Ganymede", isDirectory: true)

        func extractBraceBlock(startingAt marker: String, in source: String) throws -> String {
            let startRange = try XCTUnwrap(
                source.range(of: marker),
                "Could not locate '\(marker)' in source"
            )
            guard let openBrace = source[startRange.lowerBound...].firstIndex(of: "{") else {
                XCTFail("Missing opening brace after '\(marker)'")
                return ""
            }
            var depth = 0
            var idx = openBrace
            while idx < source.endIndex {
                let ch = source[idx]
                if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        return String(source[startRange.lowerBound...idx])
                    }
                }
                idx = source.index(after: idx)
            }
            XCTFail("Unbalanced braces for '\(marker)'")
            return ""
        }

        let terminalSource = try String(
            contentsOf: sourcesDir.appendingPathComponent("Terminal/TerminalWindow.swift"),
            encoding: .utf8
        )
        let terminalScene = try extractBraceBlock(startingAt: "struct TerminalScene: View", in: terminalSource)
        XCTAssertTrue(
            terminalScene.contains("@Environment(AppModel.self) private var model"),
            "TerminalScene must read AppModel from environment"
        )
        XCTAssertTrue(
            terminalScene.contains(".auxiliarySceneTunnelLifecycle(model: model)"),
            "TerminalScene must wire auxiliarySceneTunnelLifecycle(model: model)"
        )

        let editorSource = try String(
            contentsOf: sourcesDir.appendingPathComponent("Editor/EditorWindow.swift"),
            encoding: .utf8
        )
        let editorScene = try extractBraceBlock(startingAt: "struct EditorScene: View", in: editorSource)
        XCTAssertTrue(
            editorScene.contains("@Environment(AppModel.self) private var model"),
            "EditorScene must read AppModel from environment"
        )
        XCTAssertTrue(
            editorScene.contains(".auxiliarySceneTunnelLifecycle(model: model)"),
            "EditorScene must wire auxiliarySceneTunnelLifecycle(model: model)"
        )

        let editorWindow = try extractBraceBlock(startingAt: "struct EditorWindow: View", in: editorSource)
        XCTAssertTrue(
            editorWindow.contains("@Environment(AppModel.self) private var model"),
            "EditorWindow must read AppModel from environment on iOS"
        )
        XCTAssertTrue(
            editorWindow.contains(".editorBackgroundSave(document: document, model: model)"),
            "EditorWindow must wire editorBackgroundSave(document: document, model: model)"
        )

        let contentViewSource = try String(
            contentsOf: sourcesDir.appendingPathComponent("ContentView.swift"),
            encoding: .utf8
        )
        let editorCover = try extractBraceBlock(
            startingAt: "private func iOSEditorCover(for request: EditorRequest) -> some View",
            in: contentViewSource
        )
        XCTAssertTrue(
            editorCover.contains(".environment(model)"),
            "ContentView.iOSEditorCover must inject .environment(model) for EditorWindow"
        )

        let appSource = try String(
            contentsOf: sourcesDir.appendingPathComponent("GanymedeApp.swift"),
            encoding: .utf8
        )
        let terminalSceneGroup = try extractBraceBlock(
            startingAt: "WindowGroup(\"Terminal\", for: TerminalRequest.self) { $request in\n            TerminalScene(request: request)",
            in: appSource
        )
        XCTAssertTrue(
            terminalSceneGroup.contains(".environment(model)"),
            "GanymedeApp must inject .environment(model) into TerminalScene"
        )
        let editorSceneGroup = try extractBraceBlock(
            startingAt: "WindowGroup(\"Editor\", for: EditorRequest.self) { $request in\n            EditorScene(request: request)",
            in: appSource
        )
        XCTAssertTrue(
            editorSceneGroup.contains(".environment(model)"),
            "GanymedeApp must inject .environment(model) into EditorScene"
        )

        let appModelSource = try String(
            contentsOf: sourcesDir.appendingPathComponent("AppModel.swift"),
            encoding: .utf8
        )
        let auxActiveFunc = try extractBraceBlock(startingAt: "func auxiliarySceneBecameActive()", in: appModelSource)
        XCTAssertTrue(auxActiveFunc.contains("tunnelLifecycle.auxiliarySceneBecameActive("))
        XCTAssertTrue(auxActiveFunc.contains("startIfNeeded()"))
        XCTAssertTrue(auxActiveFunc.contains("resumeServerIfNeeded()"))

        let auxBackgroundFunc = try extractBraceBlock(startingAt: "func sceneEnteredBackground()", in: appModelSource)
        XCTAssertTrue(auxBackgroundFunc.contains("tunnelLifecycle.sceneEnteredBackground()"))

        let runBackgroundSaveFunc = try extractBraceBlock(startingAt: "func runBackgroundSave(", in: appModelSource)
        XCTAssertTrue(
            runBackgroundSaveFunc.contains("tunnelLifecycle.runBackgroundSave("),
            "AppModel.runBackgroundSave must delegate to tunnelLifecycle.runBackgroundSave"
        )
        XCTAssertTrue(
            runBackgroundSaveFunc.contains("UIApplication.shared.beginBackgroundTask(withName: name)"),
            "AppModel.runBackgroundSave must acquire a UIBackgroundTask"
        )
        XCTAssertTrue(
            runBackgroundSaveFunc.contains("onExpire()"),
            "AppModel.runBackgroundSave must invoke onExpire() when iOS expires the background task"
        )
        XCTAssertTrue(
            runBackgroundSaveFunc.contains("UIApplication.shared.endBackgroundTask(taskID)"),
            "AppModel.runBackgroundSave must release its UIBackgroundTask"
        )
        XCTAssertTrue(
            runBackgroundSaveFunc.contains("save: save"),
            "AppModel.runBackgroundSave must forward the save closure"
        )

        let tunnelSource = try String(
            contentsOf: sourcesDir.appendingPathComponent("SSHTunnel.swift"),
            encoding: .utf8
        )
        let viewModifierHelper = try extractBraceBlock(
            startingAt: "func auxiliarySceneTunnelLifecycle(model: AppModel) -> some View",
            in: tunnelSource
        )
        XCTAssertTrue(viewModifierHelper.contains("model.auxiliarySceneBecameActive()"))
        XCTAssertTrue(viewModifierHelper.contains("model.sceneEnteredBackground()"))

        let editorSaveHelper = try extractBraceBlock(
            startingAt: "func editorBackgroundSave(document: EditorDocument, model: AppModel) -> some View",
            in: tunnelSource
        )
        XCTAssertTrue(
            editorSaveHelper.contains("model.runBackgroundSave(name: \"SaveEditorDocument\", save: save)"),
            "View.editorBackgroundSave(document:model:) must delegate to model.runBackgroundSave"
        )
    }

    func testMultiChannelConnectCancellationClosesAllHappyEyeballsAttempts() async {
        // Simulate dual-stack Happy Eyeballs registering IPv6, IPv4, and fallback channels.
        let closedCounts = Locked<[Int]>([0, 0, 0])
        let cancelState = MultiChannelConnectCancellation()

        for index in 0..<3 {
            let registered = cancelState.register {
                closedCounts.withLock { $0[index] += 1 }
            }
            XCTAssertTrue(registered)
        }
        XCTAssertEqual(cancelState.registeredCount, 3)

        // Cancel via Swift Task cancellation handler (matching `IOSSSHTunnelConnector.openSession`).
        let task = Task {
            try await withTaskCancellationHandler {
                try await Task.sleep(for: .seconds(30))
            } onCancel: {
                cancelState.cancel()
            }
        }
        try? await Task.sleep(for: .milliseconds(20))
        task.cancel()
        do {
            try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        // Every concurrent Happy Eyeballs channel MUST have been closed once.
        XCTAssertTrue(cancelState.isCancelled)
        XCTAssertEqual(cancelState.registeredCount, 0)
        XCTAssertEqual(closedCounts.value, [1, 1, 1])

        // Late channel registrations after cancel must be rejected immediately.
        let lateClosed = Locked(false)
        XCTAssertFalse(cancelState.register { lateClosed.withLock { $0 = true } })
        XCTAssertFalse(lateClosed.value)

        // `clear()` drops references on success so a subsequent cancel never closes established channels.
        let clearedState = MultiChannelConnectCancellation()
        let clearedClosed = Locked(false)
        XCTAssertTrue(clearedState.register { clearedClosed.withLock { $0 = true } })
        clearedState.clear()
        XCTAssertEqual(clearedState.registeredCount, 0)
        clearedState.cancel()
        XCTAssertFalse(clearedClosed.value)
    }

    func testSSHExecCancellationAbortsInFlightExecAndRejectsLateRegistration() async {
        let execCancel = SSHExecCancellation()
        let abortCount = Locked(0)

        let task = Task {
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                    let registered = execCancel.setAbort {
                        abortCount.withLock { $0 += 1 }
                        cont.resume(throwing: CancellationError())
                    }
                    if !registered {
                        cont.resume(throwing: CancellationError())
                    }
                }
            } onCancel: {
                execCancel.cancel()
            }
        }
        try? await Task.sleep(for: .milliseconds(20))
        task.cancel()
        do {
            try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertTrue(execCancel.isCancelled)
        XCTAssertEqual(abortCount.value, 1)
        XCTAssertFalse(execCancel.setAbort { abortCount.withLock { $0 += 1 } })
        execCancel.cancel()
        XCTAssertEqual(abortCount.value, 1)

        // `clear()` drops the abort callback on normal completion.
        let normalCancel = SSHExecCancellation()
        let normalAborted = Locked(false)
        XCTAssertTrue(normalCancel.setAbort { normalAborted.withLock { $0 = true } })
        normalCancel.clear()
        normalCancel.cancel()
        XCTAssertFalse(normalAborted.value)
    }

    private final class FakeIOSConnection: IOSSSHTunnelConnection, @unchecked Sendable {
        typealias ExecHandler = @Sendable (
            String, SSHConnectionProblem, IOSSessionLifecycle, SSHExecCancellation
        ) async throws -> SSHTunnelExecResult
        typealias ForwardHandler = @Sendable (String, Int, IOSSessionLifecycle) async throws -> Int

        private let lock = NSLock()
        private var closeCallback: (@Sendable () -> Void)?
        private var _closeCount = 0
        let execHandler: ExecHandler
        let forwardHandler: ForwardHandler

        var closeCount: Int { lock.withLock { _closeCount } }

        init(
            exec: @escaping ExecHandler = { _, _, _, _ in
                SSHTunnelExecResult(exitCode: 0, stdout: "", stderr: "")
            },
            forward: @escaping ForwardHandler = { _, _, _ in 58100 }
        ) {
            self.execHandler = exec
            self.forwardHandler = forward
        }

        func whenClosed(_ handler: @escaping @Sendable () -> Void) {
            lock.withLock { closeCallback = handler }
        }

        func simulateParentClose() {
            let cb = lock.withLock { closeCallback }
            cb?()
        }

        func runExec(
            command: String,
            problem: SSHConnectionProblem,
            lifecycle: IOSSessionLifecycle,
            execCancel: SSHExecCancellation
        ) async throws -> SSHTunnelExecResult {
            try await execHandler(command, problem, lifecycle, execCancel)
        }

        func startForward(
            targetHost: String,
            remotePort: Int,
            lifecycle: IOSSessionLifecycle
        ) async throws -> Int {
            try await forwardHandler(targetHost, remotePort, lifecycle)
        }

        func close() {
            lock.withLock { _closeCount += 1 }
        }
    }

    func testIOSSSHTunnelConnectorOpenSessionCancellationWiringClosesAllChannels() async throws {
        let suite = "SSHTunnelTests.ios.open.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let hostKeys = HostKeyStore(defaults: defaults)
        let testKey = Curve25519.Signing.PrivateKey()
        let config = SSHTunnelConfig(remoteID: UUID(), host: "gpu.example", user: "alice", port: 2222)

        // 1. Active `withTaskCancellationHandler` wiring closes all concurrent Happy
        // Eyeballs channels registered during `connect`.
        let closedCounts = Locked<[Int]>([0, 0])
        let channelsRegistered = Locked(false)
        let capturedCancelState = Locked<MultiChannelConnectCancellation?>(nil)
        let safetyError = SSHTunnelError.connectionFailed("connect cancellation handler never fired")

        let connector = IOSSSHTunnelConnector(
            keyProvider: { testKey },
            hostKeys: hostKeys
        ) { request in
            capturedCancelState.withLock { $0 = request.cancelState }
            return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<any IOSSSHTunnelConnection, Error>) in
                let completed = Locked(false)
                let resumeOnce: @Sendable (Result<any IOSSSHTunnelConnection, Error>) -> Void = { outcome in
                    let shouldResume = completed.withLock { done -> Bool in
                        guard !done else { return false }
                        done = true
                        return true
                    }
                    if shouldResume { cont.resume(with: outcome) }
                }

                for index in 0..<2 {
                    let ok = request.cancelState.register {
                        let bothClosed = closedCounts.withLock { counts -> Bool in
                            counts[index] += 1
                            return counts[0] > 0 && counts[1] > 0
                        }
                        if bothClosed {
                            resumeOnce(.failure(SSHTunnelError.connectionFailed("socket closed")))
                        }
                    }
                    if !ok {
                        resumeOnce(.failure(CancellationError()))
                        return
                    }
                }
                channelsRegistered.withLock { $0 = true }

                // Safety timer so a broken cancellation handler fails promptly instead of hanging.
                DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(3)) {
                    resumeOnce(.failure(safetyError))
                }
            }
        }

        let started = ContinuousClock.now
        let task = Task {
            try await connector.openSession(config: config)
        }
        let registered = await waitUntil { channelsRegistered.value }
        XCTAssertTrue(registered)
        XCTAssertEqual(capturedCancelState.value?.registeredCount, 2)

        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            let elapsed = started.duration(to: ContinuousClock.now)
            XCTAssertLessThan(elapsed, .seconds(2), "openSession must cancel promptly via withTaskCancellationHandler")
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        XCTAssertEqual(closedCounts.value, [1, 1], "Both Happy Eyeballs attempts must be closed once on cancellation")
        XCTAssertEqual(capturedCancelState.value?.isCancelled, true)

        // 2. If `connect` races and returns a live connection just as cancellation fires,
        // `openSession` closes the connection immediately and throws CancellationError.
        let lateConnection = FakeIOSConnection()
        let lateConnectEntered = Locked(false)
        let lateConnectGate = Locked<CheckedContinuation<Void, Never>?>(nil)
        let racingConnector = IOSSSHTunnelConnector(
            keyProvider: { testKey },
            hostKeys: hostKeys
        ) { _ in
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                lateConnectGate.withLock { $0 = cont }
                lateConnectEntered.withLock { $0 = true }
            }
            return lateConnection
        }
        let racingTask = Task {
            try await racingConnector.openSession(config: config)
        }
        let entered = await waitUntil { lateConnectEntered.value }
        XCTAssertTrue(entered)
        racingTask.cancel()
        let gate = lateConnectGate.withLock { cont -> CheckedContinuation<Void, Never>? in
            let c = cont
            cont = nil
            return c
        }
        gate?.resume()
        do {
            _ = try await racingTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected.
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
        XCTAssertEqual(lateConnection.closeCount, 1, "Connection returned after cancellation must be closed immediately")

        // 3. Normal success clears `cancelState` (later cancels do not close established channels),
        // empty user is rejected, and errors scrub tokens.
        let successConn = FakeIOSConnection()
        let successCancelState = Locked<MultiChannelConnectCancellation?>(nil)
        let successClosed = Locked(false)
        let okConnectCalls = Locked(0)
        let okConnector = IOSSSHTunnelConnector(
            keyProvider: { testKey },
            hostKeys: hostKeys
        ) { request in
            okConnectCalls.withLock { $0 += 1 }
            successCancelState.withLock { $0 = request.cancelState }
            _ = request.cancelState.register { successClosed.withLock { $0 = true } }
            return successConn
        }
        let session = try await okConnector.openSession(config: config)
        XCTAssertEqual(okConnectCalls.value, 1)
        XCTAssertEqual(successCancelState.value?.registeredCount, 0)
        successCancelState.value?.cancel()
        XCTAssertFalse(successClosed.value)
        session.close()
        XCTAssertEqual(successConn.closeCount, 1)

        // Invalid configs (empty user, invalid host, invalid port) must fail before dialing.
        let invalidConfigs = [
            SSHTunnelConfig(remoteID: UUID(), host: "gpu.example", user: ""),
            SSHTunnelConfig(remoteID: UUID(), host: "-oProxyCommand=evil", user: "alice"),
            SSHTunnelConfig(remoteID: UUID(), host: "gpu.example", user: "alice", port: 70_000),
        ]
        for invalid in invalidConfigs {
            do {
                _ = try await okConnector.openSession(config: invalid)
                XCTFail("Expected invalidConfig for \(invalid)")
            } catch SSHTunnelError.invalidConfig {
                // Expected.
            }
        }
        XCTAssertEqual(okConnectCalls.value, 1, "Invalid configs must be rejected before invoking connect")

        let failingConnector = IOSSSHTunnelConnector(
            keyProvider: { testKey },
            hostKeys: hostKeys
        ) { request in
            request.problem.set("Denied at http://127.0.0.1:8888/?token=supersecret-token")
            throw SSHTunnelError.connectionFailed("raw")
        }
        do {
            _ = try await failingConnector.openSession(config: config)
            XCTFail("Expected connectionFailed")
        } catch SSHTunnelError.connectionFailed(let message) {
            XCTAssertFalse(message.contains("supersecret-token"))
            XCTAssertTrue(message.contains("<redacted>"))
        }
    }

    func testIOSSSHTunnelSessionExecCancellationWiringAbortsInFlightExec() async throws {
        let suite = "SSHTunnelTests.ios.exec.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let hostKeys = HostKeyStore(defaults: defaults)
        let config = SSHTunnelConfig(remoteID: UUID(), host: "gpu.example", user: "alice")

        let abortCount = Locked(0)
        let abortRegistered = Locked(false)
        let capturedExecCancel = Locked<SSHExecCancellation?>(nil)
        let seenForwardTarget = Locked<(String, Int)?>(nil)
        let execMode = Locked("block")
        let safetyError = SSHTunnelError.connectionFailed("exec cancellation handler never fired")

        let fakeConn = FakeIOSConnection(
            exec: { command, _, lifecycle, execCancel in
                capturedExecCancel.withLock { $0 = execCancel }
                if execMode.value == "succeed" {
                    _ = execCancel.setAbort { abortCount.withLock { $0 += 1 } }
                    return SSHTunnelExecResult(exitCode: 0, stdout: "ran:\(command)", stderr: "")
                }
                return try await withCheckedThrowingContinuation { (cont: CheckedContinuation<SSHTunnelExecResult, Error>) in
                    let completed = Locked(false)
                    let resumeOnce: @Sendable (Result<SSHTunnelExecResult, Error>) -> Void = { outcome in
                        let shouldResume = completed.withLock { done -> Bool in
                            guard !done else { return false }
                            done = true
                            return true
                        }
                        if shouldResume { cont.resume(with: outcome) }
                    }

                    guard let execID = lifecycle.registerExec({ error in
                        resumeOnce(.failure(error))
                    }) else {
                        resumeOnce(.failure(SSHTunnelError.disconnected("SSH session closed.")))
                        return
                    }

                    let ok = execCancel.setAbort {
                        abortCount.withLock { $0 += 1 }
                        lifecycle.unregisterExec(execID)
                        resumeOnce(.failure(CancellationError()))
                    }
                    if !ok {
                        lifecycle.unregisterExec(execID)
                        resumeOnce(.failure(CancellationError()))
                        return
                    }
                    abortRegistered.withLock { $0 = true }

                    // Safety timer so removing `withTaskCancellationHandler` fails promptly instead of hanging.
                    DispatchQueue.global().asyncAfter(deadline: .now() + .seconds(3)) {
                        lifecycle.unregisterExec(execID)
                        resumeOnce(.failure(safetyError))
                    }
                }
            },
            forward: { targetHost, remotePort, _ in
                seenForwardTarget.withLock { $0 = (targetHost, remotePort) }
                return 58222
            }
        )

        let connector = IOSSSHTunnelConnector(
            keyProvider: { nil },
            hostKeys: hostKeys
        ) { request in
            request.problem.set("remote closed at http://127.0.0.1:8888/?token=leak-xyz")
            return fakeConn
        }

        let session = try await connector.openSession(config: config)

        // 1. Active `withTaskCancellationHandler` wiring inside `IOSSSHTunnelSession.exec`
        // triggers `execCancel.cancel()` and aborts the in-flight exec promptly.
        let started = ContinuousClock.now
        let execTask = Task {
            try await session.exec(SSHTunnelCommands.discoverCommand)
        }
        let armed = await waitUntil { abortRegistered.value }
        XCTAssertTrue(armed)

        execTask.cancel()
        do {
            _ = try await execTask.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            let elapsed = started.duration(to: ContinuousClock.now)
            XCTAssertLessThan(elapsed, .seconds(2), "exec must cancel promptly via withTaskCancellationHandler")
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
        XCTAssertEqual(abortCount.value, 1, "Abort callback must run once on Task cancellation")
        XCTAssertEqual(capturedExecCancel.value?.isCancelled, true)

        // 2. Normal exec succeeds and clears `execCancel` on exit.
        execMode.withLock { $0 = "succeed" }
        let okResult = try await session.exec("echo hi")
        XCTAssertEqual(okResult.exitCode, 0)
        XCTAssertEqual(okResult.stdout, "ran:echo hi")
        let countBeforeLateCancel = abortCount.value
        capturedExecCancel.value?.cancel()
        XCTAssertEqual(abortCount.value, countBeforeLateCancel, "Cleared execCancel must not invoke abort after completion")

        // 3. `startForward` validates loopback host and port range before calling transport.
        do {
            _ = try await session.startForward(remoteHost: "192.168.1.5", remotePort: 8888)
            XCTFail("Expected nonLoopbackServer")
        } catch SSHTunnelError.nonLoopbackServer("192.168.1.5") {
            // Expected.
        }
        do {
            _ = try await session.startForward(remoteHost: "127.0.0.1", remotePort: 0)
            XCTFail("Expected forwardingFailed for invalid port")
        } catch SSHTunnelError.forwardingFailed {
            // Expected.
        }
        let localPort = try await session.startForward(remoteHost: "localhost", remotePort: 8888)
        XCTAssertEqual(localPort, 58222)
        XCTAssertEqual(seenForwardTarget.value?.0, "127.0.0.1")
        XCTAssertEqual(seenForwardTarget.value?.1, 8888)

        // 4. Parent connection close notifies `onDisconnect` with scrubbed reason and rejects subsequent execs.
        let disconnectReason = Locked<String??>(nil)
        session.onDisconnect = { reason in
            disconnectReason.withLock { $0 = reason }
        }
        fakeConn.simulateParentClose()
        let reason = try XCTUnwrap(
            disconnectReason.value ?? nil,
            "onDisconnect must receive the scrubbed SSHConnectionProblem reason"
        )
        XCTAssertFalse(reason.isEmpty)
        XCTAssertFalse(reason.contains("leak-xyz"))
        XCTAssertTrue(reason.contains("<redacted>"))
        do {
            _ = try await session.exec("echo after-close")
            XCTFail("Expected disconnected error")
        } catch SSHTunnelError.disconnected {
            // Expected.
        }
        session.close()
        XCTAssertEqual(fakeConn.closeCount, 1)
    }

    // MARK: - Remote Codable, Place, and MachineMounts wiring

    func testRemoteCodableBackwardsCompatibilityAndSSHTunnelRoundTrip() throws {
        // Legacy JSON with no `sshTunnel` key decodes cleanly with tunnel off.
        let legacyJSON = """
        [{"id":"D1A0E1C8-9B54-4A11-9DA3-2F3B8C1E0002","name":"box","serverURL":"","ssh":{"host":"box","user":"me","port":2222}}]
        """
        let decoded = try XCTUnwrap(JSONDecoder().decode([Remote].self, from: Data(legacyJSON.utf8)).first)
        XCTAssertNil(decoded.sshTunnel)
        XCTAssertFalse(decoded.usesSSHTunnel)
        XCTAssertFalse(decoded.hasServer)
        XCTAssertFalse(decoded.hasMachine)
        XCTAssertNil(Place(remote: decoded))

        // SSH-tunneled remote round-trips through RemoteStore cleanly.
        let suite = "SSHTunnelTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = RemoteStore(defaults: defaults, secrets: MemorySecrets())

        var tunneled = Remote(
            name: "cloud",
            ssh: .init(host: "cloud.example", user: "alice", port: 2222),
            sharesName: false,
            usesDevice: true,
            startFolder: "notebooks",
            sshTunnel: .init(autoStartServer: true)
        )
        XCTAssertTrue(tunneled.isValid)
        XCTAssertTrue(tunneled.usesSSHTunnel)
        XCTAssertTrue(tunneled.hasMachine)
        XCTAssertFalse(tunneled.hasServer)

        try store.save([tunneled], kernels: nil)
        let loaded = store.load()
        XCTAssertEqual(loaded.remotes, [tunneled])
        XCTAssertEqual(loaded.remotes.first?.sshTunnel?.autoStartServer, true)
        // Token is never stored in keychain for an SSH-tunneled remote.
        XCTAssertEqual(store.token(for: tunneled.id), "")

        // Validation rejects unsafe SSH host/user/tunnel combinations.
        XCTAssertFalse(Remote(sshTunnel: .init()).isValid)
        XCTAssertFalse(Remote(ssh: .init(host: "-oProxyCommand=evil"), sshTunnel: .init()).isValid)
        XCTAssertFalse(Remote(ssh: .init(host: "box;id"), sshTunnel: .init()).isValid)
        XCTAssertFalse(Remote(ssh: .init(host: "box", user: "-evil"), sshTunnel: .init()).isValid)
        XCTAssertFalse(Remote(ssh: .init(host: "box", user: "me;id"), sshTunnel: .init()).isValid)
        tunneled.startFolder = "../escape"
        XCTAssertFalse(tunneled.isValid)
    }

    func testPlaceCapabilitiesAndMachineMountsWiringForSSHTunnel() {
        let tunneled = Remote(
            name: "cloud",
            ssh: .init(host: "cloud.example", user: "me"),
            sharesName: false,
            usesDevice: true,
            startFolder: "work",
            sshTunnel: .init(autoStartServer: true)
        )
        let sshOnly = Remote(name: "shell", ssh: .init(host: "shell.example", user: "me"))
        let direct = Remote(name: "mini", serverURL: "http://mini:8888")
        let remotes = [tunneled, sshOnly, direct]

        // Place & switcher include tunneled + direct, exclude plain SSH-only.
        let tunneledPlace = Place(remote: tunneled)
        XCTAssertEqual(tunneledPlace, .machine(tunneled.id.uuidString))
        XCTAssertNil(Place(remote: sshOnly))
        let entries = Places.entries(remotes: remotes, thisDevice: "This Mac", mounting: true)
        XCTAssertEqual(entries.map(\.title), ["This Mac", "cloud", "mini"])

        // KernelLocations ("Run kernels on") keeps direct server URLs only.
        let locations = KernelLocations(remotes: remotes, selected: tunneled.id)
        XCTAssertEqual(locations.choices.map(\.id), [nil, direct.id])
        XCTAssertNil(locations.selected)

        // Machine settings & capabilities work identically for SSH-tunneled machines.
        XCTAssertFalse(Remote.sharesName(for: .machine(tunneled.id.uuidString), in: remotes))
        XCTAssertTrue(Remote.usesDevice(for: .machine(tunneled.id.uuidString), in: remotes))
        XCTAssertEqual(Remote.startFolder(for: .machine(tunneled.id.uuidString), in: remotes), "work")
        XCTAssertFalse(Place.machine(tunneled.id.uuidString).allows(.deviceLedger))
        XCTAssertFalse(Place.machine(tunneled.id.uuidString).allows(.appLinks))
        XCTAssertFalse(Place.machine(tunneled.id.uuidString).allows(.kernelLocation))
        XCTAssertTrue(
            Place.machine(tunneled.id.uuidString).allows(
                .deviceRemote, PlaceSettings(sharesName: false, usesDevice: true)
            )
        )
        XCTAssertEqual(
            Place.machine(tunneled.id.uuidString).terminalTarget(
                notebook: "a/nb.ipynb", fallbackFolder: "", remotes: remotes
            ),
            .server(tunneled.id, folder: "a")
        )

        // ThisMacServers never treats an SSH-tunneled remote as This Mac even if serverURL was loopback.
        let dualLoopback = Remote(
            name: "dual",
            serverURL: "http://127.0.0.1:8888",
            ssh: .init(host: "remote.example", user: "me"),
            sshTunnel: .init()
        )
        let localServer = ThisMacServer(
            pid: 123,
            url: URL(string: "http://127.0.0.1:8888/")!,
            token: "tok",
            root: URL(fileURLWithPath: "/tmp", isDirectory: true),
            version: "0.19.0"
        )
        let thisMac = ThisMacServers([localServer], remotes: [dualLoopback], token: { _ in "tok" })
        XCTAssertTrue(thisMac.isEmpty)
        XCTAssertNil(thisMac.failure(for: .machine(dualLoopback.id.uuidString)))

        // MachineMounts.wanted mounts tunneled machine only while its endpoint is active.
        let disconnectedWanted = MachineMounts.wanted(
            remotes: remotes,
            directToken: { _ in "direct-tok" },
            tunnelEndpoint: { _ in nil }
        )
        XCTAssertNil(disconnectedWanted[tunneled.id.uuidString])
        XCTAssertEqual(disconnectedWanted[direct.id.uuidString]?.url, "http://mini:8888")

        let ep1 = SSHTunnelEndpoint(
            localPort: 59001, remoteHost: "127.0.0.1", remotePort: 8888, basePath: "/", token: "ssh-tok-1", rootDir: nil
        )
        let connectedWanted = MachineMounts.wanted(
            remotes: remotes,
            directToken: { _ in "direct-tok" },
            tunnelEndpoint: { $0 == tunneled.id ? ep1 : nil }
        )
        XCTAssertEqual(connectedWanted[tunneled.id.uuidString]?.url, "http://127.0.0.1:59001")
        XCTAssertEqual(connectedWanted[tunneled.id.uuidString]?.token, "ssh-tok-1")

        let initialDiff = MachineMounts.changes(mounted: [:], wanted: connectedWanted)
        XCTAssertTrue(initialDiff.remounted.contains(tunneled.id.uuidString))

        // Dropping the tunnel removes the mount so open notebooks show "Reconnecting…".
        let mountedMap = [
            tunneled.id.uuidString: "http://127.0.0.1:59001|ssh-tok-1",
            direct.id.uuidString: "http://mini:8888|direct-tok",
        ]
        let dropDiff = MachineMounts.changes(mounted: mountedMap, wanted: disconnectedWanted)
        XCTAssertEqual(dropDiff.removed, [tunneled.id.uuidString])
        XCTAssertEqual(dropDiff.remounted, [])
    }

    // MARK: - macOS OpenSSH argument & loopback port binding tests

    #if os(macOS)
    func testMacSSHArgumentsBindLoopbackOnlyAndEnforceSafetyOptions() throws {
        let config = SSHTunnelConfig(
            remoteID: UUID(),
            host: "gpu.internal",
            user: "alice",
            port: 2222,
            autoStartServer: true
        )
        let sock = "/tmp/gny-test.sock"

        let master = try MacSSHTunnelConnector.masterArguments(config: config, controlPath: sock)
        XCTAssertTrue(master.contains("-M"))
        XCTAssertTrue(master.contains("-N"))
        XCTAssertTrue(master.contains("BatchMode=yes"))
        XCTAssertTrue(master.contains("ControlMaster=yes"))
        XCTAssertTrue(master.contains("ControlPersist=no"))
        XCTAssertTrue(master.contains("ClearAllForwardings=yes"))
        XCTAssertTrue(master.contains("GatewayPorts=no"))
        XCTAssertTrue(master.contains("ExitOnForwardFailure=yes"))
        XCTAssertTrue(master.contains("ServerAliveInterval=15"))
        XCTAssertEqual(Array(master.suffix(6)), ["-p", "2222", "-l", "alice", "--", "gpu.internal"])

        let execArgs = try MacSSHTunnelConnector.execArguments(
            config: config, controlPath: sock, command: SSHTunnelCommands.discoverCommand
        )
        XCTAssertTrue(execArgs.contains("ClearAllForwardings=yes"))
        XCTAssertTrue(execArgs.contains("GatewayPorts=no"))
        XCTAssertTrue(execArgs.contains("ConnectTimeout=15"))
        XCTAssertTrue(execArgs.contains("BatchMode=yes"))

        let fwd4 = try MacSSHTunnelConnector.forwardArguments(
            config: config, controlPath: sock, localPort: 54321, remoteHost: "localhost", remotePort: 8888
        )
        XCTAssertTrue(fwd4.contains("-F"))
        XCTAssertTrue(fwd4.contains("/dev/null"))
        XCTAssertTrue(fwd4.contains("GatewayPorts=no"))
        XCTAssertTrue(fwd4.contains("-O"))
        XCTAssertTrue(fwd4.contains("forward"))
        XCTAssertTrue(fwd4.contains("127.0.0.1:54321:127.0.0.1:8888"))
        XCTAssertFalse(fwd4.contains { $0.contains("0.0.0.0") })

        let ctrl = try MacSSHTunnelConnector.controlArguments(
            config: config, controlPath: sock, controlCommand: "check"
        )
        XCTAssertTrue(ctrl.contains("-F"))
        XCTAssertTrue(ctrl.contains("/dev/null"))
        XCTAssertTrue(ctrl.contains("GatewayPorts=no"))

        let fwd6 = try MacSSHTunnelConnector.forwardArguments(
            config: config, controlPath: sock, localPort: 54321, remoteHost: "::1", remotePort: 8888
        )
        XCTAssertTrue(fwd6.contains("127.0.0.1:54321:[::1]:8888"))

        // Rejects non-loopback remote targets and bad ports.
        XCTAssertThrowsError(
            try MacSSHTunnelConnector.forwardArguments(
                config: config, controlPath: sock, localPort: 54321, remoteHost: "192.168.1.5", remotePort: 8888
            )
        )
        XCTAssertThrowsError(
            try MacSSHTunnelConnector.forwardArguments(
                config: config, controlPath: sock, localPort: 0, remoteHost: "127.0.0.1", remotePort: 8888
            )
        )

        // Rejects unsafe host/user arguments.
        let badHost = SSHTunnelConfig(remoteID: UUID(), host: "-oProxyCommand=id", user: "alice")
        XCTAssertThrowsError(try MacSSHTunnelConnector.masterArguments(config: badHost, controlPath: sock))
        let badUser = SSHTunnelConfig(remoteID: UUID(), host: "box", user: "-oProxyCommand=id")
        XCTAssertThrowsError(try MacSSHTunnelConnector.masterArguments(config: badUser, controlPath: sock))
    }

    func testMacSSHConfigIsolationVerifiedWithSSHPrintConfig() async throws {
        let tempHome = FileManager.default.temporaryDirectory
            .appendingPathComponent("gny-ssh-cfg-\(UUID().uuidString)", isDirectory: true)
        let sshDir = tempHome.appendingPathComponent(".ssh", isDirectory: true)
        try FileManager.default.createDirectory(at: sshDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempHome) }

        let cfgURL = sshDir.appendingPathComponent("config")
        let hostileConfig = """
        Host *
          LocalForward 9999 127.0.0.1:8888
          RemoteForward 9998 127.0.0.1:8888
          DynamicForward 1080
          GatewayPorts yes
        """
        try hostileConfig.write(to: cfgURL, atomically: true, encoding: .utf8)

        let config = SSHTunnelConfig(remoteID: UUID(), host: "devbox.example", user: "alice")
        let sock = "/tmp/gny-test.sock"

        // 1. `forwardArguments` and `controlArguments` pass `-F /dev/null` and `-o GatewayPorts=no`.
        // OpenSSH honors the last `-F` flag on the command line (and ignores `$HOME` for `~/.ssh/config`),
        // so passing `["-G", "-F", cfgURL.path] + args` proves `-F /dev/null` overrides the hostile config.
        let fwdArgs = try MacSSHTunnelConnector.forwardArguments(
            config: config, controlPath: sock, localPort: 54321, remoteHost: "127.0.0.1", remotePort: 8888
        )
        let fwdCheck = try await MacSSHTunnelConnector.runSubprocess(
            executable: MacSSHTunnelConnector.sshExecutable,
            arguments: ["-G", "-F", cfgURL.path] + fwdArgs,
            timeout: .seconds(5)
        )
        XCTAssertEqual(fwdCheck.exitCode, 0, fwdCheck.stderr)
        let fwdLines = fwdCheck.stdout.split(separator: "\n").map(String.init)
        XCTAssertTrue(fwdLines.contains("gatewayports no"))
        XCTAssertEqual(
            fwdLines.filter { $0.hasPrefix("localforward ") },
            ["localforward [127.0.0.1]:54321 [127.0.0.1]:8888"]
        )
        XCTAssertTrue(fwdLines.filter { $0.hasPrefix("remoteforward ") }.isEmpty)
        XCTAssertTrue(fwdLines.filter { $0.hasPrefix("dynamicforward ") }.isEmpty)

        let ctrlArgs = try MacSSHTunnelConnector.controlArguments(
            config: config, controlPath: sock, controlCommand: "check"
        )
        let ctrlCheck = try await MacSSHTunnelConnector.runSubprocess(
            executable: MacSSHTunnelConnector.sshExecutable,
            arguments: ["-G", "-F", cfgURL.path] + ctrlArgs,
            timeout: .seconds(5)
        )
        XCTAssertEqual(ctrlCheck.exitCode, 0, ctrlCheck.stderr)
        let ctrlLines = ctrlCheck.stdout.split(separator: "\n").map(String.init)
        XCTAssertTrue(ctrlLines.contains("gatewayports no"))
        XCTAssertTrue(ctrlLines.filter { $0.hasPrefix("localforward ") }.isEmpty)
        XCTAssertTrue(ctrlLines.filter { $0.hasPrefix("remoteforward ") }.isEmpty)
        XCTAssertTrue(ctrlLines.filter { $0.hasPrefix("dynamicforward ") }.isEmpty)

        // 2. `masterArguments` and `execArguments` block hostile config forwardings via
        // `ClearAllForwardings=yes` and `GatewayPorts=no` even while reading the config file.
        let masterArgs = try MacSSHTunnelConnector.masterArguments(config: config, controlPath: sock)
        let masterCheck = try await MacSSHTunnelConnector.runSubprocess(
            executable: MacSSHTunnelConnector.sshExecutable,
            arguments: ["-G", "-F", cfgURL.path] + masterArgs,
            timeout: .seconds(5)
        )
        XCTAssertEqual(masterCheck.exitCode, 0, masterCheck.stderr)
        let masterLines = masterCheck.stdout.split(separator: "\n").map(String.init)
        XCTAssertTrue(masterLines.contains("clearallforwardings yes"))
        XCTAssertTrue(masterLines.contains("gatewayports no"))
        XCTAssertTrue(masterLines.filter { $0.hasPrefix("localforward ") }.isEmpty)
        XCTAssertTrue(masterLines.filter { $0.hasPrefix("remoteforward ") }.isEmpty)
        XCTAssertTrue(masterLines.filter { $0.hasPrefix("dynamicforward ") }.isEmpty)

        let execArgs = try MacSSHTunnelConnector.execArguments(
            config: config, controlPath: sock, command: SSHTunnelCommands.discoverCommand
        )
        let execCheck = try await MacSSHTunnelConnector.runSubprocess(
            executable: MacSSHTunnelConnector.sshExecutable,
            arguments: ["-G", "-F", cfgURL.path] + execArgs,
            timeout: .seconds(5)
        )
        XCTAssertEqual(execCheck.exitCode, 0, execCheck.stderr)
        let execLines = execCheck.stdout.split(separator: "\n").map(String.init)
        XCTAssertTrue(execLines.contains("clearallforwardings yes"))
        XCTAssertTrue(execLines.contains("gatewayports no"))
        XCTAssertTrue(execLines.contains("connecttimeout 15"))
        XCTAssertTrue(execLines.filter { $0.hasPrefix("localforward ") }.isEmpty)
        XCTAssertTrue(execLines.filter { $0.hasPrefix("remoteforward ") }.isEmpty)
        XCTAssertTrue(execLines.filter { $0.hasPrefix("dynamicforward ") }.isEmpty)
    }

    func testRemoteShellCommandsExecuteCleanlyInShAndTcsh() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("gny-sh-test-\(UUID().uuidString)", isDirectory: true)
        let binDir = tempRoot.appendingPathComponent("bin", isDirectory: true)
        let homeDir = tempRoot.appendingPathComponent("home", isDirectory: true)
        let runtimeDir = tempRoot.appendingPathComponent("runtime dir", isDirectory: true)
        let folderName = "my dir/o'reilly"
        let startDir = homeDir.appendingPathComponent(folderName, isDirectory: true)
        let argvLog = tempRoot.appendingPathComponent("serve-argv.txt")
        try FileManager.default.createDirectory(at: binDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: startDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: runtimeDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        // Write a live jpserver-<currentPID>.json, a stale PID, and a non-numeric file.
        let livePID = Int(ProcessInfo.processInfo.processIdentifier)
        let liveJSON = Self.jpserverJSON(
            url: "http://127.0.0.1:43210/",
            port: 43210,
            token: "real-shell-tok",
            rootDir: startDir.path,
            pid: livePID
        )
        try liveJSON.write(
            to: runtimeDir.appendingPathComponent("jpserver-\(livePID).json"),
            atomically: true,
            encoding: .utf8
        )
        try Self.jpserverJSON(url: "http://127.0.0.1:49999/", port: 49999, token: "stale-tok", pid: 99999999).write(
            to: runtimeDir.appendingPathComponent("jpserver-99999999.json"),
            atomically: true,
            encoding: .utf8
        )
        try Self.jpserverJSON(url: "http://127.0.0.1:49998/", port: 49998, token: "bad-tok", pid: 1).write(
            to: runtimeDir.appendingPathComponent("jpserver-bad.json"),
            atomically: true,
            encoding: .utf8
        )

        // Create a stub `ganymede` script supporting `info --json`, `info`, and `serve`.
        let stubScript = """
        #!/bin/sh
        if [ "$1" = "info" ] && [ "$2" = "--json" ]; then
          printf '{"version":"0.19.0","runtime_dir":"%s"}\\n' "\(runtimeDir.path)"
          exit 0
        fi
        if [ "$1" = "info" ]; then
          printf 'ganymede 0.19.0\\nruntime dir       %s\\n' "\(runtimeDir.path)"
          exit 0
        fi
        if [ "$1" = "serve" ]; then
          printf '%s\\n' "$@" > "\(argvLog.path)"
          exit 0
        fi
        exit 1
        """
        let stubURL = binDir.appendingPathComponent("ganymede")
        try stubScript.write(to: stubURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubURL.path)

        let env: [String: String] = [
            "HOME": homeDir.path,
            "PATH": "\(binDir.path):/usr/bin:/bin",
        ]

        // 1. Validate `/bin/sh -n` and real execution in both `/bin/sh` and `/bin/tcsh`.
        let discoverSyntax = try await MacSSHTunnelConnector.runSubprocess(
            executable: "/bin/sh",
            arguments: ["-n", "-c", SSHTunnelCommands.discoverCommand],
            timeout: .seconds(5),
            environment: env
        )
        XCTAssertEqual(discoverSyntax.exitCode, 0, discoverSyntax.stderr)

        for shell in ["/bin/sh", "/bin/tcsh"] {
            let result = try await MacSSHTunnelConnector.runSubprocess(
                executable: shell,
                arguments: ["-c", SSHTunnelCommands.discoverCommand],
                timeout: .seconds(5),
                environment: env
            )
            XCTAssertEqual(result.exitCode, 0, "\(shell) failed: \(result.stderr)")
            let discovered = try XCTUnwrap(try SSHTunnelDiscovery.parseDiscoveryOutput(result.stdout))
            XCTAssertEqual(discovered.remoteHost, "127.0.0.1")
            XCTAssertEqual(discovered.remotePort, 43210)
            XCTAssertEqual(discovered.token, "real-shell-tok")
            XCTAssertEqual(discovered.rootDir, startDir.path)
            XCTAssertEqual(discovered.remoteHome, homeDir.path)
            XCTAssertEqual(discovered.pid, livePID)
        }

        // 2. Validate `startServerCommand` (with spaces + single quote in startFolder)
        // in both `/bin/sh` and `/bin/tcsh`.
        let startWithFolder = try SSHTunnelCommands.startServerCommand(startFolder: folderName)
        let startSyntax = try await MacSSHTunnelConnector.runSubprocess(
            executable: "/bin/sh",
            arguments: ["-n", "-c", startWithFolder],
            timeout: .seconds(5),
            environment: env
        )
        XCTAssertEqual(startSyntax.exitCode, 0, startSyntax.stderr)

        for shell in ["/bin/sh", "/bin/tcsh"] {
            try? FileManager.default.removeItem(at: argvLog)
            let result = try await MacSSHTunnelConnector.runSubprocess(
                executable: shell,
                arguments: ["-c", startWithFolder],
                timeout: .seconds(5),
                environment: env
            )
            XCTAssertEqual(result.exitCode, 0, "\(shell) failed: \(result.stderr)")
            let logged = await waitUntil(timeout: .seconds(2)) {
                (try? String(contentsOf: argvLog, encoding: .utf8).isEmpty) == false
            }
            XCTAssertTrue(logged, "\(shell) did not launch stub ganymede serve")
            let recordedArgs = try String(contentsOf: argvLog, encoding: .utf8)
                .split(separator: "\n")
                .map(String.init)
            XCTAssertEqual(
                recordedArgs,
                ["serve", "--ip", "127.0.0.1", "--port", "0", "--root-dir", startDir.path]
            )
        }

        // 3. `startServerCommand(startFolder: nil)` runs without `--root-dir`.
        let startDefault = try SSHTunnelCommands.startServerCommand(startFolder: nil)
        try? FileManager.default.removeItem(at: argvLog)
        let defaultResult = try await MacSSHTunnelConnector.runSubprocess(
            executable: "/bin/sh",
            arguments: ["-c", startDefault],
            timeout: .seconds(5),
            environment: env
        )
        XCTAssertEqual(defaultResult.exitCode, 0, defaultResult.stderr)
        let defaultLogged = await waitUntil(timeout: .seconds(2)) {
            (try? String(contentsOf: argvLog, encoding: .utf8).isEmpty) == false
        }
        XCTAssertTrue(defaultLogged)
        let defaultArgs = try String(contentsOf: argvLog, encoding: .utf8)
            .split(separator: "\n")
            .map(String.init)
        XCTAssertEqual(defaultArgs, ["serve", "--ip", "127.0.0.1", "--port", "0"])

        // 4. Empty `$PATH` must NOT introduce a leading `:` (`.` in PATH) while still
        // finding `$HOME/.local/bin/ganymede`, and non-empty `$PATH` keeps explicit PATH first.
        let localBinDir = homeDir.appendingPathComponent(".local/bin", isDirectory: true)
        let pathLog = tempRoot.appendingPathComponent("seen-path.txt")
        try FileManager.default.createDirectory(at: localBinDir, withIntermediateDirectories: true)
        let pathRecordingStub = """
        #!/bin/sh
        printf '%s' "$PATH" > "\(pathLog.path)"
        if [ "$1" = "info" ] && [ "$2" = "--json" ]; then
          printf '{"version":"0.19.0","runtime_dir":"%s"}\\n' "\(runtimeDir.path)"
          exit 0
        fi
        if [ "$1" = "info" ]; then
          printf 'ganymede 0.19.0\\nruntime dir       %s\\n' "\(runtimeDir.path)"
          exit 0
        fi
        exit 0
        """
        let localStubURL = localBinDir.appendingPathComponent("ganymede")
        try pathRecordingStub.write(to: localStubURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: localStubURL.path)

        XCTAssertTrue(SSHTunnelCommands.discoverCommand.hasPrefix("sh -c '"))
        XCTAssertTrue(SSHTunnelCommands.discoverCommand.hasSuffix("'"))
        let discoverBody = String(SSHTunnelCommands.discoverCommand.dropFirst("sh -c '".count).dropLast())
        let emptyPathResult = try await MacSSHTunnelConnector.runSubprocess(
            executable: "/bin/sh",
            arguments: ["-c", discoverBody],
            timeout: .seconds(5),
            environment: ["HOME": homeDir.path, "PATH": ""]
        )
        XCTAssertEqual(emptyPathResult.exitCode, 0, emptyPathResult.stderr)
        let seenEmptyPath = try String(contentsOf: pathLog, encoding: .utf8)
        XCTAssertFalse(seenEmptyPath.hasPrefix(":"), "Empty PATH must not produce leading ':'")
        XCTAssertTrue(seenEmptyPath.hasPrefix("\(localBinDir.path):"))

        // With explicit `$PATH` set, `binDir` comes before `$HOME/.local/bin`.
        let customBinStub = """
        #!/bin/sh
        printf '%s' "$PATH" > "\(pathLog.path)"
        if [ "$1" = "info" ] && [ "$2" = "--json" ]; then
          printf '{"version":"0.19.0","runtime_dir":"%s"}\\n' "\(runtimeDir.path)"
          exit 0
        fi
        exit 0
        """
        try customBinStub.write(to: stubURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stubURL.path)
        let nonEmptyPathResult = try await MacSSHTunnelConnector.runSubprocess(
            executable: "/bin/sh",
            arguments: ["-c", SSHTunnelCommands.discoverCommand],
            timeout: .seconds(5),
            environment: ["HOME": homeDir.path, "PATH": "\(binDir.path):/usr/bin:/bin"]
        )
        XCTAssertEqual(nonEmptyPathResult.exitCode, 0, nonEmptyPathResult.stderr)
        let seenNonEmptyPath = try String(contentsOf: pathLog, encoding: .utf8)
        XCTAssertTrue(seenNonEmptyPath.hasPrefix("\(binDir.path):/usr/bin:/bin:\(localBinDir.path):"))
    }

    func testMacRunSubprocessCancelsPromptly() async {
        let started = ContinuousClock.now
        let task = Task {
            try await MacSSHTunnelConnector.runSubprocess(
                executable: "/bin/sleep",
                arguments: ["30"],
                timeout: .seconds(30)
            )
        }
        try? await Task.sleep(for: .milliseconds(50))
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            let elapsed = started.duration(to: ContinuousClock.now)
            XCTAssertLessThan(elapsed, .seconds(2), "Subprocess should terminate promptly on Task cancellation")
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }
    }

    func testMacRunSubprocessTimesOutAndTerminatesHangingProcess() async {
        let started = ContinuousClock.now
        do {
            _ = try await MacSSHTunnelConnector.runSubprocess(
                executable: "/bin/sleep",
                arguments: ["30"],
                timeout: .milliseconds(150)
            )
            XCTFail("Expected timeout error")
        } catch let error as SSHTunnelError {
            let elapsed = started.duration(to: ContinuousClock.now)
            XCTAssertEqual(error, .connectionFailed("SSH command timed out."))
            XCTAssertLessThan(elapsed, .seconds(2), "Subprocess should terminate promptly on timeout")
        } catch {
            XCTFail("Expected SSHTunnelError.connectionFailed, got \(error)")
        }
    }

    func testMacRunSubprocessTimesOutPromptlyWhenGrandchildHoldsPipeOpen() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gny-pipe-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let pidTmpFile = tempDir.appendingPathComponent("grandchild.pid.tmp")
        let pidFile = tempDir.appendingPathComponent("grandchild.pid")
        defer {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8),
               let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
               pid > 0 {
                Darwin.kill(pid, SIGKILL)
            }
            try? FileManager.default.removeItem(at: tempDir)
        }

        // Spawn a background grandchild that ignores SIGTERM (preserved across
        // `exec`) so `Foundation.Process.terminate()` on the child process group
        // kills the parent while leaving the grandchild alive holding both stdout
        // and stderr pipes open. Write partial stdout & stderr (far below 64 KiB)
        // so blocking `FileHandle.read(upToCount: 65_536)` would hold PipeCollector.lock
        // until the grandchild exits (~6s), whereas non-blocking POSIX read(2)
        // lets abortAndClose() complete immediately.
        let script = #"""
        /bin/sh -c 'trap "" TERM; printf "%d\n" "$$" > "$GNY_PID_TMP" && mv "$GNY_PID_TMP" "$GNY_PID_FILE"; exec /bin/sleep 6' &
        while [ ! -s "$GNY_PID_FILE" ]; do /bin/sleep 0.01; done
        printf 'partial-stdout\n'
        printf 'partial-stderr\n' >&2
        exec /bin/sleep 6
        """#
        let started = ContinuousClock.now
        do {
            _ = try await MacSSHTunnelConnector.runSubprocess(
                executable: "/bin/sh",
                arguments: ["-c", script],
                timeout: .milliseconds(500),
                environment: [
                    "GNY_PID_TMP": pidTmpFile.path,
                    "GNY_PID_FILE": pidFile.path,
                ]
            )
            XCTFail("Expected timeout error")
        } catch let error as SSHTunnelError {
            let elapsed = started.duration(to: ContinuousClock.now)
            XCTAssertEqual(error, .connectionFailed("SSH command timed out."))
            XCTAssertLessThan(
                elapsed,
                .seconds(2.5),
                "Timed-out subprocess with surviving grandchild holding pipe open must not wedge PipeCollector"
            )
        } catch {
            XCTFail("Expected SSHTunnelError.connectionFailed, got \(error)")
        }

        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let grandchildPID = try XCTUnwrap(Int32(pidText))
        XCTAssertGreaterThan(grandchildPID, 0)
        XCTAssertEqual(
            Darwin.kill(grandchildPID, 0),
            0,
            "Grandchild must have survived Process.terminate() so both pipes stayed open"
        )
    }

    func testMacRunSubprocessDrainAndCloseReturnsPromptlyWhenGrandchildHoldsPipeOpen() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gny-pipe-drain-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let pidTmpFile = tempDir.appendingPathComponent("grandchild.pid.tmp")
        let pidFile = tempDir.appendingPathComponent("grandchild.pid")
        defer {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8),
               let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)),
               pid > 0 {
                Darwin.kill(pid, SIGKILL)
            }
            try? FileManager.default.removeItem(at: tempDir)
        }

        // Parent writes partial stdout & stderr and exits 0 while a background
        // grandchild keeps both pipes open for 6s. Requires O_NONBLOCK on
        // PipeCollector so `drainAndClose()` returns immediately on EAGAIN
        // instead of blocking for 6s waiting for EOF.
        let script = #"""
        /bin/sh -c 'printf "%d\n" "$$" > "$GNY_PID_TMP" && mv "$GNY_PID_TMP" "$GNY_PID_FILE"; exec /bin/sleep 6' &
        while [ ! -s "$GNY_PID_FILE" ]; do /bin/sleep 0.01; done
        printf 'parent-stdout\n'
        printf 'parent-stderr\n' >&2
        exit 0
        """#
        let started = ContinuousClock.now
        let result = try await MacSSHTunnelConnector.runSubprocess(
            executable: "/bin/sh",
            arguments: ["-c", script],
            timeout: .seconds(5),
            environment: [
                "GNY_PID_TMP": pidTmpFile.path,
                "GNY_PID_FILE": pidFile.path,
            ]
        )
        let elapsed = started.duration(to: ContinuousClock.now)
        XCTAssertEqual(result.exitCode, 0)
        XCTAssertEqual(result.stdout, "parent-stdout\n")
        XCTAssertEqual(result.stderr, "parent-stderr\n")
        XCTAssertLessThan(
            elapsed,
            .seconds(2.5),
            "Normal-exit subprocess with surviving grandchild holding pipe open must not block drainAndClose()"
        )

        let pidText = try String(contentsOf: pidFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let grandchildPID = try XCTUnwrap(Int32(pidText))
        XCTAssertGreaterThan(grandchildPID, 0)
        XCTAssertEqual(
            Darwin.kill(grandchildPID, 0),
            0,
            "Grandchild must still be alive holding stdout/stderr pipes open when drainAndClose() returns"
        )
    }

    func testMacAllocateLoopbackPortAndControlSocketPath() throws {
        let port = try MacSSHTunnelConnector.allocateLoopbackPort()
        XCTAssertTrue((1...65535).contains(port))

        let sockPath = try MacSSHTunnelConnector.makeControlSocketPath(remoteID: UUID())
        XCTAssertLessThanOrEqual(sockPath.utf8.count, 100)
        let dir = URL(fileURLWithPath: sockPath).deletingLastPathComponent().path
        let attrs = try FileManager.default.attributesOfItem(atPath: dir)
        let perms = attrs[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o700)
    }
    #endif
}

#if os(macOS)
@MainActor
@Observable
private final class AuxiliaryPhaseDriver {
    var phase: ScenePhase
    init(_ phase: ScenePhase) { self.phase = phase }
}

private struct HostedAuxiliaryProbe: View {
    let driver: AuxiliaryPhaseDriver
    let onBecomeActive: @MainActor () -> Void
    let onEnterBackground: @MainActor () -> Void

    var body: some View {
        Color.clear
            .frame(width: 20, height: 20)
            .auxiliarySceneTunnelLifecycle(
                onBecomeActive: onBecomeActive,
                onEnterBackground: onEnterBackground
            )
            .environment(\.scenePhase, driver.phase)
    }
}

private struct HostedEditorSaveProbe: View {
    let driver: AuxiliaryPhaseDriver
    let document: EditorDocument
    let runBackgroundSave: (@escaping @MainActor () async -> Void) -> Void

    var body: some View {
        Color.clear
            .frame(width: 20, height: 20)
            .editorBackgroundSave(
                document: document,
                runBackgroundSave: runBackgroundSave
            )
            .environment(\.scenePhase, driver.phase)
    }
}
#endif
