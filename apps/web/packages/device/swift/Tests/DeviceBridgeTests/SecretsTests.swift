@testable import DeviceBridge
import Security
import XCTest

/// Secrets in memory; `locked` makes every call throw as a keychain does
/// before the first unlock.
@MainActor
final class MemorySecretStore: SecretStore {
    var items: [String: String] = [:]
    var locked = false
    /// Writes under this notebook path fail, as a keychain error would.
    var failing: String?

    private func open() throws { if locked { throw SecretStoreLocked() } }

    func read(_ account: String) async throws -> String? {
        try open()
        return items[account]
    }

    func write(_ value: String, to account: String) async throws {
        try open()
        if let failing, account.hasPrefix(failing + "\0") {
            throw DeviceCallError("failed", "the keychain refused")
        }
        items[account] = value
    }

    func delete(_ account: String) async throws -> Bool {
        try open()
        return items.removeValue(forKey: account) != nil
    }

    func accounts() async throws -> [String] {
        try open()
        return Array(items.keys)
    }
}

/// One-shot synchronization gate for deterministic concurrency and
/// cancellation tests without sleeping.
private final class PausePoint: @unchecked Sendable {
    private let lock = NSLock()
    private var arrivedLabel: String?
    private var waiter: CheckedContinuation<String, Never>?
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false

    func pause(label: String) async {
        let notify: CheckedContinuation<String, Never>? = lock.withLock {
            arrivedLabel = label
            let w = waiter
            waiter = nil
            return w
        }
        notify?.resume(returning: label)
        await withCheckedContinuation { continuation in
            let immediate: Bool = lock.withLock {
                if released { return true }
                gate = continuation
                return false
            }
            if immediate { continuation.resume() }
        }
    }

    func waitUntilPaused() async -> String {
        await withCheckedContinuation { continuation in
            let existing: String? = lock.withLock {
                if let arrivedLabel { return arrivedLabel }
                waiter = continuation
                return nil
            }
            if let existing { continuation.resume(returning: existing) }
        }
    }

    func resume() {
        let toResume: CheckedContinuation<Void, Never>? = lock.withLock {
            released = true
            let g = gate
            gate = nil
            return g
        }
        toResume?.resume()
    }
}

/// Off-main-actor secret store with programmable pause points so tests can
/// interleave concurrent bridge calls, renames, and cancellations.
private final class GatedSecretStore: SecretStore, @unchecked Sendable {
    enum Op: String, Equatable, Sendable {
        case read, write, delete, accounts
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "ganymede.device.secrets.test-gated")
    private var items: [String: String]
    private var locked = false
    private var failing: String?
    private var cancellationCheck: (@Sendable (Op, String) -> Bool)?
    private var pauses: [(predicate: @Sendable (Op, String) -> Bool, point: PausePoint)] = []

    init(initial: [String: String] = [:]) {
        self.items = initial
    }

    func snapshot() -> [String: String] { lock.withLock { items } }
    func setRaw(_ value: String, for account: String) { lock.withLock { items[account] = value } }
    func setLocked(_ value: Bool) { lock.withLock { locked = value } }
    func setFailing(_ notebook: String?) { lock.withLock { failing = notebook } }
    func setCancellationCheck(_ predicate: (@Sendable (Op, String) -> Bool)?) {
        lock.withLock { cancellationCheck = predicate }
    }
    private func checkCancellationIfEnabled(op: Op, account: String) throws {
        let shouldCheck = lock.withLock { cancellationCheck?(op, account) ?? false }
        if shouldCheck { try Task.checkCancellation() }
    }

    func pauseOnce(matching predicate: @escaping @Sendable (Op, String) -> Bool) -> PausePoint {
        let point = PausePoint()
        lock.withLock {
            pauses.append((predicate, point))
        }
        return point
    }

    private func takePause(op: Op, account: String) -> PausePoint? {
        lock.withLock {
            guard let index = pauses.firstIndex(where: { $0.predicate(op, account) }) else { return nil }
            return pauses.remove(at: index).point
        }
    }

    private func runOffMain<T: Sendable>(op: Op, account: String, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try checkCancellationIfEnabled(op: op, account: account)
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    func read(_ account: String) async throws -> String? {
        try checkCancellationIfEnabled(op: .read, account: account)
        if let point = takePause(op: .read, account: account) {
            await point.pause(label: "read:\(account)")
        }
        return try await runOffMain(op: .read, account: account) { [self] in
            try lock.withLock {
                if locked { throw SecretStoreLocked() }
                return items[account]
            }
        }
    }

    func write(_ value: String, to account: String) async throws {
        try checkCancellationIfEnabled(op: .write, account: account)
        if let point = takePause(op: .write, account: account) {
            await point.pause(label: "write:\(account)")
        }
        try await runOffMain(op: .write, account: account) { [self] in
            try lock.withLock {
                if locked { throw SecretStoreLocked() }
                if let failing, account.hasPrefix(failing + "\0") {
                    throw DeviceCallError("failed", "the keychain refused")
                }
                items[account] = value
            }
        }
    }

    func delete(_ account: String) async throws -> Bool {
        try checkCancellationIfEnabled(op: .delete, account: account)
        if let point = takePause(op: .delete, account: account) {
            await point.pause(label: "delete:\(account)")
        }
        return try await runOffMain(op: .delete, account: account) { [self] in
            try lock.withLock {
                if locked { throw SecretStoreLocked() }
                return items.removeValue(forKey: account) != nil
            }
        }
    }

    func accounts() async throws -> [String] {
        try checkCancellationIfEnabled(op: .accounts, account: "")
        if let point = takePause(op: .accounts, account: "") {
            await point.pause(label: "accounts")
        }
        return try await runOffMain(op: .accounts, account: "") { [self] in
            try lock.withLock {
                if locked { throw SecretStoreLocked() }
                return Array(items.keys)
            }
        }
    }
}

/// Thread-safe fake backing `KeychainSecretStore.Operations` to verify that
/// `KeychainSecretStore` runs every `SecItem*` call off the main thread,
/// sets the expected query attributes, and propagates every `OSStatus` error.
private final class FakeKeychainBackend: @unchecked Sendable {
    struct QuerySnapshot: Sendable {
        let service: String?
        let accessGroup: String?
        let synchronizable: Bool?
        let accessible: String?
        let dataProtection: Bool?
    }

    private let lock = NSLock()
    private var storage: [String: Data] = [:]
    private var mainThreadFlags: [Bool] = []
    private var queueLabels: [String?] = []
    private var lastAddQuery: QuerySnapshot?
    private var addCount = 0
    private var updateCount = 0
    private var forcedStatus: OSStatus?
    private var forcedAddStatus: OSStatus?

    func snapshotMainThreadFlags() -> [Bool] { lock.withLock { mainThreadFlags } }
    func snapshotQueueLabels() -> [String?] { lock.withLock { queueLabels } }
    func snapshotLastAddQuery() -> QuerySnapshot? { lock.withLock { lastAddQuery } }
    func snapshotAddCount() -> Int { lock.withLock { addCount } }
    func snapshotUpdateCount() -> Int { lock.withLock { updateCount } }
    func setRaw(_ data: Data, for account: String) { lock.withLock { storage[account] = data } }
    func setForcedStatus(_ status: OSStatus?) { lock.withLock { forcedStatus = status } }
    func setForcedAddStatus(_ status: OSStatus?) { lock.withLock { forcedAddStatus = status } }

    private func recordExecutionContextLocked() {
        mainThreadFlags.append(Thread.isMainThread)
        queueLabels.append(DispatchQueue.getSpecific(key: KeychainSecretStore.queueKey))
    }

    var operations: KeychainSecretStore.Operations {
        KeychainSecretStore.Operations(
            copyMatching: { [self] query, result in
                lock.withLock {
                    recordExecutionContextLocked()
                    let dict = query as? [String: Any] ?? [:]
                    if let forcedStatus { return forcedStatus }
                    if let account = dict[kSecAttrAccount as String] as? String {
                        guard let data = storage[account] else { return errSecItemNotFound }
                        result?.pointee = data as CFData
                        return errSecSuccess
                    }
                    guard !storage.isEmpty else { return errSecItemNotFound }
                    let attrs: [[String: Any]] = storage.keys.map { [kSecAttrAccount as String: $0] }
                    result?.pointee = attrs as CFArray
                    return errSecSuccess
                }
            },
            add: { [self] attributes, _ in
                lock.withLock {
                    recordExecutionContextLocked()
                    addCount += 1
                    let dict = attributes as? [String: Any] ?? [:]
                    #if os(macOS)
                    let dataProtection = dict[kSecUseDataProtectionKeychain as String] as? Bool
                    #else
                    let dataProtection: Bool? = nil
                    #endif
                    lastAddQuery = QuerySnapshot(
                        service: dict[kSecAttrService as String] as? String,
                        accessGroup: dict[kSecAttrAccessGroup as String] as? String,
                        synchronizable: dict[kSecAttrSynchronizable as String] as? Bool,
                        accessible: dict[kSecAttrAccessible as String] as? String,
                        dataProtection: dataProtection
                    )
                    if let forcedAddStatus { return forcedAddStatus }
                    if let forcedStatus { return forcedStatus }
                    guard let account = dict[kSecAttrAccount as String] as? String,
                          let data = dict[kSecValueData as String] as? Data
                    else { return errSecParam }
                    if storage[account] != nil { return errSecDuplicateItem }
                    storage[account] = data
                    return errSecSuccess
                }
            },
            update: { [self] query, attributes in
                lock.withLock {
                    recordExecutionContextLocked()
                    updateCount += 1
                    if let forcedStatus { return forcedStatus }
                    let q = query as? [String: Any] ?? [:]
                    let a = attributes as? [String: Any] ?? [:]
                    guard let account = q[kSecAttrAccount as String] as? String,
                          let data = a[kSecValueData as String] as? Data
                    else { return errSecParam }
                    guard storage[account] != nil else { return errSecItemNotFound }
                    storage[account] = data
                    return errSecSuccess
                }
            },
            delete: { [self] query in
                lock.withLock {
                    recordExecutionContextLocked()
                    if let forcedStatus { return forcedStatus }
                    let q = query as? [String: Any] ?? [:]
                    guard let account = q[kSecAttrAccount as String] as? String else { return errSecParam }
                    return storage.removeValue(forKey: account) != nil ? errSecSuccess : errSecItemNotFound
                }
            }
        )
    }
}

/// `device.secrets` (docs/phase-3.md, part 2) against a fake keychain.
@MainActor
final class SecretsTests: XCTestCase {
    private var store: MemorySecretStore!
    private var defaults: UserDefaults!
    private var bridge: DeviceBridge!
    private var nextID = 1

    override func setUp() async throws {
        store = MemorySecretStore()
        defaults = UserDefaults(suiteName: "secrets-\(UUID().uuidString)")
        bridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        bridge.addSecrets(NotebookSecrets(store: store, defaults: defaults))
        for (owner, notebook) in [(1, "/n/A.ipynb"), (2, "/n/B.ipynb")] {
            bridge.setNotebook(notebook, for: owner)
            bridge.ledger.record(.always, notebook: notebook, capability: "secrets")
        }
    }

    private func call(_ method: String, _ params: [String: Any] = [:], owner: Int = 1, on target: DeviceBridge? = nil) async -> [String: Any] {
        let id = nextID
        nextID += 1
        let activeBridge = target ?? bridge!
        return await withCheckedContinuation { done in
            activeBridge.respond(to: ["id": id, "owner": owner, "method": method, "params": params]) { done.resume(returning: $0) }
        }
    }

    private func code(_ reply: [String: Any]?) -> String? {
        (reply?["error"] as? [String: Any])?["code"] as? String
    }

    func testANotebookSetsReadsListsAndDeletes() async {
        let r1 = await call("secrets.get", ["name": "github"])
        XCTAssertTrue(r1["result"] is NSNull)
        let r2 = await call("secrets.set", ["name": "github", "value": "tok"])
        XCTAssertTrue(r2["result"] is NSNull)
        let r3 = await call("secrets.set", ["name": "api", "value": "key"])
        XCTAssertTrue(r3["result"] is NSNull)
        let r4 = await call("secrets.get", ["name": "github"])
        XCTAssertEqual(r4["result"] as? String, "tok")
        let r5 = await call("secrets.list")
        XCTAssertEqual(r5["result"] as? [String], ["api", "github"])
        let r6 = await call("secrets.delete", ["name": "github"])
        XCTAssertEqual(r6["result"] as? Bool, true)
        let r7 = await call("secrets.delete", ["name": "github"])
        XCTAssertEqual(r7["result"] as? Bool, false)
        XCTAssertEqual(store.items, ["/n/A.ipynb\0api": "key"], "keyed by notebook and name")
    }

    func testASecondNotebookCantSeeIt() async {
        _ = await call("secrets.set", ["name": "github", "value": "tok"])
        let r1 = await call("secrets.get", ["name": "github"], owner: 2)
        XCTAssertTrue(r1["result"] is NSNull)
        let r2 = await call("secrets.list", owner: 2)
        XCTAssertEqual(r2["result"] as? [String], [])
        let r3 = await call("secrets.delete", ["name": "github"], owner: 2)
        XCTAssertEqual(r3["result"] as? Bool, false)
        let r4 = await call("secrets.get", ["name": "github"])
        XCTAssertEqual(r4["result"] as? String, "tok")
    }

    func testARenameKeepsThem() async throws {
        _ = await call("secrets.set", ["name": "github", "value": "tok"])
        bridge.notebookMoved(from: "/n/A.ipynb", to: "/n/C.ipynb")
        let got = await call("secrets.get", ["name": "github"])
        XCTAssertEqual(got["result"] as? String, "tok", "the kernel and its kept answer moved too")
        XCTAssertEqual(store.items, ["/n/C.ipynb\0github": "tok"])
        let all = try await NotebookSecrets(store: store, defaults: defaults).all()
        XCTAssertEqual(all, [NotebookSecret(notebook: "/n/C.ipynb", name: "github")])
    }

    func testARenameWhileLockedAppliesOnceUnlocked() async {
        _ = await call("secrets.set", ["name": "github", "value": "tok"])
        store.locked = true
        bridge.notebookMoved(from: "/n/A.ipynb", to: "/n/C.ipynb")
        XCTAssertEqual(NotebookSecrets(store: store, defaults: defaults).pendingMoves.map { $0.to }, ["/n/C.ipynb"], "kept, even across a relaunch")
        // A new notebook saved at the old path, granted secrets.
        bridge.setNotebook("/n/A.ipynb", for: 3)
        bridge.ledger.record(.always, notebook: "/n/A.ipynb", capability: "secrets")
        let lockedReply = await call("secrets.get", ["name": "github"], owner: 3)
        XCTAssertEqual(code(lockedReply), "unavailable", "still locked")
        store.locked = false
        let oldPathReply = await call("secrets.get", ["name": "github"], owner: 3)
        XCTAssertTrue(oldPathReply["result"] is NSNull, "the rename applied first")
        let movedReply = await call("secrets.get", ["name": "github"])
        XCTAssertEqual(movedReply["result"] as? String, "tok")
        XCTAssertTrue(NotebookSecrets(store: store, defaults: defaults).pendingMoves.isEmpty)
    }

    func testAStuckRenameBlocksOnlyItsPaths() async throws {
        _ = await call("secrets.set", ["name": "github", "value": "tok"])
        _ = await call("secrets.set", ["name": "b", "value": "2"], owner: 2)
        store.locked = true
        bridge.notebookMoved(from: "/n/A.ipynb", to: "/n/C.ipynb")
        store.locked = false
        store.failing = "/n/C.ipynb"
        let failedReply = await call("secrets.get", ["name": "github"])
        XCTAssertEqual(code(failedReply), "failed", "the moved notebook waits")
        let otherReply = await call("secrets.get", ["name": "b"], owner: 2)
        XCTAssertEqual(otherReply["result"] as? String, "2", "another notebook doesn't")
        let settings = NotebookSecrets(store: store, defaults: defaults)
        settings.forgetPendingMoves()
        XCTAssertTrue(settings.pendingMoves.isEmpty)
        let all = try await settings.all()
        XCTAssertEqual(all.map(\.notebook), ["/n/A.ipynb", "/n/B.ipynb"], "left where Settings can delete it")
    }

    func testALedgerDenyRejectsDenied() async {
        bridge.ledger.record(.deny, notebook: "/n/A.ipynb", capability: "secrets")
        let r1 = await call("secrets.set", ["name": "github", "value": "tok"])
        XCTAssertEqual(code(r1), "denied")
        let r2 = await call("secrets.list")
        XCTAssertEqual(code(r2), "denied")
        XCTAssertTrue(store.items.isEmpty)
        let r3 = await call("secrets.authorizationStatus")
        XCTAssertEqual(r3["result"] as? String, "denied")
    }

    func testALockedKeychainIsUnavailable() async {
        store.locked = true
        let reply = await call("secrets.get", ["name": "github"])
        XCTAssertEqual(code(reply), "unavailable")
        do {
            _ = try await NotebookSecrets(store: store, defaults: defaults).all()
            XCTFail("expected SecretStoreLocked to propagate from all()")
        } catch is SecretStoreLocked {
            // Expected: never swallow keychain lock errors.
        } catch {
            XCTFail("unexpected error: \(error)")
        }
    }

    func testBadNamesAndValuesFail() async {
        let r1 = await call("secrets.get", ["name": ""])
        XCTAssertEqual(code(r1), "failed")
        let r2 = await call("secrets.get", ["name": String(repeating: "x", count: 129)])
        XCTAssertEqual(code(r2), "failed")
        let r3 = await call("secrets.get", ["name": "a\0b"])
        XCTAssertEqual(code(r3), "failed")
        let r4 = await call("secrets.set", ["name": "a", "value": 1])
        XCTAssertEqual(code(r4), "failed")
        let r5 = await call("secrets.set", ["name": "a", "value": String(repeating: "é", count: 32 * 1024 + 1)])
        XCTAssertEqual(code(r5), "failed")
        XCTAssertTrue(store.items.isEmpty)
        let r6 = await call("secrets.set", ["name": "a", "value": String(repeating: "x", count: 64 * 1024)])
        XCTAssertTrue(r6["result"] is NSNull)
    }

    func testSettingsDeletesANotebooksSecrets() async throws {
        _ = await call("secrets.set", ["name": "a", "value": "1"])
        _ = await call("secrets.set", ["name": "b", "value": "2"])
        _ = await call("secrets.set", ["name": "a", "value": "3"], owner: 2)
        let settings = NotebookSecrets(store: store, defaults: defaults)
        try await settings.delete(notebook: "/n/A.ipynb")
        let remaining = try await settings.all()
        XCTAssertEqual(remaining, [NotebookSecret(notebook: "/n/B.ipynb", name: "a")])
    }

    /// Proves `KeychainSecretStore` runs every `SecItem*` call on its
    /// background serial queue (`!Thread.isMainThread`), both directly and
    /// through `DeviceBridge.addSecrets`, and sets the expected query flags.
    func testKeychainSecretStoreRunsOffMainThread() async throws {
        let backend = FakeKeychainBackend()
        let keychain = KeychainSecretStore(accessGroup: "TEAM.ganymede.device", ops: backend.operations)
        let suite = UserDefaults(suiteName: "secrets-kc-\(UUID().uuidString)")!
        let kcBridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        kcBridge.addSecrets(NotebookSecrets(store: keychain, defaults: suite))
        kcBridge.setNotebook("/n/A.ipynb", for: 1)
        kcBridge.ledger.record(.always, notebook: "/n/A.ipynb", capability: "secrets")

        XCTAssertTrue(Thread.isMainThread, "test runs on the main actor")

        // Missing read / accounts / delete
        let missing = try await keychain.read("/n/A.ipynb\0missing")
        XCTAssertNil(missing)
        let emptyAccounts = try await keychain.accounts()
        XCTAssertEqual(emptyAccounts, [])
        let missingDelete = try await keychain.delete("/n/A.ipynb\0missing")
        XCTAssertFalse(missingDelete)

        // Write via bridge (SecItemUpdate -> errSecItemNotFound -> SecItemAdd),
        // update via bridge (SecItemUpdate -> errSecSuccess), read, list, delete.
        let set1 = await call("secrets.set", ["name": "github", "value": "v1"], on: kcBridge)
        XCTAssertTrue(set1["result"] is NSNull)
        XCTAssertEqual(backend.snapshotUpdateCount(), 1)
        XCTAssertEqual(backend.snapshotAddCount(), 1)

        let query = try XCTUnwrap(backend.snapshotLastAddQuery())
        XCTAssertEqual(query.service, KeychainSecretStore.service)
        XCTAssertEqual(query.accessGroup, "TEAM.ganymede.device")
        XCTAssertEqual(query.synchronizable, false)
        XCTAssertEqual(query.accessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        #if os(macOS)
        XCTAssertEqual(query.dataProtection, true)
        #endif

        let set2 = await call("secrets.set", ["name": "github", "value": "v2"], on: kcBridge)
        XCTAssertTrue(set2["result"] is NSNull)
        XCTAssertEqual(backend.snapshotUpdateCount(), 2)
        XCTAssertEqual(backend.snapshotAddCount(), 1, "update succeeded without calling add")

        let got = await call("secrets.get", ["name": "github"], on: kcBridge)
        XCTAssertEqual(got["result"] as? String, "v2")

        let listed = await call("secrets.list", on: kcBridge)
        XCTAssertEqual(listed["result"] as? [String], ["github"])

        let deleted = await call("secrets.delete", ["name": "github"], on: kcBridge)
        XCTAssertEqual(deleted["result"] as? Bool, true)

        let flags = backend.snapshotMainThreadFlags()
        let queueLabels = backend.snapshotQueueLabels()
        XCTAssertGreaterThanOrEqual(flags.count, 8, "every SecItem* call was recorded")
        XCTAssertTrue(flags.allSatisfy { !$0 }, "every SecItem* call must run off the main thread, got: \(flags)")
        XCTAssertTrue(
            queueLabels.allSatisfy { $0 == KeychainSecretStore.defaultQueueLabel },
            "every SecItem* call must execute on KeychainSecretStore's dedicated DispatchQueue, got: \(queueLabels)")
    }

    /// Proves two separate `KeychainSecretStore` instances serialize their
    /// `SecItemUpdate` + `SecItemAdd` calls through the shared serial
    /// `defaultQueue` (failing if `queue.async` is removed or `defaultQueue`
    /// is made concurrent).
    func testKeychainSecretStoreSerializesConcurrentCallsAcrossInstances() async throws {
        final class SerialProbe: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [String: Data] = [:]
            private var active = 0
            private var maxActive = 0
            private var addCount = 0
            private var events: [String] = []
            private var queueLabels: [String?] = []
            private var mainFlags: [Bool] = []
            private var s2Entered = false
            private var s1EnteredContinuation: CheckedContinuation<Void, Never>?
            private var s1HasEntered = false
            private let allowS1Finish = DispatchSemaphore(value: 0)

            func waitForS1UpdateEntry() async {
                await withCheckedContinuation { continuation in
                    let immediate: Bool = lock.withLock {
                        if s1HasEntered { return true }
                        s1EnteredContinuation = continuation
                        return false
                    }
                    if immediate { continuation.resume() }
                }
            }

            func releaseS1Update() { allowS1Finish.signal() }
            func didS2Enter() -> Bool { lock.withLock { s2Entered } }
            func snapshot() -> (events: [String], maxActive: Int, addCount: Int, value: String?, queueLabels: [String?], mainFlags: [Bool]) {
                lock.withLock {
                    let value = storage["/n/A.ipynb\0shared"].flatMap { String(data: $0, encoding: .utf8) }
                    return (events, maxActive, addCount, value, queueLabels, mainFlags)
                }
            }

            func operations(tag: String, blockFirstUpdate: Bool) -> KeychainSecretStore.Operations {
                KeychainSecretStore.Operations(
                    copyMatching: { _, _ in errSecItemNotFound },
                    add: { [self] attributes, _ in
                        lock.withLock {
                            active += 1
                            maxActive = max(maxActive, active)
                            queueLabels.append(DispatchQueue.getSpecific(key: KeychainSecretStore.queueKey))
                            mainFlags.append(Thread.isMainThread)
                            events.append("\(tag):add")
                            addCount += 1
                            let dict = attributes as? [String: Any] ?? [:]
                            let status: OSStatus
                            if let account = dict[kSecAttrAccount as String] as? String,
                               let data = dict[kSecValueData as String] as? Data {
                                if storage[account] != nil {
                                    status = errSecDuplicateItem
                                } else {
                                    storage[account] = data
                                    status = errSecSuccess
                                }
                            } else {
                                status = errSecParam
                            }
                            active -= 1
                            return status
                        }
                    },
                    update: { [self] query, attributes in
                        let notify: CheckedContinuation<Void, Never>? = lock.withLock {
                            active += 1
                            maxActive = max(maxActive, active)
                            queueLabels.append(DispatchQueue.getSpecific(key: KeychainSecretStore.queueKey))
                            mainFlags.append(Thread.isMainThread)
                            events.append("\(tag):update-start")
                            if tag == "s2" { s2Entered = true }
                            guard blockFirstUpdate else { return nil }
                            s1HasEntered = true
                            let c = s1EnteredContinuation
                            s1EnteredContinuation = nil
                            return c
                        }
                        notify?.resume()
                        if blockFirstUpdate {
                            _ = allowS1Finish.wait(timeout: .now() + .seconds(5))
                        }
                        return lock.withLock {
                            events.append("\(tag):update-end")
                            let q = query as? [String: Any] ?? [:]
                            let a = attributes as? [String: Any] ?? [:]
                            let status: OSStatus
                            if let account = q[kSecAttrAccount as String] as? String,
                               let data = a[kSecValueData as String] as? Data {
                                if storage[account] == nil {
                                    status = errSecItemNotFound
                                } else {
                                    storage[account] = data
                                    status = errSecSuccess
                                }
                            } else {
                                status = errSecParam
                            }
                            active -= 1
                            return status
                        }
                    },
                    delete: { _ in errSecItemNotFound }
                )
            }
        }

        let probe = SerialProbe()
        let store1 = KeychainSecretStore(ops: probe.operations(tag: "s1", blockFirstUpdate: true))
        let store2 = KeychainSecretStore(ops: probe.operations(tag: "s2", blockFirstUpdate: false))

        let t1 = Task.detached { try await store1.write("v1", to: "/n/A.ipynb\0shared") }
        await probe.waitForS1UpdateEntry()

        let t2 = Task.detached { try await store2.write("v2", to: "/n/A.ipynb\0shared") }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(probe.didS2Enter(), "store2 must wait on the shared serial queue while store1 is mid-write")

        probe.releaseS1Update()
        try await t1.value
        try await t2.value

        let result = probe.snapshot()
        XCTAssertEqual(result.maxActive, 1, "no SecItem* overlap across KeychainSecretStore instances")
        XCTAssertEqual(result.addCount, 1, "store1 added; store2 then updated without racing SecItemAdd")
        XCTAssertEqual(result.events, ["s1:update-start", "s1:update-end", "s1:add", "s2:update-start", "s2:update-end"])
        XCTAssertEqual(result.value, "v2")
        XCTAssertTrue(result.mainFlags.allSatisfy { !$0 })
        XCTAssertTrue(result.queueLabels.allSatisfy { $0 == KeychainSecretStore.defaultQueueLabel })
    }

    /// Proves every Security framework error propagates cleanly and is never
    /// swallowed (`errSecInteractionNotAllowed` -> `SecretStoreLocked` ->
    /// `unavailable`; other statuses and non-UTF-8 data -> `failed`).
    func testKeychainSecretStorePropagatesErrorsWithoutSwallowing() async {
        let backend = FakeKeychainBackend()
        let keychain = KeychainSecretStore(ops: backend.operations)
        let suite = UserDefaults(suiteName: "secrets-err-\(UUID().uuidString)")!
        let secrets = NotebookSecrets(store: keychain, defaults: suite)
        let kcBridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        kcBridge.addSecrets(secrets)
        kcBridge.setNotebook("/n/A.ipynb", for: 1)
        kcBridge.ledger.record(.always, notebook: "/n/A.ipynb", capability: "secrets")

        // errSecInteractionNotAllowed -> SecretStoreLocked -> unavailable
        backend.setForcedStatus(errSecInteractionNotAllowed)
        let lockedGet = await call("secrets.get", ["name": "k"], on: kcBridge)
        XCTAssertEqual(code(lockedGet), "unavailable")
        let lockedSet = await call("secrets.set", ["name": "k", "value": "v"], on: kcBridge)
        XCTAssertEqual(code(lockedSet), "unavailable")
        XCTAssertEqual(backend.snapshotAddCount(), 0, "update error must not fall through to SecItemAdd")
        let lockedDelete = await call("secrets.delete", ["name": "k"], on: kcBridge)
        XCTAssertEqual(code(lockedDelete), "unavailable")
        let lockedList = await call("secrets.list", on: kcBridge)
        XCTAssertEqual(code(lockedList), "unavailable")
        do {
            _ = try await secrets.all()
            XCTFail("expected SecretStoreLocked from all()")
        } catch is SecretStoreLocked {
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        // Other Security framework error -> DeviceCallError("failed", ...)
        backend.setForcedStatus(errSecAuthFailed)
        let failedGet = await call("secrets.get", ["name": "k"], on: kcBridge)
        XCTAssertEqual(code(failedGet), "failed")
        let failedSet = await call("secrets.set", ["name": "k", "value": "v"], on: kcBridge)
        XCTAssertEqual(code(failedSet), "failed")
        XCTAssertEqual(backend.snapshotAddCount(), 0, "non-not-found update error must not fall through to SecItemAdd")
        do {
            _ = try await secrets.all()
            XCTFail("expected DeviceCallError from all()")
        } catch let error as DeviceCallError {
            XCTAssertEqual(error.code, "failed")
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        // SecItemAdd error propagates after SecItemUpdate returns errSecItemNotFound
        backend.setForcedStatus(nil)
        backend.setForcedAddStatus(errSecAuthFailed)
        let failedAdd = await call("secrets.set", ["name": "k", "value": "v"], on: kcBridge)
        XCTAssertEqual(code(failedAdd), "failed")
        XCTAssertEqual(backend.snapshotAddCount(), 1)

        // Non-UTF-8 data -> failed
        backend.setForcedAddStatus(nil)
        backend.setRaw(Data([0xFF, 0xFE]), for: "/n/A.ipynb\0bad")
        let badText = await call("secrets.get", ["name": "bad"], on: kcBridge)
        XCTAssertEqual(code(badText), "failed")

        let flags = backend.snapshotMainThreadFlags()
        XCTAssertTrue(flags.allSatisfy { !$0 }, "all error-path SecItem* calls ran off the main thread")
    }

    /// Verifies FIFO serialization across concurrent `set`/`get`/`list`,
    /// overlapping `notebookMoved` renames (preserving appended `pendingMoves`),
    /// and a second `NotebookSecrets` instance sharing the same `UserDefaults`.
    func testConcurrentOperationsAndMovesPreserveOrderingAndPendingMoves() async throws {
        let gated = GatedSecretStore(initial: ["/n/B.ipynb\0other": "2"])
        let suite = UserDefaults(suiteName: "secrets-order-\(UUID().uuidString)")!
        let bridgeSecrets = NotebookSecrets(store: gated, defaults: suite)
        let gatedBridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        gatedBridge.addSecrets(bridgeSecrets)
        for (owner, notebook) in [(1, "/n/A.ipynb"), (2, "/n/B.ipynb")] {
            gatedBridge.setNotebook(notebook, for: owner)
            gatedBridge.ledger.record(.always, notebook: notebook, capability: "secrets")
        }

        // Part 1: Pause `set` on A, queue `notebookMoved(A -> C)` and `get` on C behind it.
        let writePause = gated.pauseOnce { op, account in op == .write && account == "/n/A.ipynb\0github" }
        var setReply: [String: Any]?
        var getCReply: [String: Any]?
        let getCDone = expectation(description: "get on C")

        gatedBridge.respond(to: ["id": 10, "owner": 1, "method": "secrets.set", "params": ["name": "github", "value": "tok"]]) { setReply = $0 }
        let pausedAt = await writePause.waitUntilPaused()
        XCTAssertEqual(pausedAt, "write:/n/A.ipynb\0github")

        gatedBridge.notebookMoved(from: "/n/A.ipynb", to: "/n/C.ipynb")
        gatedBridge.respond(to: ["id": 11, "owner": 1, "method": "secrets.get", "params": ["name": "github"]]) {
            getCReply = $0
            getCDone.fulfill()
        }
        XCTAssertNil(getCReply, "get must wait for the in-flight write and rename")

        writePause.resume()
        await fulfillment(of: [getCDone], timeout: 5)
        XCTAssertTrue(setReply?["result"] is NSNull)
        XCTAssertEqual(getCReply?["result"] as? String, "tok", "write on A finished before rename A -> C, then get read C")

        // Part 2: Pause a rename `C -> D` mid-apply, then append `D -> E` and `B -> F`
        // while `C -> D` is actively settling, and queue bridge reads + a second
        // `NotebookSecrets` instance's `all()` concurrently.
        let movePause = gated.pauseOnce { op, account in op == .write && account == "/n/D.ipynb\0github" }
        gatedBridge.notebookMoved(from: "/n/C.ipynb", to: "/n/D.ipynb")
        let pausedMove = await movePause.waitUntilPaused()
        XCTAssertEqual(pausedMove, "write:/n/D.ipynb\0github")

        gatedBridge.notebookMoved(from: "/n/D.ipynb", to: "/n/E.ipynb")
        gatedBridge.notebookMoved(from: "/n/B.ipynb", to: "/n/F.ipynb")
        XCTAssertEqual(bridgeSecrets.pendingMoves.map(\.to), ["/n/D.ipynb", "/n/E.ipynb", "/n/F.ipynb"])

        var listEReply: [String: Any]?
        var getFReply: [String: Any]?
        let listEDone = expectation(description: "list on E")
        let getFDone = expectation(description: "get on F")
        gatedBridge.respond(to: ["id": 12, "owner": 1, "method": "secrets.list", "params": [:]]) {
            listEReply = $0
            listEDone.fulfill()
        }
        gatedBridge.respond(to: ["id": 13, "owner": 2, "method": "secrets.get", "params": ["name": "other"]]) {
            getFReply = $0
            getFDone.fulfill()
        }
        let settingsTask = Task { @MainActor in
            try await NotebookSecrets(store: gated, defaults: suite).all()
        }

        movePause.resume()
        await fulfillment(of: [listEDone, getFDone], timeout: 5)
        let settingsAll = try await settingsTask.value

        XCTAssertEqual(listEReply?["result"] as? [String], ["github"])
        XCTAssertEqual(getFReply?["result"] as? String, "2")
        XCTAssertEqual(settingsAll, [
            NotebookSecret(notebook: "/n/E.ipynb", name: "github"),
            NotebookSecret(notebook: "/n/F.ipynb", name: "other"),
        ])
        XCTAssertEqual(gated.snapshot(), [
            "/n/E.ipynb\0github": "tok",
            "/n/F.ipynb\0other": "2",
        ])
        XCTAssertTrue(bridgeSecrets.pendingMoves.isEmpty, "every chained and appended move applied and cleared")
    }

    /// Covers cancellation of bridge calls in all three windows:
    /// 1. Cancelled while queued behind an earlier call (never touches store).
    /// 2. Cancelled while its own store call is in-flight (single cancelled reply, gate released).
    /// 3. Cancelled halfway through a multi-step rename settle (rename finishes cleanly,
    ///    cancelled write is skipped, single cancelled reply).
    func testCancellingQueuedAndInFlightBridgeCalls() async throws {
        let gated = GatedSecretStore(initial: [
            "/n/A.ipynb\0first": "1",
            "/n/A.ipynb\0second": "2",
        ])
        let suite = UserDefaults(suiteName: "secrets-cancel-\(UUID().uuidString)")!
        let gatedBridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        gatedBridge.addSecrets(NotebookSecrets(store: gated, defaults: suite))
        gatedBridge.setNotebook("/n/A.ipynb", for: 1)
        gatedBridge.ledger.record(.always, notebook: "/n/A.ipynb", capability: "secrets")

        // 1. Cancel a queued `secrets.set` while an earlier `secrets.get` is paused.
        let readPause = gated.pauseOnce { op, account in op == .read && account == "/n/A.ipynb\0first" }
        var firstReplies: [[String: Any]] = []
        var queuedReplies: [[String: Any]] = []
        let firstDone = expectation(description: "first get")
        gatedBridge.respond(to: ["id": 100, "owner": 1, "method": "secrets.get", "params": ["name": "first"]]) {
            firstReplies.append($0)
            firstDone.fulfill()
        }
        _ = await readPause.waitUntilPaused()

        gatedBridge.respond(to: ["id": 101, "owner": 1, "method": "secrets.set", "params": ["name": "cancelled", "value": "no"]]) {
            queuedReplies.append($0)
        }
        _ = gatedBridge.handle(["cancel": true, "id": 101])
        XCTAssertEqual(queuedReplies.count, 1)
        XCTAssertEqual(code(queuedReplies.first), "cancelled")

        readPause.resume()
        await fulfillment(of: [firstDone], timeout: 5)
        XCTAssertEqual(firstReplies.count, 1)
        XCTAssertEqual(firstReplies.first?["result"] as? String, "1")
        XCTAssertNil(gated.snapshot()["/n/A.ipynb\0cancelled"], "cancelled queued write must never run")
        XCTAssertEqual(queuedReplies.count, 1, "reply must never be called twice")

        // 2. Cancel an active in-flight `secrets.get` while suspended on the store.
        let inflightPause = gated.pauseOnce { op, account in op == .read && account == "/n/A.ipynb\0second" }
        var inflightReplies: [[String: Any]] = []
        gatedBridge.respond(to: ["id": 102, "owner": 1, "method": "secrets.get", "params": ["name": "second"]]) {
            inflightReplies.append($0)
        }
        _ = await inflightPause.waitUntilPaused()
        _ = gatedBridge.handle(["cancel": true, "id": 102])
        XCTAssertEqual(inflightReplies.count, 1)
        XCTAssertEqual(code(inflightReplies.first), "cancelled")
        inflightPause.resume()

        // A follow-up call proves the gate was released cleanly and the
        // finished store call did not double-reply call 102.
        let followUp = await call("secrets.get", ["name": "second"], on: gatedBridge)
        XCTAssertEqual(followUp["result"] as? String, "2")
        XCTAssertEqual(inflightReplies.count, 1, "in-flight cancel must not double-reply after store completes")

        // 3. Cancel a `secrets.set` mid-`settle` of a multi-secret rename:
        //    Observe `Task.checkCancellation()` on settle's operations (`first`,
        //    `second`, `accounts`), NOT on call 103's own `third` write (which
        //    mirrors `KeychainSecretStore` ignoring `Task.isCancelled`).
        //    Then synchronize via a non-settling `NotebookSecrets.names(for:)`
        //    so neither removing `runUncancelledSettle`'s uncancelled `Task`
        //    wrapper nor removing `try Task.checkCancellation()` in
        //    `enqueueSettled` can be masked.
        gated.setLocked(true)
        gatedBridge.notebookMoved(from: "/n/A.ipynb", to: "/n/C.ipynb")
        // Wait for move's failed settle to release the gate by observing a locked call.
        let stillLocked = await call("secrets.list", on: gatedBridge)
        XCTAssertEqual(code(stillLocked), "unavailable")
        gated.setLocked(false)
        gated.setCancellationCheck { _, account in
            !account.hasSuffix("\0third")
        }

        let midSettlePause = gated.pauseOnce { op, account in op == .write && account == "/n/C.ipynb\0first" }
        var midSettleReplies: [[String: Any]] = []
        gatedBridge.respond(to: ["id": 103, "owner": 1, "method": "secrets.set", "params": ["name": "third", "value": "nope"]]) {
            midSettleReplies.append($0)
        }
        _ = await midSettlePause.waitUntilPaused()
        _ = gatedBridge.handle(["cancel": true, "id": 103])
        XCTAssertEqual(midSettleReplies.count, 1)
        XCTAssertEqual(code(midSettleReplies.first), "cancelled")
        midSettlePause.resume()

        // Non-settling read waits for call 103 to release the SerialGate
        // without running a fresh `settlePendingUnlocked()`.
        let direct = NotebookSecrets(store: gated, defaults: suite)
        let movedNames = try await direct.names(for: "/n/C.ipynb")
        XCTAssertEqual(movedNames, ["first", "second"], "call 103's own uncancelled settle moved both secrets and skipped cancelled write")
        XCTAssertEqual(gated.snapshot(), [
            "/n/C.ipynb\0first": "1",
            "/n/C.ipynb\0second": "2",
        ])
        XCTAssertTrue(direct.pendingMoves.isEmpty, "rename completed and cleared without needing a subsequent settle")
        XCTAssertEqual(midSettleReplies.count, 1)
    }

    /// Calling `forgetPendingMoves()` and queuing a new move while an active
    /// caller is mid-settle (on a failing pre-forget move) must discard the
    /// forgotten move and settle the newly-queued move BEFORE the active
    /// caller touches the store (e.g. `delete(notebook:)`).
    func testForgetPendingMovesDuringFailingSettleStillSettlesNewMoveForActiveCaller() async throws {
        let gated = GatedSecretStore(initial: [
            "/n/A.ipynb\0a": "1",
            "/n/B.ipynb\0b": "2",
        ])
        let suite = UserDefaults(suiteName: "secrets-forget-fail-\(UUID().uuidString)")!
        let secrets = NotebookSecrets(store: gated, defaults: suite)

        gated.setLocked(true)
        secrets.move(from: "/n/A.ipynb", to: "/n/C.ipynb")
        try await secrets.settle()
        gated.setLocked(false)
        gated.setFailing("/n/C.ipynb")

        let failPause = gated.pauseOnce { op, account in op == .write && account == "/n/C.ipynb\0a" }
        let deleteTask = Task { @MainActor in
            try await secrets.delete(notebook: "/n/D.ipynb")
        }
        _ = await failPause.waitUntilPaused()

        secrets.forgetPendingMoves()
        XCTAssertTrue(secrets.pendingMoves.isEmpty)
        secrets.move(from: "/n/B.ipynb", to: "/n/D.ipynb")

        failPause.resume()
        try await deleteTask.value

        let all = try await secrets.all()
        XCTAssertEqual(all, [NotebookSecret(notebook: "/n/A.ipynb", name: "a")], "B -> D settled before delete(notebook: D) ran")
        XCTAssertTrue(secrets.pendingMoves.isEmpty)
    }

    /// Calling `forgetPendingMoves()` and re-queuing `(A -> C)` while an
    /// earlier `applyUnlocked(A -> C)` is about to succeed must NOT drop the
    /// newly re-queued move; `settle` restarts under the new generation so
    /// secrets present after `forgetPendingMoves()` are moved too.
    func testForgetPendingMovesDuringSucceedingSettleRestartsForRequeuedMove() async throws {
        let gated = GatedSecretStore(initial: ["/n/A.ipynb\0first": "1"])
        let suite = UserDefaults(suiteName: "secrets-forget-ok-\(UUID().uuidString)")!
        let secrets = NotebookSecrets(store: gated, defaults: suite)

        gated.setLocked(true)
        secrets.move(from: "/n/A.ipynb", to: "/n/C.ipynb")
        try await secrets.settle()
        gated.setLocked(false)

        let writePause = gated.pauseOnce { op, account in op == .write && account == "/n/C.ipynb\0first" }
        let settleTask = Task { @MainActor in
            try await secrets.settle(for: "/n/C.ipynb")
        }
        _ = await writePause.waitUntilPaused()

        secrets.forgetPendingMoves()
        gated.setRaw("2", for: "/n/A.ipynb\0fresh")
        secrets.move(from: "/n/A.ipynb", to: "/n/C.ipynb")

        writePause.resume()
        try await settleTask.value

        XCTAssertEqual(gated.snapshot(), [
            "/n/C.ipynb\0first": "1",
            "/n/C.ipynb\0fresh": "2",
        ], "re-queued A -> C ran again under the new generation")
        XCTAssertTrue(secrets.pendingMoves.isEmpty)
    }

    /// Two `NotebookSecrets` instances created via separate
    /// `UserDefaults(suiteName:)` handles pointing at the same App Group suite
    /// must share one `SerialGate` and one `generation` counter.
    func testSeparateUserDefaultsHandlesForSameSuiteShareGateAndGeneration() async throws {
        let suiteName = "secrets-two-handles-\(UUID().uuidString)"
        let d1 = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        let d2 = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        XCTAssertNotEqual(ObjectIdentifier(d1), ObjectIdentifier(d2), "UserDefaults(suiteName:) allocates distinct objects")

        let gated = GatedSecretStore(initial: [
            "/n/A.ipynb\0k": "v1",
            "/n/B.ipynb\0b": "2",
        ])
        let s1 = NotebookSecrets(store: gated, defaults: d1)
        let s2 = NotebookSecrets(store: gated, defaults: d2)

        // 1. Serialization across distinct UserDefaults handles.
        let savePause = gated.pauseOnce { op, account in op == .write && account == "/n/A.ipynb\0k" }
        let saveTask = Task { @MainActor in try await s1.save("v2", name: "k", notebook: "/n/A.ipynb") }
        _ = await savePause.waitUntilPaused()

        var readFinished = false
        let readTask = Task { @MainActor in
            let value = try await s2.value("k", notebook: "/n/A.ipynb")
            readFinished = true
            return value
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertFalse(readFinished, "s2.value must wait behind s1.save on the shared gate")
        savePause.resume()

        try await saveTask.value
        let readValue = try await readTask.value
        XCTAssertEqual(readValue, "v2", "s2 waited for s1's paused write instead of reading stale v1")

        // 2. Shared `generation` counter when `s2.forgetPendingMoves()` runs while `s1` is mid-settle.
        gated.setLocked(true)
        s1.move(from: "/n/A.ipynb", to: "/n/C.ipynb")
        try await s1.settle()
        gated.setLocked(false)
        gated.setFailing("/n/C.ipynb")

        let settlePause = gated.pauseOnce { op, account in op == .write && account == "/n/C.ipynb\0k" }
        let deleteTask = Task { @MainActor in try await s1.delete(notebook: "/n/D.ipynb") }
        _ = await settlePause.waitUntilPaused()

        s2.forgetPendingMoves()
        s2.move(from: "/n/B.ipynb", to: "/n/D.ipynb")
        settlePause.resume()

        try await deleteTask.value
        let remaining = try await s2.all()
        XCTAssertEqual(remaining, [NotebookSecret(notebook: "/n/A.ipynb", name: "k")], "s2.forgetPendingMoves() bumped s1's gate generation")
        XCTAssertTrue(s1.pendingMoves.isEmpty)
    }

    /// Cancelling a direct `NotebookSecrets` async call while queued behind
    /// another operation throws `CancellationError` immediately without waiting.
    func testCancellingDirectNotebookSecretsCallWhileQueued() async throws {
        let gated = GatedSecretStore(initial: ["/n/A.ipynb\0k": "v"])
        let suite = UserDefaults(suiteName: "secrets-direct-cancel-\(UUID().uuidString)")!
        let secrets = NotebookSecrets(store: gated, defaults: suite)

        let readPause = gated.pauseOnce { op, account in op == .read && account == "/n/A.ipynb\0k" }
        let first = Task { @MainActor in
            try await secrets.value("k", notebook: "/n/A.ipynb")
        }
        _ = await readPause.waitUntilPaused()

        let queued = Task { @MainActor in
            try await secrets.save("new", name: "other", notebook: "/n/A.ipynb")
        }
        await Task.yield()
        queued.cancel()

        do {
            try await queued.value
            XCTFail("expected CancellationError while queued")
        } catch is CancellationError {
            // Expected promptly before `readPause.resume()`.
        }

        readPause.resume()
        let value = try await first.value
        XCTAssertEqual(value, "v")
        XCTAssertNil(gated.snapshot()["/n/A.ipynb\0other"])
    }

    /// A `secrets.*` call queued behind another operation resolves its kernel's
    /// current notebook once it starts, so a `notebookMoved` arriving while it
    /// waited never causes it to read under the stale pre-rename path.
    func testQueuedCallFollowsNotebookMovedWhileWaiting() async {
        let gated = GatedSecretStore(initial: [
            "/n/A.ipynb\0github": "tok",
            "/n/B.ipynb\0other": "2",
        ])
        let suite = UserDefaults(suiteName: "secrets-queued-move-\(UUID().uuidString)")!
        let gatedBridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        gatedBridge.addSecrets(NotebookSecrets(store: gated, defaults: suite))
        for (owner, notebook) in [(1, "/n/A.ipynb"), (2, "/n/B.ipynb")] {
            gatedBridge.setNotebook(notebook, for: owner)
            gatedBridge.ledger.record(.always, notebook: notebook, capability: "secrets")
        }

        let bPause = gated.pauseOnce { op, account in op == .read && account == "/n/B.ipynb\0other" }
        let bDone = expectation(description: "B read")
        let aDone = expectation(description: "A read after move")
        var bReply: [String: Any]?
        var aReply: [String: Any]?

        gatedBridge.respond(to: ["id": 200, "owner": 2, "method": "secrets.get", "params": ["name": "other"]]) {
            bReply = $0
            bDone.fulfill()
        }
        _ = await bPause.waitUntilPaused()

        // Queue owner 1's get while owner 1 is still at A, then move A -> C before B finishes.
        gatedBridge.respond(to: ["id": 201, "owner": 1, "method": "secrets.get", "params": ["name": "github"]]) {
            aReply = $0
            aDone.fulfill()
        }
        gatedBridge.notebookMoved(from: "/n/A.ipynb", to: "/n/C.ipynb")

        bPause.resume()
        await fulfillment(of: [bDone, aDone], timeout: 5)

        XCTAssertEqual(bReply?["result"] as? String, "2")
        XCTAssertEqual(aReply?["result"] as? String, "tok", "queued call settled A -> C and read under C")
        XCTAssertEqual(gated.snapshot()["/n/C.ipynb\0github"], "tok")
    }

    /// A queued `secrets.*` call whose kernel's notebook is cleared while
    /// waiting must fail `denied` rather than falling back to the earlier
    /// notebook path.
    func testQueuedCallFailsDeniedWhenNotebookClearedWhileWaiting() async {
        let gated = GatedSecretStore(initial: ["/n/B.ipynb\0other": "2"])
        let suite = UserDefaults(suiteName: "secrets-queued-cleared-\(UUID().uuidString)")!
        let gatedBridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        gatedBridge.addSecrets(NotebookSecrets(store: gated, defaults: suite))
        for (owner, notebook) in [(1, "/n/A.ipynb"), (2, "/n/B.ipynb")] {
            gatedBridge.setNotebook(notebook, for: owner)
            gatedBridge.ledger.record(.always, notebook: notebook, capability: "secrets")
        }

        let bPause = gated.pauseOnce { op, account in op == .read && account == "/n/B.ipynb\0other" }
        let bDone = expectation(description: "B read")
        let setDone = expectation(description: "cleared set")
        let getDone = expectation(description: "cleared get")
        var bReply: [String: Any]?
        var setReply: [String: Any]?
        var getReply: [String: Any]?

        gatedBridge.respond(to: ["id": 210, "owner": 2, "method": "secrets.get", "params": ["name": "other"]]) {
            bReply = $0
            bDone.fulfill()
        }
        _ = await bPause.waitUntilPaused()

        gatedBridge.respond(to: ["id": 211, "owner": 1, "method": "secrets.set", "params": ["name": "k", "value": "nope"]]) {
            setReply = $0
            setDone.fulfill()
        }
        gatedBridge.respond(to: ["id": 212, "owner": 1, "method": "secrets.get", "params": ["name": "k"]]) {
            getReply = $0
            getDone.fulfill()
        }
        gatedBridge.setNotebook(nil, for: 1)

        bPause.resume()
        await fulfillment(of: [bDone, setDone, getDone], timeout: 5)

        XCTAssertEqual(bReply?["result"] as? String, "2")
        XCTAssertEqual(code(setReply), "denied")
        XCTAssertEqual(code(getReply), "denied")
        XCTAssertNil(gated.snapshot()["/n/A.ipynb\0k"], "cleared notebook call must not write under stale path")
    }

    /// If `notebookMoved` arrives while `enqueueSettled` is suspended inside
    /// `runUncancelledSettle` (e.g. settling an unrelated notebook's pending
    /// move), the active `secrets.set` and `secrets.get` re-resolve the
    /// kernel's current notebook after settling and act on the moved path
    /// rather than writing or reading under the stale pre-rename path.
    func testMidSettleNotebookMovedUsesMovedPathForSetAndGet() async {
        let gated = GatedSecretStore(initial: [
            "/n/A.ipynb\0existing": "1",
            "/n/X.ipynb\0x": "2",
        ])
        let suite = UserDefaults(suiteName: "secrets-midsettle-move-\(UUID().uuidString)")!
        let gatedSecrets = NotebookSecrets(store: gated, defaults: suite)
        let gatedBridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        gatedBridge.addSecrets(gatedSecrets)
        gatedBridge.setNotebook("/n/A.ipynb", for: 1)
        gatedBridge.ledger.record(.always, notebook: "/n/A.ipynb", capability: "secrets")

        // Part 1: `secrets.set` paused mid-settle on unrelated X -> Y while A -> C arrives.
        gated.setLocked(true)
        gatedBridge.notebookMoved(from: "/n/X.ipynb", to: "/n/Y.ipynb")
        let locked1 = await call("secrets.list", on: gatedBridge)
        XCTAssertEqual(code(locked1), "unavailable")
        gated.setLocked(false)

        let xyPause = gated.pauseOnce { op, account in op == .write && account == "/n/Y.ipynb\0x" }
        let setDone = expectation(description: "mid-settle set")
        var setReply: [String: Any]?
        gatedBridge.respond(to: ["id": 220, "owner": 1, "method": "secrets.set", "params": ["name": "k", "value": "v"]]) {
            setReply = $0
            setDone.fulfill()
        }
        _ = await xyPause.waitUntilPaused()

        gatedBridge.notebookMoved(from: "/n/A.ipynb", to: "/n/C.ipynb")
        xyPause.resume()
        await fulfillment(of: [setDone], timeout: 5)

        XCTAssertTrue(setReply?["result"] is NSNull)
        XCTAssertEqual(gated.snapshot()["/n/C.ipynb\0k"], "v", "write went to moved path C")
        XCTAssertEqual(gated.snapshot()["/n/C.ipynb\0existing"], "1")
        XCTAssertNil(gated.snapshot()["/n/A.ipynb\0k"], "never orphaned under stale path A")
        XCTAssertTrue(gatedSecrets.pendingMoves.isEmpty)

        // Part 2: `secrets.get` paused mid-settle on unrelated Y -> Z while C -> D arrives.
        gated.setLocked(true)
        gatedBridge.notebookMoved(from: "/n/Y.ipynb", to: "/n/Z.ipynb")
        let locked2 = await call("secrets.list", on: gatedBridge)
        XCTAssertEqual(code(locked2), "unavailable")
        gated.setLocked(false)

        let yzPause = gated.pauseOnce { op, account in op == .write && account == "/n/Z.ipynb\0x" }
        let getDone = expectation(description: "mid-settle get")
        var getReply: [String: Any]?
        gatedBridge.respond(to: ["id": 221, "owner": 1, "method": "secrets.get", "params": ["name": "existing"]]) {
            getReply = $0
            getDone.fulfill()
        }
        _ = await yzPause.waitUntilPaused()

        gatedBridge.notebookMoved(from: "/n/C.ipynb", to: "/n/D.ipynb")
        yzPause.resume()
        await fulfillment(of: [getDone], timeout: 5)

        XCTAssertEqual(getReply?["result"] as? String, "1", "get re-resolved moved path D instead of reading stale C")
        XCTAssertEqual(gated.snapshot()["/n/D.ipynb\0k"], "v")
        XCTAssertTrue(gatedSecrets.pendingMoves.isEmpty)
    }

    /// If `setNotebook(nil, for: owner)` arrives while `enqueueSettled` is
    /// suspended inside `runUncancelledSettle`, the call must fail `denied`
    /// without touching the store for the stale notebook path.
    func testMidSettleClearedNotebookFailsDeniedWithoutWriting() async {
        let gated = GatedSecretStore(initial: ["/n/X.ipynb\0x": "2"])
        let suite = UserDefaults(suiteName: "secrets-midsettle-clear-\(UUID().uuidString)")!
        let gatedBridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        gatedBridge.addSecrets(NotebookSecrets(store: gated, defaults: suite))
        gatedBridge.setNotebook("/n/A.ipynb", for: 1)
        gatedBridge.ledger.record(.always, notebook: "/n/A.ipynb", capability: "secrets")

        gated.setLocked(true)
        gatedBridge.notebookMoved(from: "/n/X.ipynb", to: "/n/Y.ipynb")
        let lockedReply = await call("secrets.list", on: gatedBridge)
        XCTAssertEqual(code(lockedReply), "unavailable")
        gated.setLocked(false)

        let xyPause = gated.pauseOnce { op, account in op == .write && account == "/n/Y.ipynb\0x" }
        let setDone = expectation(description: "mid-settle cleared set")
        var setReply: [String: Any]?
        gatedBridge.respond(to: ["id": 225, "owner": 1, "method": "secrets.set", "params": ["name": "k", "value": "nope"]]) {
            setReply = $0
            setDone.fulfill()
        }
        _ = await xyPause.waitUntilPaused()

        gatedBridge.setNotebook(nil, for: 1)
        xyPause.resume()
        await fulfillment(of: [setDone], timeout: 5)

        XCTAssertEqual(code(setReply), "denied")
        XCTAssertNil(gated.snapshot()["/n/A.ipynb\0k"], "must not write after notebook cleared mid-settle")
        XCTAssertEqual(gated.snapshot()["/n/Y.ipynb\0x"], "2", "in-progress unrelated settle still completed")
    }

    /// Both `NotebookSecrets.all()` and `delete(notebook:)` settle pending
    /// moves before reading or deleting from the store.
    func testAllAndDeleteNotebookSettlePendingMovesBeforeTouchingStore() async throws {
        _ = await call("secrets.set", ["name": "a", "value": "1"])
        _ = await call("secrets.set", ["name": "b", "value": "2"], owner: 2)
        store.locked = true
        bridge.notebookMoved(from: "/n/A.ipynb", to: "/n/C.ipynb")
        // Ensure move's background settle ran while locked before unlocking.
        let lockedReply = await call("secrets.list")
        XCTAssertEqual(code(lockedReply), "unavailable")
        store.locked = false

        let settings = NotebookSecrets(store: store, defaults: defaults)
        let listed = try await settings.all()
        XCTAssertEqual(listed, [
            NotebookSecret(notebook: "/n/B.ipynb", name: "b"),
            NotebookSecret(notebook: "/n/C.ipynb", name: "a"),
        ], "all() settled A -> C before listing")
        XCTAssertTrue(settings.pendingMoves.isEmpty)

        store.locked = true
        bridge.notebookMoved(from: "/n/B.ipynb", to: "/n/D.ipynb")
        let lockedB = await call("secrets.list", owner: 2)
        XCTAssertEqual(code(lockedB), "unavailable")
        store.locked = false

        try await settings.delete(notebook: "/n/D.ipynb")
        XCTAssertNil(store.items["/n/B.ipynb\0b"])
        XCTAssertNil(store.items["/n/D.ipynb\0b"], "delete(notebook:) settled B -> D before deleting D")
        XCTAssertTrue(settings.pendingMoves.isEmpty)
    }

    /// A chained move (`A -> C`, then `C -> D`) stays blocked when `A -> C`
    /// fails, preserving rename order without blocking an unrelated `B -> E`.
    func testChainedBlockedRenamePreservesOrderAndBlocksDownstreamPath() async {
        store.items["/n/A.ipynb\0a"] = "1"
        store.items["/n/C.ipynb\0c"] = "2"
        store.items["/n/B.ipynb\0b"] = "3"

        store.locked = true
        bridge.notebookMoved(from: "/n/A.ipynb", to: "/n/C.ipynb")
        bridge.notebookMoved(from: "/n/C.ipynb", to: "/n/D.ipynb")
        bridge.notebookMoved(from: "/n/B.ipynb", to: "/n/E.ipynb")
        let lockedReply = await call("secrets.list")
        XCTAssertEqual(code(lockedReply), "unavailable")

        store.locked = false
        store.failing = "/n/C.ipynb"

        let dReply = await call("secrets.get", ["name": "c"])
        XCTAssertEqual(code(dReply), "failed", "D is blocked because C -> D is chained on failing A -> C")
        XCTAssertEqual(store.items["/n/C.ipynb\0c"], "2", "C -> D must not run out of order ahead of A -> C")
        XCTAssertNil(store.items["/n/D.ipynb\0c"])

        let eReply = await call("secrets.get", ["name": "b"], owner: 2)
        XCTAssertEqual(eReply["result"] as? String, "3", "unrelated B -> E still settled")

        let pending = NotebookSecrets(store: store, defaults: defaults).pendingMoves
        XCTAssertEqual(pending.map(\.from), ["/n/A.ipynb", "/n/C.ipynb"])
        XCTAssertEqual(pending.map(\.to), ["/n/C.ipynb", "/n/D.ipynb"])
    }
}
