#if os(macOS)
import AppKit
#endif
import DeviceBridge
import SwiftUI
import UniformTypeIdentifiers
import WidgetKit

/// Settings › Device (#383): the answers kept in ganymede-device's
/// permission ledger, and the folders each notebook was given
/// (`device.folders`), by notebook, each with Revoke. A revoked notebook
/// asks again on its next call, and a revoked folder must be picked
/// again. Every window's bridge reads the same stores, so a revoke here
/// applies to open notebooks too.
struct DeviceSettings: View {
    /// A ledger of its own on the shared store (ganymede-device#86).
    @State private var model = DeviceGrants()
    @Environment(\.scenePhase) private var scenePhase
    /// Shortcuts' "Run Script on Device" (#434), off by default.
    @AppStorage(RunScriptIntent.enabledKey, store: UITestHarness.defaults) private var shortcutRuns = false

    var body: some View {
        Form {
            Section {
                Toggle("Run Scripts from Shortcuts", isOn: $shortcutRuns)
            } footer: {
                Text("Experimental. Shortcuts' Run Script on Device action runs a script or notebook on this device with no window. It can't ask for permissions: it uses only what each notebook was allowed with Always.")
            }
            if AppGroup.defaults() != nil {
                ShareSheetSettings()
                WidgetSettings()
            }
            if model.notebooks.isEmpty {
                Section {
                    Text("No notebook has been allowed or denied anything, or given a folder, yet.")
                        .foregroundStyle(.secondary)
                } footer: {
                    footer
                }
            } else {
                ForEach(model.notebooks, id: \.path) { notebook in
                    Section {
                        ForEach(notebook.grants, id: \.capability) { grant in
                            LabeledContent {
                                Button("Revoke") { model.revoke(notebook.path, grant.capability) }
                                    .accessibilityLabel("Revoke \(DeviceGrants.name(grant.capability)) for \(notebook.name)")
                            } label: {
                                Text(DeviceGrants.name(grant.capability))
                                Text(grant.answer == .always ? "Allowed" : "Denied")
                            }
                        }
                        ForEach(notebook.folders, id: \.id) { folder in
                            LabeledContent {
                                Button("Revoke") { model.revokeFolder(folder.id) }
                                    .accessibilityLabel("Revoke folder \(folder.name) for \(notebook.name)")
                            } label: {
                                Label(folder.name, systemImage: "folder")
                                Text(DeviceGrants.detail(folder))
                            }
                        }
                    } header: {
                        Text(notebook.name)
                    } footer: {
                        Text(notebook.path)
                    }
                }
                Section {
                    Button("Revoke All", role: .destructive) { model.revokeAll() }
                } footer: {
                    footer
                }
            }
        }
        .formStyle(.grouped)
        .onAppear { model.reload() }
        // A notebook may have been changed outside the app while it was in
        // the background: reading again drops what no longer holds (#584).
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.reload() }
        }
        // On the Mac the scene stays active when the app is switched away
        // from, so the app becoming active is the moment.
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.reload()
        }
        #endif
        // A prompt in a notebook window may keep an answer while this
        // stays open; the ledger's store is UserDefaults.
        .task {
            for await _ in NotificationCenter.default.notifications(named: UserDefaults.didChangeNotification) {
                model.reload()
            }
        }
    }

    private var footer: some View {
        Text("When a notebook first uses something that needs your permission, such as notifications, Ganymede asks whether to allow it once, always, or never. “Always” and “never” are kept here until you revoke them, as are the folders you picked for a notebook. A notebook that is changed outside Ganymede loses its answers, and asks again.")
    }
}

/// The share sheet's switch and the notebooks it offers (#449), kept in
/// the App Group for the share extension.
struct ShareSheetSettings: View {
    @AppStorage(AppGroup.shareSheetKey, store: AppGroup.defaults()) private var enabled = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var notebooks = ShareNotebooks.shared()?.list() ?? []
    @State private var picking = false
    @State private var failure: String?

    var body: some View {
        Section {
            Toggle("Run Notebooks from the Share Sheet", isOn: $enabled)
            if enabled {
                ForEach(notebooks) { notebook in
                    LabeledContent {
                        Button("Remove") { change { try $0.remove(notebook.id) } }
                            .accessibilityLabel("Remove \(notebook.name) from the share sheet")
                    } label: {
                        Text(notebook.name)
                        Text(notebook.path)
                    }
                }
                Button("Add Notebook…") { picking = true }
            }
            if let failure {
                Text(failure).foregroundStyle(.red)
            }
        } footer: {
            Text("Experimental. Ganymede's Run a Notebook in the share sheet runs one of these notebooks on what you share, with no window. It runs a copy that Ganymede updates when you save or rename the notebook in the app; if you edit it outside the app, add it again to update it. It can't ask for permissions: it uses only what each notebook was allowed with Always.")
        }
        .onAppear { reload() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload() }
        }
        .onReceive(
            NotificationCenter.default
                .publisher(for: ShareNotebooks.didChangeNotification)
                .receive(on: DispatchQueue.main)
        ) { _ in
            reload()
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            reload()
        }
        #endif
        .fileImporter(isPresented: $picking, allowedContentTypes: Self.notebookTypes) { result in
            let url: URL
            switch result {
            case let .success(picked): url = picked
            case let .failure(error):
                failure = "Couldn't pick the notebook: \(error.localizedDescription)"
                return
            }
            change { store in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try store.add(url)
            }
        }
    }

    private func reload() {
        notebooks = ShareNotebooks.shared()?.list() ?? []
    }

    /// As File › Open… takes (`DefaultApp.notebookType`): where another app
    /// claims `.ipynb`, its type isn't `org.jupyter.ipynb`.
    static var notebookTypes: [UTType] {
        [.jupyterNotebook, UTType(filenameExtension: "ipynb") ?? .jupyterNotebook]
    }

    private func change(_ edit: (ShareNotebooks) throws -> Void) {
        guard let store = ShareNotebooks.shared() else { return }
        do {
            try edit(store)
            failure = nil
        } catch {
            failure = "Couldn't change the share sheet's notebooks: \(error.localizedDescription)"
        }
        notebooks = store.list()
    }
}

/// The kept answers, grouped by notebook, for `DeviceSettings`.
@MainActor
@Observable
final class DeviceGrants {
    struct Notebook {
        let path: String
        let grants: [LedgerGrant]
        /// Folders it was given, in the order they were picked.
        let folders: [FolderGrant]
        var name: String { URL(fileURLWithPath: path).lastPathComponent }
    }

    @ObservationIgnored private let ledger: PermissionLedger
    @ObservationIgnored private let folders: FolderGrants
    private(set) var notebooks: [Notebook] = []

    init(ledger: PermissionLedger? = nil, folders: FolderGrants? = nil) {
        self.ledger = ledger ?? PermissionLedger(store: AppGroup.ledgerStore())
        self.folders = folders ?? FolderGrants()
        reload()
    }

    /// Reads the stores again: a window may have kept an answer, or a
    /// folder, since.
    func reload() {
        let byPath = Dictionary(grouping: ledger.grants, by: \.notebook)
        let foldersByPath = Dictionary(grouping: folders.grants, by: \.notebook)
        notebooks = Set(byPath.keys).union(foldersByPath.keys).sorted().map { path in
            Notebook(
                path: path, grants: (byPath[path] ?? []).sorted { $0.capability < $1.capability },
                folders: foldersByPath[path] ?? [])
        }
    }

    func revokeFolder(_ id: String) {
        folders.revoke(id)
        reload()
    }

    func revoke(_ notebook: String, _ capability: String) {
        ledger.revoke(notebook: notebook, capability: capability)
        reload()
    }

    /// Everything kept now, not only what was listed: another window may
    /// have kept an answer or a folder since the last reload.
    func revokeAll() {
        for path in Set(ledger.grants.map(\.notebook)) {
            ledger.revoke(notebook: path)
        }
        for path in Set(folders.grants.map(\.notebook)) {
            folders.revoke(notebook: path)
        }
        reload()
    }

    /// A folder row's second line: its access and, on the Mac, where it
    /// is, so two folders of one name can be told apart.
    static func detail(_ folder: FolderGrant) -> String {
        let access = folder.writable ? "Folder, read and write" : "Folder, read only"
        #if os(macOS)
        if let path = location(folder) { return "\(access) · \(path)" }
        #endif
        return access
    }

    #if os(macOS)
    /// Where `folder` is now, with `~` for the home folder, or nil when
    /// its bookmark doesn't resolve without UI or mounting a volume.
    static func location(_ folder: FolderGrant) -> String? {
        var stale = false
        let quiet: URL.BookmarkResolutionOptions = [.withoutUI, .withoutMounting]
        let url = (try? URL(
            resolvingBookmarkData: folder.bookmark, options: quiet.union(.withSecurityScope),
            relativeTo: nil, bookmarkDataIsStale: &stale))
            ?? (try? URL(resolvingBookmarkData: folder.bookmark, options: quiet, relativeTo: nil, bookmarkDataIsStale: &stale))
        guard let path = url?.path else { return nil }
        return (path as NSString).abbreviatingWithTildeInPath
    }
    #endif

    /// A capability's name in a list: “Location”.
    static func name(_ capability: String) -> String {
        if let shortcut = DeviceBridge.shortcutName(capability) { return "Shortcut “\(shortcut)”" }
        return switch capability {
        case "notifications": "Notifications"
        case "location": "Location"
        case "motion": "Motion & Fitness"
        case "camera": "Camera"
        case "photos": "Photos"
        case "contacts": "Contacts"
        case "reminders": "Reminders"
        case "calendar": "Calendars"
        case "microphone": "Microphone"
        case "bluetooth": "Bluetooth"
        case "shortcuts": "Shortcuts"
        default: capability
        }
    }
}

/// Notebook widgets (#436, #494), off by default. Stored in the App Group,
/// where the widget reads it too. Also manages App Group copies of notebooks
/// opted in to headless background refresh and prunes entries for deleted
/// notebooks when Settings opens or the app returns to the foreground.
struct WidgetSettings: View {
    @AppStorage(AppGroup.widgetsKey, store: AppGroup.defaults()) private var enabled = false
    @Environment(\.scenePhase) private var scenePhase
    @State private var notebooks = WidgetNotebooks.shared()?.list() ?? []
    @State private var picking = false
    @State private var failure: String?

    var body: some View {
        Section {
            Toggle("Notebook Widgets", isOn: $enabled)
                .onChange(of: enabled) { WidgetCenter.shared.reloadTimelines(ofKind: AppGroup.widgetKind) }
            if enabled {
                ForEach(notebooks) { notebook in
                    LabeledContent {
                        Button("Remove") { change { try $0.remove(notebook.id) } }
                            .accessibilityLabel("Remove \(notebook.name) from widget background refresh")
                    } label: {
                        Text(notebook.name)
                        Text(notebook.path)
                    }
                }
                Button("Add Notebook for Background Refresh…") { picking = true }
            }
            if let failure {
                Text(failure).foregroundStyle(.red)
            }
        } footer: {
            Text("Experimental. A notebook's cells can publish what a Ganymede widget shows with device.widget.update; edit the widget to pick one. Tapping the widget opens the notebook. To let a widget rerun a notebook on a schedule, add a copy here and turn on Refresh in Background in Edit Widget (off by default). Background refresh runs the copy taken when you add the notebook (add it again to update it) and uses only permissions allowed with Always. The switch applies at once, to notebooks already open.")
        }
        .fileImporter(isPresented: $picking, allowedContentTypes: ShareSheetSettings.notebookTypes) { result in
            let url: URL
            switch result {
            case let .success(picked): url = picked
            case let .failure(error):
                failure = "Couldn't pick the notebook: \(error.localizedDescription)"
                return
            }
            change { store in
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                try store.add(url)
            }
        }
        .onAppear { pruneAndReload() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { pruneAndReload() }
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            pruneAndReload()
        }
        #endif
    }

    private func pruneAndReload() {
        WidgetCleanup.pruneMissing()
        notebooks = WidgetNotebooks.shared()?.list() ?? []
    }

    private func change(_ edit: (WidgetNotebooks) throws -> Void) {
        guard let store = WidgetNotebooks.shared() else { return }
        do {
            try edit(store)
            failure = nil
            WidgetCenter.shared.reloadTimelines(ofKind: AppGroup.widgetKind)
        } catch {
            failure = "Couldn't change the widget refresh notebooks: \(error.localizedDescription)"
        }
        notebooks = store.list()
    }
}
