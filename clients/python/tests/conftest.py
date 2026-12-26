import comm
import pytest

from ganymede import _paging


class FakeComm:
    """A comm as the kernel holds it: what it sent, and whether it closed."""

    def __init__(self):
        self.sent = []
        self.closed = False
        self._handler = None

    def send(self, data):
        assert not self.closed
        self.sent.append(data)

    def close(self):
        self.closed = True

    def on_msg(self, handler):
        self._handler = handler

    def ask(self, data):
        """Delivers a comm_msg and returns the reply."""
        before = len(self.sent)
        self._handler({"content": {"data": data}})
        assert len(self.sent) == before + 1
        return self.sent[-1]


class FakeManager:
    def __init__(self):
        self.targets = {}
        self.registered = 0

    def register_target(self, name, handler):
        self.registered += 1
        self.targets[name] = handler

    def open(self, page):
        channel = FakeComm()
        self.targets["ganymede.table.v1"](channel, {"content": {"data": {"id": page}}})
        return channel


@pytest.fixture
def manager(monkeypatch):
    fake = FakeManager()
    monkeypatch.setattr(comm, "get_comm_manager", lambda: fake)
    _paging._tables.clear()
    _paging._displays.clear()
    monkeypatch.setattr(_paging, "_registered", None)
    monkeypatch.setattr(_paging, "_hooked", None)
    return fake
