#if os(iOS)
import SwiftUI
import WebKit

/// Renders all hydrated iPad tab sessions inside a single `ZStack` so
/// switching between open notebooks, DuckDB consoles, connected machines, and
/// text files is instant and preserves scroll position, cell focus, undo
/// history, unsaved edits, and interactive outputs.
///
/// Hibernated `.page` tabs are omitted from the `ZStack` (their `WKWebView`
/// is retired by `IPadTabStore` under LRU pool pressure or iOS memory
/// warnings) and re-hydrate transparently when selected again.
struct IPadTabHost: View {
    var tabStore: IPadTabStore
    let onOpenFile: (String, Place) -> Void
    let onOpenTabRequest: (TabRequest, Place) -> Void
    let onInspector: (InspectorTab) -> Void
    var onAppCommand: (String) -> Void = { _ in }

    var body: some View {
        ZStack {
            ForEach(tabStore.sessions) { session in
                let isSelected = session.id == tabStore.selectedID
                sessionView(session, isSelected: isSelected)
                    .id(session.id)
                    .opacity(isSelected ? 1 : 0)
                    .allowsHitTesting(isSelected)
                    .accessibilityHidden(!isSelected)
                    .zIndex(isSelected ? 1 : 0)
            }
        }
    }

    @ViewBuilder
    private func sessionView(_ session: IPadTabSession, isSelected: Bool) -> some View {
        switch session.payload {
        case .page(let tab):
            if tab.isHydrated {
                let sessionID = session.id
                let openFile = onOpenFile
                let openTabRequest = onOpenTabRequest
                let inspectorAction = onInspector
                let appCommand = onAppCommand
                IPadPageTabContentView(
                    tab: tab,
                    isSelected: isSelected,
                    onOpenFile: { [weak tab] path in
                        guard let tab else { return }
                        openFile(path, tab.place)
                    },
                    onOpenTabRequest: { [weak tab] request in
                        guard let tab else { return }
                        openTabRequest(request, tab.place)
                    },
                    onInspector: { [weak tabStore] inspectorTab in
                        guard tabStore?.selectedID == sessionID else { return }
                        inspectorAction(inspectorTab)
                    },
                    onAppCommand: { [weak tabStore] id in
                        guard tabStore?.selectedID == sessionID else { return }
                        appCommand(id)
                    },
                    onBackgroundProcessTerminated: { [weak tabStore, weak tab] in
                        guard let tabStore, let tab else { return false }
                        if tabStore.selectedID != sessionID && !tab.page.state.dirty {
                            tabStore.noteWebContentProcessTerminated(tabID: sessionID)
                            return true
                        }
                        tabStore.prepareTabForReload(tabID: sessionID)
                        return false
                    }
                )
            }
        case .editor(let tab):
            EditorWindow(document: tab.document, embeddedInTab: true, hidesFromAccessibility: !isSelected)
        case .reference(let tab):
            // The bundled offline reference (#1160), the same viewer the Mac's
            // reference tab shows; `token` reloads it on every pick, and
            // `onLocationChange` keeps `page` and `anchor` on what it shows
            // as the user browses, without a new token. Its web
            // view is the tab's own, so it needs no hibernation: closing the
            // tab drops the view with it. Its examples insert into the scene's
            // most recently focused notebook tab (#1186).
            APIReferenceView(
                url: APIReferenceResources.pageURL(page: tab.page, anchor: tab.anchor),
                token: tab.requestToken,
                insertTarget: tabStore.referenceExampleInsertion.insertTarget,
                prepareInsert: tabStore.referenceExampleInsertion.prepareInsert,
                onInserted: tabStore.referenceExampleInsertion.onInserted,
                onLocationChange: { tab.recordLocation(page: $0, anchor: $1) },
                locationValue: tab.locationDescription,
                hidesFromAccessibility: !isSelected
            )
        }
    }
}

/// Live `WKWebView` pane for one hydrated `.page` tab inside `IPadTabHost`.
private struct IPadPageTabContentView: View {
    let tab: IPadPageTabState
    let isSelected: Bool
    let onOpenFile: (String) -> Void
    let onOpenTabRequest: (TabRequest) -> Void
    let onInspector: (InspectorTab) -> Void
    let onAppCommand: (String) -> Void
    let onBackgroundProcessTerminated: () -> Bool

    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var appTheme

    private var place: Place { tab.place }

    private var machineName: String? {
        place.machineID.flatMap(model.machineName(_:))
    }

    private var pageURL: URL? {
        Self.makePageURL(for: tab, model: model)
    }

    private static func makePageURL(for tab: IPadPageTabState, model: AppModel) -> URL? {
        guard let server = model.serverURL else { return nil }
        let place = tab.place
        let machineName = place.machineID.flatMap(model.machineName(_:))
        let native = place.drawsNativeChrome(onMac: false, iosDraws: drawsNativeChrome)
        return tab.loadedTarget.pageURL(
            server: server,
            kernels: "server",
            nativeChrome: native,
            machineName: machineName,
            defaultFolder: MountedFolders.appFolderName
        )
    }

    private var webViewStore: IPadPageWebViewStore {
        if let existing = tab.webViewStore as? IPadPageWebViewStore,
           existing.place == place {
            return existing
        }
        tab.retireWebView()
        let created = IPadPageWebViewStore(
            place: place,
            sharesName: model.sharesName(for: place),
            usesDevice: model.usesDevice(for: place),
            pageRoot: model.pageRoot(for: place)
        )
        tab.loadedPlace = place
        tab.webViewStore = created
        return created
    }

    private var surfaceColor: Color {
        let variant = appTheme.variant(for: colorScheme)
        let isMachineSurface = tab.target.isMachineLanding
            && !tab.page.state.hasNotebook
            && !tab.page.state.showsData
            && tab.page.state.console == nil
        return variant.color(isMachineSurface ? .tabMachineSurface : .windowBackground)
    }

    var body: some View {
        // Observe `serverStart` so a restart on the same `serverURL` still
        // re-evaluates `body` and triggers `WebView.updateUIView` -> `load`.
        let _ = model.serverStart
        Group {
            if let url = pageURL {
                WebView(
                    url: url,
                    page: tab.page,
                    onOpenFile: onOpenFile,
                    onOpenTab: onOpenTabRequest,
                    onInspector: onInspector,
                    onAppCommand: onAppCommand,
                    onProcessTerminated: onBackgroundProcessTerminated,
                    reloadURL: { [weak tab, weak model] in
                        guard let tab, let model else { return nil }
                        return Self.makePageURL(for: tab, model: model)
                    },
                    tabStore: webViewStore,
                    place: place,
                    sharesName: model.sharesName(for: place),
                    usesDevice: model.usesDevice(for: place),
                    pageRoot: model.pageRoot(for: place),
                    hidesFromAccessibility: !isSelected
                )
                .id(place)
            } else if model.error != nil {
                VStack(spacing: 12) {
                    Text("Ganymede could not start").font(.headline)
                    Text(model.error ?? "")
                        .textSelection(.enabled)
                        .multilineTextAlignment(.center)
                    Button("Try Again") { model.start() }
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(surfaceColor)
        // A hidden tab's page is still in the window: it is told it isn't
        // in view, so a journal notifies (#1391).
        .onChange(of: isSelected, initial: true) { _, selected in
            tab.page.tabSelected = selected
        }
        .task { model.startIfNeeded() }
        .onAppear {
            model.refreshThisMac()
            tab.syncFromPageState(machineName: machineName)
        }
        .onChange(of: tab.page.state, initial: true) { _, _ in
            tab.syncFromPageState(machineName: machineName)
        }
        .onChange(of: machineName) { _, name in
            tab.syncFromPageState(machineName: name)
        }
    }
}

#endif
