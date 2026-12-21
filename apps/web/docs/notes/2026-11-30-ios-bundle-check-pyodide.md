## 2026-11-30, iOS bundle check for Pyodide kernel assets (#1068)

Follow-up from Round 3 review of #1059 (`Refs #292, #1056`):

- Extracted a shared `check_web_bundle` helper in
  [`apple/scripts/check-app-bundle.sh`](../../apple/scripts/check-app-bundle.sh)
  and called it for both the flat iOS app bundle (`web`) and the macOS app
  bundle (`Contents/Resources/web`), so both platforms verify `index.html`,
  `reference.html`, `kernel.html`, and the offline Pyodide runtime files
  (`pyodide.mjs`, `pyodide.asm.wasm`, `pyodide-lock.json`, `pypi-*/all.json`,
  and `pypi-*/piplite-*.whl`) without drifting apart.
- Verified syntax (`bash -n`, `/bin/bash -n`, `shellcheck`), `npm ci && npm run check`,
  real macOS (`Ganymede`) and iOS Simulator (`Ganymede-iOS`) builds, and
  negative mutation checks against a temporary copy of the built iOS `.app`
  (deleting `web/index.html`, `web/reference.html`, `web/kernel.html`,
  `web/pyodide/`, and each individual Pyodide/piplite asset).
