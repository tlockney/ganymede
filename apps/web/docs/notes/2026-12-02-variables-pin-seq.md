## 2026-12-02, Variables inspector: monotonic pin sequence and a stale evaluation rejection test (#1101)

Two follow-ups from the review of #1088 in [`src/lib/useVariables.ts`](../../src/lib/useVariables.ts):

- `pinExpression` numbered each request as the pin's last sequence plus one, and `load()` deletes a pin's entry when it refreshes pinned watches. A slow retry of a failing pin that spanned two idle refreshes and a fast second retry could then both get sequence 1, so the slow reply passed the staleness check and overwrote the newer result. Pin requests now take their number from a counter that only increases (`nextPinSeqRef`), as page loads already do with `nextNodeSeqRef`. The per-pin map still records which request is current, and deleting an entry still drops every reply in flight for that pin.
- Review follow-up: `load()` evaluates each pin, then merges the results at commit. A retry sent after a pin's refresh evaluation could commit a fresh value first, and the refresh's older result (an error, say) then replaced it. `load()` now records each pin's request number when it sends that pin's refresh, and at commit keeps the live entry (and its sequence entry) for any pin whose number changed since.
- Added a test for the `evalSeq` check in `loadNodePage`: a page request under an older evaluation rejects while a newer `evaluate()` is still waiting on the kernel, and the inspector must stay `ready` instead of switching to the error state. Before, only the out-of-order success path was tested, and that one is also caught by the page sequence check.

Tests: `drops a stale pinned retry reply that spans two idle refreshes (#1101)` fails with the old sequence formula; `keeps a pin retry result that commits while an older idle refresh is in flight (#1101)` fails without the commit-time check; `ignores a stale evaluation page rejection while a newer evaluate is pending (#1101)` fails with the `evalSeq` condition removed from `isStale`.

Commands: `npm ci`, `npm run check`, `npm test`, `npm run build`. The change is inside the hook and has no Playwright coverage, so `npm run e2e` was not run.
