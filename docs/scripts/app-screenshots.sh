#!/usr/bin/env bash
# Captures dark and light Fremont Bridge screenshots across Mac, iPad, and
# iPhone ({mac,ipad,iphone}-{light,dark}.png) by bootstrapping apps/apple in
# this tree and delegating to apps/apple/scripts/capture-screenshots.sh
# (ScreenshotUITests / ScreenshotUITests-iOS).
#
#   app-screenshots.sh [flags] [OUT_DIR]
#     --skip-bootstrap          skip apps/apple/scripts/bootstrap.sh (reuse
#                               existing apps/apple/Ganymede.xcodeproj and
#                               apps/apple/build/)
#     --skip-build              alias for --skip-bootstrap
#     --only all|macos|mac|ios|ipad|iphone
#                               capture a subset of platforms (default: all)
#
# OUT_DIR defaults to docs/images/apps in this repository.
#
# Env:
#   WORK                  scratch dir for DerivedData (default: ./work next
#                         to this script)
#   DERIVED_DATA          Xcode DerivedData path (default: $WORK/DerivedData)
#   IPAD_UDID             specific iPad Simulator UDID (default: newest 13" Pro)
#   IPHONE_UDID           specific iPhone Simulator UDID (default: newest Pro)
#
# Passed through to bootstrap.sh, which builds GanymedeFFI.xcframework and
# the command line tool from this tree when none of these is set:
#   GANYMEDE_XCFRAMEWORK  copy an XCFramework built earlier
#   GANYMEDE_DIR          build the XCFramework and CLI from that checkout
#   GANYMEDE_REF          download that release tag's XCFramework and CLI
#   GANYMEDE_CLI          copy this CLI binary, or "none" to bundle none
#
# Needs macOS with Xcode, the iOS Simulator runtime, Node, XcodeGen, and Rust
# (rustup) for what is built from source.
# See docs/development.md, "App screenshots".
set -euo pipefail

usage() {
  sed -n '2,33p' "$0"
}

skip_bootstrap=0
only=all
while [ $# -gt 0 ]; do
  case "$1" in
    --skip-bootstrap|--skip-build) skip_bootstrap=1; shift ;;
    --only)
      [ $# -ge 2 ] || { echo "missing argument for --only" >&2; exit 2; }
      only=$2
      shift 2
      ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "unknown flag: $1" >&2; usage >&2; exit 2 ;;
    *) break ;;
  esac
done

case "$only" in
  all|macos|ios|ipad|iphone) platform=$only ;;
  mac) platform=macos ;;
  *) echo "unknown platform for --only: $only (expected all|macos|mac|ios|ipad|iphone)" >&2; exit 2 ;;
esac

if [ $# -gt 1 ]; then
  usage >&2
  exit 2
fi

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
apple="$repo/apps/apple"
out_arg=${1:-"$repo/docs/images/apps"}
mkdir -p "$out_arg"
out=$(cd "$out_arg" && pwd)
work=${WORK:-"$here/work"}
mkdir -p "$work"
derived=${DERIVED_DATA:-"$work/DerivedData"}

bootstrap() {
  # bootstrap.sh only installs when node_modules is missing, which goes stale
  # across pulls.
  (cd "$repo/apps/web" && npm ci)
  "$apple/scripts/bootstrap.sh"
}

if [ "$skip_bootstrap" = 0 ]; then
  bootstrap
elif [ ! -d "$apple/Ganymede.xcodeproj" ]; then
  echo "error: $apple/Ganymede.xcodeproj not found; omit --skip-bootstrap to run bootstrap.sh first" >&2
  exit 1
fi

DERIVED_DATA="$derived" SCREENSHOT_PLATFORM="$platform" "$apple/scripts/capture-screenshots.sh" "$out"
echo "done: $out"
