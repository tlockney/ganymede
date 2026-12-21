# Skills for the built-in agent

A skill is a Markdown file the built-in agent can read when a task calls
for it. The agent's preamble lists every skill by name and description;
`skill_read` returns one in full. Skills are bundled with the agent, not
loaded from the notebook or the server, so they work the same on the
in-app kernel and on a server.

## Layout

```
skills/
  journal/                  an in-app copy of Ganymede's journal plugin skill
    SKILL.md                the skill itself
    typescript.md           a file it links to
    python.md               a file it links to
    UPSTREAM.json           the Ganymede ref and hashes it follows
  typescript-notebooks/
    SKILL.md
  notebook-programs/
    SKILL.md
```

`src/skills.ts` imports each file with Vite's `?raw` query, parses it,
and lists it in `SKILLS`, in preamble order. A skill's other files go in
its `files` map by file name; `skill_read(name, file)` returns one.

## Adding a skill

1. Make `skills/<name>/SKILL.md`. It starts with front matter:

   ```md
   ---
   name: <name>
   description: One sentence saying when to use it.
   ---
   ```

   The `name` matches the folder, and the description says when to read
   it, not what it contains. The rest is the instructions, in Markdown,
   and may link to files beside it.

2. Add the files to the folder, then import the skill in
   `src/skills.ts` and add `parseSkill(...)` to `SKILLS`. Give it a
   `files` map when it has other files.

3. Add tests to `src/skills.test.ts` if the skill names tools or has
   files worth checking. The tool-name test checks every skill that
   names agent tools — the journal copy and the TypeScript notebooks
   copy — and a new skill that names tools should be added to its list.

4. Run `npm run check && npm test && npm run build`. The build must keep
   the Markdown in `agent-*` chunks, out of the main bundle and the PWA
   precache (`vite.config.ts`).

## The journal copy

`skills/journal/` is adapted from Ganymede's plugin skill at
`plugins/ganymede-journal/skills/journal/` (tlockney/ganymede). The
plugin's version names MCP tools the built-in agent doesn't have, so the
copy maps them onto this agent's tools: `notebook_edit`,
`notebook_run_cells`, `notebook_run_all`, `notebook_publish`,
`kernel_execute`, `notebook_read`, `file_list`, `file_read` and
`data_query`. Keep its method, order and wording where they still fit;
change only what the built-in agent can't do.

The built-in agent's own tools are `notebook_read`, `notebook_edit`,
`notebook_run_cells`, `notebook_run_all`, `notebook_publish`,
`kernel_execute`, `file_list`, `file_read`, `file_write`, `shell_run`,
`code_check`, `code_inspect`, `code_complete`, `code_definition`,
`data_query`, `skill_read` and `reference_read`.

`UPSTREAM.json` records the Ganymede ref (`GANYMEDE_REF`: a commit, or a release tag after a release moves the pin) the copy follows and the
sha256 of each upstream file at that commit. CI runs:

```sh
node scripts/check-agent-skills.mjs
```

It fetches the three files at `GANYMEDE_REF` from
`.github/workflows/ci.yml`, hashes them, and fails when a hash differs,
naming the file. Bring the copy up to date, then run:

```sh
node scripts/check-agent-skills.mjs --update
```

which writes `UPSTREAM.json` with `GANYMEDE_REF` and the current hashes.
The hash is of the plugin's file, not the adapted copy, so editing the
in-app copy alone never changes it.
