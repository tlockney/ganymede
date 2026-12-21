## 2026-12-12, iPad Reference tab follow-ups (#1187)

Low and nit findings from the pre-push review of the iPad Reference tab
(#1160, step 3a). The tab is in v0.20.0, but this behaviour is not: the
place menu on the Reference pane, This iPad never landing on the reference
tab, the reference tab's toolbar without notebook controls, and no New menu
or pull to refresh on the Reference pane are only on `main`. The existing
Unreleased note on the Reference bullet in `docs/apps-ipad-iphone.md` names
them (CLAUDE.md, "Documenting unreleased features").

- **Place menu on the Reference pane** (`IPadChrome.swift`). The pane
  replaced the sidebar's `List`, and its `placesSection` with it. The pane's
  top inset is now a `VStack` of `sidebarHeader` and the same `PlaceMenu`,
  calling `onPlace` as the list's does. `showsPlaceMenu` (tabbed, `onPlace`,
  and a machine or a machine scene) is the one condition both use.
- **Toolbar on the reference tab** (`IPadToolbar.swift`,
  `IPadTabStore.showsNotebookControls(selected:)`). Hidden while the
  selected session has a `referenceTab`: Trust and Notebook Access buttons,
  journal picker, Run pill, Share, the inspector toggle, and the More
  menu's notebook items (edit items, Shut Down Other Kernels, the file
  items Save, Rename, Share, Trust and Notebook Access, and Keyboard
  Shortcuts). Kept: the title, and the More menu's Close Tab (only when
  `canCloseActiveTab`), Terminals, Show or Hide Terminal Panel, Fill the
  Screen or Restore, Add Folder… (this device only) and Settings. The
  kernel chip was already off for it.
- **Refresh and New menu**. `.refreshable` moved onto `filesList`, so only
  the file lists pull to refresh. The New menu's `ToolbarItem` is added only
  when `!showsReferencePane` (`tabbed && shownTab == .reference`).
- **`NavigatorTab.tabs(for:)`** lost its unused `platform` parameter; the Mac
  sidebar, the iPad and the tests call it without. `NavigatorTab.platform`
  stays: `help` and the shortcut modifiers use it. Tests merged: one Mac/iPad
  loop each became a single assertion.
- **`openPlace(.thisDevice)`** skips a selected reference tab in its first
  branch, so it lands on this device's most recent page tab, or a new blank
  one.
- **Place menu helper** (`IPadChrome.swift`). `placeMenu(_ onPlace:)` builds
  the `PlaceMenu` for both `placesSection` and the Reference pane.
- **Reference view location** (`APIReference.swift`, `IPadTabHost.swift`,
  `IPadReferenceTabState.locationDescription`). `api-reference-view` now
  carries the tab's `page#anchor` as its accessibility value, which follows
  both a retarget and the page's own `onLocationChange`. Only the iPad tab
  sets it. The retarget test needs it: `jupyter.display` and `jupyter.md`
  are on the same `jupyter` page, and the page's "On this page" contents
  also link `jupyter.md`'s heading, so a label match in the web view held
  before the tap.
- **`IOSReferenceTabUITests`**. The first test now takes the notebook tab's
  chrome as the baseline (`run-button`, `share-menu`, `inspector-toggle`,
  the sidebar's `sidebar-new-menu` and Rename… in the ⋯ menu, all shown at
  landscape width, where `IPadLayout` puts the Run pill and Share on the
  toolbar) and asserts each is gone on the reference tab and the Reference
  pane. It asserts the location value names `jupyter-display` before the
  second pick and `jupyter-md` after (anchors from `reference-index.json`),
  and polls for the tab count to settle. A second test seeds an
  unreachable remote with `launchApp(remoteURL:remoteToken:remoteName:)`
  (`Places.entries` doesn't filter on reachability), opens the reference
  tab, picks This iPad in the Reference pane's place menu, and expects a
  notebook, not the reference.

Tests added in `IPadTabStoreTests`: `openPlace(.thisDevice)` from the
reference tab with a local page tab and with none, `showsNotebookControls`
and `locationDescription`. `NavigatorTabTests` updated.

Not verified: Swift can't build in this container, so none of the Swift
changes or tests were compiled or run; CI on macOS is the check. That
includes whether the accessibility value reaches the `api-reference-view`
element, whether the unreachable remote leaves the place menu usable, and
how the ⋯ menu dismisses (`PopoverDismissRegion`, else a second tap).
