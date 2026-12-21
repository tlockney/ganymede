## 2026-12-04, Copy and Insert on reference examples (#1186)

Every fenced example on the offline API Reference page now has Copy and
Insert into notebook buttons at its top-right. The web half posts the
button's message; the app copies it, or inserts a cell into the window's
most recently used notebook. It landed in two parts.

### Part 1: web

`exampleActions(container, post)` in `src/lib/reference.ts` wraps each
`pre > code` in a `div.ref-example` and adds the buttons, reading the
block's text (`textContent`, trailing newline trimmed) and language (its
`language-xxx` class, else `typescript`). A click posts
`{ action: 'copy' | 'insert', code, language }` to `post`, which defaults to
the app's `referenceExample` handler (`referenceExampleHandler()` reads
`window.webkit.messageHandlers.referenceExample`). The renderer calls it
after the highlighting pass, so it runs after the page renders and after
every page change.

Without an app there is no Insert: Copy writes the code with
`navigator.clipboard.writeText` and flips its text to "Copied" for 1.5 s,
or "Copy failed" when the write is rejected or the API is missing.

The page exposes `window.__ganymedeReference.setInsertEnabled(enabled)`
for the app: Insert starts disabled with the title "Open a TypeScript
notebook to insert", and turns on once the app says its notebook can take
one. Copy stays enabled either way.

`src/styles/reference.css` styles the buttons with the theme's variables.
They sit in a right-aligned row above each code block on every device, so
showing them moves nothing: pointer devices fade the row in on hover and
keyboard focus, and touch devices always show it. No colour is hard-coded, so
light and dark themes both work.

The notebook end is the new `insert-snippet` command (`arg`), which parses
its `{ code, language }` argument (`referenceSnippet` in
`src/lib/native.ts`) and calls the controller's
`insert('code', source)`. That inserts below the active cell, sets the new
cell's `sharedModel` source, puts the notebook in command mode on it, and
doesn't run it. It returns false in a journal, while a room is away, or for
bad JSON.

Tests: `src/lib/reference.test.ts` covers the buttons, the posted
messages, the disabled Insert and the browser's clipboard path;
`src/App.test.tsx` covers `insert-snippet`'s argument and bad JSON;
`src/components/NotebookPane.test.tsx` covers the cell it adds, command
mode, and the journal's refusal.

### Part 2: app

`APIReferenceWebCoordinator` registers a `referenceExample` script
message handler and a proxy object, because `WKUserContentController`
holds its handlers strongly: the proxy keeps the coordinator weak, and
`dismantleNSView` calls `teardown()` to remove it. The message body is
parsed by `APIReferenceExampleMessage`, which takes only a known `action`
(`copy` or `insert`) and string `code` and `language`, and rejects an
empty code or one over 100 KB. Anything else is ignored: the page is a
document, not a trusted caller.

Copy writes the code to the pasteboard in every presentation of the
reference, on both platforms, through `APIReferencePasteboard`.

Insert is the tab's business. `WorkspaceTabHost` and `IPadTabHost` pass the
window's (Mac) or scene's (iPad) `referenceExampleInsertion` — `insertTarget`,
which asks the store for `referenceInsertTarget()`, and `onInserted`, which
selects that tab so you see the new cell. `referenceInsertTarget()` takes the
most recently used page tab whose `page.state.takesReferenceExample`: it
edits cells (so reference and editor tabs, a journal, a read-only notebook,
and a console or folder tab all take none) and its `kernelLanguage` is
TypeScript, compared case-insensitively against `typescript` and `ts`. Every
bundled example is TypeScript, with type annotations a JavaScript kernel can't
parse, so a Python or JavaScript notebook takes none. The Mac falls back to any such tab when the visit
history is empty, as it is after a restore. The coordinator runs the page's
`insert-snippet` command with the example's `{ code, language }` as a JSON
argument, then calls `onInserted`. With no target the closure stays a no-op
and Insert stays disabled.

The page posts one language name: `exampleActions` normalises a fence's short
name, `ts` to `typescript` and `js` to `javascript`, through the same helper
that `highlightCodeBlocks` reads the language with.

`insertEnabled` is pushed to the page as
`window.__ganymedeReference.setInsertEnabled(enabled)` when it changes and
after each load, so Insert follows notebooks opening and closing. The page
renders its examples after `didFinish` and reassigns
`window.__ganymedeReference` itself on every render and in-page navigation,
later than the app could push to it. An injected user script therefore installs
a wrapper up front whose `setInsertEnabled` records every value and forwards
it to the page's bridge when there is one; each new bridge the page assigns is
handed the latest value — never the stale one from before a bridge existed.

Tests: `APIReferenceTests.swift` covers the message's parsing, its
rejections, Copy writing the pasteboard, Insert running `insert-snippet` only
when enabled and from the main frame, a live WebView whose bridge is
reassigned (the new one gets the current state), `insertEnabled`'s pushes, and
`teardown()` removing the handler; `IPadTabStoreTests.swift` and
`WorkspaceTabStoreTests.swift` cover which tab `referenceInsertTarget()`
returns, its language rule, the restore fallback on the Mac, and the
insertion closures the hosts pass.

### Fix round

- `APIReference.swift`: the stub is now a wrapper that records every
  `setInsertEnabled` value and forwards it, and the setter gives each new
  bridge the latest one. This fixes Insert turning back off after an
  in-page navigation set a false before the page's bridge existed.
- Insert targets only a TypeScript notebook on Mac and iPad (JavaScript was
  allowed in this round and dropped in the next);
  `PageState.takesReferenceExample` holds the rule. The disabled title reads
  "Open a TypeScript notebook to insert".
- The page posts `typescript`/`javascript`, normalised from `ts`/`js` with
  `highlightCodeBlocks`' own language helper.
- Copy in the app shows "Copied" for `COPY_RESET_MS`, the browser path's
  1.5 s, and the aria-label is gone so screen readers get the visible text.
- On touch the actions are a static row above the code; on pointer devices
  the block padded its code down while they overlaid it (replaced in the next
  round).
- `PAGE_COMMANDS`' doc comment documents `insert-snippet`'s argument.
- `docs/apps.md` (Mac and iPad) says which notebook Insert targets and where
  it is disabled.
- Tests: `npm run check`, `npm test` and `npm run build` pass; on the Mac
  `xcodebuild test` passes `APIReferenceTests`, `WorkspaceTabStoreTests` and
  `TabParityTests`. The iPad simulator run used the wrong scheme and didn't
  run; it is repeated on the final commit.

### Second fix round

- Insert takes only TypeScript notebooks (`typescript`, `ts`). The examples'
  type annotations don't parse in a JavaScript kernel, and they use the
  `jupyter` and `device` globals that the apps' in-app TypeScript kernel
  provides.
- The actions are a right-aligned row above the code everywhere, so showing
  them moves nothing: the hover padding made the page jump while the pointer
  crossed code. Pointer devices fade the row in on hover or focus; touch
  shows it always.
- An empty block gets no actions (the app refuses empty code, and the page
  showed "Copied" anyway). A second Copy restarts the "Copied" wait. Insert's
  aria-label is gone, so its accessible name is its visible text.
- Copy and Insert show on every non-empty code block, member signatures included.
  Inserting a signature adds a cell that declares nothing useful; telling
  examples from signatures would need markup the reference doesn't have, so
  that is left as is.
- Tests: a rendered page (`renderReferenceFragment`) gets the buttons and
  posts to the app's handler; empty blocks, the restarted wait, upper-case
  fence names and the pruning of a replaced page's buttons are covered.
  `APIReferenceTests.testReferenceExampleWiringReachesTheCoordinator` checks
  the sources for each hop from the tab hosts to the coordinator (insertion
  closures, `insertEnabled` from the target, `configure` in make and update,
  `teardown` in dismantle), which no behaviour test can reach.
- Merged main (the iPhone reference screens, #1208) and kept its iPhone text
  in `docs/apps.md`.
- Results at the end of this round (55f07c0), before the third fix round:
  the web build (`npm run build`) succeeded first. On the iPad Pro 11-inch
  (M5) simulator, `xcodebuild test -scheme Ganymede-iOS` with
  `GanymedeTests-iOS` ran `APIReferenceTests` (27 tests) and
  `IPadTabStoreTests` (39): 66 tests, 0 failures. On the Mac,
  `xcodebuild test -scheme Ganymede` ran `APIReferenceTests` (30),
  `WorkspaceTabStoreTests` (35) and `TabParityTests` (15): 80 tests, 0
  failures. The checked-out project was stale (it did not include
  `MenuCommands.swift`), so `xcodegen generate` regenerated it, as the repo
  expects (`Ganymede.xcodeproj` is not tracked), and both runs passed
  `-skipPackagePluginValidation` for SwiftTerm's build plugin.

### Third fix round

1. `APIReferenceTests`: a live web view posts `copy` and `insert` messages
   to the `referenceExample` handler and checks that the coordinator's Copy
   and Insert paths run, with Insert only while enabled.
2. `loadStubPage` fails the test with `XCTFail` when the stub page doesn't
   load, instead of skipping it.
3. The doc comments on `referenceInsertTarget()` in `WorkspaceTabStore` and
   `IPadTabStore` say TypeScript only, as `takesReferenceExample` does.
4. `WorkspaceTabStoreTests` checks that `"TypeScript"` and `" ts "` are
   accepted, and that JavaScript and blank languages are not.
5. Copy keeps its own `APIReferencePasteboard` rather than the app's
   `copyToPasteboard`: the test targets compile `APIReference.swift` without
   `KernelSpecsList.swift`, where that helper lives, so switching broke the
   macOS test build.
6. Docs: the iPad Help paragraph in `docs/apps.md` says Insert targets the
   most recently used awake TypeScript tab and is disabled in a second iPad
   window's reference sheet and on the iPhone (#1211), and this note's stale
   text is fixed.

Test results: see the pull request.
