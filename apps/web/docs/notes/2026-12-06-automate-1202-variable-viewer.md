## 2026-12-06, Expanded Variables viewer e2e checks (#1202)

`e2e/variable-viewer.spec.ts` automates the expanded Variables viewer lines in
#1202 on cdp-kernel's Node kernel, with its own notebook
`e2e/data/Viewer.ipynb`: 2,000 objects, a 300-entry Map whose values run
opposite to its keys (so a value sort differs from a key sort), a
`jupyter.table`, a `jupyter.html` value with an `onerror` handler, a 1×1 PNG
from `jupyter.image`, and an empty cell the tests type into. The notebook
setup, `openInspector`, `row`, the pager steps and `runInLastCell` moved from
`variables-inspector.spec.ts` into `e2e/inspector-helpers.ts`, which both
specs use.

| #1202 line                                                                                                                 | Test                                                                                               | Not covered here                                                                          |
| -------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------- | ----------------------------------------------------------------------------------------- |
| Hover a row, `⤢` opens the viewer                                                                                          | every test (`openViewer`)                                                                          | right-click › Open in Modal (native Mac menu: XCUITest line)                              |
| Open from Focus breadcrumbs, pinned rows, the expression drawer                                                            | `opens from Focus breadcrumbs, a pinned row and the expression drawer`                             |                                                                                           |
| Table / Tree / Raw, column sorting, 50/100/250, drill-in breadcrumbs, Refresh, Copy, Esc / Close                           | `switches views, sorts and pages…`, `sorts a Map by its columns`, `drills in past the first page…` | the copied text on WebKit (Playwright can't read the clipboard there; Chromium checks it) |
| Page to 1,001–1,100, scroll, drill in, breadcrumb `<name> · 1,001–1,100`, back with the same view, filter, sort and scroll | `drills in past the first page and comes back to it` (from Table and from Tree)                    |                                                                                           |
| DataResource tables in Table; HTML and base64 images in Raw                                                                | `shows cdp-kernel's rich values in Table and Raw`                                                  | untrusted (sanitized) HTML, pandas: #1253                                                 |
| The inspector filling the window restores the split                                                                        | none                                                                                               | native Mac layout: XCUITest line                                                          |

On GitHub's Linux runner, a row's Drill in button is cut off by the Table
view's fixed-width actions column and a click lands on the cell (#1258), so
the drill-in test double-clicks the row instead.

Found while writing it: a `jupyter.table` value opens in Raw, with Table
enabled but not chosen (#1252). The test clicks Table for now.

The dialog is named after the level it shows, so after a drill-in the tests
find it by role alone. The viewer's default page size is 100, not 50.

What was verified, in the cloud with Chromium: the 5 tests pass, alongside
`variables-inspector.spec.ts` and `variable-modal.spec.ts`. Breaking the app
showed the tests fail: a column sort that stays ascending on a second click,
a value sort sent to the kernel as a key sort, the breadcrumb not restoring
the scroll position, and the breadcrumb resetting the view to the default all
failed their tests. WebKit can't launch in this container, so the WebKit e2e
workflow was dispatched on the branch; its run is linked in the PR.
