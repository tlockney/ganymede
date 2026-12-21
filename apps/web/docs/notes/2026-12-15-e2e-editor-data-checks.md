## 2026-12-15, editor and data view checks as e2e tests (#1202)

Goal: turn the by-hand check lines of #1202 ("Automate checks: editor and
data views") that the audit marked PLAYWRIGHT into Playwright tests that run
on Linux, in Chromium.

Added, by area:

- `e2e/duckdb-console-recents.spec.ts`: a closed console is listed under
  Open Recent Console and opens with its statements "Not run in this
  session", and Run All Again brings the tables back; Clear Recent Consoles
  empties the list and an open console's next statement starts a fresh record;
  a rename of the console's folder in the sidebar shows in the recent list and
  the console reopens there; a console closed unused (its page closed, so
  `pagehide` fires) gives its "Console N" name back to the next page.
- `e2e/read-only-lock.spec.ts`: a second `ganymede serve --own-server` on the
  same folder. The second server's page shows the orange banner, undoes
  typing, disables Run, Run All, the cell Run buttons, Save and Rename,
  ignores Shift+Enter (first shown to run a cell on the owner's page), and
  gets the first server's edits live; the order reversed; and when the
  owning server stops the other page becomes editable and runnable in seconds
  with no reload.
- `e2e/webkit-typescript.spec.ts`: Ctrl/Cmd-click selects the definition in the
  first cell, Cmd-Z after a cross-cell rename undoes one cell only, and F2 on
  `process` shows "Can't rename" and changes nothing, on both kernels.
- `e2e/code-collapse.spec.ts`: Collapse All Code and Expand All Code by
  keys (⌘⌥⇧[ and ⌘⌥⇧]) and from the Command Palette; a collapsed cell is
  saved with `source_hidden` and is still collapsed after a reload; on a
  phone-sized touch screen an inactive cell's chevron is hidden, a tap shows
  it, collapses to the first line, and the chevron or the line expands it.
- `e2e/offline-sql.spec.ts`: a fresh page with jsDelivr and esm.sh blocked
  runs a TypeScript cell and asks for no DuckDB.
- `e2e/publish.spec.ts`: publishing saves unsaved edits first; the saved page,
  opened as a file, shows them and its Download notebook button saves an
  `.ipynb`.
- `e2e/tall-output.spec.ts`: an `aspect-ratio` box and a full-width image
  past the 20,000 px cap scroll to their last line.
- `e2e/duckdb-route.ts`: `serveDuckdb` and `JSDELIVR`, for the DuckDB
  specs that serve DuckDB's wasm from the package.
- `e2e/variables-theme.spec.ts`: compact one-line rows with `[N]`,
  `Map(5,000)` and `{N}` badges and `→` for Map entries; WCAG AA contrast
  (4.5, and 3 for the error stripe) of names, badges, values, the ƒ toggle,
  the Sort menu, Pin, Run and the error text, and of the expanded viewer, on
  Ganymede, Tahoe, Solarized and Nord in Light and Dark. The contrast check
  paints each CSS color to a canvas pixel, so `color-mix` values resolve. These
  tests cover the web Variables panel and the expanded viewer, not the native
  Mac inspector (`Inspector.swift`), which keeps its by-hand check. The error
  stripe is held to 3, not 4.5, as a graphical element.
- `e2e/variables-iphone.spec.ts`: the inspector at 390 px wide by touch: no
  horizontal overflow, compact rows, Copy Expression, Copy Value, Focus, the
  25/50/100 footer pager, and Pin, expand and unpin. It also runs on webkit-desktop; the clipboard readback runs
  on Chromium only, as WebKit's Playwright can't grant clipboard reads. Not
  covered: inline paging, and the expression bar above the keyboard or its
  unsupported note.

Findings:

- Closing a notebook does not release another server's lock for about 60
  seconds on 0.21.0 (#1419): the room stays open with no clients and closes on its
  own timer. The by-hand line says "within a second or two" (after the
  owner's room goes, the other page unlocks within its 1 s poll). The test
  stops the owning server instead, which releases at once.
- Two taps close together on different row buttons in the inspector make a
  double-tap, which Focuses the row (the row's `onDoubleClick`). The test
  waits 700 ms between Copy Expression and Copy Value.
- Collapse Code, Expand Code and the All pair have palette entries (Cell
  group) and keys (⌘⌥[ / ⌘⌥], and with ⇧ for All), so Playwright covers
  them; the Mac's native Cell menu items stay a by-hand check.
- The read-only page's Shift+Enter is stopped by more than one guard (the
  notebook commands' `canEdit`, `away()`, the locked cells), so removing the
  `away()` guard in `reportRun` alone does not fail the test. With the
  commands' `canEdit`, `away()` and the cell lock all removed, the page
  still starts no kernel for the key; the same steps on the owner's page do
  run the cell, so the assertion can fail.
