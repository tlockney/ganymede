"""Table output: rows and columns as one MIME bundle every reader can show.

The rules are the "Table output" section of Ganymede's
``docs/kernel-protocols.md``; the layout of the HTML and text follows
cdp-kernel's ``jupyter.table``.
"""

from __future__ import annotations

import html
import json
import math
import re
import sys
from collections.abc import Callable, Mapping, Sequence
from datetime import date, datetime, time, timedelta, timezone
from decimal import Decimal
from typing import Any

from . import _paging

TABLE_MIME = "application/vnd.dataresource+json"
DEFAULT_LIMIT = 1000
MAX_LIMIT = 10_000
MAX_BYTES = 1_000_000
MAX_CELL = 1000
_MAX_SAFE = 2**53 - 1
_HTML_ALL, _HTML_HEAD, _HTML_TAIL = 20, 10, 5
_TEXT_HEAD, _TEXT_TAIL, _TEXT_COLUMNS, _TEXT_MAX = 3, 2, 20, 4096
_NUMERIC = ("integer", "number")


class Source:
    """A table's columns and a way to read its rows, which may change later.

    ``read(start, end, columns)`` returns the rows ``start:end`` as
    sequences holding the columns at the positions ``columns`` (all when
    None). ``total()`` is the row count now.
    """

    def __init__(
        self,
        names: list[str],
        declared: list[str | None],
        total: Callable[[], int],
        read: Callable[[int, int, Sequence[int] | None], list[Sequence[Any]]],
        nan_is_null: bool = False,
    ) -> None:
        self.names = names
        self.declared = declared
        self.total = total
        self.read = read
        self.nan_is_null = nan_is_null


# --- Sources -----------------------------------------------------------------


def _pick(available: list[Any], columns: Sequence[Any] | None) -> list[int]:
    """The positions of ``columns`` (all when None) among ``available``."""
    if columns is None:
        return list(range(len(available)))
    labels = [str(a) for a in available]
    out = []
    for column in columns:
        if str(column) not in labels:
            raise ValueError(f"ganymede.table: no column {str(column)!r}")
        out.append(labels.index(str(column)))
    return out


def _locate(labels: list[Any], at: int, label: Any) -> int:
    """Where the column ``label``, first seen at ``at``, is now."""
    if at < len(labels) and labels[at] is label or at < len(labels) and labels[at] == label:
        return at
    for i, other in enumerate(labels):
        if other is label or other == label:
            return i
    raise ValueError(f"the column {str(label)!r} is gone: run the cell again")


def _default_index(pd: Any, index: Any) -> bool:
    return (
        isinstance(index, pd.RangeIndex)
        and index.start == 0
        and index.step == 1
        and index.name is None
    )


def _pandas_declared(dtype: Any) -> str | None:
    """A pandas dtype as a Table Schema type, or None to infer it from values."""
    categories = getattr(dtype, "categories", None)
    if categories is not None:
        return _pandas_declared(categories.dtype)
    name = str(dtype)
    if name.endswith("[pyarrow]"):
        return _arrow_declared(name.removesuffix("[pyarrow]"))
    return {
        "i": "integer",
        "u": "integer",
        "f": "number",
        "b": "boolean",
        "M": "datetime",
        "m": "duration",
        "c": "string",
    }.get(getattr(dtype, "kind", "O"))


def _from_pandas(pd: Any, frame: Any, columns: Sequence[Any] | None) -> Source:
    labels = list(frame.columns)
    chosen = [(i, labels[i]) for i in _pick(labels, columns)]
    levels = 0 if _default_index(pd, frame.index) else frame.index.nlevels
    index_names = []
    for i in range(levels):
        name = frame.index.names[i]
        if name is None:
            name = "index" if levels == 1 else f"level_{i}"
        index_names.append(str(name))
    declared = [_pandas_declared(frame.index.get_level_values(i).dtype) for i in range(levels)]
    declared += [_pandas_declared(frame.dtypes.iloc[i]) for i, _ in chosen]

    def read(start: int, end: int, wanted: Sequence[int] | None) -> list[Sequence[Any]]:
        if levels and frame.index.nlevels != levels:
            raise ValueError("the table's index changed: run the cell again")
        now = list(frame.columns)
        part = slice(start, end)
        values = []
        for c in range(levels + len(chosen)) if wanted is None else wanted:
            if c < levels:
                values.append(frame.index[part].get_level_values(c).tolist())
            else:
                at, label = chosen[c - levels]
                values.append(frame.iloc[part, _locate(now, at, label)].tolist())
        if not values:
            return [() for _ in range(len(frame.index[part]))]
        return list(zip(*values, strict=True))

    names = index_names + [str(label) for _, label in chosen]
    return Source(names, declared, lambda: len(frame), read, nan_is_null=True)


def _polars_declared(dtype: Any) -> str | None:
    text = str(dtype)
    for pattern, kind in (
        (r"^(List|Array)\b", "array"),
        (r"^Struct\b", "object"),
        (r"^U?Int\d", "integer"),
        (r"^(Float\d|Decimal)", "number"),
        (r"^Boolean", "boolean"),
        (r"^Datetime", "datetime"),
        (r"^Date$", "date"),
        (r"^Time$", "time"),
        (r"^Duration", "duration"),
        (r"^(String|Utf8|Categorical|Enum|Binary|Null)", "string"),
    ):
        if re.match(pattern, text):
            return kind
    return None


def _from_polars(frame: Any, columns: Sequence[Any] | None) -> Source:
    labels = list(frame.columns)
    chosen = [(i, labels[i]) for i in _pick(labels, columns)]
    declared = [_polars_declared(frame.dtypes[i]) for i, _ in chosen]

    def read(start: int, end: int, wanted: Sequence[int] | None) -> list[Sequence[Any]]:
        now = list(frame.columns)
        values = []
        for c in range(len(chosen)) if wanted is None else wanted:
            at, label = chosen[c]
            series = frame.to_series(_locate(now, at, label))
            values.append(series.slice(start, max(0, end - start)).to_list())
        if not values:
            return [() for _ in range(max(0, min(end, frame.height) - start))]
        return list(zip(*values, strict=True))

    return Source([label for _, label in chosen], declared, lambda: frame.height, read)


def _arrow_declared(name: str) -> str | None:
    """An Arrow type's name as a Table Schema type."""
    for pattern, kind in (
        (r"^dictionary<values=(\w+)", ""),
        (r"^(large_|fixed_size_)?list", "array"),
        (r"^(struct|map|dense_union|sparse_union)", "object"),
        (r"^u?int\d", "integer"),
        (r"^(halffloat|float|double|decimal)", "number"),
        (r"^bool", "boolean"),
        (r"^timestamp", "datetime"),
        (r"^date", "date"),
        (r"^time", "time"),
        (r"^duration", "duration"),
        (
            r"^(large_)?(string|binary|utf8)|^(string_view|binary_view|fixed_size_binary|null)",
            "string",
        ),
    ):
        match = re.match(pattern, name)
        if match:
            return _arrow_declared(match[1]) if kind == "" else kind
    return None


def _arrow_values(pa: Any, column: Any) -> list[Any]:
    """An Arrow array's values as Python's."""
    # Nanoseconds don't fit Python's datetime, so read them as microseconds.
    kind = column.type
    if getattr(kind, "unit", None) == "ns":
        if pa.types.is_timestamp(kind):
            column = column.cast(pa.timestamp("us", tz=kind.tz), safe=False)
        elif pa.types.is_duration(kind):
            column = column.cast(pa.duration("us"), safe=False)
        elif pa.types.is_time(kind):
            column = column.cast(pa.time64("us"), safe=False)
    return column.to_pylist()


def _from_arrow(pa: Any, table: Any, columns: Sequence[Any] | None) -> Source:
    labels = list(table.column_names)
    chosen = _pick(labels, columns)

    def read(start: int, end: int, wanted: Sequence[int] | None) -> list[Sequence[Any]]:
        part = table.slice(start, max(0, end - start))
        at = chosen if wanted is None else [chosen[c] for c in wanted]
        if not at:
            return [() for _ in range(part.num_rows)]
        return list(zip(*[_arrow_values(pa, part.column(i)) for i in at], strict=True))

    declared = [_arrow_declared(str(table.schema.types[i])) for i in chosen]
    return Source([labels[i] for i in chosen], declared, lambda: table.num_rows, read)


def _is_column(value: Any) -> bool:
    return (
        not isinstance(value, (str, bytes, Mapping))
        and hasattr(value, "__len__")
        and hasattr(value, "__getitem__")
    )


def _slice(column: Any, start: int, end: int) -> list[Any]:
    """The values at the positions ``start:end`` of a dict's column."""
    pa = sys.modules.get("pyarrow")
    if pa is not None and isinstance(column, (pa.Array, pa.ChunkedArray)):
        return _arrow_values(pa, column.slice(start, max(0, end - start)))
    # A pandas Series slices some indexes by label: iloc is by position.
    return list(getattr(column, "iloc", column)[start:end])


def _from_columns(data: Mapping[Any, Any], columns: Sequence[Any] | None) -> Source:
    keys = list(data)
    chosen = [keys[i] for i in _pick(keys, columns)]

    def total() -> int:
        lengths = {len(data[k]) for k in chosen}
        if len(lengths) > 1:
            raise ValueError("ganymede.table: the columns have different lengths")
        return lengths.pop() if lengths else 0

    for key in chosen:
        if not _is_column(data[key]):
            raise TypeError(f"ganymede.table: column {str(key)!r} is not a sequence of values")
    total()

    def read(start: int, end: int, wanted: Sequence[int] | None) -> list[Sequence[Any]]:
        end = min(end, total())
        at = chosen if wanted is None else [chosen[c] for c in wanted]
        if not at:
            return [() for _ in range(max(0, end - start))]
        return list(zip(*[_slice(data[k], start, end) for k in at], strict=True))

    return Source([str(k) for k in chosen], [None] * len(chosen), total, read)


def _from_rows(rows: Sequence[Any], columns: Sequence[Any] | None) -> Source:
    first = next((row for row in rows if row is not None), None)
    if first is None or isinstance(first, Mapping):
        if columns is None:
            seen: dict[Any, None] = {}
            for row in rows[:DEFAULT_LIMIT]:
                if isinstance(row, Mapping):
                    seen.update(dict.fromkeys(row))
            keys = list(seen)
        else:
            keys = list(columns)

        def cells(row: Any, wanted: Sequence[int] | None) -> Sequence[Any]:
            if row is not None and not isinstance(row, Mapping):
                raise TypeError("ganymede.table: every row must be a dict, like the first")
            at = keys if wanted is None else [keys[c] for c in wanted]
            return [None if row is None else row.get(k) for k in at]

    elif isinstance(first, (list, tuple)):
        width = max((len(r) for r in rows[:DEFAULT_LIMIT] if r is not None), default=0)
        keys = list(range(width)) if columns is None else list(columns)

        def cells(row: Any, wanted: Sequence[int] | None) -> Sequence[Any]:
            if row is not None and not isinstance(row, (list, tuple)):
                raise TypeError("ganymede.table: every row must be a list, like the first")
            at = range(len(keys)) if wanted is None else wanted
            return [row[c] if row is not None and c < len(row) else None for c in at]

    else:
        raise TypeError("ganymede.table: a list of rows must hold dicts or lists")

    def read(start: int, end: int, wanted: Sequence[int] | None) -> list[Sequence[Any]]:
        return [cells(row, wanted) for row in rows[start:end]]

    return Source([str(k) for k in keys], [None] * len(keys), lambda: len(rows), read)


def table_source(data: Any, columns: Sequence[Any] | None = None) -> Source:
    """The columns and rows of any value ``table()`` takes."""
    pd = sys.modules.get("pandas")
    if pd is not None and isinstance(data, pd.DataFrame):
        return _from_pandas(pd, data, columns)
    pl = sys.modules.get("polars")
    if pl is not None and isinstance(data, pl.DataFrame):
        return _from_polars(data, columns)
    pa = sys.modules.get("pyarrow")
    if pa is not None and isinstance(data, pa.Table):
        return _from_arrow(pa, data, columns)
    if isinstance(data, Mapping):
        return _from_columns(data, columns)
    if isinstance(data, (list, tuple)):
        return _from_rows(data, columns)
    raise TypeError(
        "ganymede.table takes a list of dicts, a list of lists, a dict of columns, "
        f"or a pandas, polars or pyarrow table, not {type(data).__name__}"
    )


def unique_names(names: list[str]) -> list[str]:
    """Column names made unique: the second ``id`` is ``id_1``."""
    seen: set[str] = set()
    out = []
    for name in names:
        unique, i = name, 1
        while unique in seen:
            unique, i = f"{name}_{i}", i + 1
        seen.add(unique)
        out.append(unique)
    return out


# --- Values ------------------------------------------------------------------


def _clip(text: str, limit: int = MAX_CELL) -> str:
    text = text[: limit - 1] + "…" if len(text) > limit else text
    try:
        text.encode("utf-8")
    except UnicodeEncodeError:
        # A lone surrogate can't be sent as UTF-8.
        text = text.encode("utf-8", "replace").decode("utf-8")
    return text


def _normalize(value: Any) -> Any:
    """A numpy, pandas or wrapper value as a plain Python one (None if missing)."""
    pd = sys.modules.get("pandas")
    if pd is not None and (value is pd.NA or value is pd.NaT):
        return None
    np = sys.modules.get("numpy")
    if np is not None:
        if isinstance(value, np.ndarray):
            if value.dtype.kind in "Mm":
                return [_normalize(v) for v in value] if value.ndim else _normalize(value[()])
            return value.tolist()
        if isinstance(value, np.datetime64):
            return value.astype("datetime64[us]").item()
        if isinstance(value, np.timedelta64):
            return value.astype("timedelta64[us]").item()
        if isinstance(value, np.generic):
            unwrapped = value.item()
            return float(value) if isinstance(unwrapped, np.floating) else unwrapped
    return value


def _utc(value: datetime) -> str:
    """ISO 8601 in UTC. A datetime with no time zone is taken as UTC."""
    if value.utcoffset() is not None:
        try:
            value = value.astimezone(timezone.utc)
        except OverflowError:
            pass
    fraction = f"{value.microsecond:06d}"
    if fraction.endswith("000"):
        fraction = fraction[:3]
    return (
        f"{value.year:04d}-{value.month:02d}-{value.day:02d}"
        f"T{value.hour:02d}:{value.minute:02d}:{value.second:02d}.{fraction}Z"
    )


def _clock(value: time) -> str:
    text = f"{value.hour:02d}:{value.minute:02d}:{value.second:02d}"
    if value.microsecond:
        text += f".{value.microsecond:06d}".rstrip("0")
    return text


def _duration(value: timedelta) -> str:
    """ISO 8601, which is what Table Schema's ``duration`` holds."""
    micros = (value.days * 86_400 + value.seconds) * 1_000_000 + value.microseconds
    sign, micros = ("-" if micros < 0 else ""), abs(micros)
    seconds, micros = divmod(micros, 1_000_000)
    days, seconds = divmod(seconds, 86_400)
    hours, seconds = divmod(seconds, 3600)
    minutes, seconds = divmod(seconds, 60)
    clock = f"{hours}H" if hours else ""
    clock += f"{minutes}M" if minutes else ""
    if micros:
        clock += f"{seconds}." + f"{micros:06d}".rstrip("0") + "S"
    elif seconds or not (clock or days):
        clock += f"{seconds}S"
    return f"{sign}P" + (f"{days}D" if days else "") + (f"T{clock}" if clock else "")


def _digits(value: int) -> str:
    try:
        return str(int(value))
    except ValueError:
        # Past sys.get_int_max_str_digits(), 4,300 digits by default.
        return f"<integer of {value.bit_length():,} bits>"


def _integer(value: int) -> int | str:
    return int(value) if -_MAX_SAFE <= value <= _MAX_SAFE else _digits(value)


def _number(value: float) -> float | str:
    if math.isnan(value):
        return "NaN"
    if math.isinf(value):
        return "Infinity" if value > 0 else "-Infinity"
    return float(value)


def encode_value(value: Any, kind: str, nan_is_null: bool = False, depth: int = 0) -> Any:
    """One cell as Table Schema JSON, for a column of type ``kind``.

    ``nan_is_null`` is for pandas, which uses NaN for a missing value. It
    applies to the cell itself, not to values nested inside it.
    """
    value = _normalize(value)
    if value is None:
        return None
    if isinstance(value, bool):
        return bool(value)
    if isinstance(value, int):
        return _integer(value)
    if isinstance(value, (float, Decimal)):
        if nan_is_null and value != value:
            return None
        if isinstance(value, Decimal) and value.is_finite() and value == value.to_integral_value():
            return _integer(int(value))
        return _number(float(value))
    if isinstance(value, str):
        return _clip(str.__str__(value))
    if isinstance(value, datetime):
        return _utc(value)
    if isinstance(value, date):
        if kind == "datetime":
            return _utc(datetime(value.year, value.month, value.day))
        return value.isoformat()
    if isinstance(value, time):
        return _clock(value)
    if isinstance(value, timedelta):
        return _duration(value)
    if isinstance(value, (bytes, bytearray, memoryview)):
        return f"<{memoryview(value).nbytes} bytes>"
    if depth > 8:
        return "…"
    if isinstance(value, Mapping):
        return {
            _clip(_digits(k) if type(k) is int else str(k)): encode_value(v, "", depth=depth + 1)
            for k, v in value.items()
        }
    if isinstance(value, (list, tuple, set, frozenset)):
        return [encode_value(v, "", depth=depth + 1) for v in value]
    return _clip(str(value))


def encode_row(source: Source, fields: list[dict[str, str]], row: Sequence[Any]) -> list[Any]:
    """A row as the output encodes it: one value a field, in field order."""
    return [
        encode_value(value, field["type"], source.nan_is_null)
        for field, value in zip(fields, row, strict=True)
    ]


def _infer(values: list[Any], nan_is_null: bool) -> str:
    kinds: set[str] = set()
    for value in values:
        value = _normalize(value)
        if value is None or (nan_is_null and isinstance(value, float) and value != value):
            continue
        if isinstance(value, bool):
            kinds.add("boolean")
        elif isinstance(value, int):
            kinds.add("integer")
        elif isinstance(value, (float, Decimal)):
            kinds.add("number")
        elif isinstance(value, datetime):
            kinds.add("datetime")
        elif isinstance(value, date):
            kinds.add("date")
        elif isinstance(value, time):
            kinds.add("time")
        elif isinstance(value, timedelta):
            kinds.add("duration")
        elif isinstance(value, (list, tuple, set, frozenset)):
            kinds.add("array")
        elif isinstance(value, Mapping):
            kinds.add("object")
        else:
            kinds.add("string")
    if len(kinds) == 1:
        return kinds.pop()
    if kinds == {"integer", "number"}:
        return "number"
    if kinds == {"date", "datetime"}:
        return "datetime"
    return "string"


def fields_of(source: Source, rows: list[Sequence[Any]]) -> list[dict[str, str]]:
    """Each column's name and Table Schema type: declared, or inferred."""
    # Clipped first: two long names may be the same once clipped.
    return [
        {
            "name": name,
            "type": source.declared[i] or _infer([r[i] for r in rows], source.nan_is_null),
        }
        for i, name in enumerate(unique_names([_clip(n) for n in source.names]))
    ]


# --- The bundle --------------------------------------------------------------


def _dumps(value: Any) -> str:
    return json.dumps(value, ensure_ascii=False, separators=(",", ":"), allow_nan=False)


def _count(n: int, noun: str) -> str:
    return f"{n:,} {noun if n == 1 else noun + 's'}"


def _cell_text(value: Any) -> str:
    return value if isinstance(value, str) else _dumps(value)


def _short(value: Any) -> str:
    if value is None:
        return ""
    return _clip(re.sub(r"\s+", " ", _cell_text(value)), 30)


def _grouped(n: float) -> str:
    # Grouping only from 10,000, so years read as years.
    if float(n).is_integer():
        return f"{int(n):,}" if abs(n) >= 10_000 else str(int(n))
    return f"{n:.6g}"


def _stats(rows: list[list[Any]], i: int, kind: str) -> str:
    values = [row[i] for row in rows if row[i] is not None]
    nulls = len(rows) - len(values)
    text = ""
    if values:
        if kind in _NUMERIC:
            numbers = []
            for v in values:
                try:
                    n = float(v)
                except (TypeError, ValueError):
                    continue
                if math.isfinite(n):
                    numbers.append(n)
            if numbers:
                low, high = min(numbers), max(numbers)
                text = _grouped(low) if low == high else f"{_grouped(low)} to {_grouped(high)}"
        elif kind in ("date", "datetime", "time"):
            ordered = sorted((str(v) for v in values), key=lambda s: s.rstrip("Z"))
            text = ordered[0] if ordered[0] == ordered[-1] else f"{ordered[0]} to {ordered[-1]}"
        elif kind == "boolean":
            true = sum(1 for v in values if v is True)
            text = f"{true} true, {len(values) - true} false"
        else:
            text = _count(len({_cell_text(v) for v in values}), "value")
    return ", ".join(part for part in (text, _count(nulls, "null") if nulls else "") if part)


def _html_table(
    fields: list[dict[str, str]],
    head: list[list[Any]],
    tail: list[list[Any]],
    total: int,
    title: str | None,
) -> str:
    out = ["<table>"]
    if title:
        out.append(f"<caption>{html.escape(title)}</caption>")
    out.append("<thead><tr>")
    for field in fields:
        name, kind = html.escape(field["name"]), html.escape(field["type"])
        out.append(f"<th>{name}<br><small>{kind}</small></th>")
    out.append("</tr></thead><tbody>")

    def row(values: list[Any]) -> str:
        cells = []
        for field, value in zip(fields, values, strict=True):
            text = "" if value is None else _clip(_cell_text(value))
            align = ' style="text-align:right"' if field["type"] in _NUMERIC else ""
            cells.append(f"<td{align}>{html.escape(text)}</td>")
        return f"<tr>{''.join(cells)}</tr>"

    out.extend(row(r) for r in head)
    hidden = total - len(head) - len(tail)
    if hidden > 0:
        span = max(1, len(fields))
        out.append(f'<tr><td colspan="{span}">… {_count(hidden, "more row")}</td></tr>')
    out.extend(row(r) for r in tail)
    out.append("</tbody></table>")
    return "".join(out)


def _text_summary(
    fields: list[dict[str, str]],
    encoded: list[list[Any]],
    tail: list[list[Any]],
    total: int,
    title: str | None,
) -> str:
    shown = len(encoded)
    name = f'Table "{_clip(title, 80)}"' if title else "Table"
    cut = f"; {shown:,} shown" if shown < total else ""
    lines = [f"{name} ({_count(total, 'row')}, {_count(len(fields), 'column')}{cut})"]
    if fields:
        ranges = f" (ranges over the first {shown:,} of {total:,} rows)" if shown < total else ""
        lines.append(f"Columns{ranges}:")
        first = fields[:_TEXT_COLUMNS]
        name_width = min(30, max(len(f["name"]) for f in first))
        type_width = max(len(f["type"]) for f in first)
        for i, f in enumerate(first):
            label = _clip(f["name"], 30).ljust(name_width)
            stats = _stats(encoded, i, f["type"])
            lines.append(f"  {label}  {f['type'].ljust(type_width)}  {stats}".rstrip())
        if len(fields) > _TEXT_COLUMNS:
            lines.append(f"  … {_count(len(fields) - _TEXT_COLUMNS, 'more column')}")
        split = total > _TEXT_HEAD + _TEXT_TAIL
        head = encoded[: _TEXT_HEAD if split else total]
        numbered = list(enumerate(head))
        numbered += [(total - len(tail) + i, r) for i, r in enumerate(tail)]
        if numbered:
            lines.append("Rows:")
            cells = [[str(n), *map(_short, r[:_TEXT_COLUMNS])] for n, r in numbered]
            widths = [max(len(row[i]) for row in cells) for i in range(len(cells[0]))]
            table = [
                "  " + " | ".join(c.ljust(w) for c, w in zip(row, widths, strict=True)).rstrip()
                for row in cells
            ]
            if tail:
                table.insert(len(head), "  …")
            lines.extend(table)
    text = "\n".join(lines)
    return text[: _TEXT_MAX - 1] + "…" if len(text) > _TEXT_MAX else text


class Table:
    """A table ready to display, made by :func:`table`.

    It shows as a cell's last expression and with ``display()``. A table
    cut by the row cap is kept for paging when it is shown, so one that is
    built and never shown isn't kept.
    """

    def __init__(self, source: Source, limit: int, title: str | None) -> None:
        total = source.total()
        raw = source.read(0, min(limit, total), None)
        fields = fields_of(source, raw)

        data: list[dict[str, Any]] = []
        encoded: list[list[Any]] = []
        size = 0
        for row in raw:
            values = encode_row(source, fields, row)
            item = {f["name"]: v for f, v in zip(fields, values, strict=True)}
            size += len(_dumps(item).encode("utf-8")) + 1
            if size > MAX_BYTES and data:
                break
            data.append(item)
            encoded.append(values)

        def read(start: int, end: int) -> list[list[Any]]:
            return [encode_row(source, fields, r) for r in source.read(start, end, None)]

        head = encoded[: _HTML_HEAD if total > _HTML_ALL else total]
        tail = read(total - _HTML_TAIL, total) if total > _HTML_ALL else []
        text_tail: list[list[Any]] = []
        if total > _TEXT_HEAD + _TEXT_TAIL:
            text_tail = tail[-_TEXT_TAIL:] if tail else read(total - _TEXT_TAIL, total)

        counts: dict[str, Any] = {"rows": total, "shown": len(data)}
        if title:
            counts["title"] = _clip(title)
        self._resource: dict[str, Any] = {
            "schema": {"fields": fields},
            "data": data,
            "ganymede": counts,
        }
        self._html = _html_table(fields, head, tail, total, counts.get("title"))
        self._text = _text_summary(fields, encoded, text_tail, total, title)
        self._source = source
        self._fields = fields
        self._cut = len(data) < total
        self._page: str | None = None

    def __repr__(self) -> str:
        return self._text

    def _repr_mimebundle_(self, include: Any = None, exclude: Any = None) -> dict[str, Any]:
        resource = self._resource
        inspecting = _paging.inspecting()
        if self._cut and not inspecting:
            page = _paging.keep(self)
            resource = {**resource, "ganymede": {**resource["ganymede"], "page": page}}
        bundle = {TABLE_MIME: resource, "text/html": self._html, "text/plain": self._text}
        if inspecting == "stopped":
            # ipykernel reads the debugger's repr of the bundle, which writes
            # "..." for deep values, and then sends no reply.
            del bundle[TABLE_MIME]
        return {
            k: v
            for k, v in bundle.items()
            if (not include or k in include) and (not exclude or k not in exclude)
        }


def table(
    data: Any,
    *,
    columns: Sequence[Any] | None = None,
    limit: int = DEFAULT_LIMIT,
    title: str | None = None,
) -> Table:
    """``data`` as a Ganymede table.

    Args:
        data: a list of dicts, a list of lists (name them with
            ``columns``), a dict of columns, or a pandas DataFrame, polars
            DataFrame or pyarrow Table. A pandas index other than the
            default 0, 1, 2, ... becomes the first column or columns.
        columns: the columns to show, in order. For a list of lists, the
            names of the positions. A list of dicts shows nulls for a
            name that no row has.
        limit: how many rows to put in the output, from 1; more than
            10,000 is 10,000. The output also stops at 1,000,000 bytes of
            JSON. The rest is paged through the kernel.
        title: a caption.

    Raises:
        TypeError: ``data`` isn't a table, or an argument has the wrong type.
        ValueError: a bad ``limit``, an unknown column, or columns of
            different lengths.
    """
    if isinstance(limit, bool) or not isinstance(limit, int):
        raise TypeError("ganymede.table: limit must be a whole number")
    if limit < 1:
        raise ValueError("ganymede.table: limit must be 1 or more")
    if title is not None and not isinstance(title, str):
        raise TypeError("ganymede.table: title must be a string")
    if isinstance(columns, str):
        raise TypeError("ganymede.table: columns must be a list of names")
    return Table(table_source(data, columns), min(limit, MAX_LIMIT), title or None)
