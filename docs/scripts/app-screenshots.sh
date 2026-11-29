#!/usr/bin/env bash
# Captures dark and light Fremont Bridge screenshots across Mac, iPad, and
# iPhone ({mac,ipad,iphone}-{light,dark}.png) by bootstrapping a ganymede-ui
# checkout and delegating to apple/scripts/capture-screenshots.sh
# (ScreenshotUITests / ScreenshotUITests-iOS).
#
#   app-screenshots.sh [flags] UI_CHECKOUT [OUT_DIR]
#     --skip-bootstrap          skip apple/scripts/bootstrap.sh (reuse existing
#                               apple/Ganymede.xcodeproj and apple/build/)
#     --skip-build              alias for --skip-bootstrap
#     --only all|macos|mac|ios|ipad|iphone
#                               capture a subset of platforms (default: all)
#
# OUT_DIR defaults to docs/images/apps in this repository.
#
# Env:
#   WORK                  scratch dir for DerivedData and (when GANYMEDE_REF is
#                         a commit SHA) a ganymede checkout (default: ./work
#                         next to this script)
#   DERIVED_DATA          Xcode DerivedData path (default: $WORK/DerivedData)
#   GANYMEDE_REF          override ci.yml's pinned ganymede release tag or SHA
#   GANYMEDE_DIR          build GanymedeFFI.xcframework from this checkout
#   GANYMEDE_XCFRAMEWORK  copy a prebuilt GanymedeFFI.xcframework
#   GANYMEDE_CLI          copy a prebuilt ganymede CLI binary (or "none")
#   IPAD_UDID             specific iPad Simulator UDID (default: newest 13" Pro)
#   IPHONE_UDID           specific iPhone Simulator UDID (default: newest Pro)
#
# Needs macOS with Xcode, the iOS Simulator runtime, Node, and XcodeGen.
# See docs/development.md, "App screenshots".
set -euo pipefail

usage() {
  sed -n '2,29p' "$0"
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

if [ $# -lt 1 ] || [ $# -gt 2 ]; then
  usage >&2
  exit 2
fi

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../.." && pwd)
ui=$(cd "$1" && pwd)
out_arg=${2:-"$repo/docs/images/apps"}
mkdir -p "$out_arg"
out=$(cd "$out_arg" && pwd)
work=${WORK:-"$here/work"}
mkdir -p "$work"
derived=${DERIVED_DATA:-"$work/DerivedData"}

capture_script="$ui/apple/scripts/capture-screenshots.sh"
if [ ! -x "$capture_script" ]; then
  echo "error: missing executable $capture_script (update ganymede-ui checkout to v0.19.0 or later)" >&2
  exit 1
fi

bootstrap() {
  local ref origin
  if [ -z "${GANYMEDE_DIR:-}" ] && [ -z "${GANYMEDE_XCFRAMEWORK:-}" ]; then
    ref=${GANYMEDE_REF:-}
    if [ -z "$ref" ]; then
      ref=$(sed -n 's/^ *GANYMEDE_REF: *//p' "$ui/.github/workflows/ci.yml" | head -1 | tr -d "\"'" | awk '{print $1}')
    fi
    if [ -z "$ref" ]; then
      echo "error: could not read GANYMEDE_REF from $ui/.github/workflows/ci.yml; set GANYMEDE_REF, GANYMEDE_DIR, or GANYMEDE_XCFRAMEWORK" >&2
      exit 1
    fi
    if [[ "$ref" == v* ]]; then
      export GANYMEDE_REF="$ref"
      echo "== ganymede release $ref"
    else
      origin=$(git -C "$ui" remote get-url origin | sed 's/ganymede-ui/ganymede/')
      if [ ! -d "$work/ganymede/.git" ]; then
        git clone --quiet "$origin" "$work/ganymede"
      fi
      git -C "$work/ganymede" fetch --quiet --tags origin
      git -C "$work/ganymede" fetch --quiet origin "$ref" 2>/dev/null || true
      git -C "$work/ganymede" checkout --quiet --detach "$ref"
      unset GANYMEDE_REF
      export GANYMEDE_DIR="$work/ganymede"
      echo "== ganymede commit $ref"
    fi
  fi

  # bootstrap.sh only installs when node_modules is missing, which goes stale
  # across pulls.
  (cd "$ui" && npm ci)
  "$ui/apple/scripts/bootstrap.sh"
}

if [ "$skip_bootstrap" = 0 ]; then
  bootstrap
elif [ ! -d "$ui/apple/Ganymede.xcodeproj" ]; then
  echo "error: $ui/apple/Ganymede.xcodeproj not found; omit --skip-bootstrap to run bootstrap.sh first" >&2
  exit 1
fi

DERIVED_DATA="$derived" SCREENSHOT_PLATFORM="$platform" "$capture_script" "$out"
echo "done: $out"
