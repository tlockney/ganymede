#if os(macOS)
import AppKit
import Observation

/// Whether macOS has finished restoring windows (#1224): a window it restores
/// appears before that, and its saved values arrive after. Observed from
/// `applicationWillFinishLaunching`.
@MainActor
final class WindowRestoration {
    static let shared = WindowRestoration()

    private(set) var isFinished = false
    private var actions: [@MainActor () -> Void] = []
    private var observer: NSObjectProtocol?

    func observe(_ center: NotificationCenter = .default) {
        guard observer == nil else { return }
        observer = center.addObserver(
            forName: NSApplication.didFinishRestoringWindowsNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.finish() }
        }
    }

    /// Runs `action` once restoring has finished: at once if it has.
    func whenFinished(_ action: @escaping @MainActor () -> Void) {
        if isFinished { action() } else { actions.append(action) }
    }

    func finish() {
        guard !isFinished else { return }
        isFinished = true
        let waiting = actions
        actions = []
        for action in waiting { action() }
    }
}

/// A window's wait for what was saved of it (#1224). macOS 27 fills
/// `@SceneStorage` and the window's value some hundreds of milliseconds after
/// the window appears, and until then the window must write none of them.
///
/// `waiting` becomes `due` when the values are in or won't come; the window
/// then calls `settle`, which answers true once.
@MainActor
@Observable
final class SavedTabsWait {
    enum State: Equatable {
        case notWaiting, waiting, due, settled, cancelled
    }

    typealias Schedule = @MainActor (Duration, @escaping @MainActor () -> Void) -> Void

    /// From the saved tabs' arrival, so the others are in too.
    static let settleDelay = Duration.milliseconds(50)
    /// From the first value to arrive while the tabs aren't in: a window an
    /// older version saved has only its target.
    static let withoutTabs = Duration.seconds(1)
    /// From the end of restoring, when no value arrives.
    static let afterRestoring = Duration.seconds(3)
    /// From the start, should restoring never be said to have finished.
    static let limit = Duration.seconds(10)

    private(set) var state = State.notWaiting
    @ObservationIgnored private var arrived = false
    @ObservationIgnored private var tabsArrived = false
    @ObservationIgnored private let schedule: Schedule

    /// `schedule` is for tests.
    init(schedule: Schedule? = nil) {
        self.schedule = schedule ?? { delay, action in
            _ = Task { @MainActor in
                try? await Task.sleep(for: delay)
                action()
            }
        }
    }

    /// Whether a window appearing for the first time, with no handoff or
    /// request, waits: one macOS is restoring whose tabs aren't in. With the
    /// setting off it waits either way, to leave out what arrives.
    static func isNeeded(savedTabs: String, reopens: Bool, restoringFinished: Bool) -> Bool {
        !restoringFinished && (savedTabs.isEmpty || !reopens)
    }

    /// Whether the window must not write what is saved of it: from `start`
    /// until `settle`, and for good in a window that went away meanwhile.
    var isHolding: Bool {
        switch state {
        case .waiting, .due, .cancelled: true
        case .notWaiting, .settled: false
        }
    }

    func start(restoration: WindowRestoration) {
        guard state == .notWaiting else { return }
        state = .waiting
        schedule(Self.limit) { [weak self] in self?.end() }
        restoration.whenFinished { [weak self] in
            self?.schedule(Self.afterRestoring) { [weak self] in self?.end() }
        }
    }

    /// One of the saved values, or the window's value, changed. `hasTabs` is
    /// whether the saved tabs are in by now.
    func valueArrived(hasTabs: Bool) {
        guard state == .waiting else { return }
        if hasTabs {
            guard !tabsArrived else { return }
            tabsArrived = true
            schedule(Self.settleDelay) { [weak self] in self?.end() }
        } else if !arrived {
            schedule(Self.withoutTabs) { [weak self] in self?.end() }
        }
        arrived = true
    }

    /// Whether the window restores now.
    func settle() -> Bool {
        guard state == .due else { return false }
        state = .settled
        return true
    }

    /// The window is going away.
    func cancel() {
        if state == .waiting || state == .due { state = .cancelled }
    }

    private func end() {
        if state == .waiting { state = .due }
    }
}

/// What a window that has waited does with its page (#1224).
enum SettledWindow: Equatable {
    /// Its tabs are restored.
    case restored
    /// No tabs came of what was saved: it shows the window's value.
    case showArrived(WindowTarget)
    /// The setting is off: what arrived is left out.
    case startFolder
    /// Nothing came.
    case asItIs

    /// `restore` restores the saved values and says whether tabs came of them;
    /// it isn't called with the setting off. `arrived` is read after it.
    @MainActor
    static func after(
        reopens: Bool, arrived: @autoclosure () -> WindowTarget?, restore: () -> Bool
    ) -> SettledWindow {
        guard reopens else { return .startFolder }
        if restore() { return .restored }
        return arrived().map(SettledWindow.showArrived) ?? .asItIs
    }
}
#endif
