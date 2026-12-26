#!/usr/bin/env python3
"""Checks the bundled `ganymede` command's agent side, for #1204's Mac lines
that need the MCP protocol and not a person (#399):

- `ganymede mcp` over stdio, with no app server to find, starts a server of
  its own: initialize, tools/list, and its runtime folder has no server info
  file with `"ganymede_app": true` (line "Quit Ganymede and start a new agent
  session", in a folder of the script's own).
- `notebook_open scratch.ipynb` from a project folder (with a copy of one
  installed kernelspec, `cdp-node` when there is one) creates the notebook
  there, and the reply names that folder as the server's root.
- prompts/list has `journal` (and `page-style`, where the release has it),
  and prompts/get journal returns the skill.
- `ganymede serve` with `[kernel_providers] enabled = true` writes
  `kernel_providers_socket` in its server info file.
- The app's bundled copy refuses `ganymede update` and says the tool comes
  with the app.

Everything runs in a temporary folder: JUPYTER_RUNTIME_DIR, JUPYTER_DATA_DIR,
JUPYTER_CONFIG_DIR and XDG_CONFIG_HOME point inside it, so the person's own
~/.jupyter, ~/.config/ganymede and ~/Library/Jupyter/runtime are not
touched. Run on a Mac after bootstrap and a build:

    apps/apple/scripts/check-mcp-cli.py [--cli <ganymede>] [--app <Ganymede.app>]
"""

import argparse
import json
import os
import pathlib
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import time

APPLE = pathlib.Path(__file__).resolve().parent.parent


def fail(message: str) -> None:
    print(f"FAIL: {message}", file=sys.stderr)
    sys.exit(1)


def ok(message: str) -> None:
    print(f"ok: {message}")


class Stdio:
    """A `ganymede mcp` child, spoken to in newline-delimited JSON-RPC."""

    def __init__(self, cli: str, cwd: pathlib.Path, env: dict[str, str]):
        self.proc = subprocess.Popen(
            [cli, "mcp"], cwd=cwd, env=env, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL, start_new_session=True, text=True)
        self.next_id = 1

    def send(self, message: dict) -> None:
        assert self.proc.stdin is not None
        self.proc.stdin.write(json.dumps(message) + "\n")
        self.proc.stdin.flush()

    def call(self, method: str, params: dict | None = None, timeout: float = 60) -> dict:
        request_id = self.next_id
        self.next_id += 1
        message: dict = {"jsonrpc": "2.0", "id": request_id, "method": method}
        if params is not None:
            message["params"] = params
        self.send(message)
        assert self.proc.stdout is not None
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            ready, _, _ = select.select([self.proc.stdout], [], [], deadline - time.monotonic())
            if not ready:
                break
            line = self.proc.stdout.readline()
            if not line:
                fail(f"`ganymede mcp` closed its output during {method}")
            try:
                answer = json.loads(line)
            except json.JSONDecodeError:
                continue
            if answer.get("id") == request_id:
                if "error" in answer:
                    fail(f"{method}: {answer['error']}")
                return answer.get("result", {})
        fail(f"no answer to {method} in {timeout} s")
        return {}

    def close(self) -> None:
        try:
            os.killpg(self.proc.pid, signal.SIGTERM)
        except ProcessLookupError:
            return
        try:
            self.proc.wait(timeout=10)
        except subprocess.TimeoutExpired:
            os.killpg(self.proc.pid, signal.SIGKILL)


def text_of(result: dict) -> str:
    return "\n".join(item.get("text", "") for item in result.get("content", []) if isinstance(item, dict))


def check_mcp(cli: str, root: pathlib.Path) -> None:
    runtime = root / "runtime"
    project = root / "project"
    for folder in (runtime, project, root / "data", root / "config", root / "xdg"):
        folder.mkdir()
    # A copy of one installed kernelspec, so the server of its own has a
    # kernel for the new notebook without reading the person's data folder.
    installed = pathlib.Path.home() / "Library" / "Jupyter" / "kernels"
    specs = sorted(installed.glob("*/kernel.json")) if installed.exists() else []
    preferred = [spec for spec in specs if spec.parent.name == "cdp-node"] or specs
    if not preferred:
        fail(f"no kernelspec in {installed} to copy")
    spec = preferred[0].parent
    shutil.copytree(spec, root / "data" / "kernels" / spec.name)
    env = dict(os.environ)
    env.update({
        "JUPYTER_RUNTIME_DIR": str(runtime),
        "JUPYTER_DATA_DIR": str(root / "data"),
        "JUPYTER_CONFIG_DIR": str(root / "config"),
        "XDG_CONFIG_HOME": str(root / "xdg"),
    })
    mcp = Stdio(cli, project, env)
    try:
        info = mcp.call("initialize", {
            "protocolVersion": "2025-06-18", "capabilities": {},
            "clientInfo": {"name": "check-mcp-cli", "version": "1"},
        })
        if "serverInfo" not in info:
            fail(f"initialize gave no serverInfo: {info}")
        mcp.send({"jsonrpc": "2.0", "method": "notifications/initialized"})
        ok("ganymede mcp: initialize")

        tools = [tool.get("name") for tool in mcp.call("tools/list").get("tools", [])]
        for name in ("notebook_open", "cell_add", "notebooks_list"):
            if name not in tools:
                fail(f"tools/list has no {name}: {tools}")
        ok(f"tools/list: {len(tools)} tools")

        app_files = [f for f in runtime.glob("jpserver-*.json") if '"ganymede_app": true' in f.read_text()]
        if app_files:
            fail(f"a server info file says ganymede_app: {app_files}")
        ok("no server info file with \"ganymede_app\": true; the command uses a server of its own")

        opened = text_of(mcp.call("tools/call", {"name": "notebook_open", "arguments": {"path": "scratch.ipynb"}}))
        if not (project / "scratch.ipynb").exists():
            fail(f"notebook_open made no scratch.ipynb in the project folder: {opened[:300]}")
        # With a server of its own, the reply names it by its root, the
        # project folder. ("paths start in" is the reply on the app's server.)
        if str(project.resolve()) not in opened:
            fail(f"notebook_open's reply doesn't name the project folder: {opened[:300]}")
        ok("notebook_open scratch.ipynb: created in the project folder, and the reply names it as the root")

        prompts = [prompt.get("name") for prompt in mcp.call("prompts/list").get("prompts", [])]
        if "journal" not in prompts:
            fail(f"prompts/list has no journal: {prompts}")
        # page-style is newer than some bundled releases (0.21.0 has only
        # journal): say so rather than fail.
        if "page-style" not in prompts:
            print(f"note: prompts/list has no page-style in this ganymede: {prompts}")
        journal = mcp.call("prompts/get", {"name": "journal"})
        messages = journal.get("messages", [])
        body = json.dumps(messages)
        if not messages or "keep a notebook as the record" not in body.lower():
            fail(f"prompts/get journal: {body[:300]}")
        ok("prompts/list has journal; prompts/get journal returns the skill")
    finally:
        mcp.close()


def check_kernel_providers(cli: str, root: pathlib.Path) -> None:
    """`ganymede serve` with `[kernel_providers] enabled = true` writes
    `kernel_providers_socket` in its server info file."""
    base = root / "providers"
    # A short runtime folder: the socket's path must fit a Unix socket
    # address (104 bytes on macOS), and the temporary folder's doesn't.
    runtime = pathlib.Path(tempfile.mkdtemp(prefix="gkp-", dir="/tmp"))
    serve_root = base / "root"
    for folder in (serve_root, base / "data", base / "config"):
        folder.mkdir(parents=True)
    config = base / "ganymede.toml"
    config.write_text("[kernel_providers]\nenabled = true\n")
    env = dict(os.environ)
    env.update({
        "JUPYTER_RUNTIME_DIR": str(runtime),
        "JUPYTER_DATA_DIR": str(base / "data"),
        "JUPYTER_CONFIG_DIR": str(base / "config"),
        "XDG_CONFIG_HOME": str(root / "xdg"),
    })
    serve = subprocess.Popen(
        [cli, "serve", "--config", str(config), "--ip", "127.0.0.1", "--port", "0",
         "--root-dir", str(serve_root)],
        env=env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    try:
        info: dict = {}
        deadline = time.monotonic() + 30
        while time.monotonic() < deadline and not info:
            for file in runtime.glob("jpserver-*.json"):
                try:
                    info = json.loads(file.read_text())
                except (OSError, json.JSONDecodeError):
                    continue
            time.sleep(0.5)
        if not info:
            fail("`ganymede serve` wrote no server info file in 30 s")
        socket = info.get("kernel_providers_socket")
        if not socket:
            fail(f"the server info file has no kernel_providers_socket: {sorted(info)}")
        ok(f"ganymede serve with [kernel_providers] enabled: kernel_providers_socket {pathlib.Path(socket).name}")
    finally:
        try:
            os.killpg(serve.pid, signal.SIGTERM)
            serve.wait(timeout=10)
        except (ProcessLookupError, subprocess.TimeoutExpired):
            os.killpg(serve.pid, signal.SIGKILL)
        shutil.rmtree(runtime, ignore_errors=True)


def check_update(app: pathlib.Path, root: pathlib.Path) -> None:
    bundled = app / "Contents" / "Helpers" / "ganymede"
    if not bundled.exists():
        fail(f"no bundled ganymede at {bundled}")
    before = bundled.stat().st_mtime
    env = dict(os.environ)
    env.update({"XDG_CONFIG_HOME": str(root / "xdg"), "JUPYTER_RUNTIME_DIR": str(root / "runtime")})
    done = subprocess.run([str(bundled), "update"], env=env, capture_output=True, text=True, timeout=60)
    said = (done.stdout + done.stderr).strip()
    if done.returncode == 0:
        fail(f"`ganymede update` succeeded from the app: {said[:300]}")
    if "app" not in said.lower():
        fail(f"`ganymede update` refused without naming the app: {said[:300]}")
    if bundled.stat().st_mtime != before:
        fail("`ganymede update` changed the bundled binary")
    ok(f"the app's ganymede refuses update: {said.splitlines()[0][:120]}")


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--cli", default=str(APPLE / "build" / "cli" / "ganymede"))
    parser.add_argument("--app", default=str(APPLE / "build" / "DerivedData" / "Build" / "Products" / "Debug" / "Ganymede.app"))
    args = parser.parse_args()
    if not os.access(args.cli, os.X_OK):
        fail(f"no ganymede command at {args.cli}: run apps/apple/scripts/bootstrap.sh")
    args.cli = str(pathlib.Path(args.cli).resolve())
    with tempfile.TemporaryDirectory(prefix="check-mcp-cli-") as temp:
        root = pathlib.Path(temp)
        check_mcp(args.cli, root)
        check_kernel_providers(args.cli, root)
        check_update(pathlib.Path(args.app), root)
    print("all checks passed")


if __name__ == "__main__":
    main()
