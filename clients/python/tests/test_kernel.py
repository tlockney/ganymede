"""Paging in a real ipykernel: its display publisher and its debugger."""

import json
import sys
from queue import Empty

import pytest
from jupyter_client.kernelspec import KernelSpecManager
from jupyter_client.manager import KernelManager

MIME = "application/vnd.dataresource+json"
SETUP = """
import threading
import ganymede
from ganymede import _paging
from IPython.display import display


def made(value):
    return ganymede.table({"a": [value, value]}, limit=1)
"""


@pytest.fixture
def kernel(tmp_path, monkeypatch):
    """A client of a new kernel that runs this Python."""
    monkeypatch.setenv("IPYTHONDIR", str(tmp_path / "ipython"))
    spec = tmp_path / "kernels" / "here"
    spec.mkdir(parents=True)
    argv = [sys.executable, "-m", "ipykernel_launcher", "-f", "{connection_file}"]
    (spec / "kernel.json").write_text(
        json.dumps({"argv": argv, "display_name": "here", "language": "python"})
    )
    specs = KernelSpecManager(kernel_dirs=[str(spec.parent)])
    manager = KernelManager(kernel_name="here", kernel_spec_manager=specs)
    manager.start_kernel()
    client = manager.client()
    client.start_channels()
    try:
        client.wait_for_ready(timeout=60)
        run(client, SETUP)
        yield client
    finally:
        client.stop_channels()
        manager.shutdown_kernel(now=True)


def run(client, code):
    """Runs a cell and returns what it sent on iopub."""
    sent = client.execute(code)
    messages = []
    while True:
        message = client.get_iopub_msg(timeout=30)
        if message["parent_header"].get("msg_id") != sent:
            continue
        kind, content = message["msg_type"], message["content"]
        assert kind != "error", content
        if kind == "status" and content["execution_state"] == "idle":
            return messages
        messages.append(message)


def pages(messages):
    return [
        m["content"]["data"][MIME]["ganymede"]["page"]
        for m in messages
        if m["msg_type"] in ("display_data", "update_display_data")
    ]


def kept(client):
    out = run(client, "print(len(_paging._tables))")
    return int("".join(m["content"]["text"] for m in out if m["msg_type"] == "stream"))


@pytest.mark.parametrize(
    "update",
    [
        "handle.update(made(2))",
        "thread = threading.Thread(target=lambda: handle.update(made(2)))\n"
        "thread.start()\nthread.join()",
    ],
    ids=["cell", "thread"],
)
def test_an_update_keeps_the_table_id(kernel, update):
    first = pages(run(kernel, "handle = display(made(1), display_id=True)"))
    assert pages(run(kernel, update)) == first
    assert kept(kernel) == 1


class Debugger:
    def __init__(self, client):
        self.client = client
        self.seq = 0
        self.events = []

    def ask(self, command, **arguments):
        self.seq += 1
        content = {"type": "request", "seq": self.seq, "command": command}
        message = self.client.session.msg("debug_request", {**content, "arguments": arguments})
        self.client.control_channel.send(message)
        while True:
            reply = self.client.get_control_msg(timeout=30)
            if reply["parent_header"].get("msg_id") == message["header"]["msg_id"]:
                assert reply["content"]["success"], (command, reply["content"])
                return reply["content"].get("body", {})

    def stopped(self):
        """Waits for a breakpoint and returns the stopped thread."""
        while True:
            try:
                message = self.client.get_iopub_msg(timeout=30)
            except Empty:
                raise AssertionError("the kernel didn't stop") from None
            content = message["content"]
            if message["msg_type"] == "debug_event" and content["event"] == "stopped":
                return content["body"]["threadId"]


def start_debugger(client):
    debugger = Debugger(client)
    debugger.ask("initialize", clientID="test", adapterID="", linesStartAt1=True)
    debugger.ask("attach")
    return debugger


def test_inspecting_a_variable_keeps_nothing(kernel):
    run(kernel, "table = made(1)")
    debugger = start_debugger(kernel)
    body = debugger.ask("richInspectVariables", variableName="table")
    assert MIME in body["data"]
    assert kept(kernel) == 0


def test_inspecting_at_a_breakpoint_keeps_nothing(kernel):
    code = "def f():\n    table = made(1)\n    return 1\nf()"
    debugger = start_debugger(kernel)
    path = debugger.ask("dumpCell", code=code)["sourcePath"]
    debugger.ask("setBreakpoints", source={"path": path}, breakpoints=[{"line": 3}])
    debugger.ask("configurationDone")
    kernel.execute(code)
    thread = debugger.stopped()
    frame = debugger.ask("stackTrace", threadId=thread)["stackFrames"][0]["id"]
    body = debugger.ask("richInspectVariables", variableName="table", frameId=frame)
    assert body["data"]["text/plain"].startswith("Table (")
    # An evaluation the debugger answers: no table was given an id.
    count = debugger.ask(
        "evaluate",
        expression="len(__import__('ganymede')._paging._tables)",
        frameId=frame,
        context="repl",
    )
    assert count["result"] == "0"
    debugger.ask("continue", threadId=thread)
