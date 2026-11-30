import SwiftUI

/// A window, or on iPhone a full-screen view, editing one text file on the
/// app's own server or a connected machine's mount (#122, #855). It reloads
/// the file when it changes on disk and there are no edits, and asks what
/// to do when there are.
struct EditorWindow: View {
    @State private var document: EditorDocument
    #if os(macOS)
    private let ownWindow: Bool
    #endif
    #if os(iOS)
    @Environment(AppModel.self) private var model
    /// Shown on iPhone, where the editor covers the notebook: closes it.
    var onClose: (() -> Void)?
    @State private var confirmingClose = false
    #endif

    #if os(macOS)
    init(request: EditorRequest, ownWindow: Bool = true) {
        _document = State(initialValue: EditorDocument(request))
        self.ownWindow = ownWindow
    }

    init(document: EditorDocument, ownWindow: Bool = true) {
        _document = State(initialValue: document)
        self.ownWindow = ownWindow
    }
    #else
    init(request: EditorRequest, onClose: (() -> Void)? = nil) {
        _document = State(initialValue: EditorDocument(request))
        self.onClose = onClose
    }

    /// A document that outlives this view: the iPad's detail area keeps
    /// it while the notebook shows (#251).
    init(document: EditorDocument, onClose: (() -> Void)? = nil) {
        _document = State(initialValue: document)
        self.onClose = onClose
    }
    #endif

    /// The window's title: the file, and on the Mac the name of the machine
    /// whose it is (#855), as a machine's notebook window has it; the id
    /// when the remote is gone.
    private var title: String {
        #if os(macOS)
        guard let machine = document.machine else { return document.name }
        return "\(document.name) · \(AppModel.shared.machineName(machine) ?? machine)"
        #else
        document.name
        #endif
    }

    var body: some View {
        VStack(spacing: 0) {
            if document.changedOnDisk {
                bar("“\(document.name)” changed on disk, and has unsaved edits here.") {
                    Button("Use the File on Disk") { Task { await document.load() } }
                    Button("Save Mine") { Task { await document.overwrite() } }
                }
            } else if document.loaded, let problem = document.problem {
                bar(problem) {
                    Button("Try Again") { Task { await document.retry() } }
                }
            }
            if document.loaded {
                CodeTextView(document: document, generation: document.generation)
            } else if let problem = document.problem {
                VStack(spacing: 12) {
                    Text(problem)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Button("Try Again") { Task { await document.load() } }
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        #if os(macOS)
        .task {
            // A document shown before keeps its edits; the poll below
            // still notices changes on disk.
            if !document.loaded { await document.load() }
            // Changes on disk, from another app or a kernel.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await document.checkForChanges()
            }
        }
        .modifier(OwnEditorWindow(enabled: ownWindow, title: title, document: document))
        #else
        .navigationTitle(title)
        .toolbar {
            if let onClose {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        if document.dirty { confirmingClose = true } else { onClose() }
                    }
                    .accessibilityIdentifier("editor-close-button")
                }
            }
            ToolbarItem(placement: .primaryAction) {
                Button("Save") { Task { await document.save() } }
                    .disabled(!document.dirty)
            }
        }
        .task {
            // A document shown before keeps its edits; the poll below
            // still notices changes on disk.
            if !document.loaded { await document.load() }
            // Changes on disk, from another app or a kernel.
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                await document.checkForChanges()
            }
        }
        .navigationBarTitleDisplayMode(.inline)
        // iOS may end a scene in the background without asking, so dirty
        // edits are saved on the way there while holding off shared SSH tunnel
        // teardown until the save completes or times out (#1066).
        .editorBackgroundSave(document: document, model: model)
        .confirmationDialog(
            "Save the changes to “\(document.name)”?", isPresented: $confirmingClose, titleVisibility: .visible
        ) {
            Button("Save") {
                Task {
                    if await document.save() { onClose?() }
                }
            }
            Button("Don’t Save", role: .destructive) { onClose?() }
        }
        #endif
    }

    private func bar<Buttons: View>(_ message: String, @ViewBuilder buttons: () -> Buttons) -> some View {
        HStack {
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(3)
            Spacer()
            buttons()
        }
        .padding(8)
        .background(.bar)
    }
}

#if os(macOS)
private struct OwnEditorWindow: ViewModifier {
    let enabled: Bool
    let title: String
    let document: EditorDocument

    func body(content: Content) -> some View {
        if enabled {
            content
                .navigationTitle(title)
                .toolbar {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Save") { Task { await document.save() } }
                            .disabled(!document.dirty)
                    }
                }
                .frame(minWidth: 480, minHeight: 320)
                .background(WindowReader { document.attach(to: $0) })
                .focusedSceneValue(\.editorDocument, document)
        } else {
            content
        }
    }
}
#else
/// An editor in its own scene, beside the notebook on iPad.
struct EditorScene: View {
    @Environment(AppModel.self) private var model
    let request: EditorRequest?
    /// This window, in `OpenTextFiles` (#640).
    @State private var windowID = UUID()

    var body: some View {
        NavigationStack {
            if let request {
                EditorWindow(request: request)
            } else {
                Text("No file is open.")
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { OpenTextFiles.shared.set(request?.thisDevicePath.map { [$0] } ?? [], for: windowID) }
        .onDisappear { OpenTextFiles.shared.set([], for: windowID) }
        .auxiliarySceneTunnelLifecycle(model: model)
    }
}
#endif
