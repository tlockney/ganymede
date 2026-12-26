//! The runs under way that a restart in place must not cut short: cells a
//! room has queued, `notebooks.run`, `POST /api/notebooks/run` and MCP's.
//! [`KernelManager::busy`](ganymede_api::KernelManager::busy) sees the
//! kernels, which are idle between two cells.

use std::collections::BTreeMap;
use std::sync::{Arc, Mutex, MutexGuard};

#[derive(Default)]
struct Gate {
    holds: usize,
    next: u64,
    /// Each run's kernel, once it has one.
    runs: BTreeMap<u64, Option<String>>,
}

#[derive(Clone, Default)]
pub(crate) struct Work(Arc<Mutex<Gate>>);

fn lock(gate: &Mutex<Gate>) -> MutexGuard<'_, Gate> {
    gate.lock().unwrap_or_else(|e| e.into_inner())
}

impl Work {
    /// A run on `kernel`, under way until the returned value is dropped.
    /// `None` while held: a restart was accepted, or is being decided.
    pub(crate) fn begin(&self, kernel: Option<&str>) -> Option<Running> {
        let mut gate = lock(&self.0);
        if gate.holds > 0 {
            return None;
        }
        let id = gate.next;
        gate.next += 1;
        gate.runs.insert(id, kernel.map(str::to_string));
        Some(Running {
            gate: self.0.clone(),
            id,
        })
    }

    /// Let no run begin until the hold is dropped, and say what is under
    /// way: `None` for nothing, else the kernels of the runs that have one.
    #[cfg_attr(not(all(unix, feature = "subprocess")), allow(dead_code))]
    pub(crate) fn hold(&self) -> (Hold, Option<Vec<String>>) {
        let mut gate = lock(&self.0);
        gate.holds += 1;
        let under_way =
            (!gate.runs.is_empty()).then(|| gate.runs.values().flatten().cloned().collect());
        (Hold(self.0.clone()), under_way)
    }
}

/// One run under way.
pub(crate) struct Running {
    gate: Arc<Mutex<Gate>>,
    id: u64,
}

impl Running {
    /// The kernel the run has started.
    pub(crate) fn set_kernel(&mut self, kernel: &str) {
        lock(&self.gate)
            .runs
            .insert(self.id, Some(kernel.to_string()));
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        lock(&self.gate).runs.remove(&self.id);
    }
}

/// While one is held, no run begins.
#[must_use = "runs are held only until this is dropped"]
pub(crate) struct Hold(Arc<Mutex<Gate>>);

impl Drop for Hold {
    fn drop(&mut self) {
        lock(&self.0).holds -= 1;
    }
}
