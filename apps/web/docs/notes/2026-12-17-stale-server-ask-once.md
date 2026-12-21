## 2026-12-17, Stale background server: ask once after an unreadable check (#1441)

**Problem.** `ThisMacChecks` forgot every handled stale pid whenever
`staleBackgroundServer()` returned nil, but nil also meant "couldn't tell": the
2 s `launchctl print` timeout, `launchctl` failing to run, an unreadable or
invalid `jpserver-<pid>.json`, a failed live-loopback check. After **Later**,
one such check followed by a normal one asked about the same process again,
against the docs' "once per process per app run".

**Three states.** `BackgroundServerJobProbe.jobState()` now answers
`.running(pid:)`, `.notRunning` or `.unknown`. `staleBackgroundServer(in:)` returns
a `StaleBackgroundServerCheck`: `.stale`, `.notStale(jobPID:)` or `.unknown`.
`handle(_:)` leaves `handledStalePIDs` alone on `.unknown`, and on `.notStale`
forgets every pid except the one launchd still names. The scan path uses only
`.running`. `BackgroundServerJobState(launchctlOutput:)` reads the
output of a status-0 run, tested without launchd.

**Exit status.** After a completed run, status 0 reads the output (`.running` or
`.notRunning`); 113 (`Could not find service`, the normal not-loaded case) is
`.notRunning`; any other status, or termination by a signal, is `.unknown`,
since a crashed or refused `launchctl` says nothing about the job.
`BackgroundServerJobState(exitStatus:reason:output:)` is that pure mapping.
`.unknown` also covers a `launchctl` that couldn't run or timed out.

**Pipe.** `jobState()` waited for `launchctl` to exit before reading its pipe,
so large output could fill the pipe and stall the child until the timeout. It
now reads on a background queue, as `AppTailnet` does, and a timeout terminates
the child and answers `.unknown`.

**Probe tests.** `SystemBackgroundServerJobProbe` takes an injectable
`executable` and `arguments` (default `launchctl print gui/<uid>/<label>`).
`BackgroundServerJobTests` runs stand-ins: `/bin/sleep 5` with a 0.2 s timeout
is `.unknown` well under 5 s; a missing executable is `.unknown`; `sh -c`
printing `pid = 42` is `.running(pid: 42)`; 200 KB of output then `pid = 7` is
`.running(pid: 7)` (the pipe is read while the child runs); `exit 3` is
`.unknown`, `exit 113` is `.notRunning`, a self-kill is `.unknown`.

**Test.** `testAppModelConfiguresTheStaleServerHandling` greps `AppModel.swift`,
so a commented-out call passed. It now ignores `//` lines and strips `/* ... */` spans, and `AppModel`
asserts `isStaleServerHandlingConfigured` right after the call, so a debug
launch (the UI tests) fails if the call is lost.

Not built or run here (no macOS); CI's macOS job runs the XCTests.
