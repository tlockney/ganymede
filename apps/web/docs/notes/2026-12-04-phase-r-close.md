## 2026-12-04, Phase R closed (#568)

Checked "Phase R: device over a Jupyter comm" against `main` before closing
it. Built: the announce and calls-comm handshake (`connectDevice`,
`answerDevice`), the app's `deviceRemote` handler limited to the remote
subset, session matching (a second client stays silent), one prompt or
dialog at a time, ping/pong so a suspended frontend reads as
`disconnected`, the browser fallback with click-through prompts and `ui.*`
dialogs, and the per-machine "use this device" setting, off by default
(#877).

Tests: `e2e/device-remote.spec.ts` runs a real cdp-node kernel behind
`ganymede serve` with a stand-in for the app's handler, in Chromium and
WebKit. Its browser-fallback test runs in Chromium only (WebKit skips it
for the clipboard permission), the `ui.*` dialogs have jsdom tests only,
and the second client is a unit test with a fake kernel
(`packages/device/test/frontend.test.ts`). Those gaps are lines on #1201;
the iPad suspend check is a line on #1206.

Not built, and filed instead (Thomas chose this): a JupyterLab
labextension (#1221), a per-host mute for the session (#1222; the
per-machine setting covers only machines' windows, and `answerDevice`'s
`accept()` is unused), and `preload` modules on cdp-kernel's Node and Deno
targets so a server kernel gets a `device` global without importing
`connectDevice` (tlockney/cdp-kernel#569). `packages/device/docs/plan.md`
lists them under "Next".
