## 2026-12-03, API Reference tab on Mac (#1160)

Step 2 of #1160: the reference read in a tab of the notebook window, with the
sidebar showing only its index. Help › API Reference and Settings › Help › API
Reference select that same tab, or open it at the reference's first page when
the window has none; neither retargets a tab that already shows a page. The
dedicated reference window stays only as Help's fallback when no notebook
window is open at all. With Settings in front of a notebook window, both help
entries route to that window's tab.

### Sidebar and tab

`NavigatorTab.reference` is the Mac sidebar's sixth and last tab (`⌥⌘7`, title
"Reference", symbol `books.vertical`); `NavigatorTab.tabs(for:on:)` leaves it
out of both iPad lists, which stay the exhaustive five and four. The tab's
panel is `ReferenceNavigator`: the bundled `reference-index.json` (`ReferenceIndex`,
step 1) as page rows with their entries under them, and a filter field at the
top. Page rows are keyed on `page.id`. Within each page the entries are keyed
on `entry.id`, and each entry row gets the explicit identity
`"\(page.id)#\(entry.anchor)"`, never an anchor alone, because anchors are
unique only within a page. Clicking a page or an
entry calls `WorkspaceTabController.openReference(page:anchor:)`, which appends
a `WorkspaceTabKind.reference` tab and selects it, or retargets the window's
existing reference tab instead of opening a second. The reference tab is opened
at the window's folder, like New Tab, so the tab set restores it.

Moving a reference tab into a window that already has one (dragging it
across, or Merge All Windows) retargets the receiving window's tab and drops
the incoming one; a tab Help opened, with no page or anchor, leaves the
receiving tab's page alone.

Every pick also bumps the tab's `requestToken` (a counter on
`ReferenceTabState`), and `APIReferenceView` reloads when either the URL or the
token changes. The page navigates itself (`pushState`, scrolling) and the
tab's `page`/`anchor` do not follow that, so with URL-only identity picking the
entry the tab already showed was a no-op. `openReference(nil, nil)` — plain
Help — does not retarget, so it keeps whatever page the tab shows.

The tab itself (`api-reference-view`) hosts the same offline `reference.html`
the window showed, scrolled to the requested anchor, so the page's own outline
and filter still work; the appearance follows the app's theme as before.

Restoring reference tabs derives their place from the saved sidebar key, the
way the editor and terminal restore arms do: `FolderEntry.location(storageKey:)`,
a machine location through `placeResolver(WindowTarget.machine(id, path: "/",
isFolder: true))`, and so the tab keeps a machine or background-server root
instead of snapping to this device. `RestorableTabSet` decodes saved tabs one
by one and skips one that no longer decodes (a tab kind this build doesn't
know), then clamps or moves the selection to a survivor. That protects a
downgrade to a future build that has this decoder; going back to v0.19.0 or
earlier with a reference tab open still loses that window's tab set, since
those builds decode the whole set at once.

`ReferenceNavigator`'s filter is `@SceneStorage("navigator.referenceQuery")`,
like Find's, so it survives switching sidebar tabs.

### Help and Settings Help

Help › API Reference resolves `@FocusedValue(\.openReferenceTab)` and asks the
notebook window in front for its reference tab: it selects the tab, or opens it
at the reference's first page when the window has none; it never retargets a tab
that already shows a page. `APIReferenceOpener` runs whenever that focused value is nil (Settings in
front of a notebook window, or no notebook window focused): it sends the request
to the front notebook window first (`WorkspaceTabs.frontController()`) and opens
the dedicated window only when none is open. Settings ›
Help › API Reference goes through the new Help section in Settings
(`SettingsWindow.swift`), which Mac Settings did not have before.

### Tests

- `WorkspaceTabStoreTests`: the case table for `openReference` — appended and
  selected with the page (or page#anchor) when there is no reference tab; page
  or anchor set and the tab selected when it is open but not selected; page or
  anchor set without changing selection when it is selected; Help
  (`openReference(nil, nil)`) appends at the window's folder when there is none,
  selects and keeps the page when it exists, and does nothing when it is
  already selected; closing it removes it with no prompt and selects the
  neighbour; saving and restoring keeps page/anchor and the selection.
- `testPickingTheEntryTheTabAlreadyShowsBumpsItsRequestToken`: two
  `openReference` calls with the same page and anchor bump the token twice.
- `testReferenceTabSurvivesASaveAndRestoreThroughAController`: open, encode
  `restorableTabSet`, decode `init?(saved:)`, restore into a new controller;
  page, anchor and selection match.
- `testRestoringAReferenceTabKeepsAMachineRootAndItsPlace`: a reference tab
  saved on a machine root restores to that machine, and New Tab opens at its
  root; the reference row is also in
  `testActivePlaceResolvesPageEditorTerminalAndBackgroundServerSidebar`.
- `NavigatorTabTests`: the Mac tab arrays (device and machine), `.reference`
  absent from both iPad arrays, present and last on the Mac, and its title,
  symbol, shortcut ("7") and help text.
- `TabParityTests`: `testTransferringAReferenceTabIntoAWindowThatHasOneRetargetsIt`
  and `testMergingRetargetsTheDestinationsReferenceTabInsteadOfAddingOne` (one
  reference tab survives, retargeted to the incoming page/anchor);
  `testAnUnknownTabKindIsSkippedAndTheOtherTabsRestore` (one `"futureTab"` in the
  encoded set; the other tabs restore and the selection stays on a survivor);
  `testAnUnknownTabKindKeepsTheSelectionOnTheSameKeptTab` (the unknown tab
  first, in the middle, last, selected or not);
  `testTransferringAHelpOpenedReferenceTabKeepsThePageAndClosesTheEmptiedWindow`.
- `APIReferenceTests.testCoordinatorReloadsTheSameURLOnlyForANewToken`: the
  same URL loads again only when the token changes.

### Checks

Mac app built from this worktree and launched by full path, with `-UITesting`,
a private state folder under `/private/tmp` and `moons.ipynb` open; light and
dark came from `--uitest-appearance`, never a system change. The screenshots
are linked from the pull request. By hand:

- ⌥⌘7 shows the Reference sidebar tab with filter "table": pass.
- The filter survives switching to Files and back: pass.
- Picking `jupyter.table` opened the tab and scrolled to it: pass.
- Picking `jupyter.sql` afterwards retargeted the same tab (still one): pass.
- Scrolling away to `jupyter.sql`, then picking `jupyter.table` again, brought
  the page back to `jupyter.table` — finding 1: pass.
- Help › API Reference with `moons` selected selected the reference tab at its
  page: pass.
- Settings › Help › API Reference with the notebook window behind selected the
  tab in that window: reported as passing, but its screenshot was identical to
  an earlier one, so it is listed for a by-hand check in #399.
- With all notebook windows closed (0 windows), Help › API Reference opened the
  dedicated reference window: pass.
- ⌘W on the reference tab closed it with no prompt and left the notebook
  alone: reported as passing; its screenshot was also a duplicate, so it is in
  #399 too.
- Quit with the reference tab open and relaunch restored the tab at its page:
  not observable under `-UITesting`, which sets `NSQuitAlwaysKeepsWindows` to
  `false` and does not persist it (`UITestHarness.swift`), so every launch is a
  fresh scene. The save/restore path is covered by the controller round-trip
  test above.

### What's left of #1160

Step 3 brings the Reference sidebar tab and the reference tab to iPad and
iPhone, with Help and Settings on iOS and iPad screenshots. Copy and Insert
into notebook on examples, with tests for insert, follow as the last step of
#1160. The browser web app's panel and tab are #1178.
