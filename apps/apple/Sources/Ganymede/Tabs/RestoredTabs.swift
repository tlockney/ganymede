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
        /// mount, whether that server is on and verified.
        var isKnownMachine: (String) -> Bool
        /// `AppModel.routeLocalTarget`.
        var routeLocal: (WindowTarget) -> WindowTarget
    }

    struct Restored {
        /// Nil when no tab is left.
        var tabSet: RestorableTabSet?
        /// What the left-out page tabs showed.
        var droppedTargets: [WindowTarget]
    }

    static func restore(_ set: RestorableTabSet, in env: Environment) -> Restored {
        var kept: [(offset: Int, tab: RestorableTabSet.SavedTab)] = []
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
        return Restored(
            tabSet: RestorableTabSet(tabs: kept.map(\.tab), selectedIndex: index),
            droppedTargets: dropped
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

    /// Nil leaves the tab out.
    private static func restore(
        _ tab: RestorableTabSet.SavedTab, in env: Environment
    ) -> RestorableTabSet.SavedTab? {
        switch tab {
        case .page(let target, let sidebarRoot, let file):
            return page(target, sidebarRoot: sidebarRoot, file: file, in: env)
        case .editor(let request, _):
            if let machine = request.machine, !env.isKnownMachine(machine) { return nil }
            return tab
        case .terminal(let target, _):
            if case .server(let id, _) = target, !env.isKnownMachine(id.uuidString) { return nil }
            return tab
        case .reference:
            return tab
        }
    }

    private static func page(
        _ target: WindowTarget,
        sidebarRoot: String,
        file: RestorableTabSet.SavedFile?,
        in env: Environment
    ) -> RestorableTabSet.SavedTab? {
        switch target {
        case .console:
            return .page(target: target, sidebarRoot: sidebarRoot, file: file)
        case .folder:
            return .page(target: env.routeLocal(target), sidebarRoot: sidebarRoot)
        case .file(let url):
            let path = url.standardizedFileURL.path
            guard let file, let moved = movedPath(of: file, in: env) else {
                return .page(target: env.routeLocal(target), sidebarRoot: sidebarRoot, file: file)
            }
            return local(
                movedTo: moved, from: path, oldTarget: target, sidebarRoot: sidebarRoot,
                file: file, in: env)
        case .machineFile(let id, let machinePath):
            if id == ThisMacServer.backgroundMountID {
                // The background server's paths are under its root, which
                // only the saved file records: without one, the tab is
                // kept while that server is here, else left out.
                guard let file else {
                    return env.isKnownMachine(id)
                        ? .page(target: target, sidebarRoot: sidebarRoot) : nil
                }
                if let moved = movedPath(of: file, in: env) {
                    return local(
                        movedTo: moved, from: file.path, oldTarget: target,
                        sidebarRoot: sidebarRoot, file: file, in: env)
                }
                let url = URL(fileURLWithPath: file.path, isDirectory: false).standardizedFileURL
                return .page(target: env.routeLocal(.file(url)), sidebarRoot: sidebarRoot, file: file)
            }
            guard env.isKnownMachine(id) else { return nil }
            // A machine in Settings that is this Mac's own server: a file
            // moved within its root is followed there.
            if let file, file.path.hasSuffix(machinePath), let moved = movedPath(of: file, in: env) {
                let root = String(file.path.dropLast(machinePath.count))
                if moved.hasPrefix(root + "/"),
                   let next = WindowTarget.machine(id, path: String(moved.dropFirst(root.count)), isFolder: false) {
                    return .page(
                        target: next,
                        sidebarRoot: sidebar(sidebarRoot, old: target, new: next, oldPath: machinePath),
                        file: .init(path: moved, bookmark: file.bookmark))
                }
            }
            return .page(target: target, sidebarRoot: sidebarRoot, file: file)
        case .machineFolder(let id, _):
            return env.isKnownMachine(id) ? .page(target: target, sidebarRoot: sidebarRoot) : nil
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
    ) -> RestorableTabSet.SavedTab {
        let next = env.routeLocal(.file(URL(fileURLWithPath: moved, isDirectory: false)))
        return .page(
            target: next,
            sidebarRoot: sidebar(sidebarRoot, old: oldTarget, new: next, oldPath: oldPath),
            file: .init(path: moved, bookmark: file.bookmark))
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
