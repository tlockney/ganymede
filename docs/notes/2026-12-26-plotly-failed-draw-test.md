## 2026-12-26, a failed Plotly draw is purged once (tlockney/cdp-kernel#605)

- Nothing tested that a failed draw drops its div from `drawn`, so that the
  next draw's `purgeGone` doesn't purge it a second time. A test now does;
  `plotly.ts` is unchanged.
