#!/usr/bin/env bash
# Checks that GanymedeMenuBar.app logs no CoreUI (CUICatalog) fault after its
# bundle is replaced on disk, as Sparkle does on an update (#1181). The icon's
# SF Symbols are loaded once at launch; a lookup inside a drawing handler made
# CoreUI reopen the replaced bundle's catalog on every redraw. apple-ui-tests.yml
# runs this on the macOS build; it needs a macOS login session for `log show`.
#
#   apps/apple/scripts/check-menubar-bundle-swap.sh path/to/GanymedeMenuBar.app
#
# Two helpers are watched: one started before the swap and kept running
# across it, and one started from the new bundle copy right after it (the
# helper the issue saw faulting, launched after a Sparkle install). The
# helpers poll at most every 30 s while idle (MenuBarRefreshPolicy), so the
# default wait after the swap, 75 s, covers two or more polls
# (SWAP_WAIT_SECONDS overrides it). A helper exits itself after a swap only
# when launchd is its parent (getppid() == 1); launched from here they keep
# running, but if one does exit, it must exit with status 0.
set -euo pipefail
src=${1:?usage: check-menubar-bundle-swap.sh path/to/GanymedeMenuBar.app}
wait_seconds=${SWAP_WAIT_SECONDS:-75}
[[ -d "$src" ]] || { echo "::error::$src: no app bundle" >&2; exit 1; }

work=$(mktemp -d)
pid_old=
pid_new=
cleanup() {
  for p in "$pid_old" "$pid_new"; do
    if [[ -n "$p" ]] && kill -0 "$p" 2>/dev/null; then
      kill "$p" 2>/dev/null || true
    fi
  done
  rm -rf "$work"
}
trap cleanup EXIT

app=$work/GanymedeMenuBar.app
cp -R "$src" "$app"

"$app/Contents/MacOS/GanymedeMenuBar" >"$work/stdout-old.log" 2>&1 &
pid_old=$!
started=$(date '+%Y-%m-%d %H:%M:%S')
sleep 3
kill -0 "$pid_old" 2>/dev/null || {
  wait "$pid_old" || true
  cat "$work/stdout-old.log" >&2
  echo "::error::GanymedeMenuBar exited before the swap" >&2
  exit 1
}

# What an in-place update does: remove the bundle, put a new copy in its place.
rm -rf "$app"
cp -R "$src" "$app"

# The issue's case: a helper launched from the new bundle after the swap.
"$app/Contents/MacOS/GanymedeMenuBar" >"$work/stdout-new.log" 2>&1 &
pid_new=$!

# Watch both helpers for the whole window; either may exit, but only with 0.
check_exit() { # label pid logfile
  local status=0
  wait "$2" || status=$?
  [[ $status -eq 0 ]] || {
    cat "$3" >&2
    echo "::error::$1 GanymedeMenuBar exited with status $status after the swap" >&2
    exit 1
  }
  echo "$1 GanymedeMenuBar exited cleanly after the swap."
}
old_done=
new_done=
for ((i = 0; i < wait_seconds; i++)); do
  if [[ -z "$old_done" ]] && ! kill -0 "$pid_old" 2>/dev/null; then
    old_done=1
    check_exit "Pre-swap" "$pid_old" "$work/stdout-old.log"
  fi
  if [[ -z "$new_done" ]] && ! kill -0 "$pid_new" 2>/dev/null; then
    new_done=1
    check_exit "Post-swap" "$pid_new" "$work/stdout-new.log"
  fi
  sleep 1
done

# Give the log store a moment to flush before reading it.
sleep 2
log_status=0
log show --start "$started" \
  --predicate 'process == "GanymedeMenuBar" AND eventMessage CONTAINS "CUICatalog"' \
  >"$work/cuicatalog.log" 2>&1 || log_status=$?
if [[ $log_status -ne 0 ]]; then
  cat "$work/cuicatalog.log" >&2
  echo "::error::log show exited with status $log_status; cannot check for CUICatalog messages" >&2
  exit 1
fi
matches=$(grep -c 'CUICatalog' "$work/cuicatalog.log" || true)
if [[ "$matches" -gt 0 ]]; then
  grep 'CUICatalog' "$work/cuicatalog.log" | head -20 >&2
  echo "::error::GanymedeMenuBar logged $matches CUICatalog message(s) after its bundle was replaced" >&2
  exit 1
fi
echo "No CUICatalog fault in ${wait_seconds} s after the bundle swap (helpers started before and after it)."
