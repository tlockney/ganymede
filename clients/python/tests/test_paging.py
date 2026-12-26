from datetime import date, datetime, timedelta

import pandas as pd
import polars as pl
import pyarrow as pa
import pytest

import ganymede
from ganymede import _paging

MIME = "application/vnd.dataresource+json"
GONE = "The kernel no longer has this table: run the cell again to page through it."


def show(table):
    return table._repr_mimebundle_()[MIME]["ganymede"].get("page")


def opened(manager, data, limit=1, **kwargs):
    return manager.open(show(ganymede.table(data, limit=limit, **kwargs)))


def cells(reply):
    return [row[0] for row in reply["rows"]]


def test_a_table_is_kept_when_shown_and_cut(manager):
    built = ganymede.table({"a": [1, 2]}, limit=1)
    assert not _paging._tables and not manager.targets
    assert show(ganymede.table({"a": [1, 2]})) is None
    assert not _paging._tables and not manager.targets
    page = show(built)
    assert page and list(_paging._tables) == [page]
    assert list(manager.targets) == ["ganymede.table.v1"]
    assert show(built) == page
    show(ganymede.table({"a": [1, 2]}, limit=1))
    assert manager.registered == 1 and len(_paging._tables) == 2


@pytest.mark.parametrize("page", ["no-such-table", None, 3, ["x"]])
def test_opening_an_unknown_table(manager, page):
    show(ganymede.table({"a": [1, 2]}, limit=1))
    channel = manager.open(page)
    assert channel.sent == [{"error": GONE}] and channel.closed


ROWS = {"id": list(range(2500)), "label": [f"row{i}" for i in range(2500)]}


@pytest.mark.parametrize(
    "data",
    [
        ROWS,
        [dict(zip(ROWS, r, strict=True)) for r in zip(*ROWS.values(), strict=True)],
        pd.DataFrame(ROWS),
        pl.DataFrame(ROWS),
        pa.table(ROWS),
    ],
    ids=["columns", "dicts", "pandas", "polars", "pyarrow"],
)
def test_pages(manager, data):
    channel = opened(manager, data)
    assert channel.ask({"request": 7, "offset": 10, "limit": 2}) == {
        "request": 7,
        "offset": 10,
        "total": 2500,
        "rows": [[10, "row10"], [11, "row11"]],
    }
    assert cells(channel.ask({"request": 8, "offset": 2498, "limit": 10})) == [2498, 2499]
    past = channel.ask({"request": 9, "offset": 10**30, "limit": 10})
    assert past == {"request": 9, "offset": 10**30, "total": 2500, "rows": []}
    # The limit is 1,000 when missing, and at most 1,000.
    assert len(channel.ask({"offset": 0})["rows"]) == 1000
    assert len(channel.ask({"offset": 0, "limit": None})["rows"]) == 1000
    assert len(channel.ask({"offset": 0, "limit": 5000})["rows"]) == 1000
    down = {"column": "id", "descending": True}
    reply = channel.ask({"request": 10, "offset": 0, "limit": 2, "sort": down})
    assert reply["rows"] == [[2499, "row2499"], [2498, "row2498"]]
    assert not channel.closed


@pytest.mark.parametrize(
    ("request_", "error"),
    [
        ({"offset": -1}, "offset and limit must be whole numbers"),
        ({}, "offset and limit must be whole numbers"),
        ({"offset": "0"}, "offset and limit must be whole numbers"),
        ({"offset": 1.5}, "offset and limit must be whole numbers"),
        ({"offset": True}, "offset and limit must be whole numbers"),
        ({"offset": 0, "limit": 0}, "offset and limit must be whole numbers"),
        ({"offset": 0, "limit": False}, "offset and limit must be whole numbers"),
        ({"offset": 0, "limit": "3"}, "offset and limit must be whole numbers"),
        ({"offset": 0, "sort": {"column": "x"}}, 'no column "x"'),
        ({"offset": 0, "sort": {}}, 'no column "None"'),
    ],
)
def test_bad_requests(manager, request_, error):
    channel = opened(manager, {"a": [1, 2]})
    assert channel.ask({"request": 4, **request_}) == {"request": 4, "error": error}
    assert not channel.closed
    assert cells(channel.ask({"request": 5, "offset": 0})) == [1, 2]


def test_sorting_has_a_row_limit(manager):
    channel = opened(manager, {"a": range(1_000_001)})
    reply = channel.ask({"request": 1, "offset": 0, "limit": 1, "sort": {"column": "a"}})
    assert reply == {"request": 1, "error": "sorting is offered up to 1,000,000 rows"}
    assert cells(channel.ask({"offset": 1_000_000})) == [1_000_000]


def test_a_read_that_fails_is_the_error(manager):
    frame = pd.DataFrame({"a": [1, 2], "b": [3, 4]})
    channel = opened(manager, frame)
    del frame["b"]
    reply = channel.ask({"request": 1, "offset": 0})
    assert reply == {"request": 1, "error": "the column 'b' is gone: run the cell again"}


@pytest.mark.parametrize(
    ("values", "up", "down"),
    [
        # Nulls and "NaN" last either way; ties keep the source's order.
        ([2.0, None, float("nan"), 1.0, 2.0], [3, 0, 4, 1, 2], [0, 4, 3, 1, 2]),
        ([float("inf"), 0, float("-inf")], [2, 1, 0], [0, 1, 2]),
        # Past 2^53, sent as text, compared exactly.
        ([2**60 + 1, 2**60, 5, -(2**60)], [3, 2, 1, 0], [0, 1, 2, 3]),
        ([True, None, False], [2, 0, 1], [0, 2, 1]),
        (["row10", "row2", None, "Row1"], [3, 1, 0, 2], [0, 1, 3, 2]),
        ([date(2021, 1, 1), None, date(2020, 1, 1)], [2, 0, 1], [0, 2, 1]),
        (
            [datetime(2020, 1, 1, 0, 0, 0, 500001), datetime(2020, 1, 1, 0, 0, 0, 500000)],
            [1, 0],
            [0, 1],
        ),
        (
            [timedelta(days=1), timedelta(hours=2), -timedelta(days=2), timedelta(days=10)],
            [2, 1, 0, 3],
            [3, 0, 1, 2],
        ),
        ([[2], [10], [1]], [2, 0, 1], [1, 0, 2]),
    ],
)
def test_sort_order(manager, values, up, down):
    channel = opened(manager, {"v": values, "i": list(range(len(values)))})
    for descending, want in [(False, up), (True, down), (False, up)]:
        sort = {"column": "v", "descending": descending}
        reply = channel.ask({"offset": 0, "sort": sort})
        assert [row[1] for row in reply["rows"]] == want, (descending, values)


@pytest.mark.parametrize("sort", [None, False, 0, ""])
def test_no_sort(manager, sort):
    channel = opened(manager, {"v": [2, 1]})
    assert cells(channel.ask({"offset": 0, "sort": sort})) == [2, 1]


def test_only_true_is_descending(manager):
    channel = opened(manager, {"v": [2, 1]})
    sort = {"column": "v", "descending": "yes"}
    assert cells(channel.ask({"offset": 0, "sort": sort})) == [1, 2]


def test_the_table_is_the_live_value(manager):
    frame = pd.DataFrame({"a": [3.0, 1.0]})
    channel = opened(manager, frame)
    ascending = {"offset": 0, "sort": {"column": "a"}}
    assert cells(channel.ask(ascending)) == [1.0, 3.0]
    frame.loc[2] = 0.5
    frame["new"] = 1
    reply = channel.ask(ascending)
    assert reply["total"] == 3 and reply["rows"] == [[0.5], [1.0], [3.0]]
    rows = [{"a": 1}, {"a": 2}]
    channel = opened(manager, rows)
    rows.append({"a": float("nan")})
    assert channel.ask({"offset": 0}) == {"offset": 0, "total": 3, "rows": [[1], [2], ["NaN"]]}


def test_paged_nan_is_null_in_pandas(manager):
    channel = opened(manager, pd.DataFrame({"a": [1.0, float("nan")]}))
    assert channel.ask({"offset": 0})["rows"] == [[1.0], [None]]


def test_pandas_index_pages(manager):
    channel = opened(manager, pd.DataFrame({"v": [1, 2, 3]}, index=["c", "a", "b"]))
    reply = channel.ask({"offset": 0, "sort": {"column": "index"}})
    assert reply["rows"] == [["a", 2], ["b", 3], ["c", 1]]


def test_the_last_16_tables_are_kept(manager):
    tables = [ganymede.table({"a": [i, i]}, limit=1) for i in range(16)]
    pages = [show(t) for t in tables]
    first = manager.open(pages[0])
    second = manager.open(pages[1])
    show(tables[0])  # shown again: now the newest
    seventeenth = show(ganymede.table({"a": [0, 0]}, limit=1))
    assert len(_paging._tables) == 16 and seventeenth in _paging._tables
    assert cells(first.ask({"offset": 0})) == [0, 0]
    assert second.ask({"request": 2, "offset": 0}) == {"request": 2, "error": GONE}
    assert second.closed
    gone = manager.open(pages[1])
    assert gone.sent == [{"error": GONE}] and gone.closed


def message(table, display_id):
    bundle = table._repr_mimebundle_()
    counts = dict(bundle[MIME]["ganymede"])
    content = {
        "data": {MIME: {**bundle[MIME], "ganymede": counts}},
        "transient": {"display_id": display_id},
    }
    return {"content": content}


def test_an_update_of_a_display_keeps_its_id(manager):
    def publish(table, display_id):
        msg = _paging._keep_display_id(message(table, display_id))
        return msg["content"]["data"][MIME]["ganymede"]["page"]

    old = ganymede.table({"a": [1, 2]}, limit=1)
    new = ganymede.table({"a": [3, 4]}, limit=1)
    page = publish(old, "d")
    channel = manager.open(page)
    assert publish(new, "d") == page
    assert list(_paging._tables) == [page]
    assert cells(channel.ask({"offset": 0})) == [3, 4]
    assert show(new) == page
    assert publish(ganymede.table({"a": [5, 6]}, limit=1), "other") != page


def publish(table, display_id):
    """What a display publishes: the id the output ends up with."""
    msg = _paging._keep_display_id(message(table, display_id))
    return msg["content"]["data"][MIME]["ganymede"]["page"]


def made(value):
    return ganymede.table({"a": [value, value]}, limit=1)


def rows_of(manager, page):
    return cells(manager.open(page).ask({"offset": 0}))


def test_an_updated_table_shown_again_gets_its_own_id(manager):
    first = made(1)
    page = publish(first, "d")
    assert publish(made(2), "d") == page
    again = show(first)
    assert again != page
    assert rows_of(manager, again) == [1, 1]
    assert rows_of(manager, page) == [2, 2]


@pytest.mark.parametrize("elsewhere", ["result", "display"])
def test_an_id_another_output_has_is_not_taken_over(manager, elsewhere):
    shared = made(3)
    if elsewhere == "result":
        page = show(shared)
    else:
        page = publish(shared, "other")
    assert publish(shared, "d") == page
    new = publish(made(4), "d")
    assert new != page
    assert rows_of(manager, page) == [3, 3]
    assert rows_of(manager, new) == [4, 4]
    # The display has the new id to itself, so the next update keeps it.
    assert publish(made(5), "d") == new


def test_an_update_leaves_the_new_tables_other_output_alone(manager):
    new = made(2)
    result_page = show(new)
    page = publish(made(1), "d")
    assert publish(new, "d") == result_page != page
    assert rows_of(manager, result_page) == [2, 2]


@pytest.mark.parametrize("updated", [0, 5])
def test_an_update_with_every_slot_taken(manager, updated):
    pages = [publish(made(i), f"d{i}") for i in range(16)]
    assert publish(made(99), f"d{updated}") == pages[updated]
    assert set(_paging._tables) == set(pages)
    assert rows_of(manager, pages[updated]) == [99, 99]


def test_an_updated_table_is_the_newest(manager):
    page = publish(made(0), "d")
    others = [show(made(i)) for i in range(1, 15)]  # one slot is free
    publish(made(99), "d")
    show(made(100))
    show(made(101))
    assert page in _paging._tables and others[0] not in _paging._tables


class Shell:
    execution_count = 1


@pytest.fixture
def sorting(manager, monkeypatch):
    shell = Shell()
    monkeypatch.setattr(_paging, "_shell", lambda: shell)
    values = [3, 1, 2]
    channel = opened(manager, {"a": values, "b": values})

    def ask(offset, column="a", descending=False):
        sort = {"column": column, "descending": descending}
        return cells(channel.ask({"offset": offset, "sort": sort}))

    return ask, values, shell


def test_a_sort_is_done_again_from_the_first_row(sorting):
    ask, values, _ = sorting
    assert ask(0) == [1, 2, 3]
    values[0] = 0
    # Later pages keep to the order the first one had.
    assert ask(1) == [2, 0]
    assert ask(0) == [0, 1, 2]


def test_a_later_cell_makes_a_kept_order_old(sorting):
    ask, values, shell = sorting
    assert ask(0) == [1, 2, 3]
    values[0] = 0
    shell.execution_count = 2
    assert ask(1) == [1, 2]


def test_two_orders_are_kept(sorting):
    ask, values, _ = sorting
    ask(0)
    ask(0, "b")
    ask(0)  # sorted again: now the newer of the two
    ask(0, descending=True)  # drops b
    values[0] = 0
    assert ask(1) == [2, 0]  # kept
    assert ask(1, "b") == [1, 2]  # sorted again


def test_neighbouring_rows_are_read_at_once(manager):
    reads = []

    class Rows(list):
        def __getitem__(self, at):
            reads.append((at.start, at.stop))
            return super().__getitem__(at)

    channel = opened(manager, {"a": Rows([1, 2, 3, 0])})
    sort = {"column": "a"}
    channel.ask({"offset": 0, "sort": sort})
    reads.clear()
    assert cells(channel.ask({"offset": 1, "sort": sort})) == [1, 2, 3]
    assert reads == [(0, 3)]


def test_a_changed_index_is_the_error(manager):
    frame = pd.DataFrame({"v": [1, 2]}, index=["a", "b"])
    channel = opened(manager, frame)
    frame.index = pd.MultiIndex.from_tuples([("a", 1), ("b", 2)])
    reply = channel.ask({"request": 1, "offset": 0})
    assert reply == {"request": 1, "error": "the table's index changed: run the cell again"}


def test_messages_without_a_table_pass_through(manager):
    for msg in [{}, {"content": {"transient": {}, "data": {}}}, None]:
        assert _paging._keep_display_id(msg) is msg
