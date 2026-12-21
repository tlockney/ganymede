## 2026-12-01, Render built-in Agent assistant output as GFM Markdown (#1117)

Fixed assistant replies in the built-in Agent panel rendering raw Markdown syntax (`**bold**`, `*italic*`, `~~strikethrough~~`, inline `` `code` ``, GFM pipe tables, lists, headings, and fenced code blocks) as literal plain text across both the native Apple inspector (macOS and iPadOS) and the web Agent panel, and removed trailing blank-line gaps before tool-call rows.

### What changed

- **Apple native inspector (`apple/Sources/Ganymede/AgentMarkdown.swift`, `AgentInspector.swift`, `apple/project.yml`):**
  - Added a pure-Swift block-level GFM parser (`AgentMarkdownParser`) supporting headings, paragraphs, fenced code blocks (including unclosed streaming fences and indented fences nested inside list items), GFM pipe tables with column alignment (`:---`, `:---:`, `---:`, requiring a pipe in the delimiter row so prose with `|` followed by `---` stays a paragraph + thematic break), empty cells, escaped/code-span pipes, nested bullet/ordered/task lists with space/tab continuations, depth-capped blockquotes, thematic breaks, and reference-style link definitions/resolution (`[text][ref]`, `[ref][]`, `[ref]`).
  - Added `AgentMarkdownInline` on Foundation's `AttributedString(markdown:options:)` (`.inlineOnlyPreservingWhitespace`) with `<br>` normalization outside inline code spans, monospaced inline-code styling, and strict link filtering allowing only `http://`/`https://` URLs with a non-empty host and `mailto:` URLs with a non-empty recipient.
  - Added native SwiftUI `AgentMarkdownView` (with a width-aware `Grid` table and `.gridCellUnsizedAxes(.horizontal)` separators) and `AgentMessageDisplay` / `AgentMessage.display` in `AgentInspector.swift` so `AgentMessageRow` renders assistant replies as Markdown, keeps user prompts as plain text, omits whitespace-only finished text, and shows `Thinking…` for empty/whitespace-only streaming turns.
  - Registered `Sources/Ganymede/AgentMarkdown.swift` in both `GanymedeTests` and `GanymedeTests-iOS` in `apple/project.yml`.
- **Web Agent panel (`src/components/AgentMarkdown.tsx`, `AgentPanel.tsx`, `src/styles/app.css`):**
  - Added synchronous, zero-`innerHTML` GFM Markdown rendering in `AgentMarkdown.tsx` walking `@codemirror/lang-markdown`'s existing Lezer syntax tree into React elements (zero new dependencies, stays inside the lazy `assets/agent-AgentPanel-*.js` chunk outside Workbox precache).
  - Supported headings (ATX and Setext), paragraphs, bold/italic/strikethrough, inline code (including multi-line code inside blockquotes), fenced/indented code blocks, GFM tables (empty cells, alignments, escaped pipes, `<br>`), lists/tasks, multi-line blockquotes, horizontal rules, autolinks (including `<user@example.com>`), and full/collapsed/shortcut reference links; blocked raw HTML/XSS, remote image auto-loading, same-scheme path-only `http:/...` / `http:foo` URLs, empty `mailto:`, and unsafe schemes.
  - Updated `AgentPanel.tsx` to render assistant replies via `AgentMarkdown`, keep user prompts as plain `pre-wrap` text, and suppress whitespace-only text wrappers above tool calls; added `.agent-md` styles in `src/styles/app.css` with `overflow-wrap: break-word; word-break: normal` on table cells so 2–3 column tables fit and wide tables scroll horizontally.

### What was verified

- Added React unit tests in `src/components/AgentMarkdown.test.tsx`, `src/components/AgentPanel.test.tsx`, and `scripts/agent-bundle.test.mjs`, plus Swift XCTests in `apple/Tests/GanymedeTests/AgentMarkdownTests.swift` and `AgentInspectorTests.swift`.
- Verified 3-column and 6-column `.agent-md-table-wrap` layouts in headless Chromium at 300px panel width (3-column fits at 256/256px; 6-column scrolls at 256/372px without crushing headers).
- Verified `npm run check`, `npm test`, `npm run build` (confirming `AgentMarkdown` stays in `dist/assets/agent-AgentPanel-*.js` and out of `dist/sw.js`), and macOS/iOS CI builds and XCTests; filed Mac and iPad visual checklists on `#399` and `#273`.
