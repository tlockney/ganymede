## 2026-12-17, Mac screenshots for v0.21.0 (#1085)

The Mac app screenshots (`docs/images/apps/mac-light.png`, `mac-dark.png`, 2560×1640) are retaken from ganymede-ui v0.21.0 with `docs/scripts/app-screenshots.sh --only mac` on a Retina Mac. The sidebar now shows six tabs, with Reference added after Journals, so the alt texts in the README, `docs/app.md` and the landing page name it, and the landing page's `TODO(#1085)` comment is gone. The iPad and iPhone shots were retaken on 2026-12-15.

Two things stalled the capture on that Mac. Both are outside the script:

- The test build signed without a team couldn't open its sample notebook. Signing the app and its test runner with the development team fixed that.
- With the worktree on an external drive, macOS asks whether Ganymede may access files on a removable volume. The test waits behind that prompt until someone clicks Allow.
