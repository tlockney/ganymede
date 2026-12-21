## 2026-12-02, Variables inspector: a superseded pin is not a failed pin (#1132)

Follow-ups from the reviews of #1130 (#1101), in [`src/lib/useVariables.ts`](../../src/lib/useVariables.ts):

- `pinExpression` returned `false` both when a pin could not be made (pin limit, no pure evaluate) and when its reply was dropped because a newer request for the same pin (a retry, or an idle refresh) now owns the pin's value. The `pin-variable` page command then reported a failure for a pin that existed and whose value a newer request owned. `pinExpression` now returns a `PinResult`: `pinned`, `superseded`, `limit`, `unsupported` or `dropped` (the pin was removed or the kernel changed while it evaluated). `pin-variable` in `App.tsx` reports success through `pinSucceeded`, which accepts `pinned` and `superseded`.
- The #1101 test "keeps a pin retry result that commits while an older idle refresh is in flight" checked its final assertions after one `setTimeout(0)`. It now waits for `load()` to commit, seen as a new `pinned` array, so it can't pass without exercising the commit-time check if `load()` ever takes more ticks.

Tests: "drops a stale pinned retry reply that spans two idle refreshes (#1101)" now expects the slow retry to return `superseded` and `pinSucceeded` to accept it; a new test covers `pinSucceeded` for every result. Hook tests cover `dropped` (unpinned, or the kernel changed, while the pin evaluates), `unsupported` (no pure evaluate, empty expression) and `limit` (12 pins). Through the page command, "pin-variable reports success for a superseded pin and failure at the pin cap (#1132)" in `App.test.tsx` runs a slow pin and a faster retry of it (both `true`) and a 13th pin (`false`); it fails if `pin-variable` accepts only `pinned`.

Commands: `npm ci`, `npm run check`, `npm test`, `npm run build`. The change is inside the hook and the page command, which Playwright doesn't cover, so `npm run e2e` was not run.
