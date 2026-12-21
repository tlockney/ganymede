#if os(iOS)
import SwiftUI
import UIKit

/// The iPad's bottom panel (#251), as the Mac's (#248): terminals as tabs
/// under the notebook, resized by dragging its top edge. Every terminal
/// stays in the view tree while the panel is hidden or another tab is
/// selected, so its session keeps running; closing a tab ends it. The iPad
/// has no shell of its own, so its terminals are on the machine the scene
/// shows (#858) or on remotes.
struct IPadPanel: View {
    @Environment(AppModel.self) private var model
    var panel: PanelController
    /// What a new terminal on the scene's machine runs on (#858); nil for
    /// this device, whose terminals are the remotes' only.
    let newTerminal: TerminalTarget?
    /// The height of the area the notebook and panel share.
    let available: Double
    /// Whether the panel is on screen: shown, and not under a filled
    /// screen.
    let shown: Bool
    /// Whether the panel fills that area, the notebook hidden.
    @Binding var filling: Bool
    /// Titles the shells set, by terminal.
    @State private var titles: [PanelTerminal.ID: String] = [:]
    /// The height when a drag of the top edge began.
    @State private var dragStart: Double?

    var body: some View {
        VStack(spacing: 0) {
            if !filling { grabber }
            header
            Divider()
            ZStack {
                ForEach(panel.terminals) { terminal in
                    let selected = terminal.id == panel.selection
                    TerminalWindow(
                        target: terminal.target,
                        inPanel: true,
                        onTitle: { titles[terminal.id] = $0.isEmpty ? nil : $0 },
                        // Only the terminal on show has the keyboard, so keys
                        // never go to a hidden shell; a new one gets it.
                        focused: selected && shown
                    )
                    .opacity(selected ? 1 : 0)
                    .allowsHitTesting(selected)
                    .accessibilityHidden(!selected)
                }
                if panel.terminals.isEmpty {
                    VStack(spacing: 8) {
                        Text("No terminals").foregroundStyle(.secondary)
                        if let newTerminal {
                            Button("New Terminal") { panel.add(newTerminal) }
                        } else if remotes.isEmpty {
                            Text("Add a remote with SSH or a server in Settings.")
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: filling ? nil : PanelController.clamp(panel.height, available: available))
        .background(Color(uiColor: .secondarySystemBackground))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("bottom-panel")
    }

    /// The top edge: a handle to drag, as on a sheet.
    private var grabber: some View {
        Capsule()
            .fill(Color.secondary.opacity(0.5))
            .frame(width: 36, height: 5)
            .frame(maxWidth: .infinity, minHeight: 16)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { drag in
                        let start = dragStart ?? PanelController.clamp(panel.height, available: available)
                        dragStart = start
                        panel.resize(to: start - drag.translation.height, available: available)
                    }
                    .onEnded { _ in dragStart = nil }
            )
            .accessibilityLabel("Resize the panel")
            .accessibilityIdentifier("bottom-panel-resize-edge")
    }

    private var header: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(panel.terminals) { terminal in
                        IPadPanelTab(
                            title: titles[terminal.id] ?? model.title(for: terminal.target),
                            selected: terminal.id == panel.selection,
                            select: { panel.selection = terminal.id },
                            close: { close(terminal.id) }
                        )
                    }
                }
                .padding(.horizontal, 8)
            }
            Menu {
                if let newTerminal {
                    Button("New Terminal") { panel.add(newTerminal) }
                }
                if newTerminal != nil, !remotes.isEmpty { Divider() }
                ForEach(remotes) { remote in
                    if remote.ssh != nil {
                        Button("\(remote.title) (SSH)") { panel.add(.ssh(remote.id)) }
                    }
                    if remote.hasMachine {
                        Button("\(remote.title) (Server)") { panel.add(.server(remote.id)) }
                    }
                }
            } label: {
                Image(systemName: "plus").frame(width: 44, height: 44)
            }
            .disabled(newTerminal == nil && remotes.isEmpty)
            .accessibilityLabel("New Terminal")
            .accessibilityIdentifier("bottom-panel-new-terminal")
            Button {
                filling.toggle()
            } label: {
                Image(systemName: filling ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel(filling ? "Restore the panel" : "Fill the screen with the panel")
            .accessibilityIdentifier("bottom-panel-fill")
            Button {
                filling = false
                panel.isShown = false
            } label: {
                Image(systemName: "chevron.down").frame(width: 44, height: 44)
            }
            .accessibilityLabel("Hide the panel")
            .accessibilityIdentifier("bottom-panel-hide")
            .padding(.trailing, 4)
        }
        .frame(height: 44)
    }

    /// Remotes a terminal can start on.
    private var remotes: [Remote] {
        model.remotes.filter { $0.hasMachine || $0.ssh != nil }
    }

    private func close(_ id: PanelTerminal.ID) {
        titles[id] = nil
        panel.close(id)
        if panel.terminals.isEmpty { filling = false }
    }
}

/// One terminal's tab in the panel header, its close button always shown:
/// there is no hover on a touch screen.
private struct IPadPanelTab: View {
    let title: String
    let selected: Bool
    let select: () -> Void
    let close: () -> Void

    var body: some View {
        HStack(spacing: 2) {
            Button(action: select) {
                Label(title, systemImage: "terminal")
                    .labelStyle(.titleAndIcon)
                    .lineLimit(1)
                    .font(.callout.weight(selected ? .semibold : .regular))
                    .padding(.leading, 10)
                    .frame(minHeight: 36)
            }
            .buttonStyle(.plain)
            Button(action: close) {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.semibold))
                    .frame(width: 32, height: 36)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close \(title)")
        }
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(selected ? Color.primary.opacity(0.1) : .clear)
        )
        .contentShape(Rectangle())
    }
}

/// The text files opened in the iPad's detail area (#251), over the
/// notebook, which stays loaded beneath them. A file's document outlives
/// its screen until it is closed, so going back to the notebook keeps
/// unsaved edits, which come back when the file is opened again. Each is
/// an `EditorRequest`, so this device's file and a machine's of the same
/// path are two files, and the place being left takes its own (#855).
@MainActor
@Observable
final class IPadOpenFiles {
    /// Active scenes' open-file stores, consulted when removing a mounted
    /// folder so hidden dirty editor documents aren't orphaned (#465).
    private static let instances = NSHashTable<IPadOpenFiles>.weakObjects()

    /// The detail area's stack of files over the notebook.
    var stack: [EditorRequest] = []
    @ObservationIgnored private var documents: [EditorRequest: EditorDocument] = [:]

    init() {
        Self.instances.add(self)
    }

    /// Visible files plus hidden cached documents with unsaved edits, for this
    /// device only (#465).
    var openThisDevicePaths: [String] {
        var requests = Set(stack)
        for (request, document) in documents where document.dirty {
            requests.insert(request)
        }
        return requests.compactMap(\.thisDevicePath).sorted()
    }

    /// Every scene's visible or hidden-dirty `.thisDevice` text file paths (#465).
    static var allOpenThisDevicePaths: [String] {
        Array(Set(instances.allObjects.flatMap(\.openThisDevicePaths))).sorted()
    }

    /// Drops any visible or cached `.thisDevice` editor documents under `mountName`
    /// once that folder has been detached from the server (#465).
    func evictThisDevice(under mountName: String) {
        stack.removeAll { request in
            guard let path = request.thisDevicePath else { return false }
            return FolderEntry.path(path, isAt: mountName)
        }
        for request in Array(documents.keys) {
            if let path = request.thisDevicePath, FolderEntry.path(path, isAt: mountName) {
                documents.removeValue(forKey: request)
            }
        }
    }

    static func evictAllThisDevice(under mountName: String) {
        for instance in instances.allObjects {
            instance.evictThisDevice(under: mountName)
        }
    }

    func document(for request: EditorRequest) -> EditorDocument {
        if let document = documents[request] { return document }
        let document = EditorDocument(request)
        documents[request] = document
        return document
    }

    /// Shows the file, moving it to the top if it is already open.
    func open(_ request: EditorRequest) {
        stack = FileStack.opening(request, in: stack)
    }

    /// Closes the file's screen and forgets its document.
    func close(_ request: EditorRequest) {
        stack = FileStack.closing(request, in: stack)
        documents[request] = nil
    }

    /// Saves the kept documents with edits that no screen shows, whose
    /// editors can't save them when the app goes to the background.
    func saveHidden() {
        for (request, document) in documents where document.dirty && !stack.contains(request) {
            Task { await document.save() }
        }
    }

    /// Back to the notebook. Files with edits are saved on the way, as
    /// the editor does when the app goes to the background; a failed save
    /// keeps the edits for the next time the file is opened.
    func showNotebook() {
        for request in stack {
            if let document = documents[request], document.dirty {
                Task { await document.save() }
            }
        }
        stack.removeAll()
    }
}
#endif
