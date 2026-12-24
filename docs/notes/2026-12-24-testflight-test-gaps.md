## 2026-12-24, TestFlight build test gaps (#1290)

Follow-ups from the review of the TestFlight build workflow (#1287).

- A squash of a merge of `main` keeps the title "Merge branch 'main' into
  x" but has one parent, so there is no second parent to list changes from.
  `changesSince` already checked for that; now a test does too.
- `build-xcframework.sh` refuses `*` with or without `set -f`: without it,
  the shell expands `*` and the error names the first file in the tree. The
  test checks that the error names `*`.
- [Releasing](../releasing.md#testflight-builds-without-a-release) says that
  a run with `upload=false` still sends debug symbols and source maps to
  Sentry.
