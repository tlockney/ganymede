import DeviceBridge
import Foundation

/// Keeps published notebook widgets (`UserDefaultsWidgetStore`) and opt-in
/// background-refresh copies (`WidgetNotebooks`) in sync when local notebooks
/// or folders are deleted, renamed, or disappear outside the app (#494).
@MainActor
enum WidgetCleanup {
    /// Removes published widgets and background-refresh copies for a deleted
    /// or trashed local file or folder URL. Checks both standardized, Darwin
    /// `/private/var` ↔ `/var`, and POSIX `realpath`-canonicalized parent
    /// spellings (`resolvedPath`, captured before deletion).
    @discardableResult
    static func notebookDeleted(
        at url: URL,
        resolvedPath: String? = nil,
        store: WidgetStore? = nil,
        copies: WidgetNotebooks? = nil
    ) -> Int {
        guard url.isFileURL else { return 0 }
        let paths = pathSpellings(for: url, canonicalPath: resolvedPath)
        var removed = 0
        if let resolvedStore = store ?? defaultStore() {
            let published = PublishedWidgets(store: resolvedStore)
            for path in paths {
                removed += published.remove(notebook: path)
            }
        }
        if let resolvedCopies = copies ?? WidgetNotebooks.shared() {
            for path in paths {
                _ = try? resolvedCopies.remove(notebook: path)
            }
        }
        return removed
    }

    /// Moves published widgets and background-refresh copies when a local
    /// notebook or folder is renamed or moved. Maps across standardized,
    /// Darwin `/private/var` ↔ `/var`, and POSIX `realpath`-canonicalized
    /// parent spellings so entries stored under any spelling follow the move.
    @discardableResult
    static func notebookMoved(
        from oldURL: URL,
        to newURL: URL,
        oldResolvedPath: String? = nil,
        store: WidgetStore? = nil,
        copies: WidgetNotebooks? = nil
    ) -> Int {
        guard oldURL.isFileURL, newURL.isFileURL else { return 0 }
        let pairs = movedSpellingPairs(from: oldURL, to: newURL, oldCanonical: oldResolvedPath)
        var moved = 0
        if let resolvedStore = store ?? defaultStore() {
            let published = PublishedWidgets(store: resolvedStore)
            for (old, new) in pairs {
                moved += published.move(from: old, to: new)
            }
        }
        if let resolvedCopies = copies ?? WidgetNotebooks.shared() {
            for (old, new) in pairs {
                _ = try? resolvedCopies.move(from: old, to: new)
            }
        }
        return moved
    }

    /// Moves only App Group background-refresh copies (used when `DeviceBridge`
    /// already moved `PublishedWidgets`).
    @discardableResult
    static func copiesMoved(
        from old: String,
        to new: String,
        copies: WidgetNotebooks? = nil
    ) -> Int {
        guard !old.isEmpty, !new.isEmpty, old != new,
              let resolvedCopies = copies ?? WidgetNotebooks.shared()
        else { return 0 }
        return (try? resolvedCopies.move(from: old, to: new)) ?? 0
    }

    /// Notebook Widgets were turned off: forgets everything published, so a
    /// widget placed earlier doesn't keep showing old content and turning the
    /// switch back on starts clean. Background-refresh copies stay: they are
    /// the person's setup, not published content, and nothing runs from them
    /// while the switch is off (#494).
    @discardableResult
    static func switchedOff(store: WidgetStore? = nil) -> Int {
        guard let resolvedStore = store ?? defaultStore() else { return 0 }
        return PublishedWidgets(store: resolvedStore).removeAll()
    }

    /// The Notebook Widgets switch changed. Off clears everything published;
    /// on leaves the store alone. Either way `reload` runs so placed widgets
    /// pick up the new state at once (#494).
    static func switchChanged(
        enabled: Bool,
        store: WidgetStore? = nil,
        reload: () -> Void
    ) {
        if !enabled { switchedOff(store: store) }
        reload()
    }

    /// Removes only App Group background-refresh copies (used when
    /// `DeviceBridge` already removed `PublishedWidgets`).
    @discardableResult
    static func copiesDeleted(
        path: String,
        copies: WidgetNotebooks? = nil
    ) -> Int {
        guard !path.isEmpty, let resolvedCopies = copies ?? WidgetNotebooks.shared() else { return 0 }
        return (try? resolvedCopies.remove(notebook: path)) ?? 0
    }

    /// Prunes published widget entries and background-refresh copies whose
    /// absolute path no longer exists on disk (e.g. deleted in Finder,
    /// Terminal, or git).
    @discardableResult
    static func pruneMissing(
        store: WidgetStore? = nil,
        copies: WidgetNotebooks? = nil,
        fileExists: (String) -> Bool = PublishedWidgets.defaultFileExists
    ) -> Int {
        var removed = 0
        if let resolvedStore = store ?? defaultStore() {
            removed += PublishedWidgets(store: resolvedStore).pruneMissing(fileExists: fileExists)
        }
        if let resolvedCopies = copies ?? WidgetNotebooks.shared() {
            _ = try? resolvedCopies.pruneMissing(fileExists: fileExists)
        }
        return removed
    }

    static func defaultStore() -> WidgetStore? {
        guard let group = AppGroup.defaults() else { return nil }
        return UserDefaultsWidgetStore(defaults: group, widgetKind: AppGroup.widgetKind)
    }

    /// Resolves symlinks on the parent directory using POSIX `realpath`
    /// (`FileStamp.canonical`, which preserves `/private/var/...` on Darwin
    /// unlike Foundation's `resolvingSymlinksInPath()`), without following a
    /// leaf symlink onto its target file.
    nonisolated static func parentCanonicalPath(for url: URL) -> String {
        let std = url.standardizedFileURL
        guard std.path != "/" else { return "/" }
        let parent = FileStamp.canonical(std.deletingLastPathComponent())
        let prefix = parent == "/" ? "" : parent
        return prefix + "/" + std.lastPathComponent
    }

    private static func pathSpellings(for url: URL, canonicalPath: String?) -> [String] {
        var result: [String] = []
        func appendUnique(_ candidates: [String]) {
            for candidate in candidates where !candidate.isEmpty && !result.contains(candidate) {
                result.append(candidate)
            }
        }
        let std = url.standardizedFileURL.path
        appendUnique(WidgetNotebooks.darwinPathSpellings(std))
        let canonical = canonicalPath ?? Self.parentCanonicalPath(for: url)
        appendUnique(WidgetNotebooks.darwinPathSpellings(canonical))
        return result
    }

    private static func movedSpellingPairs(from oldURL: URL, to newURL: URL, oldCanonical: String?) -> [(String, String)] {
        var pairs: [(String, String)] = []
        func add(_ old: String, _ new: String) {
            guard !old.isEmpty, !new.isEmpty, old != new else { return }
            if !pairs.contains(where: { $0.0 == old && $0.1 == new }) {
                pairs.append((old, new))
            }
        }
        func privateDarwinPath(_ normalized: String) -> String {
            for root in ["/var", "/tmp", "/etc"] where normalized == root || normalized.hasPrefix(root + "/") {
                return "/private" + normalized
            }
            return normalized
        }
        func addDarwinVariants(_ old: String, _ new: String) {
            add(old, new)
            let oldNorm = WidgetNotebooks.normalizedDarwinPath(old)
            let newNorm = WidgetNotebooks.normalizedDarwinPath(new)
            add(oldNorm, newNorm)
            add(privateDarwinPath(oldNorm), privateDarwinPath(newNorm))
        }

        let oldStd = oldURL.standardizedFileURL.path
        let newStd = newURL.standardizedFileURL.path
        addDarwinVariants(oldStd, newStd)

        let oldCanon = oldCanonical ?? Self.parentCanonicalPath(for: oldURL)
        let newCanon = Self.parentCanonicalPath(for: newURL)
        addDarwinVariants(oldCanon, newCanon)

        return pairs
    }
}
