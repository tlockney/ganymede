import CoreFoundation
import CryptoKit
import Foundation
import Observation

/// What kind of Jupyter-API server a connected machine is running (#706):
/// - `.ganymede`: Ganymede server (exposes `/api/collaboration/rooms` or
///   `/api/notebooks/run`).
/// - `.jupyter`: standard `jupyter_server` (with or without extensions like
///   `jupyter-collaboration` or `jupyter-resource-usage`).
/// - `.unknown`: could not be determined (network error, auth error, redirect,
///   cancellation, or unexpected response shape).
enum ServerKind: String, Equatable, Hashable, Sendable {
    case ganymede
    case jupyter
    case unknown

    /// Human-readable server kind label shown in Settings › Remotes, or nil
    /// when indeterminate.
    var displayName: String? {
        switch self {
        case .ganymede: "Ganymede"
        case .jupyter: "Jupyter Server"
        case .unknown: nil
        }
    }
}

/// Capabilities detected for an HTTP Jupyter or Ganymede server (#706).
///
/// Mirrors `src/lib/server-capabilities.ts`. Each feature flag is tri-state:
/// - `true`: endpoint confirmed present and answering with expected shape.
/// - `false`: endpoint confirmed absent (HTTP 404, 405 where GET is supported,
///   or 501).
/// - `nil`: indeterminate (not probed, network error, 5xx, 401/403, redirect,
///   unexpected body shape, or cancelled).
struct ServerCapabilities: Equatable, Hashable, Sendable {
    var serverKind: ServerKind
    /// `GET api/collaboration/rooms` (Ganymede rooms list / Journals tab, ganymede#893).
    var roomsList: Bool?
    /// Document rooms (`jupyter-collaboration` / Ganymede collab).
    var collaboration: Bool?
    /// Resource usage metrics (`jupyter-resource-usage` / Ganymede `api/metrics/v1`).
    var resourceUsage: Bool?

    static let unknown = ServerCapabilities(
        serverKind: .unknown,
        roomsList: nil,
        collaboration: nil,
        resourceUsage: nil
    )

    /// Per-request timeout for lightweight capability probes.
    static let probeTimeoutSeconds: TimeInterval = 5
    /// Hard response-body cap so an adversarial or misbehaving server cannot
    /// exhaust memory during probing.
    static let maxResponseBytes = 1_048_576

    typealias Send = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    // MARK: - Presentation

    /// Short server-kind badge for the remotes list and editor ("Ganymede" or
    /// "Jupyter Server"), or nil when unknown.
    var kindBadge: String? {
        serverKind.displayName
    }

    /// Compact limitation note for a remote's row in Settings › Remotes.
    /// Quiet (`nil`) for a full Ganymede server or an unknown server.
    var rowNote: String? {
        guard serverKind != .unknown else { return nil }
        if collaboration == false && roomsList == false {
            return "Live editing and journals aren’t available; notebooks save directly."
        }
        if collaboration == false {
            return "Live editing isn’t available; notebooks save directly."
        }
        if roomsList == false {
            return "Journals aren’t available on this server."
        }
        if resourceUsage == false {
            return "Kernel memory usage isn’t available on this server."
        }
        return nil
    }

    /// One detected capability row in `RemoteEditor`.
    struct CapabilityRow: Equatable, Identifiable, Sendable {
        var id: String
        var title: String
        var value: String
        var available: Bool
    }

    /// Individual detected capability rows for `RemoteEditor`, omitting any
    /// indeterminate (`nil`) capabilities and returning empty when the server
    /// kind itself could not be identified (`.unknown`).
    var detailRows: [CapabilityRow] {
        guard serverKind != .unknown else { return [] }
        var rows: [CapabilityRow] = []
        if let collaboration {
            rows.append(CapabilityRow(
                id: "collaboration",
                title: "Live editing",
                value: collaboration ? "Available" : "Not available",
                available: collaboration
            ))
        }
        if let roomsList {
            rows.append(CapabilityRow(
                id: "journals",
                title: "Journals",
                value: roomsList ? "Available" : "Not available",
                available: roomsList
            ))
        }
        if let resourceUsage {
            rows.append(CapabilityRow(
                id: "resourceUsage",
                title: "Kernel usage",
                value: resourceUsage ? "Available" : "Not available",
                available: resourceUsage
            ))
        }
        return rows
    }

    /// Explanatory note shown below capability rows in `RemoteEditor` when one
    /// or more features are unavailable on an identified server.
    var detailNote: String? {
        guard serverKind != .unknown else { return nil }
        if collaboration == false && roomsList == false {
            return "Live editing needs jupyter-collaboration; notebooks open and save directly. "
                + "Journals aren’t available on this server."
        }
        if collaboration == false {
            return "Live editing needs jupyter-collaboration; notebooks open and save directly."
        }
        if roomsList == false {
            return "Journals aren’t available on this server."
        }
        if resourceUsage == false {
            return "Kernel memory usage isn’t reported because jupyter-resource-usage isn’t installed on this server."
        }
        return nil
    }

    // MARK: - Probe helpers

    /// Whether `url` points at a connected machine mount (`/machines/{id}/`).
    /// The machine mount's allowlist does not forward `/api/metrics/v1`, so
    /// probing it there would always return 404 and is skipped.
    static func isMountedBaseURL(_ url: URL) -> Bool {
        let path = url.path
        guard path.hasPrefix("/machines/") else { return false }
        var rest = path.dropFirst("/machines/".count)
        if rest.hasSuffix("/") {
            rest = rest.dropLast()
        }
        guard !rest.contains("/") else { return false }
        return Place.isValidMachineID(String(rest))
    }

    /// Only http(s) URLs with a non-empty host are ever probed.
    static func isAllowedEndpoint(_ endpoint: ServerEndpoint) -> Bool {
        guard let scheme = endpoint.base.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = endpoint.base.host, !host.isEmpty
        else { return false }
        return true
    }

    /// Builds a read-only GET probe request preserving custom base paths,
    /// `Authorization: token` auth (when present), `Ganymede-Client`, short
    /// timeout, and disabled cookies/caching.
    static func makeRequest(for endpoint: ServerEndpoint, path: String) -> URLRequest {
        var request = endpoint.request(path, method: "GET")
        request.timeoutInterval = probeTimeoutSeconds
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.httpShouldHandleCookies = false
        return request
    }

    private static func isUnsupportedStatus(_ status: Int) -> Bool {
        status == 404 || status == 405 || status == 501
    }

    private static func isJSONNumber(_ value: Any?) -> Bool {
        guard let number = value as? NSNumber else { return false }
        return CFGetTypeID(number) != CFBooleanGetTypeID()
    }

    private static func safeGet(
        endpoint: ServerEndpoint,
        path: String,
        send: Send
    ) async -> (status: Int, body: Data)? {
        guard !Task.isCancelled else { return nil }
        let request = makeRequest(for: endpoint, path: path)
        do {
            let (data, response) = try await send(request)
            guard !Task.isCancelled, let http = response as? HTTPURLResponse else { return nil }
            return (http.statusCode, data)
        } catch {
            return nil
        }
    }

    private static func probeRoomsList(endpoint: ServerEndpoint, send: Send) async -> Bool? {
        guard let response = await safeGet(endpoint: endpoint, path: "api/collaboration/rooms", send: send) else {
            return nil
        }
        if response.status == 404, FileSourceError.isNotMounted(body: response.body) {
            return nil
        }
        if isUnsupportedStatus(response.status) { return false }
        guard (200..<300).contains(response.status) else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              object["rooms"] is [Any]
        else { return nil }
        return true
    }

    private static func probeResourceUsage(endpoint: ServerEndpoint, send: Send) async -> Bool? {
        guard let response = await safeGet(endpoint: endpoint, path: "api/metrics/v1", send: send) else {
            return nil
        }
        if isUnsupportedStatus(response.status) { return false }
        guard (200..<300).contains(response.status) else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: response.body) as? [String: Any],
              isJSONNumber(object["rss"])
        else { return nil }
        return true
    }

    /// Read-only probe for a PUT/POST-only route (`api/collaboration/session/_probe`
    /// or `api/notebooks/run`): both Axum (Ganymede) and Tornado (`jupyter_server`)
    /// answer `405 Method Not Allowed` when the route exists and `404 Not Found`
    /// when it is not registered, without creating sessions or running code.
    private static func probeMethodRoute(
        endpoint: ServerEndpoint,
        path: String,
        send: Send
    ) async -> Bool? {
        guard let response = await safeGet(endpoint: endpoint, path: path, send: send) else {
            return nil
        }
        // Neither PUT-only `/api/collaboration/session/...` nor POST-only
        // `/api/notebooks/run` legitimately answers 2xx to GET; treat 2xx (such as
        // an SPA HTML fallback) or 3xx redirects as indeterminate (`nil`).
        if response.status == 405 { return true }
        if response.status == 404, FileSourceError.isNotMounted(body: response.body) {
            return nil
        }
        if response.status == 404 || response.status == 501 { return false }
        return nil
    }

    /// Lightweight, read-only, non-throwing probe for what an HTTP Jupyter or
    /// Ganymede server supports (#706).
    ///
    /// On a current Ganymede server this issues only `GET api/collaboration/rooms`
    /// (plus `GET api/metrics/v1` when not behind a machine mount) with zero 404s.
    /// Only when `api/collaboration/rooms` is missing does it probe
    /// `GET api/collaboration/session/_probe` (expecting 405 when
    /// `jupyter-collaboration` is installed, 404 when absent) and, if collaboration
    /// is present, `GET api/notebooks/run` (405 on older Ganymede, 404 on
    /// `jupyter_server` + `jupyter-collaboration`).
    static func probe(
        endpoint: ServerEndpoint,
        mounted: Bool? = nil,
        send: Send = ServerCapabilities.defaultSend
    ) async -> ServerCapabilities {
        guard !Task.isCancelled, isAllowedEndpoint(endpoint) else { return .unknown }
        let isMounted = mounted ?? isMountedBaseURL(endpoint.base)

        async let roomsListTask = probeRoomsList(endpoint: endpoint, send: send)
        async let resourceUsageTask: Bool? = isMounted
            ? nil
            : probeResourceUsage(endpoint: endpoint, send: send)

        let (roomsList, resourceUsage) = await (roomsListTask, resourceUsageTask)
        guard !Task.isCancelled else { return .unknown }

        if roomsList == true {
            return ServerCapabilities(
                serverKind: .ganymede,
                roomsList: true,
                collaboration: true,
                resourceUsage: resourceUsage
            )
        }

        if roomsList == nil {
            return ServerCapabilities(
                serverKind: .unknown,
                roomsList: nil,
                collaboration: nil,
                resourceUsage: resourceUsage
            )
        }

        // `roomsList == false`: either stock `jupyter_server` (with or without
        // `jupyter-collaboration`) or an older Ganymede predating ganymede#893.
        let collaboration = await probeMethodRoute(
            endpoint: endpoint,
            path: "api/collaboration/session/_probe",
            send: send
        )
        guard !Task.isCancelled else { return .unknown }

        if collaboration == false {
            return ServerCapabilities(
                serverKind: .jupyter,
                roomsList: false,
                collaboration: false,
                resourceUsage: resourceUsage
            )
        }

        if collaboration == true {
            let hasRunRoute = await probeMethodRoute(
                endpoint: endpoint,
                path: "api/notebooks/run",
                send: send
            )
            guard !Task.isCancelled else { return .unknown }
            let kind: ServerKind = switch hasRunRoute {
            case true?: .ganymede
            case false?: .jupyter
            case nil: .unknown
            }
            return ServerCapabilities(
                serverKind: kind,
                roomsList: false,
                collaboration: true,
                resourceUsage: resourceUsage
            )
        }

        return ServerCapabilities(
            serverKind: .unknown,
            roomsList: false,
            collaboration: nil,
            resourceUsage: resourceUsage
        )
    }

    /// Probes `endpoint` directly; if Apple App Transport Security blocks a
    /// plain-HTTP remote (for example a Tailscale `100.x.y.z` address on iOS)
    /// and `fallbackMounted` is available, falls back through the app's local
    /// loopback machine mount (`/machines/{id}/`).
    static func probe(
        endpoint: ServerEndpoint,
        fallbackMounted: ServerEndpoint?,
        send: @escaping Send = ServerCapabilities.defaultSend
    ) async -> ServerCapabilities {
        let tracker = ATSTracker()
        let direct = await probe(endpoint: endpoint) { request in
            do {
                return try await send(request)
            } catch let error as URLError where error.code == .appTransportSecurityRequiresSecureConnection {
                tracker.markBlocked()
                throw error
            }
        }
        if direct == .unknown, tracker.wasBlocked, let fallbackMounted, !Task.isCancelled {
            return await probe(endpoint: fallbackMounted, mounted: true, send: send)
        }
        return direct
    }

    // MARK: - Hardened HTTP transport

    /// Ephemeral session configuration used for capability probes: no persistent
    /// cookies, no URL cache, and tight timeouts.
    static func makeSessionConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = probeTimeoutSeconds
        config.timeoutIntervalForResource = probeTimeoutSeconds * 2
        return config
    }

    private static let defaultSession = URLSession(configuration: makeSessionConfiguration())

    /// Default probe transport: blocks all HTTP redirects (preventing SSRF
    /// redirects, cross-origin `Authorization: token` leakage, and login-page
    /// 200 HTML masking 3xx auth redirects) and enforces `maxResponseBytes`.
    static let defaultSend: Send = { request in
        try await send(request, using: defaultSession, maxBytes: maxResponseBytes)
    }

    static func send(
        _ request: URLRequest,
        using session: URLSession,
        maxBytes: Int = maxResponseBytes
    ) async throws -> (Data, URLResponse) {
        if Task.isCancelled {
            throw CancellationError()
        }
        let delegate = ProbeTaskDelegate(maxBytes: maxBytes)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = session.dataTask(with: request)
                task.delegate = delegate
                if delegate.attach(task: task, continuation: continuation) {
                    task.resume()
                } else {
                    task.delegate = nil
                    task.cancel()
                    continuation.resume(throwing: CancellationError())
                }
            }
        } onCancel: {
            delegate.cancel()
        }
    }
}

private final class ATSTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var blocked = false

    func markBlocked() {
        lock.withLock { blocked = true }
    }

    var wasBlocked: Bool {
        lock.withLock { blocked }
    }
}

/// Per-task `URLSessionDataDelegate` for capability probes:
/// - Refuses every HTTP redirect (`completionHandler(nil)`) so the caller sees
///   the raw 3xx status and never follows cross-origin or loopback redirects
///   with `Authorization: token`.
/// - Caps response bodies at `maxBytes` to avoid unbounded memory allocation.
private final class ProbeTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxBytes: Int
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?
    private var response: URLResponse?
    private var data = Data()
    private var tooLarge = false
    private var redirectBlocked = false
    private var cancelledEarly = false
    private var completed = false

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    func attach(
        task: URLSessionDataTask,
        continuation: CheckedContinuation<(Data, URLResponse), Error>
    ) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelledEarly {
            completed = true
            return false
        }
        self.task = task
        self.continuation = continuation
        return true
    }

    func cancel() {
        lock.lock()
        cancelledEarly = true
        let activeTask = task
        lock.unlock()
        activeTask?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        // Never follow redirects during capability probes: prevents SSRF
        // redirects, credential forwarding, and login-page 200 HTML masking 3xx.
        // Record the raw 3xx response and cancel so we don't read a redirect body.
        lock.lock()
        self.response = response
        self.redirectBlocked = true
        lock.unlock()
        completionHandler(nil)
        task.cancel()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        var declared = response.expectedContentLength
        if let http = response as? HTTPURLResponse,
           let header = http.value(forHTTPHeaderField: "Content-Length"),
           let parsed = Int64(header.trimmingCharacters(in: .whitespaces)) {
            declared = max(declared, parsed)
        }
        if declared > Int64(maxBytes) {
            lock.lock()
            tooLarge = true
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        lock.lock()
        self.response = response
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        var exceeded = false
        lock.lock()
        if !tooLarge, !completed {
            if chunk.count > maxBytes || data.count > maxBytes - chunk.count {
                tooLarge = true
                data.removeAll(keepingCapacity: false)
                exceeded = true
            } else {
                data.append(chunk)
            }
        }
        lock.unlock()
        if exceeded {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let cont: CheckedContinuation<(Data, URLResponse), Error>?
        let outcome: Result<(Data, URLResponse), Error>
        lock.lock()
        guard !completed else {
            lock.unlock()
            return
        }
        completed = true
        self.task = nil
        cont = self.continuation
        self.continuation = nil
        let receivedData = self.data
        let receivedResponse = self.response ?? task.response
        let exceeded = self.tooLarge
        let blockedRedirect = self.redirectBlocked
        lock.unlock()

        if blockedRedirect, let receivedResponse {
            outcome = .success((Data(), receivedResponse))
        } else if exceeded {
            outcome = .failure(URLError(.dataLengthExceedsMaximum))
        } else if let error {
            outcome = .failure(error)
        } else if let receivedResponse {
            outcome = .success((receivedData, receivedResponse))
        } else {
            outcome = .failure(URLError(.badServerResponse))
        }
        cont?.resume(with: outcome)
    }
}

// MARK: - Remote capabilities store

/// Probe target for one connected machine remote (#706).
struct RemoteProbeTarget: Equatable, Sendable {
    var endpoint: ServerEndpoint
    var fallbackMounted: ServerEndpoint?
    /// How the remote signs in. A password remote is probed through the
    /// app's own mount (`endpoint` is then `/machines/{id}/`, which doesn't
    /// name the remote's server or its password), so the kind and the
    /// remote's URL are part of what a cached result is for.
    var signIn: Remote.SignIn = .token
    var serverURL = ""
    /// A digest of a password remote's password (`digest(of:)`), empty for
    /// any other: the mount's endpoint doesn't change when the password
    /// does, but what the server answers to may.
    var secretDigest = ""

    /// What a cached result is for: the same endpoint, sign-in kind, URL
    /// and password. A change to any of them drops it.
    struct Key: Equatable, Sendable {
        var endpoint: ServerEndpoint
        var signIn: Remote.SignIn
        var serverURL: String
        var secretDigest: String
    }

    var key: Key { Key(endpoint: endpoint, signIn: signIn, serverURL: serverURL, secretDigest: secretDigest) }

    /// The first 16 hex digits of the secret's SHA-256: enough to tell one
    /// password from another, and not the password. Empty for no secret.
    static func digest(of secret: String) -> String {
        guard !secret.isEmpty else { return "" }
        return SHA256.hash(data: Data(secret.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    /// The target for `remote`: `direct` with `mount` as the fallback for
    /// plain HTTP that ATS blocks. A password remote can't be probed
    /// directly, since only the app's own server signs in with the
    /// password, so it is probed through `mount`, and not at all (nil)
    /// while there is none (#706).
    static func target(
        for remote: Remote?, direct: ServerEndpoint, mount: ServerEndpoint?, secret: String = ""
    ) -> RemoteProbeTarget? {
        guard let remote, remote.usesPassword else {
            return RemoteProbeTarget(endpoint: direct, fallbackMounted: mount)
        }
        guard let mount else { return nil }
        return RemoteProbeTarget(
            endpoint: mount, fallbackMounted: nil, signIn: .password, serverURL: remote.serverURL,
            secretDigest: digest(of: secret))
    }
}

/// Live capability-probe state for one remote in Settings › Remotes (#706).
enum RemoteCapabilityState: Equatable, Sendable {
    case probing
    case detected(ServerCapabilities)

    var capabilities: ServerCapabilities? {
        if case .detected(let caps) = self { return caps }
        return nil
    }
}

/// Caches detected server capabilities per remote ID, keyed by active
/// `ServerEndpoint` so URL/token/tunnel changes immediately drop stale entries
/// and cancel in-flight probes (#706).
@MainActor
@Observable
final class RemoteCapabilitiesStore {
    typealias Probe = @Sendable (RemoteProbeTarget) async -> ServerCapabilities

    private struct Entry: Equatable {
        var target: RemoteProbeTarget
        var state: RemoteCapabilityState
    }

    private var entries: [UUID: Entry] = [:]
    @ObservationIgnored private var tasks: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var generations: [UUID: Int] = [:]
    @ObservationIgnored private let probe: Probe

    init(probe: @escaping Probe = { target in
        await ServerCapabilities.probe(
            endpoint: target.endpoint,
            fallbackMounted: target.fallbackMounted
        )
    }) {
        self.probe = probe
    }

    /// Current state for `id`, optionally gated on matching `endpoint` so
    /// edited URLs/tokens never bleed stale capabilities.
    func state(for id: UUID, matching endpoint: ServerEndpoint? = nil) -> RemoteCapabilityState? {
        guard let entry = entries[id] else { return nil }
        if let endpoint, entry.target.endpoint != endpoint { return nil }
        return entry.state
    }

    /// Current state for `id`, only if it was probed for `target`'s endpoint,
    /// sign-in kind and URL.
    func state(for id: UUID, matching target: RemoteProbeTarget) -> RemoteCapabilityState? {
        guard let entry = entries[id], entry.target.key == target.key else { return nil }
        return entry.state
    }

    /// Detected capabilities for `id` probed for `target`, or nil.
    func capabilities(for id: UUID, matching target: RemoteProbeTarget) -> ServerCapabilities? {
        state(for: id, matching: target)?.capabilities
    }

    /// Detected capabilities for `id`, or nil while probing or not yet probed.
    func capabilities(for id: UUID, matching endpoint: ServerEndpoint? = nil) -> ServerCapabilities? {
        state(for: id, matching: endpoint)?.capabilities
    }

    /// Synchronizes cached entries against the current map of remote targets.
    /// - Removes entries and cancels probes for removed or disconnected remotes.
    /// - Clears stale entries and cancels in-flight probes when a remote's
    ///   endpoint (URL, base path, token, or SSH tunnel port) changes.
    /// - When `startProbing` is true, starts probing any target without a result
    ///   yet or whose previous probe was indeterminate (`.unknown`).
    func sync(targets: [UUID: RemoteProbeTarget], startProbing: Bool = false) {
        let removedIDs = Set(entries.keys).union(tasks.keys).subtracting(targets.keys)
        for id in removedIDs {
            cancel(id)
            entries[id] = nil
        }

        for (id, target) in targets {
            if var existing = entries[id] {
                if existing.target.key != target.key {
                    cancel(id)
                    entries[id] = nil
                } else {
                    if existing.target.fallbackMounted != target.fallbackMounted {
                        existing.target.fallbackMounted = target.fallbackMounted
                        entries[id] = existing
                    }
                    if startProbing,
                       tasks[id] == nil,
                       existing.state.capabilities?.serverKind == .unknown {
                        startProbe(id: id, target: target)
                    }
                    continue
                }
            }
            if startProbing {
                startProbe(id: id, target: target)
            }
        }
    }

    /// Forces a fresh probe for `id` against `target`, cancelling any in-flight
    /// probe for that remote.
    func refresh(id: UUID, target: RemoteProbeTarget) {
        cancel(id)
        startProbe(id: id, target: target)
    }

    /// Records a capability result already obtained (for example from
    /// `RemoteEditor`'s Check Server button), cancelling any in-flight probe.
    func record(_ capabilities: ServerCapabilities, for id: UUID, target: RemoteProbeTarget) {
        cancel(id)
        entries[id] = Entry(target: target, state: .detected(capabilities))
    }

    /// Cancels all in-flight probe tasks.
    func cancelAll() {
        for id in Array(tasks.keys) {
            cancel(id)
        }
    }

    private func cancel(_ id: UUID) {
        generations[id, default: 0] += 1
        tasks[id]?.cancel()
        tasks[id] = nil
        if entries[id]?.state == .probing {
            entries[id] = nil
        }
    }

    /// Current target recorded for `id`, if any (internal for tests).
    func target(for id: UUID) -> RemoteProbeTarget? {
        entries[id]?.target
    }

    private func startProbe(id: UUID, target: RemoteProbeTarget) {
        generations[id, default: 0] += 1
        let generation = generations[id, default: 0]
        tasks[id]?.cancel()
        entries[id] = Entry(target: target, state: .probing)
        let runProbe = probe
        tasks[id] = Task { @MainActor [weak self] in
            let caps = await runProbe(target)
            guard let self,
                  self.generations[id] == generation,
                  var current = self.entries[id]
            else { return }
            self.tasks[id] = nil
            // If `localServer` started while a pre-mount probe was in flight and
            // that probe ended `.unknown` (e.g. ATS-blocked plain HTTP), retry
            // immediately with the newly populated `fallbackMounted`.
            if caps.serverKind == .unknown,
               target.fallbackMounted == nil,
               current.target.fallbackMounted != nil {
                self.startProbe(id: id, target: current.target)
                return
            }
            current.state = .detected(caps)
            self.entries[id] = current
        }
    }
}
