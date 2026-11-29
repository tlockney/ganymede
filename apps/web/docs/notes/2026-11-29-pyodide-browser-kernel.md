## 2026-11-29, Pyodide Python kernel in the browser build (#291)

Implemented [#291](https://github.com/tlockney/ganymede-ui/issues/291) (part of
[#258](https://github.com/tlockney/ganymede-ui/issues/258)): registered
JupyterLite's `PyodideKernel` in the in-browser backend with Pyodide and a
curated scientific stack served from this app's own build rather than jsDelivr
or PyPI.

### Packages and asset bundling

- Added `@jupyterlite/pyodide-kernel` `0.8.7` (BSD-3-Clause, matching
  `@jupyterlite/services` `0.8.7`) as a runtime dependency and `pyodide`
  `314.0.6` (MPL-2.0, matching pyodide-kernel's `devDependencies.pyodide`,
  Python 3.14.2 / Emscripten 5.0.3) as a build-time `devDependency`.
- Pyodide 314 is ESM-only (`loader.js` uses dynamic `import()`), so
  `pyodideUrl` points to `pyodide.mjs` alongside `pyodide.asm.mjs`,
  `pyodide.asm.wasm`, and `python_stdlib.zip` (13.4 MB core).
- [`scripts/pyodide-assets.ts`](../../scripts/pyodide-assets.ts) resolves
  `micropip`, `jedi`, `ipython`, `numpy`, `pandas`, and `matplotlib` plus all
  transitive dependencies from `node_modules/pyodide/pyodide-lock.json`
  (27 wheels, 19.9 MB), normalizing PEP 503 package names (`ipython` depends on
  `prompt_toolkit`, whose lockfile key is `prompt-toolkit`).
- Three pure-Python wheels absent from Pyodide 314.0.6's lockfile are pinned
  with SHA-256 digests and merged into the trimmed lockfile so startup and
  `import ipywidgets` make zero requests to PyPI:
  - `comm` `0.2.3` (BSD-3-Clause, 7.3 KB) — required at kernel startup by
    `@jupyterlite/pyodide-kernel`'s `initKernel`.
  - `ipywidgets` `8.1.9` (BSD-3-Clause, 140 KB) and `jupyterlab-widgets`
    `3.0.17` (BSD-3-Clause, 217 KB) — match `@jupyter-widgets/base` `6.0.12`
    (protocol `2.1.0`, base `2.0.0`) and `@jupyter-widgets/controls` `5.0.13`
    (`2.0.0`), pairing with pyodide-kernel's bundled `widgetsnbextension`
    `4.0.999` stub.
- Every downloaded wheel is verified against its expected SHA-256 digest
  (failing hard on mismatch) and cached atomically under
  `node_modules/.cache/ganymede-pyodide/<version>/` (or `PYODIDE_CACHE_DIR`).
  Total `dist/pyodide/` output is 34 MB (35,540,624 bytes).
- The plugin also intercepts `@jupyterlite/pyodide-kernel/lib/_pypi` (which
  imports `.whl` and `all.json` webpack-style as asset URLs) so Vite and Vitest
  resolve them to runtime URLs under `pyodide/pypi-<version>/`. `generateBundle`
  emits nothing unless a target imports Pyodide assets, keeping
  `dist-quicklook/` at 5.0 MB with zero `pyodide/` files.

### Kernel wiring and Workbox caching

- [`src/lib/pyodide-kernel.ts`](../../src/lib/pyodide-kernel.ts) defines
  `PYODIDE_KERNEL_SPEC` (`python`, `"Python (Pyodide)"`) and
  `GanymedePyodideKernel`, importing `PyodideKernel` directly from
  `@jupyterlite/pyodide-kernel/lib/kernel` (rather than the package barrel
  `lib/index.js`, which re-exports `comlink.worker.js` and
  `coincident.worker.js` and would attach a wildcard-origin Comlink RPC
  listener to `window` in dev/test builds). It deduplicates `pipliteUrls` and
  attaches a rejection handler to `this.ready` (upstream
  `PyodideKernel.dispose()` rejects `_ready` if disposed before Pyodide
  finishes loading).
- [`src/lib/lite.ts`](../../src/lib/lite.ts) registers `python` alongside
  `cdp-browser` (still the default) and `javascript`. Before constructing the
  Pyodide Worker when not `crossOriginIsolated`, it waits briefly (up to 5 s)
  for `ServiceWorkerBridge.ready` so the Worker inherits the service worker on
  a cold visit and synchronous DriveFS (`open()`) and stdin (`input()`) XHRs
  are intercepted. An `AbortController` tied to `LiteParts.dispose()` cancels
  the wait immediately and aborts kernel creation so disposing a backend
  mid-start never leaks a timer or spawns an orphaned Pyodide Worker.
- [`vite.config.ts`](../../vite.config.ts) excludes `pyodide/**` from Workbox's
  precache (keeping precache at ~9.5 MB), adds a `CacheFirst` runtime caching
  rule for `/pyodide/` (directories versioned by package version, lockfile and
  wheel index URLs cache-busted via `?v=<hash>`), and excludes
  `@jupyterlite/pyodide-kernel` from `optimizeDeps` so `new URL('./comlink.worker.js', import.meta.url)` resolves in `npm run dev`.

### Verification

- Unit tests: [`scripts/pyodide-assets.test.mjs`](../../scripts/pyodide-assets.test.mjs)
  (lockfile trimming, PEP 503 normalization, SHA-256 verification, cache hit /
  corruption repair / tampered-download preservation / retry, real package
  plan, unused quicklook guard, and `configureServer` allowlist / MIME /
  traversal / malformed-encoding middleware),
  [`src/lib/pyodide-kernel.test.ts`](../../src/lib/pyodide-kernel.test.ts)
  (including regression checks that importing `pyodide-kernel.ts` attaches no
  `window` `message` listeners and disposing `LiteParts` mid-start aborts
  immediately without constructing a `Worker`), and
  [`src/lib/backends.test.ts`](../../src/lib/backends.test.ts).
- Playwright E2E ([`e2e/pyodide-kernel.spec.ts`](../../e2e/pyodide-kernel.spec.ts))
  ran against `vite preview` in Chromium with external Pyodide/PyPI hosts
  blocked: verified Workbox precache exclusion, execution and variable
  persistence, `input()` through `ServiceWorkerBridge`, `numpy` + `pandas` +
  `matplotlib` `image/png` plot output, `ipywidgets.IntSlider` render +
  keyboard interaction + two-way comm update, reading the UI-saved
  `Untitled.ipynb` via DriveFS `open()`, kernel restart clearing globals,
  `CacheFirst` population in Cache Storage, and zero requests to
  `cdn.jsdelivr.net`, `pypi.org`, or `files.pythonhosted.org`.
- Verified `npm run dev` serves `/pyodide/...` core, lockfile, wheels, and
  `all.json` with expected MIME types and transforms `src/lib/pyodide-kernel.ts`
  directly against `lib/kernel.js` (not `lib/index.js`), and
  `npm run build:quicklook` emits no `pyodide/` files.
