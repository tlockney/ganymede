## 2026-12-24, TestFlight builds without a release (#1287)

A new TestFlight build needed a full release: a version bump, a release PR,
and every CLI, web and Mac artifact. `apple-testflight.yml` now builds the
iPad and iPhone app from whatever ref it is started on and uploads it, and
does nothing else ([Releasing](../releasing.md#testflight-builds-without-a-release)).

- In the v0.24.0 release run the `ios` job took 46 minutes: 30 of setup, 13
  to archive and upload, and under 3 for the notes. Most of the setup was
  the XCFramework's three slices, so `scripts/build-xcframework.sh` takes
  `GANYMEDE_FFI_TARGETS` and this build makes only the device's. The notes
  run in a Linux job. The new workflow hasn't been run yet, so how much
  that saves isn't measured.
- The build number is `<latest release's build number>.<run number>`, plus
  `.<attempt>` on a rerun. The Mac main build's version step moved to
  `scripts/apple-build-number.sh` so both use it.
- The workflow refuses when the tree's version isn't the latest release's:
  a number uploaded under an unreleased version could be above the one the
  release then uploads.
- On a branch, the TestFlight notes replace a merge of `main` with the
  changes it brought in, instead of listing "Merge branch 'main'".
- A dotted build number on iPad or iPhone now reports crashes to Sentry's
  `testflight` environment, not `main`: it may be a branch's build.
