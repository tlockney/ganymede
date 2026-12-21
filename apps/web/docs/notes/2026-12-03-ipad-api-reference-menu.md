## 2026-12-03, iPad Help › API Reference enabled (#1159)

On the iPad's menu bar, Help › API Reference stayed greyed out (#1159), including on the start screen. `IPadAPIReferenceButton` (`IPadChrome.swift`) is disabled while `@FocusedValue(\.showAPIReference)` is nil, and `ContentView.iOSRoot` publishes that value with `.focusedSceneValue`. The value was published in every state; the item never picked it up.

The cause is the value's type. `APIReferenceAction` was a struct with a closure and no `==`. It now conforms to `Equatable` by an `id` naming the scene that publishes it: the main window's `windowID`, or a Terminal or Editor scene's own id (`APIReferencePresenterModifier`). Actions from one scene compare equal, since each body pass makes a new closure over the same `@State`; another scene's action differs, so after a focus change the item takes the focused scene's closure. Nil versus non-nil still compares unequal. `APIReferenceTests.testAPIReferenceActionEqualityFollowsSceneID` covers the comparison.

`IPadTabCommands` has the same shape (a struct of closures with no `==`) and feeds New Tab, Close Tab and the tab-switching items; whether those go stale the same way is not checked here (#1164).

A first attempt republished the value inside `iPadRoot` instead of on `iOSRoot`'s `Group`. That made no difference: a `Group`'s modifiers apply to the view it resolves to.

### What the simulator shows

iPad Air 11-inch (M4) Simulator, iPadOS 26.5, `xcodebuild test` on the UI-test harness. Temporary probe commands (removed before the commit) read the same focused values, and one carried the real `.disabled(showAPIReference == nil)` condition behind a key equivalent, so its state could be observed without the menu bar:

| State                                   | value | item with the real condition           |
| --------------------------------------- | ----- | -------------------------------------- |
| (a) start screen                        | set   | disabled before the fix, enabled after |
| (b) notebook tab, focus in the web view | set   | enabled after the fix                  |
| (c) same notebook, focus on the sidebar | set   | enabled after the fix                  |

XCUITest can't reach the iPadOS menu bar in the simulator (`app.menuBars.count == 0` without a hardware keyboard), so there is no UI test. By-hand line for #273:

- [ ] **iPad, Help › API Reference.** With a hardware keyboard, open the menu bar (swipe down from the top, or hold ⌘) on the start screen, with a notebook open and the cursor in a cell, with focus outside the notebook, and in a Terminal or Editor window, with a main window beside it in Stage Manager (the reference opens in the focused window): Help › API Reference is enabled and opens the reference; Done closes it.

Verified: `npm run check` and `npm test` pass; `xcodebuild build` succeeds for `Ganymede-iOS` (before the `id` was added; CI builds and tests the final change). The Terminal and Editor scenes were not probed in the simulator; the by-hand line covers them.
