## 2026-12-18, Unit-test ZenMenu.unavailable (#1458)

Follow-up (Low) from the round 2 review of PR #1444. On iOS, View › Enter Zen
Mode and Show/Hide Toolbar are disabled off the iPad while no scene offers
Zen toggles, so the iPhone doesn't swallow ⌃⌘Z / ⌥⌘T; no test failed if
either guard went.

The decision is now a pure `ZenMenu.unavailable(isPad:hasToggles:)` in
`ZenMode.swift`, which both unit test targets compile. The iOS-only
`ZenMenu.unavailable(_:)` in `ZenCommands.swift` (not in the test targets)
passes it the idiom and whether the focused value or the key scene has
toggles. `ZenModeTests` covers the iPad (never unavailable, with or without
toggles), the iPhone with toggles (available) and the iPhone without
(unavailable), and a source scan checks both menu items disable through the
helper and the call passes the idiom and both toggle sources.
