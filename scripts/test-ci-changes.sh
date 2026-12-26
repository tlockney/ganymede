#!/bin/sh
# Tests scripts/ci-changes.sh and scripts/apps-ci-changes.sh (#418, #457, #737, #841, #1117, #1199): for each
# case, a scratch repository with a base commit and a second commit that
# touches the given paths, then the real script on it as a pull request
# would see it (HEAD^1 is the base), and the five outputs it prints.
#
# Usage: scripts/test-ci-changes.sh
set -eu

script=$(cd "$(dirname "$0")" && pwd)/ci-changes.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT INT TERM
fail=0
n=0

# run_case <name> <event> <expected: code,ffi,deps,macos,workflows> <path>...
run_case() {
  name=$1 event=$2 want=$3
  shift 3
  n=$((n + 1))
  repo=$work/repo$n
  mkdir "$repo"
  (
    cd "$repo"
    git init -q .
    git config user.email t@example.invalid
    git config user.name t
    git config commit.gpgsign false
    echo base > base.txt
    git add -A
    git commit -q -m base
    for p in "$@"; do
      mkdir -p "$(dirname "$p")"
      echo "$n $p" >> "$p"
    done
    git add -A
    git commit -q -m change
  )
  got=$(cd "$repo" && GITHUB_EVENT_NAME=$event "$script" | tr '\n' ' ')
  # Five outputs, in a fixed order, written out for comparison.
  c=${want%%,*}
  rest=${want#*,}
  f=${rest%%,*}
  rest=${rest#*,}
  d=${rest%%,*}
  rest=${rest#*,}
  m=${rest%%,*}
  w=${rest#*,}
  expected="code=$c ffi=$f deps=$d macos=$m workflows=$w "
  if [ "$got" = "$expected" ]; then
    echo "ok   $name"
  else
    echo "FAIL $name: got '$got', want '$expected'"
    fail=1
  fi
}

PR=pull_request
# macos is false on every pull request (#1117); the other events below
# and the push cases give true.
#          name                              event code,ffi,deps,macos,workflows  paths
run_case "docs only"                          $PR false,false,false,false,false docs/guide.md README.md site/index.html examples/a.ipynb spikes/x/main.rs
run_case "docs/reference.md"                  $PR true,false,false,false,false docs/reference.md
run_case "docs/mcp-tools.md"                  $PR true,false,false,false,false docs/mcp-tools.md
run_case "v8-spike workflow"                  $PR false,false,false,false,true .github/workflows/v8-spike.yml
run_case "evals only"                         $PR true,false,false,false,false evals/journal/x.mjs
run_case "plugins only"                       $PR true,false,false,false,false plugins/ganymede-journal/x.json
run_case "plugin skills"                      $PR true,true,false,false,false plugins/ganymede-journal/skills/journal/SKILL.md
run_case "python client"                      $PR true,false,false,false,false clients/python/pyproject.toml clients/python/src/ganymede/a.py clients/python/tests/a.py
run_case "python client README"               $PR false,false,false,false,false clients/python/README.md
run_case "container only"                     $PR true,false,false,false,false container/Dockerfile
run_case "release workflow only"              $PR true,false,false,false,true .github/workflows/release.yml
run_case "dependabot config"                   $PR true,false,false,false,false .github/dependabot.yml
run_case "script no macOS job calls"          $PR true,false,false,false,false scripts/release.sh
run_case "ffi scripts"                        $PR true,true,false,false,false scripts/ffi-smoke.sh scripts/build-xcframework.sh
run_case "cli crate"                          $PR true,false,false,false,false crates/ganymede-cli/src/x.rs
run_case "engine crate"                       $PR true,false,false,false,false crates/ganymede-engine/src/x.rs
run_case "other crate"                        $PR true,true,false,false,false crates/ganymede-core/src/x.rs
run_case "cli Cargo.toml"                     $PR true,false,true,false,false crates/ganymede-cli/Cargo.toml
run_case "Cargo.lock"                         $PR true,true,true,false,false Cargo.lock
run_case "wasm-smoke Cargo.lock"              $PR true,false,true,false,false e2e/wasm-smoke/Cargo.lock
run_case "deny.toml"                          $PR true,true,true,false,false deny.toml
run_case "site/install.sh"                    $PR true,false,false,false,false site/install.sh
run_case "validation"                         $PR true,false,false,false,false validation/x.spec.mjs
run_case "e2e"                                $PR true,false,false,false,false e2e/collab/x.py
run_case "test-workstation.sh"                $PR true,false,false,false,false scripts/test-workstation.sh
run_case "test-install.sh"                    $PR true,false,false,false,false scripts/test-install.sh
run_case "ci.yml"                             $PR true,true,false,false,true .github/workflows/ci.yml
run_case "unknown top-level file"             $PR true,true,false,false,false something.toml
run_case "evals plus a crate"                 $PR true,true,false,false,false evals/x.mjs crates/ganymede-core/src/x.rs
run_case "docs plus evals"                    $PR true,false,false,false,false docs/guide.md evals/x.mjs
run_case "evals plus site/install.sh"         $PR true,false,false,false,false evals/x.mjs site/install.sh
run_case "apps only"                          $PR false,false,false,false,false apps/web/src/a.ts apps/apple/Sources/a.swift apps/web/packages/device/src/a.ts
run_case "apps scheduled workflows"           $PR false,false,false,false,true .github/workflows/apple-main-build.yml .github/workflows/apple-ui-tests.yml .github/workflows/web-e2e-webkit.yml .github/workflows/web-examples.yml
run_case "ensure-main-build.sh and its test"  $PR true,false,false,false,false scripts/ensure-main-build.sh scripts/test-ensure-main-build.sh
run_case "apple-build-number.sh and its test" $PR true,false,false,false,false scripts/apple-build-number.sh scripts/test-apple-build-number.sh
run_case "composite action alone"             $PR false,false,false,false,true .github/actions/ganymede-cli/action.yml
run_case "composite action lint script"       $PR true,false,false,false,true scripts/lint-composite-actions.sh
run_case "composite action lint test"         $PR true,false,false,false,true scripts/test-lint-composite-actions.sh
run_case "pages.yml alone"                    $PR true,false,false,false,true .github/workflows/pages.yml
run_case "apps.yml and its actions"            $PR false,false,false,false,true .github/workflows/apps.yml .github/actions/apple-setup/action.yml
run_case "apps filter script"                 $PR true,false,false,false,false scripts/apps-ci-changes.sh
run_case "ci filter script and its test"      $PR true,false,false,false,false scripts/ci-changes.sh scripts/test-ci-changes.sh
run_case "apps plus a crate"                  $PR true,true,false,false,false apps/web/src/a.ts crates/ganymede-core/src/x.rs
run_case "schedule runs everything"           schedule true,true,true,true,true docs/guide.md
run_case "manual run runs everything"         workflow_dispatch true,true,true,true,true docs/guide.md
run_case "no event runs everything"           "" true,true,true,true,true docs/guide.md

# A push to main diffs against BASE_SHA, or HEAD^1 without it (#458).
n=$((n + 1))
repo=$work/push
mkdir "$repo"
(
  cd "$repo"
  git init -q .
  git config user.email t@example.invalid
  git config user.name t
  git config commit.gpgsign false
  echo base > base.txt
  git add -A
  git commit -q -m base
  mkdir evals
  echo x > evals/x
  git add -A
  git commit -q -m change
)
got=$(cd "$repo" && GITHUB_EVENT_NAME=push "$script" | tr '\n' ' ')
if [ "$got" = "code=true ffi=false deps=false macos=true workflows=false " ]; then
  echo "ok   push without BASE_SHA"
else
  echo "FAIL push without BASE_SHA: got '$got'"
  fail=1
fi
got=$(cd "$repo" && GITHUB_EVENT_NAME=push BASE_SHA=0000000000000000000000000000000000000000 "$script" | tr '\n' ' ')
if [ "$got" = "code=true ffi=true deps=true macos=true workflows=true " ]; then
  echo "ok   push with a new branch's null base"
else
  echo "FAIL push with a new branch's null base: got '$got'"
  fail=1
fi

# scripts/apps-ci-changes.sh (#1187): the same, with its seven outputs.
apps_script=$(cd "$(dirname "$0")" && pwd)/apps-ci-changes.sh

# run_apps_case <name> <event> <expected: web,e2e,macos,macos_cli,device,device_swift,jupyterlab> <path>...
run_apps_case() {
  name=$1 event=$2 want=$3
  shift 3
  n=$((n + 1))
  repo=$work/apps$n
  mkdir "$repo"
  (
    cd "$repo"
    git init -q .
    git config user.email t@example.invalid
    git config user.name t
    git config commit.gpgsign false
    echo base > base.txt
    git add -A
    git commit -q -m base
    for p in "$@"; do
      mkdir -p "$(dirname "$p")"
      echo "$n $p" >> "$p"
    done
    git add -A
    git commit -q -m change
  )
  got=$(cd "$repo" && GITHUB_EVENT_NAME=$event "$apps_script" | tr '\n' ' ')
  # Seven outputs, in a fixed order.
  w=${want%%,*}
  rest=${want#*,}
  e=${rest%%,*}
  rest=${rest#*,}
  m=${rest%%,*}
  rest=${rest#*,}
  mc=${rest%%,*}
  rest=${rest#*,}
  d=${rest%%,*}
  rest=${rest#*,}
  ds=${rest%%,*}
  j=${rest#*,}
  expected="web=$w e2e=$e macos=$m macos_cli=$mc device=$d device_swift=$ds jupyterlab=$j "
  if [ "$got" = "$expected" ]; then
    echo "ok   apps: $name"
  else
    echo "FAIL apps: $name: got '$got', want '$expected'"
    fail=1
  fi
}

#            name                                event web,e2e,macos,macos_cli,device,device_swift,jupyterlab  paths
run_apps_case "docs only"                         $PR false,false,false,false,false,false,false docs/guide.md README.md site/index.html examples/a.ipynb evals/x.mjs container/Dockerfile e2e/collab/x.py
run_apps_case "python client"                     $PR false,false,false,false,false,false,false clients/python/pyproject.toml clients/python/src/ganymede/a.py
run_apps_case "other crate-free root files"       $PR false,false,false,false,false,false,false scripts/release.sh .github/workflows/ci.yml CHANGELOG.md
run_apps_case "web source"                        $PR true,true,true,false,false,false,false apps/web/src/a.ts
run_apps_case "web e2e spec: no macOS"            $PR true,true,false,false,false,false,false apps/web/e2e/a.spec.ts
run_apps_case "web playwright config"             $PR true,true,false,false,false,false,false apps/web/playwright.config.ts
run_apps_case "web docs and Markdown"             $PR true,false,false,false,false,false,false apps/web/docs/apps.md apps/web/README.md apps/web/packages/device/docs/protocol.md
run_apps_case "jupyterlab extension: no macOS"    $PR true,false,false,false,false,false,true apps/web/packages/jupyterlab-device/src/a.ts
run_apps_case "jupyterlab extension docs: web only" $PR true,false,false,false,false,false,false apps/web/packages/jupyterlab-device/README.md
run_apps_case "example kernels script: web only"      $PR true,false,false,false,false,false,false apps/web/scripts/examples-kernels.mjs
run_apps_case "testflight notes: web only"        $PR true,false,false,false,false,false,false apps/web/scripts/testflight-notes.mjs apps/web/scripts/testflight-notes.test.mjs
run_apps_case "device tests"                      $PR true,false,false,false,true,false,false apps/web/packages/device/test/a.test.ts
run_apps_case "device reference"                  $PR true,true,true,false,true,false,false apps/web/packages/device/docs/reference.md
run_apps_case "device sources"                    $PR true,true,true,false,true,false,true apps/web/packages/device/src/a.ts
run_apps_case "device Swift tests: no macOS"      $PR true,false,false,false,false,true,false apps/web/packages/device/swift/Tests/a.swift
run_apps_case "device Swift sources"              $PR true,false,true,false,false,true,false apps/web/packages/device/swift/Sources/a.swift
run_apps_case "examples sources"                  $PR true,true,true,false,false,false,false apps/web/examples/src/a.md
run_apps_case "apple only: no e2e"                $PR true,false,true,false,false,false,false apps/apple/Sources/a.swift apps/apple/project.yml
run_apps_case "apple README"                      $PR true,false,false,false,false,false,false apps/apple/README.md
run_apps_case "ganymede-ffi crate"                $PR false,true,true,false,false,false,true crates/ganymede-ffi/src/lib.rs
run_apps_case "other ffi crate"                   $PR false,true,true,false,false,false,true crates/ganymede-server/src/x.rs
run_apps_case "cli crate: macOS app only"          $PR false,true,false,true,false,false,true crates/ganymede-cli/src/x.rs
run_apps_case "engine crate: macOS app only"       $PR false,true,false,true,false,false,true crates/ganymede-engine/src/x.rs
run_apps_case "Cargo.lock"                        $PR false,true,true,false,false,false,true Cargo.lock
run_apps_case "Cargo.toml"                        $PR false,true,true,false,false,false,true Cargo.toml
run_apps_case "journal skills"                    $PR true,true,true,false,false,false,true plugins/ganymede-journal/skills/journal/SKILL.md
run_apps_case "other plugin files"                $PR false,false,false,false,false,false,false plugins/ganymede-journal/plugin.json
run_apps_case "build-xcframework.sh"              $PR false,false,true,false,false,false,false scripts/build-xcframework.sh
run_apps_case "apps.yml runs everything"          $PR true,true,true,true,true,true,true .github/workflows/apps.yml
run_apps_case "apple-setup runs everything"       $PR true,true,true,true,true,true,true .github/actions/apple-setup/action.yml
run_apps_case "filter script runs everything"     $PR true,true,true,true,true,true,true scripts/apps-ci-changes.sh
run_apps_case "scheduled and main-build workflows" $PR false,false,false,false,false,false,false .github/workflows/apple-main-build.yml .github/workflows/apple-ui-tests.yml .github/workflows/web-e2e-webkit.yml .github/workflows/web-examples.yml .github/workflows/web-windows-keyboard-layouts.yml
run_apps_case "another platform's folder"         $PR false,false,false,false,false,false,false apps/android/app/build.gradle apps/linux/x.rs
run_apps_case "web plus apple"                    $PR true,true,true,false,false,false,false apps/web/src/a.ts apps/apple/Sources/a.swift
run_apps_case "docs plus a crate"                 $PR false,true,true,false,false,false,true docs/guide.md crates/ganymede-core/src/x.rs
run_apps_case "schedule runs everything"          schedule true,true,true,true,true,true,true docs/guide.md
run_apps_case "manual run runs everything"        workflow_dispatch true,true,true,true,true,true,true docs/guide.md
run_apps_case "no event runs everything"         "" true,true,true,true,true,true,true docs/guide.md

# package.json counts as release metadata when only "version" changes.
n=$((n + 1))
repo=$work/appspkg
mkdir -p "$repo/apps/web"
(
  cd "$repo"
  git init -q .
  git config user.email t@example.invalid
  git config user.name t
  git config commit.gpgsign false
  printf '{\n  "name": "x",\n  "version": "1.0.0",\n  "type": "module"\n}\n' > apps/web/package.json
  git add -A
  git commit -q -m base
  sed -i.bak 's/1.0.0/1.0.1/' apps/web/package.json
  rm apps/web/package.json.bak
  git add -A
  git commit -q -m bump
)
got=$(cd "$repo" && GITHUB_EVENT_NAME=pull_request "$apps_script" | tr '\n' ' ')
if [ "$got" = "web=true e2e=false macos=false macos_cli=false device=false device_swift=false jupyterlab=false " ]; then
  echo "ok   apps: package.json version bump"
else
  echo "FAIL apps: package.json version bump: got '$got'"
  fail=1
fi
(
  cd "$repo"
  sed -i.bak 's/"module"/"commonjs"/' apps/web/package.json
  rm apps/web/package.json.bak
  git add -A
  git commit -q -m dep
)
got=$(cd "$repo" && GITHUB_EVENT_NAME=pull_request "$apps_script" | tr '\n' ' ')
if [ "$got" = "web=true e2e=true macos=true macos_cli=false device=true device_swift=false jupyterlab=true " ]; then
  echo "ok   apps: package.json change"
else
  echo "FAIL apps: package.json change: got '$got'"
  fail=1
fi

# apple-main-build.yml diffs a push against BASE_SHA, github.event.before,
# which can be several commits back: a CLI change two commits ago still
# counts, the bundled CLI being part of the Mac app (#1191).
repo=$work/appsbase
mkdir "$repo"
(
  cd "$repo"
  git init -q .
  git config user.email t@example.invalid
  git config user.name t
  git config commit.gpgsign false
  echo base > base.txt
  git add -A
  git commit -q -m base
  mkdir -p crates/ganymede-cli/src
  echo x > crates/ganymede-cli/src/x.rs
  git add -A
  git commit -q -m cli
  echo y > y.txt
  git add -A
  git commit -q -m docs
)
base_sha=$(cd "$repo" && git rev-parse HEAD~2)
got=$(cd "$repo" && GITHUB_EVENT_NAME=push BASE_SHA=$base_sha "$apps_script" | tr '\n' ' ')
if [ "$got" = "web=false e2e=true macos=false macos_cli=true device=false device_swift=false jupyterlab=true " ]; then
  echo "ok   apps: push diffs against BASE_SHA, not HEAD^1"
else
  echo "FAIL apps: push diffs against BASE_SHA: got '$got'"
  fail=1
fi

# A push to main diffs against BASE_SHA, or HEAD^1 without it; an unknown
# base runs everything.
repo=$work/appspush
mkdir "$repo"
(
  cd "$repo"
  git init -q .
  git config user.email t@example.invalid
  git config user.name t
  git config commit.gpgsign false
  echo base > base.txt
  git add -A
  git commit -q -m base
  mkdir -p apps/apple
  echo x > apps/apple/x.swift
  git add -A
  git commit -q -m change
)
got=$(cd "$repo" && GITHUB_EVENT_NAME=push "$apps_script" | tr '\n' ' ')
if [ "$got" = "web=true e2e=false macos=true macos_cli=false device=false device_swift=false jupyterlab=false " ]; then
  echo "ok   apps: push without BASE_SHA"
else
  echo "FAIL apps: push without BASE_SHA: got '$got'"
  fail=1
fi
got=$(cd "$repo" && GITHUB_EVENT_NAME=push BASE_SHA=0000000000000000000000000000000000000000 "$apps_script" | tr '\n' ' ')
if [ "$got" = "web=true e2e=true macos=true macos_cli=true device=true device_swift=true jupyterlab=true " ]; then
  echo "ok   apps: push with a new branch's null base"
else
  echo "FAIL apps: push with a new branch's null base: got '$got'"
  fail=1
fi

[ "$fail" = 0 ] || exit 1
echo "all passed"
