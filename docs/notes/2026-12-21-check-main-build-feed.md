## 2026-12-21, Check the published Mac main-build feed (ganymede-ui#1496)

`apple-main-build.yml`'s publish job now ends by reading back the `main-build` prerelease's `appcast.xml` and asset list and running `apps/apple/scripts/check-main-build-appcast.py` on them. The script came from ganymede-ui, where no workflow ran it. It checks that the feed and its enclosure carry signatures, that the build number is `<release>.<run>`, and that the enclosure is a zip the prerelease has, at the length the feed gives. A new `--build` option also fails a feed that offers another build than the one just uploaded. The script's default repository is now this one. `test-check-main-build-appcast.sh`, beside it, runs it on a good feed and eight broken ones, in `apps.yml`'s `apple-macos` job.

**Why `gh` fetches the files.** The script can fetch them itself, but without a token, and hosted runners share addresses and so GitHub's unauthenticated rate limit. The job saves both with its own token and passes them as `--appcast` and `--assets`.

**What it doesn't do.** It runs after the upload, so a failure turns the run red and leaves the build published. It checks that signatures are present, not that they verify: Sparkle does that in the app.

`MacAccessibilityAndLayoutUITests.testTheKernelPopoverHasItsButtonsAndStaysOnTheChip` said the kernel popover "hangs under the chip" but checked only that the two overlap sideways. It now also checks that the popover's top is at or below the chip's bottom edge.
