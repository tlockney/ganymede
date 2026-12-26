#!/usr/bin/env bash
# Tests which slices scripts/build-xcframework.sh builds and packages for
# GANYMEDE_FFI_TARGETS, with stub `cargo`, `xcodebuild` and `ditto` on PATH,
# on a copy of the script in a scratch tree (#1287).
#
# Usage: scripts/test-build-xcframework.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/tree/scripts" "$work/tree/crates/ganymede-ffi/include"
cp "$here/build-xcframework.sh" "$work/tree/scripts/"
echo '// header' > "$work/tree/crates/ganymede-ffi/include/ganymede.h"

# cargo makes the library its --target would.
cat > "$work/bin/cargo" <<'STUB'
#!/usr/bin/env bash
echo "cargo $*" >> "$CALLS"
while (($#)); do
  if [[ $1 == --target ]]; then
    mkdir -p "target/$2/release"
    echo lib > "target/$2/release/libganymede_ffi.a"
  fi
  shift
done
STUB
# xcodebuild fails on a -library that doesn't exist.
cat > "$work/bin/xcodebuild" <<'STUB'
#!/usr/bin/env bash
echo "xcodebuild $*" >> "$CALLS"
while (($#)); do
  if [[ $1 == -library && ! -f $2 ]]; then exit 1; fi
  shift
done
STUB
cat > "$work/bin/ditto" <<'STUB'
#!/usr/bin/env bash
echo "ditto $*" >> "$CALLS"
STUB
chmod +x "$work/bin/cargo" "$work/bin/xcodebuild" "$work/bin/ditto"

mac=aarch64-apple-darwin
ios=aarch64-apple-ios
sim=aarch64-apple-ios-sim
cargo="cargo build --locked --release -p ganymede-ffi --target"
gateway="--no-default-features --features gateway"

fails=0
# run_case NAME TARGETS EXPECTED_STATUS EXPECTED_BUILDS EXPECTED_LIBRARIES [EXPECTED_TEXT]
# TARGETS is GANYMEDE_FFI_TARGETS, or `unset`. EXPECTED_BUILDS is the cargo
# calls, one per line; EXPECTED_LIBRARIES the -library paths, in order, each
# of which must be followed by the headers; EXPECTED_TEXT is in the output.
run_case() {
  local name=$1 targets=$2 want=$3 builds=$4 libraries=$5 text=${6-}
  rm -rf "$work/tree/target"
  : > "$work/calls"
  local status=0 set=(GANYMEDE_FFI_TARGETS="$targets")
  [[ $targets != unset ]] || set=(-u GANYMEDE_FFI_TARGETS)
  env "${set[@]}" PATH="$work/bin:$PATH" CALLS="$work/calls" \
    "$work/tree/scripts/build-xcframework.sh" > "$work/out" 2>&1 || status=$?
  local ok=true got
  [[ $status == "$want" ]] || ok=false
  [[ "$(grep '^cargo ' "$work/calls" || true)" == "$builds" ]] || ok=false
  got=$(grep '^xcodebuild ' "$work/calls" | grep -o -- '-library [^ ]*' | sed 's/^-library //' || true)
  [[ "$got" == "$libraries" ]] || ok=false
  got=$(grep '^xcodebuild ' "$work/calls" |
    grep -o -- '-library [^ ]* -headers target/xcframework/headers' |
    awk '{print $2}' || true)
  [[ "$got" == "$libraries" ]] || ok=false
  grep -qF -- "$text" "$work/out" || [[ -z $text ]] || ok=false
  if $ok; then
    echo "ok   $name"
  else
    echo "FAIL $name (status $status)"
    cat "$work/calls" "$work/out"
    fails=$((fails + 1))
  fi
}

mac_lib=target/xcframework/macos/libganymede_ffi.a
ios_lib=target/$ios/release/libganymede_ffi.a
sim_lib=target/$sim/release/libganymede_ffi.a
all_builds="$cargo $mac
$cargo $ios $gateway
$cargo $sim $gateway"
all_libs="$mac_lib
$ios_lib
$sim_lib"

run_case "default builds all three" unset 0 "$all_builds" "$all_libs"
run_case "empty means all" "" 0 "$all_builds" "$all_libs"
run_case "iOS device only" "$ios" 0 "$cargo $ios $gateway" "$ios_lib"
run_case "macOS only" "$mac" 0 "$cargo $mac" "$mac_lib"
run_case "two, one repeated" "$sim $ios $sim" 0 "$cargo $ios $gateway
$cargo $sim $gateway" "$ios_lib
$sim_lib"
run_case "unknown target" "$ios x86_64-apple-ios" 1 "" ""
# Names the `*` itself: without `set -f`, it would name the tree's first entry.
run_case "glob is not a target" "*" 1 "" "" "unknown target '*'"
run_case "whitespace only" "  " 1 "" ""

exit $((fails > 0))
