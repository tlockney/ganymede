## 2026-12-15, palette navigator tabs (#1193)

Part of the command palette plan (#1171), split from #1167.

- The Mac and the tabbed iPad send the palette one `View` row per sidebar
  navigator tab (`NavigatorTabCommands`, from `NavigatorTab.tabs(for:)`, so
  Recents is missing for a machine), `sidebar-tab:<name>`, labelled "Show
  Files in the Sidebar" and so on, with the tab's own key (`⌥⌘1`.. on the
  Mac, `⌘1`.. on the iPad). The page's palette lists any non-`key:` app row,
  so there is no change in the page.
- The rows send no `keystroke` and are not rebindable: the keys are
  `FixedMenuKeys`' `key:sidebar-*` rows already, and a second row would list
  each key twice in Settings.
- Picking one shows the sidebar when it is hidden (the Mac restores a filled
  layout, the iPad's `triggerIPadSidebar`), then the tab. The Mac window
  hands `NavigatorSidebar` a request (`tabRequest`, an `IPadSidebarAction`,
  which the sidebar also takes on mounting), since the selected tab is the
  sidebar's own scene storage. An id for a tab the window doesn't show does
  nothing. No change to how the sidebar looks.
- The iPad lists no tab rows on the iPhone or in a compact window, which
  have no sidebar column to show.
- Tests: `AppCommandsTests` and `IPadMenuCommandsTests` for the rows and the
  id lookup; `MacPaletteNavigatorTabsUITests` drives ⇧⌘P, picks Running and
  then Journals (with the sidebar hidden). It tells the shown tab by its own
  content (`folder-sidebar`, `running-list`, `journals-navigator`), not the
  tab button's selection, and waits for the row whose label is exactly the
  command's title, so the palette's own field can't satisfy it. No iPad UI
  test: no iOS UI test drives the page's palette yet (see `IOSZenUITests`);
  the by-hand check is on the iPad checklist in #1200.
- `sidebarTabRequest` sits with the Mac's properties, and the Mac sends the
  rows without a `sidebarAvailable` check: the Mac always has a sidebar.
- Not run here: Swift builds only on the Mac (CI).
