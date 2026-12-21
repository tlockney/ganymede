## 2026-12-01, Lockfile refresh for cross-spawn, serialize-javascript and ws (#1099)

The Dependabot sweep refreshed three transitive packages in `package-lock.json`, both within their existing ranges:

- cross-spawn 7.0.6 -> 7.1.2 (dev only, via eslint and foreground-child) for GHSA-ghv9-86vm-4v8m, a Windows-only command injection when spawning batch files. Not reachable in CI (Linux and macOS), but the fix needed no range change.
- serialize-javascript 7.1.2 -> 7.1.4 (dev only, via @rollup/plugin-terser `^7.0.3`) for GHSA-m5mm-p8h7-m29v (affected below 7.1.3), found by the pre-push review.
- ws 8.22.0 -> 8.23.1 (production, via @jupyterlab/services, @google/genai and pyodide) for the DoS fix in 8.23.0, which has no advisory yet.

`npm update --package-lock-only` also rewrote the lockfile's copy of `packages/agent`'s `@earendil-works/pi-schema` range from `^1.6.1` to `1.6.1`, matching that package's `package.json`; nothing installed changes.

Dependabot alerts are off in this repo, so `npm audit` and the sweep's watch list are the source for these. Transitive fixes like these come in by lockfile refresh, not a new dependency or override.
