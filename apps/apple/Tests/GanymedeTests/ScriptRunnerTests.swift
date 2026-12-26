import DeviceBridge
import XCTest

// The headless script runner (#69, #446, a spike): the engine bundle from
// `npm run build:runner` in a JavaScriptCore context, with no web view.
@MainActor
final class ScriptRunnerTests: XCTestCase {
    private func engine() throws -> String {
        try XCTUnwrap(ScriptRunner.bundledEngine(in: Bundle(for: Self.self)), "build/runner/engine.js is missing: run apps/apple/scripts/bootstrap.sh")
    }

    private func run(
        _ source: ScriptSource,
        input: RunInput = RunInput(),
        timeLimit: TimeInterval = 10,
        bridge: DeviceBridge? = nil,
        sessionConfiguration: URLSessionConfiguration = .ephemeral
    ) async throws -> ScriptResult {
        let runner = try ScriptRunner(
            bridge: bridge ?? DeviceBridge(),
            notebook: "/tmp/run.ipynb",
            input: input,
            timeLimit: timeLimit,
            engine: engine(),
            sessionConfiguration: sessionConfiguration
        )
        return await runner.run(source)
    }

    func testReturnsTheValueOfTypeScript() async throws {
        let result = try await run(.script("const n: number = 20\nreturn n + 22"))
        XCTAssertNil(result.error)
        XCTAssertEqual(result.value, "42")
    }

    func testRunsNotebookCellsInOrderWithAwait() async throws {
        let notebook = """
        {"cells": [
          {"cell_type": "code", "source": ["let total = 1\\n", "await new Promise((r) => setTimeout(r, 10))"]},
          {"cell_type": "markdown", "source": "not code"},
          {"cell_type": "code", "source": "total += 1\\nconsole.log('total', total)\\nreturn {total}"}
        ], "metadata": {"language_info": {"name": "typescript"}}, "nbformat": 4, "nbformat_minor": 5}
        """
        let source = try ScriptSource.notebook(Data(notebook.utf8))
        XCTAssertEqual(source.sources.count, 2)
        let result = try await run(source)
        XCTAssertNil(result.error)
        XCTAssertEqual(result.value, #"{"total":2}"#)
        XCTAssertEqual(result.log, ["log: total 2"])
    }

    func testReadsInputAndHandsBackOutput() async throws {
        let result = try await run(
            .script("const text = device.input?.text ?? ''\nawait device.output({ text: text.toUpperCase() })"),
            input: RunInput(text: "shared text")
        )
        XCTAssertNil(result.error)
        XCTAssertEqual(result.output?.text, "SHARED TEXT")
    }

    func testReadsInputAndHandsBackURLAndFiles() async throws {
        let script = """
        const bytes = new Uint8Array([1, 2, 3, 4])
        await device.output({
          text: 'done',
          url: 'https://example.com/report',
          files: [{ name: 'out.bin', data: bytes }],
        })
        """
        let result = try await run(.script(script))
        XCTAssertNil(result.error)
        XCTAssertEqual(result.output?.text, "done")
        XCTAssertEqual(result.output?.url, URL(string: "https://example.com/report"))
        XCTAssertEqual(result.output?.files, [RunFile(name: "out.bin", data: Data([1, 2, 3, 4]))])
    }

    func testReportsAnError() async throws {
        let result = try await run(.script("throw new TypeError('nope')"))
        XCTAssertEqual(result.error, "TypeError: nope")
    }

    func testRejectsImports() async throws {
        let result = try await run(.script("import x from 'y'\nreturn x"))
        XCTAssertEqual(result.error?.hasPrefix("SyntaxError"), true)
    }

    func testRunsRepeatingIntervalAndClearsCleanly() async throws {
        let script = """
        let count = 0
        await new Promise<void>((resolve) => {
          const id = setInterval(() => {
            count += 1
            if (count === 3) {
              clearInterval(id)
              resolve()
            }
          }, 5)
        })
        return count
        """
        let result = try await run(.script(script), timeLimit: 5)
        XCTAssertNil(result.error)
        XCTAssertEqual(result.value, "3")
    }

    func testStopsWaitingAfterTheTimeLimit() async throws {
        let result = try await run(.script("await new Promise(() => {})"), timeLimit: 0.2)
        XCTAssertEqual(result.error, "the run took longer than 0.2 seconds and was stopped")
    }

    func testNonYieldingLoopTimesOutWithoutBlockingMainThread() async throws {
        // Synchronize on loop entry via `device.widget.update` so JSC cold-start
        // jitter on loaded CI runners cannot starve the measurement window.
        // Once the widget save fires on @MainActor, the JS worker thread
        // immediately enters a 2.5s tight synchronous loop while timeLimit is 0.45s.
        //
        // On a loaded simulator, JSC startup alone can use up the 0.45s limit,
        // so the run stops before the script reaches the widget call and there
        // is no loop to measure. That attempt says nothing about the main
        // thread, so it is tried again, up to three times (#1156).
        for attempt in 1...3 {
            if try await measureNonYieldingLoop(lastAttempt: attempt == 3) { return }
        }
    }

    /// Runs the tight loop once and checks it. Returns false when the run
    /// stopped before reaching the loop and this is not the last attempt.
    private func measureNonYieldingLoop(lastAttempt: Bool) async throws -> Bool {
        let bridge = DeviceBridge()
        let widgetStore = RunnerMemoryWidgetStore()
        bridge.addWidgets(PublishedWidgets(store: widgetStore), enabled: { true })

        let entered = AsyncSignal()
        widgetStore.onSave = { _ in entered.signal() }

        let loopScript = """
        await device.widget.update('probe', { title: 'entering-loop' })
        const end = Date.now() + 2500
        while (Date.now() < end) {}
        """
        let runner = try ScriptRunner(bridge: bridge, notebook: "/tmp/loop.ipynb", timeLimit: 0.45, engine: engine())

        let runTask = Task { @MainActor in
            defer { entered.signal() }
            return await runner.run(.script(loopScript))
        }

        // Wait until JSC has finished startup and is entering the tight loop.
        // `defer { entered.signal() }` guarantees we never hang if `runTask` exits early.
        await entered.wait()
        if widgetStore.widgets.isEmpty, !lastAttempt {
            // Only a time-out before the loop earns a retry; any other end is a failure.
            let early = await runTask.value
            XCTAssertEqual(early.error, "the run took longer than 0.45 seconds and was stopped")
            return false
        }
        XCTAssertEqual(widgetStore.widgets.count, 1, "JS should have called device.widget.update before entering the tight loop")
        let enteredAt = ContinuousClock.now
        // Give the background JS thread a moment to enter the `while` loop,
        // then confirm @MainActor continues scheduling work promptly while the
        // 2.5s tight loop is spinning.
        var completedProbes = 0
        let probesStarted = ContinuousClock.now
        for _ in 0..<5 {
            try await Task.sleep(for: .milliseconds(15))
            completedProbes += 1
        }
        let probesElapsed = ContinuousClock.now - probesStarted

        let result = await runTask.value
        let elapsedSinceEntry = ContinuousClock.now - enteredAt

        XCTAssertEqual(completedProbes, 5)
        XCTAssertLessThan(
            probesElapsed,
            .milliseconds(1200),
            "main actor must remain responsive while a non-yielding JS loop runs off-thread"
        )
        XCTAssertEqual(result.error, "the run took longer than 0.45 seconds and was stopped")
        XCTAssertLessThan(
            elapsedSinceEntry,
            .milliseconds(1600),
            "run() must time out promptly instead of waiting for the 2.5s tight loop"
        )
        return true
    }

    func testScriptCallsFetchEndToEndThroughRun() async throws {
        let id = UUID().uuidString
        let tracker = CountingStreamTracker()
        let payload = Data("hello from fetch".utf8)
        CountingStreamURLProtocol.register(
            id: id,
            config: .init(
                statusCode: 200,
                contentLength: payload.count,
                chunks: [payload],
                chunkDelayMs: 0,
                tracker: tracker
            )
        )
        defer { CountingStreamURLProtocol.unregister(id: id) }

        let script = """
        const res = await fetch('https://stream.test/\(id)')
        return { ok: res.ok, status: res.status, text: await res.text() }
        """
        let result = try await run(.script(script), sessionConfiguration: makeCountingConfiguration())
        XCTAssertNil(result.error)
        XCTAssertEqual(result.value, #"{"ok":true,"status":200,"text":"hello from fetch"}"#)
    }

    func testFireAndForgetFetchRacingWithRunStopDoesNotCrash() async throws {
        // Reproduces the `URLSession.invalidateAndCancel()` vs detached `fetch`
        // race (`NSGenericException`: "Task created in a session that has been
        // invalidated"): unawaited large POSTs in flight as the script returns
        // or hits `timeLimit` must never crash the process.
        let id = UUID().uuidString
        let tracker = CountingStreamTracker()
        CountingStreamURLProtocol.register(
            id: id,
            config: .init(
                statusCode: 200,
                contentLength: nil,
                chunks: [Data(repeating: 0x42, count: 1024)],
                chunkDelayMs: 15,
                tracker: tracker
            )
        )
        defer { CountingStreamURLProtocol.unregister(id: id) }

        let config = makeCountingConfiguration()
        let fireAndForget = """
        for (let i = 0; i < 6; i++) {
          fetch('https://stream.test/\(id)', { method: 'POST', body: 'x'.repeat(200000) })
        }
        return 'done'
        """
        for _ in 0..<15 {
            let result = try await run(.script(fireAndForget), timeLimit: 5, sessionConfiguration: config)
            XCTAssertNil(result.error)
            XCTAssertEqual(result.value, "done")
        }

        let timedOutFetch = """
        fetch('https://stream.test/\(id)', { method: 'POST', body: 'x'.repeat(200000) })
        await new Promise(() => {})
        """
        for _ in 0..<5 {
            let result = try await run(.script(timedOutFetch), timeLimit: 0.04, sessionConfiguration: config)
            XCTAssertEqual(result.error, "the run took longer than 0.04 seconds and was stopped")
        }
    }

    func testCancellingSwiftTaskStopsRunPromptly() async throws {
        let runner = try ScriptRunner(bridge: DeviceBridge(), notebook: "/tmp/cancel.ipynb", timeLimit: 10, engine: engine())
        let started = ContinuousClock.now
        let task = Task { @MainActor in
            await runner.run(.script("await new Promise(() => {})"))
        }
        try await Task.sleep(for: .milliseconds(30))
        task.cancel()
        let result = await task.value
        let elapsed = ContinuousClock.now - started

        XCTAssertEqual(result.error, "the run was cancelled")
        XCTAssertLessThan(elapsed, .seconds(2), "Cancelling the Swift Task must stop run() without waiting for timeLimit")
    }

    func testPreCancelledSwiftTaskSkipsExecution() async throws {
        let bridge = DeviceBridge()
        let widgetStore = RunnerMemoryWidgetStore()
        bridge.addWidgets(PublishedWidgets(store: widgetStore), enabled: { true })

        let engineText = try engine()
        let normalStarts = AtomicCounter()
        let normalRunner = ScriptRunner(
            bridge: bridge,
            notebook: "/tmp/precancel.ipynb",
            timeLimit: 10,
            engine: engineText,
            onRuntimeStart: { normalStarts.increment() }
        )
        let normalResult = await normalRunner.run(.script("return 'ok'"))
        XCTAssertEqual(normalResult.value, "ok")
        XCTAssertEqual(normalStarts.value, 1, "test precondition: normal run must invoke runtime start once")

        // When the calling Task is already cancelled before `gate.attach(done)`,
        // `guard gate.attach(done) else { return }` must skip dispatching
        // `runtime.start` onto `jsQueue` altogether (avoiding VM startup).
        let cancelledStarts = AtomicCounter()
        let runner = ScriptRunner(
            bridge: bridge,
            notebook: "/tmp/precancel.ipynb",
            timeLimit: 10,
            engine: engineText,
            onRuntimeStart: { cancelledStarts.increment() }
        )

        let cancelledTask = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            return await runner.run(.script("await device.widget.update('probe', { title: 'ran' })"))
        }
        let result = await cancelledTask.value
        // Allow any erroneously dispatched `jsQueue.async` block time to execute.
        try await Task.sleep(for: .milliseconds(30))

        XCTAssertEqual(result.error, "the run was cancelled")
        XCTAssertEqual(cancelledStarts.value, 0, "Pre-cancelled run must not dispatch runtime.start or boot a VM")
        XCTAssertTrue(widgetStore.widgets.isEmpty, "Pre-cancelled run must not execute JS")
    }

    func testFetchTakesOnlyHTTP() async {
        let reply = await ScriptRunner.fetch(#"{"url": "file:///etc/hosts"}"#, session: URLSession(configuration: .ephemeral))
        XCTAssertTrue(reply.contains("http or https"))
    }

    func testFetchFastFailsOnOversizedContentLengthWithoutDownloadingBody() async throws {
        let id = UUID().uuidString
        let tracker = CountingStreamTracker()
        let gate = CountingStreamGate()
        CountingStreamURLProtocol.register(
            id: id,
            config: .init(
                statusCode: 200,
                contentLength: DeviceBridge.maxBinaryBytes + 1,
                chunks: Array(repeating: Data(repeating: 0x41, count: 64 * 1024), count: 4),
                chunkDelayMs: 0,
                tracker: tracker,
                gate: gate
            )
        )
        defer { CountingStreamURLProtocol.unregister(id: id) }

        let session = makeCountingSession()
        defer { session.invalidateAndCancel() }

        let reply = await ScriptRunner.fetch(
            #"{"url": "https://stream.test/\#(id)"}"#,
            session: session,
            observer: gate.observer
        )
        let json = try parseReply(reply)
        XCTAssertEqual(json["error"] as? String, "the response is over 16 MiB")
        let stopped = await tracker.waitUntilStopped()
        XCTAssertTrue(stopped, "Oversized Content-Length must cancel the in-flight stream")
        XCTAssertFalse(gate.fellBackToTimeout, "Gate must be woken by stopLoading(), not fallback timeout")
        XCTAssertEqual(tracker.bytesProduced, 0, "Oversized Content-Length must abort before reading any body bytes")
    }

    func testFetchAllowsBodyless1xxHEAD204And304WithOversizedContentLength() async throws {
        let oversized = DeviceBridge.maxBinaryBytes + 1024
        let headID = UUID().uuidString
        let switchingID = UUID().uuidString
        let notModifiedID = UUID().uuidString
        let noContentID = UUID().uuidString
        let bad304ID = UUID().uuidString

        CountingStreamURLProtocol.register(
            id: headID,
            config: .init(statusCode: 200, contentLength: oversized, chunks: [], chunkDelayMs: 0, tracker: CountingStreamTracker())
        )
        CountingStreamURLProtocol.register(
            id: switchingID,
            config: .init(statusCode: 101, contentLength: oversized, chunks: [], chunkDelayMs: 0, tracker: CountingStreamTracker())
        )
        CountingStreamURLProtocol.register(
            id: notModifiedID,
            config: .init(statusCode: 304, contentLength: oversized, chunks: [], chunkDelayMs: 0, tracker: CountingStreamTracker())
        )
        CountingStreamURLProtocol.register(
            id: noContentID,
            config: .init(statusCode: 204, contentLength: oversized, chunks: [], chunkDelayMs: 0, tracker: CountingStreamTracker())
        )
        let bad304Tracker = CountingStreamTracker()
        let bad304Gate = CountingStreamGate()
        let bad304Chunks = 32
        CountingStreamURLProtocol.register(
            id: bad304ID,
            config: .init(
                statusCode: 304,
                contentLength: oversized,
                chunks: Array(repeating: Data(repeating: 0x41, count: 512), count: bad304Chunks),
                chunkDelayMs: 0,
                tracker: bad304Tracker,
                gate: bad304Gate
            )
        )
        defer {
            CountingStreamURLProtocol.unregister(id: headID)
            CountingStreamURLProtocol.unregister(id: switchingID)
            CountingStreamURLProtocol.unregister(id: notModifiedID)
            CountingStreamURLProtocol.unregister(id: noContentID)
            CountingStreamURLProtocol.unregister(id: bad304ID)
        }

        let session = makeCountingSession()
        defer { session.invalidateAndCancel() }

        let headReply = await ScriptRunner.fetch(#"{"url": "https://stream.test/\#(headID)", "method": "HEAD"}"#, session: session)
        let headJSON = try parseReply(headReply)
        XCTAssertNil(headJSON["error"])
        XCTAssertEqual(headJSON["status"] as? Int, 200)
        XCTAssertEqual(headJSON["body"] as? String, "")

        let reply101 = await ScriptRunner.fetch(#"{"url": "https://stream.test/\#(switchingID)"}"#, session: session)
        let json101 = try parseReply(reply101)
        XCTAssertNil(json101["error"])
        XCTAssertEqual(json101["status"] as? Int, 101)
        XCTAssertEqual(json101["body"] as? String, "")

        let reply304 = await ScriptRunner.fetch(#"{"url": "https://stream.test/\#(notModifiedID)"}"#, session: session)
        let json304 = try parseReply(reply304)
        XCTAssertNil(json304["error"])
        XCTAssertEqual(json304["status"] as? Int, 304)
        XCTAssertEqual(json304["body"] as? String, "")

        let reply204 = await ScriptRunner.fetch(#"{"url": "https://stream.test/\#(noContentID)"}"#, session: session)
        let json204 = try parseReply(reply204)
        XCTAssertNil(json204["error"])
        XCTAssertEqual(json204["status"] as? Int, 204)
        XCTAssertEqual(json204["body"] as? String, "")

        // Even for a 304, if a misbehaving server actually streams body bytes
        // exceeding the cap, `didReceive chunk:` still cancels it early.
        let bad304Reply = await ScriptRunner.fetch(
            #"{"url": "https://stream.test/\#(bad304ID)"}"#,
            session: session,
            maxBytes: 1024,
            observer: bad304Gate.observer
        )
        let bad304JSON = try parseReply(bad304Reply)
        XCTAssertEqual(bad304JSON["error"] as? String, "the response is over 1024 bytes")
        let bad304Stopped = await bad304Tracker.waitUntilStopped()
        XCTAssertTrue(bad304Stopped, "Misbehaving 304 stream exceeding maxBytes must be cancelled")
        XCTAssertFalse(bad304Gate.fellBackToTimeout, "Gate must be woken by delegate acceptance and stopLoading(), not fallback timeout")
        XCTAssertEqual(bad304Tracker.bytesProduced, 3 * 512, "Misbehaving 304 stream must stop right after crossing maxBytes")
        XCTAssertLessThan(bad304Tracker.bytesProduced, bad304Chunks * 512)
    }

    func testFetchStreamsChunkedResponseAndCancelsAt16MiBCap() async throws {
        let id = UUID().uuidString
        let tracker = CountingStreamTracker()
        let gate = CountingStreamGate()
        // Unknown Content-Length (chunked stream): 32 chunks of 1 MiB (32 MiB total).
        // Streamed fetch must cancel right after exceeding 16 MiB instead of downloading all 32 MiB.
        let oneMiB = 1024 * 1024
        CountingStreamURLProtocol.register(
            id: id,
            config: .init(
                statusCode: 200,
                contentLength: nil,
                chunks: Array(repeating: Data(repeating: 0x41, count: oneMiB), count: 32),
                chunkDelayMs: 0,
                tracker: tracker,
                gate: gate
            )
        )
        defer { CountingStreamURLProtocol.unregister(id: id) }

        let session = makeCountingSession()
        defer { session.invalidateAndCancel() }

        let reply = await ScriptRunner.fetch(
            #"{"url": "https://stream.test/\#(id)"}"#,
            session: session,
            observer: gate.observer
        )
        let json = try parseReply(reply)
        XCTAssertEqual(json["error"] as? String, "the response is over 16 MiB")
        let stopped = await tracker.waitUntilStopped()
        XCTAssertTrue(stopped, "Exceeding 16 MiB must cancel the in-flight stream")
        XCTAssertFalse(gate.fellBackToTimeout, "Gate must be woken by delegate acceptance and stopLoading(), not fallback timeout")
        XCTAssertEqual(
            tracker.bytesProduced,
            DeviceBridge.maxBinaryBytes + oneMiB,
            "Streamed fetch must stop right after the first chunk that exceeds 16 MiB instead of downloading the remaining chunks"
        )
    }

    func testFetchAllowsExactCapAndRejectsOneByteOver() async throws {
        let okID = UUID().uuidString
        let okTracker = CountingStreamTracker()
        CountingStreamURLProtocol.register(
            id: okID,
            config: .init(
                statusCode: 200,
                contentLength: nil,
                chunks: Array(repeating: Data(repeating: 0x41, count: 256), count: 4),
                chunkDelayMs: 0,
                tracker: okTracker
            )
        )
        defer { CountingStreamURLProtocol.unregister(id: okID) }

        let overID = UUID().uuidString
        let overTracker = CountingStreamTracker()
        let overGate = CountingStreamGate()
        let overChunks = 32
        CountingStreamURLProtocol.register(
            id: overID,
            config: .init(
                statusCode: 200,
                contentLength: nil,
                chunks: Array(repeating: Data(repeating: 0x41, count: 257), count: overChunks),
                chunkDelayMs: 0,
                tracker: overTracker,
                gate: overGate
            )
        )
        defer { CountingStreamURLProtocol.unregister(id: overID) }

        let session = makeCountingSession()
        defer { session.invalidateAndCancel() }

        let okReply = await ScriptRunner.fetch(#"{"url": "https://stream.test/\#(okID)"}"#, session: session, maxBytes: 1024)
        let okJSON = try parseReply(okReply)
        XCTAssertNil(okJSON["error"])
        XCTAssertEqual(okJSON["status"] as? Int, 200)
        let decoded = Data(base64Encoded: try XCTUnwrap(okJSON["body"] as? String))
        XCTAssertEqual(decoded?.count, 1024)

        let overReply = await ScriptRunner.fetch(
            #"{"url": "https://stream.test/\#(overID)"}"#,
            session: session,
            maxBytes: 1024,
            observer: overGate.observer
        )
        let overJSON = try parseReply(overReply)
        XCTAssertEqual(overJSON["error"] as? String, "the response is over 1024 bytes")
        let overStopped = await overTracker.waitUntilStopped()
        XCTAssertTrue(overStopped, "Exceeding maxBytes must cancel the in-flight stream")
        XCTAssertFalse(overGate.fellBackToTimeout, "Gate must be woken by delegate acceptance and stopLoading(), not fallback timeout")
        XCTAssertEqual(overTracker.bytesProduced, 4 * 257, "Cancellation must stop emitting trailing chunks right after crossing maxBytes")
        XCTAssertLessThan(overTracker.bytesProduced, overChunks * 257, "Cancellation must stop emitting trailing chunks")
    }

    func testFetchRejectsRedirectToNonHTTP() async throws {
        let id = UUID().uuidString
        let tracker = CountingStreamTracker()
        CountingStreamURLProtocol.register(
            id: id,
            config: .init(
                statusCode: 302,
                contentLength: 0,
                chunks: [],
                chunkDelayMs: 0,
                redirectLocation: "file:///etc/hosts",
                tracker: tracker
            )
        )
        defer { CountingStreamURLProtocol.unregister(id: id) }

        let session = makeCountingSession()
        defer { session.invalidateAndCancel() }

        let reply = await ScriptRunner.fetch(#"{"url": "https://stream.test/\#(id)"}"#, session: session)
        let json = try parseReply(reply)
        let error = try XCTUnwrap(json["error"] as? String)
        XCTAssertTrue(error.contains("http or https"), "Expected http/https error, got: \(error)")
    }

    func testScriptRunnerEnforcesSingleUse() async throws {
        let bridge = DeviceBridge()
        let widgetStore = RunnerMemoryWidgetStore()
        bridge.addWidgets(PublishedWidgets(store: widgetStore), enabled: { true })
        let started = AsyncSignal()
        widgetStore.onSave = { _ in started.signal() }

        let starts = AtomicCounter()
        let runner = try ScriptRunner(
            bridge: bridge,
            notebook: "/tmp/single-use.ipynb",
            timeLimit: 15,
            engine: engine(),
            onRuntimeStart: { starts.increment() }
        )

        let firstTask = Task { @MainActor in
            defer { started.signal() }
            return await runner.run(
                .script("setTimeout(() => {}, 60000); await device.widget.update('probe', { title: 'running' }); await new Promise(() => {});")
            )
        }
        await started.wait()
        XCTAssertEqual(starts.value, 1)
        XCTAssertGreaterThan(runner.activeTimerCount, 0)

        // Concurrent second call must fail cleanly without starting a second runtime
        // or disturbing the active run's timers.
        let concurrent = await runner.run(.script("return 'second'"))
        XCTAssertEqual(concurrent.error, "ScriptRunner is single-use; create a new instance for each run")
        XCTAssertNil(concurrent.value)
        XCTAssertEqual(starts.value, 1)
        XCTAssertGreaterThan(runner.activeTimerCount, 0)

        firstTask.cancel()
        let firstResult = await firstTask.value
        XCTAssertEqual(firstResult.error, "the run was cancelled")
        XCTAssertEqual(runner.activeTimerCount, 0)

        // Sequential reuse after completion must also fail cleanly.
        let sequential = await runner.run(.script("return 'third'"))
        XCTAssertEqual(sequential.error, "ScriptRunner is single-use; create a new instance for each run")
        XCTAssertNil(sequential.value)
        XCTAssertEqual(starts.value, 1)
    }

    func testNotebookLanguagePicksJavaScript() throws {
        let notebook = #"{"cells": [], "metadata": {"language_info": {"name": "JavaScript"}}}"#
        XCTAssertEqual(try ScriptSource.notebook(Data(notebook.utf8)).language, "javascript")
        XCTAssertThrowsError(try ScriptSource.notebook(Data("[]".utf8)))
    }

    // MARK: Helpers

    private func makeCountingConfiguration() -> URLSessionConfiguration {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CountingStreamURLProtocol.self]
        return config
    }

    private func makeCountingSession() -> URLSession {
        URLSession(configuration: makeCountingConfiguration())
    }

    private func parseReply(_ reply: String) throws -> [String: Any] {
        try XCTUnwrap(JSONSerialization.jsonObject(with: Data(reply.utf8)) as? [String: Any])
    }
}

@MainActor
private final class RunnerMemoryWidgetStore: WidgetStore {
    var widgets: [PublishedWidget] = []
    var onSave: (([PublishedWidget]) -> Void)?

    func load() -> [PublishedWidget] { widgets }

    func save(_ widgets: [PublishedWidget]) {
        self.widgets = widgets
        onSave?(widgets)
    }

    func reload() {}
}

@MainActor
private final class AsyncSignal {
    private var signalled = false
    private var waiter: CheckedContinuation<Void, Never>?

    func signal() {
        guard !signalled else { return }
        signalled = true
        let cont = waiter
        waiter = nil
        cont?.resume()
    }

    func wait() async {
        if signalled { return }
        await withCheckedContinuation { continuation in
            if signalled {
                continuation.resume()
            } else {
                waiter = continuation
            }
        }
    }
}

private final class AtomicCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return _value
    }

    func increment() {
        lock.lock()
        _value += 1
        lock.unlock()
    }
}

private final class CountingStreamTracker: @unchecked Sendable {
    private let lock = NSLock()
    private var _bytesProduced = 0
    private var _chunksProduced = 0
    private var _stopLoadingCalled = false
    private var stopWaiters: [UUID: CheckedContinuation<Bool, Never>] = [:]

    var bytesProduced: Int {
        lock.lock()
        defer { lock.unlock() }
        return _bytesProduced
    }

    var chunksProduced: Int {
        lock.lock()
        defer { lock.unlock() }
        return _chunksProduced
    }

    var stopLoadingCalled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _stopLoadingCalled
    }

    func recordChunk(size: Int) {
        lock.lock()
        _chunksProduced += 1
        _bytesProduced += size
        lock.unlock()
    }

    func markStopped() {
        lock.lock()
        _stopLoadingCalled = true
        let pending = Array(stopWaiters.values)
        stopWaiters.removeAll()
        lock.unlock()
        for waiter in pending {
            waiter.resume(returning: true)
        }
    }

    /// Waits for CFNetwork's asynchronous `URLProtocol.stopLoading()` callback
    /// up to `timeout`, returning `true` once observed.
    func waitUntilStopped(timeout: Duration = .seconds(5)) async -> Bool {
        if stopLoadingCalled { return true }
        return await withCheckedContinuation { continuation in
            let id = UUID()
            var alreadyStopped = false
            lock.lock()
            if _stopLoadingCalled {
                alreadyStopped = true
            } else {
                stopWaiters[id] = continuation
            }
            lock.unlock()
            if alreadyStopped {
                continuation.resume(returning: true)
                return
            }
            Task.detached { [weak self] in
                try? await Task.sleep(for: timeout)
                self?.expireStopWaiter(id)
            }
        }
    }

    private func expireStopWaiter(_ id: UUID) {
        lock.lock()
        let waiter = stopWaiters.removeValue(forKey: id)
        lock.unlock()
        waiter?.resume(returning: false)
    }
}

/// Demand-driven gate that paces `CountingStreamURLProtocol` against
/// `BoundedFetchDelegate`'s acceptance callbacks instead of fixed timers.
///
/// Chunk `0` waits until `onResponseAllowed` (or `stopLoading()`), and chunk
/// `i + 1` waits until `onBytesAccepted` reaches the cumulative bytes already
/// emitted (or `stopLoading()`). A generous `fallbackTimeout` drains the
/// stream if production code stops cancelling so broken guards fail cleanly
/// instead of hanging (#1037).
private final class CountingStreamGate: @unchecked Sendable {
    private let lock = NSLock()
    private var responseAllowed = false
    private var bytesAccepted = 0
    private var stopped = false
    private var releasedByFallback = false
    private var waiterToken = 0
    private var pendingRequiredBytes = 0
    private var pendingResume: (() -> Void)?
    private var pendingTimeout: DispatchWorkItem?
    private let fallbackTimeout: TimeInterval

    init(fallbackTimeout: TimeInterval = 5.0) {
        self.fallbackTimeout = fallbackTimeout
    }

    var fellBackToTimeout: Bool {
        lock.lock()
        defer { lock.unlock() }
        return releasedByFallback
    }

    var observer: ScriptRunner.FetchObserver {
        ScriptRunner.FetchObserver(
            onResponseAllowed: { [weak self] in self?.markResponseAllowed() },
            onBytesAccepted: { [weak self] total in self?.markBytesAccepted(total) }
        )
    }

    func markResponseAllowed() {
        let resume = unlockIfReady { responseAllowed = true }
        resume?()
    }

    func markBytesAccepted(_ totalBytes: Int) {
        let resume = unlockIfReady { bytesAccepted = max(bytesAccepted, totalBytes) }
        resume?()
    }

    func markStopped() {
        let resume = unlockIfReady { stopped = true }
        resume?()
    }

    func waitUntilReady(
        bytesEmitted: Int,
        on queue: DispatchQueue,
        then action: @escaping () -> Void
    ) {
        lock.lock()
        if isReadyLocked(for: bytesEmitted) {
            lock.unlock()
            queue.async(execute: action)
            return
        }
        waiterToken += 1
        let token = waiterToken
        pendingRequiredBytes = bytesEmitted
        pendingResume = { queue.async(execute: action) }
        let timeoutWork = DispatchWorkItem { [weak self] in
            self?.fireFallbackTimeout(token: token)
        }
        pendingTimeout = timeoutWork
        let delay = fallbackTimeout
        lock.unlock()
        queue.asyncAfter(deadline: .now() + delay, execute: timeoutWork)
    }

    private func isReadyLocked(for requiredBytes: Int) -> Bool {
        stopped || releasedByFallback || (responseAllowed && bytesAccepted >= requiredBytes)
    }

    private func unlockIfReady(_ mutate: () -> Void) -> (() -> Void)? {
        lock.lock()
        mutate()
        guard let resume = pendingResume, isReadyLocked(for: pendingRequiredBytes) else {
            lock.unlock()
            return nil
        }
        pendingResume = nil
        let timeout = pendingTimeout
        pendingTimeout = nil
        lock.unlock()
        timeout?.cancel()
        return resume
    }

    private func fireFallbackTimeout(token: Int) {
        lock.lock()
        guard waiterToken == token, let resume = pendingResume else {
            lock.unlock()
            return
        }
        releasedByFallback = true
        pendingResume = nil
        pendingTimeout = nil
        lock.unlock()
        resume()
    }
}

private final class CountingStreamURLProtocol: URLProtocol {
    struct Config: Sendable {
        var statusCode: Int
        var contentLength: Int?
        var chunks: [Data]
        var chunkDelayMs: Int
        var redirectLocation: String?
        var tracker: CountingStreamTracker
        var gate: CountingStreamGate?
    }

    private static let registryLock = NSLock()
    private static var configs: [String: Config] = [:]

    static func register(id: String, config: Config) {
        registryLock.lock()
        configs[id] = config
        registryLock.unlock()
    }

    static func unregister(id: String) {
        registryLock.lock()
        configs.removeValue(forKey: id)
        registryLock.unlock()
    }

    private static func config(for url: URL?) -> Config? {
        guard let url else { return nil }
        let id = url.lastPathComponent
        registryLock.lock()
        defer { registryLock.unlock() }
        return configs[id]
    }

    private let stopLock = NSLock()
    private var stopped = false
    private let streamQueue = DispatchQueue(label: "CountingStreamURLProtocol.stream")
    private var activeTracker: CountingStreamTracker?
    private var activeGate: CountingStreamGate?

    override class func canInit(with request: URLRequest) -> Bool {
        request.url?.host == "stream.test"
    }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    private var isStopped: Bool {
        stopLock.lock()
        defer { stopLock.unlock() }
        return stopped
    }

    override func startLoading() {
        guard let url = request.url, let config = Self.config(for: url) else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        stopLock.lock()
        if stopped {
            stopLock.unlock()
            config.gate?.markStopped()
            config.tracker.markStopped()
            return
        }
        activeTracker = config.tracker
        activeGate = config.gate
        stopLock.unlock()

        if let location = config.redirectLocation, let target = URL(string: location) {
            let redirect = HTTPURLResponse(
                url: url,
                statusCode: 302,
                httpVersion: "HTTP/1.1",
                headerFields: ["Location": location]
            )!
            client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: redirect)
            return
        }

        var headers: [String: String] = ["Content-Type": "application/octet-stream"]
        if let contentLength = config.contentLength {
            headers["Content-Length"] = "\(contentLength)"
        }
        let response = HTTPURLResponse(
            url: url,
            statusCode: config.statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        )!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)

        scheduleChunk(at: 0, bytesEmitted: 0, config: config)
    }

    private func scheduleChunk(at index: Int, bytesEmitted: Int, config: Config) {
        guard !isStopped else { return }
        if let gate = config.gate {
            gate.waitUntilReady(bytesEmitted: bytesEmitted, on: streamQueue) { [weak self] in
                self?.emitChunk(at: index, bytesEmitted: bytesEmitted, config: config)
            }
        } else if config.chunkDelayMs > 0 {
            streamQueue.asyncAfter(deadline: .now() + .milliseconds(config.chunkDelayMs)) { [weak self] in
                self?.emitChunk(at: index, bytesEmitted: bytesEmitted, config: config)
            }
        } else {
            streamQueue.async { [weak self] in
                self?.emitChunk(at: index, bytesEmitted: bytesEmitted, config: config)
            }
        }
    }

    private func emitChunk(at index: Int, bytesEmitted: Int, config: Config) {
        guard !isStopped else { return }
        guard index < config.chunks.count else {
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let chunk = config.chunks[index]
        config.tracker.recordChunk(size: chunk.count)
        client?.urlProtocol(self, didLoad: chunk)
        scheduleChunk(at: index + 1, bytesEmitted: bytesEmitted + chunk.count, config: config)
    }

    override func stopLoading() {
        stopLock.lock()
        stopped = true
        let tracker = activeTracker
        let gate = activeGate
        stopLock.unlock()
        gate?.markStopped()
        tracker?.markStopped()
    }
}
