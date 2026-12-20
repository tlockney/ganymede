## 2026-12-19, ganymede execute --expect-from (#1164)

`ganymede execute --expect-from SOURCE` takes the expected values from a
reference instead of a hand-written `--expect` file. A `.ipynb` SOURCE is
run first, with the target's parameters, timeout and grants (on its own kernelspec, not the target's `--kernel`),
and is never written back, so the reference file is byte-identical after the
command. Any other SOURCE is a saved `--results` line: one line, status
`ok`, a non-empty `results` object. The point is the Python-reference versus
cdp-kernel comparison in one command.

The reference's values become an `Expectation` through `parse_expect`, so
there is one comparison path, the one `--expect` uses. Each value is wrapped
as `{"value": v}` first, so a result that is itself an object with a
`value` key is not read as a per-result spec. Every result in the reference
is checked; the target's extra results are ignored and listed as `unlisted`,
as with `--expect`.

The issue left the tolerance form as a question, which went unanswered, and
its comment said the fixer would take option 1. So `--tolerance rel=X,abs=Y`
is one tolerance for every result, valid only with `--expect-from`. Without
it the defaults of an expect file apply (`rel` 1e-9, `abs` 0). Per-result
tolerances (option 2) and a sidecar file (option 3) are not built; an
`--expect` file still covers per-result tolerances.

A reference run that fails (a cell errors, a timeout, no named results, an
unreadable file) stops the command before the target runs. It prints the
error naming the reference, a results line with status `error` for the
target, and exits 1, as any failed run does. The CLI has no separate exit
code for a failed run: 1 is also a failed check, and 2 is a usage error,
which a bad saved line or `--tolerance` is.

### Review round: kernel, signal, verbosity

`-k/--kernel` applies only to the target. The reference always runs on its
own `metadata.kernelspec.name`; with none, the reference run fails with an
error naming the reference and saying it has no kernelspec, and the target
does not run. The point of the command is to compare two kernels, so one
flag that picked both would defeat it.

A stop signal during the reference run now prints a results line (status
`error`, "stopped by a signal") before exiting with the signal's code, as a
signal during the target does. It printed nothing before. `-v` also reports
the reference's cells; its `reference: N cells executed, M errored` line is
always printed.

The reference's `record_params` call was dropped: the reference is never
saved, and a kernel sees parameters only through `GANYMEDE_PARAMS`, so the
notebook metadata it wrote was unobservable. The reference's wiring is now
tested: a real-kernel test (ipykernel reference, cdp-kernel target, `-p
x=1`) pins its env, a fake-kernel test pins that a skipped cell's stale
saved result is not expected, and a cdp-kernel test pins that `--grant`
applies to its host calls (the fake kernel in the CLI has no host client).

### Review round: errors, traceback, default tolerance

The reference run never allows errors: `--allow-errors` and
`--allow-error-name` apply to the target only. With them on the reference,
a cell that raised left its result uncomputed, hence not expected, and the
check could pass on a result the reference never produced. Any erroring
reference cell now fails the reference run, and the target does not run. A
failing reference also prints the failed cell's traceback, as a failing
target does (one shared helper).

The issue comment promised "exact match" as the default. The code keeps
`--expect`'s defaults (`rel` 1e-9, `abs` 0) instead: one comparison path,
and near-exact absorbs the float noise between kernels (ipykernel against
cdp-kernel) that an exact match would report as a difference. `--tolerance
rel=0,abs=0` asks for exact.
