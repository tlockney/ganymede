import Foundation
import OSLog
import UserNotifications

#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// A local notification the page asked for (#1391): the agent in a journal
/// asked the person something, or finished. The page decides when
/// (`journal-notify.ts`); the app only shows it, and routes a tap back to
/// the journal, in the window's own place.
///
/// The page posts `{ id, title, body, path }` to the `notify` handler; the
/// app adds the place of the window it came from.
struct JournalNotification: Equatable {
    var id: String
    var title: String
    var body: String
    /// The notebook a tap opens: a path on the page's own server, from its
    /// root (a machine's, or this Mac's background server's `root_dir`).
    var path: String
    /// The window's place, which decides how a tap opens `path`.
    var place: Place

    /// How much of a message is kept: the page is trusted to show the
    /// person what the agent said, not to fill the screen.
    static let maxTitle = 200
    static let maxBody = 500

    /// The `userInfo` key that carries the notebook's path.
    static let pathKey = "journalPath"
    /// The `userInfo` key that carries the window's place, as JSON.
    static let placeKey = "journalPlace"

    init(id: String, title: String, body: String, path: String, place: Place = .thisDevice) {
        self.id = id
        self.title = title
        self.body = body
        self.path = path
        self.place = place
    }

    /// The page's message from a window of `place`; nil when it lacks an id,
    /// a title or a path.
    init?(body message: Any, place: Place = .thisDevice) {
        guard let fields = message as? [String: Any],
              let id = fields["id"] as? String, !id.isEmpty,
              let title = fields["title"] as? String, !title.isEmpty,
              let path = fields["path"] as? String, !path.isEmpty
        else { return nil }
        self.id = id
        self.title = String(title.prefix(Self.maxTitle))
        self.body = String((fields["body"] as? String ?? "").prefix(Self.maxBody))
        self.path = path
        self.place = place
    }

    /// What a tap needs to find the journal again: its path, and the place
    /// of the window it was in.
    var userInfo: [String: Any] {
        var info: [String: Any] = [Self.pathKey: path]
        if let data = try? JSONEncoder().encode(place), let json = String(data: data, encoding: .utf8) {
            info[Self.placeKey] = json
        }
        return info
    }

    /// What a tap does.
    enum Route: Equatable {
        /// Not a journal notification (another part of the app's, such as a
        /// notebook's `device.notifications`): nothing to do, and no error.
        case notAJournal
        /// This device's window: follow the `ganymede://open` link, as any
        /// other link to a notebook is followed (its path is from the app's
        /// server root, which the link handler resolves).
        case link(URL)
        /// A machine's window, or this Mac's background server's: `path` is
        /// from that server's root, so it opens in a window of `place`.
        case machine(Place, path: String)
        /// A path the place's windows don't open (absolute, `~` or climbing).
        case refused
    }

    /// Where a tap on a notification with `userInfo` goes: the way
    /// `Place.linkAction` routes a click on the same `ganymede://open` link
    /// in that place's window, so a notebook of a machine, or of the
    /// background server, is not looked for on this Mac's disk.
    static func route(userInfo: [AnyHashable: Any]) -> Route {
        guard let path = userInfo[pathKey] as? String, !path.isEmpty else { return .notAJournal }
        guard let url = openURL(path: path) else { return .refused }
        let place = (userInfo[placeKey] as? String)
            .flatMap { try? JSONDecoder().decode(Place.self, from: Data($0.utf8)) } ?? .thisDevice
        switch place.linkAction(for: url, clicked: true) {
        case .openOnMachine(let path): return .machine(place, path: path)
        // The system's link handler resolves a path against this device's
        // root, which only this device's own windows have.
        case .openExternally: return place == .thisDevice ? .link(url) : .refused
        case .allow, .cancel, .refuse: return .refused
        }
    }

    /// `ganymede://open?path=`, with the path encoded by `AppURL`'s ASCII
    /// rules, so a non-ASCII name (`Café.ipynb`) and `&`, `=`, `+` survive.
    static func openURL(path: String) -> URL? {
        guard let base = URL(string: "\(AppURL.scheme)://open") else { return nil }
        return AppURL.adding([URLQueryItem(name: "path", value: path)], to: base)
    }
}

/// Shows journal notifications through UNUserNotificationCenter and opens
/// the journal when one is tapped. The first notification asks the person's
/// permission; one that is refused is logged and dropped, since the page
/// can't do anything about it and the person said no.
@MainActor
final class JournalNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = JournalNotifier()

    private let log = Logger(subsystem: "com.ganymede-server.Ganymede", category: "notifications")

    /// Receives taps (and decides how a notification shows while the app is
    /// frontmost). Called once at launch, so a tap that launched the app is
    /// delivered too.
    func install() {
        UNUserNotificationCenter.current().delegate = self
    }

    /// Shows `notification`, asking permission first if it was never asked.
    func show(_ notification: JournalNotification) {
        Task { await post(notification) }
    }

    private func post(_ notification: JournalNotification) async {
        let center = UNUserNotificationCenter.current()
        do {
            let settings = await center.notificationSettings()
            switch settings.authorizationStatus {
            case .notDetermined:
                guard try await center.requestAuthorization(options: [.alert, .sound]) else {
                    log.notice("notifications: permission declined")
                    return
                }
            case .denied:
                log.notice("notifications: permission denied in System Settings")
                return
            default:
                break
            }
            let content = UNMutableNotificationContent()
            content.title = notification.title
            content.body = notification.body
            content.sound = .default
            content.userInfo = notification.userInfo
            // The same id replaces the notification it was shown as.
            let request = UNNotificationRequest(identifier: notification.id, content: content, trigger: nil)
            try await center.add(request)
        } catch {
            log.error("notifications: could not show one: \(error.localizedDescription, privacy: .public)")
        }
    }

    // MARK: UNUserNotificationCenterDelegate

    /// A notification arriving while the app is in front still shows, with
    /// the list and sound too. This delegate is the center's only one, so
    /// it also answers for the notifications of `device.notifications`
    /// (`SystemNotificationScheduler` becomes the delegate only when there
    /// is none), which need the same.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }

    /// A tap opens the journal. One that names no journal (a notebook's
    /// `device.notifications`, which nothing routes) is left alone, without
    /// an error.
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse
    ) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier else { return }
        let userInfo = response.notification.request.content.userInfo
        await MainActor.run { open(userInfo: userInfo) }
    }

    /// Opens the journal a notification's `userInfo` names, as a click on
    /// its link in that window's place would.
    func open(userInfo: [AnyHashable: Any]) {
        switch JournalNotification.route(userInfo: userInfo) {
        case .notAJournal:
            break
        case .refused:
            log.error("notifications: a tapped notification named a path its place can't open")
        case .link(let url):
            #if os(macOS)
            NSWorkspace.shared.open(url)
            #else
            UIApplication.shared.open(url)
            #endif
        case .machine(let place, let path):
            // A window of that place, the front one first; its page reads
            // `path` from its own server's root. A page with no web view is a
            // hibernated iPad tab, which can't open anything until it wakes.
            let pages = PageModel.attachedPages.allObjects.filter { $0.place == place && $0.webView != nil }
            #if os(macOS)
            let page = pages.first { $0.tabSelected && $0.webView?.window?.isKeyWindow == true }
                ?? pages.first { $0.webView?.window?.isKeyWindow == true } ?? pages.first
            #else
            let page = pages.first
            #endif
            // There is no route for a machine's notebook but its own window:
            // the link handler would look for `path` on this device's disk.
            guard let page else {
                log.notice("notifications: the window a tapped notification came from is closed")
                return
            }
            // The tab that owns the page comes to the front first, so the
            // person sees the journal that was opened, not the tab they left.
            #if os(macOS)
            let window = WorkspaceTabs.selectTab(owning: page) ?? page.webView?.window
            #else
            IPadTabStore.selectTab(owning: page)
            #endif
            page.run("open", arg: path)
            #if os(macOS)
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            #endif
        }
    }
}
