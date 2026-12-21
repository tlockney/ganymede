#!/bin/sh
# Which jobs of apps.yml a pull request needs (#1187, ported from
# ganymede-ui's scripts/ci-changes.sh, #344). Prints `web=true|false`,
# `e2e=true|false`, `macos=true|false`, `macos_cli=true|false`, `device=true|false`,
# `device_swift=true|false` and `jupyterlab=true|false`, for $GITHUB_OUTPUT.
#   web          web-build: apps/web's checks, unit tests and build, and the
#                journal skill check against plugins/
#   e2e          web-e2e: the Playwright suite against a `ganymede serve`
#                built from this tree
#   macos        apple-macos and apple-ios (#543); apple-device-swift has
#                its own output
#   macos_cli    apple-macos alone: the CLI it bundles and tests is built
#                from the tree, so a change to ganymede-cli or
#                ganymede-engine runs it. apple-ios bundles no CLI.
#   device       web-device: apps/web/packages/device (#560)
#   device_swift apple-device-swift: its Swift package tests
#   jupyterlab   web-jupyterlab: apps/web/packages/jupyterlab-device (#1221)
# Platforms are named by their folder under apps/. A path under another
# apps/<platform>/ builds nothing here yet, so it counts as no change.
#
# What the apps link and bundle is built from this tree, so a change to the
# crates ganymede-ffi compiles, Cargo.lock or the journal skill (which the
# server embeds) runs the Apple and e2e jobs too. ganymede-cli and
# ganymede-engine aren't in ganymede-ffi's tree (ci.yml's ffi job fails if
# either joins it): they change the server e2e and the JupyterLab tests
# start and the CLI apple-macos bundles and tests, not the XCFramework, so
# apple-ios skips them. Everything else outside apps/ (docs, the
# site, evals, examples) can't change what these jobs test.
#
# On a pull request, actions/checkout checks out the merge commit, so
# HEAD^1 is the base and `git diff HEAD^1 HEAD` is what the PR changes. A
# push to main diffs against the commit main was at before it (BASE_SHA,
# github.event.before; HEAD^1 without it) with the same rules. Any other
# event, and a push whose base can't be found or diffed, runs everything.
# When in doubt inside apps/web or apps/apple a job runs: an unlisted path
# counts as code.
set -eu

everything() {
  echo web=true
  echo e2e=true
  echo macos=true
  echo macos_cli=true
  echo device=true
  echo device_swift=true
  echo jupyterlab=true
  exit 0
}

case ${GITHUB_EVENT_NAME:-} in
  pull_request) base=HEAD^1 ;;
  push)
    base=${BASE_SHA:-HEAD^1}
    case $base in *[!0]*) ;; *) everything ;; esac
    if ! git cat-file -e "$base^{commit}" 2> /dev/null; then
      git fetch -q --no-tags --depth=1 origin "$base" 2> /dev/null || everything
    fi
    ;;
  *) everything ;;
esac

web=false
e2e=false
macos=false
macos_cli=false
device=false
device_swift=false
jupyterlab=false
files=$(git diff --no-renames --name-only "$base" HEAD) || everything

# package.json and package-lock.json count as release metadata when only
# their "version" lines change (a release PR's bump).
version_only() {
  ! git diff -U0 "$base" HEAD -- "$1" | grep -E '^[+-]' | grep -Ev '^(\+\+\+|---) ' \
    | grep -Ev '^[+-][[:space:]]*"version": "[^"]*",?$' | grep -q .
}

while IFS= read -r f; do
  [ -n "$f" ] || continue
  case $f in
    # CI itself can break any job.
    .github/workflows/apps.yml | .github/actions/* | scripts/apps-ci-changes.sh)
      web=true e2e=true macos=true macos_cli=true device=true device_swift=true jupyterlab=true ;;
    # The apps' web workflows are inert until they move to .github/ (#1183).
    apps/web/.github/*) ;;
    # The journal skill is compiled into the server (and so ganymede-ffi
    # and the CLI), and web-build checks its in-app copy against it.
    plugins/ganymede-journal/skills/*) web=true e2e=true macos=true jupyterlab=true ;;
    # The root workspace: the XCFramework, the bundled CLI and the e2e
    # server are built from it.
    Cargo.lock | Cargo.toml) e2e=true macos=true jupyterlab=true ;;
    crates/ganymede-cli/* | crates/ganymede-engine/*) e2e=true macos_cli=true jupyterlab=true ;;
    crates/*) e2e=true macos=true jupyterlab=true ;;
    scripts/build-xcframework.sh) macos=true ;;

    # The web app and its packages. Its tests read the Apple resources
    # and Markdown docs, so web-build runs for every change under apps/web
    # (and apps/apple) that isn't inert.
    apps/web/packages/device/docs/reference.md)
      web=true device=true e2e=true macos=true ;;
    # Its other docs need nothing more; its tests only its own jobs; its
    # sources ship in the apps and the page.
    apps/web/packages/device/*.md | apps/web/packages/device/docs/* | apps/web/packages/device/LICENSE)
      web=true ;;
    apps/web/packages/device/test/* | apps/web/packages/device/scripts/reference.ts)
      web=true device=true ;;
    apps/web/packages/device/swift/Tests/*) web=true device_swift=true ;;
    apps/web/packages/device/Package.swift | apps/web/packages/device/swift/*)
      web=true device_swift=true macos=true ;;
    apps/web/packages/device/*)
      web=true device=true e2e=true macos=true jupyterlab=true ;;
    # The JupyterLab extension: nothing else uses it.
    apps/web/packages/jupyterlab-device/*.md) web=true ;;
    apps/web/packages/jupyterlab-device/*) web=true jupyterlab=true ;;
    # The example notebooks' Markdown sources are code (#414).
    apps/web/examples/src/*) web=true e2e=true macos=true ;;
    apps/web/*.md | apps/web/docs/* | apps/web/screenshots/* | apps/web/LICENSE | apps/web/cliff.toml | apps/web/.cliffignore | apps/web/scripts/release.sh | apps/web/scripts/release-pins.sh)
      web=true ;;
    # Used only by workflows that run on their own (#558).
    apps/web/scripts/examples-kernels.mjs | apps/web/scripts/testflight-notes.mjs | apps/web/scripts/testflight-notes.test.mjs)
      web=true ;;
    apps/web/package.json | apps/web/package-lock.json)
      if ! version_only "$f"; then web=true e2e=true macos=true device=true jupyterlab=true; else web=true; fi ;;
    apps/web/e2e/* | apps/web/playwright.config.ts) web=true e2e=true ;;
    # apps/web's own filter, replaced by this one (#1187).
    apps/web/scripts/ci-changes.sh) ;;
    apps/web/*) web=true e2e=true macos=true ;;

    # The Apple apps. web-build reads their resources and Swift sources.
    apps/apple/*.md) web=true ;;
    apps/apple/*) web=true macos=true ;;

    # Another platform's folder, or other files under apps/: nothing here
    # builds them yet.
    apps/*) ;;
    # Everything else in the repository can't change these jobs.
    *) ;;
  esac
done <<EOF2
$files
EOF2

echo "web=$web"
echo "e2e=$e2e"
echo "macos=$macos"
echo "macos_cli=$macos_cli"
echo "device=$device"
echo "device_swift=$device_swift"
echo "jupyterlab=$jupyterlab"
