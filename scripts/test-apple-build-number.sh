#!/usr/bin/env bash
# Tests scripts/apple-build-number.sh with a stub `curl` on PATH that
# answers with a scripted status and appcast, on a copy of the script
# beside a package.json of a known version (#1287).
#
# Usage: scripts/test-apple-build-number.sh
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/tree/scripts" "$work/tree/apps/web"
cp "$here/apple-build-number.sh" "$work/tree/scripts/"

# FEED is the appcast served, STATUS the HTTP status printed, and
# CURL_EXIT curl's own exit status.
cat > "$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$CALLS"
out=
while (($#)); do
  if [[ $1 == -o ]]; then out=$2; shift; fi
  shift
done
cp "$FEED" "$out"
printf '%s' "${STATUS:-200}"
exit "${CURL_EXIT:-0}"
STUB
chmod +x "$work/bin/curl"

# appcast VERSION_LINE SHORT_VERSION_LINE: an item as release-app.sh writes
# it, with release notes that quote another build's tags.
appcast() {
  cat > "$work/$3" <<XML
<rss><channel><item>
  $1
  $2
  <description><![CDATA[
  <sparkle:version>999</sparkle:version>
  <sparkle:shortVersionString>9.9.9</sparkle:shortVersionString>
  ]]></description>
</item></channel></rss>
XML
}
appcast '<sparkle:version>501</sparkle:version>' \
  '<sparkle:shortVersionString>1.2.3</sparkle:shortVersionString>' feed.xml
# Without the item's own tag; the notes' lines go too, or they'd be found.
printf '<rss><channel></channel></rss>\n' > "$work/no-version.xml"
printf '<sparkle:version>501</sparkle:version>\n' > "$work/no-short.xml"

fails=0
# run_case NAME TREE_VERSION "ENV=…" EXPECTED_STATUS EXPECTED_STDOUT
# EXPECTED_STDERR_GREP ARG…
# stdout must be exactly EXPECTED_STDOUT; stderr must match the regex
# unless it is empty.
run_case() {
  local name=$1 tree=$2 env=$3 want=$4 stdout=$5 pattern=$6
  shift 6
  printf '{"version": "%s"}\n' "$tree" > "$work/tree/apps/web/package.json"
  : > "$work/calls"
  local status=0 repo=(GITHUB_REPOSITORY=o/r)
  [[ $env != no-repository ]] || { repo=() env=""; }
  # shellcheck disable=SC2086 # $env is a list of assignments
  env -u GITHUB_REPOSITORY PATH="$work/bin:$PATH" CALLS="$work/calls" FEED="$work/feed.xml" \
    "${repo[@]}" $env \
    "$work/tree/scripts/apple-build-number.sh" "$@" > "$work/out" 2> "$work/err" || status=$?
  local ok=true
  [[ $status == "$want" ]] || ok=false
  [[ "$(cat "$work/out")" == "$stdout" ]] || ok=false
  [[ -z "$pattern" ]] || grep -Eq "$pattern" "$work/err" || ok=false
  if $ok; then
    echo "ok   $name"
  else
    echo "FAIL $name (status $status)"
    cat "$work/calls" "$work/out" "$work/err"
    fails=$((fails + 1))
  fi
}

lines() { printf 'VERSION=%s\nBUILD_NUMBER=%s' "$1" "$2"; }

run_case "normal" 1.2.3 "" 0 "$(lines 1.2.3 501.7)" "base build number 501" 7
grep -q 'https://github.com/o/r/releases/latest/download/appcast.xml' "$work/calls" ||
  { echo "FAIL fetched the wrong URL"; fails=$((fails + 1)); }
run_case "run.attempt suffix" 1.2.3 "" 0 "$(lines 1.2.3 501.7.2)" "" 7.2
for bad in "" 1.2.3 x 7. .7; do
  run_case "bad suffix '$bad'" 1.2.3 "" 1 "" "::error::usage" "$bad"
done
run_case "no suffix" 1.2.3 "" 1 "" "::error::usage"
run_case "extra argument" 1.2.3 "" 1 "" "::error::usage" 7 8
run_case "GITHUB_REPOSITORY unset" 1.2.3 no-repository 1 "" \
  "::error::GITHUB_REPOSITORY is not set" 7
run_case "404" 1.2.3 "STATUS=404" 1 "" "::error::.*HTTP 404" 7
run_case "curl fails" 1.2.3 "CURL_EXIT=7" 1 "" "::error::.*HTTP curl-failed" 7
run_case "no sparkle:version" 1.2.3 "FEED=$work/no-version.xml" 1 "" \
  "::error::no sparkle:version " 7
run_case "released, equal" 1.2.3 "" 0 "$(lines 1.2.3 501.7)" "" --released-version 7
run_case "released, tree newer" 1.3.0 "" 1 "" \
  "::error::.*1\.3\.0.*1\.2\.3.*in progress or unfinished.*behind main" --released-version 7
run_case "released, tree older" 1.2.2 "" 1 "" \
  "::error::.*1\.2\.2.*1\.2\.3" --released-version 7
run_case "released, no shortVersionString" 1.2.3 "FEED=$work/no-short.xml" 1 "" \
  "::error::no sparkle:shortVersionString" --released-version 7
run_case "other version without the flag" 1.3.0 "" 0 "$(lines 1.3.0 501.7)" "" 7

exit $((fails > 0))
