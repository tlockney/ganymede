## 2026-12-05, Variables inspector keeps a page step during a refresh (#1233)

A page step (or page-size change) in the Variables inspector was lost when a
refresh landed while the page loaded. `loadNodePage` drops its result once a
refresh commits, and the refresh re-fetched each expanded node at the start in
`pagesRef`, which held only the last committed page. So the refresh redrew the
old page and the click did nothing. `loadNodePage` now records the requested
page in `pagesRef` when the request starts, `load()` no longer overwrites an
entry that changed during its fetch, and after `load()` commits, any node whose
committed page differs from the requested one is requested again (once per
refresh, so a start the server clamps cannot loop). `load()` doesn't re-fetch the
eval result tree, but its commit still drops a pending eval page load, so the
same re-request walks the eval result and the pinned trees too. Unit tests in
`useVariables.test.ts` cover a refresh that starts during a page load, a page
step that commits before the refresh's fetch of the old page, a page reply that
arrives after the refresh committed, and a refresh with no page request in
flight (no extra fetch). Further tests cover the eval tree, a pinned tree, a page-size
change and a paged child under an expanded parent. The e2e `step()` and `pageSize()` helpers now act once
instead of retrying.
