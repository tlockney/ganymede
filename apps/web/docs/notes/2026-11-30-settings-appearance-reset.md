## 2026-11-30, Reset Settings appearance on System (#856)

Fixed the Settings window (macOS) and Settings sheet (iPadOS/iOS) staying stuck
on Light or Dark after switching **System → Light → System** or
**System → Dark → System** in Settings › Appearance.

### What happened

`AppThemeModifier` in `apple/Sources/Ganymede/AppTheme.swift` applied SwiftUI's
`.preferredColorScheme(scheme)` on root scenes alongside
`ThemeStore.applyAppearance()` (`NSApp.appearance` on macOS and
`UIWindow.overrideUserInterfaceStyle` on iOS). Switching to `.light` or `.dark`
caused SwiftUI to pin an explicit appearance override on the hosting window /
presented sheet. Passing `nil` back to `.preferredColorScheme(_:)` on **System**
does not reliably clear that override on macOS `Settings` windows or presented
iOS sheets, so Settings stayed pinned even after `NSApp.appearance = nil` /
`UIWindow.overrideUserInterfaceStyle = .unspecified` restored the main display.

### What changed

- Removed `.preferredColorScheme(scheme)` from `AppThemeModifier` so appearance
  overrides are driven solely through AppKit (`NSApp.appearance`) and UIKit
  (`UIWindow.overrideUserInterfaceStyle`) via `ThemeStore.applyAppearance()`,
  letting every window and presented sheet inherit the system appearance when
  reset to `.system`.
- Added `AppAppearance.nsAppearance` (macOS) and
  `AppAppearance.uiUserInterfaceStyle` (iOS), guarded `applyAppearance()` on
  `updatesGlobalSnapshot`, skipped redundant writes on `NSApp` and live
  `UIWindow`s (while keeping the `UIWindow.appearance()` proxy write
  unconditional), and aligned `ThemeSettings.previewScheme` with
  `UITestHarness.preferredColorScheme`.
- Added macOS (`testAppearanceOverrideResetsToSystemWithoutPinningWindowAppearance`)
  and iOS (`testAppearanceOverrideResetsWindowAndChildHostingControllerToSystem`)
  regression tests in `apple/Tests/GanymedeTests/AppThemeTests.swift` (since
  `GanymedeTests-iOS` is hostless with no `UIApplication`/`UIWindowScene`,
  modal `present(_:animated:)` does not attach views to `UIWindow`, so the unit
  test verifies `UIWindow` + embedded child `UIHostingController` trait
  propagation), plus Mac (#399) and iPad/iPhone (#273) by-hand verification
  items for the exact System → Light → System / System → Dark → System
  sequences in live Settings windows and sheets.
