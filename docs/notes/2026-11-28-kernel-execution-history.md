## 2026-11-28, per-kernel execution history API (#1006)

Added a bounded per-kernel execution history ring buffer and two
read-only REST endpoints so clients (such as a menu bar monitor) can
inspect running and recent cell executions without keeping a notebook
window or kernel websocket open:

- `GET /api/kernels/{id}/executions` — returns up to the last 50
  executions for one running kernel, newest first (404 when the kernel
  is unknown or has shut down). Accepts an optional `?limit=` parameter
  clamped to 50.
- `GET /api/executions` — returns recent executions across all running
  kernels, newest first. Accepts an optional `?limit=` parameter
  (default 50, clamped to 500).

Both routes sit behind the existing `/api/*` auth middleware (`403`
without a token/cookie/tailnet login). Standard Jupyter `/api/kernels`
and `/api/kernels/{id}` responses (`KernelModel`) remain unchanged so
`jupyter_server` compatibility is preserved.

### Design

The ring buffer (`ExecutionHistory`) and JSON models (`KernelExecution`,
`ExecutionStatus`) live in `ganymede-api` beside `KernelLog`, stored
directly on each `RunningKernel` rather than in a server-wide map:

- Each kernel owns its own `Mutex`-guarded `VecDeque` capped at 50
  entries, so executions on different kernels never contend on a shared
  lock.
- Dropping a kernel on shutdown or death drops its `ExecutionHistory`
  immediately, keeping memory bounded without a separate reaper.
- Each entry gets a monotonic global sequence number (`AtomicU64`) at
  start so cross-kernel newest-first ordering is deterministic even when
  executions start within the same microsecond or across clock steps.
- `GET /api/executions` snapshots `Arc<RunningKernel>` handles under the
  kernel map's read lock, releases the read lock, and reads each
  kernel's ring buffer independently — avoiding nested locks.

### Execution hooks

All server execution paths feed the same per-kernel ring buffer:

- **Kernel websocket (`/api/kernels/{id}/channels` and direct
  `ClientConnection::send`)**: records start right before forwarding an
  `execute_request` on shell, extracting `cell_id` from
  `metadata.cellId` / `metadata.cell_id`, `run_by` from the
  server-verified `TailnetUser` extension (falling back to
  `header.username`), and `notebook` from the kernel's attached session
  (kept in sync by `SessionManager` on create and update). Completions
  are recorded in `RunningKernel::forward` on `execute_reply` before
  dispatching to clients, so clients reading `/executions` immediately
  after receiving `execute_reply` always see the final status.
- **Room execution (`POST /api/kernels/{id}/execute`, MCP `cell_run` /
  `notebook_run_all`)**: `ganymede-exec`'s `Handler` and
  `NotebookHandler` gained default no-op `on_request(msg_id)` and
  `on_reply(msg_id, reply)` callbacks. `execute.rs`'s `RoomCellHandler`
  records start with the room's notebook path, `cell_id`, and `run_by`
  (tailnet login, `by`, or MCP client name) and finishes synchronously
  from `execute_reply`.
- **MCP scratch (`mcp.rs`)** and **`POST /api/notebooks/run`
  (`run.rs`)**: use the same `NotebookHandler` hooks. Timed-out scratch
  runs stay `running` until the kernel's eventual `execute_reply` (for
  example after an interrupt) arrives in `RunningKernel::forward`.
- **Crashes, restarts, and shutdown**: `answer_for_crashed_kernel`
  finishes the active request as `error` and queued requests as
  `aborted`; `relaunch`, `remove_dead`, and `shutdown_if` mark any
  remaining `running` entries `aborted` so no execution is stranded in
  `running`.

### Tests

- Unit tests in `ganymede-api::executions`: start/finish transitions
  (`running -> ok / error / aborted`), idempotent finishes, ring-buffer
  cap (>50 retains newest 50), `finish_all_running`, metadata/reply
  helpers, and JSON contract.
- HTTP integration tests in `crates/ganymede-server/tests/http.rs`:
  websocket execution (`running` while in flight -> `ok`, `error`,
  `aborted` on queued `stop_on_error`), `notebook`/`cell_id`/`run_by`
  attribution across websocket, room `/execute`, and MCP (`cell_run` and
  `scratch`), newest-first ordering across multiple kernels with
  `?limit=`, ring-buffer 50-entry cap, auth enforcement (`403` without
  token), `404` on unknown kernel, cleanup on kernel shutdown, and exact
  key-set compatibility of `/api/kernels`.
