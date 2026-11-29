## 2026-11-29, docs audit for v0.19.1 / ganymede-ui v0.19.0 / cdp-kernel v0.17.0 (#1040)

Audited the VitePress docs under `docs/*.md` (outside the separately tracked
app guide, code primer, and development docs) against `origin/main` after
`ganymede` `v0.19.1`, `ganymede-ui` `v0.19.0`, and `cdp-kernel` `v0.17.0`:

- **`docs/rooms.md`**: Replaced the stale `"The latest release answers 400
  source_hash is required."` note with `"Servers from before 0.12.0..."`,
  dropped the closed `#957` tracking note on iOS recovery copies, fixed the
  `"a kernel that went away"` wording in clean-run stamping, and fixed the
  VitePress anchor to `live-agent-edits.md#_1-who-changed-what`.
- **`docs/roadmap.md` & `docs/known-gaps.md`**: Moved shipped features from
  `ganymede` `v0.19.0`/`v0.19.1`, `ganymede-ui` `v0.19.0`, and `cdp-kernel`
  `v0.17.0` to **Done** (one server per Mac / background LaunchAgent /
  shared `ganymede.toml` / kernel provider socket / menu bar / CLI attach,
  server-side multi-root mounts, recovery copies, visual redesign and editing
  features, local data file loading in `jupyter.sql`, update checks) while
  keeping genuinely open follow-ups accurate (`ganymede-ui#465` iOS
  multi-folder sidebar UI, multi-root LSP disablement, `#316`, `#795`,
  `#816`, `ganymede-ui#301`/`#663`/`#673`/`#678`/`#697`/`#808`). Updated
  `known-gaps.md` for self-contained HTML export, document rooms in the apps,
  and `ganymede-ui#465`.
- **`docs/reference.md`**: Updated `Programs that edit the file` for
  `ganymede-ui` `0.19.0` (`ganymede-ui#902`), documented `mounts`,
  `kernel_providers_socket`, and the Mac app's always-written
  `jpserver-<pid>.json` under `Server info file`, noted multi-root `mounts`
  matching for `ganymede mcp` under `Attaching to a running server`, added
  `mcp watch` to `Commands` and `GANYMEDE_MCP_SKILLS` to `Environment
  variables`, and fixed the VitePress anchor `install.md#_8-update-and-uninstall`.
- **`docs/programs.md`**: Replaced the stale `What's next` section (`#658`
  run copies and `#647` `ganymede execute --grant` already shipped) with
  direct links to `reference.md#run-copies` and
  `reference.md#under-ganymede-execute`.
- **`docs/api.md`**: Added `/api/mounts` to `Every route`, noted `<mount>/<rel>`
  paths and multi-root `mounts` lookup in `jpserver-<pid>.json` under
  `Hear of a write`, and fixed the VitePress anchor
  `embedding.md#seeing-the-server-s-own-writes`.
- **`docs/architecture.md`**: Added `ganymede-host` to the crates table,
  updated `Seams` for `RegisteredKernels`, the kernel provider socket, and
  `MultiRootContents`, updated the Mac app entry for the optional background
  server, and replaced the stale note claiming a native iPad kernel was open
  on the roadmap (`ganymede-ui#765`).
- **`docs/security.md` & `docs/privacy.md`**: Updated `[kernel_providers]`
  background-server wording to present tense and updated the Mac app update
  check cadence to hourly with the optional `Bleeding edge` feed
  (`releases/download/main-build/appcast.xml`).
- **`docs/frontends.md`, `docs/switching.md`, `docs/python-free.md`, and
  `docs/protocol.md`**: Aligned export descriptions with `frontends.md#export`
  (script, Markdown, and Ganymede's self-contained HTML page work; Python
  template exports do not), updated `frontends.md` for `cdp-kernel` 0.8.0+
  reporting `application/typescript` so `jupyterlab-lsp` 5.3 attaches to
  TypeScript notebooks, noted multi-root LSP disablement in `frontends.md`,
  and noted registered kernels in `python-free.md`.
- **`docs/mcp.md`, `docs/data-output.md`, `docs/kernel-provider.md`,
  `docs/host-api.md`, `docs/install.md`, `docs/getting-started.md`,
  `docs/examples.md`, and `docs/why.md`**: Updated multi-root/version-checked
  MCP attach and Mac server info file wording, fixed
  `install.md#_8-update-and-uninstall` in `mcp.md`, closed tracking notes
  (`#647`, `#747`), noted `ganymede-ui` `0.19.0` provider client and in-app
  SQL file loading, noted CLI attach in `install.md`/`getting-started.md`,
  and brought `why.md`'s release arc table up to `0.19.1`.

Verified with `node docs/scripts/check-unreleased.mjs`,
`cd docs && npm ci && npm test && npm run build`, a rendered HTML anchor
check across all built pages, and Rust doc-parity tests.
