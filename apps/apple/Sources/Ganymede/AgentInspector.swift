import Foundation
import Observation
import SwiftUI

/// User decision for a pending code or shell execution approval (`agent-approve`, #123).
enum AgentApprovalDecision: String, Codable, Equatable, Sendable {
    case allowOnce = "allow_once"
    case allowSession = "allow_session"
    case deny = "deny"
}

/// User decision for a pending notebook cell edit proposal (`agent-edit`, #249).
enum AgentEditDecision: String, Codable, Equatable, Sendable {
    case accept
    case reject
}

/// Lossless JSON value for tool arguments passed over the `agent` message handler.
enum AgentJSONValue: Codable, Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)
    case array([AgentJSONValue])
    case object([String: AgentJSONValue])
    case null

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([AgentJSONValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: AgentJSONValue].self) {
            self = .object(object)
        } else {
            self = .null
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .string(let s): try container.encode(s)
        case .number(let n): try container.encode(n)
        case .bool(let b): try container.encode(b)
        case .array(let a): try container.encode(a)
        case .object(let o): try container.encode(o)
        case .null: try container.encodeNil()
        }
    }

    var stringValue: String? {
        if case .string(let value) = self { return value }
        return nil
    }
}

/// Tool risk class for per-session approval grants (#1121).
enum AgentApprovalScope: String, Codable, Equatable, Sendable {
    case kernel
    case fileWrite = "file_write"
    case shell

    var shortLabel: String {
        switch self {
        case .kernel: return "kernel"
        case .fileWrite: return "files"
        case .shell: return "shell"
        }
    }
}

/// Safety-valve notice attached to a pending approval card (#1121).
struct AgentSafetyValveNotice: Codable, Equatable, Sendable {
    let reason: String
    let message: String
    let canContinueAuto: Bool
}

/// Pending approval request for `kernel_execute`, `notebook_run_cells`, `notebook_run_all`, `notebook_publish`, `shell_run`, or `file_write`.
struct AgentPendingApproval: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let toolName: String
    let summary: String
    let arguments: [String: AgentJSONValue]
    let scope: AgentApprovalScope?
    let safetyValve: AgentSafetyValveNotice?

    init(
        id: String,
        toolName: String,
        summary: String,
        arguments: [String: AgentJSONValue],
        scope: AgentApprovalScope? = nil,
        safetyValve: AgentSafetyValveNotice? = nil
    ) {
        self.id = id
        self.toolName = toolName
        self.summary = summary
        self.arguments = arguments
        self.scope = scope
        self.safetyValve = safetyValve
    }

    var title: String {
        switch toolName {
        case "notebook_run_cells": return "Run notebook cells?"
        case "notebook_run_all": return "Restart and run all cells?"
        case "notebook_publish": return "Publish notebook as a page?"
        case "shell_run": return "Run shell command?"
        case "file_write": return "Write workspace file?"
        default: return "Run code in kernel?"
        }
    }

    /// Label for the secondary session/continue button, or `nil` when a hard safety valve
    /// forbids session-wide bypass (untrusted notebook or destructive shell command).
    var sessionButtonTitle: String? {
        if let valve = safetyValve {
            return valve.canContinueAuto ? "Continue auto-run" : nil
        }
        switch scope {
        case .kernel: return "Allow kernel runs"
        case .fileWrite: return "Allow file writes"
        case .shell: return "Allow shell (safe)"
        case nil: return "Allow for session"
        }
    }
}

/// Pending proposed cell edit awaiting Accept / Reject (#249).
struct AgentPendingEdit: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let op: String
    let index: Int
    let cellId: String?
    let cellType: String
    let originalSource: String?
    let proposedSource: String?
    /// The edit folds (`true`) or unfolds (`false`) the code cell (#1150).
    var collapse: Bool? = nil

    var title: String {
        let kind = cellType == "markdown" ? "Markdown" : "code"
        switch op {
        case "insert": return "Insert \(kind) cell at \(index)"
        case "delete": return "Delete \(kind) cell \(index)"
        default:
            guard let collapse else { return "Edit \(kind) cell \(index)" }
            // `collapse` alone keeps the source: the edit only folds or unfolds.
            if proposedSource == originalSource {
                return "\(collapse ? "Fold" : "Unfold") \(kind) cell \(index)"
            }
            return "Edit and \(collapse ? "fold" : "unfold") \(kind) cell \(index)"
        }
    }

    var previewSource: String? {
        op == "delete" ? originalSource : (proposedSource ?? originalSource)
    }

    /// Target cell index for `go-to-cell`, clamping append proposals (`index == cellCount`)
    /// to the last existing cell when the notebook is non-empty, returning `nil` when empty,
    /// and falling back to `max(0, index)` if the page did not report `cellCount`.
    func jumpIndex(cellCount: Int?) -> Int? {
        guard let count = cellCount else { return max(0, index) }
        guard count > 0 else { return nil }
        return max(0, min(index, count - 1))
    }
}

/// One tool invocation nested inside an assistant turn.
struct AgentToolCall: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    let arguments: [String: AgentJSONValue]
    let status: String
    let output: String?
    let isError: Bool?
    /// `kernel_execute` only: the kernel language the call ran in, recorded
    /// when it ran (#1146). Absent on calls from before, which use the open
    /// notebook's current language. A `var` with a default so the memberwise
    /// init and decoding both take it as optional.
    var language: String? = nil

    var displayName: String {
        switch name {
        case "notebook_read": return "Read notebook"
        case "code_check": return "Check code"
        case "code_inspect": return "Inspect name"
        case "code_complete": return "Complete code"
        case "code_definition": return "Find definition"
        case "data_query": return "Query data"
        case "reference_read": return "Read reference"
        case "notebook_edit": return "Edit notebook"
        case "notebook_run_cells": return "Run notebook cells"
        case "notebook_run_all": return "Run all cells"
        case "notebook_publish": return "Publish notebook"
        case "kernel_execute": return "Run in kernel"
        case "shell_run": return "Run shell command"
        case "file_list": return "List files"
        case "file_read": return "Read file"
        case "file_write": return "Write file"
        case "skill_read": return "Read skill"
        default: return name
        }
    }

    var formattedArguments: String {
        if name == "notebook_run_all" { return "All cells, after a kernel restart" }
        if name == "notebook_publish" {
            let code = arguments["code"]?.stringValue ?? "folded"
            let byline = arguments["byline"]?.stringValue?.trimmingCharacters(in: .whitespaces) ?? ""
            return byline.isEmpty ? "Code: \(code)" : "Code: \(code)\nByline: \(byline)"
        }
        if let code = arguments["code"]?.stringValue { return code }
        if let command = arguments["command"]?.stringValue { return command }
        if case .array(let indices) = arguments["indices"], !indices.isEmpty {
            let nums = indices.compactMap { item -> String? in
                if case .number(let n) = item { return String(Int(n)) }
                return nil
            }
            if !nums.isEmpty { return "Cells: \(nums.joined(separator: ", "))" }
        }
        guard !arguments.isEmpty else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(arguments) else { return "" }
        return String(decoding: data, as: UTF8.self)
    }
}

/// The code argument a tool card shows as a highlighted block (#1139).
struct AgentToolCode: Equatable, Sendable {
    /// `code` for `kernel_execute`, `command` for `shell_run`.
    let key: String
    let code: String
    /// A fence info word for the highlighter; nil means plain text.
    let language: String?
    /// The tool's other arguments, pretty-printed JSON, or empty.
    let rest: String
}

/// Splits a tool call's arguments into the code it runs and the JSON block
/// of everything else. `kernel_execute` code takes the open notebook's kernel
/// language; `shell_run` commands are Bash. Other tools have no code
/// argument and keep their existing argument display.
enum AgentToolCodeArguments {
    static func split(
        name: String,
        arguments: [String: AgentJSONValue],
        kernelLanguage: String?
    ) -> AgentToolCode? {
        let key: String
        let language: String?
        switch name {
        case "kernel_execute":
            key = "code"
            language = kernelLanguage.flatMap { $0.isEmpty ? nil : $0 }
        case "shell_run":
            key = "command"
            language = "bash"
        default:
            return nil
        }
        // An empty string (a call still streaming its arguments) is not a code
        // block yet: the card shows the arguments as it does for other tools.
        guard let code = arguments[key]?.stringValue, !code.isEmpty else { return nil }
        var rest = arguments
        rest.removeValue(forKey: key)
        var restText = ""
        if !rest.isEmpty {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(rest) {
                restText = String(decoding: data, as: UTF8.self)
            }
        }
        return AgentToolCode(key: key, code: code, language: language, rest: restText)
    }

    /// A tool card's code. A `kernel_execute` call highlights in the language
    /// it recorded when it ran (#1146), so an earlier card keeps its colors
    /// after the notebook's kernel changes; a call without one uses the open
    /// notebook's current language.
    static func split(call: AgentToolCall, kernelLanguage: String?) -> AgentToolCode? {
        let recorded = call.language.flatMap { $0.isEmpty ? nil : $0 }
        return split(name: call.name, arguments: call.arguments, kernelLanguage: recorded ?? kernelLanguage)
    }
}

/// How an `AgentMessage` body should be rendered in `AgentMessageRow`.
enum AgentMessageDisplay: Equatable, Sendable {
    case userPlainText(String)
    case assistantMarkdown(String)
    case thinking
    case empty
}

/// One user or assistant message in the agent transcript.
struct AgentMessage: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let role: String
    let text: String
    let streaming: Bool?
    let toolCalls: [AgentToolCall]?
    let timestamp: Double?

    var display: AgentMessageDisplay {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            return role == "user" ? .userPlainText(trimmed) : .assistantMarkdown(text)
        }
        return streaming == true ? .thinking : .empty
    }
}

/// Serializable built-in agent state posted by the page to `webkit.messageHandlers.agent` (#123, #1121).
struct AgentSnapshot: Codable, Equatable, Sendable {
    let enabled: Bool
    let status: String
    let messages: [AgentMessage]
    let pendingApproval: AgentPendingApproval?
    let pendingEdits: [AgentPendingEdit]
    let sessionAllowed: Bool
    let approvalMode: AgentApprovalMode
    let sessionScopes: [AgentApprovalScope]
    let autoRunCount: Int
    let maxAutoRuns: Int
    let untrustedNotebook: Bool
    /// The open notebook's kernel language, for tool-card code (#1139).
    /// Optional so pages built before it still decode.
    let kernelLanguage: String?
    let modelLabel: String
    let error: String?

    var isRunning: Bool { status == "running" }

    private enum CodingKeys: String, CodingKey {
        case enabled
        case status
        case messages
        case pendingApproval
        case pendingEdits
        case sessionAllowed
        case approvalMode
        case sessionScopes
        case autoRunCount
        case maxAutoRuns
        case untrustedNotebook
        case kernelLanguage
        case modelLabel
        case error
    }

    /// Decodes from a `WKScriptMessage.body`; returns nil for malformed payloads.
    init?(body: Any) {
        guard JSONSerialization.isValidJSONObject(body),
              let data = try? JSONSerialization.data(withJSONObject: body),
              let snapshot = try? JSONDecoder().decode(AgentSnapshot.self, from: data)
        else { return nil }
        self = snapshot
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try c.decode(Bool.self, forKey: .enabled)
        status = try c.decode(String.self, forKey: .status)
        messages = try c.decode([AgentMessage].self, forKey: .messages)
        pendingApproval = try c.decodeIfPresent(AgentPendingApproval.self, forKey: .pendingApproval)
        pendingEdits = try c.decode([AgentPendingEdit].self, forKey: .pendingEdits)
        sessionAllowed = try c.decode(Bool.self, forKey: .sessionAllowed)
        let rawMode = try c.decodeIfPresent(String.self, forKey: .approvalMode)
        approvalMode = rawMode.flatMap(AgentApprovalMode.init(rawValue:)) ?? .ask
        let rawScopes = try c.decodeIfPresent([String].self, forKey: .sessionScopes) ?? []
        sessionScopes = rawScopes.compactMap(AgentApprovalScope.init(rawValue:))
        autoRunCount = try c.decodeIfPresent(Int.self, forKey: .autoRunCount) ?? 0
        maxAutoRuns = try c.decodeIfPresent(Int.self, forKey: .maxAutoRuns) ?? AgentPanel.defaultMaxAutoRuns
        untrustedNotebook = try c.decodeIfPresent(Bool.self, forKey: .untrustedNotebook) ?? false
        kernelLanguage = try c.decodeIfPresent(String.self, forKey: .kernelLanguage)
        modelLabel = try c.decode(String.self, forKey: .modelLabel)
        error = try c.decodeIfPresent(String.self, forKey: .error)
    }

    init(
        enabled: Bool = false,
        status: String = "idle",
        messages: [AgentMessage] = [],
        pendingApproval: AgentPendingApproval? = nil,
        pendingEdits: [AgentPendingEdit] = [],
        sessionAllowed: Bool = false,
        approvalMode: AgentApprovalMode = .ask,
        sessionScopes: [AgentApprovalScope] = [],
        autoRunCount: Int = 0,
        maxAutoRuns: Int = AgentPanel.defaultMaxAutoRuns,
        untrustedNotebook: Bool = false,
        kernelLanguage: String? = nil,
        modelLabel: String = "",
        error: String? = nil
    ) {
        self.enabled = enabled
        self.status = status
        self.messages = messages
        self.pendingApproval = pendingApproval
        self.pendingEdits = pendingEdits
        self.sessionAllowed = sessionAllowed
        self.approvalMode = approvalMode
        self.sessionScopes = sessionScopes
        self.autoRunCount = autoRunCount
        self.maxAutoRuns = maxAutoRuns
        self.untrustedNotebook = untrustedNotebook
        self.kernelLanguage = kernelLanguage
        self.modelLabel = modelLabel
        self.error = error
    }
}

/// Native-to-page commands for the built-in agent (`PAGE_COMMANDS` in `src/lib/native.ts`).
enum AgentCommand: Equatable, Sendable {
    case open(Bool)
    case send(String)
    case stop
    case approve(id: String, decision: AgentApprovalDecision)
    case edit(id: String, decision: AgentEditDecision)
    case setMode(AgentApprovalMode)
    case reset

    private struct DecisionPayload: Encodable {
        let decision: String
        let id: String
    }

    var id: String {
        switch self {
        case .open: return "agent-open"
        case .send: return "agent-send"
        case .stop: return "agent-stop"
        case .approve: return "agent-approve"
        case .edit: return "agent-edit"
        case .setMode: return "agent-mode"
        case .reset: return "agent-reset"
        }
    }

    var arg: String? {
        switch self {
        case .open(let on):
            return on ? "on" : "off"
        case .send(let prompt):
            return prompt
        case .stop, .reset:
            return nil
        case .approve(let id, let decision):
            return Self.encode(DecisionPayload(decision: decision.rawValue, id: id))
        case .edit(let id, let decision):
            return Self.encode(DecisionPayload(decision: decision.rawValue, id: id))
        case .setMode(let mode):
            return mode.rawValue
        }
    }

    private static func encode(_ payload: DecisionPayload) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(payload) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
}

/// Observable holder for one `PageModel`'s built-in agent snapshots (#123, #249).
/// Kept off `PageState` so large transcripts never bloat toolbar/menu state updates.
@MainActor
@Observable
final class AgentInspectorModel {
    private(set) var snapshot: AgentSnapshot?

    func update(_ snapshot: AgentSnapshot) {
        if self.snapshot != snapshot {
            self.snapshot = snapshot
        }
    }

    func resetState() {
        snapshot = nil
    }
}

/// Cross-platform SwiftUI built-in Agent inspector panel (#123, #249, #276).
/// Used in both the Mac and iPad right inspectors.
struct AgentInspectorView: View {
    var page: PageModel
    var agent: AgentInspectorModel
    /// Called after jumping to a proposed cell edit (e.g. to dismiss an iPad sheet or exit fill mode).
    var onJump: () -> Void = {}

    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme
    @State private var draft = ""

    var body: some View {
        Group {
            if !page.state.hasNotebook {
                centeredNote("No notebook open")
            } else if let snapshot = agent.snapshot {
                if !snapshot.enabled {
                    disabledView
                } else {
                    activeView(snapshot)
                }
            } else {
                centeredNote("Loading Agent…")
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("agent-inspector")
    }

    private var disabledView: some View {
        VStack(spacing: 10) {
            Image(systemName: "sparkles")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("Built-in Agent is off")
                .font(.headline)
            Text(
                "Enable the optional built-in agent in Settings to read cells, propose notebook edits, inspect workspace files, and run approved code or shell commands."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            Button("Turn On in Settings…") {
                openAgentSettings()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func activeView(_ snapshot: AgentSnapshot) -> some View {
        VStack(spacing: 0) {
            metaBar(snapshot)
            Divider()
            transcript(snapshot)
            Divider()
            composer(isRunning: snapshot.isRunning)
        }
    }

    private func metaBar(_ snapshot: AgentSnapshot) -> some View {
        HStack(spacing: 6) {
            Text(snapshot.modelLabel.isEmpty ? "Agent" : snapshot.modelLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            modeMenu(snapshot)
            Button("New") {
                send(.reset)
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .help("Start a new agent conversation")
            Button {
                openAgentSettings()
            } label: {
                Image(systemName: "gearshape")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .help("Agent Settings")
            .accessibilityLabel("Agent Settings")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    private func modeMenu(_ snapshot: AgentSnapshot) -> some View {
        let paused = snapshot.untrustedNotebook && snapshot.sessionAllowed
        let pillBackground: Color = paused
            ? Color.orange.opacity(0.18)
            : snapshot.sessionAllowed
                ? appTheme.color(.accentSoft, for: colorScheme)
                : Color.primary.opacity(0.06)
        let pillForeground: Color = paused
            ? Color.primary
            : snapshot.sessionAllowed
                ? appTheme.color(.accentText, for: colorScheme)
                : Color.secondary
        let scopesText = snapshot.sessionScopes.map(\.shortLabel).joined(separator: ", ")
        let menu = Menu {
            ForEach(AgentApprovalMode.allCases) { mode in
                Button {
                    send(.setMode(mode))
                } label: {
                    if snapshot.approvalMode == mode {
                        Label(mode.displayName, systemImage: "checkmark")
                    } else {
                        Text(mode.displayName)
                    }
                }
            }
            if !snapshot.sessionScopes.isEmpty {
                Divider()
                Button("Clear session approvals (\(scopesText))") {
                    send(.setMode(snapshot.approvalMode))
                }
            }
        } label: {
            Text(modeMenuLabel(snapshot))
                .font(.caption2.weight(snapshot.sessionAllowed ? .semibold : .medium))
                .lineLimit(1)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(pillBackground, in: Capsule())
                .foregroundStyle(pillForeground)
        }
        .fixedSize()
        .help(modeMenuHelp(snapshot))
        .accessibilityLabel("Approval mode")
        #if os(macOS)
        return menu.menuStyle(.borderlessButton)
        #else
        return menu
        #endif
    }

    private func modeMenuLabel(_ snapshot: AgentSnapshot) -> String {
        if snapshot.untrustedNotebook && snapshot.sessionAllowed {
            return "\(snapshot.approvalMode.shortName) (paused)"
        }
        if snapshot.approvalMode == .ask && !snapshot.sessionScopes.isEmpty {
            let scopes = snapshot.sessionScopes.map(\.shortLabel).joined(separator: ", ")
            return "Auto: \(scopes)"
        }
        return snapshot.approvalMode.shortName
    }

    private func modeMenuHelp(_ snapshot: AgentSnapshot) -> String {
        if snapshot.untrustedNotebook && snapshot.sessionAllowed {
            return "\(snapshot.approvalMode.displayName) — paused because this notebook is untrusted"
        }
        if snapshot.approvalMode == .ask {
            if !snapshot.sessionScopes.isEmpty {
                let scopes = snapshot.sessionScopes.map(\.shortLabel).joined(separator: ", ")
                return "Session auto-run active for: \(scopes). Open menu to clear."
            }
            return snapshot.approvalMode.summary
        }
        return "\(snapshot.approvalMode.summary) (\(snapshot.autoRunCount)/\(snapshot.maxAutoRuns) auto-runs used on this request)"
    }

    private func transcript(_ snapshot: AgentSnapshot) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                // A plain VStack, not a LazyVStack (#1515): rows grow on every
                // streamed snapshot, and a lazy stack's size invalidation
                // during the window's layout pass asks AppKit for yet another
                // Update Constraints pass, which throws once the passes
                // outnumber the window's views. The cost is laying out every
                // row on each snapshot, which a long session pays for.
                VStack(alignment: .leading, spacing: 10) {
                    if snapshot.messages.isEmpty {
                        Text("Ask the agent to read, edit, or run cells in this notebook.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 24)
                    } else {
                        ForEach(snapshot.messages) { message in
                            AgentMessageRow(message: message, kernelLanguage: snapshot.kernelLanguage)
                        }
                    }

                    if let approval = snapshot.pendingApproval {
                        approvalCard(approval, kernelLanguage: snapshot.kernelLanguage)
                    }

                    ForEach(snapshot.pendingEdits) { edit in
                        editCard(edit)
                    }

                    if let error = snapshot.error, !error.isEmpty {
                        Text(error)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 7))
                            .overlay(
                                RoundedRectangle(cornerRadius: 7)
                                    .stroke(Color.red.opacity(0.4), lineWidth: 0.5)
                            )
                    }

                    Color.clear
                        .frame(height: 1)
                        .id("agent-transcript-bottom")
                }
                .padding(10)
            }
            .onChange(of: snapshot.messages.count) { _, _ in
                proxy.scrollTo("agent-transcript-bottom", anchor: .bottom)
            }
            .onChange(of: snapshot.pendingApproval?.id) { _, _ in
                proxy.scrollTo("agent-transcript-bottom", anchor: .bottom)
            }
            .onChange(of: snapshot.pendingEdits.count) { _, _ in
                proxy.scrollTo("agent-transcript-bottom", anchor: .bottom)
            }
        }
    }

    private func approvalCard(_ approval: AgentPendingApproval, kernelLanguage: String?) -> some View {
        let toolCode = AgentToolCodeArguments.split(
            name: approval.toolName,
            arguments: approval.arguments,
            kernelLanguage: kernelLanguage
        )
        return VStack(alignment: .leading, spacing: 8) {
            Text(approval.title)
                .font(.caption.weight(.semibold))
            if let valve = approval.safetyValve {
                Text(valve.message)
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                    .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 5))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .stroke(Color.orange.opacity(0.45), lineWidth: 0.5)
                    )
            }
            if let toolCode {
                AgentHighlightedCodeView(
                    code: toolCode.code,
                    language: toolCode.language,
                    font: .system(.caption, design: .monospaced)
                )
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(6)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
                if !toolCode.rest.isEmpty {
                    Text(toolCode.rest)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
                }
            } else {
                Text(approval.summary)
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
            }
            if let sessionTitle = approval.sessionButtonTitle {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        allowOnceButton(approval)
                        allowSessionButton(approval, title: sessionTitle)
                        declineButton(approval)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            allowOnceButton(approval)
                            declineButton(approval)
                        }
                        allowSessionButton(approval, title: sessionTitle)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        allowOnceButton(approval)
                        allowSessionButton(approval, title: sessionTitle)
                        declineButton(approval)
                    }
                }
            } else {
                HStack(spacing: 6) {
                    allowOnceButton(approval)
                    declineButton(approval)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            appTheme.color(.accent, for: colorScheme).opacity(0.08),
            in: RoundedRectangle(cornerRadius: 8)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(appTheme.color(.accent, for: colorScheme).opacity(0.4), lineWidth: 1)
        )
    }

    private func allowOnceButton(_ approval: AgentPendingApproval) -> some View {
        Button("Allow once") {
            send(.approve(id: approval.id, decision: .allowOnce))
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.small)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func allowSessionButton(_ approval: AgentPendingApproval, title: String) -> some View {
        Button(title) {
            send(.approve(id: approval.id, decision: .allowSession))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func declineButton(_ approval: AgentPendingApproval) -> some View {
        Button("Decline") {
            send(.approve(id: approval.id, decision: .deny))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
    }

    private func editCard(_ edit: AgentPendingEdit) -> some View {
        let jumpTarget = edit.jumpIndex(cellCount: page.state.cellCount)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(edit.title)
                    .font(.caption.weight(.semibold))
                Spacer(minLength: 4)
                Button("Jump") {
                    guard let jumpTarget else { return }
                    page.run("go-to-cell", arg: String(jumpTarget))
                    onJump()
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .font(.caption)
                .disabled(jumpTarget == nil)
            }
            if let source = edit.previewSource, !source.isEmpty {
                Text(source)
                    .font(.system(.caption, design: .monospaced))
                    .lineLimit(8)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
            }
            HStack(spacing: 6) {
                Button("Accept") {
                    send(.edit(id: edit.id, decision: .accept))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                Button("Reject") {
                    send(.edit(id: edit.id, decision: .reject))
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 8))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .stroke(appTheme.color(.accent, for: colorScheme).opacity(0.35), lineWidth: 1)
        )
    }

    private func composer(isRunning: Bool) -> some View {
        VStack(alignment: .trailing, spacing: 6) {
            TextField("Ask about this notebook…", text: $draft, axis: .vertical)
                .lineLimit(2...6)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    if !isRunning { sendDraft() }
                }
            HStack {
                Spacer(minLength: 0)
                if isRunning {
                    Button("Stop") {
                        send(.stop)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                } else {
                    Button("Send") {
                        sendDraft()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(8)
    }

    private func sendDraft() {
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        draft = ""
        send(.send(trimmed))
    }

    private func send(_ command: AgentCommand) {
        page.run(command.id, arg: command.arg)
    }

    private func openAgentSettings() {
        NotificationCenter.default.post(
            name: .showAppSettings,
            object: page,
            userInfo: ["tab": SettingsTab.agent]
        )
    }

    private func centeredNote(_ text: String) -> some View {
        Text(text)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .padding()
    }
}

private struct AgentMessageRow: View {
    let message: AgentMessage
    let kernelLanguage: String?
    @Environment(\.appTheme) private var appTheme
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isUser = message.role == "user"
        VStack(alignment: .leading, spacing: 6) {
            switch message.display {
            case .userPlainText(let plain):
                Text(plain)
                    .font(.callout)
                    .textSelection(.enabled)
            case .assistantMarkdown(let markdown):
                AgentMarkdownView(markdown: markdown)
            case .thinking:
                Text("Thinking…")
                    .font(.callout)
                    .italic()
                    .foregroundStyle(.secondary)
            case .empty:
                EmptyView()
            }
            if let calls = message.toolCalls, !calls.isEmpty {
                ForEach(calls) { call in
                    AgentToolCallRow(call: call, kernelLanguage: kernelLanguage)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isUser ? appTheme.color(.accentSoft, for: colorScheme) : Color.primary.opacity(0.05),
            in: RoundedRectangle(cornerRadius: 8)
        )
    }
}

private struct AgentToolCallRow: View {
    let call: AgentToolCall
    let kernelLanguage: String?

    var body: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 4) {
                // `kernel_execute` code and `shell_run` commands are colored
                // like a fence; their other arguments stay JSON (#1139).
                if let toolCode = AgentToolCodeArguments.split(call: call, kernelLanguage: kernelLanguage) {
                    AgentHighlightedCodeView(
                        code: toolCode.code,
                        language: toolCode.language,
                        font: .system(.caption2, design: .monospaced)
                    )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(6)
                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
                    if !toolCode.rest.isEmpty {
                        Text(toolCode.rest)
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(6)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
                    }
                } else {
                    let args = call.formattedArguments
                    if !args.isEmpty {
                        Text(args)
                            .font(.system(.caption2, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(6)
                            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                if let output = call.output, !output.isEmpty {
                    Text(output)
                        .font(.system(.caption2, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(6)
                        .background(
                            (call.isError == true ? Color.red.opacity(0.1) : Color.primary.opacity(0.04)),
                            in: RoundedRectangle(cornerRadius: 4)
                        )
                }
            }
            .padding(.top, 4)
        } label: {
            HStack(spacing: 6) {
                Text(call.displayName)
                    .font(.caption.weight(.medium))
                Spacer(minLength: 4)
                Text(call.status)
                    .font(.caption2)
                    .foregroundStyle(call.isError == true ? Color.red : Color.secondary)
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 4)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
    }
}
