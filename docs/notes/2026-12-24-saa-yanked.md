## 2026-12-24, saa 5.6.10 yanked (#1291)

`Cargo.lock` moves `saa` from 5.6.10 to 5.6.11. 5.6.10 was yanked a day after its release, and 5.6.11 fixes a null-pointer dereference in the wait queue. The crate comes in through `zeromq`, by way of `scc`, so it ships in the kernel host.

This is the third yanked `saa` in three days: #1216 replaced 5.6.2 and #1242 replaced 5.6.8. `cargo deny check advisories` only warns about a yanked crate, so the `audit` job stays green: read its warnings, not only its result.
