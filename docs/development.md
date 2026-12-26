# Development

Ganymede is a Cargo workspace, and `docs/` is this site. The [Python
client](python-client.md) is in `clients/python` ([its
README](../clients/python/README.md) has its test commands). The apps are in
`apps/`: the web app and its TypeScript packages in
[`apps/web`](../apps/web/CONTRIBUTING.md), and the Mac, iPad and iPhone apps
in [`apps/apple`](../apps/apple/README.md).

## Build and test

```sh
cargo build --workspace
cargo test --workspace                 # uses an in-process fake kernel
cargo test -p ganymede-contents        # again without the sqlite feature
cargo fmt --all --check
cargo clippy --workspace --all-targets -- -D warnings
```

CI also type-checks the kernel host's Windows code from Linux. To run the
same check, add the target once:

```sh
rustup target add x86_64-pc-windows-gnu
cargo clippy -p ganymede-kernel-host --all-targets --target x86_64-pc-windows-gnu -- -D warnings
```

The end-to-end tests in `crates/ganymede-cli/tests/` also use whatever real
kernels and Jupyter are installed, and skip what is missing (variables
[below](#end-to-end-tests)).
CI runs them on Linux and macOS with cdp-kernel and ipykernel, with
`jupyter execute` and `jupyter server` as the reference. Python there is a
test oracle and a kernel, never a dependency of the product. Nothing may
skip in that job; the `rust` job, which has no real kernels, lists what it
skipped in its run summary.

### End-to-end tests

These variables make the end-to-end tests strict or add to them:

| Variable | Effect |
|---|---|
| `GANYMEDE_E2E_KERNELS=cdp-node,python3` | These kernels must exist; their tests fail instead of skipping. |
| `GANYMEDE_E2E_JUPYTER=/path/to/jupyter` | The reference `jupyter` (needs `nbclient` and `jupyter_server`). Defaults to `PATH`. |
| `GANYMEDE_E2E_REQUIRE_JUPYTER=1` | Fail instead of skipping when it is missing. |
| `E2E_DUMP=1` | Print both server transcripts. |
| `GANYMEDE_E2E_PYTHON=/path/to/python` | The Python for `collab.rs` (needs `jupyter_ydoc`, `pycrdt`, `websockets` 15 or later). When set, it must have them or the test fails. Defaults to `python3`, then `python`, skipping when neither has them. |
| `GANYMEDE_E2E_LAB=1` | Run `lab.rs`, which downloads JupyterLab and the widget extensions from PyPI (about 18 MB). |

- `kernels.rs`: the same scenarios on every kernel, through the engine and
  the CLI: kernel_info passthrough, results, streams, errors, stdin,
  interrupt, restart, comms, completion, inspection, standalone kernels.
- `parity.rs`: each notebook in [`e2e/notebooks/`](../e2e/notebooks/) is
  executed by `jupyter execute` and by `ganymede execute`, and the files
  are compared after normalizing timestamps and ids. Mismatches are kept
  under `$TMPDIR/ganymede-parity-*`. Also checks that `ganymede trust` and
  `jupyter trust` share one signature store.
- `conformance.rs`: what a kernel must do for Ganymede (the checks follow the spec in
  `docs/kernel-protocols.md`, #1136, and no more), driven over the Jupyter protocol: the
  run contract through `ganymede execute` and `POST /api/notebooks/run`
  (parameters in, a named `application/vnd.ganymede.result+json` out), a
  table output as `application/vnd.dataresource+json` and paging it over
  comm `ganymede.table.v1` (a page, and an error for a bad request), and
  the `ganymede.host.v1` hello and a call refused without a grant. The
  kernel is a parameter: add an entry to `KERNELS` with its kernelspec and
  the cell source per scenario (cdp-kernel, and `python3` with the
  [Python client](python-client.md), which has no host API). The Python
  one needs `pip install ./clients/python` in the kernel's Python. It
  runs with the rest of `cargo test --workspace` in the e2e job.
- `server.rs`: one REST and websocket scenario against `jupyter server`
  and `ganymede serve`, compared as transcripts, including which cells come
  back `trusted` after each kind of save and after `POST .../trust`.
- `collab.rs`: a `jupyter-collaboration` client
  ([`e2e/collab/ydoc_client.py`](../e2e/collab/ydoc_client.py), on
  `jupyter_ydoc` and `pycrdt`) syncs with a document room, edits the
  notebook while another program changes it on disk, and both sides and
  the saved file must converge.
- `lab.rs`: `ganymede lab install` from PyPI, then `ganymede serve`
  answering `/lab` and `/lab/api/settings` from the installed bundle and
  the default widget extensions.
- `lab_start.rs`: `ganymede lab --no-browser` on a stand-in bundle,
  offline: the port fallback, and the printed URL logging in at `/lab`.
- [`e2e/wasm-smoke/`](../e2e/wasm-smoke/): the engine built for
  `wasm32-wasip1`, running a notebook on the fake kernel under Node's WASI.
  It is its own workspace with its own `Cargo.lock`, which CI builds
  `--locked`. When a change to the engine's dependencies makes that
  lockfile stale, refresh it:
  `cargo update --manifest-path e2e/wasm-smoke/Cargo.toml --workspace`.

CI runs the e2e job on Linux and macOS with Node 24, cdp-kernel 0.20.1,
and ipykernel, plus a portability job for iOS, Android, and wasm, where
a compiler warning fails the build. Its
`workstation` job follows [Install](install.md) on Linux and macOS
with Python hidden from `PATH`
([`scripts/test-workstation.sh`](../scripts/test-workstation.sh)): the PR's
binary through `install.sh`, cdp-kernel from npm, `ganymede lab install`,
`ganymede lab` driven by Playwright (login, trust, widgets, and
`validation/jupyterlab.mjs` running and saving a cell), `ganymede
execute`, nb-cli's remote and gateway modes (`validation/nb-cli.sh`),
`ganymede serve` with the VS Code extension's requests, and the
uninstall, failing if any Python ran. Its `image` job builds `container/Dockerfile` from the
checkout and runs `container/smoke-test.sh` on it. Its `lsp` job
drives JupyterLab with `jupyterlab-lsp` against `ganymede serve` and
against `jupyter lab` with jupyter-lsp, and checks both show the same
diagnostics from typescript-language-server and pyright
([`scripts/test-lsp.sh`](../scripts/test-lsp.sh)). Its `coverage` job
runs the whole suite on Linux under `cargo llvm-cov`, kernels included
but not the `lab install`/`ui install` download tests (the e2e job runs
those), and puts line coverage in the job summary, with a row for each `.rs`
file the pull request changes. It is informational and never fails on a
number. Locally: `cargo llvm-cov --workspace --open`.

### Evals

Evals run a real agent (`claude -p` with the ganymede-journal plugin) and
score the notebook it leaves, by hand and never in CI; CI runs only the
scorers' unit tests. [`evals/journal`](../evals/journal/README.md) measures
how good a journal is; [`evals/agent-native`](../evals/agent-native/README.md)
has an agent and a simulated person edit one live notebook, and says when
to run it (on changes to the MCP tools, rooms or the plugin, and weekly).
[`evals/review`](../evals/review/README.md) replays the pre-push review
prompt on known diffs and scores what it catches (on each change to
`review-prompt.md`, and monthly).

## CI

- **Pins.** The cdp-kernel, ipykernel, nbclient, and `jupyter_server`
  versions the end-to-end jobs install are in one place, the `env:` block
  at the top of `.github/workflows/ci.yml`. Bump them together in one
  pull request, with the `CDP_KERNEL_VERSION` default in
  `container/Dockerfile` and the
  [tested versions](architecture.md#tested-versions) table; for
  cdp-kernel, `scripts/release.sh` does this in the release commit
  ([Releasing](releasing.md)). A weekly
  scheduled run installs the latest releases instead, so drift shows up
  there first. `NB_CLI_VERSION` (nb-cli, for the workstation job) is
  pinned there too and also goes to the latest release on the scheduled
  run.
- **Base images.** `container/Dockerfile` pins each base image by tag and
  multi-arch digest, and Dependabot's weekly `docker` group updates
  them. Keep the `rust` tag the same as the `linux-release` job's
  container in `ci.yml`.
- **Rust versions.** CI builds with the latest stable. `rust-version` in
  the workspace `Cargo.toml` is the oldest supported Rust, and the `msrv`
  job builds with exactly that; raise it on purpose.
- **Dependencies.** The `audit` job runs `cargo deny` (`deny.toml`):
  RustSec advisories fail it, on indirect dependencies and in
  `e2e/wasm-smoke`'s lockfile too; duplicate versions show as warnings.
  A pull request checks advisories only when it changes `Cargo.lock`
  (either one), a `Cargo.toml` or `deny.toml` (the `changes` job's
  `deps` output), so a new advisory doesn't fail unrelated pull
  requests; pushes to `main`, the weekly run and manual runs check them
  every time. Licenses are checked by `cargo about` against `about.toml`.
  Dependabot (`.github/dependabot.yml`) opens weekly grouped bumps for
  Cargo, npm, and the actions; its pull requests are exempt from the
  linked-issue check.
- **Docs dependency override.** `docs/package.json` overrides
  VitePress's `vite` to `^6.4.6`. VitePress 1.6.4 asks for `^5.4.14`,
  and no vite 5 release fixes GHSA-p4f5-76q4-ffq7 or the other dev
  server advisories (#1284). Drop the override when moving to VitePress 2,
  which needs a newer vite. After a change there, run `npm audit` in
  `docs/` and build the site ([This site](#this-site)).
- **Docs-only changes.** A pull request, or a push to `main`, that
  changes only `docs/`, `site/` (other than `site/install.sh`), or
  Markdown builds nothing: the `changes` job (`scripts/ci-changes.sh`)
  says so, and every job reports success without running. The `Pages`
  workflow still builds the site. Anything else, the weekly schedule and
  manual runs run the whole CI. A failed weekly run opens a "Weekly CI run
  failed" issue, or comments on the open one. Add a path to the script's list only if
  no job can be affected by it.
- **The Python client.** The `python-client` job builds the wheel of
  `clients/python` and runs its tests on Python 3.10 and 3.13, some of
  them in a real ipykernel. Its version is the workspace's, which `cargo
  release` moves. The e2e and coverage jobs install it into the
  `python3` kernel's Python, where `conformance.rs` runs it. A change
  under `clients/` builds no ganymede-ffi and no app.
- **The apps.** `apps/` (the web app in `apps/web/`, the Apple apps in
  `apps/apple/`) builds and tests in its own workflow, `apps.yml`, not
  in `ci.yml`: `scripts/ci-changes.sh` counts `apps/` as not Rust, and
  `scripts/apps-ci-changes.sh` picks the `apps.yml` jobs (`web-*`,
  `apple-*`, named by platform folder). The apps link the XCFramework and
  bundle and test against the `ganymede` CLI built from this tree, never a
  release, so a change to the crates ganymede-ffi builds, `Cargo.lock` or
  the journal skill runs the Apple and e2e jobs too, and a change to
  `ganymede-cli` or `ganymede-engine` runs e2e and `apple-macos` (which
  bundles and tests that CLI) but not `apple-ios`. The XCFramework and
  CLI are cached by a hash of those inputs. Both scripts' outputs are
  checked by `scripts/test-ci-changes.sh`; a new platform folder adds its
  jobs and filter cases beside these.
- **Scheduled and main-build workflows for the apps (#1191).** Not PR
  checks, and named by platform like the `apps.yml` jobs, so another
  platform adds its own beside them: `apple-main-build.yml` builds the
  signed Mac app on a push to `main` that changes what it bundles
  (`macos` or `macos_cli` from `scripts/apps-ci-changes.sh`) and puts it
  on the `main-build` prerelease ([Mac main builds](releasing.md#mac-main-builds));
  `apple-ui-tests.yml` runs the XCUITests nightly and by hand;
  `apple-testflight.yml` uploads the iPad and iPhone app to TestFlight by
  hand, without a release
  ([TestFlight builds](releasing.md#testflight-builds-without-a-release));
  `web-e2e-webkit.yml` runs the WebKit e2e projects nightly on macOS;
  `web-e2e-repeat.yml` repeats one Chromium spec by hand (a flake fix's
  proof); `web-e2e-cdp-kernel-main.yml` runs the e2e suite weekly against
  cdp-kernel's `main`; `web-examples.yml` runs the example notebooks on
  every kernel (also on a push or pull request that changes them);
  `web-windows-keyboard-layouts.yml` is the weekly Windows keyboard
  check. The Apple workflows build the XCFramework and the CLI from this
  tree; the web e2e workflows and the examples' kernel job build the CLI
  from it and read the cdp-kernel version from `apps.yml`'s `web-e2e` job,
  where `scripts/release-pins.sh` moves it (the Windows workflow and the
  examples' browser job need neither). `scripts/ci-changes.sh` counts
  their files as not Rust.
- **The XCFramework.** `ffi (macos-latest)` builds it only when the change
  can affect ganymede-ffi (the script's `ffi` output: anything but
  `ganymede-cli`, `ganymede-engine`, the test and tooling directories,
  and other scripts and workflows), and both `ffi` cells build without
  LTO except on the weekly schedule. The release profile build is also
  `release.yml`'s, on every push to `main` and every tag.
- **The macOS e2e and workstation cells.** `e2e (macos-latest)` and
  `workstation (macos-latest)` don't run on pull requests, which waited
  15 to 40 minutes for a macOS runner (#1117): the `changes` job's
  `macos` output is false for every pull request, so both report success
  from an ubuntu run with every step skipped, under the same required
  check names. A push to `main` that changes code, the weekly schedule
  and manual runs test them on macOS. To test a branch on macOS before
  it merges, run the CI workflow on it by hand (Actions, CI, Run
  workflow). `ffi (macos-latest)` is unaffected.
  `scripts/test-ci-changes.sh` (the `install-script` job) checks the
  script's outputs; add a case when you add a path.
- **Workflow files (#1199).** The `actionlint` job lints every workflow
  with actionlint (a pinned release, checked against its sha256) and
  shellcheck on their `run:` scripts. actionlint doesn't read a
  composite action's own steps, so `scripts/lint-composite-actions.sh`
  rewrites each action in `.github/actions/` as a workflow and lints
  that (#1203); a finding names the rewritten file and prints the line.
  A pull request runs the job when it changes `.github/workflows/`,
  `.github/actions/`, or that script or its test (the `changes` job's
  `workflows` output); the schedule and manual runs lint everything. The
  scheduled and manual workflows never run on a pull request, so this is
  where a typo in one shows up before the merge. To run it locally, run
  `actionlint` from the repository root with shellcheck installed
  (without it actionlint skips the shell checks), then
  `scripts/lint-composite-actions.sh`, which also needs Mike Farah's yq.
  A finding is fixed, or silenced with a `# shellcheck disable=SCxxxx`
  line and the reason.
- **Actions** are pinned by full commit SHA, with the version in a
  comment. Let Dependabot move them; don't hand-edit a tag back in.
- **Permissions.** Every workflow starts from `contents: read` (or
  nothing), and a job that needs more asks for it itself.

## Rules

- The host knows no language. No code depends on a kernel's language or
  branches on it, and Python kernels arrive only as installed
  kernelspecs. Outside tests, `python` appears in the host crates only
  where a file format is defined by Python's output (nbformat's float
  layout, the trust signature's scalar format), in PyPI's names
  (`ganymede lab install` fetches JupyterLab's wheels from there), and
  in comments that say what Python does.
- The REST and websocket API is a compatibility target, not a design
  space: match `jupyter_server`.
- Each change is a pull request that references a GitHub issue, with CI
  green, and adds what it learned to the
  [development log](notes.md) as its own file,
  `docs/notes/YYYY-MM-DD-<topic>.md`. Don't append to `docs/notes.md`:
  one shared file makes every pair of open PRs conflict.
- Status lives in two pages: [Known gaps](known-gaps.md) (what doesn't
  work) and the [Roadmap](roadmap.md) (what is done and planned). Other
  pages and crate READMEs describe what is there and link to those two
  instead of saying "not yet"; status repeated elsewhere went stale in
  each docs review.

## Releases

`scripts/release.sh <level>` bumps the workspace version and the web
app's (the apps release with Ganymede, under one version), writes
`CHANGELOG.md` and the apps' `apps/web/CHANGELOG.md`, commits on
`release/vX.Y.Z`, and opens an issue and a PR for it. Squash-merging the
PR publishes `vX.Y.Z` from the release commit's push to `main` and tags
it: the CLI, the web app, the Mac app and the TestFlight build. It is a dry run without
`--execute`. [Releasing](releasing.md) has the whole path, and what to
do when a release fails partway.

## This site

The landing page is plain HTML and CSS in `site/`. The book
(`site/book/`, [The book](book.md)) is one generated HTML page, with its
fonts in `site/book/fonts/`. It is generated outside this repository from
the code architecture primer, which the maintainer keeps and rebuilds
by hand. A small fix, such as a broken link, can go straight into
`index.html`; tell the maintainer so the primer gets it too. These docs are
Markdown in `docs/`, built by VitePress:

```sh
cd docs && npm install
npm run fetch-ui # the apps' docs, from apps/web/docs/
npm run fetch-cell-api # the cell API reference, from cdp-kernel and apps/web/packages/device
npm run fetch-examples # the example notebooks and agent journals
npm run dev      # live preview
npm run build    # into docs/.vitepress/dist
```

The pages under `/docs/ganymede-ui/` are the apps' docs,
`apps/web/docs/*.md` (all but the dev log), copied into `docs/ganymede-ui/`
(not committed) by `npm run fetch-ui`. Edit them in `apps/web/docs/`. The
path is the one they had while the apps lived in ganymede-ui, so published
links keep working. The example notebooks under `/docs/examples/` are
rendered from `apps/web/examples/` and `examples/journals/` by
`npm run fetch-examples`.

The pages under `/docs/cell-api/` are the reference pages that
[cdp-kernel](https://github.com/tlockney/cdp-kernel)
(`docs/jupyter-reference.md`, `docs/widgets-reference.md`) and
the device package
([`apps/web/packages/device/docs/reference.md`](../apps/web/packages/device/docs/reference.md))
generate from the doc comments on their types,
copied into `docs/cell-api/` (not committed) by `npm run fetch-cell-api`;
set `CDP_KERNEL_DIR` to copy cdp-kernel's from a local checkout. Edit the
doc comments at their source. The chart gallery
(`docs/charts.md`, `/docs/cell-api/charts`) is cdp-kernel's guide, written
by hand, copied the same way. The script points links to
cdp-kernel's guides at cdp-kernel.org, and other links that leave the
pages at GitHub. A cdp-kernel page that names a notebook gets, after
each ```` ```ts cell ```` block, the outputs that cell saved in it, as on
cdp-kernel.org: widgets saved with their state run on the page
(`docs/.vitepress/theme/widgets.ts`, a copy of cdp-kernel's), and Plotly
figures are drawn from their saved JSON, with plotly.js from its CDN
(`theme/plotly.ts`, also a copy; the text summary shows if it can't
load), here and on the examples pages. The site
picks up changes to them on its next build.

The `Pages` workflow builds both on every pull request that touches them,
so a broken page or dead link fails the PR. It deploys them to GitHub
Pages from `main` on every merge that touches them, and again after each
release. `install.sh` installs the latest release, so docs for a feature
that isn't released yet carry this note, one per section the feature
adds, next to it in the docs page, README, or landing page:

```md
> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.
```

Keep the words `**Unreleased.**` as they are: the release looks for them
and removes the notes ([Releasing](releasing.md)). Don't say it any other
way, such as a word in parentheses after the feature: the release
wouldn't find it. `npm run check-unreleased` in `docs/`, which the `Pages`
workflow runs, fails on one. A change to a feature that is already
released needs no note.
`site/install.sh` goes live on merge too, and must work with the latest
release. Diagrams are SVG files in `docs/images/`, with their dark colours in a
`@media (prefers-color-scheme: dark)` block, so they follow the OS on
GitHub. The docs build writes a light and a dark copy of each into
`docs/images/themed/` (not committed), and the site shows the one that
matches its theme toggle ([`themed.ts`](.vitepress/themed.ts)); a new
diagram needs nothing more than that block. Give each a legend for any
colour or line style that carries meaning.
The design is cdp-kernel.org's; keep
`site/style.css` and `docs/.vitepress/theme/custom.css` in step with each
other.

### App screenshots

The landing page's Apps section, `README.md`, and [Ganymede's app](app.md)
show the Mac, iPad and iPhone apps from `docs/images/apps/`:
`{mac,ipad,iphone}-{light,dark}.png`, captured from the apps' Fremont
Bridge fixture (`2026-11-09-fremont-bridge.ipynb`) via their
`ScreenshotUITests` and `ScreenshotUITests-iOS` XCUITest plans. Re-shoot
them on a Mac when the apps' look changes, and after a release, with
[`docs/scripts/app-screenshots.sh`](scripts/app-screenshots.sh):

```sh
docs/scripts/app-screenshots.sh docs/images/apps
```

The wrapper bootstraps `apps/apple` (building `GanymedeFFI.xcframework` and
the bundled CLI from this tree unless a
[`bootstrap.sh`](../apps/apple/scripts/bootstrap.sh) variable says
otherwise), then delegates to `apps/apple/scripts/capture-screenshots.sh`.
Once `apps/apple` is bootstrapped, pass `--skip-bootstrap` or invoke
`apps/apple/scripts/capture-screenshots.sh docs/images/apps` directly. The
wrapper's `--only mac|ipad|iphone|ios` captures a subset.

It needs macOS with Xcode, the iOS Simulator runtime, Node, XcodeGen, and
Rust (rustup) for what is built from this tree.
`capture-screenshots.sh` boots the largest 13-inch iPad Pro (landscape)
and newest iPhone Pro (portrait) simulators with the status bar at 9:41,
runs `ScreenshotUITests` and `ScreenshotUITests-iOS` in both light and
dark appearances (`-UITesting --uitest-appearance light|dark`), and
exports the named PNGs directly from the `.xcresult` attachments — no
manual clicks, simulator rotation, Screen Recording permission, or system
dark-mode switch are required. On a headless Mac, enable Automation Mode
without per-run authentication prompts first (`sudo DevToolsSecurity -enable`
and `sudo automationmodetool enable-automationmode-without-authentication`).
The `Apple UI tests` workflow (`apple-ui-tests.yml`) runs the same script
when dispatched with `capture_screenshots` (the nightly run skips it) and
uploads the PNGs as one `app-screenshots-<platform>` artifact per platform
job (`macos`, `ipad`, `iphone`).

`docs/scripts/app-screenshots.sh` keeps its scratch `DerivedData` in
`docs/scripts/work/` (git-ignored).
Set `GANYMEDE_REF`, `GANYMEDE_DIR`, `GANYMEDE_XCFRAMEWORK`, `GANYMEDE_CLI`,
`DERIVED_DATA`, `IPAD_UDID`, or `IPHONE_UDID` to override defaults, and
inspect every picture before committing it.
