## 2026-11-28, server update notice (#826)

Added a dismissible server update notice for the web UI when `GET /api/update`
(from tlockney/ganymede#956) reports a newer `ganymede` release.

### What changed

- **`src/lib/native.ts`**: Added `isNativeApp()` checking `chrome=native` and
  the Apple apps' registered `webkit.messageHandlers` names (`state`,
  `document`, `settings`, `openFile`, `openTab`, `agentKeys`, `kernelRelay`,
  `deviceRemote`). Matching our own handler names avoids false positives in
  third-party iOS WKWebView browsers that inject their own message handlers.
- **`src/lib/update-notice.ts`**: Added `parseUpdateResponse`,
  `fetchServerUpdate`, `shouldCheckServerUpdate`, per-version dismissal helpers
  (`ganymede-ui:update-notice` in `localStorage` with an in-memory fallback for
  private mode), and `useServerUpdate`. Because `ganymede serve`/`ui` starts
  its first update check asynchronously after binding the listener, a pending
  response (`enabled: true`, `checked_at: null`, `last_check_failed: false`)
  triggers a bounded startup retry (up to 5 tries at 3 s intervals); older
  servers (`404`), disabled checks, main builds, and errors stop immediately
  without console errors.
- **`src/components/UpdateNotice.tsx` & `src/styles/app.css`**: Added a
  floating bottom toast in the same visual family as `StorageNotice` (never
  shown alongside it, since `StorageNotice` is browser-backend only and
  `UpdateNotice` is server-backend only). Names the running and available
  versions, shows `ganymede update` in selectable monospace, and dismisses per
  target version.
- **`src/App.tsx`**: Wired `useServerUpdate(backend)` and rendered
  `UpdateNotice` in `.content`. Never fetched or shown in the native Apple apps
  or connected-machine windows.
- **Docs**: Updated [README.md](../../README.md) and
  [docs/architecture.md](../architecture.md) with `Unreleased.` notes.

### Verification

- Added unit and integration tests in `src/lib/native.test.ts`,
  `src/lib/update-notice.test.ts`, `src/components/UpdateNotice.test.tsx`,
  `src/App.test.tsx`, and `e2e/update-notice.spec.ts` covering newer version
  display, startup pending retry, up-to-date/disabled/404/network-error
  silence, native Apple app and connected-machine gating, and per-version
  dismissal persistence.
- Verified `npm run check`, `npm test`, `npm run build`, and
  `e2e/update-notice.spec.ts` (Chromium and WebKit) pass, and captured light
  and dark Playwright screenshots of the web UI showing the notice.
