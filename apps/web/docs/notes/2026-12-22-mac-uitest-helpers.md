## 2026-12-22, Mac UI tests share their helpers and restore the pasteboard (ganymede-ui#1484) (ganymede-ui#1486)

`MacMachineUITestCase` has `folderOnThisMac`, `putInApp` and `openOnThisMac`
for the classes that run notebooks on This Mac. It also has `savePasteboard`
and `restorePasteboard`, which keep every item and type on the general
pasteboard. A Mac UI test that writes the pasteboard, itself or through the
app, saves it first and restores it in a `defer`.

The save panel's name check in `MacSettingsAndExportUITests` reads only the
text fields of the sheet or window that holds Save.
