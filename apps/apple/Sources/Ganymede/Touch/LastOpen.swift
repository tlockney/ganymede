import Foundation

/// What was open on the iPad or iPhone (#1225), kept for the whole app:
/// iPadOS drops a scene's storage when the app is swiped away, and the
/// iPhone's scene keeps nothing. Not a setting, and not synced. The rules
/// compile on the Mac too, for the tests; only the iPad and iPhone use them.
struct LastOpen {
    static let tabsKey = "lastOpen.ipadTabs"
    static let notebookKey = "lastOpen.phoneNotebook"

    /// The iPhone's open notebook.
    struct Notebook: Codable, Equatable {
        /// The machine it is on; nil for this device.
        var machine: String? = nil
        /// Its path on that place's server.
        var path: String
    }

    let defaults: UserDefaults

    /// The last used iPad window's tabs, as `IPadRestorableTabSet.encoded()`.
    var tabs: String {
        get { defaults.string(forKey: Self.tabsKey) ?? "" }
        nonmutating set { defaults.set(newValue, forKey: Self.tabsKey) }
    }

    /// The iPhone's notebook; nil when the folder list was showing.
    var notebook: Notebook? {
        get {
            defaults.data(forKey: Self.notebookKey)
                .flatMap { try? JSONDecoder().decode(Notebook.self, from: $0) }
        }
        nonmutating set {
            if let newValue, let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: Self.notebookKey)
            } else {
                defaults.removeObject(forKey: Self.notebookKey)
            }
        }
    }
}

// MARK: - iPad

extension IPadRestorableTabSet {
    /// The set without what a page reports as it loads (titles, language,
    /// view): what is left changes only when the tabs do.
    var withoutPageDetails: IPadRestorableTabSet {
        IPadRestorableTabSet(
            tabs: tabs.map { tab in
                if case .page(let target, _, _, _, _) = tab {
                    return .page(target: target, title: nil, language: nil, machineName: nil)
                }
                return tab
            },
            selectedIndex: selectedIndex
        )
    }
}

/// How one iPad scene starts: which saved tabs it takes, and whether its own
/// may still arrive. `@SceneStorage` can be empty at `onAppear` and fill in
/// some hundred milliseconds later.
struct IPadSceneStart {
    /// This process's claim on the last used window's tabs. The first
    /// notebook scene to start takes it. The claim stays held while iPadOS
    /// still has the session of any notebook scene that has started. When
    /// the person has closed all of them, the next new window takes the tabs
    /// again.
    struct Claim: Equatable {
        var taken = false
        /// The session ids of the notebook scenes that have started.
        var scenes: Set<String> = []

        /// `open` are the session ids of `UIApplication.openSessions`, which
        /// include scenes disconnected to save memory and leave out windows
        /// the person closed. Before any scene has said its id, a taken
        /// claim is held.
        func isHeld(open: Set<String>) -> Bool {
            taken && (scenes.isEmpty || !scenes.isDisjoint(with: open))
        }
    }

    @MainActor static var claim = Claim()

    /// Whether this scene has held more than start tabs.
    private(set) var used = false

    /// What the scene showed when it had no saved tabs of its own; nil once
    /// its tabs are its own to save.
    private(set) var untouched: IPadRestorableTabSet?

    /// Whether the scene's saved tabs may still arrive, and so mustn't be
    /// written over.
    var isProvisional: Bool { untouched != nil }

    /// The tabs a scene restores at its first appear: its own, else the
    /// app's last ones, when no other notebook scene holds the claim.
    static func tabs(own: String, last: String, claim: inout Claim, open: Set<String>) -> String? {
        let held = claim.isHeld(open: open)
        // The scenes it was held by are gone: this one's claim is new.
        if !held { claim.scenes = [] }
        claim.taken = true
        if !own.isEmpty { return own }
        return held || last.isEmpty ? nil : last
    }

    /// The app-wide copy to write for a scene showing `snapshot`, or nil to
    /// leave it: only the scene in front writes it (`active`), and a scene
    /// that has only ever shown start tabs never does, so a blank window
    /// doesn't erase the kept tabs. One whose tabs were all closed writes
    /// that there are none.
    mutating func appCopy(of snapshot: String, active: Bool) -> String? {
        if !Self.holdsNothing(snapshot) { used = true }
        return active && used ? snapshot : nil
    }

    private static func holdsNothing(_ snapshot: String) -> Bool {
        guard let set = IPadRestorableTabSet(saved: snapshot) else { return true }
        return set.tabs.allSatisfy { tab in
            if case .page(let target, _, _, _, _) = tab { return target.isBlankThisDevice }
            return false
        }
    }

    /// The scene had no saved tabs, and shows `snapshot`.
    mutating func awaitSaved(showing snapshot: String) {
        untouched = Self.shape(snapshot)
    }

    /// The scene's tabs changed to `snapshot`. Returns whether to save it:
    /// not while only page details differ from what a provisional scene
    /// started with. A real change makes the tabs the scene's own.
    mutating func shouldSave(_ snapshot: String) -> Bool {
        guard let untouched else { return true }
        guard Self.shape(snapshot) != untouched else { return false }
        self.untouched = nil
        return true
    }

    /// What to do with saved tabs that arrive late.
    enum Arrival: Equatable {
        case ignore
        case restore
        /// Keep what the scene shows, and save it as the scene's own.
        case keepShown
    }

    /// The scene's saved value changed from outside, to `saved`, while it
    /// shows `snapshot`. Only a provisional scene whose tabs nobody has
    /// changed takes it, and not when `used`: restoring would discard a page
    /// the person used or has unsaved edits in.
    mutating func arrived(_ saved: String, showing snapshot: String, used: Bool) -> Arrival {
        guard let untouched, IPadRestorableTabSet(saved: saved) != nil,
              Self.shape(snapshot) == untouched
        else { return .ignore }
        self.untouched = nil
        return used ? .keepShown : .restore
    }

    /// The scene is leaving the screen: what was saved of it has arrived by
    /// now or won't. Returns whether it was provisional, and so has its tabs
    /// still to save.
    mutating func settle() -> Bool {
        defer { untouched = nil }
        return isProvisional
    }

    private static func shape(_ snapshot: String) -> IPadRestorableTabSet? {
        IPadRestorableTabSet(saved: snapshot)?.withoutPageDetails
    }
}

// MARK: - iPhone

/// What an iPhone launch opens.
enum PhoneReopen: Equatable {
    /// The folder list, with nothing kept.
    case list
    /// Something else was asked for at launch: it wins. The record goes, so
    /// a request that opens nothing leaves the list the next time; one that
    /// opens a notebook records it.
    case dropped
    case thisDevice(path: String)
    case machine(Remote, path: String)

    /// Whether the launch forgets the record.
    var clearsRecord: Bool { self == .list || self == .dropped }

    /// `fileExists` says whether this device's file at a server path is
    /// there, in a folder still in the app. A machine's notebook is not
    /// looked for: its page waits for the machine.
    static func decide(
        _ record: LastOpen.Notebook?, askedElsewhere: Bool = false,
        remotes: [Remote], fileExists: (String) -> Bool
    ) -> PhoneReopen {
        if askedElsewhere { return .dropped }
        guard let record, !record.path.isEmpty else { return .list }
        guard let machine = record.machine else {
            return fileExists(record.path) ? .thisDevice(path: record.path) : .list
        }
        guard let remote = remotes.first(where: {
            $0.hasMachine && $0.id.uuidString.caseInsensitiveCompare(machine) == .orderedSame
        }) else { return .list }
        return .machine(remote, path: record.path)
    }
}

/// What of the iPhone's screen the record follows.
struct PhoneShown: Equatable {
    /// Whether the notebook screen is in the stack, with or without a
    /// reference over it.
    var notebook: Bool
    /// The scene's machine; nil for this device.
    var machine: String?
    /// The page's open file.
    var path: String?
    /// The notebook the page was last asked to open (`PageModel.askedOpen`).
    var asked: String?
    /// Whether the page is connected.
    var ready: Bool
}

/// What a change of `PhoneShown` does to the record.
enum PhoneRecordChange: Equatable {
    case keep
    case clear
    case write(LastOpen.Notebook)

    /// A notebook is recorded as it is asked for, so one whose page is still
    /// loading, or waiting for its machine, is the one reopened. A page that
    /// then reports another replaces it. A page with no path keeps the
    /// record, unless it had a file open and, still connected, now has none.
    static func between(_ old: PhoneShown, _ new: PhoneShown) -> PhoneRecordChange {
        guard old != new else { return .keep }
        guard new.notebook else { return .clear }
        let reported = new.path.flatMap { $0.isEmpty ? nil : $0 }
        let asked = new.asked.flatMap { $0.isEmpty ? nil : $0 }
        func write(_ path: String) -> PhoneRecordChange {
            .write(LastOpen.Notebook(machine: new.machine, path: path))
        }
        if old.asked != new.asked, let asked { return write(asked) }
        if old.path != new.path, let reported { return write(reported) }
        // Back on the notebook screen.
        if !old.notebook || old.machine != new.machine, let path = reported ?? asked {
            return write(path)
        }
        return old.path != nil && reported == nil && new.ready ? .clear : .keep
    }
}

#if os(iOS)
import SwiftUI
import UIKit

/// Keeps `sessionID` as the session of the iPad scene the view is in (#1225).
/// A modifier of its own, so that ContentView's long chain has no branch more
/// for the type checker.
struct SceneSessionTracking: ViewModifier {
    let isEnabled: Bool
    @Binding var sessionID: String?

    func body(content: Content) -> some View {
        content.background {
            if isEnabled {
                SceneSessionReader { sessionID = $0 }
            }
        }
    }
}

/// Says which scene session a view is in, once it is in a window.
struct SceneSessionReader: UIViewRepresentable {
    var onSession: @MainActor (String) -> Void

    func makeUIView(context: Context) -> Reader {
        let view = Reader()
        view.onSession = onSession
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: Reader, context: Context) {
        view.onSession = onSession
    }

    final class Reader: UIView {
        var onSession: (@MainActor (String) -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let id = window?.windowScene?.session.persistentIdentifier else { return }
            // Later, as a view may be updating now.
            DispatchQueue.main.async { [weak self] in self?.onSession?(id) }
        }
    }
}
#endif
