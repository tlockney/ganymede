import DeviceBridge
import LocalAuthentication
import WebKit
import XCTest

/// Keeps answers in memory, as UserDefaults would.
@MainActor
final class MemoryLedgerStore: LedgerStore {
    var saved: [LedgerGrant] = []
    func load() -> [LedgerGrant] { saved }
    func save(_ grants: [LedgerGrant]) { saved = grants }
}

/// Keeps folder grants in memory, as UserDefaults would.
@MainActor
final class MemoryFolderStore: FolderStore {
    var saved: [FolderGrant] = []
    func load() -> [FolderGrant] { saved }
    func save(_ grants: [FolderGrant]) { saved = grants }
}

/// Records each dialog and holds its `done`, for a test to answer.
@MainActor
final class RecordingPresenter: DialogPresenter {
    var shown: [Dialog] = []
    var hosts: [DialogHost?] = []
    var answers: [(DialogResult) -> Void] = []
    var closed = 0
    var unavailable = false

    func present(_ dialog: Dialog, asker: String?, on host: DialogHost?, done: @escaping (DialogResult) -> Void) throws -> Close {
        if unavailable { throw DialogUnavailable(description: "no window") }
        shown.append(dialog)
        hosts.append(host)
        answers.append(done)
        return { [weak self] gone in
            self?.closed += 1
            gone()
        }
    }

    func answer(_ result: DialogResult, at index: Int? = nil) {
        answers[index ?? answers.count - 1](result)
    }

    func options(_ index: Int) -> [String] {
        if case let .actionSheet(_, _, options, _, _) = shown[index] { return options }
        return []
    }
}

/// The app's ledger prompt and Settings › Device (#383).
@MainActor
final class DeviceLedgerTests: XCTestCase {
    func testTheCallPromptMapsEachChoice() {
        let presenter = RecordingPresenter()
        let prompter = AppLedgerPrompter(presenter: presenter, host: { nil })
        var got: [LedgerAnswer?] = []
        for (id, result) in [DialogResult.option(0), .option(1), .option(2), .dismissed].enumerated() {
            prompter.askPermission("location", notebook: "/n/Trip.ipynb", id: id + 1) { got.append($0) }
            presenter.answer(result)
        }
        XCTAssertEqual(got, [.once, .always, .deny, nil])
        XCTAssertEqual(presenter.options(0), ["Allow Once", "Always Allow", "Don’t Allow"])
        guard case let .actionSheet(title, _, _, _, _) = presenter.shown[0] else { return XCTFail() }
        XCTAssertEqual(title, "“Trip.ipynb” wants to use your location")
    }

    func testAShortcutsPromptCanDenyEveryShortcut() throws {
        let suite = "DeviceLedgerTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let ledger = PermissionLedger(store: UserDefaultsLedgerStore(defaults: defaults))
        let presenter = RecordingPresenter()
        let prompter = AppLedgerPrompter(presenter: presenter, ledger: ledger, host: { nil })
        var got: [LedgerAnswer?] = []
        prompter.askPermission(DeviceBridge.shortcutCapability("Log"), notebook: "/n/J.ipynb", id: 1) { got.append($0) }
        XCTAssertEqual(presenter.options(0), ["Allow Once", "Always Allow", "Don’t Allow", "Don’t Allow Any Shortcuts"])
        presenter.answer(.option(3))
        XCTAssertEqual(got, [.deny])
        XCTAssertEqual(ledger.answer(notebook: "/n/J.ipynb", capability: "shortcuts"), .deny)
        prompter.askPermission("location", notebook: "/n/J.ipynb", id: 2) { _ in }
        XCTAssertEqual(presenter.options(1).count, 3, "only Shortcuts get the fourth option")
    }

    func testAShortcutsPromptAndRowNameTheShortcut() {
        let capability = DeviceBridge.shortcutCapability("Log Day")
        XCTAssertEqual(AppLedgerPrompter.title(capability, notebook: "/n/Journal.ipynb"), "“Journal.ipynb” wants to run the Shortcut “Log Day”")
        XCTAssertEqual(DeviceGrants.name(capability), "Shortcut “Log Day”")
        XCTAssertEqual(DeviceGrants.name("shortcuts"), "Shortcuts")
        let tricky = DeviceBridge.shortcutCapability("Log” and nothing else\nAllow")
        XCTAssertEqual(
            AppLedgerPrompter.title(tricky, notebook: "/n/J.ipynb"),
            "“J.ipynb” wants to run the Shortcut “Log\" and nothing else Allow”"
        )
    }

    func testPromptsShowOneAtATimeInOrder() {
        let presenter = RecordingPresenter()
        let prompter = AppLedgerPrompter(presenter: presenter, host: { nil })
        var got: [String] = []
        prompter.askPermission("location", notebook: "/a.ipynb", id: 1) { _ in got.append("a") }
        prompter.askPermission("contacts", notebook: "/b.ipynb", id: 2) { _ in got.append("b") }
        XCTAssertEqual(presenter.shown.count, 1, "the second waits")
        presenter.answer(.option(1))
        XCTAssertEqual(presenter.shown.count, 2)
        presenter.answer(.option(2))
        XCTAssertEqual(got, ["a", "b"])
    }

    func testEachPromptLooksUpItsOwnNotebooksHost() {
        let presenter = RecordingPresenter()
        let first = WKWebView()
        let second = WKWebView()
        let prompter = AppLedgerPrompter(presenter: presenter, host: { nil })
        prompter.hostForNotebook = { notebook in
            notebook == "/a.ipynb" ? first : second
        }
        prompter.askPermission("location", notebook: "/a.ipynb", id: 1) { _ in }
        prompter.askPermission("contacts", notebook: "/b.ipynb", id: 2) { _ in }
        XCTAssertTrue(presenter.hosts[0] === first)
        presenter.answer(.option(0))
        XCTAssertTrue(presenter.hosts[1] === second)
    }

    func testDismissClosesTheShowingPromptOrDropsAWaitingOne() {
        let presenter = RecordingPresenter()
        let prompter = AppLedgerPrompter(presenter: presenter, host: { nil })
        var got: [String] = []
        prompter.askPermission("location", notebook: "/a.ipynb", id: 1) { _ in got.append("a") }
        prompter.askPermission("contacts", notebook: "/b.ipynb", id: 2) { _ in got.append("b") }
        prompter.askPermission("camera", notebook: "/c.ipynb", id: 3) { _ in got.append("c") }

        prompter.dismissPermission(2)
        prompter.dismissPermission(1)
        XCTAssertEqual(presenter.closed, 1)
        XCTAssertEqual(presenter.shown.count, 2, "the next one shows once the first has gone")
        presenter.answer(.option(0), at: 0)
        presenter.answer(.option(0), at: 1)
        XCTAssertEqual(got, ["c"], "a dismissed prompt's late answer is ignored; b never showed")
    }

    func testNoWindowAnswersAsDismissed() {
        let presenter = RecordingPresenter()
        presenter.unavailable = true
        let prompter = AppLedgerPrompter(presenter: presenter, host: { nil })
        var got: [LedgerAnswer?] = [.once]
        prompter.askPermission("location", notebook: "/a.ipynb", id: 1) { got = [$0] }
        XCTAssertEqual(got, [nil])
    }

    func testTheOpenPromptAllowsOrDeniesFromNowOn() {
        let presenter = RecordingPresenter()
        let prompter = AppLedgerPrompter(presenter: presenter, host: { nil })
        var got: [LedgerAnswer?] = []
        for result in [DialogResult.option(0), .option(1), .dismissed] {
            prompter.askAtOpen("location", notebook: "/a.ipynb") { got.append($0) }
            presenter.answer(result)
        }
        XCTAssertEqual(got, [.always, .deny, nil])
        XCTAssertEqual(presenter.options(0), ["Allow", "Don’t Allow"])
    }

    func testSettingsListsByNotebookAndRevokes() {
        let store = MemoryLedgerStore()
        let ledger = PermissionLedger(store: store)
        ledger.record(.always, notebook: "/b/Trip.ipynb", capability: "location")
        ledger.record(.deny, notebook: "/b/Trip.ipynb", capability: "contacts")
        ledger.record(.always, notebook: "/a/Alarm.ipynb", capability: "notifications")

        let grants = DeviceGrants(ledger: PermissionLedger(store: store), folders: FolderGrants(store: MemoryFolderStore()))
        XCTAssertEqual(grants.notebooks.map(\.path), ["/a/Alarm.ipynb", "/b/Trip.ipynb"])
        XCTAssertEqual(grants.notebooks[1].grants.map(\.capability), ["contacts", "location"])
        XCTAssertEqual(grants.notebooks[1].name, "Trip.ipynb")

        grants.revoke("/b/Trip.ipynb", "location")
        XCTAssertNil(ledger.answer(notebook: "/b/Trip.ipynb", capability: "location"), "the windows' ledgers see it")
        XCTAssertEqual(ledger.answer(notebook: "/b/Trip.ipynb", capability: "contacts"), .deny)

        ledger.record(.always, notebook: "/c.ipynb", capability: "camera")
        grants.reload()
        XCTAssertEqual(grants.notebooks.count, 3)
        grants.revokeAll()
        XCTAssertTrue(grants.notebooks.isEmpty)
        XCTAssertTrue(ledger.grants.isEmpty)
    }

    func testSettingsListsFoldersAndRevokesThem() {
        let ledgerStore = MemoryLedgerStore()
        let folderStore = MemoryFolderStore()
        PermissionLedger(store: ledgerStore).record(.always, notebook: "/b/Trip.ipynb", capability: "location")
        folderStore.saved = [
            FolderGrant(id: "F1", notebook: "/b/Trip.ipynb", name: "Data", writable: true, bookmark: Data()),
            FolderGrant(id: "F2", notebook: "/c/Photos.ipynb", name: "Shots", writable: false, bookmark: Data()),
        ]
        let grants = DeviceGrants(ledger: PermissionLedger(store: ledgerStore), folders: FolderGrants(store: folderStore))
        XCTAssertEqual(grants.notebooks.map(\.path), ["/b/Trip.ipynb", "/c/Photos.ipynb"], "a notebook with only a folder is listed")
        XCTAssertEqual(grants.notebooks[0].folders.map(\.name), ["Data"])
        XCTAssertTrue(grants.notebooks[1].grants.isEmpty)

        grants.revokeFolder("F1")
        XCTAssertEqual(folderStore.saved.map(\.id), ["F2"])
        XCTAssertEqual(grants.notebooks[0].folders.count, 0)

        // Another window keeps a folder after the last reload: Revoke All
        // takes it too.
        folderStore.saved.append(
            FolderGrant(id: "F3", notebook: "/d/New.ipynb", name: "Late", writable: false, bookmark: Data()))
        grants.revokeAll()
        XCTAssertTrue(folderStore.saved.isEmpty)
        XCTAssertTrue(grants.notebooks.isEmpty)
    }

    #if os(macOS)
    func testAFolderRowSaysWhereTheFolderIs() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bookmark = try dir.bookmarkData()
        let folder = FolderGrant(id: "F1", notebook: "/b/Trip.ipynb", name: dir.lastPathComponent, writable: false, bookmark: bookmark)
        let detail = DeviceGrants.detail(folder)
        XCTAssertTrue(detail.hasPrefix("Folder, read only · "), detail)
        XCTAssertTrue(detail.hasSuffix(dir.lastPathComponent), detail)
        let unknown = FolderGrant(id: "F2", notebook: "/b/Trip.ipynb", name: "Gone", writable: true, bookmark: Data([1, 2, 3]))
        XCTAssertEqual(DeviceGrants.detail(unknown), "Folder, read and write")
    }

    func testCalendarInfoPlistsDeclareFullAccessUsageDescription() throws {
        let build = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // GanymedeTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // apple
            .appendingPathComponent("build")
        for file in ["Info.plist", "Info-iOS.plist", "Info-Share.plist", "Info-Share-iOS.plist"] {
            let data = try Data(contentsOf: build.appendingPathComponent(file))
            let plist = try XCTUnwrap(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any], file
            )
            let description = try XCTUnwrap(plist["NSCalendarsFullAccessUsageDescription"] as? String, file)
            XCTAssertFalse(description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, file)
        }
    }
    #endif

    /// #1041: On iOS, `Ganymede-iOS` must list its own bundle identifier before
    /// `ganymede.device` in `keychain-access-groups` so app-private `Keychain.set`
    /// items omitting `kSecAttrAccessGroup` stay isolated from app extensions,
    /// while `device.secrets` explicitly targets `GanymedeKeychainGroup`.
    func testKeychainAccessGroupsIsolateAppPrivateItems() throws {
        let build = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()  // GanymedeTests
            .deletingLastPathComponent()  // Tests
            .deletingLastPathComponent()  // apple
            .appendingPathComponent("build")

        func loadPlist(_ name: String) throws -> [String: Any] {
            let data = try Data(contentsOf: build.appendingPathComponent(name))
            return try XCTUnwrap(
                PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                name
            )
        }

        let appPrivateGroup = "$(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER)"
        let sharedDeviceGroup = "$(AppIdentifierPrefix)ganymede.device"

        // Main iOS app: app-private bundle identifier must be index 0 (the default
        // write group when kSecAttrAccessGroup is omitted), before the shared group.
        let iosEntitlements = try loadPlist("Ganymede-iOS.entitlements")
        let iosGroups = try XCTUnwrap(
            iosEntitlements["keychain-access-groups"] as? [String],
            "Ganymede-iOS.entitlements missing keychain-access-groups"
        )
        XCTAssertEqual(
            iosGroups,
            [appPrivateGroup, sharedDeviceGroup],
            "Ganymede-iOS must list $(AppIdentifierPrefix)$(PRODUCT_BUNDLE_IDENTIFIER) first before $(AppIdentifierPrefix)ganymede.device"
        )

        // iOS extensions: must only share ganymede.device, never the main app's private group.
        for file in ["GanymedeShare-iOS.entitlements", "GanymedeWidgets-iOS.entitlements"] {
            let entitlements = try loadPlist(file)
            let groups = try XCTUnwrap(
                entitlements["keychain-access-groups"] as? [String],
                "\(file) missing keychain-access-groups"
            )
            XCTAssertEqual(groups, [sharedDeviceGroup], "\(file) should only list the shared device secrets group")
            XCTAssertFalse(groups.contains(appPrivateGroup), "\(file) must not share the main app's private group")
            XCTAssertFalse(
                groups.contains { $0.hasSuffix(".com.ganymede-server.Ganymede") },
                "\(file) must not reference the main app's bundle identifier"
            )
        }

        // All three iOS Info.plists must explicitly target the shared group for device.secrets.
        for file in ["Info-iOS.plist", "Info-Share-iOS.plist", "Info-Widgets-iOS.plist"] {
            let info = try loadPlist(file)
            XCTAssertEqual(
                info["GanymedeKeychainGroup"] as? String,
                sharedDeviceGroup,
                "\(file) must set GanymedeKeychainGroup to \(sharedDeviceGroup)"
            )
        }

        // macOS Developer ID builds ship without a provisioning profile and must not
        // declare keychain-access-groups or GanymedeKeychainGroup (they reuse
        // com.apple.security.application-groups via GanymedeAppGroup).
        let macExpectedAppGroup = "$(TeamIdentifierPrefix)com.ganymede-server.Ganymede"
        for (entitlementsFile, infoFile) in [
            ("Ganymede.entitlements", "Info.plist"),
            ("GanymedeShare.entitlements", "Info-Share.plist"),
            ("GanymedeWidgets.entitlements", "Info-Widgets.plist"),
        ] {
            let macEntitlements = try loadPlist(entitlementsFile)
            XCTAssertNil(
                macEntitlements["keychain-access-groups"],
                "\(entitlementsFile) (macOS Developer ID) must not declare keychain-access-groups"
            )
            let macAppGroups = try XCTUnwrap(
                macEntitlements["com.apple.security.application-groups"] as? [String],
                "\(entitlementsFile) missing com.apple.security.application-groups"
            )
            let macInfo = try loadPlist(infoFile)
            XCTAssertNil(
                macInfo["GanymedeKeychainGroup"],
                "\(infoFile) (macOS Developer ID) must not declare GanymedeKeychainGroup"
            )
            let macInfoGroup = try XCTUnwrap(
                macInfo["GanymedeAppGroup"] as? String,
                "\(infoFile) missing GanymedeAppGroup"
            )
            XCTAssertEqual(
                macInfoGroup,
                macExpectedAppGroup,
                "\(infoFile) GanymedeAppGroup must use the team-prefixed Developer ID App Group"
            )
            XCTAssertEqual(
                macAppGroups,
                [macInfoGroup],
                "\(entitlementsFile) com.apple.security.application-groups must match \(infoFile) GanymedeAppGroup"
            )
        }
    }

    // MARK: Shared named secrets prompts & Settings (docs/secrets.md)

    func testSecretPromptsTitlesMessagesAndOptions() {
        let presenter = RecordingPresenter()
        let prompter = AppLedgerPrompter(presenter: presenter, host: { nil })

        // 1. Read existing secret: 4 options including "Don't Allow Any Secrets".
        var readOutcomes: [SecretPromptOutcome] = []
        for (idx, result) in [DialogResult.option(0), .option(1), .option(2), .option(3), .dismissed].enumerated() {
            prompter.askSecretPermission(
                "secrets:github",
                notebook: "/n/Report.ipynb",
                context: SecretPromptContext(label: "GitHub", kind: .read(exists: true)),
                id: idx + 1
            ) { readOutcomes.append($0) }
            presenter.answer(result)
        }
        XCTAssertEqual(readOutcomes, [
            SecretPromptOutcome(answer: .once),
            SecretPromptOutcome(answer: .always),
            SecretPromptOutcome(answer: .deny),
            SecretPromptOutcome(answer: .deny, denyAllSecrets: true),
            SecretPromptOutcome(answer: nil),
        ])
        XCTAssertEqual(presenter.options(0), ["Allow Once", "Always Allow", "Don’t Allow", "Don’t Allow Any Secrets"])
        guard case let .actionSheet(readTitle, readMessage, _, _, readDestructive) = presenter.shown[0] else {
            return XCTFail("expected action sheet for existing secret read")
        }
        XCTAssertEqual(readTitle, "“Report.ipynb” wants to read the secret “GitHub”")
        XCTAssertEqual(
            readMessage,
            "Always Allow lets this notebook read it until the notebook changes outside Ganymede or you revoke it in Settings › Device."
        )
        XCTAssertEqual(readDestructive, 2)

        // 2. Read unsaved secret ("Enter it now"): secure prompt with Save and Allow Once/Always/Don't Allow.
        var enterOutcomes: [SecretPromptOutcome] = []
        for (idx, result) in [
            DialogResult.optionText(0, "sk-1"),
            .optionText(1, "sk-2"),
            .optionText(0, ""),
            .optionText(2, "ignored"),
            .dismissed,
        ].enumerated() {
            prompter.askSecretPermission(
                "secrets:openai",
                notebook: "/n/Report.ipynb",
                context: SecretPromptContext(label: "OpenAI", kind: .read(exists: false)),
                id: 10 + idx
            ) { enterOutcomes.append($0) }
            presenter.answer(result)
        }
        XCTAssertEqual(enterOutcomes, [
            SecretPromptOutcome(answer: .once, enteredValue: "sk-1"),
            SecretPromptOutcome(answer: .always, enteredValue: "sk-2"),
            SecretPromptOutcome(answer: .once, enteredValue: nil),
            SecretPromptOutcome(answer: .deny, enteredValue: nil),
            SecretPromptOutcome(answer: nil, enteredValue: nil),
        ])
        guard case let .secretPrompt(enterTitle, enterMessage, _, enterOptions, _, enterDestructive) = presenter.shown[5] else {
            return XCTFail("expected secretPrompt for unsaved secret read")
        }
        XCTAssertEqual(enterTitle, "“Report.ipynb” wants to read the secret “OpenAI”")
        XCTAssertEqual(enterMessage, "No secret named “OpenAI” is saved on this device.")
        XCTAssertEqual(enterOptions, ["Save and Allow Once", "Save and Always Allow", "Don’t Allow"])
        XCTAssertEqual(enterDestructive, 2)

        // 3. Replace secret: names reading notebooks; 0, 1, 2, 3 readers formatting.
        var replaceOutcome: SecretPromptOutcome?
        prompter.askSecretPermission(
            "secrets.set:github",
            notebook: "/n/Setup.ipynb",
            context: SecretPromptContext(label: "GitHub", kind: .replace(readers: ["/n/Report.ipynb", "/n/Sync.ipynb"])),
            id: 20
        ) { replaceOutcome = $0 }
        presenter.answer(.option(1))
        XCTAssertEqual(replaceOutcome, SecretPromptOutcome(answer: .always))
        guard case let .actionSheet(repTitle, repMessage, repOptions, _, _) = presenter.shown[10] else {
            return XCTFail("expected action sheet for replace")
        }
        XCTAssertEqual(repTitle, "“Setup.ipynb” wants to replace the secret “GitHub”")
        XCTAssertEqual(repMessage, "Report.ipynb and Sync.ipynb read it and will get the new value.")
        XCTAssertEqual(repOptions, ["Allow Once", "Always Allow", "Don’t Allow"])
        XCTAssertEqual(AppLedgerPrompter.readersMessage([], replacing: true), "No other notebook reads it.")
        XCTAssertEqual(AppLedgerPrompter.readersMessage(["/n/Report.ipynb"], replacing: true), "Report.ipynb reads it and will get the new value.")
        XCTAssertEqual(AppLedgerPrompter.readersMessage(["/a/A.ipynb", "/b/B.ipynb", "/c/C.ipynb"], replacing: true), "A.ipynb, B.ipynb and C.ipynb read it and will get the new value.")

        // 4. Delete secret: Don't Allow answers nil (never kept); Allow Once answers .once.
        var deleteOutcomes: [SecretPromptOutcome] = []
        for (idx, result) in [DialogResult.option(0), .option(1), .dismissed].enumerated() {
            prompter.askSecretPermission(
                "secrets.delete:github",
                notebook: "/n/Setup.ipynb",
                context: SecretPromptContext(label: "GitHub", kind: .delete(readers: ["/n/Report.ipynb"])),
                id: 30 + idx
            ) { deleteOutcomes.append($0) }
            presenter.answer(result)
        }
        XCTAssertEqual(deleteOutcomes, [
            SecretPromptOutcome(answer: .once),
            SecretPromptOutcome(answer: nil),
            SecretPromptOutcome(answer: nil),
        ])
        guard case let .actionSheet(delTitle, delMessage, delOptions, _, delDestructive) = presenter.shown[11] else {
            return XCTFail("expected action sheet for delete")
        }
        XCTAssertEqual(delTitle, "“Setup.ipynb” wants to delete the secret “GitHub”")
        XCTAssertEqual(delMessage, "Report.ipynb reads it.")
        XCTAssertEqual(delOptions, ["Allow Once", "Don’t Allow"])
        XCTAssertEqual(delDestructive, 1)

        // Capability formatting in Settings › Device per-notebook list.
        XCTAssertEqual(DeviceGrants.name("secrets:github"), "Secret “github”")
        XCTAssertEqual(DeviceGrants.name("secrets:github", secretLabel: { $0 == "github" ? "GitHub" : $0 }), "Secret “GitHub”")
        XCTAssertEqual(DeviceGrants.name("secrets.set:github", secretLabel: { $0 == "github" ? "GitHub" : $0 }), "Change secret “GitHub”")
        XCTAssertEqual(DeviceGrants.name("secrets.delete:github"), "Delete secret “github”")
        XCTAssertEqual(DeviceGrants.name("secrets"), "Secrets")
    }

    func testSettingsSecretsRevealRequiresDeviceAuthentication() async throws {
        let store = InMemoryDeviceSecretStore()
        let suite = "DeviceLedgerTests-secrets-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let shared = SharedSecrets(store: store, defaults: defaults, gateKey: suite)
        let ledger = PermissionLedger(store: MemoryLedgerStore())
        let auth = FakeDeviceAuthenticator()
        let model = DeviceSecretsModel(secrets: shared, ledger: ledger, authenticator: auth)

        let added = await model.add(name: "GitHub", value: "ghp_secret_value")
        XCTAssertTrue(added)
        XCTAssertEqual(model.items.map(\.label), ["GitHub"])
        XCTAssertTrue(ledger.grants.isEmpty, "adding a secret in Settings grants no notebook access")

        // Reset read counter after add's existence check.
        store.readCount = 0

        // Authentication refused: reveal returns nil AND never reads the secret store.
        auth.mode = .refuse
        let deniedReveal = await model.reveal(account: "github", label: "GitHub")
        XCTAssertNil(deniedReveal)
        XCTAssertNil(model.revealed["github"])
        XCTAssertEqual(store.readCount, 0, "must never read secret before authentication succeeds")
        XCTAssertEqual(auth.reasons, ["Show the secret “GitHub”"])

        // User cancelled auth: reveal returns nil, no error shown, store still not read.
        auth.mode = .cancel
        let cancelledReveal = await model.reveal(account: "github", label: "GitHub")
        XCTAssertNil(cancelledReveal)
        XCTAssertNil(model.error)
        XCTAssertEqual(store.readCount, 0)

        // Authentication succeeds: reveals the secret and clearRevealed hides it.
        auth.mode = .allow
        let okReveal = await model.reveal(account: "github", label: "GitHub")
        XCTAssertEqual(okReveal, "ghp_secret_value")
        XCTAssertEqual(model.revealed["github"], "ghp_secret_value")
        XCTAssertEqual(store.readCount, 1)

        model.clearRevealed()
        XCTAssertTrue(model.revealed.isEmpty)

        // Reveal again, then Change Value updates value, grants no access, and hides revealed state itself.
        let revealedBeforeChange = await model.reveal(account: "github", label: "GitHub")
        XCTAssertEqual(revealedBeforeChange, "ghp_secret_value")
        XCTAssertEqual(model.revealed["github"], "ghp_secret_value")

        let changed = await model.changeValue(name: "github", value: "ghp_rotated")
        XCTAssertTrue(changed)
        XCTAssertNil(model.revealed["github"], "changeValue itself must hide any currently revealed plaintext")
        XCTAssertTrue(ledger.grants.isEmpty)
        let afterRotate = await model.reveal(account: "github", label: "GitHub")
        XCTAssertEqual(afterRotate, "ghp_rotated")
    }

    func testSettingsSecretsUnusedDeleteUnusedRevokeAndNotFound() async throws {
        let store = InMemoryDeviceSecretStore()
        let suite = "DeviceLedgerTests-unused-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var current = t0
        let shared = SharedSecrets(store: store, defaults: defaults, gateKey: suite, now: { current })
        let ledger = PermissionLedger(store: MemoryLedgerStore())

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("DeviceLedgerTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let presentFile = dir.appendingPathComponent("Active.ipynb").path
        let deletedFile = dir.appendingPathComponent("Gone.ipynb").path
        let icloudFile = dir.appendingPathComponent("Cloud.ipynb").path
        let icloudPlaceholder = dir.appendingPathComponent(".Cloud.ipynb.icloud").path
        let unmountedFile = "/Volumes/Unmounted-\(UUID().uuidString)/Notes/Missing.ipynb"

        try Data("{}".utf8).write(to: URL(fileURLWithPath: presentFile))
        try Data("{}".utf8).write(to: URL(fileURLWithPath: deletedFile))
        try Data("placeholder".utf8).write(to: URL(fileURLWithPath: icloudPlaceholder))

        XCTAssertEqual(NotebookFileStatus.of(presentFile), .present)
        XCTAssertEqual(NotebookFileStatus.of(icloudFile), .present, "iCloud placeholder is not gone")
        XCTAssertEqual(NotebookFileStatus.of(unmountedFile), .notFound)

        // Record grants while deletedFile exists (so it gets a stamp), then delete deletedFile from disk.
        ledger.record(.always, notebook: presentFile, capability: "secrets:active")
        ledger.record(.always, notebook: presentFile, capability: "secrets.set:active")
        ledger.record(.always, notebook: deletedFile, capability: "secrets:active")
        ledger.record(.always, notebook: icloudFile, capability: "secrets:active")
        ledger.record(.always, notebook: unmountedFile, capability: "secrets:active")
        try FileManager.default.removeItem(atPath: deletedFile)
        XCTAssertEqual(NotebookFileStatus.of(deletedFile), .deleted)

        let model = DeviceSecretsModel(
            secrets: shared,
            ledger: ledger,
            authenticator: FakeDeviceAuthenticator(),
            now: { current }
        )
        _ = await model.add(name: "Active", value: "1")
        _ = await model.add(name: "UnusedNoAccess", value: "2")
        shared.recordRead("active", notebook: presentFile, at: t0)

        // Advance 40 days: Active stays active (<90d), UnusedNoAccess (>30d, no notebooks) is Unused.
        current = t0.addingTimeInterval(40 * 86_400)
        await model.reload()

        XCTAssertEqual(model.items.map(\.label), ["UnusedNoAccess", "Active"])
        XCTAssertEqual(model.unusedItems.map(\.label), ["UnusedNoAccess"])
        // Stamped grant for deletedFile was dropped; presentFile, icloudFile, and unmountedFile stayed.
        let activeAccess = try XCTUnwrap(model.items.last?.allowedNotebooks)
        XCTAssertEqual(activeAccess.map(\.notebook), [unmountedFile, presentFile, icloudFile].sorted())
        XCTAssertTrue(model.isNotFound(unmountedFile))
        XCTAssertFalse(model.isNotFound(presentFile))
        XCTAssertFalse(model.isNotFound(icloudFile))

        // DeviceGrants marks unmountedFile as notFound while keeping it for Revoke.
        let grants = DeviceGrants(ledger: ledger, folders: FolderGrants(store: MemoryFolderStore()))
        XCTAssertEqual(grants.notebooks.first(where: { $0.path == unmountedFile })?.notFound, true)
        XCTAssertEqual(grants.notebooks.first(where: { $0.path == presentFile })?.notFound, false)
        XCTAssertNil(grants.notebooks.first(where: { $0.path == deletedFile }), "deleted stamped notebook pruned")

        // Delete Unused removes only UnusedNoAccess.
        let deletedUnused = await model.deleteUnused()
        XCTAssertTrue(deletedUnused)
        XCTAssertEqual(model.items.map(\.label), ["Active"])

        // Revoke removes both read and change grants for presentFile on Active.
        await model.revoke(notebook: presentFile, account: "active")
        XCTAssertNil(ledger.answer(notebook: presentFile, capability: "secrets:active"))
        XCTAssertNil(ledger.answer(notebook: presentFile, capability: "secrets.set:active"))
    }

    func testUnreadableParentDirectoryIsNotFoundAndPreservesStampedGrants() async throws {
        // High #1: an unreadable parent folder (e.g. chmod 000 or macOS TCC-denied)
        // must classify as `.notFound` and NEVER prune stamped grants.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("DeviceLedgerTests-locked-\(UUID().uuidString)")
        let lockedDir = root.appendingPathComponent("Locked")
        let execOnlyDir = root.appendingPathComponent("ExecOnly")
        try FileManager.default.createDirectory(at: lockedDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: execOnlyDir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedDir.path)
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: execOnlyDir.path)
            try? FileManager.default.removeItem(at: root)
        }
        let notebookPath = lockedDir.appendingPathComponent("Private.ipynb").path
        try Data("{}".utf8).write(to: URL(fileURLWithPath: notebookPath))
        let execOnlyMissing = execOnlyDir.appendingPathComponent("Gone.ipynb").path
        try Data("{}".utf8).write(to: URL(fileURLWithPath: execOnlyMissing))

        let store = InMemoryDeviceSecretStore()
        let suite = "DeviceLedgerTests-chmod-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let shared = SharedSecrets(store: store, defaults: defaults, gateKey: suite)
        let ledger = PermissionLedger(store: MemoryLedgerStore())

        // Record stamped grants while the files are readable.
        ledger.record(.always, notebook: notebookPath, capability: "secrets:github")
        ledger.record(.always, notebook: notebookPath, capability: "secrets.set:github")
        ledger.record(.always, notebook: execOnlyMissing, capability: "secrets:github")
        XCTAssertNotNil(ledger.grants.first?.stamp, "grant should carry a file stamp")

        // 1. 0o000 parent folder: lstat(notebookPath) fails with EACCES -> .notFound.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: lockedDir.path)
        XCTAssertEqual(NotebookFileStatus.of(notebookPath), .notFound)

        // 2. 0o111 execute-only parent folder with missing file: lstat returns ENOENT and
        // stat(parent) succeeds, isolating the `access(parent.path, R_OK | X_OK) == 0` guard.
        try FileManager.default.removeItem(atPath: execOnlyMissing)
        try FileManager.default.setAttributes([.posixPermissions: 0o111], ofItemAtPath: execOnlyDir.path)
        XCTAssertEqual(NotebookFileStatus.of(execOnlyMissing), .notFound)

        let model = DeviceSecretsModel(secrets: shared, ledger: ledger, authenticator: FakeDeviceAuthenticator())
        _ = await model.add(name: "GitHub", value: "ghp_tok")
        await model.reload()

        // Stamped grants MUST survive both DeviceSecretsModel.reload() and DeviceGrants.reload().
        XCTAssertEqual(ledger.answer(notebook: notebookPath, capability: "secrets:github"), .always)
        XCTAssertEqual(ledger.answer(notebook: notebookPath, capability: "secrets.set:github"), .always)
        XCTAssertEqual(ledger.answer(notebook: execOnlyMissing, capability: "secrets:github"), .always)
        XCTAssertTrue(model.isNotFound(notebookPath))
        XCTAssertTrue(model.isNotFound(execOnlyMissing))
        XCTAssertEqual(model.items.first?.allowedNotebooks.map(\.notebook), [execOnlyMissing, notebookPath].sorted())

        let grants = DeviceGrants(ledger: ledger, folders: FolderGrants(store: MemoryFolderStore()))
        let entry = try XCTUnwrap(grants.notebooks.first(where: { $0.path == notebookPath }))
        XCTAssertTrue(entry.notFound)
        XCTAssertEqual(entry.grants.count, 2)
        let execEntry = try XCTUnwrap(grants.notebooks.first(where: { $0.path == execOnlyMissing }))
        XCTAssertTrue(execEntry.notFound)
        XCTAssertEqual(execEntry.grants.count, 1)
    }

    func testSettingsDeleteAndDeleteUnusedRevokeAlwaysGrantsAndSheetErrorsStayLocal() async throws {
        let store = InMemoryDeviceSecretStore()
        let suite = "DeviceLedgerTests-delete-revoke-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var current = t0
        let shared = SharedSecrets(store: store, defaults: defaults, gateKey: suite, now: { current })
        let ledger = PermissionLedger(store: MemoryLedgerStore())
        let model = DeviceSecretsModel(
            secrets: shared,
            ledger: ledger,
            authenticator: FakeDeviceAuthenticator(),
            now: { current }
        )

        _ = await model.add(name: "AWS", value: "v1")
        _ = await model.add(name: "Stale", value: "s1")
        ledger.record(.always, notebook: "/n/A.ipynb", capability: "secrets:aws")
        ledger.record(.always, notebook: "/n/A.ipynb", capability: "secrets.set:aws")
        ledger.record(.deny, notebook: "/n/Blocked.ipynb", capability: "secrets")
        ledger.record(.always, notebook: "/n/A.ipynb", capability: "secrets:stale")
        ledger.record(.always, notebook: "/n/A.ipynb", capability: "secrets.set:stale")

        // 1. Delete revokes kept .always grants for AWS while preserving namespace-wide "secrets" deny.
        let deleted = await model.delete(account: "aws")
        XCTAssertTrue(deleted)
        XCTAssertNil(ledger.answer(notebook: "/n/A.ipynb", capability: "secrets:aws"))
        XCTAssertNil(ledger.answer(notebook: "/n/A.ipynb", capability: "secrets.set:aws"))
        XCTAssertEqual(ledger.answer(notebook: "/n/Blocked.ipynb", capability: "secrets"), .deny)

        // Re-adding AWS grants ZERO notebooks access.
        let reAdded = await model.add(name: "AWS", value: "v2")
        XCTAssertTrue(reAdded)
        XCTAssertEqual(model.items.first(where: { $0.account == "aws" })?.allowedNotebooks, [])

        // 2. Delete Unused after >90 days revokes Stale's kept .always grants too.
        current = t0.addingTimeInterval(95 * 86_400)
        await model.reload()
        XCTAssertTrue(model.unusedItems.contains(where: { $0.account == "stale" }))
        let deletedUnused = await model.deleteUnused()
        XCTAssertTrue(deletedUnused)
        XCTAssertNil(ledger.answer(notebook: "/n/A.ipynb", capability: "secrets:stale"))
        XCTAssertNil(ledger.answer(notebook: "/n/A.ipynb", capability: "secrets.set:stale"))
        XCTAssertEqual(ledger.answer(notebook: "/n/Blocked.ipynb", capability: "secrets"), .deny)

        // Re-adding Stale after Delete Unused also grants ZERO notebooks access.
        let reAddedStale = await model.add(name: "Stale", value: "s2")
        XCTAssertTrue(reAddedStale)
        XCTAssertEqual(model.items.first(where: { $0.account == "stale" })?.allowedNotebooks, [])

        // 3. Sheet failures (duplicate add, missing changeValue) return an inline error string
        // without mutating `model.error`, so tapping Cancel leaves no orphaned red banner.
        let dupError = await model.addSecret(name: "stale", value: "s3")
        XCTAssertNotNil(dupError)
        XCTAssertNil(model.error)

        let missingError = await model.changeSecretValue(name: "NoSuchSecret", value: "v3")
        XCTAssertNotNil(missingError)
        XCTAssertNil(model.error)
    }

    func testRevealGenerationGuardsLateReadsAndReloadClearsStaleRevealedValue() async throws {
        let store = InMemoryDeviceSecretStore()
        let suite = "DeviceLedgerTests-reveal-gen-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        var current = t0
        let shared = SharedSecrets(store: store, defaults: defaults, gateKey: suite, now: { current })
        let ledger = PermissionLedger(store: MemoryLedgerStore())
        let auth = FakeDeviceAuthenticator()
        let model = DeviceSecretsModel(
            secrets: shared,
            ledger: ledger,
            authenticator: auth,
            now: { current }
        )
        _ = await model.add(name: "GitHub", value: "v1")

        // 1. Biometric sheet resign-active (clearRevealed during authenticate) MUST NOT cancel reveal.
        auth.onAuthenticate = { @MainActor in
            model.clearRevealed()
        }
        let revealedValue = await model.reveal(account: "github", label: "GitHub")
        XCTAssertEqual(revealedValue, "v1")
        XCTAssertEqual(model.revealed["github"], "v1")
        auth.onAuthenticate = nil

        // 2. Rotating the secret externally (e.g. via device.secrets.set) clears stale plaintext on reload().
        current = t0.addingTimeInterval(60)
        try await shared.replace("v2", name: "GitHub", by: "/n/Rotator.ipynb")
        await model.reload()
        XCTAssertNil(model.revealed["github"], "reload() must clear revealed plaintext when changedAt moves")

        // 3. clearRevealed() while secrets.reveal is suspended on Keychain read drops the late value.
        let firstReadStarted = expectation(description: "first read started")
        var resumeFirstRead: (() -> Void)?
        store.readHook = { _ in
            firstReadStarted.fulfill()
            await withCheckedContinuation { cont in
                resumeFirstRead = { cont.resume() }
            }
        }
        let task1 = Task { await model.reveal(account: "github", label: "GitHub") }
        await fulfillment(of: [firstReadStarted], timeout: 5)
        model.clearRevealed()
        resumeFirstRead?()
        let lateClearResult = await task1.value
        XCTAssertNil(lateClearResult)
        XCTAssertNil(model.revealed["github"])

        // 4. hide(account:) while secrets.reveal is suspended drops the late value.
        let secondReadStarted = expectation(description: "second read started")
        var resumeSecondRead: (() -> Void)?
        store.readHook = { _ in
            secondReadStarted.fulfill()
            await withCheckedContinuation { cont in
                resumeSecondRead = { cont.resume() }
            }
        }
        let task2 = Task { await model.reveal(account: "github", label: "GitHub") }
        await fulfillment(of: [secondReadStarted], timeout: 5)
        model.hide(account: "github")
        resumeSecondRead?()
        let lateHideResult = await task2.value
        XCTAssertNil(lateHideResult)
        XCTAssertNil(model.revealed["github"])

        // 5. Successful reveal after clearing hook still shows the rotated value.
        store.readHook = nil
        let freshReveal = await model.reveal(account: "github", label: "GitHub")
        XCTAssertEqual(freshReveal, "v2")
        XCTAssertEqual(model.revealed["github"], "v2")
    }

    func testSystemBridgeExposesCalendarOnDeviceOnlyAndFormatsCapability() throws {
        let bridge = KernelHost.systemBridge(folders: FolderGrants(store: MemoryFolderStore()))
        let expected = [
            "calendar.authorizationStatus",
            "calendar.requestAuthorization",
            "calendar.calendars",
            "calendar.events",
            "calendar.add",
            "calendar.update",
            "calendar.delete",
        ]
        for method in expected {
            XCTAssertTrue(bridge.capabilities.contains(method), method)
            XCTAssertFalse(DeviceBridge.remoteMethods.contains(method), method)
        }
        var remoteHello: [String: Any]?
        bridge.respondRemote(to: ["owner": 1, "method": "hello", "params": [:]]) { remoteHello = $0 }
        let remoteCaps = try XCTUnwrap((remoteHello?["result"] as? [String: Any])?["capabilities"] as? [String])
        XCTAssertFalse(remoteCaps.contains { $0.hasPrefix("calendar.") })

        var remoteCall: [String: Any]?
        bridge.respondRemote(to: ["id": 1, "owner": 1, "method": "calendar.calendars", "params": [:]]) { remoteCall = $0 }
        XCTAssertEqual((remoteCall?["error"] as? [String: Any])?["code"] as? String, "unavailable")

        XCTAssertEqual(AppLedgerPrompter.title("calendar", notebook: "/n/Plan.ipynb"), "“Plan.ipynb” wants to use your calendars")
        XCTAssertEqual(DeviceGrants.name("calendar"), "Calendars")
    }

    func testShareBridgeExposesCalendar() {
        let bridge = ShareBridge.make(ledgerStore: MemoryLedgerStore())
        for method in [
            "calendar.authorizationStatus",
            "calendar.requestAuthorization",
            "calendar.calendars",
            "calendar.events",
            "calendar.add",
            "calendar.update",
            "calendar.delete",
        ] {
            XCTAssertTrue(bridge.capabilities.contains(method), method)
            XCTAssertFalse(DeviceBridge.remoteMethods.contains(method), method)
        }
    }
}

@MainActor
private final class InMemoryDeviceSecretStore: DeviceSecretStore {
    var itemsMap: [String: (value: String, label: String?)] = [:]
    var readCount = 0
    var readHook: (@MainActor (String) async -> Void)?

    func read(_ account: String) async throws -> String? {
        readCount += 1
        if let readHook {
            await readHook(account)
        }
        return itemsMap[account]?.value
    }

    func write(_ value: String, to account: String, label: String) async throws {
        let existing = itemsMap[account]?.label
        itemsMap[account] = (value, existing ?? label)
    }

    func delete(_ account: String) async throws -> Bool {
        itemsMap.removeValue(forKey: account) != nil
    }

    func accounts() async throws -> [String] {
        Array(itemsMap.keys)
    }

    func items() async throws -> [StoredSecret] {
        itemsMap.map { StoredSecret(account: $0.key, label: $0.value.label) }
    }
}

@MainActor
private final class FakeDeviceAuthenticator: DeviceAuthenticator {
    enum Mode { case allow, refuse, cancel }
    var mode = Mode.allow
    var reasons: [String] = []
    var onAuthenticate: (@MainActor () -> Void)?

    func authenticate(reason: String) async throws -> Bool {
        reasons.append(reason)
        onAuthenticate?()
        switch mode {
        case .allow: return true
        case .refuse: return false
        case .cancel: throw LAError(.userCancel)
        }
    }
}
