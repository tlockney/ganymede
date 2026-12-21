## 2026-12-19, WebKit e2e run time measured (#1440)

The comment above the WebKit e2e suite's `--global-timeout` gave the
34-44 min projection from #1437. It now gives measured times of the suite
step instead: 47.4 min for the first whole run (dispatched run
49717858401, 2026-12-16; 252 passed, 3 flaky, 3 skipped), and 36-40 min
for the nightlies of 2026-12-16 to 12-18 and dispatched run 50202757444.
The slowest leaves ~13 min of the 60 min budget. The comment also says
what to do past ~50 min: split the Pyodide specs into their own job
instead of raising the budget again. No test or limit changed.
