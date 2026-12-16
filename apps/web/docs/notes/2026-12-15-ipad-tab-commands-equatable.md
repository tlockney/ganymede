## 2026-12-15, iPad tab commands follow the focused scene (#1164)

`IPadTabCommands` (`FocusedModels.swift`) has the same shape as `APIReferenceAction`, which left Help › API Reference stuck disabled until it conformed to `Equatable` (#1159): a struct of closures with no `==`, published with `.focusedSceneValue`. It feeds New Tab, Close Tab, New Console and the tab-switching items on the iPad's menu bar.

There was no simulator to probe whether those items go stale (XCUITest can't reach the iPadOS menu bar anyway, see the #1159 entry), so this treats them as at risk and fixes them the same way, rather than waiting for a report.

`IPadTabCommands` now has an `id`, the scene's `windowID`, and conforms to `Equatable` by that `id` plus `canClose`, `canCycle` and `canCreateConsole`. `IPadChrome.swift`'s `.disabled(...)` reads only `canCycle` and `canCreateConsole` (Close Tab is never disabled, #1241); `canClose` stays in `==` because the palette's `iPadMenuState` reads it. The closures are left out, as they can't be compared. Commands from one scene with the same state are equal, so a body pass's fresh closures are no change. A change of scene or of that state makes them unequal, so the items refresh and never keep an old enabled or disabled state.

Because `==` ignores the closures, SwiftUI may keep an older value, so every closure reads live state when it runs. `newNotebook` used to capture a `folder` computed once per body pass; it now computes it inside the closure.

`IPadTabStoreTests.testIPadTabCommandsEqualityFollowsSceneAndState` covers equal for the same scene and state, and unequal for a different scene id or any one state field.

No UI test. A first try opened a second tab with ⌘T, pressed ⌃Tab and checked that the selected tab changed. In the iPad simulator ⌃Tab never reached the app: on CI (UI Tests run 49611857219) and on a local Mac, two tabs stayed with the same one selected two seconds after the key, and XCUITest can't open the iPadOS menu bar to read the item's state (#1159). The test was dropped rather than kept as a check that can't pass.

Not checked: the focus change between two windows in Stage Manager, by hand. Added to ui#1206: with two windows, ⌘T and ⌘W act on the focused one, and Select Next Tab is enabled only in a window with two or more tabs.
