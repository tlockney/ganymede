## 2026-12-21, Docs drift: run stop route, device note, book through 2026-12-20 (#1194)

From the weekly docs freshness check (window 2026-12-14 to 2026-12-21):

- `docs/api.md` "Every route" now names `DELETE /api/notebooks/run/{id}`
  (#1173), which the list left out.
- `apps/web/packages/device/README.md` loses its "Unreleased" note on
  "In JupyterLab": `packages/jupyterlab-device` shipped in ganymede-ui
  v0.22.0. The ui release's note check only read `README.md`,
  `apple/README.md` and `docs/*.md`, so it missed this file. Widening
  the check to `apps/` when the apps' release moves here is noted on
  #1191.
- The code primer (`site/book/index.html`, `docs/images/book/cover.png`)
  is rebuilt, checked against the changes merged through 2026-12-20:
  - Chapter 1: the apps' code now lives in `apps/` (#1185), built from
    the same commit in pull-request CI (`apps.yml`, #1189), so an app
    change that needs a server change is one pull request; ganymede-ui
    is frozen and still made the latest app release.
  - Chapter 5: `connections.rs` counts websockets (`remote_connections`)
    and closes them with 1001 `server shutting down` on a clean stop
    (#1144); a run can be stopped by id (#1173).
  - Chapters 7 and 9: expected results (`ganymede-nbformat/expect.rs`)
    on `POST /api/notebooks/run`, the host API's `notebooks.run` and
    `ganymede execute --expect` / `--expect-from` (#1165, #1172).
  - Chapter 8: `notebook_open` links a remote caller to the server it
    reached (`ganymede://open?server=…&notebook=…`; #1143, #1156).
  - Chapter 10: `jupyter.tex`, `jupyter.controls`, Plotly figures in
    `jupyter.chart`, and the deprecated celld target.
  - Chapters 11 to 13: the expanded view opens charts, the room's
    server-stopped banner (`lib/room-stopped.ts`), the apps' paths under
    `apps/` and their pull-request suites in `apps.yml`, and the kernel conformance checks (`tests/conformance.rs`,
    #1146).
