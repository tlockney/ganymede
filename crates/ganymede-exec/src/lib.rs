//! Run a notebook's code cells on a [`KernelSession`] and store what comes
//! back as nbformat outputs. Language-neutral: it only translates iopub
//! messages into output records.
//!
//! The defaults reproduce `nbclient` (what `jupyter execute` and
//! `nbconvert --execute` run), so a notebook executed here and there differs
//! only in timestamps and whatever the kernel itself makes nondeterministic:
//! - `metadata.language_info` comes from `kernel_info_reply`.
//! - Cells whose source is blank, and cells tagged `skip-execution`, are
//!   left untouched.
//! - `execution_count` counts the cells this run executed.
//! - Each executed code cell's `metadata.ganymede.ran_source_hash` is the
//!   hash of the source this run sent with [`Options::record_source_hash`]
//!   on, set when the kernel acknowledges the request (`execute_input`), so
//!   a cell the kernel never ran has none. Off, a stale key is removed
//!   instead, keeping the other keys of the `ganymede` object and dropping
//!   an object the removal emptied (the one difference from
//!   `jupyter execute`).
//! - `metadata.execution` records the busy, execute_input, reply, and idle
//!   timestamps from the kernel's message headers.
//! - `clear_output` with `wait` clears when the next output arrives.
//! - A `display_id` update rewrites every output with that id, in any cell
//!   executed so far.
//! - Streams are not merged unless [`Options::coalesce_streams`].
//! - Widget state from `jupyter.widget` comms lands in
//!   `metadata.widgets`.
//! - An error reply stops execution unless errors are allowed for the
//!   run, for the error name, or for the cell (tag `raises-exception`).
//! - Kernels may not ask for input unless [`Options::allow_stdin`].
//!
//! Outputs are written into the cells as they arrive. A
//! [`NotebookHandler`] sees each one, and answers input requests.

use base64::Engine as _;
use ganymede_kernel_host::protocol::content::{self, ExecuteRequest};
use ganymede_kernel_host::protocol::{Channel, Message};
use ganymede_kernel_host::{Execution, KernelSession};
use ganymede_nbformat::{
    Cell, CodeCell, DisplayDataOutput, ErrorOutput, ExecuteResultOutput, MimeBundle,
    MultilineString, Notebook, Output, StreamOutput,
};
use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;
use tokio::sync::broadcast::error::RecvError;

#[derive(Debug, thiserror::Error)]
pub enum Error {
    #[error("kernel: {0}")]
    Kernel(#[from] ganymede_kernel_host::Error),
    #[error("cell {index} failed: {ename}: {evalue}")]
    CellFailed {
        index: usize,
        ename: String,
        evalue: String,
    },
    #[error("cell {index} timed out after {timeout:?}")]
    CellTimeout { index: usize, timeout: Duration },
}

pub type Result<T> = std::result::Result<T, Error>;

/// Stands in for "no timeout"; long enough, short enough not to overflow
/// an `Instant`.
const FOREVER: Duration = Duration::from_secs(10 * 365 * 24 * 3600);

#[derive(Debug, Clone)]
pub struct Options {
    /// Per cell. `None` waits forever. A cell's own
    /// `metadata.execution.timeout` (seconds) overrides it; that key is
    /// Ganymede's, `nbclient` has no per-cell timeout.
    pub timeout: Option<Duration>,
    pub allow_errors: bool,
    /// Error names (`ename`) that do not stop execution.
    pub allow_error_names: Vec<String>,
    /// Stop on any error, ignoring the three allowances.
    pub force_raise_errors: bool,
    pub skip_cells_with_tag: String,
    /// Merge streams with the same name into one output per cell, and
    /// resolve carriage returns, as `nbclient`'s option of the same name.
    pub coalesce_streams: bool,
    /// Record `metadata.execution` timings on each executed cell.
    pub record_timing: bool,
    /// Save `jupyter.widget` comm state in `metadata.widgets`.
    pub store_widget_state: bool,
    /// Let kernels ask for input; [`NotebookHandler::on_input`] answers.
    /// Off, as in `nbclient`, so a cell that asks for input fails instead
    /// of waiting.
    pub allow_stdin: bool,
    /// Send `store_history`: the kernel counts the cell in its execution
    /// count and history (what else it skips is kernel-dependent). Off for
    /// scratch runs.
    pub store_history: bool,
    /// Record `metadata.ganymede.ran_source_hash` on each executed cell,
    /// the hash of the source this run sends, set when the kernel sends
    /// `execute_input` for it, as the run entries that guard a source do
    /// (room runs, notebooks run, the host API). Off,
    /// as `jupyter execute` writes it: a cell this run executes loses a
    /// stale key instead, keeping the other keys of its `ganymede` object
    /// and dropping an object the removal emptied.
    pub record_source_hash: bool,
}

impl Default for Options {
    fn default() -> Self {
        Options {
            timeout: None,
            allow_errors: false,
            allow_error_names: Vec::new(),
            force_raise_errors: false,
            skip_cells_with_tag: "skip-execution".into(),
            coalesce_streams: false,
            record_timing: true,
            store_widget_state: true,
            allow_stdin: false,
            store_history: true,
            record_source_hash: false,
        }
    }
}

/// What happened, cell by cell.
#[derive(Debug, Default)]
pub struct Report {
    pub executed: usize,
    /// Indices of cells whose reply was an error, allowed or not.
    pub errored: Vec<usize>,
    /// Index of the cell that stopped execution, if any.
    pub stopped_at: Option<usize>,
}

/// Progress events for a caller that shows them.
#[derive(Debug)]
pub enum Event<'a> {
    CellStarted {
        index: usize,
        cell: &'a CodeCell,
    },
    CellFinished {
        index: usize,
        cell: &'a CodeCell,
        ok: bool,
    },
    /// An iopub message for cell `index` was applied to `cells`. It
    /// changed the outputs of the cells in `changed`, which can include
    /// earlier cells when it updates a display, and is empty for messages
    /// that are not outputs.
    Output {
        index: usize,
        msg: &'a Message,
        changed: &'a [usize],
        cells: &'a [Cell],
    },
}

/// Receives one execution's messages as they arrive.
#[async_trait::async_trait]
pub trait Handler: Send {
    /// Called with the outgoing `execute_request`'s `msg_id` right before it is
    /// sent to the kernel.
    fn on_request(&mut self, _msg_id: &str) {}
    /// Called with the `execute_reply` message once the execution completes.
    fn on_reply(&mut self, _msg_id: &str, _reply: &Message) {}
    /// Every iopub message for the request except `status`: streams,
    /// displays, results, errors, clears, comms.
    fn on_iopub(&mut self, _msg: &Message) {}
    /// The kernel took the request up: its `busy` status for the request
    /// arrived. The one message the protocol requires of every request,
    /// so it tells a run apart from one still queued even when the code
    /// prints nothing and the kernel sends no `execute_input`. Called at
    /// most once, before any output for the request, and not lost to a
    /// lag: a `busy` the broadcast skipped is read from the request's
    /// record, or from what the request ended with when it finished or
    /// timed out first. The one rule for "the kernel started it" (#588).
    fn on_busy(&mut self) {}
    /// The kernel asked for input. `None` answers with an empty string.
    /// Async, so a UI can wait for the user without blocking the runtime.
    async fn on_input(&mut self, _prompt: &str, _password: bool) -> Option<String> {
        None
    }
}

/// A handler that ignores everything.
pub struct NoHandler;
#[async_trait::async_trait]
impl Handler for NoHandler {}

/// Receives a notebook run's progress and answers its input requests.
/// A closure taking an [`Event`] is one that answers no input.
#[async_trait::async_trait]
pub trait NotebookHandler: Send {
    fn on_event(&mut self, _event: Event<'_>) {}
    /// Called with cell `index`'s outgoing `execute_request` `msg_id` right
    /// before it is sent to the kernel.
    fn on_request(&mut self, _index: usize, _msg_id: &str) {}
    /// Called with cell `index`'s `execute_reply` once the execution completes.
    fn on_reply(&mut self, _index: usize, _msg_id: &str, _reply: &Message) {}
    /// The kernel took up cell `index`'s request (see [`Handler::on_busy`]).
    fn on_busy(&mut self, _index: usize) {}
    /// Cell `index` asked for input, which [`Options::allow_stdin`]
    /// allowed. `None` answers with an empty string.
    async fn on_input(&mut self, _index: usize, _prompt: &str, _password: bool) -> Option<String> {
        None
    }
}

#[async_trait::async_trait]
impl<F: FnMut(Event<'_>) + Send> NotebookHandler for F {
    fn on_event(&mut self, event: Event<'_>) {
        self(event)
    }
}

/// Send `req` and wait for its reply and idle status, handing each iopub
/// message to `handler` as it arrives and answering input requests
/// through it. A timeout returns [`ganymede_kernel_host::Error::Timeout`]
/// and leaves the kernel running the code; interrupting is the caller's
/// choice. A request the kernel never accepted returns
/// [`ganymede_kernel_host::Error::SendTimeout`] instead.
pub async fn execute_streaming(
    session: &KernelSession,
    req: ExecuteRequest,
    timeout: Duration,
    handler: &mut dyn Handler,
) -> ganymede_kernel_host::Result<Execution> {
    let msg = session.message("execute_request", &req);
    let id = msg.header.msg_id.clone();
    handler.on_request(&id);
    // Subscribe before sending so nothing is missed.
    let mut sub = session.subscribe();
    // Set once the request is polled, which records it in the session:
    // before then no output of it can have been broadcast, so a lag
    // skipped none of it.
    let sent = AtomicBool::new(false);
    let request = async {
        sent.store(true, Ordering::Relaxed);
        session
            .request_with_busy(Channel::Shell, msg, true, timeout)
            .await
    };
    tokio::pin!(request);
    // By msg_id, not by count: after a lag the broadcast skips some
    // messages, and the request's record fills in exactly those.
    let mut streamed = HashSet::new();
    // How far into the request's record `catch_up` has read.
    let mut handed = 0;
    // Set after a lag the record can no longer cover (the request just
    // finished): live messages would then come before skipped ones, so
    // the rest is left to the reply's record.
    let mut behind = false;
    // Whether `on_busy` has been called: once, from the broadcast, from
    // the request's record after a lag that skipped the `busy`, or from
    // what the request ended with (its reply, or its record as it timed
    // out).
    let mut busy = false;
    let exec = loop {
        tokio::select! {
            biased;
            r = sub.recv() => match r {
                Ok((ch, m)) if m.parent_id() == Some(id.as_str()) => match ch {
                    Channel::IoPub if m.msg_type() == "status" => {
                        if m.content["execution_state"] == "busy" {
                            note_busy(&mut busy, handler);
                        }
                    }
                    Channel::IoPub if !behind => {
                        if streamed.insert(m.header.msg_id.clone()) {
                            handler.on_iopub(&m);
                        }
                    }
                    Channel::Stdin if m.msg_type() == "input_request" => {
                        // Output the session received before the kernel
                        // asked (a prompt printed before `input()`) shows
                        // first, even if it is still behind in the
                        // broadcast.
                        if !behind {
                            catch_up(session, &id, &mut handed, &mut streamed, &mut busy, handler);
                        }
                        let prompt = m.content["prompt"].as_str().unwrap_or_default();
                        let password = m.content["password"].as_bool().unwrap_or(false);
                        let value = handler.on_input(prompt, password).await.unwrap_or_default();
                        session.reply_input(&m, &value).await?;
                    }
                    _ => {}
                },
                Ok(_) | Err(RecvError::Closed) => {}
                Err(RecvError::Lagged(n)) => {
                    // The record has everything broadcast so far, in
                    // order: hand over what was skipped, then go on live.
                    tracing::debug!("output handler fell {n} messages behind; catching up");
                    // The skipped messages may include the `busy`, which
                    // the record keeps too.
                    if sent.load(Ordering::Relaxed)
                        && !catch_up(session, &id, &mut handed, &mut streamed, &mut busy, handler)
                    {
                        tracing::warn!(
                            "output handler fell {n} messages behind as the request finished; \
                             the rest of its output comes with the reply"
                        );
                        behind = true;
                    }
                }
            },
            (r, busy_came) = &mut request => {
                // A `busy` the loop hasn't read: skipped by a lag noticed
                // after the request finished, or broadcast as the time
                // ran out (#590).
                if busy_came {
                    note_busy(&mut busy, handler);
                }
                break r?;
            }
        }
    };
    // The reply can win the race against the last broadcasts; the
    // execution's own record has everything, in order.
    for m in &exec.outputs {
        if streamed.insert(m.header.msg_id.clone()) {
            handler.on_iopub(m);
        }
    }
    handler.on_reply(&id, &exec.reply);
    Ok(exec)
}

/// Calls `on_busy` unless `busy` says it already was.
fn note_busy(busy: &mut bool, handler: &mut dyn Handler) {
    if !*busy {
        *busy = true;
        handler.on_busy();
    }
}

/// Hands `handler` the request's recorded outputs it hasn't had yet, in
/// order, reading the record from `handed` on and moving `handed` past
/// what it read. If the record holds the `busy`, `on_busy` comes first:
/// both are read under one lock, so no output is handed before it. The session records a message before broadcasting it,
/// so after this every output the broadcast has carried so far has been
/// handed over, and later live ones follow in order. `false`, handing
/// over nothing, when the request has finished and its record went with
/// the reply.
fn catch_up(
    session: &KernelSession,
    id: &str,
    handed: &mut usize,
    streamed: &mut HashSet<String>,
    busy: &mut bool,
    handler: &mut dyn Handler,
) -> bool {
    let Some(record) = session.record_so_far(id, *handed) else {
        return false;
    };
    if record.busy {
        note_busy(busy, handler);
    }
    *handed += record.outputs.len();
    for m in record.outputs {
        if streamed.insert(m.header.msg_id.clone()) {
            handler.on_iopub(&m);
        }
    }
    true
}

/// Execute every code cell in order, writing outputs into `nb`.
pub async fn execute_notebook(
    session: &KernelSession,
    nb: &mut Notebook,
    opts: &Options,
) -> Result<Report> {
    execute_notebook_with(session, nb, opts, &mut |_: Event<'_>| {}).await
}

/// [`execute_notebook`], reporting progress and outputs to `handler`.
pub async fn execute_notebook_with(
    session: &KernelSession,
    nb: &mut Notebook,
    opts: &Options,
    handler: &mut dyn NotebookHandler,
) -> Result<Report> {
    let mut run = NotebookRun::new(opts.clone());
    if let Some(info) = session.kernel_info_json() {
        if let Some(li) = info.get("language_info") {
            nb.metadata.insert("language_info".into(), li.clone());
        }
    }
    let mut report = Report::default();
    let mut outcome = Ok(());
    for index in 0..nb.cells.len() {
        let Cell::Code(cell) = &nb.cells[index] else {
            continue;
        };
        if !run.should_execute(cell) {
            continue;
        }
        handler.on_event(Event::CellStarted { index, cell });
        let result = run
            .execute_cell_with(session, &mut nb.cells, index, handler)
            .await;
        let Cell::Code(cell) = &nb.cells[index] else {
            unreachable!()
        };
        match result {
            Ok(status) => {
                report.executed += 1;
                let ok = status == CellStatus::Ok;
                handler.on_event(Event::CellFinished { index, cell, ok });
                if let CellStatus::Error { allowed, .. } = &status {
                    report.errored.push(index);
                    if !allowed {
                        report.stopped_at = Some(index);
                        let (ename, evalue) = status.error_names();
                        outcome = Err(Error::CellFailed {
                            index,
                            ename,
                            evalue,
                        });
                        break;
                    }
                }
            }
            Err(e) => {
                report.stopped_at = Some(index);
                outcome = Err(e);
                break;
            }
        }
    }
    run.write_widget_state(nb);
    outcome.map(|()| report)
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CellStatus {
    Ok,
    Error {
        ename: String,
        evalue: String,
        allowed: bool,
    },
}

impl CellStatus {
    fn error_names(&self) -> (String, String) {
        match self {
            CellStatus::Ok => Default::default(),
            CellStatus::Error { ename, evalue, .. } => (ename.clone(), evalue.clone()),
        }
    }
}

/// State that spans cells: the execution counter, display ids, widget
/// state. One per notebook execution. A host that runs cells one at a
/// time keeps one, so a display update reaches outputs of earlier cells.
pub struct NotebookRun {
    opts: Options,
    executed: u64,
    /// display_id -> cell index -> output indices in that cell.
    display_ids: HashMap<String, BTreeMap<usize, Vec<usize>>>,
    widget_state: BTreeMap<String, Map<String, Value>>,
    /// comm id -> buffer path (as JSON) -> encoded buffer.
    widget_buffers: BTreeMap<String, BTreeMap<String, Value>>,
}

impl NotebookRun {
    pub fn new(opts: Options) -> Self {
        NotebookRun {
            opts,
            executed: 0,
            display_ids: HashMap::new(),
            widget_state: BTreeMap::new(),
            widget_buffers: BTreeMap::new(),
        }
    }

    /// False for blank cells and cells carrying the skip tag.
    pub fn should_execute(&self, cell: &CodeCell) -> bool {
        !cell.source.as_str().trim().is_empty()
            && !has_tag(&cell.metadata, &self.opts.skip_cells_with_tag)
    }

    /// Execute `cells[index]`, which must be a code cell.
    pub async fn execute_cell(
        &mut self,
        session: &KernelSession,
        cells: &mut [Cell],
        index: usize,
    ) -> Result<CellStatus> {
        self.execute_cell_with(session, cells, index, &mut |_: Event<'_>| {})
            .await
    }

    /// [`NotebookRun::execute_cell`], reporting outputs to `handler` as
    /// they arrive and answering input requests through it.
    pub async fn execute_cell_with(
        &mut self,
        session: &KernelSession,
        cells: &mut [Cell],
        index: usize,
        handler: &mut dyn NotebookHandler,
    ) -> Result<CellStatus> {
        let Cell::Code(cell) = &mut cells[index] else {
            panic!("cell {index} is not a code cell");
        };
        let allows_errors = !self.opts.force_raise_errors
            && (self.opts.allow_errors || has_tag(&cell.metadata, "raises-exception"));
        // Read before the timings replace `metadata.execution`.
        let timeout = cell_timeout(cell).or(self.opts.timeout);
        if self.opts.record_timing {
            cell.metadata.insert("execution".into(), json!({}));
        }
        let mut req = ExecuteRequest::new(cell.source.as_str().to_string());
        req.allow_stdin = self.opts.allow_stdin;
        req.store_history = self.opts.store_history;
        req.stop_on_error = !allows_errors;
        // The run names the source it sends, as a run through a room does:
        // when the kernel acknowledges the request (`execute_input`, in
        // `process`), so a cell the kernel never ran has no hash. A stale
        // key goes now. Without the option it is removed the same way,
        // and the object it empties is dropped, so the cell comes out as
        // `jupyter execute` writes it.
        if self.opts.record_source_hash {
            clear_ran_source_hash(cell);
        } else {
            clear_run_notes(cell);
        }
        cell.outputs.clear();
        self.executed += 1;
        let execution_count = self.executed;
        // Messages in arrival order, as nbclient handles them.
        let mut cell_handler = CellHandler {
            run: self,
            cells,
            index,
            clear_pending: false,
            handler,
        };
        let exec = execute_streaming(session, req, timeout.unwrap_or(FOREVER), &mut cell_handler)
            .await
            .map_err(|e| match e {
                ganymede_kernel_host::Error::Timeout(_) => Error::CellTimeout {
                    index,
                    timeout: timeout.unwrap_or_default(),
                },
                e => Error::Kernel(e),
            })?;

        // The reply's place among iopub messages only matters for timing.
        for m in exec.status.iter().chain(exec.outputs.iter()) {
            self.record_timing(cells, index, m);
        }
        let Cell::Code(cell) = &mut cells[index] else {
            unreachable!()
        };
        if self.opts.record_timing {
            if let Some(t) = cell
                .metadata
                .get_mut("execution")
                .and_then(Value::as_object_mut)
            {
                t.insert(
                    "shell.execute_reply".into(),
                    Value::String(timestamp(&exec.reply)),
                );
            }
        }
        cell.execution_count = Some(execution_count);
        if self.opts.coalesce_streams {
            coalesce(&mut cell.outputs);
        }

        let reply: content::ExecuteReply = exec
            .reply
            .content_as()
            .map_err(ganymede_kernel_host::Error::from)?;
        if reply.status == content::ReplyStatus::Ok {
            return Ok(CellStatus::Ok);
        }
        let ename = exec.reply.content["ename"]
            .as_str()
            .unwrap_or_default()
            .to_string();
        let evalue = exec.reply.content["evalue"]
            .as_str()
            .unwrap_or_default()
            .to_string();
        let allowed = !self.opts.force_raise_errors
            && (allows_errors || self.opts.allow_error_names.contains(&ename));
        Ok(CellStatus::Error {
            ename,
            evalue,
            allowed,
        })
    }

    fn record_timing(&self, cells: &mut [Cell], index: usize, m: &Message) {
        if !self.opts.record_timing {
            return;
        }
        let key = match (m.msg_type(), m.content["execution_state"].as_str()) {
            ("status", Some("busy")) => "iopub.status.busy",
            ("status", Some("idle")) => "iopub.status.idle",
            ("execute_input", _) => "iopub.execute_input",
            _ => return,
        };
        if let Cell::Code(c) = &mut cells[index] {
            if let Some(t) = c
                .metadata
                .get_mut("execution")
                .and_then(Value::as_object_mut)
            {
                t.insert(key.into(), Value::String(timestamp(m)));
            }
        }
    }

    /// Apply one iopub message for cell `index`. Returns the cells whose
    /// outputs it changed.
    fn process(
        &mut self,
        cells: &mut [Cell],
        index: usize,
        m: &Message,
        clear_pending: &mut bool,
    ) -> Vec<usize> {
        let msg_type = m.msg_type();
        let mut changed = Vec::new();
        let display_id = m
            .content
            .get("transient")
            .and_then(|t| t.get("display_id"))
            .and_then(Value::as_str)
            .map(str::to_string);
        if let Some(id) = &display_id {
            if matches!(
                msg_type,
                "execute_result" | "display_data" | "update_display_data"
            ) {
                changed = self.update_display(cells, id, m);
            }
        }
        match msg_type {
            "clear_output" => {
                if m.content["wait"].as_bool().unwrap_or(false) {
                    *clear_pending = true;
                } else {
                    self.clear(cells, index);
                    changed.push(index);
                }
            }
            t if t.starts_with("comm") => self.comm(m),
            "execute_input" => {
                if self.opts.record_source_hash {
                    if let Some(Cell::Code(cell)) = cells.get_mut(index) {
                        let hash = ganymede_nbformat::source_hash(cell.source.as_str());
                        set_ran_source_hash(cell, &hash);
                    }
                }
            }
            "update_display_data" => {}
            _ => {
                let Some(out) = output_from_msg(m) else {
                    return changed;
                };
                if *clear_pending {
                    self.clear(cells, index);
                    *clear_pending = false;
                }
                let Cell::Code(cell) = &mut cells[index] else {
                    return changed;
                };
                if let Some(id) = display_id {
                    self.display_ids
                        .entry(id)
                        .or_default()
                        .entry(index)
                        .or_default()
                        .push(cell.outputs.len());
                }
                cell.outputs.push(out);
                if !changed.contains(&index) {
                    changed.push(index);
                }
            }
        }
        changed
    }

    fn clear(&mut self, cells: &mut [Cell], index: usize) {
        if let Cell::Code(cell) = &mut cells[index] {
            cell.outputs.clear();
        }
        for map in self.display_ids.values_mut() {
            if let Some(v) = map.get_mut(&index) {
                v.clear();
            }
        }
    }

    /// Rewrite every output with display id `id`. Returns the cells it
    /// touched.
    fn update_display(&self, cells: &mut [Cell], id: &str, m: &Message) -> Vec<usize> {
        let mut touched = Vec::new();
        let Some(map) = self.display_ids.get(id) else {
            return touched;
        };
        let data = bundle(&m.content["data"]);
        let metadata = m.content["metadata"]
            .as_object()
            .cloned()
            .unwrap_or_default();
        for (&ci, outs) in map {
            let Some(Cell::Code(cell)) = cells.get_mut(ci) else {
                continue;
            };
            if !outs.is_empty() {
                touched.push(ci);
            }
            for &oi in outs {
                match cell.outputs.get_mut(oi) {
                    Some(Output::DisplayData(o)) => {
                        o.data = data.clone();
                        o.metadata = metadata.clone();
                    }
                    Some(Output::ExecuteResult(o)) => {
                        o.data = data.clone();
                        o.metadata = metadata.clone();
                    }
                    _ => {}
                }
            }
        }
        touched
    }

    fn comm(&mut self, m: &Message) {
        if !self.opts.store_widget_state {
            return;
        }
        let Some(data) = m.content.get("data").and_then(Value::as_object) else {
            return;
        };
        let Some(state) = data.get("state").and_then(Value::as_object) else {
            return;
        };
        let comm_id = m.content["comm_id"]
            .as_str()
            .unwrap_or_default()
            .to_string();
        let entry = self.widget_state.entry(comm_id.clone()).or_default();
        for (k, v) in state {
            entry.insert(k.clone(), v.clone());
        }
        if let Some(paths) = data.get("buffer_paths").and_then(Value::as_array) {
            if paths.is_empty() {
                return;
            }
            let buffers = self.widget_buffers.entry(comm_id).or_default();
            for (path, buf) in paths.iter().zip(&m.buffers) {
                buffers.insert(
                    path.to_string(),
                    json!({
                        "data": base64::engine::general_purpose::STANDARD.encode(buf),
                        "encoding": "base64",
                        "path": path,
                    }),
                );
            }
        }
    }

    /// Store collected widget state in `metadata.widgets`, in the
    /// `@jupyter-widgets/schema` shape.
    pub fn write_widget_state(&self, nb: &mut Notebook) {
        if self.widget_state.is_empty() {
            return;
        }
        let mut state = Map::new();
        for (id, s) in &self.widget_state {
            if !s.contains_key("_model_name") {
                continue;
            }
            let mut w = json!({
                "model_name": s.get("_model_name"),
                "model_module": s.get("_model_module"),
                "model_module_version": s.get("_model_module_version"),
                "state": s,
            });
            if let Some(b) = self.widget_buffers.get(id).filter(|b| !b.is_empty()) {
                w["buffers"] = Value::Array(b.values().cloned().collect());
            }
            state.insert(id.clone(), w);
        }
        nb.metadata.insert(
            "widgets".into(),
            json!({
                "application/vnd.jupyter.widget-state+json": {
                    "state": state,
                    "version_major": 2,
                    "version_minor": 0,
                }
            }),
        );
    }
}

/// Feeds one cell's messages into a [`NotebookRun`] as they arrive.
struct CellHandler<'a> {
    run: &'a mut NotebookRun,
    cells: &'a mut [Cell],
    index: usize,
    clear_pending: bool,
    handler: &'a mut dyn NotebookHandler,
}

#[async_trait::async_trait]
impl Handler for CellHandler<'_> {
    fn on_request(&mut self, msg_id: &str) {
        self.handler.on_request(self.index, msg_id);
    }

    fn on_reply(&mut self, msg_id: &str, reply: &Message) {
        self.handler.on_reply(self.index, msg_id, reply);
    }

    fn on_iopub(&mut self, msg: &Message) {
        let changed = self
            .run
            .process(self.cells, self.index, msg, &mut self.clear_pending);
        self.handler.on_event(Event::Output {
            index: self.index,
            msg,
            changed: &changed,
            cells: self.cells,
        });
    }

    fn on_busy(&mut self) {
        self.handler.on_busy(self.index);
    }

    async fn on_input(&mut self, prompt: &str, password: bool) -> Option<String> {
        self.handler.on_input(self.index, prompt, password).await
    }
}

/// Execute one cell outside a notebook run. Its outputs replace the cell's.
pub async fn execute_cell(
    session: &KernelSession,
    cell: &mut CodeCell,
    opts: &Options,
) -> Result<CellStatus> {
    let mut run = NotebookRun::new(opts.clone());
    let mut cells = vec![Cell::Code(std::mem::take(cell))];
    let r = run.execute_cell(session, &mut cells, 0).await;
    if let Some(Cell::Code(c)) = cells.pop() {
        *cell = c;
    }
    r
}

/// Write `metadata.ganymede.ran_source_hash` on a code cell a run is
/// sending to the kernel, naming the source it sends. The cell's other
/// metadata, and the other keys of its `ganymede` object, are kept; the
/// object is created when missing, and one that isn't an object is
/// replaced, as the room writes the key (`schema::set_ran_source_hash`
/// in `ganymede-documents`).
pub fn set_ran_source_hash(cell: &mut CodeCell, hash: &str) {
    let ganymede = cell
        .metadata
        .entry("ganymede")
        .or_insert_with(|| Value::Object(Default::default()));
    if !ganymede.is_object() {
        *ganymede = Value::Object(Default::default());
    }
    if let Value::Object(g) = ganymede {
        g.insert("ran_source_hash".into(), Value::String(hash.to_string()));
    }
}

/// Remove [`set_ran_source_hash`]'s key from a cell whose outputs are
/// cleared without running, so what it shows claims no source. The rest
/// of the cell's metadata stays; an emptied `ganymede` object stays too,
/// as the room's `clear_ran_source_hash` leaves it.
pub fn clear_ran_source_hash(cell: &mut CodeCell) {
    if let Some(Value::Object(g)) = cell.metadata.get_mut("ganymede") {
        g.remove("ran_source_hash");
    }
}

/// Remove [`set_ran_source_hash`]'s key from a cell a run executes
/// without recording it. No key is added; the other keys of the `ganymede`
/// object stay, and an object the removal empties is dropped. An object
/// that was already empty stays, as `jupyter execute` leaves it.
fn clear_run_notes(cell: &mut CodeCell) {
    if let Some(Value::Object(g)) = cell.metadata.get_mut("ganymede") {
        if g.remove("ran_source_hash").is_some() && g.is_empty() {
            cell.metadata.remove("ganymede");
        }
    }
}

/// The outputs one cell shows for these iopub messages, built by the same
/// rules as a notebook run: clears, display updates, no stream merging.
pub fn outputs_from_messages<'a>(messages: impl IntoIterator<Item = &'a Message>) -> Vec<Output> {
    let mut run = NotebookRun::new(Options {
        record_timing: false,
        store_widget_state: false,
        ..Default::default()
    });
    let mut cells = vec![Cell::Code(CodeCell::default())];
    let mut clear_pending = false;
    for m in messages {
        run.process(&mut cells, 0, m, &mut clear_pending);
    }
    match cells.pop() {
        Some(Cell::Code(c)) => c.outputs,
        _ => Vec::new(),
    }
}

fn has_tag(metadata: &Map<String, Value>, tag: &str) -> bool {
    metadata
        .get("tags")
        .and_then(Value::as_array)
        .is_some_and(|t| t.iter().any(|v| v.as_str() == Some(tag)))
}

fn cell_timeout(cell: &CodeCell) -> Option<Duration> {
    cell.metadata
        .get("execution")
        .and_then(|e| e.get("timeout"))
        .and_then(Value::as_f64)
        .filter(|s| *s > 0.0)
        .map(Duration::from_secs_f64)
}

/// A message's header date in `nbclient`'s format: microseconds and `Z`,
/// with the wall time as the kernel wrote it. A date this can't read comes
/// back as it was.
pub fn timestamp(m: &Message) -> String {
    wall_time(&m.header.date).unwrap_or_else(|| m.header.date.clone())
}

/// Reformats an RFC 3339 time, or the same without an offset, keeping the
/// wall time and dropping the offset: `2026-01-02T03:04:05.1+02:00` is
/// `2026-01-02T03:04:05.100000Z`. The fraction is cut to microseconds, not
/// rounded. Following RFC 3339, the date and time may be separated by `T`,
/// `t` or a space and the zone is `Z`, `z` or `+HH:MM`; with no zone the
/// separator must be `T`. (jiff's own parser is looser about all of these,
/// and refuses offsets and long fractions where a civil time is wanted.)
fn wall_time(d: &str) -> Option<String> {
    let b = d.as_bytes();
    let num = |from: usize, to: usize| -> Option<i32> {
        let digits = b.get(from..to)?;
        digits
            .iter()
            .all(u8::is_ascii_digit)
            .then(|| digits.iter().fold(0, |n, c| n * 10 + i32::from(c - b'0')))
    };
    let punct = [(4, b'-'), (7, b'-'), (13, b':'), (16, b':')];
    if b.len() < 19 || punct.iter().any(|&(i, c)| b[i] != c) {
        return None;
    }
    let (year, month, day) = (num(0, 4)?, num(5, 7)?, num(8, 10)?);
    let (hour, minute, second) = (num(11, 13)?, num(14, 16)?, num(17, 19)?);
    let mut rest = &b[19..];
    let mut nanos = 0;
    if let Some(frac) = rest.strip_prefix(b".") {
        let len = frac.iter().take_while(|c| c.is_ascii_digit()).count();
        if len == 0 {
            return None;
        }
        nanos = (0..9).fold(0, |n, i| {
            n * 10
                + frac
                    .get(i)
                    .filter(|_| i < len)
                    .map_or(0, |c| i32::from(c - b'0'))
        });
        rest = &frac[len..];
    }
    let with_zone = match rest {
        [] => false,
        [b'Z' | b'z'] => true,
        [b'+' | b'-', h1, h2, b':', m1, m2]
            if [h1, h2, m1, m2].into_iter().all(u8::is_ascii_digit)
                && (h1 - b'0') * 10 + (h2 - b'0') <= 23
                && *m1 <= b'5' =>
        {
            true
        }
        _ => return None,
    };
    let sep_ok = match b[10] {
        b'T' => true,
        b't' | b' ' => with_zone,
        _ => false,
    };
    if !sep_ok {
        return None;
    }
    let dt = jiff::civil::DateTime::new(
        i16::try_from(year).ok()?,
        i8::try_from(month).ok()?,
        i8::try_from(day).ok()?,
        i8::try_from(hour).ok()?,
        i8::try_from(minute).ok()?,
        i8::try_from(second).ok()?,
        nanos,
    )
    .ok()?;
    Some(dt.strftime("%Y-%m-%dT%H:%M:%S.%6fZ").to_string())
}

/// nbformat's `output_from_msg`: the output record for an iopub message,
/// or `None` for messages that are not outputs.
pub fn output_from_msg(m: &Message) -> Option<Output> {
    let c = &m.content;
    let meta = || c["metadata"].as_object().cloned().unwrap_or_default();
    Some(match m.msg_type() {
        "stream" => Output::Stream(StreamOutput {
            name: c["name"].as_str()?.to_string(),
            text: MultilineString::new(c["text"].as_str()?),
            extra: Default::default(),
        }),
        "display_data" => Output::DisplayData(DisplayDataOutput {
            data: bundle(&c["data"]),
            metadata: meta(),
            extra: Default::default(),
        }),
        "execute_result" => Output::ExecuteResult(ExecuteResultOutput {
            execution_count: c["execution_count"].as_u64(),
            data: bundle(&c["data"]),
            metadata: meta(),
            extra: Default::default(),
        }),
        "error" => Output::Error(ErrorOutput {
            ename: c["ename"].as_str().unwrap_or_default().to_string(),
            evalue: c["evalue"].as_str().unwrap_or_default().to_string(),
            traceback: c["traceback"]
                .as_array()
                .map(|a| {
                    a.iter()
                        .filter_map(|v| v.as_str().map(str::to_string))
                        .collect()
                })
                .unwrap_or_default(),
            extra: Default::default(),
        }),
        _ => return None,
    })
}

fn bundle(v: &Value) -> MimeBundle {
    let mut b = MimeBundle::new();
    if let Some(m) = v.as_object() {
        for (k, v) in m {
            b.insert(k.clone(), v.clone());
        }
    }
    b
}

/// `nbclient`'s `coalesce_streams`: one output per stream name at the
/// position of its first chunk, carriage returns resolved, and stdout
/// moved ahead of an immediately preceding stderr.
fn coalesce(outputs: &mut Vec<Output>) {
    let mut merged: Vec<Output> = Vec::new();
    let mut first: HashMap<String, usize> = HashMap::new();
    for o in outputs.drain(..) {
        if let Output::Stream(s) = &o {
            if let Some(&i) = first.get(&s.name) {
                if let Output::Stream(t) = &mut merged[i] {
                    t.text.as_mut_string().push_str(s.text.as_str());
                }
                continue;
            }
            first.insert(s.name.clone(), merged.len());
        }
        merged.push(o);
    }
    for &i in first.values() {
        if let Output::Stream(s) = &mut merged[i] {
            *s.text.as_mut_string() = resolve_carriage_returns(s.text.as_str());
        }
    }
    // nbclient also tries to drop characters before backspaces, but its
    // loop condition is false on entry, so it never does. Neither do we.
    let mut i = 0;
    while i + 1 < merged.len() {
        let swap = matches!((&merged[i], &merged[i + 1]),
            (Output::Stream(a), Output::Stream(b)) if a.name == "stderr" && b.name == "stdout");
        if swap {
            let out = merged.remove(i + 1);
            merged.insert(i, out);
        }
        i += 1;
    }
    *outputs = merged;
}

/// nbclient's `_RGX_CARRIAGERETURN` substitution: on each line, drop
/// everything through the last carriage return that has text after it.
fn resolve_carriage_returns(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for (n, line) in text.split('\n').enumerate() {
        if n > 0 {
            out.push('\n');
        }
        let b = line.as_bytes();
        match (0..b.len().saturating_sub(1))
            .rev()
            .find(|&i| b[i] == b'\r')
        {
            Some(i) => out.push_str(&line[i + 1..]),
            None => out.push_str(line),
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use ganymede_kernel_host::testing::{FakeKernel, ReplyOrder};
    use ganymede_kernel_host::{in_process_pair, protocol::Message};

    fn msg(t: &str, c: Value) -> Message {
        Message::new(t, "s", "u", &c)
    }

    fn code_cell(src: &str) -> Cell {
        Cell::Code(CodeCell {
            source: MultilineString::new(src),
            ..Default::default()
        })
    }

    fn outputs(cells: &[Cell], i: usize) -> &[Output] {
        let Cell::Code(c) = &cells[i] else { panic!() };
        &c.outputs
    }

    #[test]
    fn display_ids_update_across_cells_and_clear_wait_defers() {
        let mut run = NotebookRun::new(Options::default());
        let mut cells = vec![code_cell("a"), code_cell("b")];
        let mut pending = false;
        run.process(
            &mut cells,
            0,
            &msg("stream", json!({"name":"stdout","text":"a"})),
            &mut pending,
        );
        run.process(
            &mut cells,
            0,
            &msg("stream", json!({"name":"stdout","text":"b\n"})),
            &mut pending,
        );
        run.process(
            &mut cells,
            0,
            &msg(
                "display_data",
                json!({"data":{"text/plain":"v1"},"metadata":{},"transient":{"display_id":"d1"}}),
            ),
            &mut pending,
        );
        assert_eq!(outputs(&cells, 0).len(), 3, "streams are not merged");

        // A later cell updates the first cell's display, and shows its own.
        run.process(
            &mut cells,
            1,
            &msg(
                "display_data",
                json!({"data":{"text/plain":"v2"},"metadata":{},"transient":{"display_id":"d1"}}),
            ),
            &mut pending,
        );
        run.process(
            &mut cells,
            1,
            &msg(
                "update_display_data",
                json!({"data":{"text/plain":"v3"},"metadata":{},"transient":{"display_id":"d1"}}),
            ),
            &mut pending,
        );
        for i in [0, 1] {
            let Some(Output::DisplayData(d)) = outputs(&cells, i).last() else {
                panic!()
            };
            assert_eq!(d.data.get_str("text/plain"), Some("v3"));
        }

        run.process(
            &mut cells,
            1,
            &msg("clear_output", json!({"wait":true})),
            &mut pending,
        );
        assert_eq!(outputs(&cells, 1).len(), 1, "wait=true keeps old output");
        run.process(
            &mut cells,
            1,
            &msg(
                "execute_result",
                json!({"execution_count":2,"data":{"text/plain":"new"},"metadata":{}}),
            ),
            &mut pending,
        );
        assert!(matches!(outputs(&cells, 1), [Output::ExecuteResult(_)]));
    }

    #[test]
    fn coalesce_matches_nbclient() {
        let s = |n: &str, t: &str| {
            Output::Stream(StreamOutput {
                name: n.into(),
                text: MultilineString::new(t),
                extra: Default::default(),
            })
        };
        let mut outs = vec![
            s("stderr", "e1"),
            s("stdout", "10%\r50%\r100%\n"),
            s("stderr", "e2"),
            s("stdout", "done\r\n"),
        ];
        coalesce(&mut outs);
        let texts: Vec<_> = outs
            .iter()
            .map(|o| match o {
                Output::Stream(s) => (s.name.as_str(), s.text.as_str().to_string()),
                _ => panic!(),
            })
            .collect();
        assert_eq!(
            texts,
            vec![
                ("stdout", "100%\ndone\r\n".to_string()),
                ("stderr", "e1e2".to_string())
            ]
        );
    }

    #[test]
    fn timestamps_use_nbclient_format() {
        let mut m = msg("status", json!({}));
        m.header.date = "2026-10-17T16:41:06.123Z".into();
        assert_eq!(timestamp(&m), "2026-10-17T16:41:06.123000Z");
        m.header.date = "2026-10-17T16:41:06.123456+00:00".into();
        assert_eq!(timestamp(&m), "2026-10-17T16:41:06.123456Z");
    }

    /// Edge inputs for [`timestamp`]. The expected values were recorded from
    /// the chrono implementation before the port to jiff. The wall time is
    /// kept and the offset ignored; anything that is not an RFC 3339 time
    /// (or the same without an offset) comes back unchanged. (chrono also
    /// accepted a `:60` leap second and a signed year, which are not pinned.)
    #[test]
    fn timestamp_edge_inputs() {
        let table: &[(&str, &str)] = &[
            (
                "2026-01-02T03:04:05.123456789+02:00",
                "2026-01-02T03:04:05.123456Z",
            ),
            (
                "2026-01-02T03:04:05.123456789-05:30",
                "2026-01-02T03:04:05.123456Z",
            ),
            ("2026-01-02T03:04:05Z", "2026-01-02T03:04:05.000000Z"),
            ("2026-01-02T03:04:05z", "2026-01-02T03:04:05.000000Z"),
            ("2026-01-02t03:04:05Z", "2026-01-02T03:04:05.000000Z"),
            ("2026-01-02 03:04:05Z", "2026-01-02T03:04:05.000000Z"),
            ("2026-01-02 03:04:05.5+02:00", "2026-01-02T03:04:05.500000Z"),
            ("2026-01-02T03:04:05", "2026-01-02T03:04:05.000000Z"),
            ("2026-01-02T03:04:05.5", "2026-01-02T03:04:05.500000Z"),
            (
                "2026-01-02T03:04:05.9999999Z",
                "2026-01-02T03:04:05.999999Z",
            ),
            (
                "2026-01-02T03:04:05.123456789123Z",
                "2026-01-02T03:04:05.123456Z",
            ),
            ("2026-01-02T03:04:05.123z", "2026-01-02T03:04:05.123000Z"),
            ("2026-01-02T03:04:05+23:59", "2026-01-02T03:04:05.000000Z"),
            ("2026-01-02T03:04:05-00:00", "2026-01-02T03:04:05.000000Z"),
            ("0000-01-02T03:04:05Z", "0000-01-02T03:04:05.000000Z"),
            ("2026-01-02 03:04:05", "2026-01-02 03:04:05"),
            ("2026-01-02t03:04:05", "2026-01-02t03:04:05"),
            ("2026-01-02T03:04:05.", "2026-01-02T03:04:05."),
            ("2026-01-02T03:04:05+0200", "2026-01-02T03:04:05+0200"),
            ("2026-01-02T03:04:05+02", "2026-01-02T03:04:05+02"),
            ("2026-01-02T03:04:05+24:00", "2026-01-02T03:04:05+24:00"),
            ("2026-01-02T03:04:05+00:60", "2026-01-02T03:04:05+00:60"),
            (
                "2026-01-02T03:04:05+02:00:30",
                "2026-01-02T03:04:05+02:00:30",
            ),
            ("2026-01-02T03:04:05,5Z", "2026-01-02T03:04:05,5Z"),
            ("2026-01-02T03:04:61Z", "2026-01-02T03:04:61Z"),
            ("2026-01-02T24:00:00Z", "2026-01-02T24:00:00Z"),
            ("2026-02-30T03:04:05Z", "2026-02-30T03:04:05Z"),
            ("10000-01-02T03:04:05Z", "10000-01-02T03:04:05Z"),
            ("  2026-01-02T03:04:05Z", "  2026-01-02T03:04:05Z"),
            ("2026-01-02T03:04:05Z ", "2026-01-02T03:04:05Z "),
            ("2026-01-02T03:04:05 Z", "2026-01-02T03:04:05 Z"),
            ("2026-01-02T03:04:05Zjunk", "2026-01-02T03:04:05Zjunk"),
            ("2026-1-2T3:4:5Z", "2026-1-2T3:4:5Z"),
            // chrono's no-offset fallback took these; they now come back
            // unchanged.
            ("2026-1-2T3:4:5", "2026-1-2T3:4:5"),
            ("2026-01-02T03:04:5", "2026-01-02T03:04:5"),
            (" 2026-01-02T03:04:05", " 2026-01-02T03:04:05"),
            ("2026-01-02T 03:04:05", "2026-01-02T 03:04:05"),
            ("+2026-01-02T03:04:05", "+2026-01-02T03:04:05"),
            ("-0001-01-02T03:04:05", "-0001-01-02T03:04:05"),
            ("2026-01-02T03:04:60Z", "2026-01-02T03:04:60Z"),
            ("2026-01-02T03:04Z", "2026-01-02T03:04Z"),
            (
                "2026-01-02T03:04:05\u{ff11}Z",
                "2026-01-02T03:04:05\u{ff11}Z",
            ),
            ("garbage", "garbage"),
            ("", ""),
        ];
        for (input, want) in table {
            let mut m = msg("status", json!({}));
            m.header.date = (*input).into();
            assert_eq!(timestamp(&m), *want, "input {input:?}");
        }
    }

    /// Counts `on_busy` calls.
    struct Busies(usize);
    #[async_trait::async_trait]
    impl Handler for Busies {
        fn on_busy(&mut self) {
            self.0 += 1;
        }
    }

    /// `on_busy` comes once per request, even if the kernel repeats its
    /// `busy` (#588).
    #[tokio::test]
    async fn on_busy_is_called_once() {
        let (host, mut side) = in_process_pair(64);
        tokio::spawn(async move {
            while let Some((ch, m)) = side.incoming.recv().await {
                let send = |c, t: &str, v: serde_json::Value| (c, Message::reply_to(&m, t, &v));
                let state =
                    |st: &str| send(Channel::IoPub, "status", json!({"execution_state": st}));
                let out = match m.msg_type() {
                    "kernel_info_request" => vec![
                        state("idle"),
                        send(
                            ch,
                            "kernel_info_reply",
                            serde_json::to_value(ganymede_kernel_host::testing::kernel_info())
                                .unwrap(),
                        ),
                    ],
                    "execute_request" => vec![
                        state("busy"),
                        state("busy"),
                        state("idle"),
                        send(
                            Channel::Shell,
                            "execute_reply",
                            json!({"status": "ok", "execution_count": 1}),
                        ),
                    ],
                    _ => vec![],
                };
                for o in out {
                    let _ = side.outgoing.send(o).await;
                }
            }
        });
        let s = KernelSession::start(host, None);
        s.nudge(Duration::from_secs(5)).await.unwrap();
        let mut h = Busies(0);
        execute_streaming(
            &s,
            ExecuteRequest::new("x"),
            Duration::from_secs(10),
            &mut h,
        )
        .await
        .unwrap();
        assert_eq!(h.0, 1);
    }

    /// Records the order of `on_busy` and stream outputs, and says when
    /// `on_busy` came.
    struct Order(Vec<&'static str>, Option<tokio::sync::oneshot::Sender<()>>);
    #[async_trait::async_trait]
    impl Handler for Order {
        fn on_busy(&mut self) {
            self.0.push("busy");
            if let Some(tx) = self.1.take() {
                let _ = tx.send(());
            }
        }
        fn on_iopub(&mut self, m: &Message) {
            if m.msg_type() == "stream" {
                self.0.push("out");
            }
        }
    }

    /// A lag that skips the request's `busy` still calls `on_busy`, once
    /// and before any output: from the request's record while it runs
    /// (`hold`), or from the reply when it finished first (#588).
    async fn busy_skipped_by_a_lag(hold: bool) -> Vec<&'static str> {
        // More than the session's broadcast keeps, so the `busy` is lost.
        const N: usize = 2000;
        let (host, mut side) = in_process_pair(64);
        let (flooded_tx, flooded_rx) = tokio::sync::oneshot::channel::<()>();
        let (busy_tx, busy_rx) = tokio::sync::oneshot::channel::<()>();
        tokio::spawn(async move {
            let mut flooded_tx = Some(flooded_tx);
            let mut busy_rx = Some(busy_rx);
            while let Some((ch, m)) = side.incoming.recv().await {
                let send = |c, t: &str, v: serde_json::Value| (c, Message::reply_to(&m, t, &v));
                let state =
                    |st: &str| send(Channel::IoPub, "status", json!({"execution_state": st}));
                let end = [
                    state("idle"),
                    send(
                        Channel::Shell,
                        "execute_reply",
                        json!({"status": "ok", "execution_count": 1}),
                    ),
                ];
                match m.msg_type() {
                    "kernel_info_request" => {
                        let info =
                            serde_json::to_value(ganymede_kernel_host::testing::kernel_info())
                                .unwrap();
                        for o in [state("idle"), send(ch, "kernel_info_reply", info)] {
                            let _ = side.outgoing.send(o).await;
                        }
                    }
                    "execute_request" => {
                        let _ = side.outgoing.send(state("busy")).await;
                        for i in 0..N {
                            let text = json!({"name": "stdout", "text": i.to_string()});
                            let _ = side
                                .outgoing
                                .send(send(Channel::IoPub, "stream", text))
                                .await;
                        }
                        if hold {
                            let _ = flooded_tx.take().unwrap().send(());
                            // Reply only once the handler has had `on_busy`.
                            let busy = busy_rx.take().unwrap();
                            let _ = tokio::time::timeout(Duration::from_secs(5), busy).await;
                            for o in end {
                                let _ = side.outgoing.send(o).await;
                            }
                        } else {
                            for o in end {
                                let _ = side.outgoing.send(o).await;
                            }
                            let _ = flooded_tx.take().unwrap().send(());
                        }
                    }
                    _ => {}
                }
            }
        });
        let s = KernelSession::start(host, None);
        s.nudge(Duration::from_secs(5)).await.unwrap();
        let mut h = Order(vec![], Some(busy_tx));
        {
            let run = execute_streaming(
                &s,
                ExecuteRequest::new("x"),
                Duration::from_secs(30),
                &mut h,
            );
            tokio::pin!(run);
            // Poll once, which subscribes and sends the request, then leave
            // the broadcast unread while the kernel floods it.
            std::future::poll_fn(|cx| {
                use std::future::Future;
                assert!(run.as_mut().poll(cx).is_pending());
                std::task::Poll::Ready(())
            })
            .await;
            flooded_rx.await.unwrap();
            // Let the session take in what the kernel sent.
            tokio::time::sleep(Duration::from_millis(300)).await;
            run.await.unwrap();
        }
        assert_eq!(h.0.iter().filter(|e| **e == "out").count(), N);
        h.0
    }

    #[tokio::test]
    async fn on_busy_survives_a_lag_while_the_request_runs() {
        let events = busy_skipped_by_a_lag(true).await;
        assert_eq!(events[0], "busy");
        assert_eq!(events.iter().filter(|e| **e == "busy").count(), 1);
    }

    #[tokio::test]
    async fn on_busy_survives_a_lag_after_the_request_finished() {
        let events = busy_skipped_by_a_lag(false).await;
        assert_eq!(events[0], "busy");
        assert_eq!(events.iter().filter(|e| **e == "busy").count(), 1);
    }

    /// Records the number each stream output carries.
    struct Slow(Vec<usize>);

    #[async_trait::async_trait]
    impl Handler for Slow {
        fn on_iopub(&mut self, m: &Message) {
            if m.msg_type() != "stream" {
                return;
            }
            if self.0.is_empty() {
                // Fall behind the broadcast while the kernel keeps writing.
                std::thread::sleep(Duration::from_millis(300));
            }
            self.0
                .push(m.content["text"].as_str().unwrap().parse().unwrap());
        }
    }

    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn outputs_keep_their_order_after_the_handler_lags() {
        const N: usize = 3000;
        let (host, mut side) = in_process_pair(64);
        tokio::spawn(async move {
            while let Some((ch, m)) = side.incoming.recv().await {
                let send = |c, t: &str, v: serde_json::Value| (c, Message::reply_to(&m, t, &v));
                let mut out = vec![];
                match m.msg_type() {
                    "kernel_info_request" => {
                        out.push(send(
                            Channel::IoPub,
                            "status",
                            serde_json::json!({"execution_state": "idle"}),
                        ));
                        out.push(send(
                            ch,
                            "kernel_info_reply",
                            serde_json::to_value(ganymede_kernel_host::testing::kernel_info())
                                .unwrap(),
                        ));
                    }
                    "execute_request" => {
                        out.push(send(
                            Channel::IoPub,
                            "status",
                            serde_json::json!({"execution_state": "busy"}),
                        ));
                        for i in 0..N {
                            out.push(send(
                                Channel::IoPub,
                                "stream",
                                serde_json::json!({"name": "stdout", "text": i.to_string()}),
                            ));
                        }
                        out.push(send(
                            Channel::IoPub,
                            "status",
                            serde_json::json!({"execution_state": "idle"}),
                        ));
                        out.push(send(
                            Channel::Shell,
                            "execute_reply",
                            serde_json::json!({"status": "ok", "execution_count": 1}),
                        ));
                    }
                    _ => {}
                }
                for o in out {
                    let _ = side.outgoing.send(o).await;
                }
            }
        });
        let s = KernelSession::start(host, None);
        s.nudge(Duration::from_secs(5)).await.unwrap();
        let mut h = Slow(vec![]);
        let req = ExecuteRequest::new("x");
        execute_streaming(&s, req, Duration::from_secs(30), &mut h)
            .await
            .unwrap();
        assert_eq!(h.0, (0..N).collect::<Vec<_>>());
    }

    /// After a lag the handler catches up from the request's record and
    /// goes on live: output the kernel sends after the burst reaches the
    /// handler while the cell still runs, not only with the reply (#521).
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn live_output_resumes_after_the_handler_lags() {
        const N: usize = 3000;
        let (host, mut side) = in_process_pair(64);
        let (seen_tx, seen_rx) = tokio::sync::oneshot::channel::<()>();
        let kernel = tokio::spawn(async move {
            let mut seen_rx = Some(seen_rx);
            let mut seen_live = false;
            while let Some((ch, m)) = side.incoming.recv().await {
                let send = |c, t: &str, v: serde_json::Value| (c, Message::reply_to(&m, t, &v));
                let stream = |i: usize| {
                    send(
                        Channel::IoPub,
                        "stream",
                        serde_json::json!({"name": "stdout", "text": i.to_string()}),
                    )
                };
                match m.msg_type() {
                    "kernel_info_request" => {
                        let info =
                            serde_json::to_value(ganymede_kernel_host::testing::kernel_info())
                                .unwrap();
                        for o in [
                            send(
                                Channel::IoPub,
                                "status",
                                serde_json::json!({"execution_state": "idle"}),
                            ),
                            send(ch, "kernel_info_reply", info),
                        ] {
                            let _ = side.outgoing.send(o).await;
                        }
                    }
                    "execute_request" => {
                        let busy = serde_json::json!({"execution_state": "busy"});
                        let _ = side
                            .outgoing
                            .send(send(Channel::IoPub, "status", busy))
                            .await;
                        for i in 0..N {
                            let _ = side.outgoing.send(stream(i)).await;
                        }
                        // One more line, then wait for the handler to show
                        // it before replying.
                        let _ = side.outgoing.send(stream(N)).await;
                        seen_live =
                            tokio::time::timeout(Duration::from_secs(20), seen_rx.take().unwrap())
                                .await
                                .is_ok();
                        let idle = serde_json::json!({"execution_state": "idle"});
                        let reply = serde_json::json!({"status": "ok", "execution_count": 1});
                        for o in [
                            send(Channel::IoPub, "status", idle),
                            send(Channel::Shell, "execute_reply", reply),
                        ] {
                            let _ = side.outgoing.send(o).await;
                        }
                        return seen_live;
                    }
                    _ => {}
                }
            }
            seen_live
        });
        struct Last(Slow, Option<tokio::sync::oneshot::Sender<()>>);
        #[async_trait::async_trait]
        impl Handler for Last {
            fn on_iopub(&mut self, m: &Message) {
                self.0.on_iopub(m);
                if self.0 .0.last() == Some(&N) {
                    if let Some(tx) = self.1.take() {
                        let _ = tx.send(());
                    }
                }
            }
        }
        let s = KernelSession::start(host, None);
        s.nudge(Duration::from_secs(5)).await.unwrap();
        let mut h = Last(Slow(vec![]), Some(seen_tx));
        execute_streaming(
            &s,
            ExecuteRequest::new("x"),
            Duration::from_secs(30),
            &mut h,
        )
        .await
        .unwrap();
        assert!(
            kernel.await.unwrap(),
            "the last line reached the handler only with the reply"
        );
        assert_eq!(h.0 .0, (0..=N).collect::<Vec<_>>());
    }

    /// An input request after a lag is answered once the output sent
    /// before it (the prompt a cell printed before `input()`) has reached
    /// the handler.
    #[tokio::test(flavor = "multi_thread", worker_threads = 2)]
    async fn input_waits_for_the_output_before_it_after_a_lag() {
        const N: usize = 3000;
        let (host, mut side) = in_process_pair(64);
        tokio::spawn(async move {
            let mut request = None;
            while let Some((ch, m)) = side.incoming.recv().await {
                let send = |c, t: &str, v: serde_json::Value| (c, Message::reply_to(&m, t, &v));
                let mut out = vec![];
                match m.msg_type() {
                    "kernel_info_request" => {
                        let info =
                            serde_json::to_value(ganymede_kernel_host::testing::kernel_info())
                                .unwrap();
                        out.push(send(
                            Channel::IoPub,
                            "status",
                            serde_json::json!({"execution_state": "idle"}),
                        ));
                        out.push(send(ch, "kernel_info_reply", info));
                    }
                    "execute_request" => {
                        let busy = serde_json::json!({"execution_state": "busy"});
                        out.push(send(Channel::IoPub, "status", busy));
                        for i in 0..=N {
                            out.push(send(
                                Channel::IoPub,
                                "stream",
                                serde_json::json!({"name": "stdout", "text": i.to_string()}),
                            ));
                        }
                        out.push(send(
                            Channel::Stdin,
                            "input_request",
                            serde_json::json!({"prompt": "", "password": false}),
                        ));
                        request = Some(m.clone());
                    }
                    "input_reply" => {
                        let req = request.take().unwrap();
                        let send =
                            |c, t: &str, v: serde_json::Value| (c, Message::reply_to(&req, t, &v));
                        let idle = serde_json::json!({"execution_state": "idle"});
                        let reply = serde_json::json!({"status": "ok", "execution_count": 1});
                        out.push(send(Channel::IoPub, "status", idle));
                        out.push(send(Channel::Shell, "execute_reply", reply));
                    }
                    _ => {}
                }
                for o in out {
                    let _ = side.outgoing.send(o).await;
                }
            }
        });
        struct Asked(Slow, Option<Vec<usize>>);
        #[async_trait::async_trait]
        impl Handler for Asked {
            fn on_iopub(&mut self, m: &Message) {
                self.0.on_iopub(m);
            }
            async fn on_input(&mut self, _: &str, _: bool) -> Option<String> {
                self.1 = Some(self.0 .0.clone());
                Some("x".into())
            }
        }
        let s = KernelSession::start(host, None);
        s.nudge(Duration::from_secs(5)).await.unwrap();
        let mut h = Asked(Slow(vec![]), None);
        let mut req = ExecuteRequest::new("x");
        req.allow_stdin = true;
        execute_streaming(&s, req, Duration::from_secs(30), &mut h)
            .await
            .unwrap();
        assert_eq!(h.1.as_deref(), Some(&(0..=N).collect::<Vec<_>>()[..]));
        assert_eq!(h.0 .0, (0..=N).collect::<Vec<_>>());
    }

    #[tokio::test]
    async fn executes_a_notebook_on_the_fake_kernel_and_stops_on_error() {
        let (host, side) = in_process_pair(64);
        FakeKernel::spawn(side, ReplyOrder::IdleThenReply);
        let s = KernelSession::start(host, None);
        s.nudge(Duration::from_secs(5)).await.unwrap();

        let mut nb: Notebook = Notebook::from_str(r##"{"nbformat":4,"nbformat_minor":5,"metadata":{},"cells":[
            {"cell_type":"markdown","id":"m","source":"# hi","metadata":{}},
            {"cell_type":"code","id":"a","source":"one","metadata":{},"outputs":[{"output_type":"stream","name":"stdout","text":"stale"}],"execution_count":9},
            {"cell_type":"code","id":"e","source":"  ","metadata":{},"outputs":[{"output_type":"stream","name":"stdout","text":"kept"}],"execution_count":3},
            {"cell_type":"code","id":"s","source":"skipped","metadata":{"tags":["skip-execution"]},"outputs":[],"execution_count":null},
            {"cell_type":"code","id":"b","source":"raise","metadata":{},"outputs":[],"execution_count":null},
            {"cell_type":"code","id":"c","source":"three","metadata":{},"outputs":[],"execution_count":null}
        ]}"##).unwrap();

        let err = execute_notebook(&s, &mut nb, &Options::default())
            .await
            .unwrap_err();
        assert!(matches!(err, Error::CellFailed { index: 4, .. }));
        assert_eq!(nb.metadata["language_info"]["name"], "fake");
        let Cell::Code(a) = &nb.cells[1] else {
            panic!()
        };
        assert_eq!(a.execution_count, Some(1));
        assert_eq!(a.outputs.len(), 2);
        let timing = a.metadata["execution"].as_object().unwrap();
        let keys: Vec<_> = timing.keys().map(String::as_str).collect();
        for k in [
            "iopub.status.busy",
            "iopub.execute_input",
            "shell.execute_reply",
            "iopub.status.idle",
        ] {
            assert!(keys.contains(&k), "{k} missing from {keys:?}");
        }
        let Output::ExecuteResult(r) = &a.outputs[1] else {
            panic!()
        };
        assert_eq!(r.data.get_str("text/plain"), Some("ONE"));
        let Cell::Code(e) = &nb.cells[2] else {
            panic!()
        };
        assert_eq!(
            (e.execution_count, e.outputs.len()),
            (Some(3), 1),
            "blank cells are left alone"
        );
        let Cell::Code(b) = &nb.cells[4] else {
            panic!()
        };
        assert_eq!(b.execution_count, Some(2), "counts cells this run executed");
        assert!(matches!(b.outputs.last(), Some(Output::Error(e)) if e.ename == "FakeError"));
        let Cell::Code(c) = &nb.cells[5] else {
            panic!()
        };
        assert!(
            c.outputs.is_empty() && c.execution_count.is_none(),
            "not run after the failure"
        );

        let report = execute_notebook(
            &s,
            &mut nb,
            &Options {
                allow_error_names: vec!["FakeError".into()],
                ..Default::default()
            },
        )
        .await
        .unwrap();
        assert_eq!(
            (report.executed, report.errored, report.stopped_at),
            (3, vec![4], None)
        );
        let Cell::Code(c) = &nb.cells[5] else {
            panic!()
        };
        assert_eq!(c.execution_count, Some(3));
    }

    /// Records events as text and answers input with `answer`.
    struct Record(Vec<String>, &'static str);
    #[async_trait::async_trait]
    impl NotebookHandler for Record {
        fn on_event(&mut self, e: Event<'_>) {
            self.0.push(match e {
                Event::CellStarted { index, .. } => format!("start {index}"),
                Event::CellFinished { index, ok, .. } => format!("finish {index} {ok}"),
                Event::Output {
                    index,
                    msg,
                    changed,
                    cells,
                } => format!(
                    "{index} {} {changed:?} {}",
                    msg.msg_type(),
                    outputs(cells, index).len()
                ),
            });
        }
        async fn on_input(&mut self, index: usize, prompt: &str, _: bool) -> Option<String> {
            self.0.push(format!("input {index} {prompt:?}"));
            Some(self.1.into())
        }
    }

    #[tokio::test]
    async fn streams_outputs_and_answers_input() {
        let (host, side) = in_process_pair(64);
        FakeKernel::spawn(side, ReplyOrder::IdleThenReply);
        let s = KernelSession::start(host, None);
        s.nudge(Duration::from_secs(5)).await.unwrap();

        let mut nb: Notebook = Notebook::from_str(r##"{"nbformat":4,"nbformat_minor":5,"metadata":{},"cells":[
            {"cell_type":"code","id":"a","source":"display","metadata":{},"outputs":[],"execution_count":null},
            {"cell_type":"code","id":"b","source":"input","metadata":{},"outputs":[],"execution_count":null}
        ]}"##).unwrap();
        let opts = Options {
            allow_stdin: true,
            ..Default::default()
        };
        let mut h = Record(vec![], "forty-two");
        execute_notebook_with(&s, &mut nb, &opts, &mut h)
            .await
            .unwrap();
        assert_eq!(
            h.0,
            [
                "start 0",
                "0 execute_input [] 0",
                "0 display_data [0] 1",
                "0 update_display_data [0] 1",
                "0 clear_output [] 1",
                "0 stream [0] 1",
                "finish 0 true",
                "start 1",
                "1 execute_input [] 0",
                "input 1 \"? \"",
                "1 stream [1] 1",
                "finish 1 true",
            ]
        );
        let Cell::Code(b) = &nb.cells[1] else {
            panic!()
        };
        let Some(Output::Stream(out)) = b.outputs.first() else {
            panic!()
        };
        assert_eq!(out.text.as_str(), "you said: forty-two\n");
    }

    #[tokio::test]
    async fn a_cells_own_timeout_applies_with_timings_on() {
        let (host, side) = in_process_pair(64);
        FakeKernel::spawn(side, ReplyOrder::IdleThenReply);
        let s = KernelSession::start(host, None);
        s.nudge(Duration::from_secs(5)).await.unwrap();

        let mut nb: Notebook = Notebook::from_str(r##"{"nbformat":4,"nbformat_minor":5,"metadata":{},"cells":[
            {"cell_type":"code","id":"a","source":"sleep 5000","metadata":{"execution":{"timeout":0.2}},"outputs":[],"execution_count":null}
        ]}"##).unwrap();
        let opts = Options::default();
        assert!(opts.record_timing);
        let err = execute_notebook(&s, &mut nb, &opts).await.unwrap_err();
        assert!(
            matches!(err, Error::CellTimeout { index: 0, timeout } if timeout == Duration::from_millis(200)),
            "{err:?}"
        );
    }

    /// With `record_source_hash` on, a cell that ran names the source it
    /// ran, replacing a stale hash an earlier run left, keeping the rest,
    /// and replacing a `ganymede` value that isn't an object.
    #[tokio::test]
    async fn a_cell_that_ran_records_the_hash_of_the_source_it_ran() {
        let (host, side) = in_process_pair(64);
        FakeKernel::spawn(side, ReplyOrder::IdleThenReply);
        let s = KernelSession::start(host, None);
        s.nudge(Duration::from_secs(5)).await.unwrap();

        let stale = json!({"keep": 1, "ran_source_hash": "stale"});
        let mut nb: Notebook = Notebook::from_str(
            &json!({
                "nbformat": 4, "nbformat_minor": 5, "metadata": {}, "cells": [
                    {"cell_type": "code", "id": "a", "source": "one",
                     "metadata": {"tags": ["t"], "ganymede": stale}, "outputs": [],
                     "execution_count": null},
                    // A `ganymede` that isn't an object is replaced.
                    {"cell_type": "code", "id": "n", "source": "two",
                     "metadata": {"ganymede": "x"}, "outputs": [],
                     "execution_count": null},
                    // A cell the run never touches keeps what it has.
                    {"cell_type": "code", "id": "s", "source": "skipped",
                     "metadata": {"tags": ["skip-execution"],
                                 "ganymede": {"keep": 2, "ran_source_hash": "old"}},
                     "outputs": [], "execution_count": null}
                ]
            })
            .to_string(),
        )
        .unwrap();
        execute_notebook(
            &s,
            &mut nb,
            &Options {
                record_source_hash: true,
                ..Default::default()
            },
        )
        .await
        .unwrap();
        let Cell::Code(a) = &nb.cells[0] else {
            panic!()
        };
        assert_eq!(
            a.metadata["ganymede"],
            json!({"keep": 1, "ran_source_hash": ganymede_nbformat::source_hash("one")})
        );
        let Cell::Code(n) = &nb.cells[1] else {
            panic!()
        };
        assert_eq!(
            n.metadata["ganymede"],
            json!({"ran_source_hash": ganymede_nbformat::source_hash("two")})
        );
        let Cell::Code(skipped) = &nb.cells[2] else {
            panic!()
        };
        assert_eq!(
            skipped.metadata["ganymede"],
            json!({"keep": 2, "ran_source_hash": "old"}),
            "a cell that did not run keeps its hash"
        );
    }

    /// The hash is recorded when the kernel acknowledges the request, as
    /// the room does: a cell whose run sent no `execute_input` has none,
    /// and loses a stale one.
    #[tokio::test]
    async fn the_hash_is_recorded_only_once_the_kernel_sent_execute_input() {
        let (host, side) = in_process_pair(64);
        FakeKernel::spawn(side, ReplyOrder::IdleThenReply);
        let s = KernelSession::start(host, None);
        s.nudge(Duration::from_secs(5)).await.unwrap();
        let mut nb: Notebook = Notebook::from_str(
            &json!({
                "nbformat": 4, "nbformat_minor": 5, "metadata": {}, "cells": [
                    {"cell_type": "code", "id": "q", "source": "quiet 1",
                     "metadata": {"ganymede": {"keep": 1, "ran_source_hash": "stale"}},
                     "outputs": [], "execution_count": null},
                    {"cell_type": "code", "id": "a", "source": "sleep 1",
                     "metadata": {}, "outputs": [], "execution_count": null}
                ]
            })
            .to_string(),
        )
        .unwrap();
        execute_notebook(
            &s,
            &mut nb,
            &Options {
                record_source_hash: true,
                ..Default::default()
            },
        )
        .await
        .unwrap();
        let (Cell::Code(q), Cell::Code(a)) = (&nb.cells[0], &nb.cells[1]) else {
            panic!()
        };
        assert_eq!(q.metadata["ganymede"], json!({"keep": 1}));
        assert_eq!(
            a.metadata["ganymede"],
            json!({"ran_source_hash": ganymede_nbformat::source_hash("sleep 1")})
        );
    }

    /// With `record_source_hash` off (the default), a cell a run executes
    /// removes a stale hash and adds nothing, as `jupyter execute` writes
    /// it, except that an object the removal empties is dropped: the other
    /// keys of its `ganymede` object stay, an object that was already
    /// empty stays, and a cell the run never touches keeps what it has.
    #[tokio::test]
    async fn a_run_that_records_no_hash_removes_the_notes_a_cell_had() {
        let (host, side) = in_process_pair(64);
        FakeKernel::spawn(side, ReplyOrder::IdleThenReply);
        let s = KernelSession::start(host, None);
        s.nudge(Duration::from_secs(5)).await.unwrap();

        let mut nb: Notebook = Notebook::from_str(
            &json!({
                "nbformat": 4, "nbformat_minor": 5, "metadata": {}, "cells": [
                    {"cell_type": "code", "id": "a", "source": "one",
                     "metadata": {"tags": ["t"], "ganymede": {"keep": 1,
                        "ran_source_hash": "stale"}},
                     "outputs": [], "execution_count": null},
                    // Only the hash: removing it empties the object.
                    {"cell_type": "code", "id": "b", "source": "two",
                     "metadata": {"ganymede": {"ran_source_hash": "only"}},
                     "outputs": [], "execution_count": null},
                    // Already empty: nothing is removed, so it stays.
                    {"cell_type": "code", "id": "e", "source": "three",
                     "metadata": {"ganymede": {}}, "outputs": [],
                     "execution_count": null},
                    // A cell the run never touches keeps what it has.
                    {"cell_type": "code", "id": "s", "source": "skipped",
                     "metadata": {"tags": ["skip-execution"],
                                 "ganymede": {"keep": 2, "ran_source_hash": "old"}},
                     "outputs": [], "execution_count": null}
                ]
            })
            .to_string(),
        )
        .unwrap();
        execute_notebook(&s, &mut nb, &Options::default())
            .await
            .unwrap();
        let Cell::Code(a) = &nb.cells[0] else {
            panic!()
        };
        assert_eq!(
            a.metadata["ganymede"],
            json!({"keep": 1}),
            "the stale hash goes, the rest stays"
        );
        let Cell::Code(b) = &nb.cells[1] else {
            panic!()
        };
        assert_eq!(
            b.metadata.get("ganymede"),
            None,
            "an emptied object is dropped"
        );
        let Cell::Code(e) = &nb.cells[2] else {
            panic!()
        };
        assert_eq!(e.metadata["ganymede"], json!({}), "an empty object stays");
        let Cell::Code(skipped) = &nb.cells[3] else {
            panic!()
        };
        assert_eq!(
            skipped.metadata["ganymede"],
            json!({"keep": 2, "ran_source_hash": "old"}),
            "a cell that did not run keeps its hash"
        );
    }
}
