#!/usr/bin/env bash
# The version and build number of an Apple app build that isn't a release:
# the Mac main build (apple-main-build.yml) and the TestFlight build
# (apple-testflight.yml, #1287). Prints two lines for $GITHUB_ENV or
# $GITHUB_OUTPUT; everything else goes to stderr:
#
#   VERSION=x.y.z                  apps/web/package.json's
#   BUILD_NUMBER=<base>.<SUFFIX>
#
# The base is the sparkle:version in the appcast.xml of this repository's
# latest release, a release.yml run number (501 for v0.24.0). Build numbers
# compare component by component, so base.N (N is the calling workflow's
# run number) is above that release, below the next one, and above base.M
# for M < N. On the Mac it is also above every earlier main build (47.N,
# and ganymede-ui's 46.N).
#
# --released-version also fails unless the tree's version is the latest
# release's. A build uploaded under a version that isn't released yet could
# be numbered against the release's own upload, and App Store Connect
# rejects a number that isn't above the last one for that version.
#
# Usage: scripts/apple-build-number.sh [--released-version] SUFFIX
# Needs GITHUB_REPOSITORY, curl and jq.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)

fail() {
  echo "::error::$*" >&2
  exit 1
}

released=0
if [[ "${1:-}" == --released-version ]]; then
  released=1
  shift
fi
# CFBundleVersion takes at most three integers, and the base is the first.
[[ $# -eq 1 && "$1" =~ ^[0-9]+(\.[0-9]+)?$ ]] ||
  fail "usage: apple-build-number.sh [--released-version] SUFFIX (N or N.M), not '$*'"
suffix=$1
[[ -n "${GITHUB_REPOSITORY:-}" ]] || fail "GITHUB_REPOSITORY is not set"

version=$(jq -r .version "$root/apps/web/package.json")
appcast=$(mktemp)
trap 'rm -f "$appcast"' EXIT
status=$(curl -sSL --retry 3 -w '%{http_code}' -o "$appcast" \
  "https://github.com/$GITHUB_REPOSITORY/releases/latest/download/appcast.xml") || status=curl-failed
[[ "$status" == 200 ]] || fail "$GITHUB_REPOSITORY's latest appcast.xml: HTTP $status"
# `sed -n 1p` rather than `head`: it reads to the end, so pipefail never
# sees the first sed die writing to a closed pipe.
base=$(sed -n 's:.*<sparkle\:version>\([0-9][0-9]*\)</sparkle\:version>.*:\1:p' "$appcast" | sed -n 1p)
[[ -n "$base" ]] || fail "no sparkle:version in $GITHUB_REPOSITORY's latest appcast.xml"
if ((released)); then
  latest=$(sed -n 's:.*<sparkle\:shortVersionString>\([^<]*\)</sparkle\:shortVersionString>.*:\1:p' "$appcast" | sed -n 1p)
  [[ -n "$latest" ]] || fail "no sparkle:shortVersionString in $GITHUB_REPOSITORY's latest appcast.xml"
  [[ "$version" == "$latest" ]] ||
    fail "this tree is version $version and the latest release is $latest: a release is in progress or unfinished, or the branch is behind main"
fi
echo "base build number $base from $GITHUB_REPOSITORY's latest release" >&2

echo "VERSION=$version"
echo "BUILD_NUMBER=$base.$suffix"
