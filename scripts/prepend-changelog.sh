#!/usr/bin/env bash
# Add a release's section, the pull requests merged since the last release,
# to the top of a changelog (#1236). The sections below stay as they are,
# with the "Pick up" lines scripts/release.sh added to them by hand:
# rebuilding the file from history would drop those. A rerun replaces the
# version's section.
#
#   scripts/prepend-changelog.sh FILE VERSION [git-cliff arguments]
#
# DRY_RUN=true prints the new section and writes nothing. Run it from the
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

if [[ "${DRY_RUN:-}" == true ]]; then
  "${cliff[@]}" --strip header
  exit 0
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
