# Ganymede for macOS and iPadOS

A SwiftUI app that runs the Ganymede server in its own process and shows
ganymede-ui in a web view. [docs/apps.md](../web/docs/apps.md) starts the
user guide: install, then a page each on the Mac app, the iPad and iPhone
apps, connected machines and more. This page covers how the app works and how to build
it. The iPad and iPhone app is built from the same sources as the Mac's
(see [tlockney/ganymede#59](https://github.com/tlockney/ganymede/issues/59)).

## How it works

- `GanymedeFFI.xcframework` is
  [`crates/ganymede-ffi`](https://github.com/tlockney/ganymede/tree/main/crates/ganymede-ffi)
  built for macOS and iOS: `ganymede_server_start` takes the server
  config as JSON (the keys of `ganymede.toml`) and returns the URL.
- The app starts the server on `127.0.0.1` with a random token and this
  repo's build as the static site. On the Mac it serves the whole disk
  (`/`), and each window opens one notebook or folder by its path; on the
  iPad and iPhone it serves the app's own `Ganymede` folder alongside any
  user-picked folders as named mounts (added and removed live without
  restarting the server). The web view loads the URL; the token becomes a
  login cookie.

- It keeps to one port, so the page keeps its origin and ganymede-ui its
  saved state. When that port is taken as the app starts, it uses another
  until it quits, restarts of the server included, and a later launch goes
  back once it is free.
- Opened from the Finder, the app takes `PATH` from your login shell, so
  kernelspecs that run `node`, `deno` or `python3` start.
- The window's sidebar, toolbar, custom tab strip, status bar, menus,
  terminals, text editor and inspector are SwiftUI and AppKit (UIKit on
  iPadOS); the page shows just the notebook.
  [docs/architecture.md](../web/docs/architecture.md) has the split between the
  shell and the page.
- On the Mac, settings shared with `ganymede serve` (MCP, Tailnet allow
  list, and host read defaults) are stored in `ganymede.toml` through
  ganymede-ffi's C API rather than `UserDefaults`. Settings › General can
  also register a macOS LaunchAgent (`com.ganymede-server.Ganymede.server`)
  that runs the bundled `ganymede` CLI as a persistent background server;
  when enabled and verified, local notebooks route through it while the
  embedded server serves the UI bundle and machine mounts.
- The in-app TypeScript (`cdp-browser`) and Python (`python`, Pyodide)
  kernels run in Web Workers inside a hidden web view (`kernel.html`),
  registered with the app's server as its kernels
  (`AppKernels.swift`, ganymede#266, ganymede-ui#292): the page reaches
  them through the server's API like any other kernel, and they keep
  running across a window's reload — and, on the Mac, in an invisible
  offscreen host window when all notebook windows close. Repeated `lost`
  terminations are capped so a crashing kernel stops cleanly rather than
  looping, and `device` permission prompts route to the window showing the
  calling kernel's notebook. TypeScript cells get the `device` API (see
  [docs/device.md](../web/docs/device.md)); Pyodide gets cross-origin isolation
  (`static_headers` on `/kernel.html` and `/assets/*`) for in-place
  `SharedArrayBuffer` interrupts and direct `ContentsManager` DriveFS
  access (`credentials: 'omit'`, keeping `kernel.html` free of login
  cookies).

- Not sandboxed on the Mac: the App Sandbox does not allow launching
  kernels. Releases are signed with a Developer ID and notarized instead
  (see [Download](#download)).
- On iPadOS, iOS may close the server's socket while the app is in the
  background; back in the foreground the app restarts the server if it
  stopped answering, on the same port.

## Crash reports

Off until the user says yes ([docs/apps.md](../web/docs/apps.md#crash-reports)
has what is sent). Crashes in the app and panics in its embedded server
(ganymede-ffi) go to Ganymede's Sentry; scrubbing happens in the app,
before anything is sent.

Release builds upload the archive's dSYMs to Sentry
(`scripts/sentry-dsyms.sh`, needs `SENTRY_AUTH_TOKEN`), including
TestFlight-only runs. ganymede-ffi's static library keeps its line
tables, so Rust frames show files and lines too.

## In-app engine

The in-app TypeScript kernel runs on WebKit's Worker: the ganymede#646
engine decision (2026-11-20) kept it there. The apps link no V8. From
Ganymede v0.16.0 ganymede-ffi has none, and #765 removed the engine
benchmark that used it from Settings > Developer, with the extended
virtual addressing entitlement it needed on iOS.

## Pyodide package installs and App Review 2.5.2

App Store Review Guideline 2.5.2 restricts apps from downloading executable
code that changes the app's features or functionality. Ganymede's Pyodide
package installs stay within 2.5.2 for the App Store submission:

- **User-started only:** Pyodide's core runtime and the bundled scientific
  stack (`numpy`, `pandas`, `matplotlib`, `ipywidgets`) ship inside the app
  bundle. Starting a Python kernel or importing bundled packages fetches
  nothing from the internet. Additional packages are fetched from PyPI or the
  matching Pyodide package index only when user-authored notebook cell code
  explicitly runs `%pip install` or `micropip.install`.
- **Standard WebKit interpreter:** Python bytecode and WebAssembly wheels run
  inside Apple's built-in WebKit engine (`WKWebView` / Web Worker), with no
  downloaded native binaries and no change to the app's native capabilities or
  interface.
- **Explicit user control:** Package installs from the internet are controlled
  by the **Install Python packages from the internet** setting (on by default,
  with a one-line explanation); turning it off disables PyPI fallback and the
  CDN index so unbundled installs fail locally with no network traffic.
- **App Store precedent:** Interactive Python and Pyodide notebook apps that
  let users install pure-Python and WebAssembly packages inside WebKit ship on
  the App Store under this model, notably Pyodios (Pyodide in WebKit),
  Pythonista, and Juno.

## TestFlight

Each release uploads the iPad and iPhone app to TestFlight for internal
testers (`release.yml`'s `ios` job, set up as
[docs/releasing.md](../../docs/releasing.md#the-ipad-and-iphone-app-testflight)
says). Members of the team's internal testing group install it with the
TestFlight app. TestFlight builds expire after 90 days; the next upload
replaces them.

## Build

Needs an Apple silicon Mac with macOS 26 or later, Xcode 26 or later
(the apps target macOS 26 and iOS 26), Node 24, and
[XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).
The app links ganymede-ffi as `GanymedeFFI.xcframework`. `bootstrap.sh`
(`apps/apple/scripts/bootstrap.sh`, run from the repository root or
anywhere) builds it from this repository's `crates/` with
`scripts/build-xcframework.sh`, unless one of these says otherwise:

- `GANYMEDE_XCFRAMEWORK=<dir>` copies an XCFramework built earlier. CI
  uses it for its cached build, keyed on a hash of what ganymede-ffi
  compiles.
- `GANYMEDE_DIR=<checkout>` builds it from another checkout of
  tlockney/ganymede instead of this tree.
- `GANYMEDE_REF=vX.Y.Z` downloads it from that
  [tlockney/ganymede](https://github.com/tlockney/ganymede) release
  (`GanymedeFFI.xcframework.zip`) and checks it against the release's
  `.sha256`; a mismatch or a missing asset fails. For linking an older
  release by hand; CI never downloads one.

Building it needs Rust (rustup), and Xcode as the active developer
directory (`xcode-select -p`) with the iOS platform installed
(`xcodebuild -downloadPlatform iOS`); `bootstrap.sh` checks both before it
builds.

The Mac app can also bundle the `ganymede` command line tool, which
Settings links into `~/.local/bin` (#686). `bootstrap.sh` puts it at
`apps/apple/build/cli/ganymede` from the first of these that applies, and
the `Ganymede` target's build phase copies it into
`Contents/Helpers/ganymede` and signs it:

- `GANYMEDE_CLI=none` bundles none (the iOS jobs).
- `GANYMEDE_CLI=<binary>` copies a `ganymede` built earlier, such as CI's
  cached build of this tree.
- `GANYMEDE_DIR` builds it in that checkout, and with none of these set
  it builds it in this tree: `cargo build --release --locked -p
ganymede-cli --features crash-reporting --target aarch64-apple-darwin`
  (`GANYMEDE_CLI_FEATURES` changes the features; `crash-reporting` is what
  `release.yml` builds with).
- `GANYMEDE_REF=vX.Y.Z` downloads the release's
  `ganymede-<version>-aarch64-apple-darwin.tar.gz` and checks its
  `.sha256`, for a release later than v0.13.0. Up to v0.13.0, `ganymede
update` replaces the binary where it runs, which would break the app's
  signature ([ganymede#883](https://github.com/tlockney/ganymede/issues/883)),
  so `bootstrap.sh` skips the tool with a message. A build without it
  works; Settings hides the section.

```sh
apps/apple/scripts/bootstrap.sh
open apps/apple/Ganymede.xcodeproj
```

CI builds the XCFramework and the CLI from the tree in the same checkout
as the apps (`.github/workflows/apps.yml`, `.github/actions/apple-setup`).
Both are cached under a hash of `Cargo.lock`, `Cargo.toml`, `crates/` and
the journal skill (the XCFramework's also includes
`scripts/build-xcframework.sh`), so only a change to those builds them;
later runs and pull requests restore them.

`bootstrap.sh` puts the XCFramework and `apps/web/`'s `dist/` into
`apps/apple/build/` and generates the Xcode project from `project.yml`. Pick
your team under Signing & Capabilities, then Run: the `Ganymede` scheme
for the Mac, `Ganymede-iOS` for an iPad, iPhone or simulator. With the
`Ganymede` scheme selected, Run opens the Mac app even when a phone is
plugged in. ⌘U runs the tests.
Safari's Develop menu can inspect the web view.
The first build asks you to trust SwiftTerm's build plugin
(`SwiftTermBuildInfoPlugin`, which records SwiftTerm's version); choose
Trust & Enable. From the command line, `-skipPackagePluginValidation`
does the same.

The Swift packages' exact commits are in `apple/Package.resolved`, which
`bootstrap.sh` copies into the project; CI and release builds use only
those (`-onlyUsePackageVersionsFromResolvedFile`). After changing
`packages` in `project.yml`, run `apple/scripts/update-packages.sh` and
commit the new `Package.resolved`.

From the command line:

```sh
xcodebuild test -project apple/Ganymede.xcodeproj -scheme Ganymede \
  -destination platform=macOS -skipPackagePluginValidation -onlyUsePackageVersionsFromResolvedFile \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=
```

For an iPad simulator, name one from `xcrun simctl list devices`:

```sh
xcodebuild test -project apple/Ganymede.xcodeproj -scheme Ganymede-iOS \
  -destination 'platform=iOS Simulator,name=iPad Air 11-inch (M3)' \
  -skipPackagePluginValidation -onlyUsePackageVersionsFromResolvedFile \
  CODE_SIGN_IDENTITY=- CODE_SIGN_STYLE=Manual DEVELOPMENT_TEAM=
```

UI tests (`GanymedeUITests` on macOS, `GanymedeUITests-iOS` on iPad and iPhone
Simulators) and automated dark/light Fremont Bridge screenshot captures live
under `apple/Tests/GanymedeUITests/` and run via dedicated schemes/test plans
(kept out of pull-request CI checks; scheduled nightly via
`.github/workflows/apple-ui-tests.yml`):

```sh
apple/scripts/run-uitests.sh all
apple/scripts/capture-screenshots.sh apple/build/screenshots
```

Under `-UITesting` the app's pages (the API reference's too) and its kernel page each use a WebKit data store of the test's own (`UITestHarness.pageDataStore()`, `kernelDataStore()`), so the tests leave no cache in the installed app's website data or kernel store. `run-uitests.sh` checks after a macOS run that no `127.0.0.1` origin was added to the default store and that at most 4 test stores remain (the last two launches'). Removing old ports' data in normal use is #1523.

To run some tests on CI, for example a flaky one, dispatch Apple UI tests on a
branch (a dispatch from a branch needs the workflow file on `main`) with `platform`, `only_testing` (test classes or `Class/method`) and
`iterations` (1-99), with `capture_screenshots` off:

```sh
gh workflow run apple-ui-tests.yml --ref my-branch -f platform=ipad \
  -f only_testing=IOSZenUITests -f iterations=5 -f capture_screenshots=false
```

Locally, `UITEST_ONLY=IOSZenUITests UITEST_ITERATIONS=5
apple/scripts/run-uitests.sh ipad` does the same.

The nightly run, and a dispatch with `platform=all`, run one job per
platform (macOS, iPad, iPhone) in parallel, each with its own timeout;
`platform=ios` runs the iPad and iPhone jobs. A job that fails uploads
`ui-test-results-<platform>`, and a dispatch with `capture_screenshots`
uploads `app-screenshots-<platform>`. Dispatch Mac-only `only_testing`
names with `platform=macos`: under `all` the iPad and iPhone jobs would
set up a runner only to skip.

On macOS, headless XCUITest runs (`GanymedeUITests`) require Automation Mode
without per-run authentication prompts (`sudo DevToolsSecurity -enable` and
`sudo automationmodetool enable-automationmode-without-authentication`).

## Download

Since 0.3.0, each
[ganymede-ui release](https://github.com/tlockney/ganymede-ui/releases)
attaches `Ganymede-macOS-<version>.zip`: an Apple silicon app signed with a
Developer ID, notarized, and stapled. Unzip it, move `Ganymede.app` to
Applications, and open it; Gatekeeper opens it without a warning.
`release.yml` builds it with `scripts/release-app.sh`
([docs/releasing.md](../../docs/releasing.md)).

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release. From the first release built from this repository, the zip is
> attached to [Ganymede's release](https://github.com/tlockney/ganymede/releases)
> and the app's feed is that release's.

The latest build of `main` is always at
[`main-build`](https://github.com/tlockney/ganymede/releases/tag/main-build):
[Ganymede-macOS.zip](https://github.com/tlockney/ganymede/releases/download/main-build/Ganymede-macOS.zip),
signed and notarized like a release. `apple-main-build.yml` replaces it and its
signed `appcast.xml` on each push to `main` that changes the app (#539,
#966, #1191). It is the same app as the release, with the same bundle ID, settings
and data, so it replaces an installed release when moved to Applications. By
default it waits for the next release; setting **Release channel** to
**Bleeding edge** in Settings › General › Updates tracks newer main builds
automatically ([docs/releasing.md](../../docs/releasing.md#mac-main-builds)).

To sign and notarize a build yourself, run `scripts/release-app.sh` after
`bootstrap.sh`, with the variables its header lists; with
`MACOS_CERTIFICATE_P12` unset it signs with the Developer ID certificate
in your login keychain.
