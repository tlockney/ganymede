import Foundation

/// What a saved tab set restores to now (#1224): local notebooks are found
/// where they are now, this Mac's tabs go to the server that serves them
/// today, and tabs of machines no longer in Settings are left out.
enum RestoredTabs {
    /// What the rules ask about the Mac, injected so tests answer.
    struct Environment {
        var fileExists: (String) -> Bool
        var resolveBookmark: (Data) -> URL?
        /// Whether a machine is in Settings. For the background server's
        /// mount, whether that server is turned on
        /// (`BackgroundServerRouting.keepsBackgroundTabs`).
        var isKnownMachine: (String) -> Bool
        /// Whether a remote in Settings has SSH, which a remote without a
        /// server has alone.
        var isSSHHost: (UUID) -> Bool
        /// Whether a remote is verified as this Mac's own server now.
        var isVerifiedThisMac: (String) -> Bool
        /// `AppModel.routeLocalTarget`.
        var routeLocal: (WindowTarget) -> WindowTarget
    }

    struct Restored {
        /// Nil when no tab is left.
        var tabSet: RestorableTabSet?
        /// What the left-out page tabs showed.
        var droppedTargets: [WindowTarget]
        /// For a page tab whose notebook moved, now or before the page could
        /// be told, by its index in `tabSet`.
        var moves: [Int: Move] = [:]
        /// Their old paths alone.
        var movedFrom: [Int: String] { moves.mapValues(\.from) }
    }

    struct Move: Equatable {
        /// The old path on the server the tab now opens on, `/`-led, so the
        /// page moves what it keeps by path.
        var from: String
        /// When an earlier launch found it; nil when this one did.
        var at: Date?
    }

    /// A tab as it restores, with its notebook's move.
    private typealias Outcome = (tab: RestorableTabSet.SavedTab, move: Move?)

    /// The move saved with the tab, which the page hadn't applied.
    private static func pending(_ file: RestorableTabSet.SavedFile?) -> Move? {
        file.flatMap { file in file.movedFrom.map { Move(from: $0, at: file.movedAt) } }
    }

    static func restore(_ set: RestorableTabSet, in env: Environment) -> Restored {
        var kept: [(offset: Int, outcome: Outcome)] = []
        var dropped: [WindowTarget] = []
        for (offset, tab) in set.tabs.enumerated() {
            if let restored = restore(tab, in: env) {
                kept.append((offset, restored))
            } else if case .page(let target, _, _) = tab {
                dropped.append(target)
            }
        }
        guard !kept.isEmpty else { return Restored(tabSet: nil, droppedTargets: dropped) }
        // The selected tab, else its nearest surviving neighbour (the one
        // after it when two are as near).
        let wanted = set.clampedSelectedIndex
        let index = kept.indices.min { a, b in
            let da = abs(kept[a].offset - wanted), db = abs(kept[b].offset - wanted)
            return da != db ? da < db : kept[a].offset > kept[b].offset
        } ?? 0
        var moves: [Int: Move] = [:]
        for (position, entry) in kept.enumerated() {
            moves[position] = entry.outcome.move
        }
        return Restored(
            tabSet: RestorableTabSet(tabs: kept.map { $0.outcome.tab }, selectedIndex: index),
            droppedTargets: dropped,
            moves: moves
        )
    }

    /// Resolves a bookmark without asking the person or mounting a volume,
    /// so launch can't hang or prompt.
    static func resolveBookmark(_ data: Data) -> URL? {
        var stale = false
        return try? URL(
            resolvingBookmarkData: data,
            options: [.withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &stale
        )
    }

    /// A tab whose notebook the page knows by the same path as before.
    private static func same(_ tab: RestorableTabSet.SavedTab) -> Outcome { (tab, nil) }

    /// A tab whose notebook hasn't moved since it was saved: a move still
    /// pending goes with it while it opens on the same server and path.
    private static func unmoved(
        _ next: WindowTarget, was: WindowTarget, sidebarRoot: String,
        file: RestorableTabSet.SavedFile?
    ) -> Outcome {
        (.page(target: next, sidebarRoot: sidebarRoot, file: file), next == was ? pending(file) : nil)
    }

    /// Nil leaves the tab out.
    private static func restore(
        _ tab: RestorableTabSet.SavedTab, in env: Environment
    ) -> Outcome? {
        switch tab {
        case .page(let target, let sidebarRoot, let file):
            return page(target, sidebarRoot: sidebarRoot, file: file, in: env)
        case .editor(let request, _):
            if let machine = request.machine, !env.isKnownMachine(machine) { return nil }
            return same(tab)
        case .terminal(let target, _):
            switch target {
            case .server(let id, _) where !env.isKnownMachine(id.uuidString): return nil
            case .ssh(let id) where !env.isSSHHost(id): return nil
            default: break
            }
            return same(tab)
        case .reference:
            return same(tab)
        }
    }

    private static func page(
        _ target: WindowTarget,
        sidebarRoot: String,
        file: RestorableTabSet.SavedFile?,
        in env: Environment
    ) -> Outcome? {
        switch target {
        case .console:
            return same(.page(target: target, sidebarRoot: sidebarRoot, file: file))
        case .folder:
            return same(.page(target: env.routeLocal(target), sidebarRoot: sidebarRoot))
        case .file(let url):
            let path = url.standardizedFileURL.path
            guard let file, let moved = movedPath(of: file, in: env) else {
                return unmoved(env.routeLocal(target), was: target, sidebarRoot: sidebarRoot, file: file)
            }
            return local(
                movedTo: moved, from: path, oldTarget: target, sidebarRoot: sidebarRoot,
                file: file, in: env)
        case .machineFile(let id, let machinePath):
            if id == ThisMacServer.backgroundMountID {
                // The background server's paths are under its root, which
                // only the saved file records: without one, the tab is
                // kept while that server is turned on, else left out.
                guard let file else {
                    return env.isKnownMachine(id)
                        ? same(.page(target: target, sidebarRoot: sidebarRoot)) : nil
                }
                if let moved = movedPath(of: file, in: env) {
                    return local(
                        movedTo: moved, from: file.path, oldTarget: target,
                        sidebarRoot: sidebarRoot, file: file, in: env)
                }
                let url = URL(fileURLWithPath: file.path, isDirectory: false).standardizedFileURL
                return unmoved(
                    env.routeLocal(.file(url)), was: target, sidebarRoot: sidebarRoot, file: file)
            }
            guard env.isKnownMachine(id) else { return nil }
            // A remote keeps its id when its address is edited, so its file
            // is used only while its server is this Mac's own.
            guard env.isVerifiedThisMac(id) else {
                return same(.page(target: target, sidebarRoot: sidebarRoot, file: file))
            }
            // A file moved within that server's root is followed there.
            if let file, file.path.hasSuffix(machinePath), let moved = movedPath(of: file, in: env) {
                let root = String(file.path.dropLast(machinePath.count))
                if moved.hasPrefix(root + "/"),
                   let next = WindowTarget.machine(id, path: String(moved.dropFirst(root.count)), isFolder: false) {
                    let tab = RestorableTabSet.SavedTab.page(
                        target: next,
                        sidebarRoot: sidebar(sidebarRoot, old: target, new: next, oldPath: machinePath),
                        file: .init(path: moved, bookmark: file.bookmark))
                    // Moved again before the page was told: from the
                    // path it knows.
                    return (tab, pending(file) ?? Move(from: machinePath))
                }
            }
            return unmoved(target, was: target, sidebarRoot: sidebarRoot, file: file)
        case .machineFolder(let id, _):
            return env.isKnownMachine(id)
                ? same(.page(target: target, sidebarRoot: sidebarRoot)) : nil
        }
    }

    /// Where the saved file is now, when it is no longer at its path and
    /// its bookmark finds it somewhere other than a Trash.
    private static func movedPath(
        of file: RestorableTabSet.SavedFile, in env: Environment
    ) -> String? {
        guard !env.fileExists(file.path),
              let data = file.bookmark,
              let url = env.resolveBookmark(data)?.standardizedFileURL,
              !url.pathComponents.contains(where: { $0 == ".Trash" || $0 == ".Trashes" }),
              url.path != file.path,
              env.fileExists(url.path)
        else { return nil }
        return url.path
    }

    private static func local(
        movedTo moved: String,
        from oldPath: String,
        oldTarget: WindowTarget,
        sidebarRoot: String,
        file: RestorableTabSet.SavedFile,
        in env: Environment
    ) -> Outcome {
        let next = env.routeLocal(.file(URL(fileURLWithPath: moved, isDirectory: false)))
        let tab = RestorableTabSet.SavedTab.page(
            target: next,
            sidebarRoot: sidebar(sidebarRoot, old: oldTarget, new: next, oldPath: oldPath),
            file: .init(path: moved, bookmark: file.bookmark))
        // The old path as the server the tab now opens on had it: the
        // app's own serves absolute paths; the background server's are
        // under its root, known only from a tab that was on it.
        // A move still pending there is the older, and the one the page
        // hasn't applied.
        let move: Move? = switch (oldTarget, next) {
        case (.file, .file): pending(file) ?? Move(from: oldPath)
        case (_, .file): Move(from: oldPath)
        case (.machineFile(let was, let path), .machineFile(let now, _)) where was == now:
            pending(file) ?? Move(from: path)
        default: nil
        }
        return (tab, move)
    }

    /// The new parent folder when the saved sidebar root was the old one,
    /// else the saved root. `oldPath` is the file's old path, which names
    /// the parent as this Mac's folder.
    private static func sidebar(
        _ saved: String, old: WindowTarget, new: WindowTarget, oldPath: String
    ) -> String {
        let oldParent = URL(fileURLWithPath: oldPath).deletingLastPathComponent().path
        guard saved == oldParent || saved == FolderEntry.storageKey(old.folder) else { return saved }
        return FolderEntry.storageKey(new.folder)
    }
}
