## 2026-12-13, Flaky askThenSwitch App test (#1359)

`askThenSwitch` in `src/App.test.tsx` failed about 1 run in 20 to 40 with
`expected true to be false` on `expect(await ask()).toBe(false)`: the
command did not meet the Unsaved edits dialog.

**Cause.** `openMoons` waited for the pane to show `work/Moons.ipynb` and
then for an `^Edited` button. The pane shows the new path one render
before its controller reaches the app (`onController` runs in an effect).
In between, the app still holds Orbits' controller, which is dirty and
whose path is not the open one. The toolbar shows `Edited` from that
controller, so the wait was already satisfied, while `guardClose` (which
only saves a controller whose path is the open path) saw nothing to
save and let the command through. A test bug, not an app one: a person
cannot ask a command inside that one-effect gap, and the app is
right to ignore a controller for another notebook.

**Fix.** `openMoons` also waits for the toolbar title (`.title`) to read
`Moons` before the `Edited` wait. The title comes from the controller the
app holds; the sidebar row's `Moons` button does not, so waiting on it
(the first try) only narrowed the race. With the mock's `onController`
delayed by 60 ms, the sidebar wait failed all four tests and the title
wait passed them. No retries and no longer timeouts. The app is
unchanged.

**Runs** of `npx vitest run src/App.test.tsx -t "asked on the first server"`
(the four askThenSwitch tests): before, 1 of 40 runs failed (idle) and 1 of
40 under load; after, 0 of 30 runs failed.
