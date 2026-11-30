import DeviceBridge
import Foundation

/// One folder listed in the iPad and iPhone sidebar (#465): the app's own
/// Documents folder (`Ganymede`, always present and never removable) or a
/// user-picked folder backed by a persisted security-scoped bookmark.
struct FolderMount: Identifiable, Equatable, Sendable {
    let id: UUID
    /// Virtual mount name as registered on the multi-root server (`<name>` in
    /// `/api/contents/<name>/...`).
    let name: String
    /// Local filesystem URL of the mounted directory, or `nil` when a saved
    /// bookmark couldn't be resolved or accessed at launch.
    let url: URL?
    /// True for the app's own container folder (`On My iPhone/iPad › Ganymede`).
    let isAppFolder: Bool
    /// Human-readable reason when a saved folder isn't currently mounted.
    var unavailableReason: String? = nil

    var isAvailable: Bool { url != nil }
}

/// Pure multi-root mount table translating between virtual server API paths
/// (`<mount>` or `<mount>/<rel>`) and local filesystem URLs (#465).
///
/// Enforces strict per-mount containment: traversal segments (`..`), NUL bytes,
/// backslashes, unknown mount names, and symlinks escaping a mount (even into
/// a sibling mount) are rejected and return `nil`.
struct MountTable: Equatable, Sendable {
    struct Entry: Equatable, Sendable {
        let name: String
        let url: URL
    }

    let entries: [Entry]

    init(_ entries: [Entry] = []) {
        self.entries = entries
    }

    init(folders: [FolderMount]) {
        entries = folders.compactMap { mount in
            mount.url.map { Entry(name: mount.name, url: $0) }
        }
    }

    var isEmpty: Bool { entries.isEmpty }
    var primary: Entry? { entries.first }

    func entry(named name: String) -> Entry? {
        entries.first { $0.name == name }
    }

    /// Resolves a virtual server API path (`<mount>` or `<mount>/<rel>`) to a
    /// local file URL strictly contained within that mount's root. Returns
    /// `nil` for empty paths, unknown mounts, traversal/invalid segments, or
    /// symlinks that escape the mount's canonical directory.
    func fileURL(for virtualPath: String) -> URL? {
        guard !virtualPath.isEmpty,
              !virtualPath.contains("\0"),
              !virtualPath.contains("\\"),
              !virtualPath.hasPrefix("/")
        else { return nil }

        let trimmed = virtualPath.hasSuffix("/") ? String(virtualPath.dropLast()) : virtualPath
        guard !trimmed.isEmpty else { return nil }
        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let mountName = segments.first,
              !segments.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              let entry = entry(named: mountName)
        else { return nil }

        let base = entry.url.standardizedFileURL
        let candidate = segments.dropFirst().reduce(base) { partial, component in
            partial.appendingPathComponent(component, isDirectory: false)
        }.standardizedFileURL

        let resolvedRoot = AppURL.resolvedURL(base).path
        let resolvedCandidate = AppURL.resolvedURL(candidate).path
        guard AppURL.contains(base: resolvedRoot, resolvedCandidate) else { return nil }
        return candidate
    }

    /// Maps a local filesystem URL inside an active mount to its virtual API
    /// path (`<mount>` or `<mount>/<rel>`). Returns `nil` for any file outside
    /// all active mounts (including via symlinks).
    func virtualPath(for fileURL: URL) -> String? {
        let resolvedFile = AppURL.resolvedURL(fileURL).path
        // Pick the most specific matching mount defensively.
        var best: (entry: Entry, rootPath: String)?
        for entry in entries {
            let rootPath = AppURL.resolvedURL(entry.url).path
            guard AppURL.contains(base: rootPath, resolvedFile) else { continue }
            if best == nil || rootPath.count > best!.rootPath.count {
                best = (entry, rootPath)
            }
        }
        guard let best else { return nil }
        if resolvedFile == best.rootPath {
            return best.entry.name
        }
        let prefix = best.rootPath.hasSuffix("/") ? best.rootPath : best.rootPath + "/"
        let relative = String(resolvedFile.dropFirst(prefix.count))
        return "\(best.entry.name)/\(relative)"
    }

    /// Resolves a notebook path for the permission ledger (`AppKernels` /
    /// `KernelHost`) strictly inside one of the active mounts:
    /// - A virtual API path (`<mount>/<rel>`) maps to its local path under the
    ///   mount's given URL (matching `fileURL(for:)`).
    /// - An absolute OS path (such as `JPY_SESSION_NAME`, which the server
    ///   builds from each mount's canonical path) is verified to stay inside
    ///   an active mount and rewritten from the mount's canonical prefix back
    ///   onto its given URL prefix (so `/private/var/…` and `/var/…` agree).
    /// Returns `nil` for any path outside all active mounts or escaping via
    /// traversal/symlinks.
    func resolveNotebookPath(_ path: String) -> String? {
        guard !path.isEmpty, !path.contains("\0") else { return nil }
        if !path.hasPrefix("/") {
            return fileURL(for: path)?.path
        }
        let candidateURL = URL(fileURLWithPath: path, isDirectory: false).standardizedFileURL
        let resolvedTarget = AppURL.resolvedURL(candidateURL).path
        for entry in entries {
            let given = entry.url.standardizedFileURL.path
            let resolvedRoot = AppURL.resolvedURL(entry.url).path
            guard AppURL.contains(base: resolvedRoot, resolvedTarget) else { continue }
            if resolvedTarget == resolvedRoot {
                return given
            }
            let prefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
            let relative = String(resolvedTarget.dropFirst(prefix.count))
            return entry.url.standardizedFileURL
                .appendingPathComponent(relative, isDirectory: false)
                .standardizedFileURL.path
        }
        return nil
    }

    /// Converts a `-UITesting --uitest-open` path into a virtual API path.
    /// Already-prefixed mount paths pass through; absolute paths translate via
    /// `virtualPath(for:)`; mountless relative paths default to `defaultMount`.
    func resolveInitialOpenPath(
        _ path: String,
        defaultMount: String = MountedFolders.appFolderName
    ) -> String {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.hasPrefix("/") {
            if let virtual = virtualPath(for: URL(fileURLWithPath: trimmed)) {
                return virtual
            }
            let fallback = URL(fileURLWithPath: trimmed).lastPathComponent
            return "\(defaultMount)/\(fallback)"
        }
        if fileURL(for: trimmed) != nil {
            return trimmed
        }
        return "\(defaultMount)/\(trimmed)"
    }
}

/// Pure helpers for mount naming, validation, canonical overlap detection, and
/// `ganymede_server_start` config encoding (#465).
enum MountedFolders {
    /// Virtual mount name for the app's own Documents container (`On My iPhone/iPad › Ganymede`).
    static let appFolderName = "Ganymede"

    /// Stable UUID for the app's own folder mount.
    static let appFolderID = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!

    /// Matches `ganymede_contents::validate_mount_name`: non-empty single path
    /// segment, not starting with `.`, no `/`, `\`, `\0`, or `:`.
    static func isValidMountName(_ name: String) -> Bool {
        guard !name.isEmpty,
              !name.hasPrefix("."),
              name != ".",
              name != "..",
              !name.contains("/"),
              !name.contains("\\"),
              !name.contains("\0"),
              !name.contains(":")
        else { return false }
        return true
    }

    /// Turns a folder's display/file name into a valid mount segment.
    static func sanitizeMountName(_ raw: String) -> String {
        var cleaned = raw
            .replacingOccurrences(of: "\0", with: "")
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while cleaned.hasPrefix(".") {
            cleaned.removeFirst()
            cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return isValidMountName(cleaned) ? cleaned : "Folder"
    }

    /// Derives a mount name from `raw` that is valid and case-insensitively
    /// unique against `existing`, appending `" 2"`, `" 3"`, … on collision.
    static func uniqueName(from raw: String, existing: [String]) -> String {
        let base = sanitizeMountName(raw)
        let taken = Set(existing.map { $0.lowercased() })
        if !taken.contains(base.lowercased()) {
            return base
        }
        var n = 2
        while true {
            let candidate = "\(base) \(n)"
            if !taken.contains(candidate.lowercased()) {
                return candidate
            }
            n += 1
        }
    }

    /// Why a candidate folder cannot be mounted alongside existing folders.
    enum Overlap: Equatable, Sendable {
        /// The exact same canonical directory is already mounted.
        case duplicate(existingName: String)
        /// The candidate sits inside an already-mounted folder.
        case insideExisting(existingName: String)
        /// The candidate is an ancestor of an already-mounted folder.
        case containsExisting(existingName: String)

        var existingName: String {
            switch self {
            case .duplicate(let name), .insideExisting(let name), .containsExisting(let name):
                name
            }
        }

        func message(for candidateName: String) -> String {
            switch self {
            case .duplicate(let existing):
                "“\(existing)” is already in the sidebar."
            case .insideExisting(let existing):
                "“\(candidateName)” is already inside “\(existing)”."
            case .containsExisting(let existing):
                "“\(candidateName)” contains “\(existing)”, which is already in the sidebar. Remove “\(existing)” first to add its parent folder."
            }
        }
    }

    /// Checks whether `candidate` overlaps canonically with any mount in
    /// `existing` (identical, ancestor, or descendant), matching
    /// `ganymede-contents`'s canonical non-overlap rule.
    static func overlap(of candidate: URL, with existing: [MountTable.Entry]) -> Overlap? {
        let candidatePath = FileStamp.canonical(candidate)
        for entry in existing {
            let existingPath = FileStamp.canonical(entry.url)
            if candidatePath == existingPath {
                return .duplicate(existingName: entry.name)
            }
            if AppURL.contains(base: existingPath, candidatePath) {
                return .insideExisting(existingName: entry.name)
            }
            if AppURL.contains(base: candidatePath, existingPath) {
                return .containsExisting(existingName: entry.name)
            }
        }
        return nil
    }

    /// Encodes active mounts for `ganymede_server_start`'s `"mounts"` JSON key.
    static func serverConfigMounts(for table: MountTable) -> [[String: any Sendable]] {
        table.entries.map { entry in
            [
                "name": entry.name,
                "path": entry.url.path,
                "read_only": false,
            ]
        }
    }
}

/// Persisted record for one user-picked folder mount (#465).
struct SavedFolderMount: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    /// Stable virtual mount name chosen when the folder was added.
    var name: String
    /// Security-scoped bookmark data (on iOS, bookmarks carry the scope).
    var bookmark: Data
}

/// Stores picked folder bookmarks in `UserDefaults` and migrates the legacy
/// single-folder `rootFolderBookmark` once on upgrade (#465).
final class MountedFolderStore {
    static let defaultsKey = "mountedFolderBookmarks"
    static let legacyBookmarkKey = "rootFolderBookmark"

    private let defaults: UserDefaults

    init(defaults: UserDefaults = UITestHarness.defaults) {
        self.defaults = defaults
    }

    func load() -> [SavedFolderMount] {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let saved = try? JSONDecoder().decode([SavedFolderMount].self, from: data)
        else { return [] }
        return saved
    }

    func save(_ mounts: [SavedFolderMount]) {
        if let data = try? JSONEncoder().encode(mounts) {
            defaults.set(data, forKey: Self.defaultsKey)
        }
    }

    /// One-time migration from the legacy single `rootFolderBookmark` key.
    /// Keeps the previously open folder as a picked mount beside `Ganymede`
    /// unless it is unreadable or overlaps the app's own folder. Always writes
    /// `defaultsKey` and removes `legacyKey` so removing the migrated folder
    /// later never resurrects it.
    @discardableResult
    func loadAndMigrate(
        appFolder: URL,
        legacyKey: String = MountedFolderStore.legacyBookmarkKey
    ) -> [SavedFolderMount] {
        if defaults.object(forKey: Self.defaultsKey) != nil {
            return load()
        }
        defer { defaults.removeObject(forKey: legacyKey) }
        guard let legacyData = defaults.data(forKey: legacyKey) else {
            save([])
            return []
        }
        var stale = false
        if let url = try? URL(resolvingBookmarkData: legacyData, bookmarkDataIsStale: &stale) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            var isDir: ObjCBool = false
            let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
            if exists {
                // A bookmark pointing to a regular file (not a folder) cannot be mounted.
                guard isDir.boolValue else {
                    save([])
                    return []
                }
                let appEntry = MountTable.Entry(name: MountedFolders.appFolderName, url: appFolder)
                guard MountedFolders.overlap(of: url, with: [appEntry]) == nil else {
                    save([])
                    return []
                }
            } else {
                let candidatePath = AppURL.resolvedURL(url).path
                let appPath = AppURL.resolvedURL(appFolder).path
                if candidatePath == appPath
                    || AppURL.contains(base: appPath, candidatePath)
                    || AppURL.contains(base: candidatePath, appPath)
                {
                    save([])
                    return []
                }
            }
            let name = MountedFolders.uniqueName(
                from: url.lastPathComponent,
                existing: [MountedFolders.appFolderName]
            )
            let bookmark = (exists && stale) ? ((try? url.bookmarkData()) ?? legacyData) : legacyData
            let migrated = [SavedFolderMount(id: UUID(), name: name, bookmark: bookmark)]
            save(migrated)
            return migrated
        }

        // `URL(resolvingBookmarkData:)` throws for temporarily offline SMB shares
        // or unmounted/evicted folders. Inspect the bookmark metadata directly so
        // valid offline folder bookmarks survive migration (while corrupt bytes
        // and non-directory bookmarks are still skipped).
        guard let values = URL.resourceValues(
            forKeys: [.nameKey, .isDirectoryKey, .pathKey],
            fromBookmarkData: legacyData
        ) else {
            save([])
            return []
        }
        if values.isDirectory == false {
            save([])
            return []
        }
        if let rawPath = values.path, !rawPath.isEmpty {
            let candidatePath = AppURL.resolvedURL(URL(fileURLWithPath: rawPath)).path
            let appPath = AppURL.resolvedURL(appFolder).path
            if candidatePath == appPath
                || AppURL.contains(base: appPath, candidatePath)
                || AppURL.contains(base: candidatePath, appPath)
            {
                save([])
                return []
            }
        }
        let rawName = values.name
            ?? values.path.map { URL(fileURLWithPath: $0).lastPathComponent }
            ?? "Folder"
        let name = MountedFolders.uniqueName(
            from: rawName,
            existing: [MountedFolders.appFolderName]
        )
        let migrated = [SavedFolderMount(id: UUID(), name: name, bookmark: legacyData)]
        save(migrated)
        return migrated
    }

    func add(_ mount: SavedFolderMount) {
        var current = load()
        current.append(mount)
        save(current)
    }

    func remove(id: UUID) {
        var current = load()
        current.removeAll { $0.id == id }
        save(current)
    }

    func updateBookmark(_ data: Data, for id: UUID) {
        var current = load()
        guard let index = current.firstIndex(where: { $0.id == id }) else { return }
        current[index].bookmark = data
        save(current)
    }
}

/// Coordinates multi-root server restart ordering and safe folder removal so
/// `AppModel` and unit tests exercise the exact same invariants (#465):
/// - On restart, the old server drains (`stopOld`) BEFORE refreshing folder
///   availability / releasing vanished security scopes or snapshotting `"mounts"`.
/// - On folder removal, open text files (visible + hidden dirty) and dirty
///   open notebooks are checked before and re-checked after awaiting
///   `SwitchSaveCoordinator` and inside the serialized critical section; pages
///   are closed, hidden editor caches evicted, and security scopes stopped ONLY
///   AFTER `removeMount` succeeds.
enum MultiRootLifecycle {
    /// One open `.thisDevice` notebook page inspected during folder removal.
    struct RemovalPage {
        let id: ObjectIdentifier
        let path: @MainActor () -> String?
        let isDirty: @MainActor () -> Bool
        let displayName: @MainActor () -> String
        let save: @MainActor () async -> SwitchSaveOutcome
        let download: @MainActor () async -> Void
        let close: @MainActor () -> Void
    }

    @MainActor
    static func restart<Host>(
        stopOld: @escaping @MainActor () async -> Void,
        refreshAndSnapshot: @MainActor () -> [[String: any Sendable]],
        launch: @escaping @MainActor ([[String: any Sendable]]) async -> Result<Host, Error>
    ) async -> Result<Host, Error> {
        await stopOld()
        let mounts = refreshAndSnapshot()
        return await launch(mounts)
    }

    private enum CriticalOutcome {
        case done(Bool)
        case blockedByFile(String)
        case needsDirtyGuard
        case failed(Error)
    }

    @MainActor
    private final class OutcomeBox {
        var value: CriticalOutcome = .done(false)
    }

    private struct ApprovedDiscardKey: Hashable {
        let id: ObjectIdentifier
        let path: String?
    }

    @MainActor
    static func removeFolder(
        mountName: String,
        openTextFiles: @escaping @MainActor () -> [String],
        openPages: @escaping @MainActor () -> [RemovalPage],
        guardDirty: @MainActor ([SwitchSaveTarget]) async -> Bool,
        serialize: @MainActor (@escaping @MainActor () async -> Bool) async -> Bool,
        isStillMounted: @escaping @MainActor () -> Bool,
        removeFromServer: @escaping @MainActor () async -> Result<Void, Error>,
        finishCleanup: @escaping @MainActor ([RemovalPage]) -> Void,
        onError: @MainActor (String) -> Void
    ) async -> Bool {
        // Only pages whose `save()` failed or timed out and for which the user
        // explicitly chose Remove Without Saving are recorded here, keyed by
        // both page identity and notebook path so a cleanly saved page that
        // receives new edits (including while a sibling window's save-failure
        // alert is open in iPad Stage Manager), a trailing page whose `save()`
        // wasn't attempted yet, or a discarded page that opens a different
        // dirty notebook is guarded again (#465, #1031).
        var approvedDiscards: Set<ApprovedDiscardKey> = []

        func blockingOpenFile() -> String? {
            openTextFiles().first { FolderEntry.path($0, isAt: mountName) }
        }

        func unapprovedDirtyPages() -> [RemovalPage] {
            openPages().filter { page in
                let currentPath = page.path()
                return FolderEntry.path(currentPath, isAt: mountName)
                    && page.isDirty()
                    && !approvedDiscards.contains(ApprovedDiscardKey(id: page.id, path: currentPath))
            }
        }

        while true {
            if let openFile = blockingOpenFile() {
                let fileName = URL(fileURLWithPath: openFile).lastPathComponent
                onError("Close “\(fileName)” before removing “\(mountName)”.")
                return false
            }

            let dirtyPages = unapprovedDirtyPages()
            if !dirtyPages.isEmpty {
                let snapshots = dirtyPages.map {
                    (page: $0, key: ApprovedDiscardKey(id: $0.id, path: $0.path()))
                }
                var saveOutcomes: [ApprovedDiscardKey: SwitchSaveOutcome] = [:]
                let targets = snapshots.map { item in
                    SwitchSaveTarget(
                        name: item.page.displayName,
                        save: {
                            let outcome = await item.page.save()
                            saveOutcomes[item.key] = outcome
                            return outcome
                        },
                        download: item.page.download
                    )
                }
                let proceeded = await guardDirty(targets)
                guard proceeded else { return false }
                for item in snapshots
                    where item.page.isDirty()
                    && item.page.path() == item.key.path
                    && (saveOutcomes[item.key] == .failed || saveOutcomes[item.key] == .timedOut)
                {
                    approvedDiscards.insert(item.key)
                }
                // Re-check open text files and any newly opened/dirtied pages
                // after awaiting the save/prompt.
                continue
            }

            let approvedSnapshot = approvedDiscards
            let box = OutcomeBox()
            _ = await serialize {
                guard isStillMounted() else {
                    box.value = .done(false)
                    return false
                }
                if let openFile = openTextFiles().first(where: { FolderEntry.path($0, isAt: mountName) }) {
                    box.value = .blockedByFile(openFile)
                    return false
                }
                let newlyDirty = openPages().contains { page in
                    let currentPath = page.path()
                    return FolderEntry.path(currentPath, isAt: mountName)
                        && page.isDirty()
                        && !approvedSnapshot.contains(ApprovedDiscardKey(id: page.id, path: currentPath))
                }
                if newlyDirty {
                    box.value = .needsDirtyGuard
                    return false
                }
                switch await removeFromServer() {
                case .failure(let error):
                    box.value = .failed(error)
                    return false
                case .success:
                    let affected = openPages().filter { FolderEntry.path($0.path(), isAt: mountName) }
                    finishCleanup(affected)
                    box.value = .done(true)
                    return true
                }
            }

            switch box.value {
            case .done(let removed):
                return removed
            case .blockedByFile(let openFile):
                let fileName = URL(fileURLWithPath: openFile).lastPathComponent
                onError("Close “\(fileName)” before removing “\(mountName)”.")
                return false
            case .needsDirtyGuard:
                continue
            case .failed(let error):
                onError("Ganymede couldn’t remove “\(mountName)”: \(error.localizedDescription)")
                return false
            }
        }
    }
}
