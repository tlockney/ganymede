#if os(macOS)
import Foundation
import XCTest

/// #1205's provider socket lines (#399, #941) against a real `ganymede serve`
/// with `[kernel_providers] enabled = true`: `KernelProviderManager` registers
/// `cdp-browser` with no `argv` or `env`, stopping it (what ⌘Q does) takes
/// the kernelspec away promptly, and a name reserved for another program is
/// refused. `KernelProviderClientTests` covers the frames against a fake
/// socket; this is the server's side of them.
@MainActor
final class KernelProviderSocketIntegrationTests: XCTestCase {
    private var root: URL!
    private var server: Process?

    override func setUpWithError() throws {
        // A short folder: the socket's path must fit a Unix socket address
        // (104 bytes on macOS), and the temporary folder's may not.
        root = URL(fileURLWithPath: "/tmp", isDirectory: true)
            .appendingPathComponent("gkp-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        if let server, server.isRunning {
            server.terminate()
            server.waitUntilExit()
        }
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    /// An executable `ganymede` CLI: the bundled app's, or `ganymede` on `PATH`.
    private func ganymedeBinary() throws -> URL {
        var candidates: [URL] = []
        if let bundled = CommandLineTool.bundledTool() { candidates.append(bundled) }
        let products = Bundle(for: Self.self).bundleURL.deletingLastPathComponent()
        candidates.append(products.appendingPathComponent("Ganymede.app/Contents/Helpers/ganymede"))
        if let onPath = AppMCP.ganymedeCommand() { candidates.append(URL(fileURLWithPath: onPath)) }
        guard let binary = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0.path) }) else {
            throw XCTSkip("No ganymede CLI in the built app or on PATH")
        }
        return binary
    }

    /// Starts `ganymede serve` with `config` as its `ganymede.toml` and waits
    /// for its server info file.
    private func startServer(config: String) throws -> ThisMacServer {
        let fm = FileManager.default
        let runtime = root.appendingPathComponent("rt", isDirectory: true)
        let notebooks = root.appendingPathComponent("nb", isDirectory: true)
        let data = root.appendingPathComponent("data", isDirectory: true)
        for dir in [runtime, notebooks, data] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let configFile = root.appendingPathComponent("ganymede.toml")
        try config.write(to: configFile, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = try ganymedeBinary()
        process.arguments = [
            "serve", "--config", configFile.path, "--ip", "127.0.0.1", "--port", "0",
            "--root-dir", notebooks.path, "--token", "provider-token",
            "--notary-dir", data.appendingPathComponent("notary").path, "--quiet",
        ]
        var env = ProcessInfo.processInfo.environment
        env["JUPYTER_RUNTIME_DIR"] = runtime.path
        env["JUPYTER_DATA_DIR"] = data.path
        env["GANYMEDE_DATA_DIR"] = data.path
        env["XDG_CONFIG_HOME"] = root.appendingPathComponent("xdg").path
        process.environment = env
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        server = process

        let info = runtime.appendingPathComponent("jpserver-\(process.processIdentifier).json")
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline {
            if let found = ThisMacVerifier.read(info) { return found }
            if !process.isRunning { break }
            Thread.sleep(forTimeInterval: 0.05)
        }
        // A CLI that is there but can't serve is a failure, not a skip.
        throw ServerDidNotStart(status: process.isRunning ? nil : process.terminationStatus)
    }

    /// The server's kernelspecs, by name.
    private func kernelspecs(_ server: ThisMacServer) -> [String: [String: Any]] {
        var request = URLRequest(url: server.url.appendingPathComponent("api/kernelspecs"))
        request.setValue("token \(server.token)", forHTTPHeaderField: "Authorization")
        let done = DispatchSemaphore(value: 0)
        var specs: [String: [String: Any]] = [:]
        URLSession.shared.dataTask(with: request) { data, _, _ in
            if let data,
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let found = json["kernelspecs"] as? [String: [String: Any]] {
                specs = found
            }
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + 10)
        return specs
    }

    /// Runs the main run loop until `condition` holds or `timeout` passes:
    /// the manager's state changes arrive on the main queue.
    private func spin(until timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        }
        return condition()
    }

    private let specName = AppKernels.inAppKernelName

    /// #1205 (#399): with `[kernel_providers] enabled = true`, the app's
    /// provider registers `cdp-browser`, which the server lists with no
    /// `argv` or `env`. Stopping the provider, as ⌘Q does, returns
    /// promptly and takes the kernelspec away.
    func testCdpBrowserRegistersAndUnregistersOnStop() throws {
        let server = try startServer(config: "[kernel_providers]\nenabled = true\n")
        let socket = try XCTUnwrap(server.kernelProvidersSocket, "The server info file names the provider socket")
        XCTAssertTrue(FileManager.default.fileExists(atPath: socket), "The socket is there")
        XCTAssertNil(kernelspecs(server)[specName], "No \(specName) before the provider connects")

        let manager = KernelProviderManager(
            providerSpecs: [AppKernels.providerSpec],
            onKernelEvent: { _, _, _ in },
            onDetach: { _ in },
            makeClient: { server, socketPath, spec, onEvent, onStateChange in
                try KernelProviderClient(
                    socketPath: socketPath, token: server.token, spec: spec,
                    onEvent: onEvent, onStateChange: onStateChange)
            })
        manager.sync(servers: [server])
        let key = KernelProviderManager.ConnectionKey(pid: server.pid, socketPath: socket, specName: specName)
        XCTAssertTrue(spin(until: 15) { manager.state(for: key) == .registered(name: self.specName) },
                      "The provider registers, state \(String(describing: manager.state(for: key)))")

        var listed: [String: Any]?
        XCTAssertTrue(spin(until: 10) { listed = self.kernelspecs(server)[self.specName]; return listed != nil },
                      "The server lists \(specName)")
        let spec = try XCTUnwrap(listed?["spec"] as? [String: Any], "\(specName) has a spec")
        XCTAssertEqual(spec["display_name"] as? String, "TypeScript (cdp-kernel, in app)")
        XCTAssertTrue((spec["argv"] as? [Any])?.isEmpty ?? true, "No argv: \(String(describing: spec["argv"]))")
        XCTAssertTrue((spec["env"] as? [String: Any])?.isEmpty ?? true, "No env: \(String(describing: spec["env"]))")

        let started = Date()
        manager.disconnectAll(synchronous: true)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5, "Stopping the provider doesn't hang")
        XCTAssertTrue(manager.activeKeys.isEmpty, "No connection is left")
        XCTAssertTrue(spin(until: 10) { self.kernelspecs(server)[self.specName] == nil },
                      "\(specName) is gone from the server's kernelspecs")
    }

    /// #1205 (#399): with `cdp-browser` reserved for a program this one
    /// isn't (`[kernel_providers] reserve`), the server refuses its
    /// registration and doesn't list it.
    func testAReservedNameIsRefusedToAnotherProgram() throws {
        let requirement = #"identifier \"com.example.not-this-program\" and anchor apple generic and certificate leaf[subject.OU] = \"ABCDE12345\""#
        let server = try startServer(config: """
            [kernel_providers]
            enabled = true
            reserve = { "\(specName)" = "\(requirement)" }

            """)
        let socket = try XCTUnwrap(server.kernelProvidersSocket, "The server info file names the provider socket")

        let states = StateLog()
        let client = try KernelProviderClient(
            socketPath: socket, token: server.token, spec: AppKernels.providerSpec,
            onEvent: { _, _ in },
            onStateChange: { state in states.append(state) })
        defer { client.disconnectSync(sendUnregister: false) }
        client.start()
        func seen() -> [KernelProviderClient.State] { states.all }
        XCTAssertTrue(spin(until: 15) { seen().contains { if case .failed = $0 { return true }; return false } },
                      "The registration fails: \(seen())")
        XCTAssertFalse(seen().contains(.registered(name: specName)), "It never registers: \(seen())")
        let failure = seen().compactMap { state -> String? in if case .failed(let why) = state { return why }; return nil }.first ?? ""
        XCTAssertTrue(failure.contains("reserved"), "The server says the name is reserved: \(failure)")
        XCTAssertNil(kernelspecs(server)[specName], "The server doesn't list \(specName)")
    }
}

/// `ganymede serve` exited, or wrote no server info file in time.
private struct ServerDidNotStart: Error, CustomStringConvertible {
    let status: Int32?
    var description: String {
        "ganymede serve wrote no server info file (" + (status.map { "exit status \($0)" } ?? "still running") + ")"
    }
}

/// The client's state changes, which arrive off the test's thread.
private final class StateLog: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [KernelProviderClient.State] = []
    func append(_ state: KernelProviderClient.State) { lock.withLock { states.append(state) } }
    var all: [KernelProviderClient.State] { lock.withLock { states } }
}
#endif
