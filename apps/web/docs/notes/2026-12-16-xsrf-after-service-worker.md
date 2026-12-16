## 2026-12-16, Writes after the _xsrf cookie expires under the service worker (#1418)

What broke: `ganymede serve --static-dir dist` sets the `_xsrf` cookie only
on the HTML pages it serves. Under the Workbox service worker, navigations
to `/` come from the precache, so the server never sets it again. Once the
cookie expired or was cleared, every state-changing request on the login
cookie failed with 403 "'_xsrf' argument missing from POST" (Open Sample
Notebook: "Couldn’t copy the sample"). The Apple apps' This Mac window
showed the same symptom (#1295) from another cause, the server's 304 and
missing `no-cache` (fixed in ganymede#1107); this change also covers its
cookie expiring while the window stays open.

The fix: `src/lib/xsrf.ts`, `xsrfFetch`, is the `fetch` of the settings
for the page's own server on its login cookie (`settingsFor`, when there is
no `url`, `token` or `machine`). A write with no `X-XSRFToken` (JupyterLab's
`makeRequest` adds it from the cookie, so none means the cookie is gone)
first does one `GET <base>?_xsrf_refresh=<time>`, reads the browser's own
`_xsrf` cookie, adds the header (and a JSON `Content-Type` if none), and
sends the write once. Concurrent writes share one refresh; it is forgotten
when it settles, so a later expiry refreshes again. A refresh that fails or
sets no cookie (`npm run dev`) leaves the write unchanged, so the 403 still
shows as before. Reads and requests that carry the header pass through. A write cancelled
while the refresh runs (the Run sheet's Cancel) rejects at once.

Why the refresh URL reaches the server: the precache ignores only `utm_*`,
`fbclid`, `page` and `theme` (`ignoreURLParametersMatching`), so
`/?_xsrf_refresh=…` is not a precache key; it is not a navigation, so
`navigateFallback` doesn't apply; no runtime route matches it. Keep
`_xsrf_refresh` unignored, as `token` is.

Other write paths (`run.ts`, `host-grants.ts`, `room.ts`, `room-recovery.ts`,
`trustNotebook`) all use `ServerConnection.makeRequest` with these settings,
so they get the fix.

What's left: token connections need no XSRF, and machine windows keep
`confinedFetch`: the app's server adds their credential. Both are unchanged.
