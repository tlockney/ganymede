## 2026-12-15, journal and agent checks as e2e tests (#1203)

Moved by-hand lines from #1203 and #1204 into Playwright tests that run in
Linux CI.

- `e2e/journal.spec.ts`: Open as Notebook survives a rename; Reconnecting…
  and read-only while the room sockets are dropped, then recovery; the
  journal's disabled toolbar actions and ignored a/b/dd; the status line and
  composer line naming an agent while its MCP session is open and then "No
  agent is in the room."; a request's chip reaching "saved", then "answered
  · Go to reply" scrolling to the reply.
- `e2e/agent-rooms.spec.ts` (the #780 and #763 tests load the page from the
  server's own origin with `window.ganymedeUser` set, as the Mac app does, and
  assert the name "Ada Lovelace"; a cross-origin page is credited "a person"):
  an MCP client on `/mcp` runs and adds cells with
  outputs live, Cmd-S clears Edited, reload keeps both edits (#183); the
  `@@changed` line names the person who edited (#780); `ganymede mcp watch`
  prints a line for an @agent request (#763).
- `e2e/agent-panel.spec.ts`: the web agent panel against a scripted
  OpenAI-compatible server (`e2e/mock-llm.ts`, provider "local"): skill_read,
  settings sync across tabs, no agent chunk while off, restart and run-all,
  fold and publish approvals, data_query on CSV, Parquet and JSON with no
  approval, folder confinement and shell_run, reload, New and rename.
- `e2e/duckdb-console.spec.ts`: a console renamed from its header persists.
- The e2e server now starts with `--mcp`. `e2e/mcp-client.ts` and
  `e2e/duckdb-route.ts` are shared helpers; no new dependencies.

Not covered: the model choosing skill_read (the mock only proves the
plumbing); the "saving…" chip state, which is too brief to catch against a real
server (`src/components/JournalView.test.tsx` covers it with a held save); the
read-only notebook guard (#839) and WebKit runs of the Parquet and JSON
queries, because this container has no WebKit and `agent-panel.spec.ts` is
ignored by the webkit-desktop project until it has been run there.

`agent-panel.spec.ts` stays in `WEBKIT_DESKTOP_IGNORE` (playwright.config.ts)
until someone runs it on WebKit; the by-hand lines that name WebKit hosts stay
open. The folder-confinement test runs on a server rooted at the test folder,
so a relative `Users/...` path on a `/`-rooted server is not covered.
