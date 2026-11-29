import Foundation

/// The writes the Ganymede server reported making to notebooks' files
/// (`ganymede_server_set_write_callbacks`), kept for a short while so a
/// check of a kept answer can tell the server's own write from a change
/// made outside the app (#584, #949).
///
/// The server reports each write on one of its own threads: `begin`
/// (`pending`) right before the file changes on disk, with the file's
/// stamp before the write and the planned stamp after (or nil for an
/// in-place chunk append), followed by `record` (`wrote`) once the write
/// succeeds and the server has restamped its own grants, or `cancel`
/// (`cancelled`) if the write does not complete. The app restamps its
/// kept answers from the main actor, a hop after `wrote`.
///
/// A check that runs between `pending` and `wrote`, or between `wrote`
/// and the main-actor hop, sees a stamp its answer doesn't have yet;
/// `explain` says whether completed writes lead to it (`.completed`, so
/// the check can restamp), an in-flight write accounts for it
/// (`.pending`, so the check keeps the answer without moving its stamp
/// ahead of `wrote`), or neither (`.unexplained`).
///
/// Thread-safe: `begin`, `record` and `cancel` run on the server's
/// threads; `explain` and `leads` on the main actor.
public final class ServerWriteLog: @unchecked Sendable {
    /// The log the app's server reports to, and the stores check against.
    public static let shared = ServerWriteLog()

    /// How the server's reported writes explain a file whose stamp is now
    /// `to`, given an answer that held `from`.
    public enum Explanation: Equatable, Sendable {
        /// Completed server writes lead from `from` to `to`.
        case completed
        /// A server write in flight accounts for `to` (either a planned
        /// atomic replacement or an in-place chunk append).
        case pending
        /// The server's writes do not explain `to`.
        case unexplained
    }

    /// Transitions kept per file; older ones are dropped.
    static let perPath = 32
    /// Files kept; the one reported longest ago is dropped past this.
    static let paths = 256

    private struct Transition {
        let before: String?
        let after: String?
    }

    private let lock = NSLock()
    private var transitions: [String: [Transition]] = [:]
    /// The files in `transitions`, oldest first.
    private var order: [String] = []
    /// Writes reported by `pending` that have neither completed nor been
    /// cancelled yet, kept apart from `transitions` so LRU eviction of
    /// completed paths cannot drop an in-flight write.
    private var pending: [String: [Transition]] = [:]

    public init() {}

    /// The server is about to change the file at `path` (canonical),
    /// which had stamp `before` (nil: it wasn't there) and will have
    /// `after` once renamed into place (nil: an in-place chunk append
    /// whose final stamp isn't known beforehand).
    public func begin(path: String, before: String?, after: String?) {
        lock.withLock {
            var list = pending[path] ?? []
            list.append(Transition(before: before, after: after))
            if list.count > Self.perPath { list.removeFirst(list.count - Self.perPath) }
            pending[path] = list
        }
    }

    /// The server wrote the file at `path` (canonical, as the server
    /// names it), which had stamp `before` (nil: it wasn't there) and now
    /// has `after` (nil: it couldn't be read). Clears the matching
    /// pending write, if any.
    public func record(path: String, before: String?, after: String?) {
        lock.withLock {
            if var inFlight = pending[path] {
                if let index = inFlight.firstIndex(where: { $0.before == before && $0.after == after })
                    ?? inFlight.firstIndex(where: { $0.before == before && $0.after == nil })
                {
                    inFlight.remove(at: index)
                    pending[path] = inFlight.isEmpty ? nil : inFlight
                }
            }
            // The last file reported goes to the end, so the one reported
            // longest ago is dropped past the limit.
            if transitions[path] != nil, let index = order.lastIndex(of: path) {
                order.remove(at: index)
            }
            order.append(path)
            if order.count > Self.paths {
                transitions[order.removeFirst()] = nil
            }
            var list = transitions[path] ?? []
            list.append(Transition(before: before, after: after))
            if list.count > Self.perPath { list.removeFirst(list.count - Self.perPath) }
            transitions[path] = list
        }
    }

    /// A write for which `begin` ran failed or did not leave a regular
    /// file: removes the matching pending entry without recording a
    /// completed transition.
    public func cancel(path: String, before: String?, after: String?) {
        lock.withLock {
            guard var inFlight = pending[path],
                  let index = inFlight.firstIndex(where: { $0.before == before && $0.after == after })
            else { return }
            inFlight.remove(at: index)
            pending[path] = inFlight.isEmpty ? nil : inFlight
        }
    }

    /// Whether the completed writes recorded for `path` lead from stamp
    /// `from` to stamp `to`: some transition begins at `from`, the next at
    /// where that ended, and so on until `to`. Stamps already reached
    /// aren't followed again, so a file written back to an earlier stamp
    /// can't loop. True when `from == to`.
    public func leads(path: String, from: String, to: String) -> Bool {
        explain(path: path, from: from, to: to) == .completed
    }

    /// Evaluates completed and pending writes for `path` atomically under
    /// one lock so a concurrent `record` between `begin` and a check
    /// cannot fall through a gap between the two.
    public func explain(path: String, from: String?, to: String) -> Explanation {
        let (list, inFlight) = lock.withLock {
            (transitions[path] ?? [], pending[path] ?? [])
        }
        guard let from else {
            return inFlight.contains { $0.after == nil || $0.after == to } ? .pending : .unexplained
        }
        if from == to { return .completed }
        var reached: Set<String> = [from]
        var frontier = [from]
        while let current = frontier.popLast() {
            for transition in list where transition.before == current {
                guard let next = transition.after, reached.insert(next).inserted else { continue }
                if next == to { return .completed }
                frontier.append(next)
            }
        }
        guard !inFlight.isEmpty else { return .unexplained }
        var pendingReached = reached
        var pendingFrontier = Array(reached)
        while let current = pendingFrontier.popLast() {
            for transition in inFlight where transition.before == current {
                // An in-place chunk append (`after == nil`) changes the
                // file to an unknown stamp until `wrote` reports it.
                guard let next = transition.after else { return .pending }
                if next == to { return .pending }
                if pendingReached.insert(next).inserted {
                    pendingFrontier.append(next)
                }
            }
            for transition in list where transition.before == current {
                guard let next = transition.after else { continue }
                if next == to { return .pending }
                if pendingReached.insert(next).inserted {
                    pendingFrontier.append(next)
                }
            }
        }
        return .unexplained
    }
}
