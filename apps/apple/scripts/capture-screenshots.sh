#!/usr/bin/env bash
# Captures dark and light Fremont Bridge screenshots across Mac, iPad, and iPhone
# via ScreenshotUITests and exports named PNGs (#919, #844 Step 8).
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
apple="$repo/apple"
project="$apple/Ganymede.xcodeproj"
derived=${DERIVED_DATA:-"$apple/build/DerivedData"}
out_dir=${1:-"$apple/build/screenshots"}
platform=${SCREENSHOT_PLATFORM:-all}

mkdir -p "$derived" "$out_dir"
work=$(mktemp -d "${TMPDIR:-/tmp}/ganymede-screenshots.XXXXXX")
trap 'rm -rf "$work"' EXIT

xc_common=(
  -project "$project"
  -derivedDataPath "$derived"
  -skipPackagePluginValidation
  -onlyUsePackageVersionsFromResolvedFile
  CODE_SIGN_IDENTITY=-
  CODE_SIGN_STYLE=Manual
  DEVELOPMENT_TEAM=
)

pick_device() {
  local regex=$1
  xcrun simctl list -j devices available | python3 -c '
import json, re, sys
devs = json.load(sys.stdin)["devices"]
found = [d for r, ds in devs.items() if "iOS" in r for d in ds if re.search(sys.argv[1], d["name"])]
found.sort(key=lambda d: [int(x) for x in re.findall(r"\d+", d["name"])])
if not found:
    sys.exit(f"no available simulator matching {sys.argv[1]!r}")
print(found[-1]["udid"])' "$regex"
}

export_pngs() {
  local xcresult=$1 target_dir=$2
  local attach_dir="$work/attachments"
  rm -rf "$attach_dir"
  mkdir -p "$attach_dir" "$target_dir"
  xcrun xcresulttool export attachments --path "$xcresult" --output-path "$attach_dir" --filter "*.png"

  python3 - "$attach_dir" "$target_dir" <<'PY'
import json, os, shutil, sys

attach_dir, target_dir = sys.argv[1], sys.argv[2]
manifest_path = os.path.join(attach_dir, "manifest.json")
if not os.path.exists(manifest_path):
    sys.exit(f"missing manifest.json in {attach_dir}")

with open(manifest_path) as f:
    manifest = json.load(f)

wanted = {
    "mac-light.png", "mac-dark.png",
    "ipad-light.png", "ipad-dark.png",
    "iphone-light.png", "iphone-dark.png",
}

def walk(node):
    if isinstance(node, list):
        for item in node:
            walk(item)
    elif isinstance(node, dict):
        exported = node.get("exportedFileName")
        human = node.get("suggestedHumanReadableName", "")
        if exported and exported.lower().endswith(".png"):
            for name in wanted:
                stem, _ = os.path.splitext(name)
                if (
                    human == name
                    or human.startswith(name + "_")
                    or human.startswith(stem + "_")
                    or name in human
                ):
                    src = os.path.join(attach_dir, exported)
                    dst = os.path.join(target_dir, name)
                    if os.path.exists(src):
                        shutil.copyfile(src, dst)
                        print(f"wrote {dst}")
        for v in node.values():
            walk(v)

walk(manifest)
PY
}

if [ "$platform" = "all" ] || [ "$platform" = "macos" ]; then
  mac_res="$work/mac-screenshots.xcresult"
  echo "==> Capturing Mac light + dark screenshots"
  xcodebuild test "${xc_common[@]}" \
    -scheme GanymedeUITests \
    -testPlan ScreenshotUITests \
    -destination platform=macOS \
    -resultBundlePath "$mac_res"
  export_pngs "$mac_res" "$out_dir"
fi

capture_ios_sim() {
  local label=$1 udid=$2
  local sim_res="$work/${label}-screenshots.xcresult"
  local was_booted=0 status=0
  if xcrun simctl list devices booted 2>/dev/null | grep -Fq "$udid"; then
    was_booted=1
  fi
  xcrun simctl boot "$udid" 2>/dev/null || true
  # Read the status in an else branch: after `if ! cmd`, $? is the negated
  # result (0), so a failed boot would be reported as a pass.
  if xcrun simctl bootstatus "$udid" -b >/dev/null; then
    :
  else
    status=$?
    if [ "$was_booted" -eq 0 ]; then
      xcrun simctl shutdown "$udid" 2>/dev/null || true
    fi
    return "$status"
  fi
  xcrun simctl status_bar "$udid" override --time 9:41 --batteryState charged \
    --batteryLevel 100 --cellularBars 4 --wifiBars 3 || true
  echo "==> Capturing $label light + dark screenshots ($udid)"
  xcodebuild test "${xc_common[@]}" \
    -scheme GanymedeUITests-iOS \
    -testPlan ScreenshotUITests-iOS \
    -destination "platform=iOS Simulator,id=$udid" \
    -destination-timeout 180 \
    -resultBundlePath "$sim_res" \
    ARCHS=arm64 || status=$?
  xcrun simctl status_bar "$udid" clear || true
  if [ "$was_booted" -eq 0 ]; then
    xcrun simctl shutdown "$udid" 2>/dev/null || true
  fi
  if [ "$status" -ne 0 ]; then
    return "$status"
  fi
  export_pngs "$sim_res" "$out_dir"
}

if [ "$platform" = "all" ] || [ "$platform" = "ios" ] || [ "$platform" = "ipad" ]; then
  ipad_udid=${IPAD_UDID:-$(pick_device '^iPad Pro 13')}
  capture_ios_sim "ipad" "$ipad_udid"
fi

if [ "$platform" = "all" ] || [ "$platform" = "ios" ] || [ "$platform" = "iphone" ]; then
  iphone_udid=${IPHONE_UDID:-$(pick_device '^iPhone .* Pro$')}
  capture_ios_sim "iphone" "$iphone_udid"
fi
