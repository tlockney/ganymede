## 2026-12-06, API Reference in the browser web app (#1178)

The Mac and iPad apps list the offline API reference in their sidebar and
open it in a tab. The browser web app now has the same: a Reference index in
its sidebar, the reference in the main view, and Copy and Insert on the
examples. Web only; `apple/` and the apps' path (`webkit` handler,
`chrome=native`) are untouched.

### What was built

- **Index.** `src/lib/reference-index.ts` fetches `reference-index.json`
  relative to the page (`document.baseURI`), once, the first time the
  Reference shows, and validates its shape. `filterReferenceIndex` mirrors
  `ReferenceIndex.swift`: fold case and accents, drop whitespace and dots,
  a page whose label matches keeps all its entries, otherwise only the
  matching entries. A missing or malformed index (the dev server has none)
  shows "API reference isn’t bundled in this build."
- **Sidebar.** `ReferenceIndexList` is the list and filter. On both
  sidebars it is a collapsible "API Reference" section (on a machine's, under
  the Files tab, with no fifth place tab), collapsed by default (a button with
  `aria-expanded`/`aria-controls`). It stays mounted once shown, so the
  filter survives a collapse. `Sidebar` shows none without
  `onOpenReference`, which only the page's own sidebar (not `chrome=native`)
  is given.
- **Main view.** `ReferencePane` is a header (API Reference, the page's
  label, Close) over one `<iframe>` of
  `reference.html?page=<id>&theme=<light|dark>#<anchor>` (`referenceUrl`;
  `reference.html` reads `?theme=` through `installReferenceTheme`).
  `App` keeps `reference` state; each pick is a new object, and the pane
  sends the one frame there with `contentWindow.location.replace`, so the
  browser's history gets no entry per pick. The notebook under it stays
  mounted: `.content.reference-open` makes its other children
  `visibility: hidden`, which keeps layout and scroll and removes them from
  focus and the accessibility tree (`display: none` can reset a scroller).
  A later light/dark change reaches the frame as a `ganymede-theme` event,
  not a reload. Opening another notebook or console closes the view.
  The palette's Show API Reference (`show-reference`, browser only, also a
  page command that answers false under `chrome=native`) opens it at the
  first page.
- **Insert.** In `reference.ts`, `frameExamplePost` returns a poster to a
  same-origin parent; `exampleActions` uses it for Insert only when there
  is no `webkit` handler, and Copy keeps the clipboard (the frame has
  `allow="clipboard-write"`). It posts
  `{type:'ganymede-reference-example', action, code, language}` to
  `location.origin`. The page also posts `{type:'ganymede-reference-page',
page}` after each render, which lets the pane label follow the frame's
  own page switcher and re-send Insert's enabled state once the buttons
  exist (the frame's `load` comes before the async render).
  `ReferencePane` accepts a message only if `event.origin ===
location.origin` and `event.source === iframe.contentWindow`, then
  `parseFrameMessage` re-checks the shape and the size (100 KiB of UTF-8,
  the apps' `APIReferenceExampleMessage` cap, non-empty). `App` inserts
  (`controller.insert('code', code)`, as `insert-snippet` does) only when
  the shown notebook's language (kernelspec first, then the file's, as
  `PageState.kernelLanguage`) is `typescript` or `ts`, and it is neither
  read-only nor a journal; the same test sets
  `__ganymedeReference.setInsertEnabled`. A successful insert closes the
  view; a refused one leaves it.

### Decisions

- A frame over `visibility: hidden` content rather than a second route or
  `display: none`/unmounting: the brief wants kernel, scroll and Insert to
  keep working, and the notebook pane's state is not cheap to rebuild.
- The language gate is the notebook's, not the example's: the apps check
  the notebook, and examples written in other languages exist.
- `reference.ts` imports the message constants from the small
  `reference-frame.ts`, so the app's main bundle doesn't pull in the
  reference renderer.
- No reload on a scheme change; `location.replace` for navigation.

### Tested

Vitest: `reference-index`, `reference-frame`, `reference`
(framed, not framed, webkit present, the page message), `Sidebar` (collapsed
by default, lazy fetch, filter parity, pick, missing index, machine tab),
`ReferencePane` (one frame reused, scheme, Insert state sync, origin,
source, shape, size, Copy, closed) and `App` (palette, native refusal, sidebar
pick, TypeScript insert, Python, read-only, refused cell, bad messages).
Playwright `e2e/reference-browser.spec.ts` (Chromium, in-browser TypeScript
kernel, so it needs no server): sidebar section, filter, open an entry,
Insert into a TypeScript notebook and see the new cell. The sandbox has no
`ganymede` binary, so it ran with global setup skipped, which this spec
doesn't use. It caught that the sidebar section and the pane both had the
landmark name "API Reference"; the section is now "API Reference contents".
WebKit was not run here.

### Pre-push review fixes

- **Offline index.** `reference-index.json` is in the workbox `globPatterns`
  (`vite.config.ts`); before, offline the sidebar said it wasn't bundled.
  e2e `offline` test: precache holds it and a reload with the network off
  lists the pages. It fails without the glob.
- **Layout.** No fifth place tab (four labels truncated): the same collapsed
  section sits under the machine sidebar's Files tab, hidden on the others
  with its filter kept. The ellipsis CSS is gone. The sidebar filter is named
  "Filter API reference index", distinct from the frame's.
- **Theme (replaced in review round 1 fixes).** A `storage` event on
  `ganymede-ui:theme` made the frame drop its event override, so its `?theme=` (the scheme when it was made) won. The
  pane now says its scheme again after each such event (one tick later, after
  the frame's own handler) and on every frame load.
- **History.** A framed `reference.html` replaces its history entry on a page
  switch instead of pushing, so Back after Close leaves nothing hidden.
- **Close first.** An outline pick, Go to Cell and Find (and next/previous)
  show the notebook before acting.
- **Nit.** `exampleActions` passes its own `win` to `frameExamplePost`.
- **Tests added** (each fails with its fix reverted): journal refused,
  console-for-console closes, outline/Go to Cell/Find close, `afterPick` on a
  narrow window, Escape in the filter stopping propagation, cached-path page
  post, replaceState when framed, storage/load scheme resend (replaced in review round 1 fixes), and in the e2e
  the notebook's `.jp-Cell` hidden and Tab from Close staying out of it.

### Review round 1 fixes

- **Theme drift.** Settings writes `ganymede-ui:theme`; the parent gets no
  `storage` event for its own write but the frame does, and its handler
  dropped the scheme the app had sent and fell back to `?theme=`. Fixed at
  the source: a framed page (`win.parent !== win`) keeps the scheme it was
  sent on a storage event and only re-reads the theme id. The pane also
  resends the scheme on every applied theme change (`onThemeChange`), not on
  a parent `storage` event, which never fires for its own writes; that
  listener and its test are gone.
- **Notices.** `.content.reference-open` no longer hides `.pane-notice`,
  `.storage-notice` and `.update-notice`, which sit above the pane (z-index
  9 and 10 over 8). jsdom has no stylesheet, so a test reads the rule and
  the z-indexes from `app.css`.
- **Re-picking the open notebook.** The sidebar's `onOpen` and `onOpenFile`
  (Files, Recents, Running, Journals) close the reference first; the path
  not changing no longer leaves it up.
- **Actions on the hidden notebook.** One rule: every command closes the
  reference unless it is on `KEEPS_REFERENCE` (palette, sheets, sidebar,
  save, lists); every toolbar button or menu item closes it except the
  sidebar toggle; the inspector toggles close it too.
- **Keys in the frame.** The pane listens on the frame's window after each
  load and re-dispatches modified keys (not copy, paste, cut, undo, redo or
  select all) as a cloned `keydown` on the app's window, calling
  `preventDefault` on the original when the app handled it, so `⌘S` does not
  open Save Page. Escape closes the reference unless the page used it (its
  filter had text, or it closed its own sidebar); in the page, an empty
  focused filter is blurred by the first Escape, so a second closes. Escape
  in the pane's header closes it too.
- **Index load.** A network error or 5xx rejects and says "Couldn't load the
  API reference index. Check your connection."; a 404 or non-index says it
  isn't bundled. Neither is cached; the next expand or an `online` event asks
  again.
- **Nits.** The `isTypeScriptLanguage` doc says it checks the kernel's
  language; the Unreleased note in `docs/shortcuts.md` now comes first.

Tests added (each fails with its fix reverted): the framed storage handler
(`reference.test.ts`), theme resend and key forwarding and Escape
(`ReferencePane.test.tsx`), re-pick, toolbar, commands and kept commands
(`App.test.tsx`), the CSS rule (`styles/reference-open.test.ts`), and the
index error and `online` retry (`reference-index.test.ts`, `Sidebar.test.tsx`).

### Review round 2 fixes

- **Inspector key.** ⌃⌥0 set the inspector open directly, so with the
  reference up it opened under `visibility: hidden`. One `toggleInspector`
  now closes the reference and toggles; the key and the `toggle-inspector`
  command both use it. The `setReference` in `toggleInspectorTab` was
  redundant (its callers all close the reference first) and is gone. No
  other global key changes the notebook or inspector: save, the palette and
  the sidebar are on `KEEPS_REFERENCE`, and the keyed palette commands run
  through `runCommand`. Tested on the app's window and forwarded from the
  frame.
- **Forwarded keys had no key code.** The cloned `keydown` carried `key` and
  `code` but not `keyCode`, which the shortcut matcher (Lumino) reads, so no
  forwarded key ever matched a shortcut. The copy now carries it.
- **Re-picking a text file** in the sidebar closes the reference: tested.
- **Toolbar.** The More menu's own button (and the other menu openers) and
  More > Command Palette… keep the reference (`data-keeps-reference`, and
  `keepsReference` on the menu item); picks of other items close it.
- **Theme id from other tabs.** The pane sends the scheme and the app's
  theme id in the `ganymede-theme` event (`{scheme, theme}`; a bare scheme
  string still works), and a framed page ignores `storage` events entirely,
  so the frame is the app's and nothing else's. A page that is not framed
  reads storage as before.
