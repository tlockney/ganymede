import Foundation
import Security

// `device.secrets` (docs/protocol.md, "Secrets"): strings a notebook keeps
// in the keychain, on this device only. Each is a generic password under
// service `ganymede.device.secrets`, account `<notebook path>\0<name>`, so
// a notebook sees only its own; `notebookMoved` re-keys them. There is no
// system permission, so the ledger's prompt (capability `secrets`) is the
// only consent. The app turns it on with `DeviceBridge.addSecrets()`, and
// a Settings screen lists and deletes them through `NotebookSecrets`.

/// Where secrets live, behind a protocol so tests needn't touch the
/// keychain. An account is `<notebook>\0<name>`. Calls are asynchronous so
/// implementations (such as `KeychainSecretStore`) run off the main actor.
public protocol SecretStore: Sendable {
    /// The value, or nil when there is none.
    func read(_ account: String) async throws -> String?
    /// Saves `value`, in place of what the account held.
    func write(_ value: String, to account: String) async throws
    /// Whether there was one to delete.
    func delete(_ account: String) async throws -> Bool
    /// Every account the store holds.
    func accounts() async throws -> [String]
}

/// A secret store that can't be reached now: before the device's first
/// unlock since it started, the keychain refuses. Calls fail
/// `unavailable`.
public struct SecretStoreLocked: Error, Sendable {
    public init() {}
}

/// One notebook's secret, as a Settings screen lists it: never the value.
public struct NotebookSecret: Hashable, Sendable {
    public let notebook: String
    public let name: String
}

/// A FIFO asynchronous lock on the main actor. Operations wait their turn in
/// submission order without blocking the main thread, and instances sharing
/// the same `pendingKey` share one gate (even across separate
/// `UserDefaults(suiteName:)` handles to the same suite) so bridge calls,
/// background renames, and Settings listings cannot interleave.
@MainActor
private final class SerialGate {
    @MainActor
    private final class Waiter {
        var onGrant: (() -> Void)?
        var onCancel: (() -> Void)?
    }

    @MainActor
    private final class QueuedCall {
        var cancelled = false
        var task: Task<Void, Never>?
        let waiter = Waiter()
    }

    private final class WeakGate {
        weak var value: SerialGate?
        init(_ value: SerialGate) { self.value = value }
    }

    private static var registry: [String: WeakGate] = [:]

    static func shared(for pendingKey: String) -> SerialGate {
        registry = registry.filter { $0.value.value != nil }
        if let existing = registry[pendingKey]?.value { return existing }
        let gate = SerialGate()
        registry[pendingKey] = WeakGate(gate)
        return gate
    }

    private var locked = false
    private var waiters: [Waiter] = []
    /// Incremented by `forgetPendingMoves()` so an in-flight `settle` sees
    /// the reset and stops mutating the pending list.
    var generation = 0

    func withLock<T>(_ body: @MainActor () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await body()
    }

    /// Reserves a FIFO slot synchronously on the main actor, then runs `body`
    /// in an uncancelled task once earlier operations finish.
    func enqueueUncancelled(_ body: @escaping @MainActor () async -> Void) {
        if !locked {
            locked = true
            Task { @MainActor in
                defer { self.release() }
                await body()
            }
            return
        }
        let waiter = Waiter()
        waiter.onGrant = {
            Task { @MainActor in
                defer { self.release() }
                await body()
            }
        }
        waiters.append(waiter)
    }

    /// Reserves a FIFO slot synchronously on the main actor and runs `body`
    /// once earlier operations finish, reporting the outcome to `done` unless
    /// cancelled. Cancelling while queued removes the waiter before `body`
    /// runs; cancelling while active cancels the task and suppresses `done`.
    func enqueue(
        _ body: @escaping @MainActor () async throws -> Any,
        done: @escaping @MainActor (Result<Any, Error>) -> Void
    ) -> () -> Void {
        let call = QueuedCall()
        let start: @MainActor () -> Void = {
            if call.cancelled {
                self.release()
                return
            }
            call.task = Task { @MainActor in
                defer { self.release() }
                guard !call.cancelled, !Task.isCancelled else { return }
                do {
                    let value = try await body()
                    guard !call.cancelled, !Task.isCancelled else { return }
                    done(.success(value))
                } catch is CancellationError {
                    return
                } catch {
                    guard !call.cancelled, !Task.isCancelled else { return }
                    done(.failure(error))
                }
            }
        }
        if !locked {
            locked = true
            start()
        } else {
            call.waiter.onGrant = start
            waiters.append(call.waiter)
        }
        return {
            MainActor.assumeIsolated {
                self.cancelQueued(call)
            }
        }
    }

    private func cancelQueued(_ call: QueuedCall) {
        guard !call.cancelled else { return }
        call.cancelled = true
        if call.waiter.onGrant != nil {
            call.waiter.onGrant = nil
            call.waiter.onCancel = nil
            if let index = waiters.firstIndex(where: { $0 === call.waiter }) {
                waiters.remove(at: index)
            }
        }
        call.task?.cancel()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        if !locked {
            locked = true
            return
        }
        let waiter = Waiter()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiter.onGrant = { continuation.resume(returning: ()) }
                waiter.onCancel = { continuation.resume(throwing: CancellationError()) }
                waiters.append(waiter)
            }
        } onCancel: {
            Task { @MainActor in
                self.cancelWaiter(waiter)
            }
        }
    }

    private func cancelWaiter(_ waiter: Waiter) {
        guard let onCancel = waiter.onCancel else { return }
        waiter.onGrant = nil
        waiter.onCancel = nil
        if let index = waiters.firstIndex(where: { $0 === waiter }) {
            waiters.remove(at: index)
        }
        onCancel()
    }

    private func release() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            if let onGrant = next.onGrant {
                next.onGrant = nil
                next.onCancel = nil
                onGrant()
                return
            }
        }
        locked = false
    }
}

/// The secrets notebooks saved. Instances on one store share them, as
/// `FolderGrants` do: each read goes to the store, serialized per `pendingKey`
/// so renames and calls cannot interleave.
@MainActor
public final class NotebookSecrets {
    private let store: SecretStore
    private let defaults: UserDefaults
    private let pendingKey: String
    private let gate: SerialGate

    /// `defaults` keeps renames the keychain couldn't apply yet (it was
    /// locked, or refused), so they survive a relaunch.
    public init(store: SecretStore? = nil, defaults: UserDefaults = .standard, pendingKey: String = "ganymede.device.secrets.pendingMoves") {
        self.store = store ?? KeychainSecretStore()
        self.defaults = defaults
        self.pendingKey = pendingKey
        self.gate = SerialGate.shared(for: pendingKey)
    }

    /// Renames not applied yet, oldest first.
    public var pendingMoves: [(from: String, to: String)] {
        (defaults.array(forKey: pendingKey) as? [[String]] ?? []).compactMap { $0.count == 2 ? ($0[0], $0[1]) : nil }
    }

    private func savePending(_ moves: [(from: String, to: String)]) {
        if moves.isEmpty {
            defaults.removeObject(forKey: pendingKey)
        } else {
            defaults.set(moves.map { [$0.from, $0.to] }, forKey: pendingKey)
        }
    }

    /// Applies the pending renames, in order. Every secrets call does this
    /// first, for its own notebook: it throws when a rename from or to that
    /// notebook's path still can't apply, so a notebook never reads under a
    /// path another's secrets haven't left. A stuck rename blocks only the
    /// two paths it names (and renames chained on them), not every notebook.
    public func settle(for notebook: String? = nil) async throws {
        try await gate.withLock {
            try await self.runUncancelledSettle(for: notebook)
        }
    }

    /// Drops renames that can't apply, for a Settings screen when the
    /// keychain keeps refusing one (not merely locked): the secrets stay
    /// under the old path, where Settings lists them to delete.
    public func forgetPendingMoves() {
        gate.generation += 1
        savePending([])
    }

    static func account(_ notebook: String, _ name: String) -> String { "\(notebook)\0\(name)" }

    static func split(_ account: String) -> NotebookSecret? {
        guard let cut = account.firstIndex(of: "\0") else { return nil }
        return NotebookSecret(notebook: String(account[..<cut]), name: String(account[account.index(after: cut)...]))
    }

    /// Every secret's notebook and name, for a Settings screen. Settles any
    /// pending renames that can apply first (leaving stuck ones in
    /// `pendingMoves`), then lists the store's accounts.
    public func all() async throws -> [NotebookSecret] {
        try await gate.withLock {
            _ = await self.runUncancelledSettle()
            try Task.checkCancellation()
            return try await self.store.accounts()
                .compactMap(Self.split)
                .sorted { ($0.notebook, $0.name) < ($1.notebook, $1.name) }
        }
    }

    /// `notebook`'s names, sorted.
    public func names(for notebook: String) async throws -> [String] {
        try await gate.withLock {
            try await self.namesUnlocked(for: notebook)
        }
    }

    public func value(_ name: String, notebook: String) async throws -> String? {
        try await gate.withLock {
            try await self.valueUnlocked(name, notebook: notebook)
        }
    }

    public func save(_ value: String, name: String, notebook: String) async throws {
        try await gate.withLock {
            try await self.saveUnlocked(value, name: name, notebook: notebook)
        }
    }

    /// Deletes one; whether it was there.
    @discardableResult
    public func delete(_ name: String, notebook: String) async throws -> Bool {
        try await gate.withLock {
            try await self.deleteUnlocked(name, notebook: notebook)
        }
    }

    /// Deletes every one of `notebook`'s secrets.
    public func delete(notebook: String) async throws {
        try await gate.withLock {
            try await self.runUncancelledSettle(for: notebook)
            try Task.checkCancellation()
            for name in try await self.namesUnlocked(for: notebook) {
                try Task.checkCancellation()
                _ = try await self.deleteUnlocked(name, notebook: notebook)
            }
        }
    }

    /// A notebook was renamed or moved: its secrets follow. The rename is
    /// recorded synchronously in `pendingMoves` and applied off the main
    /// actor in FIFO order; if the keychain refuses now (locked before the
    /// first unlock), it stays pending and applies on the next secrets call
    /// or `settle()`, until which those calls fail.
    public func move(from old: String, to new: String) {
        guard old != new else { return }
        savePending(pendingMoves + [(old, new)])
        gate.enqueueUncancelled {
            _ = await self.settlePendingUnlocked()
        }
    }

    /// Reserves a FIFO slot synchronously on the main actor, resolves the
    /// caller's current notebook before and after settling (since a rename or
    /// notebook clear may arrive while queued or mid-settle), settles pending
    /// renames without aborting mid-move on cancellation, and then runs `body`
    /// if still uncancelled.
    func enqueueSettled(
        notebook currentNotebook: @escaping @MainActor () -> String?,
        noNotebookError: @escaping () -> DeviceCallError,
        _ body: @escaping @MainActor (String) async throws -> Any,
        done: @escaping @MainActor (Result<Any, Error>) -> Void
    ) -> () -> Void {
        gate.enqueue({
            while true {
                guard let notebook = currentNotebook() else { throw noNotebookError() }
                let failures = await self.runUncancelledSettle()
                try Task.checkCancellation()
                guard let afterSettle = currentNotebook() else { throw noNotebookError() }
                if let failure = failures[afterSettle] { throw failure }
                if afterSettle != notebook, !self.pendingMoves.isEmpty { continue }
                return try await body(afterSettle)
            }
        }, done: done)
    }

    func namesUnlocked(for notebook: String) async throws -> [String] {
        try await store.accounts().compactMap(Self.split).filter { $0.notebook == notebook }.map(\.name).sorted()
    }

    func valueUnlocked(_ name: String, notebook: String) async throws -> String? {
        try await store.read(Self.account(notebook, name))
    }

    func saveUnlocked(_ value: String, name: String, notebook: String) async throws {
        try await store.write(value, to: Self.account(notebook, name))
    }

    @discardableResult
    func deleteUnlocked(_ name: String, notebook: String) async throws -> Bool {
        try await store.delete(Self.account(notebook, name))
    }

    /// Runs `settlePendingUnlocked` in an uncancelled task so cancelling a
    /// caller never aborts a multi-step rename halfway through `applyUnlocked`.
    @discardableResult
    private func runUncancelledSettle() async -> [String: Error] {
        await Task { @MainActor in
            await self.settlePendingUnlocked()
        }.value
    }

    private func runUncancelledSettle(for notebook: String?) async throws {
        let failures = await runUncancelledSettle()
        if let notebook, let failure = failures[notebook] { throw failure }
    }

    /// Applies pending moves one at a time, removing each from `defaults` as
    /// soon as it succeeds so new moves appended while `applyUnlocked` is
    /// awaiting are preserved. If `forgetPendingMoves()` bumps `gate.generation`
    /// mid-apply, the pre-forget move is discarded without editing `defaults`
    /// and settling restarts under the new generation so any moves queued
    /// afterward still settle before the active caller touches the store.
    @discardableResult
    private func settlePendingUnlocked() async -> [String: Error] {
        var startGeneration = gate.generation
        var cursor = 0
        var blocked: Set<String> = []
        var failures: [String: Error] = [:]
        while true {
            if gate.generation != startGeneration {
                startGeneration = gate.generation
                cursor = 0
                blocked = []
                failures = [:]
            }
            let moves = pendingMoves
            guard cursor < moves.count else { break }
            let move = moves[cursor]
            if blocked.contains(move.from) || blocked.contains(move.to) {
                let cause = failures[move.from] ?? failures[move.to]
                blocked.formUnion([move.from, move.to])
                if let cause {
                    failures[move.from] = failures[move.from] ?? cause
                    failures[move.to] = failures[move.to] ?? cause
                }
                cursor += 1
                continue
            }
            do {
                try await applyUnlocked(from: move.from, to: move.to)
                if gate.generation != startGeneration { continue }
                var current = pendingMoves
                if cursor < current.count, current[cursor].from == move.from, current[cursor].to == move.to {
                    current.remove(at: cursor)
                    savePending(current)
                } else {
                    break
                }
            } catch {
                if gate.generation != startGeneration { continue }
                blocked.formUnion([move.from, move.to])
                failures[move.from] = failures[move.from] ?? error
                failures[move.to] = failures[move.to] ?? error
                cursor += 1
            }
        }
        return failures
    }

    /// One the new path already has keeps the new path's value. Safe to
    /// run again after a failure part way.
    private func applyUnlocked(from old: String, to new: String) async throws {
        guard old != new else { return }
        for name in try await namesUnlocked(for: old) {
            if try await valueUnlocked(name, notebook: new) == nil, let value = try await valueUnlocked(name, notebook: old) {
                try await saveUnlocked(value, name: name, notebook: new)
            }
            _ = try await deleteUnlocked(name, notebook: old)
        }
    }
}

/// The keychain: generic passwords, this device only, readable after the
/// first unlock since it started (so a headless run can read them while
/// the device is locked), never synced. On the Mac the queries use the
/// data protection keychain, where those classes apply. `accessGroup`
/// shares them with the app's extensions; the app and each extension need
/// `keychain-access-groups` with it, or every call fails. All `SecItem*`
/// calls run on a serial background queue off the main actor.
public struct KeychainSecretStore: SecretStore {
    public static let service = "ganymede.device.secrets"
    public let accessGroup: String?

    /// Low-level `SecItem*` entry points, injectable in tests so the store's
    /// background queue, query flags, and error mapping can be verified
    /// without a signed keychain entitlement.
    struct Operations: Sendable {
        let copyMatching: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
        let add: @Sendable (CFDictionary, UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus
        let update: @Sendable (CFDictionary, CFDictionary) -> OSStatus
        let delete: @Sendable (CFDictionary) -> OSStatus

        static let system = Operations(
            copyMatching: { SecItemCopyMatching($0, $1) },
            add: { SecItemAdd($0, $1) },
            update: { SecItemUpdate($0, $1) },
            delete: { SecItemDelete($0) }
        )
    }

    static let queueKey = DispatchSpecificKey<String>()
    static let defaultQueueLabel = "ganymede.device.secrets"

    private static let defaultQueue: DispatchQueue = {
        let queue = DispatchQueue(label: defaultQueueLabel, qos: .userInitiated)
        queue.setSpecific(key: queueKey, value: defaultQueueLabel)
        return queue
    }()
    private let queue: DispatchQueue
    private let ops: Operations

    public init(accessGroup: String? = nil) {
        self.init(accessGroup: accessGroup, queue: Self.defaultQueue, ops: .system)
    }

    init(accessGroup: String? = nil, queue: DispatchQueue = KeychainSecretStore.defaultQueue, ops: Operations = .system) {
        self.accessGroup = accessGroup
        self.queue = queue
        self.ops = ops
    }

    private func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    private func query(_ account: String? = nil) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrSynchronizable as String: false,
        ]
        if let account { query[kSecAttrAccount as String] = account }
        if let accessGroup { query[kSecAttrAccessGroup as String] = accessGroup }
        #if os(macOS)
        query[kSecUseDataProtectionKeychain as String] = true
        #endif
        return query
    }

    private func check(_ status: OSStatus) throws {
        switch status {
        case errSecSuccess: return
        case errSecInteractionNotAllowed: throw SecretStoreLocked()
        default:
            let message = SecCopyErrorMessageString(status, nil) as String? ?? "status \(status)"
            throw DeviceCallError("failed", "the keychain refused: \(message)")
        }
    }

    public func read(_ account: String) async throws -> String? {
        try await run {
            var query = self.query(account)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            let status = self.ops.copyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            try self.check(status)
            guard let data = result as? Data, let value = String(data: data, encoding: .utf8) else {
                throw DeviceCallError("failed", "the keychain item isn't text")
            }
            return value
        }
    }

    public func write(_ value: String, to account: String) async throws {
        try await run {
            let data = Data(value.utf8)
            let status = self.ops.update(self.query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status != errSecItemNotFound { return try self.check(status) }
            var item = self.query(account)
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            try self.check(self.ops.add(item as CFDictionary, nil))
        }
    }

    public func delete(_ account: String) async throws -> Bool {
        try await run {
            let status = self.ops.delete(self.query(account) as CFDictionary)
            if status == errSecItemNotFound { return false }
            try self.check(status)
            return true
        }
    }

    public func accounts() async throws -> [String] {
        try await run {
            var query = self.query()
            query[kSecReturnAttributes as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitAll
            var result: CFTypeRef?
            let status = self.ops.copyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return [] }
            try self.check(status)
            return (result as? [[String: Any]] ?? []).compactMap { $0[kSecAttrAccount as String] as? String }
        }
    }
}

extension DeviceBridge {
    /// The longest secret value, in UTF-8 bytes.
    static let maxSecretBytes = 64 * 1024

    /// Turns on `device.secrets`: `secrets.get`, `set`, `delete` and
    /// `list`, under capability `secrets`, which has no system permission.
    /// `secrets` keeps them; the default is the keychain, which a Settings
    /// screen's `NotebookSecrets()` shares.
    public func addSecrets(_ secrets: NotebookSecrets? = nil) {
        let secrets = secrets ?? NotebookSecrets()
        notebookSecrets = secrets
        addPermission("secrets", LedgerOnlyPermission())
        func run(
            _ method: String,
            _ context: CallContext,
            reply: @escaping MethodReply,
            prepare: () throws -> (@MainActor (String) async throws -> Any)
        ) -> (() -> Void)? {
            let noNotebook = { DeviceCallError("denied", "\(method): the app hasn't said which notebook this kernel runs") }
            let work: @MainActor (String) async throws -> Any
            do {
                guard context.notebook != nil else { throw noNotebook() }
                work = try prepare()
            } catch {
                reply(.failure(error as? DeviceCallError ?? DeviceCallError("failed", "\(method): \(error.localizedDescription)")))
                return nil
            }
            // A rename not applied yet goes first, so no notebook reads
            // under a path another's secrets haven't left. Re-read the
            // kernel's notebook once this call reaches the front of the queue,
            // since a rename may have arrived or the notebook may have been
            // cleared while it waited.
            let owner = context.owner
            return secrets.enqueueSettled(
                notebook: { [weak self] in self?.ledger.notebook(for: owner) },
                noNotebookError: noNotebook,
                work
            ) { result in
                switch result {
                case let .success(value):
                    reply(.success(value))
                case let .failure(error) where error is SecretStoreLocked:
                    reply(.failure(DeviceCallError("unavailable", "\(method): the keychain is locked until the device is first unlocked")))
                case let .failure(error):
                    reply(.failure(error as? DeviceCallError ?? DeviceCallError("failed", "\(method): \(error.localizedDescription)")))
                }
            }
        }
        addMethod("secrets.get", permission: "secrets", check: { _ = try Self.secretName("secrets.get", $0) }, contextHandler: { params, context, reply in
            run("secrets.get", context, reply: reply) {
                let name = try Self.secretName("secrets.get", params)
                return { notebook in
                    let value = try await secrets.valueUnlocked(name, notebook: notebook)
                    return value.map { $0 as Any } ?? NSNull()
                }
            }
        })
        addMethod("secrets.set", permission: "secrets", check: { _ = try Self.secretValue($0) }, contextHandler: { params, context, reply in
            run("secrets.set", context, reply: reply) {
                let name = try Self.secretName("secrets.set", params)
                let value = try Self.secretValue(params)
                return { notebook in
                    try await secrets.saveUnlocked(value, name: name, notebook: notebook)
                    return NSNull()
                }
            }
        })
        addMethod("secrets.delete", permission: "secrets", check: { _ = try Self.secretName("secrets.delete", $0) }, contextHandler: { params, context, reply in
            run("secrets.delete", context, reply: reply) {
                let name = try Self.secretName("secrets.delete", params)
                return { notebook in
                    try await secrets.deleteUnlocked(name, notebook: notebook)
                }
            }
        })
        addMethod("secrets.list", permission: "secrets", contextHandler: { _, context, reply in
            run("secrets.list", context, reply: reply) {
                return { notebook in
                    try await secrets.namesUnlocked(for: notebook)
                }
            }
        })
    }

    static func secretName(_ method: String, _ params: [String: Any]) throws -> String {
        // UTF-16 code units, as the cell's `name.length` counts them.
        guard let name = params["name"] as? String, (1...128).contains(name.utf16.count), !name.contains("\0") else {
            throw DeviceCallError("failed", "\(method) needs a name of 1 to 128 characters, without NUL")
        }
        return name
    }

    /// `secrets.set`'s value, after checking its name.
    static func secretValue(_ params: [String: Any]) throws -> String {
        _ = try secretName("secrets.set", params)
        guard let value = params["value"] as? String else {
            throw DeviceCallError("failed", "secrets.set: the value must be a string")
        }
        guard value.utf8.count <= maxSecretBytes else {
            throw DeviceCallError("failed", "secrets.set: the value is over \(maxSecretBytes) bytes")
        }
        return value
    }
}
