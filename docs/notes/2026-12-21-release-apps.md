## 2026-12-21, Release the apps from this repository (#1191)

One release now ships everything: the CLI, the web app, the Mac app and
the TestFlight build, under one version. `release.yml` builds the web zip
first and compiles its SHA-256 into the CLI as `ganymede ui install`'s
default, so the ui pin in `ui.rs` and its part of `release-pins.sh` are
gone. A `ganymede` built from `main` has no hash and installs the latest
release, checked against that release's `SHA256SUMS`; 0.23 and older still
download from ganymede-ui's releases.

`scripts/release.sh` bumps `apps/web/package.json` too, through a new
`scripts/release-apps.sh` that cargo-release's hook runs. The apps keep
their own `apps/web/CHANGELOG.md`, made by git-cliff restricted to
`apps/**` and prepended, so ganymede-ui's old sections stay. The Mac
appcast shows it. `release-pins.sh` now moves cdp-kernel in `apps/web` and
`apps.yml` as well. The release check for "Unreleased" notes covers the
apps' READMEs and docs, and the "Unreleased in ganymede-ui" form is retired.

The Mac and iOS jobs are ported from ganymede-ui's, with environment
`release`. A manual run builds everything, signs and notarizes the Mac app,
exports the `.ipa`, and publishes and uploads nothing. The release waits for
the Mac and iOS jobs; only the TestFlight notes step may fail without
holding it back. The build number is the run number of this workflow, which
should be above the numbers ganymede-ui's releases used; check the first
release's Sparkle and TestFlight numbers. The main-build and scheduled
workflows move in the second part.
