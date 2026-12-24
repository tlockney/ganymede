#!/usr/bin/env bash
# Builds ganymede-ffi for macOS (Apple silicon), iOS, and the iOS
# simulator, and packages them with include/ganymede.h as
# target/xcframework/GanymedeFFI.xcframework, which the Swift shell links.
# The iOS slices build without `zmq` and `subprocess`: an iOS app can't
# start kernel processes, so that server lists no kernels unless the
# config sets `gateway_url`. The apps need macOS 26 or iOS 26, and the Mac
# app is arm64 only (#454). Needs macOS with Xcode.
#
# GANYMEDE_FFI_TARGETS, space-separated Rust targets, builds only those
# slices; unset or empty builds all three. A framework with fewer links only
# those platforms, such as a TestFlight build's device slice (#1287).
set -euo pipefail
cd "$(dirname "$0")/.."
all="aarch64-apple-darwin aarch64-apple-ios aarch64-apple-ios-sim"
# Checked before anything is built.
chosen=' '
set -f
for t in ${GANYMEDE_FFI_TARGETS:-$all}; do
  case " $all " in
    *" $t "*) chosen="$chosen$t " ;;
    *)
      echo "error: GANYMEDE_FFI_TARGETS: unknown target '$t' (known: $all)" >&2
      exit 1
      ;;
  esac
done
set +f
if [ "$chosen" = ' ' ]; then
  echo "error: GANYMEDE_FFI_TARGETS names no target (known: $all)" >&2
  exit 1
fi
export MACOSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET:-26.0}
export IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET:-26.0}
# Line tables in the static library: the app's link copies them into its
# dSYM, so crash reports show Rust functions, files and lines
# (ganymede-ui#318). The app's own release build strips its binary.
export CARGO_PROFILE_RELEASE_DEBUG=${CARGO_PROFILE_RELEASE_DEBUG:-line-tables-only}
export CARGO_PROFILE_RELEASE_STRIP=${CARGO_PROFILE_RELEASE_STRIP:-none}
build() {
  local target=$1
  shift
  cargo build --locked --release -p ganymede-ffi --target "$target" "$@"
}
lib=libganymede_ffi.a
out=target/xcframework
rm -rf "$out"
mkdir -p "$out/headers"
libraries=()
for t in $all; do
  case $chosen in *" $t "*) ;; *) continue ;; esac
  if [ "$t" = aarch64-apple-darwin ]; then
    build "$t"
    mkdir -p "$out/macos"
    cp "target/$t/release/$lib" "$out/macos/$lib"
    library="$out/macos/$lib"
  else
    build "$t" --no-default-features --features gateway
    library="target/$t/release/$lib"
  fi
  libraries+=(-library "$library" -headers "$out/headers")
done
cp crates/ganymede-ffi/include/ganymede.h "$out/headers/"
cat > "$out/headers/module.modulemap" <<'MAP'
module GanymedeFFI {
    header "ganymede.h"
    export *
}
MAP
xcodebuild -create-xcframework "${libraries[@]}" \
  -output "$out/GanymedeFFI.xcframework"
(cd "$out" && ditto -c -k --keepParent GanymedeFFI.xcframework GanymedeFFI.xcframework.zip)
echo "$out/GanymedeFFI.xcframework.zip"
