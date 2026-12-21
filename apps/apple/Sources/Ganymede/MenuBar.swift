#if os(macOS)
import Darwin
import Foundation
import Observation
import ServiceManagement

/// Identifies in-app `WKWebView` kernels (`cdp-browser`, Pyodide `python`) so
/// the Mac menu bar excludes them while keeping all OS-process kernels (#1091).
enum MenuBarKernelFilter {
    /// The in-app TypeScript kernel's name (matches `AppKernels.inAppKernelName`).
    static let inAppTypeScriptKernelName = "cdp-browser"

    /// Lowercased display names registered by `AppKernels` over the background
    /// server's kernel provider socket.
    static let inAppDisplayNames: Set<String> = [
        "typescript (cdp-kernel, in app)",
        "python (pyodide, in app)",
    ]

    /// Extracts lowercased kernelspec names representing in-app provider kernels
    /// from a Jupyter `GET /api/kernelspecs` payload:
    /// - specs with absent or empty `argv` (provider specs registered over
    ///   `kernel_providers_socket` omit `argv`, whereas OS kernelspecs carry a
    ///   launch command), OR
    /// - specs whose `display_name` matches `AppKernels`'s in-app specs.
    static func inAppSpecNames(from kernelspecsData: Data?) -> Set<String> {
        guard let kernelspecsData,
              let root = try? JSONSerialization.jsonObject(with: kernelspecsData) as? [String: Any],
              let specs = root["kernelspecs"] as? [String: Any]
        else { return [] }

        var names: Set<String> = []
        for (key, value) in specs {
            guard let entry = value as? [String: Any] else { continue }
            // Remote gateway kernelspecs (`"gateway": true` from `ganymede serve --gateway`
            // or Jupyter Kernel/Enterprise Gateway) can carry empty `argv`; never classify
            // them as in-app WKWebView kernels (#1091).
            if ThisMacVerifier.strictBool(entry["gateway"]) == true { continue }
            guard let spec = entry["spec"] as? [String: Any] else { continue }
            let rawName = (entry["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? key
            let lowered = rawName.lowercased()
            let argv = spec["argv"] as? [Any]
            let displayName = (spec["display_name"] as? String)?.lowercased()
            let hasEmptyArgv = (argv == nil) || (argv?.isEmpty == true)
            let matchesInAppDisplay = displayName.map { inAppDisplayNames.contains($0) } ?? false
            if hasEmptyArgv || matchesInAppDisplay {
                names.insert(lowered)
            }
        }
        return names
    }

    /// Whether a running kernel should be excluded from the menu bar as an
    /// in-app kernel:
    /// 1. Explicit `"provider": true` marker on `KernelModel` (tlockney/ganymede#1059).
    /// 2. `cdp-browser` unconditionally.
    /// 3. Any kernelspec name identified as in-app from `/api/kernelspecs`
    ///    (e.g. Pyodide `python` with empty/absent `argv`), preserving genuine
    ///    OS kernels whose kernelspec carries a non-empty `argv`.
    static func isInAppKernel(
        name: String,
        isProvider: Bool? = nil,
        inAppSpecNames: Set<String> = []
    ) -> Bool {
        if isProvider == true { return true }
        let lowered = name.lowercased()
        if lowered == inAppTypeScriptKernelName { return true }
        return inAppSpecNames.contains(lowered)
    }
}

/// One running kernel shown in the Mac menu bar menu (#924, #953, #1091).
struct MenuBarKernel: Equatable, Identifiable, Sendable {
    /// Custom URL scheme for opening notebooks in `Ganymede.app` (`AppURL.scheme`).
    static let urlScheme = "ganymede"

    /// The kernel's id.
    var id: String
    /// The kernelspec name (e.g. `python3`, `cdp-node`).
    var name: String
    /// The notebook's display name (without `.ipynb`), or nil for a kernel
    /// with no attached notebook session.
    var notebook: String?
    /// The raw session path reported by `/api/sessions` (relative to the
    /// server's `root_dir`), used to build **Open Notebook** links (#1091).
    var sessionPath: String? = nil
    /// The execution state reported by the server (`idle`, `busy`, `starting`, …).
    var state: String?
    /// The server hosting this kernel, used for Interrupt / Restart / Shut Down (#953).
    var endpoint: ServerEndpoint? = nil
    /// True when this kernel lives on `Ganymede.app`'s foreground embedded
    /// server and actions route over the authenticated App Group bridge (#1093).
    var isEmbeddedBridge: Bool = false

    /// Whether the kernel is actively executing code.
    var isBusy: Bool {
        state?.lowercased() == "busy"
    }

    /// Human-readable execution state (`Idle`, `Busy`, `Starting`, …).
    var formattedState: String? {
        guard let state, !state.isEmpty else { return nil }
        return state.prefix(1).uppercased() + state.dropFirst().lowercased()
    }

    /// Short title used in error messages and confirmation prompts (notebook if
    /// attached, else kernelspec name).
    var displayTitle: String {
        if let notebook, !notebook.isEmpty { return notebook }
        return name
    }

    /// Single-line description shown in the menu bar menu.
    var label: String {
        [notebook, name, formattedState]
            .compactMap { value in
                guard let value, !value.isEmpty else { return nil }
                return value
            }
            .joined(separator: " · ")
    }

    /// Builds `ganymede://open?path=<absolutePath>` for launching or focusing
    /// this kernel's notebook in `Ganymede.app` (#1091). Resolves `sessionPath`
    /// against `serverRoot` (resolving symlinks through the deepest existing
    /// ancestor on both paths) and rejects any path or symlink target that
    /// escapes `serverRoot`.
    func openNotebookURL(serverRoot: URL, fileManager: FileManager = .default) -> URL? {
        guard let sessionPath else { return nil }
        let trimmed = sessionPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let resolvedRoot = BackgroundServer.resolvedFileURL(serverRoot, fileManager: fileManager)
        let rawCandidate: URL
        if trimmed.hasPrefix("/") {
            rawCandidate = URL(fileURLWithPath: trimmed)
        } else {
            rawCandidate = resolvedRoot.appendingPathComponent(trimmed)
        }
        let resolvedCandidate = BackgroundServer.resolvedFileURL(rawCandidate, fileManager: fileManager)

        let rootPath = resolvedRoot.path
        let candidatePath = resolvedCandidate.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard candidatePath != rootPath, candidatePath.hasPrefix(prefix) else {
            return nil
        }

        var components = URLComponents()
        components.scheme = Self.urlScheme
        components.host = "open"
        components.queryItems = [URLQueryItem(name: "path", value: candidatePath)]
        return components.url
    }
}

/// Control actions for a running kernel in the Mac menu bar (#953).
enum MenuBarKernelAction: Equatable, Sendable {
    case interrupt
    case restart
    case shutDown

    struct RequestError: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    var httpMethod: String {
        switch self {
        case .interrupt, .restart: "POST"
        case .shutDown: "DELETE"
        }
    }

    var failurePrefix: String {
        switch self {
        case .interrupt: "Couldn’t interrupt"
        case .restart: "Couldn’t restart"
        case .shutDown: "Couldn’t shut down"
        }
    }

    /// Builds the authenticated HTTP request for `action` on `kernelID`.
    static func request(
        for action: MenuBarKernelAction, kernelID: String, on endpoint: ServerEndpoint
    ) throws -> URLRequest {
        guard !kernelID.isEmpty, !kernelID.contains("/"), kernelID != ".", kernelID != ".." else {
            throw RequestError(message: "Invalid kernel identifier.")
        }
        let encoded = kernelID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? kernelID
        let path: String
        switch action {
        case .interrupt:
            path = "api/kernels/\(encoded)/interrupt"
        case .restart:
            path = "api/kernels/\(encoded)/restart"
        case .shutDown:
            path = "api/kernels/\(encoded)"
        }
        return endpoint.request(path, method: action.httpMethod)
    }
}

/// Server-level lifecycle actions that prompt when kernels are running (#1091).
enum MenuBarServerAction: Equatable, Sendable {
    case stop
    case restart
}

/// Pure confirmation-prompt content shown before stopping or restarting a
/// server that currently has running kernels (#1091).
struct MenuBarServerConfirmation: Equatable, Sendable {
    var title: String
    var message: String
    var confirmButtonTitle: String
    var cancelButtonTitle: String = "Cancel"

    /// Maximum kernel titles listed explicitly before summarizing with
    /// `"and N more"`.
    static let maxListedKernelNames = 3

    /// Returns a confirmation prompt when `kernels` is non-empty, or `nil`
    /// when no kernels are running so the action can proceed immediately.
    static func make(
        action: MenuBarServerAction,
        serverTitle: String,
        kernels: [MenuBarKernel]
    ) -> MenuBarServerConfirmation? {
        guard !kernels.isEmpty else { return nil }

        let verb: String
        let confirmTitle: String
        switch action {
        case .stop:
            verb = "Stop"
            confirmTitle = "Stop Server"
        case .restart:
            verb = "Restart"
            confirmTitle = "Restart Server"
        }

        let listed: String
        let titles = kernels.map(\.displayTitle)
        if titles.count <= maxListedKernelNames {
            listed = titles.joined(separator: ", ")
        } else {
            let head = titles.prefix(maxListedKernelNames).joined(separator: ", ")
            let remaining = titles.count - maxListedKernelNames
            listed = "\(head), and \(remaining) more"
        }

        let countText = kernels.count == 1
            ? "1 kernel is running (\(listed))."
            : "\(kernels.count) kernels are running (\(listed))."

        return MenuBarServerConfirmation(
            title: "\(verb) \(serverTitle)?",
            message: "\(countText) Notebooks are saved, but in-memory kernel variables will be lost.",
            confirmButtonTitle: confirmTitle
        )
    }
}

/// One discovered local Ganymede server instance with its current kernel list
/// for the **Other Servers** submenu (#1091).
struct MenuBarServerInstance: Equatable, Identifiable, Sendable {
    var server: MenuBarDiscoveredServer
    var kernels: [MenuBarKernel] = []
    var kernelsError: String? = nil
    /// Whether this server offers **Stop Server** (`SIGTERM`); true for
    /// standalone local `ganymede serve` processes.
    var canStop: Bool = true

    var id: String { server.id }

    var busyKernelCount: Int {
        kernels.filter(\.isBusy).count
    }

    func summaryLabel(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> String {
        let base = server.menuTitle(homeDirectory: homeDirectory)
        guard !kernels.isEmpty else { return base }
        let suffix = kernels.count == 1 ? "1 kernel" : "\(kernels.count) kernels"
        return "\(base) · \(suffix)"
    }
}

/// Visual status indicator state for the persistent Mac menu bar icon (#1091).
enum MenuBarIconState: Hashable, Sendable {
    /// Background (or embedded) server is running and all kernels are idle.
    case runningIdle
    /// Background (or embedded) server is running and at least one kernel is busy.
    case runningBusy
    /// Background server requires Login Items approval or reported an error.
    case needsApprovalOrError
    /// Primary background server is stopped, but at least one other local
    /// Ganymede server is running.
    case stoppedWithOtherServers
    /// No local Ganymede servers are running.
    case stopped
}

/// One execution returned by `GET /api/executions` (tlockney/ganymede#1006, #953).
struct MenuBarExecution: Equatable, Identifiable, Sendable, Codable {
    enum Status: String, Equatable, Sendable, Codable {
        case running
        case ok
        case error
        case aborted

        var label: String {
            switch self {
            case .running: "Running"
            case .ok: "OK"
            case .error: "Error"
            case .aborted: "Aborted"
            }
        }
    }

    var executionID: String
    var kernelID: String
    var notebook: String?
    var cellID: String?
    var runBy: String?
    var startedAt: String
    var finishedAt: String?
    var status: Status

    var id: String { executionID }

    enum CodingKeys: String, CodingKey {
        case executionID = "execution_id"
        case kernelID = "kernel_id"
        case notebook
        case cellID = "cell_id"
        case runBy = "run_by"
        case startedAt = "started_at"
        case finishedAt = "finished_at"
        case status
    }

    /// Subject shown first in the menu bar row: notebook title without
    /// `.ipynb`, else `cell_id`, else shortened kernel id.
    var subject: String {
        if let notebook, !notebook.isEmpty {
            return MenuBarSnapshot.notebookTitle(from: notebook)
        }
        if let cellID, !cellID.isEmpty {
            return cellID
        }
        return String(kernelID.prefix(8))
    }

    /// Short timing string: elapsed duration for finished runs (e.g. `210ms`,
    /// `1.2s`, `2m 5s`), or live elapsed time for running executions.
    func timing(now: Date = Date()) -> String? {
        guard let start = Self.parseISO8601(startedAt) else { return nil }
        if let finishedAt, let finish = Self.parseISO8601(finishedAt) {
            return Self.formatDuration(max(0, finish.timeIntervalSince(start)))
        }
        if status == .running {
            let elapsed = max(0, now.timeIntervalSince(start))
            return elapsed >= 1 ? Self.formatDuration(elapsed) : nil
        }
        return nil
    }

    /// Concise single-line label for the menu bar's Recent Executions section.
    func label(now: Date = Date()) -> String {
        let actor = runBy.flatMap { $0.isEmpty ? nil : $0 }
        return [subject, status.label, actor, timing(now: now)]
            .compactMap { $0 }
            .joined(separator: " · ")
    }

    /// Builds `GET /api/executions?limit=<limit>` with the endpoint's auth header.
    static func request(on endpoint: ServerEndpoint, limit: Int = 10) -> URLRequest {
        var request = endpoint.request("api/executions", method: "GET")
        if let url = request.url, var components = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            components.queryItems = [URLQueryItem(name: "limit", value: String(limit))]
            request.url = components.url ?? url
        }
        return request
    }

    /// Decodes the JSON array returned by `GET /api/executions`.
    static func parse(json data: Data) throws -> [MenuBarExecution] {
        try JSONDecoder().decode([MenuBarExecution].self, from: data)
    }

    /// Parses RFC 3339 / ISO-8601 timestamps with or without fractional seconds.
    static func parseISO8601(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }

    /// Formats a non-negative duration concisely (`210ms`, `1.2s`, `2m 5s`).
    static func formatDuration(_ seconds: TimeInterval) -> String {
        if seconds < 1 {
            let ms = Int((seconds * 1000).rounded())
            return "\(ms)ms"
        }
        if seconds < 60 {
            let tenths = (seconds * 10).rounded() / 10
            if tenths.truncatingRemainder(dividingBy: 1) == 0 {
                return "\(Int(tenths))s"
            }
            return String(format: "%.1fs", tenths)
        }
        let total = Int(seconds.rounded())
        let minutes = total / 60
        let remainder = total % 60
        if minutes < 60 {
            return remainder == 0 ? "\(minutes)m" : "\(minutes)m \(remainder)s"
        }
        let hours = minutes / 60
        let remMinutes = minutes % 60
        return remMinutes == 0 ? "\(hours)h" : "\(hours)h \(remMinutes)m"
    }
}

/// Outcome of fetching `GET /api/executions` across active servers (#953).
enum MenuBarExecutionsResult: Equatable, Sendable {
    /// Every queried server returned 404 (predates tlockney/ganymede#1006).
    case unsupported
    /// At least one server supports `/api/executions`.
    case loaded([MenuBarExecution])
}

/// Non-secret `[tailscale]` summary reported by `GET /api/status`
/// (tlockney/ganymede#1059). Never carries logins or credentials.
struct MenuBarTailscaleSummary: Equatable, Sendable {
    var enabled: Bool
    var allowCount: Int
    var whois: Bool
}

/// Optional live server metadata parsed from `GET /api/status`
/// (tlockney/ganymede#1059). Older servers omit these keys, in which case the
/// fields remain `nil` and callers fall back to `ganymede.toml` / LaunchAgent
/// defaults. Never reads or stores tokens or login identities.
struct MenuBarLiveServerStatus: Equatable, Sendable {
    var ganymedeVersion: String?
    var mcpMode: MCPMode?
    var tailscale: MenuBarTailscaleSummary?

    static func parse(json data: Data) -> MenuBarLiveServerStatus? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        let ganymedeVersion = (object["ganymede_version"] as? String).flatMap {
            $0.isEmpty ? nil : $0
        }

        let mcpMode: MCPMode?
        if let rawMode = object["mcp_mode"] as? String {
            switch rawMode {
            case "off": mcpMode = .off
            case "read_only": mcpMode = .readOnly
            case "edit_only": mcpMode = .editOnly
            case "full": mcpMode = .full
            default: mcpMode = nil
            }
        } else {
            mcpMode = nil
        }

        let tailscale: MenuBarTailscaleSummary?
        if let rawTailscale = object["tailscale"] as? [String: Any],
           let enabled = ThisMacVerifier.strictBool(rawTailscale["enabled"]),
           let allowCount = ThisMacVerifier.strictInt(rawTailscale["allow_count"]),
           allowCount >= 0,
           let whois = ThisMacVerifier.strictBool(rawTailscale["whois"])
        {
            tailscale = MenuBarTailscaleSummary(
                enabled: enabled, allowCount: allowCount, whois: whois
            )
        } else {
            tailscale = nil
        }

        return MenuBarLiveServerStatus(
            ganymedeVersion: ganymedeVersion,
            mcpMode: mcpMode,
            tailscale: tailscale
        )
    }
}

/// Pure view-model snapshot for the Mac menu bar menu (#924, #953, #1091):
/// server mode, icon badge state, MCP and Tailnet status, running kernels,
/// other discovered local Ganymede servers, action errors, and recent
/// executions, formatted into stable lines for unit testing.
struct MenuBarSnapshot: Equatable, Sendable {
    enum ServerMode: Equatable, Sendable {
        case backgroundRunning
        case backgroundEnabled
        case backgroundNeedsApproval
        case embeddedRunning
        case failed(String)
        case stopped
    }

    enum TailnetStatus: Equatable, Sendable {
        case off
        case starting
        case shared(String)
        case backgroundShared(allowCount: Int, whois: Bool)
        case backgroundManaged
        case error(String)
    }

    var serverMode: ServerMode
    var mcpMode: MCPMode
    var tailnet: TailnetStatus
    var kernels: [MenuBarKernel]
    var kernelsError: String?
    var actionError: String?
    /// Recent executions when supported by the server; nil hides the section (404 fallback).
    var executions: [MenuBarExecution]?
    var executionsError: String?
    /// Other live local Ganymede servers discovered beside the primary server (#1091).
    var otherServers: [MenuBarServerInstance] = []
    /// The running background server predates the installed app and a restart
    /// brings it up to date (#1424).
    var isUpdateReady = false

    /// Builds a snapshot from raw app and LaunchAgent states. When
    /// `backgroundRunning` is true and `liveServerStatus` includes live
    /// `/api/status` metadata (tlockney/ganymede#1059), live `mcp_mode` and
    /// `tailscale` summary take precedence over the configured fallbacks.
    static func make(
        backgroundStatus: SMAppService.Status,
        backgroundRunning: Bool,
        embeddedRunning: Bool,
        embeddedError: String?,
        mcpMode: MCPMode,
        tailnetShare: Bool,
        tailnetURL: URL?,
        tailnetError: String?,
        kernels: [MenuBarKernel],
        kernelsError: String? = nil,
        actionError: String? = nil,
        executions: [MenuBarExecution]? = nil,
        executionsError: String? = nil,
        otherServers: [MenuBarServerInstance] = [],
        liveServerStatus: MenuBarLiveServerStatus? = nil,
        isUpdateReady: Bool = false
    ) -> MenuBarSnapshot {
        let serverMode: ServerMode
        if backgroundStatus == .enabled {
            serverMode = backgroundRunning ? .backgroundRunning : .backgroundEnabled
        } else if backgroundStatus == .requiresApproval {
            serverMode = .backgroundNeedsApproval
        } else if embeddedRunning {
            serverMode = .embeddedRunning
        } else if let embeddedError, !embeddedError.isEmpty {
            serverMode = .failed(embeddedError)
        } else {
            serverMode = .stopped
        }

        let effectiveMCPMode = (serverMode == .backgroundRunning)
            ? (liveServerStatus?.mcpMode ?? mcpMode)
            : mcpMode

        let tailnet: TailnetStatus
        if BackgroundServer.backgroundOwnsTailnet(backgroundStatus) {
            if backgroundRunning, let liveTailscale = liveServerStatus?.tailscale {
                if liveTailscale.enabled {
                    tailnet = .backgroundShared(
                        allowCount: liveTailscale.allowCount,
                        whois: liveTailscale.whois
                    )
                } else {
                    tailnet = .off
                }
            } else {
                tailnet = .backgroundManaged
            }
        } else if !tailnetShare {
            tailnet = .off
        } else if let tailnetURL {
            tailnet = .shared(tailnetURL.host ?? tailnetURL.absoluteString)
        } else if let tailnetError, !tailnetError.isEmpty {
            tailnet = .error(tailnetError)
        } else {
            tailnet = .starting
        }

        return MenuBarSnapshot(
            serverMode: serverMode,
            mcpMode: effectiveMCPMode,
            tailnet: tailnet,
            kernels: kernels,
            kernelsError: kernelsError,
            actionError: actionError,
            executions: executions,
            executionsError: executionsError,
            otherServers: otherServers,
            isUpdateReady: serverMode == .backgroundRunning && isUpdateReady
        )
    }

    /// Icon status badge state for the menu bar status item (#1091).
    var iconState: MenuBarIconState {
        let totalBusy = kernels.filter(\.isBusy).count
            + otherServers.reduce(0) { $0 + $1.busyKernelCount }

        switch serverMode {
        case .backgroundNeedsApproval, .failed:
            return .needsApprovalOrError
        case .backgroundRunning, .embeddedRunning:
            return totalBusy > 0 ? .runningBusy : .runningIdle
        case .backgroundEnabled, .stopped:
            return otherServers.isEmpty ? .stopped : .stoppedWithOtherServers
        }
    }

    /// Accessible label for the status bar button.
    var accessibilityLabel: String { "Ganymede" }

    /// Concise status summary used for VoiceOver `accessibilityValue` and the
    /// status-item tooltip suffix (#1091).
    var accessibilityValue: String {
        let primaryBusy = kernels.filter(\.isBusy).count
        let otherBusy = otherServers.reduce(0) { $0 + $1.busyKernelCount }

        switch serverMode {
        case .backgroundRunning:
            return Self.runningSummary(
                prefix: isUpdateReady ? "Background server update ready" : "Background server running",
                kernelCount: kernels.count,
                primaryBusyCount: primaryBusy,
                otherServerCount: otherServers.count,
                otherBusyCount: otherBusy
            )
        case .embeddedRunning:
            return Self.runningSummary(
                prefix: "Embedded server running",
                kernelCount: kernels.count,
                primaryBusyCount: primaryBusy,
                otherServerCount: otherServers.count,
                otherBusyCount: otherBusy
            )
        case .backgroundNeedsApproval:
            return "Background server needs approval in System Settings › Login Items"
        case .failed(let message):
            return "Server error: \(message)"
        case .backgroundEnabled:
            if otherServers.isEmpty {
                return "Background server starting"
            }
            return Self.stoppedWithOthersSummary(
                prefix: "Background server starting",
                otherServerCount: otherServers.count,
                busyCount: otherBusy
            )
        case .stopped:
            if otherServers.isEmpty {
                return "Server stopped"
            }
            return Self.stoppedWithOthersSummary(
                prefix: "Background server stopped",
                otherServerCount: otherServers.count,
                busyCount: otherBusy
            )
        }
    }

    /// Tooltip displayed when hovering over the Mac menu bar icon (#1091).
    var statusTooltip: String {
        "Ganymede — \(accessibilityValue)"
    }

    var otherServersHeader: String {
        "Other Servers (\(otherServers.count))"
    }

    var serverLine: String {
        switch serverMode {
        case .backgroundRunning:
            "Server: Background (running)"
        case .backgroundEnabled:
            "Server: Background (enabled)"
        case .backgroundNeedsApproval:
            "Server: Background (needs approval)"
        case .embeddedRunning:
            "Server: Embedded (running)"
        case .failed(let message):
            "Server: Error (\(message))"
        case .stopped:
            "Server: Stopped"
        }
    }

    var mcpLine: String {
        "MCP: \(mcpMode.title)"
    }

    var tailnetLine: String {
        switch tailnet {
        case .off:
            return "Tailnet: Off"
        case .starting:
            return "Tailnet: Sharing…"
        case .shared(let host):
            return "Tailnet: Shared (\(host))"
        case .backgroundShared(let allowCount, let whois):
            if allowCount <= 0 {
                return whois ? "Tailnet: Shared" : "Tailnet: Shared (headers only)"
            }
            let unit = allowCount == 1 ? "login" : "logins"
            return whois
                ? "Tailnet: Shared (\(allowCount) \(unit))"
                : "Tailnet: Shared (\(allowCount) \(unit), headers only)"
        case .backgroundManaged:
            return "Tailnet: Background server (ganymede.toml)"
        case .error(let message):
            return "Tailnet: Error (\(message))"
        }
    }

    var kernelsHeader: String {
        kernels.isEmpty ? "Running Kernels" : "Running Kernels (\(kernels.count))"
    }

    var emptyKernelsLine: String {
        if let kernelsError, !kernelsError.isEmpty {
            return "Kernels unavailable: \(kernelsError)"
        }
        return "No running kernels"
    }

    /// Whether the Recent Executions section should appear in the menu bar.
    /// Hidden when the server returned 404 (unsupported) and there is no error.
    var showRecentExecutions: Bool {
        executions != nil || (executionsError?.isEmpty == false)
    }

    var emptyExecutionsLine: String {
        if let executionsError, !executionsError.isEmpty {
            return "Executions unavailable: \(executionsError)"
        }
        return "No recent executions"
    }

    /// Parses Jupyter `/api/sessions` and optional `/api/kernels` JSON bodies
    /// into a sorted, deduplicated list of running kernels, excluding in-app
    /// provider kernels (`cdp-browser`, Pyodide `python`, or `"provider": true`)
    /// unless `includeInAppKernels` is true (#924, #1091).
    static func parseKernels(
        sessionsData: Data?,
        kernelsData: Data? = nil,
        kernelspecsData: Data? = nil,
        endpoint: ServerEndpoint? = nil,
        includeInAppKernels: Bool = false
    ) -> [MenuBarKernel] {
        let inAppSpecs = includeInAppKernels
            ? Set<String>()
            : MenuBarKernelFilter.inAppSpecNames(from: kernelspecsData)
        var byID: [String: MenuBarKernel] = [:]
        var excludedIDs: Set<String> = []

        if let sessionsData,
           let sessions = try? JSONSerialization.jsonObject(with: sessionsData) as? [[String: Any]] {
            for session in sessions {
                guard let kernel = session["kernel"] as? [String: Any],
                      let id = kernel["id"] as? String, !id.isEmpty,
                      let name = kernel["name"] as? String, !name.isEmpty
                else { continue }
                let isProvider = ThisMacVerifier.strictBool(kernel["provider"])
                if !includeInAppKernels,
                   MenuBarKernelFilter.isInAppKernel(
                       name: name, isProvider: isProvider, inAppSpecNames: inAppSpecs
                   )
                {
                    excludedIDs.insert(id)
                    continue
                }
                let rawSessionPath = (session["path"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let rawPath = rawSessionPath
                    ?? (session["name"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                let notebook = rawPath.map(Self.notebookTitle(from:))
                let state = (kernel["execution_state"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                byID[id] = MenuBarKernel(
                    id: id,
                    name: name,
                    notebook: notebook,
                    sessionPath: rawSessionPath,
                    state: state,
                    endpoint: endpoint
                )
            }
        }

        if let kernelsData,
           let kernels = try? JSONSerialization.jsonObject(with: kernelsData) as? [[String: Any]] {
            for kernel in kernels {
                guard let id = kernel["id"] as? String, !id.isEmpty,
                      byID[id] == nil,
                      !excludedIDs.contains(id),
                      let name = kernel["name"] as? String, !name.isEmpty
                else { continue }
                let isProvider = ThisMacVerifier.strictBool(kernel["provider"])
                if !includeInAppKernels,
                   MenuBarKernelFilter.isInAppKernel(
                       name: name, isProvider: isProvider, inAppSpecNames: inAppSpecs
                   )
                {
                    continue
                }
                let state = (kernel["execution_state"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                byID[id] = MenuBarKernel(
                    id: id,
                    name: name,
                    notebook: nil,
                    sessionPath: nil,
                    state: state,
                    endpoint: endpoint
                )
            }
        }

        return byID.values.sorted { lhs, rhs in
            let lKey = ((lhs.notebook ?? "").lowercased(), lhs.name.lowercased(), lhs.id)
            let rKey = ((rhs.notebook ?? "").lowercased(), rhs.name.lowercased(), rhs.id)
            return lKey < rKey
        }
    }

    /// Strips directory components and `.ipynb` from a session path.
    static func notebookTitle(from path: String) -> String {
        let name = path.split(separator: "/").last.map(String.init) ?? path
        return name.hasSuffix(".ipynb") ? String(name.dropLast(6)) : name
    }

    private static func runningSummary(
        prefix: String,
        kernelCount: Int,
        primaryBusyCount: Int,
        otherServerCount: Int,
        otherBusyCount: Int
    ) -> String {
        var parts = [prefix]
        if kernelCount > 0 {
            let kernelText = kernelCount == 1 ? "1 kernel" : "\(kernelCount) kernels"
            if primaryBusyCount > 0 {
                parts.append("\(kernelText) (\(primaryBusyCount) busy)")
            } else {
                parts.append(kernelText)
            }
        }
        if otherServerCount > 0 {
            let otherText = otherServerCount == 1 ? "1 other server" : "\(otherServerCount) other servers"
            if otherBusyCount > 0 {
                parts.append("\(otherText) (\(otherBusyCount) busy)")
            } else {
                parts.append(otherText)
            }
        }
        return parts.joined(separator: " · ")
    }

    private static func stoppedWithOthersSummary(
        prefix: String,
        otherServerCount: Int,
        busyCount: Int
    ) -> String {
        let otherText = otherServerCount == 1 ? "1 other server" : "\(otherServerCount) other servers"
        if busyCount > 0 {
            return "\(prefix) · \(otherText) (\(busyCount) busy)"
        }
        return "\(prefix) · \(otherText)"
    }
}

/// Fetches running kernels and recent executions, runs kernel control actions,
/// stops other local Ganymede servers, and tracks background LaunchAgent status
/// for the Mac menu bar (#924, #953, #1091).
@MainActor
@Observable
final class MenuBarController {
    typealias KernelFetcher = @Sendable ([ServerEndpoint]) async throws -> [MenuBarKernel]
    typealias ExecutionFetcher = @Sendable ([ServerEndpoint]) async throws -> MenuBarExecutionsResult
    typealias ActionPerformer = @Sendable (URLRequest) async throws -> Void
    typealias HTTPTransport = @Sendable (URLRequest) async throws -> (Data, Int)
    typealias SignalPerformer = @Sendable (Int32) throws -> Void
    typealias SocketVerifier = @Sendable (Int32, Int, String) -> Bool
    typealias StatusFetcher = @Sendable ([ServerEndpoint]) async -> MenuBarLiveServerStatus?

    struct HTTPFailure: LocalizedError, Equatable {
        let statusCode: Int
        let message: String?

        var errorDescription: String? {
            if let message, !message.isEmpty {
                return "HTTP \(statusCode): \(message)"
            }
            return "HTTP \(statusCode)"
        }
    }

    struct SignalFailure: LocalizedError, Equatable {
        let message: String
        var errorDescription: String? { message }
    }

    nonisolated static let defaultExecutionsLimit = 10

    private(set) var backgroundStatus: SMAppService.Status
    private(set) var kernels: [MenuBarKernel] = []
    private(set) var kernelsError: String?
    private(set) var actionError: String?
    private(set) var executions: [MenuBarExecution]?
    private(set) var executionsError: String?
    private(set) var primaryServer: MenuBarDiscoveredServer?
    private(set) var primaryServerStatus: MenuBarLiveServerStatus?
    private(set) var otherServers: [MenuBarServerInstance] = []

    @ObservationIgnored private let service: any BackgroundServerService
    @ObservationIgnored private let fetchKernels: KernelFetcher
    @ObservationIgnored private let fetchExecutions: ExecutionFetcher
    @ObservationIgnored private let fetchStatus: StatusFetcher
    @ObservationIgnored private let performAction: ActionPerformer
    @ObservationIgnored private let sendSignal: SignalPerformer
    @ObservationIgnored private let verifyListening: SocketVerifier
    @ObservationIgnored private let embeddedBridge: (any EmbeddedKernelBridgeClientProtocol)?
    @ObservationIgnored private var poller: Task<Void, Never>?
    @ObservationIgnored private var endpointsProvider: () -> [ServerEndpoint] = { [] }

    init(
        service: any BackgroundServerService = DisabledBackgroundServerService.defaultService(),
        fetchKernels: @escaping KernelFetcher = { endpoints in
            try await MenuBarController.loadKernels(from: endpoints)
        },
        fetchExecutions: @escaping ExecutionFetcher = { endpoints in
            try await MenuBarController.loadExecutions(
                from: endpoints, limit: MenuBarController.defaultExecutionsLimit
            )
        },
        fetchStatus: @escaping StatusFetcher = { endpoints in
            await MenuBarController.loadServerStatus(from: endpoints)
        },
        performAction: @escaping ActionPerformer = { try await MenuBarController.sendAction($0) },
        sendSignal: @escaping SignalPerformer = { try MenuBarController.terminateProcess($0) },
        verifyListening: @escaping SocketVerifier = { pid, port, host in
            SystemThisMacProbe(bundledTool: nil).isListening(pid: pid, port: port, host: host)
        },
        embeddedBridge: (any EmbeddedKernelBridgeClientProtocol)? = nil
    ) {
        self.service = service
        self.fetchKernels = fetchKernels
        self.fetchExecutions = fetchExecutions
        self.fetchStatus = fetchStatus
        self.performAction = performAction
        self.sendSignal = sendSignal
        self.verifyListening = verifyListening
        self.embeddedBridge = embeddedBridge
        backgroundStatus = service.status
    }

    /// Starts periodic polling so the menu bar reflects kernel, execution,
    /// and LaunchAgent changes even when no window is open.
    func start(
        interval: Duration = .seconds(5),
        endpoints: @escaping () -> [ServerEndpoint]
    ) {
        endpointsProvider = endpoints
        poller?.cancel()
        poller = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.refresh(endpoints: self.endpointsProvider())
                try? await Task.sleep(for: interval)
            }
        }
    }

    func stop() {
        poller?.cancel()
        poller = nil
    }

    /// Re-reads the LaunchAgent registration status immediately.
    func refreshBackgroundStatus() {
        backgroundStatus = service.status
    }

    /// Refreshes LaunchAgent status, running kernels, recent executions, and
    /// optional live `/api/status` metadata from `endpoints`.
    func refresh(endpoints: [ServerEndpoint]) async {
        backgroundStatus = service.status
        guard !endpoints.isEmpty else {
            kernels = []
            kernelsError = nil
            executions = nil
            executionsError = nil
            primaryServerStatus = nil
            return
        }
        do {
            kernels = try await fetchKernels(endpoints)
            kernelsError = nil
        } catch {
            if !Task.isCancelled {
                kernels = []
                kernelsError = error.localizedDescription
            }
        }
        do {
            switch try await fetchExecutions(endpoints) {
            case .unsupported:
                executions = nil
                executionsError = nil
            case .loaded(let records):
                executions = records
                executionsError = nil
            }
        } catch {
            if !Task.isCancelled {
                executions = nil
                executionsError = error.localizedDescription
            }
        }
        guard !Task.isCancelled else { return }
        let status = await fetchStatus(endpoints)
        if !Task.isCancelled {
            primaryServerStatus = status
        }
    }

    /// Refreshes primary background server kernels/executions, each discovered
    /// **Other Server**'s kernel list independently, and (when `Ganymede.app` is
    /// running and has ≥ 1 non-in-app kernel) `Ganymede App (Embedded)` over the
    /// authenticated App Group bridge (#1091, #1093).
    func refresh(
        discovery: MenuBarDiscoveryResult,
        includeEmbedded: Bool = false
    ) async {
        backgroundStatus = service.status
        primaryServer = discovery.primaryBackground

        if let primary = discovery.primaryBackground {
            await refresh(endpoints: [primary.endpoint])
        } else {
            kernels = []
            kernelsError = nil
            executions = nil
            executionsError = nil
            primaryServerStatus = nil
        }

        var refreshedOthers: [MenuBarServerInstance] = []
        refreshedOthers.reserveCapacity(discovery.otherServers.count + (includeEmbedded ? 1 : 0))
        for server in discovery.otherServers {
            if Task.isCancelled { return }
            do {
                let serverKernels = try await fetchKernels([server.endpoint])
                if Task.isCancelled { return }
                refreshedOthers.append(MenuBarServerInstance(
                    server: server,
                    kernels: serverKernels,
                    kernelsError: nil,
                    canStop: true
                ))
            } catch {
                if Task.isCancelled { return }
                refreshedOthers.append(MenuBarServerInstance(
                    server: server,
                    kernels: [],
                    kernelsError: error.localizedDescription,
                    canStop: true
                ))
            }
        }
        if includeEmbedded, let embeddedBridge {
            if let payload = await embeddedBridge.fetchEmbedded(),
               !Task.isCancelled,
               let instance = Self.embeddedServerInstance(from: payload)
            {
                refreshedOthers.append(instance)
            }
        }
        guard !Task.isCancelled else { return }
        otherServers = refreshedOthers
    }

    /// Converts an `EmbeddedBridgeListPayload` into an **Other Servers**
    /// entry only when at least one non-in-app OS kernel is running (#1093).
    nonisolated static func embeddedServerInstance(
        from payload: EmbeddedBridgeListPayload
    ) -> MenuBarServerInstance? {
        let kernels = payload.kernels.map { $0.toMenuBarKernel() }
        guard !kernels.isEmpty else { return nil }
        let server = MenuBarDiscoveredServer(
            pid: payload.pid,
            url: URL(string: "http://127.0.0.1/")!,
            token: "",
            root: URL(fileURLWithPath: payload.rootDir, isDirectory: true),
            version: payload.version ?? "",
            role: "embedded",
            kind: .embeddedApp,
            isVerifiedBundled: true,
            isVersionMismatched: false,
            openHTMLURL: nil
        )
        return MenuBarServerInstance(
            server: server,
            kernels: kernels,
            kernelsError: nil,
            canStop: false
        )
    }

    /// Refreshes using the configured endpoint provider.
    func refreshNow() {
        Task { [weak self] in
            guard let self else { return }
            await self.refresh(endpoints: self.endpointsProvider())
        }
    }

    /// Sends Interrupt, Restart, or Shut Down for `kernel`, refreshes the
    /// owning server's state immediately on success (updating the matching
    /// **Other Server** entry without overwriting primary state when acting on
    /// an Other Server kernel), and surfaces any error in `actionError` without
    /// dropping it (#953, #1091).
    func perform(_ action: MenuBarKernelAction, on kernel: MenuBarKernel) async {
        if kernel.isEmbeddedBridge {
            guard let embeddedBridge else {
                actionError = "\(action.failurePrefix) \(kernel.displayTitle): embedded server bridge unavailable."
                return
            }
            do {
                try await embeddedBridge.perform(action, kernelID: kernel.id)
                actionError = nil
                await refreshEmbeddedServerAfterAction(using: embeddedBridge)
            } catch {
                actionError = "\(action.failurePrefix) \(kernel.displayTitle): \(error.localizedDescription)"
            }
            return
        }

        let fallbackEndpoint = endpointsProvider().first ?? primaryServer?.endpoint
        guard let endpoint = kernel.endpoint ?? fallbackEndpoint else {
            actionError = "\(action.failurePrefix) \(kernel.displayTitle): no active server."
            return
        }
        // Capture whether this action targeted an Other Server or the primary
        // server before awaiting `performAction` so a concurrent discovery poll
        // removing that server cannot cause the post-action refresh to hit a
        // dead endpoint or clobber primary state.
        let targetOtherID = otherServers.first(where: { $0.server.endpoint == endpoint })?.id
        let targetedPrimary = (targetOtherID == nil && primaryServer?.endpoint == endpoint)
        do {
            let request = try MenuBarKernelAction.request(
                for: action, kernelID: kernel.id, on: endpoint
            )
            try await performAction(request)
            actionError = nil
            await refreshAfterKernelAction(
                for: endpoint, targetOtherID: targetOtherID, targetedPrimary: targetedPrimary
            )
        } catch {
            actionError = "\(action.failurePrefix) \(kernel.displayTitle): \(error.localizedDescription)"
        }
    }

    private func refreshEmbeddedServerAfterAction(
        using bridge: any EmbeddedKernelBridgeClientProtocol
    ) async {
        guard otherServers.contains(where: { $0.server.kind == .embeddedApp }) else { return }
        let payload = await bridge.fetchEmbedded()
        guard !Task.isCancelled else { return }
        let updated = payload.flatMap(Self.embeddedServerInstance(from:))
        guard let index = otherServers.firstIndex(where: { $0.server.kind == .embeddedApp }) else {
            return
        }
        if let updated {
            otherServers[index] = updated
        } else {
            otherServers.remove(at: index)
        }
    }

    private func refreshAfterKernelAction(
        for endpoint: ServerEndpoint, targetOtherID: String?, targetedPrimary: Bool
    ) async {
        if let targetOtherID {
            guard otherServers.contains(where: { $0.id == targetOtherID }) else { return }
            do {
                let updatedKernels = try await fetchKernels([endpoint])
                guard !Task.isCancelled else { return }
                if let currentIndex = otherServers.firstIndex(where: { $0.id == targetOtherID }) {
                    otherServers[currentIndex].kernels = updatedKernels
                    otherServers[currentIndex].kernelsError = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                if let currentIndex = otherServers.firstIndex(where: { $0.id == targetOtherID }) {
                    otherServers[currentIndex].kernels = []
                    otherServers[currentIndex].kernelsError = error.localizedDescription
                }
            }
            return
        }

        let configured = endpointsProvider()
        if !configured.isEmpty {
            await refresh(endpoints: configured)
        } else if let primary = primaryServer {
            await refresh(endpoints: [primary.endpoint])
        } else if targetedPrimary {
            return
        } else {
            await refresh(endpoints: [endpoint])
        }
    }

    /// Sends `SIGTERM` to a standalone local Ganymede server process (used for
    /// **Stop Server** on **Other Servers** after confirmation when kernels are
    /// running, #1091). Refuses `.primaryBackground` (which must be stopped via
    /// `SMAppService` so `launchd` does not respawn it) and re-verifies that
    /// `server.pid` still owns the expected loopback listening socket right
    /// before signaling so a recycled PID can never be signaled.
    func stopServer(
        _ server: MenuBarDiscoveredServer,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) async {
        let title = server.menuTitle(homeDirectory: homeDirectory)
        guard server.kind != .primaryBackground else {
            actionError = "Couldn’t stop \(title): stop the background server via LaunchAgent controls."
            return
        }
        guard server.kind != .embeddedApp else {
            actionError = "Couldn’t stop \(title): use Quit Ganymede to quit the app."
            return
        }
        guard server.pid > 0,
              let port = server.port,
              let host = server.url.host,
              ThisMacServer.isTrustedAddress(host)
        else {
            actionError = "Couldn’t stop \(title): invalid server target."
            return
        }
        // Re-verify right before signaling in case the server exited while the
        // confirmation dialog was open and its PID was recycled.
        guard verifyListening(server.pid, port, host) else {
            actionError = nil
            return
        }
        do {
            try sendSignal(server.pid)
            actionError = nil
        } catch {
            actionError = "Couldn’t stop \(title): \(error.localizedDescription)"
        }
    }

    /// Builds a formatted snapshot for the menu bar UI.
    func snapshot(
        backgroundRunning: Bool,
        embeddedRunning: Bool,
        embeddedError: String?,
        mcpMode: MCPMode,
        tailnetShare: Bool,
        tailnetURL: URL?,
        tailnetError: String?,
        otherServers: [MenuBarServerInstance]? = nil
    ) -> MenuBarSnapshot {
        return MenuBarSnapshot.make(
            backgroundStatus: backgroundStatus,
            backgroundRunning: backgroundRunning,
            embeddedRunning: embeddedRunning,
            embeddedError: embeddedError,
            mcpMode: mcpMode,
            tailnetShare: tailnetShare,
            tailnetURL: tailnetURL,
            tailnetError: tailnetError,
            kernels: kernels,
            kernelsError: kernelsError,
            actionError: actionError,
            executions: executions,
            executionsError: executionsError,
            otherServers: otherServers ?? self.otherServers,
            liveServerStatus: primaryServerStatus,
            isUpdateReady: primaryServer?.stale != nil
        )
    }

    /// Queries `GET /api/status` for optional live non-secret server metadata
    /// (`ganymede_version`, `mcp_mode`, `tailscale`; tlockney/ganymede#1059).
    /// Returns `nil` cleanly on non-2xx, invalid JSON, or transport failures so
    /// older servers and transient errors fall back without surfacing an error.
    nonisolated static func loadServerStatus(
        from endpoints: [ServerEndpoint],
        transport: HTTPTransport = { try await MenuBarController.performHTTP($0) }
    ) async -> MenuBarLiveServerStatus? {
        for endpoint in endpoints {
            if Task.isCancelled { return nil }
            do {
                let (data, status) = try await transport(endpoint.request("api/status"))
                if Task.isCancelled { return nil }
                guard (200..<300).contains(status),
                      let parsed = MenuBarLiveServerStatus.parse(json: data)
                else { continue }
                return parsed
            } catch is CancellationError {
                return nil
            } catch {
                if Task.isCancelled { return nil }
                continue
            }
        }
        return nil
    }

    /// Queries `/api/sessions`, `/api/kernels`, and optional `/api/kernelspecs`
    /// across all active local servers, filtering in-app provider kernels and
    /// deduplicating by kernel id (#924, #1091).
    nonisolated static func loadKernels(
        from endpoints: [ServerEndpoint],
        transport: HTTPTransport = { try await MenuBarController.performHTTP($0) }
    ) async throws -> [MenuBarKernel] {
        var combined: [String: MenuBarKernel] = [:]
        var lastError: Error?
        var succeeded = 0

        for endpoint in endpoints {
            do {
                let sessionsData = try await fetchData(endpoint.request("api/sessions"), transport: transport)
                let kernelsData = try? await fetchData(endpoint.request("api/kernels"), transport: transport)
                let kernelspecsData = try? await fetchData(endpoint.request("api/kernelspecs"), transport: transport)
                let parsed = MenuBarSnapshot.parseKernels(
                    sessionsData: sessionsData,
                    kernelsData: kernelsData,
                    kernelspecsData: kernelspecsData,
                    endpoint: endpoint
                )
                for kernel in parsed where combined[kernel.id] == nil {
                    combined[kernel.id] = kernel
                }
                succeeded += 1
            } catch {
                lastError = error
            }
        }

        if succeeded == 0, let lastError {
            throw lastError
        }

        return combined.values.sorted { lhs, rhs in
            let lKey = ((lhs.notebook ?? "").lowercased(), lhs.name.lowercased(), lhs.id)
            let rKey = ((rhs.notebook ?? "").lowercased(), rhs.name.lowercased(), rhs.id)
            return lKey < rKey
        }
    }

    /// Queries `GET /api/executions?limit=<limit>` across active servers (#953).
    /// Returns `.unsupported` when servers return HTTP 404 (predating #1006).
    nonisolated static func loadExecutions(
        from endpoints: [ServerEndpoint],
        limit: Int = defaultExecutionsLimit,
        transport: HTTPTransport = { try await MenuBarController.performHTTP($0) }
    ) async throws -> MenuBarExecutionsResult {
        var combined: [String: MenuBarExecution] = [:]
        var lastError: Error?
        var succeeded = 0
        var unsupportedCount = 0

        for endpoint in endpoints {
            do {
                let request = MenuBarExecution.request(on: endpoint, limit: limit)
                let (data, status) = try await transport(request)
                if status == 404 {
                    unsupportedCount += 1
                    continue
                }
                guard (200..<300).contains(status) else {
                    throw HTTPFailure(statusCode: status, message: errorMessage(in: data))
                }
                let records = try MenuBarExecution.parse(json: data)
                for record in records where combined[record.executionID] == nil {
                    combined[record.executionID] = record
                }
                succeeded += 1
            } catch {
                lastError = error
            }
        }

        if succeeded > 0 {
            let sorted = combined.values.sorted { lhs, rhs in
                if lhs.startedAt != rhs.startedAt {
                    return lhs.startedAt > rhs.startedAt
                }
                return lhs.executionID > rhs.executionID
            }
            return .loaded(Array(sorted.prefix(limit)))
        }
        if unsupportedCount > 0 && lastError == nil {
            return .unsupported
        }
        if let lastError {
            throw lastError
        }
        return .unsupported
    }

    /// Sends a kernel control HTTP request (`interrupt`, `restart`, `shutDown`),
    /// throwing `HTTPFailure` on non-2xx responses.
    nonisolated static func sendAction(_ request: URLRequest) async throws {
        var request = request
        request.timeoutInterval = 5
        let (data, status) = try await performHTTP(request)
        guard (200..<300).contains(status) else {
            throw HTTPFailure(statusCode: status, message: errorMessage(in: data))
        }
    }

    /// Sends `SIGTERM` to a verified local server process (#1091). Treats
    /// `ESRCH` (already exited) as success; throws `SignalFailure` otherwise.
    nonisolated static func terminateProcess(_ pid: Int32) throws {
        guard pid > 0 else {
            throw SignalFailure(message: "Invalid process identifier.")
        }
        if Darwin.kill(pid, SIGTERM) != 0 {
            let code = errno
            if code == ESRCH { return }
            throw SignalFailure(message: String(cString: strerror(code)))
        }
    }

    private nonisolated static func performHTTP(_ request: URLRequest) async throws -> (Data, Int) {
        var request = request
        if request.timeoutInterval <= 0 || request.timeoutInterval == 60 {
            request.timeoutInterval = 3
        }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        return (data, http.statusCode)
    }

    private nonisolated static func fetchData(
        _ request: URLRequest,
        transport: HTTPTransport = { try await MenuBarController.performHTTP($0) }
    ) async throws -> Data {
        let (data, status) = try await transport(request)
        guard (200..<300).contains(status) else {
            throw HTTPFailure(statusCode: status, message: errorMessage(in: data))
        }
        return data
    }

    private nonisolated static func errorMessage(in data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = object["message"] as? String, !message.isEmpty
        else { return nil }
        return message
    }
}
#endif
