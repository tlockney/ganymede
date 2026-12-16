## 2026-12-16, One rule for remote callers in notebook_open links (#1152)

`notebook_open`'s app link (`caller_url` in `mcp.rs`) and the
`remote_connections` count (`connections::is_remote`) had two rules for
"this caller is on another machine". With `trust_xheaders` on, a proxy on
this machine that sent `X-Forwarded-For` but no `X-Forwarded-Proto`
counted as remote but got a `path=` link to a file on the server's
machine (on macOS), and a loopback caller with a `Tailscale-User-Login`
the server doesn't allow did the same.

Now:

- A trusted `X-Forwarded-For` whose first hop isn't loopback marks the
  request as proxied, like `X-Forwarded-Proto` and `X-Scheme`, so the
  link uses `Host` (`connections::forwarded_from_elsewhere`, shared).
- Whatever `reach` decides, a caller `request_is_remote` counts as remote
  never gets `Reach::Local` (`local_only_when_not_remote`): with no usable
  `Host`, it gets no link. A disallowed tailnet login still gets no server
  link.

Tests: `a_caller_the_connection_count_calls_remote_never_gets_the_local_link`
(mcp.rs, through `caller_reach`, the body of `caller_url` moved into a
function of the request parts) fails without the guard on any OS, at the
disallowed-login case; `a_remote_caller_never_gets_the_local_link`
covers the guard itself. New cases in
`notebook_open_links_a_proxied_caller_to_the_server_behind_the_proxy`
(the `X-Forwarded-For` server link, which fails without the change) and
`notebook_open_links_a_tailscale_serve_caller_over_https` (macOS only,
where the path link exists). An HTTP request with no peer address now
counts as remote, as in the connection count, so it gets no local link;
the server always has the address. docs/mcp.md says which headers count.
