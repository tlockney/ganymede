## 2026-11-30, harden iOS keychain release checks and macOS extension entitlements test (#1065)

Follow-up from Round 1 review of #1061 (Refs #1041):

- Hardened [`apple/scripts/release-ios.sh`](../../apple/scripts/release-ios.sh)
  to require a non-empty AppIdentifierPrefix (`?*."$bundle_id"`) when verifying
  `application-identifier`, reject any second `keychain-access-groups:1` entry
  (including wildcards such as `${app_prefix}*`) on `GanymedeShare.appex` and
  `GanymedeWidgets.appex`, and assert each extension's `Info.plist`
  `GanymedeKeychainGroup` matches `${app_prefix}ganymede.device`.
- Extended `testKeychainAccessGroupsIsolateAppPrivateItems` in
  [`apple/Tests/GanymedeTests/DeviceLedgerTests.swift`](../../apple/Tests/GanymedeTests/DeviceLedgerTests.swift)
  to loop over `GanymedeShare.entitlements` / `Info-Share.plist` and
  `GanymedeWidgets.entitlements` / `Info-Widgets.plist` alongside
  `Ganymede.entitlements` / `Info.plist`, ensuring no macOS Developer ID App
  Group target declares `keychain-access-groups` or `GanymedeKeychainGroup` and
  that every target's App Group matches `$(TeamIdentifierPrefix)com.ganymede-server.Ganymede`.
