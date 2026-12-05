## 2026-12-05, Variables inspector e2e checks (#1202)

`e2e/variables-inspector.spec.ts` automates the Variables inspector lines in
#1202 (moved from #399) on cdp-kernel's Node kernel. Its notebook,
`e2e/data/Inspector.ipynb` (a function, two arrays, a 5,000-entry Map, a
number, and an empty cell that tests type into), is copied in by the spec and
removed after each test with its kernel, so it isn't in the other specs'
folder or the README screenshots.

These tests drive the web Variables panel and the page model behind it
(server-side filter and sort, paging, Focus, eval, pins), which the Mac app's
native inspector (`apple/Sources/Ganymede/Inspector.swift`) also uses. The
native SwiftUI controls themselves (ƒ button fill and tooltip, filter field
caret, sort menu, page-size picker, breadcrumbs, the row context menu) are not
reached here; they are a new XCUITest line on #1202.

| #1202 line                              | Test                                                                     | Not covered here                                                                             |
| --------------------------------------- | ------------------------------------------------------------------------ | -------------------------------------------------------------------------------------------- |
| Top filter, sort & sticky `ƒ` (95)      | `hides top-level functions…`, `filters and sorts the variables`          | persistence across an app relaunch (a second tab is tested); native controls                 |
| `ƒ` off by default, tooltip (98)        | `hides top-level functions…` (`aria-pressed`, `is-active`, title)        | web colours: `src/styles/contrast.test.ts`; native button                                    |
| Click `ƒ` shows (99), again hides (100) | same                                                                     | native button; VoiceOver (by hand: #1205)                                                    |
| Inline paging (92)                      | `pages a large Map…`, `clamps the pager…`                                |                                                                                              |
| Focus drill-in & footer pager (93)      | `pages a large Map…` (sizes, page size above total), `clamps the pager…` | right-click › Focus (native context menu)                                                    |
| Focused collection filter & sort (96)   | `pages a large Map…` (Key and Value both ways, filtered paging, Globals) | ipykernel banner: unit test in `src/components/VariablesPanel.test.tsx`                      |
| Read-only expression bar & Pinned (97)  | `evaluates read-only expressions and pins one`                           |                                                                                              |
| Context menu actions (94)               | none                                                                     | the whole line: it is the native Mac context menu (`Inspector.swift`), for the XCUITest line |

Map keys render quoted in the tree (`"f0050"`), so the tests match them that way.

Found while writing it: a page step or page-size change can be lost when a
variables refresh lands while the page loads (#1233). `load()` re-fetches at
the old start from `pagesRef`, and its commit makes the pending page load
stale. The spec's `step()` and `pageSize()` try again until the pager shows
the new page, and record an extra try as a `lost-page-step` annotation on the
test. One of three full runs had one (`25 per page took 2 tries`).

What was verified, in the cloud with Chromium (`npx playwright test
e2e/variables-inspector.spec.ts`): 5 passed in each of 3 runs after the last
change. Breaking the app showed the tests fail: Next going to page 0 failed
the paging test at `2/100`; reversing the Size sort failed the sort test; a
changed `.sort()` hint failed the expression test. WebKit can't launch in
this container, so the WebKit e2e workflow was dispatched on the branch; its
run is linked in the PR.
