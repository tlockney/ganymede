"""Table paging over the ``ganymede.table.v1`` comm.

The rules are the "Table paging" section of Ganymede's
``docs/kernel-protocols.md``.
"""

from __future__ import annotations

import math
import re
import sys
import threading
import uuid
from collections import OrderedDict
from collections.abc import Sequence
from typing import TYPE_CHECKING, Any

import comm

if TYPE_CHECKING:
    from ._tables import Table

TARGET = "ganymede.table.v1"
KEEP = 16
MAX_PAGE = 1000
MAX_SORT = 1_000_000
_CHUNK = 10_000
_SORTS = 2
_GONE = "The kernel no longer has this table: run the cell again to page through it."


class _Entry:
    def __init__(self, table: Table) -> None:
        self.table = table
        # (column, descending, rows, cell) -> row indexes in sorted order
        self.orders: OrderedDict[tuple[Any, ...], list[int]] = OrderedDict()
        # How many outputs were given this table's id, how many of them a
        # display published, and which displays those are.
        self.given = 0
        self.claimed = 0
        self.displays: set[str] = set()


# Comm messages arrive on a subshell's thread while a cell runs.
_lock = threading.RLock()
_tables: OrderedDict[str, _Entry] = OrderedDict()
_registered: Any = None
# Per thread, as ipykernel's display hooks are: the publisher hooked, and
# what the last keep() evicted.
_local = threading.local()


def keep(table: Table) -> str:
    """Keep ``table``, which is being shown cut, and return its id.

    The same object keeps its id when it is shown again, unless a display's
    update has since given that id to another table.
    """
    with _lock:
        _register_target()
        _hook_displays()
        page = table._page
        entry = None if page is None else _tables.get(page)
        if page is None or entry is None or entry.table is not table:
            page = table._page = str(uuid.uuid4())
            entry = _tables[page] = _Entry(table)
        entry.given += 1
        _tables.move_to_end(page)
        # A display's update may free a slot, and then these come back.
        _local.evicted = []
        while len(_tables) > KEEP:
            _local.evicted.append(_tables.popitem(last=False))
        return page


def inspecting() -> str | None:
    """Whether a debugger is formatting a variable, which is not an output:
    ``"running"``, ``"stopped"`` at a breakpoint, or None.


    ipykernel's ``richInspectVariables`` calls the formatter itself, or,
    while stopped at a breakpoint, has the debugger evaluate a call to it.
    """
    frame = sys._getframe()
    while frame is not None:
        code = frame.f_code
        if code.co_name == "richInspectVariables":
            return "running"
        if code.co_filename == "<string>" and "display_formatter" in code.co_names:
            return "stopped"
        frame = frame.f_back
    return None


def _register_target() -> None:
    global _registered
    manager = comm.get_comm_manager()
    if manager is not _registered:
        manager.register_target(TARGET, _opened)
        _registered = manager


def _shell() -> Any:
    ipython = sys.modules.get("IPython")
    return None if ipython is None else ipython.get_ipython()


def _hook_displays() -> None:
    """Keep a table's id across updates of one display id.

    ``_repr_mimebundle_`` isn't told the display id, so this reads it from
    the message on its way out. A publisher that takes no hooks gives each
    new table a new id.
    """
    publisher = getattr(_shell(), "display_pub", None)
    if publisher is not getattr(_local, "hooked", None) and hasattr(publisher, "register_hook"):
        publisher.register_hook(_keep_display_id)
        _local.hooked = publisher


def _keep_display_id(msg: Any) -> Any:
    try:
        content = msg["content"]
        display = content["transient"]["display_id"]
        counts = content["data"]["application/vnd.dataresource+json"]["ganymede"]
        page = counts["page"]
    except (KeyError, TypeError):
        return msg
    with _lock:
        evicted = getattr(_local, "evicted", [])
        _local.evicted = []
        entry = _tables.get(page)
        if entry is None:
            return msg
        known = {**dict(evicted), **_tables}
        old = next((i for i, e in known.items() if display in e.displays), None)
        if old is not None and old != page:
            prior = known[old]
            alone = prior.displays == {display} and prior.claimed == prior.given
            if alone and entry.given == 1:
                # The display shows a new table: it takes over the old one's id.
                del _tables[page]
                entry.given += prior.given
                entry.claimed = prior.claimed
                _tables[old] = entry
                _tables.move_to_end(old)
                entry.table._page = counts["page"] = old
                for other, kept in evicted:
                    if other != old:
                        _tables[other] = kept
                        _tables.move_to_end(other, last=False)
            else:
                prior.displays.discard(display)
        entry.displays.add(display)
        entry.claimed += 1
    return msg


def _data(msg: Any) -> dict[str, Any]:
    data = msg.get("content", {}).get("data")
    return data if isinstance(data, dict) else {}


def _opened(channel: Any, msg: Any) -> None:
    page = _data(msg).get("id")
    if not isinstance(page, str) or page not in _tables:
        channel.send({"error": _GONE})
        channel.close()
        return

    def received(msg: Any) -> None:
        data = _data(msg)
        reply = {"request": data["request"]} if "request" in data else {}
        # Looked up each time: the comm holds the id, not the table.
        entry = _tables.get(page)
        if entry is None:
            channel.send({**reply, "error": _GONE})
            channel.close()
            return
        offset = data.get("offset")
        limit = data.get("limit")
        if limit is None:
            limit = MAX_PAGE
        if not (_whole(offset) and offset >= 0 and _whole(limit) and limit >= 1):
            channel.send({**reply, "error": "offset and limit must be whole numbers"})
            return
        try:
            total, rows = _page(entry, offset, min(limit, MAX_PAGE), data.get("sort"))
        except Exception as err:
            channel.send({**reply, "error": str(err) or type(err).__name__})
            return
        channel.send({**reply, "offset": offset, "total": total, "rows": rows})

    channel.on_msg(received)


def _whole(value: Any) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _page(entry: _Entry, offset: int, limit: int, sort: Any) -> tuple[int, list[list[Any]]]:
    from ._tables import encode_row

    table = entry.table
    source = table._source
    total = source.total()
    start = min(offset, total)
    end = min(total, start + limit)
    if sort is None or sort is False or sort == "" or sort == 0:
        raw = source.read(start, end, None)
    else:
        wanted = sort if isinstance(sort, dict) else {}
        column, descending = str(wanted.get("column")), wanted.get("descending") is True
        # A request from the first row sorts again: the data may have changed.
        order = _order(entry, column, descending, total, again=offset == 0)[start:end]
        # Read each run of neighbouring rows at once.
        raw = []
        i = 0
        while i < len(order):
            j = i + 1
            while j < len(order) and order[j] == order[j - 1] + 1:
                j += 1
            raw.extend(source.read(order[i], order[j - 1] + 1, None))
            i = j
    return total, [encode_row(source, table._fields, row) for row in raw]


def _order(entry: _Entry, column: str, descending: bool, total: int, again: bool) -> list[int]:
    from ._tables import encode_value

    fields = entry.table._fields
    source = entry.table._source
    at = next((i for i, f in enumerate(fields) if f["name"] == column), None)
    if at is None:
        raise ValueError(f'no column "{column}"')
    if total > MAX_SORT:
        raise ValueError(f"sorting is offered up to {MAX_SORT:,} rows")
    # A later cell may have changed the table, so its orders are old then.
    key = (column, descending, total, getattr(_shell(), "execution_count", None))
    kept = entry.orders.get(key)
    if kept is not None and not again:
        return kept
    kind = fields[at]["type"]
    values: list[Any] = []
    for start in range(0, total, _CHUNK):
        rows = source.read(start, min(start + _CHUNK, total), [at])
        values.extend(encode_value(r[0], kind, source.nan_is_null) for r in rows)
    order = sort_order(values, kind, descending)
    with _lock:
        entry.orders[key] = order
        entry.orders.move_to_end(key)
        while len(entry.orders) > _SORTS:
            entry.orders.popitem(last=False)
    return order


def sort_order(values: Sequence[Any], kind: str, descending: bool) -> list[int]:
    """The indexes of encoded ``values`` in sorted order.

    Ties keep the source's order, in either direction. Nulls, and values
    that aren't numbers in a numeric column, come last in either direction.
    """
    key = {
        "integer": _number_key,
        "number": _number_key,
        "duration": _duration_key,
        "date": _time_key,
        "datetime": _time_key,
        "time": _time_key,
    }.get(kind, _mixed_key)
    keys = [None if v is None else key(v) for v in values]
    present = [i for i, k in enumerate(keys) if k is not None]
    # Python's sort is stable, also when reversed.
    present.sort(key=keys.__getitem__, reverse=descending)
    return present + [i for i, k in enumerate(keys) if k is None]


def _number_key(value: Any) -> int | float | None:
    if isinstance(value, str):
        # An integer past 2^53 is text, and compares exactly.
        if re.fullmatch(r"-?\d+", value):
            return int(value)
        try:
            value = float(value)
        except ValueError:
            return None
    if not isinstance(value, (int, float)) or (isinstance(value, float) and math.isnan(value)):
        return None
    return value


_DURATION = re.compile(r"(-?)P(?:(\d+)D)?(?:T(?:(\d+)H)?(?:(\d+)M)?(?:([\d.]+)S)?)?")


def _duration_key(value: Any) -> float | None:
    match = _DURATION.fullmatch(str(value))
    if match is None:
        return None
    sign, days, hours, minutes, seconds = match.groups()
    length = (
        int(days or 0) * 86_400
        + int(hours or 0) * 3600
        + int(minutes or 0) * 60
        + float(seconds or 0)
    )
    return -length if sign else length


def _time_key(value: Any) -> str:
    # Without the Z, "00.500" sorts before "00.500001".
    return str(value).rstrip("Z")


def _natural(text: str) -> tuple[Any, ...]:
    """Text with its runs of digits compared as numbers, ignoring case first."""
    parts = tuple(
        (0, int(part)) if part.isdecimal() else (1, part.casefold())
        for part in re.split(r"(\d+)", text)
        if part
    )
    return (parts, text.swapcase())


def _mixed_key(value: Any) -> tuple[int, Any]:
    from ._tables import _dumps

    if isinstance(value, bool):
        return (0, int(value))
    if isinstance(value, (int, float)):
        return (0, value)
    return (1, _natural(value if isinstance(value, str) else _dumps(value)))
