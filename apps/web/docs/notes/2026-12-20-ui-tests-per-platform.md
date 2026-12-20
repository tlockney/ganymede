## 2026-12-20, UI Tests: one job per platform (#1519)

The nightly UI Tests run (platform `all`) ran macOS, iPad and iPhone one
after another in one job and hit the job's 90-minute timeout on 12-18 and
12-19, so it was cancelled with no result. In the last seven runs the Mac
XCUITests took 70 to 77 minutes (the whole macOS job 83 to 86); an
iPad-only run took about 50, and an `ios` run about 40 for iPad plus 22
for iPhone.

- `ui-tests.yml` now runs a matrix over the platforms: `all` (and the
  schedule) gives `macos`, `ipad` and `iphone`; `ios` gives `ipad` and
  `iphone`; a single platform gives one job. `fail-fast: false`, so one
  platform's failure doesn't cancel the others.
- Timeouts per job: 120 minutes for macOS (about 34 minutes over its
  slowest job), 90 for each Simulator (about 40 over).
- Mac-only steps (Automation Mode, the stock `jupyter_server`, the menu bar
  helper bundle-swap check, the bundled CLI's MCP check) run in the `macos`
  job only, keyed on `matrix.platform`.
- Artifacts carry the platform (`ui-test-results-<platform>` on failure,
  `app-screenshots-<platform>` when a dispatch captures screenshots; the
  schedule captures none, as before): parallel jobs can't upload to one
  name. Ganymede's `docs/development.md` names the old `app-screenshots`
  artifact; a ganymede docs PR follows this one.
- The check on a dispatched head is now `ui-tests (<platform>)`.
- `run-uitests.sh` and `capture-screenshots.sh` already took a single
  platform, so they are unchanged.
