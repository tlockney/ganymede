## 2026-12-24, moves made while the app was closed, and agent databases (#1232)

- `window.ganymedeMoved` now has `at`, when the tab was restored. Without it
  the move counted as made when the page connected, so it could take the
  conversation begun meanwhile in a new notebook at the old path. That holds
  when the moved notebook had no conversation yet. If it had one, the new
  notebook opens that one until the move is applied; this case stays open in
  #1232.
- A conversation's IndexedDB database is deleted when the last entry naming
  its key is removed: not while another entry shares it, a refused removal
  is still stored, or the old map has it. `deleteDatabase` waits for open
  connections by itself.
- Only a trash, or an eviction past 5000 entries, deletes one. A rename
  onto a name that has a conversation still replaces its entry, as before,
  but leaves its database: a move found at launch has no time of its own, so
  nothing says which conversation is newer.
- A folder deleted in the page's sidebar takes along what was kept for it on
  its own server, even when another server was picked before the delete ended.
- The saved tab set keeps a pending move's time (`movedAt`), so it holds
  across launches.
- `agentStorageName` moved to `packages/agent/src/storage-name.ts`, which
  `vite.config.ts` keeps out of the agent's chunks.
- The other cases in #1232 stay open.
