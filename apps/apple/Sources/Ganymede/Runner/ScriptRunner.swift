import DeviceBridge
import Foundation
import JavaScriptCore

// Runs a script or a notebook's code cells headless, in a JavaScriptCore
// context with no web view (ganymede-device phase 4, #69; a spike, off by
// default: nothing in the app calls it yet). The context gets the engine
// bundle (src/runner, `npm run build:runner`, copied to Resources/runner),
// which installs the polyfills and `device`, strips TypeScript and runs
// the code; this side supplies timers, console, `fetch` over URLSession
// (streamed with a 16 MiB cap, #437), and the device link. Evaluation runs
// on a dedicated serial background queue so a loop that never yields cannot
// freeze the main thread (#446); `DeviceBridge` calls hop back to the main
// actor. A run is cut off after `timeLimit`.
//
// Limits of the spike: no imports, no `URL` or `Blob`, no heap cap (JSC has
// no public API for one), and a time limit that stops waiting on the run
// without blocking the main thread, though JSC has no public API to
// interrupt a tight loop on its worker thread.

/// What to run.
struct ScriptSource: Equatable {
    /// "typescript" or "javascript".
    var language = "typescript"
    /// A script's source, or a notebook's code cells in order.
    var sources: [String]

    /// A `.ts` or `.js` file's text.
    static func script(_ text: String, language: String = "typescript") -> ScriptSource {
        ScriptSource(language: language, sources: [text])
    }

    /// A notebook's code cells, from its `.ipynb` JSON; its kernel's
    /// language picks TypeScript or JavaScript.
    static func notebook(_ data: Data) throws -> ScriptSource {
        guard let notebook = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let cells = notebook["cells"] as? [[String: Any]]
        else { throw ScriptRunner.Failure("the notebook isn't valid .ipynb JSON") }
        let metadata = notebook["metadata"] as? [String: Any]
        let language = ((metadata?["language_info"] as? [String: Any])?["name"] as? String)?.lowercased()
        let sources = cells.filter { $0["cell_type"] as? String == "code" }.map { cell -> String in
            if let lines = cell["source"] as? [String] { return lines.joined() }
            return cell["source"] as? String ?? ""
        }
        return ScriptSource(language: language == "javascript" ? "javascript" : "typescript", sources: sources)
    }
}

/// How a run ended.
struct ScriptResult: Equatable {
    /// The script's return value as text, if it returned one.
    var value: String?
    /// What it handed back with `device.output(...)`, the last call's.
    var output: RunOutput?
    /// Its console lines, `level: text`.
    var log: [String] = []
    /// Why it failed, if it did.
    var error: String?
}

/// Single-use headless runner for a script or notebook. Allocate a fresh
/// instance for each run; per-run timers, `URLSession`, and `JSContext` state
/// live in `RunState` and `JSRuntime`.
@MainActor
final class ScriptRunner {
    struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private let bridge: DeviceBridge
    private let notebook: String
    private let input: RunInput
    private let timeLimit: TimeInterval
    private let engineSource: String
    private let sessionConfiguration: URLSessionConfiguration
    private let onRuntimeStart: (@Sendable () -> Void)?
    private var hasRun = false
    private var runState: RunState?

    /// Timers from this runner's run that have not been cancelled.
    var activeTimerCount: Int { runState?.activeTimerCount ?? 0 }

    /// `notebook` is the path that keys the ledger, folders and secrets,
    /// as `setNotebook` does for a kernel; `engine` is the bundle's text.
    init(
        bridge: DeviceBridge,
        notebook: String,
        input: RunInput = RunInput(),
        timeLimit: TimeInterval = 30,
        engine: String,
        sessionConfiguration: URLSessionConfiguration = .ephemeral,
        onRuntimeStart: (@Sendable () -> Void)? = nil
    ) {
        self.bridge = bridge
        self.notebook = notebook
        self.input = input
        self.timeLimit = timeLimit
        engineSource = engine
        self.sessionConfiguration = sessionConfiguration
        self.onRuntimeStart = onRuntimeStart
    }

    /// The engine bundle the app ships, from Resources/runner/engine.js.
    static func bundledEngine(in bundle: Bundle = .main) -> String? {
        guard let url = bundle.url(forResource: "engine", withExtension: "js", subdirectory: "runner") else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    func run(_ source: ScriptSource) async -> ScriptResult {
        guard !hasRun else {
            return ScriptResult(error: "ScriptRunner is single-use; create a new instance for each run")
        }
        hasRun = true
        var result = ScriptResult()
        let device = bridge.engineDevice(headless: true)
        bridge.setNotebook(notebook, for: device.owner)
        device.attachRun(input) { result.output = $0 }
        // The run's own session: no cookies or cache shared with the app
        // or another run. Owned by `RunState` so task creation and
        // `invalidateAndCancel()` are synchronized under one lock.
        let session = URLSession(configuration: sessionConfiguration)
        let state = RunState(session: session)
        runState = state
        // Dedicated serial queue for this run's JSVirtualMachine / JSContext:
        // every JSC call stays serialized off the main thread so a tight loop
        // cannot freeze the app (#446).
        let jsQueue = DispatchQueue(label: "com.ganymede-server.script-runner.\(UUID().uuidString)", qos: .userInitiated)
        let runtime = JSRuntime()
        defer {
            _ = state.stop()
            device.release()
            bridge.setNotebook(nil, for: device.owner)
            jsQueue.async { runtime.tearDown() }
        }

        let job: [String: Any] = ["language": source.language, "sources": source.sources]
        let jobText = String(data: (try? JSONSerialization.data(withJSONObject: job)) ?? Data(), encoding: .utf8) ?? "{}"
        let engineSource = self.engineSource
        let timeLimit = self.timeLimit
        let onRuntimeStart = self.onRuntimeStart

        let gate = CompletionGate<EvalOutcome>()
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (done: CheckedContinuation<EvalOutcome, Never>) in
                guard gate.attach(done) else { return }
                let limitTimer = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .userInitiated))
                let safeLimit = timeLimit.isFinite ? min(max(0, timeLimit), 86_400) : 30
                limitTimer.schedule(deadline: .now() + .microseconds(Int((safeLimit * 1_000_000).rounded())))
                limitTimer.setEventHandler {
                    gate.finish(.timedOut)
                }
                limitTimer.resume()
                gate.setCleanup { limitTimer.cancel() }

                jsQueue.async {
                    onRuntimeStart?()
                    runtime.start(
                        engineSource: engineSource,
                        jobText: jobText,
                        state: state,
                        device: device,
                        jsQueue: jsQueue,
                        finish: { gate.finish($0) }
                    )
                }
            }
        } onCancel: {
            _ = state.stop()
            gate.finish(.failed("the run was cancelled"))
        }

        result.log = state.stop()
        switch outcome {
        case .timedOut:
            result.error = "the run took longer than \(String(format: "%g", timeLimit)) seconds and was stopped"
            return result
        case let .failed(message):
            result.error = message
            return result
        case let .settled(reply):
            guard let answer = (try? JSONSerialization.jsonObject(with: Data(reply.utf8))) as? [String: Any] else {
                result.error = "the engine's reply isn't JSON"
                return result
            }
            if answer["ok"] as? Bool == true {
                result.value = answer["value"] as? String
            } else {
                result.error = answer["error"] as? String ?? "the run failed"
            }
            return result
        }
    }

    /// Test-only observation callbacks for `BoundedFetchDelegate`, allowing
    /// streaming tests to pace `URLProtocol` chunk emission deterministically
    /// without fixed timers (#1037).
    struct FetchObserver: Sendable {
        var onResponseAllowed: (@Sendable () -> Void)?
        var onBytesAccepted: (@Sendable (_ totalBytes: Int) -> Void)?
    }

    /// One `fetch`: the request as JSON text in, the response as JSON text
    /// out, body as base64. Only http and https. Streams the response and
    /// cancels as soon as `Content-Length` (for responses with a body) or
    /// received bytes exceed `maxBytes` (16 MiB by default, #437).
    nonisolated static func fetch(
        _ request: String,
        session: URLSession,
        maxBytes: Int = DeviceBridge.maxBinaryBytes,
        observer: FetchObserver? = nil
    ) async -> String {
        await performFetch(request, maxBytes: maxBytes, observer: observer) { call, delegate, continuation in
            let task = session.dataTask(with: call)
            task.delegate = delegate
            if delegate.attach(task: task, continuation: continuation) {
                task.resume()
            } else {
                task.cancel()
                continuation.resume(throwing: CancellationError())
            }
        }
    }

    fileprivate nonisolated static func fetch(
        _ request: String,
        state: RunState,
        maxBytes: Int = DeviceBridge.maxBinaryBytes
    ) async -> String {
        await performFetch(request, maxBytes: maxBytes) { call, delegate, continuation in
            state.startDataTask(for: call, delegate: delegate, continuation: continuation)
        }
    }

    private nonisolated static func performFetch(
        _ request: String,
        maxBytes: Int,
        observer: FetchObserver? = nil,
        startTask: @escaping @Sendable (URLRequest, BoundedFetchDelegate, CheckedContinuation<(Data, URLResponse), Error>) -> Void
    ) async -> String {
        func reply(_ object: [String: Any]) -> String {
            String(data: (try? JSONSerialization.data(withJSONObject: object)) ?? Data(), encoding: .utf8) ?? "{}"
        }
        guard let fields = (try? JSONSerialization.jsonObject(with: Data(request.utf8))) as? [String: Any],
              let link = fields["url"] as? String, let url = URL(string: link),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https"
        else { return reply(["error": "fetch takes an http or https URL"]) }
        var call = URLRequest(url: url, timeoutInterval: 20)
        call.httpMethod = fields["method"] as? String ?? "GET"
        for (name, value) in fields["headers"] as? [String: String] ?? [:] {
            call.setValue(value, forHTTPHeaderField: name)
        }
        if let body = fields["body"] as? String { call.httpBody = Data(base64Encoded: body) }
        do {
            let delegate = BoundedFetchDelegate(maxBytes: maxBytes, observer: observer)
            let (data, response) = try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    startTask(call, delegate, continuation)
                }
            } onCancel: {
                delegate.cancel()
            }
            let http = response as? HTTPURLResponse
            var headers: [String: String] = [:]
            for (name, value) in http?.allHeaderFields ?? [:] {
                headers["\(name)"] = "\(value)"
            }
            return reply([
                "status": http?.statusCode ?? 200,
                "statusText": HTTPURLResponse.localizedString(forStatusCode: http?.statusCode ?? 200),
                "url": response.url?.absoluteString ?? link,
                "headers": headers,
                "body": data.base64EncodedString(),
            ])
        } catch BoundedFetchDelegate.FetchError.tooLarge {
            let limit = maxBytes == DeviceBridge.maxBinaryBytes ? "16 MiB" : "\(maxBytes) bytes"
            return reply(["error": "the response is over \(limit)"])
        } catch BoundedFetchDelegate.FetchError.badRedirect {
            return reply(["error": "fetch takes an http or https URL"])
        } catch BoundedFetchDelegate.FetchError.stopped {
            return reply(["error": "the run was stopped"])
        } catch {
            return reply(["error": error.localizedDescription])
        }
    }
}

private enum EvalOutcome: Sendable {
    case settled(String)
    case timedOut
    case failed(String)
}

/// Thread-safe state shared between a run's JS worker queue, its timers,
/// detached `fetch` tasks, and `@MainActor` teardown.
private final class RunState: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var logLines: [String] = []
    private var timers: [Int: DispatchSourceTimer] = [:]
    private var session: URLSession?

    init(session: URLSession) {
        self.session = session
    }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    var activeTimerCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return timers.values.filter { !$0.isCancelled }.count
    }

    func appendLog(_ line: String) {
        lock.lock()
        if !stopped { logLines.append(line) }
        lock.unlock()
    }

    func setTimer(id: Int, ms: Double, queue: DispatchQueue, fire: @escaping @Sendable () -> Void) {
        let old: DispatchSourceTimer?
        lock.lock()
        old = timers.removeValue(forKey: id)
        guard !stopped else {
            lock.unlock()
            old?.cancel()
            return
        }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let safeMs = ms.isFinite ? min(max(0, ms), 86_400_000) : 0
        timer.schedule(deadline: .now() + .microseconds(Int((safeMs * 1_000).rounded())))
        timer.setEventHandler { [weak self, weak timer] in
            guard let self, let timer else { return }
            self.lock.lock()
            let shouldFire = !self.stopped && self.timers[id] === timer
            if shouldFire { self.timers.removeValue(forKey: id) }
            self.lock.unlock()
            if shouldFire { fire() }
        }
        timers[id] = timer
        timer.resume()
        lock.unlock()
        old?.cancel()
    }

    func clearTimer(id: Int) {
        lock.lock()
        let old = timers.removeValue(forKey: id)
        lock.unlock()
        old?.cancel()
    }

    /// Creates, configures, and resumes a `URLSessionDataTask` atomically with
    /// respect to `stop()`'s `session.invalidateAndCancel()`.
    func startDataTask(
        for request: URLRequest,
        delegate: BoundedFetchDelegate,
        continuation: CheckedContinuation<(Data, URLResponse), Error>
    ) {
        lock.lock()
        guard !stopped, let session else {
            lock.unlock()
            continuation.resume(throwing: BoundedFetchDelegate.FetchError.stopped)
            return
        }
        let task = session.dataTask(with: request)
        task.delegate = delegate
        let shouldResume = delegate.attach(task: task, continuation: continuation)
        if shouldResume {
            task.resume()
            lock.unlock()
        } else {
            task.cancel()
            lock.unlock()
            continuation.resume(throwing: CancellationError())
        }
    }

    @discardableResult
    func stop() -> [String] {
        lock.lock()
        stopped = true
        let activeTimers = Array(timers.values)
        timers.removeAll()
        let activeSession = session
        session = nil
        let lines = logLines
        lock.unlock()
        activeTimers.forEach { $0.cancel() }
        activeSession?.invalidateAndCancel()
        return lines
    }
}

/// Guarantees a single continuation resume across the JS worker queue, the
/// independent timeout timer, and Swift task cancellation.
private final class CompletionGate<Value: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var resolved = false
    private var continuation: CheckedContinuation<Value, Never>?
    private var pending: Value?
    private var cleanup: (() -> Void)?

    /// Attaches `continuation`. Returns `true` if still pending, or `false` if
    /// already resolved (in which case `continuation` is resumed immediately).
    func attach(_ continuation: CheckedContinuation<Value, Never>) -> Bool {
        let immediate: Value?
        lock.lock()
        if resolved {
            immediate = pending
            pending = nil
        } else {
            self.continuation = continuation
            immediate = nil
        }
        lock.unlock()
        if let immediate {
            continuation.resume(returning: immediate)
            return false
        }
        return true
    }

    func setCleanup(_ cleanup: @escaping () -> Void) {
        let runNow: Bool
        lock.lock()
        if resolved {
            runNow = true
        } else {
            self.cleanup = cleanup
            runNow = false
        }
        lock.unlock()
        if runNow { cleanup() }
    }

    func finish(_ value: Value) {
        let cont: CheckedContinuation<Value, Never>?
        let onFinish: (() -> Void)?
        lock.lock()
        guard !resolved else {
            lock.unlock()
            return
        }
        resolved = true
        cont = continuation
        continuation = nil
        onFinish = cleanup
        cleanup = nil
        if cont == nil {
            pending = value
        }
        lock.unlock()
        onFinish?()
        cont?.resume(returning: value)
    }
}

/// Owns a run's `JSVirtualMachine`, `JSContext`, and pending promise resolvers.
/// Every method must execute on the run's dedicated serial `jsQueue`.
private final class JSRuntime: @unchecked Sendable {
    private var vm: JSVirtualMachine?
    private var context: JSContext?
    private var pendingResolvers: [Int: JSValue] = [:]
    private var nextResolverID = 0

    func start(
        engineSource: String,
        jobText: String,
        state: RunState,
        device: EngineDevice,
        jsQueue: DispatchQueue,
        finish: @escaping @Sendable (EvalOutcome) -> Void
    ) {
        guard !state.isStopped else { return }
        guard let vm = JSVirtualMachine(), let context = JSContext(virtualMachine: vm) else {
            finish(.failed("JavaScriptCore didn't start"))
            return
        }
        self.vm = vm
        self.context = context

        context.exceptionHandler = { _, exception in
            state.appendLog("error: \(exception?.toString() ?? "an exception")")
        }
        let log: @convention(block) (String, String) -> Void = { level, text in
            state.appendLog("\(level): \(text)")
        }
        let setTimer: @convention(block) (Int, Double) -> Void = { [weak self] id, ms in
            guard let runtime = self else { return }
            state.setTimer(id: id, ms: ms, queue: jsQueue) { [weak runtime] in
                guard !state.isStopped else { return }
                runtime?.fireTimer(id)
            }
        }
        let clearTimer: @convention(block) (Int) -> Void = { id in
            state.clearTimer(id: id)
        }
        let fetch: @convention(block) (String) -> JSValue = { [weak self] request in
            let current = JSContext.current()!
            return JSValue(newPromiseIn: current) { resolve, _ in
                guard let resolve, let runtime = self else { return }
                let id = runtime.storeResolver(resolve)
                Task.detached(priority: .userInitiated) { [weak runtime] in
                    guard !state.isStopped else { return }
                    let reply = await ScriptRunner.fetch(request, state: state)
                    guard !state.isStopped else { return }
                    jsQueue.async {
                        guard !state.isStopped else { return }
                        runtime?.resolve(id, with: reply)
                    }
                }
            }
        }
        let postDevice: @convention(block) (String) -> JSValue = { [weak self, weak device] message in
            let current = JSContext.current()!
            return JSValue(newPromiseIn: current) { resolve, _ in
                guard let resolve, let runtime = self else { return }
                let id = runtime.storeResolver(resolve)
                Task { @MainActor [weak runtime, weak device] in
                    guard !state.isStopped else { return }
                    guard let device else {
                        let gone = #"{"error":{"code":"unavailable","message":"the device link is gone"}}"#
                        jsQueue.async {
                            guard !state.isStopped else { return }
                            runtime?.resolve(id, with: gone)
                        }
                        return
                    }
                    device.respond(to: message) { reply in
                        guard !state.isStopped else { return }
                        jsQueue.async {
                            guard !state.isStopped else { return }
                            runtime?.resolve(id, with: reply)
                        }
                    }
                }
            }
        }

        context.setObject(log, forKeyedSubscript: "__ganymedeLog" as NSString)
        context.setObject(setTimer, forKeyedSubscript: "__ganymedeSetTimer" as NSString)
        context.setObject(clearTimer, forKeyedSubscript: "__ganymedeClearTimer" as NSString)
        context.setObject(fetch, forKeyedSubscript: "__ganymedeFetch" as NSString)
        context.setObject(postDevice, forKeyedSubscript: "__ganymedeDevice" as NSString)

        context.evaluateScript(engineSource)
        guard !state.isStopped else { return }
        guard let runFunction = context.objectForKeyedSubscript("__ganymedeRun"), !runFunction.isUndefined else {
            finish(.failed("the engine bundle didn't load"))
            return
        }

        let settle: @convention(block) (String) -> Void = { text in
            finish(.settled(text))
        }
        let reject: @convention(block) (JSValue) -> Void = { reason in
            finish(.failed(reason.toString() ?? "the run failed"))
        }
        guard let promise = runFunction.call(withArguments: [jobText]), !promise.isUndefined, !promise.isNull else {
            finish(.failed("the engine didn't start the run"))
            return
        }
        promise.invokeMethod("then", withArguments: [
            JSValue(object: settle, in: context) as Any,
            JSValue(object: reject, in: context) as Any,
        ])
    }

    func fireTimer(_ id: Int) {
        context?.objectForKeyedSubscript("__ganymedeFire")?.call(withArguments: [id])
    }

    private func storeResolver(_ value: JSValue) -> Int {
        nextResolverID += 1
        let id = nextResolverID
        pendingResolvers[id] = value
        return id
    }

    private func resolve(_ id: Int, with reply: String) {
        guard let resolver = pendingResolvers.removeValue(forKey: id) else { return }
        resolver.call(withArguments: [reply])
    }

    func tearDown() {
        pendingResolvers.removeAll()
        if let context {
            context.exceptionHandler = nil
            context.setObject(nil, forKeyedSubscript: "__ganymedeLog" as NSString)
            context.setObject(nil, forKeyedSubscript: "__ganymedeSetTimer" as NSString)
            context.setObject(nil, forKeyedSubscript: "__ganymedeClearTimer" as NSString)
            context.setObject(nil, forKeyedSubscript: "__ganymedeFetch" as NSString)
            context.setObject(nil, forKeyedSubscript: "__ganymedeDevice" as NSString)
        }
        context = nil
        vm = nil
    }
}

/// Streams a `URLSessionDataTask` up to `maxBytes`, aborting immediately on
/// an oversized `Content-Length` header (for responses that carry a body) or
/// as soon as received bytes cross the cap (#437).
private final class BoundedFetchDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    enum FetchError: Error {
        case tooLarge
        case badRedirect
        case stopped
        case missingResponse
    }

    private let maxBytes: Int
    private let observer: ScriptRunner.FetchObserver?
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var response: URLResponse?
    private var data = Data()
    private var tooLarge = false
    private var badRedirect = false
    private var cancelledEarly = false
    private var completed = false
    private var continuation: CheckedContinuation<(Data, URLResponse), Error>?

    init(maxBytes: Int, observer: ScriptRunner.FetchObserver? = nil) {
        self.maxBytes = maxBytes
        self.observer = observer
    }

    /// Binds `task` and `continuation`. Returns `true` if the caller should
    /// resume `task`, or `false` if cancellation already fired before attach.
    func attach(task: URLSessionDataTask, continuation: CheckedContinuation<(Data, URLResponse), Error>) -> Bool {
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

    private static func expectsNoBody(for task: URLSessionDataTask, response: URLResponse) -> Bool {
        let method = (task.currentRequest?.httpMethod ?? task.originalRequest?.httpMethod)?.uppercased()
        if method == "HEAD" { return true }
        if let status = (response as? HTTPURLResponse)?.statusCode,
           (100..<200).contains(status) || status == 204 || status == 304 {
            return true
        }
        return false
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let scheme = request.url?.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            lock.lock()
            badRedirect = true
            lock.unlock()
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if !Self.expectsNoBody(for: dataTask, response: response) {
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
        }
        lock.lock()
        self.response = response
        lock.unlock()
        completionHandler(.allow)
        observer?.onResponseAllowed?()
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive chunk: Data) {
        var exceeded = false
        var acceptedTotal: Int?
        lock.lock()
        if !tooLarge, !completed {
            if chunk.count > maxBytes || data.count > maxBytes - chunk.count {
                tooLarge = true
                data.removeAll(keepingCapacity: false)
                exceeded = true
            } else {
                data.append(chunk)
                acceptedTotal = data.count
            }
        }
        lock.unlock()
        if exceeded {
            dataTask.cancel()
        } else if let acceptedTotal {
            observer?.onBytesAccepted?(acceptedTotal)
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
        cont = continuation
        continuation = nil
        if tooLarge {
            outcome = .failure(FetchError.tooLarge)
        } else if badRedirect {
            outcome = .failure(FetchError.badRedirect)
        } else if let error {
            outcome = .failure(error)
        } else if let response {
            outcome = .success((data, response))
        } else {
            outcome = .failure(FetchError.missingResponse)
        }
        data = Data()
        lock.unlock()
        cont?.resume(with: outcome)
    }
}
