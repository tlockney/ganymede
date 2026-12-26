# The Python client

`ganymede` is a small Python package for Ganymede's
[kernel protocols](kernel-protocols.md). It reads a run's parameters,
publishes named results, and shows tables that page through the kernel.
It runs in ipykernel 7, on Python 3.10 or later, and its one dependency is
`comm`. It is pure Python, but the Ganymede apps' Python kernel doesn't
include it yet
([tlockney/ganymede#1096](https://github.com/tlockney/ganymede/issues/1096)
has that step).

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.

## Install

It is not on PyPI, on purpose. Don't `pip install ganymede-client` by
name. Install it into the kernel's Python from a checkout:

```sh
git clone https://github.com/tlockney/ganymede
~/.local/share/venvs/python3/bin/pip install ./ganymede/clients/python
```

With uv, use `uv pip install --python ~/.local/share/venvs/python3
./ganymede/clients/python`. [Other kernels](kernels.md#python-ipykernel)
sets up that environment. pip also takes a URL:

```sh
pip install "ganymede-client @ git+https://github.com/tlockney/ganymede#subdirectory=clients/python"
```

`pip wheel --no-deps ./clients/python` builds a wheel, and pip installs a
wheel from a path or a URL. Releases don't attach one.

## Parameters

`ganymede.params()` returns the run's parameters as a new dict. A run
with no parameters, or a notebook you opened yourself, gives `{}`. A
`GANYMEDE_PARAMS` that isn't a JSON object raises `ValueError`.

```python
import ganymede

params = ganymede.params()
counter = params.get("counter", "Fremont")
days = params.get("days", 30)
print(counter, days)
```

`ganymede execute report.ipynb -p counter="2nd Ave" -p days=7` prints:

```text
2nd Ave 7
```

## Named results

```python
ganymede.result("weekday_drop", -0.19)
```

The cell shows `weekday_drop = -0.19`, and `ganymede execute --results`
reports it:

```json
{"path":"report.ipynb","status":"ok","results":{"weekday_drop":-0.19}}
```

The value becomes JSON. numpy and pandas scalars work, and so do
`datetime`, `date` and `time` (as ISO 8601), `Decimal`, and sets and
tuples (as lists). A `timedelta`, from Python, numpy or pandas, is an
ISO 8601 duration as in a table, such as `P1DT2H`, to the microsecond.
numpy's and pandas' `NaT` are null. `NaN` and infinity raise `ValueError`, since JSON has
neither, and so does a string holding a lone surrogate. A type with no
JSON form raises `TypeError`. In a plain script, with no IPython shell,
`result` prints its line instead.

## Tables

```python
import pandas as pd

df = pd.DataFrame({
    "day": pd.date_range("2026-01-01", periods=100, freq="D").date,
    "count": range(400, 500),
})
ganymede.table(df, title="Crossings", limit=50)
```

The Ganymede apps draw a sortable table. JupyterLab and VS Code show an
HTML table of the first and last rows. Agents and consoles read this:

```text
Table "Crossings" (100 rows, 2 columns; 50 shown)
Columns (ranges over the first 50 of 100 rows):
  day    date     2026-01-01 to 2026-02-19
  count  integer  400 to 449
Rows:
  0  | 2026-01-01 | 400
  1  | 2026-01-02 | 401
  2  | 2026-01-03 | 402
  …
  98 | 2026-04-09 | 498
  99 | 2026-04-10 | 499
```

A table shows as a cell's last expression, or with `display()`.
`ganymede.table` takes:

| Data | Notes |
| --- | --- |
| A list of dicts | The columns are the keys of the first 1,000 rows. |
| A list of lists or tuples | Name the columns with `columns=`. |
| A dict of columns | Every column has the same length. |
| A pandas `DataFrame` | An index other than 0, 1, 2, ... becomes the first columns. Column labels become text. |
| A polars `DataFrame` | |
| A pyarrow `Table` | |

`columns=` picks and orders columns. A name the data doesn't have raises
`ValueError`, except in a list of dicts, which shows nulls for it. `limit=` sets how many rows the
output holds: 1,000 by default, at most 10,000. The output also stops at
1,000,000 bytes of JSON, and a cell of the HTML table at 1,000
characters. `title=` adds a caption.

Values are encoded as [the protocol says](kernel-protocols.md#table-output).
In detail:

- pandas uses `NaN` for a missing value, so in a pandas column `NaN`,
  `NaT` and `NA` are all null. In a list, polars or pyarrow, `NaN` is
  the string `"NaN"`.
- A datetime is written in UTC. One with no time zone is taken as UTC.
- A duration is ISO 8601, such as `P1DT2H`.
- A categorical column holds its values.
- Bytes show as their length, and a value of another type as its text.
  An integer too long for Python to write (over 4,300 digits by default)
  shows as its size in bits.

## Paging

A table with more rows than its output holds is kept in the kernel. The
apps ask for the rest a page at a time, sorted by a column if you click
one, over the `ganymede.table.v1` comm
([Table paging](kernel-protocols.md#table-paging)).

- The kernel keeps the last 16 cut tables it showed. A restart drops
  them. Run the cell again to page.
- A table is the live value. Change a DataFrame in a later cell and its
  pages show the change.
- Sorting covers up to 1,000,000 rows. A page from the first row sorts
  again, so it has the data as it is now.
- Updating a display keeps the table's id, unless another output was
  given that id too: then the new table gets its own.
- Looking at a table in the debugger's variables doesn't keep it. Stopped
  at a breakpoint, you see its HTML and text.

## What isn't there

The client has no host API and no device API, and the Ganymede apps'
Python kernel doesn't bundle it.
[Known gaps](known-gaps.md#kernels) lists both.
