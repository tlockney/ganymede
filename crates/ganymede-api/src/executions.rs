//! Per-kernel execution history ring buffer, for
//! `GET /api/kernels/{id}/executions` and `GET /api/executions`.
//!
//! Jupyter Server has no such API: once a cell finishes, clients without an
//! open websocket or notebook cannot see what ran on a kernel. Each
//! [`crate::RunningKernel`] keeps its last [`EXECUTION_HISTORY_LIMIT`]
//! executions in memory; when the kernel shuts down or dies and leaves the
//! manager, its history is dropped with it.

use ganymede_kernel_host::protocol::Message;
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::VecDeque;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Mutex;

/// Maximum execution records kept per kernel.
pub const EXECUTION_HISTORY_LIMIT: usize = 50;

/// Default maximum records returned by `GET /api/executions`.
pub const DEFAULT_EXECUTIONS_LIMIT: usize = 50;

/// Hard upper bound on `limit` for `GET /api/executions`.
pub const MAX_EXECUTIONS_LIMIT: usize = 500;

/// Global monotonic counter so newest-first ordering across kernels is
/// deterministic even when executions start within the same microsecond.
static NEXT_EXECUTION_SEQ: AtomicU64 = AtomicU64::new(1);

/// Lifecycle status of a recorded execution.
#[derive(Debug, Clone, Copy, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "snake_case")]
pub enum ExecutionStatus {
    Running,
    Ok,
    Error,
    Aborted,
}

/// One execution recorded for a kernel.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct KernelExecution {
    /// Unique identifier for the execution (typically the Jupyter `msg_id`).
    pub execution_id: String,
    /// Id of the kernel that ran (or is running) the execution.
    pub kernel_id: String,
    /// API path of the associated notebook, when known from a session or room.
    pub notebook: Option<String>,
    /// Cell id, when known from execution metadata, room context, or MCP.
    pub cell_id: Option<String>,
    /// User, actor, or MCP client name, when known.
    pub run_by: Option<String>,
    /// When the execution was recorded as starting, as `now_iso` formats it.
    pub started_at: String,
    /// When the execution finished, as `now_iso` formats it; `None` (`null`)
    /// while `status` is [`ExecutionStatus::Running`].
    pub finished_at: Option<String>,
    /// Current or final execution status.
    pub status: ExecutionStatus,
}

#[derive(Debug, Clone)]
struct Entry {
    seq: u64,
    record: KernelExecution,
}

#[derive(Debug)]
struct History {
    capacity: usize,
    /// Oldest at the front, newest at the back.
    entries: VecDeque<Entry>,
}

/// Bounded per-kernel execution history ring buffer.
#[derive(Debug)]
pub struct ExecutionHistory(Mutex<History>);

impl Default for ExecutionHistory {
    fn default() -> Self {
        Self::new(EXECUTION_HISTORY_LIMIT)
    }
}

impl ExecutionHistory {
    pub fn new(capacity: usize) -> Self {
        ExecutionHistory(Mutex::new(History {
            capacity,
            entries: VecDeque::with_capacity(capacity.min(EXECUTION_HISTORY_LIMIT)),
        }))
    }

    /// Record the start of an execution (`status: running`, `finished_at: null`).
    ///
    /// If an entry with the same `execution_id` is already present, any missing
    /// attribution fields (`notebook`, `cell_id`, `run_by`) are filled in
    /// rather than duplicating the record.
    pub fn start(
        &self,
        kernel_id: &str,
        execution_id: impl Into<String>,
        notebook: Option<String>,
        cell_id: Option<String>,
        run_by: Option<String>,
    ) {
        let execution_id = execution_id.into();
        let mut h = self.0.lock().unwrap();
        if h.capacity == 0 {
            return;
        }
        if let Some(existing) = h
            .entries
            .iter_mut()
            .rev()
            .find(|e| e.record.execution_id == execution_id)
        {
            if existing.record.notebook.is_none() {
                existing.record.notebook = notebook;
            }
            if existing.record.cell_id.is_none() {
                existing.record.cell_id = cell_id;
            }
            if existing.record.run_by.is_none() {
                existing.record.run_by = run_by;
            }
            return;
        }
        let seq = NEXT_EXECUTION_SEQ.fetch_add(1, Ordering::Relaxed);
        if h.entries.len() >= h.capacity {
            h.entries.pop_front();
        }
        h.entries.push_back(Entry {
            seq,
            record: KernelExecution {
                execution_id,
                kernel_id: kernel_id.to_string(),
                notebook,
                cell_id,
                run_by,
                started_at: crate::now_iso(),
                finished_at: None,
                status: ExecutionStatus::Running,
            },
        });
    }

    /// Transition a `running` execution to a terminal `status` with a
    /// `finished_at` timestamp. Idempotent: once finished, later calls for the
    /// same `execution_id` are ignored.
    pub fn finish(&self, execution_id: &str, status: ExecutionStatus) {
        if status == ExecutionStatus::Running {
            return;
        }
        let mut h = self.0.lock().unwrap();
        if let Some(entry) = h
            .entries
            .iter_mut()
            .rev()
            .find(|e| e.record.execution_id == execution_id)
        {
            if entry.record.status == ExecutionStatus::Running {
                entry.record.status = status;
                entry.record.finished_at = Some(crate::now_iso());
            }
        }
    }

    /// Transition every still-`running` execution to a terminal status: the
    /// oldest running one receives `first_status` and any queued behind it
    /// receive `rest_status`. Used when a kernel crashes, restarts, or shuts
    /// down with executions in flight.
    pub fn finish_all_running(&self, first_status: ExecutionStatus, rest_status: ExecutionStatus) {
        let mut h = self.0.lock().unwrap();
        let mut now: Option<String> = None;
        let mut first = true;
        for entry in &mut h.entries {
            if entry.record.status == ExecutionStatus::Running {
                let status = if std::mem::replace(&mut first, false) {
                    first_status
                } else {
                    rest_status
                };
                entry.record.status = status;
                entry.record.finished_at = Some(now.get_or_insert_with(crate::now_iso).clone());
            }
        }
    }

    /// Whether any record is still `running`.
    #[cfg(all(feature = "subprocess", unix))]
    pub(crate) fn any_running(&self) -> bool {
        let h = self.0.lock().unwrap();
        h.entries
            .iter()
            .any(|e| e.record.status == ExecutionStatus::Running)
    }

    /// Return up to `limit` execution records for this kernel, newest first.
    pub fn list(&self, limit: usize) -> Vec<KernelExecution> {
        let h = self.0.lock().unwrap();
        h.entries
            .iter()
            .rev()
            .take(limit)
            .map(|e| e.record.clone())
            .collect()
    }

    /// Take over the records another image of the host listed with
    /// [`Self::list_with_seq`]. They keep their sequence numbers, so their
    /// order across kernels holds, and new records count on past them.
    /// One still running is aborted: its reply can't be matched any more.
    #[cfg(all(feature = "subprocess", unix))]
    pub(crate) fn restore(&self, mut records: Vec<(u64, KernelExecution)>) {
        records.sort_by_key(|(seq, _)| *seq);
        let mut h = self.0.lock().unwrap();
        for (seq, mut record) in records {
            NEXT_EXECUTION_SEQ.fetch_max(seq.saturating_add(1), Ordering::Relaxed);
            if record.status == ExecutionStatus::Running {
                record.status = ExecutionStatus::Aborted;
                record.finished_at = Some(crate::now_iso());
            }
            if h.entries.len() >= h.capacity {
                h.entries.pop_front();
            }
            h.entries.push_back(Entry { seq, record });
        }
    }

    /// Return all records with their global sequence numbers for cross-kernel
    /// sorting.
    pub(crate) fn list_with_seq(&self) -> Vec<(u64, KernelExecution)> {
        let h = self.0.lock().unwrap();
        h.entries
            .iter()
            .map(|e| (e.seq, e.record.clone()))
            .collect()
    }
}

/// Map a Jupyter `execute_reply` message's `content.status` to an
/// [`ExecutionStatus`].
pub fn status_from_reply(msg: &Message) -> ExecutionStatus {
    match msg.content.get("status").and_then(Value::as_str) {
        Some("ok") => ExecutionStatus::Ok,
        Some("aborted") => ExecutionStatus::Aborted,
        _ => ExecutionStatus::Error,
    }
}

/// Extract a cell id from a Jupyter `execute_request` message's `metadata`.
///
/// JupyterLab sends `cellId`; some clients send `cell_id`.
pub fn cell_id_from_metadata(metadata: &Map<String, Value>) -> Option<String> {
    metadata
        .get("cellId")
        .or_else(|| metadata.get("cell_id"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn records_start_and_status_transitions() {
        let history = ExecutionHistory::default();
        history.start(
            "k1",
            "m1",
            Some("a.ipynb".into()),
            Some("c1".into()),
            Some("alice".into()),
        );
        let list = history.list(10);
        assert_eq!(list.len(), 1);
        assert_eq!(list[0].execution_id, "m1");
        assert_eq!(list[0].kernel_id, "k1");
        assert_eq!(list[0].notebook.as_deref(), Some("a.ipynb"));
        assert_eq!(list[0].cell_id.as_deref(), Some("c1"));
        assert_eq!(list[0].run_by.as_deref(), Some("alice"));
        assert_eq!(list[0].status, ExecutionStatus::Running);
        assert!(list[0].finished_at.is_none());

        history.finish("m1", ExecutionStatus::Ok);
        // Second finish call is ignored (idempotent).
        history.finish("m1", ExecutionStatus::Error);
        let list = history.list(10);
        assert_eq!(list[0].status, ExecutionStatus::Ok);
        assert!(list[0].finished_at.is_some());

        history.start("k1", "m2", None, None, None);
        history.finish("m2", ExecutionStatus::Error);
        history.start("k1", "m3", None, None, None);
        history.finish("m3", ExecutionStatus::Aborted);

        let list = history.list(10);
        assert_eq!(
            list.iter()
                .map(|r| (r.execution_id.as_str(), r.status))
                .collect::<Vec<_>>(),
            vec![
                ("m3", ExecutionStatus::Aborted),
                ("m2", ExecutionStatus::Error),
                ("m1", ExecutionStatus::Ok),
            ]
        );
    }

    #[test]
    fn ring_buffer_bounds_memory_and_keeps_newest() {
        let history = ExecutionHistory::default();
        for i in 0..EXECUTION_HISTORY_LIMIT + 25 {
            let id = format!("exec-{i}");
            history.start("k1", id.clone(), None, None, None);
            history.finish(&id, ExecutionStatus::Ok);
        }
        let all = history.list(usize::MAX);
        assert_eq!(all.len(), EXECUTION_HISTORY_LIMIT);
        assert_eq!(
            all.first().unwrap().execution_id,
            format!("exec-{}", EXECUTION_HISTORY_LIMIT + 24)
        );
        assert_eq!(all.last().unwrap().execution_id, "exec-25");
        assert_eq!(history.list(5).len(), 5);
    }

    #[cfg(all(feature = "subprocess", unix))]
    #[test]
    fn restored_records_keep_within_the_capacity() {
        let old = ExecutionHistory::default();
        for id in ["a", "b", "c"] {
            old.start("k1", id, None, None, None);
        }
        let new = ExecutionHistory::new(2);
        new.restore(old.list_with_seq());
        let ids: Vec<_> = new.list(10).into_iter().map(|r| r.execution_id).collect();
        assert_eq!(ids, ["c", "b"]);
    }

    #[test]
    fn finish_all_running_marks_first_and_queued() {
        let history = ExecutionHistory::default();
        history.start("k1", "done", None, None, None);
        history.finish("done", ExecutionStatus::Ok);
        history.start("k1", "active", None, None, None);
        history.start("k1", "queued", None, None, None);

        history.finish_all_running(ExecutionStatus::Error, ExecutionStatus::Aborted);
        let list = history.list(10);
        assert_eq!(
            list.iter()
                .map(|r| (r.execution_id.as_str(), r.status, r.finished_at.is_some()))
                .collect::<Vec<_>>(),
            vec![
                ("queued", ExecutionStatus::Aborted, true),
                ("active", ExecutionStatus::Error, true),
                ("done", ExecutionStatus::Ok, true),
            ]
        );
    }

    #[test]
    fn extracts_cell_id_and_reply_status() {
        let mut meta = Map::new();
        meta.insert("cellId".into(), json!("cell-1"));
        assert_eq!(cell_id_from_metadata(&meta).as_deref(), Some("cell-1"));

        let mut meta = Map::new();
        meta.insert("cell_id".into(), json!("  cell-2 "));
        assert_eq!(cell_id_from_metadata(&meta).as_deref(), Some("cell-2"));

        let mut meta = Map::new();
        meta.insert("cellId".into(), json!("   "));
        assert_eq!(cell_id_from_metadata(&meta), None);

        let reply =
            |status: &str| Message::new("execute_reply", "s", "u", &json!({"status": status}));
        assert_eq!(status_from_reply(&reply("ok")), ExecutionStatus::Ok);
        assert_eq!(status_from_reply(&reply("error")), ExecutionStatus::Error);
        assert_eq!(
            status_from_reply(&reply("aborted")),
            ExecutionStatus::Aborted
        );
    }

    #[test]
    fn json_shape_matches_api_contract() {
        let history = ExecutionHistory::default();
        history.start(
            "k1",
            "m1",
            Some("nb.ipynb".into()),
            Some("c1".into()),
            Some("alice".into()),
        );
        let v = serde_json::to_value(&history.list(1)[0]).unwrap();
        assert_eq!(v["execution_id"], "m1");
        assert_eq!(v["kernel_id"], "k1");
        assert_eq!(v["notebook"], "nb.ipynb");
        assert_eq!(v["cell_id"], "c1");
        assert_eq!(v["run_by"], "alice");
        assert!(v["started_at"].is_string());
        assert!(v["finished_at"].is_null());
        assert_eq!(v["status"], "running");
    }
}
