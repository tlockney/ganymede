import json
from datetime import date, datetime, time, timedelta, timezone
from decimal import Decimal

import numpy as np
import pandas as pd
import polars as pl
import pyarrow as pa
import pytest

import ganymede

MIME = "application/vnd.dataresource+json"


def resource(data, **kwargs):
    return ganymede.table(data, **kwargs)._repr_mimebundle_()[MIME]


def schema(data, **kwargs):
    return [(f["name"], f["type"]) for f in resource(data, **kwargs)["schema"]["fields"]]


def column(values):
    """The type and cells of a one-column table."""
    out = resource({"v": values})
    return out["schema"]["fields"][0]["type"], [row["v"] for row in out["data"]]


ROWS = [{"name": "a", "n": 1, "ok": True}, {"name": "b", "n": 2, "ok": False}]
COLUMNS = {"name": ["a", "b"], "n": [1, 2], "ok": [True, False]}


@pytest.mark.parametrize(
    "data",
    [
        ROWS,
        tuple(ROWS),
        COLUMNS,
        pd.DataFrame(COLUMNS),
        pl.DataFrame(COLUMNS),
        pa.table(COLUMNS),
    ],
    ids=["dicts", "tuple", "columns", "pandas", "polars", "pyarrow"],
)
def test_inputs(data):
    out = resource(data)
    assert out["schema"]["fields"] == [
        {"name": "name", "type": "string"},
        {"name": "n", "type": "integer"},
        {"name": "ok", "type": "boolean"},
    ]
    assert out["data"] == ROWS
    assert out["ganymede"] == {"rows": 2, "shown": 2}
    assert resource(data, columns=["ok", "name"])["data"][0] == {"ok": True, "name": "a"}
    # A dict row may lack any key, so only a frame or dict of columns knows
    # its columns.
    if isinstance(data, (list, tuple)):
        assert resource(data, columns=["x"])["data"] == [{"x": None}, {"x": None}]
    else:
        with pytest.raises(ValueError, match="no column 'x'"):
            ganymede.table(data, columns=["x"])


def test_rows_of_lists():
    assert resource([[1, "a"], (2,)], columns=["n", "s"])["data"] == [
        {"n": 1, "s": "a"},
        {"n": 2, "s": None},
    ]
    assert schema([[1, "a"]]) == [("0", "integer"), ("1", "string")]


def test_rows_of_dicts_take_every_key():
    assert resource([{"a": 1}, {"b": 2}, None])["data"] == [
        {"a": 1, "b": None},
        {"a": None, "b": 2},
        {"a": None, "b": None},
    ]


def test_rows_of_dicts_show_nulls_for_an_unknown_column():
    assert resource(ROWS, columns=["name", "x"])["data"] == [
        {"name": "a", "x": None},
        {"name": "b", "x": None},
    ]


@pytest.mark.parametrize("data", [[], {}, pd.DataFrame()], ids=["list", "dict", "pandas"])
def test_empty(data):
    out = resource(data)
    assert out["data"] == [] and out["ganymede"] == {"rows": 0, "shown": 0}


def test_column_names_are_unique():
    frame = pd.DataFrame([[1, 2, 3]], columns=["id", "id", "id_1"])
    assert [n for n, _ in schema(frame)] == ["id", "id_1", "id_1_1"]
    assert resource(frame)["data"] == [{"id": 1, "id_1": 2, "id_1_1": 3}]


@pytest.mark.parametrize(
    ("values", "kind", "cells"),
    [
        ([1, None], "integer", [1, None]),
        ([2**53 - 1, 2**53, -(2**60)], "integer", [2**53 - 1, str(2**53), str(-(2**60))]),
        ([1, 1.5], "number", [1, 1.5]),
        (
            [float("nan"), float("inf"), float("-inf")],
            "number",
            ["NaN", "Infinity", "-Infinity"],
        ),
        ([Decimal("1.5"), Decimal(2**60)], "number", [1.5, str(2**60)]),
        ([np.float64(1.5), np.int64(2)], "number", [1.5, 2]),
        ([True, None], "boolean", [True, None]),
        ([True, 1], "string", [True, 1]),
        ([None], "string", [None]),
        ([date(2020, 1, 2)], "date", ["2020-01-02"]),
        (
            [datetime(2020, 1, 2, 3, 4, 5), datetime(2020, 1, 2, 3, tzinfo=timezone.utc)],
            "datetime",
            ["2020-01-02T03:04:05.000Z", "2020-01-02T03:00:00.000Z"],
        ),
        (
            [datetime(2020, 1, 2, 1, tzinfo=timezone(timedelta(hours=2)))],
            "datetime",
            ["2020-01-01T23:00:00.000Z"],
        ),
        (
            [date(2020, 1, 1), datetime(2020, 1, 1, 0, 0, 0, 5)],
            "datetime",
            ["2020-01-01T00:00:00.000Z", "2020-01-01T00:00:00.000005Z"],
        ),
        ([time(3, 4, 5), time(3, 4, 5, 500000)], "time", ["03:04:05", "03:04:05.5"]),
        (
            [
                timedelta(0),
                timedelta(days=1, hours=2, minutes=3, seconds=4.5),
                -timedelta(seconds=90),
                timedelta(days=2),
            ],
            "duration",
            ["PT0S", "P1DT2H3M4.5S", "-PT1M30S", "P2D"],
        ),
        ([(1, float("nan"))], "array", [[1, "NaN"]]),
        ([{"a": [2**60, date(2020, 1, 1)], 2: None}], "object", None),
        ([b"abc"], "string", ["<3 bytes>"]),
        (["x" * 1000, "y" * 1001], "string", ["x" * 1000, "y" * 999 + "…"]),
        (["a\ud800"], "string", ["a?"]),
    ],
)
def test_values(values, kind, cells):
    if cells is None:
        cells = [{"a": [str(2**60), "2020-01-01"], "2": None}]
    assert column(values) == (kind, cells)


def test_a_missing_value_is_null_in_pandas():
    frame = pd.DataFrame(
        {
            "f": [1.5, np.nan, np.inf],
            "o": pd.Series(["a", np.nan, None], dtype=object),
            "i": pd.array([1, None, 2**60], dtype="Int64"),
            "t": pd.to_datetime(["2020-01-01", None, None]),
            "c": pd.Categorical(["u", None, "v"]),
            "n": pd.Categorical([1, 2, 1]),
            "d": pd.to_timedelta(["1s", None, "2s"]),
            "l": pd.Series([[np.nan], None, []], dtype=object),
        }
    )
    assert [kind for _, kind in schema(frame)] == [
        "number",
        "string",
        "integer",
        "datetime",
        "string",
        "integer",
        "duration",
        "array",
    ]
    data = resource(frame)["data"]
    assert [list(row.values()) for row in data] == [
        [1.5, "a", 1, "2020-01-01T00:00:00.000Z", "u", 1, "PT1S", ["NaN"]],
        [None, None, None, None, None, 2, None, None],
        ["Infinity", None, str(2**60), None, "v", 1, "PT2S", []],
    ]


@pytest.mark.parametrize("make", [pl.DataFrame, pa.table], ids=["polars", "pyarrow"])
def test_nan_is_not_null_outside_pandas(make):
    assert resource(make({"f": [float("nan"), None]}))["data"] == [{"f": "NaN"}, {"f": None}]


def test_pandas_index():
    frame = pd.DataFrame({"v": [1, 2]})
    assert [n for n, _ in schema(frame)] == ["v"]
    assert resource(frame[frame.v > 1])["data"] == [{"index": 1, "v": 2}]
    named = frame.set_index(pd.Index(["a", "b"], name="key"))
    assert schema(named) == [("key", "string"), ("v", "integer")]
    multi = frame.set_index(pd.MultiIndex.from_tuples([("a", 1), ("b", 2)], names=["x", None]))
    assert [n for n, _ in schema(multi)] == ["x", "level_1", "v"]
    clash = pd.DataFrame({"index": [1]}, index=[5])
    assert resource(clash)["data"] == [{"index": 5, "index_1": 1}]


def test_column_labels_are_text():
    assert [n for n, _ in schema(pd.DataFrame([[1, 2]]))] == ["0", "1"]


POLARS = pl.DataFrame(
    {
        "u": pl.Series([1], dtype=pl.UInt64),
        "dec": pl.Series([Decimal("1.5")], dtype=pl.Decimal(10, 2)),
        "d": [date(2020, 1, 1)],
        "ts": [datetime(2020, 1, 1)],
        "t": [time(1, 2, 3)],
        "dur": [timedelta(seconds=1)],
        "l": [[1, 2]],
        "s": [{"a": 1}],
        "c": pl.Series(["x"], dtype=pl.Categorical),
        "b": [b"ab"],
        "n": pl.Series([None], dtype=pl.Null),
    }
)


@pytest.mark.parametrize("data", [POLARS, POLARS.to_arrow()], ids=["polars", "pyarrow"])
def test_typed_frames(data):
    assert [kind for _, kind in schema(data)] == [
        "integer",
        "number",
        "date",
        "datetime",
        "time",
        "duration",
        "array",
        "object",
        "string",
        "string",
        "string",
    ]
    assert list(resource(data)["data"][0].values()) == [
        1,
        1.5,
        "2020-01-01",
        "2020-01-01T00:00:00.000Z",
        "01:02:03",
        "PT1S",
        [1, 2],
        {"a": 1},
        "x",
        "<2 bytes>",
        None,
    ]


def test_arrow_nanoseconds_and_dictionaries():
    data = pa.table(
        {
            "ts": pa.array([1_000_000_001], pa.timestamp("ns", tz="UTC")),
            "d": pa.array([1_000_000_001], pa.duration("ns")),
            "t": pa.array([1_000_000_001], pa.time64("ns")),
            "k": pa.array([7]).dictionary_encode(),
        }
    )
    assert [kind for _, kind in schema(data)] == ["datetime", "duration", "time", "integer"]
    assert list(resource(data)["data"][0].values()) == [
        "1970-01-01T00:00:01.000Z",
        "PT1S",
        "00:00:01",
        7,
    ]


@pytest.mark.parametrize(
    ("rows", "limit", "shown"),
    [(25, 10, 10), (25, 25, 25), (1500, None, 1000), (12_000, 20_000, 10_000), (3, 1, 1)],
)
def test_row_cap(manager, rows, limit, shown):
    kwargs = {} if limit is None else {"limit": limit}
    out = resource({"id": range(rows)}, **kwargs)
    assert out["ganymede"]["rows"] == rows
    assert out["ganymede"]["shown"] == len(out["data"]) == shown
    assert ("page" in out["ganymede"]) == (shown < rows)


def test_byte_cap(manager):
    out = resource({"s": ["é" * 999] * 1000})
    size = sum(
        len(json.dumps(r, ensure_ascii=False, separators=(",", ":")).encode()) + 1
        for r in out["data"]
    )
    assert out["ganymede"]["shown"] == len(out["data"]) < 1000
    assert size <= 1_000_000 < size + size / len(out["data"])
    # One row over the cap is still shown.
    wide = {f"c{i}": "x" * 1000 for i in range(1100)}
    assert resource([wide, wide])["ganymede"]["shown"] == 1


@pytest.mark.parametrize(
    ("kwargs", "error"),
    [
        ({"limit": 0}, ValueError),
        ({"limit": -1}, ValueError),
        ({"limit": True}, TypeError),
        ({"limit": 1.5}, TypeError),
        ({"title": 3}, TypeError),
        ({"columns": "a"}, TypeError),
    ],
)
def test_bad_arguments(kwargs, error):
    with pytest.raises(error):
        ganymede.table(ROWS, **kwargs)


@pytest.mark.parametrize(
    ("data", "error"),
    [
        (3, TypeError),
        ("abc", TypeError),
        (pd.Series([1]), TypeError),
        ([1, 2], TypeError),
        ([{"a": 1}, [2]], TypeError),
        ([[1], {"a": 2}], TypeError),
        ({"a": 1}, TypeError),
        ({"a": [1], "b": [1, 2]}, ValueError),
    ],
)
def test_bad_data(data, error):
    with pytest.raises(error):
        ganymede.table(data)


def test_title(manager):
    out = resource(ROWS, title="Crossings")
    assert out["ganymede"]["title"] == "Crossings"
    assert "title" not in resource(ROWS, title="")["ganymede"]


def test_html_escapes_everything():
    bundle = ganymede.table(
        [{"<a>": "<script>\"&'", "n": {"<": ">"}}], title="<img src=x>"
    )._repr_mimebundle_()
    html = bundle["text/html"]
    for raw in ("<a>", "<script>", "<img", '{"<'):
        assert raw not in html
    assert "<caption>&lt;img src=x&gt;</caption>" in html
    assert "&lt;script&gt;&quot;&amp;&#x27;" in html


def test_text_and_html_of_a_cut_table(manager):
    bundle = ganymede.table(
        [{"id": i, "label": None if i == 1 else "row\n" + str(i)} for i in range(25)],
        limit=10,
        title="T",
    )._repr_mimebundle_()
    assert bundle["text/plain"] == "\n".join(
        [
            'Table "T" (25 rows, 2 columns; 10 shown)',
            "Columns (ranges over the first 10 of 25 rows):",
            "  id     integer  0 to 9",
            "  label  string   9 values, 1 null",
            "Rows:",
            "  0  | 0  | row 0",
            "  1  | 1  |",
            "  2  | 2  | row 2",
            "  …",
            "  23 | 23 | row 23",
            "  24 | 24 | row 24",
        ]
    )
    html = bundle["text/html"]
    # 10 head rows, the "more rows" line and 5 tail rows from the source.
    assert html.count("<tr>") == 1 + 10 + 1 + 5
    assert "… 10 more rows" in html
    assert ">24</td>" in html
    assert repr(ganymede.table(ROWS)).startswith("Table (2 rows, 3 columns)\nColumns:\n")


def test_include_and_exclude():
    table = ganymede.table(ROWS)
    assert list(table._repr_mimebundle_(include=["text/plain"])) == ["text/plain"]
    assert "text/html" not in table._repr_mimebundle_(exclude=["text/html"])


def test_ipython_shows_the_three_representations():
    from IPython.core.formatters import DisplayFormatter

    data, _ = DisplayFormatter().format(ganymede.table(ROWS))
    assert set(data) == {MIME, "text/html", "text/plain"}
    assert data["text/plain"].startswith("Table (")


def test_a_series_is_sliced_by_position(manager):
    # pandas 2 slices a float index by label.
    counts = pd.Series([3, 2, 1], index=[2.5, 1.0, 3.0])
    out = resource({"n": counts}, limit=2)
    assert out["data"] == [{"n": 3}, {"n": 2}]
    channel = manager.open(resource({"n": counts}, limit=1)["ganymede"]["page"])
    assert channel.ask({"offset": 1})["rows"] == [[2], [1]]


@pytest.mark.parametrize("make", [pa.array, lambda v: pa.chunked_array([v])])
def test_a_dict_of_arrow_arrays(make):
    assert column(make([10, 9, None])) == ("integer", [10, 9, None])
    assert column(make(pa.array([1_000_000_001], pa.duration("ns")))) == ("duration", ["PT1S"])


def test_an_integer_too_long_to_write():
    huge = 10**5000
    short = f"<integer of {huge.bit_length():,} bits>"
    assert column([huge, 1])[1] == [short, 1]
    assert column([Decimal(huge)])[1] == [short]
    assert column([{huge: -huge}])[1] == [{short: short}]


def test_long_names_stay_unique_once_clipped():
    names = ["x" * 1000 + "a", "x" * 1000 + "b"]
    out = resource([{names[0]: 1, names[1]: 2}])
    clipped = "x" * 999 + "…"
    assert [f["name"] for f in out["schema"]["fields"]] == [clipped, clipped + "_1"]
    assert out["data"] == [{clipped: 1, clipped + "_1": 2}]


def test_a_title_with_a_lone_surrogate():
    bundle = ganymede.table(ROWS, title="a\ud800")._repr_mimebundle_()
    assert bundle[MIME]["ganymede"]["title"] == "a?"
    assert "<caption>a?</caption>" in bundle["text/html"]
    bundle["text/html"].encode("utf-8")
    bundle["text/plain"].encode("utf-8")


def test_html_cells_are_clipped():
    bundle = ganymede.table([{"v": list(range(1000))}])._repr_mimebundle_()
    cell = bundle["text/html"].split("<td>")[1].split("</td>")[0]
    assert len(cell) == 1000 and cell.endswith("…")


def test_pyarrow_dtypes_are_declared():
    # All null, so only the dtype can say what they are.
    frame = pd.DataFrame(
        {
            "i": pd.array([None], dtype=pd.ArrowDtype(pa.int64())),
            "d": pd.array([None], dtype=pd.ArrowDtype(pa.date32())),
        }
    )
    assert schema(frame) == [("i", "integer"), ("d", "date")]


def test_nesting_is_capped():
    loop = []
    loop.append(loop)
    cell = column([loop])[1][0]
    depth = 0
    while isinstance(cell, list):
        cell, depth = cell[0], depth + 1
    assert (cell, depth) == ("…", 9)


def test_a_datetime_whose_utc_is_past_the_last_year():
    late = datetime(9999, 12, 31, 23, tzinfo=timezone(timedelta(hours=-2)))
    assert column([late])[1] == ["9999-12-31T23:00:00.000Z"]


def test_the_text_summary_is_capped():
    text = repr(ganymede.table([{f"c{i:029d}": "x" * 30 for i in range(20)}] * 5))
    assert len(text) == 4096 and text.endswith("…")


def test_the_text_summary_has_20_columns():
    text = repr(ganymede.table([{f"c{i:02d}": i for i in range(22)}]))
    assert "c19" in text and "c20" not in text
    assert "… 2 more columns" in text
    assert text.splitlines()[-1].endswith("| 19")


def test_numbers_are_grouped_from_10_000():
    text = repr(ganymede.table({"year": [2020, 9999], "n": [10_000, 1_234_567]}))
    assert "2020 to 9999" in text
    assert "10,000 to 1,234,567" in text
