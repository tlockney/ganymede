import DeviceBridge
import XCTest

/// ServerHost against the real static library: start, serve, stop.
final class ServerHostTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let web = dir.appendingPathComponent("web")
        try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
        try "<!doctype html><title>ganymede-ui test</title>"
            .write(to: web.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func config(_ extra: [String: Any] = [:]) -> [String: Any] {
        [
            "root_dir": dir.path,
            "static_dir": dir.appendingPathComponent("web").path,
            "cookie_secret_file": dir.appendingPathComponent("cookie_secret").path,
            "port": 0,
        ].merging(extra) { $1 }
    }

    /// GETs `url`.
    private func get(_ url: URL) throws -> (Int, String) {
        var result: Result<(Int, String), Error>?
        let done = expectation(description: url.absoluteString)
        URLSession.shared.dataTask(with: url) { data, response, error in
            if let error {
                result = .failure(error)
            } else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                result = .success((status, String(decoding: data ?? Data(), as: UTF8.self)))
            }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        return try XCTUnwrap(result).get()
    }

    func testServesTheWebAppAndStops() throws {
        let host = try ServerHost(config: config())
        XCTAssertEqual(host.url.host, "127.0.0.1")
        XCTAssertNotNil(host.url.query?.range(of: "token="))
        // The token becomes a cookie and the page loads, as in the app.
        let (status, body) = try get(host.url)
        XCTAssertEqual(status, 200)
        XCTAssertTrue(body.contains("ganymede-ui test"), body)
        host.stop()
        // A plain connect, not a request: on the iOS simulator URLSession
        // can call back more than 10 s after a refused connection, even
        // past its own timeout (#175).
        let port = try XCTUnwrap(host.url.port)
        XCTAssertFalse(accepts(port), "still listening on \(port) after stop()")
    }

    /// A real server refuses a port in use, so the next one is tried (#1226).
    func testAnOccupiedPortFallsBackToAnother() throws {
        let first = try ServerHost(config: config())
        defer { first.stop() }
        let taken = try XCTUnwrap(first.url.port)
        let second = try ServerPorts.open(onFirstOf: [taken, 0]) { port in
            try ServerHost(config: config(["port": port]))
        }
        defer { second.stop() }
        XCTAssertNotEqual(try XCTUnwrap(second.url.port), taken)
    }

    /// Whether 127.0.0.1 accepts a TCP connection on `port`. With nothing
    /// listening, connect fails at once with ECONNREFUSED.
    private func accepts(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
            }
        }
    }

    /// The app tells the page where kernels run with `kernels=` next to
    /// the token; the server's login redirect drops only the token.
    func testLoginRedirectKeepsTheKernelsParameter() throws {
        let host = try ServerHost(config: config())
        defer { host.stop() }
        var parts = URLComponents(url: host.url, resolvingAgainstBaseURL: false)!
        parts.queryItems = (parts.queryItems ?? []) + [URLQueryItem(name: "kernels", value: "page")]
        var landed: URL?
        let done = expectation(description: "redirect")
        URLSession.shared.dataTask(with: parts.url!) { _, response, _ in
            landed = response?.url
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        XCTAssertEqual(landed?.query, "kernels=page")
    }

    /// The Mac app serves `/` and opens a window's notebook by its absolute
    /// path (`WindowTarget`): the login redirect keeps `open`, and the
    /// contents API finds the file under that path.
    func testServesNotebooksByAbsolutePathFromTheRoot() throws {
        let notebook = dir.appendingPathComponent("Io & Europa+.ipynb")
        try #"{"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}"#
            .write(to: notebook, atomically: true, encoding: .utf8)
        let host = try ServerHost(config: config(["root_dir": "/"]))
        defer { host.stop() }
        let path = notebook.resolvingSymlinksInPath().path
        let page = WindowTarget.file(URL(fileURLWithPath: path)).pageURL(server: host.url, kernels: "server")

        var landed: URL?
        let done = expectation(description: "redirect")
        URLSession.shared.dataTask(with: page) { _, response, _ in
            landed = response?.url
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        // The redirect form-encodes the query (space as `+`); the page reads
        // it with URLSearchParams, so decode it the same way.
        let items = URLComponents(url: try XCTUnwrap(landed), resolvingAgainstBaseURL: false)?
            .percentEncodedQueryItems ?? []
        let open = items.first { $0.name == "open" }?.value?
            .replacingOccurrences(of: "+", with: " ").removingPercentEncoding
        XCTAssertEqual(open, path)
        XCTAssertNil(items.first { $0.name == "token" })

        let token = try XCTUnwrap(
            URLComponents(url: host.url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "token" }?.value
        )
        var contents = URLComponents(url: host.url, resolvingAgainstBaseURL: false)!
        contents.query = nil
        contents.path = "/api/contents" + path
        var request = URLRequest(url: contents.url!)
        request.setValue("token \(token)", forHTTPHeaderField: "Authorization")
        var status = 0
        var body = ""
        let fetched = expectation(description: "contents")
        URLSession.shared.dataTask(with: request) { data, response, _ in
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            body = String(decoding: data ?? Data(), as: UTF8.self)
            fetched.fulfill()
        }.resume()
        wait(for: [fetched], timeout: 10)
        XCTAssertEqual(status, 200, body)
        XCTAssertTrue(body.contains(#""type":"notebook""#), body)
    }

    /// A server whose kernels run on another one (`gateway_url`), here a
    /// second in-process server, accepts `gateway_name` (#851) and reports it
    /// in `/api/kernelspecs` rather than falling back to the URL's host.
    func testKernelServerConfigIsAccepted() throws {
        let remote = try ServerHost(config: config(["token": "remote"]))
        defer { remote.stop() }
        var base = URLComponents(url: remote.url, resolvingAgainstBaseURL: false)!
        base.query = nil
        let local = try ServerHost(config: config([
            "gateway_url": base.url!.absoluteString,
            "gateway_token": "remote",
            "gateway_name": "workmbp",
            "cookie_secret_file": dir.appendingPathComponent("local_secret").path,
        ]))
        defer { local.stop() }
        var specsURL = local.url
        specsURL.appendPathComponent("api/kernelspecs")
        let (status, body) = try get(specsURL)
        XCTAssertEqual(status, 200, body)
        let parsed = try XCTUnwrap(KernelSpecs(json: Data(body.utf8)))
        XCTAssertEqual(parsed.remote?.name, "workmbp")
    }

    /// `method path` with `body` and the server's token; the status and body.
    private func request(_ host: ServerHost, _ method: String, _ path: String, _ body: String? = nil) throws -> (Int, String) {
        var parts = URLComponents(url: host.url, resolvingAgainstBaseURL: false)!
        let token = parts.queryItems?.first { $0.name == "token" }?.value ?? ""
        parts.query = nil
        parts.path = path
        var request = URLRequest(url: parts.url!)
        request.httpMethod = method
        request.setValue("token \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.httpBody = Data(body.utf8)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        var result: Result<(Int, String), Error>?
        let done = expectation(description: "\(method) \(path)")
        URLSession.shared.dataTask(with: request) { data, response, error in
            if let error {
                result = .failure(error)
            } else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                result = .success((status, String(decoding: data ?? Data(), as: UTF8.self)))
            }
            done.fulfill()
        }.resume()
        wait(for: [done], timeout: 10)
        return try XCTUnwrap(result).get()
    }

    /// Polls `check` until it is true.
    private func eventually(_ what: String, timeout: TimeInterval = 20, _ check: () throws -> Bool) rethrows {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try check() { return }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTFail("timed out waiting for \(what)")
    }

    /// A kernel the app registers (ganymede#266): the server starts it with
    /// the notebook's path, messages it, restarts it when the system ends
    /// it, and stops it; nothing from a stopped run gets through.
    func testRunsAKernelTheAppRegisters() throws {
        let host = try ServerHost(config: config())
        defer { host.stop() }
        let app = FakeAppKernel()
        try host.register(spec: ["name": "app-ts", "display_name": "TypeScript (in app)", "language": "typescript"]) {
            event, kernels in app.handle(event, kernels)
        }
        XCTAssertThrowsError(try host.register(spec: ["name": "app-ts"]) { _, _ in }, "a name registers once")

        let (listed, specs) = try request(host, "GET", "/api/kernelspecs")
        XCTAssertEqual(listed, 200)
        XCTAssertTrue(specs.contains(#""app-ts""#), specs)

        let (created, session) = try request(
            host, "POST", "/api/sessions",
            #"{"path": "Trip.ipynb", "type": "notebook", "name": "Trip.ipynb", "kernel": {"name": "app-ts"}}"#)
        XCTAssertEqual(created, 201, session)
        let object = try JSONSerialization.jsonObject(with: Data(session.utf8)) as? [String: Any]
        let id = try XCTUnwrap((object?["kernel"] as? [String: Any])?["id"] as? String)
        let idle: () throws -> Bool = {
            try self.request(host, "GET", "/api/kernels/\(id)").1.contains(#""execution_state":"idle""#)
        }
        try eventually("the kernel", idle)
        XCTAssertEqual(app.starts.count, 1)
        XCTAssertTrue(AppKernels.notebook(in: app.starts[0])?.hasSuffix("Trip.ipynb") == true, app.starts[0])
        XCTAssertTrue(host.kernels.isLive(id))

        // The system ends it: the server starts it again, under the same id.
        let first = try XCTUnwrap(app.run(of: id))
        host.kernels.ended(id, run: first, reason: "lost")
        // Not `isLive`: the server may already have restarted it on its
        // own thread. The ended run takes nothing either way.
        XCTAssertFalse(host.kernels.deliver(id, run: first, channel: "iopub", message: FakeAppKernel.status(id, "busy")),
                       "the ended run takes nothing")
        eventually("the restart") { app.starts.count == 2 }
        try eventually("the restarted kernel", idle)
        // A late message from the first run doesn't reach the second.
        let second = try XCTUnwrap(app.run(of: id))
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(host.kernels.deliver(id, run: first, channel: "iopub", message: FakeAppKernel.status(id, "busy")),
                       "the first run takes nothing more")
        host.kernels.ended(id, run: first, reason: "exited")
        XCTAssertTrue(host.kernels.isLive(id), "the first run's end doesn't end the second")

        let (deleted, _) = try request(host, "DELETE", "/api/kernels/\(id)")
        XCTAssertEqual(deleted, 204)
        XCTAssertEqual(app.stops, [id])
        XCTAssertFalse(host.kernels.isLive(id))
        XCTAssertFalse(host.kernels.deliver(id, run: second, channel: "iopub", message: FakeAppKernel.status(id, "idle")),
                       "a stopped kernel takes nothing more")
    }

    /// The server reports `pending` before the rename into place and `wrote`
    /// after restamping (ganymede#942), with the file's canonical path and
    /// stamps in `FileStamp`'s format, which closes the stamp race on kept
    /// answers (#584, #949).
    func testReportsItsWritesWithStampsInFileStampsFormat() throws {
        let notebook = dir.appendingPathComponent("Callisto.ipynb")
        let text = #"{"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}"#
        try text.write(to: notebook, atomically: true, encoding: .utf8)
        let path = notebook.resolvingSymlinksInPath().path
        let host = try ServerHost(config: config(["root_dir": "/"]))
        defer { host.stop() }
        final class Reports: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(kind: String, path: String, before: String?, after: String?, disk: String?)] = []
            var all: [(kind: String, path: String, before: String?, after: String?, disk: String?)] { lock.withLock { items } }
            func add(_ kind: String, _ path: String, _ before: String?, _ after: String?) {
                let disk = FileStamp.of(path)
                lock.withLock { items.append((kind, path, before, after, disk)) }
            }
        }
        let reports = Reports()
        host.setWriteCallbacks(
            pending: { reports.add("pending", $0, $1, $2) },
            wrote: { reports.add("wrote", $0, $1, $2) },
            cancelled: { reports.add("cancelled", $0, $1, $2) })
        let before = try XCTUnwrap(FileStamp.of(path))
        let content = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)))
        let body = String(decoding: try JSONSerialization.data(withJSONObject: [
            "type": "notebook", "format": "json", "content": content,
        ]), as: UTF8.self)
        let (status, reply) = try request(host, "PUT", "/api/contents" + path, body)
        XCTAssertTrue((200..<300).contains(status), reply)
        try eventually("pending and wrote reports") { reports.all.count >= 2 }
        let events = reports.all
        XCTAssertEqual(events.map(\.kind), ["pending", "wrote"])
        let pending = events[0]
        let wrote = events[1]
        let after = try XCTUnwrap(FileStamp.of(path))
        XCTAssertEqual(pending.path, FileStamp.canonical(path), "the canonical path")
        XCTAssertEqual(pending.before, before, "the stamp before, as FileStamp makes it")
        XCTAssertEqual(pending.after, after, "temp file stamp matches final stamp after rename")
        XCTAssertEqual(pending.disk, before, "pending runs before the rename changes disk")
        XCTAssertEqual(wrote.path, FileStamp.canonical(path))
        XCTAssertEqual(wrote.before, before)
        XCTAssertEqual(wrote.after, after)
        XCTAssertEqual(wrote.disk, after)
        XCTAssertNotEqual(before, after)
    }

    /// Chunked uploads report `pending` with the planned stamp on chunk 1
    /// (atomic write) and `pending` with `after == nil` on later chunks
    /// (in-place append), each followed by `wrote` with the resulting stamp.
    func testChunkedWriteReportsNilPendingAfterForInPlaceAppend() throws {
        let file = dir.appendingPathComponent("Europa.txt")
        let path = file.resolvingSymlinksInPath().path
        let host = try ServerHost(config: config(["root_dir": "/"]))
        defer { host.stop() }
        final class Reports: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(kind: String, path: String, before: String?, after: String?)] = []
            var all: [(kind: String, path: String, before: String?, after: String?)] { lock.withLock { items } }
            func add(_ kind: String, _ path: String, _ before: String?, _ after: String?) {
                lock.withLock { items.append((kind, path, before, after)) }
            }
        }
        let reports = Reports()
        host.setWriteCallbacks(
            pending: { reports.add("pending", $0, $1, $2) },
            wrote: { reports.add("wrote", $0, $1, $2) },
            cancelled: { reports.add("cancelled", $0, $1, $2) })

        let chunk1Body = String(decoding: try JSONSerialization.data(withJSONObject: [
            "type": "file", "format": "text", "content": "part-1-", "chunk": 1,
        ]), as: UTF8.self)
        let (s1, r1) = try request(host, "PUT", "/api/contents" + path, chunk1Body)
        XCTAssertTrue((200..<300).contains(s1), r1)
        let afterChunk1 = try XCTUnwrap(FileStamp.of(path))

        let chunk2Body = String(decoding: try JSONSerialization.data(withJSONObject: [
            "type": "file", "format": "text", "content": "part-2", "chunk": -1,
        ]), as: UTF8.self)
        let (s2, r2) = try request(host, "PUT", "/api/contents" + path, chunk2Body)
        XCTAssertTrue((200..<300).contains(s2), r2)
        let afterChunk2 = try XCTUnwrap(FileStamp.of(path))

        try eventually("chunk reports") { reports.all.count >= 4 }
        let events = reports.all
        XCTAssertEqual(events.map(\.kind), ["pending", "wrote", "pending", "wrote"])
        XCTAssertEqual(events[0].before, nil)
        XCTAssertEqual(events[0].after, afterChunk1)
        XCTAssertEqual(events[1].before, nil)
        XCTAssertEqual(events[1].after, afterChunk1)
        XCTAssertEqual(events[2].before, afterChunk1)
        XCTAssertNil(events[2].after, "in-place chunk append cannot know its stamp before writing")
        XCTAssertEqual(events[3].before, afterChunk1)
        XCTAssertEqual(events[3].after, afterChunk2)
    }

    /// When a write fails after `pending` has already fired (for example,
    /// rename into place fails with EISDIR), the server calls `cancelled`
    /// with the same `before` and `after` stamps and never calls `wrote`.
    func testCancelledWriteCallbackFiresWhenRenameFails() throws {
        let file = dir.appendingPathComponent("Io.txt")
        try "seed".write(to: file, atomically: true, encoding: .utf8)
        let path = file.resolvingSymlinksInPath().path
        let before = try XCTUnwrap(FileStamp.of(path))
        let host = try ServerHost(config: config(["root_dir": "/"]))
        defer { host.stop() }
        final class Reports: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [(kind: String, path: String, before: String?, after: String?)] = []
            var all: [(kind: String, path: String, before: String?, after: String?)] { lock.withLock { items } }
            func add(_ kind: String, _ path: String, _ before: String?, _ after: String?) {
                lock.withLock { items.append((kind, path, before, after)) }
            }
        }
        let reports = Reports()
        let log = ServerWriteLog()
        host.setWriteCallbacks(
            pending: { p, b, a in
                log.begin(path: p, before: b, after: a)
                reports.add("pending", p, b, a)
                // Swap the target for a directory right before `rename(tmp, path)`
                // so the rename fails with EISDIR and triggers `cancelled`.
                try? FileManager.default.removeItem(atPath: p)
                try? FileManager.default.createDirectory(atPath: p, withIntermediateDirectories: false)
            },
            wrote: { p, b, a in
                log.record(path: p, before: b, after: a)
                reports.add("wrote", p, b, a)
            },
            cancelled: { p, b, a in
                log.cancel(path: p, before: b, after: a)
                reports.add("cancelled", p, b, a)
            })
        let body = String(decoding: try JSONSerialization.data(withJSONObject: [
            "type": "file", "format": "text", "content": "replaced",
        ]), as: UTF8.self)
        let (status, _) = try request(host, "PUT", "/api/contents" + path, body)
        XCTAssertFalse((200..<300).contains(status), "rename over a directory must fail")
        try eventually("pending and cancelled reports") { reports.all.count >= 2 }
        let events = reports.all
        XCTAssertEqual(events.map(\.kind), ["pending", "cancelled"])
        XCTAssertEqual(events[0].before, before)
        XCTAssertNotNil(events[0].after)
        XCTAssertEqual(events[1].path, events[0].path)
        XCTAssertEqual(events[1].before, events[0].before)
        XCTAssertEqual(events[1].after, events[0].after)
        let plannedAfter = try XCTUnwrap(events[0].after)
        XCTAssertEqual(
            log.explain(path: events[0].path, from: before, to: plannedAfter),
            .unexplained,
            "cancelled callback cleared the pending entry from ServerWriteLog")
    }

    /// Clearing write callbacks with all-nil stops reporting and releases
    /// the previous callback context; setting callbacks on a stopped server
    /// releases the context immediately instead of leaking it.
    func testWriteCallbacksReleaseOnClearReplaceAndStoppedServer() throws {
        final class Token: @unchecked Sendable {
            private let onDeinit: @Sendable () -> Void
            init(_ onDeinit: @escaping @Sendable () -> Void) { self.onDeinit = onDeinit }
            deinit { onDeinit() }
        }
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            var count: Int { lock.withLock { value } }
            func inc() { lock.withLock { value += 1 } }
        }
        let freed = Counter()
        let host = try ServerHost(config: config(["root_dir": "/"]))
        do {
            let first = Token { freed.inc() }
            host.setWriteCallbacks(wrote: { _, _, _ in _ = first })
        }
        XCTAssertEqual(freed.count, 0)
        // Clearing with all-nil releases the first context.
        host.setWriteCallbacks()
        XCTAssertEqual(freed.count, 1)
        do {
            let second = Token { freed.inc() }
            host.setWriteCallbacks(pending: { _, _, _ in _ = second })
        }
        host.stop()
        XCTAssertEqual(freed.count, 2, "stopping the server releases the active context")
        do {
            let afterStop = Token { freed.inc() }
            host.setWriteCallbacks(wrote: { _, _, _ in _ = afterStop })
        }
        XCTAssertEqual(freed.count, 3, "setting callbacks on a stopped server releases immediately")
    }

    /// `KeptAnswers.watch` sets the observer the app uses: a write the
    /// server makes lands in `ServerWriteLog.shared` (with `pending` before
    /// the rename so a concurrent check during the write never drops),
    /// which is what lets a kept answer's check follow the stamp.
    func testWatchRecordsTheServersWritesInTheSharedLog() throws {
        let notebook = dir.appendingPathComponent("Ganymede.ipynb")
        let text = #"{"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}"#
        try text.write(to: notebook, atomically: true, encoding: .utf8)
        let path = notebook.resolvingSymlinksInPath().path
        let host = try ServerHost(config: config(["root_dir": "/"]))
        defer { host.stop() }
        // A no-op for the main actor: this test is about the shared log, and
        // leaves the app's real stores alone.
        KeptAnswers.watch(host) { _, _, _ in }
        let before = try XCTUnwrap(FileStamp.of(path))
        let canonical = FileStamp.canonical(path)

        // Poll `FileStamp.verdict` continuously on a background thread while
        // the server saves repeatedly: it must never observe `.drop`.
        final class PollState: @unchecked Sendable {
            private let lock = NSLock()
            private var _stopped = false
            private var _dropped = false
            var stopped: Bool { lock.withLock { _stopped } }
            var dropped: Bool { lock.withLock { _dropped } }
            func stop() { lock.withLock { _stopped = true } }
            func markDropped() { lock.withLock { _dropped = true } }
        }
        let poll = PollState()
        let pollingDone = expectation(description: "polling stopped")
        DispatchQueue.global(qos: .userInitiated).async {
            while !poll.stopped {
                let now = FileStamp.of(path)
                if FileStamp.verdict(was: before, now: now, path: path, log: ServerWriteLog.shared) == .drop {
                    poll.markDropped()
                }
            }
            pollingDone.fulfill()
        }
        let content = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)))
        for i in 0..<5 {
            var updated = content as! [String: Any]
            updated["metadata"] = ["save": i]
            let body = String(decoding: try JSONSerialization.data(withJSONObject: [
                "type": "notebook", "format": "json", "content": updated,
            ]), as: UTF8.self)
            let (status, reply) = try request(host, "PUT", "/api/contents" + path, body)
            XCTAssertTrue((200..<300).contains(status), reply)
        }
        poll.stop()
        wait(for: [pollingDone], timeout: 10)
        XCTAssertFalse(poll.dropped, "verdict must never drop during the rename-to-wrote window")
        try eventually("the write in the shared log") {
            guard let after = FileStamp.of(path), after != before else { return false }
            return ServerWriteLog.shared.leads(path: canonical, from: before, to: after)
        }
    }

    /// The stores hear of the server's write through the main-actor hop in
    /// `KeptAnswers.watch`, and their stamps move with the file's. The
    /// stores have no log, so only the hop can move them. The main thread
    /// must keep running for the hop, so this polls the run loop.
    @MainActor
    func testWatchMovesTheStoresStampsThroughTheMainActor() throws {
        let notebook = dir.appendingPathComponent("Himalia.ipynb")
        let text = #"{"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}"#
        try text.write(to: notebook, atomically: true, encoding: .utf8)
        let path = notebook.resolvingSymlinksInPath().path
        let before = try XCTUnwrap(FileStamp.of(path))
        let suite = "ServerHostTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let links = URLRunPermissions(defaults: defaults, log: nil)
        links.allow(URL(fileURLWithPath: path), sendingTo: nil)
        let ledgerStore = UserDefaultsLedgerStore(key: "ledger", defaults: defaults)
        let ledger = PermissionLedger(store: ledgerStore, log: nil)
        ledger.record(.always, notebook: path, capability: "location")
        let folderStore = UserDefaultsFolderStore(key: "folders", defaults: defaults)
        folderStore.save([FolderGrant(id: "F1", notebook: path, name: "Data", writable: false, bookmark: Data([1]), stamp: before)])
        let folders = FolderGrants(store: folderStore, log: nil)
        let shareStore = ShareNotebooks(folder: dir.appendingPathComponent("Share"))
        let shareEntry = try shareStore.add(notebook)
        XCTAssertEqual(ledgerStore.load().map(\.stamp), [before], "stamped with the file as it is")

        let host = try ServerHost(config: config(["root_dir": "/"]))
        defer { host.stop() }
        KeptAnswers.watch(host) { path, before, after in
            KeptAnswers.serverWrote(
                path: path, before: before, after: after,
                links: links, ledger: ledger, folders: folders, shareNotebooks: shareStore)
        }
        var content = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
        content["metadata"] = ["refreshed": true]
        let body = String(decoding: try JSONSerialization.data(withJSONObject: [
            "type": "notebook", "format": "json", "content": content,
        ]), as: UTF8.self)
        let (status, reply) = try request(host, "PUT", "/api/contents" + path, body)
        XCTAssertTrue((200..<300).contains(status), reply)

        let after = try XCTUnwrap(FileStamp.of(path))
        XCTAssertNotEqual(after, before)
        let moved = {
            ledgerStore.load().map(\.stamp) == [after] && folderStore.load().map(\.stamp) == [after]
                && (defaults.dictionary(forKey: URLRunPermissions.stampsKey) as? [String: String])?.values.sorted() == [after]
                && (try? shareStore.data(for: shareEntry)) == (try? Data(contentsOf: notebook))
        }
        let deadline = Date().addingTimeInterval(20)
        while Date() < deadline, !moved() {
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(ledgerStore.load().map(\.stamp), [after], "the ledger")
        XCTAssertEqual(folderStore.load().map(\.stamp), [after], "the folders")
        XCTAssertEqual((defaults.dictionary(forKey: URLRunPermissions.stampsKey) as? [String: String])?.values.sorted(), [after], "the links")
        XCTAssertEqual(try shareStore.data(for: shareEntry), try Data(contentsOf: notebook), "the share-sheet copy")
    }

    func testFailureThrowsTheServersMessage() {
        XCTAssertThrowsError(try ServerHost(config: config(["root_dir": "/no/such/dir"]))) { error in
            XCTAssertTrue(error.localizedDescription.contains("/no/such/dir"), "\(error)")
        }
    }

    /// Multi-root mode (`ganymede` v0.19.1, ganymede-ui#465): serves named
    /// mounts concurrently, keeps the virtual root read-only, attaches and
    /// detaches mounts live via FFI, rejects overlaps/duplicates, and drains
    /// running registered kernels when a mount is removed off the main thread.
    func testMultiRootMountsServeAddRemoveAndDrain() throws {
        let folderA = dir.appendingPathComponent("Ganymede", isDirectory: true)
        let folderB = dir.appendingPathComponent("Notes", isDirectory: true)
        let folderBSub = folderB.appendingPathComponent("Sub", isDirectory: true)
        try FileManager.default.createDirectory(at: folderA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: folderBSub, withIntermediateDirectories: true)
        let emptyNb = #"{"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}"#
        try emptyNb.write(to: folderA.appendingPathComponent("a.ipynb"), atomically: true, encoding: .utf8)
        try emptyNb.write(to: folderB.appendingPathComponent("b.ipynb"), atomically: true, encoding: .utf8)

        let multiConfig: [String: Any] = [
            "mounts": [
                ["name": "Ganymede", "path": folderA.path, "read_only": false],
            ],
            "static_dir": dir.appendingPathComponent("web").path,
            "cookie_secret_file": dir.appendingPathComponent("cookie_secret").path,
            "port": 0,
        ]
        let host = try ServerHost(config: multiConfig)
        defer { host.stop() }

        // Initial mount listed via both FFI and HTTP API; virtual root is read-only.
        let initialMounts = try host.mounts()
        XCTAssertEqual(initialMounts.map(\.name), ["Ganymede"])
        XCTAssertEqual(initialMounts.map(\.writable), [true])

        let (rootStatus, rootBody) = try request(host, "GET", "/api/contents")
        XCTAssertEqual(rootStatus, 200, rootBody)
        XCTAssertTrue(rootBody.contains(#""writable":false"#), rootBody)
        XCTAssertTrue(rootBody.contains(#""name":"Ganymede""#), rootBody)

        let (createAtRootStatus, _) = try request(host, "POST", "/api/contents", #"{"type":"notebook"}"#)
        XCTAssertEqual(createAtRootStatus, 403)
        let (deleteMountStatus, _) = try request(host, "DELETE", "/api/contents/Ganymede")
        XCTAssertEqual(deleteMountStatus, 403)

        // Attach second folder live via FFI and verify concurrent serving.
        try host.addMount(name: "Notes", path: folderB.path)
        XCTAssertEqual(try host.mounts().map(\.name), ["Ganymede", "Notes"])

        let (mountsStatus, mountsBody) = try request(host, "GET", "/api/mounts")
        XCTAssertEqual(mountsStatus, 200, mountsBody)
        XCTAssertTrue(mountsBody.contains(#""name":"Ganymede""#), mountsBody)
        XCTAssertTrue(mountsBody.contains(#""name":"Notes""#), mountsBody)

        let (aStatus, aBody) = try request(host, "GET", "/api/contents/Ganymede/a.ipynb")
        XCTAssertEqual(aStatus, 200, aBody)
        let (bStatus, bBody) = try request(host, "GET", "/api/contents/Notes/b.ipynb")
        XCTAssertEqual(bStatus, 200, bBody)

        // Case-insensitive duplicate name and overlapping subdirectory are rejected.
        XCTAssertThrowsError(try host.addMount(name: "notes", path: dir.path))
        XCTAssertThrowsError(try host.addMount(name: "Sub", path: folderBSub.path))

        // Start a registered in-app kernel in the second mount, then remove the
        // mount off the main thread so drain stops the kernel without deadlock.
        let app = FakeAppKernel()
        try host.register(spec: ["name": "app-ts", "display_name": "TypeScript (in app)", "language": "typescript"]) {
            event, kernels in app.handle(event, kernels)
        }
        let (created, session) = try request(
            host, "POST", "/api/sessions",
            #"{"path": "Notes/b.ipynb", "type": "notebook", "name": "b.ipynb", "kernel": {"name": "app-ts"}}"#
        )
        XCTAssertEqual(created, 201, session)
        let object = try JSONSerialization.jsonObject(with: Data(session.utf8)) as? [String: Any]
        let id = try XCTUnwrap((object?["kernel"] as? [String: Any])?["id"] as? String)
        try eventually("kernel in second mount becomes idle") {
            try self.request(host, "GET", "/api/kernels/\(id)").1.contains(#""execution_state":"idle""#)
        }
        XCTAssertTrue(AppKernels.notebook(in: app.starts[0])?.hasSuffix("b.ipynb") == true, app.starts[0])

        var removeError: Error?
        let removed = expectation(description: "removeMount drains off main thread")
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try host.removeMount(name: "Notes")
            } catch {
                removeError = error
            }
            removed.fulfill()
        }
        wait(for: [removed], timeout: 15)
        XCTAssertNil(removeError)

        // Removed mount's kernel stopped, its paths return 404, and Ganymede still serves.
        XCTAssertTrue(app.stops.contains(id), "removing a mount stops its kernels")
        XCTAssertEqual(try host.mounts().map(\.name), ["Ganymede"])
        let (goneStatus, _) = try request(host, "GET", "/api/contents/Notes/b.ipynb")
        XCTAssertEqual(goneStatus, 404)
        let (stillThereStatus, _) = try request(host, "GET", "/api/contents/Ganymede/a.ipynb")
        XCTAssertEqual(stillThereStatus, 200)
    }

    /// When `isIdle()` flips to `false` while a liveness probe is awaiting
    /// (for example, `open(folder:)` sets `error != nil` without bumping
    /// `startsRequested`), `ServerResumeGate` must skip restarting and clear
    /// its in-flight task so subsequent probes run normally (#1033).
    @MainActor
    func testServerResumeGateSkipsRestartWhenIdleFlipsFalseMidProbe() async {
        final class GateProbeLatch: @unchecked Sendable {
            private let lock = NSLock()
            private var started = false
            private var startedWaiter: CheckedContinuation<Void, Never>?
            private var finishWaiter: CheckedContinuation<Bool, Never>?
            private var pendingResult: Bool?
            private var count = 0

            var calls: Int { lock.withLock { count } }

            func waitForStart() async {
                await withCheckedContinuation { cont in
                    let alreadyStarted = lock.withLock { () -> Bool in
                        if started { return true }
                        startedWaiter = cont
                        return false
                    }
                    if alreadyStarted { cont.resume() }
                }
            }

            func wait() async -> Bool {
                await withCheckedContinuation { cont in
                    let (startCont, buffered) = lock.withLock { () -> (CheckedContinuation<Void, Never>?, Bool?) in
                        count += 1
                        started = true
                        let s = startedWaiter
                        startedWaiter = nil
                        if let r = pendingResult {
                            pendingResult = nil
                            return (s, r)
                        }
                        finishWaiter = cont
                        return (s, nil)
                    }
                    startCont?.resume()
                    if let buffered { cont.resume(returning: buffered) }
                }
            }

            func finish(_ alive: Bool) {
                let cont = lock.withLock { () -> CheckedContinuation<Bool, Never>? in
                    if let c = finishWaiter {
                        finishWaiter = nil
                        return c
                    }
                    pendingResult = alive
                    return nil
                }
                cont?.resume(returning: alive)
            }
        }

        let gate = ServerResumeGate()
        let url = URL(string: "http://127.0.0.1:8888/")!
        let latch = GateProbeLatch()
        let starts = 1 // Kept constant so only the post-await `isIdle()` guard can suppress restart.
        var idle = true
        var restarts = 0

        let task = Task { @MainActor in
            await gate.resumeIfNeeded(
                serverURL: { url },
                startsRequested: { starts },
                isIdle: { idle },
                probe: { _ in await latch.wait() },
                restart: { restarts += 1 }
            )
        }

        await latch.waitForStart()
        XCTAssertEqual(latch.calls, 1, "Pre-probe isIdle() was true, so the probe must start")
        idle = false
        latch.finish(false)
        await task.value

        XCTAssertEqual(restarts, 0, "Flipping isIdle() to false mid-probe must skip restarting even when startsRequested is unchanged")

        // Verify `inFlight` cleared so a later dead probe while idle DOES restart.
        idle = true
        let secondLatch = GateProbeLatch()
        secondLatch.finish(false)
        await gate.resumeIfNeeded(
            serverURL: { url },
            startsRequested: { starts },
            isIdle: { idle },
            probe: { _ in await secondLatch.wait() },
            restart: { restarts += 1 }
        )
        XCTAssertEqual(secondLatch.calls, 1)
        XCTAssertEqual(restarts, 1, "Subsequent dead probe while idle must restart normally")
    }
}

/// Answers kernel_info and shutdown requests on a background queue, as the
/// app's kernel page does through the main thread.
private final class FakeAppKernel: @unchecked Sendable {
    private let lock = NSLock()
    private var _starts: [String] = []
    private var _stops: [String] = []
    private var runs: [String: Int] = [:]
    var starts: [String] { lock.withLock { _starts } }
    func run(of kernel: String) -> Int? { lock.withLock { runs[kernel] } }
    var stops: [String] { lock.withLock { _stops } }
    private let queue = DispatchQueue(label: "fake-app-kernel")

    func handle(_ event: KernelEvent, _ kernels: RegisteredKernels) {
        switch event {
        case .start(let kernel, let run, let launch):
            lock.withLock {
                _starts.append(launch)
                runs[kernel] = run
            }
        case .stop(let kernel):
            lock.withLock { _stops.append(kernel) }
        case .send(let kernel, let channel, let message):
            guard let request = try? JSONSerialization.jsonObject(with: Data(message.utf8)) as? [String: Any],
                  let header = request["header"] as? [String: Any],
                  let type = header["msg_type"] as? String
            else { return }
            guard let run = self.run(of: kernel) else { return }
            let reply: (String, [String: Any])
            switch type {
            case "kernel_info_request":
                reply = ("kernel_info_reply", [
                    "status": "ok", "protocol_version": "5.3", "implementation": "fake",
                    "implementation_version": "1", "banner": "",
                    "language_info": ["name": "typescript", "version": "5", "file_extension": ".ts"],
                ])
            case "shutdown_request":
                reply = ("shutdown_reply", ["status": "ok", "restart": false])
            default:
                return
            }
            queue.async {
                kernels.deliver(kernel, run: run, channel: "iopub", message: Self.status(kernel, "busy", parent: header))
                kernels.deliver(kernel, run: run, channel: channel,
                                message: Self.message(reply.0, reply.1, parent: header))
                kernels.deliver(kernel, run: run, channel: "iopub", message: Self.status(kernel, "idle", parent: header))
            }
        }
    }

    static func status(_ kernel: String, _ state: String, parent: [String: Any] = [:]) -> String {
        message("status", ["execution_state": state], parent: parent)
    }

    static func message(_ type: String, _ content: [String: Any], parent: [String: Any]) -> String {
        let message: [String: Any] = [
            "header": [
                "msg_id": UUID().uuidString, "msg_type": type, "session": "fake", "username": "",
                "date": "2026-11-10T00:00:00Z", "version": "5.3",
            ],
            "parent_header": parent,
            "metadata": [String: Any](),
            "content": content,
        ]
        let data = try! JSONSerialization.data(withJSONObject: message)
        return String(decoding: data, as: UTF8.self)
    }
}
