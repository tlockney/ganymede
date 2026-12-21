import DeviceBridge
import Foundation

// The notebooks the share sheet offers (#435, #476, ganymede-device phase 4.3;
// a spike). The app copies a notebook into the App Group's container when
// the person offers it in Settings › Device; the share extension, sandboxed, reads the copies
// and runs one on what was shared. Each copy keeps the original's path,
// which keys the permission ledger, so a kept "always" carries over.
// Saving an offered notebook in the app refreshes its copy; renaming or moving
// it (or an enclosing folder) updates its stored path so kept answers follow.

/// A notebook the share sheet offers.
struct ShareNotebook: Codable, Equatable, Identifiable {
    /// The copy's file name in the folder.
    var id: String
    /// What the share sheet lists.
    var name: String
    /// The original's path, which keys the ledger, folders and secrets.
    var path: String
}

/// The offered notebooks: copies in one folder, listed in notebooks.json.
struct ShareNotebooks {
    /// Posted whenever `notebooks.json` or an offered copy is updated in this
    /// process so open Settings windows reload live (#476).
    static let didChangeNotification = Notification.Name("ShareNotebooksDidChange")

    let folder: URL

    /// The App Group's, or nil when this build isn't entitled to it.
    static func shared() -> ShareNotebooks? {
        AppGroup.container().map { ShareNotebooks(folder: $0.appendingPathComponent("Share", isDirectory: true)) }
    }

    private var index: URL { folder.appendingPathComponent("notebooks.json") }

    func list() -> [ShareNotebook] {
        guard let data = try? Data(contentsOf: index) else { return [] }
        return (try? JSONDecoder().decode([ShareNotebook].self, from: data)) ?? []
    }

    /// Offers the notebook at `url`, or refreshes its copy if it's offered
    /// already.
    @discardableResult
    func add(_ url: URL, name: String? = nil) throws -> ShareNotebook {
        let path = url.standardizedFileURL.path
        var notebooks = list()
        let entry = notebooks.first { $0.path == path }
            ?? ShareNotebook(id: "\(UUID().uuidString).ipynb", name: name ?? url.deletingPathExtension().lastPathComponent, path: path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(contentsOf: url).write(to: folder.appendingPathComponent(entry.id), options: .atomic)
        notebooks.removeAll { $0.id == entry.id }
        notebooks.append(entry)
        try save(notebooks)
        return entry
    }

    func remove(_ id: String) throws {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(id))
        try save(list().filter { $0.id != id })
    }

    /// Refreshes the stored copy for `url` if (and only if) `url` is already
    /// in the offered list (#476). Returns `true` when refreshed, `false` for
    /// non-offered notebooks (a fast no-op).
    @discardableResult
    func refresh(at url: URL) throws -> Bool {
        let notebooks = list()
        guard !notebooks.isEmpty else { return false }
        let target = url.standardizedFileURL.path
        let canonicalTarget = FileStamp.canonical(url)
        let matching = notebooks.filter { entry in
            entry.path == target || FileStamp.canonical(entry.path) == canonicalTarget
        }
        guard !matching.isEmpty else { return false }
        let data = try Data(contentsOf: url)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var updated = false
        for entry in matching {
            let copy = folder.appendingPathComponent(entry.id)
            if (try? Data(contentsOf: copy)) != data {
                try data.write(to: copy, options: .atomic)
                updated = true
            }
        }
        if updated {
            NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
        }
        return true
    }

    /// Updates any offered notebook at or inside `oldURL` to its new path
    /// under `newURL`, as `PermissionLedger.move` does for kept answers (#476).
    @discardableResult
    func move(from oldURL: URL, to newURL: URL) throws -> Bool {
        try move(from: oldURL.standardizedFileURL.path, to: newURL.standardizedFileURL.path)
    }

    /// Updates any offered notebook at or inside `oldPath` to its new path
    /// under `newPath`. Matches either the exact path or a descendant with a
    /// `/` boundary so `/a/b` never matches `/a/bar.ipynb`. When a notebook's
    /// display `name` matched its old filename stem, `name` follows the new
    /// stem. If the destination file exists on disk, its copy is refreshed too.
    @discardableResult
    func move(from oldPath: String, to newPath: String) throws -> Bool {
        let old = Self.trimTrailingSlash(oldPath)
        let new = Self.trimTrailingSlash(newPath)
        guard !old.isEmpty, old != "/", !new.isEmpty, new != "/", old != new else { return false }
        var notebooks = list()
        guard !notebooks.isEmpty else { return false }

        var movedIDs: Set<String> = []
        var movedDestinations: Set<String> = []
        var canonicalOld: String?

        for index in notebooks.indices {
            let current = notebooks[index]
            let updatedPath: String?
            if let direct = Self.movedPath(current.path, from: old, to: new) {
                updatedPath = direct
            } else {
                let resolvedOld = canonicalOld ?? Self.canonicalResolvingAncestors(old)
                canonicalOld = resolvedOld
                let resolvedCurrent = Self.canonicalResolvingAncestors(current.path)
                updatedPath = Self.movedPath(resolvedCurrent, from: resolvedOld, to: new)
            }
            guard let updatedPath else { continue }
            let oldStem = URL(fileURLWithPath: current.path).deletingPathExtension().lastPathComponent
            let newStem = URL(fileURLWithPath: updatedPath).deletingPathExtension().lastPathComponent
            let updatedName = current.name == oldStem ? newStem : current.name
            notebooks[index] = ShareNotebook(id: current.id, name: updatedName, path: updatedPath)
            movedIDs.insert(current.id)
            movedDestinations.insert(updatedPath)

            let destinationURL = URL(fileURLWithPath: updatedPath)
            if let data = try? Data(contentsOf: destinationURL) {
                let copy = folder.appendingPathComponent(current.id)
                if (try? Data(contentsOf: copy)) != data {
                    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                    try data.write(to: copy, options: .atomic)
                }
            }
        }

        guard !movedIDs.isEmpty else { return false }
        // Drop any stale entry previously occupying a moved destination path
        // (matching canonical spellings too so symlinked duplicates are removed).
        let canonicalDestinations = Set(movedDestinations.map { Self.canonicalResolvingAncestors($0) })
        let isDisplaced: (ShareNotebook) -> Bool = { entry in
            !movedIDs.contains(entry.id) && (
                movedDestinations.contains(entry.path)
                    || canonicalDestinations.contains(Self.canonicalResolvingAncestors(entry.path))
            )
        }
        for displaced in notebooks where isDisplaced(displaced) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(displaced.id))
        }
        notebooks.removeAll(where: isDisplaced)
        try save(notebooks)
        return true
    }

    /// The copy's `.ipynb` data.
    func data(for notebook: ShareNotebook) throws -> Data {
        try Data(contentsOf: folder.appendingPathComponent(notebook.id))
    }

    private func save(_ notebooks: [ShareNotebook]) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try JSONEncoder().encode(notebooks.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending })
            .write(to: index, options: .atomic)
        NotificationCenter.default.post(name: Self.didChangeNotification, object: nil)
    }

    private static func movedPath(_ path: String, from old: String, to new: String) -> String? {
        if path == old { return new }
        if path.hasPrefix(old + "/") { return new + path.dropFirst(old.count) }
        return nil
    }

    private static func trimTrailingSlash(_ path: String) -> String {
        var trimmed = path
        while trimmed.count > 1, trimmed.hasSuffix("/") {
            trimmed.removeLast()
        }
        return trimmed
    }

    /// Resolves symlinks on the deepest existing ancestor of `path` using
    /// `FileStamp.canonical`, then re-appends the remaining path components,
    /// so moved-away paths still match across `/var` vs `/private/var` or
    /// `/tmp` vs `/private/tmp`.
    private static func canonicalResolvingAncestors(_ path: String) -> String {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        var current = url
        var trailing: [String] = []
        let fm = FileManager.default
        while current.path != "/", !fm.fileExists(atPath: current.path) {
            trailing.append(current.lastPathComponent)
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            current = parent
        }
        var resolved = FileStamp.canonical(current)
        for component in trailing.reversed() {
            resolved = resolved == "/" ? "/\(component)" : "\(resolved)/\(component)"
        }
        return trimTrailingSlash(resolved)
    }
}
