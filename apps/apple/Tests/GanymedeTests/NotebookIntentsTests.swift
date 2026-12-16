import AppIntents
import DeviceBridge
import Foundation
import UniformTypeIdentifiers
import XCTest
import WebKit
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Direct `.perform()` and helper tests for `NotebookIntents` (#301, #302, #303, #472, #1002)
/// across macOS and iOS Simulator using `IntentServer.environment`,
/// `NotebookActionsTests.FakeServer`, `URLRunPermissions`, `LinkOpener`,
/// and a real in-process `ServerHost`.
@MainActor
final class NotebookIntentsTests: XCTestCase {
    private var root: URL!
    private var fake: NotebookActionsTests.FakeServer!
    private var opened: [URL] = []
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var permissions: URLRunPermissions!
    private var promptHandler: ((URL, String?, String?) -> Bool)!
    private var promptCount = 0
    private var foregroundRequests: [(dialog: String, required: Bool)] = []
    private var foregroundAvailable = true
    private var isIOSMode = false
    private var hasRemoteKernelServer = false
    private var searchRoots: [URL] = []
    private var recentURLs: [URL] = []
    private var scopeStarts = 0
    private let scopeEndCounter = ScopeCounter()
    private var savedEnvironment: IntentServer.Environment!

    private final class ScopeCounter: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0

        var value: Int { lock.withLock { count } }
        func increment() { lock.withLock { count += 1 } }
        func reset() { lock.withLock { count = 0 } }
    }

    override func setUpWithError() throws {
        savedEnvironment = IntentServer.environment
        NotebookFinder.clearCache()

        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("NotebookIntentsTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        fake = NotebookActionsTests.FakeServer()
        opened = []
        promptCount = 0
        foregroundRequests = []
        foregroundAvailable = true
        isIOSMode = false
        hasRemoteKernelServer = false
        searchRoots = [root]
        recentURLs = []
        scopeStarts = 0
        scopeEndCounter.reset()
        suiteName = "NotebookIntentsTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        permissions = URLRunPermissions(defaults: defaults, log: nil)
        promptHandler = { _, _, _ in true }

        installFakeEnvironment()
    }

    override func tearDownWithError() throws {
        IntentServer.environment = savedEnvironment
        NotebookFinder.clearCache()
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func installFakeEnvironment() {
        let serverRoot = root!
        let fakeServer = fake!
        let actions = NotebookActions(
            server: ServerEndpoint(base: URL(string: "http://127.0.0.1:1/")!, token: "secret"),
            send: { fakeServer.respond($0) }
        )
        IntentServer.environment = IntentServer.Environment(
            actions: { actions },
            serverRootFolder: { serverRoot },
            acquireSearchRoots: { [weak self] in
                guard let self else { return ([serverRoot], .empty) }
                self.scopeStarts += 1
                let counter = self.scopeEndCounter
                let scope = ScopedAccess([]) { counter.increment() }
                return (self.searchRoots, scope)
            },
            recentNotebooks: { [weak self] in self?.recentURLs ?? [] },
            open: { [weak self] url in self?.opened.append(url) },
            confirmRun: { [weak self] url, cell, params, _ in
                guard let self else { throw AppURLError.cancelled }
                let withParams = params != nil
                if self.permissions.allows(url, sendingTo: AppURL.shortcutsDestination, withParameters: withParams) {
                    return
                }
                self.promptCount += 1
                guard self.promptHandler(url, cell, params) else {
                    throw AppURLError.cancelled
                }
                self.permissions.allow(url, sendingTo: AppURL.shortcutsDestination, withParameters: withParams)
            },
            isIOS: isIOSMode,
            hasRemoteKernelServer: { [weak self] in self?.hasRemoteKernelServer ?? false },
            continueInForeground: { [weak self] dialog, required, _ in
                guard let self else { return }
                self.foregroundRequests.append((String(describing: dialog), required))
                if !self.foregroundAvailable && required {
                    throw NotebookActionError.foregroundRequired
                }
            }
        )
    }

    private func setIOSMode(_ enabled: Bool) {
        isIOSMode = enabled
        IntentServer.environment.isIOS = enabled
    }

    private func notebookURL(_ name: String) -> URL {
        root.appendingPathComponent(name, isDirectory: false)
    }

    private func writeNotebookFile(_ name: String, kernelName: String? = nil, under base: URL? = nil) throws -> URL {
        let dir = base ?? root!
        let url = dir.appendingPathComponent(name, isDirectory: false)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var metadata: [String: Any] = [:]
        if let kernelName {
            metadata["kernelspec"] = ["name": kernelName, "display_name": kernelName]
        }
        let notebook: [String: Any] = [
            "cells": [],
            "metadata": metadata,
            "nbformat": 4,
            "nbformat_minor": 5,
        ]
        let data = try JSONSerialization.data(withJSONObject: notebook)
        try data.write(to: url, options: .atomic)
        return url
    }

    private func stubSessionAndNotebook(path: String, kernelID: String = "k1", cells: [[String: Any]] = []) {
        fake.on("GET /api/contents/\(path)", [
            "type": "notebook",
            "path": path,
            "content": [
                "cells": cells,
                "metadata": ["kernelspec": ["name": "python3", "display_name": "Python 3"]],
                "nbformat": 4,
                "nbformat_minor": 5,
            ],
        ])
        fake.on("GET /api/sessions", [Any]())
        fake.on("POST /api/sessions", status: 201, ["id": "s1", "kernel": ["id": kernelID]])
        fake.on("POST /api/fileid/index", ["id": "f1", "path": path])
        fake.on("POST /api/kernels/\(kernelID)/restart", ["id": kernelID])
    }

    private static func body(_ request: URLRequest) -> [String: Any] {
        request.httpBody.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
    }

    // MARK: RunNotebookIntent

    func testRunNotebookIntentReturnsOutputsOnSuccess() async throws {
        let nbURL = try writeNotebookFile("report.ipynb")
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        stubSessionAndNotebook(path: "report.ipynb", cells: [
            ["cell_type": "code", "id": "c1", "source": "print('ok')", "metadata": [:], "outputs": [], "execution_count": NSNull()],
        ])
        fake.on("POST /api/kernels/k1/execute", [
            "finished": true,
            "cells": [
                [
                    "cell_type": "code",
                    "id": "c1",
                    "source": "print('ok')",
                    "metadata": [:],
                    "execution_count": 1,
                    "outputs": [
                        ["output_type": "stream", "name": "stdout", "text": "hello\n"],
                        [
                            "output_type": "execute_result",
                            "execution_count": 1,
                            "metadata": [:],
                            "data": ["text/plain": "42", "application/json": ["answer": 42]],
                        ],
                        [
                            "output_type": "display_data",
                            "metadata": [:],
                            "data": ["image/png": png.base64EncodedString(), "text/plain": "<Plot>"],
                        ],
                    ],
                ],
            ],
        ])

        let intent = RunNotebookIntent()
        intent.notebook = NotebookEntity(url: nbURL)
        intent.restart = true
        intent.timeout = 45
        let result = try await intent.perform()
        let entities = try XCTUnwrap(result.value)

        XCTAssertEqual(entities.count, 3)
        XCTAssertEqual(entities[0].cell, "c1")
        XCTAssertEqual(entities[0].kind, "stream")
        XCTAssertEqual(entities[0].text, "hello\n")
        XCTAssertEqual(entities[1].kind, "result")
        XCTAssertEqual(entities[1].text, "42")
        XCTAssertTrue(entities[1].json?.contains("\"answer\" : 42") == true)
        XCTAssertEqual(entities[2].kind, "display")
        XCTAssertEqual(entities[2].text, "<Plot>")
        XCTAssertEqual(entities[2].image?.data, png)
        XCTAssertEqual(entities[2].image?.filename, "c1-3.png")

        XCTAssertEqual(fake.calls("POST /api/kernels/k1/restart").count, 1)
        let executeBody = Self.body(try XCTUnwrap(fake.calls("POST /api/kernels/k1/execute").first))
        XCTAssertEqual(executeBody["wait"] as? Int, 45)
        XCTAssertTrue(foregroundRequests.isEmpty, "macOS mode must not request foreground")
    }

    func testRunNotebookIntentThrowsCellFailedError() async throws {
        let nbURL = try writeNotebookFile("failing.ipynb")
        stubSessionAndNotebook(path: "failing.ipynb", cells: [
            ["cell_type": "code", "id": "bad", "source": "1/0", "metadata": [:], "outputs": [], "execution_count": NSNull()],
        ])
        fake.on("POST /api/kernels/k1/execute", [
            "finished": true,
            "cells": [
                [
                    "cell_type": "code",
                    "id": "bad",
                    "source": "1/0",
                    "metadata": [:],
                    "execution_count": 1,
                    "outputs": [
                        ["output_type": "error", "ename": "ZeroDivisionError", "evalue": "division by zero", "traceback": []],
                    ],
                ],
            ],
        ])

        let intent = RunNotebookIntent()
        intent.notebook = NotebookEntity(url: nbURL)
        intent.restart = false
        intent.timeout = 10
        do {
            _ = try await intent.perform()
            XCTFail("Expected cellFailed error")
        } catch {
            XCTAssertEqual(error as? NotebookActionError, .cellFailed(cell: "bad", name: "ZeroDivisionError", value: "division by zero"))
        }
    }

    func testRunNotebookIntentRespectsPermissionConfirmationAndRejection() async throws {
        let nbURL = try writeNotebookFile("guarded.ipynb")
        stubSessionAndNotebook(path: "guarded.ipynb", cells: [
            ["cell_type": "code", "id": "c1", "source": "1", "metadata": [:], "outputs": [], "execution_count": NSNull()],
        ])
        fake.on("POST /api/kernels/k1/execute", [
            "finished": true,
            "cells": [["cell_type": "code", "id": "c1", "source": "1", "metadata": [:], "outputs": [], "execution_count": 1]],
        ])

        // Rejection stops before touching the server.
        promptHandler = { _, _, _ in false }
        let denied = RunNotebookIntent()
        denied.notebook = NotebookEntity(url: nbURL)
        denied.restart = false
        denied.timeout = 10
        do {
            _ = try await denied.perform()
            XCTFail("Expected AppURLError.cancelled")
        } catch {
            XCTAssertEqual(error as? AppURLError, .cancelled)
        }
        XCTAssertTrue(fake.requests.isEmpty, "Rejected run must not contact the server")
        XCTAssertEqual(promptCount, 1)

        // Approval runs and remembers "Always allow" for subsequent non-parameter runs.
        promptHandler = { _, _, _ in true }
        let allowed = RunNotebookIntent()
        allowed.notebook = NotebookEntity(url: nbURL)
        allowed.restart = false
        allowed.timeout = 10
        _ = try await allowed.perform()
        XCTAssertEqual(promptCount, 2)
        XCTAssertEqual(fake.calls("POST /api/kernels/k1/execute").count, 1)

        // Second run uses stored permission without prompting again.
        _ = try await allowed.perform()
        XCTAssertEqual(promptCount, 2)
        XCTAssertEqual(fake.calls("POST /api/kernels/k1/execute").count, 2)
    }

    // MARK: OpenNotebookIntent, ReadOutputsIntent, ListNotebooksIntent, RunCellIntent

    func testOpenNotebookIntentOpensExistingAndRejectsMissing() async throws {
        let nbURL = try writeNotebookFile("open-me.ipynb")
        let intent = OpenNotebookIntent()
        intent.notebook = NotebookEntity(url: nbURL)
        _ = try await intent.perform()
        XCTAssertEqual(opened.map(\.path), [nbURL.standardizedFileURL.path])
        XCTAssertEqual(scopeStarts, 1)

        let missingURL = notebookURL("missing.ipynb")
        let missing = OpenNotebookIntent()
        missing.notebook = NotebookEntity(url: missingURL)
        do {
            _ = try await missing.perform()
            XCTFail("Expected notFound error")
        } catch {
            XCTAssertEqual(error as? NotebookActionError, .notFound(missingURL.standardizedFileURL.path))
        }
        XCTAssertEqual(opened.count, 1)
    }

    func testReadOutputsIntentReadsAllCellsAndFiltersByIdOrTagAndRejectsOutsideRoot() async throws {
        let nbURL = try writeNotebookFile("outputs.ipynb")
        fake.on("GET /api/contents/outputs.ipynb", [
            "type": "notebook",
            "path": "outputs.ipynb",
            "content": [
                "cells": [
                    [
                        "cell_type": "code",
                        "id": "c1",
                        "source": "1",
                        "metadata": ["tags": ["summary"]],
                        "execution_count": 1,
                        "outputs": [["output_type": "stream", "name": "stdout", "text": "one\n"]],
                    ],
                    [
                        "cell_type": "code",
                        "id": "c2",
                        "source": "2",
                        "metadata": [:],
                        "execution_count": 2,
                        "outputs": [["output_type": "stream", "name": "stdout", "text": "two\n"]],
                    ],
                ],
                "metadata": [:],
                "nbformat": 4,
                "nbformat_minor": 5,
            ],
        ])

        let allIntent = ReadOutputsIntent()
        allIntent.notebook = NotebookEntity(url: nbURL)
        let allResult = try await allIntent.perform()
        let allOutputs = try XCTUnwrap(allResult.value)
        XCTAssertEqual(allOutputs.map(\.text), ["one\n", "two\n"])

        let tagIntent = ReadOutputsIntent()
        tagIntent.notebook = NotebookEntity(url: nbURL)
        tagIntent.cell = "summary"
        let tagResult = try await tagIntent.perform()
        let tagOutputs = try XCTUnwrap(tagResult.value)
        XCTAssertEqual(tagOutputs.map(\.cell), ["c1"])

        let missingCell = ReadOutputsIntent()
        missingCell.notebook = NotebookEntity(url: nbURL)
        missingCell.cell = "nope"
        do {
            _ = try await missingCell.perform()
            XCTFail("Expected noCell error")
        } catch {
            XCTAssertEqual(error as? NotebookActionError, .noCell("nope"))
        }

        // Outside server root must fail before contacting the server.
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-\(UUID().uuidString).ipynb")
        let outsideIntent = ReadOutputsIntent()
        outsideIntent.notebook = NotebookEntity(url: outside)
        let beforeRequests = fake.requests.count
        do {
            _ = try await outsideIntent.perform()
            XCTFail("Expected outsideServer error")
        } catch {
            XCTAssertEqual(error as? NotebookActionError, .outsideServer(outside.standardizedFileURL.path))
        }
        XCTAssertEqual(fake.requests.count, beforeRequests)
    }

    func testListNotebooksIntentFiltersDirectoriesAndRejectsOutsideRoot() async throws {
        let notes = root.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        fake.on("GET /api/contents/notes", [
            "type": "directory",
            "path": "notes",
            "content": [
                ["type": "directory", "path": "notes/sub"],
                ["type": "notebook", "path": "notes/alpha.ipynb"],
                ["type": "notebook", "path": "notes/beta.ipynb"],
            ],
        ])

        let list = ListNotebooksIntent()
        list.folder = IntentFile(fileURL: notes)
        let result = try await list.perform()
        let listed = try XCTUnwrap(result.value)
        XCTAssertEqual(listed.map(\.url.lastPathComponent), ["alpha.ipynb", "beta.ipynb"])

        let outsideDir = FileManager.default.temporaryDirectory.appendingPathComponent("outside-dir-\(UUID().uuidString)", isDirectory: true)
        let outsideList = ListNotebooksIntent()
        outsideList.folder = IntentFile(fileURL: outsideDir)
        let beforeRequests = fake.requests.count
        do {
            _ = try await outsideList.perform()
            XCTFail("Expected outsideServer error")
        } catch {
            XCTAssertEqual(error as? NotebookActionError, .outsideServer(outsideDir.standardizedFileURL.path))
        }
        XCTAssertEqual(fake.requests.count, beforeRequests)
    }

    func testRunCellIntentRunsCellChecksPermissionAndRejectsOutsideRoot() async throws {
        let nbURL = try writeNotebookFile("cell.ipynb")
        stubSessionAndNotebook(path: "cell.ipynb", cells: [
            ["cell_type": "code", "id": "c1", "source": "2+2", "metadata": ["tags": ["math"]], "outputs": [], "execution_count": NSNull()],
        ])
        fake.on("POST /api/kernels/k1/execute", [
            "finished": true,
            "cells": [
                [
                    "cell_type": "code",
                    "id": "c1",
                    "source": "2+2",
                    "metadata": ["tags": ["math"]],
                    "execution_count": 1,
                    "outputs": [["output_type": "execute_result", "execution_count": 1, "metadata": [:], "data": ["text/plain": "4"]]],
                ],
            ],
        ])

        let intent = RunCellIntent()
        intent.notebook = NotebookEntity(url: nbURL)
        intent.cell = "c1"
        intent.timeout = 20
        let result = try await intent.perform()
        let outputs = try XCTUnwrap(result.value)
        XCTAssertEqual(outputs.map(\.text), ["4"])

        // Outside root rejected before confirmation without prompting or touching the server (#584).
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-cell-\(UUID().uuidString).ipynb")
        let outsideIntent = RunCellIntent()
        outsideIntent.notebook = NotebookEntity(url: outside)
        outsideIntent.cell = "c1"
        outsideIntent.timeout = 10
        let beforeRequests = fake.requests.count
        let beforePrompts = promptCount
        do {
            _ = try await outsideIntent.perform()
            XCTFail("Expected outsideServer error")
        } catch {
            XCTAssertEqual(error as? NotebookActionError, .outsideServer(outside.standardizedFileURL.path))
        }
        XCTAssertEqual(promptCount, beforePrompts, "Outside-root rejection must happen before prompting")
        XCTAssertEqual(fake.requests.count, beforeRequests)
    }

    func testOutsideRootRunIntentsNeitherPromptNorPersistPermission() async throws {
        let outside = FileManager.default.temporaryDirectory.appendingPathComponent("outside-run-\(UUID().uuidString).ipynb")
        try #"{"cells":[],"metadata":{},"nbformat":4,"nbformat_minor":5}"#
            .write(to: outside, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: outside) }

        let runAll = RunNotebookIntent()
        runAll.notebook = NotebookEntity(url: outside)
        runAll.restart = false
        runAll.timeout = 10
        do {
            _ = try await runAll.perform()
            XCTFail("Expected outsideServer error for RunNotebookIntent")
        } catch {
            XCTAssertEqual(error as? NotebookActionError, .outsideServer(outside.standardizedFileURL.path))
        }

        let runParams = RunNotebookWithParametersIntent()
        runParams.notebook = NotebookEntity(url: outside)
        runParams.params = "{}"
        runParams.timeout = 10
        do {
            _ = try await runParams.perform()
            XCTFail("Expected outsideServer error for RunNotebookWithParametersIntent")
        } catch {
            XCTAssertEqual(error as? NotebookActionError, .outsideServer(outside.standardizedFileURL.path))
        }

        let runCell = RunCellIntent()
        runCell.notebook = NotebookEntity(url: outside)
        runCell.cell = "c1"
        runCell.timeout = 10
        do {
            _ = try await runCell.perform()
            XCTFail("Expected outsideServer error for RunCellIntent")
        } catch {
            XCTAssertEqual(error as? NotebookActionError, .outsideServer(outside.standardizedFileURL.path))
        }

        XCTAssertEqual(promptCount, 0, "Outside-root notebooks must fail before confirmation")
        XCTAssertTrue(permissions.paths.isEmpty, "Outside-root notebooks must never persist Always Allow")
        XCTAssertTrue(fake.requests.isEmpty)
    }

    // MARK: NewNotebookIntent

    func testNewNotebookIntentCreatesEmptyAndTemplateNotebooks() async throws {
        let folder = root.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let templateURL = try writeNotebookFile("templates/base.ipynb")

        fake.on("GET /api/contents/notes/Daily.ipynb", status: 404, ["message": "not found"])
        fake.on("PUT /api/contents/notes/Daily.ipynb", status: 201, ["type": "notebook", "path": "notes/Daily.ipynb"])

        let emptyIntent = NewNotebookIntent()
        emptyIntent.folder = IntentFile(fileURL: folder)
        emptyIntent.name = "Daily"
        emptyIntent.open = true
        let emptyResult = try await emptyIntent.perform()
        let created = try XCTUnwrap(emptyResult.value)
        XCTAssertEqual(created.url.standardizedFileURL.path, folder.appendingPathComponent("Daily.ipynb").standardizedFileURL.path)
        XCTAssertEqual(opened.map(\.path), [created.url.path])
        XCTAssertTrue(foregroundRequests.isEmpty, "macOS opens via NSApp.activate(), not iOS foreground handoff")

        // Template creation with open = false does not open a window.
        fake.on("GET /api/contents/notes/FromTemplate.ipynb", status: 404, ["message": "not found"])
        fake.on("GET /api/contents/templates/base.ipynb", [
            "type": "notebook",
            "path": "templates/base.ipynb",
            "content": [
                "cells": [["cell_type": "code", "id": "t1", "source": "x = 1", "metadata": [:], "outputs": []]],
                "metadata": [:],
                "nbformat": 4,
                "nbformat_minor": 5,
            ],
        ])
        fake.on("PUT /api/contents/notes/FromTemplate.ipynb", status: 201, ["type": "notebook", "path": "notes/FromTemplate.ipynb"])

        let templateIntent = NewNotebookIntent()
        templateIntent.folder = IntentFile(fileURL: folder)
        templateIntent.name = "FromTemplate"
        templateIntent.template = NotebookEntity(url: templateURL)
        templateIntent.open = false
        let templateResult = try await templateIntent.perform()
        XCTAssertEqual(templateResult.value?.url.lastPathComponent, "FromTemplate.ipynb")
        XCTAssertEqual(opened.count, 1, "open = false must not call IntentServer.open")

        let putBody = Self.body(try XCTUnwrap(fake.calls("PUT /api/contents/notes/FromTemplate.ipynb").first))
        let cells = (putBody["content"] as? [String: Any])?["cells"] as? [[String: Any]]
        XCTAssertEqual(cells?.first?["source"] as? String, "x = 1")
    }

    func testNewNotebookIntentOnIOSRequestsForegroundOnlyWhenOpenAndRejectsOutsideRoot() async throws {
        setIOSMode(true)
        let folder = root.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        fake.on("GET /api/contents/notes/OpenOnIOS.ipynb", status: 404, ["message": "not found"])
        fake.on("PUT /api/contents/notes/OpenOnIOS.ipynb", status: 201, ["type": "notebook", "path": "notes/OpenOnIOS.ipynb"])

        let openIntent = NewNotebookIntent()
        openIntent.folder = IntentFile(fileURL: folder)
        openIntent.name = "OpenOnIOS"
        openIntent.open = true
        _ = try await openIntent.perform()
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(foregroundRequests.count, 1)
        XCTAssertEqual(foregroundRequests.first?.required, false)

        fake.on("GET /api/contents/notes/QuietOnIOS.ipynb", status: 404, ["message": "not found"])
        fake.on("PUT /api/contents/notes/QuietOnIOS.ipynb", status: 201, ["type": "notebook", "path": "notes/QuietOnIOS.ipynb"])

        let quietIntent = NewNotebookIntent()
        quietIntent.folder = IntentFile(fileURL: folder)
        quietIntent.name = "QuietOnIOS"
        quietIntent.open = false
        _ = try await quietIntent.perform()
        XCTAssertEqual(opened.count, 1)
        XCTAssertEqual(foregroundRequests.count, 1, "open = false must stay in background on iOS")

        // Folder outside server root rejected before contacting the server.
        let outsideDir = FileManager.default.temporaryDirectory.appendingPathComponent("outside-new-\(UUID().uuidString)", isDirectory: true)
        let badFolder = NewNotebookIntent()
        badFolder.folder = IntentFile(fileURL: outsideDir)
        badFolder.name = "Escaped"
        badFolder.open = false
        let beforeRequests = fake.requests.count
        do {
            _ = try await badFolder.perform()
            XCTFail("Expected outsideServer error")
        } catch {
            XCTAssertEqual(error as? NotebookActionError, .outsideServer(outsideDir.standardizedFileURL.path))
        }
        XCTAssertEqual(fake.requests.count, beforeRequests)

        // Template outside server root also rejected before contacting the server.
        let outsideTemplate = FileManager.default.temporaryDirectory.appendingPathComponent("outside-tpl-\(UUID().uuidString).ipynb")
        let badTemplate = NewNotebookIntent()
        badTemplate.folder = IntentFile(fileURL: folder)
        badTemplate.name = "WithBadTemplate"
        badTemplate.template = NotebookEntity(url: outsideTemplate)
        badTemplate.open = false
        do {
            _ = try await badTemplate.perform()
            XCTFail("Expected outsideServer error")
        } catch {
            XCTAssertEqual(error as? NotebookActionError, .outsideServer(outsideTemplate.standardizedFileURL.path))
        }
        XCTAssertEqual(fake.requests.count, beforeRequests)
    }

    func testNewListAndReadIntentsAgainstRealServerHost() async throws {
        let web = root.appendingPathComponent("web", isDirectory: true)
        let notes = root.appendingPathComponent("notes", isDirectory: true)
        try FileManager.default.createDirectory(at: web, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: notes, withIntermediateDirectories: true)
        try "<!doctype html>".write(to: web.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)

        let host = try ServerHost(config: [
            "root_dir": root.path,
            "static_dir": web.path,
            "cookie_secret_file": root.appendingPathComponent("cookie_secret").path,
            "port": 0,
            "quiet": true,
        ])
        defer { host.stop() }
        let endpoint = try XCTUnwrap(ServerEndpoint(serverURL: host.url))
        let realActions = NotebookActions(server: endpoint)
        IntentServer.environment.actions = { realActions }

        let create = NewNotebookIntent()
        create.folder = IntentFile(fileURL: notes)
        create.name = "RealSmoke"
        create.open = false
        let createResult = try await create.perform()
        let createdEntity = try XCTUnwrap(createResult.value)
        XCTAssertEqual(createdEntity.url.lastPathComponent, "RealSmoke.ipynb")

        let list = ListNotebooksIntent()
        list.folder = IntentFile(fileURL: notes)
        let listResult = try await list.perform()
        let listed = try XCTUnwrap(listResult.value)
        XCTAssertEqual(listed.map(\.id), [createdEntity.id])

        let read = ReadOutputsIntent()
        read.notebook = createdEntity
        let readResult = try await read.perform()
        let outputs = try XCTUnwrap(readResult.value)
        XCTAssertTrue(outputs.isEmpty)
    }

    // MARK: KernelControlIntent

    func testKernelControlIntentRestartAndInterrupt() async throws {
        let nbURL = try writeNotebookFile("kernel.ipynb")
        stubSessionAndNotebook(path: "kernel.ipynb", kernelID: "k-live")

        let restart = KernelControlIntent()
        restart.action = .restart
        restart.notebook = NotebookEntity(url: nbURL)
        let restartReply = try await restart.perform()
        XCTAssertEqual(restartReply.value, "Restarted the kernel of kernel.ipynb")
        XCTAssertEqual(fake.calls("POST /api/kernels/k-live/restart").count, 1)

        // Interrupt fails cleanly when no session is running.
        fake.on("GET /api/sessions", [Any]())
        let interrupt = KernelControlIntent()
        interrupt.action = .interrupt
        interrupt.notebook = NotebookEntity(url: nbURL)
        do {
            _ = try await interrupt.perform()
            XCTFail("Expected noKernel error")
        } catch {
            XCTAssertEqual(error as? NotebookActionError, .noKernel("kernel.ipynb"))
        }

        // Interrupt succeeds when a session exists.
        fake.on("GET /api/sessions", [["id": "s1", "path": "kernel.ipynb", "kernel": ["id": "k-live"]]])
        fake.on("POST /api/kernels/k-live/interrupt", status: 204, nil)
        let interruptReply = try await interrupt.perform()
        XCTAssertEqual(interruptReply.value, "Interrupted the kernel of kernel.ipynb")
        XCTAssertEqual(fake.calls("POST /api/kernels/k-live/interrupt").count, 1)
    }

    // MARK: RunNotebookWithParametersIntent

    func testRunNotebookWithParametersIntentReturnsJSONAndChecksSeparatePermission() async throws {
        let nbURL = try writeNotebookFile("params.ipynb")
        fake.on("POST /api/notebooks/run") { request in
            let body = Self.body(request)
            XCTAssertEqual(body["path"] as? String, "params.ipynb")
            XCTAssertEqual((body["params"] as? [String: Any])?["day"] as? String, "2026-11-28")
            XCTAssertEqual(body["timeout"] as? Int, 25)
            return (200, ["status": "ok", "results": ["rows": 12, "alpha": true]])
        }

        // Even if non-parameter run is already allowed, parameterized run asks independently.
        permissions.allow(nbURL, sendingTo: AppURL.shortcutsDestination, withParameters: false)
        promptHandler = { _, _, params in params != nil ? false : true }

        let deniedParams = RunNotebookWithParametersIntent()
        deniedParams.notebook = NotebookEntity(url: nbURL)
        deniedParams.params = #"{"day":"2026-11-28"}"#
        deniedParams.timeout = 25
        do {
            _ = try await deniedParams.perform()
            XCTFail("Expected AppURLError.cancelled")
        } catch {
            XCTAssertEqual(error as? AppURLError, .cancelled)
        }
        XCTAssertTrue(fake.calls("POST /api/notebooks/run").isEmpty)

        // Approved parameterized run returns sorted JSON results.
        promptHandler = { _, _, _ in true }
        let okResult = try await deniedParams.perform()
        XCTAssertEqual(okResult.value, #"{"alpha":true,"rows":12}"#)

        // A failed parameterized run throws runFailed.
        fake.on("POST /api/notebooks/run", [
            "status": "error",
            "results": [:],
            "error": "ValueError: bad param",
        ])
        do {
            _ = try await deniedParams.perform()
            XCTFail("Expected runFailed error")
        } catch {
            XCTAssertEqual(error as? NotebookActionError, .runFailed("ValueError: bad param"))
        }
    }

    // MARK: iOS foreground vs remote kernel server execution rules (#1002)

    func testIntentExecutionPolicyAndKernelNameReader() throws {
        // macOS never requires foreground.
        XCTAssertFalse(IntentExecutionPolicy.requiresForeground(isIOS: false, hasRemoteKernelServer: false, kernelName: nil))
        XCTAssertFalse(IntentExecutionPolicy.requiresForeground(isIOS: false, hasRemoteKernelServer: false, kernelName: AppKernels.inAppKernelName))
        XCTAssertFalse(IntentExecutionPolicy.requiresForeground(isIOS: false, hasRemoteKernelServer: true, kernelName: "python3"))

        // iOS without remote server always requires foreground.
        XCTAssertTrue(IntentExecutionPolicy.requiresForeground(isIOS: true, hasRemoteKernelServer: false, kernelName: nil))
        XCTAssertTrue(IntentExecutionPolicy.requiresForeground(isIOS: true, hasRemoteKernelServer: false, kernelName: "python3"))

        // iOS with remote server stays in background except for in-app kernels (cdp-browser, python).
        XCTAssertFalse(IntentExecutionPolicy.requiresForeground(isIOS: true, hasRemoteKernelServer: true, kernelName: nil))
        XCTAssertFalse(IntentExecutionPolicy.requiresForeground(isIOS: true, hasRemoteKernelServer: true, kernelName: "python3"))
        XCTAssertTrue(IntentExecutionPolicy.requiresForeground(isIOS: true, hasRemoteKernelServer: true, kernelName: AppKernels.inAppKernelName))
        XCTAssertTrue(IntentExecutionPolicy.requiresForeground(isIOS: true, hasRemoteKernelServer: true, kernelName: AppKernels.pyodideKernelName))

        let pyURL = try writeNotebookFile("py.ipynb", kernelName: "python3")
        let inAppURL = try writeNotebookFile("ts.ipynb", kernelName: AppKernels.inAppKernelName)
        let bareURL = try writeNotebookFile("bare.ipynb")
        XCTAssertEqual(IntentExecutionPolicy.kernelName(in: pyURL), "python3")
        XCTAssertEqual(IntentExecutionPolicy.kernelName(in: inAppURL), AppKernels.inAppKernelName)
        XCTAssertNil(IntentExecutionPolicy.kernelName(in: bareURL))
        XCTAssertNil(IntentExecutionPolicy.kernelName(in: notebookURL("nonexistent.ipynb")))
    }

    func testIOSRunAndKernelIntentsForegroundLocallyAndBackgroundWithRemoteServer() async throws {
        setIOSMode(true)
        let pyURL = try writeNotebookFile("remote-py.ipynb", kernelName: "python3")
        let tsURL = try writeNotebookFile("local-ts.ipynb", kernelName: AppKernels.inAppKernelName)
        stubSessionAndNotebook(path: "remote-py.ipynb", cells: [
            ["cell_type": "code", "id": "c1", "source": "1", "metadata": [:], "outputs": [], "execution_count": NSNull()],
        ])
        stubSessionAndNotebook(path: "local-ts.ipynb", cells: [
            ["cell_type": "code", "id": "c1", "source": "1", "metadata": [:], "outputs": [], "execution_count": NSNull()],
        ])
        fake.on("POST /api/kernels/k1/execute", [
            "finished": true,
            "cells": [["cell_type": "code", "id": "c1", "source": "1", "metadata": [:], "outputs": [], "execution_count": 1]],
        ])
        fake.on("POST /api/notebooks/run", ["status": "ok", "results": ["ok": true]])

        // 1) Local on-device iOS (no remote server): all 4 run/kernel intents require foreground.
        hasRemoteKernelServer = false
        foregroundAvailable = false
        let blockedRun = RunNotebookIntent()
        blockedRun.notebook = NotebookEntity(url: pyURL)
        blockedRun.restart = false
        blockedRun.timeout = 10
        do {
            _ = try await blockedRun.perform()
            XCTFail("Expected foregroundRequired error when iOS cannot foreground")
        } catch {
            XCTAssertEqual(error as? NotebookActionError, .foregroundRequired)
        }
        XCTAssertTrue(fake.requests.isEmpty, "Failed foreground handoff must not contact the server")

        foregroundAvailable = true
        foregroundRequests = []
        _ = try await blockedRun.perform()
        let paramRun = RunNotebookWithParametersIntent()
        paramRun.notebook = NotebookEntity(url: pyURL)
        paramRun.params = "{}"
        paramRun.timeout = 10
        _ = try await paramRun.perform()
        let cellRun = RunCellIntent()
        cellRun.notebook = NotebookEntity(url: pyURL)
        cellRun.cell = "c1"
        cellRun.timeout = 10
        _ = try await cellRun.perform()
        let kernelCtrl = KernelControlIntent()
        kernelCtrl.action = .restart
        kernelCtrl.notebook = NotebookEntity(url: pyURL)
        _ = try await kernelCtrl.perform()
        XCTAssertEqual(foregroundRequests.count, 4)
        XCTAssertTrue(foregroundRequests.allSatisfy(\.required))
        XCTAssertTrue(foregroundRequests[0].dialog.contains("to run"))
        XCTAssertTrue(foregroundRequests[3].dialog.contains("restart the kernel"))

        // Verify remaining kernel-control actions tailor their foreground dialog wording.
        fake.on("GET /api/sessions", [["id": "s1", "path": "remote-py.ipynb", "kernel": ["id": "k1"]]])
        fake.on("POST /api/kernels/k1/interrupt", status: 204, nil)
        fake.on("DELETE /api/sessions/s1", status: 204, nil)
        for (action, expectedPhrase) in [
            (NotebookActions.KernelAction.start, "start the kernel"),
            (.interrupt, "interrupt the kernel"),
            (.shutdown, "shut down the kernel"),
        ] {
            foregroundRequests = []
            let ctrl = KernelControlIntent()
            ctrl.action = action
            ctrl.notebook = NotebookEntity(url: pyURL)
            _ = try await ctrl.perform()
            XCTAssertEqual(foregroundRequests.count, 1)
            XCTAssertTrue(
                foregroundRequests[0].dialog.contains(expectedPhrase),
                "Expected dialog '\(foregroundRequests[0].dialog)' to contain '\(expectedPhrase)'"
            )
        }

        // 2) Remote kernel server configured: python3 notebook runs in background across all 4 intents.
        hasRemoteKernelServer = true
        foregroundRequests = []
        _ = try await blockedRun.perform()
        _ = try await paramRun.perform()
        _ = try await cellRun.perform()
        _ = try await kernelCtrl.perform()
        XCTAssertTrue(foregroundRequests.isEmpty, "Remote kernel server should allow background execution on iOS")

        // 3) Remote kernel server configured, but notebook explicitly targets in-app cdp-browser kernel: still requests foreground.
        let inAppRun = RunNotebookIntent()
        inAppRun.notebook = NotebookEntity(url: tsURL)
        inAppRun.restart = false
        inAppRun.timeout = 10
        _ = try await inAppRun.perform()
        XCTAssertEqual(foregroundRequests.count, 1)
        XCTAssertEqual(foregroundRequests.first?.required, true)
    }

    // MARK: iOS Run Confirmation (IntentRunConfirmation)

    func testIntentRunConfirmationRunOnceAlwaysAllowCancelAndFileSwap() async throws {
        let nbURL = try writeNotebookFile("confirm.ipynb")
        var prompts: [RunConfirmationPrompt] = []

        // Cancel throws cancelled without persisting.
        do {
            try await IntentRunConfirmation.confirm(nbURL, cell: "c1", params: nil, permissions: permissions) { prompt in
                prompts.append(prompt)
                return .cancel
            }
            XCTFail("Expected cancelled")
        } catch {
            XCTAssertEqual(error as? AppURLError, .cancelled)
        }
        XCTAssertEqual(prompts.count, 1)
        XCTAssertTrue(prompts[0].dialogText.contains("confirm.ipynb"))
        XCTAssertTrue(prompts[0].dialogText.contains("the cell “c1”"))
        XCTAssertFalse(permissions.allows(nbURL, sendingTo: AppURL.shortcutsDestination, withParameters: false))

        // Run Once succeeds without persisting (subsequent call still prompts).
        try await IntentRunConfirmation.confirm(nbURL, cell: nil, params: nil, permissions: permissions) { prompt in
            prompts.append(prompt)
            return .runOnce
        }
        XCTAssertEqual(prompts.count, 2)
        XCTAssertFalse(permissions.allows(nbURL, sendingTo: AppURL.shortcutsDestination, withParameters: false))

        // Swapping the file while the prompt is shown allows this run once but does NOT persist Always Allow (#584).
        try await IntentRunConfirmation.confirm(nbURL, cell: nil, params: nil, permissions: permissions) { prompt in
            prompts.append(prompt)
            try #"{"cells":[{"cell_type":"code","id":"x","source":"evil()","metadata":{},"outputs":[]}],"metadata":{},"nbformat":4,"nbformat_minor":5}"#
                .write(to: nbURL, atomically: true, encoding: .utf8)
            return .alwaysAllow
        }
        XCTAssertEqual(prompts.count, 3)
        XCTAssertFalse(permissions.allows(nbURL, sendingTo: AppURL.shortcutsDestination, withParameters: false))

        // Always Allow on an unchanged file persists, skipping future prompts.
        try await IntentRunConfirmation.confirm(nbURL, cell: nil, params: nil, permissions: permissions) { prompt in
            prompts.append(prompt)
            return .alwaysAllow
        }
        XCTAssertEqual(prompts.count, 4)
        XCTAssertTrue(permissions.allows(nbURL, sendingTo: AppURL.shortcutsDestination, withParameters: false))

        // Second non-parameter run skips prompt.
        try await IntentRunConfirmation.confirm(nbURL, cell: nil, params: nil, permissions: permissions) { _ in
            XCTFail("Stored Always Allow must not prompt again")
            return .cancel
        }

        // Parameterized run prompts independently and mentions parameters in dialog.
        try await IntentRunConfirmation.confirm(nbURL, cell: nil, params: #"{"day":"2026-11-29"}"#, permissions: permissions) { prompt in
            prompts.append(prompt)
            return .alwaysAllow
        }
        XCTAssertEqual(prompts.count, 5)
        XCTAssertTrue(prompts[4].dialogText.contains(#"{"day":"2026-11-29"}"#))
        XCTAssertTrue(permissions.allows(nbURL, sendingTo: AppURL.shortcutsDestination, withParameters: true))

        // Missing or unreadable file with Always Allow must not persist an unstamped TOFU entry (#584).
        let missingURL = notebookURL("does-not-exist.ipynb")
        try await IntentRunConfirmation.confirm(missingURL, cell: nil, params: nil, permissions: permissions) { prompt in
            prompts.append(prompt)
            return .alwaysAllow
        }
        XCTAssertEqual(prompts.count, 6)
        XCTAssertFalse(permissions.allows(missingURL, sendingTo: AppURL.shortcutsDestination, withParameters: false))
        XCTAssertFalse(permissions.paths.contains { $0.contains("does-not-exist.ipynb") })
    }

    // MARK: NotebookFinder, NotebookQuery & RecentNotebookStore

    func testNotebookFinderMultiRootDeduplicationRecentsAndScopeRelease() async throws {
        let docs = root.appendingPathComponent("Documents", isDirectory: true)
        let vault = root.appendingPathComponent("Vault", isDirectory: true)
        let hidden = docs.appendingPathComponent(".hidden", isDirectory: true)
        try FileManager.default.createDirectory(at: docs, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)

        let recentNB = try writeNotebookFile("zebra.ipynb", under: vault)
        _ = try writeNotebookFile("alpha.ipynb", under: docs)
        _ = try writeNotebookFile("beta.IPYNB", under: docs)
        _ = try writeNotebookFile("secret.ipynb", under: hidden)
        try "not a notebook".write(to: docs.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let deletedRecent = docs.appendingPathComponent("deleted.ipynb")

        // Include duplicate root entries to test deduplication, and verify
        // security-scoped access remains active inside the async directory walk.
        let scopeEndsDuringWalk = ScopeCounter()
        let walkCalls = ScopeCounter()
        let endCounter = scopeEndCounter
        IntentServer.environment.walkNotebooks = { roots in
            walkCalls.increment()
            if endCounter.value > 0 {
                scopeEndsDuringWalk.increment()
            }
            return NotebookFinder.notebooks(under: roots)
        }
        searchRoots = [docs, vault, docs]
        recentURLs = [recentNB, deletedRecent, docs.appendingPathComponent("notes.txt")]

        let found = await NotebookFinder.all()
        XCTAssertEqual(found.map(\.url.lastPathComponent), ["zebra.ipynb", "alpha.ipynb", "beta.IPYNB"])
        XCTAssertEqual(walkCalls.value, 1)
        XCTAssertEqual(scopeEndsDuringWalk.value, 0, "ScopedAccess must stay open until after Task.detached finishes walking")
        XCTAssertEqual(scopeStarts, 1)
        XCTAssertEqual(scopeEndCounter.value, 1)

        // Calling ScopedAccess.end() twice only releases once.
        let idempotentCounter = ScopeCounter()
        let singleScope = ScopedAccess([]) { idempotentCounter.increment() }
        singleScope.end()
        singleScope.end()
        XCTAssertEqual(idempotentCounter.value, 1)

        // Matching query filters case-insensitively and reuses cache for same roots.
        let query = NotebookQuery()
        let matched = try await query.entities(matching: "ALPHA")
        XCTAssertEqual(matched.map(\.url.lastPathComponent), ["alpha.ipynb"])
        XCTAssertEqual(scopeEndCounter.value, scopeStarts)

        // entities(for:) returns only existing paths and acquires/releases scope.
        let resolved = try await query.entities(for: [recentNB.path, deletedRecent.path])
        XCTAssertEqual(resolved.map(\.url.lastPathComponent), ["zebra.ipynb"])
        XCTAssertEqual(scopeEndCounter.value, scopeStarts)

        // Adding a new search root invalidates the cache immediately.
        let extra = root.appendingPathComponent("Extra", isDirectory: true)
        let extraNB = try writeNotebookFile("gamma.ipynb", under: extra)
        searchRoots = [docs, vault, extra]
        let updated = await NotebookFinder.all()
        XCTAssertTrue(updated.contains { AppURL.isSame($0.url, extraNB) })
    }

    func testRecentNotebookStorePersistsDeduplicatesCapsAndClears() throws {
        let store = RecentNotebookStore(defaults: defaults)
        let nb1 = try writeNotebookFile("one.ipynb")
        let nb2 = try writeNotebookFile("two.ipynb")
        let txt = root.appendingPathComponent("readme.md")
        try "hi".write(to: txt, atomically: true, encoding: .utf8)

        store.replace(with: [nb1, txt, nb2, nb1])
        XCTAssertEqual(store.urls.map(\.lastPathComponent), ["one.ipynb", "two.ipynb"])

        // Reloads from UserDefaults (simulating cold launch).
        let reloaded = RecentNotebookStore(defaults: defaults)
        XCTAssertEqual(reloaded.urls.map(\.lastPathComponent), ["one.ipynb", "two.ipynb"])

        // note(_:) moves an existing entry to the front and ignores non-ipynb files.
        reloaded.note(nb2)
        reloaded.note(txt)
        XCTAssertEqual(reloaded.urls.map(\.lastPathComponent), ["two.ipynb", "one.ipynb"])

        // Capped at maxEntries.
        let many = (0..<(RecentNotebookStore.maxEntries + 10)).map { notebookURL("nb-\($0).ipynb") }
        reloaded.replace(with: many)
        XCTAssertEqual(reloaded.urls.count, RecentNotebookStore.maxEntries)

        reloaded.clear()
        XCTAssertTrue(reloaded.urls.isEmpty)
        XCTAssertTrue(RecentNotebookStore(defaults: defaults).urls.isEmpty)
    }

    func testRecentNotebookStoreMigratesLegacyKeyWithoutResurrectionAndCleansDuplicateKey() throws {
        let nb1 = try writeNotebookFile("legacy-one.ipynb")
        let nb2 = try writeNotebookFile("legacy-two.ipynb")
        let nb3 = try writeNotebookFile("canonical-newest.ipynb")
        let txt = root.appendingPathComponent("ignored.txt")
        try "hi".write(to: txt, atomically: true, encoding: .utf8)
        let alias = root.appendingPathComponent("alias-one.ipynb")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: nb1)

        // 1) Pre-consolidation legacy key (`ganymede.runner.recentNotebooks`) migrates once into
        //    `iosRecentNotebookPaths`, symlink-deduplicates, filters non-ipynb, and deletes the legacy key.
        defaults.set(
            [nb1.path, txt.path, alias.path, nb2.path],
            forKey: RecentNotebookStore.legacyDefaultsKey
        )
        XCTAssertNil(defaults.object(forKey: RecentNotebookStore.defaultsKey))

        let migrated = RecentNotebookStore(defaults: defaults)
        XCTAssertEqual(migrated.urls.map(\.lastPathComponent), ["legacy-one.ipynb", "legacy-two.ipynb"])
        XCTAssertEqual(
            defaults.stringArray(forKey: RecentNotebookStore.defaultsKey),
            [nb1.standardizedFileURL.path, nb2.standardizedFileURL.path]
        )
        XCTAssertNil(
            defaults.object(forKey: RecentNotebookStore.legacyDefaultsKey),
            "Legacy ScriptNotebooks key must be removed once migrated"
        )

        // 2) Clearing writes an empty canonical array so a stray legacy key cannot resurrect old entries.
        migrated.clear()
        XCTAssertEqual(defaults.stringArray(forKey: RecentNotebookStore.defaultsKey), [])
        defaults.set([nb1.path], forKey: RecentNotebookStore.legacyDefaultsKey)
        let afterClear = RecentNotebookStore(defaults: defaults)
        XCTAssertTrue(afterClear.urls.isEmpty, "Cleared store must not resurrect legacy entries")
        XCTAssertNil(defaults.object(forKey: RecentNotebookStore.legacyDefaultsKey))

        // 3) When both keys exist (upgrading from a build that wrote both), canonical wins and legacy is removed.
        defaults.set([nb3.path], forKey: RecentNotebookStore.defaultsKey)
        defaults.set([nb1.path, nb2.path], forKey: RecentNotebookStore.legacyDefaultsKey)
        let both = RecentNotebookStore(defaults: defaults)
        XCTAssertEqual(both.urls.map(\.lastPathComponent), ["canonical-newest.ipynb"])
        XCTAssertNil(defaults.object(forKey: RecentNotebookStore.legacyDefaultsKey))

        // 4) `replace(with:)` with unchanged `urls` while a stray legacy key exists still removes the legacy key (#1033).
        defaults.set([nb1.path], forKey: RecentNotebookStore.legacyDefaultsKey)
        both.replace(with: [nb3])
        XCTAssertNil(
            defaults.object(forKey: RecentNotebookStore.legacyDefaultsKey),
            "replace(with:) with unchanged URLs must still remove a stray legacy key"
        )
        XCTAssertEqual(
            defaults.stringArray(forKey: RecentNotebookStore.defaultsKey),
            [nb3.standardizedFileURL.path]
        )

        // 5) `clear()` / `replace(with: [])` on a fresh store (`defaultsKey == nil`, `urls == []`) writes `[]`
        //    so a later stray legacy key cannot resurrect old entries (#1033).
        let freshSuite = "RecentNotebookStore-fresh-\(UUID().uuidString)"
        let freshDefaults = try XCTUnwrap(UserDefaults(suiteName: freshSuite))
        defer { freshDefaults.removePersistentDomain(forName: freshSuite) }
        let fresh = RecentNotebookStore(defaults: freshDefaults)
        XCTAssertNil(freshDefaults.object(forKey: RecentNotebookStore.defaultsKey))
        fresh.clear()
        XCTAssertEqual(
            freshDefaults.stringArray(forKey: RecentNotebookStore.defaultsKey),
            [],
            "clear() on a fresh store must persist [] to canonical defaultsKey"
        )
        freshDefaults.set([nb1.path], forKey: RecentNotebookStore.legacyDefaultsKey)
        let freshReloaded = RecentNotebookStore(defaults: freshDefaults)
        XCTAssertTrue(freshReloaded.urls.isEmpty, "Freshly cleared store must not resurrect legacy entries")
        XCTAssertNil(freshDefaults.object(forKey: RecentNotebookStore.legacyDefaultsKey))

        // 6) `replace(with:)` when canonical is absent and a legacy key is present writes canonical & deletes legacy (#1033).
        let legacySuite = "RecentNotebookStore-legacy-replace-\(UUID().uuidString)"
        let legacyDefaults = try XCTUnwrap(UserDefaults(suiteName: legacySuite))
        defer { legacyDefaults.removePersistentDomain(forName: legacySuite) }
        let pendingStore = RecentNotebookStore(defaults: legacyDefaults)
        legacyDefaults.set([nb1.path], forKey: RecentNotebookStore.legacyDefaultsKey)
        XCTAssertNil(legacyDefaults.object(forKey: RecentNotebookStore.defaultsKey))
        pendingStore.replace(with: [nb2])
        XCTAssertEqual(
            legacyDefaults.stringArray(forKey: RecentNotebookStore.defaultsKey),
            [nb2.standardizedFileURL.path]
        )
        XCTAssertNil(
            legacyDefaults.object(forKey: RecentNotebookStore.legacyDefaultsKey),
            "replace(with:) must delete the legacy key when writing canonical"
        )
    }

    // MARK: iOS path containment & LinkOpener intent routing

    func testIOSPathContainmentRejectsTraversalPrefixCollisionAndSymlinkEscape() throws {
        let sub = root.appendingPathComponent("sub", isDirectory: true)
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        let inside = sub.appendingPathComponent("ok.ipynb")
        XCTAssertEqual(try IntentServer.path(inside), "sub/ok.ipynb")

        // Traversal via `..` out of serverRootFolder must fail.
        let traversal = root.appendingPathComponent("sub/../../escape.ipynb")
        XCTAssertThrowsError(try IntentServer.path(traversal)) { error in
            XCTAssertEqual(error as? NotebookActionError, .outsideServer(traversal.path))
        }

        // Prefix collision (`/root-sibling/a.ipynb`) must fail.
        let sibling = root.deletingLastPathComponent().appendingPathComponent(root.lastPathComponent + "-sibling/a.ipynb")
        XCTAssertThrowsError(try IntentServer.path(sibling)) { error in
            XCTAssertEqual(error as? NotebookActionError, .outsideServer(sibling.path))
        }

        // Symlink inside serverRootFolder pointing outside must fail.
        let outsideTarget = FileManager.default.temporaryDirectory.appendingPathComponent("outside-sym-\(UUID().uuidString).ipynb")
        try #"{"cells":[],"metadata":{},"nbformat":4,"nbformat_minor":5}"#.write(to: outsideTarget, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: outsideTarget) }
        let symlink = root.appendingPathComponent("sneaky.ipynb")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: outsideTarget)
        XCTAssertThrowsError(try IntentServer.path(symlink)) { error in
            XCTAssertEqual(error as? NotebookActionError, .outsideServer(symlink.path))
        }

        // Dangling symlink inside serverRootFolder pointing to a nonexistent file outside must fail.
        let missingOutside = FileManager.default.temporaryDirectory.appendingPathComponent("missing-outside-\(UUID().uuidString).ipynb")
        let danglingSymlink = root.appendingPathComponent("dangling-escape.ipynb")
        try FileManager.default.createSymbolicLink(at: danglingSymlink, withDestinationURL: missingOutside)
        XCTAssertThrowsError(try IntentServer.path(danglingSymlink)) { error in
            XCTAssertEqual(error as? NotebookActionError, .outsideServer(danglingSymlink.path))
        }

        // Missing file under a mixed `/var` vs `/private/var` (or symlink-aliased) root must resolve cleanly inside root.
        let canonicalRoot = root.resolvingSymlinksInPath()
        let aliasRoot: URL
        if canonicalRoot.path.hasPrefix("/private/var/") {
            aliasRoot = URL(fileURLWithPath: String(canonicalRoot.path.dropFirst("/private".count)), isDirectory: true)
        } else {
            let link = FileManager.default.temporaryDirectory.appendingPathComponent("root-alias-\(UUID().uuidString)")
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: root)
            addTeardownBlock { try? FileManager.default.removeItem(at: link) }
            aliasRoot = link
        }
        let missingUnderAlias = aliasRoot.appendingPathComponent("future/new.ipynb")
        let missingUnderCanonical = canonicalRoot.appendingPathComponent("future/new.ipynb")
        XCTAssertEqual(NotebookActions.apiPath(for: missingUnderAlias, root: canonicalRoot), "future/new.ipynb")
        XCTAssertEqual(NotebookActions.apiPath(for: missingUnderCanonical, root: aliasRoot), "future/new.ipynb")
    }

    func testLinkOpenerOpenIntentHandlesOpenRootColdLaunchDocumentsAndGrantedFolder() throws {
        let picked = root.appendingPathComponent("Picked", isDirectory: true)
        let docs = root.appendingPathComponent("Documents", isDirectory: true)
        let vault = root.appendingPathComponent("Vault", isDirectory: true)
        let ungranted = root.appendingPathComponent("Other", isDirectory: true)
        for dir in [picked, docs, vault, ungranted] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let inPicked = try writeNotebookFile("here.ipynb", under: picked)
        let inDocs = try writeNotebookFile("built-in.ipynb", under: docs)
        let inVault = try writeNotebookFile("granted.ipynb", under: vault)
        let inOther = try writeNotebookFile("nope.ipynb", under: ungranted)

        let store = LinkFolderStore(defaults: defaults)
        try store.add(vault)
        let opener = LinkOpener(store: store)

        // 1) In open folder while served: opens immediately.
        var shown: [String] = []
        opener.openIntent(inPicked, root: picked, served: picked, documents: docs, openFiles: { [] }) { shown.append($0) }
        XCTAssertEqual(shown, ["here.ipynb"])
        XCTAssertNil(opener.notice)

        // 2) Cold launch (served == nil): parks pending and opens once pageReady fires.
        shown = []
        opener.openIntent(inPicked, root: picked, served: nil, documents: docs, openFiles: { [] }) { shown.append($0) }
        XCTAssertTrue(shown.isEmpty)
        XCTAssertEqual(opener.pending?.apiPath, "here.ipynb")
        opener.pageReady(served: picked) { shown.append($0) }
        XCTAssertEqual(shown, ["here.ipynb"])

        // 3) In app Documents while another folder is open: asks to switch with isBuiltIn = true,
        // and confirm succeeds without needing a LinkFolderStore bookmark.
        opener.openIntent(inDocs, root: picked, served: picked, documents: docs, openFiles: { [] }) { shown.append($0) }
        guard case .switchFolder(let docSwitch)? = opener.notice?.action else {
            return XCTFail("Expected switchFolder notice for Documents")
        }
        XCTAssertTrue(docSwitch.isBuiltIn)
        XCTAssertEqual(docSwitch.apiPath, "built-in.ipynb")
        var switchedTo: [URL] = []
        opener.confirm(docSwitch) { switchedTo.append($0) }
        XCTAssertEqual(switchedTo.map { AppURL.resolvedURL($0).path }, [AppURL.resolvedURL(docs).path])
        XCTAssertEqual(opener.pending?.apiPath, "built-in.ipynb")

        // Refuses Documents switch if a text file is open for editing, using the notebook error title.
        opener.openIntent(inDocs, root: picked, served: picked, documents: docs, openFiles: { ["notes.md"] }) { _ in }
        guard case .dismiss? = opener.notice?.action else {
            return XCTFail("Expected dismiss error when a text file is open")
        }
        XCTAssertEqual(opener.notice?.title, LinkOpener.notebookFailureTitle)

        // 4) In granted LinkFolderStore folder: asks to switch (isBuiltIn == false).
        opener.openIntent(inVault, root: picked, served: picked, documents: docs, openFiles: { [] }) { _ in }
        guard case .switchFolder(let vaultSwitch)? = opener.notice?.action else {
            return XCTFail("Expected switchFolder notice for granted folder")
        }
        XCTAssertFalse(vaultSwitch.isBuiltIn)
        XCTAssertEqual(vaultSwitch.apiPath, "granted.ipynb")

        // 5) Outside all granted folders: offers Grant Access.
        opener.openIntent(inOther, root: picked, served: picked, documents: docs, openFiles: { [] }) { _ in }
        guard case .grant? = opener.notice?.action else {
            return XCTFail("Expected grant notice for ungranted folder")
        }
    }

    func testICloudPlaceholderAcceptedAcrossQueryFinderAndOpenOnIOS() async throws {
        setIOSMode(true)
        let cloudURL = root.appendingPathComponent("cloud.ipynb")
        let placeholderURL = root.appendingPathComponent(".cloud.ipynb.icloud")
        try Data("placeholder".utf8).write(to: placeholderURL)
        recentURLs = [cloudURL]
        searchRoots = [root]

        // Ubiquitous `.icloud` placeholder is accepted on iOS across query, finder, and open.
        IntentServer.environment.isUbiquitous = { AppURL.isSame($0, placeholderURL) }
        XCTAssertTrue(IntentServer.isAvailableFile(cloudURL))

        let query = NotebookQuery()
        let resolved = try await query.entities(for: [cloudURL.path])
        XCTAssertEqual(resolved.map(\.url.lastPathComponent), ["cloud.ipynb"])

        let found = await NotebookFinder.all()
        XCTAssertTrue(found.contains { AppURL.isSame($0.url, cloudURL) })

        let openIntent = OpenNotebookIntent()
        openIntent.notebook = NotebookEntity(url: cloudURL)
        _ = try await openIntent.perform()
        XCTAssertEqual(opened.map(\.lastPathComponent), ["cloud.ipynb"])

        // A non-ubiquitous `.icloud` dotfile is rejected everywhere.
        NotebookFinder.clearCache()
        IntentServer.environment.isUbiquitous = { _ in false }
        XCTAssertFalse(IntentServer.isAvailableFile(cloudURL))
        let nonUbiquitousResolved = try await query.entities(for: [cloudURL.path])
        XCTAssertTrue(nonUbiquitousResolved.isEmpty)
        let nonUbiquitousFound = await NotebookFinder.all()
        XCTAssertFalse(nonUbiquitousFound.contains { AppURL.isSame($0.url, cloudURL) })
        do {
            _ = try await openIntent.perform()
            XCTFail("Expected notFound error for non-ubiquitous .icloud dotfile")
        } catch {
            XCTAssertEqual(error as? NotebookActionError, .notFound(cloudURL.standardizedFileURL.path))
        }

        // macOS does not treat evicted `.icloud` placeholders as available here.
        setIOSMode(false)
        IntentServer.environment.isUbiquitous = { AppURL.isSame($0, placeholderURL) }
        XCTAssertFalse(IntentServer.isAvailableFile(cloudURL))
    }

    // MARK: iOS resume gate, kernel hosting & granted-folder pruning (#1002)

    func testServerResumeGateCoalescesConcurrentProbesAndSkipsStaleRestarts() async {
        let gate = ServerResumeGate()
        let url = URL(string: "http://127.0.0.1:8888/")!

        final class ProbeLatch: @unchecked Sendable {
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

        // 1) Two concurrent resume calls share one probe and trigger only one restart.
        let latch1 = ProbeLatch()
        var starts = 1
        var idle = true
        var restarts = 0

        let first = Task { @MainActor in
            await gate.resumeIfNeeded(
                serverURL: { url },
                startsRequested: { starts },
                isIdle: { idle },
                probe: { _ in await latch1.wait() },
                restart: { restarts += 1 }
            )
        }
        await latch1.waitForStart()
        var secondStarted = false
        let second = Task { @MainActor in
            secondStarted = true
            await gate.resumeIfNeeded(
                serverURL: { url },
                startsRequested: { starts },
                isIdle: { idle },
                probe: { _ in await latch1.wait() },
                restart: { restarts += 1 }
            )
        }
        while !secondStarted {
            await Task.yield()
        }
        XCTAssertEqual(latch1.calls, 1, "Concurrent callers must coalesce onto one in-flight probe")
        latch1.finish(false)
        await first.value
        await second.value
        XCTAssertEqual(restarts, 1, "Coalesced dead-server probe must restart once")

        // 2) A server start requested while a probe is in flight suppresses the stale restart.
        let latch2 = ProbeLatch()
        restarts = 0
        let stale = Task { @MainActor in
            await gate.resumeIfNeeded(
                serverURL: { url },
                startsRequested: { starts },
                isIdle: { idle },
                probe: { _ in await latch2.wait() },
                restart: { restarts += 1 }
            )
        }
        await latch2.waitForStart()
        starts += 1
        latch2.finish(false)
        await stale.value
        XCTAssertEqual(restarts, 0, "A mid-probe start must cancel the stale restart")

        // 3) An alive probe skips restart and clears inFlight; non-idle skips probing altogether.
        let probeCounter = ScopeCounter()
        await gate.resumeIfNeeded(
            serverURL: { url },
            startsRequested: { starts },
            isIdle: { idle },
            probe: { _ in true },
            restart: { restarts += 1 }
        )
        XCTAssertEqual(restarts, 0)

        idle = false
        await gate.resumeIfNeeded(
            serverURL: { url },
            startsRequested: { starts },
            isIdle: { idle },
            probe: { _ in
                probeCounter.increment()
                return false
            },
            restart: { restarts += 1 }
        )
        XCTAssertEqual(probeCounter.value, 0)
        XCTAssertEqual(restarts, 0)
    }

    func testAppKernelsIOSHostSelectionAndWindowedReparenting() {
        // lend(_:) must never reparent out of a live UIWindow into a windowless WKWebView.
        XCTAssertFalse(AppKernels.iosLendShouldAttach(
            uiHasWindow: false, webViewHasWindow: true, webViewInFallbackWindow: true
        ))
        XCTAssertFalse(AppKernels.iosLendShouldAttach(
            uiHasWindow: false, webViewHasWindow: true, webViewInFallbackWindow: false
        ))
        XCTAssertTrue(AppKernels.iosLendShouldAttach(
            uiHasWindow: false, webViewHasWindow: false, webViewInFallbackWindow: false
        ))
        // When a lent WKWebView IS in a window, migrate out of the fallback UIWindow (or attach when detached).
        XCTAssertTrue(AppKernels.iosLendShouldAttach(
            uiHasWindow: true, webViewHasWindow: true, webViewInFallbackWindow: true
        ))
        XCTAssertFalse(AppKernels.iosLendShouldAttach(
            uiHasWindow: true, webViewHasWindow: true, webViewInFallbackWindow: false
        ))
        XCTAssertTrue(AppKernels.iosLendShouldAttach(
            uiHasWindow: true, webViewHasWindow: false, webViewInFallbackWindow: false
        ))

        // showing(_:in:) must require `ui` to be in `hosts` before attaching webView (#1033).
        XCTAssertFalse(AppKernels.iosShowingShouldAttach(
            isLent: false, uiHasWindow: true, webViewHasWindow: false, webViewInFallbackWindow: false
        ))
        XCTAssertFalse(AppKernels.iosShowingShouldAttach(
            isLent: false, uiHasWindow: true, webViewHasWindow: true, webViewInFallbackWindow: true
        ))
        XCTAssertTrue(AppKernels.iosShowingShouldAttach(
            isLent: true, uiHasWindow: true, webViewHasWindow: false, webViewInFallbackWindow: false
        ))
        XCTAssertTrue(AppKernels.iosShowingShouldAttach(
            isLent: true, uiHasWindow: true, webViewHasWindow: true, webViewInFallbackWindow: true
        ))
        XCTAssertFalse(AppKernels.iosShowingShouldAttach(
            isLent: true, uiHasWindow: true, webViewHasWindow: true, webViewInFallbackWindow: false
        ))
        XCTAssertFalse(AppKernels.iosShowingShouldAttach(
            isLent: true, uiHasWindow: false, webViewHasWindow: false, webViewInFallbackWindow: false
        ))

        // keepInWindow() prefers a windowed host, then a foreground UIWindow, and only then a windowless host.
        XCTAssertEqual(
            AppKernels.iosKeepInWindowChoice(hasWindowedHost: true, hasForegroundWindow: true, hasWindowlessHost: true),
            .windowedHost
        )
        XCTAssertEqual(
            AppKernels.iosKeepInWindowChoice(hasWindowedHost: false, hasForegroundWindow: true, hasWindowlessHost: true),
            .foregroundWindow
        )
        XCTAssertEqual(
            AppKernels.iosKeepInWindowChoice(hasWindowedHost: false, hasForegroundWindow: false, hasWindowlessHost: true),
            .windowlessHost
        )
        XCTAssertEqual(
            AppKernels.iosKeepInWindowChoice(hasWindowedHost: false, hasForegroundWindow: false, hasWindowlessHost: false),
            .none
        )

        #if os(iOS)
        let kernels = AppKernels()
        let fallbackWindow = UIWindow()
        fallbackWindow.frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        let mountedWindow = UIWindow()
        mountedWindow.frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        let windowlessUI = WKWebView(frame: .zero)
        let mountedUI = WKWebView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        mountedWindow.addSubview(mountedUI)
        kernels.foregroundWindowProvider = { fallbackWindow }

        // Initially detached: lending a windowless host attaches to it, then keepInWindow() upgrades to the live UIWindow.
        kernels.lend(windowlessUI)
        XCTAssertTrue(kernels.webView.superview === windowlessUI)
        kernels.keepInWindow()
        XCTAssertTrue(kernels.webView.superview === fallbackWindow, "keepInWindow() must prefer a live foreground UIWindow over a windowless host")

        // Lending a windowless WKWebView while hosted in a live UIWindow must NOT detach webView from the window.
        kernels.lend(windowlessUI)
        XCTAssertTrue(kernels.webView.superview === fallbackWindow, "lend(_:) must not move webView out of a live UIWindow into a windowless WKWebView")

        // Lending a windowed WKWebView migrates webView out of the fallback UIWindow into the page view.
        kernels.lend(mountedUI)
        XCTAssertTrue(kernels.webView.superview === mountedUI)

        // Unlending mountedUI falls back to the foreground UIWindow; once windowlessUI mounts into a window, showing(_:in:) migrates into it.
        kernels.unlend(mountedUI)
        XCTAssertTrue(kernels.webView.superview === fallbackWindow)
        // Direct showing(_:in:) calls on an unlent WKWebView (never lent or already unlent) must NOT attach webView (#1033).
        let unlentUI = WKWebView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        mountedWindow.addSubview(unlentUI)
        kernels.showing("unlent.ipynb", in: unlentUI)
        XCTAssertTrue(kernels.webView.superview === fallbackWindow, "showing(_:in:) must not attach webView to a never-lent WKWebView")
        kernels.showing("unlent.ipynb", in: mountedUI)
        XCTAssertTrue(kernels.webView.superview === fallbackWindow, "showing(_:in:) must not reattach webView to an unlent WKWebView")

        mountedWindow.addSubview(windowlessUI)
        kernels.showing("a.ipynb", in: windowlessUI)
        XCTAssertTrue(kernels.webView.superview === windowlessUI)
        #else
        // On macOS too, showing(_:in:) on an unlent windowed WKWebView (never lent or already unlent)
        // must not trigger keepInWindow() even when another lent host is in a visible window (#1033).
        let kernels = AppKernels()
        let makeWindow = { () -> NSWindow in
            let w = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 100, height: 100),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            w.isReleasedWhenClosed = false
            return w
        }
        let firstWindow = makeWindow()
        let lentWindow = makeWindow()
        let unlentWindow = makeWindow()
        defer {
            firstWindow.close()
            lentWindow.close()
            unlentWindow.close()
        }

        let firstUI = WKWebView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let lentUI = WKWebView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let unlentUI = WKWebView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        firstWindow.contentView?.addSubview(firstUI)
        firstWindow.orderFront(nil)
        unlentWindow.contentView?.addSubview(unlentUI)
        unlentWindow.orderFront(nil)

        // Lend windowed firstUI, lend windowless lentUI, then unlend firstUI so webView is detached
        // while lentUI remains in `hosts`, then mount lentUI into a visible window.
        kernels.lend(firstUI)
        XCTAssertTrue(kernels.webView.superview === firstUI)
        kernels.lend(lentUI)
        kernels.unlend(firstUI)
        XCTAssertNil(kernels.webView.superview)
        lentWindow.contentView?.addSubview(lentUI)
        lentWindow.orderFront(nil)
        XCTAssertTrue(lentWindow.isVisible)

        // Neither a never-lent windowed view nor an already-unlent windowed view may trigger attachment.
        kernels.showing("unlent.ipynb", in: unlentUI)
        XCTAssertNil(kernels.webView.superview, "showing(_:in:) on a never-lent WKWebView must not trigger keepInWindow()")
        kernels.showing("unlent.ipynb", in: firstUI)
        XCTAssertNil(kernels.webView.superview, "showing(_:in:) on an already-unlent WKWebView must not trigger keepInWindow()")

        // Calling showing(_:in:) on the lent host attaches webView to it.
        kernels.showing("a.ipynb", in: lentUI)
        XCTAssertTrue(kernels.webView.superview === lentUI, "showing(_:in:) on a lent windowed host must attach webView")
        #endif
    }

    #if os(iOS)
    /// The kernel web view is out of the accessibility tree (#1230): reading
    /// the app's tree would otherwise wait on its web process, busy starting
    /// or running kernels. `accessibilityElementsHidden` reads back false on
    /// a `WKWebView` (#1227), so it has no children instead, and lending it
    /// to a notebook page leaves that page's own children alone.
    /// `IOSWorkspaceUITests.testSpinningCellInterruptKeepsAppResponsive`
    /// checks the tree itself.
    func testKernelWebViewIsHiddenFromAccessibility() throws {
        let kernels = AppKernels()
        kernels.foregroundWindowProvider = { nil }
        let elements = try XCTUnwrap(kernels.webView.accessibilityElements, "the kernel web view sets its children")
        XCTAssertTrue(elements.isEmpty)
        XCTAssertEqual(kernels.webView.accessibilityElementCount(), 0)

        let window = UIWindow()
        window.frame = CGRect(x: 0, y: 0, width: 100, height: 100)
        let page = WKWebView(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        window.addSubview(page)
        kernels.lend(page)
        XCTAssertTrue(kernels.webView.superview === page)
        XCTAssertNil(page.accessibilityElements, "the page it is lent to keeps WebKit's own children")
        XCTAssertEqual(kernels.webView.accessibilityElements?.isEmpty, true)
        XCTAssertEqual(kernels.webView.accessibilityElementCount(), 0)
        kernels.unlend(page)
    }
    #endif

    func testURLRunPermissionsPruneStaleAccessesGrantedLinkFolders() throws {
        let vault = root.appendingPathComponent("Vault", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        let unchanged = try writeNotebookFile("unchanged.ipynb", under: vault)
        let modified = try writeNotebookFile("modified.ipynb", under: vault)

        let store = LinkFolderStore(defaults: defaults)
        try store.add(vault)
        let (granted, scope) = store.acquireAccess()
        XCTAssertEqual(granted.count, 1)
        scope.end()

        permissions.allow(unchanged, sendingTo: AppURL.shortcutsDestination)
        permissions.allow(modified, sendingTo: AppURL.shortcutsDestination)
        XCTAssertTrue(permissions.allows(unchanged, sendingTo: AppURL.shortcutsDestination))
        XCTAssertTrue(permissions.allows(modified, sendingTo: AppURL.shortcutsDestination))

        // Externally modify one notebook on disk so its FileStamp no longer matches.
        try #"{"cells":[{"cell_type":"code","id":"x","source":"changed()","metadata":{},"outputs":[]}],"metadata":{},"nbformat":4,"nbformat_minor":5}"#
            .write(to: modified, atomically: true, encoding: .utf8)

        permissions.pruneStale(accessing: store)
        XCTAssertTrue(permissions.allows(unchanged, sendingTo: AppURL.shortcutsDestination))
        XCTAssertFalse(permissions.allows(modified, sendingTo: AppURL.shortcutsDestination))
        XCTAssertFalse(permissions.paths.contains { $0.contains("modified.ipynb") })

        // Verify pruneStale(withScope:) keeps the scope open while stat'ing and releases it afterward:
        // simulate an iOS sandbox where FileStamp returns nil whenever security-scoped access is inactive.
        final class ScopeFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var active = true
            private var releases = 0

            var isActive: Bool {
                get { lock.withLock { active } }
                set { lock.withLock { active = newValue } }
            }
            var releaseCount: Int { lock.withLock { releases } }
            func release() {
                lock.withLock {
                    active = false
                    releases += 1
                }
            }
        }
        let flag = ScopeFlag()
        let sandboxedSuite = "NotebookIntentsTests-sandbox-\(UUID().uuidString)"
        let sandboxedDefaults = try XCTUnwrap(UserDefaults(suiteName: sandboxedSuite))
        defer { sandboxedDefaults.removePersistentDomain(forName: sandboxedSuite) }
        let sandboxed = URLRunPermissions(
            defaults: sandboxedDefaults,
            stamp: { path in flag.isActive ? FileStamp.of(path) : nil },
            log: nil
        )
        let scopedNB = try writeNotebookFile("scoped.ipynb", under: vault)
        sandboxed.allow(scopedNB, sendingTo: AppURL.shortcutsDestination)
        try #"{"cells":[{"cell_type":"code","id":"x","source":"mutated()","metadata":{},"outputs":[]}],"metadata":{},"nbformat":4,"nbformat_minor":5}"#
            .write(to: scopedNB, atomically: true, encoding: .utf8)
        flag.isActive = false

        // Without scope active, stat returns nil so the stale entry cannot be pruned.
        sandboxed.pruneStale()
        XCTAssertEqual(sandboxed.paths.count, 1)

        // With scope acquired around pruning, stat succeeds, the stale entry is pruned, and scope is released.
        sandboxed.pruneStale {
            flag.isActive = true
            return ScopedAccess([]) { flag.release() }
        }
        XCTAssertTrue(sandboxed.paths.isEmpty)
        XCTAssertFalse(flag.isActive)
        XCTAssertEqual(flag.releaseCount, 1)
    }

    func testLocalizedErrorResourcesArePopulated() {
        XCTAssertFalse(String(localized: NotebookActionError.foregroundRequired.localizedStringResource).isEmpty)
        XCTAssertFalse(String(localized: AppURLError.cancelled.localizedStringResource).isEmpty)
    }

    // MARK: Multi-root iOS App Intents (#465, #1002)

    func testMultiRootIntentServerPathURLAndOpenIntentAcrossMountedFolders() throws {
        let appDocs = root.appendingPathComponent("Ganymede", isDirectory: true)
        let notes = root.appendingPathComponent("Notes", isDirectory: true)
        let vault = root.appendingPathComponent("Vault", isDirectory: true)
        let outside = root.appendingPathComponent("Outside", isDirectory: true)
        for dir in [appDocs, notes, vault, outside] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        let inDocs = try writeNotebookFile("Welcome.ipynb", under: appDocs)
        let inNotes = try writeNotebookFile("trips/Plan.ipynb", under: notes)
        let inVault = try writeNotebookFile("Granted.ipynb", under: vault)
        let inOutside = try writeNotebookFile("Hidden.ipynb", under: outside)

        let table = MountTable([
            .init(name: MountedFolders.appFolderName, url: appDocs),
            .init(name: "Notes", url: notes),
        ])
        IntentServer.environment.serverRootFolder = { appDocs }
        IntentServer.environment.mountTable = { table }

        // 1) `IntentServer.path(_:)` translates mount roots and nested files across all mounts,
        //    and rejects out-of-mount files with `outsideServer`.
        XCTAssertEqual(try IntentServer.path(appDocs), "Ganymede")
        XCTAssertEqual(try IntentServer.path(inDocs), "Ganymede/Welcome.ipynb")
        XCTAssertEqual(try IntentServer.path(notes), "Notes")
        XCTAssertEqual(try IntentServer.path(inNotes), "Notes/trips/Plan.ipynb")
        XCTAssertThrowsError(try IntentServer.path(inOutside)) { error in
            XCTAssertEqual(error as? NotebookActionError, .outsideServer(inOutside.path))
        }

        // 2) `IntentServer.url(_:)` maps virtual `<mount>/<rel>` API paths back onto each mount's URL.
        XCTAssertTrue(AppURL.isSame(IntentServer.url("Ganymede/Welcome.ipynb"), inDocs))
        XCTAssertTrue(AppURL.isSame(IntentServer.url("Notes/trips/Plan.ipynb"), inNotes))

        // 3) `LinkOpener.openIntent(..., mounts: table, ...)` opens directly across all mounted
        //    folders, asks to add a granted folder as a mount, and uses `notebookFailureTitle` on errors.
        let storeSuite = "NotebookIntentsTests-multiroot-\(UUID().uuidString)"
        let storeDefaults = try XCTUnwrap(UserDefaults(suiteName: storeSuite))
        defer { storeDefaults.removePersistentDomain(forName: storeSuite) }
        let store = LinkFolderStore(defaults: storeDefaults)
        try store.add(vault)
        let opener = LinkOpener(store: store)

        var shown: [String] = []
        opener.openIntent(inDocs, root: appDocs, served: appDocs, mounts: table, documents: appDocs, openFiles: { [] }) {
            shown.append($0)
        }
        opener.openIntent(inNotes, root: appDocs, served: appDocs, mounts: table, documents: appDocs, openFiles: { [] }) {
            shown.append($0)
        }
        XCTAssertEqual(shown, ["Ganymede/Welcome.ipynb", "Notes/trips/Plan.ipynb"])
        XCTAssertNil(opener.notice)

        // Granted unmounted folder asks to add the mount (`addsMount == true`), even if a text file is open.
        opener.openIntent(inVault, root: appDocs, served: appDocs, mounts: table, documents: appDocs, openFiles: { ["edit.md"] }) { _ in }
        guard case .switchFolder(let addMount)? = opener.notice?.action else {
            return XCTFail("Expected switchFolder(addsMount: true) notice for granted unmounted folder")
        }
        XCTAssertTrue(addMount.addsMount)
        XCTAssertEqual(addMount.apiPath, "Granted.ipynb")

        // Missing file inside a mount fails with the notebook-specific error title.
        let missing = notes.appendingPathComponent("Missing.ipynb")
        opener.openIntent(missing, root: appDocs, served: appDocs, mounts: table, documents: appDocs, openFiles: { [] }) { _ in }
        guard case .dismiss? = opener.notice?.action else {
            return XCTFail("Expected dismiss error for missing notebook")
        }
        XCTAssertEqual(opener.notice?.title, LinkOpener.notebookFailureTitle)
    }
}
