//! Every subcommand, end to end through the binary, with nothing installed:
//! the built-in `fake` kernel, temporary data dirs, and the server on a
//! free port. Real kernels are covered in `kernels.rs` and `parity.rs`.

mod common;

use common::*;
use std::io::{BufRead, Write};
use std::process::Stdio;

const FAKE_SPEC: &str = r#"{"argv":["true","{connection_file}"],"display_name":"Spec Test","language":"none","metadata":{"capabilities":{"jit":false}}}"#;

#[test]
fn kernelspec_install_list_remove() {
    let data = tempfile::tempdir().unwrap();
    let src = tempfile::tempdir().unwrap();
    let spec = src.path().join("Spec-Test");
    std::fs::create_dir(&spec).unwrap();
    std::fs::write(spec.join("kernel.json"), FAKE_SPEC).unwrap();
    let env = |c: &mut std::process::Command| {
        c.env("JUPYTER_DATA_DIR", data.path())
            .env("JUPYTER_PATH", "")
            .env_remove("XDG_DATA_HOME");
    };

    let mut c = ganymede(&["kernelspec", "install"]);
    c.arg(&spec);
    env(&mut c);
    let out = run_ok(c);
    assert!(stdout(&out).trim().ends_with("kernels/spec-test"));

    let mut c = ganymede(&["kernelspec", "list", "--json"]);
    env(&mut c);
    let v: serde_json::Value = serde_json::from_slice(&run_ok(c).stdout).unwrap();
    let s = &v["kernelspecs"]["spec-test"];
    assert_eq!(s["spec"]["display_name"], "Spec Test");
    assert_eq!(s["spec"]["metadata"]["capabilities"]["jit"], false);
    assert!(s["resource_dir"].as_str().unwrap().ends_with("spec-test"));

    let mut c = ganymede(&["kernelspec", "list"]);
    env(&mut c);
    assert!(stdout(&run_ok(c)).contains("spec-test  Spec Test"));

    let mut c = ganymede(&["kernelspec", "install"]);
    c.arg(&spec);
    env(&mut c);
    assert!(
        !c.output().unwrap().status.success(),
        "exists without --replace"
    );

    let mut c = ganymede(&["kernelspec", "remove", "SPEC-TEST"]);
    env(&mut c);
    run_ok(c);
    let mut c = ganymede(&["kernelspec", "list", "--json"]);
    env(&mut c);
    let v: serde_json::Value = serde_json::from_slice(&run_ok(c).stdout).unwrap();
    assert!(v["kernelspecs"].get("spec-test").is_none());

    let mut c = ganymede(&["kernelspec", "paths"]);
    env(&mut c);
    let paths = stdout(&run_ok(c));
    assert!(paths
        .lines()
        .next()
        .unwrap()
        .starts_with(data.path().to_str().unwrap()));
}

#[test]
fn run_from_args_files_and_stdin() {
    let out = run_ok(ganymede(&["run", "-k", "fake", "one", "two"]));
    assert_eq!(stdout(&out), "echo: one\nONE\necho: two\nTWO\n");

    let dir = tempfile::tempdir().unwrap();
    let f = dir.path().join("cell.txt");
    std::fs::write(&f, "from file").unwrap();
    let out = run_ok(ganymede(&["run", "-k", "fake", "-f"]).arg(&f));
    assert_eq!(stdout(&out), "echo: from file\nFROM FILE\n");

    let mut child = ganymede(&["run", "-k", "fake"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(b"piped").unwrap();
    let out = child.wait_with_output().unwrap();
    assert_eq!(stdout(&out), "echo: piped\nPIPED\n");
}

#[test]
fn run_exit_status_keep_going_and_json() {
    let out = ganymede(&["run", "-k", "fake", "raise", "after"])
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(stdout(&out), "");
    assert!(stderr(&out).contains("FakeError"));

    let out = ganymede(&["run", "-k", "fake", "--keep-going", "raise", "after"])
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(1));
    assert_eq!(stdout(&out), "echo: after\nAFTER\n");

    let out = ganymede(&["run", "-k", "fake", "--json", "a", "raise"])
        .output()
        .unwrap();
    let lines: Vec<serde_json::Value> = stdout(&out)
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    assert_eq!(lines.len(), 2);
    assert_eq!(lines[0]["status"], "ok");
    assert_eq!(lines[0]["execution_count"], 1);
    assert_eq!(lines[0]["outputs"][1]["output_type"], "execute_result");
    assert_eq!(lines[1]["status"], "error");
    assert_eq!(lines[1]["ename"], "FakeError");
}

#[test]
fn run_interrupt() {
    let out = ganymede(&[
        "run",
        "-k",
        "fake",
        "--interrupt-after-ms",
        "200",
        "sleep 5000",
    ])
    .output()
    .unwrap();
    assert_eq!(out.status.code(), Some(1));
    assert!(
        stderr(&out).contains("KeyboardInterrupt"),
        "{}",
        stderr(&out)
    );
}

#[cfg(unix)]
#[test]
fn run_stops_on_sigterm_and_sighup() {
    for (sig, code) in [(15, 143), (1, 129)] {
        let mut child = ganymede(&["run", "-k", "fake", "sleep 30000"])
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        std::thread::sleep(std::time::Duration::from_millis(500));
        unsafe {
            kill(child.id() as i32, sig);
        }
        let start = std::time::Instant::now();
        let status = child.wait().unwrap();
        assert_eq!(status.code(), Some(code), "signal {sig}");
        assert!(start.elapsed() < std::time::Duration::from_secs(10));
    }
}

#[cfg(unix)]
#[test]
fn second_ctrl_c_stops_a_cell_that_ignores_interrupts() {
    let child = ganymede(&["run", "-k", "fake", "hang 30000"])
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    std::thread::sleep(std::time::Duration::from_millis(500));
    let start = std::time::Instant::now();
    for _ in 0..2 {
        unsafe {
            kill(child.id() as i32, 2);
        }
        std::thread::sleep(std::time::Duration::from_millis(300));
    }
    let out = child.wait_with_output().unwrap();
    assert_eq!(out.status.code(), Some(130), "{}", stderr(&out));
    assert!(start.elapsed() < std::time::Duration::from_secs(10));
    assert!(stderr(&out).contains("Ctrl-C again to stop"));
}

#[test]
fn existing_searches_the_runtime_dir_and_errors_print_once() {
    let rt = tempfile::tempdir().unwrap();
    let out = ganymede(&["run", "--existing", "kernel-nosuch.json", "x"])
        .env("JUPYTER_RUNTIME_DIR", rt.path())
        .current_dir(rt.path().parent().unwrap())
        .output()
        .unwrap();
    assert!(!out.status.success());
    let err = stderr(&out);
    assert!(err.contains("here or in"), "{err}");
    assert!(err.contains(&rt.path().display().to_string()), "{err}");

    let out = ganymede(&["execute", "-k", "fake", "nosuch.ipynb"])
        .current_dir(rt.path())
        .output()
        .unwrap();
    let err = stderr(&out);
    assert_eq!(err.matches("(os error 2)").count(), 1, "{err}");
}

#[test]
fn verbose_reports_kernel_and_status() {
    let out = run_ok(ganymede(&["run", "-v", "-k", "fake", "x"]));
    let err = stderr(&out);
    assert!(err.contains("kernel: fake"), "{err}");
    assert!(err.contains("[1] ok"), "{err}");
}

#[test]
fn console_piped() {
    let mut child = ganymede(&["console", "-k", "fake"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child
        .stdin
        .take()
        .unwrap()
        .write_all(b"first\n\nsecond \\\ncontinued\n")
        .unwrap();
    let out = child.wait_with_output().unwrap();
    assert!(out.status.success(), "{}", stderr(&out));
    assert_eq!(
        stdout(&out),
        "echo: first\nFIRST\necho: second \\\ncontinued\nSECOND \\\nCONTINUED\n"
    );
}

fn fake_notebook(dir: &std::path::Path) -> std::path::PathBuf {
    let p = dir.join("nb.ipynb");
    std::fs::write(
        &p,
        r##"{"nbformat":4,"nbformat_minor":5,"metadata":{"kernelspec":{"name":"fake","display_name":"Fake","language":"fake"}},"cells":[
 {"cell_type":"markdown","id":"m","metadata":{},"source":"# hi"},
 {"cell_type":"code","id":"a","metadata":{"collapsed":false},"source":"one","outputs":[],"execution_count":null},
 {"cell_type":"code","id":"b","metadata":{"tags":["raises-exception"]},"source":"raise","outputs":[],"execution_count":null},
 {"cell_type":"code","id":"c","metadata":{},"source":"two","outputs":[],"execution_count":null}
]}"##,
    )
    .unwrap();
    p
}

#[test]
fn execute_outputs_inplace_stdout_and_failures() {
    let dir = tempfile::tempdir().unwrap();
    let nb = fake_notebook(dir.path());
    let before = std::fs::read_to_string(&nb).unwrap();

    // No destination: checks that it runs, writes nothing.
    run_ok(ganymede(&["execute"]).arg(&nb));
    assert_eq!(std::fs::read_to_string(&nb).unwrap(), before);

    // To stdout.
    let out = run_ok(ganymede(&["execute", "-o", "-"]).arg(&nb));
    let v: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(v["metadata"]["language_info"]["name"], "fake");
    assert_eq!(v["cells"][1]["execution_count"], 1);
    assert_eq!(v["cells"][2]["outputs"][0]["output_type"], "error");
    assert_eq!(v["cells"][3]["execution_count"], 3);
    assert!(v["cells"][3]["metadata"]["execution"]["iopub.status.idle"].is_string());

    // {notebook_name} and --no-timing.
    let out_tpl = dir.path().join("{notebook_name}-out.ipynb");
    run_ok(ganymede(&["execute", "--no-timing", "-o", out_tpl.to_str().unwrap()]).arg(&nb));
    let v: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(dir.path().join("nb-out.ipynb")).unwrap())
            .unwrap();
    assert!(v["cells"][1]["metadata"].get("execution").is_none());

    // Two notebooks of one name would save to one file: refused up front.
    let (a, b) = (dir.path().join("a"), dir.path().join("b"));
    for d in [&a, &b] {
        std::fs::create_dir(d).unwrap();
        std::fs::copy(&nb, d.join("nb.ipynb")).unwrap();
    }
    std::fs::remove_file(dir.path().join("nb-out.ipynb")).unwrap();
    let out = ganymede(&["execute", "-o", out_tpl.to_str().unwrap()])
        .arg(a.join("nb.ipynb"))
        .arg(b.join("nb.ipynb"))
        .output()
        .unwrap();
    assert!(!out.status.success());
    assert!(
        stderr(&out).contains("would both be saved to"),
        "{}",
        stderr(&out)
    );
    assert!(!dir.path().join("nb-out.ipynb").exists());

    // In place, then cleared again.
    run_ok(ganymede(&["execute", "--inplace"]).arg(&nb));
    let v: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&nb).unwrap()).unwrap();
    assert_eq!(
        v["cells"][1]["outputs"][1]["data"]["text/plain"],
        serde_json::json!(["ONE"])
    );
    run_ok(ganymede(&["nb", "clear"]).arg(&nb));
    let v: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&nb).unwrap()).unwrap();
    assert_eq!(v["cells"][1]["outputs"], serde_json::json!([]));
    assert!(v["cells"][1]["execution_count"].is_null());
    assert!(v["cells"][1]["metadata"].get("collapsed").is_none());

    // --force-raise-errors overrides the tag: fails, saves nothing.
    let failed = dir.path().join("failed.ipynb");
    let out = ganymede(&["execute", "--force-raise-errors", "-o"])
        .arg(&failed)
        .arg(&nb)
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(1));
    assert!(stderr(&out).contains("FakeError"), "{}", stderr(&out));
    assert!(
        !failed.exists(),
        "a failed run is not saved, as with nbclient"
    );
}

#[test]
fn execute_needs_a_kernel_name() {
    let dir = tempfile::tempdir().unwrap();
    let nb = dir.path().join("bare.ipynb");
    std::fs::write(
        &nb,
        r#"{"nbformat":4,"nbformat_minor":5,"metadata":{},"cells":[]}"#,
    )
    .unwrap();
    let out = ganymede(&["execute"]).arg(&nb).output().unwrap();
    assert!(!out.status.success());
    assert!(stderr(&out).contains("--kernel"), "{}", stderr(&out));
    run_ok(ganymede(&["execute", "-k", "fake"]).arg(&nb));
}

#[test]
fn execute_params_are_recorded_and_results_printed() {
    // The fake kernel can't read its environment; the real kernels check
    // that the parameters arrive (tests/kernels.rs).
    let dir = tempfile::tempdir().unwrap();
    let nb = dir.path().join("p.ipynb");
    std::fs::write(
        &nb,
        r#"{"nbformat":4,"nbformat_minor":5,"metadata":{"ganymede":{"agent":"x"}},"cells":[
 {"cell_type":"code","id":"a","metadata":{},"source":"one","outputs":[],"execution_count":null}]}"#,
    )
    .unwrap();
    let file = dir.path().join("params.json");
    std::fs::write(&file, r#"{"days": 30, "counter": "Fremont"}"#).unwrap();
    let out_nb = dir.path().join("out.ipynb");
    let out = run_ok(
        ganymede(&[
            "execute",
            "-k",
            "fake",
            "--results",
            "-p",
            "counter=2nd Ave",
        ])
        .args(["-p", "tags=[1,\"a\"]", "-p", "empty=", "--params-file"])
        .arg(&file)
        .arg("-o")
        .arg(&out_nb)
        .arg(&nb),
    );
    let line: serde_json::Value = serde_json::from_str(stdout(&out).trim()).unwrap();
    assert_eq!(
        line,
        serde_json::json!({ "path": nb.to_string_lossy(), "status": "ok", "results": {} })
    );
    let saved: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&out_nb).unwrap()).unwrap();
    assert_eq!(
        saved["metadata"]["ganymede"],
        serde_json::json!({
            "agent": "x",
            "params": { "days": 30, "counter": "2nd Ave", "tags": [1, "a"], "empty": "" },
        })
    );

    // A later run without parameters drops the earlier run's.
    run_ok(ganymede(&["execute", "-k", "fake", "--inplace"]).arg(&out_nb));
    let saved: serde_json::Value =
        serde_json::from_str(&std::fs::read_to_string(&out_nb).unwrap()).unwrap();
    assert_eq!(
        saved["metadata"]["ganymede"],
        serde_json::json!({ "agent": "x" })
    );

    // A run whose notebook can't be written still gets a line.
    let out = ganymede(&["execute", "-k", "fake", "--results", "-o"])
        .arg(dir.path().join("no/such/dir/out.ipynb"))
        .arg(&nb)
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(1), "{}", stderr(&out));
    let line: serde_json::Value = serde_json::from_str(stdout(&out).trim()).unwrap();
    assert_eq!(line["status"], "error");

    // A notebook that can't be read still gets a line.
    let missing = dir.path().join("missing.ipynb");
    let out = ganymede(&["execute", "-k", "fake", "--results"])
        .arg(&missing)
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(1));
    let line: serde_json::Value = serde_json::from_str(stdout(&out).trim()).unwrap();
    assert_eq!(line["status"], "error");
    assert_eq!(line["results"], serde_json::json!({}));
}

#[test]
fn execute_results_come_only_from_cells_the_run_executed() {
    // Saved results from an earlier run: in a cell that runs again (its
    // outputs are replaced), one skipped by tag, and one after a failure.
    let dir = tempfile::tempdir().unwrap();
    let nb = dir.path().join("stale.ipynb");
    let saved = |name: &str| {
        serde_json::json!([{ "output_type": "display_data", "metadata": {},
            "data": { "application/vnd.ganymede.result+json": { "name": name, "value": 1 } } }])
    };
    let cell = |id: &str, source: &str, tags: serde_json::Value, name: &str| {
        serde_json::json!({ "cell_type": "code", "id": id, "metadata": { "tags": tags },
            "source": source, "execution_count": 1, "outputs": saved(name) })
    };
    let doc = |failing: bool| {
        serde_json::json!({
            "nbformat": 4, "nbformat_minor": 5, "metadata": {},
            "cells": [
                cell("a", "one", serde_json::json!([]), "reran"),
                cell("b", "two", serde_json::json!(["skip-execution"]), "skipped"),
                cell("c", if failing { "raise" } else { "two" }, serde_json::json!([]), "failing"),
                cell("d", "two", serde_json::json!([]), "after"),
            ],
        })
    };
    for (failing, code) in [(false, 0), (true, 1)] {
        std::fs::write(&nb, doc(failing).to_string()).unwrap();
        let out = ganymede(&["execute", "-k", "fake", "--results"])
            .arg(&nb)
            .output()
            .unwrap();
        assert_eq!(out.status.code(), Some(code), "{}", stderr(&out));
        let line: serde_json::Value = serde_json::from_str(stdout(&out).trim()).unwrap();
        assert_eq!(line["results"], serde_json::json!({}), "failing: {failing}");
    }
}

#[test]
fn execute_param_mistakes_are_reported_before_running() {
    let dir = tempfile::tempdir().unwrap();
    let nb = fake_notebook(dir.path());
    let not_object = dir.path().join("list.json");
    std::fs::write(&not_object, "[1]").unwrap();
    let big = format!("big={}", "x".repeat(40 * 1024));
    let cases: Vec<(Vec<&std::ffi::OsStr>, &str, i32)> = vec![
        (
            vec!["-p".as_ref(), "novalue".as_ref()],
            "expected NAME=VALUE",
            2,
        ),
        (vec!["-p".as_ref(), "=x".as_ref()], "expected NAME=VALUE", 2),
        (
            vec!["--results".as_ref(), "-o".as_ref(), "-".as_ref()],
            "both write to stdout",
            2,
        ),
        (
            vec!["--params-file".as_ref(), not_object.as_os_str()],
            "must hold a JSON object",
            1,
        ),
        (vec!["-p".as_ref(), big.as_ref()], "limit", 1),
    ];
    for (args, says, code) in cases {
        let out = ganymede(&["execute"])
            .args(&args)
            .arg(&nb)
            .output()
            .unwrap();
        assert_eq!(out.status.code(), Some(code), "{args:?}: {}", stderr(&out));
        assert!(stderr(&out).contains(says), "{args:?}: {}", stderr(&out));
        assert!(
            !stderr(&out).contains("executing"),
            "{args:?} ran: {}",
            stderr(&out)
        );
    }
}

/// A notebook whose cells publish `m` (1.9) and `z` (-9.9e-17), and then
/// whatever `last` is, on the fake kernel.
fn results_notebook(dir: &std::path::Path, last: &str) -> std::path::PathBuf {
    let cell = |id: &str, source: &str| {
        serde_json::json!({ "cell_type": "code", "id": id, "metadata": {},
            "source": source, "outputs": [], "execution_count": null })
    };
    let nb = dir.join("r.ipynb");
    std::fs::write(
        &nb,
        serde_json::json!({
            "nbformat": 4, "nbformat_minor": 5, "metadata": {},
            "cells": [
                cell("a", "result m 1.9"),
                cell("b", "result z -9.9e-17"),
                cell("c", last),
            ],
        })
        .to_string(),
    )
    .unwrap();
    nb
}

#[test]
fn execute_expect_checks_results_and_sets_the_exit_status() {
    let dir = tempfile::tempdir().unwrap();
    let nb = results_notebook(dir.path(), "one");
    let expect = dir.path().join("expect.json");
    let line_of = |out: &std::process::Output| -> serde_json::Value {
        serde_json::from_str(stdout(out).trim()).unwrap()
    };

    // Pass: within tolerance, float noise caught by the global abs; the
    // checks come without --results, and a result not listed is reported.
    std::fs::write(
        &expect,
        r#"{"tolerance": {"abs": 1e-12}, "results": {"m": {"value": 1.90000001, "rel": 1e-6}, "z": 0}}"#,
    )
    .unwrap();
    let out = run_ok(
        ganymede(&["execute", "-k", "fake", "--expect"])
            .arg(&expect)
            .arg(&nb),
    );
    let line = line_of(&out);
    assert_eq!(line["status"], "ok");
    assert_eq!(line["checks"]["passed"], true, "{line}");
    assert_eq!(line["checks"]["results"]["m"]["pass"], true);
    assert_eq!(line["checks"]["unlisted"], serde_json::json!([]));

    // Fail: a value off, a key never produced. Exit 1, though the run
    // itself succeeded.
    std::fs::write(&expect, r#"{"results": {"m": 2.0, "z": 0, "gone": 1}}"#).unwrap();
    let out = ganymede(&["execute", "-k", "fake", "--results", "--expect"])
        .arg(&expect)
        .arg(&nb)
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(1), "{}", stderr(&out));
    let line = line_of(&out);
    assert_eq!(line["status"], "ok");
    assert_eq!(line["checks"]["passed"], false);
    assert_eq!(line["checks"]["results"]["m"]["reason"], "differs");
    assert_eq!(line["checks"]["results"]["z"]["reason"], "differs");
    assert_eq!(line["checks"]["results"]["gone"]["reason"], "missing");

    // A run that errors still checks what it produced.
    let failing = results_notebook(dir.path(), "raise");
    std::fs::write(&expect, r#"{"results": {"m": 1.9, "later": 1}}"#).unwrap();
    let out = ganymede(&["execute", "-k", "fake", "--expect"])
        .arg(&expect)
        .arg(&failing)
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(1), "{}", stderr(&out));
    let line = line_of(&out);
    assert_eq!(line["status"], "error");
    assert_eq!(line["checks"]["results"]["m"]["pass"], true);
    assert_eq!(line["checks"]["results"]["later"]["reason"], "missing");
}

#[test]
fn execute_expect_reports_every_key_missing_when_the_run_never_starts() {
    let dir = tempfile::tempdir().unwrap();
    let expect = dir.path().join("expect.json");
    std::fs::write(&expect, r#"{"results": {"m": 1.9, "z": 0}}"#).unwrap();
    let nb = results_notebook(dir.path(), "one");
    let gone = dir.path().join("gone.ipynb");
    let cases: Vec<(&str, Vec<&std::ffi::OsStr>)> = vec![
        // The notebook can't be read.
        ("fake", vec![gone.as_os_str()]),
        // The kernel is unknown.
        ("no-such-kernel", vec![nb.as_os_str()]),
    ];
    for (kernel, notebooks) in cases {
        let out = ganymede(&["execute", "-k", kernel, "--expect"])
            .arg(&expect)
            .args(&notebooks)
            .output()
            .unwrap();
        assert_eq!(out.status.code(), Some(1), "{kernel}: {}", stderr(&out));
        let line: serde_json::Value = serde_json::from_str(stdout(&out).trim())
            .unwrap_or_else(|e| panic!("{kernel}: no results line ({e}): {}", stdout(&out)));
        assert_eq!(line["status"], "error", "{kernel}: {line}");
        assert_eq!(line["checks"]["passed"], false, "{kernel}: {line}");
        for key in ["m", "z"] {
            assert_eq!(
                line["checks"]["results"][key]["reason"], "missing",
                "{kernel}: {key}: {line}"
            );
            assert_eq!(line["checks"]["results"][key]["pass"], false);
        }
    }
}

#[test]
fn execute_expect_mistakes_are_usage_errors_before_running() {
    let dir = tempfile::tempdir().unwrap();
    let nb = fake_notebook(dir.path());
    let write = |name: &str, text: &str| {
        let p = dir.path().join(name);
        std::fs::write(&p, text).unwrap();
        p
    };
    let good = write("good.json", r#"{"results": {}}"#);
    let bad_json = write("bad.json", "{");
    let no_results = write("none.json", r#"{"tolerance": {"abs": 1}}"#);
    let typo = write("typo.json", r#"{"result": {}}"#);
    let missing = dir.path().join("missing.json");
    let second = dir.path().join("second.ipynb");
    std::fs::copy(&nb, &second).unwrap();
    let cases: Vec<(&std::path::Path, Vec<&std::path::Path>, &str)> = vec![
        (&missing, vec![&nb], "--expect"),
        (&bad_json, vec![&nb], "not JSON"),
        (&no_results, vec![&nb], "\"results\" is required"),
        (&typo, vec![&nb], "unknown key"),
        (&good, vec![&nb, &second], "--expect takes one notebook"),
    ];
    for (file, notebooks, says) in cases {
        let out = ganymede(&["execute", "-k", "fake", "--expect"])
            .arg(file)
            .args(&notebooks)
            .output()
            .unwrap();
        assert_eq!(out.status.code(), Some(2), "{says}: {}", stderr(&out));
        assert!(stderr(&out).contains(says), "{says}: {}", stderr(&out));
        assert!(!stderr(&out).contains("executing"), "{}", stderr(&out));
        assert_eq!(stdout(&out), "");
    }
    // --expect prints on stdout, so it can't share it with `-o -`.
    let out = ganymede(&["execute", "-k", "fake", "-o", "-", "--expect"])
        .arg(&good)
        .arg(&nb)
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(2), "{}", stderr(&out));
    assert!(stderr(&out).contains("both write to stdout"));
}

/// A notebook on the fake kernel whose cells run each of `sources`.
fn cells_notebook(dir: &std::path::Path, name: &str, sources: &[&str]) -> std::path::PathBuf {
    let cells: Vec<_> = sources
        .iter()
        .enumerate()
        .map(|(i, source)| {
            serde_json::json!({ "cell_type": "code", "id": format!("c{i}"), "metadata": {},
                "source": source, "outputs": [], "execution_count": null })
        })
        .collect();
    let nb = dir.join(name);
    std::fs::write(
        &nb,
        serde_json::json!({
            "nbformat": 4, "nbformat_minor": 5,
            "metadata": {"kernelspec": {"name": "fake", "display_name": "Fake", "language": "fake"}},
            "cells": cells,
        })
        .to_string(),
    )
    .unwrap();
    nb
}

fn json_line(out: &std::process::Output) -> serde_json::Value {
    serde_json::from_str(stdout(out).trim())
        .unwrap_or_else(|e| panic!("no results line ({e}): {}", stdout(out)))
}

#[test]
fn execute_expect_from_a_notebook_runs_it_and_compares_without_saving_it() {
    let dir = tempfile::tempdir().unwrap();
    let reference = cells_notebook(dir.path(), "ref.ipynb", &["result m 1.9", "result z 0.5"]);
    let before = std::fs::read(&reference).unwrap();
    let same = cells_notebook(
        dir.path(),
        "same.ipynb",
        &["result m 1.9", "result z 0.5", "result extra 7"],
    );
    let near = cells_notebook(
        dir.path(),
        "near.ipynb",
        &["result m 1.9000001", "result z 0.5"],
    );
    let off = cells_notebook(dir.path(), "off.ipynb", &["result m 2.5", "result z 0.5"]);
    let lacking = cells_notebook(dir.path(), "lacking.ipynb", &["result m 1.9"]);
    let run = |nb: &std::path::Path, extra: &[&str]| {
        ganymede(&["execute", "-k", "fake", "--expect-from"])
            .arg(&reference)
            .args(extra)
            .arg(nb)
            .output()
            .unwrap()
    };

    // Pass: implies --results, the line gains checks, results the target
    // has beyond the reference are ignored. --inplace saves the target
    // only.
    let out = run(&same, &["--inplace"]);
    assert_eq!(out.status.code(), Some(0), "{}", stderr(&out));
    let line = json_line(&out);
    assert_eq!(line["checks"]["passed"], true, "{line}");
    assert_eq!(line["checks"]["results"]["m"]["expected"], 1.9);
    assert_eq!(line["checks"]["unlisted"], serde_json::json!(["extra"]));
    assert!(std::fs::read_to_string(&same)
        .unwrap()
        .contains("execution_count\": 1"));
    assert_eq!(std::fs::read(&reference).unwrap(), before);

    // Fail: exit 1, the run itself is still ok.
    let out = run(&off, &[]);
    assert_eq!(out.status.code(), Some(1), "{}", stderr(&out));
    let line = json_line(&out);
    assert_eq!(line["status"], "ok");
    assert_eq!(line["checks"]["results"]["m"]["reason"], "differs");
    assert_eq!(line["checks"]["results"]["z"]["pass"], true);

    // A result the reference has and the target lacks fails.
    let out = run(&lacking, &[]);
    assert_eq!(out.status.code(), Some(1), "{}", stderr(&out));
    assert_eq!(
        json_line(&out)["checks"]["results"]["z"]["reason"],
        "missing"
    );

    // A near value fails exactly and passes within the tolerance.
    let out = run(&near, &[]);
    assert_eq!(out.status.code(), Some(1), "{}", stderr(&out));
    for tol in ["rel=1e-6", "abs=1e-3", "abs=1e-9,rel=1e-6"] {
        let out = run(&near, &["--tolerance", tol]);
        assert_eq!(out.status.code(), Some(0), "{tol}: {}", stderr(&out));
    }
    let out = run(&near, &["--tolerance", "rel=1e-12"]);
    assert_eq!(out.status.code(), Some(1), "{}", stderr(&out));
    assert_eq!(std::fs::read(&reference).unwrap(), before);
}

#[test]
fn execute_expect_from_a_failing_reference_does_not_run_the_target() {
    let dir = tempfile::tempdir().unwrap();
    let target = cells_notebook(dir.path(), "target.ipynb", &["result m 1.9"]);
    let target_before = std::fs::read(&target).unwrap();
    let cases = [
        (
            "errors",
            cells_notebook(dir.path(), "err.ipynb", &["result m 1.9", "raise"]),
        ),
        (
            "no results",
            cells_notebook(dir.path(), "none.ipynb", &["one"]),
        ),
        ("unreadable", dir.path().join("gone.ipynb")),
    ];
    for (what, reference) in cases {
        let out = ganymede(&["execute", "-k", "fake", "--inplace", "--expect-from"])
            .arg(&reference)
            .arg(&target)
            .output()
            .unwrap();
        // The existing status of a failed run.
        assert_eq!(out.status.code(), Some(1), "{what}: {}", stderr(&out));
        let err = stderr(&out);
        assert!(
            err.contains("reference") && err.contains(&reference.display().to_string()),
            "{what}: {err}"
        );
        assert!(
            !err.contains(&format!("executing {}", target.display())),
            "{what} ran the target: {err}"
        );
        assert_eq!(std::fs::read(&target).unwrap(), target_before, "{what}");
        let line = json_line(&out);
        assert_eq!(line["status"], "error", "{what}: {line}");
        assert!(line.get("checks").is_none(), "{what}: {line}");
        if what == "errors" {
            // The failed cell's traceback is shown, as for a failing target.
            assert!(
                err.lines().any(|l| l == "FakeError: raised"),
                "{what}: {err}"
            );
        }
    }
}

#[test]
fn execute_expect_from_the_allow_error_flags_do_not_apply_to_the_reference() {
    let dir = tempfile::tempdir().unwrap();
    // The reference's failed cell never computed `m`; with the target's
    // `--allow-errors` that must not make the check pass.
    let reference = cells_notebook(dir.path(), "ref.ipynb", &["raise", "result z 1"]);
    let target = cells_notebook(dir.path(), "target.ipynb", &["result m 999", "result z 1"]);
    let target_before = std::fs::read(&target).unwrap();
    for flags in [
        &["--allow-errors"][..],
        &["--allow-error-name", "ValueError"],
    ] {
        let out = ganymede(&["execute", "-k", "fake", "--inplace"])
            .args(flags)
            .arg("--expect-from")
            .arg(&reference)
            .arg(&target)
            .output()
            .unwrap();
        let err = stderr(&out);
        assert_eq!(out.status.code(), Some(1), "{flags:?}: {err}");
        assert!(err.contains("reference"), "{flags:?}: {err}");
        assert!(
            !err.contains(&format!("executing {}", target.display())),
            "{flags:?} ran the target: {err}"
        );
        assert_eq!(std::fs::read(&target).unwrap(), target_before, "{flags:?}");
        assert_eq!(json_line(&out)["status"], "error", "{flags:?}");
    }
}

/// A notebook with each cell's source, tags and saved outputs as given.
fn custom_notebook(
    dir: &std::path::Path,
    name: &str,
    kernelspec: Option<&str>,
    cells: serde_json::Value,
) -> std::path::PathBuf {
    let mut metadata = serde_json::json!({});
    if let Some(k) = kernelspec {
        metadata["kernelspec"] =
            serde_json::json!({"name": k, "display_name": k, "language": "fake"});
    }
    let nb = dir.join(name);
    std::fs::write(
        &nb,
        serde_json::json!({"nbformat": 4, "nbformat_minor": 5, "metadata": metadata, "cells": cells})
            .to_string(),
    )
    .unwrap();
    nb
}

#[test]
fn execute_expect_from_ignores_stale_outputs_of_cells_the_reference_did_not_run() {
    let dir = tempfile::tempdir().unwrap();
    // The second cell is skipped by tag but still holds a `result` an
    // earlier run saved: it is not this run's, so not an expected value.
    let stale = serde_json::json!([{
        "output_type": "display_data", "metadata": {},
        "data": {"application/vnd.ganymede.result+json": {"name": "z", "value": 999}}
    }]);
    let reference = custom_notebook(
        dir.path(),
        "ref.ipynb",
        Some("fake"),
        serde_json::json!([
            {"cell_type": "code", "id": "a", "metadata": {}, "source": "result m 1.9",
             "outputs": [], "execution_count": null},
            {"cell_type": "code", "id": "b", "metadata": {"tags": ["skip-me"]}, "source": "result z 5",
             "outputs": stale, "execution_count": 3},
        ]),
    );
    let target = cells_notebook(dir.path(), "target.ipynb", &["result m 1.9"]);
    let out = ganymede(&[
        "execute",
        "-k",
        "fake",
        "--skip-tag",
        "skip-me",
        "--expect-from",
    ])
    .arg(&reference)
    .arg(&target)
    .output()
    .unwrap();
    assert_eq!(out.status.code(), Some(0), "{}", stderr(&out));
    let line = json_line(&out);
    assert_eq!(line["checks"]["passed"], true, "{line}");
    assert!(
        line["checks"]["results"].get("z").is_none(),
        "stale result expected: {line}"
    );
}

#[test]
fn execute_expect_from_the_reference_runs_on_its_own_kernelspec_not_kernel() {
    let dir = tempfile::tempdir().unwrap();
    let cell = serde_json::json!([{"cell_type": "code", "id": "a", "metadata": {},
        "source": "result m 1", "outputs": [], "execution_count": null}]);
    let target = cells_notebook(dir.path(), "target.ipynb", &["result m 1"]);
    // `-k fake` is the target's: a reference naming another kernel starts
    // that one (and fails here, there is none), it does not borrow `-k`.
    let other = custom_notebook(
        dir.path(),
        "other.ipynb",
        Some("no-such-kernel"),
        cell.clone(),
    );
    let out = ganymede(&["execute", "-k", "fake", "--expect-from"])
        .arg(&other)
        .arg(&target)
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(1), "{}", stderr(&out));
    let err = stderr(&out);
    assert!(
        err.contains("reference") && err.contains("no-such-kernel"),
        "{err}"
    );
    assert!(
        !err.contains(&format!("executing {}", target.display())),
        "{err}"
    );
    assert_eq!(json_line(&out)["status"], "error");

    // A reference without a kernelspec fails even with `-k`.
    let bare = custom_notebook(dir.path(), "bare.ipynb", None, cell);
    let out = ganymede(&["execute", "-k", "fake", "--expect-from"])
        .arg(&bare)
        .arg(&target)
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(1), "{}", stderr(&out));
    let err = stderr(&out);
    assert!(
        err.contains("reference")
            && err.contains("bare.ipynb")
            && err.contains("no metadata.kernelspec.name"),
        "{err}"
    );
    assert_eq!(json_line(&out)["status"], "error");
}

#[test]
fn execute_expect_from_verbose_labels_the_reference_run() {
    let dir = tempfile::tempdir().unwrap();
    let reference = cells_notebook(dir.path(), "ref.ipynb", &["result m 1"]);
    let target = cells_notebook(dir.path(), "target.ipynb", &["result m 1"]);
    let out = ganymede(&["execute", "-v", "-k", "fake", "--expect-from"])
        .arg(&reference)
        .arg(&target)
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(0), "{}", stderr(&out));
    let err = stderr(&out);
    assert!(err.contains("reference cell 0 ["), "{err}");
    assert!(
        err.contains("reference: 1 cells executed, 0 errored"),
        "{err}"
    );
}

#[cfg(unix)]
#[test]
fn execute_expect_from_a_signal_during_the_reference_still_prints_a_line() {
    let dir = tempfile::tempdir().unwrap();
    let reference = cells_notebook(dir.path(), "ref.ipynb", &["sleep 30000"]);
    let target = cells_notebook(dir.path(), "target.ipynb", &["result m 1"]);
    let child = ganymede(&["execute", "-k", "fake", "--expect-from"])
        .arg(&reference)
        .arg(&target)
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    std::thread::sleep(std::time::Duration::from_millis(700));
    unsafe {
        kill(child.id() as i32, 15);
    }
    let out = child.wait_with_output().unwrap();
    assert_eq!(out.status.code(), Some(143), "{}", stderr(&out));
    assert_eq!(stdout(&out).lines().count(), 1, "{}", stdout(&out));
    let line = json_line(&out);
    assert_eq!(line["status"], "error", "{line}");
    assert!(
        !stderr(&out).contains(&format!("executing {}", target.display())),
        "{}",
        stderr(&out)
    );
}

#[test]
fn execute_expect_from_a_saved_results_line() {
    let dir = tempfile::tempdir().unwrap();
    let reference = cells_notebook(dir.path(), "ref.ipynb", &["result m 1.9", "result z 0.5"]);
    let saved = dir.path().join("saved.jsonl");
    let out = run_ok(ganymede(&["execute", "-k", "fake", "--results"]).arg(&reference));
    std::fs::write(&saved, stdout(&out)).unwrap();
    let same = cells_notebook(dir.path(), "same.ipynb", &["result m 1.9", "result z 0.5"]);
    let near = cells_notebook(
        dir.path(),
        "near.ipynb",
        &["result m 1.9000001", "result z 0.5"],
    );
    let run = |nb: &std::path::Path, extra: &[&str]| {
        ganymede(&["execute", "-k", "fake", "--expect-from"])
            .arg(&saved)
            .args(extra)
            .arg(nb)
            .output()
            .unwrap()
    };
    let out = run(&same, &[]);
    assert_eq!(out.status.code(), Some(0), "{}", stderr(&out));
    assert_eq!(json_line(&out)["checks"]["passed"], true);
    let out = run(&near, &[]);
    assert_eq!(out.status.code(), Some(1), "{}", stderr(&out));
    let out = run(&near, &["--tolerance", "rel=1e-6"]);
    assert_eq!(out.status.code(), Some(0), "{}", stderr(&out));
}

#[test]
fn execute_expect_from_mistakes_are_usage_errors_before_running() {
    let dir = tempfile::tempdir().unwrap();
    let nb = cells_notebook(dir.path(), "nb.ipynb", &["result m 1.9"]);
    let second = cells_notebook(dir.path(), "second.ipynb", &["result m 1.9"]);
    let write = |name: &str, text: &str| {
        let p = dir.path().join(name);
        std::fs::write(&p, text).unwrap();
        p
    };
    let line = r#"{"path":"a","status":"ok","results":{"m":1.9}}"#;
    let good = write("good.jsonl", &format!("{line}\n\n"));
    let several = write("several.jsonl", &format!("{line}\n{line}\n"));
    let no_results = write("noresults.jsonl", r#"{"status":"ok"}"#);
    let not_object = write("notobject.jsonl", r#"{"status":"ok","results":[1]}"#);
    let failed = write("failed.jsonl", r#"{"status":"error","results":{"m":1.9}}"#);
    let not_json = write("notjson.jsonl", "m=1.9");
    let missing = dir.path().join("missing.jsonl");
    let exp = write("exp.json", r#"{"results": {"m": 1.9}}"#);
    let os = |p: &std::path::Path| p.as_os_str().to_owned();
    let cases: Vec<(Vec<std::ffi::OsString>, &str)> = vec![
        (vec!["--expect-from".into(), os(&several)], "several lines"),
        (
            vec!["--expect-from".into(), os(&no_results)],
            "must be an object",
        ),
        (
            vec!["--expect-from".into(), os(&not_object)],
            "must be an object",
        ),
        (vec!["--expect-from".into(), os(&failed)], "not \"ok\""),
        (vec!["--expect-from".into(), os(&not_json)], "not JSON"),
        (vec!["--expect-from".into(), os(&missing)], "--expect-from"),
        (
            vec!["--expect-from".into(), os(&good), os(&second)],
            "--expect-from takes one notebook",
        ),
        (
            vec![
                "--expect-from".into(),
                os(&good),
                "--expect".into(),
                os(&exp),
            ],
            "cannot be used with",
        ),
        (
            vec!["--tolerance".into(), "rel=1e-6".into()],
            "--expect-from",
        ),
        (
            vec![
                "--expect-from".into(),
                os(&good),
                "--tolerance".into(),
                "rel=-1".into(),
            ],
            "not negative",
        ),
        (
            vec![
                "--expect-from".into(),
                os(&good),
                "--tolerance".into(),
                "abs=NaN".into(),
            ],
            "finite",
        ),
        (
            vec![
                "--expect-from".into(),
                os(&good),
                "--tolerance".into(),
                "rel=".into(),
            ],
            "expected rel=X",
        ),
        (
            vec![
                "--expect-from".into(),
                os(&good),
                "--tolerance".into(),
                "x=1".into(),
            ],
            "unknown key",
        ),
        (
            vec![
                "--expect-from".into(),
                os(&good),
                "--tolerance".into(),
                "rel=1,rel=2".into(),
            ],
            "given twice",
        ),
        (
            vec!["--expect-from".into(), os(&good), "-o".into(), "-".into()],
            "--expect-from and --output - both write to stdout",
        ),
    ];
    for (args, says) in cases {
        let out = ganymede(&["execute", "-k", "fake"])
            .args(&args)
            .arg(&nb)
            .output()
            .unwrap();
        assert_eq!(out.status.code(), Some(2), "{args:?}: {}", stderr(&out));
        assert!(stderr(&out).contains(says), "{args:?}: {}", stderr(&out));
        assert!(
            !stderr(&out).contains("executing"),
            "{args:?}: {}",
            stderr(&out)
        );
        assert_eq!(stdout(&out), "");
    }
    // The file's name is in the message.
    let out = ganymede(&["execute", "-k", "fake", "--expect-from"])
        .arg(&several)
        .arg(&nb)
        .output()
        .unwrap();
    assert!(stderr(&out).contains("several.jsonl"), "{}", stderr(&out));
}

#[test]
fn run_with_empty_stdin_is_a_usage_error() {
    for input in ["", "  \n"] {
        let mut child = ganymede(&["run", "-k", "fake"])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap();
        child
            .stdin
            .take()
            .unwrap()
            .write_all(input.as_bytes())
            .unwrap();
        let out = child.wait_with_output().unwrap();
        assert_eq!(out.status.code(), Some(2), "{input:?}");
        assert!(stderr(&out).contains("no code"), "{}", stderr(&out));
    }
}

#[test]
fn run_json_marks_a_cell_that_could_not_finish() {
    let out = ganymede(&[
        "run",
        "--json",
        "--timeout",
        "1",
        "-k",
        "fake",
        "x",
        "sleep 5000",
        "y",
    ])
    .output()
    .unwrap();
    assert_eq!(out.status.code(), Some(1));
    let lines: Vec<serde_json::Value> = stdout(&out)
        .lines()
        .map(|l| serde_json::from_str(l).unwrap())
        .collect();
    assert_eq!(lines.len(), 2, "{}", stdout(&out));
    assert_eq!(lines[0]["status"], "ok");
    assert_eq!(lines[1]["cell"], 1);
    assert_eq!(lines[1]["status"], "incomplete");
    assert!(
        lines[1]["error"].as_str().unwrap().starts_with("cell 1"),
        "{}",
        lines[1]
    );
}

#[test]
fn execute_reports_every_notebook_it_cannot_run() {
    let dir = tempfile::tempdir().unwrap();
    let good = dir.path().join("good.ipynb");
    let bare = dir.path().join("bare.ipynb");
    let nb = r#"{"nbformat":4,"nbformat_minor":5,"metadata":{"kernelspec":{"name":"fake","display_name":"F"}},"cells":[]}"#;
    std::fs::write(&good, nb).unwrap();
    std::fs::write(
        &bare,
        r#"{"nbformat":4,"nbformat_minor":5,"metadata":{},"cells":[]}"#,
    )
    .unwrap();
    let out = ganymede(&["execute"])
        .arg(dir.path().join("missing.ipynb"))
        .arg(&bare)
        .arg(&good)
        .output()
        .unwrap();
    assert_eq!(out.status.code(), Some(1));
    let err = stderr(&out);
    assert!(err.contains("missing.ipynb"), "{err}");
    assert!(err.contains("--kernel"), "{err}");
    assert!(
        err.contains("executing") && err.contains("good.ipynb"),
        "{err}"
    );
    assert!(err.contains("0 cells executed"), "{err}");
}

#[test]
fn accepts_jupyter_execute_flag_names() {
    let dir = tempfile::tempdir().unwrap();
    let nb = dir.path().join("n.ipynb");
    std::fs::write(
        &nb,
        r#"{"nbformat":4,"nbformat_minor":5,"metadata":{},"cells":[]}"#,
    )
    .unwrap();
    run_ok(
        ganymede(&[
            "execute",
            "--kernel_name",
            "fake",
            "--startup_timeout",
            "5",
            "--skip-cells-with-tag",
            "skip",
            "--allow-error-names",
            "E",
        ])
        .arg(&nb),
    );
}

#[test]
fn kernelspec_remove_takes_force_flags() {
    let data = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(data.path().join("kernels/k")).unwrap();
    std::fs::write(data.path().join("kernels/k/kernel.json"), FAKE_SPEC).unwrap();
    let mut c = ganymede(&["kernelspec", "remove", "-y", "k"]);
    c.env("JUPYTER_DATA_DIR", data.path())
        .env("JUPYTER_PATH", "")
        .env_remove("XDG_DATA_HOME");
    run_ok(c);
    assert!(!data.path().join("kernels/k").exists());
}

#[test]
fn info_json() {
    let data = tempfile::tempdir().unwrap();
    let jupyter = tempfile::tempdir().unwrap();
    // A JupyterLab install and an extension, as `lab install` lays them out.
    let lab = data.path().join("lab/4.6.4/static");
    std::fs::create_dir_all(&lab).unwrap();
    std::fs::write(lab.join("index.html"), "").unwrap();
    let ext = data.path().join("labextensions/@s/e");
    std::fs::create_dir_all(&ext).unwrap();
    std::fs::write(
        ext.join("package.json"),
        r#"{"name":"@s/e","version":"1.0.0","jupyterlab":{"_build":{"load":"x.js"}}}"#,
    )
    .unwrap();
    let info = |args: &[&str]| {
        let mut c = ganymede(args);
        c.env("GANYMEDE_DATA_DIR", data.path())
            .env("JUPYTER_DATA_DIR", jupyter.path())
            .env("JUPYTER_PATH", "");
        c
    };
    let out = run_ok(info(&[
        "info",
        "--json",
        "--kernelspec-root",
        "/extra-root",
    ]));
    let v: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert_eq!(v["version"], env!("CARGO_PKG_VERSION"));
    assert!(v["data_dirs"].is_array());
    let path = |p: &std::path::Path| serde_json::json!(p);
    assert_eq!(v["data_dir"], path(data.path()));
    assert_eq!(v["lab_dir"], path(&data.path().join("lab")));
    assert_eq!(v["lab_versions"], serde_json::json!(["4.6.4"]));
    assert_eq!(
        v["labextensions_dir"],
        path(&data.path().join("labextensions"))
    );
    assert_eq!(v["extensions"][0]["name"], "@s/e");
    assert_eq!(v["extensions"][0]["version"], "1.0.0");
    assert_eq!(v["notary_dir"], path(jupyter.path()));
    assert_eq!(v["kernelspec_roots"][0], "/extra-root");
    assert_eq!(v["kernelspec_roots"][1], path(jupyter.path()));
    assert!(v["build"]["target"].as_str().is_some_and(|t| !t.is_empty()));

    let text = stdout(&run_ok(info(&["info"])));
    assert!(text.contains("(4.6.4)"), "{text}");
    assert!(text.contains("  @s/e 1.0.0"), "{text}");

    assert!(text.contains("build "), "{text}");
    // Scripts parse `--version`; it stays one line.
    let version = stdout(&run_ok(ganymede(&["--version"])));
    assert_eq!(version, format!("ganymede {}\n", env!("CARGO_PKG_VERSION")));
}

#[test]
fn serve_answers_the_api() {
    let root = tempfile::tempdir().unwrap();
    let runtime = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("hello.txt"), "hi").unwrap();
    let mut child = ganymede(&["serve", "--port", "0", "--token", "secret", "--root-dir"])
        .arg(root.path())
        .env("JUPYTER_RUNTIME_DIR", runtime.path())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut line = String::new();
    std::io::BufReader::new(child.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    assert!(line.contains("?token=secret"), "{line}");
    let base = line.trim().split('?').next().unwrap().to_string();

    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        let http = reqwest::Client::new();
        let r = http
            .get(format!("{base}api/contents/hello.txt"))
            .header("Authorization", "token secret")
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), 200);
        let v: serde_json::Value = r.json().await.unwrap();
        assert_eq!(v["content"], "hi");
        let r = http
            .get(format!("{base}api/contents/hello.txt"))
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), 403);
    });
    unsafe {
        kill(child.id() as i32, 15);
    }
    assert!(child.wait().unwrap().success(), "clean exit on SIGTERM");
}

#[test]
fn serve_writes_a_server_info_file_while_running() {
    let root = tempfile::tempdir().unwrap();
    let runtime = tempfile::tempdir().unwrap();
    let mut child = ganymede(&["serve", "--port", "0", "--token", "secret", "--root-dir"])
        .arg(root.path())
        .env("JUPYTER_RUNTIME_DIR", runtime.path())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();
    let mut line = String::new();
    std::io::BufReader::new(child.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let base = line.trim().split('?').next().unwrap().to_string();
    let port = base.rsplit(':').next().unwrap().trim_end_matches('/');

    let file = runtime.path().join(format!("jpserver-{}.json", child.id()));
    let info: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&file).expect("jpserver file")).unwrap();
    assert_eq!(info["url"], base);
    assert_eq!(info["port"].to_string(), port);
    assert_eq!(info["token"], "secret");
    assert_eq!(info["pid"], child.id());
    assert_eq!(
        info["root_dir"],
        root.path().canonicalize().unwrap().to_str().unwrap()
    );
    let open = runtime
        .path()
        .join(format!("jpserver-{}-open.html", child.id()));
    assert!(std::fs::read_to_string(&open)
        .unwrap()
        .contains("?token=secret"));
    {
        use std::os::unix::fs::PermissionsExt;
        let mode = std::fs::metadata(&file).unwrap().permissions().mode();
        assert_eq!(mode & 0o777, 0o600);
    }

    // `jupyter server list` finds it, as it finds a jupyter_server.
    if let Some(jupyter) = jupyter() {
        let out = run_ok(
            std::process::Command::new(jupyter)
                .args(["server", "list", "--json"])
                .env("JUPYTER_RUNTIME_DIR", runtime.path()),
        );
        let listed: Vec<serde_json::Value> = stdout(&out)
            .lines()
            .map(|l| serde_json::from_str(l).unwrap())
            .collect();
        assert_eq!(listed, [info], "{}", stdout(&out));
    }

    unsafe {
        kill(child.id() as i32, 15);
    }
    assert!(child.wait().unwrap().success(), "clean exit on SIGTERM");
    assert!(!file.exists(), "removed on exit");
    assert!(!open.exists(), "removed on exit");
}

/// `[kernel_providers] enabled` names the socket in the info file, and the
/// file is there while the server runs and gone after it stops; with the
/// default, the key is absent.
#[cfg(unix)]
#[test]
fn serve_names_the_kernel_provider_socket() {
    fn start(config: &std::path::Path, runtime: &std::path::Path) -> std::process::Child {
        let root = config.join("root");
        std::fs::create_dir_all(&root).unwrap();
        let mut child = ganymede(&["serve", "--port", "0", "--token", "secret", "--root-dir"])
            .arg(&root)
            .env("GANYMEDE_CONFIG_DIR", config)
            .env("JUPYTER_RUNTIME_DIR", runtime)
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut line = String::new();
        std::io::BufReader::new(child.stdout.take().unwrap())
            .read_line(&mut line)
            .unwrap();
        child
    }
    fn info(runtime: &std::path::Path, pid: u32) -> serde_json::Value {
        let file = runtime.join(format!("jpserver-{pid}.json"));
        serde_json::from_slice(&std::fs::read(&file).expect("jpserver file")).unwrap()
    }

    // Enabled, with auth on: the socket is named and exists.
    let config = tempfile::tempdir().unwrap();
    std::fs::write(
        config.path().join("ganymede.toml"),
        "[kernel_providers]\nenabled = true\n",
    )
    .unwrap();
    let runtime = tempfile::tempdir().unwrap();
    let mut child = start(config.path(), runtime.path());
    let pid = child.id();
    let server_info = info(runtime.path(), pid);
    let socket = runtime.path().join(format!("ganymede-kernels-{pid}.sock"));
    assert_eq!(
        server_info["kernel_providers_socket"],
        socket.to_str().unwrap(),
        "{server_info}"
    );
    assert!(socket.exists(), "the socket is there while the server runs");
    unsafe {
        kill(child.id() as i32, 15);
    }
    assert!(child.wait().unwrap().success(), "clean exit on SIGTERM");
    assert!(!socket.exists(), "removed on exit");

    // A reservation in the config reaches the socket: a provider whose
    // signature can't meet `never` is refused the name, and gets another.
    let config = tempfile::tempdir().unwrap();
    std::fs::write(
        config.path().join("ganymede.toml"),
        "[kernel_providers]\nenabled = true\nreserve = { \"cdp-browser\" = \"never\" }\n",
    )
    .unwrap();
    let runtime = tempfile::tempdir().unwrap();
    let mut child = start(config.path(), runtime.path());
    let socket = runtime
        .path()
        .join(format!("ganymede-kernels-{}.sock", child.id()));
    let stream = std::os::unix::net::UnixStream::connect(&socket).unwrap();
    stream
        .set_read_timeout(Some(std::time::Duration::from_secs(10)))
        .unwrap();
    let mut reader = std::io::BufReader::new(stream.try_clone().unwrap());
    let mut talk = |frame: serde_json::Value| -> serde_json::Value {
        let mut w = &stream;
        writeln!(w, "{frame}").unwrap();
        let mut line = String::new();
        reader.read_line(&mut line).unwrap();
        serde_json::from_str(&line).unwrap()
    };
    let welcome = talk(serde_json::json!({"op": "hello", "token": "secret"}));
    assert_eq!(welcome["op"], "welcome", "{welcome}");
    assert!(welcome.get("error").is_none(), "{welcome}");
    let reply = talk(
        serde_json::json!({"op": "register", "spec": {"name": "cdp-browser", "display_name": "Browser"}}),
    );
    assert!(
        reply["error"].as_str().unwrap_or("").contains("reserved"),
        "{reply}"
    );
    let reply = talk(
        serde_json::json!({"op": "register", "spec": {"name": "ganymede-test-unreserved", "display_name": "Unreserved"}}),
    );
    assert!(reply.get("error").is_none(), "{reply}");
    unsafe {
        kill(child.id() as i32, 15);
    }
    assert!(child.wait().unwrap().success(), "clean exit on SIGTERM");

    // The default: no socket, and no key naming one.
    let config = tempfile::tempdir().unwrap();
    let runtime = tempfile::tempdir().unwrap();
    let mut child = start(config.path(), runtime.path());
    let server_info = info(runtime.path(), child.id());
    assert!(
        server_info.get("kernel_providers_socket").is_none(),
        "{server_info}"
    );
    unsafe {
        kill(child.id() as i32, 15);
    }
    assert!(child.wait().unwrap().success(), "clean exit on SIGTERM");
}

/// What `serve` did: the names `GET /api/contents` listed, the `root_dir`
/// in its server info, and its stderr.
#[cfg(unix)]
struct Served {
    names: Vec<String>,
    root_dir: String,
    stderr: String,
}

/// Starts `serve` in `cwd` with `HOME` set to `home` and `extra` flags.
#[cfg(unix)]
fn serve_listing(
    home: &std::path::Path,
    cwd: &std::path::Path,
    extra: &[&std::ffi::OsStr],
) -> Served {
    let state = tempfile::tempdir().unwrap();
    let runtime = tempfile::tempdir().unwrap();
    let data = tempfile::tempdir().unwrap();
    let err_path = state.path().join("stderr.log");
    let mut child = KillOnDrop(
        ganymede(&["serve", "--port", "0", "--token", "secret"])
            .args(extra)
            .current_dir(cwd)
            .env("HOME", home)
            .env("JUPYTER_DATA_DIR", data.path())
            .env("JUPYTER_PATH", "")
            .env("JUPYTER_CONFIG_DIR", state.path().join("jupyter"))
            .env("GANYMEDE_CONFIG_DIR", state.path().join("ganymede"))
            .env("JUPYTER_RUNTIME_DIR", runtime.path())
            .stdout(Stdio::piped())
            .stderr(std::fs::File::create(&err_path).unwrap())
            .spawn()
            .unwrap(),
    );
    let mut line = String::new();
    std::io::BufReader::new(child.0.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let base = line.trim().split('?').next().unwrap().to_string();
    let rt = tokio::runtime::Runtime::new().unwrap();
    let names = rt.block_on(async {
        let r = reqwest::Client::new()
            .get(format!("{base}api/contents"))
            .header("Authorization", "token secret")
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), 200);
        let v: serde_json::Value = r.json().await.unwrap();
        v["content"]
            .as_array()
            .unwrap()
            .iter()
            .map(|e| e["name"].as_str().unwrap().to_string())
            .collect::<Vec<_>>()
    });
    let file = runtime
        .path()
        .join(format!("jpserver-{}.json", child.0.id()));
    let info: serde_json::Value =
        serde_json::from_slice(&std::fs::read(&file).expect("jpserver file")).unwrap();
    Served {
        names,
        root_dir: info["root_dir"].as_str().unwrap().to_string(),
        stderr: std::fs::read_to_string(&err_path).unwrap(),
    }
}

#[cfg(unix)]
fn canonical(p: &std::path::Path) -> String {
    p.canonicalize().unwrap().to_str().unwrap().to_string()
}

/// Without `--root-dir` or `root_dir`, the server serves the home
/// directory, not the directory it was started in (a launchd or systemd
/// service starts in `/`), and says so in its server info.
#[cfg(unix)]
#[test]
fn serve_defaults_to_the_home_directory() {
    let home = tempfile::tempdir().unwrap();
    let cwd = tempfile::tempdir().unwrap();
    std::fs::write(home.path().join("in-home.txt"), "h").unwrap();
    std::fs::write(cwd.path().join("in-cwd.txt"), "c").unwrap();
    let s = serve_listing(home.path(), cwd.path(), &[]);
    assert!(
        s.names.contains(&"in-home.txt".to_string()),
        "{:?}",
        s.names
    );
    assert!(
        !s.names.contains(&"in-cwd.txt".to_string()),
        "{:?}",
        s.names
    );
    assert_eq!(s.root_dir, canonical(home.path()));
    assert!(
        !s.stderr.contains("no usable home directory"),
        "{}",
        s.stderr
    );
}

/// `--log-file ~/...` and `log_file = "~/..."` in `ganymede.toml` expand `~`
/// against `HOME`, create missing parent directories `0700` and the log file
/// `0600`, and append server logs without ANSI colors; `--log-file ""`
/// overrides a configured `log_file` back to stderr.
#[cfg(unix)]
#[test]
fn serve_writes_logs_to_tilde_log_file_from_flag_and_config() {
    use std::os::unix::fs::PermissionsExt;

    let home = tempfile::tempdir().unwrap();
    let cwd = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    let runtime = tempfile::tempdir().unwrap();
    let data = tempfile::tempdir().unwrap();
    let config_dir = state.path().join("ganymede");

    let run_once = |extra: &[&str]| -> String {
        let err_path = state.path().join("stderr.log");
        let mut child = KillOnDrop(
            ganymede(&["serve", "--port", "0", "--token", "secret"])
                .args(extra)
                .current_dir(cwd.path())
                .env("HOME", home.path())
                .env("JUPYTER_DATA_DIR", data.path())
                .env("JUPYTER_PATH", "")
                .env("JUPYTER_CONFIG_DIR", state.path().join("jupyter"))
                .env("GANYMEDE_CONFIG_DIR", &config_dir)
                .env("JUPYTER_RUNTIME_DIR", runtime.path())
                .stdout(Stdio::piped())
                .stderr(std::fs::File::create(&err_path).unwrap())
                .spawn()
                .unwrap(),
        );
        let mut line = String::new();
        std::io::BufReader::new(child.0.stdout.take().unwrap())
            .read_line(&mut line)
            .unwrap();
        assert!(
            line.starts_with("http://"),
            "expected URL line, got {line:?}"
        );
        drop(child);
        std::fs::read_to_string(&err_path).unwrap()
    };

    // 1. CLI `--log-file ~/Library/Logs/Ganymede/server.log`.
    let err = run_once(&["--log-file", "~/Library/Logs/Ganymede/server.log"]);
    assert!(err.is_empty(), "expected logs in file, got stderr: {err}");

    let log_dir = home.path().join("Library/Logs/Ganymede");
    let log_file = log_dir.join("server.log");
    assert_eq!(
        std::fs::metadata(&log_dir).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert_eq!(
        std::fs::metadata(&log_file).unwrap().permissions().mode() & 0o777,
        0o600
    );
    let first = std::fs::read_to_string(&log_file).unwrap();
    assert!(first.contains("serving"), "{first}");
    assert!(
        !first.contains('\x1b'),
        "no ANSI escapes in log file: {first}"
    );

    // 2. `log_file = "~/Library/Logs/Ganymede/server.log"` in `ganymede.toml`
    //    appends to the same file without `--log-file`.
    std::fs::create_dir_all(&config_dir).unwrap();
    std::fs::write(
        config_dir.join("ganymede.toml"),
        "log_file = \"~/Library/Logs/Ganymede/server.log\"\n",
    )
    .unwrap();
    let err = run_once(&[]);
    assert!(err.is_empty(), "expected logs in file, got stderr: {err}");
    let second = std::fs::read_to_string(&log_file).unwrap();
    assert!(second.starts_with(&first), "second run should append");
    assert!(
        second.len() > first.len(),
        "second run should write new lines"
    );
    assert!(
        second[first.len()..].contains("reading config from"),
        "{second}"
    );

    // 3. `--log-file ""` overrides `log_file` in `ganymede.toml` back to stderr.
    let err = run_once(&["--log-file", ""]);
    assert!(err.contains("reading config from"), "{err}");
    assert_eq!(
        std::fs::read_to_string(&log_file).unwrap(),
        second,
        "empty --log-file should not append to the configured log file"
    );
}

/// Runs `serve` in `cwd` with `HOME` set to `home` and `extra` flags, and
/// waits up to ten seconds for it to exit. For a server that should
/// refuse to start, this reads its exit status and stderr, where
/// `serve_listing` wants a URL line that never comes.
#[cfg(unix)]
fn serve_exits(
    home: &std::path::Path,
    cwd: &std::path::Path,
    extra: &[&std::ffi::OsStr],
) -> std::process::Output {
    let state = tempfile::tempdir().unwrap();
    let runtime = tempfile::tempdir().unwrap();
    let data = tempfile::tempdir().unwrap();
    let mut child = ganymede(&["serve", "--port", "0", "--token", "secret"])
        .args(extra)
        .current_dir(cwd)
        .env("HOME", home)
        .env("JUPYTER_DATA_DIR", data.path())
        .env("JUPYTER_PATH", "")
        .env("JUPYTER_CONFIG_DIR", state.path().join("jupyter"))
        .env("GANYMEDE_CONFIG_DIR", state.path().join("ganymede"))
        .env("JUPYTER_RUNTIME_DIR", runtime.path())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while child.try_wait().unwrap().is_none() {
        assert!(
            std::time::Instant::now() < deadline,
            "serve did not exit; it should have refused the root"
        );
        std::thread::sleep(std::time::Duration::from_millis(10));
    }
    child.wait_with_output().unwrap()
}

/// With no usable home directory and no root set, the server exits
/// non-zero and asks for `--root-dir`, instead of serving the current
/// directory. Nothing is created under the missing HOME.
#[cfg(unix)]
#[test]
fn serve_refuses_a_missing_home_without_a_root() {
    let scratch = tempfile::tempdir().unwrap();
    let missing = scratch.path().join("missing");
    let cwd = tempfile::tempdir().unwrap();
    std::fs::write(cwd.path().join("in-cwd.txt"), "c").unwrap();
    let out = serve_exits(&missing, cwd.path(), &[]);
    assert!(!out.status.success(), "exit status {}", out.status);
    let err = stderr(&out);
    assert!(err.contains("no usable home directory"), "{err}");
    assert!(err.contains("--root-dir"), "{err}");
    assert!(!missing.exists(), "nothing created under a missing HOME");
}

/// A home of `/` would serve the whole disk, so the default root refuses
/// it. An explicit `--root-dir /` is the user's choice and still works.
#[cfg(unix)]
#[test]
fn serve_refuses_the_filesystem_root_as_home() {
    let cwd = tempfile::tempdir().unwrap();
    let out = serve_exits(std::path::Path::new("/"), cwd.path(), &[]);
    assert!(!out.status.success(), "exit status {}", out.status);
    let err = stderr(&out);
    assert!(err.contains("no usable home directory"), "{err}");
    assert!(err.contains("home is \"/\""), "{err}");
    assert!(err.contains("--root-dir"), "{err}");
}

/// A missing HOME is no obstacle with an explicit root, from the flag or
/// from the config file's `root_dir`.
#[cfg(unix)]
#[test]
fn serve_with_an_explicit_root_needs_no_home() {
    let scratch = tempfile::tempdir().unwrap();
    let missing = scratch.path().join("missing");
    let cwd = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("in-root.txt"), "r").unwrap();

    let s = serve_listing(
        &missing,
        cwd.path(),
        &["--root-dir".as_ref(), root.path().as_os_str()],
    );
    assert!(
        s.names.contains(&"in-root.txt".to_string()),
        "{:?}",
        s.names
    );
    assert_eq!(s.root_dir, canonical(root.path()));
    assert!(
        !s.stderr.contains("no usable home directory"),
        "{}",
        s.stderr
    );

    // The server above created `missing/.local/share/ganymede/recovery`,
    // so the config-file case needs a HOME that still doesn't exist:
    // otherwise the default would work and the test couldn't tell whether
    // `root_is_set` read the file's `root_dir`.
    let config = tempfile::tempdir().unwrap();
    let file = config.path().join("ganymede.toml");
    std::fs::write(&file, format!("root_dir = \"{}\"\n", root.path().display())).unwrap();
    let missing_config = scratch.path().join("missing-config");
    assert!(
        !missing_config.exists(),
        "the config-file case needs a missing HOME"
    );
    let s = serve_listing(
        &missing_config,
        cwd.path(),
        &["--config".as_ref(), file.as_os_str()],
    );
    assert!(
        s.names.contains(&"in-root.txt".to_string()),
        "{:?}",
        s.names
    );
    assert_eq!(s.root_dir, canonical(root.path()));
    assert!(
        !s.stderr.contains("no usable home directory"),
        "{}",
        s.stderr
    );
}

/// `--multi-root` and `--mount` start without a usable HOME, omit `root_dir`
/// from `jpserver-<pid>.json`, record canonical `mounts`, and reject conflicts
/// or overlaps cleanly.
#[cfg(unix)]
#[test]
fn serve_multi_root_flags_and_server_info() {
    let scratch = tempfile::tempdir().unwrap();
    let missing_home = scratch.path().join("missing-home");
    let cwd = tempfile::tempdir().unwrap();
    let alpha = tempfile::tempdir().unwrap();
    let beta = tempfile::tempdir().unwrap();
    std::fs::write(alpha.path().join("a.txt"), "from-alpha").unwrap();

    let spawn_multi = |extra: &[&str]| -> (serde_json::Value, serde_json::Value) {
        let state = tempfile::tempdir().unwrap();
        let runtime = tempfile::tempdir().unwrap();
        let data = tempfile::tempdir().unwrap();
        let err_path = state.path().join("stderr.log");
        let mut child = KillOnDrop(
            ganymede(&["serve", "--port", "0", "--token", "secret"])
                .args(extra)
                .current_dir(cwd.path())
                .env("HOME", &missing_home)
                .env("JUPYTER_DATA_DIR", data.path())
                .env("JUPYTER_PATH", "")
                .env("JUPYTER_CONFIG_DIR", state.path().join("jupyter"))
                .env("GANYMEDE_CONFIG_DIR", state.path().join("ganymede"))
                .env("JUPYTER_RUNTIME_DIR", runtime.path())
                .stdout(Stdio::piped())
                .stderr(std::fs::File::create(&err_path).unwrap())
                .spawn()
                .unwrap(),
        );
        let mut line = String::new();
        std::io::BufReader::new(child.0.stdout.take().unwrap())
            .read_line(&mut line)
            .unwrap();
        assert!(
            !line.is_empty(),
            "serve failed: {}",
            std::fs::read_to_string(&err_path).unwrap_or_default()
        );
        let base = line.trim().split('?').next().unwrap().to_string();
        let rt = tokio::runtime::Runtime::new().unwrap();
        let contents = rt.block_on(async {
            let r = reqwest::Client::new()
                .get(format!("{base}api/contents"))
                .header("Authorization", "token secret")
                .send()
                .await
                .unwrap();
            assert_eq!(r.status(), 200);
            r.json::<serde_json::Value>().await.unwrap()
        });
        let info_file = runtime
            .path()
            .join(format!("jpserver-{}.json", child.0.id()));
        let info: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&info_file).expect("jpserver file")).unwrap();
        (contents, info)
    };

    // --multi-root with no --mount starts even when HOME is missing.
    let (contents, info) = spawn_multi(&["--multi-root"]);
    assert_eq!(contents["writable"], false);
    assert_eq!(contents["content"], serde_json::json!([]));
    assert!(info.get("root_dir").is_none());
    assert_eq!(info["mounts"], serde_json::json!([]));

    // Repeatable --mount lists sorted mounts and writes canonical paths to ServerInfo.
    let mount_b = format!("Beta={}", beta.path().display());
    let mount_a = format!("Alpha={}", alpha.path().display());
    let (contents, info) = spawn_multi(&["--mount", &mount_b, "--mount", &mount_a]);
    let names: Vec<&str> = contents["content"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, vec!["Alpha", "Beta"]);
    assert!(info.get("root_dir").is_none());
    assert_eq!(
        info["mounts"],
        serde_json::json!([
            {"name": "Alpha", "path": canonical(alpha.path())},
            {"name": "Beta", "path": canonical(beta.path())},
        ])
    );

    // Combining --root-dir and --mount fails cleanly.
    let state = tempfile::tempdir().unwrap();
    let out = ganymede(&[
        "serve",
        "--port",
        "0",
        "--root-dir",
        &beta.path().display().to_string(),
        "--mount",
        &mount_a,
    ])
    .env("GANYMEDE_CONFIG_DIR", state.path().join("ganymede"))
    .env("JUPYTER_CONFIG_DIR", state.path().join("jupyter"))
    .output()
    .unwrap();
    assert!(!out.status.success());
    let err = stderr(&out);
    assert!(err.contains("cannot combine"), "{err}");

    // Overlapping --mount flags fail cleanly.
    let dup = format!("Other={}", alpha.path().display());
    let out = ganymede(&["serve", "--port", "0", "--mount", &mount_a, "--mount", &dup])
        .env("GANYMEDE_CONFIG_DIR", state.path().join("ganymede"))
        .env("JUPYTER_CONFIG_DIR", state.path().join("jupyter"))
        .output()
        .unwrap();
    assert!(!out.status.success());
    let err = stderr(&out);
    assert!(err.contains("overlap"), "{err}");
}

extern "C" {
    fn kill(pid: i32, sig: i32) -> i32;
}

#[test]
fn trust_signs_once_and_reset_forgets() {
    let data = tempfile::tempdir().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let nb = dir.path().join("a.ipynb");
    std::fs::write(
        &nb,
        r#"{"nbformat": 4, "nbformat_minor": 5, "metadata": {}, "cells": [
            {"cell_type": "code", "id": "c", "metadata": {}, "source": "x", "execution_count": 1,
             "outputs": [{"output_type": "display_data", "metadata": {}, "data": {"text/html": "<b>x</b>"}}]}]}"#,
    )
    .unwrap();
    let trust = |args: &[&str]| {
        let mut c = ganymede(&["trust"]);
        c.args(args).env("JUPYTER_DATA_DIR", data.path());
        c
    };
    let nb_arg = nb.to_str().unwrap();

    let out = run_ok(trust(&[nb_arg]));
    assert_eq!(stdout(&out), format!("Signing notebook: {nb_arg}\n"));
    assert!(data.path().join("notebook_secret").is_file());
    assert!(data.path().join("nbsignatures.db").is_file());
    let out = run_ok(trust(&[nb_arg]));
    assert_eq!(stdout(&out), format!("Notebook already signed: {nb_arg}\n"));

    // From stdin.
    let mut c = trust(&[]);
    c.stdin(std::fs::File::open(&nb).unwrap());
    assert_eq!(stdout(&run_ok(c)), "Notebook already signed: <stdin>\n");

    let out = trust(&["missing.ipynb"]).output().unwrap();
    assert_eq!(out.status.code(), Some(1));
    assert!(stderr(&out).contains("Notebook missing: missing.ipynb"));

    let out = run_ok(trust(&["--reset"]));
    assert!(stdout(&out).contains("Removing trusted signature cache"));
    assert!(stdout(&out).contains("Generating new notebook key"));
    let out = run_ok(trust(&[nb_arg]));
    assert_eq!(stdout(&out), format!("Signing notebook: {nb_arg}\n"));

    // --notary-dir overrides the data dir.
    let other = tempfile::tempdir().unwrap();
    let out = run_ok(trust(&[
        "--notary-dir",
        other.path().to_str().unwrap(),
        nb_arg,
    ]));
    assert_eq!(stdout(&out), format!("Signing notebook: {nb_arg}\n"));
}

#[test]
fn grant_stores_lists_and_revokes_a_notebooks_grant() {
    let data = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    std::fs::create_dir(root.path().join("j")).unwrap();
    std::fs::write(root.path().join("j/a.ipynb"), "{}").unwrap();
    let grant = |args: &[&str]| {
        let mut c = ganymede(&["grant", "--root-dir", root.path().to_str().unwrap()]);
        c.args(args)
            .current_dir(root.path())
            .env("JUPYTER_DATA_DIR", data.path());
        c
    };
    let ok = |args: &[&str]| stdout(&run_ok(grant(args)));

    assert_eq!(
        ok(&["--list", "j/a.ipynb"]),
        "j/a.ipynb: the [host] defaults\n"
    );
    assert_eq!(
        ok(&[
            "j/a.ipynb",
            "read=journal",
            "read=shared/",
            "edit_self=false"
        ]),
        "j/a.ipynb read=\"journal\" read=\"shared\" edit_self=false\n"
    );
    assert!(data.path().join("ganymede_file_ids.db").is_file());
    assert_eq!(
        ok(&["--revoke", "j/a.ipynb", "read=journal"]),
        "j/a.ipynb read=\"shared\" edit_self=false\n"
    );
    assert_eq!(
        ok(&["--list"]),
        "j/a.ipynb read=\"shared\" edit_self=false\n"
    );
    assert_eq!(
        ok(&["--revoke", "j/a.ipynb", "read=shared"]),
        "j/a.ipynb read=(only itself) edit_self=false\n"
    );
    assert_eq!(
        ok(&["j/a.ipynb", "run=reports"]),
        "j/a.ipynb read=(only itself) run=\"reports\" edit_self=false\n"
    );
    assert_eq!(
        ok(&["--revoke", "j/a.ipynb", "run=reports"]),
        "j/a.ipynb read=(only itself) run=(none) edit_self=false\n"
    );
    assert_eq!(
        ok(&["--revoke", "j/a.ipynb"]),
        "j/a.ipynb: the [host] defaults\n"
    );
    assert_eq!(ok(&["--list"]), "");

    // From outside the root, a relative NOTEBOOK is found under
    // --root-dir; a symlinked notebook keeps its own name.
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(
            root.path().join("j/a.ipynb"),
            root.path().join("link.ipynb"),
        )
        .unwrap();
        let elsewhere = tempfile::tempdir().unwrap();
        let mut c = grant(&["link.ipynb", "edit_self=false"]);
        c.current_dir(elsewhere.path());
        assert_eq!(stdout(&run_ok(c)), "link.ipynb edit_self=false\n");
        assert_eq!(
            ok(&["--revoke", "link.ipynb"]),
            "link.ipynb: the [host] defaults\n"
        );
    }

    // A data dir that can't hold the database: an error, not a grant kept
    // in memory and lost.
    let file = data.path().join("not-a-dir");
    std::fs::write(&file, "").unwrap();
    let mut c = grant(&["j/a.ipynb", "edit_self=false"]);
    c.env("JUPYTER_DATA_DIR", &file);
    let out = c.output().unwrap();
    assert!(!out.status.success());
    assert!(
        stderr(&out).contains("file id database"),
        "{}",
        stderr(&out)
    );

    for bad in [
        &["j/a.ipynb", "edit_self=maybe"][..],
        &["j/a.ipynb", "write=x"],
        &["j/a.ipynb", "read=../x"],
        &["j/a.ipynb"],
        &["/etc/hosts", "read=x"],
    ] {
        let out = grant(bad).output().unwrap();
        assert!(!out.status.success(), "{bad:?}");
    }
}

/// A grant is for the file as Ganymede last wrote or saw it: one rewritten
/// outside it (git, a download, sync) loses its grant (#767).
#[test]
fn a_grant_is_gone_after_its_file_is_rewritten_on_disk() {
    let data = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("a.ipynb"), "{}").unwrap();
    std::fs::write(root.path().join("b.ipynb"), "{}").unwrap();
    let grant = |args: &[&str]| {
        let mut c = ganymede(&["grant", "--root-dir", root.path().to_str().unwrap()]);
        c.args(args)
            .current_dir(root.path())
            .env("JUPYTER_DATA_DIR", data.path());
        stdout(&run_ok(c))
    };
    grant(&["a.ipynb", "read=docs"]);
    grant(&["b.ipynb", "edit_self=false"]);
    assert_eq!(
        grant(&["--list"]),
        "a.ipynb read=\"docs\"\nb.ipynb edit_self=false\n"
    );

    // A is replaced by another program.
    std::fs::write(root.path().join("a.ipynb"), "{\"replaced\": \"by git\"}").unwrap();
    assert_eq!(
        grant(&["--list", "a.ipynb"]),
        "a.ipynb: the [host] defaults\n"
    );
    assert_eq!(grant(&["--list"]), "b.ipynb edit_self=false\n");
    // Gone for good: the next grant starts from the defaults.
    assert_eq!(grant(&["a.ipynb", "run=x"]), "a.ipynb run=\"x\"\n");
    assert_eq!(
        grant(&["--revoke", "a.ipynb"]),
        "a.ipynb: the [host] defaults\n"
    );

    // Replaced by a rename with the same size and the old modification
    // time (an editor, `git checkout`): a new inode.
    #[cfg(unix)]
    {
        let file = root.path().join("b.ipynb");
        let mtime = std::fs::metadata(&file).unwrap().modified().unwrap();
        let new = root.path().join("b.new");
        std::fs::write(&new, "[]").unwrap();
        std::fs::File::options()
            .write(true)
            .open(&new)
            .unwrap()
            .set_modified(mtime)
            .unwrap();
        std::fs::rename(&new, &file).unwrap();
        assert_eq!(grant(&["--list"]), "");
    }
}

/// Setting a key on a notebook rewritten on disk checks the old grant
/// first, with no `--list` between: only the new key remains.
#[test]
fn granting_a_key_drops_the_grant_of_a_file_rewritten_on_disk() {
    let data = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("a.ipynb"), "{}").unwrap();
    let grant = |args: &[&str]| {
        let mut c = ganymede(&["grant", "--root-dir", root.path().to_str().unwrap()]);
        c.args(args)
            .current_dir(root.path())
            .env("JUPYTER_DATA_DIR", data.path());
        stdout(&run_ok(c))
    };
    assert_eq!(grant(&["a.ipynb", "read=docs"]), "a.ipynb read=\"docs\"\n");
    std::fs::write(root.path().join("a.ipynb"), "{\"replaced\": \"by git\"}").unwrap();
    assert_eq!(grant(&["a.ipynb", "run=x"]), "a.ipynb run=\"x\"\n");
    assert_eq!(grant(&["--list"]), "a.ipynb run=\"x\"\n");
}

#[test]
fn execute_keeps_the_grant_through_its_own_write() {
    let data = tempfile::tempdir().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let nb = fake_notebook(&root);
    let name = nb.file_name().unwrap().to_str().unwrap().to_string();
    let go = |args: &[&str]| {
        let mut c = ganymede(args);
        c.current_dir(&root).env("JUPYTER_DATA_DIR", data.path());
        stdout(&run_ok(c))
    };
    let want = format!("{name} read=\"docs\"\n");
    go(&["grant", &name, "read=docs"]);
    assert_eq!(go(&["grant", "--list"]), want);

    let before = std::fs::read_to_string(&nb).unwrap();
    go(&["execute", "--inplace", &name]);
    assert_ne!(std::fs::read_to_string(&nb).unwrap(), before, "it wrote");
    assert_eq!(go(&["grant", "--list"]), want, "the run kept the grant");
    go(&["execute", "--inplace", &name]);
    assert_eq!(go(&["grant", "--list"]), want, "and again");

    // Replaced outside, then run: the run doesn't bless it.
    std::fs::write(&nb, before.replace("# hi", "# changed by git")).unwrap();
    go(&["execute", "--inplace", &name]);
    assert_eq!(go(&["grant", "--list"]), "");
}

/// A notebook deleted outside and made anew by `execute -o` doesn't keep
/// the grant of the old one.
#[test]
fn execute_over_a_notebook_deleted_outside_drops_its_grant() {
    let data = tempfile::tempdir().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let nb = fake_notebook(&root);
    let name = nb.file_name().unwrap().to_str().unwrap().to_string();
    let go = |args: &[&str]| {
        let mut c = ganymede(args);
        c.current_dir(&root).env("JUPYTER_DATA_DIR", data.path());
        stdout(&run_ok(c))
    };
    go(&["grant", &name, "read=docs"]);
    assert_eq!(go(&["grant", "--list"]), format!("{name} read=\"docs\"\n"));
    std::fs::copy(&nb, root.join("src.ipynb")).unwrap();
    std::fs::remove_file(&nb).unwrap();
    go(&["execute", "-o", &name, "src.ipynb"]);
    assert!(nb.is_file(), "it made the notebook anew");
    assert_eq!(go(&["grant", "--list"]), "");
}

/// The same when the config file doesn't load and the run has no host API.
#[test]
fn execute_without_a_host_api_keeps_the_grant_too() {
    let data = tempfile::tempdir().unwrap();
    let config = tempfile::tempdir().unwrap();
    std::fs::write(config.path().join("ganymede.toml"), "[host\n").unwrap();
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let nb = fake_notebook(&root);
    let name = nb.file_name().unwrap().to_str().unwrap().to_string();
    let go = |args: &[&str]| {
        let mut c = ganymede(args);
        c.current_dir(&root)
            .env("JUPYTER_DATA_DIR", data.path())
            .env("GANYMEDE_CONFIG_DIR", config.path());
        let out = run_ok(c);
        (stdout(&out), stderr(&out))
    };
    let want = format!("{name} read=\"docs\"\n");
    go(&["grant", &name, "read=docs"]);
    let (_, err) = go(&["execute", "--inplace", &name]);
    assert!(err.contains("no host API for this run"), "{err}");
    assert_eq!(go(&["grant", "--list"]).0, want, "kept through the run");

    let before = std::fs::read_to_string(&nb).unwrap();
    std::fs::write(&nb, before.replace("# hi", "# changed by git")).unwrap();
    go(&["execute", "--inplace", &name]);
    assert_eq!(go(&["grant", "--list"]).0, "");
}

/// A grant is made under one root, and a run may start elsewhere: from a
/// subdirectory of it, or from outside it with `-o` to the notebook. Its
/// own write keeps the grant either way, with a host API or without one.
#[test]
fn execute_keeps_a_grant_made_under_another_root() {
    for (label, toml) in [("host", None), ("no host", Some("[host\n"))] {
        let data = tempfile::tempdir().unwrap();
        let config = tempfile::tempdir().unwrap();
        if let Some(t) = toml {
            std::fs::write(config.path().join("ganymede.toml"), t).unwrap();
        }
        let dir = tempfile::tempdir().unwrap();
        let proj = dir.path().canonicalize().unwrap().join("proj");
        let sub = proj.join("sub");
        std::fs::create_dir_all(&sub).unwrap();
        let nb = fake_notebook(&sub);
        let elsewhere = tempfile::tempdir().unwrap();
        let go = |cwd: &std::path::Path, args: &[&str]| {
            let mut c = ganymede(args);
            c.current_dir(cwd)
                .env("JUPYTER_DATA_DIR", data.path())
                .env("GANYMEDE_CONFIG_DIR", config.path());
            stdout(&run_ok(c))
        };
        let want = "sub/nb.ipynb read=\"docs\"\n";
        go(&proj, &["grant", "sub/nb.ipynb", "read=docs"]);
        assert_eq!(go(&proj, &["grant", "--list"]), want);

        // From the subdirectory, the grant's root is above the cwd.
        let before = std::fs::read_to_string(&nb).unwrap();
        go(&sub, &["execute", "--inplace", "nb.ipynb"]);
        assert_ne!(std::fs::read_to_string(&nb).unwrap(), before, "{label}");
        assert_eq!(go(&proj, &["grant", "--list"]), want, "{label}: from sub");

        // From outside, the notebook is not under the cwd at all.
        let target = nb.to_str().unwrap();
        go(
            elsewhere.path(),
            &["execute", "--inplace", "-k", "fake", target],
        );
        assert_eq!(
            go(&proj, &["grant", "--list"]),
            want,
            "{label}: from elsewhere"
        );
        go(elsewhere.path(), &["execute", "-o", target, target]);
        assert_eq!(go(&proj, &["grant", "--list"]), want, "{label}: -o");

        // Replaced outside, then run from a subdirectory: dropped.
        let now = std::fs::read_to_string(&nb).unwrap();
        std::fs::write(&nb, now.replace("# hi", "# changed by git")).unwrap();
        go(&sub, &["execute", "--inplace", "nb.ipynb"]);
        assert_eq!(go(&proj, &["grant", "--list"]), "", "{label}: replaced");
    }
}

/// `ganymede nb clear` rewrites the notebook in place, which keeps its
/// grant; a notebook replaced outside loses it first.
#[test]
fn nb_clear_keeps_the_grant_through_its_own_write() {
    let data = tempfile::tempdir().unwrap();
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let nb = fake_notebook(&root);
    let go = |args: &[&str]| {
        let mut c = ganymede(args);
        c.current_dir(&root).env("JUPYTER_DATA_DIR", data.path());
        stdout(&run_ok(c))
    };
    let want = "nb.ipynb read=\"docs\"\n";
    go(&["grant", "nb.ipynb", "read=docs"]);
    go(&["execute", "--inplace", "nb.ipynb"]);
    let executed = std::fs::read_to_string(&nb).unwrap();
    go(&["nb", "clear", "nb.ipynb"]);
    assert_ne!(std::fs::read_to_string(&nb).unwrap(), executed, "it wrote");
    assert_eq!(go(&["grant", "--list"]), want);

    std::fs::write(&nb, executed.replace("# hi", "# changed by git")).unwrap();
    go(&["nb", "clear", "nb.ipynb"]);
    assert_eq!(go(&["grant", "--list"]), "");
}

#[test]
fn completions_for_each_shell() {
    for shell in ["bash", "zsh", "fish", "powershell", "elvish"] {
        let out = stdout(&run_ok(ganymede(&["completions", shell])));
        assert!(out.contains("ganymede"), "{shell}: {out}");
        assert!(out.contains("kernelspec"), "{shell}");
    }
    assert!(!ganymede(&["completions", "tcsh"])
        .output()
        .unwrap()
        .status
        .success());
}

#[test]
fn attach_and_interrupt_are_documented() {
    let help = stdout(&run_ok(ganymede(&["--help"])));
    assert!(help.contains("attach"), "{help}");
    assert!(help.contains("completions"), "{help}");
    let help = stdout(&run_ok(ganymede(&["run", "--help"])));
    assert!(help.contains("--interrupt-after-ms"), "{help}");
}

#[test]
fn lab_list_clean_uninstall_and_extension_toggles() {
    let data = tempfile::tempdir().unwrap();
    let config = tempfile::tempdir().unwrap();
    let lab = |args: &[&str]| {
        let mut c = ganymede(args);
        c.env("GANYMEDE_DATA_DIR", data.path())
            .env("JUPYTER_CONFIG_DIR", config.path())
            .env("GANYMEDE_CONFIG_DIR", config.path());
        c
    };
    let json = |args: &[&str]| -> serde_json::Value {
        serde_json::from_slice(&run_ok(lab(args)).stdout).unwrap()
    };
    assert_eq!(json(&["lab", "list", "--json"]), serde_json::json!([]));
    assert_eq!(
        json(&["lab", "extension", "list", "--json"]),
        serde_json::json!([])
    );

    let d = data.path();
    std::fs::create_dir_all(d.join("lab/4.6.4/static")).unwrap();
    std::fs::write(d.join("lab/4.6.4/static/index.html"), "").unwrap();
    std::fs::create_dir_all(d.join("lab/.4.7.0-abc")).unwrap();
    std::fs::write(d.join("lab/.download-1"), "").unwrap();
    std::fs::create_dir_all(d.join("labextensions/.packages")).unwrap();
    std::fs::write(
        d.join("labextensions/.packages/w.json"),
        r#"{"name":"w","version":"1.0","extensions":["w"],"required_by":null}"#,
    )
    .unwrap();
    std::fs::create_dir_all(d.join("labextensions/w")).unwrap();
    std::fs::write(d.join("labextensions/.download-2"), "").unwrap();

    let v = json(&["lab", "list", "--json"]);
    assert_eq!(v[0]["version"], "4.6.4");
    let v = json(&["lab", "extension", "list", "--json"]);
    assert_eq!(v[0]["name"], "w");
    assert_eq!(v[0]["extensions"], serde_json::json!(["w"]));

    let out = run_ok(lab(&["lab", "clean"]));
    assert!(
        stderr(&out).contains("removed 3 leftover"),
        "{}",
        stderr(&out)
    );
    assert!(d.join("lab/4.6.4").is_dir() && d.join("labextensions/.packages/w.json").is_file());
    assert!(!d.join("lab/.download-1").exists() && !d.join("lab/.4.7.0-abc").exists());

    run_ok(lab(&["lab", "extension", "disable", "w", "x:plugin"]));
    run_ok(lab(&["lab", "extension", "enable", "x:plugin"]));
    let page: serde_json::Value = serde_json::from_slice(
        &std::fs::read(config.path().join("labconfig/page_config.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(
        page["disabledExtensions"],
        serde_json::json!({"w": true, "x:plugin": false})
    );

    run_ok(lab(&["lab", "uninstall"]));
    assert!(!d.join("lab").exists() && !d.join("labextensions").exists());
    assert_eq!(json(&["lab", "list", "--json"]), serde_json::json!([]));
}

/// `ganymede mcp` on stdio: newline-delimited JSON-RPC in, answers out.
struct McpClient {
    child: std::process::Child,
    stdin: Option<std::process::ChildStdin>,
    lines: std::io::Lines<std::io::BufReader<std::process::ChildStdout>>,
    next: u64,
}

impl McpClient {
    fn start(cmd: std::process::Command) -> Self {
        let mut c = McpClient::start_bare(cmd);
        let v = c.request(
            "initialize",
            serde_json::json!({"protocolVersion": "2025-06-18", "capabilities": {},
                               "clientInfo": {"name": "cli-test", "version": "1"}}),
        );
        assert_eq!(v["result"]["serverInfo"]["name"], "ganymede", "{v}");
        c.send(serde_json::json!({"jsonrpc": "2.0", "method": "notifications/initialized"}));
        c
    }

    /// The command started, with nothing sent yet.
    fn start_bare(mut cmd: std::process::Command) -> Self {
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .unwrap();
        let stdin = child.stdin.take();
        let lines = std::io::BufReader::new(child.stdout.take().unwrap()).lines();
        McpClient {
            child,
            stdin,
            lines,
            next: 0,
        }
    }

    /// A request as a client on protocol 2026-07-28 sends it: no
    /// `initialize` before it, and who the client is in `_meta`.
    fn inline(&mut self, method: &str, mut params: serde_json::Value) -> serde_json::Value {
        params["_meta"] = serde_json::json!({
            "io.modelcontextprotocol/protocolVersion": "2026-07-28",
            "io.modelcontextprotocol/clientInfo": {"name": "claude-code", "title": "Claude Code", "version": "2.1.331"},
            "io.modelcontextprotocol/clientCapabilities": {"roots": {"listChanged": true},
                                                          "elicitation": {"form": {}, "url": {}}}});
        self.request(method, params)
    }

    fn send(&mut self, v: serde_json::Value) {
        let stdin = self.stdin.as_mut().unwrap();
        writeln!(stdin, "{v}").unwrap();
        stdin.flush().unwrap();
    }

    fn request(&mut self, method: &str, params: serde_json::Value) -> serde_json::Value {
        self.next += 1;
        let id = self.next;
        self.send(
            serde_json::json!({"jsonrpc": "2.0", "id": id, "method": method, "params": params}),
        );
        loop {
            let line = self.lines.next().expect("an answer").unwrap();
            let v: serde_json::Value = serde_json::from_str(&line).unwrap();
            if v["id"] == id {
                return v;
            }
        }
    }

    /// A tool's text, failing on an error.
    fn tool(&mut self, name: &str, args: serde_json::Value) -> String {
        let v = self.request(
            "tools/call",
            serde_json::json!({"name": name, "arguments": args}),
        );
        assert!(
            v.get("error").is_none() && v["result"]["isError"] != true,
            "{v}"
        );
        v["result"]["content"][0]["text"]
            .as_str()
            .unwrap()
            .to_string()
    }

    /// Closes stdin and waits for the command to stop.
    fn finish(mut self) -> std::process::ExitStatus {
        drop(self.stdin.take());
        self.child.wait().unwrap()
    }
}

#[test]
fn mcp_on_stdio_with_its_own_server() {
    let root = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    let mut cmd = ganymede(&["mcp", "--no-execute", "--root-dir"]);
    cmd.arg(root.path())
        .env("JUPYTER_RUNTIME_DIR", state.path().join("runtime"))
        .env("JUPYTER_CONFIG_DIR", state.path().join("config"))
        .env("GANYMEDE_CONFIG_DIR", state.path().join("config"))
        .env("JUPYTER_DATA_DIR", state.path().join("data"));
    let mut mcp = McpClient::start(cmd);
    let out = mcp.tool(
        "notebook_open",
        serde_json::json!({"path": "notes/log.ipynb", "title": "Log"}),
    );
    assert!(out.starts_with("Created notes/log.ipynb"), "{out}");
    mcp.tool("cell_add", serde_json::json!({"source": "First finding."}));
    let v = mcp.request(
        "tools/call",
        serde_json::json!({"name": "cell_run", "arguments": {"source": "1"}}),
    );
    assert!(v.to_string().contains("execution is turned off"), "{v}");
    // The edit is saved when stdin closes, though the save delay hasn't
    // passed.
    assert!(mcp.finish().success());
    let nb: serde_json::Value =
        serde_json::from_slice(&std::fs::read(root.path().join("notes/log.ipynb")).unwrap())
            .unwrap();
    let sources: Vec<String> = nb["cells"]
        .as_array()
        .unwrap()
        .iter()
        .map(|c| match &c["source"] {
            serde_json::Value::Array(a) => a.iter().map(|s| s.as_str().unwrap()).collect(),
            s => s.as_str().unwrap().to_string(),
        })
        .collect();
    assert_eq!(sources, ["# Log", "First finding."]);
}

#[test]
fn mcp_on_stdio_uses_a_running_server() {
    let root = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    std::fs::create_dir(root.path().join("sub")).unwrap();
    std::fs::write(
        root.path().join("sub/a.ipynb"),
        r##"{"cells":[{"cell_type":"markdown","id":"m1","metadata":{},"source":"from disk"}],"metadata":{},"nbformat":4,"nbformat_minor":5}"##,
    )
    .unwrap();
    let env = |c: &mut std::process::Command| {
        c.env("JUPYTER_RUNTIME_DIR", state.path().join("runtime"))
            .env("JUPYTER_CONFIG_DIR", state.path().join("config"))
            .env("GANYMEDE_CONFIG_DIR", state.path().join("config"))
            .env("JUPYTER_DATA_DIR", state.path().join("data"));
    };
    let mut serve = ganymede(&[
        "serve",
        "--mcp",
        "--port",
        "0",
        "--token",
        "secret",
        "--root-dir",
    ]);
    serve
        .arg(root.path())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    env(&mut serve);
    let mut server = serve.spawn().unwrap();
    let mut line = String::new();
    std::io::BufReader::new(server.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();

    // Run from a directory under the server's root: relative paths start
    // there, and a leading / at the server's root.
    let mut cmd = ganymede(&["mcp"]);
    cmd.current_dir(root.path().join("sub"));
    env(&mut cmd);
    let mut mcp = McpClient::start(cmd);
    let out = mcp.tool("notebook_read", serde_json::json!({"path": "a.ipynb"}));
    assert!(out.contains("from disk"), "{out}");
    let out = mcp.tool("notebook_read", serde_json::json!({"path": "/sub/a.ipynb"}));
    assert!(out.contains("from disk"), "{out}");
    let out = mcp.tool("notebooks_list", serde_json::json!({}));
    assert_eq!(out, "a.ipynb\n");
    let out = mcp.tool("notebooks_list", serde_json::json!({"dir": "/"}));
    assert_eq!(out, "/sub/\n");
    // Errors name paths the same way.
    let v = mcp.request(
        "tools/call",
        serde_json::json!({"name": "notebook_read", "arguments": {"path": "nope.ipynb"}}),
    );
    let msg = v["error"]["message"].as_str().unwrap_or_default();
    assert!(msg.starts_with("cannot open nope.ipynb"), "{v}");
    assert!(mcp.finish().success());
    // No second server: `ganymede mcp` wrote no server info file.
    let files = std::fs::read_dir(state.path().join("runtime"))
        .unwrap()
        .filter(|e| {
            e.as_ref()
                .unwrap()
                .file_name()
                .to_string_lossy()
                .ends_with(".json")
        })
        .count();
    assert_eq!(files, 1);
    unsafe {
        kill(server.id() as i32, 15);
    }
    let _ = server.wait();
}

/// `ganymede mcp` finds the Mac app's server (`ganymede_app: true` in its
/// info file) with MCP off (`/mcp` answers 404), starts a server of its
/// own, and that server's `notebook_open` says why it didn't join (#1114).
#[test]
fn mcp_on_stdio_says_why_it_didnt_join_the_apps_server() {
    let root = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    std::fs::write(
        root.path().join("a.ipynb"),
        r##"{"cells":[{"cell_type":"markdown","id":"m1","metadata":{"kernelspec":{"name":"k","display_name":"K"}},"source":"from disk"}],"metadata":{},"nbformat":4,"nbformat_minor":5}"##,
    )
    .unwrap();
    // `ganymede mcp` without `--no-execute` and the like is the one that
    // looks for a server to join; its own server needs a kernelspec.
    std::fs::create_dir_all(state.path().join("data/kernels/k")).unwrap();
    std::fs::write(state.path().join("data/kernels/k/kernel.json"), FAKE_SPEC).unwrap();
    let env = |c: &mut std::process::Command| {
        c.env("JUPYTER_RUNTIME_DIR", state.path().join("runtime"))
            .env("JUPYTER_CONFIG_DIR", state.path().join("config"))
            .env("GANYMEDE_CONFIG_DIR", state.path().join("config"))
            .env("JUPYTER_DATA_DIR", state.path().join("data"))
            .env("JUPYTER_PATH", "")
            .env_remove("XDG_DATA_HOME");
    };
    // A real server with MCP off: its `/mcp` is a 404. Its info file says
    // it is the app's.
    let mut serve = ganymede(&["serve", "--port", "0", "--token", "secret", "--root-dir"]);
    serve
        .arg(root.path())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    env(&mut serve);
    let mut server = serve.spawn().unwrap();
    let mut line = String::new();
    std::io::BufReader::new(server.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let info = state
        .path()
        .join("runtime")
        .join(format!("jpserver-{}.json", server.id()));
    let mut v: serde_json::Value = serde_json::from_slice(&std::fs::read(&info).unwrap()).unwrap();
    assert_eq!(v["ganymede_version"], env!("CARGO_PKG_VERSION"));
    v["ganymede_app"] = serde_json::json!(true);
    std::fs::write(&info, serde_json::to_vec_pretty(&v).unwrap()).unwrap();

    let mut cmd = ganymede(&["mcp", "--root-dir"]);
    cmd.arg(root.path());
    env(&mut cmd);
    let mut mcp = McpClient::start(cmd);
    let out = mcp.tool("notebook_open", serde_json::json!({"path": "a.ipynb"}));
    assert!(out.contains("from disk"), "{out}");
    let note = out
        .lines()
        .find(|l| l.starts_with("Not using Ganymede.app's server"))
        .unwrap_or_else(|| panic!("no note in {out}"));
    assert!(note.contains("MCP is off there"), "{note}");
    assert!(note.contains("Settings › General › MCP"), "{note}");
    assert!(mcp.finish().success());
    unsafe {
        kill(server.id() as i32, 15);
    }
    let _ = server.wait();
}

/// When the server has ended the session (here: it restarted), the
/// proxy starts a new one and the call goes through.
#[test]
fn mcp_on_stdio_starts_a_new_session_when_the_server_ends_one() {
    let root = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    let port = std::net::TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    let start = || {
        let mut serve = ganymede(&["serve", "--mcp", "--token", "secret", "--port"]);
        serve
            .arg(port.to_string())
            .arg("--root-dir")
            .arg(root.path())
            .env("JUPYTER_RUNTIME_DIR", state.path().join("runtime"))
            .env("JUPYTER_CONFIG_DIR", state.path().join("config"))
            .env("GANYMEDE_CONFIG_DIR", state.path().join("config"))
            .env("JUPYTER_DATA_DIR", state.path().join("data"))
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        let mut server = serve.spawn().unwrap();
        let mut line = String::new();
        std::io::BufReader::new(server.stdout.take().unwrap())
            .read_line(&mut line)
            .unwrap();
        server
    };
    let stop = |mut server: std::process::Child| {
        unsafe {
            kill(server.id() as i32, 15);
        }
        server.wait().unwrap();
    };
    let mut server = start();
    let mut cmd = ganymede(&["mcp", "--token", "secret", "--server"]);
    cmd.arg(format!("http://127.0.0.1:{port}/"));
    let mut mcp = McpClient::start(cmd);
    let out = mcp.tool("notebooks_list", serde_json::json!({}));
    assert!(!out.contains("error"), "{out}");
    stop(server);
    server = start();
    std::fs::write(
        root.path().join("after.ipynb"),
        r#"{"cells":[],"metadata":{},"nbformat":4,"nbformat_minor":5}"#,
    )
    .unwrap();
    let out = mcp.tool("notebooks_list", serde_json::json!({}));
    assert!(out.contains("after.ipynb"), "{out}");
    assert!(mcp.finish().success());
    stop(server);
}

/// The environment of a `ganymede mcp` that touches nothing of the
/// developer's, and has the skills on.
fn mcp_isolated(cmd: &mut std::process::Command, state: &std::path::Path) {
    cmd.env("JUPYTER_RUNTIME_DIR", state.join("runtime"))
        .env("JUPYTER_CONFIG_DIR", state.join("config"))
        .env("GANYMEDE_CONFIG_DIR", state.join("config"))
        .env("JUPYTER_DATA_DIR", state.join("data"))
        .env_remove("GANYMEDE_MCP_SKILLS");
}

/// Claude Code on protocol 2026-07-28 opens with `server/discover` and
/// never sends `initialize`: the proxy answers it, then starts the session
/// the next messages need, so the notebook it opens is still open for its
/// next call, and the skills are served (#936).
#[test]
fn mcp_on_stdio_serves_the_skills_to_a_client_that_skips_initialize() {
    use sha2::{Digest, Sha256};
    let root = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    let mut cmd = ganymede(&["mcp", "--no-execute", "--root-dir"]);
    cmd.arg(root.path());
    mcp_isolated(&mut cmd, state.path());
    let mut mcp = McpClient::start_bare(cmd);

    let v = mcp.inline("server/discover", serde_json::json!({}));
    assert!(v.get("error").is_none(), "{v}");
    assert_eq!(
        v["result"]["_meta"]["io.modelcontextprotocol/serverInfo"]["name"], "ganymede",
        "{v}"
    );
    assert!(
        v["result"]["supportedVersions"]
            .as_array()
            .is_some_and(|vs| vs.iter().any(|ver| ver == "2026-07-28")),
        "{v}"
    );
    assert!(
        v["result"]["capabilities"]["extensions"]["io.modelcontextprotocol/skills"].is_object(),
        "{v}"
    );

    let v = mcp.inline("tools/list", serde_json::json!({}));
    let tools = v["result"]["tools"].as_array().expect("tools");
    assert!(tools.iter().any(|t| t["name"] == "notebook_open"), "{v}");

    let v = mcp.inline("skills/list", serde_json::json!({}));
    let skills = v["result"]["skills"].as_array().expect("skills");
    let names: Vec<_> = skills
        .iter()
        .map(|s| s["frontmatter"]["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, ["journal", "page-style"], "{v}");

    let v = mcp.inline(
        "resources/read",
        serde_json::json!({"uri": "skill://journal/SKILL.md"}),
    );
    let text = v["result"]["contents"][0]["text"].as_str().expect("text");
    let entry = skills[0]["resources"]
        .as_array()
        .unwrap()
        .iter()
        .find(|f| f["uri"] == "skill://journal/SKILL.md")
        .unwrap();
    assert_eq!(entry["size"], text.len());
    assert_eq!(
        entry["digest"],
        format!("sha256:{}", hex::encode(Sha256::digest(text.as_bytes())))
    );
    // A file that isn't there.
    let v = mcp.inline(
        "resources/read",
        serde_json::json!({"uri": "skill://journal/né.md"}),
    );
    assert!(
        v["error"]["message"]
            .as_str()
            .unwrap_or_default()
            .contains("no such skill file"),
        "{v}"
    );

    // One session behind all of these: what the first call opened is
    // there for the second, which names no path.
    let out = {
        let v = mcp.inline(
            "tools/call",
            serde_json::json!({"name": "notebook_open",
                               "arguments": {"path": "log.ipynb", "title": "Log"}}),
        );
        v["result"]["content"][0]["text"]
            .as_str()
            .unwrap()
            .to_string()
    };
    assert!(out.starts_with("Created log.ipynb"), "{out}");
    let v = mcp.inline(
        "tools/call",
        serde_json::json!({"name": "cell_add", "arguments": {"source": "A finding."}}),
    );
    assert!(
        v.get("error").is_none() && v["result"]["isError"] != true,
        "{v}"
    );
    // A second `server/discover` on the same stdio connection reuses the
    // active session instead of dropping the open notebook (#937).
    let v = mcp.inline("server/discover", serde_json::json!({}));
    assert!(v.get("error").is_none(), "{v}");
    let v = mcp.inline(
        "tools/call",
        serde_json::json!({"name": "notebook_read", "arguments": {}}),
    );
    assert!(
        v["result"]["content"][0]["text"]
            .as_str()
            .is_some_and(|t| t.contains("A finding.")),
        "{v}"
    );
    assert!(mcp.finish().success());

    let nb: serde_json::Value =
        serde_json::from_slice(&std::fs::read(root.path().join("log.ipynb")).unwrap()).unwrap();
    let cell = nb["cells"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["source"].to_string().contains("A finding."))
        .expect("the cell");
    // The client's name, from its `_meta`, is the provenance.
    assert_eq!(cell["metadata"]["ganymede"]["agent"]["by"], "claude-code");
}

/// With `GANYMEDE_MCP_SKILLS=off` (the journal plugin's setting) the proxy
/// answers `server/discover` itself with "method not found", so Claude
/// Code falls back to `initialize`; that answer doesn't declare the Skills
/// extension, and the skills' methods and files are refused.
#[test]
fn mcp_on_stdio_refuses_discover_with_the_skills_off() {
    let root = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    let mut cmd = ganymede(&["mcp", "--no-execute", "--root-dir"]);
    cmd.arg(root.path());
    mcp_isolated(&mut cmd, state.path());
    cmd.env("GANYMEDE_MCP_SKILLS", "off");
    let mut mcp = McpClient::start_bare(cmd);
    let v = mcp.inline("server/discover", serde_json::json!({}));
    assert_eq!(v["error"]["code"], -32601, "{v}");
    assert_eq!(v["error"]["message"], "Method not found", "{v}");
    // The fallback: `initialize`, whose answer has no skills.
    let v = mcp.request(
        "initialize",
        serde_json::json!({"protocolVersion": "2025-11-25", "capabilities": {},
                           "clientInfo": {"name": "claude-code", "version": "2.1.331"}}),
    );
    assert_eq!(v["result"]["serverInfo"]["name"], "ganymede", "{v}");
    assert!(v["result"]["capabilities"]["tools"].is_object(), "{v}");
    assert!(
        v["result"]["capabilities"]["extensions"]["io.modelcontextprotocol/skills"].is_null(),
        "{v}"
    );
    mcp.send(serde_json::json!({"jsonrpc": "2.0", "method": "notifications/initialized"}));
    for (method, params, code) in [
        ("skills/list", serde_json::json!({}), -32601),
        (
            "skills/get",
            serde_json::json!({"uri": "skill://journal/SKILL.md"}),
            -32601,
        ),
        (
            "resources/read",
            serde_json::json!({"uri": "skill://journal/SKILL.md"}),
            -32002,
        ),
    ] {
        let v = mcp.request(method, params);
        assert_eq!(v["error"]["code"], code, "{method}: {v}");
    }
    let out = mcp.tool("notebooks_list", serde_json::json!({}));
    assert!(!out.contains("error"), "{out}");
    assert!(mcp.finish().success());
}

/// A client without `initialize` on a server rooted above its folder gets
/// the folder as an `initialize` client does: the session the proxy starts
/// for it names the folder (#936).
#[test]
fn mcp_on_stdio_names_the_folder_for_a_client_that_skips_initialize() {
    let root = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    std::fs::create_dir(root.path().join("sub")).unwrap();
    std::fs::write(
        root.path().join("sub/a.ipynb"),
        r##"{"cells":[{"cell_type":"markdown","id":"m1","metadata":{},"source":"from disk"}],"metadata":{},"nbformat":4,"nbformat_minor":5}"##,
    )
    .unwrap();
    let mut serve = ganymede(&[
        "serve",
        "--mcp",
        "--port",
        "0",
        "--token",
        "secret",
        "--root-dir",
    ]);
    serve
        .arg(root.path())
        .stdout(Stdio::piped())
        .stderr(Stdio::null());
    mcp_isolated(&mut serve, state.path());
    let mut server = serve.spawn().unwrap();
    let mut line = String::new();
    std::io::BufReader::new(server.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();

    let mut cmd = ganymede(&["mcp"]);
    cmd.current_dir(root.path().join("sub"));
    mcp_isolated(&mut cmd, state.path());
    let mut mcp = McpClient::start_bare(cmd);
    let v = mcp.inline("server/discover", serde_json::json!({}));
    assert!(v.get("error").is_none(), "{v}");
    let v = mcp.inline(
        "tools/call",
        serde_json::json!({"name": "notebook_read", "arguments": {"path": "a.ipynb"}}),
    );
    assert!(v.to_string().contains("from disk"), "{v}");
    let v = mcp.inline(
        "tools/call",
        serde_json::json!({"name": "notebooks_list", "arguments": {}}),
    );
    assert_eq!(v["result"]["content"][0]["text"], "a.ipynb\n", "{v}");
    assert!(mcp.finish().success());
    unsafe {
        kill(server.id() as i32, 15);
    }
    server.wait().unwrap();
}

/// Inline requests that arrive together start one session and go in it.
#[test]
fn mcp_on_stdio_starts_one_session_for_inline_requests() {
    let fake = std::sync::Arc::new(std::sync::Mutex::new(FakeMcp::default()));
    let mut cmd = ganymede(&["mcp", "--server"]);
    cmd.arg(FakeMcp::serve(fake.clone()));
    cmd.env_remove("GANYMEDE_MCP_SKILLS");
    let mut mcp = McpClient::start_bare(cmd);
    for id in 100..104 {
        mcp.send(
            serde_json::json!({"jsonrpc": "2.0", "id": id, "method": "tools/call",
            "params": {"name": "notebooks_list", "arguments": {}, "_meta": {
                "io.modelcontextprotocol/protocolVersion": "2026-07-28",
                "io.modelcontextprotocol/clientInfo": {"name": "claude-code", "version": "1"}}}}),
        );
    }
    let mut seen = 0;
    while seen < 4 {
        let line = mcp.lines.next().expect("an answer").unwrap();
        let v: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert_eq!(v["result"]["content"][0]["text"], "in s1", "{v}");
        seen += 1;
    }
    let f = fake.lock().unwrap();
    assert_eq!(f.inits, 1, "one session for four first requests");
    // They went in that session, in the version it settled on, without
    // the keys that would make the server answer each on its own.
    assert_eq!(f.calls, vec![("2025-06-18".to_string(), false); 4]);
    drop(f);
    // The server ends the session: the next inline request starts another.
    fake.lock().unwrap().sessions.clear();
    let v = mcp.inline(
        "tools/call",
        serde_json::json!({"name": "notebooks_list", "arguments": {}}),
    );
    assert_eq!(v["result"]["content"][0]["text"], "in s2", "{v}");
    assert!(mcp.finish().success());
}

/// A stand-in MCP server for the proxy's reconnects: it hands out session
/// ids, forgets them all on `end_sessions`, and can refuse the next
/// `initialize`s or answer them slowly.
#[derive(Default)]
struct FakeMcp {
    sessions: Vec<String>,
    started: usize,
    /// `initialize`s received, refused ones too.
    inits: usize,
    refuse_init: usize,
    slow_init: bool,
    /// The `MCP-Protocol-Version` of each `tools/call`, and whether its
    /// body still had a 2026-07-28 handshake key in `_meta`.
    calls: Vec<(String, bool)>,
    /// `Mcp-Session-Id` of each `DELETE` request received.
    deletes: Vec<Option<String>>,
}

impl FakeMcp {
    /// Serves on a loopback port; returns its `/` URL.
    fn serve(state: std::sync::Arc<std::sync::Mutex<FakeMcp>>) -> String {
        let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/", listener.local_addr().unwrap());
        std::thread::spawn(move || {
            for conn in listener.incoming() {
                let state = state.clone();
                std::thread::spawn(move || {
                    let _ = FakeMcp::connection(conn.unwrap(), &state);
                });
            }
        });
        url
    }

    fn connection(
        conn: std::net::TcpStream,
        state: &std::sync::Mutex<FakeMcp>,
    ) -> std::io::Result<()> {
        use std::io::Read;
        let mut write = conn.try_clone()?;
        let mut read = std::io::BufReader::new(conn);
        loop {
            let mut start = String::new();
            if read.read_line(&mut start)? == 0 {
                return Ok(());
            }
            let (mut len, mut session) = (0usize, None::<String>);
            let mut version = String::new();
            loop {
                let mut h = String::new();
                read.read_line(&mut h)?;
                let h = h.trim_end();
                if h.is_empty() {
                    break;
                }
                let (k, v) = h.split_once(':').unwrap();
                match k.to_ascii_lowercase().as_str() {
                    "content-length" => len = v.trim().parse().unwrap(),
                    "mcp-session-id" => session = Some(v.trim().to_string()),
                    "mcp-protocol-version" => version = v.trim().to_string(),
                    _ => {}
                }
            }
            let mut body = vec![0; len];
            read.read_exact(&mut body)?;
            let (status, headers, body) = if start.starts_with("POST") {
                let msg: serde_json::Value = serde_json::from_slice(&body).unwrap();
                // Slow outside the lock, so other calls get their 404 while
                // the new session is starting.
                let slow = msg["method"] == "initialize" && state.lock().unwrap().slow_init;
                if slow {
                    std::thread::sleep(std::time::Duration::from_millis(500));
                }
                let mut f = state.lock().unwrap();
                if msg["method"] == "tools/call" {
                    let leaked = msg.to_string().contains("io.modelcontextprotocol/");
                    f.calls.push((version, leaked));
                }
                f.answer(&msg, session)
            } else if start.starts_with("DELETE") {
                state.lock().unwrap().deletes.push(session);
                (202, String::new(), String::new())
            } else {
                (200, String::new(), String::new())
            };
            write!(
                write,
                "HTTP/1.1 {status} X\r\nContent-Type: application/json\r\n{headers}Content-Length: {}\r\n\r\n{body}",
                body.len()
            )?;
        }
    }

    fn answer(
        &mut self,
        msg: &serde_json::Value,
        session: Option<String>,
    ) -> (u16, String, String) {
        let reply = |result: serde_json::Value| {
            serde_json::json!({"jsonrpc": "2.0", "id": msg["id"], "result": result}).to_string()
        };
        match msg["method"].as_str().unwrap() {
            "initialize" => {
                assert!(session.is_none(), "initialize sent in a session");
                self.inits += 1;
                if self.refuse_init > 0 {
                    self.refuse_init -= 1;
                    return (503, String::new(), String::new());
                }
                self.started += 1;
                let id = format!("s{}", self.started);
                self.sessions.push(id.clone());
                let result = serde_json::json!({"protocolVersion": "2025-06-18",
                    "capabilities": {}, "serverInfo": {"name": "ganymede", "version": "0"}});
                (200, format!("Mcp-Session-Id: {id}\r\n"), reply(result))
            }
            _ => match session {
                None => (400, String::new(), "no session".into()),
                Some(s) if !self.sessions.contains(&s) => (404, String::new(), String::new()),
                Some(_) if msg.get("id").is_none() => (202, String::new(), String::new()),
                Some(s) => {
                    let text = format!("in {s}");
                    let result = serde_json::json!({"content": [{"type": "text", "text": text}]});
                    (200, String::new(), reply(result))
                }
            },
        }
    }
}

/// A failed start of a new session doesn't leave the proxy without one:
/// the next call starts it again.
#[test]
fn mcp_on_stdio_recovers_when_a_new_session_fails_to_start() {
    let fake = std::sync::Arc::new(std::sync::Mutex::new(FakeMcp::default()));
    let mut cmd = ganymede(&["mcp", "--server"]);
    cmd.arg(FakeMcp::serve(fake.clone()));
    let mut mcp = McpClient::start(cmd);
    assert_eq!(mcp.tool("notebooks_list", serde_json::json!({})), "in s1");
    {
        let mut f = fake.lock().unwrap();
        f.sessions.clear();
        f.refuse_init = 1;
    }
    let v = mcp.request(
        "tools/call",
        serde_json::json!({"name": "notebooks_list", "arguments": {}}),
    );
    assert!(v.to_string().contains("503"), "{v}");
    assert_eq!(mcp.tool("notebooks_list", serde_json::json!({})), "in s2");
    assert!(mcp.finish().success());
}

/// Calls sent while the proxy starts a new session wait for it instead of
/// going without one, and only one new session is started.
#[test]
fn mcp_on_stdio_calls_during_a_reconnect_wait_for_it() {
    let fake = std::sync::Arc::new(std::sync::Mutex::new(FakeMcp::default()));
    let mut cmd = ganymede(&["mcp", "--server"]);
    cmd.arg(FakeMcp::serve(fake.clone()));
    let mut mcp = McpClient::start(cmd);
    {
        let mut f = fake.lock().unwrap();
        f.sessions.clear();
        f.slow_init = true;
    }
    for id in 100..103 {
        mcp.send(
            serde_json::json!({"jsonrpc": "2.0", "id": id, "method": "tools/call",
            "params": {"name": "notebooks_list", "arguments": {}}}),
        );
        // The first call is in its reconnect by the time the others go.
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
    let mut answers = Vec::new();
    while answers.len() < 3 {
        let line = mcp.lines.next().expect("an answer").unwrap();
        answers.push(serde_json::from_str::<serde_json::Value>(&line).unwrap());
    }
    for v in &answers {
        assert_eq!(v["result"]["content"][0]["text"], "in s2", "{v}");
    }
    assert_eq!(fake.lock().unwrap().started, 2);
    assert!(mcp.finish().success());
}

/// When starting a new session fails, the calls that were waiting for it
/// fail too, rather than each trying again in turn; a later call tries
/// again.
#[test]
fn mcp_on_stdio_calls_waiting_on_a_failed_reconnect_fail_together() {
    let fake = std::sync::Arc::new(std::sync::Mutex::new(FakeMcp::default()));
    let mut cmd = ganymede(&["mcp", "--server"]);
    cmd.arg(FakeMcp::serve(fake.clone()));
    let mut mcp = McpClient::start(cmd);
    {
        let mut f = fake.lock().unwrap();
        f.sessions.clear();
        f.slow_init = true;
        f.refuse_init = 10;
    }
    for id in 100..103 {
        mcp.send(
            serde_json::json!({"jsonrpc": "2.0", "id": id, "method": "tools/call",
            "params": {"name": "notebooks_list", "arguments": {}}}),
        );
        std::thread::sleep(std::time::Duration::from_millis(100));
    }
    for _ in 0..3 {
        let line = mcp.lines.next().expect("an answer").unwrap();
        let v: serde_json::Value = serde_json::from_str(&line).unwrap();
        assert!(v.get("error").is_some(), "{v}");
    }
    // The client's initialize, then one try for all three calls.
    assert_eq!(fake.lock().unwrap().inits, 2);
    {
        let mut f = fake.lock().unwrap();
        f.slow_init = false;
        f.refuse_init = 0;
    }
    assert_eq!(mcp.tool("notebooks_list", serde_json::json!({})), "in s2");
    assert!(mcp.finish().success());
}

/// Requests still running when stdin closes are answered, and
/// SIGTERM saves open notebooks as stdin closing does.
#[test]
fn mcp_on_stdio_finishes_requests_and_saves_on_sigterm() {
    let root = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    let cmd = || {
        let mut cmd = ganymede(&["mcp", "--no-execute", "--root-dir"]);
        cmd.arg(root.path())
            .env("JUPYTER_RUNTIME_DIR", state.path().join("runtime"))
            .env("JUPYTER_CONFIG_DIR", state.path().join("config"))
            .env("GANYMEDE_CONFIG_DIR", state.path().join("config"))
            .env("JUPYTER_DATA_DIR", state.path().join("data"));
        cmd
    };
    let sources = |name: &str| -> Vec<String> {
        let nb: serde_json::Value =
            serde_json::from_slice(&std::fs::read(root.path().join(name)).unwrap()).unwrap();
        nb["cells"]
            .as_array()
            .unwrap()
            .iter()
            .map(|c| match &c["source"] {
                serde_json::Value::Array(a) => a.iter().map(|s| s.as_str().unwrap()).collect(),
                s => s.as_str().unwrap().to_string(),
            })
            .collect()
    };

    // Two notes sent without waiting, then EOF without reading.
    let mut mcp = McpClient::start(cmd());
    mcp.tool("notebook_open", serde_json::json!({"path": "a.ipynb"}));
    for (i, src) in ["one", "two"].into_iter().enumerate() {
        mcp.send(
            serde_json::json!({"jsonrpc": "2.0", "id": 10 + i, "method": "tools/call",
            "params": {"name": "cell_add", "arguments": {"source": src}}}),
        );
    }
    drop(mcp.stdin.take());
    let mut answered = Vec::new();
    for line in mcp.lines.by_ref() {
        let v: serde_json::Value = serde_json::from_str(&line.unwrap()).unwrap();
        assert!(v.get("error").is_none(), "{v}");
        answered.push(v["id"].as_u64().unwrap());
    }
    answered.sort();
    assert_eq!(answered, [10, 11]);
    assert!(mcp.child.wait().unwrap().success());
    let mut got = sources("a.ipynb");
    got.sort();
    assert_eq!(got, ["one", "two"]);

    // SIGTERM within the save delay.
    let mut mcp = McpClient::start(cmd());
    mcp.tool("notebook_open", serde_json::json!({"path": "b.ipynb"}));
    mcp.tool("cell_add", serde_json::json!({"source": "kept"}));
    unsafe {
        kill(mcp.child.id() as i32, 15);
    }
    mcp.child.wait().unwrap();
    assert_eq!(sources("b.ipynb"), ["kept"]);
}

/// `ganymede mcp watch` reuses one MCP session across polls and closes it
/// with `DELETE` on SIGTERM (#763).
#[cfg(unix)]
#[test]
fn mcp_watch_reuses_session_and_deletes_on_sigterm() {
    let fake = std::sync::Arc::new(std::sync::Mutex::new(FakeMcp::default()));
    let url = FakeMcp::serve(fake.clone());
    struct KillOnDrop(Option<std::process::Child>);
    impl Drop for KillOnDrop {
        fn drop(&mut self) {
            if let Some(mut c) = self.0.take() {
                let _ = c.kill();
                let _ = c.wait();
            }
        }
    }
    let mut child = KillOnDrop(Some(
        ganymede(&["mcp", "watch", "--every", "1", "--settle", "0", "--server"])
            .arg(&url)
            .stdout(Stdio::null())
            .stderr(Stdio::piped())
            .spawn()
            .unwrap(),
    ));
    let deadline = std::time::Instant::now() + std::time::Duration::from_secs(10);
    while fake.lock().unwrap().calls.len() < 2 {
        assert!(
            std::time::Instant::now() < deadline,
            "watch did not complete 2 polls in time"
        );
        std::thread::sleep(std::time::Duration::from_millis(50));
    }
    let pid = child.0.as_ref().unwrap().id();
    unsafe {
        kill(pid as i32, 15);
    }
    let out = child.0.take().unwrap().wait_with_output().unwrap();
    assert_eq!(
        out.status.code(),
        Some(143),
        "expected SIGTERM exit code 143, stderr: {}",
        stderr(&out)
    );
    let f = fake.lock().unwrap();
    assert_eq!(f.inits, 1, "expected exactly 1 initialize across polls");
    assert!(
        f.calls.len() >= 2,
        "expected >= 2 polls, got {}",
        f.calls.len()
    );
    assert_eq!(
        f.deletes,
        vec![Some("s1".to_string())],
        "expected 1 DELETE for session s1 on SIGTERM"
    );
}

/// `ganymede mcp call` calls a tool on an agent's own server, found by
/// its announcement file, for hooks; with no server it fails (#315).
#[test]
fn mcp_call_reaches_an_agents_own_server() {
    let root = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    let env = |c: &mut std::process::Command| {
        c.env("JUPYTER_RUNTIME_DIR", state.path().join("runtime"))
            .env("JUPYTER_CONFIG_DIR", state.path().join("config"))
            .env("GANYMEDE_CONFIG_DIR", state.path().join("config"))
            .env("JUPYTER_DATA_DIR", state.path().join("data"))
            .env_remove("JUPYTER_TOKEN");
    };
    let call = |args: &[&str]| {
        let mut c = ganymede(&["mcp", "call"]);
        c.args(args).current_dir(root.path());
        env(&mut c);
        c.output().unwrap()
    };
    let out = call(&["notebooks_list"]);
    assert!(!out.status.success());
    assert!(
        String::from_utf8_lossy(&out.stderr).contains("no server"),
        "{out:?}"
    );

    let mut cmd = ganymede(&["mcp", "--no-execute", "--root-dir"]);
    cmd.arg(root.path());
    env(&mut cmd);
    let mut mcp = McpClient::start(cmd);
    let opened = mcp.tool(
        "notebook_open",
        serde_json::json!({"path": "j.ipynb", "title": "J"}),
    );
    let mark = opened
        .lines()
        .find_map(|l| l.strip_prefix("@@read "))
        .unwrap()
        .to_string();
    // A hook records a step for the agent, then asks what changed.
    let args = serde_json::json!({"path": "j.ipynb", "source": "$ ls", "mode": "recorded",
                                  "mark": mark});
    let out = call(&["cell_add", &args.to_string(), "--client", "hook"]);
    assert!(out.status.success(), "{out:?}");
    assert!(String::from_utf8_lossy(&out.stdout).starts_with("Added cell"));
    let args = serde_json::json!({"path": "j.ipynb", "since": mark});
    let out = call(&["notebook_read", &args.to_string()]);
    assert!(
        String::from_utf8_lossy(&out.stdout).starts_with("No changes by others"),
        "{out:?}"
    );
    // A tool's error exits 1 with its message.
    let out = call(&["cell_delete", r#"{"path": "j.ipynb", "id": "nope"}"#]);
    assert_eq!(out.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&out.stdout).contains("no cell nope"));
    assert!(mcp.finish().success());
    // The announcement goes with the server.
    let left: Vec<_> = std::fs::read_dir(state.path().join("runtime"))
        .unwrap()
        .flatten()
        .filter(|e| e.file_name().to_string_lossy().starts_with("ganymede-mcp-"))
        .collect();
    assert!(left.is_empty(), "{left:?}");
}

/// `ganymede serve --check-for-updates` hands the server its update check
/// (#956): `/api/update` says it is on, and the check runs. The check
/// goes through a proxy that refuses connections, so nothing leaves this
/// machine and the check fails at once.
#[test]
fn serve_hands_the_server_its_update_check() {
    let root = tempfile::tempdir().unwrap();
    let mut child = ganymede(&[
        "serve",
        "--check-for-updates",
        "--port",
        "0",
        "--token",
        "secret",
        "--root-dir",
    ])
    .arg(root.path())
    .env("HTTPS_PROXY", "http://127.0.0.1:1")
    .env("ALL_PROXY", "http://127.0.0.1:1")
    .env_remove("NO_PROXY")
    .env_remove("no_proxy")
    .stdout(Stdio::piped())
    .stderr(Stdio::null())
    .spawn()
    .unwrap();
    let mut line = String::new();
    std::io::BufReader::new(child.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let base = line.trim().split('?').next().unwrap().to_string();
    let v = update_status(&base);
    unsafe {
        kill(child.id() as i32, 15);
    }
    assert!(child.wait().unwrap().success(), "clean exit on SIGTERM");
    assert_eq!(v["enabled"], true, "{v}");
    assert_eq!(v["running"], env!("GANYMEDE_VERSION"), "{v}");
    if v["main_build"] == false {
        assert_eq!(v["last_check_failed"], true, "the check ran: {v}");
    }
}

#[cfg(unix)]
mod login_shell_path_tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    use std::path::{Path, PathBuf};

    fn write_exec(path: &Path, script: &str) {
        std::fs::write(path, format!("#!/bin/sh\n{script}\n")).unwrap();
        std::fs::set_permissions(path, std::fs::Permissions::from_mode(0o755)).unwrap();
    }

    fn setup_probe(tmp: &Path) -> (PathBuf, PathBuf, PathBuf, String) {
        let bin_dir = tmp.join("login-bin");
        std::fs::create_dir_all(&bin_dir).unwrap();
        let probe_out = tmp.join("probe-path.txt");
        write_exec(
            &bin_dir.join("ganymede-probe-kernel"),
            r#"printf '%s' "$PATH" > "$GANYMEDE_PROBE_OUT"
exit 1"#,
        );
        let ks_root = tmp.join("ks");
        let spec_dir = ks_root.join("kernels").join("probe");
        std::fs::create_dir_all(&spec_dir).unwrap();
        std::fs::write(
            spec_dir.join("kernel.json"),
            r#"{"argv":["ganymede-probe-kernel","{connection_file}"],"display_name":"Probe","language":"none"}"#,
        )
        .unwrap();
        let login_path = format!("{}:/usr/bin:/bin", bin_dir.display());
        let shell = tmp.join("fake-shell");
        write_exec(&shell, &format!("printf '%s' '{login_path}'"));
        (ks_root, probe_out, shell, login_path)
    }

    fn post_start_probe_kernel(base: &str) {
        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let http = reqwest::Client::new();
            let _ = http
                .post(format!("{base}api/kernels"))
                .header("Authorization", "token secret")
                .json(&serde_json::json!({"name": "probe"}))
                .send()
                .await
                .unwrap();
        });
    }

    /// `--path-from-login-shell` replaces the server's `PATH` with the
    /// login shell's answer so a kernel named only on that `PATH` launches
    /// and inherits it, and logs the source without the value (#999).
    #[test]
    fn serve_path_from_login_shell_adopts_shell_path_for_kernels() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("root");
        std::fs::create_dir(&root).unwrap();
        let log_file = tmp.path().join("server.log");
        let (ks_root, probe_out, shell, login_path) = setup_probe(tmp.path());

        let mut child = KillOnDrop(
            ganymede(&[
                "serve",
                "--path-from-login-shell",
                "--port",
                "0",
                "--token",
                "secret",
                "--startup-timeout",
                "5",
            ])
            .arg("--root-dir")
            .arg(&root)
            .arg("--kernelspec-root")
            .arg(&ks_root)
            .arg("--log-file")
            .arg(&log_file)
            .env("SHELL", &shell)
            .env("PATH", "/usr/bin:/bin")
            .env("GANYMEDE_PROBE_OUT", &probe_out)
            .env("JUPYTER_RUNTIME_DIR", tmp.path().join("runtime"))
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
        );
        let mut line = String::new();
        std::io::BufReader::new(child.0.stdout.take().unwrap())
            .read_line(&mut line)
            .unwrap();
        let base = line.trim().split('?').next().unwrap().to_string();
        post_start_probe_kernel(&base);
        unsafe {
            kill(child.0.id() as i32, 15);
        }
        assert!(child.0.wait().unwrap().success(), "clean exit on SIGTERM");

        assert_eq!(
            std::fs::read_to_string(&probe_out)
                .expect("kernel on login-shell PATH should have run"),
            login_path
        );
        let log = std::fs::read_to_string(&log_file).unwrap();
        assert!(log.contains("PATH from login shell"), "{log}");
        assert!(
            !log.contains(&login_path),
            "log must never print PATH value: {log}"
        );
    }

    /// `path_from_login_shell = true` in `ganymede.toml` turns it on
    /// without the CLI flag (#999).
    #[test]
    fn serve_path_from_login_shell_enabled_by_config_file() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("root");
        std::fs::create_dir(&root).unwrap();
        let log_file = tmp.path().join("server.log");
        let cfg_file = tmp.path().join("ganymede.toml");
        std::fs::write(&cfg_file, "path_from_login_shell = true\n").unwrap();
        let (ks_root, probe_out, shell, login_path) = setup_probe(tmp.path());

        let mut child = KillOnDrop(
            ganymede(&[
                "serve",
                "--port",
                "0",
                "--token",
                "secret",
                "--startup-timeout",
                "5",
            ])
            .arg("--config")
            .arg(&cfg_file)
            .arg("--root-dir")
            .arg(&root)
            .arg("--kernelspec-root")
            .arg(&ks_root)
            .arg("--log-file")
            .arg(&log_file)
            .env("SHELL", &shell)
            .env("PATH", "/usr/bin:/bin")
            .env("GANYMEDE_PROBE_OUT", &probe_out)
            .env("JUPYTER_RUNTIME_DIR", tmp.path().join("runtime"))
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
        );
        let mut line = String::new();
        std::io::BufReader::new(child.0.stdout.take().unwrap())
            .read_line(&mut line)
            .unwrap();
        let base = line.trim().split('?').next().unwrap().to_string();
        post_start_probe_kernel(&base);
        unsafe {
            kill(child.0.id() as i32, 15);
        }
        assert!(child.0.wait().unwrap().success(), "clean exit on SIGTERM");

        assert_eq!(
            std::fs::read_to_string(&probe_out)
                .expect("kernel on login-shell PATH should have run"),
            login_path
        );
        let log = std::fs::read_to_string(&log_file).unwrap();
        assert!(log.contains("PATH from login shell"), "{log}");
        assert!(
            !log.contains(&login_path),
            "log must never print PATH value: {log}"
        );
    }

    /// A failing login shell keeps the inherited PATH, logs one warning
    /// saying why, and logs `PATH inherited` without the PATH value.
    #[test]
    fn serve_path_from_login_shell_failure_warns_and_keeps_inherited() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("root");
        std::fs::create_dir(&root).unwrap();
        let log_file = tmp.path().join("server.log");
        let shell = tmp.path().join("fail-shell");
        write_exec(&shell, "exit 9");
        let inherited = "/inherited/sentinel/bin:/usr/bin:/bin";

        let mut child = KillOnDrop(
            ganymede(&[
                "serve",
                "--path-from-login-shell",
                "--port",
                "0",
                "--token",
                "secret",
            ])
            .arg("--root-dir")
            .arg(&root)
            .arg("--log-file")
            .arg(&log_file)
            .env("SHELL", &shell)
            .env("PATH", inherited)
            .env("JUPYTER_RUNTIME_DIR", tmp.path().join("runtime"))
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
        );
        let mut line = String::new();
        std::io::BufReader::new(child.0.stdout.take().unwrap())
            .read_line(&mut line)
            .unwrap();
        assert!(line.contains("http://"), "{line}");
        unsafe {
            kill(child.0.id() as i32, 15);
        }
        assert!(child.0.wait().unwrap().success(), "clean exit on SIGTERM");

        let log = std::fs::read_to_string(&log_file).unwrap();
        assert!(log.contains("WARN"), "{log}");
        assert!(log.contains("keeping inherited PATH"), "{log}");
        assert!(log.contains("PATH inherited"), "{log}");
        assert!(
            !log.contains("/inherited/sentinel/bin"),
            "log must never print PATH value: {log}"
        );
    }

    /// Off by default: `$SHELL` is never run and the server logs
    /// `PATH inherited`.
    #[test]
    fn serve_default_logs_inherited_path_without_running_shell() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("root");
        std::fs::create_dir(&root).unwrap();
        let log_file = tmp.path().join("server.log");
        let ran_marker = tmp.path().join("shell-ran");
        let shell = tmp.path().join("sentinel-shell");
        write_exec(&shell, &format!("touch '{}'\nexit 1", ran_marker.display()));
        let inherited = "/inherited/sentinel/bin:/usr/bin:/bin";

        let mut child = KillOnDrop(
            ganymede(&["serve", "--port", "0", "--token", "secret"])
                .arg("--root-dir")
                .arg(&root)
                .arg("--log-file")
                .arg(&log_file)
                .env("SHELL", &shell)
                .env("PATH", inherited)
                .env("JUPYTER_RUNTIME_DIR", tmp.path().join("runtime"))
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .spawn()
                .unwrap(),
        );
        let mut line = String::new();
        std::io::BufReader::new(child.0.stdout.take().unwrap())
            .read_line(&mut line)
            .unwrap();
        assert!(line.contains("http://"), "{line}");
        unsafe {
            kill(child.0.id() as i32, 15);
        }
        assert!(child.0.wait().unwrap().success(), "clean exit on SIGTERM");

        assert!(!ran_marker.exists(), "shell should not run when off");
        let log = std::fs::read_to_string(&log_file).unwrap();
        assert!(log.contains("PATH inherited"), "{log}");
        assert!(!log.contains("PATH from login shell"), "{log}");
        assert!(
            !log.contains("/inherited/sentinel/bin"),
            "log must never print PATH value: {log}"
        );
    }
}

/// `ganymede mcp call` run from inside a mounted subfolder discovers a running
/// multi-root `ganymede serve --mount ... --mcp` server via `ServerInfo.mounts`
/// and scopes relative paths via `ganymede/dir` while `/` reaches sibling mounts.
#[cfg(unix)]
#[test]
fn mcp_call_discovers_multi_root_server_and_scopes_dir_meta() {
    let tmp = tempfile::tempdir().unwrap();
    let runtime = tmp.path().join("runtime");
    let work = tmp.path().join("work");
    let work_sub = work.join("sub");
    let docs = tmp.path().join("docs");
    std::fs::create_dir_all(&runtime).unwrap();
    std::fs::create_dir_all(&work_sub).unwrap();
    std::fs::create_dir_all(&docs).unwrap();

    let nb = serde_json::json!({
        "nbformat": 4,
        "nbformat_minor": 5,
        "metadata": {},
        "cells": [{
            "cell_type": "code",
            "id": "c1",
            "source": "multi_root_cli_marker",
            "metadata": {},
            "outputs": [],
            "execution_count": null
        }]
    });
    std::fs::write(work_sub.join("local.ipynb"), nb.to_string()).unwrap();
    std::fs::write(docs.join("guide.ipynb"), nb.to_string()).unwrap();

    let mut server = ganymede(&["serve", "--port", "0", "--token", "secret", "--mcp"])
        .arg("--mount")
        .arg(format!("Work={}", work.display()))
        .arg("--mount")
        .arg(format!("Docs={}", docs.display()))
        .env("JUPYTER_RUNTIME_DIR", &runtime)
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
        .unwrap();

    let mut line = String::new();
    std::io::BufReader::new(server.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    assert!(line.contains("http://"), "server did not start: {line}");

    // Relative list from inside Work/sub sees only Work/sub's notebooks.
    let list_out = ganymede(&["mcp", "--root-dir"])
        .arg(&work_sub)
        .args(["call", "notebooks_list", "{}"])
        .env("JUPYTER_RUNTIME_DIR", &runtime)
        .output()
        .unwrap();
    assert!(
        list_out.status.success(),
        "mcp call notebooks_list failed: stderr={}",
        String::from_utf8_lossy(&list_out.stderr)
    );
    assert_eq!(String::from_utf8_lossy(&list_out.stdout), "local.ipynb\n");

    // Leading `/` reaches across to sibling mount Docs.
    let read_out = ganymede(&["mcp", "--root-dir"])
        .arg(&work_sub)
        .args(["call", "notebook_read", r#"{"path":"/Docs/guide.ipynb"}"#])
        .env("JUPYTER_RUNTIME_DIR", &runtime)
        .output()
        .unwrap();
    assert!(
        read_out.status.success(),
        "mcp call notebook_read failed: stderr={}",
        String::from_utf8_lossy(&read_out.stderr)
    );
    assert!(
        String::from_utf8_lossy(&read_out.stdout).contains("multi_root_cli_marker"),
        "stdout={}",
        String::from_utf8_lossy(&read_out.stdout)
    );

    unsafe {
        kill(server.id() as i32, 15);
    }
    server.wait().unwrap();
}
