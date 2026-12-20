## 2026-12-19, Stop stops the run by its id (#1520)

The WebKit nightly failed `e2e/run-params.spec.ts`'s "Stop during a long
run" test on 2026-12-19 on both tries, after failing its first try on
12-17 and 12-18. Chromium passes it in about 2 seconds. After Stop, the
server log showed nothing shutting the run's kernel down until the test's
page closed: Stop aborted the `POST /api/notebooks/run` request, and the
server stopped a run only when it saw that request's connection close.
Under WebKit the connection stayed open. Whether WebKit or the Vite
proxy holds it wasn't settled; if it is WebKit, the apps' web views
would keep a stopped run going too.

- `runWithParams` names each run (`id`, a UUID, or 32 random hex digits
  where `randomUUID` is missing) and, when its signal aborts mid-run,
  sends `DELETE /api/notebooks/run/{id}` as well as aborting. Once the
  run has answered, an abort sends nothing.
- The route is new in ganymede (tlockney/ganymede#1173). A server without
  it ignores `id` and answers the stop `404`, which is let go; the abort
  works as before.
- The e2e suites run against the ganymede release pinned in `ci.yml`, so
  the WebKit test stays flaky until a release with the route is pinned.
