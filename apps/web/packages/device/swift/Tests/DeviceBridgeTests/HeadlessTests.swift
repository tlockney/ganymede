@testable import DeviceBridge
import XCTest

/// A system permission whose status the test sets.
@MainActor
private final class System: Permission {
    var status = PermissionStatus.authorized
    func request(_ done: @escaping @MainActor (PermissionStatus) -> Void) { done(status) }
}

/// A headless engine context (docs/phase-4.md, part 2): only what works
/// without a person.
@MainActor
final class HeadlessTests: XCTestCase {
    private var bridge: DeviceBridge!
    private var system: System!
    private var engine: EngineDevice!

    override func setUp() async throws {
        system = System()
        bridge = DeviceBridge(clipboard: nil, ledger: PermissionLedger(store: MemoryLedgerStore()), appVersion: "")
        bridge.addPermission("location", system)
        bridge.addMethod("location.current", permission: "location") { _, reply in
            reply(.success("here"))
            return nil
        }
        bridge.addFolders(FolderGrants(store: MemoryFolderStore()))
        engine = bridge.engineDevice(headless: true)
        bridge.setNotebook("/n/Walk.ipynb", for: engine.owner)
    }

    private func send(_ message: [String: Any]) -> [String: Any]? {
        var reply: [String: Any]?
        let text = String(data: try! JSONSerialization.data(withJSONObject: message), encoding: .utf8)!
        engine.respond(to: text) { reply = try! JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
        return reply
    }

    private func capabilities() -> [String] {
        (send(["id": 1, "method": "hello", "params": [:]])?["result"] as? [String: Any])?["capabilities"] as? [String] ?? []
    }

    private func code(_ reply: [String: Any]?) -> String? {
        (reply?["error"] as? [String: Any])?["code"] as? String
    }

    func testHelloLeavesOutWhatNeedsAPerson() {
        let list = capabilities()
        XCTAssertTrue(list.contains("location.authorizationStatus"))
        for method in ["ui.alert", "share", "files.pick", "folders.pick", "location.requestAuthorization", "location.current"] {
            XCTAssertFalse(list.contains(method), method)
        }
        XCTAssertTrue(bridge.engineDevice().allows("ui.alert"), "a context with a window may")
    }

    func testAPermissionedMethodNeedsAKeptAlwaysAndTheSystemsGrant() {
        XCTAssertEqual(code(send(["id": 2, "method": "location.current", "params": [:]])), "unavailable")
        bridge.ledger.record(.always, notebook: "/n/Walk.ipynb", capability: "location")
        XCTAssertTrue(capabilities().contains("location.current"))
        XCTAssertEqual(send(["id": 3, "method": "location.current", "params": [:]])?["result"] as? String, "here")
        system.status = .denied
        XCTAssertFalse(capabilities().contains("location.current"))
        XCTAssertEqual(code(send(["id": 4, "method": "location.current", "params": [:]])), "unavailable")
        system.status = .authorized
        bridge.ledger.record(.deny, notebook: "/n/Walk.ipynb", capability: "location")
        XCTAssertEqual(code(send(["id": 5, "method": "location.current", "params": [:]])), "unavailable")
    }

    func testTheStatusReadsDeniedWithoutAKeptAlways() {
        let status = { self.send(["id": 9, "method": "location.authorizationStatus", "params": [:]])?["result"] as? String }
        XCTAssertEqual(status(), "denied", "the system has granted it, but a call would fail")
        bridge.ledger.record(.always, notebook: "/n/Walk.ipynb", capability: "location")
        XCTAssertEqual(status(), "authorized")
        system.status = .notDetermined
        XCTAssertEqual(status(), "denied", "kept, but nothing can ask the system")
        XCTAssertEqual(code(send(["id": 10, "method": "nothing.authorizationStatus", "params": [:]])), "unavailable")
    }

    func testOpenURLInTheAppGoesToTheSystemsHandler() {
        let opener = Opener()
        let bridge = DeviceBridge(clipboard: nil, urlOpener: opener, appVersion: "")
        let engine = bridge.engineDevice(headless: true)
        let text = String(data: try! JSONSerialization.data(withJSONObject: ["id": 1, "method": "openURL", "params": ["url": "https://example.com", "inApp": true]]), encoding: .utf8)!
        var reply: String?
        engine.respond(to: text) { reply = $0 }
        XCTAssertFalse(reply?.contains("error") ?? true)
        XCTAssertEqual(opener.opened.map(\.inApp), [false])
    }

    func testADialogFailsUnavailable() {
        XCTAssertEqual(code(send(["id": 6, "method": "ui.alert", "params": ["message": "hi"]])), "unavailable")
        XCTAssertEqual(code(send(["id": 7, "method": "folders.pick", "params": [:]])), "unavailable")
        XCTAssertEqual(code(send(["id": 8, "method": "location.requestAuthorization", "params": [:]])), "unavailable")
    }

    func testHeadlessSecretsNeedPerNameGrantAndDeleteAlwaysDenies() async throws {
        let store = MemorySecretStore()
        let suite = "headless-secrets-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let shared = SharedSecrets(store: store, defaults: defaults, gateKey: suite)
        try await shared.add("ghp_123", name: "GitHub")
        bridge.addSecrets(shared)

        func sendAsync(_ message: [String: Any]) async -> [String: Any]? {
            let text = String(data: try! JSONSerialization.data(withJSONObject: message), encoding: .utf8)!
            return await withCheckedContinuation { done in
                engine.respond(to: text) { raw in
                    done.resume(returning: try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
                }
            }
        }

        // No kept per-name secret grant (even bare `"secrets"` Always): secrets methods stay out of hello.
        XCTAssertFalse(capabilities().contains("secrets.get"))
        let statusBefore = send(["id": 20, "method": "secrets.authorizationStatus", "params": [:]])?["result"] as? String
        XCTAssertEqual(statusBefore, "denied")
        bridge.ledger.record(.always, notebook: "/n/Walk.ipynb", capability: "secrets")
        XCTAssertFalse(capabilities().contains("secrets.get"), "bare secrets Always grants nothing headless")
        bridge.ledger.revoke(notebook: "/n/Walk.ipynb", capability: "secrets")

        // Grant read access to GitHub -> hello lists secrets methods, get/list work, other names & set/delete deny.
        bridge.ledger.record(.always, notebook: "/n/Walk.ipynb", capability: "secrets:github")
        let caps = capabilities()
        XCTAssertTrue(caps.contains("secrets.get"))
        XCTAssertTrue(caps.contains("secrets.set"))
        XCTAssertTrue(caps.contains("secrets.delete"))
        XCTAssertTrue(caps.contains("secrets.list"))
        let statusWithGrant = send(["id": 21, "method": "secrets.authorizationStatus", "params": [:]])?["result"] as? String
        XCTAssertEqual(statusWithGrant, "authorized")

        let got = await sendAsync(["id": 22, "method": "secrets.get", "params": ["name": "github"]])
        XCTAssertEqual(got?["result"] as? String, "ghp_123")
        let other = await sendAsync(["id": 23, "method": "secrets.get", "params": ["name": "openai"]])
        XCTAssertEqual(code(other), "denied")
        let listed = await sendAsync(["id": 24, "method": "secrets.list", "params": [:]])
        XCTAssertEqual(listed?["result"] as? [String], ["GitHub"])
        let setWithoutGrant = await sendAsync(["id": 25, "method": "secrets.set", "params": ["name": "github", "value": "v2"]])
        XCTAssertEqual(code(setWithoutGrant), "denied")
        let deleted = await sendAsync(["id": 26, "method": "secrets.delete", "params": ["name": "github"]])
        XCTAssertEqual(code(deleted), "denied", "delete is never kept, so headless always fails denied")

        // Missing secret with kept Always returns null headless (no Enter-it-now without a window).
        bridge.ledger.record(.always, notebook: "/n/Walk.ipynb", capability: "secrets:missing")
        let missing = await sendAsync(["id": 27, "method": "secrets.get", "params": ["name": "missing"]])
        XCTAssertTrue(missing?["result"] is NSNull)

        // Kept change grant lets unattended token refresh succeed.
        bridge.ledger.record(.always, notebook: "/n/Walk.ipynb", capability: "secrets.set:github")
        let refreshed = await sendAsync(["id": 28, "method": "secrets.set", "params": ["name": "github", "value": "ghp_456"]])
        XCTAssertTrue(refreshed?["result"] is NSNull)
        let gotNew = await sendAsync(["id": 29, "method": "secrets.get", "params": ["name": "github"]])
        XCTAssertEqual(gotNew?["result"] as? String, "ghp_456")

        // Namespace-wide deny removes secrets from headless hello again.
        bridge.ledger.record(.deny, notebook: "/n/Walk.ipynb", capability: "secrets")
        XCTAssertFalse(capabilities().contains("secrets.get"))
    }

    func testHeadlessSecretsSetNeverLeaksExistenceAndSetOnlyGrantEnablesHeadless() async throws {
        let store = MemorySecretStore()
        let suite = "headless-secrets-oracle-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let shared = SharedSecrets(store: store, defaults: defaults, gateKey: suite)
        try await shared.add("ghp_123", name: "GitHub")
        try await shared.add("w_key", name: "Weather")
        bridge.addSecrets(shared)

        func sendAsync(_ message: [String: Any]) async -> [String: Any]? {
            let text = String(data: try! JSONSerialization.data(withJSONObject: message), encoding: .utf8)!
            return await withCheckedContinuation { done in
                engine.respond(to: text) { raw in
                    done.resume(returning: try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [String: Any])
                }
            }
        }

        // High #2: With kept read access to one secret ("weather"), headless `secrets.set`
        // is advertised, and calling `secrets.set` on ungranted names MUST fail `denied`
        // identically for BOTH existing ("GitHub") and non-existing ("NoSuchSecret") names
        // without ever reading the secret store.
        bridge.ledger.record(.always, notebook: "/n/Walk.ipynb", capability: "secrets:weather")
        store.readCount = 0
        let existingProbe = await sendAsync(["id": 40, "method": "secrets.set", "params": ["name": "GitHub", "value": "x"]])
        let missingProbe = await sendAsync(["id": 41, "method": "secrets.set", "params": ["name": "NoSuchSecret", "value": "x"]])
        XCTAssertEqual(code(existingProbe), "denied")
        XCTAssertEqual(code(missingProbe), "denied")
        XCTAssertEqual(store.readCount, 0, "headless set without kept grant must never probe the store")

        // Medium #4: With ONLY a `secrets.set:<name>` grant (no read grants), headless hello
        // still enables secrets so unattended token rotation works.
        bridge.ledger.revoke(notebook: "/n/Walk.ipynb", capability: "secrets:weather")
        XCTAssertFalse(capabilities().contains("secrets.set"))
        bridge.ledger.record(.always, notebook: "/n/Walk.ipynb", capability: "secrets.set:github")
        let setOnlyCaps = capabilities()
        XCTAssertTrue(setOnlyCaps.contains("secrets.set"))
        XCTAssertTrue(setOnlyCaps.contains("secrets.get"))
        XCTAssertTrue(setOnlyCaps.contains("secrets.list"))
        let status = send(["id": 42, "method": "secrets.authorizationStatus", "params": [:]])?["result"] as? String
        XCTAssertEqual(status, "authorized")

        let rotated = await sendAsync(["id": 43, "method": "secrets.set", "params": ["name": "github", "value": "ghp_rot"]])
        XCTAssertTrue(rotated?["result"] is NSNull)
        XCTAssertEqual(store.itemsMap["github"]?.value, "ghp_rot")
        let readWithoutGrant = await sendAsync(["id": 44, "method": "secrets.get", "params": ["name": "github"]])
        XCTAssertEqual(code(readWithoutGrant), "denied")
        let listed = await sendAsync(["id": 45, "method": "secrets.list", "params": [:]])
        XCTAssertEqual(listed?["result"] as? [String], [])
    }
}

@MainActor
private final class Opener: URLOpener {
    var opened: [(url: URL, inApp: Bool)] = []
    func open(_ url: URL, inApp: Bool) { opened.append((url, inApp)) }
}
