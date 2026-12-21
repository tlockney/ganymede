#!/usr/bin/env bash
# Tests scripts/ensure-main-build.sh's branches with a stub `gh` on PATH
# that records its calls and answers from a scripted environment (#1191).
#
# Usage: scripts/test-ensure-main-build.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
echo notes > "$work/notes.md"

# Scripted by environment variables: TAG_EXISTS_AFTER is how many
# `git/ref/tags` lookups fail before one succeeds (a lost race), POST_FAILS
# is how many `POST .../git/refs` calls fail before they succeed, and
# VIEW_AFTER and CREATE_OK do the same for `release view` and `release create`.
cat > "$work/bin/gh" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
case "$*" in
  "api repos/o/r/git/ref/tags/"*)
    n=$(cat "$STATE/lookups" 2> /dev/null || echo 0)
    echo $((n + 1)) > "$STATE/lookups"
    [[ $n -ge ${TAG_EXISTS_AFTER:-0} ]] ;;
  "api -X POST repos/o/r/git/refs"*)
    n=$(cat "$STATE/posts" 2> /dev/null || echo 0)
    echo $((n + 1)) > "$STATE/posts"
    [[ $n -ge ${POST_FAILS:-0} ]] ;;
  "api -X PATCH repos/o/r/git/refs/tags/"*) [[ ${PATCH_OK:-1} == 1 ]] ;;
  "api repos/o/r/commits/"*) echo parentsha ;;
  "release view"*)
    n=$(cat "$STATE/views" 2> /dev/null || echo 0)
    echo $((n + 1)) > "$STATE/views"
    [[ $n -ge ${VIEW_AFTER:-0} ]] ;;
  "release create"*) [[ ${CREATE_OK:-1} == 1 ]] ;;
  *) ;;
esac
STUB
chmod +x "$work/bin/gh"

fails=0
# run_case NAME "ENV=… ENV=…" EXPECTED_STATUS EXPECTED_CALL_GREP… (each an
# extended regex that must match a recorded call, or !REGEX that must not).
# ARGS, when set, goes before the notes file (e.g. --move-tag).
run_case() {
  local name=$1 env=$2 want=$3 pat
  shift 3
  rm -rf "$work/state" && mkdir "$work/state"
  : > "$work/calls"
  local status=0
  # shellcheck disable=SC2086 # $env is a list of assignments
  env PATH="$work/bin:$PATH" CALLS="$work/calls" STATE="$work/state" GH_TOKEN=x \
    GITHUB_REPOSITORY=o/r GITHUB_SHA=headsha $env \
    "$here/ensure-main-build.sh" ${ARGS:-} "$work/notes.md" > "$work/out" 2>&1 || status=$?
  local ok=true
  [[ $status == "$want" ]] || ok=false
  for pat in "$@"; do
    if [[ $pat == '!'* ]]; then
      ! grep -Eq "${pat#!}" "$work/calls" "$work/out" || ok=false
    else
      grep -Eq "$pat" "$work/calls" "$work/out" || ok=false
    fi
  done
  if $ok; then
    echo "ok   $name"
  else
    echo "FAIL $name (status $status)"
    cat "$work/calls" "$work/out"
    fails=$((fails + 1))
  fi
}

# Tag and release both missing: both are created, at the commit itself.
run_case "creates tag and release" "TAG_EXISTS_AFTER=9 VIEW_AFTER=9" 0 \
  "refs/tags/main-build.* sha=headsha" "release create main-build" "!parentsha"
# Both exist: nothing is created.
run_case "both exist" "TAG_EXISTS_AFTER=0" 0 "!POST" "!PATCH" "!release create"
# Only the CLI job passes --move-tag: an existing tag moves to this commit.
ARGS=--move-tag run_case "moves the tag" "TAG_EXISTS_AFTER=0" 0 \
  "PATCH repos/o/r/git/refs/tags/main-build -f sha=headsha"
# A refused move only warns: the assets are still updated.
ARGS=--move-tag run_case "tag move refused" "TAG_EXISTS_AFTER=0 PATCH_OK=0" 0 \
  "could not move main-build"
# The tag create loses to the other workflow (it exists on the second look).
run_case "tag create lost" "TAG_EXISTS_AFTER=1 POST_FAILS=9" 0 \
  "created meanwhile" "!commits/" "!created main-build at"
# GitHub refuses the ref at this commit: the first parent is used.
run_case "falls back to the parent" "TAG_EXISTS_AFTER=9 POST_FAILS=1" 0 \
  "commits/headsha" "sha=parentsha" "created main-build at parentsha"
# Both creates fail and the tag then exists: no "created at" claim.
run_case "both creates lost" "TAG_EXISTS_AFTER=2 POST_FAILS=9" 0 \
  "created meanwhile" "commits/headsha" "!created main-build at"
# Both fail and the tag never appears: the script fails.
run_case "tag cannot be created" "TAG_EXISTS_AFTER=99 POST_FAILS=9" 1
# The release create loses the race: it exists on the second view.
run_case "release create lost" "TAG_EXISTS_AFTER=0 VIEW_AFTER=1 CREATE_OK=0" 0 \
  "release create"
# The release create fails and it still doesn't exist: the script fails.
run_case "release cannot be created" "TAG_EXISTS_AFTER=0 VIEW_AFTER=99 CREATE_OK=0" 1
# An existing release is never edited.
run_case "no release edit" "TAG_EXISTS_AFTER=0" 0 "!release (edit|upload)"

exit $((fails > 0))
