## 2026-12-11, Variables viewer buttons clear of overlay scrollbars (#1314)

The macOS WebKit e2e run failed the #1258 check that a Table row's Drill in
button is what `elementFromPoint` finds at both of its ends. The failure
screenshot shows both buttons drawn whole, so it wasn't the fonts. The
button's right edge was 12px (the cell's padding) from the scroller's
inner edge, and macOS and iPadOS overlay scrollbars take no layout space:
they lie over the last 15 or so pixels of the table and take the clicks
there. Linux scrollbars take layout space, so the check passed there.

Fix: the actions cell has 20px of right padding (the column grows by 8px)
and the dialog's Tree scroller 14px (plus the row's 6px), so the row
buttons sit at least 16px from the scroller's edge.

The e2e now names what `elementFromPoint` found when the check fails, and
checks the room before the scroller's edge for the Table and Tree buttons,
which fails on Chromium and WebKit on Linux without the CSS change (12px
and 14px).

The Table's actions column width is checked against its parts: in a row
with both buttons, the room left in the cell is 7.5em less the buttons'
text (within 3px for hairline borders), on desktop and by touch. Removing
the 8px from either width fails it.

The sidebar Variables panel has the same layout and is left to #1317,
since the clearance costs the narrow sidebar text width.
