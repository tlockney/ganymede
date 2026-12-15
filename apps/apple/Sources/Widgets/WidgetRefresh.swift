import DeviceBridge
import Foundation

// Opt-in headless background refresh for notebook widgets (#494), decoupled
// from WidgetKit so unit tests can exercise every policy branch and run real
// notebooks through `ScriptRunner` without a WidgetKit host.

/// How often an opted-in widget asks WidgetKit for a new timeline.
enum WidgetRefreshInterval: String, CaseIterable, Codable, Equatable, Sendable {
    case fifteenMinutes
    case thirtyMinutes
    case hourly
    case threeHours
    case sixHours

    var seconds: TimeInterval {
        switch self {
        case .fifteenMinutes: 15 * 60
        case .thirtyMinutes: 30 * 60
        case .hourly: 60 * 60
        case .threeHours: 3 * 60 * 60
        case .sixHours: 6 * 60 * 60
        }
    }

    var label: String {
        switch self {
        case .fifteenMinutes: "15 minutes"
        case .thirtyMinutes: "30 minutes"
        case .hourly: "1 hour"
        case .threeHours: "3 hours"
        case .sixHours: "6 hours"
        }
    }
}

/// Platform- and WidgetKit-independent representation of `TimelineReloadPolicy`.
enum WidgetRefreshPolicy: Equatable, Sendable {
    case never
    case after(Date)
}

/// Result of resolving one widget timeline step.
struct WidgetTimelineOutcome: Equatable {
    let state: WidgetState
    let policy: WidgetRefreshPolicy
    /// True when the background runner actually ran for this timeline.
    let ranBackgroundRefresh: Bool
    /// Error from the background run, if any. Previously published widget
    /// content stays intact even when a refresh run fails.
    let refreshError: String?
}

@MainActor
enum WidgetRefresher {
    /// Tight execution budget inside WidgetKit's timeline budget (#494).
    static let timeLimit: TimeInterval = 10

    /// The widget extension's headless bridge: "always only" permission ledger
    /// (no `ledgerPrompter`, identical to `ShareModel.bridge`), the non-UI
    /// device namespaces including shared named `device.secrets` (#1020), and
    /// `device.widget.update` writing straight to the App Group defaults WITHOUT
    /// reloading timelines (avoiding a recursive timeline reload loop inside
    /// `timeline(for:in:)`).
    static func makeBridge(
        defaults: UserDefaults,
        ledgerStore: LedgerStore? = nil,
        secrets: SharedSecrets? = nil,
        widgetsKey: String = AppGroup.widgetsKey,
        enabled: (@MainActor () -> Bool)? = nil,
        widgetReloader: (@MainActor () -> Void)? = nil
    ) -> DeviceBridge {
        let bridge = DeviceBridge(ledger: PermissionLedger(store: ledgerStore ?? AppGroup.ledgerStore()))
        bridge.addLocation()
        bridge.addMotion()
        bridge.addContacts()
        bridge.addReminders()
        bridge.addSecrets(secrets ?? AppGroup.sharedSecrets())
        let store = UserDefaultsWidgetStore(
            defaults: defaults,
            widgetKind: nil,
            reloadsTimelines: false,
            reloader: widgetReloader
        )
        let isEnabled = enabled ?? { defaults.bool(forKey: widgetsKey) }
        bridge.addWidgets(PublishedWidgets(store: store), enabled: isEnabled)
        return bridge
    }

    /// Runs a notebook copy headless in `ScriptRunner` under the tight widget
    /// time budget.
    static func runNotebook(
        data: Data,
        notebookPath: String,
        bridge: DeviceBridge,
        engine: String,
        timeLimit: TimeInterval = timeLimit
    ) async -> ScriptResult {
        do {
            let source = try ScriptSource.notebook(data)
            let runner = ScriptRunner(
                bridge: bridge,
                notebook: notebookPath,
                input: RunInput(),
                timeLimit: timeLimit,
                engine: engine
            )
            return await runner.run(source)
        } catch {
            return ScriptResult(error: "\(error)")
        }
    }

    /// Resolves one timeline entry and its reload policy.
    ///
    /// - When Notebook Widgets are off (`enabled == false`), never runs code
    ///   and returns `.off` with `.never`.
    /// - When `refreshInBackground == false` (the default), never runs code
    ///   and returns `.never`.
    /// - When `refreshInBackground == true` and the notebook has an App Group
    ///   copy in `notebooks`, executes the copy headless under `notebookPath`
    ///   (matching `selection`, `PublishedWidgets`, and `PermissionLedger`),
    ///   re-reads the switch and published widgets from `defaults`, and
    ///   returns `.after(now + interval)`.
    static func resolveTimeline(
        enabled: Bool? = nil,
        defaults: UserDefaults?,
        selection: String?,
        refreshInBackground: Bool,
        interval: WidgetRefreshInterval = .hourly,
        notebooks: WidgetNotebooks?,
        ledgerStore: LedgerStore? = nil,
        secrets: SharedSecrets? = nil,
        now: Date = Date(),
        timeLimit: TimeInterval = timeLimit,
        widgetReloader: (@MainActor () -> Void)? = nil,
        engine: (@MainActor () -> String?)? = nil,
        run: ((_ data: Data, _ notebookPath: String, _ defaults: UserDefaults) async -> ScriptResult)? = nil
    ) async -> WidgetTimelineOutcome {
        let widgetsEnabled = enabled ?? (defaults?.bool(forKey: AppGroup.widgetsKey) ?? false)
        guard widgetsEnabled else {
            return WidgetTimelineOutcome(state: .off, policy: .never, ranBackgroundRefresh: false, refreshError: nil)
        }
        guard let selection, let (notebookPath, _) = WidgetState.parse(selection) else {
            return WidgetTimelineOutcome(state: .unset, policy: .never, ranBackgroundRefresh: false, refreshError: nil)
        }

        var ran = false
        var refreshError: String?
        var policy: WidgetRefreshPolicy = .never

        if refreshInBackground,
           let defaults,
           let notebooks,
           let entry = notebooks.entry(for: notebookPath),
           let data = try? notebooks.data(for: entry)
        {
            if let customRun = run {
                ran = true
                let result = await customRun(data, notebookPath, defaults)
                refreshError = result.error
                policy = .after(now.addingTimeInterval(interval.seconds))
            } else if let engineSource = (engine ?? { ScriptRunner.bundledEngine() })() {
                ran = true
                let bridge = makeBridge(
                    defaults: defaults,
                    ledgerStore: ledgerStore ?? AppGroup.ledgerStore(),
                    secrets: secrets,
                    enabled: { enabled ?? defaults.bool(forKey: AppGroup.widgetsKey) },
                    widgetReloader: widgetReloader
                )
                let result = await runNotebook(
                    data: data,
                    notebookPath: notebookPath,
                    bridge: bridge,
                    engine: engineSource,
                    timeLimit: timeLimit
                )
                refreshError = result.error
                policy = .after(now.addingTimeInterval(interval.seconds))
            } else {
                refreshError = "the runner isn't in this build"
            }
        }

        // Re-read the switch after the async run in case the user turned
        // Notebook Widgets off while the refresh was executing.
        let stillEnabled = enabled ?? (defaults?.bool(forKey: AppGroup.widgetsKey) ?? false)
        if ran, !stillEnabled, let defaults {
            // The switch went off mid-run: whatever the run published after the
            // switch-off cleared the store must not come back (#494).
            let store = UserDefaultsWidgetStore(defaults: defaults, widgetKind: nil, reloadsTimelines: false)
            PublishedWidgets(store: store).removeAll()
        }
        let state = WidgetState.resolve(
            enabled: stillEnabled,
            published: WidgetState.published(in: defaults),
            selection: selection
        )
        return WidgetTimelineOutcome(
            state: state,
            policy: stillEnabled ? policy : .never,
            ranBackgroundRefresh: ran,
            refreshError: refreshError
        )
    }
}
