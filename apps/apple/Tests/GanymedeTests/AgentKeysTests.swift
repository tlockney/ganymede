import XCTest

/// The agent's API keys in the app's secret store, for the page only (#166).
final class AgentKeysTests: XCTestCase {
    private final class Secrets: SecretStore {
        var items: [String: String] = [:]
        var failing = false
        func get(_ key: String) -> String? { items[key] }
        func set(_ key: String, _ value: String) throws {
            if failing && !value.isEmpty { throw CocoaError(.fileWriteUnknown) }
            items[key] = value.isEmpty ? nil : value
        }
    }

    private let page = URL(string: "http://127.0.0.1:49152/ui/?open=a.ipynb")!

    func testSetsGetsAndDeletesAKey() throws {
        let secrets = Secrets()
        let keys = AgentKeys(secrets: secrets)
        XCTAssertNil(try keys.handle(["op": "get", "provider": "anthropic"]))
        XCTAssertNil(try keys.handle(["op": "set", "provider": "anthropic", "key": "sk-ant"]))
        XCTAssertEqual(secrets.items, ["agent-key.anthropic": "sk-ant"])
        XCTAssertEqual(try keys.handle(["op": "get", "provider": "anthropic"]), "sk-ant")
        _ = try keys.handle(["op": "set", "provider": "anthropic", "key": ""])
        XCTAssertEqual(secrets.items, [:])
    }

    func testRefusesOtherProvidersAndMalformedMessages() {
        let secrets = Secrets()
        secrets.items["ssh.default"] = "private key"
        let keys = AgentKeys(secrets: secrets)
        for body: Any in [
            ["op": "get", "provider": "../ssh.default"],
            ["op": "get", "provider": "ssh.default"],
            ["op": "set", "provider": "openai"],
            ["op": "list", "provider": "openai"],
            "get",
        ] {
            XCTAssertThrowsError(try keys.handle(body)) { error in
                XCTAssertEqual(error as? AgentKeys.Failure, .badMessage)
            }
        }
    }

    func testPassesOnAKeychainFailure() {
        let secrets = Secrets()
        secrets.failing = true
        XCTAssertThrowsError(
            try AgentKeys(secrets: secrets).handle(["op": "set", "provider": "openai", "key": "sk"])
        )
    }

    func testTrustsOnlyThePagesMainFrame() {
        XCTAssertTrue(AgentKeys.trusted(isMainFrame: true, scheme: "http", host: "127.0.0.1", port: 49152, page: page))
        XCTAssertFalse(AgentKeys.trusted(isMainFrame: false, scheme: "http", host: "127.0.0.1", port: 49152, page: page))
        XCTAssertFalse(AgentKeys.trusted(isMainFrame: true, scheme: "http", host: "127.0.0.1", port: 8888, page: page))
        XCTAssertFalse(AgentKeys.trusted(isMainFrame: true, scheme: "https", host: "example.org", port: 0, page: page))
        XCTAssertFalse(AgentKeys.trusted(isMainFrame: true, scheme: "http", host: "127.0.0.1", port: 49152, page: nil))
        // A sandboxed page (`/files`, or a machine's through its mount,
        // #849) has an opaque origin: no scheme or host.
        XCTAssertFalse(AgentKeys.trusted(isMainFrame: true, scheme: "", host: "", port: 0, page: page))
        let https = URL(string: "https://example.org/ui/")!
        XCTAssertTrue(AgentKeys.trusted(isMainFrame: true, scheme: "https", host: "example.org", port: 0, page: https))
    }

    // MARK: - The Settings screen's agent (#210)

    private let answer: [String: Any] = [
        "enabled": true, "provider": "anthropic", "model": "claude-sonnet-5-5",
        "baseUrl": "http://localhost:11434/v1",
        "providers": [
            [
                "id": "anthropic", "name": "Anthropic", "defaultModel": "claude-sonnet-5-5",
                "needsKey": true, "needsBaseUrl": false, "defaultBaseUrl": "",
            ],
            [
                "id": "openai-compatible", "name": "OpenAI-compatible server", "defaultModel": "",
                "needsKey": true, "needsBaseUrl": true, "defaultBaseUrl": "",
            ],
            [
                "id": "local", "name": "Local server", "defaultModel": "llama3.1",
                "needsKey": false, "needsBaseUrl": true, "defaultBaseUrl": "http://localhost:11434/v1",
            ],
        ],
    ]

    func testAllowsOpenAICompatibleProviderKey() throws {
        let secrets = Secrets()
        let keys = AgentKeys(secrets: secrets)
        XCTAssertNil(try keys.handle(["op": "set", "provider": "openai-compatible", "key": "sk-or"]))
        XCTAssertEqual(secrets.items, ["agent-key.openai-compatible": "sk-or"])
        XCTAssertEqual(try keys.handle(["op": "get", "provider": "openai-compatible"]), "sk-or")
    }

    func testReadsThePagesAgentSettings() throws {
        let panel = try XCTUnwrap(AgentPanel(body: answer))
        XCTAssertTrue(panel.enabled)
        XCTAssertEqual(panel.providers.map(\.id), ["anthropic", "openai-compatible", "local"])
        XCTAssertEqual(panel.current?.needsKey, true)
        XCTAssertEqual(panel.current?.needsBaseUrl, false)
        XCTAssertNil(AgentPanel(body: nil))
        XCTAssertNil(AgentPanel(body: ["enabled": true]))
        var noProviders = answer
        noProviders["providers"] = [[String: Any]]()
        XCTAssertNil(AgentPanel(body: noProviders))
    }

    func testFallsBackWhenProviderBaseUrlFieldsAreOmitted() throws {
        let legacy: [String: Any] = [
            "enabled": true, "provider": "anthropic", "model": "claude-sonnet-5-5",
            "baseUrl": "http://localhost:11434/v1",
            "providers": [
                ["id": "anthropic", "name": "Anthropic", "defaultModel": "claude-sonnet-5-5", "needsKey": true],
                ["id": "openai-compatible", "name": "OpenAI-compatible server", "defaultModel": "", "needsKey": true],
                ["id": "local", "name": "Local server", "defaultModel": "llama3.1", "needsKey": false],
            ],
        ]
        let panel = try XCTUnwrap(AgentPanel(body: legacy))
        XCTAssertEqual(panel.providers[0].needsBaseUrl, false)
        XCTAssertEqual(panel.providers[0].defaultBaseUrl, "")
        XCTAssertEqual(panel.providers[1].needsBaseUrl, true)
        XCTAssertEqual(panel.providers[1].defaultBaseUrl, "")
        XCTAssertEqual(panel.providers[2].needsBaseUrl, true)
        XCTAssertEqual(panel.providers[2].defaultBaseUrl, "http://localhost:11434/v1")
    }

    func testPicksAProviderWithItsDefaultModelAndBaseUrl() throws {
        var panel = try XCTUnwrap(AgentPanel(body: answer))
        panel.model = "claude-opus-5-5"
        panel.pick("openai-compatible")
        XCTAssertEqual(panel.provider, "openai-compatible")
        XCTAssertEqual(panel.model, "")
        XCTAssertEqual(panel.baseUrl, "")
        XCTAssertEqual(panel.current?.needsKey, true)
        XCTAssertEqual(panel.current?.needsBaseUrl, true)

        panel.baseUrl = "https://openrouter.ai/api/v1"
        panel.pick("local")
        XCTAssertEqual(panel.provider, "local")
        XCTAssertEqual(panel.model, "llama3.1")
        XCTAssertEqual(panel.baseUrl, "http://localhost:11434/v1")
        XCTAssertEqual(panel.current?.needsKey, false)
        XCTAssertEqual(panel.current?.needsBaseUrl, true)

        // An unknown provider, or the same one, changes nothing.
        XCTAssertFalse(panel.canPick("elsewhere"))
        XCTAssertFalse(panel.canPick("local"))
        XCTAssertTrue(panel.canPick("anthropic"))
        panel.model = "mistral"
        panel.pick("elsewhere")
        panel.pick("local")
        XCTAssertEqual(panel.provider, "local")
        XCTAssertEqual(panel.model, "mistral")
    }

    func testModelPickerSelectionChoosesKnownOrCustom() {
        let known = ["claude-sonnet-5-5", "claude-opus-5-5"]
        XCTAssertEqual(
            AgentModelChoice.selection(model: "claude-sonnet-5-5", known: known, customSelected: false),
            .known("claude-sonnet-5-5")
        )
        // A saved model outside the provider's catalog opens Custom automatically.
        XCTAssertEqual(
            AgentModelChoice.selection(model: "claude-preview-6", known: known, customSelected: false),
            .custom
        )
        // Picking Custom explicitly stays in Custom while editing even if the text matches a known ID.
        XCTAssertEqual(
            AgentModelChoice.selection(model: "claude-sonnet-5-5", known: known, customSelected: true),
            .custom
        )

        // Loading a non-empty catalog latches customSelected for a saved custom
        // ID so backspacing across a known prefix doesn't collapse the field.
        let latched = AgentModelChoice.customSelectedAfterLoading(
            model: "claude-sonnet-5-5-20260501",
            known: known,
            wasCustomSelected: false
        )
        XCTAssertTrue(latched)
        XCTAssertEqual(
            AgentModelChoice.selection(model: "claude-sonnet-5-5", known: known, customSelected: latched),
            .custom
        )

        // Known saved model does not latch customSelected, nor does an empty catalog.
        XCTAssertFalse(
            AgentModelChoice.customSelectedAfterLoading(
                model: "claude-sonnet-5-5",
                known: known,
                wasCustomSelected: false
            )
        )
        XCTAssertFalse(
            AgentModelChoice.customSelectedAfterLoading(
                model: "llama3.1",
                known: [],
                wasCustomSelected: false
            )
        )
        // Already-latched customSelected stays true across catalog reloads (e.g. iOS pop-back).
        XCTAssertTrue(
            AgentModelChoice.customSelectedAfterLoading(
                model: "claude-sonnet-5-5",
                known: known,
                wasCustomSelected: true
            )
        )
    }

    func testWritesTheSettingsForThePage() throws {
        let panel = try XCTUnwrap(AgentPanel(body: answer))
        XCTAssertEqual(panel.approvalMode, "ask")
        XCTAssertEqual(panel.maxAutoRuns, AgentPanel.defaultMaxAutoRuns)
        let saved = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(panel.json().utf8)) as? [String: Any])
        XCTAssertEqual(
            Set(saved.keys),
            ["enabled", "provider", "model", "baseUrl", "approvalMode", "maxAutoRuns"]
        )
        XCTAssertEqual(saved["model"] as? String, "claude-sonnet-5-5")
        XCTAssertEqual(saved["approvalMode"] as? String, "ask")
        XCTAssertEqual(saved["maxAutoRuns"] as? Int, 8)
        let test = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(panel.json(key: "sk-1").utf8)) as? [String: Any])
        XCTAssertEqual(test["key"] as? String, "sk-1")
    }

    func testParsesAndClampsApprovalSettings() throws {
        var body = answer
        body["approvalMode"] = "notebook"
        body["maxAutoRuns"] = 15
        let valid = try XCTUnwrap(AgentPanel(body: body))
        XCTAssertEqual(valid.approvalMode, "notebook")
        XCTAssertEqual(valid.maxAutoRuns, 15)

        body["approvalMode"] = "unknown"
        body["maxAutoRuns"] = 999
        let clampedHigh = try XCTUnwrap(AgentPanel(body: body))
        XCTAssertEqual(clampedHigh.approvalMode, "ask")
        XCTAssertEqual(clampedHigh.maxAutoRuns, 50)

        body["approvalMode"] = "full"
        body["maxAutoRuns"] = true
        let boolIgnored = try XCTUnwrap(AgentPanel(body: body))
        XCTAssertEqual(boolIgnored.approvalMode, "full")
        XCTAssertEqual(boolIgnored.maxAutoRuns, AgentPanel.defaultMaxAutoRuns)
    }
}
