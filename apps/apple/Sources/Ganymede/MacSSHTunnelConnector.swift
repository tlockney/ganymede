#if os(macOS)
import Darwin
import Foundation

/// Opens SSH tunnel sessions on macOS using `/usr/bin/ssh` in ControlMaster
/// mode (#707): one SSH connection runs discovery (`ganymede info`), optional
/// auto-start (`ganymede serve`), and the local `127.0.0.1` port forward (`-O
/// forward -L`), respecting `~/.ssh/config`, the SSH agent, `ProxyJump`, and
/// `known_hosts`.
struct MacSSHTunnelConnector: SSHTunnelConnector {
    static let sshExecutable = "/usr/bin/ssh"

    let executable: String

    init(executable: String = MacSSHTunnelConnector.sshExecutable) {
        self.executable = executable
    }

    func openSession(config: SSHTunnelConfig) async throws -> any SSHTunnelSession {
        guard config.isValid else {
            throw SSHTunnelError.invalidConfig("Invalid SSH host, user, port, or start folder.")
        }
        guard FileManager.default.isExecutableFile(atPath: executable) else {
            throw SSHTunnelError.connectionFailed("\(executable) is not available.")
        }
        let controlPath = try Self.makeControlSocketPath(remoteID: config.remoteID)
        let session = MacSSHTunnelSession(
            executable: executable,
            config: config,
            controlPath: controlPath
        )
        do {
            try await session.startMaster()
            return session
        } catch {
            session.close()
            throw error
        }
    }

    // MARK: - Argument builders (pure, tested directly)

    /// Arguments for the persistent ControlMaster process (`ssh -M -N`).
    /// Explicitly disables `ControlPersist`, sets `BatchMode=yes` so ssh never
    /// hangs waiting for interactive prompts, clears config-file forwardings
    /// during startup, and configures keepalives so dead links exit promptly.
    static func masterArguments(config: SSHTunnelConfig, controlPath: String) throws -> [String] {
        guard config.isValid else {
            throw SSHTunnelError.invalidConfig("Invalid SSH host, user, or port.")
        }
        guard !controlPath.isEmpty, !controlPath.contains("\0") else {
            throw SSHTunnelError.invalidConfig("Invalid control socket path.")
        }
        var args = [
            "-M", "-N", "-T",
            "-o", "ControlMaster=yes",
            "-o", "ControlPath=\(controlPath)",
            "-o", "ControlPersist=no",
            "-o", "BatchMode=yes",
            "-o", "ClearAllForwardings=yes",
            "-o", "GatewayPorts=no",
            "-o", "RequestTTY=no",
            "-o", "RemoteCommand=none",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ConnectTimeout=15",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
        ]
        args += targetArguments(config)
        return args
    }

    /// Arguments to execute a fixed command over the existing ControlMaster.
    /// Explicitly disables config-file forwardings and sets `ConnectTimeout`
    /// in case the master socket vanishes right before `ssh` opens it.
    static func execArguments(
        config: SSHTunnelConfig, controlPath: String, command: String
    ) throws -> [String] {
        guard config.isValid else {
            throw SSHTunnelError.invalidConfig("Invalid SSH host, user, or port.")
        }
        var args = [
            "-T",
            "-S", controlPath,
            "-o", "ControlMaster=no",
            "-o", "ControlPersist=no",
            "-o", "BatchMode=yes",
            "-o", "ClearAllForwardings=yes",
            "-o", "GatewayPorts=no",
            "-o", "ConnectTimeout=15",
            "-o", "RequestTTY=no",
            "-o", "RemoteCommand=none",
        ]
        args += targetArguments(config)
        args.append(command)
        return args
    }

    /// Arguments to add a local `127.0.0.1` port forward on the existing
    /// ControlMaster (`-O forward -L 127.0.0.1:<local>:<remote>:<port>`).
    /// Passes `-F /dev/null` and `-o GatewayPorts=no` so `~/.ssh/config`
    /// `LocalForward`/`RemoteForward`/`DynamicForward`/`GatewayPorts` can never
    /// be merged into the mux request, and always binds strictly to `127.0.0.1`.
    static func forwardArguments(
        config: SSHTunnelConfig,
        controlPath: String,
        localPort: Int,
        remoteHost: String,
        remotePort: Int
    ) throws -> [String] {
        guard config.isValid else {
            throw SSHTunnelError.invalidConfig("Invalid SSH host, user, or port.")
        }
        guard (1...65535).contains(localPort) else {
            throw SSHTunnelError.forwardingFailed("Invalid local port \(localPort).")
        }
        guard (1...65535).contains(remotePort) else {
            throw SSHTunnelError.forwardingFailed("Invalid remote port \(remotePort).")
        }
        guard let normalizedRemote = SSHTunnelDiscovery.normalizeLoopbackHost(remoteHost) else {
            throw SSHTunnelError.nonLoopbackServer(remoteHost)
        }
        let remoteSpec = normalizedRemote == "::1" ? "[::1]:\(remotePort)" : "127.0.0.1:\(remotePort)"
        let forwardSpec = "127.0.0.1:\(localPort):\(remoteSpec)"
        var args = [
            "-F", "/dev/null",
            "-S", controlPath,
            "-O", "forward",
            "-o", "ControlMaster=no",
            "-o", "ControlPersist=no",
            "-o", "BatchMode=yes",
            "-o", "ClearAllForwardings=no",
            "-o", "GatewayPorts=no",
            "-o", "ExitOnForwardFailure=yes",
            "-L", forwardSpec,
        ]
        args += targetArguments(config)
        return args
    }

    /// Arguments for `-O check` or `-O exit` on the ControlMaster.
    /// Uses `-F /dev/null` since `-O` talks directly to the literal `controlPath`.
    static func controlArguments(
        config: SSHTunnelConfig, controlPath: String, controlCommand: String
    ) throws -> [String] {
        guard config.isValid else {
            throw SSHTunnelError.invalidConfig("Invalid SSH host, user, or port.")
        }
        var args = [
            "-F", "/dev/null",
            "-S", controlPath,
            "-O", controlCommand,
            "-o", "ControlMaster=no",
            "-o", "ControlPersist=no",
            "-o", "BatchMode=yes",
            "-o", "GatewayPorts=no",
        ]
        args += targetArguments(config)
        return args
    }

    private static func targetArguments(_ config: SSHTunnelConfig) -> [String] {
        var args: [String] = []
        if let port = config.port { args += ["-p", String(port)] }
        if !config.user.isEmpty { args += ["-l", config.user] }
        args += ["--", config.host]
        return args
    }

    /// Picks an unused ephemeral port strictly on `127.0.0.1` (`INADDR_LOOPBACK`).
    static func allocateLoopbackPort() throws -> Int {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw SSHTunnelError.forwardingFailed("Could not create local loopback socket.")
        }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw SSHTunnelError.forwardingFailed("Could not bind a local 127.0.0.1 port.")
        }

        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &length)
            }
        }
        guard nameResult == 0 else {
            throw SSHTunnelError.forwardingFailed("Could not read allocated local loopback port.")
        }
        let port = Int(UInt16(bigEndian: bound.sin_port))
        guard (1...65535).contains(port) else {
            throw SSHTunnelError.forwardingFailed("Allocated local port was out of range.")
        }
        return port
    }

    /// Creates an owner-only (`0700`) directory and returns a unique Unix
    /// socket path guaranteed to fit within macOS's 104-byte `sun_path` limit.
    static func makeControlSocketPath(remoteID: UUID) throws -> String {
        let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
        let filename = "g-\(suffix).sock"
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("gny-ssh", isDirectory: true)
        let candidateDir: URL
        if tempDir.path.utf8.count + 1 + filename.utf8.count <= 96 {
            candidateDir = tempDir
        } else {
            candidateDir = URL(fileURLWithPath: "/tmp/gny-ssh-\(getuid())", isDirectory: true)
        }
        try ensurePrivateDirectory(candidateDir)
        let fullPath = candidateDir.appendingPathComponent(filename).path
        guard fullPath.utf8.count <= 100 else {
            throw SSHTunnelError.connectionFailed("SSH control socket path exceeds Unix socket limit.")
        }
        return fullPath
    }

    private static func ensurePrivateDirectory(_ dir: URL) throws {
        var st = stat()
        if lstat(dir.path, &st) == 0 {
            let isDirectory = (st.st_mode & S_IFMT) == S_IFDIR
            guard isDirectory, st.st_uid == getuid() else {
                throw SSHTunnelError.connectionFailed("Refusing unsafe SSH control socket directory.")
            }
            if (st.st_mode & 0o777) != 0o700 {
                _ = chmod(dir.path, 0o700)
            }
            return
        }
        try FileManager.default.createDirectory(
            at: dir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        _ = chmod(dir.path, 0o700)
    }
}

/// One live macOS OpenSSH ControlMaster session.
private final class MacSSHTunnelSession: SSHTunnelSession, @unchecked Sendable {
    private let executable: String
    private let config: SSHTunnelConfig
    private let controlPath: String
    private let lock = NSLock()
    private var masterProcess: Process?
    private var stderrBuffer = Data()
    private var closed = false
    private var ready = false
    private var disconnectHandler: (@Sendable (String?) -> Void)?

    var onDisconnect: (@Sendable (String?) -> Void)? {
        get { lock.withLock { disconnectHandler } }
        set { lock.withLock { disconnectHandler = newValue } }
    }

    init(executable: String, config: SSHTunnelConfig, controlPath: String) {
        self.executable = executable
        self.config = config
        self.controlPath = controlPath
    }

    deinit {
        close()
    }

    func startMaster() async throws {
        let args = try MacSSHTunnelConnector.masterArguments(config: config, controlPath: controlPath)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = args
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let stderrPipe = Pipe()
        process.standardError = stderrPipe

        stderrPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            self?.appendStderr(chunk)
        }

        process.terminationHandler = { [weak self] proc in
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            self?.masterExited(status: proc.terminationStatus)
        }

        lock.withLock { masterProcess = process }
        do {
            try process.run()
        } catch {
            stderrPipe.fileHandleForReading.readabilityHandler = nil
            throw SSHTunnelError.connectionFailed("Could not launch ssh: \(error.localizedDescription)")
        }

        // Wait until `-O check` succeeds or the master exits (up to 20s).
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        let checkArgs = try MacSSHTunnelConnector.controlArguments(
            config: config, controlPath: controlPath, controlCommand: "check"
        )
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            if !process.isRunning {
                let detail = currentStderrSummary()
                throw SSHTunnelError.connectionFailed(
                    detail.isEmpty ? "ssh exited with status \(process.terminationStatus)." : detail
                )
            }
            if FileManager.default.fileExists(atPath: controlPath) {
                let check = try await MacSSHTunnelConnector.runSubprocess(
                    executable: executable, arguments: checkArgs, timeout: .seconds(5)
                )
                if check.exitCode == 0 {
                    lock.withLock { ready = true }
                    return
                }
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        let detail = currentStderrSummary()
        throw SSHTunnelError.connectionFailed(
            detail.isEmpty ? "Timed out waiting for SSH connection to \(config.host)." : detail
        )
    }

    func exec(_ command: String) async throws -> SSHTunnelExecResult {
        try ensureMasterAlive()
        let args = try MacSSHTunnelConnector.execArguments(
            config: config, controlPath: controlPath, command: command
        )
        return try await MacSSHTunnelConnector.runSubprocess(
            executable: executable, arguments: args, timeout: .seconds(20)
        )
    }

    func startForward(remoteHost: String, remotePort: Int) async throws -> Int {
        try ensureMasterAlive()
        var lastError = ""
        for _ in 0..<5 {
            try Task.checkCancellation()
            try ensureMasterAlive()
            let localPort = try MacSSHTunnelConnector.allocateLoopbackPort()
            let args = try MacSSHTunnelConnector.forwardArguments(
                config: config,
                controlPath: controlPath,
                localPort: localPort,
                remoteHost: remoteHost,
                remotePort: remotePort
            )
            let result = try await MacSSHTunnelConnector.runSubprocess(
                executable: executable, arguments: args, timeout: .seconds(10)
            )
            if result.exitCode == 0 {
                return localPort
            }
            lastError = SSHTunnelDiscovery.scrub(result.stderr)
            let lower = result.stderr.lowercased()
            if lower.contains("address already in use") || lower.contains("port forwarding failed") {
                continue
            }
            break
        }
        throw SSHTunnelError.forwardingFailed(lastError)
    }

    private func ensureMasterAlive() throws {
        let alive: Bool = lock.withLock {
            !closed && (masterProcess?.isRunning ?? false)
        }
        guard alive, FileManager.default.fileExists(atPath: controlPath) else {
            throw SSHTunnelError.disconnected("SSH ControlMaster is no longer running.")
        }
    }

    func close() {
        let process: Process? = lock.withLock {
            guard !closed else { return nil }
            closed = true
            disconnectHandler = nil
            let p = masterProcess
            masterProcess = nil
            return p
        }
        if let process, process.isRunning {
            process.terminate()
        }
        try? FileManager.default.removeItem(atPath: controlPath)
    }

    private func appendStderr(_ chunk: Data) {
        lock.withLock {
            guard stderrBuffer.count < 8192 else { return }
            let remaining = 8192 - stderrBuffer.count
            stderrBuffer.append(chunk.prefix(remaining))
        }
    }

    private func currentStderrSummary() -> String {
        let data = lock.withLock { stderrBuffer }
        return SSHTunnelDiscovery.scrub(String(decoding: data, as: UTF8.self))
    }

    private func masterExited(status: Int32) {
        let handler: (@Sendable (String?) -> Void)? = lock.withLock {
            guard !closed, ready else { return nil }
            closed = true
            let h = disconnectHandler
            disconnectHandler = nil
            masterProcess = nil
            return h
        }
        try? FileManager.default.removeItem(atPath: controlPath)
        guard let handler else { return }
        let detail = currentStderrSummary()
        let reason = detail.isEmpty
            ? "SSH tunnel ended (status \(status))."
            : detail
        handler(reason)
    }
}

extension MacSSHTunnelConnector {
    /// Runs a short-lived subprocess asynchronously without blocking a GCD
    /// thread in `waitUntilExit()`, terminating it promptly on Swift `Task`
    /// cancellation or timeout.
    static func runSubprocess(
        executable: String,
        arguments: [String],
        timeout: Duration,
        environment: [String: String]? = nil
    ) async throws -> SSHTunnelExecResult {
        final class PipeCollector: @unchecked Sendable {
            private let lock = NSLock()
            private let handle: FileHandle
            private let maxBytes: Int
            private let isNonBlocking: Bool
            private var data = Data()
            private var closed = false

            init(handle: FileHandle, maxBytes: Int) {
                self.handle = handle
                self.maxBytes = maxBytes
                let fd = handle.fileDescriptor
                let flags = Darwin.fcntl(fd, F_GETFL)
                if flags >= 0, Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 {
                    self.isNonBlocking = true
                } else {
                    self.isNonBlocking = false
                }
            }

            func start() {
                handle.readabilityHandler = { [weak self] _ in
                    self?.readAvailableChunk()
                }
            }

            private func readAvailableChunk() {
                lock.withLock {
                    guard !closed else { return }
                    let reachedEOF = readAvailableLocked(drainAll: isNonBlocking)
                    if reachedEOF {
                        handle.readabilityHandler = nil
                    }
                }
            }

            func abortAndClose() {
                lock.withLock {
                    guard !closed else { return }
                    closed = true
                    handle.readabilityHandler = nil
                    try? handle.close()
                }
            }

            func drainAndClose() -> Data {
                lock.withLock {
                    guard !closed else { return data }
                    closed = true
                    handle.readabilityHandler = nil
                    _ = readAvailableLocked(drainAll: true)
                    try? handle.close()
                    return data
                }
            }

            /// Reads immediately available bytes via non-blocking POSIX `read(2)`
            /// without blocking a GCD thread (unlike `FileHandle.read(upToCount:)`,
            /// which loops until `upToCount` bytes or EOF on Darwin).
            /// Returns `true` when EOF or a non-transient read error is reached.
            private func readAvailableLocked(drainAll: Bool) -> Bool {
                let fd = handle.fileDescriptor
                guard fd >= 0 else { return true }
                var buffer = [UInt8](repeating: 0, count: 65_536)
                while true {
                    let count = buffer.withUnsafeMutableBytes { raw in
                        Darwin.read(fd, raw.baseAddress, raw.count)
                    }
                    if count > 0 {
                        if data.count < maxBytes {
                            let take = min(count, maxBytes - data.count)
                            data.append(buffer, count: take)
                        }
                        if !drainAll {
                            return false
                        }
                        continue
                    }
                    if count == 0 {
                        return true
                    }
                    let err = Darwin.errno
                    if err == EINTR {
                        continue
                    }
                    if err == EAGAIN || err == EWOULDBLOCK {
                        return false
                    }
                    return true
                }
            }
        }

        final class State: @unchecked Sendable {
            static let maxStdoutBytes = 1_048_576
            static let maxStderrBytes = 65_536

            let lock = NSLock()
            var process: Process?
            var continuation: CheckedContinuation<SSHTunnelExecResult, Error>?
            var finished = false
            var cancelled = false
            var timedOut = false
            var timeoutWork: DispatchWorkItem?
            var forceKillWork: DispatchWorkItem?

            func finish(_ outcome: Result<SSHTunnelExecResult, Error>) {
                let cont: CheckedContinuation<SSHTunnelExecResult, Error>? = lock.withLock {
                    guard !finished else { return nil }
                    finished = true
                    timeoutWork?.cancel()
                    timeoutWork = nil
                    forceKillWork?.cancel()
                    forceKillWork = nil
                    process = nil
                    let c = continuation
                    continuation = nil
                    return c
                }
                cont?.resume(with: outcome)
            }

            func terminateProcess() {
                let proc: Process? = lock.withLock {
                    guard !finished else { return nil }
                    return process
                }
                guard let proc, proc.isRunning else { return }
                proc.terminate()
                let pid = proc.processIdentifier
                let killWork = DispatchWorkItem { [weak self] in
                    let stillRunning: Bool = self?.lock.withLock {
                        !(self?.finished ?? true) && (self?.process?.isRunning ?? false)
                    } ?? false
                    if stillRunning, pid > 0 {
                        Darwin.kill(pid, SIGKILL)
                    }
                }
                lock.withLock {
                    forceKillWork?.cancel()
                    forceKillWork = killWork
                }
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + .milliseconds(250),
                    execute: killWork
                )
            }
        }

        try Task.checkCancellation()
        let state = State()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let shouldAbortImmediately: Bool = state.lock.withLock {
                    if state.cancelled || Task.isCancelled {
                        state.cancelled = true
                        state.finished = true
                        return true
                    }
                    state.continuation = continuation
                    return false
                }
                if shouldAbortImmediately {
                    continuation.resume(throwing: CancellationError())
                    return
                }

                let process = Process()
                process.executableURL = URL(fileURLWithPath: executable)
                process.arguments = arguments
                if let environment {
                    process.environment = environment
                }
                process.standardInput = FileHandle.nullDevice
                let outPipe = Pipe()
                let errPipe = Pipe()
                process.standardOutput = outPipe
                process.standardError = errPipe

                let outCollector = PipeCollector(
                    handle: outPipe.fileHandleForReading, maxBytes: State.maxStdoutBytes
                )
                let errCollector = PipeCollector(
                    handle: errPipe.fileHandleForReading, maxBytes: State.maxStderrBytes
                )
                outCollector.start()
                errCollector.start()

                process.terminationHandler = { proc in
                    let (wasCancelled, wasTimedOut): (Bool, Bool) = state.lock.withLock {
                        (state.cancelled, state.timedOut)
                    }
                    if wasCancelled {
                        outCollector.abortAndClose()
                        errCollector.abortAndClose()
                        state.finish(.failure(CancellationError()))
                        return
                    }
                    if wasTimedOut {
                        outCollector.abortAndClose()
                        errCollector.abortAndClose()
                        state.finish(.failure(SSHTunnelError.connectionFailed("SSH command timed out.")))
                        return
                    }
                    let stdoutBytes = outCollector.drainAndClose()
                    let stderrBytes = errCollector.drainAndClose()
                    state.finish(.success(SSHTunnelExecResult(
                        exitCode: Int(proc.terminationStatus),
                        stdout: String(decoding: stdoutBytes, as: UTF8.self),
                        stderr: String(decoding: stderrBytes, as: UTF8.self)
                    )))
                }

                let timeoutWork = DispatchWorkItem {
                    let shouldTimeout: Bool = state.lock.withLock {
                        guard !state.finished else { return false }
                        state.timedOut = true
                        return true
                    }
                    if shouldTimeout {
                        state.terminateProcess()
                    }
                }

                let cancelledBeforeLaunch: Bool = state.lock.withLock {
                    if state.cancelled { return true }
                    state.process = process
                    state.timeoutWork = timeoutWork
                    return false
                }
                if cancelledBeforeLaunch {
                    outCollector.abortAndClose()
                    errCollector.abortAndClose()
                    state.finish(.failure(CancellationError()))
                    return
                }

                do {
                    try process.run()
                } catch {
                    outCollector.abortAndClose()
                    errCollector.abortAndClose()
                    state.finish(.failure(SSHTunnelError.connectionFailed(error.localizedDescription)))
                    return
                }

                let cancelledDuringLaunch: Bool = state.lock.withLock { state.cancelled }
                if cancelledDuringLaunch {
                    state.terminateProcess()
                    return
                }

                let timeoutSeconds = Double(timeout.components.seconds)
                    + Double(timeout.components.attoseconds) / 1e18
                DispatchQueue.global(qos: .utility).asyncAfter(
                    deadline: .now() + max(0.1, timeoutSeconds),
                    execute: timeoutWork
                )
            }
        } onCancel: {
            state.lock.withLock { state.cancelled = true }
            state.terminateProcess()
        }
    }
}
#endif
