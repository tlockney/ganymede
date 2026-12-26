import Foundation
import XCTest

#if os(iOS)
import UIKit
#endif

@MainActor
class GanymedeUITestCase: XCTestCase {
    var rootDir: URL!
    var app: XCUIApplication!
    /// The app's kernel log for this test (KernelTrace.swift), outside
    /// `rootDir` so the sidebar doesn't list it.
    private var kernelLog: URL?
    /// What that log holds so far; empty when nothing wrote one.
    var kernelLogText: String {
        kernelLog.flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? ""
    }

    #if os(macOS)
    nonisolated static let defaultKernelName = "cdp-node"
    nonisolated static let defaultKernelDisplay = "TypeScript (cdp-kernel, node)"
    #else
    nonisolated static let defaultKernelName = "cdp-browser"
    nonisolated static let defaultKernelDisplay = "TypeScript (cdp-kernel)"
    #endif

    override func setUpWithError() throws {
        try super.setUpWithError()
        continueAfterFailure = false
        rootDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ganymede-xcuitest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true)
        kernelLog = FileManager.default.temporaryDirectory
            .appendingPathComponent("ganymede-kernel-log-\(UUID().uuidString).txt", isDirectory: false)
    }

    override func tearDownWithError() throws {
        app?.terminate()
        let failed = testRun.map { $0.failureCount + $0.unexpectedExceptionCount > 0 } ?? false
        if let rootDir {
            if failed { printKeyLog(rootDir) }
            try? FileManager.default.removeItem(at: rootDir)
        }
        if failed { printKernelLog() }
        if let kernelLog {
            try? FileManager.default.removeItem(at: kernelLog)
        }
        try super.tearDownWithError()
    }

    /// The app's key log, when the test launched it with `--uitest-key-log`
    /// (KeyTrace.swift, iOS): where each hardware press went, printed when a
    /// test fails, so a failed key test shows whether its press reached the
    /// app at all.
    private func printKeyLog(_ rootDir: URL) {
        let file = rootDir.appendingPathComponent("key-log.txt")
        guard let log = try? String(contentsOf: file, encoding: .utf8) else { return }
        print("==== KEY LOG BEGIN\n\(log)==== KEY LOG END")
    }

    /// What passed between the app and its in-app kernels (#1249), printed
    /// when a test fails.
    private func printKernelLog() {
        let log = kernelLogText
        guard !log.isEmpty else {
            // Not every test starts an in-app kernel.
            print("==== KERNEL LOG: no kernel log was written")
            return
        }
        print("==== KERNEL LOG BEGIN\n\(log)==== KERNEL LOG END")
    }

    // MARK: - Launch

    @discardableResult
    func launchApp(
        root: URL? = nil,
        appearance: String? = nil,
        openPath: String? = nil,
        remoteURL: String? = nil,
        remoteToken: String? = nil,
        remoteName: String = "Test Machine",
        remoteAllowDevice: Bool = false,
        windowSize: String? = nil,
        keepState: Bool = false,
        restoresWindows: Bool = false,
        link: URL? = nil,
        extraArguments: [String] = [],
        extraEnvironment: [String: String] = [:]
    ) -> XCUIApplication {
        let application = XCUIApplication()
        var args = ["-UITesting", "--uitest-root", (root ?? rootDir).path]
        #if os(macOS)
        // Prevent AppKit NSPersistentUIManager from restoring window frames,
        // collapsed split views, or @SceneStorage after app.terminate() (#920).
        // A test of restoration (#1224) passes the opposite.
        args += ["-ApplePersistenceIgnoreState", restoresWindows ? "NO" : "YES",
                 "-NSQuitAlwaysKeepsWindows", restoresWindows ? "YES" : "NO"]
        #endif
        if let appearance {
            args += ["--uitest-appearance", appearance]
        }
        if let openPath {
            args += ["--uitest-open", openPath]
        }
        if let remoteURL {
            args += ["--uitest-remote", remoteURL, "--uitest-remote-name", remoteName]
        }
        if let remoteToken {
            args += ["--uitest-token", remoteToken]
        }
        if remoteAllowDevice {
            args.append("--uitest-remote-allow-device")
        }
        if let kernelLog {
            args += ["--uitest-kernel-log", kernelLog.path]
        }
        if let windowSize {
            args += ["--uitest-window-size", windowSize]
        }
        if keepState {
            args.append("--uitest-keep-state")
        }
        args += extraArguments
        application.launchArguments = args
        for (key, value) in extraEnvironment {
            application.launchEnvironment[key] = value
        }
        #if os(iOS)
        // A launch by a link, with the same arguments.
        if let link { application.open(link) } else { application.launch() }
        #else
        application.launch()
        #endif
        self.app = application
        return application
    }

    // MARK: - Element Queries & Wait Helpers

    func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    func elements(_ identifier: String) -> XCUIElementQuery {
        app.descendants(matching: .any).matching(identifier: identifier)
    }

    /// The page's Keyboard Shortcuts overlay (#1170), found by its Customize…
    /// button: a dialog's role and label don't reach the accessibility tree
    /// reliably, and only the overlay has that button (the editing view in
    /// Settings has Reset and + buttons instead).
    var shortcutsOverlay: XCUIElement {
        app.webViews.buttons["Customize…"].firstMatch
    }

    /// A text of the page (a cell's text, say), by part of its label or value.
    func webText(_ text: String) -> XCUIElement {
        app.webViews.firstMatch.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text))
            .firstMatch
    }

    nonisolated static func builtAppURL() -> URL? {
        var dir = Bundle(for: GanymedeUITestCase.self).bundleURL
        while dir.path != "/" {
            dir = dir.deletingLastPathComponent()
            let candidate = dir.appendingPathComponent("Ganymede.app")
            if FileManager.default.fileExists(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    func sidebarRow(_ name: String, in container: XCUIElement? = nil) -> XCUIElement {
        let stem = name.hasSuffix(".ipynb") ? String(name.dropLast(6)) : name
        let root = container ?? app!
        return root.descendants(matching: .any).matching(
            NSPredicate(
                format: "label == %@ OR label == %@ OR value == %@ OR value == %@ OR title == %@ OR title == %@ OR label BEGINSWITH %@ OR label BEGINSWITH %@",
                name, stem, name, stem, name, stem, "\(name),", "\(stem),"
            )
        ).firstMatch
    }

    @discardableResult
    func waitFor(_ element: XCUIElement, timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        XCTAssertTrue(
            element.waitForExistence(timeout: timeout),
            "Timed out waiting for element \(element)",
            file: file,
            line: line
        )
        return element
    }

    func waitForEnabled(_ element: XCUIElement, timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate(format: "exists == true AND enabled == true")
        let exp = expectation(for: predicate, evaluatedWith: element)
        let result = XCTWaiter.wait(for: [exp], timeout: timeout)
        XCTAssertEqual(result, .completed, "Element did not become enabled: \(element)", file: file, line: line)
    }

    func waitForDisabled(_ element: XCUIElement, timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate(format: "exists == true AND enabled == false")
        let exp = expectation(for: predicate, evaluatedWith: element)
        let result = XCTWaiter.wait(for: [exp], timeout: timeout)
        XCTAssertEqual(result, .completed, "Element did not become disabled: \(element)", file: file, line: line)
    }

    func waitForDisappear(_ element: XCUIElement, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) {
        let predicate = NSPredicate(format: "exists == false")
        let exp = expectation(for: predicate, evaluatedWith: element)
        let result = XCTWaiter.wait(for: [exp], timeout: timeout)
        XCTAssertEqual(result, .completed, "Element did not disappear: \(element)", file: file, line: line)
    }

    /// Whether `element` is there and enabled, read from one snapshot.
    /// Reading `exists` and then `isEnabled` races an element that goes away
    /// between the two reads: the second read fails the test with "Failed to
    /// get matching snapshot". `snapshot()` throws instead, which reads as false.
    func isEnabledNow(_ element: XCUIElement) -> Bool {
        (try? element.snapshot())?.isEnabled ?? false
    }

    /// Whether `element` can be tapped now. `isHittable` fails the test
    /// ("Failed to determine hittability") when the element vanishes or sits
    /// off screen mid-animation, such as a split-view column sliding in, so
    /// this checks one snapshot first and asks `isHittable` only when the
    /// element's centre is on screen.
    func isHittableNow(_ element: XCUIElement) -> Bool {
        guard let snap = try? element.snapshot(), !snap.frame.isEmpty else { return false }
        let centre = CGPoint(x: snap.frame.midX, y: snap.frame.midY)
        guard app.frame.contains(centre) else { return false }
        return element.isHittable
    }

    /// Where `element` is, for a failure message: its frame from one
    /// snapshot and the app's, or that it isn't in the tree.
    func whereIs(_ element: XCUIElement) -> String {
        guard let snap = try? element.snapshot() else { return "not in the tree" }
        return "frame \(snap.frame), app frame \(app.frame)"
    }

    @discardableResult
    func waitUntil(timeout: TimeInterval = 20, pollInterval: TimeInterval = 0.2, condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            RunLoop.current.run(until: Date().addingTimeInterval(pollInterval))
        }
        return condition()
    }

    /// Types a shortcut, and types it again (up to `retries` more times)
    /// while `condition` doesn't hold (#1218). On iPadOS 26 UIKit registers
    /// an app's key commands with the system only once it believes a
    /// hardware keyboard is attached, and it doesn't count XCUITest's
    /// synthetic keyboard as one. Until the app registers, a few keys
    /// later, the system sends ⌘, ⌃ and ⌥ to its own ⌘ overlay and the app
    /// gets the bare letter. Use it only for the first shortcut after a
    /// launch or a rotation, which can cost the app its key commands again,
    /// and only where the bare letter is harmless for whatever has
    /// focus (in command mode `Z` undoes a cell operation; in a cell it
    /// types). Then a retry can't undo a press that worked; `wait` is long
    /// enough for a press that worked to show.
    @discardableResult
    func typeShortcut(
        _ key: String,
        modifierFlags: XCUIElement.KeyModifierFlags,
        retries: Int = 5,
        wait: TimeInterval = 3,
        until condition: () -> Bool
    ) -> Bool {
        for _ in 0...retries {
            app.typeKey(key, modifierFlags: modifierFlags)
            if waitUntil(timeout: wait, condition: condition) { return true }
        }
        return false
    }

    /// Asks `apps/apple/scripts/run-uitests.sh`, outside the Simulator, to sample
    /// the app's and WebKit's processes (#1230), and waits for it: what a
    /// hang's main thread is doing, in the CI log and the results folder.
    /// Does nothing when the tests run without that script.
    func sampleProcesses(_ name: String, timeout: TimeInterval = 60) {
        guard let dir = ProcessInfo.processInfo.environment["UITEST_SAMPLE_DIR"], !dir.isEmpty else { return }
        let base = URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent(name)
        let done = base.appendingPathExtension("done")
        try? FileManager.default.removeItem(at: done)
        do {
            try Data().write(to: base.appendingPathExtension("request"))
        } catch {
            print("Couldn't ask for samples '\(name)': \(error)")
            return
        }
        if !waitUntil(timeout: timeout, condition: { FileManager.default.fileExists(atPath: done.path) }) {
            print("Samples '\(name)' didn't finish in \(Int(timeout)) s")
        }
    }

    /// Runs `action` (a tap, a query) and fails the test when it takes
    /// `limit` seconds or more (#1230): XCUITest waits for the app to go idle
    /// around each tap and answers each query on the app's main thread, so
    /// a slow one means the app is slow for a person too. Samples the
    /// processes first, so the failure says why.
    func assertQuick(
        _ what: String, within limit: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line,
        _ action: () -> Void
    ) {
        let start = Date()
        action()
        let elapsed = Date().timeIntervalSince(start)
        print("\(what) took \(String(format: "%.1f", elapsed)) s")
        if elapsed >= limit {
            sampleProcesses("slow-\(name.filter { $0.isLetter || $0.isNumber })-\(Int(start.timeIntervalSince1970))")
        }
        XCTAssertLessThan(elapsed, limit, "\(what) took \(Int(elapsed)) s", file: file, line: line)
    }

    func waitForNotebookOpen(timeout: TimeInterval = 30) {
        waitForEnabled(element("run-button"), timeout: timeout)
    }

    /// The web view on screen. Hidden iPad tabs' web views stay in the
    /// accessibility tree as empty elements (#1227), so `app.webViews.firstMatch`
    /// can be another tab's (#1190). Falls back to `firstMatch` when none is hittable in time.
    /// The element is bound by index, so pick it again after tabs open,
    /// close or hibernate.
    func selectedWebView(timeout: TimeInterval = 10) -> XCUIElement {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let web = app.webViews.allElementsBoundByIndex.first(where: \.isHittable) {
                return web
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        } while Date() < deadline
        return app.webViews.firstMatch
    }

    func waitForTextInWebView(_ text: String, timeout: TimeInterval = 30, file: StaticString = #filePath, line: UInt = #line) {
        let web = app.webViews.firstMatch
        waitFor(web, timeout: timeout, file: file, line: line)
        let predicate = NSPredicate(format: "label CONTAINS %@ OR value CONTAINS %@", text, text)
        let found = waitUntil(timeout: timeout) {
            // CodeMirror syntax-highlights identifiers/punctuation into separate
            // StaticText spans, while the enclosing AX TextView holds the full
            // unsplit source string (#920).
            web.staticTexts.containing(predicate).firstMatch.exists
                || web.textViews.matching(predicate).firstMatch.exists
                || app.staticTexts.containing(predicate).firstMatch.exists
                || app.textViews.matching(predicate).firstMatch.exists
        }
        XCTAssertTrue(found, "Timed out waiting for text '\(text)' in web view", file: file, line: line)
    }

    #if os(macOS)
    func setSidebarVisible(_ visible: Bool) {
        let sidebar = element("navigator-sidebar")
        let isVisible = sidebar.exists
        guard isVisible != visible else { return }
        // On macOS 26, NavigationSplitView's toolbar button keeps label "Hide Sidebar"
        // even when collapsed, and reading `.frame` while hiding can race disappearance (#919).
        let toggle = app.toolbars.buttons.matching(
            NSPredicate(format: "label == 'Hide Sidebar' OR label == 'Show Sidebar'")
        ).firstMatch
        if toggle.waitForExistence(timeout: 2), toggle.isHittable {
            toggle.click()
        } else {
            app.menuBars.menuBarItems["View"].click()
            let item = app.menuBars.menuBarItems["View"].menuItems
                .matching(identifier: "toggleSidebar:").firstMatch
            if item.waitForExistence(timeout: 2) {
                item.click()
            }
        }
        if visible {
            waitFor(sidebar, timeout: 5)
            // Let NavigationSplitView finish sliding the sidebar column into place
            // before subsequent clicks compute hit coordinates (#919).
            RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        } else {
            waitForDisappear(sidebar, timeout: 5)
        }
    }
    #endif

    #if os(iOS)
    var isPad: Bool {
        UIDevice.current.userInterfaceIdiom == .pad
    }

    /// Whether a screenshot's image has to be redrawn to be upright in
    /// landscape.
    func needsUprightRedraw(_ image: UIImage) -> Bool {
        let rawWidth = image.cgImage?.width ?? Int(image.size.width)
        let rawHeight = image.cgImage?.height ?? Int(image.size.height)
        return image.imageOrientation != .up || rawWidth < rawHeight
    }

    /// A landscape iPad's screenshot, upright. `XCUIScreen.main.screenshot()`
    /// on landscape iPad simulators returns a portrait framebuffer (with
    /// non-.up `imageOrientation` or portrait CGImage); this redraws it into
    /// landscape pixels.
    func uprightImage(_ screenshot: XCUIScreenshot) -> UIImage {
        let image = screenshot.image
        guard needsUprightRedraw(image) else { return image }
        let targetSize: CGSize
        let needsManualRotate: Bool
        if image.imageOrientation != .up, image.size.width > image.size.height {
            targetSize = image.size
            needsManualRotate = false
        } else {
            targetSize = CGSize(
                width: max(image.size.width, image.size.height),
                height: min(image.size.width, image.size.height)
            )
            needsManualRotate = true
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = image.scale
        format.opaque = true
        return UIGraphicsImageRenderer(size: targetSize, format: format).image { context in
            if needsManualRotate {
                let cg = context.cgContext
                cg.translateBy(x: 0, y: min(image.size.width, image.size.height))
                cg.rotate(by: -.pi / 2)
                image.draw(in: CGRect(origin: .zero, size: image.size))
            } else {
                image.draw(in: CGRect(origin: .zero, size: targetSize))
            }
        }
    }

    /// Closes the text editor that is open. iPhone keeps its own Close
    /// button (`editor-close-button`); since #1072 an iPad editor opens as a
    /// tab, closed with the selected tab's `×` (`ipad-tab-close`). A dirty
    /// editor asks Save / Don’t Save on both.
    func closeEditor() {
        let close = element(isPad ? "ipad-tab-close" : "editor-close-button")
        waitFor(close, timeout: 15)
        close.tap()
    }
    #endif

    // MARK: - Fixtures

    func codeCell(_ source: String) -> [String: Any] {
        [
            "cell_type": "code",
            "execution_count": NSNull(),
            "metadata": [:],
            "outputs": [],
            "source": [source],
        ]
    }

    func markdownCell(_ source: String) -> [String: Any] {
        [
            "cell_type": "markdown",
            "metadata": [:],
            "source": [source],
        ]
    }

    func notebookJSON(
        cells: [[String: Any]],
        kernelName: String = defaultKernelName,
        kernelDisplayName: String = defaultKernelDisplay,
        metadataExtra: [String: Any] = [:]
    ) -> [String: Any] {
        var metadata: [String: Any] = [
            "kernelspec": [
                "name": kernelName,
                "display_name": kernelDisplayName,
                "language": "typescript",
            ],
            "language_info": [
                "name": "typescript",
                "file_extension": ".ts",
            ],
        ]
        for (k, v) in metadataExtra {
            metadata[k] = v
        }

        return [
            "cells": cells,
            "metadata": metadata,
            "nbformat": 4,
            "nbformat_minor": 5,
        ]
    }

    @discardableResult
    func writeNotebook(
        relativePath: String,
        in baseDirectory: URL? = nil,
        cells: [[String: Any]],
        kernelName: String = defaultKernelName,
        kernelDisplayName: String = defaultKernelDisplay,
        metadataExtra: [String: Any] = [:]
    ) throws -> URL {
        let targetDir = baseDirectory ?? rootDir!
        let url = targetDir.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)

        let notebook = notebookJSON(
            cells: cells,
            kernelName: kernelName,
            kernelDisplayName: kernelDisplayName,
            metadataExtra: metadataExtra
        )
        let data = try JSONSerialization.data(withJSONObject: notebook, options: [.prettyPrinted])
        try data.write(to: url)
        return url
    }

    @discardableResult
    func writeTextFile(relativePath: String, in baseDirectory: URL? = nil, contents: String) throws -> URL {
        let targetDir = baseDirectory ?? rootDir!
        let url = targetDir.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    /// TypeScript helper embedded inside test cells to invoke `ganymede.device.v1`
    /// over `jupyter.comm` directly, without external package resolution.
    static let remoteDeviceCellHelper = """
    async function invokeRemoteDevice(method, params = {}) {
      const announce = jupyter.comm.open("ganymede.device.v1", { protocol: 1 });
      const callsComm = await new Promise((resolve, reject) => {
        const timer = setTimeout(() => reject(new Error("unavailable")), 4500);
        jupyter.comm.registerTarget("ganymede.device.v1.calls", (comm) => {
          clearTimeout(timer);
          resolve(comm);
        });
      });
      try { announce.close(); } catch {}
      return await new Promise((resolve, reject) => {
        const id = 1;
        callsComm.onMsg((msg) => {
          if (msg.data?.id !== id) return;
          if (msg.data?.error) {
            reject(new Error(String(msg.data.error.code || msg.data.error.message || "failed")));
          } else {
            resolve(msg.data?.result ?? null);
          }
        });
        callsComm.onClose(() => reject(new Error("disconnected")));
        callsComm.send({ id, method, params });
      });
    }
    """

    func copyFremontFixture(to destinationDir: URL, rewriteKernelForIOS: Bool) throws -> URL {
        let bundle = Bundle(for: GanymedeUITestCase.self)
        guard let nbURL = bundle.url(
            forResource: "2026-11-09-fremont-bridge",
            withExtension: "ipynb",
            subdirectory: "Fixtures"
        ) ?? bundle.url(forResource: "2026-11-09-fremont-bridge", withExtension: "ipynb") else {
            throw NSError(domain: "GanymedeUITests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Missing Fremont Bridge fixture notebook"])
        }

        let targetNotebook = destinationDir.appendingPathComponent("2026-11-09-fremont-bridge.ipynb")
        try FileManager.default.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        if rewriteKernelForIOS {
            let data = try Data(contentsOf: nbURL)
            var json = (try JSONSerialization.jsonObject(with: data)) as! [String: Any]
            var metadata = (json["metadata"] as? [String: Any]) ?? [:]
            metadata["kernelspec"] = [
                "name": "cdp-browser",
                "display_name": "TypeScript (cdp-kernel)",
                "language": "typescript",
            ]
            json["metadata"] = metadata
            let out = try JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted])
            try out.write(to: targetNotebook)
        } else {
            if FileManager.default.fileExists(atPath: targetNotebook.path) {
                try FileManager.default.removeItem(at: targetNotebook)
            }
            try FileManager.default.copyItem(at: nbURL, to: targetNotebook)
        }

        if let tsURL = bundle.url(forResource: "fremont", withExtension: "ts", subdirectory: "Fixtures")
            ?? bundle.url(forResource: "fremont", withExtension: "ts") {
            let targetTS = destinationDir.appendingPathComponent("fremont.ts")
            if FileManager.default.fileExists(atPath: targetTS.path) {
                try FileManager.default.removeItem(at: targetTS)
            }
            try FileManager.default.copyItem(at: tsURL, to: targetTS)
        }

        return targetNotebook
    }
}

#if os(macOS)
/// Manages a local `ganymede serve` process for connected-machine UI tests.
final class TestGanymedeServer {
    let serveRoot: URL
    let token: String
    private let baseDir: URL
    private let binaryURL: URL
    private(set) var port: Int = 0
    private var process: Process?

    var urlString: String { "http://127.0.0.1:\(port)" }

    init(binaryURL: URL? = nil, token: String = "uitest-token-\(UUID().uuidString)") throws {
        self.binaryURL = try binaryURL ?? Self.locateBinary()
        self.token = token
        self.baseDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ganymede-uitest-server-\(UUID().uuidString)", isDirectory: true)
        self.serveRoot = baseDir.appendingPathComponent("root", isDirectory: true)
        try FileManager.default.createDirectory(at: serveRoot, withIntermediateDirectories: true)
    }

    deinit {
        stop()
        try? FileManager.default.removeItem(at: baseDir)
    }

    func start(port fixedPort: Int? = nil) throws {
        stop()
        let runtimeDir = baseDir.appendingPathComponent("runtime", isDirectory: true)
        let dataDir = baseDir.appendingPathComponent("data", isDirectory: true)
        let configDir = baseDir.appendingPathComponent("config", isDirectory: true)
        for dir in [serveRoot, runtimeDir, dataDir, configDir] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }

        let targetPort = fixedPort ?? (port > 0 ? port : 0)
        let proc = Process()
        proc.executableURL = binaryURL
        proc.arguments = [
            "serve",
            "--ip", "127.0.0.1",
            "--port", String(targetPort),
            "--root-dir", serveRoot.path,
            "--token", token,
            "--notary-dir", dataDir.appendingPathComponent("notary").path,
            "--quiet",
        ]
        var env = ProcessInfo.processInfo.environment
        let userJupyter = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Jupyter", isDirectory: true).path
        env["JUPYTER_PATH"] = [env["JUPYTER_PATH"], userJupyter]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: ":")
        env["JUPYTER_RUNTIME_DIR"] = runtimeDir.path
        env["JUPYTER_DATA_DIR"] = dataDir.path
        env["GANYMEDE_DATA_DIR"] = dataDir.path
        env["GANYMEDE_CONFIG_DIR"] = configDir.path
        proc.environment = env
        let errPipe = Pipe()
        proc.standardOutput = Pipe()
        proc.standardError = errPipe
        proc.standardInput = FileHandle.nullDevice
        try proc.run()
        self.process = proc

        let infoFile = runtimeDir.appendingPathComponent("jpserver-\(proc.processIdentifier).json")
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            if let data = try? Data(contentsOf: infoFile),
               let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let resolvedPort = json["port"] as? Int,
               resolvedPort > 0 {
                self.port = resolvedPort
                if waitForStatus(port: resolvedPort) { return }
            }
            if !proc.isRunning {
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                let errText = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let suffix = errText.isEmpty ? "" : ": \(errText)"
                throw NSError(
                    domain: "TestGanymedeServer",
                    code: Int(proc.terminationStatus),
                    userInfo: [NSLocalizedDescriptionKey: "ganymede serve exited early with status \(proc.terminationStatus)\(suffix)"]
                )
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        throw NSError(domain: "TestGanymedeServer", code: 2, userInfo: [NSLocalizedDescriptionKey: "Timed out starting test ganymede serve"])
    }

    func stop() {
        if let proc = process, proc.isRunning {
            proc.terminate()
            proc.waitUntilExit()
        }
        process = nil
    }

    private func waitForStatus(port: Int) -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/api/status?token=\(token)") else { return false }
        let sem = DispatchSemaphore(value: 0)
        var ok = false
        URLSession.shared.dataTask(with: url) { _, response, _ in
            if let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) {
                ok = true
            }
            sem.signal()
        }.resume()
        _ = sem.wait(timeout: .now() + 2)
        return ok
    }

    static func locateBinary() throws -> URL {
        if let explicit = ProcessInfo.processInfo.environment["UITEST_GAN_CLI"],
           FileManager.default.isExecutableFile(atPath: explicit) {
            return URL(fileURLWithPath: explicit)
        }
        var candidates: [URL] = []
        if let builtApp = GanymedeUITestCase.builtAppURL() {
            candidates.append(builtApp.appendingPathComponent("Contents/Helpers/ganymede"))
        }
        candidates += [
            FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/ganymede"),
            URL(fileURLWithPath: "/opt/homebrew/bin/ganymede"),
            URL(fileURLWithPath: "/usr/local/bin/ganymede"),
        ]
        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        throw NSError(
            domain: "TestGanymedeServer",
            code: 3,
            userInfo: [NSLocalizedDescriptionKey: "Could not locate ganymede CLI binary"]
        )
    }
}
#endif

struct RemoteTestConfig {
    let url: String
    let token: String
    let rootDir: URL?

    static func fromEnvironmentIfPresent() -> RemoteTestConfig? {
        let env = ProcessInfo.processInfo.environment
        guard let url = env["UITEST_REMOTE_URL"], !url.isEmpty,
              let token = env["UITEST_REMOTE_TOKEN"], !token.isEmpty else {
            return nil
        }
        let root = env["UITEST_REMOTE_ROOT"].flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        return RemoteTestConfig(url: url, token: token, rootDir: root)
    }

    static func fromEnvironment() throws -> RemoteTestConfig {
        guard let config = fromEnvironmentIfPresent() else {
            throw XCTSkip("Set UITEST_REMOTE_URL/TOKEN (via apps/apple/scripts/run-uitests.sh) to run connected-machine UI tests")
        }
        return config
    }
}
