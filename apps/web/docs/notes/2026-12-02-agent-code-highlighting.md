## 2026-12-02, Agent reply code highlighting (#1139)

Fenced code blocks in built-in Agent replies now use the notebook's own syntax
colors on the web panel and the native inspector (macOS, iPad, iPhone), and the
agent's preamble asks for a language on every fence. The agent's `kernel_execute`
and `shell_run` tool cards show the code they run as a highlighted block rather
than inside JSON.

### What changed

- **Web (`src/lib/code-highlight.ts`, `src/components/AgentHighlightedCode.tsx`,
  `AgentMarkdown.tsx`, `AgentPanel.tsx`, `reference.ts`):** Extracted the
  reference renderer's language registry and highlighter into a shared
  `code-highlight` module. `AgentHighlightedCode` renders plain text first,
  then lazily loads the registry, parses the fence, and renders
  `highlightTree` runs as React `<span>` children — no `innerHTML`. A
  `maxLength` option keeps fences over 20,000 characters plain by default,
  while reference pages pass `Infinity`. While a streaming fence grows, the
  previous runs stay on screen as the unchanged prefix and the new tail is
  plain text; a result computed for different code is never shown.
  `AgentPanel` mounts `jupyterHighlightStyle`'s rules on demand, and
  `jupyter.css` gives the whole `.agent-panel` (fences and tool cards) the
  theme's number color, as in notebook cells.
- **Apple (`apple/Sources/Ganymede/AgentCodeHighlight.swift`,
  `AgentMarkdown.swift`, `Editor/Highlighting.swift`, `AgentInspector.swift`):**
  `TextLanguage(fenceInfo:)` maps the fence table (including `{.python}`,
  `mts`/`cts`, `python3`) and `AgentCodeHighlighter` runs the editor's
  SwiftTreeSitter grammar and highlights query. It loads each language's
  grammar and query once, and caches the last 32 (language, code) parses and
  colored results, so a streaming fence doesn't recompile the query or
  rebuild unchanged text on every chunk. Coloring is one linear pass over the
  code. It returns `nil` for unknown languages and fences
  over 20,000 UTF-16 units. `NotebookSyntaxPalette` carries JupyterLab's
  `--jp-mirror-editor-*` colors (numbers from the app theme's
  `--editor-number`, as in `jupyter.css`). `AgentHighlightedCodeView` renders
  the attributed text and is shared by `AgentMarkdownCodeBlockView` and the
  tool cards. Tree-sitter's queries are coarser than CodeMirror's tags, so
  `AgentCodeHighlighter.refinedName` looks at the capture's node: a callee
  tagged `@function` becomes `function.call` (uncolored, as a plain call is in
  a cell) and a member callee `method.call` (property color). Function
  definitions, declared names (`const total`, `interface Point`, `class Box`)
  and JS/TS parameters take the definition color, from the capture's parent
  node and field; type and class names in use (`Point`, `Math`) and
  `MAX_SIZE`-style constants stay plain, `null`/`None` are bold keywords like
  booleans, `undefined` is plain and `super` an atom. `console` and other
  `variable.builtin` captures stay uncolored except `this` (variable-2),
  Python builtins (`print`, `sum`) take the builtin color, `true`/`false` are
  booleans, predefined types (`number`) and parentheses and `,` stay
  uncolored, and `[]` `{}` take the bracket color. Keywords, operators and
  booleans are bold, as `jupyterHighlightStyle` makes them; SwiftUI ignores
  `.stronglyEmphasized` for the panel's caption-size monospaced font, so bold
  runs carry the view's font at bold weight instead (a run's intent overrides
  its font). `=>` takes the punctuation color, as Lezer tags it. Where two
  captures cover the same text, the later query pattern wins: the cursor
  reports matches in the order they start, so `def f`'s definition match came
  before the `(identifier) @variable` match and lost to it.
- **Tool cards:** `kernel_execute` shows its `code` argument highlighted in the
  open notebook's kernel language, and `shell_run` shows `command` as Bash.
  Other arguments stay in a pretty-printed JSON block without the code key:
  `splitToolCode` on the web (`src/lib/tool-code.ts`) and
  `AgentToolCodeArguments.split` on Apple. The same split feeds the pending
  approval card on both platforms; tool results and other tools are unchanged.
  The kernel language rides on the agent snapshot as an optional
  `kernelLanguage` (`metadata.language_info.name`, else
  `metadata.kernelspec.language`, lowercased), so older pages still decode;
  an unknown language falls back to plain text. The snapshot reads the two
  keys with `getMetadata`, since a YNotebook's `.metadata` getter deep-copies
  the whole map on every streamed update. An empty `code` (arguments still
  streaming) shows no code block.
- **Colors:** Light and dark values are copied from
  `@jupyterlab/theme-{light,dark}-extension/style/variables.css`. A vitest
  drift test (`src/lib/notebook-syntax-palette.test.ts`) reads the Swift file
  and both CSS files and fails when a copy no longer matches its variable.
- **Prompt:** The notebook preamble now asks the model to label every fenced
  code block with its language.
- **Limit:** Fences longer than 20,000 UTF-16 code units stay plain on both
  platforms, so a huge paste cannot stall a reply render.
