#!/usr/bin/env bash
# Makes sure the rolling `main-build` prerelease exists (#1191). Two
# workflows publish to it, each its own assets: release.yml's main-build job
# (the CLI archives, the XCFramework and their checksums) and
# apple-main-build.yml (the Mac app). Either may run first, or both at once,
# so neither assumes it creates the tag or the release: both call this, and
# a create that loses the race to the other finds what the other made.
#
#   scripts/ensure-main-build.sh [--move-tag] NOTES_FILE
#
# Creates the `main-build` tag at $GITHUB_SHA if it is missing (at its first
# parent when GitHub refuses a ref at a commit that changes workflow files),
# then the release, with NOTES_FILE as its notes, if that is missing. It never
# edits the notes of a release that exists: the CLI job owns them
# (release.yml). With --move-tag it also moves an existing tag to
# $GITHUB_SHA when GitHub lets the workflow token (it warns when it doesn't).
# The CLI job passes it; the Mac workflow doesn't, because its commit can be
# older than the one the CLI job's tag is at, and the tag follows main.
#
# Needs GH_TOKEN (contents: write), GITHUB_REPOSITORY and GITHUB_SHA; TAG
# defaults to main-build.
set -euo pipefail

move=false
if [[ "${1:-}" == --move-tag ]]; then
  move=true
  shift
fi
notes=${1:?usage: scripts/ensure-main-build.sh [--move-tag] NOTES_FILE}
tag=${TAG:-main-build}
repo=$GITHUB_REPOSITORY

# git/ref/ (singular) matches exactly; git/refs/ also matches prefixes.
tag_exists() { gh api "repos/$repo/git/ref/tags/$tag" > /dev/null 2>&1; }

if tag_exists; then
  if $move; then
    gh api -X PATCH "repos/$repo/git/refs/tags/$tag" -f sha="$GITHUB_SHA" -F force=true > /dev/null ||
      echo "::warning::could not move $tag to $GITHUB_SHA; the assets are still updated"
  fi
elif ! gh api -X POST "repos/$repo/git/refs" -f ref="refs/tags/$tag" -f sha="$GITHUB_SHA" > /dev/null 2>&1; then
  if tag_exists; then
    # The other workflow created it between the check and the create.
    echo "$tag was created meanwhile"
  else
    # The token rule that stops a tag moving across workflow changes can
    # refuse creating it at this commit too: start it at the first parent,
    # and a later run moves it.
    parent=$(gh api "repos/$repo/commits/$GITHUB_SHA" --jq '.parents[0].sha')
    if gh api -X POST "repos/$repo/git/refs" -f ref="refs/tags/$tag" -f sha="$parent" > /dev/null; then
      echo "::warning::created $tag at $parent, not $GITHUB_SHA; the assets are still this build"
    else
      tag_exists # lost the race again: it exists now
      echo "$tag was created meanwhile"
    fi
  fi
fi

if ! gh release view "$tag" --repo "$repo" > /dev/null 2>&1; then
  gh release create "$tag" --repo "$repo" --verify-tag \
    --title "Latest main build" --notes-file "$notes" --prerelease --latest=false ||
    gh release view "$tag" --repo "$repo" > /dev/null # lost the race: it exists now
fi
