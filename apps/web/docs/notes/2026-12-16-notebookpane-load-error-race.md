## 2026-12-16, NotebookPane test waits for its load-error report (#213)

Main's CI build failed once on 90ab0f7 (run 49731115064): `NotebookPane > problems > says when the server can’t be reached to open the file, and Retry opens it` saw `onLoadError` last called with `false`, not `true`. The other build of the same commit passed, as did every later one, so the test, not the pane, was at fault.

The pane reports a load error from a `useEffect` on its `error` state. The notice is on the page as soon as React commits, and the effect can run a moment later, so `findByText` could return before the report. The test now waits for `onLoadError`'s last call, after the notice shows and again after Retry. No product code changed.
