## 2026-11-28, Cache and build ganymede CLI in ui-tests workflow (#919)

Fixed `.github/workflows/ui-tests.yml` failing on `apple/build/cli/ganymede` when `./.github/actions/apple-setup` hits its `GanymedeFFI.xcframework` cache:

- Added `actions/cache` for `apple/build/cli` keyed on `ganymede-cli-${{ runner.arch }}-${{ env.GANYMEDE_REF }}`.
- When `apple/build/cli/ganymede` is missing after `apple-setup` (i.e., on an `.ffi-cache` hit), checks out `tlockney/ganymede` at `GANYMEDE_REF`, caches Rust deps, and builds `ganymede-cli` for `aarch64-apple-darwin` (or downloads and SHA-256 verifies the release tarball for `v*` tags).
