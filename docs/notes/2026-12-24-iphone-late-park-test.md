## 2026-12-24, iPhone reference reopen test made deterministic (#1274)

`testPhoneNotebookStaysVisibleAfterAReferenceAndAQuickReopen` could only
fail without `cover.rehost()` when `dismantleUIView`'s second park, 0.6
s after the pop, landed after the notebook had reopened.
`--uitest-late-park <seconds>` (DEBUG `-UITesting` launches only) delays
that park; the test passes 45. The park then writes `late-park.txt` in
the test's root, saying whether the page is still on screen. The test
checks that the file isn't there when the notebook reopens, waits for
it, expects `shown`, and waits for a tick later than the ones on screen
then. Its cell ticks for four minutes, so the run outlasts a slow
runner.

On CI's iPhone simulator it passed [3 of 3 times](https://github.com/tlockney/ganymede/actions/runs/51704934638), and with
`cover.rehost()` deleted it [failed](https://github.com/tlockney/ganymede/actions/runs/51704936660) because the late park
hid the page.

It doesn't cover the other two calls #1274 names. It still passes [without
`cover.park(...)`](https://github.com/tlockney/ganymede/actions/runs/51704939079) in `WebViewStore.park` and [without
`rehostIfUncovered()`](https://github.com/tlockney/ganymede/actions/runs/51704941315) in `updateUIView`, so #1274 stays
open for those.
