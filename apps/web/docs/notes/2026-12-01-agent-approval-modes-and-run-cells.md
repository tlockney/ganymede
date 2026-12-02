## 2026-12-01, Agent approval modes, safety valves, and batched cell runner (#1121)

Replaced the built-in agent's single in-memory `sessionAllowed` boolean with tiered approval modes, tool-scoped per-session grants, runtime safety valves, and a batched `notebook_run_cells` tool (#1121, part of #123).

### What changed

- **Policy and safety-valve engine (`packages/agent/src/policy.ts`, `settings.ts`, `types.ts`, `tools.ts`, `controller.ts`):**
  - Added persisted `approvalMode` (`'ask' | 'notebook' | 'full'`, default `'ask'`) and `maxAutoRuns` (default `8`, clamped `1..50`) to `AgentSettings` without importing any Pi runtime code into `settings.ts`.
  - Replaced blanket `sessionAllowed` with `ApprovalPolicy` supporting three modes: `ask` (prompt on edits, kernel/cells, file writes, shell), `notebook` (auto-apply edits and run cells/kernel code while prompting on file writes and shell), and `full` (also allows workspace file writes and non-destructive shell commands).
  - Scoped **Allow for session** grants by risk class (`kernel`, `file_write`, `shell`) so allowing kernel/cell runs never silently grants workspace file writes or shell access.
  - Added four safety valves: untrusted notebooks (`NotebookTarget.trusted() === false`) disable auto-run and auto-edits with only **Allow once** / **Decline**; a best-effort normalized command matcher on `shell_run` (stripping path prefixes, escapes/quotes, and wrappers like `env`/`nice`/`timeout`/`xargs`, recursing into `sh`/`bash`/`zsh -c`, `eval`, `$()`, and `find -exec`, and skipping `git` global options) pauses on destructive commands (deletes, `truncate`, privilege escalation, disk/process destruction, destructive/remote git ops, pipe-to-shell, recursive `chmod`/`chown`, system/dotfile redirects) even in `full` mode (auto-run kernel code and notebook cells are not parsed); per-request auto-run budget (`maxAutoRuns`) and 3 consecutive execution failures pause auto-run with **Continue auto-run** resetting the turn counters.
  - Added per-session `setApprovalMode()` (instant downgrade/kill-switch clearing session scopes, or live draining of eligible queued approvals/edits on upgrade) and `refreshTargetState()` when notebook trust changes.
- **Batched `notebook_run_cells` tool (`packages/agent/src/tools.ts`, `src/components/NotebookPane.tsx`, `src/App.tsx`):**
  - Added `notebook_run_cells({ indices })` executing existing notebook cells sequentially in a single call (and single approval card when prompting), wired through `NotebookController.runCells` (`NotebookActions.runCells` + `ensureKernel(true)`, updating cell outputs and execution counts in place, stopping on error, and interrupting on abort), with sequential `kernel.requestExecute` fallback when headless.
  - Included code cell execution status (`[N]` vs `unrun`) in `notebook_read` output so the agent can identify un-executed cells reliably.
- **Web and Apple UI (`src/components/AgentPanel.tsx`, `SettingsSheet.tsx`, `src/lib/native.ts`, `apple/Sources/Ganymede/AgentKeys.swift`, `SettingsScreen.swift`, `AgentInspector.swift`):**
  - Added **Approvals** mode picker and **Pause after** auto-run limit controls in web `SettingsSheet` and Apple `AgentSettingsView` (`AgentPanel`).
  - Replaced the static `Auto-run` badge in both web `AgentPanel` and Apple `AgentInspectorView` with an interactive per-session mode switcher (`agent-mode` command), amber safety-valve warning notices on approval cards, and contextual session/continue button labels (hiding session bypass on hard valves).
