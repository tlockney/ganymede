import DeviceBridge
import Foundation

// The App Group the apps share with their extensions (#449). Its
// identifier is in each bundle's Info.plist as `GanymedeAppGroup`:
// `group.com.ganymede-server.Ganymede` on iOS, registered for the team
// with a profile per target, and the team-prefixed
// `<TeamID>.com.ganymede-server.Ganymede` on macOS, which a Developer ID
// build can use with no profile.

enum AppGroup {
    /// This bundle's group, or nil in a bundle without one (unit tests)
    /// or in a build with no team.
    static var id: String? {
        usable(Bundle.main.object(forInfoDictionaryKey: "GanymedeAppGroup") as? String, bundleID: Bundle.main.bundleIdentifier)
    }

    /// `id` if it names a real group: not empty, and not the app's own
    /// bundle ID, which a Mac build with no team (CI's, an unsigned local
    /// one) gets from an empty team prefix. Defaults with that suite name
    /// would be the app's own, and moving the ledger into them would
    /// delete it.
    static func usable(_ id: String?, bundleID: String?) -> String? {
        guard let id, !id.isEmpty, id != bundleID else { return nil }
        #if os(macOS)
        // A team-prefixed group, as `<TeamID>.com.ganymede-server.Ganymede`.
        guard !id.hasPrefix("com.") else { return nil }
        #endif
        return id
    }

    /// The group's container, or nil when this build has no group.
    static func container() -> URL? {
        id.flatMap { FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0) }
    }

    /// The group's defaults, or nil when this build has no group.
    static func defaults() -> UserDefaults? {
        guard container() != nil, let id else { return nil }
        return UserDefaults(suiteName: id)
    }

    /// Settings › Device's share-sheet switch, in the group's defaults so
    /// the extension can read it; off by default while the runner is a
    /// spike.
    static let shareSheetKey = "ganymede.runner.shareSheet"

    /// Settings › Device › Notebook Widgets (#436), off by default: the
    /// app turns on `device.widget.update`, and the widget shows content.
    static let widgetsKey = "ganymede.runner.widgets"

    /// The notebook widget's kind, which the app asks WidgetKit to reload.
    static let widgetKind = "NotebookWidget"

    /// The keychain access group shared by the app and its extensions
    /// (docs/secrets.md), or nil in unsigned/test builds with no team.
    /// On iOS this is `$(AppIdentifierPrefix)ganymede.device` (explicitly
    /// targeted via `kSecAttrAccessGroup`; the main iOS app lists its own
    /// bundle identifier first in `keychain-access-groups` so app-private
    /// `Keychain` items stay isolated from extensions, #1041). On macOS it
    /// reuses the team-prefixed App Group (`<TeamID>.com.ganymede-server.Ganymede`),
    /// which Developer ID builds can carry without an embedded provisioning profile.
    static var keychainAccessGroup: String? {
        #if os(macOS)
        return id
        #else
        return usableKeychainGroup(Bundle.main.object(forInfoDictionaryKey: "GanymedeKeychainGroup") as? String)
        #endif
    }

    /// `id` if it carries a real team prefix (not empty, and not bare
    /// `ganymede.device` from an empty `$(AppIdentifierPrefix)` in unsigned CI
    /// builds).
    static func usableKeychainGroup(_ id: String?) -> String? {
        guard let id, !id.isEmpty, !id.hasPrefix("ganymede.") else { return nil }
        return id
    }

    /// The shared named secrets store backed by the shared keychain access
    /// group and App Group defaults (falling back to `.standard` without a
    /// group, as in unsigned builds and unit tests).
    @MainActor
    static func sharedSecrets() -> SharedSecrets {
        SharedSecrets(
            store: KeychainSecretStore(accessGroup: keychainAccessGroup),
            defaults: defaults() ?? .standard,
            gateKey: id ?? "ganymede.device.secrets"
        )
    }

    /// The permission ledger's store, shared with the extensions: the
    /// group's defaults, holding a copy of the app's own answers from
    /// before the group (#449). Nil without a group, which leaves the
    /// ledger in the app's defaults.
    @MainActor
    static func ledgerStore() -> LedgerStore? {
        guard let group = defaults() else { return nil }
        copyOnce(ledgerKey, from: .standard, to: group)
        return UserDefaultsLedgerStore(key: ledgerKey, defaults: group)
    }

    static let ledgerKey = "ganymede.device.ledger"

    /// Moves `key` into `group` unless it's there already, so a later
    /// revoke in the group isn't undone by the old copy. The app's rows
    /// are removed, so a build without the group, or with another one,
    /// starts empty rather than with answers since revoked.
    static func copyOnce(_ key: String, from app: UserDefaults, to group: UserDefaults) {
        guard let rows = app.object(forKey: key) else { return }
        if group.object(forKey: key) == nil { group.set(rows, forKey: key) }
        app.removeObject(forKey: key)
    }
}
