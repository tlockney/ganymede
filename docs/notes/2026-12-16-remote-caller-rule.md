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

Tests: `a_remote_caller_never_gets_the_local_link` (mcp.rs) and new cases
in `notebook_open_links_a_proxied_caller_to_the_server_behind_the_proxy`
and `notebook_open_links_a_tailscale_serve_caller_over_https`. The
`X-Forwarded-For` server-link case fails without the change on any OS;
the "no local path" cases can only fail on macOS, where the path link
exists. docs/mcp.md says which headers count.
