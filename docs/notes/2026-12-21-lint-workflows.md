## 2026-12-21, Lint workflow files in PR CI (#1199)

`ci.yml` has an `actionlint` job that lints every workflow with actionlint 1.7.12, with shellcheck on their `run:` scripts. For composite actions it checks only the inputs workflows pass them; actionlint doesn't lint a composite action's own steps or their shell. `scripts/ci-changes.sh` prints a fifth output, `workflows`, true when a change touches `.github/workflows/*` or `.github/actions/*` (every file there, `apps.yml`, `v8-spike.yml` and the `apple-*` and `web-*` workflows included). A pull request runs the job only then; the schedule, manual runs and any event the script can't diff (unknown event, unreadable base) print `workflows=true`, so the weekly run lints everything. The job is in `report`'s `needs`. `actionlint` isn't a required check yet, so a red run doesn't block a merge on its own; adding it to the `main` ruleset is safe, since a run skipped by its `if` counts as passing. `scripts/test-ci-changes.sh` checks the new output in every case, with new cases for a composite action alone and for `pages.yml` alone.

**Why.** The workflows moved from ganymede-ui (#1191) run on a schedule, by hand or on a push to `main`, never on a pull request, and `ci-changes.sh` counts `apple-*.yml` and `web-*.yml` as not code. A typo in one showed up only after the merge. `ci.yml` and `release.yml` do run on pull requests, but nothing linted their expressions or shell either.

**Why a downloaded binary, not an action.** A third-party action runs with the job's token and could be moved under a tag; this one would also be one more thing for Dependabot to bump. The job downloads the release tarball, checks it against the sha256 from the release's checksums file, and runs it with `contents: read` and no credentials persisted. Bumping the version is a change to two `env` values in the job. shellcheck comes with `ubuntu-latest` (the `install-script` job relies on it too), and the job runs `shellcheck --version` first, because actionlint skips the shell checks without it and says nothing.

**Existing findings, fixed first.** On `main`, actionlint with shellcheck reported three:

- `release.yml`: `build= release=false` is SC1007; now `build='' release=false`.
- `ci.yml`, "Plugin sets no version", and `v8-spike.yml`, "Report": SC2016, the single-quoted `node -e '...'` scripts, which are JavaScript with template literals on purpose. Each script starts with `# shellcheck disable=SC2016` and the reason.

`actionlint` on the whole repository now prints nothing and exits 0. New in CI, so the pull request says why.
