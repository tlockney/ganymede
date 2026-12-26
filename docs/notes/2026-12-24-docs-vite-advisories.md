## 2026-12-24, vite and esbuild advisories in the docs site (#1284)

`docs/package.json` overrides VitePress's vite to `^6.4.6`, which brings esbuild 0.25.12. That clears ten Dependabot alerts, GHSA-p4f5-76q4-ffq7 (critical) among them. They had been deferred until VitePress 2 is stable, because they affect only the dev server, and the critical one only when it runs with `--host`. VitePress 1.6.4 asks for vite 5, but `@vitejs/plugin-vue` 5.2.4 accepts vite 6, and the site builds the same 71 pages with it.

The built stylesheet is 6.9 KB smaller: vite 6 drops the styles of VitePress components the site never uses (the team page and home page sponsors).

An override key for a direct dependency can't carry a version range: npm rejects `vitepress@^1` with `EOVERRIDE` unless it equals the range in `devDependencies`. So the override also applies to VitePress 2 and must be removed with that upgrade.
