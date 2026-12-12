## 2026-12-12, sidebar Variables rows clear overlay scrollbars (#1317)

The fix for #1314 kept the Variables dialog's row buttons 16px clear of
its scroller's edge, because macOS and iPadOS overlay scrollbars lie over
a scroller's last ~15px and take clicks there. The sidebar's trees had
the same layout: they scroll in `.inspector-body` (and the expression
drawer), and a row's last button ended 6px from the edge.

Of the two options in the issue (right padding, or buttons shown only on
hover with clearance then), padding is the simpler one and also keeps
touch layouts, where the buttons always show, clear. The sidebar trees
now have 10px right padding, which with the row's 6px makes 16px. It
costs 10px of value text width in a narrow panel.

`roomBeforeScrollbar` moved to `e2e/inspector-helpers.ts` so both specs
share it. The new test checks a long expanded Map in the main tree and a
40-item result in the expression drawer; without the padding it reads
6px.

The expression drawer's head scrolls with the drawer, so its right
padding went from 8px to 18px to keep Dismiss clear as well. The test
expands the drawer result again when the first expand stays empty: a
refresh that lands during a first expand drops its page (#1352).
