## 2026-12-15, iPad menu keys and the focused page (#1219)

Three iPad menu bugs with one cause in common: the menus read the scene's
focused values, which after a first launch can stay nil while the window
is key (#1348), and SwiftUI doesn't rebuild the iPad menu on every
focused-value change, so an item built disabled stays disabled.

- **Zen and toolbar keys (#1219).** View › Enter Zen Mode and Show/Hide
  Toolbar were `.disabled(toggles == nil)`. The hidden ⌃⌘Z and ⌥⌘T buttons
  in `iPadRoot` (#1207) covered for that, but a second button with an item's
  key takes the key from the item, so the menu showed no key beside those
  two. That is why, in #1218, the items' own keys "didn't fire after a fresh
  boot" once the buttons were gone: the items had been built disabled. Now
  the hidden buttons are gone, the items are never disabled on the iPad, and
  their actions fall back to the key scene's toggles (`KeyScene`): each iPad
  scene root puts a zero-size `KeySceneProbeView` in its window that holds
  its Zen toggles and active page, and `KeyScene` picks the probe whose
  window is key (or the only one).
- **Page commands (#1348).** Cell, Kernel, Save, journal, New Notebook, New
  DuckDB Console and Open Example Notebooks are never disabled for a nil
  page, and act on `KeyScene.page(focused:)`: the focused page, else the
  key scene's active page, else (no iPad scene, the iPhone)
  `PageModel.keyWindowPage`. The scene's own answer comes first because a
  background iPad tab's web view is in the key window too, at opacity 0,
  so `keyWindowPage` alone could pick another tab's page. The action checks
  the page's state when pressed, as Help › Keyboard Shortcuts did (#1345),
  which now uses the same lookup. A key that has nothing to act on is still
  taken by the menu; before this, a stale menu did the same whenever it was
  built with a page. Find is the one where that mattered: ⌘F in a text
  editor tab, which has no page, reached the editor's own find bar while
  the item was disabled. Now, with no page, Cell › Find… sends `find(_:)`
  to the first responder, the editor's `CodeTextView`, so its find bar
  shows (`IPadPageButton`'s `withoutPage`).
- **The iPhone.** `IPadCommands` runs there too, and the iPhone has no Zen
  toggles and no probe, so View › Enter Zen Mode and Show/Hide Toolbar stay
  disabled there while no scene offers them (`ZenMenu.unavailable`), as
  before, rather than taking ⌃⌘Z and ⌥⌘T to do nothing.
- **⌘W (#1242).** With Close Tab moved off ⌘W and no other command given
  it (`UserMenuKeys.closeKeyIsFree`), `iPadRoot` adds a hidden ⌘W button
  that does nothing, so the system's Close Window doesn't get the key and
  end the app. It only exists then, so it never takes Close Tab's label.
- **Test hook.** `--uitest-no-focused-menu-values` makes the iPad scene
  publish no focused page or Zen toggles, the first-launch state, so a UI
  test runs the fallbacks every time rather than only on a first launch
  after install.

- **Reading the menu in XCUITest.** Holding ⌘ (`XCUIElement.perform(withKeyModifiers:)`)
  shows nothing XCUITest can read, and `app.menuBars` is empty. On iPadOS 26
  a swipe down from the top centre of the screen shows the menu bar, which
  SpringBoard draws: its menus are `springboard.buttons["View"]`, and an
  item's label ends with its key without modifiers, `Show Inspector, , 0`.
  `IOSMenuUITests` opens menus that way, checks the View items' keys and
  chooses Cell › Run All Cells.
- **⇧⌘↩ on the simulator.** Typed with `typeKey` twelve times after launch,
  ⇧⌘↩ never reached Run All Cells' action (a `-UITesting` log of what page
  commands find, `menu-commands.log` in the test root, stayed empty), while
  ⌃⌘Z and ⌥⌘T in the same runs did. Choosing the item from the menu bar runs
  it. Key delivery is #1217's subject, so the test chooses the item.

Not done: `iPadTabCommands` (New Tab, Close Tab, tab cycling) is a focused
value too, and Close Tab is left out of the menu while it is nil, so ⌘W
after a first launch may still reach Close Window. #1394 (the #1164 entry)
made `IPadTabCommands` `Equatable`, so the items refresh when the scene or
its enabling state changes, but that doesn't help while the value is nil:
nothing reaches the menu to compare. That is #1456; `KeyScene` could
hold the scene's tab commands as it holds its Zen toggles. The #1164 entry
also says XCUITest can't open the iPadOS menu bar; the swipe above does.

Tests: `IOSMenuUITests` (Cell › Run All Cells from the menu bar right after
launch, with and without the hook; the View menu's keys; ⌘F in a text
editor tab shows the editor's find bar, choosing Cell › Find… from the
menu bar because a `typeKey` ⌘F there reached neither the item nor the
editor on the CI simulator, #1217's key loss), `IOSZenUITests` (new test with
the hook; its first ⌃⌘Z is retried for #1217's lost presses, noted there
to remove with that fix), `IOSCloseTabKeyUITests` (⌘W with Close Tab on ⌥⌘W), and unit tests
for `closeKeyIsFree` and the launch flag.
