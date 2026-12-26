## 2026-12-23, the web app hash in the x86_64 Linux CLI (#1237)

The v0.24.0 release run failed its check that each CLI carries the
release's web app hash: the x86_64 Linux binary had no copy of the
64-character string, while the aarch64 Linux and Windows builds of the
same commit did. `RELEASE_SHA256` was only copied into a `String`, so
the compiler could store its bytes as immediate operands, which `grep
-aF` can't see. `install` now reads it through `std::hint::black_box`,
which keeps one contiguous copy on every target. Checked with Rust
1.100.1, CI's: an x86_64 Linux release build had no copy of the hash
without the change and one with it (1.97 kept a copy either way). The
run was cancelled before it published or uploaded anything; v0.24.0 is
released from this fix with `tag-release.yml`.
