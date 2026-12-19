## 2026-12-19, ganymede execute --expect-from (#1164)

`ganymede execute --expect-from SOURCE` takes the expected values from a
reference instead of a hand-written `--expect` file. A `.ipynb` SOURCE is
run first, with the target's parameters, kernel option, timeout and grants,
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
