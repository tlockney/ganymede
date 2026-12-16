## 2026-12-16, repeat chosen UI tests on CI (#1382)

Why: #1396 added `only_testing` to the UI Tests dispatch, but a flake check
still needed a temporary commit adding `-test-iterations` to the script.

- `ui-tests.yml` takes an `iterations` input (default 1) and passes it to
  `run-uitests.sh` as `UITEST_ITERATIONS` through the step's env.
- The script accepts 1-99 only and adds `-test-iterations N` to the macOS
  and simulator runs; a run fails if any iteration fails.
- Used on 2026-12-15 for the iPad key and menu fixes (#1217, #1219), each
  test run 5 times.
