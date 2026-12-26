## 2026-12-26, iPad sidebar rows under the header (#1300)

- Cause: the sidebar header was a `safeAreaInset` over the list, and its
  `sidebarTint` background is translucent in every theme, so rows scrolled
  under it showed through.
- Fix: on the iPad the header is stacked above the list shared by Files, Find,
  Running, Journals and Recents. Reference keeps its inset: its list sits
  below the filter field. The iPhone's list is unchanged.
- Not an opaque header colour: the tint sits on a system background whose
  colour isn't ours to match.
- The test compares the header's pixels before and after scrolling Files and
  Reference, in light and dark, and checks that each tab's list starts below
  the tabs.
- `app.screenshot()` on a landscape iPad simulator is cropped, so tests that
  read pixels use the whole screen redrawn upright.
