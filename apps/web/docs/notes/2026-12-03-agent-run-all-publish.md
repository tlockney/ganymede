## 2026-12-03, Agent: run all, collapse and publish (#1150)

The journal skill's Finish and Publish steps asked the person to do the two things the agent couldn't: restart the kernel and press Publish as Web Page. The agent could run cells in batches, but a clean-start run meant restarting by hand first, and it could not make the page at all. Three changes close that: `notebook_run_all`, a `collapse` option on `notebook_edit`, and `notebook_publish`.

### What changed

- `notebook_run_all` takes no arguments and runs sequentially. It restarts the kernel and runs every cell in order, updating outputs in place, and stops at the first error with that cell's index. It prefers the host's `restartAndRunAll` hook so the run goes through the pane; without one it calls `kernel.restart()` and runs each index against the restarted kernel. That loop is `runCellsWithKernel`, factored out of `notebook_run_cells`' fallback so the two tools share it. The result text is `Restarted the kernel. ` followed by the per-cell summary; a restart that fails reports `Could not restart the kernel and run all cells: <message>` with no prefix, because no cell ran.
- `notebook_edit` gains `collapse: opt(bool())` on `insert` and `replace` of a code cell. It sets JupyterLab's own `metadata.jupyter.source_hidden`, keeping the other keys under `jupyter`, and unfolding deletes the key and then the map if that leaves it empty — so JupyterLab, VS Code and the apps agree on which cells are folded. `replace` with `collapse` and no `source` keeps the cell's source, and the proposal carries the original text. A Markdown cell fails with `collapse applies only to code cells.` and `delete` with `collapse does not apply to delete.` The result text ends ` (collapsed)` or ` (expanded)`, and `notebook_read` marks such a cell `collapsed` in its heading.
- `notebook_publish` takes `code` (`folded`, the default; `shown`; `hidden`) and `byline`. It asks the host for the server's page, then writes it to `<notebook folder>/published/<name>.html`. The byline defaults to `defaultByline`'s `3 December 2026`, and `copy` is true unless the code is hidden, as `src/lib/publish.ts`'s `defaultOptions`. The path is resolved with `resolveWorkspacePath`, as `file_write` does, so a page can't land outside the workspace; a notebook at the workspace root writes `published/<name>.html`. The Contents API has no mkdir, so `ensureFolder` makes `published/` with `newUntitled({ type: 'directory' })` and a rename, and the save's own error reports when that didn't work. A read-only notebook publishes: it has no unsaved edits to save.

### Hooks

Two optional hooks on `NotebookTarget`, documented like `runCells`:

```ts
restartAndRunAll?(signal?: AbortSignal): Promise<RunCellsResult>;
publishPage?(options: { code: 'folded' | 'shown' | 'hidden'; byline: string; copy: boolean }): Promise<string>;
```

`App.tsx` wires `restartAndRunAll` next to `runCells`, and wires `publishPage` only when `publishAvailable(backend)` holds when the session is made (the session is rebuilt when the backend changes, and the hook checks the live backend again when called), so on a Jupyter or in-app backend the hook is absent and the tool refuses rather than writing nbconvert's page, which redacts nothing. `NotebookPane`'s handle gains `restartAndRunCells`, which awaits `restartKernel()` (letting it reject) and then runs every index, and `publishedPage`, which saves unsaved edits and returns the server's HTML; `publish` now calls `publishedPage` and downloads what it returns.

### Approvals

`notebook_run_all` joins `RUNS_CODE` and `scopeForTool` as `kernel`, like `notebook_run_cells`; `notebook_publish` joins both as `file_write`, since it writes a workspace file. The approval gate in `tools.ts` blocks the same cases the tools refuse, before the approval card goes up: no notebook, a read-only notebook, no cells or no kernel for run all; no notebook, no publish hook, no contents or a null root, or no saved path for publish. Declining says `The person declined to restart the kernel and run all the cells.` or `The person declined to publish the notebook.`

### Refusals

| tool               | case                  | message                                                                            |
| ------------------ | --------------------- | ---------------------------------------------------------------------------------- |
| both run tools     | no notebook           | `No notebook is open.`                                                             |
| `notebook_run_all` | read-only             | `This notebook is read-only; running cells is disabled.`                           |
| `notebook_run_all` | no cells              | `The notebook has no cells.`                                                       |
| `notebook_run_all` | no hook and no kernel | `The notebook has no running kernel.`                                              |
| `notebook_run_all` | restart rejects       | `Could not restart the kernel and run all cells: <message>`                        |
| `notebook_publish` | no notebook           | `No notebook is open.`                                                             |
| `notebook_publish` | no publish hook       | `Publishing needs a Ganymede server; this notebook's backend can't make the page.` |
| `notebook_publish` | no contents or root   | `Workspace file access is not available.`                                          |
| `notebook_publish` | no saved path         | `The notebook has no saved path to publish beside.`                                |
| `notebook_publish` | page rejects          | `Could not publish: <message>`                                                     |
| `notebook_publish` | write fails           | `Could not write "<shown path>": <message>`                                        |

### The skill

The journal skill now has the agent do what it used to ask the person to do. Step 18 runs `notebook_run_all` and runs it again after a fix; steps 20 and 21 swapped so the read for what shouldn't leave the machine comes before `notebook_publish`, which returns the page's path and falls back to telling the person Publish as Web Page needs a Ganymede server. Step 5, and the `typescript.md` import paragraph, say helper cells are inserted or updated with `collapse: true` so the page shows their output, not their code, with the plugin's wording where it fit. `python.md` restarts with `notebook_run_all` after a `%pip install` of an already-imported package. `skills/README.md` lists the two new tool names.

### Tests

`packages/agent/src/run-all-publish.test.ts` covers refusals for both tools (including a read-only notebook, no cells, no kernel, no contents, a null root, no saved path, a rejecting hook, a failed restart and a failed write); the hook path returning `Restarted the kernel. ` plus the formatted results and a failing cell's stop index; the fallback restarting before any execute and skipping Markdown; the restart rejection running nothing; `collapse` setting and clearing `source_hidden` while keeping other `jupyter` keys; Markdown and `delete` failing; a `collapse`-only replace proposing the original source; `notebook_read` showing `collapsed`; the published path for a nested notebook, one at the root and one with spaces, the `published/` folder being made, the defaults under fake timers, a path that would leave the root, a read-only notebook publishing, and both tools' scopes in `RUNS_CODE`. `policy.test.ts` pins the two scopes. `NotebookPane.test.tsx` covers `publishedPage` (save first, no download) and `restartAndRunCells` (restart then every index, a rejection running nothing, the journal refusing). `AgentPanel.test.tsx` covers the labels, the approval titles and the argument text. `AgentInspectorTests.swift` covers the same strings on the Swift side.

### Review fixes

The pre-push review asked for these, made before the first push:

- A fold-only proposal keeps the source as it is when accepted, so an edit the person made while the proposal was up survives; a raw cell can't be folded; the proposal carries `collapse`, and the edit card says **Fold code cell N**, **Unfold code cell N** or **Edit and fold code cell N** on the web and in Swift.
- The publish approval card names the page it writes (`Write: <folder>/published/<name>.html`), from the same `publishedPagePath` the tool uses.
- If renaming the folder `notebook_publish` made fails, the folder is removed.
- `Restarted the kernel.` leads the result only when the kernel did restart (`RunCellsResult.restarted`); a pane refusal before the restart doesn't claim one. The pane refuses with no kernel before restarting, and Stop ends the wait on a restart that never settles, in the pane and in the fallback.
- After the PR review: tests that Stop ends the wait on a restart that never settles (the fallback in `run-all-publish.test.ts`, the pane in `NotebookPane.test.tsx`), and that the approval gate refuses `notebook_run_all` without a kernel and `notebook_publish` without the hook before asking for approval.
- Tests: `App.test.tsx` covers the `restartAndRunAll` and `publishPage` wiring, and no publish hook on the in-app backend; `NotebookPane.test.tsx` covers no restart when the notebook is read-only, in the journal or without a kernel; `controller.test.ts` covers the publish approval summary; `run-all-publish.test.ts` covers the fold-only keep, a raw cell, the folder cleanup and the prefix.

### By hand

The line for #399: ask the agent to journal a CSV and publish it; the kernel restarts, all cells run, helper cells show collapsed in the notebook, and `published/<name>.html` appears beside it and opens.

### Commands

`npm ci`, `npm run check`, `npm test`, `npm run build`, `node scripts/check-agent-skills.mjs`. No Playwright coverage: the change is in the agent's tools and the app's handle, which `npm test` covers, and the e2e suite doesn't drive the built-in agent, so `npm run e2e` was not run.
