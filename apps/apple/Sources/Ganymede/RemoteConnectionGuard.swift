#if os(macOS)
import AppKit
import Foundation

/// Asks before the Mac app ends other devices' work (#1384, #782): quitting
/// stops the app's own server, and turning off tailnet sharing or changing
/// who may connect restarts it, and each disconnects every device using this
/// Mac's notebooks and stops their kernels. The server counts those devices
/// in `/api/status` as `remote_connections`: open WebSockets from other
/// machines, including tailnet devices that reach the app through
/// `tailscale serve` (admitted by their tailnet identity even though the
/// proxy forwards them from loopback; ganymede#1135). A connection from this
/// Mac itself, including one through an SSH port forward, counts as local
/// and isn't counted. A server without the field, a request that fails or is
/// slow, and a count of 0 all mean no prompt: the app goes ahead as before.
enum RemoteConnectionGuard {
    /// What the person is about to do.
    enum Action: Equatable, Sendable {
        case quit
        case turnOffSharing
        case changeLogins

        /// The second line of the prompt.
        var detail: String {
            switch self {
            case .quit: "Quitting disconnects them and stops their kernels."
            case .turnOffSharing: "Turning off sharing disconnects them and stops their kernels."
            case .changeLogins: "Changing who can connect restarts sharing and disconnects them."
            }
        }

        /// The button that goes ahead.
        var proceedTitle: String {
            switch self {
            case .quit: "Quit"
            case .turnOffSharing: "Turn Off"
            case .changeLogins: "Restart"
            }
        }
    }

    /// How long the app waits for the server's answer before it goes ahead
    /// without asking: quitting must not hang on a stuck server.
    static let timeout: TimeInterval = 1

    private struct Status: Decodable {
        let remote_connections: Int?
    }

    /// `remote_connections` from an `/api/status` body; nil when the body
    /// isn't a JSON object, the field is missing (an older server), or it
    /// isn't a non-negative integer (a string, a fraction, a bool, `null`).
    static func remoteConnections(status: Data) -> Int? {
        guard let count = (try? JSONDecoder().decode(Status.self, from: status))?.remote_connections,
              count >= 0
        else { return nil }
        return count
    }

    /// The prompt's first line; nil when nobody else is connected, so there
    /// is nothing to ask.
    static func message(connections: Int) -> String? {
        switch connections {
        case ..<1: nil
        case 1: "1 device is using this Mac’s notebooks."
        default: "\(connections) devices are using this Mac’s notebooks."
        }
    }

    /// Asks the server how many other devices are connected; nil when it
    /// can't say (no server, an old one, an error or the timeout).
    static func fetchConnections(
        from endpoint: ServerEndpoint,
        data: (URLRequest) async throws -> (Data, URLResponse) = { try await URLSession.shared.data(for: $0) }
    ) async -> Int? {
        var request = endpoint.request("api/status")
        request.timeoutInterval = timeout
        guard let (body, response) = try? await data(request),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return remoteConnections(status: body)
    }

    /// What a tailnet settings change would end, nil when it ends nothing
    /// and so needs no question. `setTailnet` restarts the embedded server
    /// when sharing was on and either turns off (also when the list is
    /// emptied) or the login list changes, unless the background server owns
    /// tailnet serving.
    static func tailnetAction(
        wasSharing: Bool, share: Bool, allow: [String], currentAllow: [String],
        backgroundOwnsTailnet: Bool
    ) -> Action? {
        guard wasSharing, !backgroundOwnsTailnet else { return nil }
        if !(share && !allow.isEmpty) { return .turnOffSharing }
        return allow != currentAllow ? .changeLogins : nil
    }

    /// Whether Escape (key code 53) should press Cancel: Return is Cancel's
    /// key, which takes Escape's place in `NSAlert`.
    static func escapeCancels(keyCode: UInt16) -> Bool { keyCode == 53 }

    /// True when `action` may go ahead: nobody else is connected, the app
    /// can't tell, or the person chose to proceed. `fetch` and `ask` are the
    /// server request and the alert; tests replace them.
    @MainActor
    static func confirm(
        _ action: Action, endpoint: ServerEndpoint?,
        fetch: (ServerEndpoint) async -> Int? = { await RemoteConnectionGuard.fetchConnections(from: $0) },
        ask: @MainActor (String, Action) -> Bool = { RemoteConnectionGuard.ask(message: $0, action: $1) }
    ) async -> Bool {
        guard let endpoint,
              let count = await fetch(endpoint),
              let message = message(connections: count)
        else { return true }
        return ask(message, action)
    }

    @MainActor
    static func ask(message: String, action: Action) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = message
        alert.informativeText = action.detail
        let proceed = alert.addButton(withTitle: action.proceedTitle)
        let cancel = alert.addButton(withTitle: "Cancel")
        // This ends other people's work, not only the person's own, so Return
        // cancels: going ahead takes a deliberate click. Giving Cancel Return
        // replaces the Escape NSAlert gave the button titled "Cancel" (a
        // button has one key equivalent), so a key-down monitor, live only
        // while the alert runs, presses Cancel on Escape.
        proceed.keyEquivalent = ""
        proceed.hasDestructiveAction = true
        cancel.keyEquivalent = "\r"
        let monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            guard RemoteConnectionGuard.escapeCancels(keyCode: event.keyCode) else { return event }
            cancel.performClick(nil)
            return nil
        }
        defer { if let monitor { NSEvent.removeMonitor(monitor) } }
        return alert.runModal() == .alertFirstButtonReturn
    }
}

/// Settings > Tailnet's changes that would restart the server, asked about
/// one at a time (#1384). A view holds one.
@MainActor
final class TailnetChangeGate {
    /// True from the status fetch until the answer.
    private(set) var asking = false

    /// Calls `apply` at once when `action` is nil (no question needed).
    /// Otherwise asks through `confirm` and calls `apply` on a yes, unless
    /// `stillSharing` says sharing was turned off meanwhile. A change made
    /// while one is being fetched or asked about is dropped. Returns the
    /// task that asks, for tests to await.
    @discardableResult
    func request(
        _ action: RemoteConnectionGuard.Action?,
        stillSharing: @escaping @MainActor () -> Bool,
        confirm: @escaping @MainActor (RemoteConnectionGuard.Action) async -> Bool,
        apply: @escaping @MainActor () -> Void
    ) -> Task<Void, Never>? {
        guard let action else {
            apply()
            return nil
        }
        guard !asking else { return nil }
        asking = true
        return Task { @MainActor in
            defer { self.asking = false }
            guard await confirm(action), stillSharing() else { return }
            apply()
        }
    }
}
#endif
