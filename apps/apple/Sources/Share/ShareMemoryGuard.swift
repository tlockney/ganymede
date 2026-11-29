import Foundation
#if os(iOS)
import Darwin
#endif

// Memory guard for share-extension runs (#476): JavaScriptCore has no public
// heap cap, and iOS share extensions face a tight Jetsam limit (~120 MiB).
// Polls `os_proc_available_memory()` on iOS while a run is in flight and stops
// awaiting the run cleanly if available headroom falls below `minimumBytes`.

struct ShareMemoryGuard: Sendable {
    /// Default headroom floor (16 MiB) so the extension has room to present
    /// the error and tear down cleanly before Jetsam terminates it.
    static let defaultMinimumBytes = 16 * 1024 * 1024
    /// Default polling cadence while a run is in flight.
    static let defaultPollInterval: TimeInterval = 0.25
    /// Error reported when headroom drops below `minimumBytes`.
    static let lowMemoryError = "the run ran low on memory and was stopped"

    let minimumBytes: Int
    let pollInterval: TimeInterval
    let availableMemory: @Sendable () -> Int

    init(
        minimumBytes: Int = Self.defaultMinimumBytes,
        pollInterval: TimeInterval = Self.defaultPollInterval,
        availableMemory: @escaping @Sendable () -> Int = { Self.systemAvailableMemory() }
    ) {
        self.minimumBytes = minimumBytes
        self.pollInterval = pollInterval
        self.availableMemory = availableMemory
    }

    /// Remaining dirty-memory headroom in bytes before hitting the process
    /// limit on iOS, or 0 where unavailable (macOS, non-app processes).
    static func systemAvailableMemory() -> Int {
        #if os(iOS)
        return Int(os_proc_available_memory())
        #else
        return 0
        #endif
    }

    /// Runs `operation` while polling `availableMemory`. If available headroom
    /// drops below `minimumBytes`, stops awaiting `operation` immediately and
    /// returns a low-memory `ScriptResult` error.
    @MainActor
    func run(_ operation: @escaping @MainActor () async -> ScriptResult) async -> ScriptResult {
        let watch = WatchState()
        if watch.check(availableMemory(), minimumBytes: minimumBytes) {
            return ScriptResult(error: Self.lowMemoryError)
        }
        let box = RunBox()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<ScriptResult, Never>) in
                let finish: @MainActor (ScriptResult) -> Void = { result in
                    guard !box.finished else { return }
                    box.finished = true
                    watch.stop()
                    box.timer?.cancel()
                    box.timer = nil
                    box.task?.cancel()
                    box.task = nil
                    box.onCancel = nil
                    continuation.resume(returning: result)
                }
                box.onCancel = { finish(ScriptResult(error: "the run was cancelled")) }
                if Task.isCancelled {
                    finish(ScriptResult(error: "the run was cancelled"))
                    return
                }
                let intervalNs = max(Int(pollInterval * 1_000_000_000), 1_000_000)
                let timer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
                timer.schedule(deadline: .now() + .nanoseconds(intervalNs), repeating: .nanoseconds(intervalNs))
                let readMemory = availableMemory
                let floor = minimumBytes
                timer.setEventHandler {
                    if watch.check(readMemory(), minimumBytes: floor) {
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                finish(ScriptResult(error: Self.lowMemoryError))
                            }
                        }
                    }
                }
                box.timer = timer
                timer.resume()
                box.task = Task { @MainActor in
                    let result = await operation()
                    finish(result)
                }
            }
        } onCancel: {
            Task { @MainActor in
                box.cancel()
            }
        }
    }
}

/// Thread-safe tracker for memory readings across the main actor and poll timer.
/// Ignores `0` when the OS never reports available memory (e.g. macOS or a
/// non-app host), but trips if a previously positive reading drops to `0`.
private final class WatchState: @unchecked Sendable {
    private let lock = NSLock()
    private var sawPositive = false
    private var stopped = false

    func check(_ bytes: Int, minimumBytes: Int) -> Bool {
        lock.withLock {
            guard !stopped else { return false }
            if bytes > 0 {
                sawPositive = true
                return bytes < minimumBytes
            }
            return sawPositive
        }
    }

    func stop() {
        lock.withLock { stopped = true }
    }
}

@MainActor
private final class RunBox {
    var finished = false
    var timer: DispatchSourceTimer?
    var task: Task<Void, Never>?
    var onCancel: (@MainActor () -> Void)?

    func cancel() {
        onCancel?()
    }
}
