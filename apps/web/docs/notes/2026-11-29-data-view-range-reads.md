## 2026-11-29, Data view HTTP Range reads (#678)

Finished the last follow-up in #678 now that Ganymede's `/files/{path}`
streams from disk and answers RFC 9110 `Range` requests
([tlockney/ganymede#875](https://github.com/tlockney/ganymede/issues/875),
shipped in Ganymede 0.13.0):

- Partial previews (`whole = false`, CSV and TSV) in
  [`src/lib/data-read.ts`](../../src/lib/data-read.ts) now send
  `Range: bytes=0-<limit>` (`limit + 1` inclusive bytes) on Ganymede
  backends, preserving any headers and abort `signal` in `settings.init`,
  and no longer refuse files over `MAX_FILE_BYTES` (256 MB) before fetching.
- `206 Partial Content` responses parse `Content-Range`
  (`parseContentRange`), fail closed on present-but-malformed, non-`bytes`,
  unsatisfied, or non-zero-start `Content-Range` headers (while still
  allowing an absent header when stripped by CORS), still stream through
  `readStream` capped at `limit` (defense-in-depth if a proxy ignores the
  end offset), slice `limit + 1` bytes back to `limit`, and compute
  `truncated` from both byte count and `Content-Range` total.
- Empty 0-byte files omit `Range` when `contents.get(..., { content: false })`
  already reports `size === 0` (avoiding a 416 in browser devtools), and a
  `416 Range Not Satisfiable` with `Content-Range: bytes */0` (e.g. when
  size was unknown or the file shrank) returns empty bytes with
  `truncated: false`; any other `416` still fails closed with an error.
- `200 OK` fallbacks (older servers or proxies ignoring `Range`) keep the
  `MAX_FILE_BYTES` ceiling check on `Content-Length`, cap streamed bytes at
  `limit`, cancel the reader, and abort the request's `AbortController`.
- Whole-file reads (`whole = true`: JSON, Parquet, DuckDB console, in-app
  SQL preload) omit `Range` and still refuse files over their cap (and
  `MAX_FILE_BYTES`) before fetching. Also switched to
  `contents.serverSettings ?? services.serverSettings` so `kernels: 'page'`
  mode fetches from the real Ganymede server.
