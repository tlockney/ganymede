#!/usr/bin/env bash
# Tests scripts/lint-composite-actions.sh against actions made here: a
# clean one passes, and each kind of mistake fails with its own message.
# Needs what that script needs.
set -euo pipefail

cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
failed=0

# check <name> <expected text, or empty for a pass> [file name], the
# action on stdin. It lies beside a good action unless the name starts
# with "only-", so a skipped file can't pass as "no composite action".
# Output holding the text in UNEXPECTED, when that is set, fails too.
check() {
  local dir="$tmp/$1" status=0 output
  mkdir -p "$dir/a"
  cat > "$dir/a/${3:-action.yml}"
  if [[ "$1" != only-* ]]; then
    mkdir -p "$dir/good"
    cat > "$dir/good/action.yml" << 'YML'
name: Good
description: A good action.
runs:
  using: composite
  steps:
    - shell: bash
      run: echo good
YML
  fi
  output=$(scripts/lint-composite-actions.sh "$dir" 2>&1) || status=$?
  if { [[ -z "$2" && "$status" == 0 ]] || [[ -n "$2" && "$status" != 0 && "$output" == *"$2"* ]]; } \
    && [[ -z "${UNEXPECTED:-}" || "$output" != *"$UNEXPECTED"* ]]; then
    echo "ok: $1"
  else
    printf 'FAIL: %s (exit %s, expected %s)\n%s\n' "$1" "$status" "${2:-a pass}" "$output"
    failed=1
  fi
}

check clean '' << 'YML'
name: Clean
inputs:
  who:
    default: ''
outputs:
  path:
    value: ${{ steps.out.outputs.path }}
runs:
  using: composite
  steps:
    - id: out
      shell: bash
      env:
        WHO: ${{ inputs.who }}
      run: echo "path=$WHO" >> "$GITHUB_OUTPUT"
    - uses: ./.github/actions/good
YML

check no-inputs-or-outputs '' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      run: echo hello
YML

check unquoted-variable SC2086 << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      run: echo $HOME
YML

# `[[` is fine in bash, so this fails only if sh reaches shellcheck.
check bash-in-sh SC3010 << 'YML'
runs:
  using: composite
  steps:
    - shell: sh
      run: |
        if [[ -n "$HOME" ]]; then echo home; fi
YML

check undeclared-input 'property "whom" is not defined' << 'YML'
inputs:
  who:
    default: ''
runs:
  using: composite
  steps:
    - shell: bash
      env:
        WHO: ${{ inputs.whom }}
      run: echo "$WHO"
YML

check unknown-step-in-output 'property "gone" is not defined' << 'YML'
outputs:
  path:
    value: ${{ steps.gone.outputs.path }}
runs:
  using: composite
  steps:
    - shell: bash
      run: echo hello
YML

check no-shell 'without a shell' << 'YML'
runs:
  using: composite
  steps:
    - run: echo hello
YML

# The action calls itself, by the path it has in a repository.
check wrong-input-to-another-action 'input "whom" is not defined in action' << 'YML'
name: A
inputs:
  who:
    default: ''
runs:
  using: composite
  steps:
    - uses: ./.github/actions/a
      with:
        whom: me
YML

check another-kind-is-skipped '' << 'YML'
runs:
  using: node24
  main: index.js
YML

check docker-is-skipped '' << 'YML'
runs:
  using: docker
  image: Dockerfile
YML

check yaml-extension SC2086 action.yaml << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      run: echo $HOME
YML

check secrets-context 'reads the secrets or vars context' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      env:
        TOKEN: ${{ secrets.TOKEN }}
      run: echo "${#TOKEN}"
YML

check secrets-after-a-brace 'reads the secrets or vars context' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      env:
        TOKEN: ${{ format('Bearer {0}', secrets.TOKEN) }}
      run: echo "${#TOKEN}"
YML

check secrets-uppercase 'reads the secrets or vars context' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      env:
        TOKEN: ${{ SECRETS.TOKEN }}
      run: echo "${#TOKEN}"
YML

check vars-context 'reads the secrets or vars context' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      env:
        TOKEN: ${{ vars.TOKEN }}
      run: echo "${#TOKEN}"
YML

check vars-in-a-bare-if 'reads the secrets or vars context' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      if: vars.FOO == 'x'
      run: echo hello
YML

check secrets-in-a-bare-if 'context "secrets" is not allowed here' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      if: secrets.FOO == 'x'
      run: echo hello
YML

check whole-secrets-context 'reads the secrets or vars context' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      env:
        ALL: ${{ toJSON(secrets) }}
      run: echo "${#ALL}"
YML

check vars-index-in-a-bare-if 'reads the secrets or vars context' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      if: vars['FOO'] == 'x'
      run: echo hello
YML

check whole-vars-in-a-bare-if 'reads the secrets or vars context' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      if: toJSON(vars) != ''
      run: echo hello
YML

check vars-index 'reads the secrets or vars context' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      env:
        TOKEN: ${{ vars['TOKEN'] }}
      run: echo "${#TOKEN}"
YML

# The anchor's own `vars.X` isn't an expression, so only the `if:` that
# repeats it can be what is reported.
check vars-in-an-aliased-if 'reads the secrets or vars context' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      env:
        CONDITION: &condition vars.X
      if: *condition
      run: echo hello
YML

# GitHub reads this `if:` as text around an expression, so `vars.X` is only
# text: actionlint objects to the condition, and the script adds nothing.
UNEXPECTED='reads the secrets or vars context' check text-around-an-expression-in-an-if 'is always evaluated to true' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      if: vars.X ${{ true }}
      run: echo hello
YML

# actionlint objects to a constant condition; this shows that the wrapping
# of a bare `if:` leaves a boolean one alone.
check boolean-if 'constant expression "true"' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      if: true
      run: echo hello
YML

check vars-without-spaces 'reads the secrets or vars context' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      env:
        TOKEN: ${{vars.TOKEN}}
      run: echo "${#TOKEN}"
YML

check name-in-a-literal '' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      env:
        TOKEN: ${{ hashFiles('secrets.json') }}
      run: echo "${#TOKEN}"
YML

check name-mid-literal '' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      env:
        MESSAGE: ${{ contains(github.actor, 'no secrets here') }}
      run: echo "$MESSAGE"
YML

check name-after-an-expression '' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      env:
        MESSAGE: ${{ github.actor }} has no secrets here
      run: echo "$MESSAGE"
YML

check name-in-a-literal-in-a-bare-if '' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      if: hashFiles('secrets.json') != ''
      run: echo hello
YML

check secrets-after-a-literal 'reads the secrets or vars context' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      env:
        TOKEN: ${{ format('secrets.{0}', secrets.TOKEN) }}
      run: echo "${#TOKEN}"
YML

check secrets-after-an-escaped-quote 'reads the secrets or vars context' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      env:
        TOKEN: ${{ format('it''s {0}', secrets.TOKEN) }}
      run: echo "${#TOKEN}"
YML

check secrets-between-apostrophes 'reads the secrets or vars context' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      env:
        TOKEN: don't ${{ secrets.TOKEN }} won't
      run: echo "${#TOKEN}"
YML

check secrets-after-braces-in-a-literal 'reads the secrets or vars context' << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      env:
        TOKEN: ${{ format('}}{0}', secrets.TOKEN) }}
      run: echo "${#TOKEN}"
YML

check inputs-named-like-them '' << 'YML'
inputs:
  secrets:
    default: ''
  secrets-file:
    default: ''
  my-secrets:
    default: ''
  my_secrets:
    default: ''
  mysecrets:
    default: ''
  s3secrets:
    default: ''
  vars:
    default: ''
runs:
  using: composite
  steps:
    - shell: bash
      env:
        TOKEN: ${{ inputs.secrets || inputs.secrets-file || inputs.my-secrets || inputs.my_secrets || inputs.mysecrets || inputs.s3secrets || inputs.vars || hashFiles('secrets-file', 'secrets/x') }}
      run: echo "${#TOKEN}"
YML

check broken-yaml "yq can't read it" << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
     run: echo hello
YML

check misspelled-using 'unknown runs.using: compsite' << 'YML'
runs:
  using: compsite
  steps:
    - shell: bash
      run: echo hello
YML

check unknown-node 'unknown runs.using: node2O' << 'YML'
runs:
  using: node2O
  main: index.js
YML

check only-another-kind 'no composite action' << 'YML'
runs:
  using: node24
  main: index.js
YML

# Another yq, first on PATH, is refused.
mkdir "$tmp/bin"
printf '#!/bin/sh\necho yq 3.4.3\n' > "$tmp/bin/yq"
chmod +x "$tmp/bin/yq"
PATH="$tmp/bin:$PATH" check another-yq "isn't Mike Farah's" << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      run: echo hello
YML

# Without shellcheck, actionlint would skip the shell checks and pass.
mkdir "$tmp/no-shellcheck"
for tool in bash cat dirname mkdir; do ln -s "$(command -v "$tool")" "$tmp/no-shellcheck/$tool"; done
PATH="$tmp/no-shellcheck" check missing-shellcheck "shellcheck isn't installed" << 'YML'
runs:
  using: composite
  steps:
    - shell: bash
      run: echo hello
YML

exit "$failed"
