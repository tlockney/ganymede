## 2026-12-03, Agent: kernel code tools (#1151)

The built-in agent could only find out whether code worked by running it, and `notebook_run_cells` changes the notebook and asks the person to approve the run. So a question the editor answers in a keystroke — is this cell's code type-correct, what is this name, what could come next, where is it defined — cost a run and an approval, and the agent learned about code by mutating the notebook.

The kernel already answers all four for the editor: cdp-kernel's diagnostics comm for type errors, the Jupyter protocol's `inspect_request` and `complete_request` for hovers and completions, and the TypeScript language service the pane already runs for go-to-definition. The agent now has four tools over the same comms, each read-only and each approved without asking.

### Why not Pi's LSP extensions

Pi's LSP extensions run Node code in the agent's process and spawn a language server there. The built-in agent runs in the page, with no process to spawn and no disk to put a server on, and the browser already has better answers: the notebook's own kernel knows the cells that ran, which a separate server would have to be told about. So the tools ask the kernel through comms the app already holds — one comm per kernel, no new network surface — rather than an editor's language server beside it.

### What changed

- `packages/agent/src/code-tools.ts` adds `createCodeTools(target)`, the four tools in the order the agent lists them. They read `NotebookTarget`'s new `languageService()` hook, which returns undefined when the open notebook's kernel isn't a TypeScript or JavaScript cdp-kernel, so the tools say what the kernel needs rather than guess. None is in `RUNS_CODE`, and `scopeForTool` returns no scope for them, like the other read tools.
- `code_check` type-checks the code the agent is about to write (`code`), or an existing cell (`cell`, by notebook index, Markdown cells counted), exactly one of the two. It goes through the same type-errors comm the editor's marks use, through a new `TypeErrorsHandle.check(code, signal)` that pairs its request with the answer by a numeric `request` id and never touches a cell's marks. Each error is `line:column severity TS<code>: message`, 1-based, counted in code points; the whole answer is clipped at the usual 4000 characters.
- `code_inspect` and `code_complete` call `kernel.requestInspect` (`detail_level: 0`) and `kernel.requestComplete` as the editor's tooltip and completer do, with `cursor` a code-point offset into `code`, defaulting to its end so code that ends at the name to ask about works. Inspection strips ANSI escapes (hovers are coloured) and clips. Completion lists at most 50 matches, one per line, with the kernel's type after a tab when it sends types, then how many it left out, then `Replaces code points <cursor_start>-<cursor_end>.`
- `code_definition` asks the app's language service where a name in a cell is defined, through a new `definitionAt(cell, cursor, signal)` that answers `DefinitionSpot[]` (code-cell index, code-point start and end) instead of moving the editor. The tool takes a notebook cell index, line and column counting from 1, and names each place as `cell N, line L, column C: <that line, trimmed to 200 characters>`.
- `packages/agent/src/code-points.ts` converts between code points, which the kernel counts, and UTF-16 offsets, which JavaScript strings and the editor count, and between offsets and 1-based lines and columns. It is what keeps a cursor past an emoji at the name a person sees. The app side keeps its own helpers in `src/lib/type-errors.ts` and `src/lib/language-service.ts`; the agent package can't import `src/`.
- Shared result helpers moved out of `tools.ts` so both tool sets use them: `packages/agent/src/output.ts` (`clip`, `text`, `fail`, `MAX_TEXT`) and `packages/agent/src/ansi.ts` (`stripAnsi`), still re-exported from `tools.ts`.
- `src/components/NotebookPane.tsx` keeps the pane's `TypeErrorsHandle` on its `Open` record and builds `languageService()` from `src/lib/agent-language.ts`, which maps the comms' code-cell indexes to the notebook's own indexes (the comms leave Markdown cells out, `notebook_read` counts them). `src/App.tsx` forwards it on the target, reading the pane current at call time.
- `src/lib/type-errors.ts` gains `check` on the handle it returns, `TYPE_ERRORS_CHECK_TIMEOUT_MS` (10 seconds), `toKernelDiagnostics` (which drops malformed entries), and settles every waiting check when the comm closes. `src/lib/language-service.ts` gains `definitionAt`; its pending requests, already settled on close and time-limited, can now also be cancelled. Both are the first callers whose request a run's abort signal can stop.
- `AgentPanel`'s `toolLabel` and `AgentInspector`'s `displayName` name them Check code, Inspect name, Complete code and Find definition.
- `packages/agent/skills/typescript-notebooks/SKILL.md` gains a "Check before you run" section naming the four; `skills.test.ts`'s tool-name test now covers that skill as well as the journal copy, so a skill can't name a tool the agent doesn't have.
- `docs/apps.md`'s unreleased Agent note says the agent can ask the kernel to check, describe, complete and find definitions.

### The conventions

`cursor` is a code-point offset into the code sent, not a UTF-16 index and not a line and column: the Jupyter protocol counts code points, so the tools convert only where they need line and column for a person, and validate `0 <= cursor <= [...code].length` before sending. `line` and `column`, which `code_definition` takes and every answer uses, count from 1, column in code points — the app and the kernel already report positions that way. A spot's `start`/`end` are code points in that cell's source, and its `cell` is the notebook's index, Markdown cells counted, matching `notebook_read`.

### The refusals

| tool                            | when                                                      | answer                                                                                                                                                          |
| ------------------------------- | --------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `code_check`                    | neither or both of `code` and `cell`                      | `Give either code or a cell index, not both.`                                                                                                                   |
| `code_check`                    | an index past the last cell                               | `No cell N (M cells).`                                                                                                                                          |
| `code_check`                    | a Markdown cell                                           | `Cell N is a markdown cell, not a code cell.`                                                                                                                   |
| `code_check`                    | no hook, or the comm closed                               | `Type checking is not available on this kernel: it needs a TypeScript or JavaScript cdp-kernel notebook with type errors on (View > Show or Hide Type Errors).` |
| `code_check`                    | the kernel can't tell yet                                 | a "can't tell yet" note, not an error: TypeScript may still be loading, or the check went over its budget                                                       |
| `code_inspect`, `code_complete` | no kernel                                                 | `The notebook has no running kernel.`                                                                                                                           |
| both                            | a cursor past the end of the code                         | `cursor N is past the end of the code (M code points).`                                                                                                         |
| both                            | no answer in 10 seconds                                   | `The kernel did not answer in 10 seconds.`                                                                                                                      |
| both                            | the run was stopped                                       | `The request was stopped.`                                                                                                                                      |
| both                            | a reply that isn't `ok`                                   | its `ename: evalue`                                                                                                                                             |
| `code_inspect`                  | the kernel found nothing                                  | `Nothing found at the cursor.`, not an error                                                                                                                    |
| `code_complete`                 | no matches                                                | `No completions.`, then what a completion replaces                                                                                                              |
| `code_definition`               | no notebook                                               | `No notebook is open.`                                                                                                                                          |
| `code_definition`               | an index, line or column out of range, or a Markdown cell | as `code_check`, or `Line L, column C is outside cell N's code.`                                                                                                |
| `code_definition`               | no hook, or the comm closed                               | `Go to definition is not available on this kernel: it needs a TypeScript or JavaScript cdp-kernel notebook.`                                                    |
| `code_definition`               | no definition, or no answer                               | `No definition found in the notebook.`                                                                                                                          |

A not-found or a no-definition is a text result, not a failure: the agent asked a question and the answer is "nothing".

### Tests

`packages/agent/src/code-tools.test.ts` covers the code-point conversions (a surrogate pair counts once, both directions, lines and columns, out of range); `code_check`'s format on multi-line non-ASCII code, its cell lookup across Markdown, its refusals (both code and cell, a Markdown cell, an index past the end), and its three not-answers; `code_inspect`'s ANSI strip, cursor default in code points, cursor past the end, a not-found, an error reply, a timeout under fake timers and an abort; `code_complete`'s type column, the 50-match cap with what it left out, and the replaced range; `code_definition`'s formatting in a later cell, a missing definition, an unavailable service and its refusals; and that the four are in the extension outside `RUNS_CODE`. `tools.test.ts` runs all four through `runTools` and asserts the approval was never asked for. `policy.test.ts` pins that `scopeForTool` returns nothing for them. `type-errors.test.ts` covers `check`'s request/answer pairing, no marks, malformed entries, null and unavailable, the timeout, abort, and a close while waiting. `language-service.test.ts` covers `definitionAt`'s request, its code-point answer without moving the notebook, no definition, past the end, a Markdown cell, a stop, and a closed comm. `src/lib/agent-language.test.ts` covers the code-cell to notebook-cell mapping both ways; `AgentPanel.test.tsx` and `AgentInspectorTests.swift` cover the labels. `skills.test.ts` covers the skill's tool names.

### Not done

The real-kernel test the issue asks for, against cdp-kernel in `e2e/language-features.spec.ts`, needs a way for a spec to reach the pane's `check` and `definitionAt`, and the app exposes no hook for that. It is filed as #1174. The unit tests cover `check` and `definitionAt` along the same paths with a fake kernel and a fake language kernel, and the e2e spec keeps testing the editor's own type-error and go-to-definition paths.

### Review fixes

The pre-push review asked for these before the first push: `code_check` and `code_definition` say the request was stopped when the run is stopped, instead of "try again" or "no definition"; tests for `code_complete`'s no-kernel, timeout, stop, already-stopped and failed-request answers, for an already-stopped `check` and `definitionAt` sending nothing, for the App and pane wiring of `languageService` (a Python notebook gets none); `docs/apps.md` says type checks need type errors on, and that on other kernels describing or completing a name can run attribute lookups, as the editor's tooltip does.

### By hand (#399)

In a TypeScript notebook, ask the agent to check a cell with a type error, and to find where a function used in a later cell is defined.

### Commands

```sh
npm ci && npm run check && npm test && npm run build && node scripts/check-agent-skills.mjs
```
