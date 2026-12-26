## 2026-12-22, audit fails on unsound and unmaintained indirect crates (#1216)

rustix 1.1.5, which `tempfile` brings in, has an unsoundness advisory (RUSTSEC-2026-0486), yet the `audit` job passed. `deny.toml` said such advisories fail it, but cargo-deny 0.19 added an `unsound` setting that defaults to `workspace`, and `unmaintained` has the same default: both skip a crate that only a dependency brings in. The one ignore in the file, for `smallstr` (through `yrs`), had stopped matching anything for the same reason, which cargo-deny reported only as a warning. `deny.toml` now sets both to `all`. With that, the old lockfile fails on rustix, and the `smallstr` ignore is needed again.

The same change updates rustix to 1.1.6 and two yanked crates, `pin-project-lite` and `saa`. `e2e/wasm-smoke` has its own lockfile, which `audit` never read and Dependabot's alerts hadn't flagged: it gets rustix, `pin-project-lite` and `ctutils` 0.4.9 (RUSTSEC-2026-0385). `audit` now checks that lockfile's advisories in a step of its own, and a change to it turns on the `deps` output of `scripts/ci-changes.sh`.

**Check the `windows-sys` lines after a `cargo update -p`.** Updating rustix also moved six crates from `windows-sys` 0.61 to 0.52, which their ranges allow. Those lines were put back by hand, and `cargo metadata --locked` accepts the result.
