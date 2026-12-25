import DeviceBridge
import UniformTypeIdentifiers
import XCTest
#if os(macOS)
import AppKit
#else
import UIKit
#endif

// Share extension memory guard, ShareModel wiring, and input loading tests (#476).
final class ShareInputTests: XCTestCase {
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("share-input-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: ShareMemoryGuard & ScriptRunner cancellation

    @MainActor
    func testMemoryGuardTriggersImmediatelyWhenAlreadyBelowFloor() async {
        var ran = false
        let guardWatcher = ShareMemoryGuard(
            minimumBytes: 16 * 1024 * 1024,
            pollInterval: 0.01,
            availableMemory: { 8 * 1024 * 1024 }
        )
        let result = await guardWatcher.run {
            ran = true
            return ScriptResult(value: "ok")
        }
        XCTAssertFalse(ran, "should stop before starting the run when memory is already below floor")
        XCTAssertEqual(result.error, ShareMemoryGuard.lowMemoryError)
    }

    @MainActor
    func testMemoryGuardStopsAwaitingWhenMemoryDropsMidRun() async {
        let readings = MemorySequence([64 * 1024 * 1024, 32 * 1024 * 1024, 8 * 1024 * 1024])
        let guardWatcher = ShareMemoryGuard(
            minimumBytes: 16 * 1024 * 1024,
            pollInterval: 0.01,
            availableMemory: { readings.next() }
        )
        let started = Date()
        var pending: CheckedContinuation<ScriptResult, Never>?
        defer { pending?.resume(returning: ScriptResult(value: "late")) }
        let result = await guardWatcher.run {
            await withCheckedContinuation { (continuation: CheckedContinuation<ScriptResult, Never>) in
                pending = continuation
            }
        }
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(result.error, ShareMemoryGuard.lowMemoryError)
        XCTAssertLessThan(elapsed, 2.0, "must stop awaiting immediately rather than hanging")
    }

    @MainActor
    func testMemoryGuardTriggersWhenPositiveMemoryCollapsesToZero() async {
        let readings = MemorySequence([64 * 1024 * 1024, 0])
        let guardWatcher = ShareMemoryGuard(
            minimumBytes: 16 * 1024 * 1024,
            pollInterval: 0.01,
            availableMemory: { readings.next() }
        )
        let result = await guardWatcher.run {
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            return ScriptResult(value: "late")
        }
        XCTAssertEqual(result.error, ShareMemoryGuard.lowMemoryError)
    }

    @MainActor
    func testMemoryGuardIgnoresZeroWhenOSReportsUnavailable() async {
        let guardWatcher = ShareMemoryGuard(
            minimumBytes: 16 * 1024 * 1024,
            pollInterval: 0.01,
            availableMemory: { 0 }
        )
        let result = await guardWatcher.run {
            try? await Task.sleep(nanoseconds: 60_000_000)
            return ScriptResult(value: "done")
        }
        XCTAssertNil(result.error)
        XCTAssertEqual(result.value, "done")
    }

    @MainActor
    func testMemoryGuardStaysQuietAboveThreshold() async {
        let guardWatcher = ShareMemoryGuard(
            minimumBytes: 16 * 1024 * 1024,
            pollInterval: 0.01,
            availableMemory: { 32 * 1024 * 1024 }
        )
        let result = await guardWatcher.run {
            try? await Task.sleep(nanoseconds: 60_000_000)
            return ScriptResult(value: "healthy")
        }
        XCTAssertNil(result.error)
        XCTAssertEqual(result.value, "healthy")
    }

    @MainActor
    func testMemoryGuardCutsOffAndCancelsRealScriptRunnerRun() async throws {
        let engine = try XCTUnwrap(
            ScriptRunner.bundledEngine(in: Bundle(for: Self.self)),
            "build/runner/engine.js is missing: run apps/apple/scripts/bootstrap.sh"
        )
        let clipboard = CountingClipboard()
        let lowTriggered = LockedFlag()
        let guardWatcher = ShareMemoryGuard(
            minimumBytes: 16 * 1024 * 1024,
            pollInterval: 0.01,
            availableMemory: {
                // Keep memory healthy until the interval has actually fired at least once,
                // then drop below floor so the test is deterministic even on slow CI runners.
                if clipboard.writes >= 1 {
                    lowTriggered.set()
                    return 4 * 1024 * 1024
                }
                return 64 * 1024 * 1024
            }
        )
        let runner = ScriptRunner(
            bridge: DeviceBridge(clipboard: clipboard),
            notebook: "/tmp/share-mem-test.ipynb",
            timeLimit: 15,
            engine: engine
        )
        var activeTimersBeforeCancel = 0
        clipboard.onWrite = {
            if activeTimersBeforeCancel == 0 {
                activeTimersBeforeCancel = runner.activeTimerCount
            }
        }
        let started = Date()
        var runnerResult: ScriptResult?
        let result = await guardWatcher.run {
            let r = await runner.run(
                .script("let n = 0; setTimeout(() => {}, 60000); setInterval(() => { void device.clipboard.writeText('tick ' + (++n)); }, 15); await new Promise(() => {});")
            )
            runnerResult = r
            return r
        }
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertTrue(lowTriggered.value, "interval should have fired before memory drop")
        XCTAssertGreaterThan(activeTimersBeforeCancel, 0, "activeTimerCount must report live timers before cancellation")
        XCTAssertEqual(result.error, ShareMemoryGuard.lowMemoryError)
        XCTAssertLessThan(elapsed, 8.0, "memory guard must cut off well before the 15-second time limit")

        // Verify ScriptRunner.run itself exited immediately via Task cancellation
        // (calling RunState.stop() to cancel all scheduled timers), rather than staying suspended until timeLimit.
        let deadline = Date().addingTimeInterval(2.0)
        while runnerResult == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let cancelled = try XCTUnwrap(runnerResult, "ScriptRunner.run must cancel and clean up promptly when memory trips")
        XCTAssertEqual(cancelled.error, "the run was cancelled")
        XCTAssertEqual(runner.activeTimerCount, 0, "all scheduled timers must be invalidated on cancellation")

        // Observe quiescence through the live external Clipboard sink (not the copied ScriptResult struct).
        let writesAtStop = clipboard.writes
        XCTAssertGreaterThanOrEqual(writesAtStop, 1)
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(clipboard.writes, writesAtStop, "timers must stop mutating external state after cancellation")
        XCTAssertEqual(runner.activeTimerCount, 0)
    }

    @MainActor
    func testScriptRunnerExitsImmediatelyWhenTaskAlreadyCancelled() async {
        // Empty engine would fail with "the engine bundle didn't load" if JSRuntime
        // startup were not skipped by `onCancel` + `CompletionGate.attach`.
        let runner = ScriptRunner(
            bridge: DeviceBridge(),
            notebook: "/tmp/share-cancel-test.ipynb",
            timeLimit: 10,
            engine: ""
        )
        let task = Task { @MainActor in
            await runner.run(.script("return 'ran'"))
        }
        task.cancel()
        let result = await task.value
        XCTAssertEqual(result.error, "the run was cancelled")
    }

    // MARK: ShareModel wiring (ShareViewController.swift)

    @MainActor
    func testShareModelRunRoutesThroughMemoryGuardAndSurfacesOutput() async throws {
        let engine = try XCTUnwrap(
            ScriptRunner.bundledEngine(in: Bundle(for: Self.self)),
            "build/runner/engine.js is missing: run apps/apple/scripts/bootstrap.sh"
        )
        let store = ShareNotebooks(folder: folder.appendingPathComponent("Share"))
        let hangFile = folder.appendingPathComponent("Hang.ipynb")
        let hangNotebook = """
        {"cells":[{"cell_type":"code","source":["await new Promise(() => {})"]}],"metadata":{"language_info":{"name":"typescript"}},"nbformat":4,"nbformat_minor":5}
        """
        try Data(hangNotebook.utf8).write(to: hangFile)
        let hangEntry = try store.add(hangFile)

        // Low-memory guard trips during ShareModel.run and surfaces lowMemoryError.
        let lowReadings = MemorySequence([64 * 1024 * 1024, 4 * 1024 * 1024])
        let lowGuard = ShareMemoryGuard(
            minimumBytes: 16 * 1024 * 1024,
            pollInterval: 0.01,
            availableMemory: { lowReadings.next() }
        )
        let lowModel = ShareModel(
            providers: [],
            store: store,
            enabled: true,
            bridge: DeviceBridge(),
            timeLimit: 15,
            memoryGuard: lowGuard,
            loadEngine: { engine },
            finish: { _ in }
        )
        let started = Date()
        await lowModel.run(hangEntry)
        XCTAssertLessThan(Date().timeIntervalSince(started), 8.0)
        XCTAssertEqual(lowModel.phase, .done(ScriptResult(error: ShareMemoryGuard.lowMemoryError)))

        // Healthy memory guard allows ShareModel.run to process shared text input.
        let upperFile = folder.appendingPathComponent("Upper.ipynb")
        let upperNotebook = """
        {"cells":[{"cell_type":"code","source":["return (device.input?.text ?? '').toUpperCase()"]}],"metadata":{"language_info":{"name":"typescript"}},"nbformat":4,"nbformat_minor":5}
        """
        try Data(upperNotebook.utf8).write(to: upperFile)
        let upperEntry = try store.add(upperFile)
        let okModel = ShareModel(
            providers: [NSItemProvider(object: "hello safari" as NSString)],
            store: store,
            enabled: true,
            bridge: DeviceBridge(),
            timeLimit: 10,
            memoryGuard: ShareMemoryGuard(minimumBytes: 16 * 1024 * 1024, pollInterval: 0.01, availableMemory: { 64 * 1024 * 1024 }),
            loadEngine: { engine },
            finish: { _ in }
        )
        await okModel.run(upperEntry)
        XCTAssertEqual(okModel.phase, .done(ScriptResult(value: "HELLO SAFARI")))
    }

    // MARK: ShareInput URLs, text, and loadFileRepresentation

    func testLoadsWebLinkPlainTextAndUTF8DataFileURL() async throws {
        let localFile = folder.appendingPathComponent("note.txt")
        try Data("from-data-url".utf8).write(to: localFile)

        let dataFileURLProvider = NSItemProvider()
        dataFileURLProvider.registerItem(forTypeIdentifier: UTType.fileURL.identifier) { completion, _, _ in
            completion?(Data(localFile.absoluteString.utf8) as NSData, nil)
        }
        let webProvider = NSItemProvider(object: URL(string: "https://ganymede-server.com")! as NSURL)
        let itemURLProvider = NSItemProvider(item: URL(string: "https://example.com")! as NSURL, typeIdentifier: UTType.url.identifier)
        let textProvider = NSItemProvider(object: "hello world" as NSString)

        let items = await ShareInput.load([dataFileURLProvider, webProvider, itemURLProvider, textProvider], budget: 1024)
        XCTAssertEqual(items, [
            .file(name: "note.txt", type: "text/plain", data: Data("from-data-url".utf8)),
            .link(URL(string: "https://ganymede-server.com")!),
            .link(URL(string: "https://example.com")!),
            .text("hello world"),
        ])

        // Over-16-MiB UTF-8 plainText Data payload must be rejected by the plainText size cap.
        let oversizedText = Data(repeating: 0x61, count: DeviceBridge.maxBinaryBytes + 1)
        let oversizedTextProvider = LoadItemOnlyProvider(typeIdentifier: UTType.plainText.identifier, item: oversizedText as NSData)
        let rejectedText = await ShareInput.load([oversizedTextProvider], budget: 1024)
        XCTAssertTrue(rejectedText.isEmpty, "plainText Data exceeding 16 MiB must be rejected")
    }

    func testURLFallbackWhenCanLoadObjectIsFalseAndRejectsSchemelessURLs() async throws {
        // UTType.url provider whose canLoadObject(ofClass: URL.self) returns false
        // must fall back to loadItem(forTypeIdentifier: UTType.url.identifier).
        let fallbackURL = URL(string: "https://fallback.example/path")!
        let fallbackWebProvider = LoadItemOnlyProvider(
            typeIdentifier: UTType.url.identifier,
            item: fallbackURL as NSURL,
            allowLoadObject: false
        )
        XCTAssertFalse(fallbackWebProvider.canLoadObject(ofClass: URL.self))

        let localFile = folder.appendingPathComponent("fallback-file.txt")
        try Data("from-url-fallback".utf8).write(to: localFile)
        let fallbackFileProvider = LoadItemOnlyProvider(
            typeIdentifier: UTType.url.identifier,
            item: localFile as NSURL,
            allowLoadObject: false
        )

        let fallbackItems = await ShareInput.load([fallbackWebProvider, fallbackFileProvider], budget: 1024)
        XCTAssertEqual(fallbackItems, [
            .link(fallbackURL),
            .file(name: "fallback-file.txt", type: "text/plain", data: Data("from-url-fallback".utf8)),
        ])

        // Scheme-less relative strings under UTType.url must be rejected (not become .link or raw .file),
        // whether loaded via loadObject(ofClass: URL.self) or the loadItem fallback.
        let relativeDataProvider = NSItemProvider()
        relativeDataProvider.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { completion in
            completion(Data("just-text".utf8), nil)
            return nil
        }
        let relativeURLItemProvider = NSItemProvider(
            item: URL(string: "relative/path")! as NSURL,
            typeIdentifier: UTType.url.identifier
        )
        let relativeFallbackProvider = LoadItemOnlyProvider(
            typeIdentifier: UTType.url.identifier,
            item: URL(string: "just-text")! as NSURL,
            allowLoadObject: false
        )
        let rejectedRelative = await ShareInput.load(
            [relativeDataProvider, relativeURLItemProvider, relativeFallbackProvider],
            budget: 1024
        )
        XCTAssertTrue(rejectedRelative.isEmpty, "scheme-less URLs must be rejected, got \(rejectedRelative)")

        // Leading-colon strings parse in Foundation with url.scheme == Optional("") rather than nil;
        // both loadObject(ofClass: URL.self) and the loadItem fallback must reject empty-scheme URLs.
        for emptyScheme in [":noscheme", "://host"] {
            let parsed = try XCTUnwrap(URL(string: emptyScheme))
            XCTAssertEqual(parsed.scheme, "", "expected Foundation to parse \(emptyScheme) with an empty scheme")

            let emptySchemeDataProvider = NSItemProvider()
            emptySchemeDataProvider.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { completion in
                completion(Data(emptyScheme.utf8), nil)
                return nil
            }
            let emptySchemeFallbackProvider = LoadItemOnlyProvider(
                typeIdentifier: UTType.url.identifier,
                item: parsed as NSURL,
                allowLoadObject: false
            )
            let rejectedEmptyScheme = await ShareInput.load(
                [emptySchemeDataProvider, emptySchemeFallbackProvider],
                budget: 1024
            )
            XCTAssertTrue(
                rejectedEmptyScheme.isEmpty,
                "empty-scheme URL \(emptyScheme) must be rejected, got \(rejectedEmptyScheme)"
            )
        }

        // If a provider carries both a scheme-less or empty-scheme public.url and plainText, it falls through to .text.
        let urlAndTextProvider = NSItemProvider()
        urlAndTextProvider.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { completion in
            completion(Data("just-text".utf8), nil)
            return nil
        }
        urlAndTextProvider.registerItem(forTypeIdentifier: UTType.plainText.identifier) { completion, _, _ in
            completion?("just-text" as NSString, nil)
        }
        let emptySchemeAndTextProvider = NSItemProvider()
        emptySchemeAndTextProvider.registerDataRepresentation(forTypeIdentifier: UTType.url.identifier, visibility: .all) { completion in
            completion(Data(":noscheme".utf8), nil)
            return nil
        }
        emptySchemeAndTextProvider.registerItem(forTypeIdentifier: UTType.plainText.identifier) { completion, _, _ in
            completion?(":noscheme" as NSString, nil)
        }
        let textFallback = await ShareInput.load([urlAndTextProvider, emptySchemeAndTextProvider], budget: 1024)
        XCTAssertEqual(textFallback, [.text("just-text"), .text(":noscheme")])
    }

    func testLoadsFileRepresentationWithinBudgetBeforeTempFileIsRemoved() async throws {
        let payload = Data("%PDF-1.4\nhello\n".utf8)
        let provider = NSItemProvider()
        provider.suggestedName = "report"
        let tempDir = folder!
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.pdf.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            let temp = tempDir.appendingPathComponent("ephemeral-\(UUID().uuidString).pdf")
            try? payload.write(to: temp)
            completion(temp, false, nil)
            // Real NSItemProvider deletes the temporary file immediately after the callback returns.
            try? FileManager.default.removeItem(at: temp)
            return nil
        }

        let items = await ShareInput.load([provider], budget: 1024)
        XCTAssertEqual(items, [.file(name: "report.pdf", type: "application/pdf", data: payload)])
    }

    func testRejectsOverBudgetFileRepresentationWithoutFallingBackToInMemoryLoad() async throws {
        // 100 MiB sparse file takes negligible disk/time on APFS and proves the
        // size check runs before reading bytes into RAM.
        let hugeFile = folder.appendingPathComponent("huge.pdf")
        FileManager.default.createFile(atPath: hugeFile.path, contents: nil)
        let handle = try FileHandle(forWritingTo: hugeFile)
        try handle.truncate(atOffset: 100 * 1024 * 1024)
        try handle.close()

        let provider = NSItemProvider()
        let fallbackCalled = LockedFlag()
        provider.registerFileRepresentation(
            forTypeIdentifier: UTType.pdf.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(hugeFile, false, nil)
            return nil
        }
        provider.registerItem(forTypeIdentifier: UTType.image.identifier) { completion, _, _ in
            fallbackCalled.set()
            completion?(Data(count: 10) as NSData, nil)
        }

        let items = await ShareInput.load([provider], budget: 1024)
        XCTAssertTrue(items.isEmpty, "file exceeding budget must be rejected cleanly")
        XCTAssertFalse(fallbackCalled.value, "must not fall back to loadItem after over-budget file representation")
    }

    func testFileRepresentationsEnforceCumulativeBudgetAcrossProviders() async throws {
        let first = folder.appendingPathComponent("one.pdf")
        let second = folder.appendingPathComponent("two.pdf")
        try Data(repeating: 1, count: 60).write(to: first)
        try Data(repeating: 2, count: 60).write(to: second)

        func makeProvider(_ url: URL, name: String) -> NSItemProvider {
            let provider = NSItemProvider()
            provider.suggestedName = name
            provider.registerFileRepresentation(
                forTypeIdentifier: UTType.pdf.identifier,
                fileOptions: [],
                visibility: .all
            ) { completion in
                completion(url, false, nil)
                return nil
            }
            return provider
        }

        let items = await ShareInput.load(
            [makeProvider(first, name: "one.pdf"), makeProvider(second, name: "two.pdf")],
            budget: 100
        )
        XCTAssertEqual(items.count, 1)
        XCTAssertEqual(items.first, .file(name: "one.pdf", type: "application/pdf", data: Data(repeating: 1, count: 60)))
    }

    // MARK: ShareInput PlatformImage (NSImage / UIImage), TIFF, and bplist00

    func testLoadsImageProviderYieldingPlatformImageAsPNG() async throws {
        let img = try makeTestImage(width: 24, height: 24, noisy: false)
        let provider = NSItemProvider(item: img, typeIdentifier: UTType.image.identifier)
        provider.suggestedName = "snapshot.tiff"

        let items = await ShareInput.load([provider], budget: 1024 * 1024)
        XCTAssertEqual(items.count, 1)
        guard case let .file(name, type, data) = items.first else {
            return XCTFail("expected encoded image file item, got \(items)")
        }
        XCTAssertEqual(name, "snapshot.png")
        XCTAssertEqual(type, "image/png")
        XCTAssertTrue(data.starts(with: [0x89, 0x50, 0x4E, 0x47]), "PNG header")
    }

    func testLoadsLoadItemOnlyImageProviderYieldingPlatformImageAndArchivedImage() async throws {
        let img = try makeTestImage(width: 24, height: 24, noisy: false)

        // Direct PlatformImage from loadItem when loadFileRepresentation fails.
        let directProvider = LoadItemOnlyProvider(typeIdentifier: UTType.image.identifier, item: img)
        directProvider.suggestedName = "direct"
        let directItems = await ShareInput.load([directProvider], budget: 1024 * 1024)
        guard case let .file(directName, directType, directData) = directItems.first else {
            return XCTFail("expected encoded PNG from loadItem PlatformImage, got \(directItems)")
        }
        XCTAssertEqual(directName, "direct.png")
        XCTAssertEqual(directType, "image/png")
        XCTAssertTrue(directData.starts(with: [0x89, 0x50, 0x4E, 0x47]))

        // Keyed-archive (bplist00) PlatformImage Data from loadItem when loadFileRepresentation fails.
        let archived = try NSKeyedArchiver.archivedData(withRootObject: img, requiringSecureCoding: true)
        let archivedProvider = LoadItemOnlyProvider(typeIdentifier: UTType.image.identifier, item: archived as NSData)
        archivedProvider.suggestedName = "archived"
        let archivedItems = await ShareInput.load([archivedProvider], budget: 1024 * 1024)
        guard case let .file(archivedName, archivedType, archivedData) = archivedItems.first else {
            return XCTFail("expected encoded PNG from loadItem bplist00 image, got \(archivedItems)")
        }
        XCTAssertEqual(archivedName, "archived.png")
        XCTAssertEqual(archivedType, "image/png")
        XCTAssertTrue(archivedData.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }

    func testRejectsNonImageBPlistInFileRepresentationAndLoadItem() async throws {
        let notAnImage = try NSKeyedArchiver.archivedData(withRootObject: "not an image" as NSString, requiringSecureCoding: true)
        let plistFile = folder.appendingPathComponent("bad.img")
        try notAnImage.write(to: plistFile)

        // Non-image bplist00 from loadFileRepresentation must be rejected without retrying loadItem on the same typeID.
        let fileProvider = CountingFileRepresentationProvider(
            fileRepresentations: [UTType.image.identifier: plistFile],
            typeOrder: [UTType.image.identifier]
        )
        let fileItems = await ShareInput.load([fileProvider], budget: 1024 * 1024)
        XCTAssertTrue(fileItems.isEmpty, "non-image bplist00 under public.image must be rejected")
        XCTAssertEqual(fileProvider.fileRepresentationCalls(for: UTType.image.identifier), 1)
        XCTAssertEqual(
            fileProvider.loadItemCalls(for: UTType.image.identifier),
            0,
            ".rejected file representation must skip loadItem on the rejected typeID"
        )

        // Unlike .overBudget, .rejected still lets other registered types on the same provider load.
        let pdfPayload = Data("%PDF-1.4\nfallback\n".utf8)
        let multiTypeProvider = CountingFileRepresentationProvider(
            fileRepresentations: [UTType.image.identifier: plistFile],
            loadItems: [UTType.pdf.identifier: pdfPayload as NSData],
            typeOrder: [UTType.image.identifier, UTType.pdf.identifier]
        )
        multiTypeProvider.suggestedName = "fallback"
        let multiTypeItems = await ShareInput.load([multiTypeProvider], budget: 1024 * 1024)
        XCTAssertEqual(multiTypeItems, [.file(name: "fallback.pdf", type: "application/pdf", data: pdfPayload)])
        XCTAssertEqual(multiTypeProvider.fileRepresentationCalls(for: UTType.image.identifier), 1)
        XCTAssertEqual(multiTypeProvider.loadItemCalls(for: UTType.image.identifier), 0)
        XCTAssertEqual(multiTypeProvider.loadItemCalls(for: UTType.pdf.identifier), 1)

        // Non-image bplist00 Data from loadItem fallback must also be rejected.
        let loadItemProvider = LoadItemOnlyProvider(typeIdentifier: UTType.image.identifier, item: notAnImage as NSData)
        let loadItems = await ShareInput.load([loadItemProvider], budget: 1024 * 1024)
        XCTAssertTrue(loadItems.isEmpty, "non-image bplist00 from loadItem under public.image must be rejected")

        // LoadItemOnlyProvider returning a file:// URL pointing to a non-image bplist00 under UTType.image
        // must route through loadFile and reject it rather than returning raw bytes via file(at:).
        let fileURLLoadItemProvider = LoadItemOnlyProvider(typeIdentifier: UTType.image.identifier, item: plistFile as NSURL)
        let fileURLItems = await ShareInput.load([fileURLLoadItemProvider], budget: 1024 * 1024)
        XCTAssertTrue(fileURLItems.isEmpty, "non-image bplist00 file:// URL from loadItem under public.image must be rejected")

        // Unlike .overBudget, a .rejected file:// URL from loadItem continues to subsequent registered types.
        let multiTypeFileURLLoadItemProvider = CountingFileRepresentationProvider(
            fileRepresentations: [:],
            loadItems: [
                UTType.image.identifier: plistFile as NSURL,
                UTType.pdf.identifier: pdfPayload as NSData,
            ],
            typeOrder: [UTType.image.identifier, UTType.pdf.identifier]
        )
        multiTypeFileURLLoadItemProvider.suggestedName = "url-fallback"
        let multiTypeFileURLItems = await ShareInput.load([multiTypeFileURLLoadItemProvider], budget: 1024 * 1024)
        XCTAssertEqual(
            multiTypeFileURLItems,
            [.file(name: "url-fallback.pdf", type: "application/pdf", data: pdfPayload)]
        )
        XCTAssertEqual(multiTypeFileURLLoadItemProvider.fileRepresentationCalls(for: UTType.image.identifier), 1)
        XCTAssertEqual(multiTypeFileURLLoadItemProvider.fileRepresentationCalls(for: UTType.pdf.identifier), 1)
        XCTAssertEqual(multiTypeFileURLLoadItemProvider.loadItemCalls(for: UTType.image.identifier), 1)
        XCTAssertEqual(multiTypeFileURLLoadItemProvider.loadItemCalls(for: UTType.pdf.identifier), 1)

        // LoadItemOnlyProvider returning a file:// URL to a valid raw TIFF under UTType.image re-encodes to PNG.
        let img = try makeTestImage(width: 16, height: 16, noisy: false)
        let tiffFile = folder.appendingPathComponent("load-item-tiff.img")
        try makeTIFFData(from: img).write(to: tiffFile)
        let tiffURLProvider = LoadItemOnlyProvider(typeIdentifier: UTType.image.identifier, item: tiffFile as NSURL)
        tiffURLProvider.suggestedName = "from-url.tiff"
        let tiffURLItems = await ShareInput.load([tiffURLProvider], budget: 1024 * 1024)
        guard case let .file(tName, tType, tData) = tiffURLItems.first else {
            return XCTFail("expected re-encoded PNG from loadItem file:// URL TIFF, got \(tiffURLItems)")
        }
        XCTAssertEqual(tName, "from-url.png")
        XCTAssertEqual(tType, "image/png")
        XCTAssertTrue(tData.starts(with: [0x89, 0x50, 0x4E, 0x47]))

        // Over-budget file:// URL from loadItem stops immediately without trying subsequent types.
        let hugeFile = folder.appendingPathComponent("huge-load-item.bin")
        FileManager.default.createFile(atPath: hugeFile.path, contents: nil)
        let hugeHandle = try FileHandle(forWritingTo: hugeFile)
        try hugeHandle.truncate(atOffset: 100 * 1024 * 1024)
        try hugeHandle.close()
        let overBudgetURLProvider = CountingFileRepresentationProvider(
            fileRepresentations: [:],
            loadItems: [
                UTType.image.identifier: hugeFile as NSURL,
                UTType.pdf.identifier: pdfPayload as NSData,
            ],
            typeOrder: [UTType.image.identifier, UTType.pdf.identifier]
        )
        let overBudgetItems = await ShareInput.load([overBudgetURLProvider], budget: 1024)
        XCTAssertTrue(overBudgetItems.isEmpty, "over-budget file:// URL from loadItem must stop immediately")
        XCTAssertEqual(overBudgetURLProvider.loadItemCalls(for: UTType.pdf.identifier), 0)
    }

    func testReencodesRawTIFFFileRepresentationUnderJPEGTypeAndCompressesOversizedTIFF() async throws {
        let noisy = try makeTestImage(width: 256, height: 256, noisy: true)
        let tiffData = try makeTIFFData(from: noisy)
        let tiffFile = folder.appendingPathComponent("coerced.jpeg")
        try tiffData.write(to: tiffFile)

        func makeTIFFProvider() -> NSItemProvider {
            let provider = NSItemProvider()
            provider.suggestedName = "photo.jpeg"
            provider.registerFileRepresentation(
                forTypeIdentifier: UTType.jpeg.identifier,
                fileOptions: [],
                visibility: .all
            ) { completion in
                completion(tiffFile, false, nil)
                return nil
            }
            return provider
        }

        // Within generous budget: re-encodes TIFF as PNG instead of mislabeling TIFF bytes as image/jpeg.
        let pngItems = await ShareInput.load([makeTIFFProvider()], budget: 10 * 1024 * 1024)
        guard case let .file(pngName, pngType, pngData) = pngItems.first else {
            return XCTFail("expected PNG item, got \(pngItems)")
        }
        XCTAssertEqual(pngName, "photo.png")
        XCTAssertEqual(pngType, "image/png")
        XCTAssertTrue(pngData.starts(with: [0x89, 0x50, 0x4E, 0x47]), "must not return raw TIFF bytes")

        // With budget smaller than uncompressed TIFF (and smaller than PNG) but larger than JPEG:
        // peeks header, decodes TIFF, and compresses to JPEG within budget.
        let tightBudget = min(tiffData.count, pngData.count) - 1
        let jpegItems = await ShareInput.load([makeTIFFProvider()], budget: tightBudget)
        guard case let .file(jpegName, jpegType, jpegData) = jpegItems.first else {
            return XCTFail("expected JPEG item for oversized TIFF, got \(jpegItems)")
        }
        XCTAssertEqual(jpegName, "photo.jpg")
        XCTAssertEqual(jpegType, "image/jpeg")
        XCTAssertTrue(jpegData.starts(with: [0xFF, 0xD8, 0xFF]), "valid JPEG header")
        XCTAssertLessThanOrEqual(jpegData.count, tightBudget)

        // Raw TIFF Data from loadItem fallback also re-encodes to PNG/JPEG.
        let loadItemTIFF = LoadItemOnlyProvider(typeIdentifier: UTType.jpeg.identifier, item: tiffData as NSData)
        loadItemTIFF.suggestedName = "fallback.jpeg"
        let loadItemResults = await ShareInput.load([loadItemTIFF], budget: 10 * 1024 * 1024)
        guard case let .file(fName, fType, fData) = loadItemResults.first else {
            return XCTFail("expected PNG from loadItem TIFF fallback, got \(loadItemResults)")
        }
        XCTAssertEqual(fName, "fallback.png")
        XCTAssertEqual(fType, "image/png")
        XCTAssertTrue(fData.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }

    func testLoadsObjectOnlyImageProviderViaCanLoadObject() async throws {
        let img = try makeTestImage(width: 20, height: 20, noisy: false)
        let provider = ObjectOnlyImageProvider(image: img)
        provider.suggestedName = "object-only"

        let items = await ShareInput.load([provider], budget: 1024 * 1024)
        guard case let .file(name, type, data) = items.first else {
            return XCTFail("expected PNG from canLoadObject fallback, got \(items)")
        }
        XCTAssertEqual(name, "object-only.png")
        XCTAssertEqual(type, "image/png")
        XCTAssertTrue(data.starts(with: [0x89, 0x50, 0x4E, 0x47]))
    }

    func testInfersPNGAndJPEGMIMEFromMagicBytesWhenUTTypeHasNoMIME() async throws {
        let img = try makeTestImage(width: 16, height: 16, noisy: false)
        guard case let .file(_, _, pngData) = ShareInput.image(img, budget: 1024 * 1024) else {
            return XCTFail("expected PNG data")
        }
        let pngFile = folder.appendingPathComponent("raw-image")
        try pngData.write(to: pngFile)

        let pngProvider = NSItemProvider()
        pngProvider.registerFileRepresentation(
            forTypeIdentifier: UTType.image.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(pngFile, false, nil)
            return nil
        }

        let items = await ShareInput.load([pngProvider], budget: 1024 * 1024)
        guard case let .file(name, type, data) = items.first else {
            return XCTFail("expected inferred PNG item, got \(items)")
        }
        XCTAssertEqual(name, "raw-image.png")
        XCTAssertEqual(type, "image/png")
        XCTAssertEqual(data, pngData)

        let noisy = try makeTestImage(width: 256, height: 256, noisy: true)
        guard case let .file(_, _, fullPNG) = ShareInput.image(noisy, budget: 10 * 1024 * 1024),
              case let .file(_, _, jpegData) = ShareInput.image(noisy, budget: fullPNG.count - 1)
        else {
            return XCTFail("expected JPEG data")
        }
        let jpegFile = folder.appendingPathComponent("raw-jpeg")
        try jpegData.write(to: jpegFile)
        let jpegProvider = NSItemProvider()
        jpegProvider.registerFileRepresentation(
            forTypeIdentifier: UTType.image.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(jpegFile, false, nil)
            return nil
        }
        let jpegItems = await ShareInput.load([jpegProvider], budget: 1024 * 1024)
        guard case let .file(jName, jType, jData) = jpegItems.first else {
            return XCTFail("expected inferred JPEG item, got \(jpegItems)")
        }
        XCTAssertEqual(jName, "raw-jpeg.jpg")
        XCTAssertEqual(jType, "image/jpeg")
        XCTAssertEqual(jData, jpegData)

        // Empty suggestedName falls back to url.lastPathComponent, not "shared";
        // whitespace-only suggestedName in image encoding falls back to "shared".
        let emptySuggestedProvider = NSItemProvider()
        emptySuggestedProvider.suggestedName = ""
        emptySuggestedProvider.registerFileRepresentation(
            forTypeIdentifier: UTType.image.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(pngFile, false, nil)
            return nil
        }
        let emptyItems = await ShareInput.load([emptySuggestedProvider], budget: 1024 * 1024)
        guard case let .file(emptyName, emptyType, _) = emptyItems.first else {
            return XCTFail("expected PNG item for empty suggestedName")
        }
        XCTAssertEqual(emptyName, "raw-image.png")
        XCTAssertEqual(emptyType, "image/png")

        guard case let .file(wsName, _, _) = ShareInput.image(img, suggestedName: "   \n", budget: 1024 * 1024) else {
            return XCTFail("expected PNG item for whitespace suggestedName")
        }
        XCTAssertEqual(wsName, "shared.png")
    }

    func testEnforcesReencodeGuardsAndPreservesNonImageBinaryPlist() async throws {
        let noisy = try makeTestImage(width: 256, height: 256, noisy: true)
        let validTIFF = try makeTIFFData(from: noisy)

        // 1. Valid TIFF sparsely padded past 16 MiB must be rejected by maxReencodableImageBytes.
        let hugeTIFF = folder.appendingPathComponent("huge-valid.tiff")
        try validTIFF.write(to: hugeTIFF)
        let handle = try FileHandle(forWritingTo: hugeTIFF)
        try handle.truncate(atOffset: UInt64(DeviceBridge.maxBinaryBytes + 1024))
        try handle.close()
        let hugeTIFFProvider = NSItemProvider()
        hugeTIFFProvider.registerFileRepresentation(
            forTypeIdentifier: UTType.jpeg.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(hugeTIFF, false, nil)
            return nil
        }
        let hugeTIFFResult = await ShareInput.load([hugeTIFFProvider], budget: 1024 * 1024)
        XCTAssertTrue(hugeTIFFResult.isEmpty, "TIFF larger than 16 MiB cap must be rejected without re-encoding")

        // 2. Over-budget bplist00-archived noisy PlatformImage compresses to JPEG within budget.
        let archivedNoisy = try NSKeyedArchiver.archivedData(withRootObject: noisy, requiringSecureCoding: true)
        let archivedFile = folder.appendingPathComponent("archived-noisy.img")
        try archivedNoisy.write(to: archivedFile)
        let archivedBudget = min(archivedNoisy.count - 1, 100_000)
        let archivedProvider = NSItemProvider()
        archivedProvider.suggestedName = "archived-shot"
        archivedProvider.registerFileRepresentation(
            forTypeIdentifier: UTType.image.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(archivedFile, false, nil)
            return nil
        }
        let archivedResult = await ShareInput.load([archivedProvider], budget: archivedBudget)
        guard case let .file(aName, aType, aData) = archivedResult.first else {
            return XCTFail("expected over-budget bplist00 image to compress to JPEG, got \(archivedResult)")
        }
        XCTAssertEqual(aName, "archived-shot.jpg")
        XCTAssertEqual(aType, "image/jpeg")
        XCTAssertTrue(aData.starts(with: [0xFF, 0xD8, 0xFF]))
        XCTAssertLessThanOrEqual(aData.count, archivedBudget)

        // 3. Over-budget non-image files (UTType.propertyList with bplist00 image AND
        // UTType.data with valid TIFF) must NOT enter image re-encoding (isImageType guard).
        let nonImageArchivedProvider = NSItemProvider()
        nonImageArchivedProvider.registerFileRepresentation(
            forTypeIdentifier: UTType.propertyList.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(archivedFile, false, nil)
            return nil
        }
        let nonImageArchivedResult = await ShareInput.load([nonImageArchivedProvider], budget: archivedBudget)
        XCTAssertTrue(nonImageArchivedResult.isEmpty, "over-budget non-image bplist file must not enter image re-encoding")

        let rawTIFFFile = folder.appendingPathComponent("opaque.bin")
        try validTIFF.write(to: rawTIFFFile)
        let nonImageTIFFProvider = NSItemProvider()
        nonImageTIFFProvider.registerFileRepresentation(
            forTypeIdentifier: UTType.data.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(rawTIFFFile, false, nil)
            return nil
        }
        let nonImageOverBudgetTIFF = await ShareInput.load([nonImageTIFFProvider], budget: validTIFF.count - 1)
        XCTAssertTrue(nonImageOverBudgetTIFF.isEmpty, "over-budget non-image UTType.data TIFF must not re-encode")
        let nonImageInBudgetTIFF = await ShareInput.load([nonImageTIFFProvider], budget: validTIFF.count)
        guard case let .file(_, _, rawBytes) = nonImageInBudgetTIFF.first else {
            return XCTFail("within-budget UTType.data TIFF should be kept as raw data")
        }
        XCTAssertEqual(rawBytes, validTIFF, "within-budget UTType.data TIFF must not be re-encoded as PNG")

        // 4. budget == 0 must return .overBudget immediately without peeking/falling back to loadItem.
        let badBPlist = try NSKeyedArchiver.archivedData(withRootObject: "nope" as NSString, requiringSecureCoding: true)
        let badBPlistFile = folder.appendingPathComponent("zero-budget.img")
        try badBPlist.write(to: badBPlistFile)
        let zeroBudgetFallback = LockedFlag()
        let zeroBudgetProvider = NSItemProvider()
        zeroBudgetProvider.registerFileRepresentation(
            forTypeIdentifier: UTType.image.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            completion(badBPlistFile, false, nil)
            return nil
        }
        zeroBudgetProvider.registerItem(forTypeIdentifier: UTType.data.identifier) { completion, _, _ in
            zeroBudgetFallback.set()
            completion?(Data() as NSData, nil)
        }
        let zeroBudgetResult = await ShareInput.load([zeroBudgetProvider], budget: 0)
        XCTAssertTrue(zeroBudgetResult.isEmpty)
        XCTAssertFalse(zeroBudgetFallback.value, "budget == 0 must return .overBudget without falling through to loadItem")

        // 5. Non-image binary .plist within budget is loaded directly from fileRepresentation
        // without falling through as .unavailable to loadItem (isImageType ? .unavailable : nil guard).
        let plistData = try PropertyListSerialization.data(fromPropertyList: ["key": "value"], format: .binary, options: 0)
        let plistCalls = LockedCounter()
        let tempDir = folder!
        let plistProvider = NSItemProvider()
        plistProvider.registerFileRepresentation(
            forTypeIdentifier: UTType.propertyList.identifier,
            fileOptions: [],
            visibility: .all
        ) { completion in
            plistCalls.increment()
            let ephemeral = tempDir.appendingPathComponent("config-\(UUID().uuidString).plist")
            try? plistData.write(to: ephemeral)
            completion(ephemeral, false, nil)
            try? FileManager.default.removeItem(at: ephemeral)
            return nil
        }
        let plistResult = await ShareInput.load([plistProvider], budget: 1024 * 1024)
        XCTAssertEqual(plistCalls.value, 1, "non-image binary plist must return .loaded from fileRepresentation without falling back to loadItem")
        XCTAssertEqual(plistResult.count, 1)
        guard case let .file(pName, _, pData) = plistResult.first else {
            return XCTFail("expected non-image binary plist to be kept as a file, got \(plistResult)")
        }
        XCTAssertTrue(pName.hasSuffix(".plist"), "expected .plist name, got \(pName)")
        XCTAssertEqual(pData, plistData)
    }

    func testImageFallsBackToJPEGWhenPNGExceedsBudgetAndRejectsWhenBothExceed() throws {
        let noisy = try makeTestImage(width: 256, height: 256, noisy: true)
        let full = try XCTUnwrap(ShareInput.image(noisy, suggestedName: "photo", budget: 10 * 1024 * 1024))
        guard case let .file(pngName, pngType, pngData) = full else {
            return XCTFail("expected PNG file")
        }
        XCTAssertEqual(pngName, "photo.png")
        XCTAssertEqual(pngType, "image/png")

        // Budget smaller than PNG forces JPEG fallback (noisy RGB compresses much smaller in JPEG).
        let jpegItem = try XCTUnwrap(ShareInput.image(noisy, suggestedName: "photo.heic", budget: pngData.count - 1))
        guard case let .file(jpegName, jpegType, jpegData) = jpegItem else {
            return XCTFail("expected JPEG file")
        }
        XCTAssertEqual(jpegName, "photo.jpg")
        XCTAssertEqual(jpegType, "image/jpeg")
        XCTAssertTrue(jpegData.starts(with: [0xFF, 0xD8, 0xFF]), "JPEG header")
        XCTAssertLessThan(jpegData.count, pngData.count)

        // Default name when nil.
        let unnamed = try XCTUnwrap(ShareInput.image(noisy, suggestedName: nil, budget: pngData.count - 1))
        guard case let .file(defaultName, _, _) = unnamed else {
            return XCTFail("expected file")
        }
        XCTAssertEqual(defaultName, "shared.jpg")

        // Smaller than both PNG and JPEG: rejected cleanly.
        XCTAssertNil(ShareInput.image(noisy, suggestedName: "photo", budget: jpegData.count - 1))
        XCTAssertNil(ShareInput.image(noisy, suggestedName: "photo", budget: 0))
    }

    func testLoadsNSItemProviderCreatedWithObjectImageAsValidPNGOrJPEG() async throws {
        let img = try makeTestImage(width: 24, height: 24, noisy: false)
        let provider = NSItemProvider(object: img)
        let items = await ShareInput.load([provider], budget: 1024 * 1024)
        XCTAssertEqual(items.count, 1)
        guard case let .file(name, type, data) = items.first else {
            return XCTFail("expected image file item, got \(items)")
        }
        XCTAssertTrue(type == "image/png" || type == "image/jpeg", "expected PNG or JPEG MIME type, got \(type)")
        if type == "image/png" {
            XCTAssertTrue(name.hasSuffix(".png"), "expected .png filename, got \(name)")
            XCTAssertTrue(data.starts(with: [0x89, 0x50, 0x4E, 0x47]), "expected PNG magic bytes")
        } else {
            XCTAssertTrue(name.hasSuffix(".jpg") || name.hasSuffix(".jpeg"), "expected .jpg/.jpeg filename, got \(name)")
            XCTAssertTrue(data.starts(with: [0xFF, 0xD8, 0xFF]), "expected JPEG magic bytes")
        }

        #if os(macOS)
        // On macOS, NSItemProvider(object: nsImage) writes ~262 KB uncompressed TIFF for a
        // 256×256 image; verify it still compresses to JPEG within a 100 KB budget.
        let noisy = try makeTestImage(width: 256, height: 256, noisy: true)
        let noisyProvider = NSItemProvider(object: noisy)
        let compressed = await ShareInput.load([noisyProvider], budget: 100_000)
        guard case let .file(cName, cType, cData) = compressed.first else {
            return XCTFail("expected JPEG compression for oversized macOS NSImage provider, got \(compressed)")
        }
        XCTAssertEqual(cType, "image/jpeg")
        XCTAssertTrue(cName.hasSuffix(".jpg"))
        XCTAssertTrue(cData.starts(with: [0xFF, 0xD8, 0xFF]))
        XCTAssertLessThanOrEqual(cData.count, 100_000)
        #endif
    }

    // MARK: Helpers

    private func makeTIFFData(from image: ShareInput.PlatformImage) throws -> Data {
        #if os(macOS)
        return try XCTUnwrap(image.tiffRepresentation)
        #else
        let cgImage = try XCTUnwrap(image.cgImage)
        let data = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, cgImage, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return data as Data
        #endif
    }

    private func makeTestImage(width: Int, height: Int, noisy: Bool) throws -> ShareInput.PlatformImage {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        var state: UInt64 = 0x9E37_79B9_7F4A_7C15
        for i in stride(from: 0, to: bytes.count, by: 4) {
            if noisy {
                state = state &* 6364136223846793005 &+ 1442695040888963407
                bytes[i] = UInt8((state >> 24) & 0xFF)
                bytes[i + 1] = UInt8((state >> 32) & 0xFF)
                bytes[i + 2] = UInt8((state >> 40) & 0xFF)
                bytes[i + 3] = 255
            } else {
                bytes[i] = 40
                bytes[i + 1] = 120
                bytes[i + 2] = 220
                bytes[i + 3] = 255
            }
        }
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue)
        let context = try XCTUnwrap(
            CGContext(
                data: &bytes,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: bitmapInfo.rawValue
            )
        )
        let cgImage = try XCTUnwrap(context.makeImage())
        #if os(macOS)
        return NSImage(cgImage: cgImage, size: NSSize(width: width, height: height))
        #else
        return UIImage(cgImage: cgImage)
        #endif
    }
}

/// Provider whose `loadFileRepresentation` fails so `ShareInput` exercises
/// the `loadItem` fallback branch directly.
private final class LoadItemOnlyProvider: NSItemProvider, @unchecked Sendable {
    private let typeID: String
    private let storedItem: any NSSecureCoding
    private let allowLoadObject: Bool

    init(typeIdentifier: String, item: any NSSecureCoding, allowLoadObject: Bool = true) {
        self.typeID = typeIdentifier
        self.storedItem = item
        self.allowLoadObject = allowLoadObject
        super.init()
        registerItem(forTypeIdentifier: typeIdentifier) { completion, _, _ in
            completion?(item, nil)
        }
    }

    override func canLoadObject(ofClass aClass: any NSItemProviderReading.Type) -> Bool {
        allowLoadObject ? super.canLoadObject(ofClass: aClass) : false
    }

    override func loadFileRepresentation(
        forTypeIdentifier typeIdentifier: String,
        completionHandler: @escaping @Sendable (URL?, (any Error)?) -> Void
    ) -> Progress {
        completionHandler(nil, CocoaError(.fileNoSuchFile))
        return Progress()
    }

    override func loadItem(
        forTypeIdentifier typeIdentifier: String,
        options: [AnyHashable: Any]? = nil,
        completionHandler: NSItemProvider.CompletionHandler? = nil
    ) {
        if typeIdentifier == typeID {
            completionHandler?(storedItem, nil)
        } else {
            completionHandler?(nil, CocoaError(.fileNoSuchFile))
        }
    }
}

/// Provider that records per-type `loadFileRepresentation` and `loadItem` call
/// counts to verify `.rejected` and `.overBudget` control flow.
private final class CountingFileRepresentationProvider: NSItemProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var fileRepCounts: [String: Int] = [:]
    private var loadItemCounts: [String: Int] = [:]
    private let fileURLs: [String: URL]
    private let fallbackItems: [String: any NSSecureCoding]

    init(
        fileRepresentations: [String: URL],
        loadItems: [String: any NSSecureCoding] = [:],
        typeOrder: [String]
    ) {
        self.fileURLs = fileRepresentations
        self.fallbackItems = loadItems
        super.init()
        for typeID in typeOrder {
            if let fileURL = fileRepresentations[typeID] {
                registerFileRepresentation(forTypeIdentifier: typeID, fileOptions: [], visibility: .all) { completion in
                    completion(fileURL, false, nil)
                    return nil
                }
            } else if let item = loadItems[typeID] {
                registerItem(forTypeIdentifier: typeID) { completion, _, _ in
                    completion?(item, nil)
                }
            }
        }
    }

    func fileRepresentationCalls(for typeID: String) -> Int {
        lock.withLock { fileRepCounts[typeID, default: 0] }
    }

    func loadItemCalls(for typeID: String) -> Int {
        lock.withLock { loadItemCounts[typeID, default: 0] }
    }

    override func loadFileRepresentation(
        forTypeIdentifier typeIdentifier: String,
        completionHandler: @escaping @Sendable (URL?, (any Error)?) -> Void
    ) -> Progress {
        lock.withLock { fileRepCounts[typeIdentifier, default: 0] += 1 }
        if let url = fileURLs[typeIdentifier] {
            completionHandler(url, nil)
        } else {
            completionHandler(nil, CocoaError(.fileNoSuchFile))
        }
        return Progress()
    }

    override func loadItem(
        forTypeIdentifier typeIdentifier: String,
        options: [AnyHashable: Any]? = nil,
        completionHandler: NSItemProvider.CompletionHandler? = nil
    ) {
        lock.withLock { loadItemCounts[typeIdentifier, default: 0] += 1 }
        if let item = fallbackItems[typeIdentifier] {
            completionHandler?(item, nil)
        } else {
            completionHandler?(nil, CocoaError(.fileNoSuchFile))
        }
    }
}

/// Provider whose `loadFileRepresentation` and `loadItem` both fail while
/// `canLoadObject`/`loadObject` yields a `PlatformImage`.
private final class ObjectOnlyImageProvider: NSItemProvider, @unchecked Sendable {
    private let image: ShareInput.PlatformImage

    init(image: ShareInput.PlatformImage) {
        self.image = image
        super.init()
    }

    override func canLoadObject(ofClass aClass: any NSItemProviderReading.Type) -> Bool {
        aClass == ShareInput.PlatformImage.self
    }

    override func loadObject(
        ofClass aClass: any NSItemProviderReading.Type,
        completionHandler: @escaping @Sendable ((any NSItemProviderReading)?, (any Error)?) -> Void
    ) -> Progress {
        if aClass == ShareInput.PlatformImage.self {
            completionHandler(image, nil)
        } else {
            completionHandler(nil, CocoaError(.fileReadUnknown))
        }
        return Progress()
    }
}

private final class MemorySequence: @unchecked Sendable {
    private let lock = NSLock()
    private let values: [Int]
    private var index = 0

    init(_ values: [Int]) {
        self.values = values
    }

    func next() -> Int {
        lock.withLock {
            let value = values[min(index, values.count - 1)]
            if index + 1 < values.count { index += 1 }
            return value
        }
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false
    var value: Bool { lock.withLock { flag } }
    func set() { lock.withLock { flag = true } }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var _value = 0
    var value: Int { lock.withLock { _value } }
    func increment() { lock.withLock { _value += 1 } }
}

private final class CountingClipboard: Clipboard {
    nonisolated let counter = LockedCounter()
    nonisolated var writes: Int { counter.value }
    var onWrite: (() -> Void)?

    func readText() -> String? { nil }
    func writeText(_ text: String) {
        onWrite?()
        counter.increment()
    }
    func readImage() -> Data? { nil }
    func writeImage(_ data: Data) -> Bool { false }
}
