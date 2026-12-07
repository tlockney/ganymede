## 2026-12-07, automate touch cell checks and fix Show last lines (#1268)

`e2e/compact-cells.spec.ts` gains checks for #1202's "Playwright (WebKit):
iPad and iPhone" lines, at its 390px touch viewport unless noted:

- `the cell menu collapses and expands code by touch`, at 390px and, in an
  `at iPad width` block, at 820×1180 touch: the cell's … menu has Collapse
  Code, which leaves the first line in a placeholder, then Expand Code.
- `running a cell from its menu leaves it the active cell`: with a cell
  below, Run from the first cell's … menu runs it; the first cell stays
  active, in the same place, with no cell added. The test also checks the
  meta line shows on the active cell only, and that Move Down moves the
  cell under the other one.
- `a long log shows its tail, and View full log opens it` now taps Show
  last lines too and checks the log is back at its end.

That last step found a bug (#1268): Show last lines showed the log's first
lines. `output-labels.ts` scrolls the tail to its end only when the text's
length changed, and the full view reset the scroll position. The full view
now forgets the tail's length, so going back scrolls to the end again.

Mutations checked: a menu Run that moves to the next cell fails the second
test; without the fix, the Show last lines step fails.
