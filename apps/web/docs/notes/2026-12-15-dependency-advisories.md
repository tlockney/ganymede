## 2026-12-15, Dependency advisories: mermaid 12 and glob override (#1245)

Fixed all five advisories on #1245 instead of waiting for upstream.

- `overrides.mermaid` = 12.4.1 (exact). mermaid is only a transitive
  dependency, via `@jupyterlab/mermaid` and `@mermaid-js/layout-elk`; the
  app has no mermaid code of its own. 12.4.1 resolves katex 0.18.10, which
  has the GHSA-238p-pmpm-9mq7 fix. `@jupyterlab/mermaid` only calls
  `initialize`, `render`, `parse` and `registerLayoutLoaders`, all still in
  12; a jsdom `parse` of a flowchart and a sequence diagram works.
- `overrides.workbox-build.glob` = 15.0.5, which brings minimatch 11.0.13.
  `workbox-build` 7.4.1 calls `globSync(pattern, { cwd, follow, ignore })`
  only; glob 15 keeps that signature (Node 20 or 22+).
- Checked: `npm run build` lists the same 192 precache entries before and
  after (diff of the `url:` values in `dist/sw.js` is empty).
  `npm audit` went from 11 vulnerabilities to 0. `packages/agent` and
  `packages/device` are workspaces with no lockfile of their own, so the
  root lockfile covers them.
- The overrides are documented in CONTRIBUTING.md, "Dependency overrides".
