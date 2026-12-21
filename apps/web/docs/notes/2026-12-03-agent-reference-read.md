## 2026-12-03, Agent: reference_read (#1158)

The built-in agent can read the cell API reference the app already bundles
for Help > API Reference: the `jupyter` page, widgets and comms, and
`device`, at the package versions this build ships, offline. It was a gap:
the `typescript-notebooks` skill is a guide, not the API. It names the
common helpers and leaves out most options, and there was nothing to read
when a cell needed `jupyter.host`'s call signature or `device.share`'s
options.

### How the pages reach the agent

`packages/agent` never imports `virtual:reference-docs`, so it stays a
plain package and the Markdown stays where the app puts it:

- `ReferencePage` (`packages/agent/src/types.ts`) is the page as the
  virtual module gives it: `id`, `title`, `packageName`, `packageVersion`
  and `markdown`.
- `NotebookExtensionOptions.reference` and
  `AgentSessionControllerOptions.reference` carry the pages, passed through
  `openAgent` and the controller the same way as `shellTimeoutMs`.
- `src/lib/agent-runtime.ts` imports `pages from 'virtual:reference-docs'`
  and calls `new AgentSessionController({ ...options, reference:
options.reference ?? pages })`. `App.tsx` is unchanged.

`agent-runtime` is only reached through
`import('./lib/agent-runtime')`, so the Markdown stays out of the main
page's start-up graph. On this build it sits in the virtual module's own
chunk, which `reference.html` also loads and the service worker precaches
as before; it is not an `agent-*` chunk, and must not be one, or offline
`reference.html` would lose it. The issue asked for "an `agent-*` chunk
only"; what that wording was after, keeping it out of the app's start-up,
is what `npm run check:agent-reference` guards.

`reference_read` (`packages/agent/src/reference-tool.ts`) is registered
next to `skill_read`: `replay: 'safe'`, not in `RUNS_CODE`, and
`scopeForTool` already returns `undefined` for it. It asks for no
approval.

### Parsing and matching

Parsing is exported pure functions over the Markdown: `##` and `###`
headings outside ``` / ~~~ fences are entries, each section running to the
next heading of its level or higher, or the page's end: a `##` entry
holds its `###` entries and stops at the next `##` (the pre-push review
found it running to the page's end, past the next `##`). An entry's name
drops backticks, a trailing `{#anchor}` and closing hashes. The intro is
everything before the first entry, without leading comments or the `#`
title.

Matching is exact, then case-insensitive, then case-insensitive prefix.
An entry matches as its name with and without its argument list
(`jupyter.table(value, options?)` → `jupyter.table`) and with and without a
leading `jupyter.` / `device.`, so `table` finds `jupyter.table` at the
exact tier and doesn't collide with `TableOptions` (a prefix-only match,
one tier down). A query with arguments still matches its signature. The
winning tier decides; several matches at it fail with the names, and no
match fails with up to five names containing the query (or the first ten
entries). Entries can share a name (the device page has several
`Properties`), so a query written `Parent > Child`, as the index prints
nested names, matches the child under that `##` parent only, and an
ambiguous answer lists repeated names in that form.

An entry goes through `output.ts`'s `clip` (4,000 characters). Entry
lists get more room (12,000), since a list cut short hides the names the
agent needs to ask for: the device page lists over 200 entries. A page
answer cuts the intro to 2,000 characters first and keeps the whole entry
list (the jupyter intro is 6 KB, the device intro 20 KB), adding `Read
single entries with reference_read(page, entry).` when it cut. The index
keeps its closing line after any clip. The preamble names the pages this
build has, from their ids.

### The bundle check

`scripts/check-agent-reference.mjs` (`npm run check:agent-reference`, run
in CI's build job right after `npm run build`) reads `dist/index.html`,
takes every `<script src>` and `<link rel="modulepreload">`, follows their
static `import ... from "./x.js"` / `import "./x.js"` statements and
re-exports (`export ... from "./x.js"`, `scripts/static-imports.mjs`)
transitively (not `import(...)`), and fails if any reachable module
contains a marker heading from the package's jupyter reference
(`jupyter.broadcast(msgType, content, options?)`, read from
`node_modules/@tlockney/cdp-kernel/docs/jupyter-reference.md` so it
follows the package). It also fails when no `dist/assets/*.js` contains
the marker at all, which would mean the build dropped the pages. It
prints the start-up files and the number of asset files that carry the
marker.

On this build: 21 start-up scripts / 21 modules in their static graph;
the marker is in 1 of 199 `dist/assets/*.js` files, and in none of the
start-up modules.

### Tests

- `packages/agent/src/reference-tool.test.ts`: parsing (entries, levels,
  fence, end of page, intro), the index with ids and versions, a page's
  intro and indented `###` entries, exact / case-insensitive / prefix and
  short-name matches, ambiguity, unknown entry with close matches and
  with no matches, unknown page, entry without a page on one and on two
  pages, clipping with the note, no pages, no approval, `RUNS_CODE`, and
  the preamble only when pages are present, worded from the ids. A `##`
  entry ending at the next `##`; entries sharing a name read as
  `Parent > Child`. Tests on the real bundled jupyter page from
  `node_modules`: `table` by its short name, `Sql` without `## Host`
  after it, and the page answer keeping every entry name despite its long
  intro.
- `packages/agent/src/controller.test.ts` and `agent.test.ts`: the
  controller and `openAgent` pass `reference` through to the tool (a faux
  model calls `reference_read` and reads the entry).
- `src/components/AgentPanel.test.tsx`: `reference_read` shows **Read
  reference**.
- `scripts/static-imports.test.mjs`: the bundle check follows imports and
  re-exports, not `import(...)`.
- `src/lib/agent-runtime.test.ts`: `createAgentSession` passes the
  bundled pages when the caller gives none, and keeps the ones it gives.
- `apple/Tests/GanymedeTests/AgentInspectorTests.swift`: `reference_read`
  shows **Read reference**, beside `data_query`'s case.

### Commands

- `npm run check` — passed.
- `npm test` — passed (after the review fixes: 174 files, 3098 tests).
- `npm run build` — passed.
- `node scripts/check-agent-reference.mjs` — passed (output above).
- `node scripts/check-agent-skills.mjs` — passed; the journal copy still
  matches `c876760b0661f402d2f61583304666d14e46997f`.

### Not done

The Apple label and its test weren't run: this run had no `xcodebuild`
(the brief's commands are the web build's), so `AgentInspectorTests`
waits for CI's macOS job.

### By hand (#399)

On the Mac, ask the agent which options `jupyter.table` takes: it calls
**Read reference** without an approval card and answers from the entry.
Listed in #399.
