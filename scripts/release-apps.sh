#!/usr/bin/env bash
# The apps' part of a release (#1191): the web app's version and the
# release notes of the apps. cargo-release's pre-release hook
# (crates/ganymede-cli/Cargo.toml) runs it with the release's version, so
# the one release commit moves everything to one version:
#
#   apps/web/package.json and package-lock.json   the version (npm version)
#   apps/web/CHANGELOG.md                         this release's section:
#                                                 the pull requests that
#                                                 changed apps/, which the
#                                                 Sparkle appcast shows
#
# The Apple apps take their version from the release (release.yml passes
# it as MARKETING_VERSION), so nothing in apps/apple changes.
#
#   NEW_VERSION=0.24.0 scripts/release-apps.sh         # writes both
#   NEW_VERSION=0.24.0 DRY_RUN=true scripts/release-apps.sh   # prints the notes
#
# The root CHANGELOG.md, for the whole repository, is the release's notes;
# apps/web/CHANGELOG.md keeps the section per version for the apps alone.
# Each release prepends its section to both (scripts/prepend-changelog.sh),
# so the older sections stay as they were, apps/web's from ganymede-ui's
# own releases included. Needs git-cliff and npm.
set -euo pipefail
cd "${WORKSPACE_ROOT:-$(git rev-parse --show-toplevel)}"
version=${NEW_VERSION:?NEW_VERSION is the version being released}
changelog=(scripts/prepend-changelog.sh apps/web/CHANGELOG.md "$version"
  -c apps/web/cliff.toml --include-path 'apps/**')

if [[ "${DRY_RUN:-}" == true ]]; then
  echo "apps/web: would set the version to $version; its CHANGELOG.md section:"
  "${changelog[@]}"
  exit 0
fi

(cd apps/web && npm version "$version" --no-git-tag-version --allow-same-version > /dev/null)
"${changelog[@]}"
echo "apps/web: version $version, CHANGELOG.md section added"
