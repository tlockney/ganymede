import Foundation

// `device.folders` (docs/protocol.md, "Folders"): a notebook keeps access
// to a folder the person picked. `folders.pick` shows the system folder
// picker, which is the consent, so there is no permission or ledger
// prompt. What was picked is kept as a bookmark, per notebook path, in a
// `FolderStore`; `notebookMoved` carries it and a Settings screen lists
// and revokes it through `FolderGrants`. Each call names a folder by its
// grant id and a path relative to it, and may not leave it: `..`, an
// absolute path, or a symlink that resolves outside fails `denied`. The
// app turns it on with `DeviceBridge.addFolders()`. A grant is for the
// notebook's file as the app last saw it (`FileStamp`), and is forgotten
// when something other than the app's server changes that file, as the
// ledger's answers are.

/// A folder a notebook was given.
public struct FolderGrant: Hashable, Sendable {
    /// The id the notebook names it by.
    public let id: String
    /// The notebook's path, as `setNotebook` gave it.
    public let notebook: String
    /// The folder's name, as the picker showed it.
    public let name: String
    /// Whether the person picked it for writing too.
    public let writable: Bool
    /// The bookmark that finds it again.
    public let bookmark: Data
    /// What the app last saw of the notebook's file (`FileStamp`); nil
    /// when the file wasn't there then, or for a grant kept before
    /// stamps, which takes the file's stamp the next time it is there.
    public let stamp: String?

    public init(id: String, notebook: String, name: String, writable: Bool, bookmark: Data, stamp: String? = nil) {
        self.id = id
        self.notebook = notebook
        self.name = name
        self.writable = writable
        self.bookmark = bookmark
        self.stamp = stamp
    }

    func with(notebook: String? = nil, bookmark: Data? = nil, stamp: String?) -> FolderGrant {
        FolderGrant(
            id: id, notebook: notebook ?? self.notebook, name: name, writable: writable,
            bookmark: bookmark ?? self.bookmark, stamp: stamp)
    }
}

/// Where folder grants live, behind a protocol so tests needn't touch
/// UserDefaults.
@MainActor
public protocol FolderStore {
    func load() -> [FolderGrant]
    func save(_ grants: [FolderGrant])
}

/// UserDefaults, under one key. A row's `stamp` is optional: rows kept
/// before stamps load with none.
@MainActor
public struct UserDefaultsFolderStore: FolderStore {
    public let key: String
    public let defaults: UserDefaults

    public init(key: String = "ganymede.device.folders", defaults: UserDefaults = .standard) {
        self.key = key
        self.defaults = defaults
    }

    public func load() -> [FolderGrant] {
        let rows = defaults.array(forKey: key) as? [[String: Any]] ?? []
        return rows.compactMap { row in
            guard let id = row["id"] as? String, let notebook = row["notebook"] as? String,
                  let name = row["name"] as? String, let writable = row["writable"] as? Bool,
                  let bookmark = row["bookmark"] as? Data
            else { return nil }
            return FolderGrant(id: id, notebook: notebook, name: name, writable: writable, bookmark: bookmark, stamp: row["stamp"] as? String)
        }
    }

    public func save(_ grants: [FolderGrant]) {
        defaults.set(
            grants.map { grant -> [String: Any] in
                var row: [String: Any] = ["id": grant.id, "notebook": grant.notebook, "name": grant.name, "writable": grant.writable, "bookmark": grant.bookmark]
                if let stamp = grant.stamp { row["stamp"] = stamp }
                return row
            },
            forKey: key)
    }
}

/// The folders notebooks were given. Instances on one store share them,
/// as `PermissionLedger`s do: each read goes to the store, so a Settings
/// screen's instance sees what a bridge's added.
///
/// A grant is for the notebook's file as the app last saw it. Each read
/// compares the grant's stamp with the file now, as the ledger does for
/// its answers: a grant whose file was changed by something other than
/// the app's server is forgotten, a grant with no stamp takes the file's
/// when it is there, and a notebook whose file isn't there keeps its
/// grants, so `move` can carry them.
@MainActor
public final class FolderGrants {
    private let store: FolderStore
    /// The stamp of the file at a notebook's path now, nil when it isn't
    /// there. `FileStamp.of`; tests pass their own.
    private let stamp: (String) -> String?
    /// The server's reported writes, which explain a stamp that moved
    /// before `serverWrote` caught up; nil for none.
    private let log: ServerWriteLog?

    public init(
        store: FolderStore? = nil, stamp: @escaping (String) -> String? = FileStamp.of,
        log: ServerWriteLog? = ServerWriteLog.shared
    ) {
        self.store = store ?? UserDefaultsFolderStore()
        self.stamp = stamp
        self.log = log
    }

    /// Every grant still good for its notebook's file, for a Settings
    /// screen and the calls. Saves the store when that dropped or stamped
    /// any, by the ledger's rules (`PermissionLedger`).
    public var grants: [FolderGrant] {
        let rows = store.load()
        let checked = rows.compactMap { row -> FolderGrant? in
            switch FileStamp.verdict(was: row.stamp, now: stamp(row.notebook), path: row.notebook, log: log) {
            case .keep: return row
            case .restamp(let now): return row.with(stamp: now)
            case .drop: return nil
            }
        }
        if checked != rows { store.save(checked) }
        return checked
    }

    /// The server wrote the file at `path` (canonical), which had stamp
    /// `before` and now has `after`: the grants of that notebook move to
    /// `after` by `FileStamp.moved`, as `PermissionLedger.serverWrote` does
    /// for answers.
    public func serverWrote(path: String, before: String?, after: String?) {
        let rows = store.load()
        let moved = rows.map { row -> FolderGrant in
            guard let stamp = FileStamp.moved(was: row.stamp, before: before, after: after),
                  FileStamp.canonical(row.notebook) == path
            else { return row }
            return row.with(stamp: stamp)
        }
        if moved != rows { store.save(moved) }
    }

    /// `notebook`'s grants, in the order they were picked.
    public func grants(for notebook: String) -> [FolderGrant] {
        grants.filter { $0.notebook == notebook }
    }

    /// Takes grant `id` away; the notebook's next call naming it fails `denied`.
    public func revoke(_ id: String) {
        store.save(grants.filter { $0.id != id })
    }

    /// Takes every one of `notebook`'s grants away.
    public func revoke(notebook: String) {
        store.save(grants.filter { $0.notebook != notebook })
    }

    /// A notebook was renamed or moved: its grants follow, each keeping
    /// its stamp (a rename leaves the file's size, mtime and inode as they
    /// were; the file is usually gone from `old` by now, which leaves its
    /// grants alone until they are moved).
    public func move(from old: String, to new: String) {
        guard old != new else { return }
        let rows = grants
        guard rows.contains(where: { $0.notebook == old }) else { return }
        store.save(rows.map { $0.notebook == old ? $0.with(notebook: new, stamp: $0.stamp) : $0 })
    }

    func grant(_ id: String, notebook: String) -> FolderGrant? {
        grants.first { $0.id == id && $0.notebook == notebook }
    }

    /// The stamp of `notebook`'s file now, nil when it isn't there: what a
    /// pick is for, to be passed to `keep(_:unlessChangedSince:)`.
    func currentStamp(ofNotebook notebook: String) -> String? {
        stamp(notebook)
    }

    /// As `keep(_:)`, unless the notebook's file is no longer the one the
    /// person was asked about (`seen`, read before the picker was shown),
    /// by `FileStamp.verdict`: the server's own writes meanwhile don't
    /// count as a swap. Whether it was kept.
    func keep(_ grant: FolderGrant, unlessChangedSince seen: String?) -> Bool {
        let chosen: String?
        switch FileStamp.verdict(was: seen, now: stamp(grant.notebook), path: grant.notebook, log: log) {
        case .keep: chosen = seen
        case .restamp(let moved): chosen = moved
        case .drop: return false
        }
        save(grant.with(stamp: chosen))
        return true
    }

    /// Keeps `grant`, in place of one with its id, with the notebook's
    /// stamp now when it has none.
    func keep(_ grant: FolderGrant) {
        save(grant.stamp == nil ? grant.with(stamp: stamp(grant.notebook)) : grant)
    }

    private func save(_ grant: FolderGrant) {
        var rows = grants
        if let index = rows.firstIndex(where: { $0.id == grant.id }) {
            rows[index] = grant
        } else {
            rows.append(grant)
        }
        store.save(rows)
    }
}

/// Finding a granted folder, and paths in it. Nonisolated: everything
/// here but `bookmark` runs off the main thread.
enum FolderAccess {
    /// A bookmark to `url`, which the picker just handed over. On the
    /// Mac, a security-scoped one where the app is sandboxed, and a plain
    /// one where it isn't, since a scope there needs the sandbox's
    /// bookmarks entitlement. `scoped` asks for one kind only, when a
    /// stale bookmark of that kind is made again.
    static func bookmark(_ url: URL, scoped kind: Bool? = nil) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        if kind != false, let data = try? url.bookmarkData(options: [.withSecurityScope], includingResourceValuesForKeys: nil, relativeTo: nil) {
            return data
        }
        if kind == true { throw CocoaError(.fileWriteNoPermission) }
        #endif
        return try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    /// Why a bookmark didn't find its folder.
    enum Missing: Error {
        /// The bookmark data itself is unusable: drop the grant.
        case unusable
        /// Not reachable now (a volume not mounted, a file provider not
        /// ready, the folder moved away): keep the grant.
        case unreachable
    }

    /// Where `bookmark` points now, whether it should be made again, and
    /// whether it resolved as a security-scoped bookmark (the Mac), so a
    /// stale one is made again as the same kind. Never shows UI or mounts
    /// a volume, so an unreachable share fails at once instead of waiting.
    static func resolve(_ bookmark: Data) throws -> (url: URL, stale: Bool, scoped: Bool) {
        var stale = false
        let quiet: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
        #if os(macOS)
        if let url = try? URL(resolvingBookmarkData: bookmark, options: quiet.union(.withSecurityScope), relativeTo: nil, bookmarkDataIsStale: &stale) {
            return (url, stale, true)
        }
        #endif
        do {
            let url = try URL(resolvingBookmarkData: bookmark, options: quiet, relativeTo: nil, bookmarkDataIsStale: &stale)
            return (url, stale, false)
        } catch CocoaError.fileReadCorruptFile {
            throw Missing.unusable
        } catch {
            throw Missing.unreachable
        }
    }

    /// The real path of `url`, symlinks resolved, inside its security
    /// scope; nil when nothing is there.
    static func realPath(of url: URL) -> String? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        return realPath(url.path)
    }

    /// The real path of `path`, symlinks resolved, or nil when nothing is there.
    static func realPath(_ path: String) -> String? {
        guard let resolved = realpath(path, nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }

    /// `path` in the folder at `root`: refused `denied` when it is
    /// absolute, has a `..`, or resolves outside the folder. Symlinks are
    /// resolved, all of them with `followLast`, or all but the last
    /// component without it, so `remove` takes away a link and not what
    /// it points to. A path that doesn't exist yet resolves through its
    /// nearest ancestor that does.
    static func target(root: URL, path: String, followLast: Bool = true) throws -> URL {
        guard !path.hasPrefix("/") else {
            throw DeviceCallError("denied", "\(path) is absolute; paths are relative to the folder")
        }
        var parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init).filter { $0 != "." }
        guard !parts.contains("..") else {
            throw DeviceCallError("denied", "\(path) has a .., which could leave the folder")
        }
        guard let base = realPath(root.path) else {
            throw DeviceCallError("unavailable", "the folder isn't there any more")
        }
        let last = followLast ? nil : parts.popLast()
        // The nearest ancestor that exists, resolved, with the rest after it.
        var existing = parts
        var rest: [String] = []
        var resolved: String?
        while resolved == nil {
            let candidate = ([base] + existing).joined(separator: "/")
            if let real = realPath(candidate) {
                resolved = real
            } else if let next = existing.popLast() {
                rest.insert(next, at: 0)
            } else {
                resolved = base
            }
        }
        let full = ([resolved!] + rest).joined(separator: "/")
        guard full == base || full.hasPrefix(base.hasSuffix("/") ? base : base + "/") else {
            throw DeviceCallError("denied", "\(path) leaves the folder")
        }
        return URL(fileURLWithPath: last.map { full + "/" + $0 } ?? full)
    }

    static let maxRead = DeviceBridge.maxBinaryBytes

    /// Runs `body` on `url` as a coordinated read, which also brings an
    /// iCloud Drive file down when only its placeholder is here.
    static func reading<T>(_ url: URL, _ body: (URL) throws -> T) throws -> T {
        var coordinated: NSError?
        var result: Result<T, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinated) { url in
            result = Result { try body(url) }
        }
        if let coordinated { throw coordinated }
        return try result!.get()
    }

    /// Runs `body` on `url` as a coordinated write (`.forDeleting` for a remove).
    static func writing(_ url: URL, options: NSFileCoordinator.WritingOptions, _ body: (URL) throws -> Void) throws {
        var coordinated: NSError?
        var failure: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: options, error: &coordinated) { url in
            do { try body(url) } catch { failure = error }
        }
        if let coordinated { throw coordinated }
        if let failure { throw failure }
    }

    /// The iCloud Drive placeholder that stands for `url` while it isn't
    /// downloaded (`.name.icloud` beside it), when there is one. Only an
    /// item iCloud manages counts: a hidden file of that name elsewhere is
    /// just a file.
    static func placeholder(for url: URL) -> URL? {
        let stub = url.deletingLastPathComponent().appendingPathComponent("." + url.lastPathComponent + ".icloud")
        return isPlaceholder(stub) ? stub : nil
    }

    /// Whether `url` is an iCloud Drive placeholder: named `.name.icloud`
    /// and managed by iCloud.
    static func isPlaceholder(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        guard name.hasPrefix("."), name.hasSuffix(".icloud"), name.count > ".icloud".count + 1 else { return false }
        return isUbiquitous(url)
    }

    /// Whether iCloud manages `url`. Tests replace it, since a temporary
    /// directory never is.
    nonisolated(unsafe) static var isUbiquitous: (URL) -> Bool = { url in
        (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]))?.isUbiquitousItem == true
    }

    /// Whether something is at `url` (a symlink counts as itself), and
    /// whether it is a directory. An iCloud Drive file that isn't
    /// downloaded is there: a coordinated read brings it down.
    static func exists(_ url: URL) -> (exists: Bool, directory: Bool) {
        if let type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType {
            if type == .typeSymbolicLink {
                var isDirectory: ObjCBool = false
                // A dangling link is still there, as a file.
                _ = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory)
                return (true, isDirectory.boolValue)
            }
            return (true, type == .typeDirectory)
        }
        return (placeholder(for: url) != nil, false)
    }

    static func entries(_ url: URL) throws -> [[String: Any]] {
        let found = exists(url)
        guard found.exists else { throw DeviceCallError("failed", "there is nothing at \(url.lastPathComponent)") }
        guard found.directory else { throw DeviceCallError("failed", "\(url.lastPathComponent) isn't a directory") }
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .isUbiquitousItemKey]
        let items = try reading(url) { try FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: keys, options: []) }
        var entries: [String: [String: Any]] = [:]
        for item in items {
            let values = try? item.resourceValues(forKeys: Set(keys))
            var name = item.lastPathComponent
            // An iCloud Drive file not downloaded yet: list it by its own
            // name, without a size, unless the file is here too.
            if isPlaceholder(item) {
                name = String(name.dropFirst().dropLast(".icloud".count))
                if entries[name] == nil { entries[name] = ["name": name, "kind": "file"] }
                continue
            }
            // A symlink is a link, whatever it points to: `read` follows
            // it only while it stays in the folder.
            let link = values?.isSymbolicLink ?? false
            let directory = !link && (values?.isDirectory ?? false)
            var entry: [String: Any] = ["name": name, "kind": link ? "link" : directory ? "directory" : "file"]
            if !directory, !link, let size = values?.fileSize { entry["size"] = size }
            if let modified = values?.contentModificationDate { entry["modified"] = Dialog.formatDate(modified) }
            entries[name] = entry
        }
        return entries.keys.sorted().map { entries[$0]! }
    }

    static func read(_ url: URL) throws -> Data {
        let found = exists(url)
        guard found.exists else { throw DeviceCallError("failed", "there is nothing at \(url.lastPathComponent)") }
        guard !found.directory else { throw DeviceCallError("failed", "\(url.lastPathComponent) is a directory; use entries()") }
        return try reading(url) { url in
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= maxRead else {
                throw DeviceCallError("failed", "\(url.lastPathComponent) is \(size) bytes; reads are limited to \(maxRead)")
            }
            return try Data(contentsOf: url)
        }
    }

    /// Replaces what is at `url` (a symlink there is replaced, not
    /// followed, and an iCloud Drive file that isn't downloaded is
    /// replaced through its coordinator), making the directories on the
    /// way inside the same coordinated write.
    static func write(_ data: Data, to url: URL) throws {
        if (try? FileManager.default.attributesOfItem(atPath: url.path)[.type] as? FileAttributeType) == .typeDirectory {
            throw DeviceCallError("failed", "\(url.lastPathComponent) is a directory")
        }
        try writing(url, options: .forReplacing) { url in
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
    }

    /// A file, a symlink (not what it points to), an iCloud Drive file
    /// that isn't downloaded, or an empty directory: nothing that takes
    /// more with it.
    static func remove(_ url: URL) throws {
        let type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
        if type == nil, let stub = placeholder(for: url) {
            // Deleting the placeholder deletes the item from iCloud Drive.
            return try writing(stub, options: .forDeleting) { try FileManager.default.removeItem(at: $0) }
        }
        guard let type else {
            throw DeviceCallError("failed", "there is nothing at \(url.lastPathComponent)")
        }
        if type == .typeDirectory, !(try FileManager.default.contentsOfDirectory(atPath: url.path)).isEmpty {
            throw DeviceCallError("failed", "\(url.lastPathComponent) isn't empty; remove what is in it first")
        }
        try writing(url, options: .forDeleting) { try FileManager.default.removeItem(at: $0) }
    }
}

extension DeviceBridge {
    /// Turns on `device.folders`: `folders.pick` (the system folder
    /// picker), `folders.list`, and `entries`, `read`, `write` and
    /// `remove` in a picked folder. `grants` keeps what was picked; the
    /// default is UserDefaults, which a Settings screen's `FolderGrants()`
    /// shares.
    public func addFolders(_ grants: FolderGrants? = nil) {
        let grants = grants ?? FolderGrants()
        folderGrants = grants
        addDialog("folders.pick", prepare: { context in
            // The notebook's file as the person is asked about it: the
            // pick is kept only if it is still that file when they pick.
            let notebook = try Self.notebook(context, "folders.pick")
            return Seen(stamp: grants.currentStamp(ofNotebook: notebook))
        }, finish: { answer, params, context, prepared in
            guard case let .folder(url) = answer else { return NSNull() }
            let notebook = try Self.notebook(context, "folders.pick")
            let writable = params["write"] as? Bool ?? false
            let seen = (prepared as? Seen)?.stamp
            return Self.folderReply(try Self.keep(url, writable: writable, notebook: notebook, grants: grants, unlessChangedSince: seen))
        })
        addMethod("folders.list", contextHandler: { _, context, reply in
            do {
                let notebook = try Self.notebook(context, "folders.list")
                reply(.success(grants.grants(for: notebook).map(Self.folderReply)))
            } catch {
                reply(.failure(Self.callError(error, "folders.list")))
            }
            return nil
        })
        addFolderMethod("folders.entries", grants: grants, writes: false, needsPath: false) { root, path, _ in
            try FolderAccess.entries(try FolderAccess.target(root: root, path: path))
        }
        addFolderMethod("folders.read", grants: grants, writes: false) { root, path, _ in
            try DeviceBridge.binary(try FolderAccess.read(try FolderAccess.target(root: root, path: path)))
        }
        addFolderMethod("folders.write", grants: grants, writes: true, check: { params in
            // The shape and size only: the bytes are decoded off the main thread.
            guard let data = params["data"] as? [String: Any], let text = data["base64"] as? String else {
                throw DeviceCallError("failed", "folders.write needs data as bytes ({ base64 })")
            }
            guard text.utf8.count <= (DeviceBridge.maxBinaryBytes + 2) / 3 * 4 else {
                throw DeviceCallError("failed", "folders.write: data is over \(DeviceBridge.maxBinaryBytes) bytes")
            }
        }) { root, path, params in
            let data: Data
            do {
                data = try DeviceBridge.bytes(params["data"])
            } catch {
                throw DeviceCallError("failed", "folders.write: \(error)")
            }
            try FolderAccess.write(data, to: try FolderAccess.target(root: root, path: path, followLast: false))
            return NSNull()
        }
        addFolderMethod("folders.remove", grants: grants, writes: true) { root, path, _ in
            try FolderAccess.remove(try FolderAccess.target(root: root, path: path, followLast: false))
            return NSNull()
        }
    }

    /// A call on one granted folder: `{ folder, path }`. It finds the
    /// grant for the caller's notebook, then off the main thread resolves
    /// its bookmark and runs `body` with the folder and the path, inside
    /// the folder's security scope. A stale bookmark is made again; one
    /// whose data is unusable is dropped; an unreachable folder fails
    /// `unavailable` and keeps its grant.
    private func addFolderMethod(
        _ method: String, grants: FolderGrants, writes: Bool, needsPath: Bool = true, check: ParamsCheck? = nil,
        body: @escaping @Sendable (_ root: URL, _ path: String, _ params: [String: Any]) throws -> Any
    ) {
        addMethod(method, check: { params in
            guard let id = params["folder"] as? String, !id.isEmpty else {
                throw DeviceCallError("failed", "\(method) needs a folder id")
            }
            let path = params["path"]
            if needsPath || !(path == nil || path is NSNull) {
                guard let text = path as? String, !needsPath || !text.isEmpty else {
                    throw DeviceCallError("failed", "\(method) needs a path in the folder")
                }
            }
            try check?(params)
        }, contextHandler: { params, context, reply in
            let grant: FolderGrant
            let path = params["path"] as? String ?? ""
            do {
                let notebook = try Self.notebook(context, method)
                guard let id = params["folder"] as? String, let found = grants.grant(id, notebook: notebook) else {
                    throw DeviceCallError("denied", "\(method): this notebook has no such folder (it was revoked, or picked by another notebook)")
                }
                if writes, !found.writable {
                    throw DeviceCallError("denied", "\(method): \(found.name) was picked for reading only; pick it again with write: true")
                }
                if writes, path.split(separator: "/").allSatisfy({ $0 == "." }) {
                    throw DeviceCallError("denied", "\(method): that is the folder itself")
                }
                grant = found
            } catch {
                reply(.failure(Self.callError(error, method)))
                return nil
            }
            // `params` crosses to the work queue as what it holds: strings
            // and `{ base64 }` bytes.
            let sent = Unchecked(params)
            DispatchQueue.global(qos: .userInitiated).async {
                var fresh: Data?
                var drop = false
                let result: Result<Unchecked, DeviceCallError> = Result {
                    let resolved: (url: URL, stale: Bool, scoped: Bool)
                    do {
                        resolved = try FolderAccess.resolve(grant.bookmark)
                    } catch FolderAccess.Missing.unusable {
                        drop = true
                        throw DeviceCallError("unavailable", "\(grant.name)'s bookmark can't be read; pick it again")
                    } catch {
                        throw DeviceCallError("unavailable", "\(grant.name) can't be reached now (a disconnected drive or share, or a file provider not ready)")
                    }
                    let root = resolved.url
                    let scoped = root.startAccessingSecurityScopedResource()
                    defer { if scoped { root.stopAccessingSecurityScopedResource() } }
                    guard FolderAccess.exists(root).directory else {
                        throw DeviceCallError("unavailable", "\(grant.name) isn't there now; pick it again if it moved")
                    }
                    // The same kind again: a plain bookmark made where the
                    // scoped one failed would lose the sandbox's access.
                    if resolved.stale { fresh = try? FolderAccess.bookmark(root, scoped: resolved.scoped) }
                    return Unchecked(try body(root, path, sent.value as! [String: Any]))
                }.mapError { Self.callError($0, method) }
                let refreshed = fresh
                let dropped = drop
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if dropped { grants.revoke(grant.id) }
                        if let refreshed, let current = grants.grant(grant.id, notebook: grant.notebook) {
                            grants.keep(current.with(bookmark: refreshed, stamp: current.stamp))
                        }
                        reply(result.map(\.value))
                    }
                }
            }
            return nil
        })
    }

    /// Keeps the picked `url` for `notebook`, in place of the notebook's
    /// earlier grant of the same folder, which keeps its id.
    private static func keep(
        _ url: URL, writable: Bool, notebook: String, grants: FolderGrants, unlessChangedSince seen: String?
    ) throws -> FolderGrant {
        let bookmark: Data
        do {
            bookmark = try FolderAccess.bookmark(url)
        } catch {
            throw DeviceCallError("failed", "folders.pick: couldn't keep access to \(url.lastPathComponent): \(error.localizedDescription)")
        }
        let path = FolderAccess.realPath(of: url) ?? url.standardizedFileURL.path
        let earlier = grants.grants(for: notebook).first { grant in
            guard let other = (try? FolderAccess.resolve(grant.bookmark))?.url else { return false }
            return (FolderAccess.realPath(of: other) ?? other.standardizedFileURL.path) == path
        }
        let grant = FolderGrant(
            id: earlier?.id ?? UUID().uuidString, notebook: notebook, name: url.lastPathComponent,
            writable: writable, bookmark: bookmark)
        guard grants.keep(grant, unlessChangedSince: seen) else {
            throw DeviceCallError("failed", "folders.pick: the notebook changed while the picker was up, so the folder isn't kept; pick it again")
        }
        return grant
    }

    /// The notebook's stamp when a pick began, carried to its answer.
    private struct Seen {
        let stamp: String?
    }

    /// The notebook a folder call's kernel runs; without one, nothing to
    /// keep a folder for.
    private static func notebook(_ context: CallContext, _ method: String) throws -> String {
        guard let notebook = context.notebook else {
            throw DeviceCallError("denied", "\(method): the app hasn't said which notebook this kernel runs")
        }
        return notebook
    }

    private static func folderReply(_ grant: FolderGrant) -> [String: Any] {
        ["id": grant.id, "name": grant.name, "writable": grant.writable]
    }

    private nonisolated static func callError(_ error: Error, _ method: String) -> DeviceCallError {
        if let error = error as? DeviceCallError { return error }
        return DeviceCallError("failed", "\(method): \(error.localizedDescription)")
    }
}

/// A call's params or a reply value, which hold only property-list values
/// (strings, numbers, arrays, dictionaries), handed between queues.
private struct Unchecked: @unchecked Sendable {
    let value: Any
    init(_ value: Any) { self.value = value }
}
