## 2026-12-20, iPad UI tests: key delivery between tabs, key logs for Zen and the overlay (#1521)

An iPad-only UI Tests run on `main` (run 50522991981) failed five tests, and
the first per-platform run (run 50565820597, on #1519's branch) failed two. Only one failed in
both.

`IOSKeyDeliveryUITests.testIPadKeysGoWithTheSelectedTab` failed every time
with "0 is not equal to 2". It counted the notebook's editors with
`app.webViews.textViews` while another tab was selected. Since #1227 a
hidden tab's web view has no children in the accessibility tree, so the
count was 0, not a sign that B reached the notebook: the key log shows both
B presses went to the new tab's page (`active=BODY mode=none`). The test now
counts once the notebook's tab is back and its editors have settled, before
and after typing B there: B presses that had reached the hidden notebook
would show as two more cells.

The Zen and Keyboard Shortcuts overlay failures were each the press that
toggles back (⌃⌘Z, ⌥⌘Y, ⌥⌘/), typed once after a press that worked, in a
different test each run. Retrying those presses would hide a real lost
key, so the tests stay as they were. They now launch with `--uitest-key-log`,
and the base test case prints the app's key log for any failed test that
wrote one (moved from `IOSKeyDeliveryUITests`). The next failure shows
whether the press reached the app.

Left on #1521: the Zen and overlay presses once a key log shows where
they went, and two failures that didn't repeat in run 50565820597:
`IOSReferenceTabUITests.testIPadWokenNotebookReconnectsAndTakesEdits` and
`IOSWorkspaceUITests.testKernelBusyInterruptAndSettingsRemotesCRUD` (timed
out waiting for the busy cell's output, the area of #1230).
