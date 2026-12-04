## 2026-12-04, Nightly UI tests: close iPad editors through their tab (#1190)

Three iPad UI tests have failed every night since 2026-11-30 because they tap
`editor-close-button`, which no longer exists on iPad:

- `IOSWorkspaceUITests.testIPadFileStackSurvivesNotebookReturnAndPanelKeyboardDismisses`
- `IOSWorkspaceUITests.testLineNumberGutterAndDuckDBConsoleChurn`
- `IOSConnectedMachineUITests.testConnectedMachineFilesTerminalsLinksAndDevicePrompts`

Cause: since the iPad tab strip (#1072), a text editor opens as a tab
(`IPadTabHost` mounts `EditorWindow(document:embeddedInTab: true)`), and
`IOSEditorChrome`, which holds the toolbar Close button, is off for an
embedded editor. The tab is closed with the selected tab's `×`
(`ipad-tab-close`). The tests were stale; the app is right.

Fix, in the tests only:

- `UITestCase.closeEditor()` taps `ipad-tab-close` on iPad and
  `editor-close-button` on iPhone. All four call sites use it.
- The iPad-only file-stack test taps Save (`editor-save-button`) before
  going back to the notebook and waits for the edit to reach the file on
  disk. A first version waited for Save to turn disabled, which timed out on
  the CI simulator (UI Tests run 47380069859). The editor tab
  stays open with its edits, and closing it dirty asks Save / Don't Save, so
  the test saves explicitly.

What was verified: on m4mini (2026-12-04), `apple/scripts/run-uitests.sh all`
with this change passed the iPad and iPhone legs. That run also carried
temporary debug logging in app files, not part of this change. The macOS leg
didn't start there (the XCUITest runner timed out enabling automation mode),
so it says nothing about the Mac test.

`MacRemoteAndIntegrationUITests.testConnectedMachineNotebookAccessLinksAndDevicePrompts`,
listed in #1190, passed in the 2026-12-04 nightly (run 47299710653), so this
change leaves it alone.

`IOSNavigationUITests.testIPadMultiTabSwitchingPreservesStateAndClosesTab`
timed out at line 106 waiting for `ALPHA_LIVE_42`. A debug run on m4mini
showed the Run tap reach the page, the active cell move from 0 to 1, and no
kernel request reach the app. The fixture's first cell was the `# Alpha
Notebook` heading, and Run runs the active cell: the page's `ensureKernel()`
starts a kernel only when a selected or active cell is code, so Run rendered
the heading, moved on, and the code cell never ran. The test was wrong, not
the app. The code cell now comes first. It passed once on the mini without
this change; that run's starting active cell isn't known.

Still failing, tracked in #1190:

- the Mac kernel popover test;
- `IOSConnectedMachineUITests.testConnectedMachineFilesTerminalsLinksAndDevicePrompts`
  on iPad now gets past the editor and fails later, at line 118: the
  `ios-links` notebook's text `jupyter.display` never shows (run
  47380069859). That part of the test hasn't run on iPad since the tab strip
  landed, so it is a separate failure the editor one hid.
