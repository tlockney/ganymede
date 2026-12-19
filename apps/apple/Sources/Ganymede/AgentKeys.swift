import Foundation

/// The page's `agentKeys` messages: the optional agent's API keys, one per
/// provider, kept in the Keychain instead of the page's web storage
/// (ganymede-ui#166). The page's `KeychainCredentialStore` sends them.
struct AgentKeys {
    /// The providers the Settings sheet offers (`PROVIDERS` in
    /// packages/agent/src/settings.ts). Nothing else gets an item.
    static let providers: Set<String> = [
        "anthropic",
        "openai",
        "google",
        "openai-compatible",
        "local",
    ]

    let secrets: SecretStore

    enum Failure: LocalizedError, Equatable {
        case notThePage
        case badMessage

        var errorDescription: String? {
            switch self {
            case .notThePage: return "only the app's own page may use the agent's keys"
            case .badMessage: return "not an agentKeys message"
            }
        }
    }

    /// The Keychain item holding a provider's key.
    static func account(_ provider: String) -> String { "agent-key.\(provider)" }

    /// Whether a message comes from the page the app loaded: its main
    /// frame (not an output frame) on the page's own origin. WebKit gives a
    /// default port as 0.
    static func trusted(isMainFrame: Bool, scheme: String, host: String, port: Int, page: URL?) -> Bool {
        guard isMainFrame, let page, let pageScheme = page.scheme?.lowercased(),
              let pageHost = page.host?.lowercased()
        else { return false }
        let defaultPort = pageScheme == "https" ? 443 : 80
        return scheme.lowercased() == pageScheme
            && host.lowercased() == pageHost
            && (port == 0 ? defaultPort : port) == (page.port ?? defaultPort)
    }

    /// Answers one message. `{op: "get", provider}` returns the key, or nil
    /// when there is none; `{op: "set", provider, key}` stores it (an empty
    /// key deletes it) and returns nil. Throws on anything else, or when the
    /// Keychain refuses.
    func handle(_ body: Any) throws -> String? {
        guard let fields = body as? [String: Any],
              let op = fields["op"] as? String,
              let provider = fields["provider"] as? String,
              Self.providers.contains(provider)
        else { throw Failure.badMessage }
        switch op {
        case "get":
            return secrets.get(Self.account(provider))
        case "set":
            guard let key = fields["key"] as? String else { throw Failure.badMessage }
            try secrets.set(Self.account(provider), key)
            return nil
        default:
            throw Failure.badMessage
        }
    }
}

/// One selection in `AgentSettingsView`'s Model picker: either a known model
/// returned by the provider, or `custom` to enter an arbitrary model ID.
enum AgentModelChoice: Hashable {
    case known(String)
    case custom

    /// The picker's active selection for the current `model` and provider
    /// catalog `models`. When `customSelected` is true, keeps `.custom` even
    /// while `model` still matches a known ID (so editing doesn't collapse
    /// the field out from under the cursor).
    static func selection(model: String, known models: [String], customSelected: Bool) -> Self {
        if customSelected || !models.contains(model) {
            return .custom
        }
        return .known(model)
    }

    /// Whether custom-edit mode should be latched on when a provider's model
    /// catalog finishes loading. Preserves an already-latched `true` and
    /// latches `true` whenever a non-empty catalog does not contain `model`,
    /// so editing a saved custom ID across a known prefix never collapses the
    /// `Model ID` field mid-typing.
    static func customSelectedAfterLoading(
        model: String,
        known models: [String],
        wasCustomSelected: Bool
    ) -> Bool {
        wasCustomSelected || (!models.isEmpty && !models.contains(model))
    }

    /// Whether a write from the Model ID field changes the model. A focused
    /// text field writes its text back as it loses the focus. When the person
    /// picks a listed model while the field has the focus, that late write
    /// arrives after the pick and would turn Custom… back on. So the view
    /// holds the field's writes from the moment the app takes Custom… away
    /// until the person is back in the field, and a write that repeats the
    /// current model changes nothing (#1490).
    static func acceptsFieldWrite(_ text: String, model: String, held: Bool) -> Bool {
        !held && text != model
    }
}

/// How the built-in agent approves notebook edits, code/cell runs, file writes,
/// and shell commands (`ApprovalMode` in `packages/agent/src/types.ts`, #1121).
enum AgentApprovalMode: String, Codable, CaseIterable, Equatable, Hashable, Identifiable, Sendable {
    case ask
    case notebook
    case full

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .ask: return "Ask every time"
        case .notebook: return "Auto-run notebook"
        case .full: return "Full auto (guarded)"
        }
    }

    var shortName: String {
        switch self {
        case .ask: return "Ask"
        case .notebook: return "Auto: Notebook"
        case .full: return "Full auto"
        }
    }

    var summary: String {
        switch self {
        case .ask:
            return "Prompt before every notebook edit, kernel or cell run, workspace file write, and shell command."
        case .notebook:
            return "Auto-apply notebook edits and run cells/kernel code up to the safety-valve limit; still ask for workspace file writes and shell commands."
        case .full:
            return "Also allow workspace file writes and non-destructive shell commands; pauses on best-effort destructive shell checks, untrusted notebooks, repeated failures, or the auto-run limit."
        }
    }
}

/// The agent's settings as the app's Settings screen edits them (#210):
/// the page's `AgentPanel` (src/lib/native-agent.ts). The page keeps them;
/// the API key is the Keychain's (`AgentKeys`).
struct AgentPanel: Equatable {
    static let defaultMaxAutoRuns = 8
    static let maxAutoRunsRange = 1...50

    struct Provider: Equatable, Identifiable {
        let id: String
        let name: String
        let defaultModel: String
        let needsKey: Bool
        let needsBaseUrl: Bool
        let defaultBaseUrl: String
    }

    var enabled: Bool
    var provider: String
    var model: String
    /// The server's base URL; used by providers where `needsBaseUrl` is true.
    var baseUrl: String
    /// Default approval mode for new agent sessions (#1121).
    var approvalMode: String
    /// Safety-valve auto-run limit per user request (#1121).
    var maxAutoRuns: Int
    let providers: [Provider]

    /// From the page's `agent-settings` answer; nil when it isn't one.
    init?(body: Any?) {
        guard let fields = body as? [String: Any],
              let enabled = fields["enabled"] as? Bool,
              let provider = fields["provider"] as? String,
              let model = fields["model"] as? String,
              let baseUrl = fields["baseUrl"] as? String,
              let list = fields["providers"] as? [[String: Any]]
        else { return nil }
        let providers = list.compactMap { p -> Provider? in
            guard let id = p["id"] as? String, let name = p["name"] as? String,
                  let defaultModel = p["defaultModel"] as? String, let needsKey = p["needsKey"] as? Bool
            else { return nil }
            let needsBaseUrl = (p["needsBaseUrl"] as? Bool) ?? (id == "local" || id == "openai-compatible")
            let defaultBaseUrl = (p["defaultBaseUrl"] as? String) ?? (id == "local" ? "http://localhost:11434/v1" : "")
            return Provider(
                id: id,
                name: name,
                defaultModel: defaultModel,
                needsKey: needsKey,
                needsBaseUrl: needsBaseUrl,
                defaultBaseUrl: defaultBaseUrl
            )
        }
        guard !providers.isEmpty else { return nil }
        let rawMode = fields["approvalMode"] as? String
        let approvalMode = rawMode.flatMap(AgentApprovalMode.init(rawValue:))?.rawValue
            ?? AgentApprovalMode.ask.rawValue
        let parsedMax: Int?
        if fields["maxAutoRuns"] is Bool {
            parsedMax = nil
        } else if let n = fields["maxAutoRuns"] as? Int {
            parsedMax = n
        } else if let d = fields["maxAutoRuns"] as? Double, d.isFinite {
            parsedMax = Int(d.rounded())
        } else if let num = fields["maxAutoRuns"] as? NSNumber {
            parsedMax = num.intValue
        } else {
            parsedMax = nil
        }
        let maxAutoRuns = parsedMax.map {
            min(Self.maxAutoRunsRange.upperBound, max(Self.maxAutoRunsRange.lowerBound, $0))
        } ?? Self.defaultMaxAutoRuns
        self.enabled = enabled
        self.provider = provider
        self.model = model
        self.baseUrl = baseUrl
        self.approvalMode = approvalMode
        self.maxAutoRuns = maxAutoRuns
        self.providers = providers
    }

    var current: Provider? { providers.first { $0.id == provider } }

    /// Whether `id` is a different, known provider in `providers`.
    func canPick(_ id: String) -> Bool {
        id != provider && providers.contains(where: { $0.id == id })
    }

    /// Picks a provider, with its default model (and default server URL when
    /// it takes one), as the page's sheet does.
    mutating func pick(_ id: String) {
        guard canPick(id), let next = providers.first(where: { $0.id == id }) else { return }
        provider = id
        model = next.defaultModel
        if next.needsBaseUrl {
            baseUrl = next.defaultBaseUrl
        }
    }

    /// The settings for `save-agent-settings`, and with `key` for
    /// `test-agent`.
    func json(key: String? = nil) -> String {
        var fields: [String: Any] = [
            "enabled": enabled,
            "provider": provider,
            "model": model,
            "baseUrl": baseUrl,
            "approvalMode": approvalMode,
            "maxAutoRuns": maxAutoRuns,
        ]
        if let key { fields["key"] = key }
        let data = (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }
}
