## 2026-12-16, JupyterLab extension lockfile advisories (#1453)

`packages/jupyterlab-device` (#1221) has its own lockfile, which the root
overrides from #1245 don't reach, so Dependabot raised ten alerts on it.
Its `package.json` now has the same overrides plus one for its build tool:

- `@jupyterlab/apputils` gets `sanitize-html` 2.18.2. The extension pins
  apputils 4.7.7 to match JupyterLab 4.6.7, which allows only 2.13.x.
- `mermaid` 12.4.1, which brings katex 0.18.10. mermaid comes in only
  through `@jupyterlab/notebook`'s own dependencies.
- `@jupyter/builder` gets `glob` 15.0.5 (minimatch 11.0.13). 1.4.0, its
  latest, asks for `glob ^13.0.6`; it calls `glob.sync` with `cwd` and
  `absolute` only.

The `@jupyterlab/*` packages are shared with the running JupyterLab, not
bundled, so the extension never shipped these copies; the overrides clear
the alerts and `npm audit`. Checked: `npm audit` in the package went to
0 (9 when the issue was filed, 12 by the time of review). `npm run build`
writes the same code chunk, `style.js` and `third-party-licenses.json`
before and after. `remoteEntry.*.js` matched in one worktree, but the
pre-push review saw its webpack module id (and so its file hash) differ
between two others, so it is not a stable thing to compare. Only the
advisory chains changed in the lockfile.
