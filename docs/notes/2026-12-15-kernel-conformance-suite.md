## 2026-12-15, kernel conformance suite (#1137)

Added `crates/ganymede-cli/tests/conformance.rs`, which drives a kernel over
the Jupyter protocol and checks the contracts Ganymede relies on: the run
contract (parameters in, `application/vnd.ganymede.result+json` out, through
`ganymede execute` and `POST /api/notebooks/run`), table output
(`application/vnd.dataresource+json`, and paging over `ganymede.table.v1`
including bad requests and an unknown table id), and the `ganymede.host.v1`
hello and a refused `notebooks.run`.

The kernel under test is a `Fixture` in `KERNELS` (kernelspec plus the cell
source per scenario); cdp-kernel is the first. A Python kernel that
implements these features adds one entry. The checks follow the shapes in
the code today; `docs/kernel-protocols.md` (#1136) is the spec they should
be kept in step with. Bad paging requests are checked for shape (`request`
echoed, a non-empty `error`, no `rows`), not exact wording. The e2e job
already runs `cargo test --workspace` with cdp-kernel installed, so it
needed no workflow change.
