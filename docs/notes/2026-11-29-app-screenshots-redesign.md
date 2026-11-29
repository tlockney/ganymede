## 2026-11-29, App screenshots and v0.19.0 app docs sync (#1033)

Refreshed the native app screenshots and updated the landing page, README,
app guide, and screenshot tooling after `ganymede-ui` `v0.19.0` shipped
the visual redesign (`ganymede-ui#844` Step 8).

- **Screenshot capture.** Bootstrapped a temporary detached `ganymede-ui`
  worktree at `origin/main` against `GanymedeFFI.xcframework` and the
  `ganymede` `v0.19.0` CLI, then ran `apple/scripts/capture-screenshots.sh`
  (`ScreenshotUITests` on macOS, `ScreenshotUITests-iOS` on iPad Pro
  13-inch landscape and iPhone 18 Pro portrait) to produce all six Fremont
  Bridge captures: `mac-{light,dark}.png` (`2560x1640`),
  `ipad-{light,dark}.png` (`2752x2064`), and `iphone-{light,dark}.png`
  (`1206x2622`). Visually checked every PNG before copying into
  `docs/images/apps/`. One cold-start iPad simulator runner launch exited
  unexpectedly right after the `trust-button` check; retrying
  `SCREENSHOT_PLATFORM=ipad` against the warmed `DerivedData` completed
  both iPad shots cleanly in 45 s.
- **Landing page, README, and app guide.** Updated alt text, captions, and
  prose in `site/index.html`, `README.md`, and `docs/app.md` to match the
  Fremont Bridge captures and the shipped `ganymede-ui` `v0.19.0` feature
  set (navy/cream/orange palette, custom Mac tabs, glass sidebar with
  unified Find, bottom status bar, iPad/iPhone touch redesign, Background
  Server LaunchAgent, shared `ganymede.toml` settings, Bleeding edge update
  channel, per-remote start folder, and local data-file loading in
  `jupyter.sql` on in-app and browser kernels). Because `ganymede-ui`
  `v0.19.0` is already published, no `**Unreleased in ganymede-ui.**`
  markers were added.
- **Screenshot script and development docs.** Replaced the manual
  `Orbits.ipynb` / `screencapture` flow in `docs/scripts/app-screenshots.sh`
  with a wrapper around `ganymede-ui`'s `apple/scripts/bootstrap.sh` and
  `apple/scripts/capture-screenshots.sh` (supporting `--skip-bootstrap`,
  `--only`, and release-tag `GANYMEDE_REF` downloads without cloning Rust
  sources), and updated the "App screenshots" section of
  `docs/development.md` to match.
