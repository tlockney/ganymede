import Foundation
import Observation

/// Does what a `ganymede://open` link asks on iPad and iPhone (#640), as
/// `AppURLHandler` does on the Mac: opens the notebook when it is in the
/// folder the app has open or one the person granted (`LinkFolders`), asks
/// before switching to another granted folder, and says how to grant a
/// folder when it isn't in any. `run` and `new` work only on the Mac. The
/// x-callback answers are never opened: nothing here runs code or has an
/// answer to give. Free of the app's model, so tests can run it; the app
/// gives it the open folder and the actions at each call.
@MainActor
@Observable
final class LinkOpener {
    /// A question or an error for the person, shown as an alert.
    struct Notice: Identifiable {
        enum Action {
            case dismiss
            case grant(AppURL)
            case switchFolder(FolderSwitch)
        }

        let id = UUID()
        var title: String
        var message: String
        var action: Action
    }

    /// A notebook in a granted folder (or the app's own Documents folder)
    /// other than the open one.
    struct FolderSwitch {
        /// The target folder.
        var folder: URL
        /// The notebook's path in it (relative to `folder`, or full virtual
        /// path when already parked for a mounted folder).
        var apiPath: String
        /// True in multi-root mode when confirming adds `folder` as a live
        /// mount without restarting the server or switching away from other
        /// folders (#465).
        var addsMount: Bool = false
        /// True when parked on a multi-root server (#465), whose single server
        /// hosts every mounted folder (so a boot failure on the server root
        /// applies to any pending mount).
        var isMultiRoot: Bool = false
        /// True for the app's built-in Documents folder, which needs no
        /// `LinkFolderStore` bookmark grant to switch back to (#1002).
        var isBuiltIn = false
    }

    var notice: Notice?

    /// Runs a closure once whatever is being dismissed is gone; for the
    /// notices posted after a picker or from an alert's own action, which
    /// SwiftUI drops if they come while another presentation closes.
    typealias Scheduler = @MainActor (@escaping @MainActor () -> Void) -> Void
    @ObservationIgnored var later: Scheduler

    @ObservationIgnored private let store: LinkFolderStore
    @ObservationIgnored private let isUbiquitous: (URL) -> Bool
    /// Starts an iCloud download (`checkNotebook`); replaced in tests.
    @ObservationIgnored private let startDownload: (URL) throws -> Void
    /// The link to open again once the person grants a folder.
    @ObservationIgnored private var grantFor: AppURL?
    /// The notebook to open once the page of the server on `folder` is up.
    @ObservationIgnored private(set) var pending: FolderSwitch?

    init(
        store: LinkFolderStore = .shared,
        isUbiquitous: @escaping (URL) -> Bool = LinkFolders.isUbiquitousItem,
        startDownload: @escaping (URL) throws -> Void = { try FileManager.default.startDownloadingUbiquitousItem(at: $0) },
        later: @escaping Scheduler = { work in work() }
    ) {
        self.store = store
        self.isUbiquitous = isUbiquitous
        self.startDownload = startDownload
        self.later = later
    }

    /// Whether `url` is a Shortcuts callback (ganymede-device#40), which
    /// `KernelHost.shortcuts` takes, not a link to open.
    nonisolated static func isShortcutsCallback(_ url: URL) -> Bool {
        url.host?.lowercased() == AppURL.shortcutsCallbackHost
    }

    /// A `ganymede://` URL that isn't a Shortcuts callback. `root` is the
    /// folder the app serves; `openFiles` lists the text files open for
    /// editing (a folder switch would break them); `show` opens a notebook
    /// in the folder the app serves, by its path.
    /// `root` is the folder the app serves, as last asked for; `served`
    /// the folder its running server was started on (nil while none is
    /// up). They differ during a restart.
    func handle(
        _ url: URL,
        root: URL,
        served: URL?,
        mounts: MountTable? = nil,
        openFiles: () -> [String],
        openSettings: (SettingsTab?) -> Void = { _ in },
        remotes: [Remote] = [],
        openMachine: (Remote, String) -> Void = { _, _ in },
        show: (String) -> Void
    ) {
        pending = nil
        let request: AppURL
        do {
            request = try AppURL(url)
        } catch {
            fail(error)
            return
        }
        // A notebook on a connected machine (#1385): nothing here is this
        // device's folder, so no grant or folder switch is involved.
        if case .openRemote(let link) = request.command {
            if let remote = RemoteLink.match(link, in: remotes) {
                openMachine(remote, link.path)
            } else {
                fail(AppURLError.noMachine(link.server))
            }
            return
        }
        open(
            request, root: root, served: served, mounts: mounts, openFiles: openFiles,
            openSettings: openSettings, deferNotices: false, show: show
        )
    }

    nonisolated static let linkFailureTitle = "Ganymede couldn’t open the link"
    nonisolated static let notebookFailureTitle = "Ganymede couldn’t open the notebook"

    /// Opens a local notebook URL requested by an App Intent (`OpenNotebookIntent`
    /// or `NewNotebookIntent`, #1002): in multi-root mode (`mounts != nil`) opens
    /// directly across any mounted folder or asks to add a granted folder to the
    /// sidebar (#465); in single-root mode opens directly when inside `root`,
    /// asks to switch when inside `documents`, or delegates to granted folders.
    func openIntent(
        _ fileURL: URL,
        root: URL,
        served: URL?,
        mounts: MountTable? = nil,
        documents: URL?,
        openFiles: () -> [String],
        show: (String) -> Void
    ) {
        pending = nil
        if let mounts {
            let path = fileURL.standardizedFileURL.path
            openMultiRoot(
                AppURL(command: .open(path: path)),
                target: .path(path),
                mounts: mounts,
                served: served,
                deferNotices: false,
                failureTitle: Self.notebookFailureTitle,
                show: show
            )
            return
        }
        let resolved = AppURL.resolvedURL(fileURL)
        if let path = LinkFolders.relativePath(of: resolved, in: root) {
            do {
                try LinkFolders.checkNotebook(resolved, isUbiquitous: isUbiquitous, startDownload: startDownload)
                showWhenServed(path, root: root, served: served, show: show)
            } catch {
                fail(error, title: Self.notebookFailureTitle)
            }
            return
        }
        if let documents, let relative = LinkFolders.relativePath(of: resolved, in: documents) {
            do {
                try LinkFolders.checkNotebook(resolved, isUbiquitous: isUbiquitous, startDownload: startDownload)
            } catch {
                fail(error, title: Self.notebookFailureTitle)
                return
            }
            if let openFile = openFiles().first {
                fail(LinkFolderError.openFile(URL(fileURLWithPath: openFile).lastPathComponent), title: Self.notebookFailureTitle)
                return
            }
            let name = resolved.deletingPathExtension().lastPathComponent
            let folder = documents.lastPathComponent
            let current = root.lastPathComponent
            post(Notice(
                title: "Open “\(name)” from “\(folder)”?",
                message: "Ganymede will switch from the folder “\(current)” to “\(folder)”. Kernels running in “\(current)” stop.",
                action: .switchFolder(FolderSwitch(folder: documents, apiPath: relative, isBuiltIn: true))
            ), deferred: false)
            return
        }
        open(
            AppURL(command: .open(path: fileURL.standardizedFileURL.path)),
            root: root,
            served: served,
            openFiles: openFiles,
            deferNotices: false,
            failureTitle: Self.notebookFailureTitle,
            show: show
        )
    }

    private func open(
        _ request: AppURL,
        root: URL,
        served: URL?,
        mounts: MountTable? = nil,
        openFiles: () -> [String],
        openSettings: (SettingsTab?) -> Void = { _ in },
        deferNotices: Bool,
        failureTitle: String = LinkOpener.linkFailureTitle,
        show: (String) -> Void
    ) {
        if request.dispatchSettings(openSettings) { return }
        let target: LinkFolders.Target
        switch request.command {
        case .open(let path): target = .path(path)
        case .openInFolder(let folder, let file): target = .inFolder(folder: folder, file: file)
        case .openRemote(let link): return fail(AppURLError.noMachine(link.server), title: failureTitle, deferred: deferNotices)
        case .new: return fail(AppURLError.macOnly("new"), title: failureTitle, deferred: deferNotices)
        case .run: return fail(AppURLError.macOnly("run"), title: failureTitle, deferred: deferNotices)
        case .settings: return
        }

        if let mounts {
            openMultiRoot(
                request, target: target, mounts: mounts, served: served,
                deferNotices: deferNotices, failureTitle: failureTitle, show: show
            )
            return
        }

        // The open folder first, with no bookmark resolved: a file in it
        // needs no grant. A folder name a granted folder also has goes the
        // long way, to tell whether it is ambiguous.
        var namedByAGrant = false
        if case .inFolder(let name, _) = target { namedByAGrant = store.folders.contains { $0.name == name } }
        var inRoot: (folder: URL, file: URL)?
        if !namedByAGrant {
            do {
                inRoot = try LinkFolders.resolve(target, root: root, granted: [])
            } catch LinkFolderError.notGranted {
                // Not in the open folder: the granted ones, below.
            } catch {
                return fail(error, title: failureTitle, deferred: deferNotices)
            }
        }
        if let found = inRoot {
            do {
                try LinkFolders.checkNotebook(found.file, isUbiquitous: isUbiquitous, startDownload: startDownload)
                guard let path = LinkFolders.relativePath(of: found.file, in: root) else { throw LinkFolderError.notGranted }
                showWhenServed(path, root: root, served: served, show: show)
            } catch {
                fail(error, title: failureTitle, deferred: deferNotices)
            }
            return
        }

        let found: (folder: URL, file: URL, relative: String?)
        do {
            // Read inside the folders' access: the file is checked, and
            // its path in the folder worked out, there.
            found = try store.withAccess { granted -> (folder: URL, file: URL, relative: String?) in
                let found = try LinkFolders.resolve(target, root: root, granted: granted)
                try LinkFolders.checkNotebook(found.file, isUbiquitous: isUbiquitous, startDownload: startDownload)
                return (found.folder, found.file, LinkFolders.relativePath(of: found.file, in: found.folder))
            }
        } catch LinkFolderError.notGranted {
            post(Notice(
                title: "Ganymede can’t open this file",
                message: LinkFolderError.notGranted.localizedDescription,
                action: .grant(request)
            ), deferred: deferNotices)
            return
        } catch {
            fail(error, title: failureTitle, deferred: deferNotices)
            return
        }

        // In the open folder after all (a grant inside it holds the file too).
        if let path = LinkFolders.relativePath(of: found.file, in: root) {
            showWhenServed(path, root: root, served: served, show: show)
            return
        }
        guard let relative = found.relative else {
            fail(LinkFolderError.notGranted, title: failureTitle, deferred: deferNotices)
            return
        }
        // A switch restarts the server on the other folder, and an open
        // editor would save into it.
        if let openFile = openFiles().first {
            fail(LinkFolderError.openFile(URL(fileURLWithPath: openFile).lastPathComponent), title: failureTitle, deferred: deferNotices)
            return
        }
        let name = found.file.deletingPathExtension().lastPathComponent
        let folder = found.folder.lastPathComponent
        let current = root.lastPathComponent
        post(Notice(
            title: "Open “\(name)” from “\(folder)”?",
            message: "Ganymede will switch from the folder “\(current)” to “\(folder)”. Kernels running in “\(current)” stop.",
            action: .switchFolder(FolderSwitch(folder: found.folder, apiPath: relative))
        ), deferred: deferNotices)
    }

    /// Multi-root resolution (#465): any notebook inside an already-mounted
    /// folder opens directly without restarting the server; a notebook inside
    /// an unmounted granted folder asks to add that folder to the sidebar.
    private func openMultiRoot(
        _ request: AppURL, target: LinkFolders.Target, mounts: MountTable, served: URL?,
        deferNotices: Bool, failureTitle: String = LinkOpener.linkFailureTitle, show: (String) -> Void
    ) {
        var namedByAGrant = false
        if case .inFolder(let name, _) = target {
            namedByAGrant = store.folders.contains { $0.name == name }
        }
        var inMounted: (folder: URL, file: URL)?
        if !namedByAGrant {
            do {
                inMounted = try LinkFolders.resolve(target, mounts: mounts, granted: [])
            } catch LinkFolderError.notGranted {
                // Check granted folders below.
            } catch {
                return fail(error, title: failureTitle, deferred: deferNotices)
            }
        }
        if let found = inMounted {
            do {
                try LinkFolders.checkNotebook(found.file, isUbiquitous: isUbiquitous, startDownload: startDownload)
                guard let apiPath = mounts.virtualPath(for: found.file) else { throw LinkFolderError.notGranted }
                let owning = owningMountURL(for: apiPath, in: mounts) ?? found.folder
                showWhenMultiRootServed(apiPath, folder: owning, served: served, show: show)
            } catch {
                fail(error, title: failureTitle, deferred: deferNotices)
            }
            return
        }

        let found: (folder: URL, file: URL, relative: String?)
        do {
            found = try store.withAccess { granted -> (folder: URL, file: URL, relative: String?) in
                let resolved = try LinkFolders.resolve(target, mounts: mounts, granted: granted)
                try LinkFolders.checkNotebook(resolved.file, isUbiquitous: isUbiquitous, startDownload: startDownload)
                return (resolved.folder, resolved.file, LinkFolders.relativePath(of: resolved.file, in: resolved.folder))
            }
        } catch LinkFolderError.notGranted {
            post(Notice(
                title: "Ganymede can’t open this file",
                message: LinkFolderError.notGranted.localizedDescription,
                action: .grant(request)
            ), deferred: deferNotices)
            return
        } catch {
            fail(error, title: failureTitle, deferred: deferNotices)
            return
        }

        // Inside an already-mounted folder after all (e.g. a grant inside or
        // wrapping a mount). Park against the owning mount root, not the grant.
        if let apiPath = mounts.virtualPath(for: found.file) {
            let owning = owningMountURL(for: apiPath, in: mounts) ?? found.folder
            showWhenMultiRootServed(apiPath, folder: owning, served: served, show: show)
            return
        }
        guard let relative = found.relative else {
            fail(LinkFolderError.notGranted, title: failureTitle, deferred: deferNotices)
            return
        }
        if let overlap = MountedFolders.overlap(of: found.folder, with: mounts.entries) {
            post(Notice(
                title: failureTitle,
                message: overlap.message(for: found.folder.lastPathComponent),
                action: .dismiss
            ), deferred: deferNotices)
            return
        }
        let name = found.file.deletingPathExtension().lastPathComponent
        let folder = found.folder.lastPathComponent
        post(Notice(
            title: "Open “\(name)” from “\(folder)”?",
            message: "Ganymede will add the folder “\(folder)” to your sidebar.",
            action: .switchFolder(FolderSwitch(folder: found.folder, apiPath: relative, addsMount: true))
        ), deferred: deferNotices)
    }

    private func owningMountURL(for apiPath: String, in mounts: MountTable) -> URL? {
        guard let mountName = apiPath.split(separator: "/").first.map(String.init) else { return nil }
        return mounts.entry(named: mountName)?.url
    }

    private func showWhenMultiRootServed(_ apiPath: String, folder: URL, served: URL?, show: (String) -> Void) {
        if served != nil {
            show(apiPath)
        } else {
            pending = FolderSwitch(folder: folder, apiPath: apiPath, isMultiRoot: true)
        }
    }

    /// Confirms adding a granted folder as a live multi-root mount (#465), then
    /// opens the linked notebook under the newly assigned mount name.
    func confirmAddMount(
        _ change: FolderSwitch,
        addFolder: @escaping @MainActor (URL) async -> String?,
        show: @escaping @MainActor (String) -> Void
    ) async {
        let resolved: URL? = store.withAccess { granted in
            granted.first { AppURL.isSame($0, change.folder) }
        }
        guard let folder = resolved else {
            fail(LinkFolderError.notGranted, deferred: true)
            return
        }
        guard let mountName = await addFolder(folder) else { return }
        let apiPath = change.apiPath.isEmpty ? mountName : "\(mountName)/\(change.apiPath)"
        show(apiPath)
    }

    /// The person said yes to switching: `openFolder` makes the server
    /// serve the folder, and the notebook opens once its page is up
    /// (`pageReady`). Not at once: the old page stays ready until the new
    /// one commits, and would take the command. A folder revoked since
    /// the question isn't opened.
    func confirm(_ change: FolderSwitch, openFolder: (URL) -> Void) {
        if change.isBuiltIn {
            pending = change
            openFolder(change.folder)
            return
        }
        // Resolved again, in case the folder was revoked since the question.
        let switched = store.withAccess { granted -> Bool in
            guard let folder = granted.first(where: { AppURL.isSame($0, change.folder) }) else { return false }
            pending = FolderSwitch(folder: folder, apiPath: change.apiPath)
            openFolder(folder)
            return true
        }
        // From an alert's action: after that alert has closed.
        if !switched { fail(LinkFolderError.notGranted, deferred: true) }
    }

    /// The alert with `id` went away. A newer notice, posted by the action
    /// that closed it, stays.
    func dismiss(_ id: Notice.ID) {
        if notice?.id == id { notice = nil }
    }

    /// Drops a parked link switch when the person chose Keep Editing instead
    /// of switching to this device (#808).
    func cancelPending() {
        pending = nil
    }

    /// The page is ready and its server was started on `served`
    /// (`AppModel.servedRoot`, not the requested root): opens the notebook
    /// a folder switch waits for once that is its folder. A page of the
    /// old folder's server, ready after the switch was asked for (a start
    /// still queued at a cold launch), leaves it waiting.
    func pageReady(served: URL?, mounts: MountTable? = nil, show: (String) -> Void) {
        guard let waiting = pending, let served else { return }
        if let mounts {
            guard mounts.fileURL(for: waiting.apiPath) != nil else { return }
        } else {
            guard AppURL.isSame(waiting.folder, served) else { return }
        }
        pending = nil
        show(waiting.apiPath)
    }

    /// Whether a link waits for this device's server while the scene shows
    /// `place` (#762). A machine's page never reports this device's
    /// readiness (`pageReady`), so the scene should switch to this device,
    /// whose page opens the link once ready.
    func waitsForThisDevice(showing place: Place) -> Bool {
        pending != nil && place.isMachine
    }

    /// The folder the app serves changed: a notebook waiting for another
    /// folder's server won't open.
    func rootChanged(to root: URL) {
        if let waiting = pending, !waiting.isMultiRoot, !AppURL.isSame(waiting.folder, root) { pending = nil }
    }

    /// A start on `root` failed, or its folder couldn't be opened: a
    /// notebook waiting for that folder won't open, and says why, since
    /// the old folder's page may still show (`reason`: the app's error).
    /// An older start's failure (another folder) leaves it waiting.
    func startFailed(on root: URL?, reason: String? = nil) {
        guard let waiting = pending, let root,
              waiting.isMultiRoot || AppURL.isSame(waiting.folder, root)
        else { return }
        pending = nil
        post(
            Notice(
                title: "Ganymede couldn’t open “\(waiting.folder.lastPathComponent)”",
                message: reason ?? "Its server didn’t start.",
                action: .dismiss
            ),
            deferred: true
        )
    }

    /// A notebook in the open folder: shown now when the running server
    /// serves that folder, else once its page is ready (a restart on it is
    /// under way, and the old folder's page could take the command).
    private func showWhenServed(_ path: String, root: URL, served: URL?, show: (String) -> Void) {
        if let served, AppURL.isSame(served, root) {
            show(path)
        } else {
            pending = FolderSwitch(folder: root, apiPath: path)
        }
    }

    /// The person chose Grant Access…; `picked` follows from the picker.
    func beginGrant(for request: AppURL) {
        grantFor = request
    }

    /// The folder picker answered for a link: keeps the folder, and tries
    /// the link again once. Still in no granted folder, it asks again.
    /// What it says comes after the picker has gone.
    func picked(
        _ result: Result<URL, Error>, root: URL, served: URL?, mounts: MountTable? = nil,
        openFiles: () -> [String], show: (String) -> Void
    ) {
        let request = grantFor
        grantFor = nil
        switch store.add(picked: result) {
        case .cancelled:
            return
        case .failed(let message):
            post(Notice(title: LinkFolderStore.addFailureTitle, message: message, action: .dismiss), deferred: true)
        case .added:
            if let request {
                open(
                    request, root: root, served: served, mounts: mounts,
                    openFiles: openFiles, deferNotices: true, show: show
                )
            }
        }
    }

    private func fail(_ error: Error, title: String = LinkOpener.linkFailureTitle, deferred: Bool = false) {
        post(
            Notice(title: title, message: error.localizedDescription, action: .dismiss),
            deferred: deferred
        )
    }

    private func post(_ notice: Notice, deferred: Bool) {
        if deferred {
            later { [weak self] in self?.notice = notice }
        } else {
            self.notice = notice
        }
    }
}

/// The text files open for editing in every window (#640): a folder
/// switch restarts the one server they all save through, so it waits
/// until none is open. Each window or editor scene reports its own.
@MainActor
final class OpenTextFiles {
    static let shared = OpenTextFiles()
    private var byOwner: [UUID: [String]] = [:]

    func set(_ paths: [String], for owner: UUID) {
        byOwner[owner] = paths.isEmpty ? nil : paths
    }

    /// Every window's, sorted, each once.
    var all: [String] {
        Array(Set(byOwner.values.joined())).sorted()
    }
}

#if os(iOS)
import SwiftUI
import UniformTypeIdentifiers

/// What the folder picker in `ContentView` is for: the Open Folder button,
/// or a link that needs a folder granted (#640).
enum FolderPick {
    case openFolder, grantForLink
}

/// The alert for `LinkOpener.notice`.
/// Attached to the window and to each full-screen cover, since an alert
/// can't present from under a cover; `isEnabled` is true for one of them
/// at a time, or the alert would show twice.
struct LinkAlert: ViewModifier {
    var links: LinkOpener
    var isEnabled = true
    var grant: (AppURL) -> Void
    var change: (LinkOpener.FolderSwitch) -> Void

    func body(content: Content) -> some View {
        content.alert(
            links.notice?.title ?? "",
            isPresented: Binding(
                get: { isEnabled && links.notice != nil },
                // Only the alert shown: an action may have posted another.
                set: { [shown = links.notice?.id, enabled = isEnabled] in
                    if enabled, !$0, let shown { links.dismiss(shown) }
                }
            ),
            presenting: isEnabled ? links.notice : nil
        ) { notice in
            switch notice.action {
            case .dismiss:
                Button("OK", role: .cancel) {}
            case .grant(let request):
                Button("Grant Access…") { grant(request) }
                Button("Cancel", role: .cancel) {}
            case .switchFolder(let switching):
                Button("Open") { change(switching) }
                Button("Cancel", role: .cancel) {}
            }
        } message: { notice in
            Text(notice.message)
        }
    }
}

/// Settings › Link Folders: the folders `ganymede://` links may open notebooks
/// in, besides the one Ganymede has open.
struct LinkFoldersSettings: View {
    @State private var store = LinkFolderStore.shared
    @State private var adding = false
    @State private var failure: String?

    var body: some View {
        List {
            Section {
                if store.folders.isEmpty {
                    Text("No folders").foregroundStyle(.secondary)
                }
                ForEach(store.folders) { folder in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(folder.name)
                        if !folder.isAvailable {
                            Text("Unavailable: the folder is gone or can’t be reached. Revoke it, or add the folder again.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    let ids = offsets.map { store.folders[$0].id }
                    for id in ids { store.remove(id) }
                }
                Button("Add Folder…") { adding = true }
            } footer: {
                Text("Links from other apps open notebooks only in these folders and the folders in your sidebar. Swipe a folder to revoke it. That stops links into it, unless it is in your sidebar, and doesn’t remove it from the sidebar.")
            }
            if let problem = store.problem {
                Section { Text(problem) }
            }
        }
        .navigationTitle("Link Folders")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { EditButton() }
        .fileImporter(isPresented: $adding, allowedContentTypes: [.folder]) { result in
            if case .failed(let message) = store.add(picked: result) { failure = message }
        }
        .alert(
            LinkFolderStore.addFailureTitle,
            isPresented: Binding(get: { failure != nil }, set: { if !$0 { failure = nil } })
        ) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }
}
#endif
