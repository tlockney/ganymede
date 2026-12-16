## 2026-12-16, MCP tests that check the app link call from a loopback peer (#1152)

After #1156, `notebook_open` gives the path-on-disk app link only to a caller that `connections::is_remote` calls local, and a request with no peer counts as remote. `mcp_journals_into_a_notebook` (http.rs) and `multi_root_mcp_lists_searches_publishes_and_scopes_dir_meta` (multiroot.rs) sent their MCP calls with no peer, so on macOS, the one OS where they check that link, the link was gone and main's macOS e2e job failed. Main's run stopped at the first; the second showed up once the first passed. Pull requests run the e2e job on Linux only (#1117), which is why #1156's own checks passed.

The journal test now sends every call through `mcp_call_local`, and multiroot.rs's `mcp_post` now sends every call that way. Both add a loopback `ConnectInfo`, as a client on the same machine has. The rule in `mcp.rs` is unchanged: a caller with no peer still gets no local link.
