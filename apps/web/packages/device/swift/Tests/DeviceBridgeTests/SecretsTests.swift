@testable import DeviceBridge
import Security
import XCTest

/// Shared secrets in memory; `locked` makes every call throw as a keychain
/// does before the first unlock.
@MainActor
final class MemorySecretStore: SecretStore {
    var itemsMap: [String: (value: String, label: String?)] = [:]
    var locked = false
    var forcedFailure: String?
    var readCount = 0

    private func open() throws {
        if locked { throw SecretStoreLocked() }
        if let forcedFailure { throw DeviceCallError("failed", forcedFailure) }
    }

    func read(_ account: String) async throws -> String? {
        readCount += 1
        try open()
        return itemsMap[account]?.value
    }

    func write(_ value: String, to account: String, label: String) async throws {
        try open()
        let existingLabel = itemsMap[account]?.label
        itemsMap[account] = (value: value, label: existingLabel ?? label)
    }

    func delete(_ account: String) async throws -> Bool {
        try open()
        return itemsMap.removeValue(forKey: account) != nil
    }

    func accounts() async throws -> [String] {
        try open()
        return Array(itemsMap.keys)
    }

    func items() async throws -> [StoredSecret] {
        try open()
        return itemsMap.map { StoredSecret(account: $0.key, label: $0.value.label) }
    }
}

/// Captures secret prompts with their full `SecretPromptContext` so tests can
/// inspect labels, existence flags, reader lists, and answer with custom
/// `SecretPromptOutcome`s (including "Enter it now" values and "Don't Allow Any Secrets").
@MainActor
private final class RecordingSecretPrompter: LedgerPrompter {
    struct Ask: Equatable {
        let id: Int
        let capability: String
        let notebook: String
        let context: SecretPromptContext?
    }

    var asked: [Ask] = []
    var dismissed: [Int] = []
    private var handlers: [Int: @MainActor (SecretPromptOutcome) -> Void] = [:]

    func askPermission(_ capability: String, notebook: String, id: Int, answer: @escaping @MainActor (LedgerAnswer?) -> Void) {
        asked.append(Ask(id: id, capability: capability, notebook: notebook, context: nil))
        handlers[id] = { answer($0.answer) }
    }

    func askSecretPermission(
        _ capability: String,
        notebook: String,
        context: SecretPromptContext,
        id: Int,
        answer: @escaping @MainActor (SecretPromptOutcome) -> Void
    ) {
        asked.append(Ask(id: id, capability: capability, notebook: notebook, context: context))
        handlers[id] = answer
    }

    func dismissPermission(_ id: Int) {
        dismissed.append(id)
        handlers[id] = nil
    }

    func answerLast(_ outcome: SecretPromptOutcome) {
        guard let last = asked.last, let handler = handlers.removeValue(forKey: last.id) else {
            XCTFail("no secret prompt waiting")
            return
        }
        handler(outcome)
    }

    func answerLast(_ answer: LedgerAnswer?, enteredValue: String? = nil, denyAllSecrets: Bool = false) {
        answerLast(SecretPromptOutcome(answer: answer, enteredValue: enteredValue, denyAllSecrets: denyAllSecrets))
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
        case read, write, delete, items
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "ganymede.device.secrets.test-gated")
    private var storage: [String: (value: String, label: String?)]
    private var pauses: [(predicate: @Sendable (Op, String) -> Bool, point: PausePoint)] = []
    private var writeCount = 0

    init(initial: [String: (value: String, label: String?)] = [:]) {
        self.storage = initial
    }

    func snapshotWriteCount() -> Int {
        lock.withLock { writeCount }
    }

    func pauseOnce(matching predicate: @escaping @Sendable (Op, String) -> Bool) -> PausePoint {
        let point = PausePoint()
        lock.withLock { pauses.append((predicate, point)) }
        return point
    }

    private func takePause(op: Op, account: String) -> PausePoint? {
        lock.withLock {
            guard let index = pauses.firstIndex(where: { $0.predicate(op, account) }) else { return nil }
            return pauses.remove(at: index).point
        }
    }

    private func runOffMain<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try work() })
            }
        }
    }

    func read(_ account: String) async throws -> String? {
        if let point = takePause(op: .read, account: account) {
            await point.pause(label: "read:\(account)")
        }
        return try await runOffMain { [self] in
            lock.withLock { storage[account]?.value }
        }
    }

    func write(_ value: String, to account: String, label: String) async throws {
        if let point = takePause(op: .write, account: account) {
            await point.pause(label: "write:\(account)")
        }
        try await runOffMain { [self] in
            lock.withLock {
                writeCount += 1
                let existingLabel = storage[account]?.label
                storage[account] = (value: value, label: existingLabel ?? label)
            }
        }
    }

    func delete(_ account: String) async throws -> Bool {
        if let point = takePause(op: .delete, account: account) {
            await point.pause(label: "delete:\(account)")
        }
        return try await runOffMain { [self] in
            lock.withLock { storage.removeValue(forKey: account) != nil }
        }
    }

    func accounts() async throws -> [String] {
        try await items().map(\.account)
    }

    func items() async throws -> [StoredSecret] {
        if let point = takePause(op: .items, account: "") {
            await point.pause(label: "items")
        }
        return try await runOffMain { [self] in
            lock.withLock { storage.map { StoredSecret(account: $0.key, label: $0.value.label) } }
        }
    }
}

/// Thread-safe fake backing `KeychainSecretStore.Operations` to verify that
/// `KeychainSecretStore` runs every `SecItem*` call off the main thread,
/// sets the expected query attributes and `kSecAttrLabel` on create only,
/// and propagates every `OSStatus` error without swallowing.
private final class FakeKeychainBackend: @unchecked Sendable {
    struct QuerySnapshot: Sendable {
        let service: String?
        let account: String?
        let label: String?
        let accessGroup: String?
        let synchronizable: Bool?
        let accessible: String?
        let dataProtection: Bool?
    }

    private let lock = NSLock()
    private var storage: [String: (data: Data, label: String?)] = [:]
    private var mainThreadFlags: [Bool] = []
    private var queueLabels: [String?] = []
    private var lastAddQuery: QuerySnapshot?
    private var lastUpdateAttributes: [String]?
    private var addCount = 0
    private var updateCount = 0
    private var forcedStatus: OSStatus?
    private var forcedAddStatus: OSStatus?

    func snapshotMainThreadFlags() -> [Bool] { lock.withLock { mainThreadFlags } }
    func snapshotQueueLabels() -> [String?] { lock.withLock { queueLabels } }
    func snapshotLastAddQuery() -> QuerySnapshot? { lock.withLock { lastAddQuery } }
    func snapshotLastUpdateAttributes() -> [String]? { lock.withLock { lastUpdateAttributes } }
    func snapshotAddCount() -> Int { lock.withLock { addCount } }
    func snapshotUpdateCount() -> Int { lock.withLock { updateCount } }
    func snapshotStoredLabel(for account: String) -> String? { lock.withLock { storage[account]?.label } }
    func setRaw(_ data: Data, for account: String, label: String? = nil) { lock.withLock { storage[account] = (data, label) } }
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
                        guard let entry = storage[account] else { return errSecItemNotFound }
                        result?.pointee = entry.data as CFData
                        return errSecSuccess
                    }
                    guard !storage.isEmpty else { return errSecItemNotFound }
                    let attrs: [[String: Any]] = storage.map { account, entry in
                        var row: [String: Any] = [kSecAttrAccount as String: account]
                        if let label = entry.label { row[kSecAttrLabel as String] = label }
                        return row
                    }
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
                        account: dict[kSecAttrAccount as String] as? String,
                        label: dict[kSecAttrLabel as String] as? String,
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
                    storage[account] = (data, dict[kSecAttrLabel as String] as? String)
                    return errSecSuccess
                }
            },
            update: { [self] query, attributes in
                lock.withLock {
                    recordExecutionContextLocked()
                    updateCount += 1
                    let q = query as? [String: Any] ?? [:]
                    let a = attributes as? [String: Any] ?? [:]
                    lastUpdateAttributes = Array(a.keys).sorted()
                    if let forcedStatus { return forcedStatus }
                    guard let account = q[kSecAttrAccount as String] as? String,
                          let data = a[kSecValueData as String] as? Data
                    else { return errSecParam }
                    guard let existing = storage[account] else { return errSecItemNotFound }
                    let newLabel = (a[kSecAttrLabel as String] as? String) ?? existing.label
                    storage[account] = (data, newLabel)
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

/// Shared named `device.secrets` with per-notebook access (docs/secrets.md).
@MainActor
final class SecretsTests: XCTestCase {
    private var store: MemorySecretStore!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var clock: Date!
    private var secrets: SharedSecrets!
    private var prompter: RecordingSecretPrompter!
    private var ledgerStore: MemoryLedgerStore!
    private var bridge: DeviceBridge!
    private var nextID = 1

    override func setUp() async throws {
        store = MemorySecretStore()
        suiteName = "secrets-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        clock = Date(timeIntervalSince1970: 1_700_000_000)
        secrets = SharedSecrets(store: store, defaults: defaults, gateKey: suiteName, now: { [weak self] in self?.clock ?? Date() })
        prompter = RecordingSecretPrompter()
        ledgerStore = MemoryLedgerStore()
        bridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: ledgerStore), appVersion: "")
        bridge.ledgerPrompter = prompter
        bridge.addSecrets(secrets)
        bridge.setNotebook("/n/Report.ipynb", for: 1)
        bridge.setNotebook("/n/Sync.ipynb", for: 2)
        bridge.setNotebook("/n/Untrusted.ipynb", for: 3)
    }

    override func tearDown() async throws {
        defaults.removePersistentDomain(forName: suiteName)
    }

    private func call(
        _ method: String,
        _ params: [String: Any] = [:],
        owner: Int = 1,
        on target: DeviceBridge? = nil
    ) async -> [String: Any] {
        let id = nextID
        nextID += 1
        let activeBridge = target ?? bridge!
        return await withCheckedContinuation { done in
            activeBridge.respond(to: ["id": id, "owner": owner, "method": method, "params": params]) { done.resume(returning: $0) }
        }
    }

    private func startCall(
        _ method: String,
        _ params: [String: Any] = [:],
        owner: Int = 1,
        on target: DeviceBridge? = nil,
        reply: @escaping ([String: Any]) -> Void
    ) -> Int {
        let id = nextID
        nextID += 1
        let activeBridge = target ?? bridge!
        activeBridge.respond(to: ["id": id, "owner": owner, "method": method, "params": params], reply: reply)
        return id
    }

    private func waitForPrompt(count: Int, in prompter: RecordingSecretPrompter? = nil) async {
        let target = prompter ?? self.prompter!
        for _ in 0..<200 {
            if target.asked.count >= count { return }
            try? await Task.sleep(for: .milliseconds(5))
        }
        XCTFail("timed out waiting for prompt #\(count)")
    }

    private func code(_ reply: [String: Any]?) -> String? {
        (reply?["error"] as? [String: Any])?["code"] as? String
    }

    private func message(_ reply: [String: Any]?) -> String? {
        (reply?["error"] as? [String: Any])?["message"] as? String
    }

    // MARK: Sharing, isolation, and case-insensitive names

    func testTwoNotebooksShareOneSecretAndThirdIsBlocked() async throws {
        try await secrets.add("ghp_shared", name: "GitHub")

        // Notebook 1 asks for "github" (different case) -> prompts with first-saved label "GitHub".
        var reply1: [String: Any]?
        let done1 = expectation(description: "notebook 1 get")
        _ = startCall("secrets.get", ["name": "github"], owner: 1) {
            reply1 = $0
            done1.fulfill()
        }
        await waitForPrompt(count: 1)
        XCTAssertEqual(prompter.asked[0].capability, "secrets:github")
        XCTAssertEqual(prompter.asked[0].context, SecretPromptContext(label: "GitHub", kind: .read(exists: true)))
        prompter.answerLast(.always)
        await fulfillment(of: [done1], timeout: 5)
        XCTAssertEqual(reply1?["result"] as? String, "ghp_shared")

        // Notebook 2 asks for "GITHUB" -> prompts separately, allowed Always.
        var reply2: [String: Any]?
        let done2 = expectation(description: "notebook 2 get")
        _ = startCall("secrets.get", ["name": "GITHUB"], owner: 2) {
            reply2 = $0
            done2.fulfill()
        }
        await waitForPrompt(count: 2)
        XCTAssertEqual(prompter.asked[1].capability, "secrets:github")
        XCTAssertEqual(prompter.asked[1].context, SecretPromptContext(label: "GitHub", kind: .read(exists: true)))
        prompter.answerLast(.always)
        await fulfillment(of: [done2], timeout: 5)
        XCTAssertEqual(reply2?["result"] as? String, "ghp_shared")

        // Notebook 1 reads again without a second prompt.
        let again = await call("secrets.get", ["name": "GitHub"], owner: 1)
        XCTAssertEqual(again["result"] as? String, "ghp_shared")
        XCTAssertEqual(prompter.asked.count, 2)

        // Notebook 3 asks -> denied; gets no value.
        var reply3: [String: Any]?
        let done3 = expectation(description: "notebook 3 get")
        _ = startCall("secrets.get", ["name": "github"], owner: 3) {
            reply3 = $0
            done3.fulfill()
        }
        await waitForPrompt(count: 3)
        prompter.answerLast(.deny)
        await fulfillment(of: [done3], timeout: 5)
        XCTAssertEqual(code(reply3), "denied")

        // Only ONE keychain item exists, keyed by lowercase name with first-saved label.
        XCTAssertEqual(store.itemsMap.count, 1)
        XCTAssertEqual(store.itemsMap["github"]?.value, "ghp_shared")
        XCTAssertEqual(store.itemsMap["github"]?.label, "GitHub")
    }

    // MARK: "Enter it now" on unsaved secrets

    func testGetUnsavedSecretOffersEnterItNowAndSavesValue() async throws {
        var reply: [String: Any]?
        let done = expectation(description: "get unsaved")
        _ = startCall("secrets.get", ["name": "OpenAI"], owner: 1) {
            reply = $0
            done.fulfill()
        }
        await waitForPrompt(count: 1)
        XCTAssertEqual(prompter.asked[0].capability, "secrets:openai")
        XCTAssertEqual(prompter.asked[0].context, SecretPromptContext(label: "OpenAI", kind: .read(exists: false)))

        // User enters the value directly in the prompt and chooses Save and Always Allow.
        prompter.answerLast(.always, enteredValue: "sk-live-123")
        await fulfillment(of: [done], timeout: 5)

        XCTAssertEqual(reply?["result"] as? String, "sk-live-123")
        XCTAssertEqual(store.itemsMap["openai"]?.value, "sk-live-123")
        XCTAssertEqual(store.itemsMap["openai"]?.label, "OpenAI")
        XCTAssertEqual(bridge.ledger.answer(notebook: "/n/Report.ipynb", capability: "secrets:openai"), .always)

        // Subsequent call returns the saved value with no prompt.
        let second = await call("secrets.get", ["name": "openai"], owner: 1)
        XCTAssertEqual(second["result"] as? String, "sk-live-123")
        XCTAssertEqual(prompter.asked.count, 1)
    }

    func testGetUnsavedSecretDeniedSavesNothingAndRevealsNothing() async {
        var reply: [String: Any]?
        let done = expectation(description: "get unsaved denied")
        _ = startCall("secrets.get", ["name": "missing"], owner: 1) {
            reply = $0
            done.fulfill()
        }
        await waitForPrompt(count: 1)
        prompter.answerLast(.deny)
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(code(reply), "denied")
        XCTAssertTrue(store.itemsMap.isEmpty)
    }

    func testGetMissingSecretWithKeptAlwaysReturnsNullWithoutPrompting() async {
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:missing")
        let reply = await call("secrets.get", ["name": "missing"], owner: 1)
        XCTAssertTrue(reply["result"] is NSNull)
        XCTAssertTrue(prompter.asked.isEmpty)
    }

    // MARK: Separate change access & set refusing non-existent secrets

    func testSetRejectsNonExistentSecretBeforeAnyPrompt() async {
        let reply = await call("secrets.set", ["name": "github", "value": "squatted"], owner: 1)
        XCTAssertEqual(code(reply), "failed")
        XCTAssertEqual(message(reply), "no secret named “github”: add it in Settings › Device")
        XCTAssertTrue(prompter.asked.isEmpty, "must fail before prompting")
        XCTAssertTrue(store.itemsMap.isEmpty)
    }

    func testChangeAccessIsSeparateFromReadAccessAndPromptNamesReaders() async throws {
        try await secrets.add("v1", name: "GitHub")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:github")
        bridge.ledger.record(.always, notebook: "/n/Sync.ipynb", capability: "secrets:github")
        // Notebook 3 denied all secrets: should not appear in readers list even if it has an old row.
        bridge.ledger.record(.always, notebook: "/n/Untrusted.ipynb", capability: "secrets:github")
        bridge.ledger.record(.deny, notebook: "/n/Untrusted.ipynb", capability: "secrets")

        // Notebook 1 has read access, NOT change access -> set must prompt and list Sync.ipynb as another reader.
        var setReply: [String: Any]?
        let setDone = expectation(description: "set prompts")
        _ = startCall("secrets.set", ["name": "github", "value": "v2"], owner: 1) {
            setReply = $0
            setDone.fulfill()
        }
        await waitForPrompt(count: 1)
        XCTAssertEqual(prompter.asked[0].capability, "secrets.set:github")
        XCTAssertEqual(
            prompter.asked[0].context,
            SecretPromptContext(label: "GitHub", kind: .replace(readers: ["/n/Sync.ipynb"]))
        )
        prompter.answerLast(.always)
        await fulfillment(of: [setDone], timeout: 5)
        XCTAssertTrue(setReply?["result"] is NSNull)

        // Every reader now sees v2, and the original label "GitHub" was preserved.
        let r2 = await call("secrets.get", ["name": "github"], owner: 2)
        XCTAssertEqual(r2["result"] as? String, "v2")
        let summaries = try await secrets.all(ledger: bridge.ledger)
        XCTAssertEqual(summaries.first?.label, "GitHub")
        XCTAssertEqual(summaries.first?.changedBy, "/n/Report.ipynb")

        // Kept Always on secrets.set:github allows unattended refresh without prompting again.
        let setAgain = await call("secrets.set", ["name": "github", "value": "v3"], owner: 1)
        XCTAssertTrue(setAgain["result"] is NSNull)
        XCTAssertEqual(prompter.asked.count, 1)
        let r1 = await call("secrets.get", ["name": "github"], owner: 1)
        XCTAssertEqual(r1["result"] as? String, "v3")
    }

    // MARK: Delete always asks and never keeps a grant

    func testDeleteAlwaysAsksNeverKeepsGrantAndRemovesIndexKeys() async throws {
        try await secrets.add("tok", name: "GitHub")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:github")
        bridge.ledger.record(.always, notebook: "/n/Sync.ipynb", capability: "secrets:github")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets.set:github")
        _ = await call("secrets.get", ["name": "github"], owner: 1)

        // First delete: refused (Don't Allow answers nil) -> denied, nothing kept, set still works!
        var d1: [String: Any]?
        let d1Done = expectation(description: "delete refused")
        _ = startCall("secrets.delete", ["name": "github"], owner: 1) {
            d1 = $0
            d1Done.fulfill()
        }
        await waitForPrompt(count: 1)
        XCTAssertEqual(prompter.asked[0].capability, "secrets.delete:github")
        XCTAssertEqual(
            prompter.asked[0].context,
            SecretPromptContext(label: "GitHub", kind: .delete(readers: ["/n/Sync.ipynb"]))
        )
        prompter.answerLast(nil)
        await fulfillment(of: [d1Done], timeout: 5)
        XCTAssertEqual(code(d1), "denied")
        XCTAssertNil(bridge.ledger.answer(notebook: "/n/Report.ipynb", capability: "secrets.delete:github"))

        // Refusing delete must not block `set`!
        let refresh = await call("secrets.set", ["name": "github", "value": "tok2"], owner: 1)
        XCTAssertTrue(refresh["result"] is NSNull)

        // Second delete: even if a custom prompter returns `.always`, nothing is kept in the ledger.
        var d2: [String: Any]?
        let d2Done = expectation(description: "delete allowed")
        _ = startCall("secrets.delete", ["name": "github"], owner: 1) {
            d2 = $0
            d2Done.fulfill()
        }
        await waitForPrompt(count: 2)
        prompter.answerLast(.always)
        await fulfillment(of: [d2Done], timeout: 5)
        XCTAssertEqual(d2?["result"] as? Bool, true)
        XCTAssertNil(bridge.ledger.answer(notebook: "/n/Report.ipynb", capability: "secrets.delete:github"))
        XCTAssertTrue(store.itemsMap.isEmpty)
        XCTAssertNil(defaults.object(forKey: SharedSecrets.metaKey(for: "github")))
        XCTAssertNil(defaults.object(forKey: SharedSecrets.readKey(for: "github", notebook: "/n/Report.ipynb")))

        // Third delete still prompts (never kept) and returns false when already gone.
        var d3: [String: Any]?
        let d3Done = expectation(description: "delete missing")
        _ = startCall("secrets.delete", ["name": "github"], owner: 1) {
            d3 = $0
            d3Done.fulfill()
        }
        await waitForPrompt(count: 3)
        prompter.answerLast(.once)
        await fulfillment(of: [d3Done], timeout: 5)
        XCTAssertEqual(d3?["result"] as? Bool, false)
    }

    // MARK: list(), namespace-wide deny, bare allow, requestAuthorization, undecided

    func testListReturnsOnlyAllowedExistingNamesWithoutPrompting() async throws {
        try await secrets.add("1", name: "Stripe")
        try await secrets.add("2", name: "GitHub")
        try await secrets.add("3", name: "PrivateOnly")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:stripe")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:github")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:deleted_one")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets.set:privateonly")

        let listed = await call("secrets.list", owner: 1)
        XCTAssertEqual(listed["result"] as? [String], ["GitHub", "Stripe"])
        XCTAssertTrue(prompter.asked.isEmpty, "list never prompts")

        // Notebook 2 has no grants -> empty list, no prompt.
        let empty = await call("secrets.list", owner: 2)
        XCTAssertEqual(empty["result"] as? [String], [])
        XCTAssertTrue(prompter.asked.isEmpty)
    }

    func testDontAllowAnySecretsBlocksEverySecretCallAndBareAllowGrantsNothing() async throws {
        try await secrets.add("tok", name: "GitHub")
        try await secrets.add("key", name: "OpenAI")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:openai")

        // User chooses "Don't Allow Any Secrets" on prompt for github.
        var reply: [String: Any]?
        let done = expectation(description: "deny all")
        _ = startCall("secrets.get", ["name": "github"], owner: 1) {
            reply = $0
            done.fulfill()
        }
        await waitForPrompt(count: 1)
        prompter.answerLast(.deny, denyAllSecrets: true)
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(code(reply), "denied")
        XCTAssertEqual(bridge.ledger.answer(notebook: "/n/Report.ipynb", capability: "secrets"), .deny)

        // Even OpenAI (which had a kept read Always) and list/set/delete are now blocked without prompting.
        let blockedGet = await call("secrets.get", ["name": "openai"], owner: 1)
        XCTAssertEqual(code(blockedGet), "denied")
        let blockedSet = await call("secrets.set", ["name": "openai", "value": "x"], owner: 1)
        XCTAssertEqual(code(blockedSet), "denied")
        let blockedDelete = await call("secrets.delete", ["name": "openai"], owner: 1)
        XCTAssertEqual(code(blockedDelete), "denied")
        let blockedList = await call("secrets.list", owner: 1)
        XCTAssertEqual(code(blockedList), "denied")
        let status = await call("secrets.authorizationStatus", owner: 1)
        XCTAssertEqual(status["result"] as? String, "denied")
        XCTAssertEqual(prompter.asked.count, 1)

        // Bare `"secrets"` `.always` grants nothing on Notebook 2 (headless / without prompter).
        bridge.ledgerPrompter = nil
        bridge.ledger.record(.always, notebook: "/n/Sync.ipynb", capability: "secrets")
        let bareGet = await call("secrets.get", ["name": "github"], owner: 2)
        XCTAssertEqual(code(bareGet), "denied")
        let bareSet = await call("secrets.set", ["name": "github", "value": "x"], owner: 2)
        XCTAssertEqual(code(bareSet), "denied")
        let bareList = await call("secrets.list", owner: 2)
        XCTAssertEqual(bareList["result"] as? [String], [])
    }

    func testRequestAuthorizationAndUndecidedDeclarations() async {
        // requestAuthorization asks nothing.
        let req = await call("secrets.requestAuthorization", owner: 1)
        XCTAssertEqual(req["result"] as? String, "authorized")
        XCTAssertTrue(prompter.asked.isEmpty)

        // undecided lets valid `secrets:<name>` through (lowercased & deduplicated),
        // skips bare `secrets`, `secrets.set:...`, `secrets.delete:...`, and invalid names.
        let declared = [
            "secrets",
            "secrets:GitHub",
            "secrets:github",
            "secrets:openai_prod-1.0",
            "secrets:bad name",
            "secrets:g\u{0456}thub",
            "secrets.set:github",
            "secrets.delete:github",
            "secrets:",
        ]
        XCTAssertEqual(
            bridge.undecided(declared, notebook: "/n/Report.ipynb"),
            ["secrets:github", "secrets:openai_prod-1.0"]
        )

        // Once decided, it's omitted; if `secrets` has kept deny, all `secrets:<name>` are omitted.
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:github")
        XCTAssertEqual(bridge.undecided(declared, notebook: "/n/Report.ipynb"), ["secrets:openai_prod-1.0"])
        bridge.ledger.record(.deny, notebook: "/n/Report.ipynb", capability: "secrets")
        XCTAssertEqual(bridge.undecided(declared, notebook: "/n/Report.ipynb"), [])
    }

    // MARK: Validation

    func testBadNamesAndValuesFailBeforeAnyPrompt() async throws {
        try await secrets.add("v1", name: "valid_1.2-a")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets.set:valid_1.2-a")

        let badNames = ["", String(repeating: "x", count: 65), "a\0b", "a b", "a/b", "a:b", "g\u{0456}thub", "😀"]
        for name in badNames {
            let r = await call("secrets.get", ["name": name])
            XCTAssertEqual(code(r), "failed", "expected failed for \(name.debugDescription)")
        }
        let nonStringVal = await call("secrets.set", ["name": "valid_1.2-a", "value": 42])
        XCTAssertEqual(code(nonStringVal), "failed")
        let tooLarge = await call("secrets.set", ["name": "valid_1.2-a", "value": String(repeating: "é", count: 32 * 1024 + 1)])
        XCTAssertEqual(code(tooLarge), "failed")
        XCTAssertTrue(prompter.asked.isEmpty)

        // Exact 64 KiB and 64-char ASCII name succeed.
        let maxName = String(repeating: "A", count: 64)
        try await secrets.add("init", name: maxName)
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: DeviceBridge.secretSetCapability(maxName))
        let maxVal = await call("secrets.set", ["name": maxName, "value": String(repeating: "x", count: 64 * 1024)])
        XCTAssertTrue(maxVal["result"] is NSNull)
    }

    // MARK: Read timestamps, throttling, unused thresholds, and index reconciliation

    func testReadTimeThrottleAndRevealDoesNotRecordRead() async throws {
        try await secrets.add("tok", name: "GitHub")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:github")

        // Reveal does NOT record a read.
        let revealed = try await secrets.reveal("github")
        XCTAssertEqual(revealed, "tok")
        let before = try await secrets.all(ledger: bridge.ledger)
        XCTAssertNil(before.first?.lastRead)

        // First read records T0.
        let t0 = clock!
        _ = await call("secrets.get", ["name": "github"], owner: 1)
        let afterFirst = try await secrets.all(ledger: bridge.ledger)
        XCTAssertEqual(afterFirst.first?.lastRead, t0)

        // 30 minutes later: throttled (still T0).
        clock = t0.addingTimeInterval(1800)
        _ = await call("secrets.get", ["name": "github"], owner: 1)
        let after30m = try await secrets.all(ledger: bridge.ledger)
        XCTAssertEqual(after30m.first?.lastRead, t0)

        // 61 minutes later: updates to T0 + 61m.
        let t61 = t0.addingTimeInterval(3660)
        clock = t61
        _ = await call("secrets.get", ["name": "github"], owner: 1)
        let after61m = try await secrets.all(ledger: bridge.ledger)
        XCTAssertEqual(after61m.first?.lastRead, t61)

        // An earlier date never overwrites a later date.
        secrets.recordRead("github", notebook: "/n/Report.ipynb", at: t0)
        let afterOlder = try await secrets.all(ledger: bridge.ledger)
        XCTAssertEqual(afterOlder.first?.lastRead, t61)
    }

    func testUnusedThresholdsSortingAndKeychainSourceOfTruth() async throws {
        let day: TimeInterval = 86_400
        let t0 = clock!

        // 1. Active secret (allowed notebook, read 10 days ago -> not unused).
        try await secrets.add("1", name: "Active")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:active")
        secrets.recordRead("active", notebook: "/n/Report.ipynb", at: t0)

        // 2. No notebook allowed, saved 31 days ago -> Unused (.noNotebookAccess).
        try await secrets.add("2", name: "NoAccess")

        // 3. Allowed notebook, last read 91 days ago -> Unused (.unreadSince).
        try await secrets.add("3", name: "StaleRead")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:staleread")
        secrets.recordRead("staleread", notebook: "/n/Report.ipynb", at: t0)

        // 4. Orphaned keychain item (no index entry, e.g. post-iOS reinstall) -> Unused (.neverRead), label recovered.
        store.itemsMap["orphaned"] = (value: "4", label: "OrphanedKey")

        // 5. Orphaned index entry (no keychain item) -> dropped on all().
        defaults.set(["label": "Ghost", "savedAt": t0], forKey: SharedSecrets.metaKey(for: "ghost"))
        defaults.set(t0, forKey: SharedSecrets.readKey(for: "ghost", notebook: "/n/Report.ipynb"))

        // Advance 35 days: NoAccess (>30d, no notebooks) and OrphanedKey are unused; Active & StaleRead are not.
        let at35 = t0.addingTimeInterval(35 * day)
        // Re-read Active at day 30 so it stays fresh at day 95.
        secrets.recordRead("active", notebook: "/n/Report.ipynb", at: t0.addingTimeInterval(30 * day))
        let list35 = try await secrets.all(ledger: bridge.ledger, now: at35)
        XCTAssertNil(defaults.object(forKey: SharedSecrets.metaKey(for: "ghost")), "orphan meta dropped")
        XCTAssertNil(defaults.object(forKey: SharedSecrets.readKey(for: "ghost", notebook: "/n/Report.ipynb")), "orphan read dropped")
        XCTAssertEqual(list35.map(\.label), ["NoAccess", "OrphanedKey", "Active", "StaleRead"], "unused sort first")
        XCTAssertEqual(list35[0].unusedReason, .noNotebookAccess)
        XCTAssertEqual(list35[1].unusedReason, .neverRead)
        XCTAssertNil(list35[2].unusedReason)
        XCTAssertNil(list35[3].unusedReason)

        // Advance to 95 days: StaleRead (95d unread) is now flagged .unreadSince(t0); Active (65d unread) is still active.
        let at95 = t0.addingTimeInterval(95 * day)
        let list95 = try await secrets.all(ledger: bridge.ledger, now: at95)
        XCTAssertEqual(list95.map(\.label), ["NoAccess", "OrphanedKey", "StaleRead", "Active"])
        XCTAssertEqual(list95[2].unusedReason, .unreadSince(t0))
        XCTAssertNil(list95[3].unusedReason)
    }

    // MARK: FileStamp external modification & rename

    func testExternalFileChangeDropsSecretAccessButKeepsKeychainItem() async throws {
        var stamps: [String: String] = ["/n/Report.ipynb": "10:1:100"]
        let stampedLedger = PermissionLedger(store: MemoryLedgerStore(), stamp: { stamps[$0] }, log: nil)
        let stampedPrompter = RecordingSecretPrompter()
        let stampedBridge = DeviceBridge(clipboard: nil, ledger: stampedLedger, appVersion: "")
        stampedBridge.ledgerPrompter = stampedPrompter
        stampedBridge.addSecrets(secrets)
        stampedBridge.setNotebook("/n/Report.ipynb", for: 1)

        try await secrets.add("tok", name: "GitHub")
        stampedLedger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:github")
        stampedLedger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets.set:github")

        let r1 = await call("secrets.get", ["name": "github"], owner: 1, on: stampedBridge)
        XCTAssertEqual(r1["result"] as? String, "tok")
        let l1 = await call("secrets.list", owner: 1, on: stampedBridge)
        XCTAssertEqual(l1["result"] as? [String], ["GitHub"])

        // File changed outside Ganymede (e.g. git pull).
        stamps["/n/Report.ipynb"] = "10:1:101"

        // list() drops the grant and returns [].
        let l2 = await call("secrets.list", owner: 1, on: stampedBridge)
        XCTAssertEqual(l2["result"] as? [String], [])

        // Next get() must prompt again, and keychain item is still intact.
        var r2: [String: Any]?
        let done = expectation(description: "re-prompts after external edit")
        _ = startCall("secrets.get", ["name": "github"], owner: 1, on: stampedBridge) {
            r2 = $0
            done.fulfill()
        }
        await waitForPrompt(count: 1, in: stampedPrompter)
        stampedPrompter.answerLast(.once)
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(r2?["result"] as? String, "tok")
        XCTAssertEqual(store.itemsMap["github"]?.value, "tok")
    }

    func testRenameKeepsAccessMovesReadTimestampsAndUpdatesChangedBy() async throws {
        try await secrets.add("v1", name: "GitHub")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:github")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets.set:github")
        _ = await call("secrets.get", ["name": "github"], owner: 1)
        _ = await call("secrets.set", ["name": "github", "value": "v2"], owner: 1)

        bridge.notebookMoved(from: "/n/Report.ipynb", to: "/n/Renamed.ipynb")

        // Keychain still holds the single lowercase item; read still works without prompting.
        let r = await call("secrets.get", ["name": "github"], owner: 1)
        XCTAssertEqual(r["result"] as? String, "v2")
        XCTAssertTrue(prompter.asked.isEmpty)

        // Read-time key and changedBy moved to the new path.
        XCTAssertNil(defaults.object(forKey: SharedSecrets.readKey(for: "github", notebook: "/n/Report.ipynb")))
        XCTAssertNotNil(defaults.object(forKey: SharedSecrets.readKey(for: "github", notebook: "/n/Renamed.ipynb")))
        let summaries = try await secrets.all(ledger: bridge.ledger)
        XCTAssertEqual(summaries.first?.changedBy, "/n/Renamed.ipynb")
        XCTAssertEqual(summaries.first?.allowedNotebooks.map(\.notebook), ["/n/Renamed.ipynb"])
    }

    // MARK: Cancellation & rename mid-flight

    func testCancelDuringPromptAndDuringKeychainRead() async throws {
        try await secrets.add("tok", name: "GitHub")
        var reply1: [String: Any]?
        let done1 = expectation(description: "cancelled during prompt")
        let id1 = startCall("secrets.get", ["name": "github"], owner: 1) {
            reply1 = $0
            done1.fulfill()
        }
        await waitForPrompt(count: 1)
        _ = bridge.handle(["id": id1, "cancel": true])
        await fulfillment(of: [done1], timeout: 5)
        XCTAssertEqual(code(reply1), "cancelled")
        XCTAssertEqual(prompter.dismissed, [prompter.asked[0].id])

        // Mid-flight rename while keychain read is paused records read under the NEW path.
        let gated = GatedSecretStore(initial: ["github": ("tok", "GitHub")])
        let gatedSuite = "secrets-gated-\(UUID().uuidString)"
        let gatedDefaults = UserDefaults(suiteName: gatedSuite)!
        defer { gatedDefaults.removePersistentDomain(forName: gatedSuite) }
        let gatedSecrets = SharedSecrets(store: gated, defaults: gatedDefaults, gateKey: gatedSuite)
        let gatedBridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        gatedBridge.addSecrets(gatedSecrets)
        gatedBridge.setNotebook("/n/A.ipynb", for: 1)
        gatedBridge.ledger.record(.always, notebook: "/n/A.ipynb", capability: "secrets:github")

        let readPause = gated.pauseOnce { op, account in op == .read && account == "github" }
        var reply2: [String: Any]?
        let done2 = expectation(description: "rename during read")
        _ = startCall("secrets.get", ["name": "github"], owner: 1, on: gatedBridge) {
            reply2 = $0
            done2.fulfill()
        }
        let paused = await readPause.waitUntilPaused()
        XCTAssertEqual(paused, "read:github")
        gatedBridge.notebookMoved(from: "/n/A.ipynb", to: "/n/C.ipynb")
        readPause.resume()
        await fulfillment(of: [done2], timeout: 5)
        XCTAssertEqual(reply2?["result"] as? String, "tok")
        XCTAssertNil(gatedDefaults.object(forKey: SharedSecrets.readKey(for: "github", notebook: "/n/A.ipynb")))
        XCTAssertNotNil(gatedDefaults.object(forKey: SharedSecrets.readKey(for: "github", notebook: "/n/C.ipynb")))
    }

    // MARK: KeychainSecretStore off-main-actor, label handling, and error propagation

    func testKeychainSecretStoreRunsOffMainThreadPreservesLabelAndPropagatesErrors() async throws {
        let backend = FakeKeychainBackend()
        let keychain = KeychainSecretStore(accessGroup: "TEAM.ganymede.device", ops: backend.operations)
        let kcSuite = "secrets-kc-\(UUID().uuidString)"
        let kcDefaults = UserDefaults(suiteName: kcSuite)!
        defer { kcDefaults.removePersistentDomain(forName: kcSuite) }
        let kcSecrets = SharedSecrets(store: keychain, defaults: kcDefaults, gateKey: kcSuite)
        let kcBridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        kcBridge.addSecrets(kcSecrets)
        kcBridge.setNotebook("/n/A.ipynb", for: 1)
        kcBridge.ledger.record(.always, notebook: "/n/A.ipynb", capability: "secrets:github")
        kcBridge.ledger.record(.always, notebook: "/n/A.ipynb", capability: "secrets.set:github")

        XCTAssertTrue(Thread.isMainThread, "test runs on the main actor")

        // Create via SharedSecrets.add -> SecItemUpdate (not found) -> SecItemAdd with kSecAttrLabel.
        try await kcSecrets.add("v1", name: "GitHub")
        XCTAssertEqual(backend.snapshotUpdateCount(), 1)
        XCTAssertEqual(backend.snapshotAddCount(), 1)

        let query = try XCTUnwrap(backend.snapshotLastAddQuery())
        XCTAssertEqual(query.service, KeychainSecretStore.service)
        XCTAssertEqual(query.account, "github")
        XCTAssertEqual(query.label, "Ganymede secret “GitHub”")
        XCTAssertEqual(query.accessGroup, "TEAM.ganymede.device")
        XCTAssertEqual(query.synchronizable, false)
        XCTAssertEqual(query.accessible, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly as String)
        #if os(macOS)
        XCTAssertEqual(query.dataProtection, true)
        #endif

        // Replace via bridge with different casing ("GITHUB") -> SecItemUpdate does NOT touch kSecAttrLabel!
        let setReply = await call("secrets.set", ["name": "GITHUB", "value": "v2"], owner: 1, on: kcBridge)
        XCTAssertTrue(setReply["result"] is NSNull)
        XCTAssertEqual(backend.snapshotAddCount(), 1)
        XCTAssertEqual(backend.snapshotLastUpdateAttributes(), [kSecValueData as String])
        XCTAssertEqual(backend.snapshotStoredLabel(for: "github"), "Ganymede secret “GitHub”")

        // Read & items recover value and parsed label.
        let got = await call("secrets.get", ["name": "github"], owner: 1, on: kcBridge)
        XCTAssertEqual(got["result"] as? String, "v2")
        let storedItems = try await keychain.items()
        XCTAssertEqual(storedItems, [StoredSecret(account: "github", label: "GitHub")])

        // errSecInteractionNotAllowed -> SecretStoreLocked -> unavailable (never swallowed).
        backend.setForcedStatus(errSecInteractionNotAllowed)
        let lockedGet = await call("secrets.get", ["name": "github"], owner: 1, on: kcBridge)
        XCTAssertEqual(code(lockedGet), "unavailable")
        let lockedList = await call("secrets.list", owner: 1, on: kcBridge)
        XCTAssertEqual(code(lockedList), "unavailable")
        do {
            _ = try await kcSecrets.all(ledger: kcBridge.ledger)
            XCTFail("expected SecretStoreLocked from all()")
        } catch is SecretStoreLocked {
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        // Other OSStatus -> DeviceCallError("failed", ...), never swallowed.
        backend.setForcedStatus(errSecAuthFailed)
        let authFailGet = await call("secrets.get", ["name": "github"], owner: 1, on: kcBridge)
        XCTAssertEqual(code(authFailGet), "failed")
        do {
            _ = try await kcSecrets.all(ledger: kcBridge.ledger)
            XCTFail("expected DeviceCallError from all()")
        } catch let err as DeviceCallError {
            XCTAssertEqual(err.code, "failed")
        } catch {
            XCTFail("unexpected error: \(error)")
        }

        // Non-UTF-8 data -> failed.
        backend.setForcedStatus(nil)
        backend.setRaw(Data([0xFF, 0xFE]), for: "github", label: "Ganymede secret “GitHub”")
        let badUtf8 = await call("secrets.get", ["name": "github"], owner: 1, on: kcBridge)
        XCTAssertEqual(code(badUtf8), "failed")

        // Every single SecItem* call executed off the main thread on the dedicated serial queue.
        let flags = backend.snapshotMainThreadFlags()
        let queueLabels = backend.snapshotQueueLabels()
        XCTAssertGreaterThanOrEqual(flags.count, 8)
        XCTAssertTrue(flags.allSatisfy { !$0 }, "every SecItem* call must run off the main thread, got: \(flags)")
        XCTAssertTrue(
            queueLabels.allSatisfy { $0 == KeychainSecretStore.defaultQueueLabel },
            "every SecItem* call must run on KeychainSecretStore's serial queue, got: \(queueLabels)"
        )
    }

    func testKeychainSecretStoreSerializesConcurrentInstances() async throws {
        final class SerialProbe: @unchecked Sendable {
            private let lock = NSLock()
            private var storage: [String: Data] = [:]
            private var active = 0
            private var maxActive = 0
            private var addCount = 0
            private var events: [String] = []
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
            func snapshot() -> (events: [String], maxActive: Int, addCount: Int, value: String?) {
                lock.withLock {
                    let value = storage["shared"].flatMap { String(data: $0, encoding: .utf8) }
                    return (events, maxActive, addCount, value)
                }
            }

            func operations(tag: String, blockFirstUpdate: Bool) -> KeychainSecretStore.Operations {
                KeychainSecretStore.Operations(
                    copyMatching: { _, _ in errSecItemNotFound },
                    add: { [self] attributes, _ in
                        lock.withLock {
                            active += 1
                            maxActive = max(maxActive, active)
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

        let t1 = Task.detached { try await store1.write("v1", to: "shared", label: "Shared") }
        await probe.waitForS1UpdateEntry()

        let t2 = Task.detached { try await store2.write("v2", to: "shared", label: "Shared") }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertFalse(probe.didS2Enter(), "store2 must wait on the shared serial queue while store1 is mid-write")

        probe.releaseS1Update()
        try await t1.value
        try await t2.value

        let result = probe.snapshot()
        XCTAssertEqual(result.maxActive, 1)
        XCTAssertEqual(result.addCount, 1)
        XCTAssertEqual(result.events, ["s1:update-start", "s1:update-end", "s1:add", "s2:update-start", "s2:update-end"])
        XCTAssertEqual(result.value, "v2")
    }

    // MARK: Remote kernel exclusion

    func testRemoteKernelNeverReachesSecrets() async throws {
        try await secrets.add("tok", name: "GitHub")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:github")
        for method in ["secrets.get", "secrets.set", "secrets.delete", "secrets.list"] {
            XCTAssertFalse(DeviceBridge.remoteMethods.contains(method), method)
        }
        let remoteReply: [String: Any] = await withCheckedContinuation { done in
            bridge.respondRemote(to: ["id": 1, "owner": 1, "method": "secrets.get", "params": ["name": "github"]]) {
                done.resume(returning: $0)
            }
        }
        XCTAssertEqual(code(remoteReply), "unavailable")
        XCTAssertTrue(prompter.asked.isEmpty)
    }

    // MARK: PR #1028 Round 1 review coverage

    func testDeleteRevokesAlwaysGrantsSoReAddingRequiresFreshConsent() async throws {
        try await secrets.add("aws-v1", name: "AWS")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:aws")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets.set:aws")
        bridge.ledger.record(.deny, notebook: "/n/Other.ipynb", capability: "secrets:aws")
        bridge.ledger.record(.deny, notebook: "/n/Blocked.ipynb", capability: "secrets")

        // Delete via device.secrets.delete revokes kept .always read/set grants
        // while keeping .deny rows (including namespace-wide "secrets" deny) intact.
        var delReply: [String: Any]?
        let deleted = expectation(description: "delete revokes always grants")
        _ = startCall("secrets.delete", ["name": "AWS"], owner: 1) {
            delReply = $0
            deleted.fulfill()
        }
        await waitForPrompt(count: 1)
        prompter.answerLast(.once)
        await fulfillment(of: [deleted], timeout: 5)
        XCTAssertEqual(delReply?["result"] as? Bool, true)

        XCTAssertNil(bridge.ledger.answer(notebook: "/n/Report.ipynb", capability: "secrets:aws"))
        XCTAssertNil(bridge.ledger.answer(notebook: "/n/Report.ipynb", capability: "secrets.set:aws"))
        XCTAssertEqual(bridge.ledger.answer(notebook: "/n/Other.ipynb", capability: "secrets:aws"), .deny)
        XCTAssertEqual(bridge.ledger.answer(notebook: "/n/Blocked.ipynb", capability: "secrets"), .deny)

        // Re-adding "AWS" grants zero notebooks access: Report.ipynb must prompt again.
        try await secrets.add("aws-v2", name: "AWS")
        var readReply: [String: Any]?
        let rePrompted = expectation(description: "re-added secret prompts again")
        _ = startCall("secrets.get", ["name": "aws"], owner: 1) {
            readReply = $0
            rePrompted.fulfill()
        }
        await waitForPrompt(count: 2)
        XCTAssertEqual(prompter.asked[1].context, SecretPromptContext(label: "AWS", kind: .read(exists: true)))
        prompter.answerLast(.deny)
        await fulfillment(of: [rePrompted], timeout: 5)
        XCTAssertEqual(code(readReply), "denied")

        // Direct SharedSecrets.delete(revokingIn:) also revokes kept .always grants.
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:aws")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets.set:aws")
        let removed = try await secrets.delete("AWS", revokingIn: bridge.ledger)
        XCTAssertTrue(removed)
        XCTAssertNil(bridge.ledger.answer(notebook: "/n/Report.ipynb", capability: "secrets:aws"))
        XCTAssertNil(bridge.ledger.answer(notebook: "/n/Report.ipynb", capability: "secrets.set:aws"))
        XCTAssertEqual(bridge.ledger.answer(notebook: "/n/Blocked.ipynb", capability: "secrets"), .deny)
    }

    func testEnterItNowDefersAlwaysUntilSaveSucceedsDeduplicatesWaitersAndTracksMidFlightRename() async throws {
        // 1. Oversized value (>64 KiB) with "Save and Always Allow": fails AND records NO grant.
        let tooBig = String(repeating: "a", count: DeviceBridge.maxSecretBytes + 1)
        var bigReply: [String: Any]?
        let bigDone = expectation(description: "oversized enter-it-now fails without keeping grant")
        _ = startCall("secrets.get", ["name": "OpenAI"], owner: 1) {
            bigReply = $0
            bigDone.fulfill()
        }
        await waitForPrompt(count: 1)
        prompter.answerLast(.always, enteredValue: tooBig)
        await fulfillment(of: [bigDone], timeout: 5)
        XCTAssertEqual(code(bigReply), "failed")
        XCTAssertNil(bridge.ledger.answer(notebook: "/n/Report.ipynb", capability: "secrets:openai"))
        XCTAssertNil(store.itemsMap["openai"])

        // 2. Keychain write error with "Save and Always Allow": fails AND records NO grant,
        // so a subsequent call still offers "Enter it now" instead of returning null.
        var failReply: [String: Any]?
        let failDone = expectation(description: "failing keychain save records no grant")
        _ = startCall("secrets.get", ["name": "OpenAI"], owner: 1) {
            failReply = $0
            failDone.fulfill()
        }
        await waitForPrompt(count: 2)
        store.forcedFailure = "keychain write failed"
        prompter.answerLast(.always, enteredValue: "sk-valid")
        await fulfillment(of: [failDone], timeout: 5)
        store.forcedFailure = nil
        XCTAssertEqual(code(failReply), "failed")
        XCTAssertNil(bridge.ledger.answer(notebook: "/n/Report.ipynb", capability: "secrets:openai"))

        // Next call still sees exists == false and offers "Enter it now".
        var retryReply: [String: Any]?
        let retryDone = expectation(description: "retry still offers enter-it-now")
        _ = startCall("secrets.get", ["name": "OpenAI"], owner: 1) {
            retryReply = $0
            retryDone.fulfill()
        }
        await waitForPrompt(count: 3)
        XCTAssertEqual(prompter.asked[2].context, SecretPromptContext(label: "OpenAI", kind: .read(exists: false)))
        prompter.answerLast(.once, enteredValue: "sk-saved")
        await fulfillment(of: [retryDone], timeout: 5)
        XCTAssertEqual(retryReply?["result"] as? String, "sk-saved")

        // 3. Mid-flight rename during saveFromPrompt records BOTH .always and lastRead under the NEW path,
        // AND two concurrent callers joining the same prompt trigger only ONE Keychain write.
        let gated = GatedSecretStore()
        let gatedSuite = "secrets-enter-gated-\(UUID().uuidString)"
        let gatedDefaults = try XCTUnwrap(UserDefaults(suiteName: gatedSuite))
        defer { gatedDefaults.removePersistentDomain(forName: gatedSuite) }
        let gatedSecrets = SharedSecrets(store: gated, defaults: gatedDefaults, gateKey: gatedSuite)
        let gatedLedger = PermissionLedger(store: MemoryLedgerStore())
        let gatedPrompter = RecordingSecretPrompter()
        let gatedBridge = DeviceBridge(clipboard: nil, ledger: gatedLedger, appVersion: "")
        gatedBridge.ledgerPrompter = gatedPrompter
        gatedBridge.addSecrets(gatedSecrets)
        gatedBridge.setNotebook("/n/Old.ipynb", for: 1)

        let writePause = gated.pauseOnce { op, account in op == .write && account == "beta" }
        var r1: [String: Any]?
        var r2: [String: Any]?
        let d1 = expectation(description: "waiter 1")
        let d2 = expectation(description: "waiter 2")
        _ = startCall("secrets.get", ["name": "Beta"], owner: 1, on: gatedBridge) {
            r1 = $0
            d1.fulfill()
        }
        await waitForPrompt(count: 1, in: gatedPrompter)
        _ = startCall("secrets.get", ["name": "Beta"], owner: 1, on: gatedBridge) {
            r2 = $0
            d2.fulfill()
        }
        // Let the second call finish lookupForPrompt and join the open prompt.
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(gatedPrompter.asked.count, 1, "concurrent calls join a single Enter-it-now prompt")

        gatedPrompter.answerLast(.always, enteredValue: "beta-secret")
        let paused = await writePause.waitUntilPaused()
        XCTAssertEqual(paused, "write:beta")
        gatedBridge.notebookMoved(from: "/n/Old.ipynb", to: "/n/New.ipynb")
        writePause.resume()

        await fulfillment(of: [d1, d2], timeout: 5)
        XCTAssertEqual(r1?["result"] as? String, "beta-secret")
        XCTAssertEqual(r2?["result"] as? String, "beta-secret")
        XCTAssertEqual(gated.snapshotWriteCount(), 1, "concurrent waiters must share a single Keychain write")
        XCTAssertNil(gatedLedger.answer(notebook: "/n/Old.ipynb", capability: "secrets:beta"))
        XCTAssertEqual(gatedLedger.answer(notebook: "/n/New.ipynb", capability: "secrets:beta"), .always)
        XCTAssertNil(gatedDefaults.object(forKey: SharedSecrets.readKey(for: "beta", notebook: "/n/Old.ipynb")))
        XCTAssertNotNil(gatedDefaults.object(forKey: SharedSecrets.readKey(for: "beta", notebook: "/n/New.ipynb")))
    }

    func testPromptDoesNotKeepGrantWhenFileStampChangesWhilePromptIsUp() async throws {
        var stamp = "10:1:100"
        let stampedLedger = PermissionLedger(store: MemoryLedgerStore(), stamp: { _ in stamp }, log: nil)
        let stampedPrompter = RecordingSecretPrompter()
        let stampedBridge = DeviceBridge(clipboard: nil, ledger: stampedLedger, appVersion: "")
        stampedBridge.ledgerPrompter = stampedPrompter
        stampedBridge.addSecrets(secrets)
        stampedBridge.setNotebook("/n/Report.ipynb", for: 1)
        try await secrets.add("tok", name: "GitHub")

        // 1. Existing read prompt: file changes while prompt is up -> value returned once, .always NOT kept.
        var readReply: [String: Any]?
        let readDone = expectation(description: "read after stamp change")
        _ = startCall("secrets.get", ["name": "github"], owner: 1, on: stampedBridge) {
            readReply = $0
            readDone.fulfill()
        }
        await waitForPrompt(count: 1, in: stampedPrompter)
        stamp = "10:1:101"
        stampedPrompter.answerLast(.always)
        await fulfillment(of: [readDone], timeout: 5)
        XCTAssertEqual(readReply?["result"] as? String, "tok")
        XCTAssertNil(stampedLedger.answer(notebook: "/n/Report.ipynb", capability: "secrets:github"))

        // 2. "Don't Allow Any Secrets" while file changes -> denied once, "secrets" deny NOT kept.
        var denyAllReply: [String: Any]?
        let denyAllDone = expectation(description: "deny all after stamp change")
        _ = startCall("secrets.get", ["name": "github"], owner: 1, on: stampedBridge) {
            denyAllReply = $0
            denyAllDone.fulfill()
        }
        await waitForPrompt(count: 2, in: stampedPrompter)
        stamp = "10:1:102"
        stampedPrompter.answerLast(.deny, denyAllSecrets: true)
        await fulfillment(of: [denyAllDone], timeout: 5)
        XCTAssertEqual(code(denyAllReply), "denied")
        XCTAssertNil(stampedLedger.answer(notebook: "/n/Report.ipynb", capability: "secrets"))

        // 3. "Enter it now" Save and Always Allow while file changes -> saves & returns once, .always NOT kept.
        var enterReply: [String: Any]?
        let enterDone = expectation(description: "enter-it-now after stamp change")
        _ = startCall("secrets.get", ["name": "OpenAI"], owner: 1, on: stampedBridge) {
            enterReply = $0
            enterDone.fulfill()
        }
        await waitForPrompt(count: 3, in: stampedPrompter)
        stamp = "10:1:103"
        stampedPrompter.answerLast(.always, enteredValue: "sk-1")
        await fulfillment(of: [enterDone], timeout: 5)
        XCTAssertEqual(enterReply?["result"] as? String, "sk-1")
        XCTAssertNil(stampedLedger.answer(notebook: "/n/Report.ipynb", capability: "secrets:openai"))

        // 4. Replace prompt while file changes -> replaces once, secrets.set:* NOT kept.
        var setReply: [String: Any]?
        let setDone = expectation(description: "replace after stamp change")
        _ = startCall("secrets.set", ["name": "github", "value": "tok2"], owner: 1, on: stampedBridge) {
            setReply = $0
            setDone.fulfill()
        }
        await waitForPrompt(count: 4, in: stampedPrompter)
        stamp = "10:1:104"
        stampedPrompter.answerLast(.always)
        await fulfillment(of: [setDone], timeout: 5)
        XCTAssertTrue(setReply?["result"] is NSNull)
        XCTAssertNil(stampedLedger.answer(notebook: "/n/Report.ipynb", capability: "secrets.set:github"))
    }

    func testSecretCapabilityRejectsMixedCaseAndInvalidNames() {
        XCTAssertEqual(DeviceBridge.secretCapability("secrets:github"), .read("github"))
        XCTAssertEqual(DeviceBridge.secretCapability("secrets.set:github"), .set("github"))
        XCTAssertEqual(DeviceBridge.secretCapability("secrets.delete:github"), .delete("github"))

        for invalid in [
            "secrets",
            "secrets:",
            "secrets.set:",
            "secrets.delete:",
            "secrets:GitHub",
            "secrets.set:GitHub",
            "secrets.delete:GitHub",
            "secrets:bad name",
            "secrets:bad/name",
            "secrets.set:bad/name",
            "secrets.delete:bad/name",
            "secrets:" + String(repeating: "a", count: 65),
            "location",
        ] {
            XCTAssertNil(DeviceBridge.secretCapability(invalid), "expected nil for \(invalid)")
        }
    }

    func testSharedSecretsAddRejectsDuplicateAndCaseCollidingName() async throws {
        try await secrets.add("v1", name: "GitHub")
        for duplicate in ["GitHub", "github", "GITHUB"] {
            do {
                try await secrets.add("v2", name: duplicate)
                XCTFail("expected duplicate add for \(duplicate) to fail")
            } catch let error as DeviceCallError {
                XCTAssertEqual(error.code, "failed")
            } catch {
                XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(store.itemsMap["github"]?.value, "v1")
        XCTAssertEqual(store.itemsMap["github"]?.label, "GitHub")
    }

    func testPreAwaitSetDenyAndPostAwaitLookupGuards() async throws {
        // Pre-await secrets.set:<name> == .deny fails denied immediately without reading the store,
        // even for a secret that does not exist.
        bridge.ledger.record(.deny, notebook: "/n/Report.ipynb", capability: "secrets.set:missing")
        store.readCount = 0
        let preDenied = await call("secrets.set", ["name": "missing", "value": "x"], owner: 1)
        XCTAssertEqual(code(preDenied), "denied")
        XCTAssertEqual(store.readCount, 0)

        let gated = GatedSecretStore(initial: ["github": ("tok", "GitHub")])
        let gatedSuite = "secrets-lookup-guards-\(UUID().uuidString)"
        let gatedDefaults = try XCTUnwrap(UserDefaults(suiteName: gatedSuite))
        defer { gatedDefaults.removePersistentDomain(forName: gatedSuite) }
        let gatedSecrets = SharedSecrets(store: gated, defaults: gatedDefaults, gateKey: gatedSuite)
        let gatedLedger = PermissionLedger(store: MemoryLedgerStore())
        let gatedPrompter = RecordingSecretPrompter()
        let gatedBridge = DeviceBridge(clipboard: nil, ledger: gatedLedger, appVersion: "")
        gatedBridge.ledgerPrompter = gatedPrompter
        gatedBridge.addSecrets(gatedSecrets)
        gatedBridge.setNotebook("/n/A.ipynb", for: 1)

        // 1. Cancel during lookupForPrompt on secrets.get: replies cancelled, never prompts.
        let pGetCancel = gated.pauseOnce { op, acc in op == .read && acc == "github" }
        var getCancelReply: [String: Any]?
        let dGetCancel = expectation(description: "get cancel during lookup")
        let idGetCancel = startCall("secrets.get", ["name": "github"], owner: 1, on: gatedBridge) {
            getCancelReply = $0
            dGetCancel.fulfill()
        }
        _ = await pGetCancel.waitUntilPaused()
        _ = gatedBridge.handle(["id": idGetCancel, "cancel": true])
        pGetCancel.resume()
        await fulfillment(of: [dGetCancel], timeout: 5)
        XCTAssertEqual(code(getCancelReply), "cancelled")
        XCTAssertTrue(gatedPrompter.asked.isEmpty)

        // 2. Post-await .deny recorded during lookupForPrompt on secrets.get: fails denied, never prompts.
        let pGetDeny = gated.pauseOnce { op, acc in op == .read && acc == "github" }
        var getDenyReply: [String: Any]?
        let dGetDeny = expectation(description: "get deny during lookup")
        _ = startCall("secrets.get", ["name": "github"], owner: 1, on: gatedBridge) {
            getDenyReply = $0
            dGetDeny.fulfill()
        }
        _ = await pGetDeny.waitUntilPaused()
        gatedLedger.record(.deny, notebook: "/n/A.ipynb", capability: "secrets:github")
        pGetDeny.resume()
        await fulfillment(of: [dGetDeny], timeout: 5)
        XCTAssertEqual(code(getDenyReply), "denied")
        XCTAssertTrue(gatedPrompter.asked.isEmpty)
        gatedLedger.revoke(notebook: "/n/A.ipynb", capability: "secrets:github")

        // 3. Post-await namespace "secrets" .deny recorded during lookupForPrompt on secrets.get: fails denied.
        let pGetNsDeny = gated.pauseOnce { op, acc in op == .read && acc == "github" }
        var getNsDenyReply: [String: Any]?
        let dGetNsDeny = expectation(description: "get ns deny during lookup")
        _ = startCall("secrets.get", ["name": "github"], owner: 1, on: gatedBridge) {
            getNsDenyReply = $0
            dGetNsDeny.fulfill()
        }
        _ = await pGetNsDeny.waitUntilPaused()
        gatedLedger.record(.deny, notebook: "/n/A.ipynb", capability: "secrets")
        pGetNsDeny.resume()
        await fulfillment(of: [dGetNsDeny], timeout: 5)
        XCTAssertEqual(code(getNsDenyReply), "denied")
        XCTAssertTrue(gatedPrompter.asked.isEmpty)
        gatedLedger.revoke(notebook: "/n/A.ipynb", capability: "secrets")

        // 4. Post-await .always recorded during lookupForPrompt on secrets.get: returns value without prompting.
        let pGetAlways = gated.pauseOnce { op, acc in op == .read && acc == "github" }
        var getAlwaysReply: [String: Any]?
        let dGetAlways = expectation(description: "get always during lookup")
        _ = startCall("secrets.get", ["name": "github"], owner: 1, on: gatedBridge) {
            getAlwaysReply = $0
            dGetAlways.fulfill()
        }
        _ = await pGetAlways.waitUntilPaused()
        gatedLedger.record(.always, notebook: "/n/A.ipynb", capability: "secrets:github")
        pGetAlways.resume()
        await fulfillment(of: [dGetAlways], timeout: 5)
        XCTAssertEqual(getAlwaysReply?["result"] as? String, "tok")
        XCTAssertTrue(gatedPrompter.asked.isEmpty)
        gatedLedger.revoke(notebook: "/n/A.ipynb", capability: "secrets:github")

        // 5. Cancel during lookupForPrompt on secrets.set: replies cancelled, never prompts.
        let pSetCancel = gated.pauseOnce { op, acc in op == .read && acc == "github" }
        var setCancelReply: [String: Any]?
        let dSetCancel = expectation(description: "set cancel during lookup")
        let idSetCancel = startCall("secrets.set", ["name": "github", "value": "v2"], owner: 1, on: gatedBridge) {
            setCancelReply = $0
            dSetCancel.fulfill()
        }
        _ = await pSetCancel.waitUntilPaused()
        _ = gatedBridge.handle(["id": idSetCancel, "cancel": true])
        pSetCancel.resume()
        await fulfillment(of: [dSetCancel], timeout: 5)
        XCTAssertEqual(code(setCancelReply), "cancelled")
        XCTAssertTrue(gatedPrompter.asked.isEmpty)

        // 6. Post-await .deny & namespace deny & .always during lookupForPrompt on secrets.set.
        let pSetDeny = gated.pauseOnce { op, acc in op == .read && acc == "github" }
        var setDenyReply: [String: Any]?
        let dSetDeny = expectation(description: "set deny during lookup")
        _ = startCall("secrets.set", ["name": "github", "value": "v2"], owner: 1, on: gatedBridge) {
            setDenyReply = $0
            dSetDeny.fulfill()
        }
        _ = await pSetDeny.waitUntilPaused()
        gatedLedger.record(.deny, notebook: "/n/A.ipynb", capability: "secrets.set:github")
        pSetDeny.resume()
        await fulfillment(of: [dSetDeny], timeout: 5)
        XCTAssertEqual(code(setDenyReply), "denied")
        XCTAssertTrue(gatedPrompter.asked.isEmpty)
        gatedLedger.revoke(notebook: "/n/A.ipynb", capability: "secrets.set:github")

        let pSetNsDeny = gated.pauseOnce { op, acc in op == .read && acc == "github" }
        var setNsDenyReply: [String: Any]?
        let dSetNsDeny = expectation(description: "set ns deny during lookup")
        _ = startCall("secrets.set", ["name": "github", "value": "v2"], owner: 1, on: gatedBridge) {
            setNsDenyReply = $0
            dSetNsDeny.fulfill()
        }
        _ = await pSetNsDeny.waitUntilPaused()
        gatedLedger.record(.deny, notebook: "/n/A.ipynb", capability: "secrets")
        pSetNsDeny.resume()
        await fulfillment(of: [dSetNsDeny], timeout: 5)
        XCTAssertEqual(code(setNsDenyReply), "denied")
        XCTAssertTrue(gatedPrompter.asked.isEmpty)
        gatedLedger.revoke(notebook: "/n/A.ipynb", capability: "secrets")

        let pSetAlways = gated.pauseOnce { op, acc in op == .read && acc == "github" }
        var setAlwaysReply: [String: Any]?
        let dSetAlways = expectation(description: "set always during lookup")
        _ = startCall("secrets.set", ["name": "github", "value": "v2"], owner: 1, on: gatedBridge) {
            setAlwaysReply = $0
            dSetAlways.fulfill()
        }
        _ = await pSetAlways.waitUntilPaused()
        gatedLedger.record(.always, notebook: "/n/A.ipynb", capability: "secrets.set:github")
        pSetAlways.resume()
        await fulfillment(of: [dSetAlways], timeout: 5)
        XCTAssertTrue(setAlwaysReply?["result"] is NSNull)
        XCTAssertTrue(gatedPrompter.asked.isEmpty)
        gatedLedger.revoke(notebook: "/n/A.ipynb", capability: "secrets.set:github")

        // 7. Post-await notebook(for: owner) cleared during lookupForPrompt: fails denied, never prompts.
        let pNotebookCleared = gated.pauseOnce { op, acc in op == .read && acc == "github" }
        var nbReply: [String: Any]?
        let dNb = expectation(description: "notebook cleared during lookup")
        _ = startCall("secrets.get", ["name": "github"], owner: 1, on: gatedBridge) {
            nbReply = $0
            dNb.fulfill()
        }
        _ = await pNotebookCleared.waitUntilPaused()
        gatedBridge.setNotebook(nil, for: 1)
        pNotebookCleared.resume()
        await fulfillment(of: [dNb], timeout: 5)
        XCTAssertEqual(code(nbReply), "denied")
        XCTAssertTrue(gatedPrompter.asked.isEmpty)
    }

    func testUnusedReasonFlagsNeverReadAfterNinetyDaysEvenWithAllowedNotebook() async throws {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        clock = t0
        try await secrets.add("v1", name: "Dormant")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:dormant")

        let at40Days = try await secrets.all(ledger: bridge.ledger, now: t0.addingTimeInterval(40 * 86_400))
        XCTAssertNil(at40Days.first?.unusedReason, "allowed notebook and < 90d old is not unused")

        let at91Days = try await secrets.all(ledger: bridge.ledger, now: t0.addingTimeInterval(91 * 86_400))
        XCTAssertEqual(at91Days.first?.unusedReason, .neverRead, "never read after 90d is unused even with an allowed notebook")
    }

    func testPerformReplaceMidFlightRenameAttributesChangedByToNewPath() async throws {
        let gated = GatedSecretStore(initial: ["github": ("v1", "GitHub")])
        let gatedSuite = "secrets-replace-rename-\(UUID().uuidString)"
        let gatedDefaults = try XCTUnwrap(UserDefaults(suiteName: gatedSuite))
        defer { gatedDefaults.removePersistentDomain(forName: gatedSuite) }
        let gatedSecrets = SharedSecrets(store: gated, defaults: gatedDefaults, gateKey: gatedSuite)
        let gatedLedger = PermissionLedger(store: MemoryLedgerStore())
        let gatedBridge = DeviceBridge(clipboard: nil, ledger: gatedLedger, appVersion: "")
        gatedBridge.addSecrets(gatedSecrets)
        gatedBridge.setNotebook("/n/Old.ipynb", for: 1)
        gatedLedger.record(.always, notebook: "/n/Old.ipynb", capability: "secrets.set:github")

        let writePause = gated.pauseOnce { op, acc in op == .write && acc == "github" }
        var reply: [String: Any]?
        let done = expectation(description: "replace with mid-flight rename")
        _ = startCall("secrets.set", ["name": "github", "value": "v2"], owner: 1, on: gatedBridge) {
            reply = $0
            done.fulfill()
        }
        let paused = await writePause.waitUntilPaused()
        XCTAssertEqual(paused, "write:github")
        gatedBridge.notebookMoved(from: "/n/Old.ipynb", to: "/n/New.ipynb")
        writePause.resume()
        await fulfillment(of: [done], timeout: 5)
        XCTAssertTrue(reply?["result"] is NSNull)

        let summaries = try await gatedSecrets.all(ledger: gatedLedger)
        XCTAssertEqual(summaries.first?.changedBy, "/n/New.ipynb")
    }

    func testDuplicateAccountItemsDoNotCrashAndPreferNonNilLabel() async throws {
        @MainActor
        final class DuplicateItemsSecretStore: SecretStore {
            func read(_ account: String) async throws -> String? { account == "github" ? "tok" : nil }
            func write(_ value: String, to account: String, label: String) async throws {}
            func delete(_ account: String) async throws -> Bool { false }
            func accounts() async throws -> [String] { ["github", "github"] }
            func items() async throws -> [StoredSecret] {
                [
                    StoredSecret(account: "github", label: nil),
                    StoredSecret(account: "github", label: "GitHub"),
                ]
            }
        }

        let dupSuite = "secrets-dup-\(UUID().uuidString)"
        let dupDefaults = try XCTUnwrap(UserDefaults(suiteName: dupSuite))
        defer { dupDefaults.removePersistentDomain(forName: dupSuite) }
        let dupSecrets = SharedSecrets(store: DuplicateItemsSecretStore(), defaults: dupDefaults, gateKey: dupSuite)
        let dupLedger = PermissionLedger(store: MemoryLedgerStore())
        dupLedger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:github")

        let names = try await dupSecrets.allowedNames(for: "/n/Report.ipynb", ledger: dupLedger)
        XCTAssertEqual(names, ["GitHub"])
        let summaries = try await dupSecrets.all(ledger: dupLedger)
        XCTAssertEqual(summaries.map(\.label), ["GitHub"])
    }

    // MARK: PR #1038 review coverage

    func testCoalescedEnterItNowWaiterAfterExternalEditCannotBypassFileStampAndPreservesPromptLabel() async throws {
        // Medium #1: If the file changes externally while an "Enter it now" prompt is open
        // (S1 -> S2) and a second concurrent secrets.get joins the open prompt after the edit,
        // neither waiter may persist `.always` against S2 — and `.always` recording is only
        // attempted once across coalesced waiters (`!save.recordedAlways`).
        var stamp = "10:1:100"
        var stampCalls = 0
        let stampedLedger = PermissionLedger(store: MemoryLedgerStore(), stamp: { _ in
            stampCalls += 1
            return stamp
        }, log: nil)
        let stampedPrompter = RecordingSecretPrompter()
        let stampedBridge = DeviceBridge(clipboard: nil, ledger: stampedLedger, appVersion: "")
        stampedBridge.ledgerPrompter = stampedPrompter
        stampedBridge.addSecrets(secrets)
        stampedBridge.setNotebook("/n/Report.ipynb", for: 1)

        var r1: [String: Any]?
        var r2: [String: Any]?
        let d1 = expectation(description: "waiter 1")
        let d2 = expectation(description: "waiter 2")
        _ = startCall("secrets.get", ["name": "OpenAI"], owner: 1, on: stampedBridge) {
            r1 = $0
            d1.fulfill()
        }
        await waitForPrompt(count: 1, in: stampedPrompter)

        // External file edit happens while the prompt is open, THEN Waiter 2 joins.
        stamp = "10:1:101"
        _ = startCall("secrets.get", ["name": "OpenAI"], owner: 1, on: stampedBridge) {
            r2 = $0
            d2.fulfill()
        }
        try await Task.sleep(for: .milliseconds(40))
        XCTAssertEqual(stampedPrompter.asked.count, 1, "second call joins the open prompt")

        stampCalls = 0
        stampedPrompter.answerLast(.always, enteredValue: "sk-entered")
        await fulfillment(of: [d1, d2], timeout: 5)
        XCTAssertEqual(r1?["result"] as? String, "sk-entered")
        XCTAssertEqual(r2?["result"] as? String, "sk-entered")
        XCTAssertEqual(
            stampCalls,
            1,
            "coalesced waiters must attempt .always persistence only once (!save.recordedAlways)"
        )
        XCTAssertNil(
            stampedLedger.answer(notebook: "/n/Report.ipynb", capability: "secrets:openai"),
            "waiter joining after external edit must not bypass the opening prompt's FileStamp"
        )

        // Part 2 (isolates `unlessChangedSince: resolution.seen` AND `resolution.label`):
        // Call 1 ("MyToken") opens the prompt at 10:1:101, external edit advances the stamp
        // to 10:1:102, Call 2 ("mytoken") joins at 10:1:102, and Call 1 CANCELS so Call 2
        // is the sole surviving waiter reaching `ledger.record(.always, ...)`. Answering
        // Save and Always Allow must preserve "MyToken" as the label AND drop `.always`
        // because the opening prompt's stamp (10:1:101) no longer matches 10:1:102.
        var labelReply1: [String: Any]?
        var labelReply2: [String: Any]?
        let ld1 = expectation(description: "cancelled initiator")
        let ld2 = expectation(description: "remaining waiter")
        let id1 = startCall("secrets.get", ["name": "MyToken"], owner: 1, on: stampedBridge) {
            labelReply1 = $0
            ld1.fulfill()
        }
        await waitForPrompt(count: 2, in: stampedPrompter)
        stamp = "10:1:102"
        _ = startCall("secrets.get", ["name": "mytoken"], owner: 1, on: stampedBridge) {
            labelReply2 = $0
            ld2.fulfill()
        }
        try await Task.sleep(for: .milliseconds(40))
        _ = stampedBridge.handle(["id": id1, "cancel": true])
        await fulfillment(of: [ld1], timeout: 5)
        XCTAssertEqual(code(labelReply1), "cancelled")

        stampedPrompter.answerLast(.always, enteredValue: "tok-val")
        await fulfillment(of: [ld2], timeout: 5)
        XCTAssertEqual(labelReply2?["result"] as? String, "tok-val")
        XCTAssertEqual(secrets.label(for: "mytoken"), "MyToken")
        XCTAssertEqual(store.itemsMap["mytoken"]?.label, "MyToken")
        XCTAssertNil(
            stampedLedger.answer(notebook: "/n/Report.ipynb", capability: "secrets:mytoken"),
            "surviving waiter joined after external edit must still check opening prompt's resolution.seen"
        )
    }

    func testNamespaceDenyFiltersAllSummaryAndAllowedNamesDirectly() async throws {
        // Medium #3: Direct checks on SharedSecrets.allowedNames and SharedSecrets.all
        // when a notebook has both an older per-name `.always` row AND a kept `"secrets"` `.deny`.
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        clock = t0
        try await secrets.add("tok", name: "GitHub")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets:github")
        bridge.ledger.record(.always, notebook: "/n/Report.ipynb", capability: "secrets.set:github")
        bridge.ledger.record(.deny, notebook: "/n/Report.ipynb", capability: "secrets")

        let allowed = try await secrets.allowedNames(for: "/n/Report.ipynb", ledger: bridge.ledger)
        XCTAssertEqual(allowed, [], "allowedNames must return [] when 'secrets' is denied")

        let summaries = try await secrets.all(ledger: bridge.ledger, now: t0.addingTimeInterval(35 * 86_400))
        let summary = try XCTUnwrap(summaries.first)
        XCTAssertEqual(summary.allowedNotebooks, [], "all() must filter notebooks with a 'secrets' deny")
        XCTAssertEqual(summary.unusedReason, .noNotebookAccess, "secret with only denied-all notebook counts as having no access")
    }

    func testOrphanKeychainItemsRecoverLabelInReplaceAndLookupForPrompt() async throws {
        // Medium #3: Orphan Keychain items (no UserDefaults meta key) recover their saved
        // display spelling from `store.items()` in both `replace` and `lookupForPrompt`.
        store.itemsMap["github"] = (value: "v1", label: "GitHub")
        defaults.removeObject(forKey: SharedSecrets.metaKey(for: "github"))
        XCTAssertNil(secrets.label(for: "github"))

        try await secrets.replace("v2", name: "github", by: SharedSecrets.settingsActor)
        XCTAssertEqual(secrets.label(for: "github"), "GitHub")
        let summaries = try await secrets.all(ledger: bridge.ledger)
        XCTAssertEqual(summaries.first(where: { $0.account == "github" })?.label, "GitHub")

        // Orphan item in lookupForPrompt (via lowercase secrets.get) displays "OpenAI".
        store.itemsMap["openai"] = (value: "sk-1", label: "OpenAI")
        defaults.removeObject(forKey: SharedSecrets.metaKey(for: "openai"))
        XCTAssertNil(secrets.label(for: "openai"))

        var reply: [String: Any]?
        let done = expectation(description: "orphan prompt uses keychain label")
        _ = startCall("secrets.get", ["name": "openai"], owner: 1) {
            reply = $0
            done.fulfill()
        }
        await waitForPrompt(count: 1)
        XCTAssertEqual(prompter.asked[0].context, SecretPromptContext(label: "OpenAI", kind: .read(exists: true)))
        prompter.answerLast(.once)
        await fulfillment(of: [done], timeout: 5)
        XCTAssertEqual(reply?["result"] as? String, "sk-1")
    }

    func testPostAwaitSetMissingSecretDeniesBeforeFailedWhenAccessChangesDuringLookup() async throws {
        // Low #1: In handleSecretSet, post-await notebook/deny/prompter checks run BEFORE
        // `guard exists` so a missing name replies `denied` rather than leaking `failed`.
        let gated = GatedSecretStore()
        let gatedSuite = "secrets-set-post-await-oracle-\(UUID().uuidString)"
        let gatedDefaults = try XCTUnwrap(UserDefaults(suiteName: gatedSuite))
        defer { gatedDefaults.removePersistentDomain(forName: gatedSuite) }
        let gatedSecrets = SharedSecrets(store: gated, defaults: gatedDefaults, gateKey: gatedSuite)
        let gatedLedger = PermissionLedger(store: MemoryLedgerStore())
        let gatedPrompter = RecordingSecretPrompter()
        let gatedBridge = DeviceBridge(clipboard: nil, ledger: gatedLedger, appVersion: "")
        gatedBridge.ledgerPrompter = gatedPrompter
        gatedBridge.addSecrets(gatedSecrets)
        gatedBridge.setNotebook("/n/A.ipynb", for: 1)

        // 1. Denied during lookupForPrompt on a MISSING secret -> replies `denied` (not `failed`).
        let p1 = gated.pauseOnce { op, acc in op == .read && acc == "absent" }
        var r1: [String: Any]?
        let d1 = expectation(description: "missing secret denied during lookup")
        _ = startCall("secrets.set", ["name": "absent", "value": "x"], owner: 1, on: gatedBridge) {
            r1 = $0
            d1.fulfill()
        }
        _ = await p1.waitUntilPaused()
        gatedLedger.record(.deny, notebook: "/n/A.ipynb", capability: "secrets.set:absent")
        p1.resume()
        await fulfillment(of: [d1], timeout: 5)
        XCTAssertEqual(code(r1), "denied")
        XCTAssertTrue(gatedPrompter.asked.isEmpty)
        gatedLedger.revoke(notebook: "/n/A.ipynb", capability: "secrets.set:absent")

        // 2. Prompter disappears during lookupForPrompt on a MISSING secret -> replies `denied` (not `failed`).
        let p2 = gated.pauseOnce { op, acc in op == .read && acc == "absent" }
        var r2: [String: Any]?
        let d2 = expectation(description: "missing secret loses prompter during lookup")
        _ = startCall("secrets.set", ["name": "absent", "value": "x"], owner: 1, on: gatedBridge) {
            r2 = $0
            d2.fulfill()
        }
        _ = await p2.waitUntilPaused()
        gatedBridge.ledgerPrompter = nil
        p2.resume()
        await fulfillment(of: [d2], timeout: 5)
        XCTAssertEqual(code(r2), "denied")
        XCTAssertTrue(gatedPrompter.asked.isEmpty)
    }
}
