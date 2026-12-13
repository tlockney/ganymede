## 2026-12-13, rustls ring deprecation and resvg 0.51 (#1129)

Dependabot's cargo group update (#1126) failed CI on two patch/minor
bumps that changed APIs:

- **rustls 0.23.48 deprecated its ring provider** (no post-quantum key
  exchange) and points at aws-lc-rs. ganymede-gateway keeps ring because
  aws-lc-rs doesn't cross-build for iOS without cmake, so `tls_config`
  and the gateway tests' clients carry `#[expect(deprecated)]` with the
  reason (an `expect` warns once the deprecation goes away). rustls still ships the provider and allows the same warning
  inside its own crate. If a later rustls drops ring, the gateway needs
  another provider that builds for iOS.
- **resvg 0.51 moved fonts and the image resolver out of
  `usvg::Options`** into a `usvg::Resolvers` argument to
  `Tree::from_str`. `svg.rs` loads the system fonts into a
  `fontdb::Database` on the first SVG, as before, and keeps a
  `FontdbResolver` over it in a static. It doesn't use
  `FontdbResolver::system()`: that loads inside a `LazyLock`, which would
  stay poisoned after a panic, while a panic in `OnceLock::get_or_init`
  leaves the cell empty for the next SVG to retry. `<image href>` still
  resolves only `data:` URLs; nested SVGs ignore external images in 0.51
  as before. A new test, `draws_text_with_system_fonts`, checks that text
  draws ink (skipped on a host with no fonts); with an empty font
  database it fails. It names an installed family: on GitHub's ubuntu
  runners `sans-serif` drew nothing, because fontdb maps a generic family
  to fontconfig's first preference even when that font isn't installed.
  main (resvg 0.50) does the same; the fix is #1131.
- **New crates from resvg 0.51**: `filtra`, `filtra_core`,
  `filtra_kernels`, `filtra_types` 0.1.1 (LaurenzV/filtra, resvg's new
  filter backend) and `fearless_simd` 1.3.0 (linebender), all
  Apache-2.0 OR MIT. resvg depends on them whatever its features, so
  taking 0.51 means taking them. `fearless_simd` uses `unsafe` for SIMD
  intrinsics behind safe wrappers. The no-`unsafe` choice in
  2026-11-03-mcp-svg-images.md was about memory-mapped font files, which
  another process can change under the reader; that stays off. SIMD
  intrinsics carry no such outside input, and resvg already relied on
  tiny-skia's SIMD code. Staying on 0.50 would leave the svg path behind
  on fixes.

Checked locally: `cargo clippy --workspace --all-targets -- -D warnings`,
the svg and ganymede-gateway tests.
