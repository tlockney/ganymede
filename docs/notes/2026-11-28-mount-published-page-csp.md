## 2026-11-28, Published-page CSP through connected-machine mounts (#899)

Closes item 2 of #899 (items 1, 3 and 4 shipped in #920). A published page
written by `nb publish` and opened through a connected machine's mount at
`/machines/{id}/files/...` previously received `FILES_CSP` (`sandbox
allow-scripts`), which disabled its Download notebook button.

- `ganymede_gateway::mount::route` now classifies `files/...` as
  `Kind::Files` (alongside `Kind::Page` for `nbconvert/html/...` and
  `Kind::Other` for the rest).
- `Machine::forward` inspects the machine's raw `Content-Security-Policy`
  before `sanitize_response` drops it, recording `upstream_page_csp: bool`
  on `Forwarded`. The header itself is still stripped and never passed
  through.
- `is_page_csp` matches only a single `Content-Security-Policy` header
  carrying an exact `sandbox allow-scripts allow-downloads` directive (in
  either token order), optionally alongside a single `frame-ancestors`
  directive because a real Ganymede server's middleware appends
  `; frame-ancestors <sources>` to every `/files` response. Missing,
  multiple, comma-separated, wider (`allow-same-origin`, `allow-popups`,
  etc.), or custom policies fail closed to `false`.
- `ganymede-server/src/mount/proxy.rs` sets this server's own static
  `PAGE_CSP` for `Kind::Page` and for `Kind::Files` when
  `forwarded.upstream_page_csp` is true, and `FILES_CSP` everywhere else
  (including non-`files/` routes whose upstream sent `PAGE_CSP`). This
  server's `frame_ancestors` middleware then appends its own
  `frame-ancestors`, never the remote machine's.

Tests: `upstream_page_csp_matches_only_the_published_page_sandbox` and
`the_allowlist_is_exact` in `crates/ganymede-gateway/src/mount.rs`;
`files_gets_page_csp_only_when_machine_sent_page_csp` and
`published_page_on_a_real_machine_keeps_allow_downloads` in
`crates/ganymede-gateway/tests/mount.rs`.
