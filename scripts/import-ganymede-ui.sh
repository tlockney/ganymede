#!/usr/bin/env bash
# Rewrites tlockney/ganymede-ui's history into this repository's layout
# (#1184, part of #1183) and prints the rewritten head:
#
# - apple/ goes to apps/apple/, everything else to apps/web/.
# - A bare `#N` in a commit message becomes `ganymede-ui#N`, which GitHub
#   doesn't link, so the imported messages neither mention nor close this
#   repository's issues and pull requests.
#
#   scripts/import-ganymede-ui.sh <dir> [<ganymede-ui commit>]
#
# The first import merged the result with
#
#   git fetch --no-tags <dir> main
#   git merge --no-ff --allow-unrelated-histories FETCH_HEAD
#
# The rewrite is deterministic for the same git and git-filter-repo (the
# first import used git 2.43, which drops commit signatures), so a re-run
# on a newer ganymede-ui main gives the same commits plus the new ones.
# Merge a re-run WITHOUT --allow-unrelated-histories: if the tools gave
# different commits, git then refuses instead of importing the history
# twice. Removed once ganymede-ui is archived.
set -euo pipefail
dir=${1:?usage: scripts/import-ganymede-ui.sh <dir> [<ganymede-ui commit>]}
ref=${2:-main}
if [[ -e "$dir" ]]; then
  echo "error: $dir exists" >&2
  exit 1
fi
git init -q "$dir"
cd "$dir"
git fetch -q --no-tags https://github.com/tlockney/ganymede-ui.git main
if [[ "$ref" != main ]]; then
  # A commit main lacks (a branch's) is fetched by its full SHA.
  git cat-file -e "$ref^{commit}" 2> /dev/null ||
    git fetch -q --no-tags https://github.com/tlockney/ganymede-ui.git "$ref"
  git checkout -q -B main "$ref"
else
  git checkout -q -B main FETCH_HEAD
fi
git filter-repo --force --refs main --filename-callback '
if filename.startswith(b"apple/"):
    return b"apps/" + filename
return b"apps/web/" + filename' --message-callback '
import re
return re.sub(rb"(?<![\w/#-])#(\d+)", rb"ganymede-ui#\1", message)' > /dev/null
git rev-parse HEAD
