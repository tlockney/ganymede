## 2026-12-05, iOS kernel-busy UI test: wait longer for Interrupt (#1190)

`IOSWorkspaceUITests.testKernelBusyInterruptAndSettingsRemotesCRUD` failed on
iPad in UI Tests run 47448980933 ("Element did not become enabled:
interrupt-button") and passed in other runs. The iPad xcresult shows why:
after Run, a single existence check of `interrupt-button` took 12 s and the
next lookup another 7 s, so the 20 s wait ran out after two checks. The app's
own log shows the button enabled and the kernel chip at "Kernel busy" about
11 s after Run. The wait is now 45 s.

The test also never checked that Interrupt worked: it ignored the result of
its wait. It now asserts that the Interrupt button disables (or goes) within
30 s, and no longer counts "not hittable" as stopped. The cell now sleeps
300 s, longer than both waits together, so the button can only disable in
time if Interrupt worked.

The same test failed differently on iPhone in run 47433974588: Interrupt
worked, but after Back the app never went idle and the Settings lookups timed
out. That, and why lookups are so slow while a cell runs (one web process was
reported unresponsive at that moment), is #1230.
