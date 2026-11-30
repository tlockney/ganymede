import AppIntents
import Foundation
import UniformTypeIdentifiers
#if os(macOS)
import AppKit
#endif

// Shortcuts and Siri actions for notebooks (#301, #302, #1002), on
// `NotebookActions` against the app's in-process server on Mac, iPad and
// iPhone. On iOS an in-app kernel dies ~30 seconds after suspension, so run
// and kernel-control intents transition to the foreground when running on
// this device and stay in the background when a remote kernel server runs
// the notebook's kernel.

// MARK: Entities

/// A notebook file, by its path.
struct NotebookEntity: AppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Notebook"
    static let defaultQuery = NotebookQuery()

    /// The file's path.
    let id: String

    init(url: URL) {
        id = url.standardizedFileURL.path
    }

    init(id: String) {
        self.id = id
    }

    var url: URL { URL(fileURLWithPath: id) }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(
            title: "\(url.lastPathComponent)",
            subtitle: "\((url.deletingLastPathComponent().path as NSString).abbreviatingWithTildeInPath)"
        )
    }
}

/// Recent notebooks, and those in the app's notebook folder(s) and subfolders.
struct NotebookQuery: EntityStringQuery {
    @MainActor
    func entities(for identifiers: [String]) async throws -> [NotebookEntity] {
        let (_, scope) = IntentServer.environment.acquireSearchRoots()
        defer { scope.end() }
        return identifiers
            .filter { IntentServer.isAvailableFile(URL(fileURLWithPath: $0)) }
            .map(NotebookEntity.init(id:))
    }

    func suggestedEntities() async throws -> [NotebookEntity] {
        await NotebookFinder.all()
    }

    func entities(matching string: String) async throws -> [NotebookEntity] {
        await NotebookFinder.all().filter { $0.url.lastPathComponent.localizedStandardContains(string) }
    }
}

/// Persists recent local notebook file URLs in `UserDefaults` on iPad and
/// iPhone (and under `UITestHarness` on macOS) so Shortcuts (`NotebookFinder`
/// and `ScriptNotebooks`) can offer recently opened notebooks even on a cold
/// launch before any WebView loads (#1002, #1033).
@MainActor
final class RecentNotebookStore {
    static let shared = RecentNotebookStore()
    static let defaultsKey = "iosRecentNotebookPaths"
    /// Legacy `UserDefaults` key previously written by `ScriptNotebooks` (#994);
    /// migrated once into `defaultsKey` and removed so only one key persists (#1033).
    static let legacyDefaultsKey = "ganymede.runner.recentNotebooks"
    static let maxEntries = 50

    private let defaults: UserDefaults
    private(set) var urls: [URL]

    init(defaults: UserDefaults = UITestHarness.defaults) {
        self.defaults = defaults
        urls = Self.loadAndMigrate(from: defaults)
    }

    private static func loadAndMigrate(from defaults: UserDefaults) -> [URL] {
        if defaults.object(forKey: Self.defaultsKey) != nil {
            if defaults.object(forKey: Self.legacyDefaultsKey) != nil {
                defaults.removeObject(forKey: Self.legacyDefaultsKey)
            }
            let stored = defaults.stringArray(forKey: Self.defaultsKey) ?? []
            return Self.normalize(stored.map { URL(fileURLWithPath: $0) })
        }
        if defaults.object(forKey: Self.legacyDefaultsKey) != nil {
            let legacy = defaults.stringArray(forKey: Self.legacyDefaultsKey) ?? []
            let migrated = Self.normalize(legacy.map { URL(fileURLWithPath: $0) })
            defaults.set(migrated.map(\.path), forKey: Self.defaultsKey)
            defaults.removeObject(forKey: Self.legacyDefaultsKey)
            return migrated
        }
        return []
    }

    /// Replaces the stored recents list with `urls` (most recent first),
    /// keeping only `.ipynb` file URLs, deduplicated and capped at `maxEntries`.
    func replace(with urls: [URL]) {
        let cleaned = Self.normalize(urls)
        let hasCanonical = defaults.object(forKey: Self.defaultsKey) != nil
        let hasLegacy = defaults.object(forKey: Self.legacyDefaultsKey) != nil
        guard cleaned != self.urls || !hasCanonical || hasLegacy else { return }
        self.urls = cleaned
        defaults.set(cleaned.map(\.path), forKey: Self.defaultsKey)
        if hasLegacy {
            defaults.removeObject(forKey: Self.legacyDefaultsKey)
        }
    }

    /// Inserts `url` at the front of the recent notebooks list.
    func note(_ url: URL) {
        guard url.isFileURL, url.pathExtension.lowercased() == "ipynb" else { return }
        replace(with: [url] + urls)
    }

    func clear() {
        replace(with: [])
    }

    static func normalize(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        for url in urls where url.isFileURL && url.pathExtension.lowercased() == "ipynb" {
            let standardized = url.standardizedFileURL
            let key = AppURL.resolvedURL(standardized).path
            guard seen.insert(key).inserted else { continue }
            result.append(standardized)
            if result.count >= maxEntries { break }
        }
        return result
    }
}

enum NotebookFinder {
    /// How many folder entries to look at across the searched folders.
    static let limit = 5000

    /// The last walk, reused for a few seconds: Shortcuts asks again on
    /// every keystroke of a search.
    @MainActor private static var cached: (at: ContinuousClock.Instant, roots: [String], found: [URL])?

    /// Deduplicates `folders` in priority order by resolved path.
    static func uniqueRoots(_ folders: [URL]) -> [URL] {
        var seen = Set<String>()
        return folders.filter { seen.insert(AppURL.resolvedURL($0).path).inserted }
    }

    @MainActor
    static func all() async -> [NotebookEntity] {
        let (rawRoots, scope) = IntentServer.environment.acquireSearchRoots()
        defer { scope.end() }
        let roots = uniqueRoots(rawRoots)
        let rootKeys = roots.map { AppURL.resolvedURL($0).path }
        let recents = IntentServer.environment.recentNotebooks()
            .filter { $0.pathExtension.lowercased() == "ipynb" && IntentServer.isAvailableFile($0) }
        let walk = IntentServer.environment.walkNotebooks
        let found: [URL]
        if let cached, cached.roots == rootKeys, ContinuousClock.now - cached.at < .seconds(10) {
            found = cached.found
        } else {
            found = await Task.detached(priority: .userInitiated) { walk(roots) }.value
            cached = (ContinuousClock.now, rootKeys, found)
        }
        var seen = Set<String>()
        return (recents + found)
            .map(NotebookEntity.init(url:))
            .filter { seen.insert(AppURL.resolvedURL($0.url).path).inserted }
    }

    @MainActor
    static func clearCache() {
        cached = nil
    }

    /// Notebooks under `folder`, skipping hidden files and packages.
    static func notebooks(under folder: URL) -> [URL] {
        notebooks(under: [folder])
    }

    /// Notebooks under `folders`, skipping hidden files and packages, bounded
    /// by `limit` total directory entries and deduplicated by resolved path.
    static func notebooks(under folders: [URL]) -> [URL] {
        var found: [URL] = []
        var seen = Set<String>()
        var looked = 0
        for folder in uniqueRoots(folders) {
            if looked >= limit { break }
            guard let walk = FileManager.default.enumerator(
                at: folder, includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            ) else { continue }
            while let url = walk.nextObject() as? URL, looked < limit {
                looked += 1
                if url.pathExtension.lowercased() == "ipynb",
                   seen.insert(AppURL.resolvedURL(url).path).inserted {
                    found.append(url)
                }
            }
        }
        return found.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}

/// One output of a cell, for the next action: text, an image or JSON.
struct CellOutputEntity: TransientAppEntity {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Cell Output"

    @Property(title: "Cell")
    var cell: String
    @Property(title: "Kind")
    var kind: String
    @Property(title: "Text")
    var text: String?
    @Property(title: "JSON")
    var json: String?
    @Property(title: "Image")
    var image: IntentFile?

    init() {}

    /// `index` is the output's place in its cell, which names its image.
    init(_ output: CellOutput, cell: String, index: Int = 0) {
        self.init()
        self.cell = cell
        kind = output.kind.rawValue
        text = output.text
        json = output.json
        if let picture = output.image {
            let type = UTType(mimeType: picture.type)
            let name = "\(cell)-\(index + 1).\(type?.preferredFilenameExtension ?? "png")"
            image = IntentFile(data: picture.data, filename: name, type: type)
        }
    }

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(text ?? json ?? kind)")
    }

    /// Every output of `cells`, in order.
    static func of(_ cells: [NotebookCell]) -> [CellOutputEntity] {
        cells.flatMap { cell in
            cell.outputs.enumerated().map { CellOutputEntity($1, cell: cell.id, index: $0) }
        }
    }
}

extension NotebookActions.KernelAction: AppEnum {
    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Kernel Action"
    static let caseDisplayRepresentations: [NotebookActions.KernelAction: DisplayRepresentation] = [
        .start: "Start",
        .interrupt: "Interrupt",
        .restart: "Restart",
        .shutdown: "Shut Down",
    ]
}

extension NotebookActionError: CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource {
        "\(errorDescription ?? "The notebook action failed.")"
    }
}

extension AppURLError: CustomLocalizedStringResourceConvertible {
    var localizedStringResource: LocalizedStringResource {
        "\(errorDescription ?? "The action was cancelled.")"
    }
}

// MARK: Platform execution & confirmation policies

/// Decides when a Shortcuts run or kernel-control intent must bring Ganymede
/// to the foreground (#1002, #301).
enum IntentExecutionPolicy {
    /// On macOS, intents always run in the background (with an offscreen host
    /// window for the in-app kernels). On iOS, an in-app kernel dies ~30s after
    /// suspension, so running on-device requires the foreground; when a remote
    /// kernel server is configured, remote kernels can run in the background
    /// while notebooks explicitly targeting an in-app kernel (`cdp-browser` or
    /// `python`) still require the foreground.
    static func requiresForeground(
        isIOS: Bool,
        hasRemoteKernelServer: Bool,
        kernelName: String? = nil
    ) -> Bool {
        guard isIOS else { return false }
        if !hasRemoteKernelServer { return true }
        return AppKernels.isInAppKernel(kernelName)
    }

    /// Reads `metadata.kernelspec.name` from a local notebook file, if readable.
    static func kernelName(in url: URL) -> String? {
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let metadata = json["metadata"] as? [String: Any],
              let kernelspec = metadata["kernelspec"] as? [String: Any],
              let name = kernelspec["name"] as? String, !name.isEmpty
        else { return nil }
        return name
    }
}

/// Prompt details shown before a Shortcuts action runs a notebook on iOS (#1002).
struct RunConfirmationPrompt: Equatable, Sendable {
    var title: String
    var dialogText: String

    init(url: URL, cell: String?, params: String?) {
        let name = url.lastPathComponent
        let what = cell.map { "the cell “\($0)” of" } ?? "every code cell of"
        title = "Run “\(name)” from a Shortcut?"
        var parts = ["Run “\(name)” from a Shortcut? A Shortcut asked Ganymede to run \(what) this notebook."]
        if let params {
            parts.append("With parameters \(params), in a new kernel.")
        }
        parts.append("The Shortcut gets its output. Run it only if you trust the Shortcut.")
        dialogText = parts.joined(separator: " ")
    }
}

/// The person's answer to `IntentRunConfirmation`.
enum RunConfirmationChoice: Equatable, Sendable {
    case runOnce
    case alwaysAllow
    case cancel
}

/// First-run confirmation and `URLRunPermissions` storage for Shortcuts run
/// intents on iPad and iPhone (#1002, matching Mac's `#584` and `#586` rules).
@MainActor
enum IntentRunConfirmation {
    static func confirm(
        _ url: URL,
        cell: String?,
        params: String?,
        permissions: URLRunPermissions? = nil,
        ask: @MainActor (RunConfirmationPrompt) async throws -> RunConfirmationChoice
    ) async throws {
        let permissions = permissions ?? .shared
        let withParameters = params != nil
        if permissions.allows(url, sendingTo: AppURL.shortcutsDestination, withParameters: withParameters) {
            return
        }
        // Snapshot the file stamp before prompting so a file swapped while
        // the confirmation is shown never keeps "Always Allow" (#584).
        let seen = permissions.currentStamp(url)
        let prompt = RunConfirmationPrompt(url: url, cell: cell, params: params)
        switch try await ask(prompt) {
        case .runOnce:
            return
        case .alwaysAllow:
            // Never persist an unstamped "Always Allow" for a missing or
            // unreadable file: a later edit would be accepted as TOFU (#584).
            if let seen {
                permissions.allowUnlessChanged(
                    url, sendingTo: AppURL.shortcutsDestination, withParameters: withParameters, since: seen
                )
            }
        case .cancel:
            throw AppURLError.cancelled
        }
    }
}

// MARK: IntentServer

/// The app's server, ready, and API paths on it.
@MainActor
enum IntentServer {
    typealias AskConfirmation = @MainActor (RunConfirmationPrompt) async throws -> RunConfirmationChoice
    typealias ForegroundTransition = @MainActor () async throws -> Bool

    /// Dependencies supplied by the running app (`Environment.live`), or
    /// replaced in unit tests so intents can execute `.perform()` directly.
    struct Environment {
        var actions: @MainActor () async throws -> NotebookActions
        var serverRootFolder: @MainActor () -> URL
        /// Non-nil on multi-root iOS servers (#465), translating local URLs to
        /// and from virtual `<mount>/<rel>` API paths across all mounted folders.
        var mountTable: @MainActor () -> MountTable? = { nil }
        var acquireSearchRoots: @MainActor () -> (roots: [URL], scope: ScopedAccess)
        var recentNotebooks: @MainActor () -> [URL]
        var open: @MainActor (URL) -> Void
        var confirmRun: @MainActor (URL, String?, String?, AskConfirmation) async throws -> Void
        var isIOS: Bool
        var hasRemoteKernelServer: @MainActor () -> Bool
        var continueInForeground: @MainActor (IntentDialog, Bool, ForegroundTransition) async throws -> Void
        var isUbiquitous: @Sendable (URL) -> Bool = { LinkFolders.isUbiquitousItem($0) }
        var walkNotebooks: @Sendable ([URL]) -> [URL] = { NotebookFinder.notebooks(under: $0) }
    }

    #if !GANYMEDE_TESTS
    static var environment = Environment.live
    #else
    static var environment = Environment.unconfigured
    #endif

    static func actions() async throws -> NotebookActions {
        try await environment.actions()
    }

    static func path(_ url: URL) throws -> String {
        if let mounts = environment.mountTable() {
            guard let path = mounts.virtualPath(for: url) else {
                throw NotebookActionError.outsideServer(url.path)
            }
            return path
        }
        guard let path = NotebookActions.apiPath(for: url, root: environment.serverRootFolder()) else {
            throw NotebookActionError.outsideServer(url.path)
        }
        return path
    }

    static func url(_ path: String) -> URL {
        if let mounts = environment.mountTable(), let resolved = mounts.fileURL(for: path) {
            return resolved
        }
        return environment.serverRootFolder().appendingPathComponent(path)
    }

    /// The folder a Shortcuts folder parameter names.
    static func folder(_ file: IntentFile) throws -> URL {
        guard let url = file.fileURL else { throw NotebookActionError.notAFolder(file.filename) }
        return url
    }

    /// Starts security-scoped access on `url` if the system gave us a scoped
    /// bookmark URL (e.g. from Shortcuts' folder picker on iOS); always pair
    /// with `defer { scope.end() }`.
    static func acquireFileScope(_ url: URL) -> ScopedAccess {
        url.startAccessingSecurityScopedResource() ? ScopedAccess([url]) : .empty
    }

    /// Whether `url` exists on disk, or on iOS is an evicted iCloud Drive
    /// placeholder (`.<name>.icloud`) that `LinkOpener` can start downloading.
    static func isAvailableFile(_ url: URL) -> Bool {
        if FileManager.default.fileExists(atPath: url.path) { return true }
        guard environment.isIOS else { return false }
        return LinkFolders.isICloudPlaceholder(of: url, isUbiquitous: environment.isUbiquitous)
    }

    /// Checks that `url` exists on disk (or is an iCloud Drive placeholder on
    /// iOS so `LinkOpener` can start downloading it), holding security-scoped
    /// access to granted folders across the check.
    static func ensureReadableFileExists(at url: URL) throws {
        let (_, scope) = environment.acquireSearchRoots()
        defer { scope.end() }
        guard isAvailableFile(url) else {
            throw NotebookActionError.notFound(url.path)
        }
    }

    /// Opens `url` in a window and brings the app forward.
    static func open(_ url: URL) {
        environment.open(url)
    }

    static func confirmRun<I: AppIntent>(
        _ url: URL, cell: String?, params: String?, using intent: I
    ) async throws {
        try await environment.confirmRun(url, cell, params) { prompt in
            let runOnce = IntentChoiceOption(title: "Run Once")
            let alwaysAllow = IntentChoiceOption(title: "Always Allow")
            do {
                let choice = try await intent.requestChoice(
                    between: [runOnce, alwaysAllow, .cancel],
                    dialog: IntentDialog("\(prompt.dialogText)")
                )
                if choice == alwaysAllow { return .alwaysAllow }
                if choice == runOnce { return .runOnce }
                return .cancel
            } catch {
                return .cancel
            }
        }
    }

    /// Transitions the app to the foreground if needed (on iOS) before an
    /// on-device kernel run or kernel-control action (#1002).
    static func prepareRunExecution<I: AppIntent>(
        for url: URL,
        action: NotebookActions.KernelAction? = nil,
        using intent: I
    ) async throws {
        let hasRemote = environment.hasRemoteKernelServer()
        let kernelName = hasRemote ? IntentExecutionPolicy.kernelName(in: url) : nil
        guard IntentExecutionPolicy.requiresForeground(
            isIOS: environment.isIOS,
            hasRemoteKernelServer: hasRemote,
            kernelName: kernelName
        ) else {
            return
        }
        let dialog: IntentDialog = switch action {
        case .start:
            "Opening Ganymede to start the kernel of “\(url.lastPathComponent)”…"
        case .interrupt:
            "Opening Ganymede to interrupt the kernel of “\(url.lastPathComponent)”…"
        case .restart:
            "Opening Ganymede to restart the kernel of “\(url.lastPathComponent)”…"
        case .shutdown:
            "Opening Ganymede to shut down the kernel of “\(url.lastPathComponent)”…"
        case nil:
            "Opening Ganymede to run “\(url.lastPathComponent)”…"
        }
        try await continueInForeground(
            using: intent,
            dialog: dialog,
            required: true
        )
    }

    static func continueInForeground<I: AppIntent>(
        using intent: I, dialog: IntentDialog, required: Bool
    ) async throws {
        try await environment.continueInForeground(dialog, required) {
            let mode = intent.systemContext.currentMode
            guard mode == .background else { return true }
            guard mode.canContinueInForeground else { return false }
            try await intent.continueInForeground(dialog, alwaysConfirm: false)
            return true
        }
    }
}

extension IntentServer.Environment {
    #if !GANYMEDE_TESTS
    #if os(macOS)
    @MainActor
    static let live = Self(
        actions: { NotebookActions(server: try await AppModel.shared.readyServer()) },
        serverRootFolder: { AppModel.shared.serverRootFolder },
        acquireSearchRoots: { ([AppModel.shared.root], .empty) },
        recentNotebooks: { Recents.shared.urls.filter { $0.pathExtension.lowercased() == "ipynb" } },
        open: { url in
            NSApp.activate()
            AppModel.shared.openRequests.add([url])
        },
        confirmRun: { url, cell, params, _ in
            try AppURLHandler.confirmRun(
                url, cell: cell, params: params, sendingTo: AppURL.shortcutsDestination, from: .shortcut
            )
        },
        isIOS: false,
        hasRemoteKernelServer: { AppModel.shared.kernelRemote != nil },
        continueInForeground: { _, _, _ in }
    )
    #else
    @MainActor
    static let live = Self(
        actions: { NotebookActions(server: try await AppModel.shared.readyServer()) },
        serverRootFolder: { AppModel.shared.serverRootFolder },
        mountTable: { AppModel.shared.mountTable },
        acquireSearchRoots: {
            let mounted = AppModel.shared.mountTable.entries.map(\.url)
            let (granted, scope) = LinkFolderStore.shared.acquireAccess()
            let roots = NotebookFinder.uniqueRoots(
                mounted + [AppModel.documentsDirectory] + granted
            )
            return (roots, scope)
        },
        recentNotebooks: { RecentNotebookStore.shared.urls },
        open: { url in
            AppModel.shared.enqueueIntentOpen(url)
        },
        confirmRun: { url, cell, params, ask in
            try await IntentRunConfirmation.confirm(
                url, cell: cell, params: params, permissions: .shared, ask: ask
            )
        },
        isIOS: true,
        hasRemoteKernelServer: { AppModel.shared.kernelRemote != nil },
        continueInForeground: { _, required, transition in
            let transitioned = try await transition()
            if !transitioned && required {
                throw NotebookActionError.foregroundRequired
            }
        }
    )
    #endif
    #else
    #if os(iOS)
    private static let defaultIsIOS = true
    #else
    private static let defaultIsIOS = false
    #endif

    @MainActor
    static let unconfigured = Self(
        actions: { throw NotebookActionError.badResponse("IntentServer.environment is not configured") },
        serverRootFolder: { URL(fileURLWithPath: "/", isDirectory: true) },
        acquireSearchRoots: { ([FileManager.default.temporaryDirectory], .empty) },
        recentNotebooks: { [] },
        open: { _ in },
        confirmRun: { _, _, _, _ in throw AppURLError.cancelled },
        isIOS: defaultIsIOS,
        hasRemoteKernelServer: { false },
        continueInForeground: { _, _, _ in }
    )
    #endif
}

// MARK: Intents

struct OpenNotebookIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Notebook"
    static let description = IntentDescription("Opens a notebook in a Ganymede window.")
    static let supportedModes: IntentModes = .foreground

    @Parameter(title: "Notebook")
    var notebook: NotebookEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Open \(\.$notebook)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        try IntentServer.ensureReadableFileExists(at: notebook.url)
        IntentServer.open(notebook.url)
        return .result()
    }
}

struct NewNotebookIntent: AppIntent {
    static let title: LocalizedStringResource = "New Notebook"
    static let description = IntentDescription(
        "Creates a notebook in a folder, empty or as a copy of a template notebook, and returns it."
    )
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]

    @Parameter(title: "Folder", supportedContentTypes: [.folder])
    var folder: IntentFile
    @Parameter(title: "Name", description: "The file name; Ganymede names it Untitled when empty.")
    var name: String?
    @Parameter(title: "Template", description: "A notebook to copy.")
    var template: NotebookEntity?
    @Parameter(title: "Open", default: true)
    var open: Bool

    static var parameterSummary: some ParameterSummary {
        Summary("New notebook in \(\.$folder)") {
            \.$name
            \.$template
            \.$open
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<NotebookEntity> {
        let folderURL = try IntentServer.folder(folder)
        let folderScope = IntentServer.acquireFileScope(folderURL)
        defer { folderScope.end() }
        let (_, rootsScope) = IntentServer.environment.acquireSearchRoots()
        defer { rootsScope.end() }

        let dir = try IntentServer.path(folderURL)
        let templatePath = try template.map { try IntentServer.path($0.url) }
        let actions = try await IntentServer.actions()
        let path = try await actions.notebookNew(dir: dir, name: name, template: templatePath)
        let url = IntentServer.url(path)
        if open {
            IntentServer.open(url)
            if IntentServer.environment.isIOS {
                try await IntentServer.continueInForeground(
                    using: self,
                    dialog: "Opening “\(url.lastPathComponent)” in Ganymede…",
                    required: false
                )
            }
        }
        return .result(value: NotebookEntity(url: url))
    }
}

struct RunNotebookIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Notebook"
    static let description = IntentDescription(
        "Runs every code cell of a notebook in order and returns their outputs. The outputs are saved with the notebook."
    )
    #if os(iOS)
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
    #else
    static let supportedModes: IntentModes = .background
    #endif

    @Parameter(title: "Notebook")
    var notebook: NotebookEntity
    @Parameter(title: "Restart Kernel First", default: true)
    var restart: Bool
    @Parameter(title: "Time Limit (seconds)", default: 600, inclusiveRange: (1, 3600))
    var timeout: Int

    static var parameterSummary: some ParameterSummary {
        Summary("Run \(\.$notebook)") {
            \.$restart
            \.$timeout
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[CellOutputEntity]> {
        let path = try IntentServer.path(notebook.url)
        try await IntentServer.confirmRun(notebook.url, cell: nil, params: nil, using: self)
        try await IntentServer.prepareRunExecution(for: notebook.url, using: self)
        let actions = try await IntentServer.actions()
        let cells = try await actions.notebookRunAll(path: path, restart: restart, timeout: timeout)
        return .result(value: CellOutputEntity.of(cells))
    }
}

struct RunNotebookWithParametersIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Notebook with Parameters"
    static let description = IntentDescription(
        "Runs a notebook in a new kernel with parameters and returns its named results as JSON. The notebook and its window are left as they are."
    )
    #if os(iOS)
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
    #else
    static let supportedModes: IntentModes = .background
    #endif

    @Parameter(title: "Notebook")
    var notebook: NotebookEntity
    @Parameter(title: "Parameters", description: "A JSON object, like {\"day\": \"2026-11-10\"}.", default: "{}")
    var params: String
    @Parameter(title: "Time Limit (seconds)", default: 600, inclusiveRange: (1, 3600))
    var timeout: Int

    static var parameterSummary: some ParameterSummary {
        Summary("Run \(\.$notebook) with \(\.$params)") {
            \.$timeout
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let path = try IntentServer.path(notebook.url)
        try await IntentServer.confirmRun(notebook.url, cell: nil, params: params, using: self)
        try await IntentServer.prepareRunExecution(for: notebook.url, using: self)
        let actions = try await IntentServer.actions()
        let result = try await actions.notebookRunWithParams(path: path, params: params, timeout: timeout)
        if result.status != "ok" { throw NotebookActionError.runFailed(result.error ?? "no message") }
        return .result(value: result.results)
    }
}

struct RunCellIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Cell"
    static let description = IntentDescription(
        "Runs one cell of a notebook by its id, or every cell with a tag, and returns the outputs."
    )
    #if os(iOS)
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
    #else
    static let supportedModes: IntentModes = .background
    #endif

    @Parameter(title: "Notebook")
    var notebook: NotebookEntity
    @Parameter(title: "Cell", description: "A cell id, or a tag the cells to run have.")
    var cell: String
    @Parameter(title: "Time Limit (seconds)", default: 600, inclusiveRange: (1, 3600))
    var timeout: Int

    static var parameterSummary: some ParameterSummary {
        Summary("Run cell \(\.$cell) of \(\.$notebook)") {
            \.$timeout
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[CellOutputEntity]> {
        let path = try IntentServer.path(notebook.url)
        try await IntentServer.confirmRun(notebook.url, cell: cell, params: nil, using: self)
        try await IntentServer.prepareRunExecution(for: notebook.url, using: self)
        let actions = try await IntentServer.actions()
        let cells = try await actions.cellRun(path: path, cell: cell, timeout: timeout)
        return .result(value: CellOutputEntity.of(cells))
    }
}

struct ReadOutputsIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Notebook Outputs"
    static let description = IntentDescription(
        "Returns the saved outputs of a notebook, or of one cell by id or tag, without running anything."
    )
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Notebook")
    var notebook: NotebookEntity
    @Parameter(title: "Cell", description: "A cell id or tag; every cell when empty.")
    var cell: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Get the outputs of \(\.$notebook)") {
            \.$cell
        }
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[CellOutputEntity]> {
        let path = try IntentServer.path(notebook.url)
        let actions = try await IntentServer.actions()
        let read = try await actions.notebookRead(path: path)
        var cells = read.cells
        if let cell, !cell.isEmpty {
            cells = read.cells(matching: cell)
            if cells.isEmpty { throw NotebookActionError.noCell(cell) }
        }
        return .result(value: CellOutputEntity.of(cells))
    }
}

struct KernelControlIntent: AppIntent {
    static let title: LocalizedStringResource = "Control Notebook Kernel"
    static let description = IntentDescription("Starts, interrupts, restarts or shuts down a notebook's kernel.")
    #if os(iOS)
    static let supportedModes: IntentModes = [.background, .foreground(.dynamic)]
    #else
    static let supportedModes: IntentModes = .background
    #endif

    @Parameter(title: "Action", default: .restart)
    var action: NotebookActions.KernelAction
    @Parameter(title: "Notebook")
    var notebook: NotebookEntity

    static var parameterSummary: some ParameterSummary {
        Summary("\(\.$action) the kernel of \(\.$notebook)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let path = try IntentServer.path(notebook.url)
        try await IntentServer.prepareRunExecution(for: notebook.url, action: action, using: self)
        let actions = try await IntentServer.actions()
        let done = try await actions.kernelControl(path: path, action: action)
        return .result(value: done)
    }
}

struct ListNotebooksIntent: AppIntent {
    static let title: LocalizedStringResource = "List Notebooks"
    static let description = IntentDescription("Returns the notebooks in a folder (not its subfolders).")
    static let supportedModes: IntentModes = .background

    @Parameter(title: "Folder", supportedContentTypes: [.folder])
    var folder: IntentFile

    static var parameterSummary: some ParameterSummary {
        Summary("List the notebooks in \(\.$folder)")
    }

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<[NotebookEntity]> {
        let folderURL = try IntentServer.folder(folder)
        let folderScope = IntentServer.acquireFileScope(folderURL)
        defer { folderScope.end() }
        let dir = try IntentServer.path(folderURL)
        let actions = try await IntentServer.actions()
        let items = try await actions.notebooksList(dir: dir)
        let notebooks = items.filter { !$0.isDirectory }.map { NotebookEntity(url: IntentServer.url($0.path)) }
        return .result(value: notebooks)
    }
}

struct GanymedeShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenNotebookIntent(),
            phrases: ["Open a notebook in \(.applicationName)"],
            shortTitle: "Open Notebook",
            systemImageName: "book"
        )
        AppShortcut(
            intent: RunNotebookIntent(),
            phrases: ["Run a notebook in \(.applicationName)"],
            shortTitle: "Run Notebook",
            systemImageName: "play"
        )
    }
}
