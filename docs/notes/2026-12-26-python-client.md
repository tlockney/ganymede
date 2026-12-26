## 2026-12-26, Python client (#1096)

- `clients/python` is the first part of the Python client: `params()`,
  `result()`, `table()` and `ganymede.table.v1` paging. Its one
  dependency is `comm`. The wheel is not on PyPI and releases don't
  attach it yet.
- The HTML and text of a table match cdp-kernel's `jupyter.table` for the
  same rows.
- pandas uses NaN for a missing value, so NaN in a pandas column is null.
  Elsewhere it stays `"NaN"`.
- The spec gives `duration` no format. The client writes ISO 8601, as
  Table Schema does, and the kernel sorts durations by length.
- "An integer past 2^53" is read as cdp-kernel reads it: beyond
  2^53 - 1, JavaScript's largest safe integer.
- `_repr_mimebundle_` isn't told the display id. To keep a table's id
  across `update_display`, the client reads it from the message with
  ipykernel's publisher hook. Pyodide's publisher has no hooks, so there
  an update with a new table gets a new id.
- `conformance.rs` runs on `python3` too, except the host API scenario.
  The version is the workspace's, moved by `cargo release` and checked by
  a test.
