## 2026-11-29, offline cell API reference page (#423)

Added the web/TypeScript and `@tlockney/ganymede-device` packaging pieces of
the offline cell API reference (`reference.html`):

- **`packages/device/package.json`**: Added `"docs/reference.md"` to `"files"`
  and exposed `"./docs/reference.md"` in `"exports"` so the generated `device`
  API reference ships with the package alongside `dist` and `src`.
- **`scripts/reference-docs.ts`**: Added a Vite virtual module plugin
  (`virtual:reference-docs`, registered in [`vite.config.ts`](../../vite.config.ts)
  and [`vitest.config.ts`](../../vitest.config.ts)) that discovers installed
  reference Markdown pages from `node_modules` at build time — always bundling
  `@tlockney/ganymede-device`'s `docs/reference.md` and conditionally bundling
  `@tlockney/cdp-kernel`'s `docs/jupyter-reference.md`,
  `docs/widgets-reference.md`, and `docs/images/widgets/` when shipped, while
  gracefully omitting pages a package does not include yet. Relative links,
  sibling guide links, cross-page reference links, YAML frontmatter,
  `<!-- notebook: … -->` markers, and ` ```ts cell ` fence modifiers are
  normalized offline (mirroring `ganymede/docs/scripts/fetch-cell-api.mjs`)
  without touching fenced code blocks or inline code spans, and image assets
  are emitted under `reference-images/` only for builds that import the virtual
  module (leaving `dist-quicklook` and `dist-runner` untouched).
- **`reference.html`**, **`src/reference.ts`**, **`src/lib/reference.ts`**, and
  **`src/styles/reference.css`**: Added `reference.html` to `PAGES` in
  [`vite.config.ts`](../../vite.config.ts) (so `OTHER_PAGES` excludes it from
  Workbox's `navigateFallback` and precaches it offline). The viewer reuses
  `@jupyterlab/markedparser-extension`, `@jupyterlab/codemirror`, and
  `@jupyterlab/apputils`'s `Sanitizer` with VitePress-compatible heading slugs
  so every `#method-anchor` link in the generated docs resolves offline, plus
  page switching, TOC filtering, deep links (`?page=…#…` and bare `#anchor`),
  GitHub-style callouts, and live light/dark theme sync (`prefers-color-scheme`,
  `?theme=`, `ganymede-theme`).
- **Syntax-highlighting catch**: Testing against the full 3,600-line
  [`packages/device/docs/reference.md`](../../packages/device/docs/reference.md)
  caught that `@jupyterlab/markedparser-extension`'s internal `LruCache`
  defaults to 128 entries, evicting syntax highlights for the first half of the
  document before rendering. Passing an empty registry to `createMarkdownParser`
  and highlighting fenced code blocks post-sanitization with CodeMirror's
  `EditorLanguageRegistry` + `@lezer/highlight` fixes every block and avoids
  running thousands of highlight `<span>` tags through `sanitize-html`.
- **Hardening & offline PWA review fixes**: Added Workbox
  `ignoreURLParametersMatching` for `page` and `theme` (keeping `token`
  unignored) and `{icons/*.svg,reference-images/**/*.svg}` in
  [`vite.config.ts`](../../vite.config.ts) so `/reference.html?page=…&theme=…`
  and SVG widget images precache offline with zero Workbox warnings; parsed
  sanitized HTML inside an inert `<template>`, stripped media/form elements and
  backslash protocol-relative URLs, used `Promise.allSettled` for syntax
  grammar loads, rendered detached fragments with `renderedPageId` tracking and
  same-page `hashchange` coalescing, preserved empty/dot-relative Vite `base`
  paths, and updated [`scripts/ci-changes.sh`](../../scripts/ci-changes.sh) so
  edits to `packages/device/docs/reference.md` run `e2e` and `macos` jobs.
- **Follow-up**: Native Apple `Help > API Reference` menu / iPad & iPhone
  Settings wiring and the `**Unreleased.**` entry in
  [`docs/apps.md`](../apps.md) remain for the Apple follow-up PR on `#423`.
