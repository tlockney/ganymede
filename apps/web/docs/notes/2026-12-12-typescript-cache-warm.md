## 2026-12-12, first visit caches TypeScript for offline typed help (#1333)

A worker keeps the service-worker controller its page had when it was
created. On a first visit the language worker could start before
Workbox's worker claimed the page, fetch TypeScript past it, and leave
the `kernel-typescript` cache empty, so typed help failed offline until
a later visit.

Of the issue's four options, warming the cache from the page (2) keeps
typed help as fast as before and downloads nothing for people who never
use TypeScript. When `createWorker` runs while the page has no
controller, `warmWhenControlled` waits for `controllerchange` and then
fetches every served TypeScript file from the page, six at a time (bodies read),
through Workbox's CacheFirst route. Most answers come from the HTTP cache
the worker just filled. `virtual:kernel-typescript` now also exports
`files`, the URL of every file it serves. Starting the worker only once
the page is controlled (1) would delay typed help on a first visit,
precaching (3) costs 9.7 MB for everyone, and restarting the worker (4)
loses its state.

The WebKit spec no longer waits for the controller: it holds `sw.js`
with a route until typed help has started, checks the page is still
uncontrolled, then releases it and polls the cache. Without the fix the
poll times out.
