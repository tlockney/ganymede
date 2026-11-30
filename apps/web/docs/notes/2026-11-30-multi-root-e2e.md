## 2026-11-30, multi-root E2E and browser-mode mount removal tests (#1048)

Follow-up from closing #1008 (superseded by #1016, which closed #465 and
landed `MountedFolders.swift` and `App.tsx` mount-removal handling on `main`):

- Ported [`e2e/multi-root.spec.ts`](../../e2e/multi-root.spec.ts) onto `main`,
  running Playwright against a real `ganymede serve --mount Alpha=... --mount Beta=...`
  server serving `--static-dir dist` (verifying the read-only virtual root,
  mount-root action menus without rename/delete, opening/running/saving
  notebooks across mounts, and EmptyState / Example Notebooks routing to a
  writable mount).
- Added a browser-mode reconnect-resync (`diffMounts`) test in
  [`src/App.test.tsx`](../../src/App.test.tsx) confirming that open notebooks
  and DuckDB consoles close when their mount disappears on resync,
  complementing #1016's existing `chrome=native` mount-removal tests.
