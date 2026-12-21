## 2026-12-03, API Reference index (#1160)

Step 1 of #1160: the data behind the reference sidebar, with no UI yet. The build writes `reference-index.json` beside `reference.html`, and the apps decode it with `ReferenceIndex` (`apple/Sources/Ganymede/ReferenceIndex.swift`). Nothing shows it; the navigator tab that lists it comes in a later step.

### Web build

- `src/lib/reference-headings.ts` holds the heading scan and VitePress slugger that `src/lib/reference.ts` used to keep to itself: `extractMarkdownHeadings`, `preprocessReferenceMarkdown`, `slugify`, `uniqueSlug`, `headingPlainText` and the fence/frontmatter regexes. `reference.ts` imports them and re-exports `extractMarkdownHeadings`, `preprocessReferenceMarkdown`, `slugify` and `ReferenceHeading`, so the page renderer and the build-time index share one set of anchors and de-dup rules instead of drifting.
- `scripts/reference-docs.ts` builds the index in `generateBundle`, only when a target loaded `virtual:reference-docs` (Quick Look and runner builds emit nothing). The shape is `{ "pages": [ { "id", "label", "title", "packageName", "packageVersion", "entries": [ { "title", "anchor", "level" } ] } ] }`; entries are the `##` and `###` headings in page order, with the text the page renders (inline code unwrapped) and the `id` the page gives the heading, de-duplicated the same way (`notes`, `notes-1`). Level 1, level 4 and deeper, and headings inside fences are left out.
- The index is a sibling of `reference.html` in `dist/`, so the app's bundled `web/` carries it the same way.

`npm run check` first failed on `scripts/reference-docs.ts(15,41): error TS5097` — the script imported `../src/lib/reference-headings.ts`, and `tsc` reaches the script through `src/lib/reference.test.ts`. The import is now `../src/lib/reference-headings.js`: `moduleResolution: "bundler"` maps it to the `.ts` source, no tsconfig option changed, and Vite's config loader resolves the explicit extension instead of warning about a missing one.

### Swift model

`ReferenceIndex` is `Decodable`, `Equatable`, `Sendable`, with `Page` and `Entry` nested. `load(from:)` reads `reference-index.json` directly under a root and returns nil when the root is nil, the file is missing, or the JSON is malformed — no schema version, so an index the build doesn't write simply doesn't exist. `filtered(_:)` keeps every page for an empty or whitespace query; otherwise it matches entry titles, and a page whose `label` matches keeps all its entries. Matching folds case and accents and drops whitespace and dots from both sides, so `host notebooks` finds `host.notebooks.run`. Pages with no match drop out. No SwiftUI, no Observation, no singleton: Mac and iOS share the model, and the destination state arrives with the UI.

### Tests

- `scripts/reference-docs.test.mjs`: the index asset is emitted with images only after the virtual module is loaded, with the page's `label`, package name and version; level 2 and 3 headings carry rendered anchors and levels while fenced, level 1 and level 4 headings don't; duplicate headings de-dupe as `notes` / `notes-1`; a page with no sections keeps its entry in the index with `entries: []`; the real bundled pages have no level 1 titles.
- `src/lib/reference.test.ts`: for every bundled page (jupyter, widgets, device), the index's anchors and titles equal the level 2 and 3 headings the page renders, so a cdp-kernel bump whose headings render differently fails the test.
- `src/lib/reference.test.ts`: the index's anchors and titles equal the headings the rendered `device` page carries for the same Markdown.
- `apple/Tests/GanymedeTests/ReferenceIndexTests.swift`: decodes a fixture, nil root, missing file, malformed JSON, `isSubsection` from `level`, and the filter table — empty, whitespace, case, accents, spaces and dots, page-label match, entry-only match, no match.

`ReferenceIndex.swift` is added to both `GanymedeTests` targets in `apple/project.yml`; the test targets compile their own file lists.

### Commands

- `npm run check` — passed.
- `npm test` — passed, 165 files, 2943 tests.
- `npm run build` — passed; `dist/reference-index.json` written beside `dist/reference.html`.
- `xcodebuild build` for `Ganymede` (macOS) and `Ganymede-iOS` (iPad Pro 13-inch M5 simulator, arm64; a generic simulator destination fails to link because the FFI XCFramework has no x86_64 slice) — both succeeded.
- `xcodebuild test -only-testing:GanymedeTests/ReferenceIndexTests` on macOS — 11 tests, 0 failures.
