import Foundation
import Observation

/// Whether each machine answers, for the place switcher's dots (#701):
/// `api/status` through the app's mount, every `pollSeconds` while it
/// answers and with backoff while it doesn't.
@MainActor
@Observable
final class PlaceReachability {
    static let shared = PlaceReachability()

    /// The last answer per machine id; absent until the first check.
    private(set) var reachable: [String: Bool] = [:]
    /// Machines that have been unreachable for
    /// `ReachabilitySchedule.serverStoppedAfterSeconds` straight (#1427): the
    /// sidebar says their server isn't running, not that it is reconnecting.
    private(set) var serverStopped: Set<String> = []
    /// When each unreachable machine first failed in the current outage.
    @ObservationIgnored private var downSince: [String: Date] = [:]
    /// When each unreachable machine's latest failed poll was recorded, to
    /// tell a gap in polling from an outage that goes on.
    @ObservationIgnored private var lastFailure: [String: Date] = [:]
    /// Machines a page marked stopped (`pageReported`), whose outage a
    /// polling gap doesn't end (ganymede-ui#1493). The mark stays after that
    /// page's notebook closes, until something `recorded` names clears it.
    @ObservationIgnored private var pageStopped: Set<String> = []
    /// What to do when a machine that wasn't answering answers again: the
    /// app checks its server again, since a mount that came back may be
    /// another server's, and whether it is this Mac's own (#883).
    var onReachable: ((String) -> Void)?
    /// What to do when a watched machine fails repeated status polls: allows
    /// SSH-tunneled machines to re-discover a restarted remote server (#707).
    var onUnreachable: ((String) -> Void)?
    @ObservationIgnored private var tasks: [String: Task<Void, Never>] = [:]
    /// Where the mount is: the app's server with its token, nil while it
    /// isn't running.
    @ObservationIgnored private var server: URL?
    @ObservationIgnored private let session: URLSession
    @ObservationIgnored private let probe: @Sendable (String, URL) async -> Bool
    @ObservationIgnored private let sleep: @Sendable (Double) async -> Void

    init(session: URLSession = .shared) {
        self.session = session
        self.probe = { id, server in
            await Self.check(id, server: server, session: session)
        }
        self.sleep = { seconds in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
        }
    }

    init(
        probe: @escaping @Sendable (String, URL) async -> Bool,
        sleep: @escaping @Sendable (Double) async -> Void
    ) {
        self.session = .shared
        self.probe = probe
        self.sleep = sleep
    }

    /// Reachable, offline, or nil while unknown (shown as reachable).
    func isReachable(_ place: Place) -> Bool {
        guard let id = place.machineID else { return true }
        return reachable[id] ?? true
    }

    /// Whether the machine's server looks stopped rather than reconnecting:
    /// unreachable for 30 s. False for this device and for an unknown machine.
    func isServerStopped(_ place: Place) -> Bool {
        guard let id = place.machineID else { return false }
        return serverStopped.contains(id)
    }

    /// Watches exactly `places`' machines on `server`; stops the rest.
    func watch(_ places: [Place], on server: URL?) {
        let ids = Set(places.compactMap(\.machineID))
        if server != self.server {
            tasks.values.forEach { $0.cancel() }
            tasks = [:]
            self.server = server
            // Another server's outage clocks aren't this one's.
            downSince = [:]
            lastFailure = [:]
            pageStopped = []
            if !serverStopped.isEmpty { serverStopped = [] }
        }
        // Every id with any state, not only those with a task: a machine
        // that has a clock or a flag but no poll task is cleared too.
        let known = Set(tasks.keys).union(reachable.keys).union(downSince.keys)
            .union(lastFailure.keys).union(serverStopped).union(pageStopped)
        for id in known where !ids.contains(id) {
            tasks[id]?.cancel()
            tasks[id] = nil
            if reachable[id] != nil { reachable[id] = nil }
            downSince[id] = nil
            lastFailure[id] = nil
            pageStopped.remove(id)
            if serverStopped.contains(id) { serverStopped.remove(id) }
        }
        guard let server else { return }
        for id in ids where tasks[id] == nil {
            tasks[id] = Task { [weak self] in await self?.poll(id, server: server) }
        }
    }

    /// Triggers an immediate reachability poll for `id`, waking it from
    /// backoff sleep (for example right after an SSH tunnel reconnects, #707).
    func recheck(_ id: String) {
        guard let server, tasks[id] != nil else { return }
        tasks[id]?.cancel()
        tasks[id] = Task { [weak self] in await self?.poll(id, server: server) }
    }

    private func poll(_ id: String, server: URL) async {
        var failures = 0
        while !Task.isCancelled {
            let ok = await probe(id, server)
            guard !Task.isCancelled else { return }
            failures = ok ? 0 : failures + 1
            recorded(ok, for: id)
            if failures >= 2 {
                onUnreachable?(id)
            }
            let wait = ReachabilitySchedule.delay(afterFailures: failures)
            await sleep(wait)
        }
    }

    /// Records a poll's answer, and when the machine answers after not
    /// answering, has the app check its server again (#883): the mount that
    /// came back may be another server's, and whether it is this Mac's own
    /// is the check's to say.
    ///
    /// The first failure starts the outage's clock; a failure at or after
    /// `serverStoppedAfterSeconds` marks the server stopped (#1427), as the
    /// page does after 30 s of a server that is shutting down or gone. Failed
    /// polls back off (1, 2, 4, 8, 16, 30 s), so the caption turns at the
    /// first failed check 30 s or more into the outage (failed checks can
    /// take up to the 5 s timeout, so often 35–40 s). An answer ends the
    /// outage, and so does a gap of more than
    /// `ReachabilitySchedule.maxPollGapSeconds` since the last failure:
    /// polling had stopped, and that time isn't counted. The page's other
    /// rule, a 1001 `server shutting down` close, reaches here as
    /// `pageReported(serverStopped:for:)` (#1464).
    ///
    /// While the page's mark holds, a gap doesn't end the outage
    /// (ganymede-ui#1493): `PageModel` passes on only changes, so the page
    /// won't say stopped again after the pause. The mark is cleared by an
    /// answering poll, by the page's `false`, and by `watch` when the server
    /// changes or the machine is no longer watched. Closing the notebook
    /// doesn't clear it, as it doesn't change the caption.
    func recorded(_ ok: Bool, for id: String, at now: Date = Date()) {
        let again = ok && reachable[id] == false
        if reachable[id] != ok { reachable[id] = ok }
        if ok {
            downSince[id] = nil
            lastFailure[id] = nil
            pageStopped.remove(id)
            if serverStopped.contains(id) { serverStopped.remove(id) }
        } else {
            let gap = !pageStopped.contains(id)
                && now.timeIntervalSince(lastFailure[id] ?? now) > ReachabilitySchedule.maxPollGapSeconds
            if downSince[id] == nil || gap {
                downSince[id] = now
                if serverStopped.contains(id) { serverStopped.remove(id) }
            }
            lastFailure[id] = now
            let since = downSince[id] ?? now
            if now.timeIntervalSince(since) >= ReachabilitySchedule.serverStoppedAfterSeconds,
               !serverStopped.contains(id) {
                serverStopped.insert(id)
            }
        }
        if again { onReachable?(id) }
    }

    /// The open page's room says its machine's server is stopped, or back
    /// (#1464): the page's banner turns at once on a 1001 `server shutting
    /// down` close, which the sidebar's `api/status` polls can't tell from a
    /// gone machine, so the caption follows the page instead of waiting out
    /// its own 30 s.
    ///
    /// Only a machine that is watched (it has a poll task) is marked, so
    /// `watch` stays the authority on which machines have state; this device
    /// and an unwatched id are ignored.
    ///
    /// - `true` marks the machine stopped and unreachable at once, starts
    ///   the outage's clock if it has none, and records the page's mark, so a
    ///   polling gap before or after the report (Mac asleep, iPad in the
    ///   background) doesn't make a failed poll start a new outage and drop
    ///   it (#1474, ganymede-ui#1493). `recorded` says what clears the mark.
    /// - `false` means the room is live, so the server answers: it clears
    ///   the flag, the page's mark and the outage's clock and last failure,
    ///   so a stale clock can't mark it again at the next failed poll.
    ///   `reachable` is left for the next poll to answer. It only reaches here
    ///   from a page whose room reconnected after it reported stopped
    ///   (`PageModel` filters the rest).
    ///
    /// A successful poll still clears the flag. With several pages of one
    /// machine open, any page's `true` marks it, and a page's change to
    /// `false` clears it (the next failed polls mark it again after 30 s if
    /// it is still down).
    func pageReported(serverStopped stopped: Bool, for id: String, at now: Date = Date()) {
        guard tasks[id] != nil else { return }
        if stopped {
            if reachable[id] != false { reachable[id] = false }
            if downSince[id] == nil { downSince[id] = now }
            pageStopped.insert(id)
            if !serverStopped.contains(id) { serverStopped.insert(id) }
        } else {
            if serverStopped.contains(id) { serverStopped.remove(id) }
            pageStopped.remove(id)
            downSince[id] = nil
            lastFailure[id] = nil
        }
    }

    /// The URL of `api/status` through the mount, on the app's server (its
    /// token rides in the query, as the page's first load does).
    nonisolated static func statusURL(_ id: String, server: URL) -> URL? {
        mountURL(id, server: server, path: "api/status")
    }

    /// `path` (already percent-encoded, relative) under machine `id`'s mount
    /// on `server`, keeping the server's own query (its token) and adding
    /// `query`, whose items are percent-encoded here. Nil for a malformed id.
    nonisolated static func mountURL(
        _ id: String, server: URL, path: String, query: [(String, String)] = []
    ) -> URL? {
        guard Place.isValidMachineID(id),
              var parts = URLComponents(url: server, resolvingAgainstBaseURL: false)
        else { return nil }
        parts.percentEncodedPath = Place.machine(id).mountPath + path
        if !query.isEmpty {
            let extra = query.map { "\(NotebookActions.encode($0.0))=\(NotebookActions.encode($0.1))" }
            parts.percentEncodedQuery = ([parts.percentEncodedQuery].compactMap { $0 } + extra)
                .filter { !$0.isEmpty }.joined(separator: "&")
        }
        return parts.url
    }

    nonisolated static func check(_ id: String, server: URL, session: URLSession) async -> Bool {
        guard let url = statusURL(id, server: server) else { return false }
        var request = URLRequest(url: url)
        request.timeoutInterval = ReachabilitySchedule.probeTimeoutSeconds
        do {
            let (_, response) = try await session.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode == 200
        } catch {
            return false
        }
    }
}

/// The Files caption under an unreachable machine's sidebar (#753, #1427).
enum MachineOfflineCaption {
    /// "Reconnecting…" while the machine is down, and the page banner's words
    /// ("_machine_'s server isn't running.") once it has been for 30 s.
    static func text(machineName: String?, serverStopped: Bool) -> String {
        if serverStopped {
            return machineName.map { "“\($0)”’s server isn't running." } ?? "The server isn't running."
        }
        return machineName.map { "“\($0)” is offline. Reconnecting…" } ?? "The machine is offline. Reconnecting…"
    }
}
