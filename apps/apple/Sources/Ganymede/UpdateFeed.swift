#if os(macOS)
import Foundation

/// Which update track the Mac app follows (#966).
///
/// `releases` reads the latest GitHub Release (`SUFeedURL`).
/// `bleedingEdge` reads the rolling `main-build` prerelease (`GanymedeMainFeedURL`).
/// Defaults to `releases` on every install, including manually downloaded main builds.
enum UpdateChannel: String, CaseIterable, Identifiable {
    case releases
    case bleedingEdge = "bleeding-edge"

    var id: String { rawValue }

    static let defaultsKey = "updateReleaseChannel"

    static func load(from defaults: UserDefaults = .standard) -> UpdateChannel {
        guard let raw = defaults.string(forKey: defaultsKey),
              let channel = UpdateChannel(rawValue: raw)
        else { return .releases }
        return channel
    }

    func save(to defaults: UserDefaults = .standard) {
        defaults.set(rawValue, forKey: Self.defaultsKey)
    }
}

/// Where a build looks for updates (#411, #966): the feeds in its Info.plist,
/// when it also has the key updates must be signed with. Release and main builds
/// have both (`release-app.sh`); other builds have neither and don't update
/// themselves.
enum UpdateFeed {
    static let releaseKey = "SUFeedURL"
    static let bleedingEdgeKey = "GanymedeMainFeedURL"

    static func url(in info: [String: Any], channel: UpdateChannel = .releases) -> URL? {
        func value(_ key: String) -> String? {
            let text = (info[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : text
        }
        let feedKey = channel == .bleedingEdge ? bleedingEdgeKey : releaseKey
        guard let feed = value(feedKey), value("SUPublicEDKey") != nil,
              let url = URL(string: feed), url.scheme == "https", url.host != nil
        else { return nil }
        return url
    }

    /// The feed URL for `channel`, falling back to `releases` if this build
    /// doesn't embed a bleeding-edge feed.
    static func feedURL(in info: [String: Any], channel: UpdateChannel) -> URL? {
        url(in: info, channel: channel) ?? url(in: info, channel: .releases)
    }

    /// Whether this build carries a valid bleeding-edge feed URL.
    static func supportsBleedingEdge(in info: [String: Any]) -> Bool {
        url(in: info, channel: .bleedingEdge) != nil
    }
}

/// The running app's version string for Settings: `0.17.0` on a release,
/// `0.17.0 (45.123)` on a build of `main` (whose build number contains a dot).
enum UpdateVersion {
    static func display(in info: [String: Any]) -> String {
        let short = (info["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let version = short.isEmpty ? "?" : short
        let build = (info["CFBundleVersion"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return build.contains(".") ? "\(version) (\(build))" : version
    }
}

/// Whether a check the person starts needs a new updater (#666). Sparkle
/// keeps an update it found for the rest of the process and shows it
/// again without reading the feed, so a release found before a newer one
/// came out would be the one installed; a new updater holds nothing.
///
/// With no session open, whatever the old updater holds may be out of
/// date. In an open session, only the update behind the toolbar button,
/// not yet downloaded, is dropped: a check, a download, a downloaded
/// update or a window the person has seen carries on.
/// `toolbarUpdateDownloaded` is nil when the toolbar shows no update.
enum UpdateCheck {
    static func startsFresh(sessionInProgress: Bool, toolbarUpdateDownloaded: Bool?) -> Bool {
        guard sessionInProgress else { return true }
        return toolbarUpdateDownloaded == false
    }

    /// Whether switching the release channel needs a fresh updater (#966):
    /// when a toolbar update from the old channel (downloaded or not) is
    /// holding a session open, so the toolbar stops offering the other
    /// channel's build. With no session open, keeping the updater lets
    /// `resetUpdateCycleAfterShortDelay()` see the feed URL changed and check
    /// the new channel right away.
    static func resetsControllerOnChannelChange(
        sessionInProgress: Bool, toolbarUpdateDownloaded: Bool?
    ) -> Bool {
        sessionInProgress && toolbarUpdateDownloaded != nil
    }
}
#endif
