#!/usr/bin/env bash
# Lints the steps of the composite actions in .github/actions/ (#1203).
# actionlint reads only workflows: of a composite action it checks the
# inputs workflows pass, not the action's own steps. So this rewrites each
# action.yml as a workflow (its inputs as workflow_call inputs, its steps
# and outputs as one job's), beside a copy of the actions so their calls to
# each other resolve, and runs actionlint on those. That puts shellcheck on
# every `run:` script, for the shell its step names, and checks every
# `${{ }}` expression.
#
# A finding names .github/workflows/<action>.yml, the rewritten workflow,
# and its line there, not action.yml's; actionlint prints the line itself
# below it.
#
# Usage: scripts/lint-composite-actions.sh [actions-dir]
# Needs actionlint (or its path in ACTIONLINT), shellcheck and Mike
# Farah's yq (preinstalled on ubuntu-latest).
set -euo pipefail

cd "$(dirname "$0")/.."
dir=${1:-.github/actions}
actionlint=${ACTIONLINT:-actionlint}
# actionlint skips shell checks silently when shellcheck is missing.
command -v shellcheck > /dev/null || { echo "shellcheck isn't installed" >&2; exit 1; }
# Another yq (Debian's, a jq wrapper) writes JSON and would find no action.
[[ "$(yq --version 2>&1)" == *mikefarah* ]] || { echo "yq isn't Mike Farah's (github.com/mikefarah/yq)" >&2; exit 1; }

# actionlint rejects an empty `outputs:`, so an action without outputs
# gets none.
as_workflow='{
  "on": {"workflow_call": {"inputs": ((.inputs // {}) | map_values({"type": "string"}))}},
  "jobs": {"composite": {
    "runs-on": "ubuntu-latest",
    "outputs": ((.outputs // {}) | map_values(.value)),
    "steps": .runs.steps
  }}
} | del(.jobs.composite.outputs | select(length == 0))'

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
# actionlint resolves `uses: ./.github/actions/<name>` from the repository
# root, which it knows by .git and .github/workflows.
mkdir -p "$tmp/.git" "$tmp/.github/workflows"
cp -R "$dir" "$tmp/.github/actions"
# A composite action has no `secrets` or `vars` context: a caller passes
# them as inputs. A workflow has both, so actionlint wouldn't object. The
# script looks for either name in every `${{ }}` expression. GitHub
# evaluates a step's `if:` as an expression without `${{ }}` too, so an
# `if:` with no `${{` in it is wrapped in one first, for this check only.
# One with `${{` is left as it is: the text around its expression, as in
# `vars.X ${{ true }}`, isn't an expression. YAML aliases are expanded
# before that, so an `if:` given as one is checked too.
#
# The pattern stays inside one expression, which has no `}` before its end
# except in a string literal. It takes a single-quoted literal as one unit,
# so a name inside one, as in hashFiles('secrets.json'), isn't reported.
# Quotes outside an expression, such as an apostrophe in prose, don't count.
# What may precede the name keeps out a property, such as inputs.vars, a
# longer name, such as my-secrets, and a name that opens a literal. What may
# follow it keeps out a longer name too; that is defensive, as no function
# or other context has a name that starts with either. The pattern goes to
# yq in the environment, as it holds quotes.
literal="'[^']*'"
rest="([^}']|$literal)*"
context_pattern="(?i)[\$][{][{](${rest}[^a-zA-Z0-9_.'-])?(secrets|vars)[^a-zA-Z0-9_-]"
# shellcheck disable=SC2016 # yq's expression, not the shell's
find_contexts='explode(.)
  | (.runs.steps[].if | select(tag == "!!str") | select(test("[$][{][{]") | not)) |= "${{ " + . + " }}"
  | [.. | select(tag == "!!str") | select(test(strenv(CONTEXT_PATTERN)))] | length'

found=0
failed=0
for action in "$dir"/*/action.yml "$dir"/*/action.yaml; do
  [[ -f "$action" ]] || continue
  if ! using=$(yq '.runs.using' "$action"); then
    echo "$action: yq can't read it" >&2
    failed=1
    continue
  fi
  case $using in
    composite) ;;
    node[0-9][0-9] | docker) continue ;;
    *)
      echo "$action: unknown runs.using: $using" >&2
      failed=1
      continue
      ;;
  esac
  found=$((found + 1))
  # A workflow's step may leave `shell` out; a composite action's may not.
  no_shell=$(yq '[.runs.steps[] | select(has("run") and (has("shell") | not))] | length' "$action")
  if [[ "$no_shell" != 0 ]]; then
    echo "$action: $no_shell run: step(s) without a shell" >&2
    failed=1
  fi
  contexts=$(CONTEXT_PATTERN=$context_pattern yq "$find_contexts" "$action")
  if [[ "$contexts" != 0 ]]; then
    echo "$action: reads the secrets or vars context, which a composite action doesn't have" >&2
    failed=1
  fi
  yq "$as_workflow" "$action" > "$tmp/.github/workflows/$(basename "$(dirname "$action")").yml"
done
if [[ "$failed" == 0 && "$found" == 0 ]]; then
  echo "no composite action in $dir" >&2
  exit 1
fi
[[ "$found" == 0 ]] || (cd "$tmp" && "$actionlint" -color .github/workflows/*.yml) || failed=1
[[ "$failed" != 0 ]] || echo "$found composite action(s) in $dir: no findings"
exit "$failed"
