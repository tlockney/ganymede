import Foundation
import GanymedeFFI

/// The Ganymede server, running in this process through ganymede-ffi
/// (crates/ganymede-ffi in tlockney/ganymede). It listens on 127.0.0.1
/// with a token; `url` carries the token, which the server turns into a
/// login cookie on the first load.
///
/// `@unchecked Sendable`: it is made on one thread and stopped on another,
/// but `AppModel` hands it from one to the next and never uses it from
/// two at once. What other threads call (`deliver`, `ended`) goes through
/// `kernels`, which has its own lock.
final class ServerHost: @unchecked Sendable {
    struct StartError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    struct Mount: Codable, Equatable, Sendable {
        let name: String
        let path: String
        let writable: Bool
    }

    let url: URL
    private var handle: OpaquePointer?
    /// Serializes mount attach/detach/list calls against `stop()` so `handle`
    /// stays valid across blocking `removeMount` drains. Kept separate from
    /// `kernels`'s lock: `ganymede_server_remove_mount` shuts down registered
    /// kernels synchronously and their `stop`/`deliver`/`ended` callbacks
    /// acquire `kernels`'s lock.
    private let lifecycleLock = NSLock()
    /// Kernels the app runs and registered here (ganymede#266).
    let kernels = RegisteredKernels()

    /// Starts a server and returns once it listens. `config` has
    /// `ganymede.toml`'s keys (`root_dir`, `static_dir`, `port`, ...).
    init(config: [String: Any]) throws {
        let data = try JSONSerialization.data(withJSONObject: config)
        let json = String(decoding: data, as: UTF8.self)
        var error: UnsafeMutablePointer<CChar>?
        guard let handle = ganymede_server_start(json, &error) else {
            let message = error.map { String(cString: $0) } ?? "the server did not start"
            ganymede_string_free(error)
            throw StartError(message: message)
        }
        self.handle = handle
        guard let url = URL(string: String(cString: ganymede_server_url(handle))) else {
            ganymede_server_stop(handle)
            self.handle = nil
            throw StartError(message: "the server returned an invalid URL")
        }
        self.url = url
        kernels.open(handle)
    }

    /// Lists `spec` (`kernel.json`'s keys plus `name`) as a kernelspec whose
    /// kernels the app runs: the server calls `events` on its own threads
    /// to start, message and stop them, and the app answers through
    /// `kernels.deliver` and `kernels.ended`. Register before the page
    /// loads, so its first kernel list has it.
    func register(spec: [String: Any], events: @escaping RegisteredKernels.Events) throws {
        guard let handle else { throw StartError(message: "the server has stopped") }
        try kernels.register(spec: spec, on: handle, events: events)
    }

    /// Whether this build can mount machines (#701). The C functions
    /// `ganymede_server_add_machine` and `ganymede_server_remove_machine`
    /// (ganymede#894) are in the XCFramework from Ganymede v0.14.0. project.yml
    /// sets `GANYMEDE_FFI_MACHINES` for the apps; without it (a build from
    /// an older `GANYMEDE_REF`) they are left out and the app shows no
    /// machines.
    #if GANYMEDE_FFI_MACHINES
    static let machinesSupported = true
    #else
    static let machinesSupported = false
    #endif

    /// Mounts a machine's server under `/machines/{id}/`, replacing one with
    /// the same id. `token` is the machine's, kept native: the page never
    /// sees it. Throws when the server refuses the id or URL.
    func addMachine(id: String, url: String, token: String?) throws {
        #if GANYMEDE_FFI_MACHINES
        guard Place.isValidMachineID(id) else {
            throw StartError(message: "“\(id)” is not a valid machine id")
        }
        // The closure's answer is the error text, nil on success.
        let outcome: String?? = kernels.withHandle { handle in
            var error: UnsafeMutablePointer<CChar>?
            guard ganymede_server_add_machine(handle, id, url, token, &error) != 0 else { return nil }
            let text = error.map { String(cString: $0) } ?? "the server refused the machine"
            ganymede_string_free(error)
            return text
        }
        guard let outcome else { throw StartError(message: "the server has stopped") }
        if let text = outcome { throw StartError(message: text) }
        #else
        throw StartError(message: "This build's Ganymede server can't mount machines yet.")
        #endif
    }

    /// Mounts a machine that signs in with a password, as a standard
    /// `jupyter_server` with a password does (ganymede#1094, #1099): the
    /// embedded server logs in at the machine's login page and keeps the
    /// session in memory, so the page never sees the password. `password`
    /// must not be empty. Throws when the server refuses the id or URL.
    func addMachine(id: String, url: String, password: String) throws {
        #if GANYMEDE_FFI_MACHINES
        guard Place.isValidMachineID(id) else {
            throw StartError(message: "“\(id)” is not a valid machine id")
        }
        // The closure's answer is the error text, nil on success.
        let outcome: String?? = kernels.withHandle { handle in
            var error: UnsafeMutablePointer<CChar>?
            guard ganymede_server_add_machine_password(handle, id, url, password, &error) != 0 else { return nil }
            let text = error.map { String(cString: $0) } ?? "the server refused the machine"
            ganymede_string_free(error)
            return text
        }
        guard let outcome else { throw StartError(message: "the server has stopped") }
        if let text = outcome { throw StartError(message: text) }
        #else
        throw StartError(message: "This build's Ganymede server can't mount machines yet.")
        #endif
    }

    /// Takes a machine's mount away.
    func removeMachine(id: String) {
        #if GANYMEDE_FFI_MACHINES
        _ = kernels.withHandle { handle in ganymede_server_remove_machine(handle, id) }
        #endif
    }

    /// Attaches directory `path` under virtual mount `name` on a multi-root
    /// server (started with `"mounts"` in `config`, ganymede#1013). Callers on
    /// iOS must start security-scoped access before calling this.
    func addMount(name: String, path: String, readOnly: Bool = false) throws {
        try lifecycleLock.withLock {
            guard let handle else { throw StartError(message: "the server has stopped") }
            var error: UnsafeMutablePointer<CChar>?
            guard ganymede_server_add_mount(handle, name, path, readOnly ? 1 : 0, &error) != 0 else {
                return
            }
            let text = error.map { String(cString: $0) } ?? "the server refused the folder"
            ganymede_string_free(error)
            throw StartError(message: text)
        }
    }

    /// Detaches mount `name` from a multi-root server without disturbing other
    /// mounts (ganymede#1013). Flushes dirty rooms, closes watchers, shuts down
    /// the mount's sessions, kernels and terminals, and drains in-flight writes.
    /// Blocks until done so iOS callers may safely stop security-scoped access
    /// once it returns; call off the main thread when registered kernels need
    /// the main thread.
    func removeMount(name: String) throws {
        try lifecycleLock.withLock {
            guard let handle else { throw StartError(message: "the server has stopped") }
            var error: UnsafeMutablePointer<CChar>?
            guard ganymede_server_remove_mount(handle, name, &error) != 0 else {
                return
            }
            let text = error.map { String(cString: $0) } ?? "the server couldn’t remove the folder"
            ganymede_string_free(error)
            throw StartError(message: text)
        }
    }

    /// Active named mounts on this server, sorted by name (empty in single-root
    /// mode or after `stop()`).
    func mounts() -> [Mount] {
        lifecycleLock.withLock {
            guard let handle, let raw = ganymede_server_mounts(handle) else { return [] }
            defer { ganymede_string_free(raw) }
            let json = String(cString: raw)
            return (try? JSONDecoder().decode([Mount].self, from: Data(json.utf8))) ?? []
        }
    }

    typealias WriteCallback = @Sendable (String, String?, String?) -> Void

    /// Calls `pending`, `wrote` and `cancelled` around each write the server
    /// makes of a file under its root (`ganymede_server_set_write_callbacks`,
    /// ganymede#942): a REST save, a room's autosave, a run saving its
    /// outputs, MCP, a checkpoint restore, a named copy. `path` is the file's
    /// canonical path; `before` and `after` are its stamps (`FileStamp`'s
    /// format, nil when the file wasn't there, couldn't be read, or—for
    /// `pending` on an in-place chunk append—isn't known beforehand).
    /// Callbacks run on the server's threads, maybe for several files at
    /// once, and must not block. Passing all three nil removes the observer.
    /// Replaces the callbacks set before; a server that has stopped takes
    /// none.
    func setWriteCallbacks(
        pending: WriteCallback? = nil,
        wrote: WriteCallback? = nil,
        cancelled: WriteCallback? = nil
    ) {
        if pending == nil, wrote == nil, cancelled == nil {
            _ = kernels.withHandle { handle in
                ganymede_server_set_write_callbacks(handle, nil)
            }
            return
        }
        let context = Unmanaged.passRetained(
            WriteCallbacks(pending: pending, wrote: wrote, cancelled: cancelled))
        var callbacks = GanymedeWriteCallbacks(
            ctx: context.toOpaque(),
            pending: pending == nil ? nil : { ctx, path, before, after in
                guard let ctx, let path else { return }
                let callbacks = Unmanaged<WriteCallbacks>.fromOpaque(ctx).takeUnretainedValue()
                callbacks.pending?(
                    String(cString: path),
                    before.map { String(cString: $0) },
                    after.map { String(cString: $0) })
            },
            wrote: wrote == nil ? nil : { ctx, path, before, after in
                guard let ctx, let path else { return }
                let callbacks = Unmanaged<WriteCallbacks>.fromOpaque(ctx).takeUnretainedValue()
                callbacks.wrote?(
                    String(cString: path),
                    before.map { String(cString: $0) },
                    after.map { String(cString: $0) })
            },
            cancelled: cancelled == nil ? nil : { ctx, path, before, after in
                guard let ctx, let path else { return }
                let callbacks = Unmanaged<WriteCallbacks>.fromOpaque(ctx).takeUnretainedValue()
                callbacks.cancelled?(
                    String(cString: path),
                    before.map { String(cString: $0) },
                    after.map { String(cString: $0) })
            },
            release: { ctx in
                guard let ctx else { return }
                Unmanaged<WriteCallbacks>.fromOpaque(ctx).release()
            })
        let set: Void? = kernels.withHandle { handle in
            ganymede_server_set_write_callbacks(handle, &callbacks)
        }
        // The server keeps nothing and never calls `release`.
        if set == nil { context.release() }
    }

    /// What the write callbacks reach through `ctx`, retained until the
    /// server's `release`.
    private final class WriteCallbacks: @unchecked Sendable {
        let pending: WriteCallback?
        let wrote: WriteCallback?
        let cancelled: WriteCallback?
        init(pending: WriteCallback?, wrote: WriteCallback?, cancelled: WriteCallback?) {
            self.pending = pending
            self.wrote = wrote
            self.cancelled = cancelled
        }
    }

    /// Shuts down every kernel and stops the server. Blocks until done.
    /// Registered kernels answer the shutdown through the main thread, so
    /// off the main thread a stop is quick; on it, each waits out the
    /// server's shutdown grace.
    func stop() {
        lifecycleLock.withLock {
            if let handle {
                ganymede_server_stop(handle)
                self.handle = nil
                kernels.close()
            }
        }
    }

    deinit {
        stop()
    }
}

/// What a registered kernel is asked to do, on one of the server's threads.
enum KernelEvent: Sendable {
    /// Start kernel `kernel`; `launch` is `{"kernelspec", "cwd", "env"}`,
    /// with the notebook's path in `env.JPY_SESSION_NAME`. `run` names
    /// this start: a restart reuses the id, so `deliver` and `ended` take
    /// the run, and one that has stopped goes nowhere.
    case start(kernel: String, run: Int, launch: String)
    /// A Jupyter message (JSON, buffers as base64) on `channel`.
    case send(kernel: String, channel: String, message: String)
    /// End the kernel now: nothing more may be delivered from this run.
    case stop(kernel: String)
}

/// Where an in-app kernel delivers Jupyter messages and lifecycle updates back
/// to the server that started it: either the embedded server's C ABI
/// (`RegisteredKernels`) or a background server's Unix provider socket
/// (`KernelProviderClient`, #941).
protocol KernelSink: AnyObject, Sendable {
    @discardableResult
    func deliver(_ id: String, run: Int, channel: String, message: String) -> Bool
    func ended(_ id: String, run: Int, reason: String)
}

/// The kernels the app registered with one server, and the way back to it.
///
/// The server's handle is freed at the end of `ganymede_server_stop`, while
/// the main thread may still be delivering a late message. So every call
/// into the server takes `lock`, and goes through only for a kernel the
/// server started and hasn't stopped: the server stops each one before it
/// frees itself, and the stop takes the lock, so no call is under way then.
final class RegisteredKernels: KernelSink, @unchecked Sendable {
    typealias Events = @Sendable (KernelEvent, RegisteredKernels) -> Void

    private let lock = NSLock()
    private var handle: OpaquePointer?
    /// Started and not stopped or ended: each kernel's current run, by id.
    private var live: [String: Int] = [:]
    private var lastRun = 0

    fileprivate func open(_ handle: OpaquePointer) {
        lock.withLock { self.handle = handle }
    }

    /// Runs `body` with the server's handle, under the lock that keeps the
    /// server from being freed meanwhile; nil when the server has stopped.
    fileprivate func withHandle<T>(_ body: (OpaquePointer) -> T) -> T? {
        lock.withLock {
            guard let handle else { return nil }
            return body(handle)
        }
    }

    fileprivate func close() {
        lock.withLock {
            handle = nil
            live = [:]
        }
    }

    /// Whether kernel `id` is running, as far as the server knows.
    func isLive(_ id: String) -> Bool {
        lock.withLock { live[id] != nil }
    }

    /// A message from run `run` of kernel `id`. False when that run isn't
    /// running (it was stopped or restarted, or the server is gone) or the
    /// server couldn't read it.
    ///
    /// The lock is held while the server parses the message, which a
    /// start or stop on the server's threads waits for: it is what keeps
    /// the server from being freed under the call.
    @discardableResult
    func deliver(_ id: String, run: Int, channel: String, message: String) -> Bool {
        lock.withLock {
            guard let handle, live[id] == run else { return false }
            return ganymede_kernel_deliver(handle, id, channel, message) == 0
        }
    }

    /// Run `run` of kernel `id` ended without being asked to: `lost` when
    /// the system ended it (the server restarts it without counting a
    /// crash), anything else a crash. Once per run.
    func ended(_ id: String, run: Int, reason: String) {
        lock.withLock {
            guard let handle, live[id] == run else { return }
            live[id] = nil
            ganymede_kernel_ended(handle, id, reason)
        }
    }

    fileprivate func started(_ id: String) -> Int {
        lock.withLock {
            lastRun += 1
            live[id] = lastRun
            return lastRun
        }
    }

    fileprivate func stopped(_ id: String) {
        lock.withLock { live[id] = nil }
    }

    fileprivate func register(spec: [String: Any], on handle: OpaquePointer, events: @escaping Events) throws {
        let data = try JSONSerialization.data(withJSONObject: spec)
        let json = String(decoding: data, as: UTF8.self)
        let context = Unmanaged.passRetained(Callbacks(kernels: self, events: events))
        var callbacks = GanymedeKernelCallbacks(
            ctx: context.toOpaque(),
            start: { ctx, id, launch in
                guard let ctx, let id, let launch else { return 1 }
                let callbacks = Unmanaged<Callbacks>.fromOpaque(ctx).takeUnretainedValue()
                let kernel = String(cString: id)
                let run = callbacks.kernels.started(kernel)
                callbacks.events(
                    .start(kernel: kernel, run: run, launch: String(cString: launch)), callbacks.kernels)
                return 0
            },
            send: { ctx, id, channel, message in
                guard let ctx, let id, let channel, let message else { return }
                let callbacks = Unmanaged<Callbacks>.fromOpaque(ctx).takeUnretainedValue()
                callbacks.events(
                    .send(kernel: String(cString: id), channel: String(cString: channel),
                          message: String(cString: message)),
                    callbacks.kernels)
            },
            stop: { ctx, id in
                guard let ctx, let id else { return }
                let callbacks = Unmanaged<Callbacks>.fromOpaque(ctx).takeUnretainedValue()
                let kernel = String(cString: id)
                // Before it returns: the server frees itself only after
                // every stop, so nothing reaches it for this kernel after.
                callbacks.kernels.stopped(kernel)
                callbacks.events(.stop(kernel: kernel), callbacks.kernels)
            },
            release: { ctx in
                guard let ctx else { return }
                Unmanaged<Callbacks>.fromOpaque(ctx).release()
            })
        var error: UnsafeMutablePointer<CChar>?
        let failed = lock.withLock { ganymede_kernel_register(handle, json, &callbacks, &error) != 0 }
        if failed {
            // The server keeps nothing and never calls `release`.
            context.release()
            let message = error.map { String(cString: $0) } ?? "the server refused the kernel"
            ganymede_string_free(error)
            throw ServerHost.StartError(message: message)
        }
    }

    /// What the C callbacks reach through `ctx`, retained until `release`.
    private final class Callbacks: @unchecked Sendable {
        let kernels: RegisteredKernels
        let events: Events
        init(kernels: RegisteredKernels, events: @escaping Events) {
            self.kernels = kernels
            self.events = events
        }
    }
}

/// Coalesces concurrent server-liveness probes on iOS (`AppModel.resumeServerIfNeeded()`
/// from `scenePhase == .active` and `AppModel.readyServer()`, #1002, #1035) and skips
/// restarting if a server start was already requested or queued while a probe
/// was awaiting.
@MainActor
final class ServerResumeGate {
    private var inFlight: Task<Void, Never>?

    func resumeIfNeeded(
        serverURL: @MainActor () -> URL?,
        startsRequested: @escaping @MainActor () -> Int,
        isIdle: @escaping @MainActor () -> Bool,
        probe: @escaping @Sendable (URL) async -> Bool,
        restart: @escaping @MainActor () -> Void
    ) async {
        if let existing = inFlight {
            await existing.value
            return
        }
        guard isIdle(), let url = serverURL() else { return }
        let generation = startsRequested()
        let task = Task { @MainActor in
            let alive = await probe(url)
            guard !alive, isIdle(), startsRequested() == generation else { return }
            restart()
        }
        inFlight = task
        await task.value
        if inFlight == task { inFlight = nil }
    }
}
