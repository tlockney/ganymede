## 2026-12-11, Variable viewer e2e: Refresh timer, frame title, Map sorts (#1257)

- **Refresh.** The kernel's 6 s timer that changes `ships[0]` started before
  the viewer opened and before three page-size refetches. On the nightly
  WebKit run (2026-12-11, 943d343) a refetch already showed `later`, so
  `not.toContainText('later')` failed though Refresh works. The test now
  closes the viewer, arms a 10 s timer, opens it again and checks the first
  page before Refresh; only one page fetch sits inside the window.
- **Trusted HTML frame.** The title check ran once, right after `#bold`
  showed, possibly before the broken image's `onerror` fired. It now waits
  for the image to fail inside the frame, then samples the title for 1.5 s,
  as the untrusted test does.
- **Map sorts.** `flights` mapped f000…f299 to 299…0 in key order, so the
  natural order, key ascending and value descending all started on f000 and
  those checks leaned on `aria-sort`. Viewer.ipynb now inserts it from f150
  round to f149 with values `(i * 7 + 1) % 300`: natural f150, key
  ascending f000, key descending f299, value ascending f257, value
  descending f214.
