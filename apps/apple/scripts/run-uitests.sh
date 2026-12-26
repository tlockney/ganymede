#!/usr/bin/env bash
# Runs Ganymede XCUITests on macOS and iPad/iPhone Simulators (#919).
#
# Starts an isolated `ganymede serve` instance outside the test runner's
# sandbox for connected-machine tests (`TEST_RUNNER_UITEST_REMOTE_*`) on macOS
# and iOS Simulators, and stops and starts it again when a test asks
# (`TEST_RUNNER_UITEST_SERVER_CONTROL_URL`, #1199): the runner's sandbox
# can't run a server of its own.
set -euo pipefail

repo=$(cd "$(dirname "$0")/../.." && pwd)
apple="$repo/apple"
project="$apple/Ganymede.xcodeproj"
derived=${DERIVED_DATA:-"$apple/build/DerivedData"}
platform=${1:-all}
result_dir=${UITEST_RESULT_DIR:-"$apple/build/uitest-results"}

usage() {
  cat <<'EOF'
Usage: apps/apple/scripts/run-uitests.sh [all|macos|ipad|iphone|ios]

Environment:
  DERIVED_DATA       Xcode DerivedData path (default: apps/apple/build/DerivedData)
  UITEST_RESULT_DIR  Directory for .xcresult bundles (default: apps/apple/build/uitest-results)
  UITEST_GAN_CLI     Path to ganymede CLI for test servers
  IPAD_UDID          Specific iPad Simulator UDID (default: newest iPad Pro)
  IPHONE_UDID        Specific iPhone Simulator UDID (default: newest iPhone Pro)
  UITEST_ONLY        Space- or comma-separated tests to run, as xcodebuild's
                     -only-testing takes them without the target, e.g.
                     "MacWorkspaceUITests MacFilesSidebarUITests/testX".
                     Names that aren't in a platform's target are skipped
                     there; if none are, that platform is skipped.
  UITEST_ITERATIONS  Run the tests this many times, 1-99 (default: 1); a run
                     fails if any iteration fails.
EOF
}

case "$platform" in
  all|macos|ios|ipad|iphone) ;;
  -h|--help) usage; exit 0 ;;
  *) usage >&2; exit 2 ;;
esac

iterations=${UITEST_ITERATIONS:-1}
# Comes from a workflow_dispatch input: accept only a small number.
if ! [[ "$iterations" =~ ^[1-9][0-9]?$ ]]; then
  echo "error: UITEST_ITERATIONS must be 1-99: $iterations" >&2
  exit 2
fi
repeat=()
if [ "$iterations" -gt 1 ]; then
  repeat=(-test-iterations "$iterations")
fi

mkdir -p "$derived" "$result_dir"

xc_common=(
  -project "$project"
  -derivedDataPath "$derived"
  -skipPackagePluginValidation
  -onlyUsePackageVersionsFromResolvedFile
  CODE_SIGN_IDENTITY=-
  CODE_SIGN_STYLE=Manual
  DEVELOPMENT_TEAM=
)

# -only-testing arguments for one UI test target, from UITEST_ONLY. A Mac
# target gets the names starting with "Mac" or "Screenshot", an iOS target
# the ones starting with "IOS" or "Screenshot".
only_args() {
  local target=$1 prefix=$2 name
  only=()
  [ -n "${UITEST_ONLY:-}" ] || return 0
  for name in ${UITEST_ONLY//,/ }; do
    case "$name" in
      "$prefix"*|Screenshot*) only+=("-only-testing:$target/$name") ;;
    esac
  done
}

pick_device() {
  local regex=$1
  xcrun simctl list -j devices available | python3 -c '
import json, re, sys
devs = json.load(sys.stdin)["devices"]
found = [d for r, ds in devs.items() if "iOS" in r for d in ds if re.search(sys.argv[1], d["name"])]
found.sort(key=lambda d: [int(x) for x in re.findall(r"\d+", d["name"])])
if not found:
    sys.exit(f"no available simulator matching {sys.argv[1]!r}")
print(found[-1]["udid"])' "$regex"
}

find_cli() {
  if [ -n "${UITEST_GAN_CLI:-}" ] && [ -x "${UITEST_GAN_CLI}" ]; then
    python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$UITEST_GAN_CLI"
    return
  fi
  for c in \
    "$derived/Build/Products/Debug/Ganymede.app/Contents/Helpers/ganymede" \
    "$apple/build/cli/ganymede" \
    "$(command -v ganymede 2>/dev/null || true)" \
    "$HOME/.local/bin/ganymede"; do
    if [ -n "$c" ] && [ -x "$c" ]; then
      python3 -c 'import os, sys; print(os.path.realpath(sys.argv[1]))' "$c"
      return
    fi
  done
  echo "error: could not locate ganymede CLI (set UITEST_GAN_CLI or run apps/apple/scripts/bootstrap.sh)" >&2
  exit 1
}

remote_tmp=""
server_pid=""
sampler_pid=""
gateway_machine_pid=""
stock_pid=""
control_pid=""
listener_pid=""
control_dir=""
cleanup() {
  for pid in "$listener_pid" "$control_pid" "$gateway_machine_pid" "$stock_pid"; do
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      kill "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
    fi
  done
  # A server the control loop started again isn't this shell's child.
  if [ -n "$control_dir" ] && [ -f "$control_dir/server.pid" ]; then
    server_pid=$(cat "$control_dir/server.pid")
  fi
  if [ -n "$sampler_pid" ] && kill -0 "$sampler_pid" 2>/dev/null; then
    kill "$sampler_pid" 2>/dev/null || true
    wait "$sampler_pid" 2>/dev/null || true
  fi
  if [ -n "$server_pid" ] && kill -0 "$server_pid" 2>/dev/null; then
    kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  if [ -n "$remote_tmp" ] && [ -d "$remote_tmp" ]; then
    rm -rf "$remote_tmp"
  fi
}
trap cleanup EXIT

start_remote_server() {
  server_cli=$(find_cli)
  remote_tmp=$(mktemp -d "${TMPDIR:-/tmp}/ganymede-ios-uitest-server.XXXXXX")
  mkdir -p "$remote_tmp/root" "$remote_tmp/runtime" "$remote_tmp/data" "$remote_tmp/config"
  server_token="ios-uitest-$(python3 -c 'import uuid; print(uuid.uuid4().hex)')"

  serve_on 0
  export TEST_RUNNER_UITEST_REMOTE_URL="$server_url"
  export TEST_RUNNER_UITEST_REMOTE_TOKEN="$server_token"
  export TEST_RUNNER_UITEST_REMOTE_ROOT="$remote_tmp/root"
}

# Starts the test server on `port` (0 for any) and waits for its info file.
# Sets server_pid and server_url; returns non-zero if it didn't start. It
# serves MCP so a test can write as an agent and make a journal (#1199).
serve_on() {
  local port=$1
  JUPYTER_RUNTIME_DIR="$remote_tmp/runtime" \
  JUPYTER_DATA_DIR="$remote_tmp/data" \
  JUPYTER_PATH="${JUPYTER_PATH:+$JUPYTER_PATH:}$HOME/Library/Jupyter" \
  GANYMEDE_DATA_DIR="$remote_tmp/data" \
  GANYMEDE_CONFIG_DIR="$remote_tmp/config" \
    "$server_cli" serve --ip 127.0.0.1 --port "$port" --root-dir "$remote_tmp/root" \
    --token "$server_token" --notary-dir "$remote_tmp/data/notary" --mcp --quiet &
  server_pid=$!

  server_url=$(python3 - "$remote_tmp/runtime/jpserver-${server_pid}.json" "$server_pid" <<'PY'
import json, os, sys, time
info_path, pid = sys.argv[1], int(sys.argv[2])
deadline = time.time() + 15
while time.time() < deadline:
    if os.path.exists(info_path):
        with open(info_path) as f:
            data = json.load(f)
        if data.get("port"):
            print(f"http://127.0.0.1:{data['port']}")
            sys.exit(0)
    try:
        os.kill(pid, 0)
    except OSError:
        sys.exit("ganymede serve exited unexpectedly")
    time.sleep(0.05)
sys.exit("timed out waiting for ganymede serve info file")
PY
  )
}

# A second machine for #1199, whose kernels run on a remote that doesn't
# answer: a `ganymede serve` with `--gateway-url` at a port nothing listens
# on (`TEST_RUNNER_UITEST_GATEWAY_MACHINE_*`).
start_gateway_machine() {
  local dir="$remote_tmp/gateway-machine"
  mkdir -p "$dir/root" "$dir/runtime" "$dir/data" "$dir/config"
  local nowhere
  nowhere=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
  local token="gateway-uitest-$(python3 -c 'import uuid; print(uuid.uuid4().hex)')"
  JUPYTER_RUNTIME_DIR="$dir/runtime" \
  JUPYTER_DATA_DIR="$dir/data" \
  GANYMEDE_DATA_DIR="$dir/data" \
  GANYMEDE_CONFIG_DIR="$dir/config" \
    "$server_cli" serve --ip 127.0.0.1 --port 0 --root-dir "$dir/root" \
    --token "$token" --notary-dir "$dir/data/notary" \
    --gateway-url "http://127.0.0.1:$nowhere" --quiet >"$dir/server.log" 2>&1 &
  gateway_machine_pid=$!
  local url
  url=$(python3 - "$dir/runtime/jpserver-${gateway_machine_pid}.json" <<'PY'
import json, os, sys, time
deadline = time.time() + 15
while time.time() < deadline:
    try:
        with open(sys.argv[1]) as f:
            info = json.load(f)
        print(f"http://127.0.0.1:{info['port']}")
        sys.exit(0)
    except (OSError, ValueError, KeyError):
        time.sleep(0.1)
sys.exit(1)
PY
  ) || { echo "==> The gateway test machine didn't start; its tests skip"; return 0; }
  export TEST_RUNNER_UITEST_GATEWAY_MACHINE_URL="$url"
  export TEST_RUNNER_UITEST_GATEWAY_MACHINE_TOKEN="$token"
  export TEST_RUNNER_UITEST_GATEWAY_MACHINE_GATEWAY="http://127.0.0.1:$nowhere"
}

# A stock `jupyter server` for #1199's checks of a machine that isn't
# Ganymede (`TEST_RUNNER_UITEST_STOCK_JUPYTER_*`), when `jupyter server` is
# installed; its tests skip otherwise.
start_stock_jupyter() {
  command -v jupyter >/dev/null 2>&1 || return 0
  jupyter server --version >/dev/null 2>&1 || return 0
  local dir="$remote_tmp/stock-jupyter"
  mkdir -p "$dir/root" "$dir/runtime" "$dir/config" "$dir/data"
  local port
  port=$(python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
  local token="stock-uitest-$(python3 -c 'import uuid; print(uuid.uuid4().hex)')"
  JUPYTER_CONFIG_DIR="$dir/config" \
  JUPYTER_RUNTIME_DIR="$dir/runtime" \
  JUPYTER_DATA_DIR="$dir/data" \
  JUPYTER_PATH="${JUPYTER_PATH:+$JUPYTER_PATH:}$HOME/Library/Jupyter" \
    jupyter server --no-browser --ServerApp.ip=127.0.0.1 --ServerApp.port="$port" \
    --ServerApp.port_retries=0 --IdentityProvider.token="$token" \
    --ServerApp.root_dir="$dir/root" >"$dir/server.log" 2>&1 &
  stock_pid=$!
  local waited=0
  until curl -fsS -H "Authorization: token $token" "http://127.0.0.1:$port/api/status" >/dev/null 2>&1; do
    if [ "$waited" -ge 300 ] || ! kill -0 "$stock_pid" 2>/dev/null; then
      echo "==> The stock jupyter server didn't start; its tests skip"
      return 0
    fi
    sleep 0.1
    waited=$((waited + 1))
  done
  export TEST_RUNNER_UITEST_STOCK_JUPYTER_URL="http://127.0.0.1:$port"
  export TEST_RUNNER_UITEST_STOCK_JUPYTER_TOKEN="$token"
}

# A machine test stops and starts its server (#1199). The runner's sandbox
# can't write a file out here, so it POSTs /stop or /start, with the token,
# to a listener on TEST_RUNNER_UITEST_SERVER_CONTROL_URL. The listener
# writes NAME.stop or NAME.start into the control folder and answers once
# this loop has stopped the test server, or started it again on the same
# port with the same token and folders, and written NAME.done. The pid
# changes with each start, so the loop keeps it in a file cleanup reads.
start_server_control() {
  control_dir="$(cd "$result_dir" && pwd)/server-control"
  rm -rf "$control_dir"
  mkdir -p "$control_dir"
  local port=${TEST_RUNNER_UITEST_REMOTE_URL##*:}
  local control_token
  control_token=$(python3 -c 'import uuid; print(uuid.uuid4().hex)')
  python3 - "$control_dir" "$control_token" <<'PY' &
import http.server, os, sys, time, uuid
folder, token = sys.argv[1], sys.argv[2]

class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        action = self.path.strip("/")
        if self.headers.get("Authorization") != f"token {token}":
            self.send_response(403)
        elif action not in ("stop", "start"):
            self.send_response(404)
        else:
            name = f"{action}-{uuid.uuid4().hex[:8]}"
            open(os.path.join(folder, f"{name}.{action}"), "w").close()
            done = os.path.join(folder, f"{name}.done")
            deadline = time.time() + 40
            while time.time() < deadline and not os.path.exists(done):
                time.sleep(0.1)
            self.send_response(200 if os.path.exists(done) else 504)
        self.send_header("Content-Length", "0")
        self.end_headers()

    def log_message(self, *args):
        pass

server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
with open(os.path.join(folder, "port.tmp"), "w") as f:
    f.write(str(server.server_address[1]))
os.rename(os.path.join(folder, "port.tmp"), os.path.join(folder, "port"))
server.serve_forever()
PY
  listener_pid=$!
  local waited=0
  while [ ! -f "$control_dir/port" ] && [ "$waited" -lt 50 ]; do
    sleep 0.1
    waited=$((waited + 1))
  done
  if [ -f "$control_dir/port" ]; then
    export TEST_RUNNER_UITEST_SERVER_CONTROL_URL="http://127.0.0.1:$(cat "$control_dir/port")"
    export TEST_RUNNER_UITEST_SERVER_CONTROL_TOKEN="$control_token"
  else
    echo "==> The server control listener didn't start; tests that stop the server skip"
  fi
  echo "$server_pid" >"$control_dir/server.pid"
  (
    shopt -s nullglob
    while :; do
      for request in "$control_dir"/*.stop "$control_dir"/*.start; do
        name=$(basename "$request")
        action=${name##*.}
        name=${name%.*}
        rm -f "$request"
        # Test names only: anything else in the folder isn't a request.
        [[ "$name" =~ ^[A-Za-z0-9_-]+$ ]] || continue
        pid=$(cat "$control_dir/server.pid" 2>/dev/null || true)
        if [ "$action" = stop ]; then
          if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            while kill -0 "$pid" 2>/dev/null; do sleep 0.1; done
          fi
          echo "==> Stopped the test server for '$name'"
        elif [ -z "$pid" ] || ! kill -0 "$pid" 2>/dev/null; then
          rm -f "$remote_tmp/runtime"/jpserver-*.json
          if serve_on "$port"; then
            echo "$server_pid" >"$control_dir/server.pid"
            echo "==> Started the test server again for '$name'"
          else
            echo "==> Couldn't start the test server again for '$name'"
          fi
        fi
        : >"$control_dir/$name.done"
      done
      sleep 0.3
    done
  ) &
  control_pid=$!
}

# A test that sees the app stop answering asks for samples of its processes
# (#1230): it writes NAME.request into TEST_RUNNER_UITEST_SAMPLE_DIR, and this
# loop, outside the Simulator, samples the app and every Simulator WebKit
# process for 3 s each, prints the app's main thread, and writes NAME.done.
# The files land in the results folder, which CI keeps when a test fails.
sample_app() {
  local name=$1 pid out
  for pid in $(pgrep -f '/Ganymede\.app/(Contents/MacOS/)?Ganymede$' || true); do
    out="$sample_dir/$name-app-$pid.txt"
    sudo -n sample "$pid" 3 -file "$out" >/dev/null 2>&1 \
      || sample "$pid" 3 -file "$out" >/dev/null 2>&1 || true
    if [ -s "$out" ]; then
      echo "==> Sample '$name' of Ganymede ($pid), main thread:"
      awk '/^Call graph:/{on=1} on && n++ < 80' "$out" || true
    else
      echo "==> Sample '$name' of Ganymede ($pid) failed"
    fi
  done
  ps -axo pid,ppid,%cpu,stat,command | grep -E 'Ganymede\.app/(Contents/MacOS/)?Ganymede$|CoreSimulator.*WebKit' \
    | grep -v grep >"$sample_dir/$name-ps.txt" || true
  echo "==> Processes at sample '$name':"
  cat "$sample_dir/$name-ps.txt"
  for pid in $(pgrep -f 'CoreSimulator.*WebKit.*(WebContent|GPU|Networking)' || true); do
    out="$sample_dir/$name-webkit-$pid.txt"
    sudo -n sample "$pid" 3 -file "$out" >/dev/null 2>&1 \
      || sample "$pid" 3 -file "$out" >/dev/null 2>&1 || true
    if [ -s "$out" ]; then
      echo "==> Sample '$name' of WebKit process $pid:"
      awk '/^Call graph:/{on=1} on && n++ < 30' "$out" || true
    fi
  done
}

start_sampler() {
  # Absolute: the test runs in the Simulator, from another directory, and CI
  # passes a relative UITEST_RESULT_DIR.
  sample_dir="$(cd "$result_dir" && pwd)/samples"
  mkdir -p "$sample_dir"
  export TEST_RUNNER_UITEST_SAMPLE_DIR="$sample_dir"
  (
    shopt -s nullglob
    while :; do
      for request in "$sample_dir"/*.request; do
        name=$(basename "$request" .request)
        rm -f "$request"
        # Test names only: anything else in the folder isn't a request.
        [[ "$name" =~ ^[A-Za-z0-9_-]+$ ]] || continue
        sample_app "$name"
        : >"$sample_dir/$name.done"
      done
      sleep 1
    done
  ) &
  sampler_pid=$!
}

# Origins of the app's own server (`127.0.0.1`) in the default WebKit data
# store the installed app uses. UI tests give their pages a store of their
# own (#1499), so a macOS run must not add any here.
website_data_default="$HOME/Library/WebKit/com.ganymede-server.Ganymede/WebsiteData/Default"
count_local_origins() {
  local files
  [ -d "$website_data_default" ] || { echo 0; return 0; }
  # grep finds nothing (status 1) on a clean store: not an error here.
  files=$(find "$website_data_default" -type f -name origin -print0 2>/dev/null \
    | xargs -0 grep -la '127\.0\.0\.1' 2>/dev/null || true)
  if [ -z "$files" ]; then echo 0; else printf '%s\n' "$files" | wc -l | tr -d ' '; fi
}

# The UI tests' own data stores (`UITestHarness.pageStoreMarker`, "GNYU"),
# one directory each. Each launch removes the earlier ones, so only the last
# launch's page and kernel stores should stay; the limit also allows the one
# before, in case the last launch quit before its cleanup finished. A run
# makes dozens of launches, so a broken cleanup still trips it. `-iname`, as
# WebKit may name the directory with the identifier's uppercase or
# lowercase hex.
website_data_stores="$HOME/Library/WebKit/com.ganymede-server.Ganymede/WebsiteDataStore"
count_test_stores() {
  local dirs
  [ -d "$website_data_stores" ] || { echo 0; return 0; }
  dirs=$(find "$website_data_stores" -mindepth 1 -maxdepth 1 -type d -iname '474E5955-*' 2>/dev/null || true)
  if [ -z "$dirs" ]; then echo 0; else printf '%s\n' "$dirs" | wc -l | tr -d ' '; fi
}
max_test_stores=4

run_macos() {
  # The runner sees TEST_RUNNER_CI as CI: the relaunch test (#1224) writes the
  # app's saved window state, so it runs only on CI.
  if [ -n "${CI:-}" ]; then
    export TEST_RUNNER_CI="$CI"
  fi
  local bundle="$result_dir/GanymedeUITests-macOS.xcresult"
  rm -rf "$bundle"
  local cli_env=()
  if cli=$(find_cli 2>/dev/null); then
    cli_env=("TEST_RUNNER_UITEST_GAN_CLI=$cli")
  fi
  only_args GanymedeUITests Mac
  if [ -n "${UITEST_ONLY:-}" ] && [ ${#only[@]} -eq 0 ]; then
    echo "==> Skipping macOS: UITEST_ONLY names no Mac test"
    return 0
  fi
  echo "==> Running GanymedeUITests (macOS)"
  local origins_before origins_after stores_after status=0
  origins_before=$(count_local_origins)
  xcodebuild test "${xc_common[@]}" \
    -scheme GanymedeUITests \
    -destination platform=macOS \
    -resultBundlePath "$bundle" \
    ${only[@]+"${only[@]}"} \
    ${repeat[@]+"${repeat[@]}"} \
    "${cli_env[@]}" || status=$?
  origins_after=$(count_local_origins)
  echo "==> 127.0.0.1 origins in the app's default WebKit data: $origins_before before, $origins_after after"
  if [ "$origins_after" -gt "$origins_before" ]; then
    echo "error: the UI tests left $((origins_after - origins_before)) server origin(s) in $website_data_default (#1499)" >&2
    [ "$status" -ne 0 ] || status=1
  fi
  stores_after=$(count_test_stores)
  echo "==> UI test data stores left in the app's WebKit folder: $stores_after (at most $max_test_stores)"
  if [ "$stores_after" -gt "$max_test_stores" ]; then
    echo "error: $stores_after UI test data stores remain in $website_data_stores; only the last launches' page and kernel stores may (#1499)" >&2
    [ "$status" -ne 0 ] || status=1
  fi
  return "$status"
}

run_sim() {
  local label=$1 udid=$2
  local bundle="$result_dir/GanymedeUITests-${label}.xcresult"
  local was_booted=0 status=0
  only_args GanymedeUITests-iOS IOS
  if [ -n "${UITEST_ONLY:-}" ] && [ ${#only[@]} -eq 0 ]; then
    echo "==> Skipping $label: UITEST_ONLY names no iOS test"
    return 0
  fi
  rm -rf "$bundle" || return $?
  if xcrun simctl list devices booted 2>/dev/null | grep -Fq "$udid"; then
    was_booted=1
  fi
  xcrun simctl boot "$udid" 2>/dev/null || true
  # Read the status in an else branch: after `if ! cmd`, $? is the negated
  # result (0), so a failed boot would be reported as a pass.
  if xcrun simctl bootstatus "$udid" -b >/dev/null; then
    :
  else
    status=$?
    if [ "$was_booted" -eq 0 ]; then
      xcrun simctl shutdown "$udid" 2>/dev/null || true
    fi
    return "$status"
  fi
  echo "==> Running GanymedeUITests-iOS on $label ($udid)"
  xcodebuild test "${xc_common[@]}" \
    -scheme GanymedeUITests-iOS \
    -destination "platform=iOS Simulator,id=$udid" \
    -destination-timeout 180 \
    -resultBundlePath "$bundle" \
    ${only[@]+"${only[@]}"} \
    ${repeat[@]+"${repeat[@]}"} \
    ARCHS=arm64 || status=$?
  # Shut down simulators we booted so back-to-back iPad -> iPhone runs do not
  # exhaust CI memory or stall CoreSimulatorService enumeration (#920).
  if [ "$was_booted" -eq 0 ]; then
    xcrun simctl shutdown "$udid" 2>/dev/null || true
  fi
  return "$status"
}

run_sim_target() {
  local label=$1 regex=$2 override=$3
  local udid
  if [ -n "$override" ]; then
    udid=$override
  else
    udid=$(pick_device "$regex") || return $?
  fi
  run_sim "$label" "$udid"
}

# Multi-platform runs (`all`, `ios`) execute each target independently so a
# failure on one platform does not skip the rest (#920). Single-platform
# invocations (`macos`, `ipad`, `iphone`) stay strict under `set -e`.
run_target() {
  local name=$1
  shift
  local status=0
  if "$@"; then
    status=0
  else
    status=$?
  fi
  target_names+=("$name")
  target_statuses+=("$status")
  if [ "$status" -ne 0 ]; then
    overall_status=1
  fi
}

print_summary() {
  local i name status result
  echo ""
  echo "==> XCUITest summary"
  printf "  %-10s %-8s %s\n" "Platform" "Result" "Exit"
  printf "  %-10s %-8s %s\n" "--------" "------" "----"
  for i in "${!target_names[@]}"; do
    name="${target_names[$i]}"
    status="${target_statuses[$i]}"
    if [ "$status" -eq 0 ]; then
      result="PASS"
    else
      result="FAIL"
    fi
    printf "  %-10s %-8s %s\n" "$name" "$result" "$status"
  done
}

start_remote_server
start_sampler
start_server_control
start_gateway_machine
start_stock_jupyter

case "$platform" in
  macos)
    run_macos
    ;;
  ipad)
    run_sim_target "ipad" '^iPad Pro 13' "${IPAD_UDID:-}"
    ;;
  iphone)
    run_sim_target "iphone" '^iPhone .* Pro$' "${IPHONE_UDID:-}"
    ;;
  all|ios)
    target_names=()
    target_statuses=()
    overall_status=0
    if [ "$platform" = "all" ]; then
      run_target "macOS" run_macos
    fi
    run_target "iPad" run_sim_target "ipad" '^iPad Pro 13' "${IPAD_UDID:-}"
    run_target "iPhone" run_sim_target "iphone" '^iPhone .* Pro$' "${IPHONE_UDID:-}"
    print_summary
    exit "$overall_status"
    ;;
esac
