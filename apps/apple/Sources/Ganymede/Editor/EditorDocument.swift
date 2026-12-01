import Foundation
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// One text file being edited (#122): its text as last loaded or saved,
/// whether it has unsaved edits, and whether the file changed on disk
/// since. Reads and writes go through `/api/contents`, on the app's own
/// server or a connected machine's mount (#855).
@MainActor
@Observable
final class EditorDocument {
    /// What this document opens: the file's path, and the machine whose it
    /// is (#855). Updated in place by `relocate(to:)` when renamed in the sidebar.
    private(set) var request: EditorRequest
    var path: String { request.path }
    /// The connected machine whose file this is; nil for this device's.
    var machine: String? { request.machine }
    /// The text the view shows after a load; the view owns the text in
    /// between and reports edits with `edited`.
    @ObservationIgnored private(set) var text = ""
    /// Bumped whenever `text` is replaced from the server, so the view
    /// knows to take it.
    private(set) var generation = 0
    private(set) var loaded = false
    private(set) var dirty = false
    /// Why the file could not be read or saved.
    private(set) var problem: String?
    /// The file changed on disk while there were unsaved edits.
    private(set) var changedOnDisk = false
    @ObservationIgnored private var lastModified: String?
    /// A read or write is under way; another waits for the next try.
    @ObservationIgnored private var busy = false
    /// What `problem` came from, so Try Again repeats it.
    @ObservationIgnored private var failedSave = false
    /// Counts saves and loads, so a poll answered before one is ignored.
    @ObservationIgnored private var changes = 0
    /// Where this device's server is, asked on every read and write so a
    /// restarted server's new address and token are picked up; the file's
    /// own server comes from it (`EditorRequest.endpoint(local:)`).
    @ObservationIgnored private let local: @MainActor () -> ServerEndpoint?
    @ObservationIgnored private let errorMessage: @MainActor (Error) -> String
    #if os(macOS)
    @ObservationIgnored private(set) weak var window: NSWindow?
    @ObservationIgnored weak var textView: NSTextView?
    /// Background tabs stay attached to `window` for quit tracking while only
    /// the active tab drives `window.isDocumentEdited` and `window.representedURL` (#904).
    @ObservationIgnored var isActiveInWindow = true {
        didSet {
            guard isActiveInWindow != oldValue else { return }
            if isActiveInWindow { syncWindow() }
        }
    }
    @ObservationIgnored private var closeGuard: EditorCloseGuard?
    /// Every open editor, for the prompt on quit.
    private static let all = NSHashTable<EditorDocument>.weakObjects()
    #endif

    init(
        _ request: EditorRequest,
        local: @escaping @MainActor () -> ServerEndpoint?,
        errorMessage: @escaping @MainActor (Error) -> String = { $0.localizedDescription }
    ) {
        self.request = request
        self.local = local
        self.errorMessage = errorMessage
        #if os(macOS)
        Self.all.add(self)
        #endif
    }

    var name: String {
        path.split(separator: "/").last.map(String.init) ?? path
    }

    var language: TextLanguage? { TextLanguage(fileName: name) }

    private var client: TextFileClient? {
        request.endpoint(local: local()).map { TextFileClient(endpoint: $0, path: path) }
    }

    /// Why there is no client: the machine the request names isn't one the
    /// app knows (its id is malformed, or its path leaves the mount's
    /// root), which is not the same as no server at all (#855).
    private var unavailable: String {
        if machine != nil, local() != nil { return "This file's machine is not one the app knows." }
        return "Ganymede's server is not running."
    }

    /// The view's text changed.
    func edited(_ text: String) {
        self.text = text
        if !dirty { dirty = true }
        syncWindow()
    }

    /// Updates the file's path after a rename in the sidebar while keeping
    /// in-memory text and unsaved edits intact.
    func relocate(to newPath: String) {
        let next = EditorRequest(path: newPath, machine: request.machine)
        guard next != request else { return }
        request = next
        changes += 1
        syncWindow()
    }

    /// Reads the file, replacing any edits.
    func load() async {
        await read(keepingEdits: false)
    }

    /// Repeats what failed: the save, or the read.
    func retry() async {
        if failedSave {
            await save()
        } else {
            await read(keepingEdits: true)
        }
    }

    /// Reads the file. With `keepingEdits`, edits made before the answer
    /// arrives win: the file is marked as changed on disk instead.
    private func read(keepingEdits: Bool) async {
        guard let client else {
            problem = unavailable
            failedSave = false
            return
        }
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            let snapshot = try await client.read()
            if keepingEdits, dirty {
                changedOnDisk = true
                return
            }
            take(snapshot)
            problem = nil
        } catch {
            problem = errorMessage(error)
            failedSave = false
        }
    }

    /// Saves the edits; false when they are still unsaved (`problem` or
    /// `changedOnDisk` says why). Refuses when the file changed on disk.
    @discardableResult
    func save() async -> Bool {
        await write(checking: true)
    }

    /// Saves the edits over a file that changed on disk.
    @discardableResult
    func overwrite() async -> Bool {
        await write(checking: false)
    }

    private func write(checking: Bool) async -> Bool {
        guard dirty else { return true }
        guard let client else {
            problem = unavailable
            failedSave = true
            return false
        }
        guard !busy else { return false }
        busy = true
        defer { busy = false }
        let saving = text
        do {
            if checking, let lastModified {
                // jupyter_server ignores `last_modified` on a save, so look first.
                let current = try await client.read(content: false)
                if current.lastModified != lastModified {
                    changedOnDisk = true
                    return false
                }
            }
            let snapshot = try await client.write(saving, lastModified: checking ? lastModified : nil)
            lastModified = snapshot.lastModified
            changes += 1
            changedOnDisk = false
            problem = nil
            // Edits made while saving stay unsaved.
            if text == saving {
                dirty = false
                syncWindow()
            }
            return !dirty
        } catch let failure as TextFileClient.Failure where failure.conflict {
            changedOnDisk = true
            return false
        } catch {
            problem = "The file could not be saved: " + errorMessage(error)
            failedSave = true
            return false
        }
    }

    /// Picks up a change on disk: reloads when there are no edits, else
    /// marks the conflict for the user to settle.
    func checkForChanges() async {
        guard loaded, !busy, !changedOnDisk, let client, lastModified != nil else { return }
        // A save may start or finish while the metadata is read; then the
        // answer may predate it.
        let before = changes
        guard let current = try? await client.read(content: false),
              !busy, changes == before, current.lastModified != lastModified
        else { return }
        if dirty {
            changedOnDisk = true
        } else {
            // Typing may start while the file is read.
            await read(keepingEdits: true)
        }
    }

    private func take(_ snapshot: TextFileClient.Snapshot) {
        text = snapshot.text ?? ""
        lastModified = snapshot.lastModified
        changes += 1
        dirty = false
        changedOnDisk = false
        loaded = true
        generation += 1
        syncWindow()
    }

    #if os(macOS)
    /// The window this file is shown in: its edited dot, and a prompt
    /// before it closes with unsaved edits when `installCloseGuard` is true.
    func attach(to window: NSWindow, installCloseGuard: Bool = true) {
        var changed = false
        if self.window !== window {
            self.window = window
            changed = true
        }
        if installCloseGuard, closeGuard == nil {
            let closeGuard = EditorCloseGuard(document: self, original: window.delegate)
            window.delegate = closeGuard
            self.closeGuard = closeGuard
            changed = true
        }
        if changed {
            syncWindow()
        }
    }

    /// Detaches this document when its tab is removed or closed so it no longer
    /// affects quit prompts for the old window.
    func detach(from window: NSWindow) {
        guard self.window === window else { return }
        self.window = nil
        isActiveInWindow = false
    }

    func syncWindow() {
        guard isActiveInWindow, let window else { return }
        if window.isDocumentEdited != dirty {
            window.isDocumentEdited = dirty
        }
        // The proxy icon. The Mac's server is rooted at `/`; a machine's
        // file is no file of this Mac's (#855).
        let represented: URL? = machine == nil
            ? URL(fileURLWithPath: path.hasPrefix("/") ? path : "/" + path)
            : nil
        if window.representedURL != represented {
            window.representedURL = represented
        }
    }

    func confirmClose(_ window: NSWindow) {
        let alert = Self.savePrompt("Do you want to save the changes you made to “\(name)”?", save: "Save")
        alert.beginSheetModal(for: window) { response in
            Task { @MainActor in
                switch response {
                case .alertFirstButtonReturn:
                    if await self.save() { window.close() }
                case .alertThirdButtonReturn:
                    self.dirty = false
                    window.close()
                default:
                    break
                }
            }
        }
    }

    static var hasUnsaved: Bool {
        all.allObjects.contains { $0.dirty && $0.window?.isVisible == true }
    }

    /// Before the app quits: true to quit. Asks once for every file with
    /// unsaved edits.
    static func confirmQuit() async -> Bool {
        let unsaved = all.allObjects.filter { $0.dirty && $0.window?.isVisible == true }
        guard let first = unsaved.first else { return true }
        let alert = unsaved.count == 1
            ? savePrompt("Do you want to save the changes you made to “\(first.name)”?", save: "Save")
            : savePrompt(
                "You have \(unsaved.count) files with unsaved changes. Do you want to save them before quitting?",
                save: "Save All")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            for document in unsaved {
                let saved = await document.save()
                if !saved {
                    if let window = document.window {
                        WorkspaceTabs.select(editorDocument: document, in: window)
                        window.makeKeyAndOrderFront(nil)
                    }
                    return false
                }
            }
            return true
        case .alertThirdButtonReturn:
            return true
        default:
            return false
        }
    }

    /// Save, Cancel, Don't Save (⌘D), as document apps ask.
    private static func savePrompt(_ message: String, save: String) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = "Your changes will be lost if you don’t save them."
        alert.addButton(withTitle: save)
        alert.addButton(withTitle: "Cancel")
        let discard = alert.addButton(withTitle: "Don’t Save")
        discard.keyEquivalent = "d"
        discard.keyEquivalentModifierMask = [.command]
        return alert
    }
    #else
    private func syncWindow() {}
    #endif
}

#if os(macOS)
/// Stands in as the window's delegate to ask before an editor with unsaved
/// edits closes; everything else goes to SwiftUI's own delegate.
@MainActor
private final class EditorCloseGuard: NSObject, NSWindowDelegate {
    private weak var document: EditorDocument?
    nonisolated(unsafe) private weak var original: NSWindowDelegate?

    init(document: EditorDocument, original: NSWindowDelegate?) {
        self.document = document
        self.original = original
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let document, document.dirty {
            document.confirmClose(sender)
            return false
        }
        return original?.windowShouldClose?(sender) ?? true
    }

    nonisolated override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || original?.responds(to: selector) == true
    }

    nonisolated override func forwardingTarget(for selector: Selector!) -> Any? {
        original?.responds(to: selector) == true ? original : nil
    }
}
#endif
