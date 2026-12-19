## 2026-12-19, stopping a run by id

ganymede-ui's WebKit nightly failed its "Stop during a long run" test
(`e2e/run-params.spec.ts`), and had failed its first try on 2026-12-17
and 12-18 too. Chromium passes it in about 2 seconds. The server log
showed why: after Stop, nothing shut the run's kernel down until the
test's page closed. Stop aborts the `POST /api/notebooks/run` request,
and the server shut the kernel down only when the handler's future was
dropped, which needs the connection to go. Under WebKit it stayed open.
Whether WebKit itself or the test's Vite proxy holds it wasn't settled.

- `POST /api/notebooks/run` takes `"id"`, the caller's name for the run
  (1 to 64 letters, digits, `-` or `_`; `400` otherwise, `409` while a
  run by that id is going).
- `DELETE /api/notebooks/run/{id}` stops it: the run's future races a
  `Notify` beside its timeout, so a stop ends it the same way a timeout
  does, the kernel is shut down and the request answered
  `"error": "the run was stopped"`. `204`, or `404` for no such run. A
  stop that lands before the run waits still counts (`notify_one` keeps a
  permit).
- The registry is a process-wide map in `run.rs` rather than a field of
  `AppState`, which is built in several places, tests included. Ids are
  the callers' random names, so servers sharing a process don't meet.
- `notebooks_run_stops_by_id` in `tests/http.rs` covers the stop, the
  `409`, the token, the id freed after the run, and bad ids.
- ganymede-ui's Stop sends the `DELETE` beside its abort. Its WebKit
  nightly runs against the pinned release, so the test there stays flaky
  until a release with this route is pinned.
