## 2026-12-04, API Reference tab on iPad (#1160)

Step 3a of #1160: the reference is read in a tab of the iPad's main tab
strip, beside the notebooks, and the sidebar shows only its index. The
iPhone keeps the Settings sheet and the menu bar's sheet; that is the next
step.

### What changed

`NavigatorTab.reference` is the iPad capsule's sixth and last tab (`⌘7`),
on this device and on a connected machine, with the Mac's title, symbol and
help text. `ReferenceNavigator` is now cross-platform: the Mac draws it in
its sidebar, the iPad in place of the sidebar's `List` (`IPadChrome.referencePane`,
under the brand header and capsule), since a `List` can't hold another. Its
filter stays `@SceneStorage("navigator.referenceQuery")` on both.

Picking a page or an entry opens the reference in a tab of the main view.
`IPadTabStore.openReference(page:anchor:)` reuses the scene's one reference
tab, retargeting it and bumping its request token when the pick names a page
or anchor, and leaving its page alone for Help (`nil`, `nil`). The tab is
`IPadReferenceTabState`, with its place, page, anchor and request token; `IPadTabHost` hosts `APIReferenceView(url:token:)` for it.
Reusing the tab moves it to the scene's place, so a pick made while
another place's tab is selected doesn't switch the scene back. Help closes
Settings first, so the tab isn't selected under the sheet. The sidebar's
two panes sit in a `ZStack`, not a `Group`, so its watchers and `onChange`s
survive a switch to or from Reference. Help and Settings › Help open or
select the tab; the Settings entry point
uses the new `openReference` closure on `SettingsScreen`.

Descriptors, save/restore and the lenient per-tab decode cover the new tab,
so a saved set with one restores it and an unknown tab kind is skipped
rather than losing the set. `IPadTabStoreTests` covers open, retarget,
select-only, save/restore and the one-per-scene rule; `NavigatorTabTests`
covers the iPad tab arrays and the reference tab's metadata;
`IOSReferenceTabUITests` covers the index, picking an entry and retargeting.

### The review's fixes

A review of that step asked for six changes; all are in:

- The sidebar's handlers hang on `IPadChrome.list`'s `ZStack`, not on
  `filesList`, so `⌘4` and `⌘⇧F` reach the sidebar while `referencePane`
  stands in for its list, a tab change clears the selection for either
  pane, and a place switch made while Reference shows leaves no stale
  `selection` or `tree` to replay. `IOSReferenceTabUITests` types `⌘4`
  while the index shows and waits for the find field.
- A pick opens content the way a notebook does —
  `workspaceLayout.noteContentOpened()`, and in portrait the sidebar column
  hides. Help and Settings › Help call `noteContentOpened()` too, so a
  terminal panel or inspector already filling the window doesn't hide the
  tab they open.
- `IPadReferenceTabState.place` is a `var`: `handlePlaceRemoved` moves a
  reference tab whose machine went away to `.thisDevice` instead of
  leaving it on a place the scene no longer has.
- `openPlace` selects this device's lone editor tab again: the fallback
  skips reference sessions, which keep a place but belong to none, rather
  than counting them as the local tab.
- The per-tab decode and the selection maths are
  `Tabs/LenientTabRestoration.swift`, shared by the Mac's
  `RestorableTabSet.init?(saved:)` and the iPad's. The comment says what
  the leniency covers — a downgrade to this build — and that earlier
  builds still decode the set strictly.
- `referencePane` wears `filesList`'s chrome: the `sidebarTint` background,
  `.navigationTitle("")`, the inline title display and the hidden toolbar
  background, so Reference matches the other tabs in light and dark.

### Tests

- `xcodebuild build` for macOS: pass.
- `xcodebuild build` for Ganymede-iOS on the iPad Pro 11-inch (M5)
  simulator: pass.
- iPad simulator, `GanymedeTests-iOS`: `IPadTabStoreTests` (34),
  `NavigatorTabTests` (20) and `ReferenceIndexTests` (11) — 65 tests, 0
  failures. The new cases are
  `testAReferenceTabOpenedOnAMachineRehomesWhenTheMachineIsRemoved`,
  `testSwitchingToThisDeviceSelectsItsLoneLocalEditorTab` and
  `testAnUnknownSelectedTabKeepsTheSelectionOnAKeptTab` (the unknown tab
  selected in the middle and last).
- macOS, `GanymedeTests`: `TabParityTests` (15) and
  `WorkspaceTabStoreTests` (30) — 45 tests, 0 failures; they exercise the
  shared restore helper the Mac now decodes through.
- `IOSReferenceTabUITests` on the iPad simulator, with the new `⌘4`
  step: passed in the UI Tests workflow on this branch (run 47293517821, at
  484288b). A local attempt on the mini couldn't prepare the simulator
  (permission denied in its data folder), so no test ran there. The run's
  four other failures also fail in main's nightly (#1190).

### By-hand checks

Screenshots are in the run's `shots/` folder (run `api-ref-1160c3`), taken
on the iPad Pro 11-inch (M5) simulator; light and dark came from the app's
`--uitest-appearance` launch argument, never system settings.

- The sidebar's Reference tab with filter "table" lists only
  `jupyter.table(value, options?)` under the `jupyter` page, on the same
  tint as the Files tab: pass (`01-sidebar-reference-filter-table-light.png`).
- The same in dark: pass (`02-sidebar-reference-filter-table-dark.png`).
- Picking `jupyter.display` opens the reference in a main-view tab beside
  the `Guide` notebook tab, scrolled to the entry, the index still in the
  sidebar: pass (`03-reference-tab-beside-notebook-light.png`).
- In portrait, a pick hides the sidebar and shows the reference tab at
  `jupyter.display`: pass (`04-portrait-pick-hides-sidebar-light.png`).
- Settings › Help › API Reference (opened from the iPad toolbar's More
  menu) closes Settings and selects the scene's reference tab at the
  reference's first page: pass
  (`05-settings-help-selects-reference-tab-light.png`).
- `IPadChrome.referencePane` shows only the index — `ReferenceNavigator`'s
  filter and page/entry list under the sidebar's header — and nothing of
  the reference's content, which is the main view tab's.
- Help › API Reference from the iPad menu bar: not exercised. The menu bar
  needs a pointer at the top edge or ⌘ held, which the headless UI tests
  can't do. It calls the same `openReference(nil, nil)` path as
  Settings › Help (shot 05), and it is a by-hand line in #273.

### What's left of #1160

The iPhone's reference: it still uses the Settings › Help sheet and the
menu bar's sheet; step 3b moves it to the iPhone's own presentation. Copy
and Insert into notebook for the reference's examples, with tests for
insert, follow as the last step. The browser web app's panel and tab are
#1178.
