## 2026-11-28, bleeding-edge release channel and hourly update checks (#966)

The Mac app now checks for updates every hour (`SUScheduledCheckInterval: 3600` in
`apple/project.yml`) instead of once a day, and Settings › General › Updates adds a
**Release channel** selector (**Releases** or **Bleeding edge**).

- **Feed signing and per-build enclosures on `main-build`**: `main-build.yml` already runs
  in the `release` environment (restricted to `refs/heads/main`) with the Developer ID
  certificate and notarization key. It now passes `SPARKLE_ED_PRIVATE_KEY` and
  `MAIN_COMMIT` to `apple/scripts/release-app.sh`, which derives `SUPublicEDKey` directly,
  embeds both `SUFeedURL` (releases) and `GanymedeMainFeedURL`
  (`releases/download/main-build/appcast.xml`), signs `Ganymede-macOS.zip`, and writes a
  signed `appcast.xml` whose enclosure points at a per-build copy
  (`Ganymede-macOS-<build>.zip`). `publish` uploads `Ganymede-macOS-<build>.zip`,
  `Ganymede-macOS.zip`, `SHA256SUMS-macOS`, and `appcast.xml` in that order, then prunes
  older per-build zips beyond the latest five. Using per-build enclosure filenames prevents
  a signature mismatch when a client holds an open update dialog across a push to `main`,
  while preserving the permanent `Ganymede-macOS.zip` direct link.
- **Version ordering**: `main-build` keeps `<latest-release-run>.<main-build-run>`
  (`CFBundleVersion`, e.g. `45.123`). Sparkle's standard comparator balances dotted parts,
  so `45 < 45.123 < 45.124 < 46`: opting into **Bleeding edge** updates across main builds,
  and switching back to **Releases** stays on the current build until the next release
  replaces it without downgrading. Settings displays the build number on main builds
  (`UpdateVersion.display`).
- **Channel switching**: `UpdateChannel` defaults to `.releases` on every install
  (including manually downloaded main builds) and persists in `UserDefaults`.
  `AppUpdater` conforms to `SPUUpdaterDelegate` (`feedURLString(for:)`) to pick the
  active feed. Changing the channel drops any pending toolbar update from the old channel
  (downloaded or not) via a fresh controller, and otherwise calls
  `resetUpdateCycleAfterShortDelay()` so Sparkle sees the feed URL changed and checks
  the new channel in the background. Because Sparkle's automatic install-on-quit runs in
  its separate installer process, Settings notes that an update already staged to install
  on quit still finishes.

Unit tests in `UpdateFeedTests`, `UpdateCheckTests`, and `AppUpdaterTests` cover feed
validation, fallback, channel persistence, version display, real
`SPUStandardUpdaterController` delegate wiring (`feedURL`), and channel-switch controller
lifecycle. Live signed Sparkle updates across channels are tracked in the Mac by-hand
checks (ui#399).
