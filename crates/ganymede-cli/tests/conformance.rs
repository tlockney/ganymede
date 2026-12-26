//! Kernel conformance: what a kernel must do for Ganymede's frontends and
//! callers to work with it, checked by driving it over the Jupyter protocol.
//! The spec these check is `docs/kernel-protocols.md` (#1136). The checks
//! hold a kernel to what the spec requires and no more: optional fields
//! may be missing, and extra fields are allowed.
//!
//! 1. The run contract (`docs/programs.md`, `docs/reference.md`): the
//!    parameters of a run arrive, and a named result comes back as an
//!    `application/vnd.ganymede.result+json` output `{ name, value }`,
//!    through `ganymede execute` and `POST /api/notebooks/run`.
//! 2. Tables: a displayed table is `application/vnd.dataresource+json`
//!    (Table Schema `schema.fields`, `data` rows as objects or arrays,
//!    `ganymede` row counts). A table cut by the row cap can be paged over comm
//!    `ganymede.table.v1`: open with `{ id }` (the output's
//!    `ganymede.page`), send `{ request, offset, limit, sort? }`, get
//!    `{ request, offset, total, rows }` or `{ request, error }`.
//! 3. The host API (`docs/host-api.md`): a kernel started by a server gets
//!    the `ganymede.host.v1` comm with a `hello`, and a call the
//!    notebook's grant doesn't cover is refused with `denied`.
//!
//! The kernel under test is a parameter: add an entry to [`KERNELS`] with
//! its kernelspec name and the cell source for each scenario, and every
//! test runs on it. cdp-kernel (TypeScript on Node) is one; ipykernel with
//! the Python client (`clients/python`) is the other, without the host API.
//! Kernels that aren't installed skip, as in `kernels.rs`, and so does the
//! Python one when its Python can't import `ganymede`, unless
//! `GANYMEDE_E2E_KERNELS` names them.

mod common;

use common::*;
use ganymede_engine::protocol::{Channel, Message};
use ganymede_engine::{Engine, Kernel};
use serde_json::{json, Value};
use std::io::BufRead;
use std::process::Stdio;
use std::time::Duration;

const RESULT_MIME: &str = "application/vnd.ganymede.result+json";
const TABLE_MIME: &str = "application/vnd.dataresource+json";
const TABLE_TARGET: &str = "ganymede.table.v1";

/// A kernel under test and the cell source for each scenario.
struct Fixture {
    kernel: &'static str,
    language: &'static str,
    /// Publishes the run's parameters, as given, as the named result
    /// `echoed`, with the language's own API.
    publish_params: &'static str,
    /// Publishes the named result `weekday_drop` = -0.19.
    publish_result: &'static str,
    /// Shows a 3-row table of `{ name: string, n: integer, ok: boolean }`
    /// rows `("a", 1, true)`, `("b", 2, false)`, `("c", 3, true)`, whole.
    table_small: &'static str,
    /// Shows a table of 25 rows `{ id: 0..24, label: "row<id>" }` of which
    /// only the first 10 are embedded, so it can be paged.
    table_paged: &'static str,
    /// Prints one line `HOST <json>`: `{ protocol, server, notebook,
    /// methods, list, run }` from the host's hello, and `list` and `run`,
    /// the error code of a `notebooks.list` and of a `notebooks.run` call
    /// (or `ok`). `None` for a kernel with no host API client.
    host_probe: Option<&'static str>,
    /// A module the cells import, which the kernel's Python may lack.
    needs: Option<&'static str>,
}

const KERNELS: &[Fixture] = &[Fixture {
    kernel: "cdp-node",
    language: "typescript",
    publish_params: "jupyter.result('echoed', jupyter.params)",
    publish_result: "jupyter.result('weekday_drop', -0.19)",
    table_small: "jupyter.table([{ name: 'a', n: 1, ok: true }, { name: 'b', n: 2, ok: false }, { name: 'c', n: 3, ok: true }])",
    table_paged: "jupyter.table(Array.from({ length: 25 }, (_, id) => ({ id, label: 'row' + id })), { limit: 10 })",
    host_probe: Some("const h = await jupyter.host();\nconst list = await h!.call('notebooks.list', {}).then(() => 'ok', (e) => e.code);\nconst run = await h!.call('notebooks.run', { path: 'other.ipynb' }).then(() => 'ok', (e) => e.code);\nconsole.log('HOST ' + JSON.stringify({ protocol: h!.protocol, server: h!.server, notebook: h!.notebook, methods: h!.methods, list, run }))"),
    needs: None,
}, Fixture {
    kernel: "python3",
    language: "python",
    publish_params: "import ganymede\nganymede.result('echoed', ganymede.params())",
    publish_result: "import ganymede\nganymede.result('weekday_drop', -0.19)",
    table_small: "import ganymede\nganymede.table([{'name': 'a', 'n': 1, 'ok': True}, {'name': 'b', 'n': 2, 'ok': False}, {'name': 'c', 'n': 3, 'ok': True}])",
    table_paged: "import ganymede\nganymede.table([{'id': i, 'label': f'row{i}'} for i in range(25)], limit=10)",
    host_probe: None,
    needs: Some("ganymede"),
}];

fn fixtures() -> impl Iterator<Item = &'static Fixture> {
    KERNELS
        .iter()
        .filter(|f| have_kernel(f.kernel) && have_module(f))
}

/// True when the fixture's kernel can import what its cells need. Panics
/// when the kernel is required and can't; otherwise prints why it skips.
fn have_module(f: &Fixture) -> bool {
    let Some(module) = f.needs else {
        return true;
    };
    // Asked once: it starts a kernel.
    static FOUND: std::sync::Mutex<Vec<(&str, bool)>> = std::sync::Mutex::new(Vec::new());
    let mut found = FOUND.lock().unwrap_or_else(|e| e.into_inner());
    let ok = match found.iter().find(|(k, _)| *k == f.kernel) {
        Some((_, ok)) => *ok,
        None => {
            let ok = rt().block_on(async {
                let engine = Engine::builder().quiet(true).build();
                let k = engine.start(f.kernel).await.unwrap();
                let r = k.execute(&format!("import {module}")).await.unwrap();
                k.shutdown().await.unwrap();
                r.is_ok()
            });
            found.push((f.kernel, ok));
            ok
        }
    };
    drop(found);
    if !ok {
        assert!(
            !kernel_required(f.kernel),
            "kernel {} is required by GANYMEDE_E2E_KERNELS but can't import {module}: \
             install clients/python into its Python",
            f.kernel
        );
        eprintln!(
            "skipping: kernel {} can't import {module} (pip install ./clients/python)",
            f.kernel
        );
    }
    ok
}

fn rt() -> tokio::runtime::Runtime {
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .unwrap()
}

fn notebook(f: &Fixture, cells: &[&str]) -> String {
    let cells: Vec<Value> = cells
        .iter()
        .enumerate()
        .map(|(i, source)| {
            json!({ "cell_type": "code", "id": format!("c{i}"), "metadata": {},
                    "source": source, "outputs": [], "execution_count": null })
        })
        .collect();
    json!({
        "nbformat": 4, "nbformat_minor": 5,
        "metadata": { "kernelspec": { "name": f.kernel, "display_name": f.kernel, "language": f.language } },
        "cells": cells,
    })
    .to_string()
}

/// The outputs of cell `index` in an executed notebook.
fn outputs(nb: &Value, index: usize) -> Vec<Value> {
    nb["cells"][index]["outputs"].as_array().cloned().unwrap()
}

/// A result output's data, the checks every producer must pass.
fn assert_result_output(output: &Value, name: &str, value: &Value, kernel: &str) {
    assert!(
        matches!(
            output["output_type"].as_str(),
            Some("display_data" | "execute_result")
        ),
        "{kernel}: a result is a display_data or execute_result, got {output}"
    );
    let data = &output["data"][RESULT_MIME];
    assert_eq!(
        data["name"], name,
        "{kernel}: {RESULT_MIME} must hold the name: {output}"
    );
    assert_eq!(
        data.get("value").unwrap_or(&Value::Null),
        value,
        "{kernel}: {RESULT_MIME} must hold the value (missing reads as null): {output}"
    );
}

/// The output among `outputs` that publishes result `name` (the last one
/// wins, as for the server).
fn result_output<'a>(outputs: &'a [Value], name: &str, kernel: &str) -> &'a Value {
    outputs
        .iter()
        .rev()
        .find(|o| o["data"][RESULT_MIME]["name"] == name)
        .unwrap_or_else(|| panic!("{kernel}: no result {name} in {outputs:?}"))
}

/// The rows of a table data resource as objects keyed by field name: a row
/// is an object, or an array in field order (Table Schema `data`).
fn table_rows(table: &Value) -> Vec<Value> {
    let names: Vec<&str> = table["schema"]["fields"]
        .as_array()
        .expect("schema.fields must be an array")
        .iter()
        .map(|f| f["name"].as_str().expect("a field has a name"))
        .collect();
    table["data"]
        .as_array()
        .expect("data must be an array")
        .iter()
        .map(|row| match row {
            Value::Object(_) => row.clone(),
            Value::Array(cells) => {
                assert_eq!(
                    cells.len(),
                    names.len(),
                    "a row has a cell per field: {row}"
                );
                Value::Object(
                    names
                        .iter()
                        .map(|n| n.to_string())
                        .zip(cells.iter().cloned())
                        .collect(),
                )
            }
            other => panic!("a row is an object or an array, got {other}"),
        })
        .collect()
}

/// The shape every table must have: `schema.fields` with names (and a
/// `type` that is a string when present), `data` rows, and `ganymede`
/// counts with `rows` at least `shown`. Returns the field names and the
/// rows as objects.
fn assert_table_shape(table: &Value, kernel: &str) -> (Vec<String>, Vec<Value>) {
    let fields = table["schema"]["fields"]
        .as_array()
        .unwrap_or_else(|| panic!("{kernel}: schema.fields must be an array: {table}"));
    let names: Vec<String> = fields
        .iter()
        .map(|f| {
            assert!(
                f.get("type").is_none_or(Value::is_string),
                "{kernel}: a field's type, when present, is a string: {f}"
            );
            f["name"]
                .as_str()
                .unwrap_or_else(|| panic!("{kernel}: a field has a name: {f}"))
                .to_string()
        })
        .collect();
    let rows = table_rows(table);
    let (total, shown) = (&table["ganymede"]["rows"], &table["ganymede"]["shown"]);
    assert!(
        total.is_u64() && shown.is_u64(),
        "{kernel}: ganymede.rows and ganymede.shown are integers: {table}"
    );
    assert_eq!(
        shown.as_u64().unwrap() as usize,
        rows.len(),
        "{kernel}: ganymede.shown is how many rows data holds: {table}"
    );
    assert!(total.as_u64() >= shown.as_u64(), "{kernel}: {table}");
    (names, rows)
}

#[test]
fn table_shape_accepts_array_rows_and_untyped_fields() {
    // The spec allows both row forms and an optional field type; no kernel
    // is needed to check that the shape check follows it.
    let by_object = json!({
        "schema": { "fields": [{ "name": "a", "type": "integer" }, { "name": "b" }] },
        "data": [{ "a": 1, "b": "x" }, { "a": 2, "b": "y" }],
        "ganymede": { "rows": 2, "shown": 2 },
    });
    let by_array = json!({
        "schema": { "fields": [{ "name": "a" }, { "name": "b", "type": "string" }] },
        "data": [[1, "x"], [2, "y"]],
        "ganymede": { "rows": 5, "shown": 2, "page": "p" },
    });
    let (names, o) = assert_table_shape(&by_object, "unit");
    let (_, a) = assert_table_shape(&by_array, "unit");
    assert_eq!(names, ["a", "b"]);
    assert_eq!(o, a);
    assert_eq!(a[1], json!({ "a": 2, "b": "y" }));
}

// 1. The run contract.

#[test]
fn run_contract_through_execute() {
    for f in fixtures() {
        let dir = tempfile::tempdir().unwrap();
        let nb = dir.path().join("run.ipynb");
        std::fs::write(&nb, notebook(f, &[f.publish_params, f.publish_result])).unwrap();
        let out = dir.path().join("out.ipynb");
        let o = run_ok(
            ganymede(&[
                "execute",
                "-q",
                "--results",
                "-p",
                "counter=2nd Ave",
                "-p",
                "days=7",
            ])
            .arg(&nb)
            .arg("-o")
            .arg(&out),
        );
        // The --results line: { path, status, results }.
        let line: Value = serde_json::from_str(stdout(&o).trim()).unwrap();
        assert_eq!(line["status"], "ok", "{}: {line}", f.kernel);
        assert!(line["path"].is_string(), "{}: {line}", f.kernel);
        assert_eq!(
            line["results"],
            json!({ "echoed": { "counter": "2nd Ave", "days": 7 }, "weekday_drop": -0.19 }),
            "{}",
            f.kernel
        );
        // And the outputs themselves, which is what the line is read from.
        let executed: Value =
            serde_json::from_str(&std::fs::read_to_string(&out).unwrap()).unwrap();
        let echoed = outputs(&executed, 0);
        assert_result_output(
            result_output(&echoed, "echoed", f.kernel),
            "echoed",
            &json!({ "counter": "2nd Ave", "days": 7 }),
            f.kernel,
        );
        let dropped = outputs(&executed, 1);
        assert_result_output(
            result_output(&dropped, "weekday_drop", f.kernel),
            "weekday_drop",
            &json!(-0.19),
            f.kernel,
        );
        // The run records its parameters in the notebook it writes.
        assert_eq!(
            executed["metadata"]["ganymede"]["params"],
            json!({ "counter": "2nd Ave", "days": 7 }),
            "{}",
            f.kernel
        );

        // Without parameters the kernel sees `{}`, not a parent's.
        let o = run_ok(
            ganymede(&["execute", "-q", "--results"])
                .env("GANYMEDE_PARAMS", r#"{"leaked":1}"#)
                .arg(&nb),
        );
        let line: Value = serde_json::from_str(stdout(&o).trim()).unwrap();
        assert_eq!(line["results"]["echoed"], json!({}), "{}", f.kernel);
    }
}

/// A `ganymede serve` and its token, stopped on drop.
struct Server {
    _child: KillOnDrop,
    base: String,
    _root: tempfile::TempDir,
    _state: tempfile::TempDir,
}

const TOKEN: &str = "secret";

fn serve() -> Server {
    let root = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    let mut child = ganymede(&["serve", "--port", "0", "--token", TOKEN])
        .arg("--root-dir")
        .arg(root.path())
        .arg("--config-dir")
        .arg(state.path())
        .arg("--notary-dir")
        .arg(state.path().join("notary"))
        .env("JUPYTER_RUNTIME_DIR", state.path().join("runtime"))
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut line = String::new();
    std::io::BufReader::new(child.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let base = line.trim().split('?').next().unwrap().to_string();
    Server {
        _child: KillOnDrop(child),
        base,
        _root: root,
        _state: state,
    }
}

#[test]
fn run_contract_through_the_run_endpoint() {
    for f in fixtures() {
        let server = serve();
        std::fs::write(
            server._root.path().join("run.ipynb"),
            notebook(f, &[f.publish_params, f.publish_result]),
        )
        .unwrap();
        let (status, body) = rt().block_on(async {
            let r = reqwest::Client::new()
                .post(format!("{}api/notebooks/run", server.base))
                .header("Authorization", format!("token {TOKEN}"))
                .json(
                    &json!({ "path": "run.ipynb", "params": { "counter": "2nd Ave", "days": 7 } }),
                )
                .send()
                .await
                .unwrap();
            (r.status().as_u16(), r.json::<Value>().await.unwrap())
        });
        assert_eq!(status, 200, "{}: {body}", f.kernel);
        // The same body as one `--results` line.
        assert_eq!(body["path"], "run.ipynb", "{}: {body}", f.kernel);
        assert_eq!(body["status"], "ok", "{}: {body}", f.kernel);
        assert_eq!(
            body["results"],
            json!({ "echoed": { "counter": "2nd Ave", "days": 7 }, "weekday_drop": -0.19 }),
            "{}",
            f.kernel
        );
    }
}

// 2. Tables.

/// The `display_data` or `execute_result` bundle of table MIME type among
/// the messages the kernel sent for a run.
fn table_output(messages: &[Message]) -> Value {
    messages
        .iter()
        .filter(|m| matches!(m.msg_type(), "display_data" | "execute_result"))
        .find_map(|m| {
            m.content["data"]
                .get(TABLE_MIME)
                .map(|_| m.content["data"].clone())
        })
        .unwrap_or_else(|| panic!("no {TABLE_MIME} output in {messages:?}"))
}

#[test]
fn a_table_is_a_dataresource_with_schema_and_data() {
    for f in fixtures() {
        rt().block_on(async {
            let k = Engine::builder()
                .quiet(true)
                .build()
                .start(f.kernel)
                .await
                .unwrap();
            let r = k.execute(f.table_small).await.unwrap();
            assert!(r.is_ok(), "{}: {:?}", f.kernel, r.error());
            let bundle = table_output(&r.messages);
            let table = &bundle[TABLE_MIME];

            let (names, rows) = assert_table_shape(table, f.kernel);
            assert_eq!(names, ["name", "n", "ok"], "{}", f.kernel);
            assert_eq!(
                rows,
                [
                    json!({ "name": "a", "n": 1, "ok": true }),
                    json!({ "name": "b", "n": 2, "ok": false }),
                    json!({ "name": "c", "n": 3, "ok": true }),
                ],
                "{}",
                f.kernel
            );
            // A whole table says so: rows is no more than shown.
            assert_eq!(table["ganymede"]["rows"], 3, "{}: {table}", f.kernel);
            assert_eq!(table["ganymede"]["shown"], 3, "{}: {table}", f.kernel);
            // Frontends that don't know the type fall back to these.
            assert!(bundle["text/plain"].is_string(), "{}: {bundle}", f.kernel);
            assert!(bundle["text/html"].is_string(), "{}: {bundle}", f.kernel);
            k.shutdown().await.unwrap();
        });
    }
}

/// Opens a comm to `target` with `data` and returns what the kernel sends
/// on it next (a `comm_msg` or `comm_close`, as `(msg_type, data)`), and
/// the comm id.
async fn open(
    k: &Kernel,
    sub: &mut tokio::sync::broadcast::Receiver<(Channel, Message)>,
    id: &str,
    data: Value,
) -> Option<(String, Value)> {
    k.comm_open(id, TABLE_TARGET, data).await.unwrap();
    next_on(sub, id).await
}

/// The next message on comm `id`: `Some((msg_type, data))`, or `None` when
/// none comes within 10 seconds.
async fn next_on(
    sub: &mut tokio::sync::broadcast::Receiver<(Channel, Message)>,
    id: &str,
) -> Option<(String, Value)> {
    tokio::time::timeout(Duration::from_secs(10), async {
        loop {
            let (ch, m) = sub.recv().await.unwrap();
            if ch == Channel::IoPub
                && matches!(m.msg_type(), "comm_msg" | "comm_close")
                && m.content["comm_id"] == id
            {
                return (m.msg_type().to_string(), m.content["data"].clone());
            }
        }
    })
    .await
    .ok()
}

/// Sends `data` on comm `id` and returns the kernel's answer.
async fn ask(
    k: &Kernel,
    sub: &mut tokio::sync::broadcast::Receiver<(Channel, Message)>,
    id: &str,
    data: Value,
) -> (String, Value) {
    let s = k.session();
    let m = s.message("comm_msg", &json!({ "comm_id": id, "data": data }));
    s.send(Channel::Shell, m).await.unwrap();
    next_on(sub, id)
        .await
        .expect("the kernel did not answer a page request")
}

#[test]
fn a_cut_table_can_be_paged_over_its_comm() {
    for f in fixtures() {
        rt().block_on(async {
            let k = Engine::builder().quiet(true).build().start(f.kernel).await.unwrap();
            let r = k.execute(f.table_paged).await.unwrap();
            assert!(r.is_ok(), "{}: {:?}", f.kernel, r.error());
            let table = table_output(&r.messages)[TABLE_MIME].clone();
            assert_eq!(table["ganymede"]["rows"], 25, "{}: {table}", f.kernel);
            assert_eq!(table["ganymede"]["shown"], 10, "{}: {table}", f.kernel);
            let (_, rows) = assert_table_shape(&table, f.kernel);
            assert_eq!(rows.len(), 10, "{}", f.kernel);
            let page = table["ganymede"]["page"]
                .as_str()
                .unwrap_or_else(|| panic!("{}: a cut table names its page id: {table}", f.kernel));

            let mut sub = k.session().subscribe();
            let comm = "00000000000000000000000000000abc";
            k.comm_open(comm, TABLE_TARGET, json!({ "id": page })).await.unwrap();

            // A page: the rows asked for, as arrays in field order.
            let (kind, reply) = ask(&k, &mut sub, comm, json!({ "request": 1, "offset": 10, "limit": 3 })).await;
            assert_eq!(kind, "comm_msg", "{}", f.kernel);
            assert_eq!(reply["request"], 1, "{}: {reply}", f.kernel);
            assert_eq!(reply["offset"], 10, "{}: {reply}", f.kernel);
            assert_eq!(reply["total"], 25, "{}: {reply}", f.kernel);
            assert_eq!(
                reply["rows"],
                json!([[10, "row10"], [11, "row11"], [12, "row12"]]),
                "{}: {reply}",
                f.kernel
            );

            // The last page is short, not an error.
            let (_, reply) = ask(&k, &mut sub, comm, json!({ "request": 2, "offset": 23, "limit": 10 })).await;
            assert_eq!(reply["rows"], json!([[23, "row23"], [24, "row24"]]), "{}: {reply}", f.kernel);
            assert_eq!(reply["total"], 25, "{}", f.kernel);

            // Sorted, descending, by a column.
            let (_, reply) = ask(
                &k,
                &mut sub,
                comm,
                json!({ "request": 3, "offset": 0, "limit": 2, "sort": { "column": "id", "descending": true } }),
            )
            .await;
            assert_eq!(reply["rows"], json!([[24, "row24"], [23, "row23"]]), "{}: {reply}", f.kernel);

            // Bad requests are answered with { request, error }, and the
            // comm stays usable.
            for (request, bad) in [
                (4, json!({ "request": 4, "offset": -1, "limit": 3 })),
                (5, json!({ "request": 5, "offset": 0, "limit": 0 })),
                (6, json!({ "request": 6, "offset": "0", "limit": 3 })),
                (7, json!({ "request": 7, "offset": 0, "limit": 3, "sort": { "column": "nope" } })),
            ] {
                let (kind, reply) = ask(&k, &mut sub, comm, bad.clone()).await;
                assert_eq!(kind, "comm_msg", "{}: {bad}", f.kernel);
                assert_eq!(reply["request"], request, "{}: {reply}", f.kernel);
                assert!(
                    reply["error"].as_str().is_some_and(|e| !e.is_empty()),
                    "{}: {bad} must get an error string: {reply}",
                    f.kernel
                );
            }
            let (_, reply) = ask(&k, &mut sub, comm, json!({ "request": 8, "offset": 0, "limit": 1 })).await;
            assert_eq!(reply["rows"], json!([[0, "row0"]]), "{}: {reply}", f.kernel);

            // A table the kernel doesn't have: { error }, then it closes
            // the comm.
            let unknown = "00000000000000000000000000000def";
            let first = open(&k, &mut sub, unknown, json!({ "id": "no-such-table" })).await;
            let (kind, data) = first.expect("no answer to a bad table id");
            assert_eq!(kind, "comm_msg", "{}", f.kernel);
            assert!(data["error"].as_str().is_some_and(|e| !e.is_empty()), "{}: {data}", f.kernel);
            let (kind, _) = next_on(&mut sub, unknown).await.expect("the comm is not closed");
            assert_eq!(kind, "comm_close", "{}", f.kernel);
            k.shutdown().await.unwrap();
        });
    }
}

// 3. The host API.

/// A directory for `ganymede execute` runs: a data dir of its own with the
/// kernelspec in it, as `kernels.rs` does, so grants are not the
/// developer's.
fn isolated_run(f: &Fixture, root: &std::path::Path) -> (std::path::PathBuf, std::path::PathBuf) {
    let data = root.join(".data");
    let spec = Engine::builder()
        .quiet(true)
        .build()
        .kernelspec(f.kernel)
        .unwrap()
        .resource_dir;
    std::fs::create_dir_all(data.join("kernels").join(f.kernel)).unwrap();
    for e in std::fs::read_dir(&spec).unwrap() {
        let e = e.unwrap();
        if e.file_type().unwrap().is_file() {
            std::fs::copy(
                e.path(),
                data.join("kernels").join(f.kernel).join(e.file_name()),
            )
            .unwrap();
        }
    }
    let config = root.join(".config");
    std::fs::create_dir_all(&config).unwrap();
    (data, config)
}

#[test]
fn the_host_comm_says_hello_and_refuses_calls_without_a_grant() {
    let with_host = fixtures().filter_map(|f| Some((f, f.host_probe?)));
    for (f, host_probe) in with_host {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        std::fs::write(root.join("main.ipynb"), notebook(f, &[host_probe])).unwrap();
        std::fs::write(root.join("other.ipynb"), notebook(f, &["1 + 1"])).unwrap();
        let (data, config) = isolated_run(f, root);
        let mut cmd = ganymede(&["execute", "main.ipynb", "--output", "-"]);
        cmd.current_dir(root)
            .env("JUPYTER_CONFIG_DIR", &config)
            .env("GANYMEDE_CONFIG_DIR", root.join(".ganymede"))
            .env("JUPYTER_DATA_DIR", &data);
        let out = run_ok(cmd);
        let nb: Value = serde_json::from_slice(&out.stdout).unwrap();
        let text: String = outputs(&nb, 0)
            .iter()
            .filter_map(|o| {
                o["text"]
                    .as_str()
                    .map(str::to_string)
                    .or_else(|| o["text"][0].as_str().map(str::to_string))
            })
            .collect();
        let line = text
            .lines()
            .find_map(|l| l.strip_prefix("HOST "))
            .unwrap_or_else(|| panic!("{}: no host report in {nb}", f.kernel));
        let hello: Value = serde_json::from_str(line).unwrap();

        // The hello: protocol 1, who answers, which notebook, what it may call.
        assert_eq!(hello["protocol"], 1, "{}: {hello}", f.kernel);
        assert!(
            hello["server"].as_str().is_some_and(|s| !s.is_empty()),
            "{}: {hello}",
            f.kernel
        );
        assert_eq!(hello["notebook"], "main.ipynb", "{}: {hello}", f.kernel);
        let methods: Vec<&str> = hello["methods"]
            .as_array()
            .unwrap()
            .iter()
            .map(|m| m.as_str().unwrap())
            .collect();
        for read in [
            "notebooks.list",
            "notebooks.read",
            "notebooks.search",
            "notebooks.results",
        ] {
            assert!(
                methods.contains(&read),
                "{}: hello lacks {read}: {hello}",
                f.kernel
            );
        }
        // A method the hello offers works, so the refusal below can only
        // come from the missing grant.
        assert_eq!(hello["list"], "ok", "{}: {hello}", f.kernel);
        // Nothing grants a run, so it isn't offered, and calling it is refused.
        assert!(!methods.contains(&"notebooks.run"), "{}: {hello}", f.kernel);
        assert_eq!(hello["run"], "denied", "{}: {hello}", f.kernel);
    }
}
