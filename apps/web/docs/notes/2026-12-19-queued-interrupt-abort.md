## 2026-12-19, Interrupt aborts queued cells in the apps (#1398)

cdp-kernel 0.20.0 (cdp-kernel#578, PR 579) answers every `execute_request`
queued on the main shell as `aborted` when an `interrupt_request` arrives
while no cell is running, for example while a comm handler is busy. The app's
Interrupt button enables on any `busy` status, so a tap in that window now
stops the queued cells instead of being dropped (#1360). The app already
pinned `@tlockney/cdp-kernel` 0.20.0 in `package.json` and in the e2e job;
the v0.22.0 release ships it too, so no docs need an "Unreleased" note.

- `ui-tests.yml`: `CDP_KERNEL_VERSION` 0.18.0 to 0.20.0, as the e2e job has it.
  The pin now comes from `ci.yml`'s e2e job (read in the install step, as
  `e2e-repeat.yml` does), so `scripts/release-pins.sh`, which bumps only
  `ci.yml`, keeps it current: one source.
- The iOS and Mac UI tests' comments said the kernel drops such an interrupt;
  they now say what 0.20.0 does and why the tests still wait for the cell's
  own output before tapping (a tap before it starts would abort it, not stop
  it). Comments only; the Swift can't be built here.
- `ci.yml`'s `device` job checks out cdp-kernel v0.9.0, the release the
  `device` package's preload targets, not the kernel the apps run, so it stays.
- New `e2e/interrupt-queued.spec.ts`, against the real server and the Node
  cdp-kernel. "Busy with no cell running": the first cell registers a comm
  target whose handler spins for 25 s. The test opens a comm on it over a
  second WebSocket to the same kernel (`/api/kernels/<id>/channels`, sending
  `comm_open`), so the kernel is busy with no cell running. It then runs the
  second cell from the UI, which queues behind the handler, and clicks the
  toolbar's Interrupt. The cell must leave the running state within 10 s, keep
  "Not run" and no outputs, and its marker must be in no output once the
  kernel is idle.
- What the UI shows for an aborted cell: nothing beyond that. The cell goes
  from "Running" back to its unrun look (count "Not run", no state label, no
  output, no error bar). There is no aborted notice; the app doesn't add one.
- Mutation check: with cdp-kernel 0.19.0 installed the test fails: the comm
  handler counts as running work there, so the interrupt ends the handler and
  the queued cell then runs at once (about 141 ms after the click, shows
  `In [2]`). The "Not run", no-output and marker checks are what fail. 0.20.0
  also answers the queued cell as aborted, and the test passes, 5 of 5
  repeats. Then 0.20.0 was reinstalled.
- `2026-12-15-mac-interrupt-test-and-queued-interrupt.md` now says
  cdp-kernel#578 merged as PR 579 and shipped in 0.20.0.
