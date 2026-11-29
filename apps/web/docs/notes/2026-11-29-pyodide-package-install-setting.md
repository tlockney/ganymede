## 2026-11-29, Pyodide package install setting (#294)

Implemented the web/TypeScript, Pyodide kernel, mocked-network tests, and
App Review 2.5.2 documentation portions of
[#294](https://github.com/tlockney/ganymede-ui/issues/294) (part of
[#258](https://github.com/tlockney/ganymede-ui/issues/258); native Apple
SwiftUI Settings toggles remain for the Apple follow-up).

### Setting store and Web Settings UI

- Added [`src/lib/pyodide-settings.ts`](../../src/lib/pyodide-settings.ts)
  persisting **Install Python packages from the internet**
  (`allowPackageInstalls`, default `true`) in `localStorage` under
  `ganymede-ui:pyodide`, with safe fallback when storage is unavailable or
  throws (e.g., private browsing), `onPyodideSettingsChange` subscriptions, and
  optional `window.ganymedePyodideInstallPackages` app-ownership support
  matching `code-font.ts` and `crash-reports.ts`.
- Added a **Python (Pyodide)** section alongside `OfflineSqlSection` in
  [`src/components/SettingsSheet.tsx`](../../src/components/SettingsSheet.tsx)
  with the checkbox and explanation that `%pip` and `micropip` fetch packages
  from PyPI and the Pyodide package index only when cell code installs them,
  bundled packages (`numpy`, `pandas`, `matplotlib`, `ipywidgets`) always work
  offline, and changes apply on Python kernel start or restart.
- Extended `ToKernel` `start` in
  [`src/lib/kernel-relay.ts`](../../src/lib/kernel-relay.ts) with optional
  `allowPackageInstalls?: boolean` for future Apple app kernel-host wiring.

### Pyodide 314 CDN index and package-install policy

- Extended [`scripts/pyodide-assets.ts`](../../scripts/pyodide-assets.ts) with
  `buildPyodideCdnIndex` to emit a Warehouse-format `cdn/all.json` (~77 KiB /
  78,842 bytes, excluded from Workbox precache) listing all unbundled `.whl`
  packages from `node_modules/pyodide/pyodide-lock.json` pointing at the exact
  matching Pyodide CDN version
  (`https://cdn.jsdelivr.net/pyodide/v314.0.6/full/...`) with pinned SHA-256
  digests. Bundled packages stay out of `cdn/all.json` so they always load from
  the app, and the trimmed `pyodide-lock.json` ensures bare `import` statements
  for unbundled packages never trigger network fetches.
- Wired [`src/lib/lite.ts`](../../src/lib/lite.ts) to read
  `loadPyodideSettings().allowPackageInstalls` on every Python kernel start and
  restart, passing it to `createPyodideKernel` in
  [`src/lib/pyodide-kernel.ts`](../../src/lib/pyodide-kernel.ts):
  - **On (default):** `disablePyPIFallback: false` and
    `pipliteUrls: [pipliteAllJsonUrl, pyodideCdnAllJsonUrl]`. Nothing is fetched
    at kernel start because all startup packages resolve from the local trimmed
    lockfile and `pypi-0.8.7/all.json`.
  - **Off:** `disablePyPIFallback: true` and `pipliteUrls: [pipliteAllJsonUrl]`
    (no CDN index).
- Upstream `piplite` only patches `micropip.package_index.query_package` during
  `piplite.install(...)` (leaving direct `micropip.install(...)` and direct
  remote wheel URLs unguarded), does not normalize PEP 503 package names when
  querying `all.json`, and raises a `ValueError` subclass whose message does
  not name Ganymede's setting (and which `micropip` swallows under
  `keep_going=True` / `%pip install -v`). `GanymedePyodideKernel` runs a
  fail-closed Python policy setup right after `super.ready` (gating `ready` on
  `status === 'ok'` and clearing IPython `execution_count`, `In`, and
  `history_manager` `_i00` / `input_hist_raw` / `db_input_cache`) that hooks
  both `piplite` and `micropip` (`query_package`, `fetch_bytes`,
  `fetch_string_and_headers`):
  when on, both `%pip install` and `micropip.install` resolve PEP 503 names
  against the local index, matching Pyodide 314 CDN index, and PyPI
  (`pyemscripten_2026_0` and pure-Python wheels); when off, all non-local
  installs fail immediately with a `RuntimeError` naming
  `"Install Python packages from the internet"` and zero external requests.

### Docs and verification

- Documented the App Review Guideline 2.5.2 reasoning (user-started installs,
  standard WebKit interpreter, explicit user setting, and Pyodios / Pythonista
  / Juno precedent) in [`apple/README.md`](../../apple/README.md), and updated
  [`README.md`](../../README.md) and
  [`docs/architecture.md`](../../docs/architecture.md).
- Verified with unit tests
  ([`src/lib/pyodide-settings.test.ts`](../../src/lib/pyodide-settings.test.ts),
  [`src/lib/pyodide-kernel.test.ts`](../../src/lib/pyodide-kernel.test.ts),
  [`src/components/SettingsSheet.test.tsx`](../../src/components/SettingsSheet.test.tsx),
  [`scripts/pyodide-assets.test.mjs`](../../scripts/pyodide-assets.test.mjs),
  [`src/lib/backends.test.ts`](../../src/lib/backends.test.ts)), mocked-network
  Playwright E2E
  ([`e2e/pyodide-packages.spec.ts`](../../e2e/pyodide-packages.spec.ts) and
  [`e2e/pyodide-kernel.spec.ts`](../../e2e/pyodide-kernel.spec.ts)),
  `npm run check`, and `npm run build`.
