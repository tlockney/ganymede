## 2026-12-23, domutils and es-toolkit advisories in the web app (#1240)

`apps/web`'s lockfile takes `es-toolkit` 1.54.0 (through mermaid; GHSA-mc5p-3gj7-h877) and `domutils` 4.1.2 (through `sanitize-html` and linkedom; six advisories about deeply nested documents). A second `domutils`, 3.2.2, came in through linkedom's htmlparser2 10, and the 3.x line has no fix. linkedom 0.18.15 is its latest release, so an override gives it htmlparser2 12.0.0, the version `sanitize-html` already uses. Drop the override when linkedom requires 12 itself.

npm marks linkedom as a dev dependency, but `scripts/kernel-modules.ts` bundles it into the app for `jupyter.chart`. So `npm audit --omit=dev` doesn't cover everything the app ships: the full `npm audit` does.

linkedom uses only htmlparser2's `Parser`, but its `parseHTML` gives different results with 12: `linearGradient` in inline SVG keeps its case, CDATA in inline SVG becomes text instead of a comment, entities in `<textarea>` and an inline SVG's `<style>` are decoded, and `<iframe>` and `<plaintext>` contents stay raw text. linkedom writes `<textarea>` text back without escaping it, so a cell that parses untrusted HTML and serializes it again can now turn that text into markup. `jupyter.chart` parses only a fixed empty document, so charts are unaffected.

The bundle's file name held only linkedom's own version, so this update would have changed its content under the same URL, and a web view could have kept running its cached copy. `scripts/kernel-modules.ts` now adds a hash of the lockfile to the name.

npm's `update` and `install` left the old htmlparser2 in place under linkedom after the override was added. Removing the `node_modules/linkedom/node_modules/*` entries from the lockfile first made npm resolve them again. npm 10's `audit fix` also dropped every `libc` field from the lockfile; npm 11 kept them.

The same change moves `saa` (through `zeromq`) from 5.6.8 to 5.6.10. 5.6.8 was yanked about an hour after #1216 took it.
