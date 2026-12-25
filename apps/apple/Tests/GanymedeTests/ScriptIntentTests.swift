import AppIntents
import CryptoKit
import DeviceBridge
import UniformTypeIdentifiers
import XCTest

// Shortcuts' "Run Script on Device" (#434, #446): structured outputs,
// recent notebook entity queries, content-hash keying for locationless copies,
// security-scoped access lifetime, and end-to-end `perform()`.
@MainActor
final class ScriptIntentTests: XCTestCase {
    private var root: URL!
    private var suiteName: String!
    private var defaults: UserDefaults!
    private var savedEnvironment: RunScriptIntent.Environment!

    override func setUpWithError() throws {
        savedEnvironment = RunScriptIntent.environment
        let fm = FileManager.default
        root = fm.temporaryDirectory.appendingPathComponent("ScriptIntentTests-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)

        suiteName = "ScriptIntentTests-\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    }

    override func tearDownWithError() throws {
        RunScriptIntent.environment = savedEnvironment
        if let suiteName {
            defaults?.removePersistentDomain(forName: suiteName)
        }
        if let root {
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func engine() throws -> String {
        try XCTUnwrap(
            ScriptRunner.bundledEngine(in: Bundle(for: Self.self)),
            "build/runner/engine.js is missing: run apps/apple/scripts/bootstrap.sh"
        )
    }

    private func writeFile(_ name: String, content: String) throws -> URL {
        let url = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func makeEnvironment(
        engineText: String?,
        bridge: @escaping @MainActor () -> DeviceBridge = { DeviceBridge() },
        recentNotebooks: @escaping @MainActor () -> [URL] = { [] },
        withFileAccess: (@MainActor (URL?, UserDefaults, () async throws -> RunScriptOutput) async throws -> RunScriptOutput)? = nil
    ) -> RunScriptIntent.Environment {
        let defaults = self.defaults!
        return RunScriptIntent.Environment(
            defaults: { defaults },
            engine: { engineText },
            bridge: bridge,
            recentNotebooks: recentNotebooks,
            withFileAccess: withFileAccess ?? { url, defaults, body in
                try await ScriptNotebooks.withFolderAccess(url: url, defaults: defaults, body)
            }
        )
    }

    // MARK: Source & Input

    func testPicksTheLanguageByExtension() throws {
        let code = Data("return 1".utf8)
        XCTAssertEqual(try RunScriptIntent.source(data: code, filename: "a.ts").language, "typescript")
        XCTAssertEqual(try RunScriptIntent.source(data: code, filename: "a.JS").language, "javascript")
        XCTAssertEqual(try RunScriptIntent.source(data: code, filename: "a.txt").language, "typescript")
        let notebook = #"{"cells": [{"cell_type": "code", "source": "return 2"}], "metadata": {}}"#
        XCTAssertEqual(try RunScriptIntent.source(data: Data(notebook.utf8), filename: "n.ipynb").sources, ["return 2"])
        XCTAssertThrowsError(try RunScriptIntent.source(data: Data([0xFF, 0xFE, 0xFF]), filename: "bad.ts"))
    }

    func testTurnsParametersIntoInput() {
        let input = RunScriptIntent.input(
            text: "hi",
            link: URL(string: "https://example.com"),
            files: [("a.png", .png, Data([1, 2])), ("b", nil, Data())]
        )
        XCTAssertEqual(input.text, "hi")
        XCTAssertEqual(input.url, URL(string: "https://example.com"))
        XCTAssertEqual(input.files, [RunFile(name: "a.png", type: "image/png", data: Data([1, 2])), RunFile(name: "b", data: Data())])
    }

    // MARK: Content-hash keying for locationless copies

    func testKeysURLBackedFilesByPathAndLocationlessCopiesByContentHash() {
        let bodyA = Data("return 1".utf8)
        let bodyB = Data("return 2".utf8)

        // URL-backed files keep their standardized path regardless of content.
        let pathBackedA = RunScriptIntent.notebookPath(url: URL(fileURLWithPath: "/tmp/x/../a.ts"), data: bodyA)
        let pathBackedB = RunScriptIntent.notebookPath(url: URL(fileURLWithPath: "/tmp/x/../a.ts"), data: bodyB)
        XCTAssertEqual(pathBackedA, "/tmp/a.ts")
        XCTAssertEqual(pathBackedB, "/tmp/a.ts")

        // Locationless copies get deterministic SHA-256 keys under `shortcuts/`.
        let keyA1 = RunScriptIntent.notebookPath(url: nil, data: bodyA)
        let keyA2 = RunScriptIntent.notebookPath(url: nil, data: bodyA)
        let keyB = RunScriptIntent.notebookPath(url: nil, data: bodyB)

        let expectedHexA = SHA256.hash(data: bodyA).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual(keyA1, "shortcuts/\(expectedHexA)")
        XCTAssertEqual(keyA1, keyA2, "identical bytes must produce the same key")
        XCTAssertNotEqual(keyA1, keyB, "two locationless copies with different bytes must not share a key")
        XCTAssertFalse(keyA1.hasPrefix("/"), "locationless copy keys must stay non-absolute")
    }

    // MARK: Structured RunScriptOutput (text, typed URL, [IntentFile])

    func testRunScriptOutputPreservesTextTypedURLAndFilesWithUTTypes() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47])
        let csv = Data("a,b\n1,2\n".utf8)
        let raw = Data([0x00, 0x01, 0x02])
        let unknownMIME = "application/x-ganymede-unknown-999"
        XCTAssertEqual(UTType(mimeType: unknownMIME)?.isDynamic, true, "test precondition: unknown MIME must produce a dynamic UTType")

        let output = try RunScriptOutput.from(ScriptResult(
            value: "ignored when device.output is set",
            output: RunOutput(
                text: "summary",
                url: URL(string: "https://example.com/report"),
                files: [
                    RunFile(name: "chart.bin", type: "image/png", data: png),
                    RunFile(name: "table.csv", type: "", data: csv),
                    RunFile(name: "mystery.definitelyunknownext999", type: "", data: raw),
                    RunFile(name: "noext", type: "", data: raw),
                    RunFile(name: "fallback.png", type: unknownMIME, data: png),
                    RunFile(name: "dynamic-noext", type: unknownMIME, data: raw),
                ]
            )
        ))

        XCTAssertEqual(output.text, "summary")
        XCTAssertEqual(output.url, URL(string: "https://example.com/report"))
        XCTAssertEqual(output.summaryText, "summary")
        XCTAssertEqual(output.files.count, 6)

        // Known MIME type wins over misleading extension.
        XCTAssertEqual(output.files[0].filename, "chart.bin")
        XCTAssertEqual(output.files[0].type, .png)
        XCTAssertEqual(output.files[0].data, png)

        // File extension resolves when MIME type is empty.
        XCTAssertEqual(output.files[1].filename, "table.csv")
        XCTAssertEqual(output.files[1].type, .commaSeparatedText)
        XCTAssertEqual(output.files[1].data, csv)

        // Unknown / missing extensions fall back to `.data` (never a dynamic UTType).
        XCTAssertEqual(output.files[2].filename, "mystery.definitelyunknownext999")
        XCTAssertEqual(output.files[2].type, .data)
        XCTAssertEqual(output.files[2].data, raw)

        XCTAssertEqual(output.files[3].filename, "noext")
        XCTAssertEqual(output.files[3].type, .data)
        XCTAssertEqual(output.files[3].data, raw)

        // Dynamic MIME types are skipped so known extension or `.data` wins.
        XCTAssertEqual(output.files[4].filename, "fallback.png")
        XCTAssertEqual(output.files[4].type, .png)
        XCTAssertEqual(output.files[4].data, png)

        XCTAssertEqual(output.files[5].filename, "dynamic-noext")
        XCTAssertEqual(output.files[5].type, .data)
        XCTAssertEqual(output.files[5].data, raw)
    }

    func testRunScriptOutputFallbacksAndErrors() throws {
        let urlOnly = try RunScriptOutput.from(ScriptResult(
            value: "v",
            output: RunOutput(url: URL(string: "https://x.test"))
        ))
        XCTAssertNil(urlOnly.text)
        XCTAssertEqual(urlOnly.url, URL(string: "https://x.test"))
        XCTAssertTrue(urlOnly.files.isEmpty)
        XCTAssertEqual(urlOnly.summaryText, "https://x.test")

        let filesOnly = try RunScriptOutput.from(ScriptResult(
            output: RunOutput(files: [RunFile(name: "a.txt", data: Data("hi".utf8)), RunFile(name: "b.png", data: Data([1]))])
        ))
        XCTAssertNil(filesOnly.text)
        XCTAssertNil(filesOnly.url)
        XCTAssertEqual(filesOnly.files.map(\.filename), ["a.txt", "b.png"])
        XCTAssertEqual(filesOnly.files.map(\.type), [.plainText, .png])
        XCTAssertEqual(filesOnly.summaryText, "a.txt, b.png")

        let valueOnly = try RunScriptOutput.from(ScriptResult(value: "42"))
        XCTAssertEqual(valueOnly.text, "42")
        XCTAssertNil(valueOnly.url)
        XCTAssertTrue(valueOnly.files.isEmpty)
        XCTAssertEqual(valueOnly.summaryText, "42")

        let empty = try RunScriptOutput.from(ScriptResult())
        XCTAssertNil(empty.text)
        XCTAssertNil(empty.url)
        XCTAssertTrue(empty.files.isEmpty)
        XCTAssertEqual(empty.summaryText, "")

        XCTAssertThrowsError(try RunScriptOutput.from(ScriptResult(error: "boom"))) { error in
            XCTAssertEqual(error as? RunScriptError, .failed("boom"))
        }
    }

    // MARK: Recent notebook entity query & LinkFolderStore isolation

    func testScriptNotebookStorePersistsDeduplicatedIPynbRecents() throws {
        let first = try writeFile("first.ipynb", content: "{}")
        let second = try writeFile("sub/second.ipynb", content: "{}")
        let textFile = try writeFile("readme.txt", content: "hi")

        ScriptNotebooks.save([first, textFile, second, first], defaults: defaults)
        let loaded = ScriptNotebooks.load(defaults: defaults)
        XCTAssertEqual(loaded.map(\.standardizedFileURL.path), [
            first.standardizedFileURL.path,
            second.standardizedFileURL.path,
        ])
        XCTAssertEqual(
            defaults.stringArray(forKey: RecentNotebookStore.defaultsKey),
            [first.standardizedFileURL.path, second.standardizedFileURL.path],
            "ScriptNotebooks must persist under RecentNotebookStore's unified key"
        )
        XCTAssertNil(
            defaults.object(forKey: RecentNotebookStore.legacyDefaultsKey),
            "ScriptNotebooks must not write the removed legacy duplicate key"
        )
    }

    func testUnifiedRecentNotebookPersistenceAcrossNotebookIntentsAndScriptRunner() async throws {
        // Isolation helper matches LinkFolderStore's pattern.
        let isolated = ScriptNotebooks.recentStore(defaults: defaults)
        let shared = ScriptNotebooks.recentStore(defaults: UITestHarness.defaults)
        XCTAssertFalse(isolated === RecentNotebookStore.shared, "custom defaults must not reuse RecentNotebookStore.shared")
        XCTAssertTrue(shared === RecentNotebookStore.shared)
        XCTAssertEqual(ScriptNotebooks.defaultsKey, RecentNotebookStore.defaultsKey)

        let first = try writeFile("First.ipynb", content: "{}")
        let second = try writeFile("Second.ipynb", content: "{}")
        let alias = root.appendingPathComponent("FirstAlias.ipynb")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)

        // 1) Legacy `ganymede.runner.recentNotebooks` entries migrate transparently when read via ScriptNotebooks.load.
        defaults.set([first.path, alias.path], forKey: RecentNotebookStore.legacyDefaultsKey)
        XCTAssertEqual(ScriptNotebooks.load(defaults: defaults).map(\.standardizedFileURL.path), [
            first.standardizedFileURL.path,
        ])
        XCTAssertNil(defaults.object(forKey: RecentNotebookStore.legacyDefaultsKey))
        XCTAssertEqual(
            defaults.stringArray(forKey: RecentNotebookStore.defaultsKey),
            [first.standardizedFileURL.path]
        )

        // 2) Immediate `RecentNotebookStore.note(_:)` (as called by `ContentView.showNotebook(apiPath:)`
        //    before the web page next reports recents) is immediately visible to BOTH NotebookQuery
        //    and ScriptNotebookQuery without writing a second UserDefaults key.
        let store = RecentNotebookStore(defaults: defaults)
        store.note(second)
        XCTAssertNil(defaults.object(forKey: RecentNotebookStore.legacyDefaultsKey))

        let savedIntentEnv = IntentServer.environment
        defer {
            IntentServer.environment = savedIntentEnv
            NotebookFinder.clearCache()
        }
        let defaults = self.defaults!
        let root = self.root!
        NotebookFinder.clearCache()
        IntentServer.environment = IntentServer.Environment(
            actions: { throw NotebookActionError.badResponse("unused") },
            serverRootFolder: { root },
            acquireSearchRoots: { ([], .empty) },
            recentNotebooks: { RecentNotebookStore(defaults: defaults).urls },
            open: { _ in },
            confirmRun: { _, _, _, _ in },
            isIOS: true,
            hasRemoteKernelServer: { false },
            continueInForeground: { _, _, _ in }
        )
        RunScriptIntent.environment = makeEnvironment(
            engineText: nil,
            recentNotebooks: { ScriptNotebooks.load(defaults: defaults) }
        )

        let notebookSuggested = try await NotebookQuery().suggestedEntities()
        let scriptSuggested = try await ScriptNotebookQuery().suggestedEntities()
        let expected = [second.standardizedFileURL.path, first.standardizedFileURL.path]
        XCTAssertEqual(notebookSuggested.map(\.id), expected)
        XCTAssertEqual(scriptSuggested.map(\.id), expected)

        // 3) Saving via ScriptNotebooks enforces symlink deduplication and RecentNotebookStore.maxEntries cap,
        //    and is immediately readable from RecentNotebookStore.
        let many = [first, alias] + (0..<(RecentNotebookStore.maxEntries + 10)).map {
            root.appendingPathComponent("nb-\($0).ipynb")
        }
        ScriptNotebooks.save(many, defaults: defaults)
        let reloaded = RecentNotebookStore(defaults: defaults)
        XCTAssertEqual(reloaded.urls.count, RecentNotebookStore.maxEntries)
        XCTAssertEqual(reloaded.urls.first?.standardizedFileURL.path, first.standardizedFileURL.path)
        XCTAssertFalse(
            reloaded.urls.contains { $0.lastPathComponent == "FirstAlias.ipynb" },
            "Symlink alias must be deduplicated against its target"
        )
    }

    func testLinkFolderStoreUsesIsolatedDefaultsWhenProvided() async throws {
        let isolated = ScriptNotebooks.linkFolderStore(defaults: defaults)
        let shared = ScriptNotebooks.linkFolderStore(defaults: UITestHarness.defaults)
        XCTAssertFalse(isolated === LinkFolderStore.shared, "custom defaults must not reuse LinkFolderStore.shared")
        XCTAssertTrue(shared === LinkFolderStore.shared)

        // Add a real folder so async `withAccess` must resolve its bookmark and
        // deliver the folder URL across a suspension point.
        let vault = root.appendingPathComponent("Vault", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        try isolated.add(vault)

        let resolvedPaths = await isolated.withAccess { urls -> [String] in
            await Task.yield()
            return urls.map { $0.resolvingSymlinksInPath().standardizedFileURL.path }
        }
        XCTAssertEqual(resolvedPaths, [vault.resolvingSymlinksInPath().standardizedFileURL.path])

        // Async `withAccess` must propagate thrown errors cleanly.
        struct AsyncAccessProbeError: Error, Equatable {}
        do {
            _ = try await isolated.withAccess { _ -> String in
                await Task.yield()
                throw AsyncAccessProbeError()
            }
            XCTFail("Expected AsyncAccessProbeError")
        } catch {
            XCTAssertEqual(error as? AsyncAccessProbeError, AsyncAccessProbeError())
        }
    }

    func testScriptNotebookQueryListsFiltersAndResolvesRecentNotebooks() async throws {
        let alpha = try writeFile("AlphaReport.ipynb", content: "{}")
        let beta = try writeFile("BetaSummary.ipynb", content: "{}")
        let note = try writeFile("notes.txt", content: "ignored")
        let missing = root.appendingPathComponent("Gone.ipynb")

        RunScriptIntent.environment = makeEnvironment(
            engineText: nil,
            recentNotebooks: { [beta, alpha, beta, note, missing] }
        )

        let query = ScriptNotebookQuery()
        let suggested = try await query.suggestedEntities()
        XCTAssertEqual(suggested.map(\.id), [
            beta.standardizedFileURL.path,
            alpha.standardizedFileURL.path,
        ])

        let matched = try await query.entities(matching: "alpha")
        XCTAssertEqual(matched.map(\.id), [alpha.standardizedFileURL.path])

        let blankMatch = try await query.entities(matching: "   ")
        XCTAssertEqual(blankMatch.map(\.id), suggested.map(\.id))

        let resolved = try await query.entities(for: [alpha.path, missing.path, note.path, alpha.path])
        XCTAssertEqual(resolved.map(\.id), [alpha.standardizedFileURL.path])
    }

    func testScriptNotebookQueryDeduplicatesSymlinkAliasesInRecentAndEntitiesFor() async throws {
        let first = try writeFile("Target.ipynb", content: "{}")
        let second = try writeFile("Other.ipynb", content: "{}")
        let alias = root.appendingPathComponent("TargetAlias.ipynb")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: first)

        // Feed raw `[first, alias, second]` directly (bypassing `RecentNotebookStore`, as macOS
        // `NSDocumentController.shared.recentDocumentURLs` does) so `ScriptNotebooks.recent()`
        // itself must deduplicate the symlink alias against its target (#1033).
        RunScriptIntent.environment = makeEnvironment(
            engineText: nil,
            recentNotebooks: { [first, alias, second] }
        )

        let query = ScriptNotebookQuery()
        let suggested = try await query.suggestedEntities()
        XCTAssertEqual(
            suggested.map(\.id),
            [first.standardizedFileURL.path, second.standardizedFileURL.path],
            "ScriptNotebooks.recent() must deduplicate symlink aliases against their target"
        )

        // Pass `[first.path, alias.path, second.path]` directly to `entities(for:)` so
        // `ScriptNotebooks.entities(for:)` itself must deduplicate symlink aliases (#1033).
        let resolved = try await query.entities(for: [first.path, alias.path, second.path])
        XCTAssertEqual(
            resolved.map(\.id),
            [first.standardizedFileURL.path, second.standardizedFileURL.path],
            "ScriptNotebooks.entities(for:) must deduplicate symlink aliases against their target"
        )
    }

    // MARK: RunScriptIntent.perform() end-to-end

    func testPerformThrowsWhenDisabledOrMissingBothInputs() async throws {
        let engineText = try engine()
        RunScriptIntent.environment = makeEnvironment(engineText: engineText)

        // Disabled by default.
        let disabledIntent = RunScriptIntent()
        disabledIntent.timeLimit = 10
        do {
            _ = try await disabledIntent.perform()
            XCTFail("Expected RunScriptError.off")
        } catch {
            XCTAssertEqual(error as? RunScriptError, .off)
        }

        // Enabled, but neither notebook nor script provided.
        defaults.set(true, forKey: RunScriptIntent.enabledKey)
        let missingIntent = RunScriptIntent()
        missingIntent.timeLimit = 10
        do {
            _ = try await missingIntent.perform()
            XCTFail("Expected RunScriptError.missingScript")
        } catch {
            XCTAssertEqual(error as? RunScriptError, .missingScript)
        }
    }

    func testPerformRunsPickedRecentNotebookAndReturnsTextURLAndFiles() async throws {
        let engineText = try engine()
        defaults.set(true, forKey: RunScriptIntent.enabledKey)

        let notebookJSON = """
        {
          "cells": [
            {
              "cell_type": "code",
              "source": [
                "const prefix = device.input?.text ?? ''\\n",
                "const payload = new TextEncoder().encode(JSON.stringify({ ok: true, prefix }))\\n",
                "await device.output({\\n",
                "  text: 'ran ' + prefix,\\n",
                "  url: 'https://ganymede.test/out',\\n",
                "  files: [{ name: 'result.json', data: payload }],\\n",
                "})"
              ]
            }
          ],
          "metadata": { "language_info": { "name": "typescript" } },
          "nbformat": 4,
          "nbformat_minor": 5
        }
        """
        let notebookURL = try writeFile("daily.ipynb", content: notebookJSON)

        RunScriptIntent.environment = makeEnvironment(
            engineText: engineText,
            recentNotebooks: { [notebookURL] }
        )

        let intent = RunScriptIntent()
        intent.notebook = ScriptNotebookEntity(url: notebookURL)
        intent.text = "morning"
        intent.timeLimit = 10

        let result = try await intent.perform()
        let output = try XCTUnwrap(result.value)

        XCTAssertEqual(output.text, "ran morning")
        XCTAssertEqual(output.url, URL(string: "https://ganymede.test/out"))
        XCTAssertEqual(output.files.count, 1)
        XCTAssertEqual(output.files.first?.filename, "result.json")
        XCTAssertEqual(output.files.first?.type, .json)
        let expectedJSON = Data(#"{"ok":true,"prefix":"morning"}"#.utf8)
        XCTAssertEqual(output.files.first?.data, expectedJSON)
    }

    func testPerformPassesResolvedNotebookPathToBridgeForNotebookAndLocationlessCopy() async throws {
        let engineText = try engine()
        defaults.set(true, forKey: RunScriptIntent.enabledKey)

        let widgetStore = IntentMemoryWidgetStore()
        let bridge = DeviceBridge()
        bridge.addWidgets(PublishedWidgets(store: widgetStore), enabled: { true })

        let notebookURL = try writeFile(
            "keyed.ipynb",
            content: #"{"cells":[{"cell_type":"code","source":"await device.widget.update('key-check', { title: 'from-nb' })\nreturn 'ok'"}],"metadata":{}}"#
        )
        let copySource = Data("await device.widget.update('key-check', { title: 'from-copy' })\nreturn 'ok'".utf8)

        RunScriptIntent.environment = makeEnvironment(
            engineText: engineText,
            bridge: { bridge },
            recentNotebooks: { [notebookURL] }
        )

        // 1. Picked recent notebook keys the bridge by its standardized file path.
        let nbIntent = RunScriptIntent()
        nbIntent.notebook = ScriptNotebookEntity(url: notebookURL)
        nbIntent.timeLimit = 10
        _ = try await nbIntent.perform()
        let nbWidget = try XCTUnwrap(widgetStore.widgets.first { $0.content.title == "from-nb" })
        XCTAssertEqual(nbWidget.notebook, notebookURL.standardizedFileURL.path)

        // 2. Locationless `IntentFile` copy keys the bridge by its SHA-256 content hash.
        let copyIntent = RunScriptIntent()
        copyIntent.script = IntentFile(data: copySource, filename: "copy.ts", type: .data)
        copyIntent.timeLimit = 10
        _ = try await copyIntent.perform()
        let copyWidget = try XCTUnwrap(widgetStore.widgets.first { $0.content.title == "from-copy" })
        XCTAssertEqual(copyWidget.notebook, RunScriptIntent.notebookPath(url: nil, data: copySource))
    }

    func testPerformKeepsFileAccessActiveAcrossRunnerRunAndReleasesAfter() async throws {
        let engineText = try engine()
        defaults.set(true, forKey: RunScriptIntent.enabledKey)

        let widgetStore = IntentMemoryWidgetStore()
        let bridge = DeviceBridge()
        bridge.addWidgets(PublishedWidgets(store: widgetStore), enabled: { true })

        var events: [String] = []
        var accessActive = false
        var accessedURLs: [URL?] = []
        widgetStore.onSave = { _ in
            events.append("during-run:\(accessActive)")
        }

        let notebookURL = try writeFile(
            "scoped.ipynb",
            content: #"{"cells":[{"cell_type":"code","source":"await device.widget.update('scope-check', { title: 'ok' })\nreturn 'done'"}],"metadata":{}}"#
        )
        let failingNotebookURL = try writeFile(
            "failing.ipynb",
            content: #"{"cells":[{"cell_type":"code","source":"throw new Error('boom')"}],"metadata":{}}"#
        )
        let scriptURL = try writeFile("scoped.ts", content: "await device.widget.update('scope-check', { title: 'script' })\nreturn 'ok'")

        RunScriptIntent.environment = makeEnvironment(
            engineText: engineText,
            bridge: { bridge },
            recentNotebooks: { [notebookURL, failingNotebookURL] },
            withFileAccess: { url, _, body in
                accessedURLs.append(url)
                accessActive = true
                events.append("enter")
                defer {
                    accessActive = false
                    events.append("exit")
                }
                return try await body()
            }
        )

        // Picked notebook: access must remain active while `runner.run` executes, then release.
        let nbIntent = RunScriptIntent()
        nbIntent.notebook = ScriptNotebookEntity(url: notebookURL)
        nbIntent.timeLimit = 10
        _ = try await nbIntent.perform()
        XCTAssertFalse(accessActive)
        XCTAssertEqual(events, ["enter", "during-run:true", "exit"])
        XCTAssertEqual(accessedURLs.last ?? nil, notebookURL)

        // URL-backed script file: access must also cover `script.fileURL` across the run.
        events.removeAll()
        let scriptIntent = RunScriptIntent()
        scriptIntent.script = IntentFile(fileURL: scriptURL, filename: "scoped.ts", type: .data)
        scriptIntent.timeLimit = 10
        _ = try await scriptIntent.perform()
        XCTAssertFalse(accessActive)
        XCTAssertEqual(events, ["enter", "during-run:true", "exit"])
        XCTAssertEqual(accessedURLs.last ?? nil, scriptURL)

        // Failing run: access must still be released on thrown error.
        events.removeAll()
        let failingIntent = RunScriptIntent()
        failingIntent.notebook = ScriptNotebookEntity(url: failingNotebookURL)
        failingIntent.timeLimit = 10
        do {
            _ = try await failingIntent.perform()
            XCTFail("Expected RunScriptError.failed")
        } catch {
            XCTAssertEqual(error as? RunScriptError, .failed("Error: boom"))
        }
        XCTAssertFalse(accessActive)
        XCTAssertEqual(events, ["enter", "exit"])
    }

    func testPerformRunsScriptFileAndPrefersScriptWhenBothProvided() async throws {
        let engineText = try engine()
        defaults.set(true, forKey: RunScriptIntent.enabledKey)

        let notebookURL = try writeFile(
            "fallback.ipynb",
            content: #"{"cells":[{"cell_type":"code","source":"return 'from-notebook'"}],"metadata":{}}"#
        )

        RunScriptIntent.environment = makeEnvironment(
            engineText: engineText,
            recentNotebooks: { [notebookURL] }
        )

        let scriptOnly = RunScriptIntent()
        scriptOnly.script = IntentFile(data: Data("return (device.input?.text ?? '').toUpperCase()".utf8), filename: "upper.ts", type: .data)
        scriptOnly.text = "hello"
        scriptOnly.timeLimit = 10
        let scriptResult = try await scriptOnly.perform()
        let scriptOutput = try XCTUnwrap(scriptResult.value)
        XCTAssertEqual(scriptOutput.text, "HELLO")
        XCTAssertNil(scriptOutput.url)
        XCTAssertTrue(scriptOutput.files.isEmpty)

        // When both are set, `script` wins to match `parameterSummary`.
        let both = RunScriptIntent()
        both.notebook = ScriptNotebookEntity(url: notebookURL)
        both.script = IntentFile(data: Data("return 'from-script'".utf8), filename: "override.ts", type: .data)
        both.timeLimit = 10
        let bothResult = try await both.perform()
        let bothOutput = try XCTUnwrap(bothResult.value)
        XCTAssertEqual(bothOutput.text, "from-script")
    }

    func testPerformFailsCleanlyForMissingNotebookFile() async throws {
        let engineText = try engine()
        defaults.set(true, forKey: RunScriptIntent.enabledKey)

        RunScriptIntent.environment = makeEnvironment(engineText: engineText)

        let missing = root.appendingPathComponent("missing.ipynb")
        let intent = RunScriptIntent()
        intent.notebook = ScriptNotebookEntity(url: missing)
        intent.timeLimit = 10

        do {
            _ = try await intent.perform()
            XCTFail("Expected RunScriptError.failed for missing notebook")
        } catch let error as RunScriptError {
            if case let .failed(message) = error {
                XCTAssertTrue(message.contains("missing.ipynb"), "Unexpected error message: \(message)")
            } else {
                XCTFail("Expected .failed, got \(error)")
            }
        }
    }

    // MARK: Multi-root mounted folder bookmark access (#465)

    func testWithMountedFolderAccessResolvesMigratedAndMultiRootBookmarksAndCleansUp() async throws {
        let appFolder = root.appendingPathComponent("Ganymede", isDirectory: true)
        let notesFolder = root.appendingPathComponent("Notes", isDirectory: true)
        let workFolder = root.appendingPathComponent("Work", isDirectory: true)
        try FileManager.default.createDirectory(at: appFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: notesFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: workFolder, withIntermediateDirectories: true)

        let notesBookmark = try notesFolder.bookmarkData()
        let workBookmark = try workFolder.bookmarkData()

        // 1. Pre-migration fallback: before `mountedFolderBookmarks` exists, legacy `rootFolderBookmark` resolves.
        defaults.set(notesBookmark, forKey: MountedFolderStore.legacyBookmarkKey)
        var started: [String] = []
        var stopped: [String] = []
        let syncResult: String = ScriptNotebooks.withMountedFolderAccess(
            defaults: defaults,
            startAccess: { url in
                started.append(url.standardizedFileURL.path)
                return true
            },
            stopAccess: { url in
                stopped.append(url.standardizedFileURL.path)
            }
        ) {
            XCTAssertEqual(started, [notesFolder.standardizedFileURL.path])
            XCTAssertTrue(stopped.isEmpty)
            return "pre-migration"
        }
        XCTAssertEqual(syncResult, "pre-migration")
        XCTAssertEqual(stopped, [notesFolder.standardizedFileURL.path])

        // 2. After `MountedFolderStore.loadAndMigrate` deletes `rootFolderBookmark` and a second folder is added,
        //    both mounted folders get security-scoped access (corrupt entries skipped cleanly) across async awaits.
        let store = MountedFolderStore(defaults: defaults)
        var migrated = store.loadAndMigrate(appFolder: appFolder)
        XCTAssertNil(defaults.data(forKey: MountedFolderStore.legacyBookmarkKey))
        migrated.append(SavedFolderMount(id: UUID(), name: "Corrupt", bookmark: Data([0x00, 0x01, 0x02])))
        migrated.append(SavedFolderMount(id: UUID(), name: "Work", bookmark: workBookmark))
        store.save(migrated)

        started = []
        stopped = []
        let expectedPaths = [notesFolder.standardizedFileURL.path, workFolder.standardizedFileURL.path]
        let asyncResult = try await ScriptNotebooks.withMountedFolderAccess(
            defaults: defaults,
            startAccess: { url in
                started.append(url.standardizedFileURL.path)
                return true
            },
            stopAccess: { url in
                stopped.append(url.standardizedFileURL.path)
            }
        ) {
            await Task.yield()
            XCTAssertEqual(started, expectedPaths)
            XCTAssertTrue(stopped.isEmpty, "access must stay active across suspension points")
            return "multi-root"
        }
        XCTAssertEqual(asyncResult, "multi-root")
        XCTAssertEqual(stopped, expectedPaths.reversed())

        // 3. Throwing inside `body` still releases every acquired security scope.
        struct TestBoom: Error {}
        started = []
        stopped = []
        do {
            let _: Void = try await ScriptNotebooks.withMountedFolderAccess(
                defaults: defaults,
                startAccess: { url in
                    started.append(url.standardizedFileURL.path)
                    return true
                },
                stopAccess: { url in
                    stopped.append(url.standardizedFileURL.path)
                }
            ) {
                throw TestBoom()
            }
            XCTFail("Expected TestBoom")
        } catch is TestBoom {
            XCTAssertEqual(started, expectedPaths)
            XCTAssertEqual(stopped, expectedPaths.reversed())
        }

        // 4. End-to-end query + RunScriptIntent.perform() on a notebook inside a migrated multi-root folder.
        let engineText = try engine()
        defaults.set(true, forKey: RunScriptIntent.enabledKey)
        let notebookURL = workFolder.appendingPathComponent("Summary.ipynb")
        try #"{"cells":[{"cell_type":"code","source":"return 'multi-root-ok'"}],"metadata":{}}"#
            .write(to: notebookURL, atomically: true, encoding: .utf8)
        ScriptNotebooks.save([notebookURL], defaults: defaults)
        RunScriptIntent.environment = makeEnvironment(
            engineText: engineText,
            recentNotebooks: { ScriptNotebooks.load(defaults: self.defaults) }
        )

        let query = ScriptNotebookQuery()
        let suggested = try await query.suggestedEntities()
        XCTAssertEqual(suggested.map(\.id), [notebookURL.standardizedFileURL.path])
        let resolved = try await query.entities(for: [notebookURL.standardizedFileURL.path])
        XCTAssertEqual(resolved.map(\.id), [notebookURL.standardizedFileURL.path])

        let intent = RunScriptIntent()
        intent.notebook = resolved[0]
        intent.timeLimit = 10
        let intentResult = try await intent.perform()
        let output = try XCTUnwrap(intentResult.value)
        XCTAssertEqual(output.text, "multi-root-ok")

        // 5. Once `mountedFolderBookmarks` is saved as empty, a stray legacy key is not resurrected.
        store.save([])
        defaults.set(notesBookmark, forKey: MountedFolderStore.legacyBookmarkKey)
        XCTAssertTrue(ScriptNotebooks.resolvedMountedFolders(defaults: defaults).isEmpty)
    }
}

@MainActor
private final class IntentMemoryWidgetStore: WidgetStore {
    var widgets: [PublishedWidget] = []
    var onSave: (([PublishedWidget]) -> Void)?

    func load() -> [PublishedWidget] { widgets }

    func save(_ widgets: [PublishedWidget]) {
        self.widgets = widgets
        onSave?(widgets)
    }

    func reload() {}
}
