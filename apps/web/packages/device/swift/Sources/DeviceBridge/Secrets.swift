import Foundation
import Security

// `device.secrets` (docs/secrets.md, docs/protocol.md "Secrets"): one shared
// set of named secrets in the keychain, on this device only, with read and
// change access granted per notebook and per name through the ledger.
// Each item is a generic password under service `ganymede.device.secrets`,
// account the lowercase secret name, label `Ganymede secret “<label>”` with
// the spelling first saved. Nothing about a notebook lives in the keychain;
// metadata (saved/changed timestamps, last changer) and per-notebook read
// timestamps sit in the App Group's UserDefaults.

/// One secret item's account and display label as reported by `SecretStore.items()`.
public struct StoredSecret: Hashable, Sendable {
    /// Lowercase secret name (`kSecAttrAccount`).
    public let account: String
    /// First-saved display label extracted from `kSecAttrLabel`, when present.
    public let label: String?

    public init(account: String, label: String? = nil) {
        self.account = account
        self.label = label
    }
}

/// Where secrets live, behind a protocol so tests needn't touch the
/// keychain. Accounts are lowercase ASCII secret names. Calls are
/// asynchronous so implementations (such as `KeychainSecretStore`) run off
/// the main actor.
public protocol SecretStore: Sendable {
    /// The value, or nil when there is none.
    func read(_ account: String) async throws -> String?
    /// Saves `value` under `account`. `label` is set on creation and left
    /// alone when replacing an existing item so the first spelling survives.
    func write(_ value: String, to account: String, label: String) async throws
    /// Whether there was one to delete.
    func delete(_ account: String) async throws -> Bool
    /// Every account the store holds.
    func accounts() async throws -> [String]
    /// Every item the store holds, with its display label when available.
    func items() async throws -> [StoredSecret]
}

/// Unambiguous alias for `SecretStore` when a consumer module defines its own
/// `SecretStore` protocol (since the `DeviceBridge` class shadows the module name).
public typealias DeviceSecretStore = SecretStore

public extension SecretStore {
    func items() async throws -> [StoredSecret] {
        try await accounts().map { StoredSecret(account: $0, label: nil) }
    }
}

/// A secret store that can't be reached now: before the device's first
/// unlock since it started, the keychain refuses. Calls fail
/// `unavailable`.
public struct SecretStoreLocked: Error, Sendable {
    public init() {}
}

/// A parsed per-secret ledger capability: `secrets:<name>`,
/// `secrets.set:<name>`, or `secrets.delete:<name>`.
public enum SecretCapability: Equatable, Sendable {
    case read(String)
    case set(String)
    case delete(String)

    /// The lowercase secret name this capability refers to.
    public var name: String {
        switch self {
        case let .read(name), let .set(name), let .delete(name): return name
        }
    }
}

/// Why a secret is flagged "Unused" in Settings › Device (docs/secrets.md).
public enum SecretUnusedReason: Equatable, Sendable {
    /// Nothing has read it for more than 90 days since this date.
    case unreadSince(Date)
    /// No notebook currently has access and it was saved or last read more
    /// than 30 days ago.
    case noNotebookAccess
    /// Never read (saved more than 90 days ago, or an orphaned keychain item
    /// with no index entry, such as after an iOS app reinstall).
    case neverRead
}

/// One notebook's access to a shared secret, for Settings › Device.
public struct SecretNotebookAccess: Hashable, Sendable {
    public let notebook: String
    public let canRead: Bool
    public let canChange: Bool
    public let lastRead: Date?

    public var notebookName: String {
        URL(fileURLWithPath: notebook).lastPathComponent
    }

    public init(notebook: String, canRead: Bool, canChange: Bool, lastRead: Date?) {
        self.notebook = notebook
        self.canRead = canRead
        self.canChange = canChange
        self.lastRead = lastRead
    }
}

/// One shared secret as Settings › Device lists it: never the value.
public struct SecretSummary: Equatable, Sendable, Identifiable {
    public var id: String { account }
    /// Lowercase keychain account name.
    public let account: String
    /// First-saved display label.
    public let label: String
    public let savedAt: Date?
    public let changedAt: Date?
    /// Notebook path or `"Settings"` that last saved or changed the value.
    public let changedBy: String?
    /// Most recent read across any notebook, or nil if never read.
    public let lastRead: Date?
    public let allowedNotebooks: [SecretNotebookAccess]
    public let unusedReason: SecretUnusedReason?

    public init(
        account: String,
        label: String,
        savedAt: Date?,
        changedAt: Date?,
        changedBy: String?,
        lastRead: Date?,
        allowedNotebooks: [SecretNotebookAccess],
        unusedReason: SecretUnusedReason?
    ) {
        self.account = account
        self.label = label
        self.savedAt = savedAt
        self.changedAt = changedAt
        self.changedBy = changedBy
        self.lastRead = lastRead
        self.allowedNotebooks = allowedNotebooks
        self.unusedReason = unusedReason
    }
}

/// A FIFO asynchronous lock on the main actor. Operations wait their turn in
/// submission order without blocking the main thread, and instances sharing
/// the same `gateKey` share one gate so bridge calls and Settings edits
/// cannot interleave.
@MainActor
private final class SerialGate {
    @MainActor
    private final class Waiter {
        var onGrant: (() -> Void)?
        var onCancel: (() -> Void)?
    }

    private final class WeakGate {
        weak var value: SerialGate?
        init(_ value: SerialGate) { self.value = value }
    }

    private static var registry: [String: WeakGate] = [:]

    static func shared(for gateKey: String) -> SerialGate {
        registry = registry.filter { $0.value.value != nil }
        if let existing = registry[gateKey]?.value { return existing }
        let gate = SerialGate()
        registry[gateKey] = WeakGate(gate)
        return gate
    }

    private var locked = false
    private var waiters: [Waiter] = []

    func withLock<T>(_ body: @MainActor () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        try Task.checkCancellation()
        return try await body()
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

/// Shared named secrets and their metadata index (docs/secrets.md).
/// Instances backed by the same keychain and UserDefaults suite share state
/// and serialize mutations per `gateKey`.
@MainActor
public final class SharedSecrets {
    /// Prefix for per-secret metadata dictionaries (`<prefix><lower-name>`).
    nonisolated public static let metaKeyPrefix = "ganymede.device.secrets.meta."
    /// Prefix for per-notebook read timestamps (`<prefix><lower-name>\u{1F}<notebook>`).
    nonisolated public static let readKeyPrefix = "ganymede.device.secrets.read."
    /// Separates `<lower-name>` from `<notebook>` in read-time keys.
    nonisolated public static let unitSeparator = "\u{1F}"
    /// Minimum interval between UserDefaults rewrites for one notebook's reads
    /// of one secret (1 hour).
    nonisolated public static let readUpdateInterval: TimeInterval = 3600
    /// Unread threshold for flagging a secret as Unused (90 days).
    nonisolated public static let unusedUnreadInterval: TimeInterval = 90 * 86_400
    /// No-allowed-notebook threshold for flagging a secret as Unused (30 days).
    nonisolated public static let unusedNoAccessInterval: TimeInterval = 30 * 86_400
    /// Actor recorded in metadata when a secret is saved or changed in Settings
    /// or via the "Enter it now" prompt.
    nonisolated public static let settingsActor = "Settings"

    private let store: SecretStore
    private let defaults: UserDefaults
    private let gate: SerialGate
    private let now: @MainActor () -> Date

    public init(
        store: SecretStore? = nil,
        defaults: UserDefaults = .standard,
        gateKey: String = "ganymede.device.secrets",
        now: @escaping @MainActor () -> Date = Date.init
    ) {
        self.store = store ?? KeychainSecretStore()
        self.defaults = defaults
        self.gate = SerialGate.shared(for: gateKey)
        self.now = now
    }

    // MARK: Index keys

    public static func metaKey(for lowerName: String) -> String {
        metaKeyPrefix + lowerName
    }

    public static func readKey(for lowerName: String, notebook: String) -> String {
        readKeyPrefix + lowerName + unitSeparator + notebook
    }

    private static func splitReadKey(_ key: String) -> (account: String, notebook: String)? {
        guard key.hasPrefix(readKeyPrefix) else { return nil }
        let rest = key.dropFirst(readKeyPrefix.count)
        guard let cut = rest.firstIndex(of: Character(unitSeparator)) else { return nil }
        let account = String(rest[..<cut])
        let notebook = String(rest[rest.index(after: cut)...])
        guard !account.isEmpty, !notebook.isEmpty else { return nil }
        return (account, notebook)
    }

    private struct Meta {
        var label: String?
        var savedAt: Date?
        var changedAt: Date?
        var changedBy: String?

        var dictionary: [String: Any] {
            var dict: [String: Any] = [:]
            if let label { dict["label"] = label }
            if let savedAt { dict["savedAt"] = savedAt }
            if let changedAt { dict["changedAt"] = changedAt }
            if let changedBy { dict["changedBy"] = changedBy }
            return dict
        }

        static func from(_ object: Any?) -> Meta? {
            guard let dict = object as? [String: Any] else { return nil }
            return Meta(
                label: dict["label"] as? String,
                savedAt: dict["savedAt"] as? Date,
                changedAt: dict["changedAt"] as? Date,
                changedBy: dict["changedBy"] as? String
            )
        }
    }

    private func loadMeta(for lowerName: String) -> Meta? {
        Meta.from(defaults.dictionary(forKey: Self.metaKey(for: lowerName)))
    }

    private func saveMeta(_ meta: Meta, for lowerName: String) {
        defaults.set(meta.dictionary, forKey: Self.metaKey(for: lowerName))
    }

    /// The first-saved display label for `name` from the local index, if known.
    public func label(for name: String) -> String? {
        loadMeta(for: name.lowercased())?.label
    }

    /// When `name` was last changed according to the local index, if known.
    public func changedAt(for name: String) -> Date? {
        loadMeta(for: name.lowercased())?.changedAt
    }

    /// Every notebook path referenced in read-time keys or last-changer metadata,
    /// so folder renames move them even if ledger grants were already moved.
    public func trackedNotebooks() -> Set<String> {
        var paths: Set<String> = []
        for (key, value) in defaults.dictionaryRepresentation() {
            if let (_, notebook) = Self.splitReadKey(key) {
                paths.insert(notebook)
            } else if key.hasPrefix(Self.metaKeyPrefix),
                      let meta = Meta.from(value),
                      let actor = meta.changedBy,
                      actor != Self.settingsActor {
                paths.insert(actor)
            }
        }
        return paths
    }

    /// Computes why a secret is flagged "Unused", or nil if still active.
    public static func unusedReason(
        savedAt: Date?,
        lastRead: Date?,
        hasAllowedNotebook: Bool,
        now: Date
    ) -> SecretUnusedReason? {
        // Keychain item with no index entry (e.g. survived iOS app reinstall).
        if savedAt == nil && lastRead == nil {
            return .neverRead
        }
        if !hasAllowedNotebook {
            if let reference = lastRead ?? savedAt, now.timeIntervalSince(reference) > unusedNoAccessInterval {
                return .noNotebookAccess
            }
        }
        if let lastRead {
            if now.timeIntervalSince(lastRead) > unusedUnreadInterval {
                return .unreadSince(lastRead)
            }
        } else if let savedAt, now.timeIntervalSince(savedAt) > unusedUnreadInterval {
            return .neverRead
        }
        return nil
    }

    // MARK: Operations

    /// Adds a new secret from Settings. Fails if the name/value is invalid or
    /// a secret with the same case-insensitive name already exists.
    public func add(_ value: String, name: String) async throws {
        try DeviceBridge.validateSecretName(name, method: "secrets.add")
        try DeviceBridge.validateSecretValue(value, method: "secrets.add")
        let account = name.lowercased()
        try await gate.withLock {
            if try await self.store.read(account) != nil {
                let existing = self.loadMeta(for: account)?.label ?? name
                throw DeviceCallError("failed", "a secret named “\(existing)” already exists")
            }
            try await self.store.write(value, to: account, label: name)
            let timestamp = self.now()
            self.saveMeta(
                Meta(label: name, savedAt: timestamp, changedAt: timestamp, changedBy: Self.settingsActor),
                for: account
            )
        }
    }

    /// Replaces an existing secret's value (from Settings or `device.secrets.set`).
    /// Fails with `"no secret named “<name>”: add it in Settings › Device"` if
    /// no secret with that name exists.
    public func replace(_ value: String, name: String, by actor: String = settingsActor) async throws {
        try await replace(value, name: name, resolveActor: { actor })
    }

    func replace(_ value: String, name: String, resolveActor: @escaping @MainActor () -> String?) async throws {
        try DeviceBridge.validateSecretName(name, method: "secrets.set")
        try DeviceBridge.validateSecretValue(value, method: "secrets.set")
        let account = name.lowercased()
        try await gate.withLock {
            guard try await self.store.read(account) != nil else {
                throw DeviceCallError("failed", "no secret named “\(name)”: add it in Settings › Device")
            }
            let existingMeta = self.loadMeta(for: account)
            let displayLabel: String
            if let metaLabel = existingMeta?.label {
                displayLabel = metaLabel
            } else {
                let items = try await self.store.items()
                displayLabel = items.first { $0.account == account }?.label ?? name
            }
            try await self.store.write(value, to: account, label: displayLabel)
            let timestamp = self.now()
            let currentActor = resolveActor() ?? Self.settingsActor
            self.saveMeta(
                Meta(
                    label: displayLabel,
                    savedAt: existingMeta?.savedAt ?? timestamp,
                    changedAt: timestamp,
                    changedBy: currentActor
                ),
                for: account
            )
        }
    }

    /// Saves a value entered by the person in `get`'s "Enter it now" prompt.
    /// Creates the secret if missing (keeping `name` as the first-saved label),
    /// or replaces preserving existing label/savedAt if it appeared meanwhile.
    func saveFromPrompt(_ value: String, name: String) async throws {
        try DeviceBridge.validateSecretName(name, method: "secrets.get")
        try DeviceBridge.validateSecretValue(value, method: "secrets.get")
        let account = name.lowercased()
        try await gate.withLock {
            let existingMeta = self.loadMeta(for: account)
            let exists = try await self.store.read(account) != nil
            let displayLabel: String
            if exists, let metaLabel = existingMeta?.label {
                displayLabel = metaLabel
            } else if exists {
                let items = try await self.store.items()
                displayLabel = items.first { $0.account == account }?.label ?? name
            } else {
                displayLabel = name
            }
            try await self.store.write(value, to: account, label: displayLabel)
            let timestamp = self.now()
            self.saveMeta(
                Meta(
                    label: displayLabel,
                    savedAt: exists ? (existingMeta?.savedAt ?? timestamp) : timestamp,
                    changedAt: timestamp,
                    changedBy: Self.settingsActor
                ),
                for: account
            )
        }
    }

    /// Checks whether `rawName` exists in the keychain and returns its display
    /// label (first-saved spelling if known, else `rawName`), for prompt setup.
    func lookupForPrompt(_ rawName: String) async throws -> (exists: Bool, label: String) {
        let account = rawName.lowercased()
        return try await gate.withLock {
            let exists = try await self.store.read(account) != nil
            if let metaLabel = self.loadMeta(for: account)?.label {
                return (exists, metaLabel)
            }
            if exists {
                let items = try await self.store.items()
                if let storedLabel = items.first(where: { $0.account == account })?.label {
                    return (true, storedLabel)
                }
            }
            return (exists, rawName)
        }
    }

    /// Reads a secret for `notebook` and records its read timestamp (throttled
    /// to at most once an hour) when the secret exists.
    public func value(_ name: String, reader notebook: String) async throws -> String? {
        try await value(name, resolveReader: { notebook })
    }

    func value(_ name: String, resolveReader: @escaping @MainActor () -> String?) async throws -> String? {
        let account = name.lowercased()
        return try await gate.withLock {
            guard let secret = try await self.store.read(account) else { return nil }
            if let notebook = resolveReader() {
                self.recordReadUnlocked(account, notebook: notebook, at: self.now())
            }
            return secret
        }
    }

    /// Reads a secret's value for Settings' Reveal (after device authentication);
    /// does not count as a notebook read.
    public func reveal(_ name: String) async throws -> String? {
        let account = name.lowercased()
        return try await gate.withLock {
            try await self.store.read(account)
        }
    }

    /// Deletes a secret from the keychain and removes all of its index keys.
    /// When `ledger` is given, also revokes kept `always` read/change grants
    /// for that secret across all notebooks (leaving `deny` answers intact) so
    /// re-adding the same name later never silently re-grants access.
    /// Returns whether there was a keychain item to delete.
    @discardableResult
    public func delete(_ name: String, revokingIn ledger: PermissionLedger? = nil) async throws -> Bool {
        let account = name.lowercased()
        return try await gate.withLock {
            let existed = try await self.store.delete(account)
            self.removeIndexKeysUnlocked(for: account)
            if let ledger {
                ledger.revokeAlways(capability: DeviceBridge.secretReadCapability(account))
                ledger.revokeAlways(capability: DeviceBridge.secretSetCapability(account))
            }
            return existed
        }
    }

    /// Names of existing secrets `notebook` has a kept read "always" for, sorted.
    public func allowedNames(for notebook: String, ledger: PermissionLedger) async throws -> [String] {
        try await gate.withLock {
            try await self.allowedNamesUnlocked(for: notebook, ledger: ledger)
        }
    }

    private func allowedNamesUnlocked(for notebook: String, ledger: PermissionLedger) async throws -> [String] {
        if ledger.answer(notebook: notebook, capability: "secrets") == .deny {
            return []
        }
        let items = try await store.items()
        let byAccount = Dictionary(items.map { ($0.account, $0) }, uniquingKeysWith: { first, second in
            first.label != nil ? first : second
        })
        var allowed: [String] = []
        var seen: Set<String> = []
        for grant in ledger.grants where grant.notebook == notebook && grant.answer == .always {
            guard case let .read(account) = DeviceBridge.secretCapability(grant.capability),
                  seen.insert(account).inserted,
                  let item = byAccount[account]
            else { continue }
            let display = loadMeta(for: account)?.label ?? item.label ?? account
            allowed.append(display)
        }
        return allowed.sorted { lhs, rhs in
            let order = lhs.localizedCaseInsensitiveCompare(rhs)
            return order == .orderedSame ? lhs < rhs : order == .orderedAscending
        }
    }

    /// Lists every secret in the keychain with metadata, allowed notebooks,
    /// last-read timestamps, and Unused flagging for Settings › Device.
    /// Reconciles the UserDefaults index against the keychain (dropping stale
    /// index keys for items no longer in the keychain).
    public func all(ledger: PermissionLedger, now overrideNow: Date? = nil) async throws -> [SecretSummary] {
        try await gate.withLock {
            let items = try await self.store.items()
            let current = overrideNow ?? self.now()
            let byAccount = Dictionary(items.map { ($0.account, $0) }, uniquingKeysWith: { first, second in
                first.label != nil ? first : second
            })

            // Drop orphan index entries that have no keychain item.
            let snapshot = self.defaults.dictionaryRepresentation()
            var readTimesByAccount: [String: [String: Date]] = [:]
            var metaByAccount: [String: Meta] = [:]
            for (key, value) in snapshot {
                if key.hasPrefix(Self.metaKeyPrefix) {
                    let account = String(key.dropFirst(Self.metaKeyPrefix.count))
                    if byAccount[account] == nil {
                        self.defaults.removeObject(forKey: key)
                    } else if let meta = Meta.from(value) {
                        metaByAccount[account] = meta
                    }
                } else if let (account, notebook) = Self.splitReadKey(key) {
                    if byAccount[account] == nil {
                        self.defaults.removeObject(forKey: key)
                    } else if let date = value as? Date {
                        var map = readTimesByAccount[account] ?? [:]
                        if let existing = map[notebook], existing > date {
                            map[notebook] = existing
                        } else {
                            map[notebook] = date
                        }
                        readTimesByAccount[account] = map
                    }
                }
            }

            // Collect per-secret notebook grants from the ledger (filtering out
            // notebooks that denied the whole `secrets` namespace).
            let grants = ledger.grants
            let deniedAll = Set(grants.compactMap { $0.capability == "secrets" && $0.answer == .deny ? $0.notebook : nil })
            var readAccess: [String: Set<String>] = [:]
            var changeAccess: [String: Set<String>] = [:]
            for grant in grants where grant.answer == .always && !deniedAll.contains(grant.notebook) {
                switch DeviceBridge.secretCapability(grant.capability) {
                case let .read(account):
                    readAccess[account, default: []].insert(grant.notebook)
                case let .set(account):
                    changeAccess[account, default: []].insert(grant.notebook)
                case .delete, nil:
                    break
                }
            }

            let summaries = byAccount.values.map { item -> SecretSummary in
                let account = item.account
                let meta = metaByAccount[account]
                let label = meta?.label ?? item.label ?? account
                let readTimes = readTimesByAccount[account] ?? [:]
                let lastRead = readTimes.values.max()
                let readers = readAccess[account] ?? []
                let changers = changeAccess[account] ?? []
                let notebooks = readers.union(changers).sorted().map { notebook in
                    SecretNotebookAccess(
                        notebook: notebook,
                        canRead: readers.contains(notebook),
                        canChange: changers.contains(notebook),
                        lastRead: readTimes[notebook]
                    )
                }
                let reason = Self.unusedReason(
                    savedAt: meta?.savedAt,
                    lastRead: lastRead,
                    hasAllowedNotebook: !notebooks.isEmpty,
                    now: current
                )
                return SecretSummary(
                    account: account,
                    label: label,
                    savedAt: meta?.savedAt,
                    changedAt: meta?.changedAt,
                    changedBy: meta?.changedBy,
                    lastRead: lastRead,
                    allowedNotebooks: notebooks,
                    unusedReason: reason
                )
            }

            return summaries.sorted { lhs, rhs in
                let lhsUnused = lhs.unusedReason != nil
                let rhsUnused = rhs.unusedReason != nil
                if lhsUnused != rhsUnused { return lhsUnused }
                let order = lhs.label.localizedCaseInsensitiveCompare(rhs.label)
                return order == .orderedSame ? lhs.account < rhs.account : order == .orderedAscending
            }
        }
    }

    /// Records a notebook's read of `lowerName`, throttled to at most once an
    /// hour and always keeping the later of the stored and new dates.
    public func recordRead(_ name: String, notebook: String, at date: Date? = nil) {
        recordReadUnlocked(name.lowercased(), notebook: notebook, at: date ?? now())
    }

    private func recordReadUnlocked(_ lowerName: String, notebook: String, at date: Date) {
        let key = Self.readKey(for: lowerName, notebook: notebook)
        if let existing = defaults.object(forKey: key) as? Date {
            if date <= existing { return }
            if date.timeIntervalSince(existing) < Self.readUpdateInterval { return }
        }
        defaults.set(date, forKey: key)
    }

    /// A notebook was renamed or moved: its read-time keys and any last-changer
    /// metadata follow its new path. Nothing in the keychain changes.
    public func move(from old: String, to new: String) {
        guard old != new else { return }
        let snapshot = defaults.dictionaryRepresentation()
        for (key, value) in snapshot {
            if let (account, notebook) = Self.splitReadKey(key), notebook == old {
                defaults.removeObject(forKey: key)
                if let date = value as? Date {
                    let destination = Self.readKey(for: account, notebook: new)
                    defaults.set(date, forKey: destination)
                }
            } else if key.hasPrefix(Self.metaKeyPrefix), var meta = Meta.from(value), meta.changedBy == old {
                let account = String(key.dropFirst(Self.metaKeyPrefix.count))
                meta.changedBy = new
                saveMeta(meta, for: account)
            }
        }
    }

    private func removeIndexKeysUnlocked(for account: String) {
        defaults.removeObject(forKey: Self.metaKey(for: account))
        let prefix = Self.readKeyPrefix + account + Self.unitSeparator
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
    }
}

/// The keychain: generic passwords, this device only, readable after the
/// first unlock since it started (so a headless run can read them while
/// the device is locked), never synced. On the Mac the queries use the
/// data protection keychain, where those classes apply. `accessGroup`
/// shares them with the app's extensions. All `SecItem*` calls run on a
/// serial background queue off the main actor.
public struct KeychainSecretStore: SecretStore {
    public static let service = "ganymede.device.secrets"
    public let accessGroup: String?

    private static let labelPrefix = "Ganymede secret “"
    private static let labelSuffix = "”"

    static func keychainLabel(_ label: String) -> String {
        "\(labelPrefix)\(label)\(labelSuffix)"
    }

    static func parseKeychainLabel(_ raw: String) -> String? {
        guard raw.hasPrefix(labelPrefix), raw.hasSuffix(labelSuffix) else { return nil }
        let inner = String(raw.dropFirst(labelPrefix.count).dropLast(labelSuffix.count))
        return inner.isEmpty ? nil : inner
    }

    /// Low-level `SecItem*` entry points, injectable in tests so the store's
    /// background queue, query flags, label handling, and error mapping can be
    /// verified without a signed keychain entitlement.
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

    public func write(_ value: String, to account: String, label: String) async throws {
        try await run {
            let data = Data(value.utf8)
            // Update never changes `kSecAttrLabel`, so a replace keeps the
            // first-saved display spelling.
            let status = self.ops.update(self.query(account) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
            if status != errSecItemNotFound { return try self.check(status) }
            var item = self.query(account)
            item[kSecValueData as String] = data
            item[kSecAttrLabel as String] = Self.keychainLabel(label)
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
        try await items().map(\.account)
    }

    public func items() async throws -> [StoredSecret] {
        try await run {
            var query = self.query()
            query[kSecReturnAttributes as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitAll
            var result: CFTypeRef?
            let status = self.ops.copyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return [] }
            try self.check(status)
            return (result as? [[String: Any]] ?? []).compactMap { dict in
                guard let account = dict[kSecAttrAccount as String] as? String else { return nil }
                let label = (dict[kSecAttrLabel as String] as? String).flatMap(Self.parseKeychainLabel)
                return StoredSecret(account: account, label: label)
            }
        }
    }
}

/// Tracks cancellation across the async keychain lookup, ledger prompt, and
/// post-prompt keychain operation of one `secrets.*` bridge call.
@MainActor
private final class SecretCallHandle {
    var cancelled = false
    var task: Task<Void, Never>?
    var promptCallID: Int?
}

extension DeviceBridge {
    /// The longest secret value, in UTF-8 bytes.
    public static let maxSecretBytes = 64 * 1024

    private static let secretReadPrefix = "secrets:"
    private static let secretSetPrefix = "secrets.set:"
    private static let secretDeletePrefix = "secrets.delete:"

    /// Whether `name` is 1 to 64 ASCII letters, digits, `.`, `_` or `-`.
    public static func isValidSecretName(_ name: String) -> Bool {
        let utf8 = name.utf8
        guard (1...64).contains(utf8.count) else { return false }
        return utf8.allSatisfy { byte in
            (byte >= 0x41 && byte <= 0x5A) // A-Z
                || (byte >= 0x61 && byte <= 0x7A) // a-z
                || (byte >= 0x30 && byte <= 0x39) // 0-9
                || byte == 0x2E // .
                || byte == 0x5F // _
                || byte == 0x2D // -
        }
    }

    /// Ledger capability for reading `name`: `secrets:<lower-name>`.
    public static func secretReadCapability(_ name: String) -> String {
        secretReadPrefix + name.lowercased()
    }

    /// Ledger capability for replacing `name`: `secrets.set:<lower-name>`.
    public static func secretSetCapability(_ name: String) -> String {
        secretSetPrefix + name.lowercased()
    }

    /// Ledger capability for deleting `name`: `secrets.delete:<lower-name>`.
    public static func secretDeleteCapability(_ name: String) -> String {
        secretDeletePrefix + name.lowercased()
    }

    /// Parses a per-secret ledger capability (`secrets:<name>`,
    /// `secrets.set:<name>`, `secrets.delete:<name>`), returning nil for
    /// anything else or an invalid secret name.
    public static func secretCapability(_ capability: String) -> SecretCapability? {
        if capability.hasPrefix(secretReadPrefix) {
            let name = String(capability.dropFirst(secretReadPrefix.count))
            guard isValidSecretName(name), name == name.lowercased() else { return nil }
            return .read(name)
        }
        if capability.hasPrefix(secretSetPrefix) {
            let name = String(capability.dropFirst(secretSetPrefix.count))
            guard isValidSecretName(name), name == name.lowercased() else { return nil }
            return .set(name)
        }
        if capability.hasPrefix(secretDeletePrefix) {
            let name = String(capability.dropFirst(secretDeletePrefix.count))
            guard isValidSecretName(name), name == name.lowercased() else { return nil }
            return .delete(name)
        }
        return nil
    }

    /// Parses a notebook's declared `metadata.ganymede.device` entry of the
    /// form `secrets:<name>` (accepting mixed case and validating the ASCII
    /// name rule); returns the valid name, or nil for anything else.
    static func declaredSecretName(_ entry: String) -> String? {
        guard entry.hasPrefix(secretReadPrefix) else { return nil }
        let name = String(entry.dropFirst(secretReadPrefix.count))
        return isValidSecretName(name) ? name : nil
    }

    /// Turns on `device.secrets`: `secrets.get`, `set`, `delete` and `list`,
    /// backed by shared named secrets in `secrets` with per-notebook, per-name
    /// ledger capabilities (`secrets:<name>`, `secrets.set:<name>`,
    /// `secrets.delete:<name>`).
    public func addSecrets(_ secrets: SharedSecrets? = nil) {
        let secrets = secrets ?? SharedSecrets()
        sharedSecrets = secrets
        addPermission("secrets", LedgerOnlyPermission())
        setLedgerCapability("secrets.get") { Self.secretReadCapability(($0["name"] as? String) ?? "") }
        setLedgerCapability("secrets.set") { Self.secretSetCapability(($0["name"] as? String) ?? "") }
        setLedgerCapability("secrets.delete") { Self.secretDeleteCapability(($0["name"] as? String) ?? "") }
        customAuthMethods.formUnion(["secrets.get", "secrets.set", "secrets.delete", "secrets.list"])

        addMethod("secrets.get", permission: "secrets", check: { _ = try Self.secretName("secrets.get", $0) }, contextHandler: { [weak self] params, context, reply in
            self?.handleSecretGet(params, context: context, secrets: secrets, reply: reply)
        })
        addMethod("secrets.set", permission: "secrets", check: { _ = try Self.secretValue($0) }, contextHandler: { [weak self] params, context, reply in
            self?.handleSecretSet(params, context: context, secrets: secrets, reply: reply)
        })
        addMethod("secrets.delete", permission: "secrets", check: { _ = try Self.secretName("secrets.delete", $0) }, contextHandler: { [weak self] params, context, reply in
            self?.handleSecretDelete(params, context: context, secrets: secrets, reply: reply)
        })
        addMethod("secrets.list", permission: "secrets", contextHandler: { [weak self] _, context, reply in
            self?.handleSecretList(context: context, secrets: secrets, reply: reply)
        })
    }

    private func mapSecretError(_ method: String, _ error: Error) -> DeviceCallError {
        if error is SecretStoreLocked {
            return DeviceCallError("unavailable", "\(method): the keychain is locked until the device is first unlocked")
        }
        return error as? DeviceCallError ?? DeviceCallError("failed", "\(method): \(error.localizedDescription)")
    }

    /// Other notebooks currently allowed to read `lowerName` (excluding
    /// `notebook` and any notebook with a kept deny for `secrets`).
    private func otherSecretReaders(of lowerName: String, excluding notebook: String) -> [String] {
        let cap = Self.secretReadCapability(lowerName)
        let grants = ledger.grants
        let deniedAll = Set(grants.compactMap { $0.capability == "secrets" && $0.answer == .deny ? $0.notebook : nil })
        var readers: Set<String> = []
        for grant in grants where grant.capability == cap && grant.answer == .always {
            if grant.notebook != notebook && !deniedAll.contains(grant.notebook) {
                readers.insert(grant.notebook)
            }
        }
        return readers.sorted()
    }

    private func makeCancel(_ handle: SecretCallHandle) -> () -> Void {
        { [weak self] in
            MainActor.assumeIsolated {
                guard !handle.cancelled else { return }
                handle.cancelled = true
                handle.task?.cancel()
                if let callID = handle.promptCallID {
                    handle.promptCallID = nil
                    self?.ledgerRequests.cancel(callID, prompter: self?.ledgerPrompter)
                }
            }
        }
    }

    private func handleSecretGet(
        _ params: [String: Any],
        context: CallContext,
        secrets: SharedSecrets,
        reply: @escaping MethodReply
    ) -> (() -> Void)? {
        let method = "secrets.get"
        let rawName: String
        do {
            rawName = try Self.secretName(method, params)
        } catch {
            reply(.failure(mapSecretError(method, error)))
            return nil
        }
        let owner = context.owner
        guard let notebook = ledger.notebook(for: owner) else {
            reply(.failure(DeviceCallError("denied", "\(method): the app hasn't said which notebook this kernel runs")))
            return nil
        }
        if ledger.answer(notebook: notebook, capability: "secrets") == .deny {
            reply(.failure(DeviceCallError("denied", "\(method): \(notebook) isn't allowed secrets (revoke it in Settings)")))
            return nil
        }
        let lower = rawName.lowercased()
        let capability = Self.secretReadCapability(lower)
        let existingAnswer = ledger.answer(notebook: notebook, capability: capability)
        if existingAnswer == .deny {
            reply(.failure(DeviceCallError("denied", "\(method): \(notebook) isn't allowed \(capability) (revoke it in Settings)")))
            return nil
        }

        let handle = SecretCallHandle()
        let performRead: @MainActor () -> Void = { [weak self] in
            guard let self, !handle.cancelled else { return }
            handle.task = Task { @MainActor in
                do {
                    guard self.ledger.notebook(for: owner) != nil else {
                        if !handle.cancelled {
                            reply(.failure(DeviceCallError("denied", "\(method): the app hasn't said which notebook this kernel runs")))
                        }
                        return
                    }
                    let value = try await secrets.value(lower, resolveReader: { self.ledger.notebook(for: owner) })
                    guard !handle.cancelled, !Task.isCancelled else { return }
                    reply(.success(value.map { $0 as Any } ?? NSNull()))
                } catch is CancellationError {
                    return
                } catch {
                    guard !handle.cancelled, !Task.isCancelled else { return }
                    reply(.failure(self.mapSecretError(method, error)))
                }
            }
        }

        if existingAnswer == .always {
            performRead()
            return makeCancel(handle)
        }

        guard ledgerPrompter != nil else {
            reply(.failure(DeviceCallError("denied", "\(method): \(notebook) has no \(capability) grant, and no one can be asked")))
            return nil
        }

        // Check existence and display label off the main actor so the prompt
        // shows the first-saved spelling or offers "Enter it now" when unsaved.
        // The notebook receives no reply until the person answers, so it learns
        // nothing about existence without a yes.
        handle.task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (exists, displayLabel) = try await secrets.lookupForPrompt(rawName)
                guard !handle.cancelled, !Task.isCancelled else { return }
                guard let currentNotebook = self.ledger.notebook(for: owner) else {
                    reply(.failure(DeviceCallError("denied", "\(method): the app hasn't said which notebook this kernel runs")))
                    return
                }
                if self.ledger.answer(notebook: currentNotebook, capability: "secrets") == .deny {
                    reply(.failure(DeviceCallError("denied", "\(method): \(currentNotebook) isn't allowed secrets (revoke it in Settings)")))
                    return
                }
                switch self.ledger.answer(notebook: currentNotebook, capability: capability) {
                case .always?:
                    performRead()
                    return
                case .deny?:
                    reply(.failure(DeviceCallError("denied", "\(method): \(currentNotebook) isn't allowed \(capability) (revoke it in Settings)")))
                    return
                default:
                    break
                }
                guard let prompter = self.ledgerPrompter else {
                    reply(.failure(DeviceCallError("denied", "\(method): \(currentNotebook) has no \(capability) grant, and no one can be asked")))
                    return
                }
                let seen = self.ledger.currentStamp(ofNotebook: currentNotebook)
                let callID = context.call ?? 0
                handle.promptCallID = callID
                let promptContext = SecretPromptContext(label: displayLabel, kind: .read(exists: exists))
                self.ledgerRequests.askSecret(
                    capability,
                    notebook: currentNotebook,
                    context: promptContext,
                    seen: seen,
                    call: callID,
                    prompter: prompter,
                    record: { [weak self] outcome, promptNotebook in
                        guard let self else { return }
                        if outcome.denyAllSecrets {
                            self.ledger.record(.deny, notebook: promptNotebook, capability: "secrets", unlessChangedSince: seen)
                        } else if outcome.enteredValue == nil,
                                  let answer = outcome.answer, answer == .always || answer == .deny {
                            // For "Enter it now", `.always` is recorded only after
                            // `saveFromPrompt` succeeds so a failed save never keeps
                            // a grant for an unsaved secret.
                            self.ledger.record(answer, notebook: promptNotebook, capability: capability, unlessChangedSince: seen)
                        }
                    },
                    done: { [weak self] outcome, resolution in
                        guard let self, !handle.cancelled else { return }
                        handle.promptCallID = nil
                        guard outcome.answer == .once || outcome.answer == .always else {
                            reply(.failure(DeviceCallError("denied", "\(method): \(currentNotebook) wasn't allowed \(capability)")))
                            return
                        }
                        if let entered = outcome.enteredValue {
                            let save: PendingPromptSave
                            if let existing = self.pendingPromptSaves[resolution.id] {
                                save = existing
                            } else {
                                let saveName = resolution.label
                                let task = Task<Void, Error> { @MainActor [weak bridge = self] in
                                    defer { bridge?.pendingPromptSaves[resolution.id] = nil }
                                    try await secrets.saveFromPrompt(entered, name: saveName)
                                }
                                let created = PendingPromptSave(task: task)
                                self.pendingPromptSaves[resolution.id] = created
                                save = created
                            }
                            handle.task = Task { @MainActor in
                                do {
                                    try await save.task.value
                                    guard !handle.cancelled, !Task.isCancelled else { return }
                                    guard let activeNotebook = self.ledger.notebook(for: owner) else {
                                        reply(.failure(DeviceCallError("denied", "\(method): the app hasn't said which notebook this kernel runs")))
                                        return
                                    }
                                    // Always check against the opening prompt's file stamp
                                    // (`resolution.seen`), and attempt persistence at most
                                    // once across coalesced waiters so a waiter joining after
                                    // an external edit can never bypass `unlessChangedSince`.
                                    if outcome.answer == .always, !save.recordedAlways {
                                        save.recordedAlways = true
                                        if self.ledger.answer(notebook: activeNotebook, capability: capability) == nil {
                                            self.ledger.record(
                                                .always,
                                                notebook: activeNotebook,
                                                capability: capability,
                                                unlessChangedSince: resolution.seen
                                            )
                                        }
                                    }
                                    secrets.recordRead(lower, notebook: activeNotebook)
                                    reply(.success(entered))
                                } catch is CancellationError {
                                    return
                                } catch {
                                    guard !handle.cancelled, !Task.isCancelled else { return }
                                    reply(.failure(self.mapSecretError(method, error)))
                                }
                            }
                        } else {
                            performRead()
                        }
                    }
                )
            } catch is CancellationError {
                return
            } catch {
                guard !handle.cancelled, !Task.isCancelled else { return }
                reply(.failure(self.mapSecretError(method, error)))
            }
        }
        return makeCancel(handle)
    }

    private func handleSecretSet(
        _ params: [String: Any],
        context: CallContext,
        secrets: SharedSecrets,
        reply: @escaping MethodReply
    ) -> (() -> Void)? {
        let method = "secrets.set"
        let rawName: String
        let value: String
        do {
            rawName = try Self.secretName(method, params)
            value = try Self.secretValue(params)
        } catch {
            reply(.failure(mapSecretError(method, error)))
            return nil
        }
        let owner = context.owner
        guard let notebook = ledger.notebook(for: owner) else {
            reply(.failure(DeviceCallError("denied", "\(method): the app hasn't said which notebook this kernel runs")))
            return nil
        }
        if ledger.answer(notebook: notebook, capability: "secrets") == .deny {
            reply(.failure(DeviceCallError("denied", "\(method): \(notebook) isn't allowed secrets (revoke it in Settings)")))
            return nil
        }
        let lower = rawName.lowercased()
        let capability = Self.secretSetCapability(lower)
        let existingAnswer = ledger.answer(notebook: notebook, capability: capability)
        if existingAnswer == .deny {
            reply(.failure(DeviceCallError("denied", "\(method): \(notebook) isn't allowed \(capability) (revoke it in Settings)")))
            return nil
        }

        let handle = SecretCallHandle()
        let performReplace: @MainActor () -> Void = { [weak self] in
            guard let self, !handle.cancelled else { return }
            handle.task = Task { @MainActor in
                do {
                    guard let currentNotebook = self.ledger.notebook(for: owner) else {
                        if !handle.cancelled {
                            reply(.failure(DeviceCallError("denied", "\(method): the app hasn't said which notebook this kernel runs")))
                        }
                        return
                    }
                    try await secrets.replace(value, name: rawName, resolveActor: { self.ledger.notebook(for: owner) ?? currentNotebook })
                    guard !handle.cancelled, !Task.isCancelled else { return }
                    reply(.success(NSNull()))
                } catch is CancellationError {
                    return
                } catch {
                    guard !handle.cancelled, !Task.isCancelled else { return }
                    reply(.failure(self.mapSecretError(method, error)))
                }
            }
        }

        if existingAnswer == .always {
            performReplace()
            return makeCancel(handle)
        }

        // Check whether a prompt can be shown BEFORE looking up existence so a
        // headless run with no `secrets.set:<name>` grant cannot probe which
        // secret names exist in the Keychain.
        guard ledgerPrompter != nil else {
            reply(.failure(DeviceCallError("denied", "\(method): \(notebook) has no \(capability) grant, and no one can be asked")))
            return nil
        }

        // `set` replaces an existing secret only: fail `failed` before any
        // prompt if no secret by that name exists (docs/secrets.md, decision 2).
        handle.task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let (exists, displayLabel) = try await secrets.lookupForPrompt(rawName)
                guard !handle.cancelled, !Task.isCancelled else { return }
                guard let currentNotebook = self.ledger.notebook(for: owner) else {
                    reply(.failure(DeviceCallError("denied", "\(method): the app hasn't said which notebook this kernel runs")))
                    return
                }
                if self.ledger.answer(notebook: currentNotebook, capability: "secrets") == .deny {
                    reply(.failure(DeviceCallError("denied", "\(method): \(currentNotebook) isn't allowed secrets (revoke it in Settings)")))
                    return
                }
                switch self.ledger.answer(notebook: currentNotebook, capability: capability) {
                case .always?:
                    performReplace()
                    return
                case .deny?:
                    reply(.failure(DeviceCallError("denied", "\(method): \(currentNotebook) isn't allowed \(capability) (revoke it in Settings)")))
                    return
                default:
                    break
                }
                guard let prompter = self.ledgerPrompter else {
                    reply(.failure(DeviceCallError("denied", "\(method): \(currentNotebook) has no \(capability) grant, and no one can be asked")))
                    return
                }
                guard exists else {
                    reply(.failure(DeviceCallError("failed", "no secret named “\(rawName)”: add it in Settings › Device")))
                    return
                }
                let readers = self.otherSecretReaders(of: lower, excluding: currentNotebook)
                let seen = self.ledger.currentStamp(ofNotebook: currentNotebook)
                let callID = context.call ?? 0
                handle.promptCallID = callID
                let promptContext = SecretPromptContext(label: displayLabel, kind: .replace(readers: readers))
                self.ledgerRequests.askSecret(
                    capability,
                    notebook: currentNotebook,
                    context: promptContext,
                    seen: seen,
                    call: callID,
                    prompter: prompter,
                    record: { [weak self] outcome, promptNotebook in
                        guard let self else { return }
                        if let answer = outcome.answer, answer == .always || answer == .deny {
                            self.ledger.record(answer, notebook: promptNotebook, capability: capability, unlessChangedSince: seen)
                        }
                    },
                    done: { outcome, _ in
                        guard !handle.cancelled else { return }
                        handle.promptCallID = nil
                        if outcome.answer == .once || outcome.answer == .always {
                            performReplace()
                        } else {
                            reply(.failure(DeviceCallError("denied", "\(method): \(currentNotebook) wasn't allowed \(capability)")))
                        }
                    }
                )
            } catch is CancellationError {
                return
            } catch {
                guard !handle.cancelled, !Task.isCancelled else { return }
                reply(.failure(self.mapSecretError(method, error)))
            }
        }
        return makeCancel(handle)
    }

    private func handleSecretDelete(
        _ params: [String: Any],
        context: CallContext,
        secrets: SharedSecrets,
        reply: @escaping MethodReply
    ) -> (() -> Void)? {
        let method = "secrets.delete"
        let rawName: String
        do {
            rawName = try Self.secretName(method, params)
        } catch {
            reply(.failure(mapSecretError(method, error)))
            return nil
        }
        let owner = context.owner
        guard let notebook = ledger.notebook(for: owner) else {
            reply(.failure(DeviceCallError("denied", "\(method): the app hasn't said which notebook this kernel runs")))
            return nil
        }
        if ledger.answer(notebook: notebook, capability: "secrets") == .deny {
            reply(.failure(DeviceCallError("denied", "\(method): \(notebook) isn't allowed secrets (revoke it in Settings)")))
            return nil
        }
        // Delete is never kept: headless runs always fail `denied`, and
        // windowed runs always ask.
        guard let prompter = ledgerPrompter else {
            reply(.failure(DeviceCallError("denied", "\(method): \(notebook) cannot delete secrets without a prompt")))
            return nil
        }
        let lower = rawName.lowercased()
        let capability = Self.secretDeleteCapability(lower)
        let displayLabel = secrets.label(for: lower) ?? rawName
        let readers = otherSecretReaders(of: lower, excluding: notebook)
        let handle = SecretCallHandle()
        let callID = context.call ?? 0
        handle.promptCallID = callID
        let promptContext = SecretPromptContext(label: displayLabel, kind: .delete(readers: readers))
        ledgerRequests.askSecret(
            capability,
            notebook: notebook,
            context: promptContext,
            seen: nil,
            call: callID,
            prompter: prompter,
            record: { _, _ in
                // Nothing about delete is ever kept in the ledger (docs/secrets.md).
            },
            done: { [weak self] outcome, _ in
                guard let self, !handle.cancelled else { return }
                handle.promptCallID = nil
                guard outcome.answer == .once || outcome.answer == .always else {
                    reply(.failure(DeviceCallError("denied", "\(method): \(notebook) wasn't allowed \(capability)")))
                    return
                }
                handle.task = Task { @MainActor in
                    do {
                        let existed = try await secrets.delete(lower, revokingIn: self.ledger)
                        guard !handle.cancelled, !Task.isCancelled else { return }
                        reply(.success(existed))
                    } catch is CancellationError {
                        return
                    } catch {
                        guard !handle.cancelled, !Task.isCancelled else { return }
                        reply(.failure(self.mapSecretError(method, error)))
                    }
                }
            }
        )
        return makeCancel(handle)
    }

    private func handleSecretList(
        context: CallContext,
        secrets: SharedSecrets,
        reply: @escaping MethodReply
    ) -> (() -> Void)? {
        let method = "secrets.list"
        let owner = context.owner
        guard let notebook = ledger.notebook(for: owner) else {
            reply(.failure(DeviceCallError("denied", "\(method): the app hasn't said which notebook this kernel runs")))
            return nil
        }
        if ledger.answer(notebook: notebook, capability: "secrets") == .deny {
            reply(.failure(DeviceCallError("denied", "\(method): \(notebook) isn't allowed secrets (revoke it in Settings)")))
            return nil
        }
        let handle = SecretCallHandle()
        handle.task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                guard let currentNotebook = self.ledger.notebook(for: owner) else {
                    if !handle.cancelled {
                        reply(.failure(DeviceCallError("denied", "\(method): the app hasn't said which notebook this kernel runs")))
                    }
                    return
                }
                if self.ledger.answer(notebook: currentNotebook, capability: "secrets") == .deny {
                    if !handle.cancelled {
                        reply(.failure(DeviceCallError("denied", "\(method): \(currentNotebook) isn't allowed secrets (revoke it in Settings)")))
                    }
                    return
                }
                let names = try await secrets.allowedNames(for: currentNotebook, ledger: self.ledger)
                guard !handle.cancelled, !Task.isCancelled else { return }
                reply(.success(names))
            } catch is CancellationError {
                return
            } catch {
                guard !handle.cancelled, !Task.isCancelled else { return }
                reply(.failure(self.mapSecretError(method, error)))
            }
        }
        return makeCancel(handle)
    }

    static func validateSecretName(_ name: String, method: String) throws {
        guard isValidSecretName(name) else {
            throw DeviceCallError("failed", "\(method) needs a name of 1 to 64 ASCII letters, digits, '.', '_' or '-'")
        }
    }

    static func validateSecretValue(_ value: String, method: String) throws {
        guard value.utf8.count <= maxSecretBytes else {
            throw DeviceCallError("failed", "\(method): the value is over \(maxSecretBytes) bytes")
        }
    }

    static func secretName(_ method: String, _ params: [String: Any]) throws -> String {
        guard let name = params["name"] as? String else {
            throw DeviceCallError("failed", "\(method) needs a name of 1 to 64 ASCII letters, digits, '.', '_' or '-'")
        }
        try validateSecretName(name, method: method)
        return name
    }

    /// `secrets.set`'s value, after checking its name.
    static func secretValue(_ params: [String: Any]) throws -> String {
        _ = try secretName("secrets.set", params)
        guard let value = params["value"] as? String else {
            throw DeviceCallError("failed", "secrets.set: the value must be a string")
        }
        try validateSecretValue(value, method: "secrets.set")
        return value
    }
}
