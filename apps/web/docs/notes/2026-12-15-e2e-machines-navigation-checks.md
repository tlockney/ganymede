## 2026-12-15, machine, navigation and device checks as e2e tests (#1199)

Goal: turn by-hand check lines that need no Apple device into Playwright
tests that run on Linux (audit of #1199, #1200, #1201 and the #1205 triage).

Done, in `e2e/`:

- `machines.spec.ts`: while the machine is away, `a`, typing in a cell and the
  toolbar's Insert Code Cell do nothing (as `b` and `dd` already did). New
  test: a machine that answers 404 to the rooms list shows "Journals aren’t
  available on this server." `mount-proxy.ts` gained `roomsStatus` and
  `setRoomsStatus()` for it.
- `run-params.spec.ts`: Stop during a long Run with Parameters closes the
  sheet and the run's kernel leaves `/api/kernels`.
- `journal-phone.spec.ts`: the two phone tests moved out of `journal.spec.ts`;
  only the two iPhone WebKit projects run it (not the desktop one). `anywidget-examples.spec.ts` (06 Widgets after Run All, with
  taps on touch) joins `RESPONSIVE_WEBKIT_SPECS` (iPad, iPhone) and also runs in the desktop
  WebKit project, which is the WKWebView check of the `blob:` module.
- `examples.spec.ts`: 07 UI Frameworks (React table sorts, Preact counts, Lit
  moon moves; the frameworks load from esm.sh, so it runs only with
  `E2E_NETWORK=1`, which the nightly WebKit run sets, not the required e2e job) and 08
  Device Run All with no cell failing.
- `device-remote.spec.ts`: a permission-free browser fallback test (confirm in
  the modal, file pick dismissed), which also runs on WebKit, and a second page
  on the same kernel whose app is never asked.
- `variables-inspector.spec.ts`: Expand all / Collapse all dim when disabled, and
  have their tooltips, in light and dark.
- `agent-settings.spec.ts`: the OpenAI-compatible provider's blank Model and
  Server, the key field, and Test against a stand-in server.
- `served.spec.ts`: kernel.html is sent revalidated and hashed assets are
  cacheable (one server only, so the old-then-new update is not covered).

Not done: Open Recent Console (the sibling branch claude/ui-e2e-pw-a has it in
`duckdb-console-recents.spec.ts`). The `_xsrf`-cookie-gone check (#1295, #1205)
stays open: a test passed by a race, since once the service worker controls
the page the precached `/` gets no fresh `_xsrf` cookie and Open Sample
Notebook fails with "'_xsrf' argument missing from POST", a served-build bug
(#1418); add the test back when that issue is fixed. Also not done: password and JupyterHub sign-in (need a real `jupyter_server` and
`jupyterhub`, which CI doesn't install and which I didn't add), the Firefox
shortcut overlay (needs a macOS runner), and the WebKit runs, which can't
launch here (the new touch routes are unrun).
