import DeviceBridge
import Foundation

// Copies of notebooks opted in to headless widget background refresh (#494).
// The sandboxed widget extension cannot read notebooks at arbitrary disk
// locations, so Settings › Device › Notebook Widgets copies opted-in
// notebooks into the App Group's `Widgets/` folder, keyed by each original
// notebook's path (mirroring `ShareNotebooks`). That path also keys the
// shared permission ledger and `PublishedWidgets`, so kept "Always" grants
// carry over and published output updates the same widget identity.

/// One notebook copied into the App Group for widget background refresh.
struct WidgetNotebook: Codable, Equatable, Identifiable, Sendable {
    /// The copy's file name in the folder (`<uuid>.ipynb`).
    var id: String
    /// Display name, without `.ipynb`.
    var name: String
    /// The original notebook's standardized path, which keys the ledger and
    /// published widgets.
    var path: String
}

/// Notebooks available for opt-in widget background refresh: copies in one
/// folder (`AppGroup.container()/Widgets/`), listed in `notebooks.json`.
struct WidgetNotebooks: Sendable {
    let folder: URL

    /// The App Group's store, or nil when this build isn't entitled to it.
    static func shared() -> WidgetNotebooks? {
        AppGroup.container().map { WidgetNotebooks(folder: $0.appendingPathComponent("Widgets", isDirectory: true)) }
    }

    private var index: URL { folder.appendingPathComponent("notebooks.json") }

    /// Strips a leading `/private` from Darwin's standard symlinked roots
    /// (`/private/var`, `/private/tmp`, `/private/etc`) so `/private/var/...`
    /// (from iOS `.fileImporter` or `realpath`) and `/var/...` (from
    /// `AppModel.serverRootFolder` / `AppKernels.resolve`) compare equal
    /// purely lexically inside the sandboxed widget extension (#494).
    static func normalizedDarwinPath(_ path: String) -> String {
        guard !path.isEmpty else { return "" }
        let std = path.hasPrefix("/") ? URL(fileURLWithPath: path).standardizedFileURL.path : path
        for prefix in ["/private/var", "/private/tmp", "/private/etc"] {
            if std == prefix { return String(std.dropFirst("/private".count)) }
            if std.hasPrefix(prefix + "/") { return String(std.dropFirst("/private".count)) }
        }
        return std
    }

    /// Returns all lexical spellings of `path` across Darwin `/var` ↔
    /// `/private/var` (plus `/tmp` and `/etc`), deduplicated in order.
    static func darwinPathSpellings(_ path: String) -> [String] {
        guard !path.isEmpty else { return [] }
        let std = path.hasPrefix("/") ? URL(fileURLWithPath: path).standardizedFileURL.path : path
        let stripped = normalizedDarwinPath(std)
        var result = [std]
        if stripped != std { result.append(stripped) }
        for root in ["/var", "/tmp", "/etc"] {
            if stripped == root || stripped.hasPrefix(root + "/") {
                let priv = "/private" + stripped
                if !result.contains(priv) { result.append(priv) }
            }
        }
        return result
    }

    func list() -> [WidgetNotebook] {
        guard let data = try? Data(contentsOf: index) else { return [] }
        return (try? JSONDecoder().decode([WidgetNotebook].self, from: data)) ?? []
    }

    /// The copy matching `path` (symmetrically across Darwin `/private/var` ↔
    /// `/var` spellings), if one has been added.
    func entry(for path: String) -> WidgetNotebook? {
        let target = Self.normalizedDarwinPath(path)
        return list().first { Self.normalizedDarwinPath($0.path) == target }
    }

    /// Adds or refreshes the copy for `url`. Normalizes Darwin `/private/var`
    /// paths so entries picked via `.fileImporter` on iOS match `AppKernels`
    /// paths consistently without creating duplicates.
    @discardableResult
    func add(_ url: URL, name: String? = nil) throws -> WidgetNotebook {
        let path = Self.normalizedDarwinPath(url.standardizedFileURL.path)
        var notebooks = list()
        let entry: WidgetNotebook
        if var existing = notebooks.first(where: { Self.normalizedDarwinPath($0.path) == path }) {
            existing.path = path
            if let name { existing.name = name }
            entry = existing
        } else {
            entry = WidgetNotebook(
                id: "\(UUID().uuidString).ipynb",
                name: name ?? url.deletingPathExtension().lastPathComponent,
                path: path
            )
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(contentsOf: url).write(to: folder.appendingPathComponent(entry.id), options: .atomic)
        notebooks.removeAll { $0.id == entry.id }
        notebooks.append(entry)
        try save(notebooks)
        return entry
    }

    /// Removes one copy by its copy `id`.
    func remove(_ id: String) throws {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(id))
        try save(list().filter { $0.id != id })
    }

    /// Removes every copy for `notebook` (exact path or any notebook strictly
    /// inside a deleted folder with `/` boundary, matching across Darwin
    /// `/private/var` ↔ `/var` spellings). Returns how many were removed.
    @discardableResult
    func remove(notebook path: String) throws -> Int {
        let target = Self.normalizedDarwinPath(path)
        let current = list()
        var kept: [WidgetNotebook] = []
        var removed: [WidgetNotebook] = []
        for entry in current {
            if PublishedWidgets.path(Self.normalizedDarwinPath(entry.path), isAtOrUnder: target) {
                removed.append(entry)
            } else {
                kept.append(entry)
            }
        }
        guard !removed.isEmpty else { return 0 }
        for entry in removed {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(entry.id))
        }
        try save(kept)
        return removed.count
    }

    /// Moves every copy whose original path is `old` or strictly inside `old`
    /// as a folder to `new` (matching across Darwin `/private/var` ↔ `/var`
    /// spellings). Returns how many entries moved.
    @discardableResult
    func move(from old: String, to new: String) throws -> Int {
        let oldNorm = Self.normalizedDarwinPath(old)
        let newNorm = Self.normalizedDarwinPath(new)
        let current = list()
        var moved = 0
        let updated = current.map { entry -> WidgetNotebook in
            let entryNorm = Self.normalizedDarwinPath(entry.path)
            guard let target = PublishedWidgets.movedPath(entryNorm, from: oldNorm, to: newNorm) else { return entry }
            moved += 1
            let name = URL(fileURLWithPath: target).deletingPathExtension().lastPathComponent
            return WidgetNotebook(id: entry.id, name: name, path: target)
        }
        guard moved > 0 else { return 0 }
        try save(updated)
        return moved
    }

    /// Drops copies whose original absolute path no longer exists on disk.
    /// Returns how many copies were removed.
    @discardableResult
    func pruneMissing(fileExists: (String) -> Bool = PublishedWidgets.defaultFileExists) throws -> Int {
        let current = list()
        var kept: [WidgetNotebook] = []
        var removed: [WidgetNotebook] = []
        for entry in current {
            if entry.path.hasPrefix("/"), !fileExists(entry.path) {
                removed.append(entry)
            } else {
                kept.append(entry)
            }
        }
        guard !removed.isEmpty else { return 0 }
        for entry in removed {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(entry.id))
        }
        try save(kept)
        return removed.count
    }

    /// The copy's `.ipynb` data.
    func data(for notebook: WidgetNotebook) throws -> Data {
        try Data(contentsOf: folder.appendingPathComponent(notebook.id))
    }

    /// The copy's `.ipynb` data for `path`, or nil when not copied.
    func data(forPath path: String) throws -> Data? {
        guard let entry = entry(for: path) else { return nil }
        return try data(for: entry)
    }

    private func save(_ notebooks: [WidgetNotebook]) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let sorted = notebooks.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        try JSONEncoder().encode(sorted).write(to: index, options: .atomic)
    }
}
