#!/usr/bin/env bash
# Moves the pin on cdp-kernel's release to its latest release everywhere,
# so a release picks it up in its own commit instead of in separate pull
# requests (#673, #1191). scripts/release.sh runs it; it can also run
# alone.
#
#   cdp-kernel   npm's latest @tlockney/cdp-kernel: CDP_KERNEL_VERSION in
#                ci.yml and container/Dockerfile, and the docs that name
#                the version CI tests; apps/web's package.json and
#                package-lock.json (the apps bundle it), and the
#                CDP_KERNEL_VERSION of apps.yml's web-e2e job
#
# `ganymede ui install` is not pinned: a release's CLI is built with its
# own web zip's SHA-256 (release.yml).
#
#   scripts/release-pins.sh           # writes the new pins, prints each one
#   scripts/release-pins.sh --check   # prints them, changes nothing
#
# Fails if a latest release is older than the pin already on main.
# GANYMEDE_NPM_URL points it at another server (tests).
set -euo pipefail
cd "$(git rev-parse --show-toplevel)"

check=false
case "${1:-}" in
  "") ;;
  --check) check=true ;;
  *) echo "usage: scripts/release-pins.sh [--check]" >&2; exit 2 ;;
esac
npm=${GANYMEDE_NPM_URL:-https://registry.npmjs.org}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Whether version $1 is older than $2. A prerelease is older than its own
# release (0.11.0-rc.1 < 0.11.0), which sort -V alone gets backwards.
older() {
  local a=${1%%-*} b=${2%%-*}
  if [[ "$a" == "$b" ]]; then
    [[ "$1" != "$2" && "$1" == *-* && ( "$2" != *-* || "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" == "$1" ) ]]
  else
    [[ "$(printf '%s\n%s\n' "$a" "$b" | sort -V | head -n 1)" == "$a" ]]
  fi
}

# Replaces the one line of file $1 that contains the text $2 with $3, and
# fails unless exactly one line contains it.
replace_line() {
  local file=$1 text=$2 line=$3 n
  n=$(grep -cF -- "$text" "$file" || true)
  if [[ "$n" != 1 ]]; then
    echo "error: expected one line containing '$text' in $file, found $n" >&2
    exit 1
  fi
  if ! $check; then
    TEXT=$text LINE=$line awk 'index($0, ENVIRON["TEXT"]) { print ENVIRON["LINE"]; next } { print }' "$file" > "$tmp/out"
    cat "$tmp/out" > "$file"
  fi
}

# Replaces the text $2 with $3 in the one line of file $1 that contains $2.
replace_in_line() {
  local file=$1 old=$2 new=$3 line
  line=$(grep -F -- "$old" "$file" | head -n 1 || true)
  replace_line "$file" "$old" "${line/"$old"/"$new"}"
}

# cdp-kernel. The pins are all one version; the lowest-first checks
# below fail on any that is newer than npm's latest.
web=apps/web
apps_ci=.github/workflows/apps.yml
cdp_pin=$(sed -n "s/^  CDP_KERNEL_VERSION: .* || '\([^']*\)' }}$/\1/p" .github/workflows/ci.yml)
cdp_web=$(jq -r '.dependencies["@tlockney/cdp-kernel"] // empty' "$web/package.json")
cdp_apps_ci=$(sed -n 's/^      CDP_KERNEL_VERSION: \([0-9][^ ]*\)$/\1/p' "$apps_ci")
cdp_latest=$(curl -fsSL --retry 3 "$npm/@tlockney%2fcdp-kernel/latest" | jq -r .version)
if [[ -z "$cdp_pin" || -z "$cdp_latest" || "$cdp_latest" == null ]]; then
  echo "error: couldn't read the cdp-kernel pin ($cdp_pin) or npm's latest ($cdp_latest)" >&2
  exit 1
fi
if [[ ! "$cdp_web" =~ ^[0-9] || ! "$cdp_apps_ci" =~ ^[0-9] ]]; then
  echo "error: couldn't read the cdp-kernel pins in $web/package.json ($cdp_web) or $apps_ci ($cdp_apps_ci)" >&2
  exit 1
fi
for pin in "$cdp_pin" "$cdp_web" "$cdp_apps_ci"; do
  if older "$cdp_latest" "$pin"; then
    echo "error: npm's latest cdp-kernel $cdp_latest is older than the pin $pin" >&2
    exit 1
  fi
done

# Reports each pin and writes it. Run once with check=true first, so a
# line the replacements can't find stops the run before anything changes.
apply() {
  if [[ "$cdp_latest" == "$cdp_pin" && "$cdp_web" == "$cdp_pin" && "$cdp_apps_ci" == "$cdp_pin" ]]; then
    echo "cdp-kernel $cdp_pin: latest"
  else
    echo "cdp-kernel $cdp_pin -> $cdp_latest"
    v=$cdp_latest
    replace_line .github/workflows/ci.yml "  CDP_KERNEL_VERSION: " \
      "  CDP_KERNEL_VERSION: \${{ github.event_name == 'schedule' && 'latest' || '$v' }}"
    replace_line container/Dockerfile "ARG CDP_KERNEL_VERSION=" "ARG CDP_KERNEL_VERSION=$v"
    replace_in_line docs/architecture.md "cdp-kernel $cdp_pin in the e2e suite" "cdp-kernel $v in the e2e suite"
    replace_in_line docs/development.md "Node 24, cdp-kernel $cdp_pin," "Node 24, cdp-kernel $v,"
    replace_in_line docs/install.md "\"version\": \"$cdp_pin\"" "\"version\": \"$v\""
    replace_line "$apps_ci" "      CDP_KERNEL_VERSION: " "      CDP_KERNEL_VERSION: $v"
    if ! $check; then
      (cd "$web" && npm install --quiet --save-exact --ignore-scripts --no-audit --no-fund "@tlockney/cdp-kernel@$v" > /dev/null)
    fi
  fi
}
if ! $check; then
  check=true
  apply > /dev/null
  check=false
fi
apply
