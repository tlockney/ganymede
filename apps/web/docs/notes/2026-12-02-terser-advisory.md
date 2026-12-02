## 2026-12-02, terser 5.51.4 for GHSA-6jpm-p5cq-9q44 (#1140)

The Dependabot sweep refreshed `terser` from 5.51.2 to 5.51.4 in `package-lock.json` for GHSA-6jpm-p5cq-9q44: an input source map's `sourcesContent` could leak into terser's output. terser is dev only here (via `@rollup/plugin-terser` and the Vite build) and the fix is within the existing range, so this is a lockfile-only change with no new dependency or override.

Dependabot alerts are off in this repo, so `npm audit` is the source for this.
