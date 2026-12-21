## 2026-12-17, iPad Close Tab holds ⌘W after a first launch (#1456)

The iPad's File › Close Tab was built from the scene's `iPadTabCommands`
focused value, and left out of the menu while that value was nil. After a
first launch it can stay nil in the menus while the window is key (#1348).
Close Tab's key is then ⌘W, so `UserMenuKeys.closeKeyIsFree` is false and
`iPadRoot` adds no hidden ⌘W guard (#1242): nothing held ⌘W, and the system's
Close Window took it and ended the app. #1444 named this under "Not done".

What changed, as #1444 did for the Zen toggles:

- `KeySceneProbeView` holds the scene's `IPadTabCommands`, which
  `iPadZenRoot` passes to `KeySceneProbe`, and `KeyScene.tabCommands(focused:)`
  returns the focused value, else the key scene's.
- On the iPad, New Tab and Close Tab are always in the File menu
  (`IPadTabMenu.shown`; the iPhone has no tabs and keeps them out). Pressed,
  they ask `KeyScene.tabCommands`, and with none do nothing. Close Tab is
  still never disabled (#1241), so it always holds ⌘W. The hidden ⌘W guard
  and `closeKeyIsFree` are as they were: they still cover Close Tab moved to
  another key.
- Select Next/Previous Tab are never disabled on the iPad either, since the
  menu isn't rebuilt on every focused-value change and a disabled item could
  stay disabled (#1444). They call the resolved commands, and
  `IPadTabStore.selectNext`/`selectPrevious` cycle only with another tab to
  go to. Off the iPad they are disabled without a focused value, as before.
  With one tab, ⌃Tab and ⌃⇧Tab are now taken by these never-disabled items
  and do nothing; before, they reached the first responder (the terminal
  panel, the editor's text view). Nothing there used ⌃Tab that we know of.
- `KeyScene.tabCommands(focused:)` answers with the focused value, else the
  probe whose window is key, else the only live probe when no window of the
  app is key. It doesn't fall back to the lone probe while another window
  is key: an iPad Terminal or Editor window has no probe, and its ⌘T, ⌘W
  and ⌃Tab must not act on the main scene's tabs (`keyProbe`, used by Zen and
  page commands, is unchanged).
- New Notebook and New DuckDB Console use the resolved tab commands when
  pressed, and still fall back to the page when there are none. The console
  runs only when `canCreateConsole` is true, as its disabled state said for
  a focused value.
- `--uitest-no-focused-menu-values` now withholds the tab commands too (the
  focused value is nil in `iPadRoot`; the probe still has them), so the
  fallbacks run on every launch.

Tests: unit tests for `IPadTabMenu.shown` (`IPadTabMenuTests`, iPad and
other devices, with and without the value). UI tests on the iPad simulator,
all under `--uitest-no-focused-menu-values`; they run in a dispatched
`ui-tests.yml` run, which is not a PR check:

- `IOSCloseTabKeyUITests.testIPadCommandWClosesANotebookTabWithoutFocusedMenuValues`:
  ⌘W closes a notebook's tab with no ⌘T first, so it fails without the
  probe fallback.
- `IOSCloseTabKeyUITests.testIPadCommandWClosesTabsWithoutFocusedMenuValues`:
  ⌘T, then ⌘W closes the second tab and keeps the app, and ⌘W on the lone
  blank tab keeps it too. It fails, not skips, when ⌘T never opens a tab.
- `IOSTabMenuFallbackUITests.testIPadControlTabCyclesTabsWithoutFocusedMenuValues`:
  ⌃Tab goes from the blank second tab back to the notebook's.
- `IOSTabMenuFallbackUITests.testIPadCommandNOpensANotebookWithoutFocusedMenuValues`:
  ⌘N on the blank start tab opens a notebook.
- `IOSMenuUITests.testIPadFileMenuShowsCloseTabRightAfterLaunch`: File ›
  Close Tab's label from the menu bar ends with `, w`.
