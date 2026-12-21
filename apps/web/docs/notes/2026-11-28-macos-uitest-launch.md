## 2026-11-28, Open initial macOS window and fix UI test helpers (#919)

Fixed macOS `GanymedeUITests` failures seen on the first `ui-tests` runner dispatch:

- `apple/Sources/Ganymede/GanymedeApp.swift`: under `-UITesting` (where `XCUIApplication` launches with `-ApplePersistenceIgnoreState YES` and SwiftUI does not open a default window for the typed `WindowGroup`), open the initial workspace scene once `WorkspaceTabs.openByID` registers.
- `apple/Sources/Ganymede/RemotesView.swift`: added `.accessibilityLabel("Remove \(remote.title)")` to the macOS remote row remove button.
- `apple/Tests/GanymedeUITests/`: added `GanymedeUITestCase.builtAppURL()` and `sidebarRow(_:in:)` helpers so tests find `Ganymede.app` / bundled `ganymede` CLI outside `GanymedeUITests-Runner.app`, match stem-only notebook titles in the Mac sidebar, handle `AXRadioButton` segments in `inspector-tab-picker`, and reopen a fresh machine tab when `PlaceMenu` opens in a tab rather than a second window.
- `apple/scripts/run-uitests.sh` and `.github/workflows/ui-tests.yml`: pass `UITEST_GAN_CLI` as an absolute path to `xcodebuild`.
