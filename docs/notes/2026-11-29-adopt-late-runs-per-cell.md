## 2026-11-29, adopt late agent runs per cell (#763)

Follow-up from the #784 review on #763: an agent's own runs are now adopted
into its read mark cell by cell as each finishes, rather than once when the
whole timed-out batch ends.

Previously, `execute::run_and_wait` waited for a single `BatchEnd` after
the entire batch completed and spawned a task calling `adopt_own_runs` for
all queued ids at once, and `notebook_run_all` / `run_cells` also called
`self.own_runs` for every queued id when `run_and_wait` returned. Two bugs
followed:

- After a timeout, a finished earlier cell stayed unadopted until the rest
  of the batch ended, so intermediate tool calls misreported it as `ran` by
  someone else.
- A person's re-run of an earlier cell while later cells were still queued
  or running was overwritten as the agent's own when the batch finished.

What changed:

- `execute.rs`: `RoomCmd::Enqueue`, `Batch`, and `RoomCmd::Done` carry an
  optional `OnCellDone` (`Arc<dyn Fn(&str, u64) + Send + Sync>`).
  `RoomExec::finish` returns the `execution_count` written to a code cell
  (or `None` when skipped, deleted, converted away from code, or when the
  kernel sent no `execute_input`), and `RoomExec::handle` invokes
  `on_done(cell_id, count)` in the same room-task turn right after
  `room.edit`. That makes the room update and read-mark adoption atomic —
  no scheduling window between `Done` and a concurrent `notebook_read` or
  `@@changed` check, no timeout-boundary race, and no extra background task
  spawned on timeout.
- `execute.rs`: `run_worker` delivers `BatchEnd` through a new
  `RoomCmd::BatchDone` command on the room channel so a non-timeout
  `run_and_wait` wakes only after every preceding `RoomCmd::Done` (and its
  `on_done` callback) has been applied in the room task.
- `mcp.rs`: replaced `own_runs_late` and the post-`run_and_wait`
  `self.own_runs` calls in `notebook_run_all` and `run_cells` with
  `Notebooks::on_own_cell_done`. The callback holds only `marks`, a
  `Weak<ClientState>` (so closing a session still drops its room holds
  immediately while a timed-out cell runs, and a session that reads after
  starting a run still adopts later cells), the initial token snapshot (so
  external hooks polling `since` after disconnect still see adopted runs),
  and `path`.

Tests:

- Unit test `on_cell_done_fires_only_when_code_cell_gets_an_execution_count`
  in `crates/ganymede-server/src/execute.rs`.
- Deterministic gated-kernel integration tests in
  `crates/ganymede-server/tests/http.rs`:
  `mcp_adopts_late_runs_per_cell_as_each_finishes`,
  `mcp_adopts_each_cell_before_batch_ends_even_without_timeout`,
  `mcp_timed_out_batch_failure_adopts_failed_cell_not_skipped_cells`, and
  `mcp_late_run_adopts_after_session_disconnect_and_handles_room_close`.
