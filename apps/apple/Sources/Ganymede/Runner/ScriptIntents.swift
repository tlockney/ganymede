import AppIntents
#if os(macOS)
import AppKit
#endif
import CryptoKit
import DeviceBridge
import Foundation
import UniformTypeIdentifiers

// "Run Script on Device" for Shortcuts (#434, #446, ganymede-device phase 4.4;
// a spike, off by default): runs a recent notebook or a TypeScript, JavaScript
// or notebook file in the headless runner (#433), with no window and no kernel.
// The Shortcut's text, link and files are `device.input`; what the script hands
// to `device.output()` comes back as a structured `RunScriptOutput` carrying
// text, a typed URL, and files (`[IntentFile]`). Runs on the Mac, iPad and
// iPhone, where a kernel can't outlive a suspended app.

/// A recent notebook file, by its standardized path, on macOS and iOS (#446).
struct ScriptNotebookEntity: AppEntity, Equatable {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Recent Notebook"
    static let defaultQuery = ScriptNotebookQuery()

    /// The notebook's standardized file path.
    let id: String

    init(url: URL) {
        id = url.standardizedFileURL.path
    }

    init(id: String) {
        self.id = id
    }

    var url: URL { URL(fileURLWithPath: id) }

    var displayRepresentation: DisplayRepresentation {
        #if os(macOS)
        let subtitle = (url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath
        #else
        let subtitle = url.deletingLastPathComponent().lastPathComponent
        #endif
        return DisplayRepresentation(
            title: "\(url.lastPathComponent)",
            subtitle: subtitle.isEmpty ? nil : "\(subtitle)"
        )
    }
}

/// Recent notebooks on this device, for "Run Script on Device" on macOS and iOS (#446).
struct ScriptNotebookQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [ScriptNotebookEntity] {
        await ScriptNotebooks.entities(for: identifiers)
    }

    func suggestedEntities() async throws -> [ScriptNotebookEntity] {
        await ScriptNotebooks.recent()
    }

    func entities(matching string: String) async throws -> [ScriptNotebookEntity] {
        let all = await ScriptNotebooks.recent()
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return all }
        return all.filter { $0.url.lastPathComponent.localizedStandardContains(trimmed) }
    }
}

/// Cross-platform store and resolver for recent notebooks surfaced to Shortcuts (#446).
/// On macOS, reads `NSDocumentController.shared.recentDocumentURLs` (maintained by
/// `Recents.shared`, or `RecentNotebookStore.shared` under `UITestHarness`). On iOS,
/// shares `RecentNotebookStore` (updated by `SpotlightSettings.sync(recents:)` and
/// `ContentView.showNotebook(apiPath:)`) so both Notebook Intents and "Run Script on
/// Device" read the same persisted recents store, including on a cold headless launch (#1033).
@MainActor
enum ScriptNotebooks {
    /// Unified `UserDefaults` key shared with `RecentNotebookStore` (#1033).
    static let defaultsKey = RecentNotebookStore.defaultsKey

    /// Returns the shared `RecentNotebookStore` for the app's live defaults, or an
    /// isolated store backed by `defaults` so unit tests stay isolated from
    /// simulator/app defaults (#1033).
    static func recentStore(defaults: UserDefaults) -> RecentNotebookStore {
        defaults === UITestHarness.defaults ? RecentNotebookStore.shared : RecentNotebookStore(defaults: defaults)
    }

    /// Persists recent `.ipynb` notebook URLs in recency order, symlink-deduplicated
    /// and capped via `RecentNotebookStore`.
    static func save(_ urls: [URL], defaults: UserDefaults = UITestHarness.defaults) {
        recentStore(defaults: defaults).replace(with: urls)
    }

    /// Loads persisted recent notebook URLs from `defaults` (migrating any legacy
    /// `ganymede.runner.recentNotebooks` key on first read).
    static func load(defaults: UserDefaults = UITestHarness.defaults) -> [URL] {
        recentStore(defaults: defaults).urls
    }

    /// Platform default recent notebook URLs before existence filtering.
    static func defaultRecents() -> [URL] {
        #if os(macOS)
        if UITestHarness.isActive {
            return RecentNotebookStore.shared.urls
        }
        return NSDocumentController.shared.recentDocumentURLs
        #else
        return RecentNotebookStore.shared.urls
        #endif
    }

    /// Existing recent `.ipynb` notebooks in recency order, deduplicated.
    static func recent() -> [ScriptNotebookEntity] {
        let urls = RunScriptIntent.environment.recentNotebooks()
        return withFolderAccess(defaults: RunScriptIntent.environment.defaults()) {
            var seen = Set<String>()
            return urls.compactMap { url -> ScriptNotebookEntity? in
                guard url.isFileURL, url.pathExtension.lowercased() == "ipynb" else { return nil }
                let entity = ScriptNotebookEntity(url: url)
                let key = AppURL.resolvedURL(entity.url).path
                guard seen.insert(key).inserted else { return nil }
                guard FileManager.default.fileExists(atPath: entity.id) else { return nil }
                return entity
            }
        }
    }

    /// Resolves entity identifiers to existing `.ipynb` notebooks, preserving order.
    static func entities(for identifiers: [String]) -> [ScriptNotebookEntity] {
        withFolderAccess(defaults: RunScriptIntent.environment.defaults()) {
            var seen = Set<String>()
            return identifiers.compactMap { raw -> ScriptNotebookEntity? in
                let url = URL(fileURLWithPath: raw).standardizedFileURL
                guard url.pathExtension.lowercased() == "ipynb" else { return nil }
                let path = url.path
                let key = AppURL.resolvedURL(url).path
                guard seen.insert(key).inserted else { return nil }
                guard FileManager.default.fileExists(atPath: path) else { return nil }
                return ScriptNotebookEntity(id: path)
            }
        }
    }

    /// Returns the shared `LinkFolderStore` for the app's live defaults, or an
    /// isolated store backed by `defaults` so unit tests stay isolated from
    /// simulator defaults (#446).
    static func linkFolderStore(defaults: UserDefaults) -> LinkFolderStore {
        defaults === UITestHarness.defaults ? LinkFolderStore.shared : LinkFolderStore(defaults: defaults)
    }

    /// Reads `url`'s bytes, activating any needed security-scoped folder access on iOS.
    static func readData(at url: URL, defaults: UserDefaults = UITestHarness.defaults) throws -> Data {
        try withFolderAccess(defaults: defaults) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return try Data(contentsOf: url)
        }
    }

    /// Persisted security-scoped folder bookmarks for iOS multi-root mounts
    /// (`MountedFolderStore`), falling back to legacy `rootFolderBookmark`
    /// only before first-launch migration has written `mountedFolderBookmarks`
    /// (#446, #465).
    static func mountedFolderBookmarks(defaults: UserDefaults) -> [Data] {
        if defaults.object(forKey: MountedFolderStore.defaultsKey) != nil {
            return MountedFolderStore(defaults: defaults).load().map(\.bookmark)
        }
        if let legacy = defaults.data(forKey: MountedFolderStore.legacyBookmarkKey) {
            return [legacy]
        }
        return []
    }

    /// Resolves every persisted mounted-folder bookmark in `defaults`, skipping
    /// corrupt or temporarily offline entries without throwing (#446, #465).
    static func resolvedMountedFolders(defaults: UserDefaults) -> [URL] {
        mountedFolderBookmarks(defaults: defaults).compactMap { bookmark in
            var stale = false
            return try? URL(resolvingBookmarkData: bookmark, bookmarkDataIsStale: &stale)
        }
    }

    /// Activates security-scoped access for every resolved mounted folder in
    /// `defaults` for the duration of `body` (sync), stopping access in `defer`
    /// (#446, #465).
    static func withMountedFolderAccess<T>(
        defaults: UserDefaults,
        startAccess: (URL) -> Bool = { $0.startAccessingSecurityScopedResource() },
        stopAccess: (URL) -> Void = { $0.stopAccessingSecurityScopedResource() },
        _ body: () throws -> T
    ) rethrows -> T {
        var accessed: [URL] = []
        for folder in resolvedMountedFolders(defaults: defaults) {
            if startAccess(folder) {
                accessed.append(folder)
            }
        }
        defer {
            for folder in accessed.reversed() {
                stopAccess(folder)
            }
        }
        return try body()
    }

    /// Async counterpart to `withMountedFolderAccess(defaults:_:)`, keeping
    /// security-scoped access active across suspension points (#446, #465).
    static func withMountedFolderAccess<T>(
        defaults: UserDefaults,
        startAccess: (URL) -> Bool = { $0.startAccessingSecurityScopedResource() },
        stopAccess: (URL) -> Void = { $0.stopAccessingSecurityScopedResource() },
        _ body: () async throws -> T
    ) async rethrows -> T {
        var accessed: [URL] = []
        for folder in resolvedMountedFolders(defaults: defaults) {
            if startAccess(folder) {
                accessed.append(folder)
            }
        }
        defer {
            for folder in accessed.reversed() {
                stopAccess(folder)
            }
        }
        return try await body()
    }

    /// Activates security-scoped access to `url` (when given), every persisted
    /// iOS mounted folder, and granted link folders for the duration of an
    /// async run, so `FileStamp.of` checks inside `PermissionLedger` /
    /// `FolderGrants` can `stat()` the notebook throughout execution (#446, #465).
    static func withFolderAccess<T>(
        url: URL? = nil,
        defaults: UserDefaults,
        _ body: () async throws -> T
    ) async rethrows -> T {
        let scopedURL = url?.startAccessingSecurityScopedResource() ?? false
        defer { if scopedURL { url?.stopAccessingSecurityScopedResource() } }
        #if os(iOS)
        return try await withMountedFolderAccess(defaults: defaults) {
            try await linkFolderStore(defaults: defaults).withAccess { _ in
                try await body()
            }
        }
        #else
        return try await body()
        #endif
    }

    /// Activates security-scoped access to every persisted iOS mounted folder
    /// and granted link folders for the duration of `body` (no-op on macOS).
    private static func withFolderAccess<T>(defaults: UserDefaults, _ body: () throws -> T) rethrows -> T {
        #if os(iOS)
        return try withMountedFolderAccess(defaults: defaults) {
            try linkFolderStore(defaults: defaults).withAccess { _ in
                try body()
            }
        }
        #else
        return try body()
        #endif
    }
}

/// What "Run Script on Device" returns to Shortcuts (#446): text, a typed URL,
/// and any files from `device.output()`, or the script's return value as text
/// when `device.output()` was not called.
struct RunScriptOutput: TransientAppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Script Output"

    @Property(title: "Text")
    var text: String?
    @Property(title: "URL")
    var url: URL?
    @Property(title: "Files")
    var files: [IntentFile]

    init() {
        files = []
    }

    init(text: String? = nil, url: URL? = nil, files: [IntentFile] = []) {
        self.init()
        self.text = text
        self.url = url
        self.files = files
    }

    /// Summary text shown when Shortcuts uses the output directly as text.
    var summaryText: String {
        text
            ?? url?.absoluteString
            ?? (files.isEmpty ? "" : files.map(\.filename).joined(separator: ", "))
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(summaryText)")
    }

    /// Builds the Shortcuts output from a run's result, or throws if the run failed.
    static func from(_ result: ScriptResult) throws -> RunScriptOutput {
        if let error = result.error { throw RunScriptError.failed(error) }
        if let output = result.output {
            return RunScriptOutput(
                text: output.text,
                url: output.url,
                files: output.files.map(Self.intentFile)
            )
        }
        return RunScriptOutput(text: result.value, url: nil, files: [])
    }

    /// Wraps a `RunFile` as an `IntentFile` with a resolved `UTType` and filename.
    static func intentFile(_ file: RunFile) -> IntentFile {
        IntentFile(data: file.data, filename: file.name, type: contentType(mimeType: file.type, filename: file.name))
    }

    /// Resolves a non-dynamic `UTType` from MIME type first, then filename
    /// extension, falling back to `.data`.
    static func contentType(mimeType: String, filename: String) -> UTType {
        if !mimeType.isEmpty, let type = UTType(mimeType: mimeType), !type.isDynamic {
            return type
        }
        let ext = (filename as NSString).pathExtension
        if !ext.isEmpty, let type = UTType(filenameExtension: ext), !type.isDynamic {
            return type
        }
        return .data
    }
}

struct RunScriptIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Script on Device"
    static let description = IntentDescription(
        """
        Runs a recent notebook, or a TypeScript, JavaScript or notebook file, on this device with no window, \
        and returns what it hands to device.output() (text, URL and files). Experimental: turn it on in Settings › Device.
        """
    )

    /// The Settings switch; off by default while the runner is a spike.
    static let enabledKey = "ganymede.runner.shortcuts"

    /// Dependencies supplied by the running app (`Environment.live`), or
    /// replaced in unit tests so `perform()` and `ScriptNotebookQuery` can
    /// execute directly without touching real defaults or system bridges.
    struct Environment {
        var defaults: @MainActor () -> UserDefaults
        var engine: @MainActor () -> String?
        var bridge: @MainActor () -> DeviceBridge
        var recentNotebooks: @MainActor () -> [URL]
        var withFileAccess: @MainActor (URL?, UserDefaults, () async throws -> RunScriptOutput) async throws -> RunScriptOutput

        @MainActor static let live = Self(
            defaults: { UITestHarness.defaults },
            engine: { ScriptRunner.bundledEngine() },
            bridge: { RunScriptIntent.bridge },
            recentNotebooks: { ScriptNotebooks.defaultRecents() },
            withFileAccess: { url, defaults, body in
                try await ScriptNotebooks.withFolderAccess(url: url, defaults: defaults, body)
            }
        )
    }

    @MainActor static var environment = Environment.live

    @Parameter(title: "Notebook", description: "A recent notebook to run.")
    var notebook: ScriptNotebookEntity?
    @Parameter(
        title: "Script",
        description: "A .ts, .js or .ipynb file to run.",
        supportedContentTypes: RunScriptIntent.scriptTypes
    )
    var script: IntentFile?
    @Parameter(title: "Text", description: "device.input.text")
    var text: String?
    @Parameter(title: "Link", description: "device.input.url")
    var link: URL?
    @Parameter(title: "Files", description: "device.input.files")
    var files: [IntentFile]?
    @Parameter(title: "Time Limit (seconds)", default: 30, inclusiveRange: (1, 60))
    var timeLimit: Int

    static var parameterSummary: some ParameterSummary {
        When(\.$script, .hasAnyValue) {
            Summary("Run \(\.$script)") {
                \.$notebook
                \.$text
                \.$link
                \.$files
                \.$timeLimit
            }
        } otherwise: {
            Summary("Run \(\.$notebook)") {
                \.$script
                \.$text
                \.$link
                \.$files
                \.$timeLimit
            }
        }
    }

    /// Any file: a `.ts` file's type is MPEG transport stream on Apple's
    /// systems, so the extension decides (`source(data:filename:)`).
    static let scriptTypes: [UTType] = [.data]

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<RunScriptOutput> {
        let defaults = Self.environment.defaults()
        guard defaults.bool(forKey: Self.enabledKey) else { throw RunScriptError.off }
        guard let engine = Self.environment.engine() else { throw RunScriptError.failed("the runner isn't in this build") }
        let targetURL: URL? = if let script { script.fileURL } else { notebook?.url }
        let output = try await Self.environment.withFileAccess(targetURL, defaults) {
            // Security-scoped access to the target URL, saved root folder, and
            // granted link folders is already active inside `withFileAccess`.
            let target = try Self.resolveTarget(
                notebook: notebook,
                script: script,
                defaults: defaults,
                readNotebook: { try Data(contentsOf: $0) }
            )
            let source = try Self.source(data: target.data, filename: target.filename)
            let input = Self.input(text: text, link: link, files: (files ?? []).map { ($0.filename, $0.type, $0.data) })
            let runner = ScriptRunner(
                bridge: Self.environment.bridge(),
                notebook: Self.notebookPath(url: target.url, data: target.data),
                input: input,
                timeLimit: TimeInterval(timeLimit),
                engine: engine
            )
            let result = await runner.run(source)
            return try RunScriptOutput.from(result)
        }
        return .result(value: output)
    }

    /// The bridge runs get: every namespace a notebook's kernel has, with
    /// no prompter, so a permissioned call needs a kept "always".
    @MainActor static let bridge = KernelHost.systemBridge(folders: FolderGrants())

    /// Resolved script payload and optional file location.
    struct Target: Equatable {
        let data: Data
        let filename: String
        let url: URL?
    }

    /// Picks the script file when supplied (matching `parameterSummary`), else
    /// loads the picked recent notebook; throws `missingScript` if neither is set.
    /// Pass `readNotebook` when security-scoped access is already held to avoid
    /// resolving folder bookmarks a second time.
    @MainActor
    static func resolveTarget(
        notebook: ScriptNotebookEntity?,
        script: IntentFile?,
        defaults: UserDefaults = UITestHarness.defaults,
        readNotebook: ((URL) throws -> Data)? = nil
    ) throws -> Target {
        if let script {
            return Target(data: script.data, filename: script.filename, url: script.fileURL)
        }
        if let notebook {
            do {
                let data = try readNotebook?(notebook.url)
                    ?? ScriptNotebooks.readData(at: notebook.url, defaults: defaults)
                return Target(data: data, filename: notebook.url.lastPathComponent, url: notebook.url)
            } catch {
                throw RunScriptError.failed("couldn't read \(notebook.url.lastPathComponent): \(error.localizedDescription)")
            }
        }
        throw RunScriptError.missingScript
    }

    /// What to run, by the file's extension.
    static func source(data: Data, filename: String) throws -> ScriptSource {
        switch (filename as NSString).pathExtension.lowercased() {
        case "ipynb": return try .notebook(data)
        case let ext:
            guard let text = String(data: data, encoding: .utf8) else { throw RunScriptError.failed("\(filename) isn't UTF-8 text") }
            return .script(text, language: ext == "js" || ext == "mjs" ? "javascript" : "typescript")
        }
    }

    static func input(text: String?, link: URL?, files: [(name: String, type: UTType?, data: Data)]) -> RunInput {
        RunInput(
            text: text,
            url: link,
            files: files.map { RunFile(name: $0.name, type: $0.type?.preferredMIMEType ?? "", data: $0.data) }
        )
    }

    /// The path that keys the ledger, folders, widgets and secrets: the file's
    /// standardized path when it has a location, or a deterministic SHA-256
    /// content-hash key (`shortcuts/<sha256>`) when Shortcuts passed a copy
    /// with no location (#446), so two copies with the same name and different
    /// bytes never collide.
    static func notebookPath(url: URL?, data: Data) -> String {
        if let url { return url.standardizedFileURL.path }
        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        return "shortcuts/\(digest)"
    }
}

enum RunScriptError: Error, CustomLocalizedStringResourceConvertible, Equatable {
    case off
    case missingScript
    case failed(String)

    var localizedStringResource: LocalizedStringResource {
        switch self {
        case .off: "Running scripts from Shortcuts is off. Turn it on in Ganymede's Settings › Device."
        case .missingScript: "Choose a recent notebook or pass a script file to run."
        case let .failed(why): "The script failed: \(why)"
        }
    }
}
