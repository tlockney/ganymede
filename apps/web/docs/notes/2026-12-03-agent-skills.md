## 2026-12-03, Agent: skills for journals, TypeScript notebooks and notebook programs (#1149)

The built-in agent had only a short preamble: who it is, how to reply, whether the notebook is read-only, and which workspace tools this backend offers. Advice that doesn't fit in a paragraph — how to keep a journal, how cdp-kernel's output helpers behave, what a notebook needs to run as a program — had nowhere to live. The person could paste it into the chat each time, and the model had to rediscover it.

### What changed

The agent now carries skills: Markdown instructions bundled with it, listed by name and description in the preamble, and read in full with a new tool when a task calls for one.

- `packages/agent/skills/` holds three skills. `journal/` is an in-app copy of Ganymede's journal plugin skill, adapted to the agent's tools, with `typescript.md` and `python.md` beside it. `typescript-notebooks/` covers writing TypeScript cells on cdp-kernel: stripped types, `npm:` imports, results, `jupyter` output helpers, tables, charts, SQL, widgets, the runtimes, and what the in-app kernel lacks. `notebook-programs/` covers parameters, named results, running a notebook from the CLI, HTTP, a link, a Shortcut or another notebook, and grants.
- `packages/agent/src/skills.ts` imports every file with Vite's `?raw` query, parses its `name` and `description` front matter (`parseSkill`), exports `SKILLS` in preamble order, `skillIndex()` for the preamble's list, and `createSkillTool()` for `skill_read`. Reading a skill and its files is local and read-only: the tool needs no approval, and `policy.ts`'s `scopeForTool` returns no scope for it, so it auto-approves like the other read tools.
- `createNotebookExtension` adds `skill_read` to the one list of tools and appends `skillIndex()` to the preamble, after the existing parts: `Skills: read one with skill_read before work its description covers.` and then `- <name>: <description>` per skill.
- `packages/agent/src/raw.d.ts` declares `*.md?raw`. The files stay in the lazy `agent-*` chunks: a `?raw` module's only importer runs through `packages/agent/src/skills.ts`, and `vite.config.ts`'s `onlyForAgent` names its chunk after the agent, so Workbox leaves it out of the precache.

### Why an in-app copy of the journal skill

Ganymede's plugin skill names the MCP tools `ganymede` exposes (`cell_add`, `cell_run`, `notebooks_search`, `notebook_publish` and so on), none of which the built-in agent has. It also assumes the plugin's hooks, a server that can publish, and Ganymede version gates. The copy keeps the method, the order and the wording where they fit, and maps the tools:

| Plugin                                                                                          | Built-in agent                                                                    |
| ----------------------------------------------------------------------------------------------- | --------------------------------------------------------------------------------- |
| `notebooks_search` across notebooks                                                             | `file_list` and `file_read`                                                       |
| `notebook_open`, new notebook, `kernelspecs_list`                                               | the open notebook and its kernel                                                  |
| `cell_add` (Markdown)                                                                           | `notebook_edit` with `op: "insert"`, `cell_type: "markdown"`                      |
| `cell_run`                                                                                      | `notebook_run_cells` with the new cell's index                                    |
| `cell_run(record: false)`                                                                       | `kernel_execute`                                                                  |
| `cell_run(after:)` and moving a helper                                                          | insert it at the index after the goal, run it, delete the old cell                |
| `notebook_read(since:)`, `@@read` marks                                                         | `notebook_read` again after a pause                                               |
| `notebook_run_all` / `notebook_publish`                                                         | every code cell in one `notebook_run_cells` call / Publish as Web Page in the app |
| `cell_snapshot`                                                                                 | none; check numbers in a `jupyter.table` table                                    |
| collapse, `cell_clear_outputs`, `keep_outputs`, `answers`, `notebook_requests`, `cell_snapshot` | dropped for now                                                                   |

Two more changes follow from what this agent can see. `notebook_read` shows cells without metadata and outputs as plain text only (other types are named, such as `[text/markdown]`), so the copy drops the plugin's rule about `metadata.ganymede.agent` (the agent tracks the cells it inserted instead) and says to read numbers back from `jupyter.table` or printed data, not from Markdown or HTML output. It can't restart the kernel, so the Finish step asks the person to restart before running every cell.

Thomas chose this over depending on Ganymede's MCP server on 2026-12-03: the built-in agent must work on the in-app kernel with no server, and its tool names differ.

### Keeping the copy in sync

`packages/agent/skills/journal/UPSTREAM.json` records the Ganymede ref (`GANYMEDE_REF`: a commit, or a release tag after a release moves the pin) the copy follows and the sha256 of each upstream file at that commit. `scripts/check-agent-skills.mjs` reads `GANYMEDE_REF` from `.github/workflows/ci.yml`, fetches the three plugin files at that ref from raw.githubusercontent.com, hashes them, and fails naming each file whose hash differs. `--update` writes the ref and the current hashes. The build job runs it after `npm run check`, which stays offline; the build job has no path filter, so it runs whenever a PR or a push to main builds.

### Tests

`packages/agent/src/skills.test.ts` covers: `parseSkill` reading front matter, stripping it, keeping files, and throwing on no front matter or a missing field; the three names in order, each with a description and body; `skill_read` returning a body and listing journal's `typescript.md` and `python.md`, returning a file, and failing an unknown name or file with the list; the preamble through `createNotebookExtension` naming `skill_read` and each skill; every backticked identifier in the journal skill that matches a tool prefix being one of the agent's tools (which would catch a plugin tool name left behind); and `UPSTREAM.json`'s ref (a 40-hex commit or a release tag, as `GANYMEDE_REF` can be either) and three 64-hex hashes.

The by-hand check (ask the agent to journal an analysis of a CSV and see that it reads the `journal` skill first) is a line in #399.

### Commands

`npm ci`, `npm run check`, `npm test`, `npm run build`, `node scripts/check-agent-skills.mjs`. No Playwright coverage: the change is in the agent's prompt and a local tool, and the e2e suite doesn't drive the built-in agent, so `npm run e2e` was not run.
