## 2026-12-20, ganymede-ui UI Tests artifact names (tlockney/ganymede-ui#1519)

ganymede-ui's `UI Tests` workflow now runs one job per platform
(tlockney/ganymede-ui#1519), so a dispatch that captures screenshots
uploads `app-screenshots-macos`, `app-screenshots-ipad` and
`app-screenshots-iphone` instead of one `app-screenshots` artifact.
`docs/development.md` says so, and that the nightly run captures none (its
screenshot steps run only on a dispatch with `capture_screenshots`).
