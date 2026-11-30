#if os(macOS)
import AppKit
import Sparkle
import SwiftUI

/// Minimal surface `AppUpdater` uses on `SPUStandardUpdaterController`, so
/// unit tests can exercise `AppUpdater`'s channel-switching and lifecycle
/// wiring without starting background network checks.
@MainActor
protocol UpdaterBackend: AnyObject {
    var canCheckForUpdates: Bool { get }
    var automaticallyChecksForUpdates: Bool { get set }
    var automaticallyDownloadsUpdates: Bool { get set }
    var sessionInProgress: Bool { get }
    func checkForUpdates()
    func checkForUpdatesInBackground()
    func resetUpdateCycleAfterShortDelay()
    func observeState(
        onCanCheck: @escaping @MainActor (Bool) -> Void,
        onChecksAutomatically: @escaping @MainActor (Bool) -> Void,
        onDownloadsAutomatically: @escaping @MainActor (Bool) -> Void
    ) -> [NSKeyValueObservation]
}

extension SPUStandardUpdaterController: UpdaterBackend {
    var canCheckForUpdates: Bool { updater.canCheckForUpdates }
    var automaticallyChecksForUpdates: Bool {
        get { updater.automaticallyChecksForUpdates }
        set { updater.automaticallyChecksForUpdates = newValue }
    }
    var automaticallyDownloadsUpdates: Bool {
        get { updater.automaticallyDownloadsUpdates }
        set { updater.automaticallyDownloadsUpdates = newValue }
    }
    var sessionInProgress: Bool { updater.sessionInProgress }
    func checkForUpdates() { checkForUpdates(nil) }
    func checkForUpdatesInBackground() { updater.checkForUpdatesInBackground() }
    func resetUpdateCycleAfterShortDelay() { updater.resetUpdateCycleAfterShortDelay() }

    func observeState(
        onCanCheck: @escaping @MainActor (Bool) -> Void,
        onChecksAutomatically: @escaping @MainActor (Bool) -> Void,
        onDownloadsAutomatically: @escaping @MainActor (Bool) -> Void
    ) -> [NSKeyValueObservation] {
        // Sparkle changes these itself too: its update window has an
        // "Automatically download and install" checkbox.
        [
            updater.observe(\.canCheckForUpdates, options: [.initial, .new]) { updater, _ in
                let value = updater.canCheckForUpdates
                Task { @MainActor in onCanCheck(value) }
            },
            updater.observe(\.automaticallyChecksForUpdates, options: [.initial, .new]) { updater, _ in
                let value = updater.automaticallyChecksForUpdates
                Task { @MainActor in onChecksAutomatically(value) }
            },
            updater.observe(\.automaticallyDownloadsUpdates, options: [.initial, .new]) { updater, _ in
                let value = updater.automaticallyDownloadsUpdates
                Task { @MainActor in onDownloadsAutomatically(value) }
            },
        ]
    }
}

/// Finds and installs new builds of the Mac app (#411, #966), with Sparkle.
///
/// Only signed release and main builds update themselves: `release-app.sh`
/// sets the feeds (`SUFeedURL`, `GanymedeMainFeedURL`) and the key updates
/// are signed with (`SUPublicEDKey`). Other builds (CI, Xcode,
/// `bootstrap.sh`) leave them empty, and the updater is never started.
///
/// Checks run hourly by default (`SUScheduledCheckInterval`), and installing
/// asks first: Settings › General › Updates changes both, as well as the
/// release channel (Releases or Bleeding edge). A scheduled check that finds
/// an update doesn't open Sparkle's window over the person's work: it sets
/// `available`, and the toolbar shows a button that opens it (Sparkle's
/// "gentle reminders"). Check for Updates… in the app menu always opens it.
@MainActor
@Observable
final class AppUpdater: NSObject {
    static let shared = AppUpdater()

    /// The update a scheduled check found and the person hasn't looked at
    /// yet, as its version and stage; nil when there is none.
    /// The Dock icon gets a badge too, for windows without the button.
    private(set) var available: Available? {
        didSet { NSApp?.dockTile.badgeLabel = available == nil ? nil : "1" }
    }
    /// Whether Check for Updates… can run now: not while a check is.
    private(set) var canCheck = false
    /// Sparkle's own settings, kept here so views see them change.
    private(set) var checksAutomatically = false
    private(set) var downloadsAutomatically = false
    /// Selected release channel (#966): persisted in UserDefaults, defaults to
    /// Releases on all installs.
    private(set) var channel: UpdateChannel
    /// Whether this build embeds a bleeding-edge feed URL.
    private(set) var supportsBleedingEdge = false

    struct Available: Equatable {
        var version: String
        /// Downloaded already, so installing doesn't wait for it.
        var downloaded: Bool
    }

    @ObservationIgnored private let infoProvider: () -> [String: Any]
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let controllerFactory: ((AppUpdater) -> any UpdaterBackend)?
    @ObservationIgnored private var controller: (any UpdaterBackend)?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []

    /// Whether this build updates itself: it has a feed and a key, and
    /// the updater started.
    private(set) var isEnabled = false

    init(
        infoProvider: @escaping () -> [String: Any] = { Bundle.main.infoDictionary ?? [:] },
        defaults: UserDefaults = .standard,
        makeController: ((AppUpdater) -> any UpdaterBackend)? = nil
    ) {
        self.infoProvider = infoProvider
        self.defaults = defaults
        self.controllerFactory = makeController
        self.channel = UpdateChannel.load(from: defaults)
        super.init()
    }

    /// Creates the real Sparkle controller wired to this `AppUpdater` as both
    /// `updaterDelegate` and `userDriverDelegate`.
    func makeStandardController(startingUpdater: Bool) -> SPUStandardUpdaterController {
        SPUStandardUpdaterController(
            startingUpdater: startingUpdater, updaterDelegate: self, userDriverDelegate: self
        )
    }

    #if GANYMEDE_TESTS
    func setAvailableForTesting(_ value: Available?) {
        available = value
    }
    #endif

    /// At launch: starts the updater when this build has a feed.
    func start() {
        let info = infoProvider()
        guard controller == nil, UpdateFeed.url(in: info) != nil else { return }
        channel = UpdateChannel.load(from: defaults)
        supportsBleedingEdge = UpdateFeed.supportsBleedingEdge(in: info)
        startController()
        isEnabled = true
    }

    /// Makes a new updater, replacing any old one and what it held.
    private func startController() {
        // The old updater's changes mustn't reach the new one's state.
        observations.forEach { $0.invalidate() }
        observations = []
        controller = nil
        let controller: any UpdaterBackend = controllerFactory?(self)
            ?? makeStandardController(startingUpdater: true)
        self.controller = controller
        observations = controller.observeState(
            onCanCheck: { [weak self] value in self?.canCheck = value },
            onChecksAutomatically: { [weak self] value in self?.checksAutomatically = value },
            onDownloadsAutomatically: { [weak self] value in self?.downloadsAutomatically = value }
        )
    }

    /// Check for Updates…, Check Now, and the toolbar button: Sparkle's
    /// window, with the newest update or a check for one.
    ///
    /// It starts a new updater first when the old one may hold an
    /// out-of-date update (`UpdateCheck.startsFresh`, #666), so the check
    /// reads the feed. An installer already running is resumed by the new
    /// updater too.
    func checkForUpdates() {
        guard let controller else { return }
        if UpdateCheck.startsFresh(
            sessionInProgress: controller.sessionInProgress,
            toolbarUpdateDownloaded: available?.downloaded
        ) {
            available = nil
            startController()
        }
        self.controller?.checkForUpdates()
    }

    func setChecksAutomatically(_ on: Bool) {
        guard let controller else { return }
        controller.automaticallyChecksForUpdates = on
        checksAutomatically = controller.automaticallyChecksForUpdates
        downloadsAutomatically = controller.automaticallyDownloadsUpdates
    }

    func setDownloadsAutomatically(_ on: Bool) {
        guard let controller else { return }
        controller.automaticallyDownloadsUpdates = on
        downloadsAutomatically = controller.automaticallyDownloadsUpdates
    }

    func setChannel(_ newChannel: UpdateChannel) {
        guard newChannel != channel else { return }
        channel = newChannel
        newChannel.save(to: defaults)
        guard let controller else { return }
        if UpdateCheck.resetsControllerOnChannelChange(
            sessionInProgress: controller.sessionInProgress,
            toolbarUpdateDownloaded: available?.downloaded
        ) {
            available = nil
            startController()
            if checksAutomatically {
                self.controller?.checkForUpdatesInBackground()
            }
        } else {
            controller.resetUpdateCycleAfterShortDelay()
        }
    }

    /// The running app's version, for Settings.
    static var currentVersion: String {
        UpdateVersion.display(in: Bundle.main.infoDictionary ?? [:])
    }
}

extension AppUpdater: SPUUpdaterDelegate {
    func feedURLString(for updater: SPUUpdater) -> String? {
        UpdateFeed.feedURL(in: infoProvider(), channel: channel)?.absoluteString
    }
}

// Sparkle calls these on the main thread.
extension AppUpdater: SPUStandardUserDriverDelegate {
    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }

    /// Scheduled checks: the toolbar button shows the update, not Sparkle.
    nonisolated func standardUserDriverShouldHandleShowingScheduledUpdate(
        _ update: SUAppcastItem, andInImmediateFocus immediateFocus: Bool
    ) -> Bool {
        false
    }

    nonisolated func standardUserDriverWillHandleShowingUpdate(
        _ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem, state: SPUUserUpdateState
    ) {
        guard !handleShowingUpdate else { return }
        let found = Available(version: update.displayVersionString, downloaded: state.stage != .notDownloaded)
        MainActor.assumeIsolated { self.available = found }
    }

    nonisolated func standardUserDriverDidReceiveUserAttention(forUpdate update: SUAppcastItem) {
        MainActor.assumeIsolated { self.available = nil }
    }

    nonisolated func standardUserDriverWillFinishUpdateSession() {
        MainActor.assumeIsolated { self.available = nil }
    }
}

/// Ganymede › Check for Updates…
struct CheckForUpdatesCommand: View {
    private let updater = AppUpdater.shared

    var body: some View {
        if updater.isEnabled {
            Button("Check for Updates…") { updater.checkForUpdates() }
                .disabled(!updater.canCheck)
        }
    }
}

/// The toolbar's button while an update waits: opens Sparkle's window,
/// with the release notes and Install, Skip or Remind Me Later.
struct UpdateAvailableButton: View {
    let available: AppUpdater.Available
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.appTheme) private var appTheme

    var body: some View {
        Button {
            AppUpdater.shared.checkForUpdates()
        } label: {
            Label("Update Available", systemImage: "arrow.down.circle.fill")
        }
        .tint(appTheme.color(.accentColor, for: colorScheme))
        .help(available.downloaded
            ? "Ganymede \(available.version) is ready to install"
            : "Ganymede \(available.version) is available")
    }
}

/// Settings › General: whether to check, whether to install without asking,
/// and which release channel to follow (#411, #966).
struct UpdateSettings: View {
    private let updater = AppUpdater.shared

    var body: some View {
        Section("Updates") {
            if updater.isEnabled {
                Toggle("Check for updates automatically", isOn: Binding(
                    get: { updater.checksAutomatically },
                    set: { updater.setChecksAutomatically($0) }
                ))
                Toggle("Download and install updates automatically", isOn: Binding(
                    get: { updater.downloadsAutomatically },
                    set: { updater.setDownloadsAutomatically($0) }
                ))
                .disabled(!updater.checksAutomatically)
                if updater.supportsBleedingEdge {
                    Picker("Release channel", selection: Binding(
                        get: { updater.channel },
                        set: { updater.setChannel($0) }
                    )) {
                        Text("Releases").tag(UpdateChannel.releases)
                        Text("Bleeding edge").tag(UpdateChannel.bleedingEdge)
                    }
                    Text(updater.channel == .bleedingEdge
                        ? "Bleeding edge installs the latest build of main, which may be less stable. Switching back to Releases waits for the next release rather than downgrading; an update already staged to install on quit still finishes."
                        : "Releases installs published versions from GitHub. Bleeding edge tracks the latest build of main. An update already staged to install on quit still finishes.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                LabeledContent("Version \(AppUpdater.currentVersion)") {
                    Button("Check Now") { updater.checkForUpdates() }
                        .disabled(!updater.canCheck)
                }
                Text(updater.checksAutomatically
                    ? "Ganymede checks every hour. When an update is found, a button in the toolbar and a badge on the Dock icon show it; installing asks first unless updates install automatically."
                    : "Ganymede checks only when you click Check Now or choose Check for Updates….")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                LabeledContent("Version", value: AppUpdater.currentVersion)
                Text("This build doesn’t update itself. Releases from GitHub do.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }
}
#endif
