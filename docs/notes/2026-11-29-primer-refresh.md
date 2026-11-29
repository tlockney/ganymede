## 2026-11-29, refresh Ganymede Code Primer for v0.19 architecture (#1039)

Updated the code primer at `site/book/index.html` and rebuilt
`docs/images/book/cover.png` to describe `main` as of 29 Nov 2026 across
`ganymede` (`v0.19.1`), `ganymede-ui` (`v0.19.0`), and `cdp-kernel`
(`v0.17.0`):

- **Cover & Chapter 1:** updated the "as of" date to `29 Nov 2026`, updated
  repository line/file counts (`ganymede` ~131k lines / `ganymede-server`
  ~60k, `cdp-kernel` 49 `src/` files and 19 runtime modules, `ganymede-ui`
  ~43k lines of Swift), noted the Mac Background Server LaunchAgent and
  kernel provider socket under "Where it runs", added `Mount` to the
  Vocabulary table, and fixed two double-escaped apostrophes in the home
  chapter cards.
- **Chapters 2–4:** updated crate sizes, noted `atomic_write_with` and
  `with_write_hook` pre-rename stamping, `ganymede-gateway` local-plus-gateway
  listing and outage reporting, `RegisteredKernels` origin/unregister/deferred
  start powering the kernel provider socket, `ganymede-api/src/executions.rs`
  execution history ring buffer, `KernelRootResolver` / `shutdown_for_mount`,
  and `ganymede-contents/src/multi.rs` (`MultiRootContents`).
- **Chapters 5–7:** added `mounts.rs`, `kernel_providers.rs`, `stamping.rs` /
  `write_observer.rs` / `path_locks.rs`, `config_file.rs`, `login_path.rs`,
  `update.rs`, and `recovery.rs`; documented default `~` root (refusing
  unusable home or `/`), multiplexed write + mount events on
  `/api/events/subscribe`, embedded-server room locks, guarded run rechecks
  and `ran_source_hash`, `clean_run` cell fingerprinting (`v1:...`), and
  per-mount `Collab` / `FileIds` / `GrantPath` containment.
- **Chapters 8–9:** added `mcp/skills.rs` (MCP Skills extension), sessionless
  MCP `2026-07-28` per-client state with background reaping, multi-root MCP
  and `attach.rs` CLI attachment (`serve`, `ui`, `mcp`), always-written Mac
  `jpserver-<pid>.json` info file, and the new `ganymede-ffi` C ABI functions
  (`ganymede_server_add_mount`/`_remove_mount`/`_mounts`,
  `ganymede_server_set_write_callbacks`, `ganymede_config_read`/`_set`).
- **Chapters 10–12:** added `cdp-kernel` `v0.17.0` browser package-type
  fetching/IndexedDB caching (`src/browser/package-types.ts`),
  `cdp_kernel.state_reset` stderr metadata, lockfile serialization, and
  DuckDB worker failure handling; documented `ganymede-ui` `v0.19.0` visual
  redesign (palette tokens, cell cards, recessed output well, error rail,
  expanded view), room and IndexedDB local recovery, browser/in-app kernel
  SQL file loading (`sql-files.ts`, `sql-preload.ts`), full live Markdown
  preview, server update notices, Mac Background Server LaunchAgent,
  `ThisMacVerifier` / `BackgroundServerRouting`, `KernelProviderClient`,
  `SharedConfig`, `MenuBar`, custom `WorkspaceTabStrip` / `WorkspaceTabHost`
  and unified `PageModel`, redesigned Mac sidebar/toolbar/unified Find tab/
  status bar, redesigned iPad and iPhone `Touch/` chrome, per-remote start
  folder and opt-in device API, and the Bleeding edge Sparkle channel.
- **Chapters 13–14:** added the nightly WebKit/iPad/iPhone Playwright and
  XCUITest/ScreenshotUITests workflows, the multi-root reading path, and
  updated the multi-root open edge now that the server and FFI side shipped.
