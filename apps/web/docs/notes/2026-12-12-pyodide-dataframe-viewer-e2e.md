## 2026-12-12, e2e: a pandas DataFrame in the expanded Variables viewer (#1310)

`e2e/pyodide-dataframe-viewer.spec.ts` runs a four-row pandas DataFrame on
the in-page Pyodide kernel ("This browser", no server, as in
`pyodide-kernel.spec.ts`) and opens it from the Variables view:

- **Table:** the Pyodide inspector adds an `application/vnd.dataresource+json`
  bundle for a DataFrame (`_dataframe_to_table_resource`, no index column),
  so the viewer opens in the interactive Table. The test checks the column
  names, the four rows, a row's cells, and that sorting by `radius_km`
  works both ways.
- **Raw:** pandas' own `_repr_html_` table. A notebook made and run in the
  app is trusted, so the HTML is in the sandboxed output frame
  (`allow-scripts`, no `allow-same-origin`) and the page title doesn't
  change. The untrusted, sanitized path stays covered by
  `variable-viewer.spec.ts` (#1253).

It's a spec of its own, not part of `variable-viewer.spec.ts`, because that
file copies a server notebook before each test and this one needs no server.
