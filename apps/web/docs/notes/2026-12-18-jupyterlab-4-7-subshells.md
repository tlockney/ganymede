## 2026-12-18, JupyterLab 4.7 and the device extension (#1500)

Found on the v0.22.0 release PR (#1498): its pins move CI to Ganymede
0.22.0, whose `ganymede lab install` installs JupyterLab 4.7.0, and the
`jupyterlab` job's extension e2e failed every test that makes a call.

- **Comms off subshells.** JupyterLab 4.7 changes the
  `commsOverSubshells` default from `perCommTarget` to `disabled`. The
  calls comm's `subshellStarted` then never resolves, so `answerDevice`
  waited its `SUBSHELL_WAIT_MS` and dropped the link, and the cell got
  `isn't available on none`. Opening on the main shell instead would wait
  behind the cell that announced, so the calls comm now sets its own
  `commsOverSubshells` to `perCommTarget` when the kernel offers
  subshells and the comm has them off. That starts a subshell for this
  comm's target only; the person's setting stays as it is for every other
  comm. The apps bundle JupyterLab 4.6 packages, so they were not
  affected.
- **Hidden tabs.** 4.7's dock panel hides other tabs with
  `content-visibility: hidden` by default, not `lm-mod-hidden`, so the
  e2e `PANEL` selector matched the hidden notebook too in the
  two-notebook tests. It now excludes both.

Bisected locally: Ganymede 0.21.0 and cdp-kernel 0.19.0 failed the same
way with JupyterLab 4.7.0 and passed with 4.6.7; rebuilding the extension
against 4.7.0's packages changed nothing. With the fix, all 12 Chromium
tests pass on Ganymede 0.22.0, JupyterLab 4.7.0 and cdp-kernel 0.20.0.

Side note: `e2e/global-setup.ts` takes the last entry of `ganymede info
--json`'s `lab_versions` as the newest, but Ganymede lists newest first,
so with two JupyterLabs installed the run uses the older one. CI installs
one, so it doesn't bite there.
