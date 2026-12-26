## 2026-12-26, Python client (#1096)

- `clients/python` is the first part of the Python client: `params()`,
  `result()`, `table()` and `ganymede.table.v1` paging. Its one
  dependency is `comm`. The wheel is not on PyPI and releases don't
  attach it yet.
- The build backend is hatchling: a pure-Python wheel from a `src` layout
  needs only a few lines of `pyproject.toml`.
- The layout of a table's HTML and text follows cdp-kernel's
  `jupyter.table`. Number formats differ: Python writes `1.0` and
  `1.234e-06` where JavaScript writes `1` and `0.000001234`.
- pandas uses NaN for a missing value, so NaN in a pandas column is null.
  Elsewhere it stays `"NaN"`.
- The spec gives `duration` no format. The client writes ISO 8601, as
  Table Schema does, and the kernel sorts durations by length.
- "An integer past 2^53" is read as cdp-kernel reads it: beyond
  2^53 - 1, JavaScript's largest safe integer.
- `_repr_mimebundle_` isn't told the display id. To keep a table's id
  across `update_display`, the client reads it from the message with
  ipykernel's publisher hook, which it registers on each thread. A
  publisher that takes no hooks gives a new table a new id.
- ipykernel's `richInspectVariables` formats a variable without showing
  it, so no table is kept then. The client tells from the call stack.
  Keeping a table when it is published instead would miss a cell's last
  expression: the display hook takes no publish hooks. Stopped at a
  breakpoint, ipykernel can't send the table resource (its repr writes
  `...` for deep values), so the client leaves it out.
- `conformance.rs` runs on `python3` too, except the host API scenario.
  The version is the workspace's, moved by `cargo release` and checked by
  a test.
