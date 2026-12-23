#!/usr/bin/env bash
# Add a release's section, the pull requests merged since the last release,
# to the top of a changelog (#1236). The sections below stay as they are,
# with the "Pick up" lines scripts/release.sh added to them by hand:
# rebuilding the file from history would drop those. A rerun replaces the
# version's section.
#
# The last release's section was written when its branch was cut, so a pull
# request merged after that and before the tag is missing from it, and is
# not "since the last release" either. Those are added to that section
# first, found by their links (v0.24.0 was tagged on a later fix, #1239).
#
#   scripts/prepend-changelog.sh FILE VERSION [git-cliff arguments]
#
# DRY_RUN=true prints both changes and writes nothing. Run it from the
# repository root, where git-cliff finds cliff.toml. git-cliff keeps the
# file's header at the top only while it matches the configured one.
# Needs git-cliff.
set -euo pipefail
if [[ $# -lt 2 ]]; then
  echo "usage: $0 FILE VERSION [git-cliff arguments]" >&2
  exit 2
fi
file=$1
version=$2
shift 2
cliff=(git cliff "$@" --unreleased --tag "v$version")

# Pull requests in the last tag that the changelog has no link to.
missing=
last=$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2> /dev/null || true)
previous=
[[ -z "$last" ]] || previous=$(git describe --tags --abbrev=0 --match 'v[0-9]*' "$last^" 2> /dev/null || true)
if [[ -n "$previous" ]] && grep -qF "## [${last#v}]" "$file"; then
  tagged=$(git cliff "$@" --tag "$last" --strip header "$previous..$last")
  while IFS= read -r line; do
    # With the repository: apps/web/CHANGELOG.md also links ganymede-ui's
    # pull requests, whose numbers overlap. The last link, since a title
    # can hold one too.
    link=$(grep -o '/ganymede/pull/[0-9]*)' <<< "$line" | tail -n 1 || true)
    if [[ -n "$link" ]] && ! grep -qF "$link" "$file"; then
      missing+="$line"$'\n'
    fi
  done <<< "$tagged"
fi
if [[ -n "$missing" ]]; then
  printf '%s: merged before the %s tag but not in its section, adding:\n%s' "$file" "$last" "$missing" >&2
fi

if [[ "${DRY_RUN:-}" == true ]]; then
  "${cliff[@]}" --strip header
  exit 0
fi

if [[ -n "$missing" ]]; then
  MISSING=$missing LAST=${last#v} awk '
    { print }
    index($0, "## [" ENVIRON["LAST"] "]") == 1 { getline; print; printf "%s", ENVIRON["MISSING"] }' "$file" > "$file.new"
  mv "$file.new" "$file"
fi

# A rerun finds the section already there: drop it first, so it is
# prepended once.
awk -v v="$version" '/^## /{skip = index($0, "## [" v "]") == 1} !skip' "$file" > "$file.new"
mv "$file.new" "$file"
"${cliff[@]}" --prepend "$file" > /dev/null
# git-cliff leaves two blank lines before the older section; squeeze
# them (and keep a rerun's file as it was).
cat -s "$file" > "$file.new"
mv "$file.new" "$file"
