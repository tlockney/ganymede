## 2026-12-16, The MCP journal test calls from a loopback peer (#1152)

After #1156, `notebook_open` gives the path-on-disk app link only to a caller that `connections::is_remote` calls local, and a request with no peer counts as remote. `mcp_journals_into_a_notebook` sent its MCP calls with no peer, so on macOS, the one OS where it checks that link, the link was gone and the test failed on main's macOS e2e job. Pull requests run the e2e job on Linux only (#1117), which is why #1156's own checks passed.

The test now sends every call through `mcp_call_local`, which adds a loopback `ConnectInfo` as the Mac app on the same machine has. The rule in `mcp.rs` is unchanged: a caller with no peer still gets no local link.
