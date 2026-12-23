# Contributing

Work is tracked in [GitHub issues](https://github.com/tlockney/ganymede-ui/issues).
Each change is a pull request that links the issue it resolves
(`Closes #N`), passes CI, and adds a short dev-log entry under
`docs/notes/`, as [docs/notes.md](docs/notes.md) describes.

You need Node.js 22.12 or later (`engines` in `package.json`); CI uses
Node 24, and the Apple app's build needs 24.

```sh
npm install
npm run dev     # the app, proxying /api to GANYMEDE_URL (README.md, Run)
npm run check   # type-check, check the dev log, lint, check formatting
npm run format  # format with Prettier
npm test        # unit tests
npm run build   # production build
```

`npm run check` type-checks the app, its tests and the end-to-end tests,
checks the dev log, checks that docs say a feature is unreleased only
with the standard note (CLAUDE.md, `scripts/check-unreleased.mjs`), and
runs ESLint and Prettier's check
(`npm run lint`, `npm run format:check`; `npm run format` rewrites).
`npm test` runs the unit tests (Vitest, jsdom, next to the code as
`*.test.ts(x)`); `npm run test:coverage` prints a coverage summary. One of them checks that
[docs/shortcuts.md](docs/shortcuts.md) matches `src/lib/shortcuts.ts`;
`UPDATE_DOCS=1 npx vitest run shortcuts-doc` rewrites its tables.

`npm run build:e2e && npm run e2e` runs the Playwright suite in `e2e/`
against a real `ganymede serve` it starts on a copy of
`e2e/fixtures/Galilean moons.ipynb`. It needs `ganymede` on `PATH` (or
`GANYMEDE_BIN`) and cdp-kernel's `cdp-node` kernelspec, and no Python.
`build:e2e` is the production build plus test hooks (`window.__ganymedeE2E`,
`src/lib/e2e-hooks.ts`, #1174) that some specs call; production builds have
none, and CI's build job checks that (`scripts/check-no-e2e-hooks.mjs`). Those
specs fail, not skip, on a plain `npm run build`.
It also writes light and dark screenshots to `test-results/screenshots/`,
the source of the images in `screenshots/`. `npm run e2e:webkit` runs the
WebKit desktop, iPad and iPhone viewport projects (`.github/workflows/web-e2e-webkit.yml`
runs it nightly on macOS, #918). To prove a flake fix, dispatch `web-e2e-repeat.yml` by
hand on the branch with a spec, a test title for `grep` and a repeat count
(default 20); pass `grep`, as a whole spec times 20 may overrun the global
timeout (30 min). It runs in Chromium and is not part of PR CI (#1431). GitHub
dispatches only a workflow that exists on the default branch, so this works on
branches once it is on `main`. Native XCUITest suites (`GanymedeUITests` and
`GanymedeUITests-iOS`, `apple/scripts/run-uitests.sh`) and automated dark
and light Fremont Bridge screenshot captures
(`apple/scripts/capture-screenshots.sh`) run nightly in
`.github/workflows/apple-ui-tests.yml` (#919). Pull-request CI is
`.github/workflows/apps.yml` at the repository root, with jobs named by
platform: `web-build` (checks, unit tests, build), `web-device`,
`web-e2e` (Chromium), `web-jupyterlab` (builds and tests the JupyterLab
extension in `packages/jupyterlab-device`, #1221; its README has the
commands, a package of its own outside the npm workspaces that nothing
else uses), `apple-device-swift`, `apple-macos` and `apple-ios` (the
XCTest jobs). On a pull request, and on a push to `main`, the root
`scripts/apps-ci-changes.sh` skips the jobs the change can't affect:
docs, Markdown, a release's version bump, or only the other job's files
(`apps/apple/` for e2e, `apps/web/e2e/` for the app). The apps link and
bundle the XCFramework and `ganymede` CLI built from this repository's
`crates/`, so a change there runs them too. A release runs build and e2e
on the tag; its own macos and ios jobs build the app. A push to `main` that
changes the Mac app also builds, signs and publishes it as the `main-build`
Mac download (`.github/workflows/apple-main-build.yml`, #1191).
`.github/workflows/web-windows-keyboard-layouts.yml` (#1390, a spike) checks
Ctrl+Alt+S, Ctrl+Alt+0 and AltGr+0 under Russian, Greek and German keyboard
layouts in real Chrome on `windows-latest`, with real OS key strokes. It runs
weekly and from the Actions tab, never on a pull request. The check is
`e2e/windows-keys.windows.ts` (not a `*.spec.ts`, so `npm run e2e` skips it),
run by `playwright.windows.config.ts`; `scripts/win-input.ps1` switches the
layout and sends the keys (`SendInput` with scan codes). On a Windows desktop
with Chrome, `npm run build && npm run e2e:windows` runs it; it moves the
window's input layout and keyboard, so leave the machine alone meanwhile. The
run uploads screenshots and `key-events.json` (each key's `key`, `code` and
AltGraph state) as the `windows-keyboard-layouts` artifact.
`.github/workflows/web-e2e-cdp-kernel-main.yml` runs the same Linux e2e
suite weekly, and by hand from the Actions tab, against cdp-kernel built
from its `main` in place of the pinned release, so a kernel change that
breaks the app shows up before a release pins it (#840). It doesn't run
on pull requests, and its summary names the cdp-kernel commit it tested.
`node scripts/render-icons.mjs` regenerates the PNG icons from
`public/icons/icon.svg`.
`python3 scripts/fonts.py` rebuilds the bundled code fonts in
`public/fonts/` and their `catalog.json` from the upstream releases
(`pip install fonttools brotli`); each download must match its hash in
`scripts/fonts.sha256.json`, and `--update-hashes` records new ones when
a font is updated on purpose.

Releases are cut with the repository's `scripts/release.sh
<patch|minor|major|X.Y.Z>`, a dry run by default; `--execute` opens the
release pull request. Merging it publishes the whole repository under one
version, including the built app (`ganymede-ui-X.Y.Z.tar.gz` and `.zip`, a
static site), the Mac app and the TestFlight build. See
[docs/releasing.md](../../docs/releasing.md) and [CHANGELOG.md](CHANGELOG.md).

Each pull request also gets an independent review from a Claude session
that didn't write it; [CLAUDE.md](CLAUDE.md#independent-review) has the
rules, including those for `spike` PRs.

[docs/architecture.md](docs/architecture.md) describes how the app is put
together; the Ganymede site renders `docs/*.md` (all but `notes.md`) under
[ganymede-server.com/docs/ganymede-ui](https://ganymede-server.com/docs/ganymede-ui/).

The app is a client of Ganymede's REST and websocket API, which matches
`jupyter_server`. Changes the app needs from the server go to
[tlockney/ganymede](https://github.com/tlockney/ganymede) as issues there.

## Dependency overrides

`package.json` has an `overrides` block. Four entries exist only to
clear advisories that a dependency's own ranges don't allow:

- `@jupyterlab/apputils` gets `sanitize-html` 2.18.2. Its own range is
  `~2.13.1`, which has several sanitize-html advisories (#546).
- `mermaid` is pinned to 12.4.1. `@jupyterlab/mermaid` asks for `^11`,
  whose `katex ^0.16` has GHSA-238p-pmpm-9mq7; 12.4.1 uses katex 0.18.x.
- `linkedom` gets `htmlparser2` 12.0.0. 0.18.15, its latest, asks for
  `^10.1.0`, which brings in `domutils` 3, and no 3.x release fixes its
  advisories, GHSA-42h4-gpjh-8xhf among them (#1240). linkedom only uses
  htmlparser2's `Parser`. The app ships linkedom for `jupyter.chart`.
- `workbox-build` gets `glob` 15.0.5. `workbox-build` 7.4.1 asks for
  `glob ^11`, which carries GHSA-c6wh-w8c3-cv3g and GHSA-3g3m-2fjr-6pw4
  and pulls in a minimatch with GHSA-g3hv-75wg-m249 and
  GHSA-c859-jr93-m5j4. `workbox-build` only calls `globSync` with `cwd`,
  `follow` and `ignore`, which glob 15 still takes.

Drop an entry once the dependency's own range covers the fix. After any
change here, run `npm audit` and check that `npm run build` lists the
same precache entries as before.

`packages/jupyterlab-device` has its own lockfile, so its `package.json`
repeats the `@jupyterlab/apputils` and `mermaid` overrides and gives
`@jupyter/builder` `glob` 15.0.5 (1.4.0, its latest, asks for `glob ^13`).
`@jupyter/builder` only calls `glob.sync` with `cwd` and `absolute`, which
glob 15 still takes. After a change there, run `npm audit` in that folder
and check that `npm run build` writes the same code chunks, `style.js` and
`third-party-licenses.json` in `labextension/static` as before.
`remoteEntry.*.js` can change its hash with the dependency tree alone.

Report security problems privately, as [SECURITY.md](SECURITY.md) says,
not in a public issue.
