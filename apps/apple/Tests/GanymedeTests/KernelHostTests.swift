#if os(macOS)
import DeviceBridge
import WebKit
import XCTest

/// Shows nothing and never answers; counts what it was asked to close.
@MainActor
private final class SilentPresenter: DialogPresenter {
    var shown = 0
    var closed = 0
    /// The machine each dialog named, when one asked (#877).
    var askers: [String?] = []
    /// The host view handed to each dialog.
    var hosts: [DialogHost?] = []
    /// Each dialog's answer, for a test to give.
    var answers: [(DialogResult) -> Void] = []
    /// The host each dialog offered to mute, when it offered one
    /// (ganymede-ui#1222).
    var mutes: [String?] = []
    func present(
        _ dialog: Dialog, asker: String?, mute: String?, on host: DialogHost?,
        done: @escaping (DialogResult) -> Void
    ) throws -> Close {
        mutes.append(mute)
        return try present(dialog, asker: asker, on: host, done: done)
    }
    func present(_ dialog: Dialog, asker: String?, on host: DialogHost?, done: @escaping (DialogResult) -> Void) throws -> Close {
        shown += 1
        askers.append(asker)
        hosts.append(host)
        answers.append(done)
        return { [weak self] gone in
            self?.closed += 1
            gone()
        }
    }
}

/// A kernel's server that keeps what it is given.
private final class RecordingSink: KernelSink, @unchecked Sendable {
    /// Main actor only, as `AppKernels` calls it.
    var delivered: [(run: Int, channel: String, message: String)] = []
    /// What `deliver` answers; false is a server that refuses the message.
    var accepts = true
    func deliver(_ id: String, run: Int, channel: String, message: String) -> Bool {
        delivered.append((run, channel, message))
        return accepts
    }
    func ended(_ id: String, run: Int, reason: String) {}
}

/// The app's kernels on a real server (ganymede#266), and a notebook page's
/// side of them: a stand-in kernel.html answers as a kernel would, and the
/// server starts, messages, restarts and stops it like any kernel. The
/// notebook page gets only the remote `device` subset, and only from its
/// main frame.
final class KernelHostTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let web = dir.appendingPathComponent("web")
        try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
        // The UI, with a sandboxed frame that tries the bridge itself.
        try """
        <!doctype html><title>ui</title>
        <iframe sandbox="allow-scripts" srcdoc="<script>
          webkit.messageHandlers.deviceRemote.postMessage({ owner: 1, method: 'hello', params: {} })
            .then(r => parent.postMessage({ frameRemote: r }, '*'));
        </script>"></iframe>
        <script>
          window.addEventListener('message', e => { if (e.data && e.data.frameRemote) window.frameRemote = e.data.frameRemote; });
        </script>
        """.write(to: web.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
        // The kernels: answer kernel_info and shutdown requests, as
        // src/kernel-host.ts's kernels do, tagged with the start's run.
        try """
        <!doctype html><title>kernels</title>
        <script>
          const post = m => webkit.messageHandlers.kernelHost.postMessage(m);
          window.log = [];
          window.starts = [];
          const runs = {};
          const send = (kernel, channel, parent, type, content) => post({
            kernel, run: runs[kernel], op: 'message', channel,
            json: JSON.stringify({
              header: { msg_id: crypto.randomUUID(), msg_type: type, session: 'fake', username: '',
                        date: new Date().toISOString(), version: '5.3' },
              parent_header: parent, metadata: {}, content,
            }),
          });
          window.ganymedeKernelHost = {
            deliver(m) {
              window.log.push(m.op + ':' + m.kernel);
              if (m.op === 'start') {
                window.starts.push(m);
                runs[m.kernel] = m.run;
                if ((m.name ?? 'cdp-browser') !== 'python') {
                  post({ kernel: m.kernel, op: 'owner', owner: 7 });
                }
              } else if (m.op === 'stop') {
                delete runs[m.kernel];
              } else if (m.op === 'send') {
                const msg = JSON.parse(m.json);
                const type = msg.header.msg_type;
                const reply = type === 'kernel_info_request'
                  ? ['kernel_info_reply', { status: 'ok', protocol_version: '5.3', implementation: 'fake',
                      implementation_version: '1', banner: '',
                      language_info: { name: 'typescript', version: '5', file_extension: '.ts' } }]
                  : type === 'shutdown_request' ? ['shutdown_reply', { status: 'ok', restart: false }] : null;
                if (!reply) return;
                send(m.kernel, 'iopub', msg.header, 'status', { execution_state: 'busy' });
                send(m.kernel, m.channel, msg.header, reply[0], reply[1]);
                send(m.kernel, 'iopub', msg.header, 'status', { execution_state: 'idle' });
              }
            },
          };
          post({ op: 'ready' });
        </script>
        """.write(to: web.appendingPathComponent("kernel.html"), atomically: true, encoding: .utf8)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func server() throws -> ServerHost {
        try ServerHost(config: [
            "root_dir": dir.path,
            "static_dir": dir.appendingPathComponent("web").path,
            "cookie_secret_file": dir.appendingPathComponent("cookie_secret").path,
            "port": 0,
        ])
    }

    /// A notebook page that stays scheduled though it is in no window.
    @MainActor
    private func uiView() -> WKWebView {
        let config = WKWebViewConfiguration()
        config.preferences.inactiveSchedulingPolicy = .none
        return WKWebView(frame: CGRect(x: 0, y: 0, width: 400, height: 300), configuration: config)
    }

    @MainActor
    private func eval(_ view: WKWebView, _ script: String) async throws -> Any? {
        try await view.evaluateJavaScript(script)
    }

    /// Polls `script` in `view` until it is true.
    @MainActor
    private func waitFor(_ view: WKWebView, _ script: String, timeout: TimeInterval = 20) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if (try? await eval(view, script)) as? Bool == true { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("timed out waiting for \(script)")
    }

    /// Polls `check` until it is true.
    @MainActor
    private func eventually(_ what: String, timeout: TimeInterval = 20, _ check: () async throws -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if try await check() { return }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTFail("timed out waiting for \(what)")
    }

    /// `method path` on `server` with its token; the status and body.
    private func request(
        _ server: ServerHost, _ method: String, _ path: String, _ body: String? = nil
    ) async throws -> (Int, String) {
        var parts = URLComponents(url: server.url, resolvingAgainstBaseURL: false)!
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
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
    }

    /// The server starts the app's kernel for a notebook, through the kernel
    /// page, which alone has the `device` bridge; the ledger learns the
    /// notebook from the start. When the kernel page's process dies the
    /// server starts the kernel again, and a shutdown stops it.
    @MainActor
    func testRunsTheAppsKernelAsAServerKernel() async throws {
        let server = try server()
        defer { server.stop() }
        let ledger = PermissionLedger(store: MemoryLedgerStore())
        let kernels = AppKernels(device: DeviceBridge(presenter: SilentPresenter(), ledger: ledger))
        kernels.notebookRoot = dir
        try kernels.serve(server)
        let ui = uiView()
        kernels.lend(ui)
        XCTAssertTrue(kernels.webView.superview === ui)
        let (listed, specs) = try await request(server, "GET", "/api/kernelspecs")
        XCTAssertEqual(listed, 200)
        XCTAssertTrue(specs.contains(#""cdp-browser""#), specs)
        let specsJSON = try JSONSerialization.jsonObject(with: Data(specs.utf8)) as? [String: Any]
        let kernelspecs = specsJSON?["kernelspecs"] as? [String: Any]
        let inAppSpec = (kernelspecs?[AppKernels.inAppKernelName] as? [String: Any])?["spec"] as? [String: Any]
        let capabilities = (inAppSpec?["metadata"] as? [String: Any])?["capabilities"] as? [String: Any]
        XCTAssertEqual(capabilities?["device"] as? Bool, true, specs)
        XCTAssertTrue(specs.contains("in app"), specs)
        let (created, session) = try await request(
            server, "POST", "/api/sessions",
            #"{"path": "trips/Trip.ipynb", "type": "notebook", "name": "trips/Trip.ipynb", "kernel": {"name": "cdp-browser"}}"#)
        XCTAssertEqual(created, 201, session)
        let object = try JSONSerialization.jsonObject(with: Data(session.utf8)) as? [String: Any]
        let id = try XCTUnwrap((object?["kernel"] as? [String: Any])?["id"] as? String)
        let idle = { () async throws -> Bool in
            try await self.request(server, "GET", "/api/kernels/\(id)").1.contains(#""execution_state":"idle""#)
        }
        try await eventually("the kernel", idle)
        XCTAssertEqual(kernels.webView.url?.path, "/kernel.html")
        // No token: the server sets the login cookie only for a page loaded
        // with it (#557).
        XCTAssertNil(kernels.webView.url?.query)
        try await eventually("the ledger's notebook") { ledger.notebook(for: 7) != nil }
        XCTAssertEqual(ledger.notebook(for: 7)?.hasSuffix("/trips/Trip.ipynb"), true, ledger.notebook(for: 7) ?? "")

        // The device bridge answers in the kernel web view.
        let hello = try await kernels.webView.callAsyncJavaScript(
            "const r = await webkit.messageHandlers.device.postMessage({ id: 1, method: 'hello', params: {} });"
                + " return r.result.capabilities.includes('info')",
            contentWorld: .page) as? Bool
        XCTAssertEqual(hello, true)

        // The process ends: the server starts the kernel again, on a new
        // kernel page.
        _ = try await eval(kernels.webView, "window.old = true; true")
        kernels.webView.load(URLRequest(url: URL(string: "about:blank")!))
        try await waitFor(kernels.webView, "location.href === 'about:blank' && document.readyState === 'complete'")
        kernels.webViewWebContentProcessDidTerminate(kernels.webView)
        try await waitFor(kernels.webView, """
            document.readyState === 'complete' && window.old === undefined && !!window.log
              && window.log.includes('start:\(id)')
            """)
        try await eventually("the restarted kernel", idle)

        // A shutdown asks the kernel, then stops it.
        let (deleted, _) = try await request(server, "DELETE", "/api/kernels/\(id)")
        XCTAssertEqual(deleted, 204)
        try await waitFor(kernels.webView, "window.log.includes('stop:\(id)')")
        XCTAssertFalse(server.kernels.isLive(id))
    }

    /// A request sent before the kernel page is ready waits, then reaches it
    /// once, after its start (#1249); the trace says so and carries none of
    /// the message's content.
    @MainActor
    func testARequestSentBeforeTheKernelPageIsReadyReachesItOnceAfterItsStart() async throws {
        let server = try server()
        defer { server.stop() }
        let ledger = PermissionLedger(store: MemoryLedgerStore())
        let kernels = AppKernels(device: DeviceBridge(presenter: SilentPresenter(), ledger: ledger))
        kernels.notebookRoot = dir
        var lines: [String] = []
        kernels.onTrace = { lines.append($0) }
        try kernels.serve(server)
        let ui = uiView()
        kernels.lend(ui)

        // Both in one turn of the main actor, so the page can't be ready yet.
        let sink = RecordingSink()
        let launch = #"{"env": {"JPY_SESSION_NAME": "MARKER-path.ipynb", "GANYMEDE_PARAMS": "{\"a\": \"MARKER-param\"}"}}"#
        let request = #"{"header": {"msg_id": "1", "msg_type": "kernel_info_request", "session": "s", "username": "", "version": "5.3"}, "parent_header": {}, "metadata": {}, "content": {"code": "MARKER-code"}}"#
        kernels.handle(.start(kernel: "k1", run: 41, launch: launch), from: sink)
        kernels.handle(.send(kernel: "k1", channel: "shell", message: request), from: sink)

        // The stand-in page answers with busy, the reply and idle.
        try await eventually("the reply") { sink.delivered.count >= 3 }
        try await eventually("the page took both") {
            lines.filter { $0.hasPrefix("page took it: ") }.count >= 2
        }
        let log = try await eval(kernels.webView, "window.log.join()") as? String
        XCTAssertEqual(log, "start:k1,send:k1")
        let reply = try XCTUnwrap(sink.delivered.first { $0.channel == "shell" })
        XCTAssertEqual(reply.run, 41)
        XCTAssertTrue(reply.message.contains("kernel_info_reply"), reply.message)

        let start = "start kernel=k1 run=1"
        let send = "send kernel=k1 run=1 channel=shell type=kernel_info_request"
        let steps = [
            "page load started", "queued: \(start)", "queued: \(send)", "navigation committed",
            "page ready, 2 queued", "sent: \(start)", "sent: \(send)",
        ]
        let found = lines.compactMap { line in steps.first { line.hasPrefix($0) } }
        XCTAssertEqual(found, steps, lines.joined(separator: "\n"))
        XCTAssertTrue(
            lines.contains("answered: message kernel=k1 run=1 channel=shell type=kernel_info_reply"),
            lines.joined(separator: "\n"))
        XCTAssertFalse(lines.contains { $0.contains("MARKER") }, lines.joined(separator: "\n"))
        kernels.handle(.stop(kernel: "k1"), from: sink)
    }

    /// The trace says when a message goes no further: the server refuses a
    /// reply, a reply is from a run that isn't current, a request is from a
    /// server that doesn't own the kernel, or the page has no host or throws.
    /// It notes a web view in no window, and a kernel that closes itself.
    @MainActor
    func testTheTraceSaysWhereAMessageStopped() async throws {
        let server = try server()
        defer { server.stop() }
        let ledger = PermissionLedger(store: MemoryLedgerStore())
        let kernels = AppKernels(device: DeviceBridge(presenter: SilentPresenter(), ledger: ledger))
        kernels.notebookRoot = dir
        var lines: [String] = []
        kernels.onTrace = { lines.append($0) }
        try kernels.serve(server)
        let ui = uiView()
        kernels.lend(ui)

        let sink = RecordingSink()
        sink.accepts = false
        let request = #"{"header": {"msg_id": "1", "msg_type": "kernel_info_request", "session": "s", "username": "", "version": "5.3"}, "parent_header": {}, "metadata": {}, "content": {}}"#
        kernels.handle(.start(kernel: "k1", run: 41, launch: "{}"), from: sink)
        kernels.handle(.send(kernel: "k1", channel: "shell", message: request), from: sink)
        // The queued lines are written with the web view in the host window.
        XCTAssertTrue(lines.contains("queued: start kernel=k1 run=1"), lines.joined(separator: "\n"))
        kernels.webView.removeFromSuperview()
        let refused = "server refused: message kernel=k1 run=1 channel=shell type=kernel_info_reply"
        try await eventually("the refused reply") { lines.contains(refused) }
        XCTAssertFalse(lines.contains { $0.hasPrefix("answered: ") }, lines.joined(separator: "\n"))
        XCTAssertTrue(
            lines.contains("sent: start kernel=k1 run=1, web view in no window"), lines.joined(separator: "\n"))

        kernels.handle(.send(kernel: "k1", channel: "control", message: request), from: RecordingSink())
        XCTAssertTrue(
            lines.contains("dropped: send kernel=k1 channel=control type=kernel_info_request"),
            lines.joined(separator: "\n"))

        _ = try await eval(kernels.webView, """
            webkit.messageHandlers.kernelHost.postMessage(
              { kernel: 'k1', run: 999, op: 'message', channel: 'shell', json: '{}' });
            true
            """)
        try await eventually("the stale run's message") {
            lines.contains("dropped: message kernel=k1 run=999 channel=shell")
        }

        _ = try await eval(kernels.webView, "window.ganymedeKernelHost = { deliver() { throw new Error('x'); } }; true")
        kernels.handle(.send(kernel: "k1", channel: "shell", message: request), from: sink)
        try await eventually("the page's error") {
            lines.contains { $0.hasPrefix("failed: ") && $0.contains(": send kernel=k1 run=1") }
        }
        _ = try await eval(kernels.webView, "delete window.ganymedeKernelHost; true")
        kernels.handle(.send(kernel: "k1", channel: "shell", message: request), from: sink)
        try await eventually("the page without a host") {
            lines.contains { $0.hasPrefix("no kernel host in the page: send kernel=k1 run=1") }
        }

        _ = try await eval(kernels.webView, """
            webkit.messageHandlers.kernelHost.postMessage({ kernel: 'k1', run: 1, op: 'closed' });
            true
            """)
        try await eventually("the closed kernel") { lines.contains("kernel closed: closed kernel=k1 run=1") }
    }

    /// The trace says when a server on another port unloads the kernel page.
    @MainActor
    func testTheTraceSaysWhenTheKernelPageIsUnloaded() async throws {
        let first = try server()
        defer { first.stop() }
        let ledger = PermissionLedger(store: MemoryLedgerStore())
        let kernels = AppKernels(device: DeviceBridge(presenter: SilentPresenter(), ledger: ledger))
        var lines: [String] = []
        kernels.onTrace = { lines.append($0) }
        try kernels.serve(first)
        let ui = uiView()
        kernels.lend(ui)
        kernels.handle(.start(kernel: "k1", run: 1, launch: "{}"), from: RecordingSink())
        try await eventually("the page") { lines.contains { $0.hasPrefix("page ready") } }
        XCTAssertFalse(lines.contains("page unloaded"))

        let second = try server()
        defer { second.stop() }
        try kernels.serve(second)
        XCTAssertTrue(lines.contains("page unloaded"), lines.joined(separator: "\n"))
    }

    /// The trace says why a kernel page that didn't load was given up on.
    @MainActor
    func testTheTraceSaysWhenTheKernelPageFailsToLoad() throws {
        let server = try server()
        defer { server.stop() }
        let ledger = PermissionLedger(store: MemoryLedgerStore())
        let kernels = AppKernels(device: DeviceBridge(presenter: SilentPresenter(), ledger: ledger))
        var lines: [String] = []
        kernels.onTrace = { lines.append($0) }
        try kernels.serve(server)
        kernels.handle(.start(kernel: "k1", run: 1, launch: "{}"), from: RecordingSink())

        // As WebKit reports it, before the load above can finish.
        kernels.webView.navigationDelegate?.webView?(
            kernels.webView, didFailProvisionalNavigation: nil, withError: URLError(.cannotConnectToHost))
        XCTAssertTrue(lines.contains("load failed: NSURLErrorDomain -1004"), lines.joined(separator: "\n"))
        XCTAssertTrue(lines.contains { $0.hasPrefix("page ended: failed") }, lines.joined(separator: "\n"))
    }

    /// The UI tests' log file gets each line, and a second writer on it (a
    /// relaunch) appends.
    func testTheTraceFileAppendsAcrossWriters() throws {
        let url = dir.appendingPathComponent("kernel-log.txt")
        let first = try XCTUnwrap(KernelTraceFile(url: url))
        first.write("one")
        first.write("two")
        let second = try XCTUnwrap(KernelTraceFile(url: url))
        second.write("three")
        let text = try String(contentsOf: url, encoding: .utf8)
        // Each line is a time stamp, a space, then what was written.
        XCTAssertEqual(
            text.split(separator: "\n").map { String($0.drop { $0 != " " }.dropFirst()) },
            ["one", "two", "three"])
    }

    /// A trace line takes only the type from a message, as one word.
    func testATraceLineNamesAMessageByItsTypeAlone() {
        let json = #"{"header": {"msg_type": "execute_request\nforged line"}, "content": {"code": "MARKER"}}"#
        XCTAssertEqual(
            KernelTrace.describe(op: "send", kernel: "k1", run: 2, channel: "shell", json: json),
            "send kernel=k1 run=2 channel=shell type=execute_requestforgedline")
        XCTAssertEqual(
            KernelTrace.describe(op: "stop", kernel: "k1", run: nil, channel: nil, json: nil),
            "stop kernel=k1")
    }

    /// Cells in the kernel page can't use the notebook pages' login
    /// (#557): the page has its own website data store, so a `fetch` of
    /// the contents API or a kernel's websocket from it is refused, while
    /// the notebook page, logged in with the token, gets through.
    @MainActor
    func testTheKernelPageHasNoLoginCookie() async throws {
        let server = try server()
        defer { server.stop() }
        let ledger = PermissionLedger(store: MemoryLedgerStore())
        let kernels = AppKernels(device: DeviceBridge(presenter: SilentPresenter(), ledger: ledger))
        kernels.notebookRoot = dir
        try kernels.serve(server)
        let ui = uiView()
        kernels.lend(ui)
        // The notebook page logs in with the token in its URL, as the
        // app's pages do, and keeps the cookie.
        ui.load(URLRequest(url: server.url))
        // Past the redirect that drops the token, not the first about:blank.
        try await waitFor(ui, "location.protocol === 'http:' && location.search === '' && document.readyState === 'complete'")
        let contents = "return (await fetch('/api/contents/')).status"
        let fromUI = try await ui.callAsyncJavaScript(contents, contentWorld: .page) as? Int
        XCTAssertEqual(fromUI, 200)

        let (created, session) = try await request(
            server, "POST", "/api/sessions",
            #"{"path": "Trip.ipynb", "type": "notebook", "name": "Trip.ipynb", "kernel": {"name": "cdp-browser"}}"#)
        XCTAssertEqual(created, 201, session)
        let object = try JSONSerialization.jsonObject(with: Data(session.utf8)) as? [String: Any]
        let id = try XCTUnwrap((object?["kernel"] as? [String: Any])?["id"] as? String)
        try await eventually("the kernel") {
            try await self.request(server, "GET", "/api/kernels/\(id)").1.contains(#""execution_state":"idle""#)
        }
        XCTAssertEqual(kernels.webView.url?.path, "/kernel.html")

        // What a cell would try: the contents API and another kernel's channels.
        let fromKernel = try await kernels.webView.callAsyncJavaScript(contents, contentWorld: .page) as? Int
        XCTAssertEqual(fromKernel, 403)
        let socket = try await kernels.webView.callAsyncJavaScript("""
            return await new Promise(done => {
              const ws = new WebSocket(`ws://${location.host}/api/kernels/\(id)/channels`);
              ws.onopen = () => { ws.close(); done('open'); };
              ws.onerror = () => done('refused');
              ws.onclose = () => done('refused');
            });
            """, contentWorld: .page) as? String
        XCTAssertEqual(socket, "refused")
        let (deleted, _) = try await request(server, "DELETE", "/api/kernels/\(id)")
        XCTAssertEqual(deleted, 204)
    }

    /// No service worker controls the kernel page. The notebook pages' worker,
    /// scope `/`, controls the notebook page here, on the same origin as
    /// `kernel.html`, yet not the kernel web view, which has its own data
    /// store (#557). This guards that: a change that shares the store again
    /// would let the notebook page's worker control the kernel page.
    @MainActor
    func testNoServiceWorkerControlsTheKernelPage() async throws {
        // A worker that takes control of every page in its scope at once.
        try """
        self.addEventListener('install', () => self.skipWaiting());
        self.addEventListener('activate', e => e.waitUntil(self.clients.claim()));
        self.addEventListener('fetch', () => {});
        """.write(to: dir.appendingPathComponent("web/sw.js"), atomically: true, encoding: .utf8)
        let server = try server()
        defer { server.stop() }
        let ledger = PermissionLedger(store: MemoryLedgerStore())
        let kernels = AppKernels(device: DeviceBridge(presenter: SilentPresenter(), ledger: ledger))
        kernels.notebookRoot = dir
        try kernels.serve(server)
        let ui = uiView()
        kernels.lend(ui)
        ui.load(URLRequest(url: server.url))
        try await waitFor(ui, "location.protocol === 'http:' && location.search === '' && document.readyState === 'complete'")
        let available = try await eval(ui, "navigator.serviceWorker !== undefined") as? Bool
        if available != true { throw XCTSkip("no service workers in this web view") }

        // The notebook page's worker takes control of it.
        let registered = try await ui.callAsyncJavaScript(
            "await navigator.serviceWorker.register('/sw.js', { scope: '/' });"
                + " await navigator.serviceWorker.ready; return true",
            contentWorld: .page) as? Bool
        XCTAssertEqual(registered, true)
        try await waitFor(ui, "navigator.serviceWorker.controller !== null")

        // Then the app's kernel starts, and its page loads kernel.html.
        let (created, session) = try await request(
            server, "POST", "/api/sessions",
            #"{"path": "Trip.ipynb", "type": "notebook", "name": "Trip.ipynb", "kernel": {"name": "cdp-browser"}}"#)
        XCTAssertEqual(created, 201, session)
        let object = try JSONSerialization.jsonObject(with: Data(session.utf8)) as? [String: Any]
        let id = try XCTUnwrap((object?["kernel"] as? [String: Any])?["id"] as? String)
        try await eventually("the kernel") {
            try await self.request(server, "GET", "/api/kernels/\(id)").1.contains(#""execution_state":"idle""#)
        }
        XCTAssertEqual(kernels.webView.url?.path, "/kernel.html")
        let uncontrolled = try await eval(
            kernels.webView,
            "navigator.serviceWorker === undefined || navigator.serviceWorker.controller === null") as? Bool
        XCTAssertEqual(uncontrolled, true, "the notebook page's worker must not control the kernel page")
        let stillControlsUI = try await eval(ui, "navigator.serviceWorker.controller !== null") as? Bool
        XCTAssertEqual(stillControlsUI, true)
        let (deleted, _) = try await request(server, "DELETE", "/api/kernels/\(id)")
        XCTAssertEqual(deleted, 204)
        // Leave the default store as it was.
        _ = try await ui.callAsyncJavaScript(
            "for (const r of await navigator.serviceWorker.getRegistrations()) await r.unregister(); return true",
            contentWorld: .page)
    }

    /// The notebook page gets the remote subset of `device`, not from a
    /// frame, and only its own reset closes what it opened.
    @MainActor
    func testTheNotebookPageGetsOnlyTheRemoteSubset() async throws {
        let server = try server()
        defer { server.stop() }
        let presenter = SilentPresenter()
        let host = KernelHost(device: DeviceBridge(presenter: presenter), kernels: AppKernels())
        let ui = uiView()
        host.attach(to: ui)
        host.uiWillLoad(server.url)
        ui.load(URLRequest(url: server.url))
        try await waitFor(ui, "document.title === 'ui' && document.readyState === 'complete'")

        let remoteHello = try await ui.callAsyncJavaScript(
            "const r = await webkit.messageHandlers.deviceRemote.postMessage({ owner: 1, method: 'hello', params: {} });"
                + " return r.result ? r.result.capabilities.join(',') : JSON.stringify(r)",
            contentWorld: .page) as? String
        XCTAssertEqual(
            remoteHello,
            "clipboard.readText,clipboard.writeText,clipboard.readImage,clipboard.writeImage,info,openURL,"
                + "ui.alert,ui.confirm,ui.prompt,ui.actionSheet,ui.pickDate,share,preview,"
                + "files.pick,files.export,photos.pick,sound.play")
        let refused = try await ui.callAsyncJavaScript(
            "const r = await webkit.messageHandlers.deviceRemote.postMessage("
                + "{ id: 1, owner: 1, method: 'sound.player', params: { data: { base64: 'AQI=' } } });"
                + " return r.error.code",
            contentWorld: .page) as? String
        XCTAssertEqual(refused, "unavailable")
        let inUI = try await eval(ui, "typeof webkit.messageHandlers.device") as? String
        XCTAssertEqual(inUI, "undefined", "only the kernel web view has the full bridge")
        try await waitFor(ui, "!!window.frameRemote")
        let frameCode = try await eval(ui, "window.frameRemote.error && window.frameRemote.error.code") as? String
        XCTAssertEqual(frameCode, "unavailable", "a frame in the UI page can't reach the bridge")

        // A server kernel's dialog belongs to the page: its reset closes it.
        _ = try await eval(ui, """
            webkit.messageHandlers.deviceRemote.postMessage({ id: 2, owner: 1, method: 'ui.alert', params: { message: 'x' } });
            true
            """)
        let deadline = Date().addingTimeInterval(20)
        while presenter.shown == 0, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(presenter.shown, 1)
        host.reset()
        while presenter.closed == 0, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(presenter.closed, 1, "the page's reset closed it")
    }

    /// A mute from the page's dialog (ganymede-ui#1222): the call fails
    /// `unavailable`, the window's host is in the app's one list, its next
    /// `hello` (a kernel's announce) and calls are refused, and Unmute
    /// answers them again.
    @MainActor
    func testAMuteFromThePagesDialogRefusesItsServerUntilUnmuted() async throws {
        let server = try server()
        defer { server.stop() }
        let presenter = SilentPresenter()
        let device = DeviceBridge(presenter: presenter)
        let host = KernelHost(device: device, kernels: AppKernels())
        XCTAssertTrue(device.mutes === KernelHost.mutes, "every window's bridge shares the app's list")
        let mini = RemoteHost(key: "test-\(UUID().uuidString)", name: "mini")
        defer { KernelHost.mutes.unmute(mini.key) }
        let ui = uiView()
        host.attach(to: ui, place: .machine("abc"), settings: PlaceSettings(usesDevice: true), asker: "mini", host: mini)
        host.uiWillLoad(server.url)
        ui.load(URLRequest(url: server.url))
        try await waitFor(ui, "document.title === 'ui' && document.readyState === 'complete'")

        _ = try await eval(ui, """
            window.muted = null;
            webkit.messageHandlers.deviceRemote.postMessage({ id: 1, owner: 1, method: 'ui.alert', params: { message: 'x' } })
              .then(r => { window.muted = r.error ? r.error.code : 'answered'; });
            true
            """)
        let deadline = Date().addingTimeInterval(20)
        while presenter.shown == 0, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        XCTAssertEqual(presenter.mutes, ["mini"], "the dialog offers to mute the window's server")
        presenter.answers.last?(.muted)
        try await waitFor(ui, "window.muted !== null")
        let code = try await eval(ui, "window.muted") as? String
        XCTAssertEqual(code, "unavailable")
        XCTAssertEqual(KernelHost.mutes.host(mini.key), mini)

        let hello = "const r = await webkit.messageHandlers.deviceRemote.postMessage({ owner: 1, method: 'hello', params: {} });"
            + " return r.error ? r.error.code : 'hello'"
        let refused = try await ui.callAsyncJavaScript(hello, contentWorld: .page) as? String
        XCTAssertEqual(refused, "unavailable", "a muted server's announce gets no link")
        XCTAssertEqual(presenter.shown, 1)

        KernelHost.mutes.unmute(mini.key)
        let answered = try await ui.callAsyncJavaScript(hello, contentWorld: .page) as? String
        XCTAssertEqual(answered, "hello")
    }

    /// The host a window's dialogs mute is kept by its place, so every
    /// window of one server shares it (ganymede-ui#1222).
    @MainActor
    func testAWindowsMuteHostIsItsPlace() {
        let names: (String) -> String? = { $0 == "abc" ? "mini" : nil }
        XCTAssertEqual(
            KernelHost.remoteHost(.machine("abc"), name: names, deviceName: "This Mac"),
            RemoteHost(key: "machine:abc", name: "mini"))
        XCTAssertEqual(
            KernelHost.remoteHost(.thisDevice, name: names, deviceName: "This Mac"),
            RemoteHost(key: "thisDevice", name: "This Mac's Server"))
        XCTAssertEqual(
            KernelHost.remoteHost(.machine("gone"), name: names, deviceName: "This Mac").name, "another computer")
        XCTAssertNotEqual(Place.thisMac("abc").deviceMuteKey, Place.thisDevice.deviceMuteKey)
        XCTAssertEqual(Place.thisMac("abc").deviceMuteKey, Place.machine("abc").deviceMuteKey)
    }

    /// A machine's window with its setting on (#877): the remote subset
    /// alone, from its own page, every dialog naming the machine, and a
    /// clipboard read asking first.
    @MainActor
    func testAMachinesWindowGetsTheRemoteSubsetAloneAndNamesItsMachine() async throws {
        let server = try server()
        defer { server.stop() }
        let presenter = SilentPresenter()
        let host = KernelHost(device: DeviceBridge(presenter: presenter), kernels: AppKernels())
        let ui = uiView()
        // The app's page for a machine's window: the same origin, its own
        // query (`?machine=`).
        host.attachRemote(to: ui, asker: "mini")
        var parts = URLComponents(url: server.url, resolvingAgainstBaseURL: false)!
        parts.queryItems = (parts.queryItems ?? []) + [URLQueryItem(name: "machine", value: "m1")]
        let page = try XCTUnwrap(parts.url)
        host.uiWillLoad(page)
        ui.load(URLRequest(url: page))
        try await waitFor(ui, "document.title === 'ui' && document.readyState === 'complete'")

        // The ledger's handler and the full bridge aren't taken.
        for name in ["kernelRelay", "device"] {
            let kind = try await eval(ui, "typeof webkit.messageHandlers.\(name)") as? String
            XCTAssertEqual(kind, "undefined", name)
        }
        let hello = try await ui.callAsyncJavaScript(
            "const r = await webkit.messageHandlers.deviceRemote.postMessage({ owner: 1, method: 'hello', params: {} });"
                + " return r.result ? r.result.capabilities.join(',') : JSON.stringify(r)",
            contentWorld: .page) as? String
        XCTAssertEqual(
            hello,
            "clipboard.readText,clipboard.writeText,clipboard.readImage,clipboard.writeImage,info,openURL,"
                + "ui.alert,ui.confirm,ui.prompt,ui.actionSheet,ui.pickDate,share,preview,"
                + "files.pick,files.export,photos.pick,sound.play")

        // A dialog from the machine's kernel says where the cell runs.
        _ = try await eval(ui, """
            webkit.messageHandlers.deviceRemote.postMessage({ id: 2, owner: 1, method: 'ui.alert', params: { message: 'x' } });
            true
            """)
        try await eventually("the alert") { presenter.shown == 1 }
        XCTAssertEqual(presenter.askers, ["mini"])
        presenter.answers[0](.ok)

        // A clipboard read asks first, and Don't Allow reads nothing.
        _ = try await eval(ui, """
            webkit.messageHandlers.deviceRemote.postMessage({ id: 3, owner: 1, method: 'clipboard.readText', params: {} })
              .then(r => { window.clipReply = r; });
            true
            """)
        try await eventually("the clipboard ask") { presenter.shown == 2 }
        XCTAssertEqual(presenter.askers.last, "mini")
        presenter.answers[1](.dismissed)
        try await waitFor(ui, "!!window.clipReply && window.clipReply.error.code === 'denied'")

        // The page's reset drops what it asked: a dialog it left open is
        // closed, and nothing else of the device's, since the machine's
        // window has no ledger to keep.
        _ = try await eval(ui, """
            webkit.messageHandlers.deviceRemote.postMessage({ id: 4, owner: 1, method: 'ui.alert', params: { message: 'y' } });
            true
            """)
        try await eventually("the alert") { presenter.shown == 3 }
        XCTAssertEqual(presenter.closed, 0)
        host.reset()
        try await eventually("the reset closed it") { presenter.closed == 1 }
    }

    /// A machine's window lends nothing to the app's kernels (#877): the
    /// lend is how this device's kernels keep running in a page's window,
    /// and a machine's notebooks aren't this device's. This device's
    /// window lends its page, as it did.
    @MainActor
    func testAMachinesWindowLendsNothingToTheAppsKernels() {
        let kernels = AppKernels()
        let host = KernelHost(device: DeviceBridge(presenter: SilentPresenter()), kernels: kernels)
        let machinePage = uiView()
        host.attachRemote(to: machinePage, asker: "mini")
        XCTAssertTrue(kernels.lentPages.isEmpty, "a machine's window lends nothing")
        let localPage = uiView()
        host.attach(to: localPage)
        XCTAssertEqual(kernels.lentPages.count, 1)
        XCTAssertTrue(kernels.lentPages.first === localPage, "this device's window lends its page")
    }

    /// A rename carries kept answers along, folders included, and the
    /// notebook a running kernel's calls count for; a notebook's
    /// declarations ask at open for what is undecided (#383).
    @MainActor
    func testRenamesAndDeclarationsReachTheLedger() async throws {
        let server = try server()
        defer { server.stop() }

        let store = MemoryLedgerStore()
        let ledger = PermissionLedger(store: store)
        let device = DeviceBridge(presenter: SilentPresenter(), ledger: ledger)
        device.addPermission("location", AlwaysGranted())
        let folderStore = MemoryFolderStore()
        let folders = FolderGrants(store: folderStore)
        device.addFolders(folders)
        let kernelLedger = PermissionLedger(store: store)
        let shareStore = ShareNotebooks(folder: dir.appendingPathComponent("Share"))
        let shareSource = dir.appendingPathComponent("seed.ipynb")
        try Data("seed".utf8).write(to: shareSource)
        let movedShare = ShareNotebook(id: "moved.ipynb", name: "Trip", path: "/root/trips/Trip.ipynb")
        let siblingShare = ShareNotebook(id: "sibling.ipynb", name: "Other", path: "/root/trips-other/Other.ipynb")
        try FileManager.default.createDirectory(at: shareStore.folder, withIntermediateDirectories: true)
        try Data("moved".utf8).write(to: shareStore.folder.appendingPathComponent(movedShare.id))
        try Data("sibling".utf8).write(to: shareStore.folder.appendingPathComponent(siblingShare.id))
        try JSONEncoder().encode([movedShare, siblingShare]).write(to: shareStore.folder.appendingPathComponent("notebooks.json"))

        let kernels = AppKernels(
            device: DeviceBridge(presenter: SilentPresenter(), ledger: kernelLedger),
            shareNotebooks: shareStore
        )
        kernels.notebookRoot = URL(fileURLWithPath: "/root", isDirectory: true)
        let prompts = RecordingPresenter()
        let host = KernelHost(device: device, prompts: prompts, folders: folders, kernels: kernels)
        host.notebookRoot = URL(fileURLWithPath: "/root", isDirectory: true)
        let ui = uiView()
        host.attach(to: ui)
        host.uiWillLoad(server.url)
        ui.load(URLRequest(url: server.url))
        try await waitFor(ui, "document.title === 'ui' && document.readyState === 'complete'")

        // A kernel the server started for trips/Trip.ipynb, whose page said
        // its owner.
        try kernels.serve(server)
        let registered = RegisteredKernels()
        kernels.handle(.start(kernel: "k1", run: 1, launch: #"{"env": {"JPY_SESSION_NAME": "trips/Trip.ipynb"}}"#), from: registered)
        try await waitFor(kernels.webView, "document.readyState === 'complete' && !!window.ganymedeKernelHost")
        try await eventually("the kernel's notebook") { kernelLedger.notebook(for: 7) != nil }
        XCTAssertEqual(kernelLedger.notebook(for: 7), "/root/trips/Trip.ipynb")

        // A folder rename moves the kernel and its kept answers, the folders
        // of a closed notebook with no answer kept, and offered share-sheet entries.
        ledger.record(.always, notebook: "/root/trips/Trip.ipynb", capability: "location")
        folderStore.saved = [
            FolderGrant(id: "F1", notebook: "/root/trips/Closed.ipynb", name: "Data", writable: false, bookmark: Data())
        ]
        _ = try await eval(ui, """
            webkit.messageHandlers.kernelRelay.postMessage({ op: 'moved', from: 'trips', to: 'travel' }); true
            """)
        try await eventually("the move") { kernelLedger.notebook(for: 7) == "/root/travel/Trip.ipynb" }
        XCTAssertEqual(ledger.answer(notebook: "/root/travel/Trip.ipynb", capability: "location"), .always)
        XCTAssertNil(ledger.answer(notebook: "/root/trips/Trip.ipynb", capability: "location"))
        XCTAssertEqual(folders.grants.map(\.notebook), ["/root/travel/Closed.ipynb"])
        let shareByID = Dictionary(uniqueKeysWithValues: shareStore.list().map { ($0.id, $0.path) })
        XCTAssertEqual(shareByID["moved.ipynb"], "/root/travel/Trip.ipynb")
        XCTAssertEqual(shareByID["sibling.ipynb"], "/root/trips-other/Other.ipynb")

        // Declared at open: only what this app has and nothing decided.
        _ = try await eval(ui, """
            webkit.messageHandlers.kernelRelay.postMessage(
              { op: 'declared', path: 'New.ipynb', capabilities: ['location', 'motion'] });
            webkit.messageHandlers.kernelRelay.postMessage(
              { op: 'declared', path: 'travel/Trip.ipynb', capabilities: ['location'] });
            // Opened again before the person answered.
            webkit.messageHandlers.kernelRelay.postMessage(
              { op: 'declared', path: 'New.ipynb', capabilities: ['location'] });
            true
            """)
        let deadline = Date().addingTimeInterval(20)
        while prompts.shown.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(prompts.shown.count, 1, "a Mac has no motion; Trip already has an answer; New asks once")
        prompts.answer(.option(1))
        XCTAssertEqual(ledger.answer(notebook: "/root/New.ipynb", capability: "location"), .deny)
    }

    /// The open-time prompt (#383) is about the file as it was when it was
    /// shown (#584): swapped meanwhile, "Allow" is not kept; written by the
    /// server meanwhile (in the log), it is.
    @MainActor
    func testAnAnswerAtOpenIsKeptOnlyForTheFileThePersonWasAskedAbout() async throws {
        let server = try server()
        defer { server.stop() }

        final class Stamp {
            var value: String? = "1:1:1"
        }
        let stamp = Stamp()
        let log = ServerWriteLog()
        let store = MemoryLedgerStore()
        let ledger = PermissionLedger(store: store, stamp: { _ in stamp.value }, log: log)
        let device = DeviceBridge(presenter: SilentPresenter(), ledger: ledger)
        device.addPermission("location", AlwaysGranted())
        let folders = FolderGrants(store: MemoryFolderStore())
        let kernels = AppKernels(device: DeviceBridge(presenter: SilentPresenter(), ledger: PermissionLedger(store: MemoryLedgerStore())))
        kernels.notebookRoot = URL(fileURLWithPath: "/root", isDirectory: true)
        let prompts = RecordingPresenter()
        let host = KernelHost(device: device, prompts: prompts, folders: folders, kernels: kernels)
        host.notebookRoot = URL(fileURLWithPath: "/root", isDirectory: true)
        let ui = uiView()
        host.attach(to: ui)
        host.uiWillLoad(server.url)
        ui.load(URLRequest(url: server.url))
        try await waitFor(ui, "document.title === 'ui' && document.readyState === 'complete'")

        func declare(_ path: String) async throws {
            _ = try await eval(ui, """
                webkit.messageHandlers.kernelRelay.postMessage(
                  { op: 'declared', path: '\(path)', capabilities: ['location'] }); true
                """)
        }
        func shown(_ count: Int) async throws {
            let deadline = Date().addingTimeInterval(20)
            while prompts.shown.count < count, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
            XCTAssertEqual(prompts.shown.count, count)
        }

        // A.ipynb is swapped while the prompt is up: "Allow" covers nothing.
        try await declare("A.ipynb")
        try await shown(1)
        stamp.value = "2:2:2"
        prompts.answer(.option(0))
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(store.saved.isEmpty, "not kept")

        // B.ipynb is written by the server while the prompt is up.
        try await declare("B.ipynb")
        try await shown(2)
        stamp.value = "4:4:4"
        log.record(path: FileStamp.canonical("/root/B.ipynb"), before: "2:2:2", after: "4:4:4")
        prompts.answer(.option(0))
        try await eventually("the answer kept") { !store.saved.isEmpty }
        XCTAssertEqual(store.saved.map(\.notebook), ["/root/B.ipynb"])
        XCTAssertEqual(store.saved.map(\.stamp), ["4:4:4"], "stamped as the file is now")
    }

    func testReadsTheParametersFromTheLaunch() {
        XCTAssertEqual(AppKernels.params(in: #"{"env": {"GANYMEDE_PARAMS": "{\"a\":1}"}}"#), #"{"a":1}"#)
        XCTAssertNil(AppKernels.params(in: #"{"env": {}}"#))
        XCTAssertNil(AppKernels.params(in: #"{"env": {"GANYMEDE_PARAMS": ""}}"#))
        XCTAssertNil(AppKernels.params(in: "not json"))
    }

    func testReadsTheNotebookFromTheLaunch() {
        XCTAssertEqual(AppKernels.notebook(in: #"{"env": {"JPY_SESSION_NAME": "/a/b.ipynb"}}"#), "/a/b.ipynb")
        XCTAssertNil(AppKernels.notebook(in: #"{"env": {}}"#))
        XCTAssertNil(AppKernels.notebook(in: #"{"env": {"JPY_SESSION_NAME": ""}}"#))
        XCTAssertNil(AppKernels.notebook(in: "not json"))
        // The server's root is canonical; the ledger's paths are joined to
        // the root as the app gave it (iOS: /var is a link to /private/var).
        let linkParent = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: linkParent) }
        let real = linkParent.appendingPathComponent("real")
        let link = linkParent.appendingPathComponent("link")
        try? FileManager.default.createDirectory(at: real, withIntermediateDirectories: true)
        try? FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let canonical = AppKernels.canonicalPath(link)
        XCTAssertEqual(canonical, AppKernels.canonicalPath(real))
        XCTAssertNotEqual(canonical, link.path)
        XCTAssertEqual(AppKernels.resolve(canonical + "/trips/A.ipynb", under: link), link.path + "/trips/A.ipynb")
        XCTAssertEqual(AppKernels.resolve("trips/A.ipynb", under: link), link.path + "/trips/A.ipynb")
        XCTAssertEqual(AppKernels.resolve("/elsewhere/A.ipynb", under: link), "/elsewhere/A.ipynb")
        XCTAssertEqual(AppKernels.resolve("/x/A.ipynb", under: nil), "/x/A.ipynb")
        let page = AppKernels.kernelPageURL(URL(string: "http://127.0.0.1:8888/?token=t#x")!)
        XCTAssertEqual(page.absoluteString, "http://127.0.0.1:8888/kernel.html")
    }

    /// #647: the page is always fetched from the server, so an app update on the same port
    /// can't run the old release's cached `kernel.html`.
    func testKernelPageRequestSkipsTheCache() {
        let request = AppKernels.kernelPageRequest(URL(string: "http://127.0.0.1:8888/?token=t#x")!)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:8888/kernel.html")
        XCTAssertEqual(request.cachePolicy, .reloadIgnoringLocalCacheData)
    }

    @MainActor
    private func tabbedWindow(title: String, webView: WKWebView) -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: -2000, y: 100, width: 400, height: 300),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        window.title = title
        window.tabbingIdentifier = WorkspaceTabs.identifier
        window.tabbingMode = .preferred
        window.contentView = webView
        return window
    }

    @MainActor
    private func findButton(titled title: String, in view: NSView?) -> NSButton? {
        guard let view else { return nil }
        if let button = view as? NSButton, button.title == title { return button }
        for child in view.subviews {
            if let found = findButton(titled: title, in: child) { return found }
        }
        return nil
    }

    /// #886: `AppKernels` lends its shared kernel web view to the first tab
    /// that opens, so a second tab running an in-app kernel must still
    /// present its device prompts on its own tab's window and never switch
    /// the window back to the first tab when a prompt is shown or cancelled.
    @MainActor
    func testInAppKernelDialogsStayOnTheAskingTabWhenAnotherTabHoldsTheKernelWebView() async throws {
        let server = try server()
        defer { server.stop() }

        let ledger = PermissionLedger(store: MemoryLedgerStore())
        let kernels = AppKernels(device: DeviceBridge(ledger: ledger))
        kernels.notebookRoot = dir
        try kernels.serve(server)

        let ui1 = uiView()
        let ui2 = uiView()
        let w1 = tabbedWindow(title: "01 Start Here", webView: ui1)
        let w2 = tabbedWindow(title: "08 Device", webView: ui2)
        defer {
            w2.close()
            w1.close()
        }
        w1.orderFront(nil)
        w1.addTabbedWindow(w2, ordered: .above)
        w2.makeKeyAndOrderFront(nil)
        XCTAssertTrue(w1.tabGroup?.selectedWindow === w2)

        let page1 = PageModel()
        page1.webView = ui1
        var state1 = PageState()
        state1.backend = PageState.Backend(label: "Ganymede", detail: "local")
        state1.path = "01 Start Here.ipynb"
        page1.update(state1)

        let page2 = PageModel()
        page2.webView = ui2
        var state2 = PageState()
        state2.backend = PageState.Backend(label: "Ganymede", detail: "local")
        state2.path = "08 Device.ipynb"
        state2.running = [
            PageState.Session(id: "s8", path: "08 Device.ipynb", kernel: "cdp-browser", state: "idle", kernelID: "k8", memory: nil),
        ]
        page2.update(state2)

        // 01 Start Here opens first (taking kernels.webView), then 08 Device.
        kernels.lend(ui1)
        kernels.lend(ui2)
        XCTAssertTrue(kernels.webView.window === w1)

        let registered = RegisteredKernels()
        kernels.handle(
            .start(kernel: "k8", run: 1, launch: #"{"env": {"JPY_SESSION_NAME": "08 Device.ipynb"}}"#),
            from: registered
        )
        try await waitFor(kernels.webView, "document.readyState === 'complete' && !!window.ganymedeKernelHost", timeout: 45)
        try await eventually("the kernel's notebook") { ledger.notebook(for: 7) != nil }

        // First prompt (`ui.prompt`) -> press Cancel.
        _ = try await eval(kernels.webView, """
            window.promptDone = false;
            webkit.messageHandlers.device.postMessage({
                id: 1, owner: 7, method: 'ui.prompt',
                params: { title: 'Greeting', message: 'What should the greeting say?' }
            }).then(r => { window.promptReply = r; window.promptDone = true; });
            true
            """)
        try await eventually("the prompt sheet on 08 Device") { w2.attachedSheet != nil }
        XCTAssertNil(w1.attachedSheet)
        XCTAssertTrue(w1.tabGroup?.selectedWindow === w2, "08 Device must stay the selected tab")

        let cancelPrompt = try XCTUnwrap(findButton(titled: "Cancel", in: w2.attachedSheet?.contentView))
        cancelPrompt.performClick(nil)
        try await waitFor(kernels.webView, "window.promptDone === true")
        XCTAssertTrue(w1.tabGroup?.selectedWindow === w2, "cancelling the prompt must keep 08 Device in front")

        // Subsequent prompts (`ui.actionSheet`, `ui.pickDate`) must also show on 08 Device.
        _ = try await eval(kernels.webView, """
            window.sheetDone = false;
            webkit.messageHandlers.device.postMessage({
                id: 2, owner: 7, method: 'ui.actionSheet',
                params: { title: 'Pick a moon', options: ['Io', 'Europa'], cancel: 'None' }
            }).then(() => { window.sheetDone = true; });
            true
            """)
        try await eventually("the action sheet on 08 Device") { w2.attachedSheet != nil }
        XCTAssertNil(w1.attachedSheet)
        XCTAssertTrue(w1.tabGroup?.selectedWindow === w2)
        let cancelSheet = try XCTUnwrap(findButton(titled: "None", in: w2.attachedSheet?.contentView))
        cancelSheet.performClick(nil)
        try await waitFor(kernels.webView, "window.sheetDone === true")
        XCTAssertTrue(w1.tabGroup?.selectedWindow === w2)

        _ = try await eval(kernels.webView, """
            window.dateDone = false;
            webkit.messageHandlers.device.postMessage({
                id: 3, owner: 7, method: 'ui.pickDate',
                params: { mode: 'date', title: 'Pick a day' }
            }).then(() => { window.dateDone = true; });
            true
            """)
        try await eventually("the date picker on 08 Device") { w2.attachedSheet != nil }
        XCTAssertNil(w1.attachedSheet)
        XCTAssertTrue(w1.tabGroup?.selectedWindow === w2)
        let cancelDate = try XCTUnwrap(findButton(titled: "Cancel", in: w2.attachedSheet?.contentView))
        cancelDate.performClick(nil)
        try await waitFor(kernels.webView, "window.dateDone === true")
        XCTAssertTrue(w1.tabGroup?.selectedWindow === w2)
    }

    /// Ledger permission prompts from an in-app kernel also target the asking
    /// notebook's own tab rather than whichever tab opened last.
    @MainActor
    func testInAppKernelLedgerPromptTargetsAskingNotebooksTab() {
        let prompts = SilentPresenter()
        let kernels = AppKernels(device: DeviceBridge(presenter: SilentPresenter()), prompts: prompts)
        kernels.notebookRoot = dir

        let ui1 = uiView()
        let ui2 = uiView()
        let w1 = tabbedWindow(title: "08 Device", webView: ui1)
        let w2 = tabbedWindow(title: "01 Start Here", webView: ui2)
        defer {
            w2.close()
            w1.close()
        }
        w1.orderFront(nil)
        w1.addTabbedWindow(w2, ordered: .above)
        w2.makeKeyAndOrderFront(nil)

        let page1 = PageModel()
        page1.webView = ui1
        var state1 = PageState()
        state1.path = "08 Device.ipynb"
        page1.update(state1)

        let page2 = PageModel()
        page2.webView = ui2
        var state2 = PageState()
        state2.path = "01 Start Here.ipynb"
        page2.update(state2)

        // 08 Device opened first, then 01 Start Here opened last.
        kernels.lend(ui1)
        kernels.lend(ui2)

        let path = dir.appendingPathComponent("08 Device.ipynb").standardizedFileURL.path
        kernels.prompter.askPermission("location", notebook: path, id: 1) { _ in }
        XCTAssertEqual(prompts.shown, 1)
        XCTAssertTrue(prompts.hosts.first ?? nil === ui1)
        prompts.answers.first?(.dismissed)
    }

    /// When a dialog call comes in for an owner whose notebook has no open window,
    /// `AppKernels` passes no host rather than falling back to whichever tab
    /// currently houses its hidden `webView`.
    @MainActor
    func testInAppKernelDialogWithoutMatchingPageDoesNotUseParkedHostTab() throws {
        let presenter = SilentPresenter()
        let ledger = PermissionLedger(store: MemoryLedgerStore())
        let bridge = DeviceBridge(presenter: presenter, ledger: ledger)
        let kernels = AppKernels(device: bridge)
        kernels.notebookRoot = dir

        let ui1 = uiView()
        let w1 = tabbedWindow(title: "01 Start Here", webView: ui1)
        defer { w1.close() }
        w1.orderFront(nil)

        let page1 = PageModel()
        page1.webView = ui1
        var state1 = PageState()
        state1.path = "01 Start Here.ipynb"
        page1.update(state1)

        kernels.lend(ui1)
        XCTAssertTrue(kernels.webView.window === w1)

        let missingPath = dir.appendingPathComponent("Background.ipynb").standardizedFileURL.path
        bridge.setNotebook(missingPath, for: 7)
        bridge.respondPage(to: ["id": 1, "owner": 7, "method": "ui.prompt", "params": ["message": "m"]]) { _ in }
        XCTAssertEqual(presenter.shown, 1)
        XCTAssertNil(presenter.hosts.first ?? ui1)
        presenter.answers.first?(.dismissed)
    }

    /// #469: `AppKernels` caps repeated `lost` restarts even when the
    /// server would otherwise keep restarting, leaving the kernel dead with
    /// `reason: "lost"` instead of restarting forever.
    @MainActor
    func testCapsLostRestartsWithinWindow() async throws {
        let server = try server()
        defer { server.stop() }
        var current = Date(timeIntervalSince1970: 1_000)
        var limited: [String] = []
        // Cap at 2 in `AppKernels` (below the server's 3-loss limit) so the
        // server asks `AppKernels` to restart on loss 3 and `AppKernels`' own
        // cap stops it cleanly.
        let kernels = AppKernels(
            device: DeviceBridge(presenter: SilentPresenter(), ledger: PermissionLedger(store: MemoryLedgerStore())),
            maxLostRestarts: 2,
            lostRestartWindow: 300,
            now: { current }
        )
        kernels.onLostRestartLimit = { limited.append($0) }
        var lines: [String] = []
        kernels.onTrace = { lines.append($0) }
        kernels.notebookRoot = dir
        try kernels.serve(server)
        let ui = uiView()
        kernels.lend(ui)

        let (created, session) = try await request(
            server, "POST", "/api/sessions",
            #"{"path": "Loss.ipynb", "type": "notebook", "name": "Loss.ipynb", "kernel": {"name": "cdp-browser"}}"#)
        XCTAssertEqual(created, 201, session)
        let object = try JSONSerialization.jsonObject(with: Data(session.utf8)) as? [String: Any]
        let id = try XCTUnwrap((object?["kernel"] as? [String: Any])?["id"] as? String)
        let idle = { () async throws -> Bool in
            try await self.request(server, "GET", "/api/kernels/\(id)").1.contains(#""execution_state":"idle""#)
        }
        try await eventually("the kernel", idle)

        for n in 1...2 {
            _ = try await eval(kernels.webView, "window.__runMarker = \(n); true")
            current = current.addingTimeInterval(65)
            kernels.kernelPageEnded(reason: "lost")
            try await waitFor(kernels.webView, """
                document.readyState === 'complete' && window.__runMarker === undefined
                  && !!window.log && window.log.includes('start:\(id)')
                """)
            try await eventually("restart \(n)", idle)
        }
        XCTAssertEqual(limited, [])
        XCTAssertTrue(lines.contains("page ended: lost, 1 runs lost"), lines.joined(separator: "\n"))

        current = current.addingTimeInterval(65)
        kernels.kernelPageEnded(reason: "lost")
        try await eventually("the capped kernel to die") {
            guard limited.contains(id), !server.kernels.isLive(id) else { return false }
            return try await self.request(server, "GET", "/api/kernels/\(id)").0 == 404
        }
        XCTAssertTrue(
            lines.contains("restart limit, refused: start kernel=\(id)"), lines.joined(separator: "\n"))

        // Losses outside `lostRestartWindow` expire cleanly: a new session starts.
        current = current.addingTimeInterval(301)
        let (created2, session2) = try await request(
            server, "POST", "/api/sessions",
            #"{"path": "Recovered.ipynb", "type": "notebook", "name": "Recovered.ipynb", "kernel": {"name": "cdp-browser"}}"#)
        XCTAssertEqual(created2, 201, session2)
        let object2 = try JSONSerialization.jsonObject(with: Data(session2.utf8)) as? [String: Any]
        let id2 = try XCTUnwrap((object2?["kernel"] as? [String: Any])?["id"] as? String)
        try await eventually("the recovered kernel") {
            try await self.request(server, "GET", "/api/kernels/\(id2)").1.contains(#""execution_state":"idle""#)
        }
        _ = try await request(server, "DELETE", "/api/kernels/\(id2)")
    }

    /// #469: A `device` permission prompt goes to the window showing that
    /// kernel's notebook via `KernelHost.showing(notebook:)`, falling back to
    /// `frontHost()` when none shows it or after `detach()`.
    @MainActor
    func testRoutesPermissionPromptsToTheNotebooksWindow() {
        let presenter = RecordingPresenter()
        let ledger = PermissionLedger(store: MemoryLedgerStore())
        let kernels = AppKernels(device: DeviceBridge(presenter: presenter, ledger: ledger), prompts: presenter)
        kernels.notebookRoot = dir

        let uiA = uiView()
        let wA = tabbedWindow(title: "A", webView: uiA)
        let hostA = KernelHost(device: DeviceBridge(presenter: SilentPresenter(), ledger: ledger), kernels: kernels)
        hostA.notebookRoot = dir
        wA.orderFront(nil)
        hostA.attach(to: uiA)
        hostA.showing(notebook: "trips/A.ipynb")

        let uiB = uiView()
        let wB = tabbedWindow(title: "B", webView: uiB)
        let hostB = KernelHost(device: DeviceBridge(presenter: SilentPresenter(), ledger: ledger), kernels: kernels)
        hostB.notebookRoot = dir
        wA.addTabbedWindow(wB, ordered: .above)
        wB.makeKeyAndOrderFront(nil)
        defer {
            wB.close()
            wA.close()
        }
        hostB.attach(to: uiB)
        hostB.showing(notebook: "trips/B.ipynb")

        let notebookA = dir.appendingPathComponent("trips/A.ipynb").path
        let notebookB = dir.appendingPathComponent("trips/B.ipynb").path
        let closedNotebook = dir.appendingPathComponent("trips/Closed.ipynb").path

        kernels.prompter.askPermission("location", notebook: notebookA, id: 1) { _ in }
        XCTAssertTrue(presenter.hosts.last as AnyObject? === uiA)
        presenter.answer(.option(0))

        kernels.prompter.askPermission("location", notebook: notebookB, id: 2) { _ in }
        XCTAssertTrue(presenter.hosts.last as AnyObject? === uiB)
        presenter.answer(.option(0))

        kernels.prompter.askPermission("location", notebook: closedNotebook, id: 3) { _ in }
        XCTAssertTrue(presenter.hosts.last as AnyObject? === uiB, "falls back to the most recent live host")
        presenter.answer(.option(0))

        // Once uiB detaches (e.g. downgraded or closed), the fallback tracks uiA.
        hostB.detach()
        kernels.prompter.askPermission("location", notebook: notebookB, id: 4) { _ in }
        XCTAssertTrue(presenter.hosts.last as AnyObject? === uiA)
        presenter.answer(.option(0))
    }

    /// #469: Closing all Mac notebook windows keeps running in-app kernels in
    /// an invisible offscreen `NSWindow` instead of leaving `webView.window == nil`.
    @MainActor
    func testKeepsMacKernelRunningWhenAllNotebookWindowsClose() async throws {
        let server = try server()
        defer { server.stop() }
        let ledger = PermissionLedger(store: MemoryLedgerStore())
        let kernels = AppKernels(device: DeviceBridge(presenter: SilentPresenter(), ledger: ledger))
        kernels.notebookRoot = dir
        try kernels.serve(server)

        let window1 = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window1.isReleasedWhenClosed = false
        let ui1 = uiView()
        window1.contentView?.addSubview(ui1)
        window1.orderFront(nil)
        kernels.lend(ui1)
        XCTAssertTrue(kernels.webView.window === window1)

        let (created, session) = try await request(
            server, "POST", "/api/sessions",
            #"{"path": "Background.ipynb", "type": "notebook", "name": "Background.ipynb", "kernel": {"name": "cdp-browser"}}"#)
        XCTAssertEqual(created, 201, session)
        let object = try JSONSerialization.jsonObject(with: Data(session.utf8)) as? [String: Any]
        let id = try XCTUnwrap((object?["kernel"] as? [String: Any])?["id"] as? String)
        let idle = { () async throws -> Bool in
            try await self.request(server, "GET", "/api/kernels/\(id)").1.contains(#""execution_state":"idle""#)
        }
        try await eventually("the kernel", idle)
        _ = try await eval(kernels.webView, "window.__keptBeforeClose = 42; true")

        window1.close()

        let offscreen = try XCTUnwrap(kernels.webView.window, "kernel web view stays in an offscreen host window")
        XCTAssertFalse(offscreen === window1)
        XCTAssertEqual(offscreen.alphaValue, 0)
        XCTAssertTrue(offscreen.isExcludedFromWindowsMenu)
        XCTAssertEqual(offscreen.tabbingMode, .disallowed)
        XCTAssertTrue(server.kernels.isLive(id))
        let kept = try await eval(kernels.webView, "window.__keptBeforeClose") as? Int
        XCTAssertEqual(kept, 42)

        // When a notebook window opens again, the kernel web view moves back
        // into it and the offscreen host window hides.
        let window2 = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window2.isReleasedWhenClosed = false
        defer { window2.close() }
        let ui2 = uiView()
        window2.contentView?.addSubview(ui2)
        window2.orderFront(nil)
        kernels.lend(ui2)
        XCTAssertTrue(kernels.webView.window === window2)
        XCTAssertFalse(offscreen.isVisible)

        let (deleted, _) = try await request(server, "DELETE", "/api/kernels/\(id)")
        XCTAssertEqual(deleted, 204)
    }

    /// Multi-root iOS mode (#465): `AppKernels.mountTable` and `KernelHost.setPageRoot`
    /// resolve virtual `<mount>/<rel>` and canonical `JPY_SESSION_NAME` paths across
    /// named mounts, move ledger/folder grants on rename, record declared capabilities
    /// under the resolved mount path, and drop traversal/out-of-mount paths.
    @MainActor
    func testMultiRootResolvesMovesDeclaresAndRejectsOutOfMountPaths() async throws {
        let server = try server()
        defer { server.stop() }

        let mountA = dir.appendingPathComponent("MountA", isDirectory: true)
        let mountB = dir.appendingPathComponent("MountB", isDirectory: true)
        let outside = dir.appendingPathComponent("Outside", isDirectory: true)
        try FileManager.default.createDirectory(at: mountA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mountB.appendingPathComponent("trips"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        let tripFile = mountB.appendingPathComponent("trips/Trip.ipynb")
        let movedFile = mountB.appendingPathComponent("travel/Trip.ipynb")
        let newFile = mountA.appendingPathComponent("New.ipynb")
        let outsideFile = outside.appendingPathComponent("Secret.ipynb")
        try Data("{}".utf8).write(to: tripFile)
        try Data("{}".utf8).write(to: newFile)
        try Data("{}".utf8).write(to: outsideFile)

        let table = MountTable([
            .init(name: "Ganymede", url: mountA),
            .init(name: "Notes", url: mountB),
        ])

        let ledger = PermissionLedger(store: MemoryLedgerStore())
        let device = DeviceBridge(presenter: SilentPresenter(), ledger: ledger)
        device.addPermission("location", AlwaysGranted())
        let folderStore = MemoryFolderStore()
        let folders = FolderGrants(store: folderStore)
        device.addFolders(folders)
        let kernelPrompts = RecordingPresenter()
        let kernelLedger = PermissionLedger(store: MemoryLedgerStore())
        let kernels = AppKernels(
            device: DeviceBridge(presenter: kernelPrompts, ledger: kernelLedger),
            prompts: kernelPrompts
        )
        kernels.notebookRoot = nil
        kernels.mountTable = table

        let prompts = RecordingPresenter()
        let host = KernelHost(device: device, prompts: prompts, folders: folders, kernels: kernels)
        host.setPageRoot(PageRoot(url: mountA, mounts: table))
        let ui = uiView()
        host.attach(to: ui)
        host.uiWillLoad(server.url)
        ui.load(URLRequest(url: server.url))
        try await waitFor(ui, "document.title === 'ui' && document.readyState === 'complete'")

        // 1. AppKernels rejects out-of-mount absolute and traversal JPY_SESSION_NAME paths,
        //    then resolves canonical JPY_SESSION_NAME inside mount B onto mount B's given path.
        try kernels.serve(server)
        let registered = RegisteredKernels()
        let outsideLaunch = String(
            decoding: try JSONSerialization.data(withJSONObject: ["env": ["JPY_SESSION_NAME": outsideFile.path]]),
            as: UTF8.self
        )
        kernels.handle(.start(kernel: "k-outside", run: 1, launch: outsideLaunch), from: registered)
        try await waitFor(kernels.webView, "document.readyState === 'complete' && !!window.ganymedeKernelHost && window.log.includes('start:k-outside')")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(kernelLedger.notebook(for: 7), "out-of-mount absolute path must not register in ledger")

        let traversalLaunch = String(
            decoding: try JSONSerialization.data(withJSONObject: ["env": ["JPY_SESSION_NAME": "Notes/../Outside/Secret.ipynb"]]),
            as: UTF8.self
        )
        kernels.handle(.start(kernel: "k-traversal", run: 1, launch: traversalLaunch), from: registered)
        try await waitFor(kernels.webView, "window.log.includes('start:k-traversal')")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertNil(kernelLedger.notebook(for: 7), "traversal virtual path must not register in ledger")

        let canonicalTrip = FileStamp.canonical(tripFile)
        let tripLaunch = String(
            decoding: try JSONSerialization.data(withJSONObject: ["env": ["JPY_SESSION_NAME": canonicalTrip]]),
            as: UTF8.self
        )
        kernels.handle(.start(kernel: "k1", run: 1, launch: tripLaunch), from: registered)
        try await eventually("the multi-root kernel's notebook") { kernelLedger.notebook(for: 7) != nil }
        XCTAssertEqual(kernelLedger.notebook(for: 7), tripFile.standardizedFileURL.path)

        // 2. KernelHost `moved` translates virtual `<mount>/...` paths across mount B and updates grants.
        ledger.record(.always, notebook: tripFile.standardizedFileURL.path, capability: "location")
        let closedInB = mountB.appendingPathComponent("trips/Closed.ipynb").standardizedFileURL.path
        let movedClosedInB = mountB.appendingPathComponent("travel/Closed.ipynb").standardizedFileURL.path
        folderStore.saved = [
            FolderGrant(id: "F1", notebook: closedInB, name: "Data", writable: false, bookmark: Data())
        ]
        _ = try await eval(ui, """
            webkit.messageHandlers.kernelRelay.postMessage({ op: 'moved', from: 'Notes/trips', to: 'Notes/travel' }); true
            """)
        try await eventually("the multi-root move") { kernelLedger.notebook(for: 7) == movedFile.standardizedFileURL.path }
        XCTAssertEqual(ledger.answer(notebook: movedFile.standardizedFileURL.path, capability: "location"), .always)
        XCTAssertNil(ledger.answer(notebook: tripFile.standardizedFileURL.path, capability: "location"))
        XCTAssertEqual(folders.grants.map(\.notebook), [movedClosedInB])

        // 3. Out-of-mount / traversal paths in `moved` and `declared` are silently dropped;
        //    valid `declared` in mount A prompts and records under mount A's local path.
        _ = try await eval(ui, """
            webkit.messageHandlers.kernelRelay.postMessage({ op: 'moved', from: 'Notes/travel', to: 'Notes/../Outside/travel' });
            webkit.messageHandlers.kernelRelay.postMessage({ op: 'declared', path: 'Notes/../Outside/Secret.ipynb', capabilities: ['location'] });
            webkit.messageHandlers.kernelRelay.postMessage({ op: 'declared', path: 'Unknown/New.ipynb', capabilities: ['location'] });
            webkit.messageHandlers.kernelRelay.postMessage({ op: 'declared', path: 'Ganymede/New.ipynb', capabilities: ['location'] });
            true
            """)
        let deadline = Date().addingTimeInterval(20)
        while prompts.shown.isEmpty, Date() < deadline { try await Task.sleep(nanoseconds: 50_000_000) }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(prompts.shown.count, 1, "only the in-mount declared notebook prompts")
        prompts.answer(.option(1))
        XCTAssertEqual(ledger.answer(notebook: newFile.standardizedFileURL.path, capability: "location"), .deny)
        XCTAssertNil(ledger.answer(notebook: outsideFile.standardizedFileURL.path, capability: "location"))
        XCTAssertEqual(kernelLedger.notebook(for: 7), movedFile.standardizedFileURL.path, "traversal move ignored")

        // 4. Multi-root `KernelHost.showing(notebook:)` and `syncShownNotebook()` (triggered
        //    when `setPageRoot` arrives after `showing`) route permission prompts to the
        //    matching window and drop out-of-mount shown paths.
        let uiA = uiView()
        let wA = tabbedWindow(title: "MountA", webView: uiA)
        let hostA = KernelHost(device: DeviceBridge(presenter: SilentPresenter(), ledger: ledger), kernels: kernels)
        hostA.setPageRoot(PageRoot(url: mountA, mounts: table))
        wA.orderFront(nil)
        hostA.attach(to: uiA)
        hostA.showing(notebook: "Ganymede/New.ipynb")

        let uiB = uiView()
        let wB = tabbedWindow(title: "MountB", webView: uiB)
        let hostB = KernelHost(device: DeviceBridge(presenter: SilentPresenter(), ledger: ledger), kernels: kernels)
        wA.addTabbedWindow(wB, ordered: .above)
        wB.makeKeyAndOrderFront(nil)
        defer {
            wB.close()
            wA.close()
        }
        hostB.attach(to: uiB)
        // Set shown notebook BEFORE `setPageRoot` to exercise `syncShownNotebook()`.
        hostB.showing(notebook: "Notes/travel/Trip.ipynb")
        hostB.setPageRoot(PageRoot(url: mountA, mounts: table))

        kernels.prompter.askPermission("location", notebook: newFile.standardizedFileURL.path, id: 10) { _ in }
        XCTAssertTrue(kernelPrompts.hosts.last as AnyObject? === uiA, "mount A notebook routes to uiA")
        kernelPrompts.answer(.option(0))

        // Make wA frontmost so fallback `frontHost()` is uiA (NOT uiB); routing
        // `movedFile` to uiB strictly requires `mountTable.didSet { syncShownNotebook() }` (#1031).
        wA.tabGroup?.selectedWindow = wA
        wA.makeKeyAndOrderFront(nil)
        kernels.prompter.askPermission("location", notebook: movedFile.standardizedFileURL.path, id: 11) { _ in }
        XCTAssertTrue(kernelPrompts.hosts.last as AnyObject? === uiB, "mount B notebook routes to uiB via syncShownNotebook")
        kernelPrompts.answer(.option(0))

        // Out-of-mount shown path on uiA is dropped rather than matching `outsideFile`.
        wB.tabGroup?.selectedWindow = wB
        wB.makeKeyAndOrderFront(nil)
        hostA.showing(notebook: "Notes/../Outside/Secret.ipynb")
        kernels.prompter.askPermission("location", notebook: outsideFile.standardizedFileURL.path, id: 12) { _ in }
        XCTAssertTrue(kernelPrompts.hosts.last as AnyObject? === uiB, "traversal shown path must not route to uiA")
        kernelPrompts.answer(.option(0))
    }

    /// Multi-root iOS mode (#465 + #494): `kernelRelay` moves and deletes published
    /// widgets and background-refresh copies inside picked mounts (not just `notebookRoot`),
    /// while refusing mount roots, empty/root paths, and out-of-mount paths.
    @MainActor
    func testMultiRootKernelRelayMovesAndDeletesPublishedWidgets() async throws {
        let server = try server()
        defer { server.stop() }

        let hostSuite = "KernelHostTests.multiRootHostWidgets.\(UUID().uuidString)"
        let kernelSuite = "KernelHostTests.multiRootKernelWidgets.\(UUID().uuidString)"
        let hostDefaults = try XCTUnwrap(UserDefaults(suiteName: hostSuite))
        let kernelDefaults = try XCTUnwrap(UserDefaults(suiteName: kernelSuite))
        defer {
            hostDefaults.removePersistentDomain(forName: hostSuite)
            kernelDefaults.removePersistentDomain(forName: kernelSuite)
        }
        let hostStore = UserDefaultsWidgetStore(defaults: hostDefaults, widgetKind: nil, reloadsTimelines: false)
        let kernelStore = UserDefaultsWidgetStore(defaults: kernelDefaults, widgetKind: nil, reloadsTimelines: false)
        let hostSecretStore = TestDeviceSecretStore()
        let kernelSecretStore = TestDeviceSecretStore()
        let hostSecrets = SharedSecrets(store: hostSecretStore, defaults: hostDefaults, gateKey: hostSuite)
        let kernelSecrets = SharedSecrets(store: kernelSecretStore, defaults: kernelDefaults, gateKey: kernelSuite)

        let copiesDir = dir.appendingPathComponent("MultiRootWidgets", isDirectory: true)
        let copies = WidgetNotebooks(folder: copiesDir)
        let mountA = dir.appendingPathComponent("MountA", isDirectory: true)
        let mountB = dir.appendingPathComponent("MountB", isDirectory: true)
        let outside = dir.appendingPathComponent("Outside", isDirectory: true)
        let tripFile = mountB.appendingPathComponent("trips/Trip.ipynb")
        let secretOnlyFile = mountB.appendingPathComponent("trips/MetaOnly.ipynb")
        let otherFile = mountB.appendingPathComponent("trips2/Other.ipynb")
        let primaryFile = mountA.appendingPathComponent("Home.ipynb")
        let outsideFile = outside.appendingPathComponent("Secret.ipynb")
        try FileManager.default.createDirectory(at: tripFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: mountA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        for file in [tripFile, secretOnlyFile, otherFile, primaryFile, outsideFile] {
            try Data("{\"cells\":[]}".utf8).write(to: file)
        }
        _ = try copies.add(tripFile)
        _ = try copies.add(otherFile)

        let table = MountTable([
            .init(name: "Ganymede", url: mountA),
            .init(name: "Notes", url: mountB),
        ])

        // Guard unit checks with `mountTable`: paths inside any mount are mutable;
        // empty, "/", mount roots themselves, and out-of-mount paths are refused.
        XCTAssertTrue(KernelHost.isMutablePath(primaryFile.standardizedFileURL.path, notebookRoot: mountA, mountTable: table))
        XCTAssertTrue(KernelHost.isMutablePath(tripFile.standardizedFileURL.path, notebookRoot: mountA, mountTable: table))
        XCTAssertFalse(KernelHost.isMutablePath("", notebookRoot: mountA, mountTable: table))
        XCTAssertFalse(KernelHost.isMutablePath("/", notebookRoot: mountA, mountTable: table))
        XCTAssertFalse(KernelHost.isMutablePath(mountA.standardizedFileURL.path, notebookRoot: mountA, mountTable: table))
        XCTAssertFalse(KernelHost.isMutablePath(mountB.standardizedFileURL.path, notebookRoot: mountA, mountTable: table))
        XCTAssertFalse(KernelHost.isMutablePath(outsideFile.standardizedFileURL.path, notebookRoot: mountA, mountTable: table))

        let device = DeviceBridge(presenter: SilentPresenter(), ledger: PermissionLedger(store: MemoryLedgerStore()))
        device.addWidgets(PublishedWidgets(store: hostStore), enabled: { true })
        device.addSecrets(hostSecrets)
        let kernelDevice = DeviceBridge(presenter: SilentPresenter(), ledger: PermissionLedger(store: MemoryLedgerStore()))
        kernelDevice.addWidgets(PublishedWidgets(store: kernelStore), enabled: { true })
        kernelDevice.addSecrets(kernelSecrets)
        let kernels = AppKernels(device: kernelDevice, secrets: kernelSecrets)
        kernels.notebookRoot = mountA
        kernels.mountTable = table
        let host = KernelHost(
            device: device, prompts: SilentPresenter(),
            folders: FolderGrants(store: MemoryFolderStore()), secrets: hostSecrets, kernels: kernels, widgetCopies: copies
        )
        host.setPageRoot(PageRoot(url: mountA, mounts: table))
        let ui = uiView()
        host.attach(to: ui)
        host.uiWillLoad(server.url)
        ui.load(URLRequest(url: server.url))
        try await waitFor(ui, "document.title === 'ui' && document.readyState === 'complete'")

        let tripPath = tripFile.standardizedFileURL.path
        let secretOnlyPath = secretOnlyFile.standardizedFileURL.path
        let otherPath = otherFile.standardizedFileURL.path
        let travelPath = mountB.appendingPathComponent("travel/Trip.ipynb").standardizedFileURL.path
        let movedSecretOnlyPath = mountB.appendingPathComponent("travel/MetaOnly.ipynb").standardizedFileURL.path
        let otherNorm = WidgetNotebooks.normalizedDarwinPath(otherPath)
        let travelNorm = WidgetNotebooks.normalizedDarwinPath(travelPath)

        // Separate widget-free notebook for metadata-only secret tracking (zero ledger,
        // folder, widget, or kernel entries) inside picked mount `Notes` so reverting
        // `.union(secrets.trackedNotebooks())` in `KernelHost` or `AppKernels` fails (#465, #1020, #1031).
        for secrets in [hostSecrets, kernelSecrets] {
            try await secrets.add("tok1", name: "GitHub")
            try await secrets.replace("tok2", name: "GitHub", by: secretOnlyPath)
            secrets.recordRead("github", notebook: secretOnlyPath)
        }

        for bridge in [device, kernelDevice] {
            bridge.setNotebook(tripPath, for: 1)
            bridge.setNotebook(otherPath, for: 2)
            for owner in [1, 2] {
                bridge.respond(
                    to: ["id": owner, "owner": owner, "method": "widget.update", "params": ["kind": "k", "content": ["title": "T"]]]
                ) { _ in }
            }
        }
        XCTAssertEqual(Set(hostStore.load().map(\.notebook)), [tripPath, otherPath])
        XCTAssertEqual(Set(kernelStore.load().map(\.notebook)), [tripPath, otherPath])

        // Folder rename inside picked mount `Notes` updates widgets, copies, and SharedSecrets metadata across KernelHost + AppKernels.
        _ = try await eval(ui, """
            webkit.messageHandlers.kernelRelay.postMessage({ op: 'moved', from: 'Notes/trips', to: 'Notes/travel' }); true
            """)
        try await eventually("multi-root widget, copies, and secret metadata moved across KernelHost and AppKernels") {
            Set(hostStore.load().map(\.notebook)) == [travelPath, otherPath]
                && Set(kernelStore.load().map(\.notebook)) == [travelPath, otherPath]
                && Set(copies.list().map(\.path)) == [travelNorm, otherNorm]
                && hostDefaults.object(forKey: SharedSecrets.readKey(for: "github", notebook: movedSecretOnlyPath)) != nil
                && kernelDefaults.object(forKey: SharedSecrets.readKey(for: "github", notebook: movedSecretOnlyPath)) != nil
        }
        XCTAssertNil(hostDefaults.object(forKey: SharedSecrets.readKey(for: "github", notebook: secretOnlyPath)))
        XCTAssertNil(kernelDefaults.object(forKey: SharedSecrets.readKey(for: "github", notebook: secretOnlyPath)))
        let hostSecretSummaries = try await hostSecrets.all(ledger: device.ledger)
        let kernelSecretSummaries = try await kernelSecrets.all(ledger: kernelDevice.ledger)
        XCTAssertEqual(hostSecretSummaries.first?.changedBy, movedSecretOnlyPath)
        XCTAssertEqual(kernelSecretSummaries.first?.changedBy, movedSecretOnlyPath)

        // Mount roots, unknown mounts, empty, and escaping paths must be refused for both `moved` and `deleted`.
        _ = try await eval(ui, """
            for (const p of ['', '   ', '/', '.', 'Ganymede', 'Notes', 'Unknown/travel', 'Notes/../Outside/travel']) {
              webkit.messageHandlers.kernelRelay.postMessage({ op: 'moved', from: p, to: 'Notes/safe' });
              webkit.messageHandlers.kernelRelay.postMessage({ op: 'moved', from: 'Notes/travel', to: p });
              webkit.messageHandlers.kernelRelay.postMessage({ op: 'deleted', path: p });
            }
            true
            """)
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(Set(hostStore.load().map(\.notebook)), [travelPath, otherPath])
        XCTAssertEqual(Set(kernelStore.load().map(\.notebook)), [travelPath, otherPath])
        XCTAssertEqual(Set(copies.list().map(\.path)), [travelNorm, otherNorm])

        // Delete inside picked mount `Notes` drops `Notes/travel` across hostStore, kernelStore, and copies; `Notes/trips2` stays.
        _ = try await eval(ui, """
            webkit.messageHandlers.kernelRelay.postMessage({ op: 'deleted', path: 'Notes/travel' }); true
            """)
        try await eventually("multi-root widget and copies deleted across KernelHost and AppKernels") {
            hostStore.load().map(\.notebook) == [otherPath]
                && kernelStore.load().map(\.notebook) == [otherPath]
                && copies.list().map(\.path) == [otherNorm]
        }
    }

    /// `KernelHost.systemBridge` wires shared named secrets while `deviceRemote`
    /// never exposes them, and declared `secrets:<name>` asks at open with the
    /// saved display label (#1020).
    @MainActor
    func testSystemBridgeWiresSecretsWhileRemoteExcludesThemAndDeclarationsPromptAtOpen() async throws {
        let secretStore = TestDeviceSecretStore()
        let suite = "KernelHostTests-secrets-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let sharedSecrets = SharedSecrets(store: secretStore, defaults: defaults, gateKey: suite)
        try await sharedSecrets.add("ghp_tok", name: "GitHub")

        let system = KernelHost.systemBridge(folders: FolderGrants(store: MemoryFolderStore()), secrets: sharedSecrets)
        for method in ["secrets.get", "secrets.set", "secrets.delete", "secrets.list", "secrets.authorizationStatus", "secrets.requestAuthorization"] {
            XCTAssertTrue(system.capabilities.contains(method), "systemBridge should register \(method)")
        }
        let remoteReply: [String: Any] = await withCheckedContinuation { done in
            system.respondRemote(to: ["id": 1, "owner": 1, "method": "secrets.get", "params": ["name": "github"]]) {
                done.resume(returning: $0)
            }
        }
        XCTAssertEqual((remoteReply["error"] as? [String: Any])?["code"] as? String, "unavailable")

        let server = try server()
        defer { server.stop() }
        let store = MemoryLedgerStore()
        let ledger = PermissionLedger(store: store)
        let device = DeviceBridge(presenter: SilentPresenter(), ledger: ledger)
        device.addSecrets(sharedSecrets)
        let prompts = RecordingPresenter()
        let host = KernelHost(
            device: device,
            prompts: prompts,
            folders: FolderGrants(store: MemoryFolderStore()),
            secrets: sharedSecrets,
            kernels: AppKernels(device: DeviceBridge(presenter: SilentPresenter(), ledger: PermissionLedger(store: MemoryLedgerStore())))
        )
        host.notebookRoot = URL(fileURLWithPath: "/root", isDirectory: true)
        let ui = uiView()
        host.attach(to: ui)
        host.uiWillLoad(server.url)
        ui.load(URLRequest(url: server.url))
        try await waitFor(ui, "document.title === 'ui' && document.readyState === 'complete'")

        _ = try await eval(ui, """
            webkit.messageHandlers.kernelRelay.postMessage(
              { op: 'declared', path: 'Report.ipynb', capabilities: ['secrets', 'secrets:GitHub'] }); true
            """)
        try await eventually("the declared secret prompt") { !prompts.shown.isEmpty }
        XCTAssertEqual(prompts.shown.count, 1, "bare 'secrets' asks nothing; 'secrets:GitHub' asks once")
        if case let .actionSheet(title, _, _, _, _) = prompts.shown[0] {
            XCTAssertEqual(title, "“Report.ipynb” wants to read the secret “GitHub”")
        } else {
            XCTFail("expected open-time action sheet")
        }
        prompts.answer(.option(0))
        XCTAssertEqual(ledger.answer(notebook: "/root/Report.ipynb", capability: "secrets:github"), .always)

        // Record a read timestamp, then rename the folder via kernelRelay and verify it follows.
        sharedSecrets.recordRead("github", notebook: "/root/Report.ipynb")
        _ = try await eval(ui, """
            webkit.messageHandlers.kernelRelay.postMessage(
              { op: 'moved', from: 'Report.ipynb', to: 'Renamed.ipynb' }); true
            """)
        try await eventually("secret grant and read timestamp moved") {
            ledger.answer(notebook: "/root/Renamed.ipynb", capability: "secrets:github") == .always
        }
        XCTAssertNil(defaults.object(forKey: SharedSecrets.readKey(for: "github", notebook: "/root/Report.ipynb")))
        XCTAssertNotNil(defaults.object(forKey: SharedSecrets.readKey(for: "github", notebook: "/root/Renamed.ipynb")))
    }

    /// Renaming a file or parent folder moves `SharedSecrets` metadata (read
    /// timestamps and `changedBy`) even when the notebook has NO kept ledger or
    /// folder grants, through both `KernelHost` and `AppKernels` (#1020).
    @MainActor
    func testRenameMovesMetadataOnlyNotebooksAndAppKernelsWiresSecrets() async throws {
        // 1. Default AppKernels() wires secrets on its default systemBridge.
        let defaultKernels = AppKernels()
        for method in ["secrets.get", "secrets.set", "secrets.delete", "secrets.list"] {
            XCTAssertTrue(defaultKernels.device.capabilities.contains(method), "AppKernels() should register \(method)")
        }

        // 2. AppKernels(secrets:) with default device: nil wires secrets and moves
        // metadata-only notebooks (no ledger grant, no folder grant, no running kernel)
        // on both file and folder renames.
        let appStore = TestDeviceSecretStore()
        let appSuite = "KernelHostTests-appkernels-meta-\(UUID().uuidString)"
        let appDefaults = try XCTUnwrap(UserDefaults(suiteName: appSuite))
        defer { appDefaults.removePersistentDomain(forName: appSuite) }
        let appSecrets = SharedSecrets(store: appStore, defaults: appDefaults, gateKey: appSuite)
        try await appSecrets.add("tok1", name: "GitHub")
        try await appSecrets.replace("tok2", name: "GitHub", by: "/root/Team/OnceOnly.ipynb")
        appSecrets.recordRead("github", notebook: "/root/Team/OnceOnly.ipynb")

        let appKernels = AppKernels(folders: FolderGrants(store: MemoryFolderStore()), secrets: appSecrets)
        XCTAssertTrue(appKernels.device.ledger.grants.isEmpty, "notebook must have no ledger grants")
        XCTAssertTrue(appKernels.device.capabilities.contains("secrets.get"))

        // Parent folder rename via AppKernels.moved.
        appKernels.moved(from: "/root/Team", to: "/root/Org")
        XCTAssertNil(appDefaults.object(forKey: SharedSecrets.readKey(for: "github", notebook: "/root/Team/OnceOnly.ipynb")))
        XCTAssertNotNil(appDefaults.object(forKey: SharedSecrets.readKey(for: "github", notebook: "/root/Org/OnceOnly.ipynb")))
        let afterFolder = try await appSecrets.all(ledger: appKernels.device.ledger)
        XCTAssertEqual(afterFolder.first?.changedBy, "/root/Org/OnceOnly.ipynb")

        // Direct notebook rename via AppKernels.moved.
        appKernels.moved(from: "/root/Org/OnceOnly.ipynb", to: "/root/Org/Moved.ipynb")
        XCTAssertNil(appDefaults.object(forKey: SharedSecrets.readKey(for: "github", notebook: "/root/Org/OnceOnly.ipynb")))
        XCTAssertNotNil(appDefaults.object(forKey: SharedSecrets.readKey(for: "github", notebook: "/root/Org/Moved.ipynb")))
        let afterFile = try await appSecrets.all(ledger: appKernels.device.ledger)
        XCTAssertEqual(afterFile.first?.changedBy, "/root/Org/Moved.ipynb")

        // 3. KernelHost.moved (via kernelRelay) also moves metadata-only notebooks on folder rename
        // when the notebook has ZERO ledger grants and ZERO folder grants.
        let hostStore = TestDeviceSecretStore()
        let hostSuite = "KernelHostTests-host-meta-\(UUID().uuidString)"
        let hostDefaults = try XCTUnwrap(UserDefaults(suiteName: hostSuite))
        defer { hostDefaults.removePersistentDomain(forName: hostSuite) }
        let hostSecrets = SharedSecrets(store: hostStore, defaults: hostDefaults, gateKey: hostSuite)
        try await hostSecrets.add("s1", name: "Stripe")
        try await hostSecrets.replace("s2", name: "Stripe", by: "/root/OldFolder/Once.ipynb")
        hostSecrets.recordRead("stripe", notebook: "/root/OldFolder/Once.ipynb")

        let server = try server()
        defer { server.stop() }
        let hostLedger = PermissionLedger(store: MemoryLedgerStore())
        let hostDevice = DeviceBridge(presenter: SilentPresenter(), ledger: hostLedger)
        hostDevice.addSecrets(hostSecrets)
        let host = KernelHost(
            device: hostDevice,
            prompts: SilentPresenter(),
            folders: FolderGrants(store: MemoryFolderStore()),
            secrets: hostSecrets,
            kernels: AppKernels(device: DeviceBridge(presenter: SilentPresenter(), ledger: PermissionLedger(store: MemoryLedgerStore())))
        )
        host.notebookRoot = URL(fileURLWithPath: "/root", isDirectory: true)
        XCTAssertTrue(hostLedger.grants.isEmpty, "notebook must have no ledger grants")

        let ui = uiView()
        host.attach(to: ui)
        host.uiWillLoad(server.url)
        ui.load(URLRequest(url: server.url))
        try await waitFor(ui, "document.title === 'ui' && document.readyState === 'complete'")

        _ = try await eval(ui, """
            webkit.messageHandlers.kernelRelay.postMessage(
              { op: 'moved', from: 'OldFolder', to: 'NewFolder' }); true
            """)
        try await eventually("KernelHost moved metadata-only secret read key") {
            hostDefaults.object(forKey: SharedSecrets.readKey(for: "stripe", notebook: "/root/NewFolder/Once.ipynb")) != nil
        }
        XCTAssertNil(hostDefaults.object(forKey: SharedSecrets.readKey(for: "stripe", notebook: "/root/OldFolder/Once.ipynb")))
        let hostSummary = try await hostSecrets.all(ledger: hostLedger)
        XCTAssertEqual(hostSummary.first?.changedBy, "/root/NewFolder/Once.ipynb")
    }

    /// `kernelRelay` moves published widgets and background-refresh copies on
    /// rename (even without ledger/folder grants), drops them on delete with a
    /// strict `/` boundary across both `KernelHost` and `AppKernels`, and
    /// ignores empty / root / escaping paths (#494).
    @MainActor
    func testKernelRelayMovesAndDeletesPublishedWidgets() async throws {
        let server = try server()
        defer { server.stop() }

        // Separate stores for KernelHost's bridge and AppKernels' bridge, plus
        // an injected WidgetNotebooks store, so reverting ANY hop fails this test.
        let hostSuite = "KernelHostTests.hostWidgets.\(UUID().uuidString)"
        let kernelSuite = "KernelHostTests.kernelWidgets.\(UUID().uuidString)"
        let hostDefaults = try XCTUnwrap(UserDefaults(suiteName: hostSuite))
        let kernelDefaults = try XCTUnwrap(UserDefaults(suiteName: kernelSuite))
        defer {
            hostDefaults.removePersistentDomain(forName: hostSuite)
            kernelDefaults.removePersistentDomain(forName: kernelSuite)
        }
        let hostStore = UserDefaultsWidgetStore(defaults: hostDefaults, widgetKind: nil, reloadsTimelines: false)
        let kernelStore = UserDefaultsWidgetStore(defaults: kernelDefaults, widgetKind: nil, reloadsTimelines: false)

        let copiesDir = dir.appendingPathComponent("Widgets", isDirectory: true)
        let copies = WidgetNotebooks(folder: copiesDir)
        let rootDir = dir.appendingPathComponent("root", isDirectory: true)
        let tripFile = rootDir.appendingPathComponent("trips/Trip.ipynb")
        let otherFile = rootDir.appendingPathComponent("trips2/Other.ipynb")
        try FileManager.default.createDirectory(at: tripFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("{\"cells\":[]}".utf8).write(to: tripFile)
        try Data("{\"cells\":[]}".utf8).write(to: otherFile)
        _ = try copies.add(tripFile)
        _ = try copies.add(otherFile)

        let device = DeviceBridge(presenter: SilentPresenter(), ledger: PermissionLedger(store: MemoryLedgerStore()))
        device.addWidgets(PublishedWidgets(store: hostStore), enabled: { true })
        let kernelDevice = DeviceBridge(presenter: SilentPresenter(), ledger: PermissionLedger(store: MemoryLedgerStore()))
        kernelDevice.addWidgets(PublishedWidgets(store: kernelStore), enabled: { true })
        let kernels = AppKernels(device: kernelDevice)
        kernels.notebookRoot = rootDir
        let host = KernelHost(
            device: device, prompts: SilentPresenter(),
            folders: FolderGrants(store: MemoryFolderStore()), kernels: kernels, widgetCopies: copies
        )
        host.notebookRoot = rootDir
        let ui = uiView()
        host.attach(to: ui)
        host.uiWillLoad(server.url)
        ui.load(URLRequest(url: server.url))
        try await waitFor(ui, "document.title === 'ui' && document.readyState === 'complete'")

        let tripPath = tripFile.standardizedFileURL.path
        let otherPath = otherFile.standardizedFileURL.path
        let travelPath = rootDir.appendingPathComponent("travel/Trip.ipynb").standardizedFileURL.path
        let otherNorm = WidgetNotebooks.normalizedDarwinPath(otherPath)
        let travelNorm = WidgetNotebooks.normalizedDarwinPath(travelPath)

        // Publish widgets to both independent bridges (with NO ledger or folder grants).
        for bridge in [device, kernelDevice] {
            bridge.setNotebook(tripPath, for: 1)
            bridge.setNotebook(otherPath, for: 2)
            for owner in [1, 2] {
                bridge.respond(
                    to: ["id": owner, "owner": owner, "method": "widget.update", "params": ["kind": "k", "content": ["title": "T"]]]
                ) { _ in }
            }
        }
        XCTAssertEqual(Set(hostStore.load().map(\.notebook)), [tripPath, otherPath])
        XCTAssertEqual(Set(kernelStore.load().map(\.notebook)), [tripPath, otherPath])

        // Folder rename through kernelRelay moves hostStore, kernelStore, and copies; `trips2` stays untouched.
        _ = try await eval(ui, """
            webkit.messageHandlers.kernelRelay.postMessage({ op: 'moved', from: 'trips', to: 'travel' }); true
            """)
        try await eventually("widget and copies moved across KernelHost and AppKernels") {
            Set(hostStore.load().map(\.notebook)) == [travelPath, otherPath]
                && Set(kernelStore.load().map(\.notebook)) == [travelPath, otherPath]
                && Set(copies.list().map(\.path)) == [travelNorm, otherNorm]
        }

        // Guard unit checks: every condition in `isMutablePath` is uniquely tested,
        // including `notebookRoot: nil` cases for empty and `"/"`.
        XCTAssertFalse(KernelHost.isMutablePath("", notebookRoot: nil))
        XCTAssertFalse(KernelHost.isMutablePath("/", notebookRoot: nil))
        XCTAssertTrue(KernelHost.isMutablePath("/a/b.ipynb", notebookRoot: nil))
        XCTAssertFalse(KernelHost.isMutablePath("", notebookRoot: rootDir))
        XCTAssertFalse(KernelHost.isMutablePath("/", notebookRoot: URL(fileURLWithPath: "/")))
        XCTAssertTrue(KernelHost.isMutablePath("/Users/alice/A.ipynb", notebookRoot: URL(fileURLWithPath: "/")))
        XCTAssertFalse(KernelHost.isMutablePath(rootDir.standardizedFileURL.path, notebookRoot: rootDir))
        XCTAssertFalse(KernelHost.isMutablePath("/outside/x.ipynb", notebookRoot: rootDir))
        XCTAssertTrue(KernelHost.isMutablePath(travelPath, notebookRoot: rootDir))

        // Relay negative tests for BOTH `moved` and `deleted`: empty, whitespace-only,
        // root, dot, and escaping paths must be refused.
        _ = try await eval(ui, """
            for (const p of ['', '   ', '/', '.', '..', '../outside']) {
              webkit.messageHandlers.kernelRelay.postMessage({ op: 'moved', from: p, to: 'safe' });
              webkit.messageHandlers.kernelRelay.postMessage({ op: 'moved', from: 'travel', to: p });
              webkit.messageHandlers.kernelRelay.postMessage({ op: 'deleted', path: p });
            }
            true
            """)
        // Wait briefly and confirm nothing was moved or wiped.
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(Set(hostStore.load().map(\.notebook)), [travelPath, otherPath])
        XCTAssertEqual(Set(kernelStore.load().map(\.notebook)), [travelPath, otherPath])
        XCTAssertEqual(Set(copies.list().map(\.path)), [travelNorm, otherNorm])

        // Leading/trailing whitespace in a legitimate filename is preserved on move & delete.
        let spacedFile = rootDir.appendingPathComponent(" spaced.ipynb")
        try Data("{\"cells\":[]}".utf8).write(to: spacedFile)
        _ = try copies.add(spacedFile)
        let spacedPath = spacedFile.standardizedFileURL.path
        let spacedMovedPath = rootDir.appendingPathComponent(" kept.ipynb").standardizedFileURL.path
        let spacedMovedNorm = WidgetNotebooks.normalizedDarwinPath(spacedMovedPath)
        for bridge in [device, kernelDevice] {
            bridge.setNotebook(spacedPath, for: 3)
            bridge.respond(
                to: ["id": 3, "owner": 3, "method": "widget.update", "params": ["kind": "k", "content": ["title": "S"]]]
            ) { _ in }
        }
        _ = try await eval(ui, """
            webkit.messageHandlers.kernelRelay.postMessage({ op: 'moved', from: ' spaced.ipynb', to: ' kept.ipynb' }); true
            """)
        try await eventually("leading-space filename moved preserving whitespace") {
            hostStore.load().contains { $0.notebook == spacedMovedPath }
                && kernelStore.load().contains { $0.notebook == spacedMovedPath }
                && copies.list().contains { $0.path == spacedMovedNorm }
        }
        _ = try await eval(ui, """
            webkit.messageHandlers.kernelRelay.postMessage({ op: 'deleted', path: ' kept.ipynb' }); true
            """)
        try await eventually("leading-space filename deleted preserving whitespace") {
            !hostStore.load().contains { $0.notebook == spacedMovedPath }
                && !kernelStore.load().contains { $0.notebook == spacedMovedPath }
                && !copies.list().contains { $0.path == spacedMovedNorm }
        }

        // Delete through kernelRelay drops `travel` from hostStore, kernelStore, and copies; `trips2` stays.
        _ = try await eval(ui, """
            webkit.messageHandlers.kernelRelay.postMessage({ op: 'deleted', path: 'travel' }); true
            """)
        try await eventually("widget and copies deleted across KernelHost and AppKernels") {
            hostStore.load().map(\.notebook) == [otherPath]
                && kernelStore.load().map(\.notebook) == [otherPath]
                && copies.list().map(\.path) == [otherNorm]
        }
    }

    /// #1012: `KernelHost.systemBridge` registers `device.vision` (on-device,
    /// no permission trio, allowed headless), while `deviceRemote` never
    /// exposes Vision methods to remote kernels.
    @MainActor
    func testSystemBridgeExposesVisionAndRemoteDoesNot() {
        let bridge = KernelHost.systemBridge(folders: FolderGrants(store: MemoryFolderStore()))
        XCTAssertTrue(bridge.capabilities.contains("vision.recognizeText"))
        XCTAssertTrue(bridge.capabilities.contains("vision.barcodes"))
        XCTAssertFalse(bridge.capabilities.contains("vision.authorizationStatus"))
        XCTAssertFalse(bridge.capabilities.contains("vision.requestAuthorization"))

        let headless = bridge.engineDevice(headless: true)
        XCTAssertTrue(headless.allows("vision.recognizeText"))
        XCTAssertTrue(headless.allows("vision.barcodes"))

        var remoteHello: [String: Any]?
        bridge.respondRemote(to: ["owner": 1, "method": "hello", "params": [:]]) { remoteHello = $0 }
        let remoteCaps = (remoteHello?["result"] as? [String: Any])?["capabilities"] as? [String] ?? []
        XCTAssertFalse(remoteCaps.contains("vision.recognizeText"))
        XCTAssertFalse(remoteCaps.contains("vision.barcodes"))

        var remoteCall: [String: Any]?
        bridge.respondRemote(to: ["id": 1, "owner": 1, "method": "vision.recognizeText", "params": [:]]) { remoteCall = $0 }
        XCTAssertEqual((remoteCall?["error"] as? [String: Any])?["code"] as? String, "unavailable")
    }

    /// #1014: `KernelHost.systemBridge` wires `device.maps` for on-device and
    /// headless runs, while `deviceRemote` leaves `maps.*` out and refuses it.
    @MainActor
    func testSystemBridgeExposesMapsAndRemoteExcludesIt() throws {
        let bridge = KernelHost.systemBridge(folders: FolderGrants(store: MemoryFolderStore()))
        for method in ["maps.search", "maps.directions", "maps.travelTime"] {
            XCTAssertTrue(bridge.capabilities.contains(method), "systemBridge should expose \(method)")
        }

        let headless = bridge.engineDevice(headless: true)
        for method in ["maps.search", "maps.directions", "maps.travelTime"] {
            XCTAssertTrue(headless.allows(method), "headless engine should allow \(method)")
        }

        var remoteHello: [String: Any]?
        bridge.respondRemote(to: ["owner": 1, "method": "hello", "params": [:]]) { remoteHello = $0 }
        let remoteCaps = try XCTUnwrap((remoteHello?["result"] as? [String: Any])?["capabilities"] as? [String])
        for method in ["maps.search", "maps.directions", "maps.travelTime"] {
            XCTAssertFalse(remoteCaps.contains(method), "deviceRemote must not list \(method)")
        }

        var remoteCall: [String: Any]?
        bridge.respondRemote(to: ["id": 1, "owner": 1, "method": "maps.search", "params": ["query": "coffee"]]) { remoteCall = $0 }
        let error = try XCTUnwrap(remoteCall?["error"] as? [String: Any])
        XCTAssertEqual(error["code"] as? String, "unavailable")
    }

    /// Registers both cdp-browser and Pyodide (`python`), passes Pyodide's
    /// start options (`name`, `allowPackageInstalls`, `location`, `contents`),
    /// cross-origin isolates `kernel.html` and `/assets/*` module Workers via
    /// `AppKernels.staticHeaders` while leaving `index.html` un-isolated, and
    /// verifies that token-authenticated `credentials: 'omit'` API fetches
    /// never leak a login cookie into `kernel.html`'s data store (#292, #557).
    @MainActor
    func testRegistersPyodideCrossOriginIsolatesKernelWebViewAndPreservesCookieIsolation() async throws {
        let assetsDir = dir.appendingPathComponent("web/assets")
        try FileManager.default.createDirectory(at: assetsDir, withIntermediateDirectories: true)
        try """
        self.postMessage({
          isolated: self.crossOriginIsolated === true,
          hasSAB: typeof SharedArrayBuffer === 'function',
        });
        """.write(to: assetsDir.appendingPathComponent("check-worker.js"), atomically: true, encoding: .utf8)

        let tripsDir = dir.appendingPathComponent("trips")
        try FileManager.default.createDirectory(at: tripsDir, withIntermediateDirectories: true)

        var cfg: [String: any Sendable] = [
            "root_dir": dir.path,
            "static_dir": dir.appendingPathComponent("web").path,
            "cookie_secret_file": dir.appendingPathComponent("cookie_secret").path,
            "port": 0,
        ]
        AppKernels.mergeStaticHeaders(into: &cfg)
        let server = try ServerHost(config: cfg)
        defer { server.stop() }

        let ledger = PermissionLedger(store: MemoryLedgerStore())
        let kernels = AppKernels(device: DeviceBridge(presenter: SilentPresenter(), ledger: ledger))
        kernels.notebookRoot = dir
        kernels.allowPackageInstalls = { false }
        try kernels.serve(server)
        let ui = uiView()
        kernels.lend(ui)

        // UI page stays un-isolated so notebook HTML/iframes/images work unrestricted.
        ui.load(URLRequest(url: server.url))
        try await waitFor(ui, "location.protocol === 'http:' && location.search === '' && document.readyState === 'complete'")
        let uiIsolated = try await eval(ui, "window.crossOriginIsolated === true") as? Bool
        XCTAssertEqual(uiIsolated, false)

        // Both in-app kernelspecs are registered, with cdp-browser first and python second.
        let (listed, specsRaw) = try await request(server, "GET", "/api/kernelspecs")
        XCTAssertEqual(listed, 200)
        let specsJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(specsRaw.utf8)) as? [String: Any])
        let kernelspecs = try XCTUnwrap(specsJSON["kernelspecs"] as? [String: Any])
        let pyEntry = try XCTUnwrap(kernelspecs[AppKernels.pyodideKernelName] as? [String: Any])
        let pySpec = try XCTUnwrap(pyEntry["spec"] as? [String: Any])
        XCTAssertEqual(pySpec["display_name"] as? String, "Python (Pyodide, in app)")
        XCTAssertEqual(pySpec["language"] as? String, "python")
        let pyCaps = (pySpec["metadata"] as? [String: Any])?["capabilities"] as? [String: Any]
        XCTAssertNil(pyCaps?["device"])

        // Start a Python session inside trips/ and verify start options delivered to kernel.html.
        let (created, session) = try await request(
            server, "POST", "/api/sessions",
            #"{"path": "trips/Py.ipynb", "type": "notebook", "name": "trips/Py.ipynb", "kernel": {"name": "python"}}"#)
        XCTAssertEqual(created, 201, session)
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(session.utf8)) as? [String: Any])
        let id = try XCTUnwrap((obj["kernel"] as? [String: Any])?["id"] as? String)
        try await eventually("python kernel idle") {
            try await self.request(server, "GET", "/api/kernels/\(id)").1.contains(#""execution_state":"idle""#)
        }

        let startInfo = try await kernels.webView.callAsyncJavaScript(
            "return window.starts.find(s => s.kernel === id) ?? null",
            arguments: ["id": id],
            in: nil,
            contentWorld: .page
        ) as? [String: Any]
        let start = try XCTUnwrap(startInfo)
        XCTAssertEqual(start["name"] as? String, "python")
        XCTAssertEqual(start["allowPackageInstalls"] as? Bool, false)
        XCTAssertEqual(start["location"] as? String, "trips")
        let contents = try XCTUnwrap(start["contents"] as? [String: Any])
        let baseUrl = try XCTUnwrap(contents["baseUrl"] as? String)
        let token = try XCTUnwrap(contents["token"] as? String)
        XCTAssertTrue(baseUrl.hasPrefix("http://127.0.0.1:"))
        XCTAssertFalse(token.isEmpty)

        // kernel.html AND its /assets/* module Worker are cross-origin isolated with SharedArrayBuffer.
        let pageIsolated = try await eval(
            kernels.webView,
            "window.crossOriginIsolated === true && typeof SharedArrayBuffer === 'function'"
        ) as? Bool
        XCTAssertEqual(pageIsolated, true)

        let workerResult = try await kernels.webView.callAsyncJavaScript("""
            return await new Promise((resolve, reject) => {
              const w = new Worker('/assets/check-worker.js', { type: 'module' });
              w.onmessage = e => { w.terminate(); resolve(e.data); };
              w.onerror = e => { w.terminate(); reject(e.message || 'worker error'); };
            });
            """, contentWorld: .page) as? [String: Any]
        XCTAssertEqual(workerResult?["isolated"] as? Bool, true)
        XCTAssertEqual(workerResult?["hasSAB"] as? Bool, true)

        // Security invariant (#557): Pyodide's token-authenticated fetch with
        // `credentials: 'omit'` succeeds, yet leaves NO login cookie in
        // kernel.html's WKWebsiteDataStore so unauthenticated fetches and
        // kernel WebSockets stay refused.
        let fetchResult = try await kernels.webView.callAsyncJavaScript("""
            const authed = await fetch(baseUrl + 'api/contents/trips', {
              credentials: 'omit',
              headers: { Authorization: 'token ' + token },
            });
            const unauthed = await fetch('/api/contents/');
            const socket = await new Promise(done => {
              const ws = new WebSocket(`ws://${location.host}/api/kernels/${id}/channels`);
              ws.onopen = () => { ws.close(); done('open'); };
              ws.onerror = () => done('refused');
              ws.onclose = () => done('refused');
            });
            return { authed: authed.status, unauthed: unauthed.status, socket };
            """,
            arguments: ["baseUrl": baseUrl, "token": token, "id": id],
            in: nil,
            contentWorld: .page
        ) as? [String: Any]
        XCTAssertEqual(fetchResult?["authed"] as? Int, 200)
        XCTAssertEqual(fetchResult?["unauthed"] as? Int, 403)
        XCTAssertEqual(fetchResult?["socket"] as? String, "refused")
        let cookies = await kernels.webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        XCTAssertFalse(
            cookies.contains { $0.name.hasPrefix("username-") && $0.portList?.contains(NSNumber(value: server.url.port ?? 0)) != false },
            "kernel web view must never store a login cookie: \(cookies.map(\.name))"
        )

        let (deleted, _) = try await request(server, "DELETE", "/api/kernels/\(id)")
        XCTAssertEqual(deleted, 204)

        // Start a Python session directly at the server root (`location == ""`) and
        // verify AppKernels withholds `start["contents"]` (and its token) (#292, #557).
        let (rootCreated, rootSession) = try await request(
            server, "POST", "/api/sessions",
            #"{"path": "RootPy.ipynb", "type": "notebook", "name": "RootPy.ipynb", "kernel": {"name": "python"}}"#)
        XCTAssertEqual(rootCreated, 201, rootSession)
        let rootObj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rootSession.utf8)) as? [String: Any])
        let rootID = try XCTUnwrap((rootObj["kernel"] as? [String: Any])?["id"] as? String)
        try await eventually("root python kernel idle") {
            try await self.request(server, "GET", "/api/kernels/\(rootID)").1.contains(#""execution_state":"idle""#)
        }
        let rootStartInfo = try await kernels.webView.callAsyncJavaScript(
            "return window.starts.find(s => s.kernel === id) ?? null",
            arguments: ["id": rootID],
            in: nil,
            contentWorld: .page
        ) as? [String: Any]
        let rootStart = try XCTUnwrap(rootStartInfo)
        XCTAssertEqual(rootStart["name"] as? String, "python")
        XCTAssertEqual(rootStart["location"] as? String, "")
        XCTAssertNil(rootStart["contents"], "AppKernels must withhold contents/token when location is empty")
        let (rootDeleted, _) = try await request(server, "DELETE", "/api/kernels/\(rootID)")
        XCTAssertEqual(rootDeleted, 204)
    }

    func testContentsLocationMapsSingleRootSymlinksAndMultiRootMounts() throws {
        // 1. Mac root `/` strips the leading slash.
        let macRoot = URL(fileURLWithPath: "/", isDirectory: true)
        let macLaunch = #"{"kernelspec":"python","cwd":"/Users/alice/work","env":{}}"#
        XCTAssertEqual(
            AppKernels.contentsLocation(in: macLaunch, mountTable: nil, contentsRoot: macRoot),
            "Users/alice/work"
        )
        // Background server with a narrower launchRoot still maps relative to embedded `/` root.
        let bgLaunch = #"{"kernelspec":"python","cwd":"/Users/alice/work/sub","env":{}}"#
        XCTAssertEqual(
            AppKernels.contentsLocation(
                in: bgLaunch,
                mountTable: nil,
                contentsRoot: macRoot,
                launchRoot: URL(fileURLWithPath: "/Users/alice", isDirectory: true)
            ),
            "Users/alice/work/sub"
        )
        // Background server `ProviderKernel::start` omits `cwd` and sends only `JPY_SESSION_NAME`.
        let bgTopLevelSession = #"{"kernelspec":"python","env":{"JPY_SESSION_NAME":"Demo.ipynb"}}"#
        XCTAssertEqual(
            AppKernels.contentsLocation(
                in: bgTopLevelSession,
                mountTable: nil,
                contentsRoot: macRoot,
                launchRoot: URL(fileURLWithPath: "/Users/alice", isDirectory: true)
            ),
            "Users/alice"
        )
        let bgNestedSession = #"{"kernelspec":"python","env":{"JPY_SESSION_NAME":"trips/Demo.ipynb"}}"#
        XCTAssertEqual(
            AppKernels.contentsLocation(
                in: bgNestedSession,
                mountTable: nil,
                contentsRoot: macRoot,
                launchRoot: URL(fileURLWithPath: "/Users/alice", isDirectory: true)
            ),
            "Users/alice/trips"
        )
        // Standalone kernel launch (neither `cwd` nor `JPY_SESSION_NAME`) falls back to `launchRoot`.
        let standaloneLaunch = #"{"kernelspec":"python","env":{}}"#
        XCTAssertEqual(
            AppKernels.contentsLocation(
                in: standaloneLaunch,
                mountTable: nil,
                contentsRoot: macRoot,
                launchRoot: URL(fileURLWithPath: "/Users/alice", isDirectory: true)
            ),
            "Users/alice"
        )
        // Notebook directly at filesystem root `/` (no launchRoot) yields "" so DriveFS refuses to mount `/`.
        let fsRootSession = #"{"kernelspec":"python","env":{"JPY_SESSION_NAME":"/Demo.ipynb"}}"#
        XCTAssertEqual(
            AppKernels.contentsLocation(
                in: fsRootSession,
                mountTable: nil,
                contentsRoot: macRoot
            ),
            ""
        )
        // Traversal in a relative JPY_SESSION_NAME cannot escape `launchRoot`.
        let bgEscapeSession = #"{"kernelspec":"python","env":{"JPY_SESSION_NAME":"../../etc/Demo.ipynb"}}"#
        XCTAssertEqual(
            AppKernels.contentsLocation(
                in: bgEscapeSession,
                mountTable: nil,
                contentsRoot: macRoot,
                launchRoot: URL(fileURLWithPath: "/Users/alice", isDirectory: true)
            ),
            ""
        )

        // 2. Single-root temp dir handles canonical `/private/var` vs `/var`.
        let sub = dir.appendingPathComponent("alpha/beta", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let canonicalSub = AppKernels.canonicalPath(sub)
        let subLaunch = try String(
            decoding: JSONSerialization.data(withJSONObject: ["kernelspec": "python", "cwd": canonicalSub]),
            as: UTF8.self
        )
        XCTAssertEqual(
            AppKernels.contentsLocation(in: subLaunch, mountTable: nil, contentsRoot: dir),
            "alpha/beta"
        )
        // Root itself maps to "".
        let rootLaunch = try String(
            decoding: JSONSerialization.data(withJSONObject: ["kernelspec": "python", "cwd": AppKernels.canonicalPath(dir)]),
            as: UTF8.self
        )
        XCTAssertEqual(
            AppKernels.contentsLocation(in: rootLaunch, mountTable: nil, contentsRoot: dir),
            ""
        )

        // 3. Multi-root MountTable (iOS #465) maps into virtual `<mount>/<rel>` paths.
        let appDocs = dir.appendingPathComponent("Docs", isDirectory: true)
        let picked = dir.appendingPathComponent("Picked", isDirectory: true)
        let trips = appDocs.appendingPathComponent("trips", isDirectory: true)
        try FileManager.default.createDirectory(at: trips, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: picked, withIntermediateDirectories: true)
        let table = MountTable([
            .init(name: "Ganymede", url: appDocs),
            .init(name: "Work", url: picked),
        ])
        let iosTrips = try String(
            decoding: JSONSerialization.data(withJSONObject: ["kernelspec": "python", "cwd": AppKernels.canonicalPath(trips)]),
            as: UTF8.self
        )
        XCTAssertEqual(
            AppKernels.contentsLocation(in: iosTrips, mountTable: table, contentsRoot: nil),
            "Ganymede/trips"
        )
        let iosPicked = try String(
            decoding: JSONSerialization.data(withJSONObject: ["kernelspec": "python", "cwd": AppKernels.canonicalPath(picked)]),
            as: UTF8.self
        )
        XCTAssertEqual(
            AppKernels.contentsLocation(in: iosPicked, mountTable: table, contentsRoot: nil),
            "Work"
        )
        // Outside all mounts falls back cleanly to "".
        let outside = #"{"kernelspec":"python","cwd":"/etc","env":{}}"#
        XCTAssertEqual(
            AppKernels.contentsLocation(in: outside, mountTable: table, contentsRoot: nil),
            ""
        )
        // iOS `JPY_SESSION_NAME`-only fallback keeps virtual `<mount>` and `<mount>/<sub>` paths intact.
        let iosTopSession = #"{"kernelspec":"python","env":{"JPY_SESSION_NAME":"Ganymede/Demo.ipynb"}}"#
        XCTAssertEqual(
            AppKernels.contentsLocation(in: iosTopSession, mountTable: table, contentsRoot: nil),
            "Ganymede"
        )
        let iosNestedSession = #"{"kernelspec":"python","env":{"JPY_SESSION_NAME":"Work/sub/Demo.ipynb"}}"#
        XCTAssertEqual(
            AppKernels.contentsLocation(in: iosNestedSession, mountTable: table, contentsRoot: nil),
            "Work/sub"
        )
        // Unknown mounts and traversal in relative iOS session names return "" so no token is sent.
        let iosUnknownSession = #"{"kernelspec":"python","env":{"JPY_SESSION_NAME":"Unknown/Demo.ipynb"}}"#
        XCTAssertEqual(
            AppKernels.contentsLocation(in: iosUnknownSession, mountTable: table, contentsRoot: nil),
            ""
        )
        let iosEscapeSession = #"{"kernelspec":"python","env":{"JPY_SESSION_NAME":"../escape/Demo.ipynb"}}"#
        XCTAssertEqual(
            AppKernels.contentsLocation(in: iosEscapeSession, mountTable: table, contentsRoot: nil),
            ""
        )
    }
}

@MainActor
private final class TestDeviceSecretStore: DeviceSecretStore {
    var storage: [String: (value: String, label: String?)] = [:]
    func read(_ account: String) async throws -> String? { storage[account]?.value }
    func write(_ value: String, to account: String, label: String) async throws {
        storage[account] = (value, storage[account]?.label ?? label)
    }
    func delete(_ account: String) async throws -> Bool { storage.removeValue(forKey: account) != nil }
    func accounts() async throws -> [String] { Array(storage.keys) }
    func items() async throws -> [StoredSecret] { storage.map { StoredSecret(account: $0.key, label: $0.value.label) } }
}

/// A system permission that is already granted.
@MainActor
private final class AlwaysGranted: Permission {
    var status: PermissionStatus { .authorized }
    func request(_ done: @escaping @MainActor (PermissionStatus) -> Void) { done(.authorized) }
}
#endif
