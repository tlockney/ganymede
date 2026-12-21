import CryptoKit
import Foundation
#if os(iOS) && !GANYMEDE_TESTS
import NIOCore
import NIOPosix
import NIOSSH
#endif

/// Inputs passed to `IOSSSHTunnelConnector`'s underlying transport dialer
/// (the `swift-nio-ssh` bootstrap in production on iOS, or a deterministic
/// test double in unit tests) (#707, #1035).
struct IOSSSHTunnelConnectRequest: @unchecked Sendable {
    let config: SSHTunnelConfig
    let port: Int
    let key: Curve25519.Signing.PrivateKey?
    let hostKeys: HostKeyStore
    let problem: SSHConnectionProblem
    let cancelState: MultiChannelConnectCancellation
}

/// Underlying live SSH connection driven by `IOSSSHTunnelSession`
/// (`NIOSSHTunnelConnection` on iOS, or a mock in unit tests) (#707, #1035).
protocol IOSSSHTunnelConnection: AnyObject, Sendable {
    func whenClosed(_ handler: @escaping @Sendable () -> Void)
    func runExec(
        command: String,
        problem: SSHConnectionProblem,
        lifecycle: IOSSessionLifecycle,
        execCancel: SSHExecCancellation
    ) async throws -> SSHTunnelExecResult
    func startForward(
        targetHost: String,
        remotePort: Int,
        lifecycle: IOSSessionLifecycle
    ) async throws -> Int
    func close()
}

/// Opens SSH tunnel sessions on iPad and iPhone using `swift-nio-ssh`, reusing
/// the app's keychain ed25519 key (`SSHKeyStore`), host-key TOFU (`HostKeyStore`),
/// and `SSHSignIn` policy (trying `none` for Tailscale SSH before the key) (#707).
///
/// Discovery (`exec`) and local loopback TCP forwarding (`direct-tcpip` bound
/// strictly to `127.0.0.1:0`) share one SSH connection.
final class IOSSSHTunnelConnector: SSHTunnelConnector, @unchecked Sendable {
    typealias ConnectHandler = @Sendable (IOSSSHTunnelConnectRequest) async throws -> any IOSSSHTunnelConnection

    private let keyProvider: @MainActor @Sendable () -> Curve25519.Signing.PrivateKey?
    private let hostKeys: HostKeyStore
    private let connect: ConnectHandler

    init(
        keyProvider: @escaping @MainActor @Sendable () -> Curve25519.Signing.PrivateKey?,
        hostKeys: HostKeyStore,
        connect: @escaping ConnectHandler
    ) {
        self.keyProvider = keyProvider
        self.hostKeys = hostKeys
        self.connect = connect
    }

    #if os(iOS) && !GANYMEDE_TESTS
    convenience init(
        keyProvider: @escaping @MainActor @Sendable () -> Curve25519.Signing.PrivateKey?,
        hostKeys: HostKeyStore
    ) {
        self.init(
            keyProvider: keyProvider,
            hostKeys: hostKeys,
            connect: Self.connectNIO
        )
    }
    #endif

    func openSession(config: SSHTunnelConfig) async throws -> any SSHTunnelSession {
        try Task.checkCancellation()
        guard config.isValid else {
            throw SSHTunnelError.invalidConfig("Invalid SSH host, user, port, or start folder.")
        }
        guard !config.user.isEmpty else {
            throw SSHTunnelError.invalidConfig("Set an SSH user in Settings › Remotes.")
        }
        let key = await MainActor.run { keyProvider() }
        try Task.checkCancellation()
        let problem = SSHConnectionProblem()
        let port = config.port ?? 22
        let cancelState = MultiChannelConnectCancellation()
        let request = IOSSSHTunnelConnectRequest(
            config: config,
            port: port,
            key: key,
            hostKeys: hostKeys,
            problem: problem,
            cancelState: cancelState
        )

        do {
            let connection = try await withTaskCancellationHandler {
                try await connect(request)
            } onCancel: {
                cancelState.cancel()
            }
            if cancelState.isCancelled || Task.isCancelled {
                connection.close()
                throw CancellationError()
            }
            cancelState.clear()
            return IOSSSHTunnelSession(connection: connection, problem: problem)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            if cancelState.isCancelled || Task.isCancelled {
                throw CancellationError()
            }
            let message = problem.value ?? "Could not connect to \(config.host): \(error)"
            throw SSHTunnelError.connectionFailed(SSHTunnelDiscovery.scrub(message))
        }
    }
}

/// One live iOS SSH tunnel session supporting both `exec` channels and a
/// local `127.0.0.1:0` `direct-tcpip` port forward on the same SSH connection.
final class IOSSSHTunnelSession: SSHTunnelSession, @unchecked Sendable {
    private let connection: any IOSSSHTunnelConnection
    private let problem: SSHConnectionProblem
    private let lifecycle = IOSSessionLifecycle()

    var onDisconnect: (@Sendable (String?) -> Void)? {
        get { lifecycle.onDisconnect }
        set { lifecycle.onDisconnect = newValue }
    }

    init(connection: any IOSSSHTunnelConnection, problem: SSHConnectionProblem) {
        self.connection = connection
        self.problem = problem
        connection.whenClosed { [weak self] in
            guard let self else { return }
            self.lifecycle.handleParentClosed(reason: self.problem.value)
        }
    }

    deinit {
        close()
    }

    func exec(_ command: String) async throws -> SSHTunnelExecResult {
        try Task.checkCancellation()
        guard lifecycle.isParentActive else {
            throw SSHTunnelError.disconnected("SSH session closed.")
        }
        let execCancel = SSHExecCancellation()
        defer { execCancel.clear() }
        return try await withTaskCancellationHandler {
            try await connection.runExec(
                command: command,
                problem: problem,
                lifecycle: lifecycle,
                execCancel: execCancel
            )
        } onCancel: {
            execCancel.cancel()
        }
    }

    func startForward(remoteHost: String, remotePort: Int) async throws -> Int {
        try Task.checkCancellation()
        guard lifecycle.isParentActive else {
            throw SSHTunnelError.disconnected("SSH session closed.")
        }
        guard (1...65535).contains(remotePort) else {
            throw SSHTunnelError.forwardingFailed("Invalid remote port \(remotePort).")
        }
        guard let targetHost = SSHTunnelDiscovery.normalizeLoopbackHost(remoteHost) else {
            throw SSHTunnelError.nonLoopbackServer(remoteHost)
        }
        return try await connection.startForward(
            targetHost: targetHost,
            remotePort: remotePort,
            lifecycle: lifecycle
        )
    }

    func close() {
        lifecycle.close {
            connection.close()
        }
    }
}

#if os(iOS) && !GANYMEDE_TESTS
extension IOSSSHTunnelConnector {
    private static func connectNIO(_ request: IOSSSHTunnelConnectRequest) async throws -> any IOSSSHTunnelConnection {
        let sshKey = request.key.map { NIOSSHPrivateKey(ed25519Key: $0) }
        let user = request.config.user
        let remoteID = request.config.remoteID
        let hostKeys = request.hostKeys
        let problem = request.problem
        let cancelState = request.cancelState

        let bootstrap = ClientBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .connectTimeout(.seconds(15))
            .channelOption(ChannelOptions.socket(SocketOptionLevel(SOL_SOCKET), SO_KEEPALIVE), value: 1)
            .channelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .channelInitializer { channel in
                guard cancelState.register({ channel.close(promise: nil) }) else {
                    channel.close(promise: nil)
                    return channel.eventLoop.makeFailedFuture(CancellationError())
                }
                return channel.eventLoop.makeCompletedFuture {
                    let refuse = { channel.close(promise: nil) }
                    let auth = SSHSignInOffers(
                        user: user, key: sshKey, problem: problem, refuse: refuse
                    )
                    let hosts = SSHHostKeyCheck(
                        remote: remoteID, store: hostKeys, problem: problem, refuse: refuse
                    )
                    let ssh = NIOSSHHandler(
                        role: .client(.init(userAuthDelegate: auth, serverAuthDelegate: hosts)),
                        allocator: channel.allocator,
                        inboundChildChannelInitializer: nil
                    )
                    try channel.pipeline.syncOperations.addHandler(ssh)
                    try channel.pipeline.syncOperations.addHandler(SSHCloseOnError(problem: problem))
                }
            }

        let channel: Channel = try await bootstrap.connect(host: request.config.host, port: request.port).get()
        return NIOSSHTunnelConnection(channel: channel)
    }
}

/// Production `swift-nio-ssh` implementation of `IOSSSHTunnelConnection` on iOS.
private final class NIOSSHTunnelConnection: IOSSSHTunnelConnection, @unchecked Sendable {
    private let channel: Channel

    init(channel: Channel) {
        self.channel = channel
    }

    func whenClosed(_ handler: @escaping @Sendable () -> Void) {
        channel.closeFuture.whenComplete { _ in
            handler()
        }
    }

    func runExec(
        command: String,
        problem: SSHConnectionProblem,
        lifecycle: IOSSessionLifecycle,
        execCancel: SSHExecCancellation
    ) async throws -> SSHTunnelExecResult {
        let channel = self.channel

        final class ExecState: @unchecked Sendable {
            let resultPromise: EventLoopPromise<SSHTunnelExecResult>
            var completed = false
            var childChannel: Channel?

            init(eventLoop: EventLoop) {
                self.resultPromise = eventLoop.makePromise(of: SSHTunnelExecResult.self)
            }

            func complete(_ outcome: Result<SSHTunnelExecResult, Error>) {
                guard !completed else { return }
                completed = true
                resultPromise.completeWith(outcome)
            }
        }

        return try await channel.eventLoop.flatSubmit {
            let state = ExecState(eventLoop: channel.eventLoop)

            guard let execID = lifecycle.registerExec({ error in
                channel.eventLoop.execute {
                    state.childChannel?.close(promise: nil)
                    state.complete(.failure(error))
                }
            }) else {
                state.complete(.failure(SSHTunnelError.disconnected("SSH session closed.")))
                return state.resultPromise.futureResult
            }

            let timeout = channel.eventLoop.scheduleTask(in: .seconds(30)) {
                problem.set("Timed out waiting for SSH command to finish.")
                state.complete(.failure(SSHTunnelError.connectionFailed(problem.value ?? "SSH command timed out.")))
                channel.close(promise: nil)
            }
            state.resultPromise.futureResult.whenComplete { _ in
                timeout.cancel()
                lifecycle.unregisterExec(execID)
                execCancel.clear()
            }

            let cancelRegistered = execCancel.setAbort {
                channel.eventLoop.execute {
                    state.childChannel?.close(promise: nil)
                    state.complete(.failure(CancellationError()))
                }
            }
            if !cancelRegistered {
                state.complete(.failure(CancellationError()))
                return state.resultPromise.futureResult
            }

            do {
                let ssh = try channel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                let childPromise = channel.eventLoop.makePromise(of: Channel.self)
                childPromise.futureResult.whenComplete { outcome in
                    switch outcome {
                    case .success(let child):
                        if state.completed {
                            child.close(promise: nil)
                        } else {
                            state.childChannel = child
                        }
                    case .failure(let error):
                        let message = problem.value ?? "SSH session error: \(error)"
                        state.complete(.failure(SSHTunnelError.connectionFailed(SSHTunnelDiscovery.scrub(message))))
                    }
                }
                ssh.createChannel(childPromise, channelType: .session) { child, type in
                    guard case .session = type else {
                        return child.eventLoop.makeFailedFuture(
                            SSHTunnelError.connectionFailed("Unexpected SSH channel type.")
                        )
                    }
                    return child.eventLoop.makeCompletedFuture {
                        try child.pipeline.syncOperations.addHandler(
                            TunnelExecHandler(command: command, problem: problem, complete: state.complete)
                        )
                    }
                }
            } catch {
                state.complete(.failure(SSHTunnelError.connectionFailed(SSHTunnelDiscovery.scrub("\(error)"))))
            }
            return state.resultPromise.futureResult
        }.get()
    }

    func startForward(
        targetHost: String,
        remotePort: Int,
        lifecycle: IOSSessionLifecycle
    ) async throws -> Int {
        // Bind ServerBootstrap on the EXACT same EventLoop as `sshChannel` so
        // `TunnelGlueHandler` pairs share one EventLoop with zero cross-thread races.
        let loop = channel.eventLoop
        let sshChannel = channel
        let bootstrap = ServerBootstrap(group: loop, childGroup: loop)
            .serverChannelOption(ChannelOptions.socketOption(.so_reuseaddr), value: 1)
            .childChannelOption(ChannelOptions.socket(SocketOptionLevel(IPPROTO_TCP), TCP_NODELAY), value: 1)
            .childChannelOption(ChannelOptions.allowRemoteHalfClosure, value: true)
            .childChannelInitializer { inboundChannel in
                guard sshChannel.isActive, lifecycle.isParentActive else {
                    return inboundChannel.eventLoop.makeFailedFuture(
                        SSHTunnelError.disconnected("SSH tunnel is closed.")
                    )
                }
                let sshHandler: NIOSSHHandler
                do {
                    sshHandler = try sshChannel.pipeline.syncOperations.handler(type: NIOSSHHandler.self)
                } catch {
                    return inboundChannel.eventLoop.makeFailedFuture(error)
                }
                let fallbackOriginator = try? SocketAddress(ipAddress: "127.0.0.1", port: 0)
                guard let originator = inboundChannel.remoteAddress ?? fallbackOriginator else {
                    return inboundChannel.eventLoop.makeFailedFuture(
                        SSHTunnelError.forwardingFailed("Missing local socket address.")
                    )
                }
                let direct = SSHChannelType.DirectTCPIP(
                    targetHost: targetHost,
                    targetPort: remotePort,
                    originatorAddress: originator
                )
                let childPromise = loop.makePromise(of: Channel.self)
                sshHandler.createChannel(childPromise, channelType: .directTCPIP(direct)) { child, type in
                    guard case .directTCPIP = type else {
                        return child.eventLoop.makeFailedFuture(
                            SSHTunnelError.forwardingFailed("Unexpected direct-tcpip channel type.")
                        )
                    }
                    return child.eventLoop.makeCompletedFuture {
                        let (sshGlue, localGlue) = TunnelGlueHandler.matchedPair()
                        try child.pipeline.syncOperations.addHandler(SSHDataWrapperHandler())
                        try child.pipeline.syncOperations.addHandler(sshGlue)
                        try inboundChannel.pipeline.syncOperations.addHandler(localGlue)
                    }
                }
                return childPromise.futureResult.map { _ in () }
            }

        let listener: Channel
        do {
            // Strictly loopback `127.0.0.1` on an ephemeral port (`0`).
            listener = try await bootstrap.bind(host: "127.0.0.1", port: 0).get()
        } catch {
            throw SSHTunnelError.forwardingFailed("Could not bind local 127.0.0.1 listener: \(error)")
        }

        guard let localAddress = listener.localAddress,
              localAddress.ipAddress == "127.0.0.1",
              let localPort = localAddress.port,
              (1...65535).contains(localPort)
        else {
            listener.close(promise: nil)
            throw SSHTunnelError.forwardingFailed("Local listener did not bind a valid 127.0.0.1 port.")
        }

        let accepted = lifecycle.setListener {
            listener.close(promise: nil)
        }
        if !accepted {
            listener.close(promise: nil)
            throw SSHTunnelError.disconnected("SSH session closed while binding forward.")
        }
        return localPort
    }

    func close() {
        channel.close(promise: nil)
    }
}

/// Executes one non-interactive command over an SSH session channel and
/// collects bounded stdout, stderr, and exit status.
private final class TunnelExecHandler: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias OutboundIn = SSHChannelData
    typealias OutboundOut = SSHChannelData

    private static let maxStdoutBytes = 1_048_576
    private static let maxStderrBytes = 65_536

    private let command: String
    private let problem: SSHConnectionProblem
    private var complete: ((Result<SSHTunnelExecResult, Error>) -> Void)?
    private var stdout = Data()
    private var stderr = Data()
    private var exitStatus: Int?
    private var rejected = false

    init(
        command: String,
        problem: SSHConnectionProblem,
        complete: @escaping (Result<SSHTunnelExecResult, Error>) -> Void
    ) {
        self.command = command
        self.problem = problem
        self.complete = complete
    }

    func handlerAdded(context: ChannelHandlerContext) {
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { _ in }
    }

    func channelActive(context: ChannelHandlerContext) {
        let request = SSHChannelRequestEvent.ExecRequest(command: command, wantReply: true)
        context.triggerUserOutboundEvent(request, promise: nil)
        context.fireChannelActive()
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard case .byteBuffer(let buffer) = message.data else { return }
        let bytes = buffer.readableBytesView
        switch message.type {
        case .channel:
            if stdout.count < Self.maxStdoutBytes {
                stdout.append(contentsOf: bytes.prefix(Self.maxStdoutBytes - stdout.count))
            }
        case .stdErr:
            if stderr.count < Self.maxStderrBytes {
                stderr.append(contentsOf: bytes.prefix(Self.maxStderrBytes - stderr.count))
            }
        default:
            break
        }
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        switch event {
        case let status as SSHChannelRequestEvent.ExitStatus:
            exitStatus = status.exitStatus
        case is ChannelSuccessEvent:
            break
        case is ChannelFailureEvent:
            rejected = true
            context.close(promise: nil)
        case let channelEvent as ChannelEvent where channelEvent == .inputClosed:
            break
        default:
            context.fireUserInboundEventTriggered(event)
        }
    }

    func channelInactive(context: ChannelHandlerContext) {
        finish()
        context.fireChannelInactive()
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        finish()
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        if let done = complete {
            complete = nil
            done(.failure(SSHTunnelError.connectionFailed(SSHTunnelDiscovery.scrub("\(error)"))))
        }
        context.close(promise: nil)
    }

    private func finish() {
        guard let done = complete else { return }
        complete = nil
        if rejected {
            done(.failure(SSHTunnelError.connectionFailed("The SSH server refused to run the command.")))
            return
        }
        if exitStatus == nil, stdout.isEmpty {
            let message = problem.value ?? "SSH session closed before the command finished."
            done(.failure(SSHTunnelError.connectionFailed(SSHTunnelDiscovery.scrub(message))))
            return
        }
        let result = SSHTunnelExecResult(
            exitCode: exitStatus ?? 0,
            stdout: String(decoding: stdout, as: UTF8.self),
            stderr: String(decoding: stderr, as: UTF8.self)
        )
        done(.success(result))
    }
}

/// Converts between `SSHChannelData` and raw `ByteBuffer` for `direct-tcpip` channels.
private final class SSHDataWrapperHandler: ChannelDuplexHandler {
    typealias InboundIn = SSHChannelData
    typealias InboundOut = ByteBuffer
    typealias OutboundIn = ByteBuffer
    typealias OutboundOut = SSHChannelData

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        let message = unwrapInboundIn(data)
        guard case .channel = message.type, case .byteBuffer(let buffer) = message.data else {
            return
        }
        context.fireChannelRead(wrapInboundOut(buffer))
    }

    func write(context: ChannelHandlerContext, data: NIOAny, promise: EventLoopPromise<Void>?) {
        let buffer = unwrapOutboundIn(data)
        let wrapped = SSHChannelData(type: .channel, data: .byteBuffer(buffer))
        context.write(wrapOutboundOut(wrapped), promise: promise)
    }
}

/// Bidirectional backpressure-aware glue between a local loopback socket and
/// an SSH `direct-tcpip` child channel running on the same `EventLoop`.
private final class TunnelGlueHandler: ChannelDuplexHandler {
    typealias InboundIn = NIOAny
    typealias OutboundIn = NIOAny
    typealias OutboundOut = NIOAny

    private var partner: TunnelGlueHandler?
    private var context: ChannelHandlerContext?
    private var pendingRead = false

    private init() {}

    static func matchedPair() -> (TunnelGlueHandler, TunnelGlueHandler) {
        let first = TunnelGlueHandler()
        let second = TunnelGlueHandler()
        first.partner = second
        second.partner = first
        return (first, second)
    }

    private func partnerWrite(_ data: NIOAny) {
        context?.write(data, promise: nil)
    }

    private func partnerFlush() {
        context?.flush()
    }

    private func partnerWriteEOF() {
        context?.close(mode: .output, promise: nil)
    }

    private func partnerCloseFull() {
        context?.close(promise: nil)
    }

    private func partnerBecameWritable() {
        if pendingRead {
            pendingRead = false
            context?.read()
        }
    }

    private var partnerWritable: Bool {
        context?.channel.isWritable ?? false
    }

    func handlerAdded(context: ChannelHandlerContext) {
        self.context = context
        context.channel.setOption(ChannelOptions.allowRemoteHalfClosure, value: true).whenFailure { _ in }
        if context.channel.isWritable {
            partner?.partnerBecameWritable()
        }
    }

    func handlerRemoved(context: ChannelHandlerContext) {
        self.context = nil
        partner = nil
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        partner?.partnerWrite(data)
    }

    func channelReadComplete(context: ChannelHandlerContext) {
        partner?.partnerFlush()
    }

    func channelInactive(context: ChannelHandlerContext) {
        partner?.partnerCloseFull()
        context.fireChannelInactive()
    }

    func userInboundEventTriggered(context: ChannelHandlerContext, event: Any) {
        if let channelEvent = event as? ChannelEvent, case .inputClosed = channelEvent {
            partner?.partnerWriteEOF()
        } else {
            context.fireUserInboundEventTriggered(event)
        }
    }

    func errorCaught(context: ChannelHandlerContext, error: Error) {
        partner?.partnerCloseFull()
        context.close(promise: nil)
    }

    func channelWritabilityChanged(context: ChannelHandlerContext) {
        if context.channel.isWritable {
            partner?.partnerBecameWritable()
        }
    }

    func read(context: ChannelHandlerContext) {
        if let partner, partner.partnerWritable {
            context.read()
        } else {
            pendingRead = true
        }
    }
}
#endif
