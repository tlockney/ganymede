## 2026-12-24, moves made while the app was closed, and agent databases (#1232)

- `window.ganymedeMoved` now has `at`, when the tab was restored. Without it
  the move counted as made when the page connected, so it could take the
  conversation of a notebook made at the old path meanwhile.
- A conversation's IndexedDB database is deleted with the last entry naming
  its key: not while another entry shares it, a refused removal is still
  stored, or the old map has it. `deleteDatabase` waits for open connections
  by itself.
- `agentStorageName` moved to `packages/agent/src/storage-name.ts`, which
  `vite.config.ts` keeps out of the agent's chunks.
- The other cases in #1232 stay open.
