## 2026-12-24, iPhone reference reopen test made deterministic (#1274)

`testPhoneNotebookStaysVisibleAfterAReferenceAndAQuickReopen` could only
fail without `cover.rehost()` when `dismantleUIView`'s second park, 0.6 s
after the pop, landed after the notebook had reopened. `--uitest-late-park
<seconds>` (DEBUG `-UITesting` launches only) delays that park; the test
passes 20. The park then writes `late-park.txt` in the test's root, saying
whether the page is still on screen. The test checks that the file isn't
there when the notebook reopens, waits for it, expects `shown`, and waits
for a tick later than the ones on screen then. Its cell ticks for four
minutes, so the run outlasts a slow runner.

RESULT_PLACEHOLDER
