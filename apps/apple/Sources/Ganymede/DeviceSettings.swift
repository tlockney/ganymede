#if os(macOS)
import AppKit
#else
import UIKit
#endif
import Darwin
import DeviceBridge
import LocalAuthentication
import SwiftUI
import UniformTypeIdentifiers
import WidgetKit

/// Whether a notebook file referenced by a kept grant is present, missing
/// from an existing accessible folder (gone), or unreachable (e.g. an
/// unmounted volume or unreadable/TCC-denied parent directory).
enum NotebookFileStatus: Equatable {
    /// File exists on disk, or its iCloud Drive placeholder (`.\(name).icloud`)
    /// exists (not yet downloaded, not gone).
    case present
    /// File cannot be reached (missing parent, unmounted volume, or
    /// `EACCES`/`EPERM` on the parent directory): keep grants and show
    /// "Not found" with Revoke.
    case notFound
    /// Both the file and its `.icloud` placeholder fail with `ENOENT` inside
    /// an existing accessible directory: the notebook is gone and stamped
    /// grants may be dropped.
    case deleted

    static func of(_ path: String) -> NotebookFileStatus {
        var st = stat()
        if lstat(path, &st) == 0 { return .present }
        let pathErr = errno
        if pathErr == EACCES || pathErr == EPERM { return .notFound }

        let url = URL(fileURLWithPath: path)
        let parent = url.deletingLastPathComponent()
        let placeholder = parent.appendingPathComponent(".\(url.lastPathComponent).icloud").path
        if lstat(placeholder, &st) == 0 { return .present }
        let placeholderErr = errno

        guard pathErr == ENOENT, placeholderErr == ENOENT else { return .notFound }
        var parentStat = stat()
        guard stat(parent.path, &parentStat) == 0,
              (parentStat.st_mode & S_IFMT) == S_IFDIR,
              access(parent.path, R_OK | X_OK) == 0
        else {
            return .notFound
        }
        return .deleted
    }
}

/// Device-owner authentication gating Reveal in Settings › Device › Secrets
/// (docs/secrets.md, decision 5). Behind a protocol so unit tests prove
/// Reveal never reads or exposes a secret without authentication.
protocol DeviceAuthenticator: Sendable {
    func authenticate(reason: String) async throws -> Bool
}

struct SystemDeviceAuthenticator: DeviceAuthenticator {
    func authenticate(reason: String) async throws -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            if let error { throw error }
            return false
        }
        return try await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
    }
}

/// Settings › Device (#383): shared named secrets (`device.secrets`), the
/// answers kept in ganymede-device's permission ledger, and the folders each
/// notebook was given (`device.folders`), each with Revoke. Every window's
/// bridge reads the same stores, so changes here apply to open notebooks too.
struct DeviceSettings: View {
    /// A ledger of its own on the shared store (ganymede-device#86).
    @State private var model = DeviceGrants()
    @State private var secretsModel = DeviceSecretsModel()
    @Environment(\.scenePhase) private var scenePhase
    /// Shortcuts' "Run Script on Device" (#434), off by default.
    @AppStorage(RunScriptIntent.enabledKey, store: UITestHarness.defaults) private var shortcutRuns = false

    var body: some View {
        Form {
            // First, so a muted server is in view when the pane opens.
            MutedHostsSection()
            Section {
                Toggle("Run Scripts from Shortcuts", isOn: $shortcutRuns)
            } footer: {
                Text("Experimental. Shortcuts' Run Script on Device action runs a script or notebook on this device with no window. It can't ask for permissions: it uses only what each notebook was allowed with Always.")
            }
            if AppGroup.defaults() != nil {
                ShareSheetSettings()
                WidgetSettings()
            }
            SecretsSettingsSection(model: secretsModel) {
                model.reload()
            }
            if model.notebooks.isEmpty {
                Section {
                    Text("No notebook has been allowed or denied anything, or given a folder, yet.")
                        .foregroundStyle(.secondary)
                } footer: {
                    footer
                }
            } else {
                ForEach(model.notebooks, id: \.path) { notebook in
                    Section {
                        ForEach(notebook.grants, id: \.capability) { grant in
                            let displayName = DeviceGrants.name(grant.capability, secretLabel: secretsModel.label(for:))
                            LabeledContent {
                                Button("Revoke") {
                                    model.revoke(notebook.path, grant.capability)
                                    Task { await secretsModel.reload() }
                                }
                                .accessibilityLabel("Revoke \(displayName) for \(notebook.name)")
                            } label: {
                                Text(displayName)
                                Text(grant.answer == .always ? "Allowed" : "Denied")
                            }
                        }
                        ForEach(notebook.folders, id: \.id) { folder in
                            LabeledContent {
                                Button("Revoke") { model.revokeFolder(folder.id) }
                                    .accessibilityLabel("Revoke folder \(folder.name) for \(notebook.name)")
                            } label: {
                                Label(folder.name, systemImage: "folder")
                                Text(DeviceGrants.detail(folder))
                            }
                        }
                    } header: {
                        HStack(spacing: 6) {
                            Text(notebook.name)
                            if notebook.notFound {
                                Text("Not found")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    } footer: {
                        Text(notebook.path)
                    }
                }
                Section {
                    Button("Revoke All", role: .destructive) {
                        model.revokeAll()
                        Task { await secretsModel.reload() }
                    }
                } footer: {
                    footer
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            model.reload()
            Task { await secretsModel.reload() }
        }
        .onDisappear {
            secretsModel.clearRevealed()
        }
        // A notebook may have been changed outside the app while it was in
        // the background: reading again drops what no longer holds (#584).
        // Leaving the active state also hides any revealed secret values.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                model.reload()
                Task { await secretsModel.reload() }
            } else {
                secretsModel.clearRevealed()
            }
        }
        // On the Mac the scene stays active when the app is switched away
        // from, so the app becoming active / resigning active is the moment.
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.reload()
            Task { await secretsModel.reload() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            secretsModel.clearRevealed()
        }
        #endif
        // A prompt in a notebook window may keep an answer while this
        // stays open; the ledger's store is UserDefaults.
        .task {
            for await _ in NotificationCenter.default.notifications(named: UserDefaults.didChangeNotification) {
                model.reload()
                await secretsModel.reload()
            }
        }
    }

    private var footer: some View {
        Text("When a notebook first uses something that needs your permission, such as notifications or a secret, Ganymede asks whether to allow it once, always, or never. “Always” and “never” are kept here until you revoke them, as are the folders you picked for a notebook. A notebook that is changed outside Ganymede loses its answers, and asks again.")
    }
}

/// Settings › Device › Muted Servers (ganymede-ui#1222): the servers whose
/// kernels' device calls the person muted from a dialog this session, each
/// with Unmute. Shown only while one is muted; the list goes when the app
/// quits.
struct MutedHostsSection: View {
    var mutes: RemoteMutes = KernelHost.mutes

    var body: some View {
        if !mutes.hosts.isEmpty {
            Section {
                ForEach(mutes.hosts, id: \.key) { host in
                    LabeledContent(host.name) {
                        Button("Unmute") { mutes.unmute(host.key) }
                            .accessibilityLabel("Unmute \(host.name)")
                    }
                }
            } header: {
                Text("Muted Servers")
            } footer: {
                Text("Device calls from these servers' kernels are turned away until you unmute them or quit Ganymede. A server is muted from any of its dialogs.")
            }
        }
    }
}

/// "Unmute <server>" for a notebook's toolbar (ganymede-ui#1222): there only
/// while the window's server is muted for the session.
struct UnmuteHostButton: View {
    /// The window's `Place.deviceMuteKey`.
    var key: String
    var mutes: RemoteMutes = KernelHost.mutes

    var body: some View {
        if let host = mutes.host(key) {
            Button { mutes.unmute(host.key) } label: {
                Label("Unmute \(host.name)", systemImage: "speaker.slash")
            }
            .help("Device calls from \(host.name) are muted for this session. Unmute to answer them again.")
            .accessibilityIdentifier("unmute-host-button")
        }
    }
}

/// Settings › Device › Secrets (docs/secrets.md): add, change, reveal (behind
/// Touch ID / Face ID / passcode), delete, revoke per-notebook access, and
/// clean up unused secrets.
struct SecretsSettingsSection: View {
    var model: DeviceSecretsModel
    var onLedgerChanged: () -> Void

    @State private var adding = false
    @State private var changing: SecretSummary?
    @State private var deleting: SecretSummary?
    @State private var confirmingDeleteUnused = false

    var body: some View {
        Section {
            if let error = model.error {
                Text(error).foregroundStyle(.red)
            }
            if model.items.isEmpty {
                Text("No secrets saved on this device.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(model.items, id: \.account) { item in
                    secretRow(item)
                }
            }
            HStack {
                Button("Add Secret…") { adding = true }
                Spacer()
                if !model.unusedItems.isEmpty {
                    Button("Delete Unused…", role: .destructive) { confirmingDeleteUnused = true }
                }
            }
        } header: {
            Text("Secrets")
        } footer: {
            Text("Secrets are stored in this device's keychain and never synced to iCloud. Adding or changing a secret here never grants any notebook access; each notebook asks separately per name. Values are shown only after device authentication.")
        }
        .sheet(isPresented: $adding, onDismiss: { model.clearError() }) {
            AddSecretSheet(model: model)
        }
        .sheet(item: $changing, onDismiss: { model.clearError() }) { item in
            ChangeSecretSheet(model: model, item: item)
        }
        .confirmationDialog(
            deleting.map { "Delete secret “\($0.label)”?" } ?? "Delete secret?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible
        ) {
            if let target = deleting {
                Button("Delete “\(target.label)”", role: .destructive) {
                    deleting = nil
                    Task {
                        _ = await model.delete(account: target.account)
                        onLedgerChanged()
                    }
                }
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: {
            if let target = deleting {
                Text(DeviceSecretsModel.deleteConfirmationMessage(
                    label: target.label,
                    readers: target.allowedNotebooks.filter(\.canRead).map(\.notebook)
                ))
            }
        }
        .confirmationDialog(
            "Delete \(model.unusedItems.count) unused \(model.unusedItems.count == 1 ? "secret" : "secrets")?",
            isPresented: $confirmingDeleteUnused,
            titleVisibility: .visible
        ) {
            Button("Delete Unused", role: .destructive) {
                Task {
                    _ = await model.deleteUnused()
                    onLedgerChanged()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(DeviceSecretsModel.deleteUnusedConfirmationMessage(labels: model.unusedItems.map(\.label)))
        }
    }

    @ViewBuilder
    private func secretRow(_ item: SecretSummary) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(item.label).font(.headline)
                if let reason = item.unusedReason {
                    Text("Unused")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.18), in: Capsule())
                        .foregroundStyle(.orange)
                    Text(DeviceSecretsModel.unusedReasonText(reason, now: model.currentDate()))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            let detail = DeviceSecretsModel.metadataLine(for: item, now: model.currentDate())
            if !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let revealed = model.revealed[item.account] {
                HStack(spacing: 8) {
                    Text(revealed)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("Copy") { copyToClipboard(revealed) }
                    Button("Hide") { model.hide(account: item.account) }
                }
                .padding(8)
                .background(Color.secondary.opacity(0.1), in: RoundedRectangle(cornerRadius: 6))
            }

            HStack(spacing: 12) {
                if model.revealed[item.account] == nil {
                    Button("Show Value…") {
                        Task { _ = await model.reveal(account: item.account, label: item.label) }
                    }
                    .accessibilityLabel("Show value for secret \(item.label)")
                } else {
                    Button("Hide Value") { model.hide(account: item.account) }
                }
                Button("Change Value…") { changing = item }
                    .accessibilityLabel("Change value for secret \(item.label)")
                Spacer()
                Button("Delete", role: .destructive) { deleting = item }
                    .accessibilityLabel("Delete secret \(item.label)")
            }

            if !item.allowedNotebooks.isEmpty {
                Divider()
                ForEach(item.allowedNotebooks, id: \.notebook) { access in
                    LabeledContent {
                        Button("Revoke") {
                            Task {
                                await model.revoke(notebook: access.notebook, account: item.account)
                                onLedgerChanged()
                            }
                        }
                        .accessibilityLabel("Revoke \(item.label) for \(access.notebookName)")
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack(spacing: 6) {
                                Text(access.notebookName)
                                if model.isNotFound(access.notebook) {
                                    Text("Not found")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Text(
                                "\(DeviceSecretsModel.accessLabel(canRead: access.canRead, canChange: access.canChange)) · "
                                    + DeviceSecretsModel.lastReadLabel(access.lastRead, now: model.currentDate())
                            )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            Text(access.notebook)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func copyToClipboard(_ value: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        #else
        UIPasteboard.general.string = value
        #endif
    }
}

private struct AddSecretSheet: View {
    var model: DeviceSecretsModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var value = ""
    @State private var error: String?
    @State private var saving = false

    private var nameValid: Bool { DeviceBridge.isValidSecretName(name) }
    private var canSave: Bool { nameValid && !value.isEmpty && value.utf8.count <= DeviceBridge.maxSecretBytes && !saving }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name (e.g. github)", text: $name)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                    SecureField("Secret value", text: $value)
                } footer: {
                    Text("Names use 1 to 64 ASCII letters, digits, `.`, `_` or `-` (matched without regard to case). Adding a secret here grants no notebook access.")
                }
                if !name.isEmpty && !nameValid {
                    Text("Use 1 to 64 ASCII letters, digits, `.`, `_` or `-`.")
                        .foregroundStyle(.red)
                }
                if value.utf8.count > DeviceBridge.maxSecretBytes {
                    Text("Value is over 64 KiB.")
                        .foregroundStyle(.red)
                }
                if let error {
                    Text(error).foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Add Secret")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        model.clearError()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saving = true
                        Task {
                            let failure = await model.addSecret(name: name, value: value)
                            saving = false
                            if let failure {
                                error = failure
                            } else {
                                dismiss()
                            }
                        }
                    }
                    .disabled(!canSave)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 240)
        #endif
    }
}

private struct ChangeSecretSheet: View {
    var model: DeviceSecretsModel
    let item: SecretSummary
    @Environment(\.dismiss) private var dismiss
    @State private var value = ""
    @State private var error: String?
    @State private var saving = false

    private var canSave: Bool { !value.isEmpty && value.utf8.count <= DeviceBridge.maxSecretBytes && !saving }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Name", value: item.label)
                    SecureField("New secret value", text: $value)
                } footer: {
                    Text("Replaces the saved value for every notebook allowed to read “\(item.label)”. Does not grant any notebook access.")
                }
                if value.utf8.count > DeviceBridge.maxSecretBytes {
                    Text("Value is over 64 KiB.")
                        .foregroundStyle(.red)
                }
                if let error {
                    Text(error).foregroundStyle(.red)
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Change Secret")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        model.clearError()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        saving = true
                        Task {
                            let failure = await model.changeSecretValue(name: item.account, value: value)
                            saving = false
                            if let failure {
                                error = failure
                            } else {
                                dismiss()
                            }
                        }
                    }
                    .disabled(!canSave)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 380, minHeight: 220)
        #endif
    }
}

/// View model for Settings › Device › Secrets (docs/secrets.md).
@MainActor
@Observable
final class DeviceSecretsModel {
    @ObservationIgnored private let secrets: SharedSecrets
    @ObservationIgnored private let ledger: PermissionLedger
    @ObservationIgnored private let authenticator: any DeviceAuthenticator
    @ObservationIgnored private let fileStatus: (String) -> NotebookFileStatus
    @ObservationIgnored private let now: @MainActor () -> Date
    /// Monotonic counter incremented whenever revealed values are cleared,
    /// hidden, changed, or deleted so late `secrets.reveal` completions never
    /// repopulate `revealed`.
    @ObservationIgnored private var revealGeneration: UInt64 = 0
    /// `changedAt` recorded at the time each account was revealed, so `reload`
    /// clears stale plaintext if a notebook updates the secret via `secrets.set`.
    @ObservationIgnored private var revealedChangedAt: [String: Date?] = [:]

    private(set) var items: [SecretSummary] = []
    private(set) var revealed: [String: String] = [:]
    private(set) var error: String?

    var unusedItems: [SecretSummary] {
        items.filter { $0.unusedReason != nil }
    }

    init(
        secrets: SharedSecrets? = nil,
        ledger: PermissionLedger? = nil,
        authenticator: (any DeviceAuthenticator)? = nil,
        fileStatus: @escaping (String) -> NotebookFileStatus = NotebookFileStatus.of,
        now: @escaping @MainActor () -> Date = Date.init
    ) {
        self.secrets = secrets ?? AppGroup.sharedSecrets()
        self.ledger = ledger ?? PermissionLedger(store: AppGroup.ledgerStore())
        self.authenticator = authenticator ?? SystemDeviceAuthenticator()
        self.fileStatus = fileStatus
        self.now = now
    }

    func currentDate() -> Date { now() }

    func clearError() {
        error = nil
    }

    func label(for account: String) -> String {
        items.first { $0.account == account }?.label ?? secrets.label(for: account) ?? account
    }

    func isNotFound(_ notebook: String) -> Bool {
        fileStatus(notebook) == .notFound
    }

    func reload() async {
        pruneDeletedStampedGrants()
        do {
            let loaded = try await secrets.all(ledger: ledger, now: now())
            items = loaded
            let byAccount = Dictionary(loaded.map { ($0.account, $0) }, uniquingKeysWith: { first, _ in first })
            for account in Array(revealed.keys) {
                guard let summary = byAccount[account] else {
                    revealed.removeValue(forKey: account)
                    revealedChangedAt.removeValue(forKey: account)
                    continue
                }
                if let recorded = revealedChangedAt[account], recorded != summary.changedAt {
                    revealed.removeValue(forKey: account)
                    revealedChangedAt.removeValue(forKey: account)
                }
            }
            error = nil
        } catch is SecretStoreLocked {
            error = "Unlock the device to view saved secrets."
        } catch {
            self.error = Self.describe(error)
        }
    }

    /// Adds a new secret from a sheet, returning an error message on failure
    /// without mutating `self.error` so dismissing the sheet never strands a
    /// banner on the parent section.
    func addSecret(name: String, value: String) async -> String? {
        do {
            try await secrets.add(value, name: name)
            error = nil
            await reload()
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    @discardableResult
    func add(name: String, value: String) async -> Bool {
        await addSecret(name: name, value: value) == nil
    }

    /// Replaces an existing secret from a sheet, returning an error message on
    /// failure without mutating `self.error`.
    func changeSecretValue(name: String, value: String) async -> String? {
        let account = name.lowercased()
        do {
            try await secrets.replace(value, name: name, by: SharedSecrets.settingsActor)
            revealGeneration &+= 1
            revealed.removeValue(forKey: account)
            revealedChangedAt.removeValue(forKey: account)
            error = nil
            await reload()
            return nil
        } catch {
            return Self.describe(error)
        }
    }

    @discardableResult
    func changeValue(name: String, value: String) async -> Bool {
        await changeSecretValue(name: name, value: value) == nil
    }

    @discardableResult
    func delete(account: String) async -> Bool {
        do {
            _ = try await secrets.delete(account, revokingIn: ledger)
            revealGeneration &+= 1
            revealed.removeValue(forKey: account)
            revealedChangedAt.removeValue(forKey: account)
            error = nil
            await reload()
            return true
        } catch {
            self.error = Self.describe(error)
            return false
        }
    }

    @discardableResult
    func deleteUnused() async -> Bool {
        let targets = unusedItems
        guard !targets.isEmpty else { return true }
        do {
            for item in targets {
                _ = try await secrets.delete(item.account, revokingIn: ledger)
                revealGeneration &+= 1
                revealed.removeValue(forKey: item.account)
                revealedChangedAt.removeValue(forKey: item.account)
            }
            error = nil
            await reload()
            return true
        } catch {
            self.error = Self.describe(error)
            await reload()
            return false
        }
    }

    /// Authenticates the device owner before reading and revealing the secret
    /// value. Never touches the keychain if authentication fails or is cancelled.
    @discardableResult
    func reveal(account: String, label: String) async -> String? {
        do {
            let authenticated = try await authenticator.authenticate(reason: "Show the secret “\(label)”")
            guard authenticated else { return nil }
            // Capture AFTER authentication returns: the biometric/password
            // sheet resigns active state (bumping `revealGeneration`), which
            // must not cancel an auth the user just approved. Any clear, hide,
            // change, or delete *after* auth returns drops the late read.
            let generation = revealGeneration
            let expectedChangedAt = items.first(where: { $0.account == account })?.changedAt ?? secrets.changedAt(for: account)
            let value = try await secrets.reveal(account)
            guard revealGeneration == generation else { return nil }
            if let value {
                revealed[account] = value
                revealedChangedAt[account] = expectedChangedAt
                error = nil
            } else {
                revealed.removeValue(forKey: account)
                revealedChangedAt.removeValue(forKey: account)
                await reload()
            }
            return value
        } catch let authError as LAError where authError.code == .userCancel || authError.code == .systemCancel || authError.code == .appCancel {
            return nil
        } catch {
            self.error = Self.describe(error)
            return nil
        }
    }

    func hide(account: String) {
        revealGeneration &+= 1
        revealed.removeValue(forKey: account)
        revealedChangedAt.removeValue(forKey: account)
    }

    func clearRevealed() {
        revealGeneration &+= 1
        revealed.removeAll()
        revealedChangedAt.removeAll()
    }

    /// Revokes both read and change grants for `notebook` on `account`.
    func revoke(notebook: String, account: String) async {
        ledger.revoke(notebook: notebook, capability: DeviceBridge.secretReadCapability(account))
        ledger.revoke(notebook: notebook, capability: DeviceBridge.secretSetCapability(account))
        await reload()
    }

    private func pruneDeletedStampedGrants() {
        let stampedNotebooks = Set(ledger.grants.compactMap { $0.stamp != nil ? $0.notebook : nil })
        for path in stampedNotebooks where fileStatus(path) == .deleted {
            ledger.revoke(notebook: path)
        }
    }

    private static func describe(_ error: Error) -> String {
        if error is SecretStoreLocked {
            return "The keychain is locked until the device is first unlocked."
        }
        if let callError = error as? DeviceCallError {
            return callError.message
        }
        return error.localizedDescription
    }

    // MARK: Formatting helpers

    static func accessLabel(canRead: Bool, canChange: Bool) -> String {
        switch (canRead, canChange) {
        case (true, true): return "Can read and change"
        case (true, false): return "Can read"
        case (false, true): return "Can change"
        case (false, false): return "No access"
        }
    }

    static func lastReadLabel(_ date: Date?, now: Date) -> String {
        guard let date else { return "Never read" }
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        return "Last read \(formatter.localizedString(for: date, relativeTo: now))"
    }

    static func unusedReasonText(_ reason: SecretUnusedReason, now: Date) -> String {
        switch reason {
        case .noNotebookAccess:
            return "No notebook can read it"
        case .neverRead:
            return "Never read"
        case let .unreadSince(date):
            let calendar = Calendar.current
            let sameYear = calendar.component(.year, from: date) == calendar.component(.year, from: now)
            let formatter = DateFormatter()
            formatter.setLocalizedDateFormatFromTemplate(sameYear ? "MMMM" : "MMMM yyyy")
            return "Not read since \(formatter.string(from: date))"
        }
    }

    static func metadataLine(for summary: SecretSummary, now: Date) -> String {
        var parts: [String] = []
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .full
        if let savedAt = summary.savedAt {
            parts.append("Saved \(formatter.localizedString(for: savedAt, relativeTo: now))")
        }
        if let changedAt = summary.changedAt, summary.savedAt == nil || changedAt != summary.savedAt {
            let actor = summary.changedBy.map { $0 == SharedSecrets.settingsActor ? "Settings" : URL(fileURLWithPath: $0).lastPathComponent }
            if let actor {
                parts.append("Changed \(formatter.localizedString(for: changedAt, relativeTo: now)) by \(actor)")
            } else {
                parts.append("Changed \(formatter.localizedString(for: changedAt, relativeTo: now))")
            }
        } else if let actor = summary.changedBy, actor != SharedSecrets.settingsActor {
            let name = URL(fileURLWithPath: actor).lastPathComponent
            parts.append("Last changed by \(name)")
        }
        return parts.joined(separator: " · ")
    }

    static func deleteConfirmationMessage(label: String, readers: [String]) -> String {
        let names = readers.map { URL(fileURLWithPath: $0).lastPathComponent }
        guard !names.isEmpty else {
            return "No notebook reads “\(label)”. This removes it from the keychain."
        }
        let list: String
        switch names.count {
        case 1: list = names[0]
        case 2: list = "\(names[0]) and \(names[1])"
        default: list = names.dropLast().joined(separator: ", ") + " and \(names.last!)"
        }
        let verb = names.count == 1 ? "reads" : "read"
        return "\(list) \(verb) “\(label)” and will no longer find it."
    }

    static func deleteUnusedConfirmationMessage(labels: [String]) -> String {
        "This removes from the keychain: \(labels.joined(separator: ", "))."
    }
}

/// The share sheet's switch and the notebooks it offers (#449), kept in
/// the App Group for the share extension.
struct ShareSheetSettings: View {
    @AppStorage(AppGroup.shareSheetKey, store: AppGroup.defaults()) private var enabled = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var notebooks = ShareNotebooks.shared()?.list() ?? []
    @State private var picking = false
    @State private var failure: String?

    var body: some View {
        Section {
            Toggle("Run Notebooks from the Share Sheet", isOn: $enabled)
            if enabled {
                ForEach(notebooks) { notebook in
                    LabeledContent {
                        Button("Remove") { change { try $0.remove(notebook.id) } }
                            .accessibilityLabel("Remove \(notebook.name) from the share sheet")
                    } label: {
                        Text(notebook.name)
                        Text(notebook.path)
                    }
                }
                Button("Add Notebook…") { picking = true }
            }
            if let failure {
                Text(failure).foregroundStyle(.red)
            }
        } footer: {
            Text("Experimental. Ganymede's Run a Notebook in the share sheet runs one of these notebooks on what you share, with no window. It runs a copy that Ganymede updates when you save or rename the notebook in the app; if you edit it outside the app, add it again to update it. It can't ask for permissions: it uses only what each notebook was allowed with Always.")
        }
        .onAppear { reload() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload() }
        }
        .onReceive(
            NotificationCenter.default
                .publisher(for: ShareNotebooks.didChangeNotification)
                .receive(on: DispatchQueue.main)
        ) { _ in
            reload()
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            reload()
        }
        #endif
        .fileImporter(isPresented: $picking, allowedContentTypes: Self.notebookTypes) { result in
            let url: URL
            switch result {
            case let .success(picked): url = picked
            case let .failure(error):
                failure = "Couldn't pick the notebook: \(error.localizedDescription)"
                return
            }
            change { store in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try store.add(url)
            }
        }
    }

    private func reload() {
        notebooks = ShareNotebooks.shared()?.list() ?? []
    }

    /// As File › Open… takes (`DefaultApp.notebookType`): where another app
    /// claims `.ipynb`, its type isn't `org.jupyter.ipynb`.
    static var notebookTypes: [UTType] {
        [.jupyterNotebook, UTType(filenameExtension: "ipynb") ?? .jupyterNotebook]
    }

    private func change(_ edit: (ShareNotebooks) throws -> Void) {
        guard let store = ShareNotebooks.shared() else { return }
        do {
            try edit(store)
            failure = nil
        } catch {
            failure = "Couldn't change the share sheet's notebooks: \(error.localizedDescription)"
        }
        notebooks = store.list()
    }
}

/// The kept answers, grouped by notebook, for `DeviceSettings`.
@MainActor
@Observable
final class DeviceGrants {
    struct Notebook {
        let path: String
        let grants: [LedgerGrant]
        /// Folders it was given, in the order they were picked.
        let folders: [FolderGrant]
        /// True when the notebook's file cannot currently be reached (e.g. an
        /// unmounted volume) while its grants are still kept for Revoke.
        let notFound: Bool
        var name: String { URL(fileURLWithPath: path).lastPathComponent }
    }

    @ObservationIgnored private let ledger: PermissionLedger
    @ObservationIgnored private let folders: FolderGrants
    @ObservationIgnored private let fileStatus: (String) -> NotebookFileStatus
    private(set) var notebooks: [Notebook] = []

    init(
        ledger: PermissionLedger? = nil,
        folders: FolderGrants? = nil,
        fileStatus: @escaping (String) -> NotebookFileStatus = NotebookFileStatus.of
    ) {
        self.ledger = ledger ?? PermissionLedger(store: AppGroup.ledgerStore())
        self.folders = folders ?? FolderGrants()
        self.fileStatus = fileStatus
        reload()
    }

    /// Reads the stores again: a window may have kept an answer, or a
    /// folder, since. Drops stamped grants for notebooks whose file is missing
    /// while their parent folder exists; keeps unreachable ones ("Not found").
    func reload() {
        let stampedNotebooks = Set(ledger.grants.compactMap { $0.stamp != nil ? $0.notebook : nil })
        for path in stampedNotebooks where fileStatus(path) == .deleted {
            ledger.revoke(notebook: path)
        }
        let byPath = Dictionary(grouping: ledger.grants, by: \.notebook)
        let foldersByPath = Dictionary(grouping: folders.grants, by: \.notebook)
        notebooks = Set(byPath.keys).union(foldersByPath.keys).sorted().map { path in
            Notebook(
                path: path, grants: (byPath[path] ?? []).sorted { $0.capability < $1.capability },
                folders: foldersByPath[path] ?? [],
                notFound: fileStatus(path) == .notFound)
        }
    }

    func revokeFolder(_ id: String) {
        folders.revoke(id)
        reload()
    }

    func revoke(_ notebook: String, _ capability: String) {
        ledger.revoke(notebook: notebook, capability: capability)
        reload()
    }

    /// Everything kept now, not only what was listed: another window may
    /// have kept an answer or a folder since the last reload.
    func revokeAll() {
        for path in Set(ledger.grants.map(\.notebook)) {
            ledger.revoke(notebook: path)
        }
        for path in Set(folders.grants.map(\.notebook)) {
            folders.revoke(notebook: path)
        }
        reload()
    }

    /// A folder row's second line: its access and, on the Mac, where it
    /// is, so two folders of one name can be told apart.
    static func detail(_ folder: FolderGrant) -> String {
        let access = folder.writable ? "Folder, read and write" : "Folder, read only"
        #if os(macOS)
        if let path = location(folder) { return "\(access) · \(path)" }
        #endif
        return access
    }

    #if os(macOS)
    /// Where `folder` is now, with `~` for the home folder, or nil when
    /// its bookmark doesn't resolve without UI or mounting a volume.
    static func location(_ folder: FolderGrant) -> String? {
        var stale = false
        let quiet: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
        let url = (try? URL(
            resolvingBookmarkData: folder.bookmark, options: quiet.union(.withSecurityScope),
            relativeTo: nil, bookmarkDataIsStale: &stale))
            ?? (try? URL(resolvingBookmarkData: folder.bookmark, options: quiet, relativeTo: nil, bookmarkDataIsStale: &stale))
        guard let path = url?.path else { return nil }
        return (path as NSString).abbreviatingWithTildeInPath
    }
    #endif

    /// A capability's name in a list: “Location”, “Secret “github””,
    /// “Change secret “github””.
    static func name(_ capability: String, secretLabel: ((String) -> String)? = nil) -> String {
        if let shortcut = DeviceBridge.shortcutName(capability) { return "Shortcut “\(shortcut)”" }
        if let secret = DeviceBridge.secretCapability(capability) {
            let shown = secretLabel?(secret.name) ?? secret.name
            switch secret {
            case .read: return "Secret “\(shown)”"
            case .set: return "Change secret “\(shown)”"
            case .delete: return "Delete secret “\(shown)”"
            }
        }
        return switch capability {
        case "notifications": "Notifications"
        case "location": "Location"
        case "motion": "Motion & Fitness"
        case "camera": "Camera"
        case "photos": "Photos"
        case "contacts": "Contacts"
        case "reminders": "Reminders"
        case "calendar": "Calendars"
        case "microphone": "Microphone"
        case "bluetooth": "Bluetooth"
        case "shortcuts": "Shortcuts"
        case "secrets": "Secrets"
        default: capability
        }
    }
}

/// Notebook widgets (#436, #494), off by default. Stored in the App Group,
/// where the widget reads it too. Also manages App Group copies of notebooks
/// opted in to headless background refresh and prunes entries for deleted
/// notebooks when Settings opens or the app returns to the foreground.
struct WidgetSettings: View {
    @AppStorage(AppGroup.widgetsKey, store: AppGroup.defaults()) private var enabled = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var notebooks = WidgetNotebooks.shared()?.list() ?? []
    @State private var picking = false
    @State private var failure: String?

    var body: some View {
        Section {
            Toggle("Notebook Widgets", isOn: $enabled)
                .onChange(of: enabled) {
                    // Off forgets what was published (#494); the reload makes
                    // placed widgets show the off state at once.
                    WidgetCleanup.switchChanged(enabled: enabled) {
                        WidgetCenter.shared.reloadTimelines(ofKind: AppGroup.widgetKind)
                    }
                }
            if enabled {
                ForEach(notebooks) { notebook in
                    LabeledContent {
                        Button("Remove") { change { try $0.remove(notebook.id) } }
                            .accessibilityLabel("Remove \(notebook.name) from widget background refresh")
                    } label: {
                        Text(notebook.name)
                        Text(notebook.path)
                    }
                }
                Button("Add Notebook for Background Refresh…") { picking = true }
            }
            if let failure {
                Text(failure).foregroundStyle(.red)
            }
        } footer: {
            Text("Experimental. A notebook's cells can publish what a Ganymede widget shows with device.widget.update; edit the widget to pick one. Tapping the widget opens the notebook. To let a widget rerun a notebook on a schedule, add a copy here and turn on Refresh in Background in Edit Widget (off by default). Background refresh runs the copy taken when you add the notebook (add it again to update it) and uses only permissions allowed with Always. The switch applies at once, to notebooks already open. Turning it off clears what notebooks published.")
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: ShareSheetSettings.notebookTypes) { result in
            let url: URL
            switch result {
            case let .success(picked): url = picked
            case let .failure(error):
                failure = "Couldn't pick the notebook: \(error.localizedDescription)"
                return
            }
            change { store in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try store.add(url)
            }
        }
        .onAppear { pruneAndReload() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { pruneAndReload() }
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            pruneAndReload()
        }
        #endif
    }

    private func pruneAndReload() {
        #if os(iOS)
        LinkFolderStore.shared.withAccess { _ in
            _ = WidgetCleanup.pruneMissing()
        }
        #else
        WidgetCleanup.pruneMissing()
        #endif
        notebooks = WidgetNotebooks.shared()?.list() ?? []
    }

    private func change(_ edit: (WidgetNotebooks) throws -> Void) {
        guard let store = WidgetNotebooks.shared() else { return }
        do {
            try edit(store)
            failure = nil
            WidgetCenter.shared.reloadTimelines(ofKind: AppGroup.widgetKind)
        } catch {
            failure = "Couldn't change the widget refresh notebooks: \(error.localizedDescription)"
        }
        notebooks = store.list()
    }
}
