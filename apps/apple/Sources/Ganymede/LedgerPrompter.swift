import DeviceBridge
import Foundation

/// The app's side of ganymede-device's permission ledger (#383): before a
/// cell's permissioned call reaches the system prompt, the person says
/// whether this notebook may use the capability. "Always" and "deny" are
/// kept per notebook (UserDefaults, shared by every window's bridge and
/// Settings) until revoked in Settings › Device.
///
/// The prompt is an action sheet (or secure-field alert for an unsaved
/// secret) through ganymede-device's `SystemDialogPresenter`: a sheet on
/// the notebook's window on the Mac, an alert or action sheet on the iPad
/// and iPhone. One shows at a time; the rest wait in order.
@MainActor
final class AppLedgerPrompter: LedgerPrompter {
    private let presenter: DialogPresenter
    /// The view whose window the prompt shows on.
    var host: () -> DialogHost?
    /// Resolves the view whose window should present a prompt for a specific
    /// notebook path when multiple tabs or windows share one `AppKernels`.
    var hostForNotebook: ((String) -> DialogHost?)?

    private struct Ask {
        let id: Int
        let notebook: String?
        let dialog: Dialog
        let done: (DialogResult) -> Void
    }

    /// The prompt on screen. A class, so a late answer can tell whether
    /// it is still the one showing.
    private final class Showing {
        let id: Int
        var close: Close?
        init(id: Int) { self.id = id }
    }

    private var queue: [Ask] = []
    private var showing: Showing?
    /// A closed prompt is still going away: the next waits for it.
    private var closing = false
    /// Ids for prompts at open, which no call waits on: negative, so they
    /// never meet the bridge's.
    private var nextOpenID = -1
    /// Where "Don’t Allow Any Shortcuts" keeps its deny for `shortcuts`.
    private let ledger: PermissionLedger
    /// Optional shared secrets index used to look up first-saved labels for
    /// open-time `secrets:<name>` declarations.
    private let secrets: SharedSecrets?

    /// `host`: the view whose window the prompt shows on.
    /// `presenter`: the system's when nil. Made here, not as a default
    /// argument: defaults are evaluated outside the main actor.
    /// `ledger`: the app's, on the App Group store, when nil.
    init(
        presenter: DialogPresenter? = nil,
        ledger: PermissionLedger? = nil,
        secrets: SharedSecrets? = nil,
        host: @escaping () -> DialogHost?
    ) {
        self.presenter = presenter ?? SystemDialogPresenter()
        self.ledger = ledger ?? PermissionLedger(store: AppGroup.ledgerStore())
        self.secrets = secrets
        self.host = host
    }

    func askPermission(
        _ capability: String, notebook: String, id: Int,
        answer: @escaping @MainActor (LedgerAnswer?) -> Void
    ) {
        // One Shortcut is asked about at a time (ui#587), so the prompt
        // offers to turn down every Shortcut too: a deny for `shortcuts`.
        let shortcut = DeviceBridge.shortcutName(capability) != nil
        let dialog = Dialog.actionSheet(
            title: Self.title(capability, notebook: notebook),
            message: "“Always Allow” and “Don’t Allow” apply to this notebook until you change them in Settings › Device.",
            options: ["Allow Once", "Always Allow", "Don’t Allow"] + (shortcut ? ["Don’t Allow Any Shortcuts"] : []),
            cancel: "Cancel", destructive: 2)
        enqueue(Ask(id: id, notebook: notebook, dialog: dialog) { [ledger] result in
            switch result {
            case .option(0): answer(.once)
            case .option(1): answer(.always)
            case .option(2): answer(.deny)
            case .option(3) where shortcut:
                ledger.record(.deny, notebook: notebook, capability: "shortcuts")
                answer(.deny)
            default: answer(nil)
            }
        })
    }

    func askSecretPermission(
        _ capability: String,
        notebook: String,
        context: SecretPromptContext,
        id: Int,
        answer: @escaping @MainActor (SecretPromptOutcome) -> Void
    ) {
        let heading = Self.title(capability, notebook: notebook, secretLabel: context.label)
        let safeLabel = Self.quotable(context.label)
        switch context.kind {
        case .read(exists: true):
            let dialog = Dialog.actionSheet(
                title: heading,
                message: "Always Allow lets this notebook read it until the notebook changes outside Ganymede or you revoke it in Settings › Device.",
                options: ["Allow Once", "Always Allow", "Don’t Allow", "Don’t Allow Any Secrets"],
                cancel: "Cancel",
                destructive: 2
            )
            enqueue(Ask(id: id, notebook: notebook, dialog: dialog) { result in
                switch result {
                case .option(0): answer(SecretPromptOutcome(answer: .once))
                case .option(1): answer(SecretPromptOutcome(answer: .always))
                case .option(2): answer(SecretPromptOutcome(answer: .deny))
                case .option(3): answer(SecretPromptOutcome(answer: .deny, denyAllSecrets: true))
                default: answer(SecretPromptOutcome(answer: nil))
                }
            })

        case .read(exists: false):
            let dialog = Dialog.secretPrompt(
                title: heading,
                message: "No secret named “\(safeLabel)” is saved on this device.",
                placeholder: "Enter secret value",
                options: ["Save and Allow Once", "Save and Always Allow", "Don’t Allow"],
                cancel: "Cancel",
                destructive: 2
            )
            enqueue(Ask(id: id, notebook: notebook, dialog: dialog) { result in
                switch result {
                case let .optionText(0, text):
                    answer(SecretPromptOutcome(answer: .once, enteredValue: text.isEmpty ? nil : text))
                case let .optionText(1, text):
                    answer(SecretPromptOutcome(answer: .always, enteredValue: text.isEmpty ? nil : text))
                case .optionText(2, _):
                    answer(SecretPromptOutcome(answer: .deny))
                case .option(0):
                    answer(SecretPromptOutcome(answer: .once))
                case .option(1):
                    answer(SecretPromptOutcome(answer: .always))
                case .option(2):
                    answer(SecretPromptOutcome(answer: .deny))
                default:
                    answer(SecretPromptOutcome(answer: nil))
                }
            })

        case let .replace(readers):
            let dialog = Dialog.actionSheet(
                title: heading,
                message: Self.readersMessage(readers, replacing: true),
                options: ["Allow Once", "Always Allow", "Don’t Allow"],
                cancel: "Cancel",
                destructive: 2
            )
            enqueue(Ask(id: id, notebook: notebook, dialog: dialog) { result in
                switch result {
                case .option(0): answer(SecretPromptOutcome(answer: .once))
                case .option(1): answer(SecretPromptOutcome(answer: .always))
                case .option(2): answer(SecretPromptOutcome(answer: .deny))
                default: answer(SecretPromptOutcome(answer: nil))
                }
            })

        case let .delete(readers):
            let dialog = Dialog.actionSheet(
                title: heading,
                message: Self.readersMessage(readers, replacing: false),
                options: ["Allow Once", "Don’t Allow"],
                cancel: "Cancel",
                destructive: 1
            )
            enqueue(Ask(id: id, notebook: notebook, dialog: dialog) { result in
                switch result {
                case .option(0): answer(SecretPromptOutcome(answer: .once))
                // Don't Allow on delete refuses this call only and keeps nothing
                // in the ledger (docs/secrets.md), so it answers nil.
                default: answer(SecretPromptOutcome(answer: nil))
                }
            })
        }
    }

    /// At open, for a capability the notebook declares
    /// (`metadata.ganymede.device`) and nothing has decided: allow or deny
    /// from now on, or leave it for the first call to ask.
    func askAtOpen(_ capability: String, notebook: String, answer: @escaping @MainActor (LedgerAnswer?) -> Void) {
        let id = nextOpenID
        nextOpenID -= 1
        let secretLabel = DeviceBridge.secretCapability(capability).flatMap { secrets?.label(for: $0.name) }
        let dialog = Dialog.actionSheet(
            title: Self.title(capability, notebook: notebook, secretLabel: secretLabel),
            message: "The notebook says it uses this. You can change your answer in Settings › Device.",
            options: ["Allow", "Don’t Allow"],
            cancel: "Not Now", destructive: 1)
        enqueue(Ask(id: id, notebook: notebook, dialog: dialog) { result in
            switch result {
            case .option(0): answer(.always)
            case .option(1): answer(.deny)
            default: answer(nil)
            }
        })
    }

    func dismissPermission(_ id: Int) {
        if let index = queue.firstIndex(where: { $0.id == id }) {
            queue.remove(at: index)
            return
        }
        guard let current = showing, current.id == id else { return }
        showing = nil
        closing = true
        let done: () -> Void = { [weak self] in
            self?.closing = false
            self?.next()
        }
        if let close = current.close { close(done) } else { done() }
    }

    private func enqueue(_ ask: Ask) {
        queue.append(ask)
        next()
    }

    private func next() {
        guard showing == nil, !closing, !queue.isEmpty else { return }
        let ask = queue.removeFirst()
        let current = Showing(id: ask.id)
        showing = current
        do {
            let hostView = ask.notebook.flatMap { hostForNotebook?($0) } ?? host()
            current.close = try presenter.present(ask.dialog, asker: nil, on: hostView) { [weak self] result in
                // A dismissed prompt's late answer is ignored.
                guard let self, self.showing === current else { return }
                self.showing = nil
                ask.done(result)
                self.next()
            }
        } catch {
            // No window to show it on: as if dismissed.
            if showing === current { showing = nil }
            ask.done(.dismissed)
            next()
        }
    }

    /// “Untitled.ipynb” wants to use your location; “Log.ipynb” wants to
    /// run the Shortcut “Daily”; “Report.ipynb” wants to read the secret “GitHub”.
    static func title(_ capability: String, notebook: String, secretLabel: String? = nil) -> String {
        let name = quotable(URL(fileURLWithPath: notebook).lastPathComponent)
        if let shortcut = DeviceBridge.shortcutName(capability) {
            return "“\(name)” wants to run the Shortcut “\(quotable(shortcut))”"
        }
        if let secret = DeviceBridge.secretCapability(capability) {
            let shown = quotable(secretLabel ?? secret.name)
            switch secret {
            case .read:
                return "“\(name)” wants to read the secret “\(shown)”"
            case .set:
                return "“\(name)” wants to replace the secret “\(shown)”"
            case .delete:
                return "“\(name)” wants to delete the secret “\(shown)”"
            }
        }
        return "“\(name)” wants to use \(describe(capability))"
    }

    /// Names the other notebooks allowed to read a secret being replaced or
    /// deleted (docs/secrets.md).
    static func readersMessage(_ readers: [String], replacing: Bool) -> String {
        let names = readers.map { quotable(URL(fileURLWithPath: $0).lastPathComponent) }
        guard !names.isEmpty else { return "No other notebook reads it." }
        let list: String
        switch names.count {
        case 1:
            list = names[0]
        case 2:
            list = "\(names[0]) and \(names[1])"
        default:
            list = names.dropLast().joined(separator: ", ") + " and \(names.last!)"
        }
        if names.count == 1 {
            return replacing ? "\(list) reads it and will get the new value." : "\(list) reads it."
        }
        return replacing ? "\(list) read it and will get the new value." : "\(list) read it."
    }

    /// A name the notebook chose, safe inside the title's quotes: on one
    /// line, with its own curly quotes made straight, so it can't close
    /// the quote and read as more of the sentence.
    static func quotable(_ name: String) -> String {
        name.components(separatedBy: .newlines).joined(separator: " ")
            .replacingOccurrences(of: "“", with: "\"")
            .replacingOccurrences(of: "”", with: "\"")
    }

    /// A capability (a `device` namespace) in words.
    static func describe(_ capability: String) -> String {
        switch capability {
        case "notifications": "notifications"
        case "location": "your location"
        case "motion": "motion and fitness data"
        case "camera": "the camera"
        case "photos": "your photo library"
        case "contacts": "your contacts"
        case "reminders": "your reminders"
        case "calendar": "your calendars"
        case "microphone": "the microphone"
        case "bluetooth": "Bluetooth"
        // Asked by `shortcuts.requestAuthorization` or a notebook's
        // declared capabilities. Running one asks again for that Shortcut
        // (ui#587), so this only matters as a deny.
        case "shortcuts": "your Shortcuts"
        case "secrets": "your secrets"
        default: capability
        }
    }
}
