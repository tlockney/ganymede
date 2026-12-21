//! `ganymede ui`: offline, a stand-in ganymede-ui install under
//! `GANYMEDE_DATA_DIR` served at `/` behind the printed URL's login; and,
//! with `GANYMEDE_E2E_UI=1` (CI's e2e job sets it), `ganymede ui install`
//! downloading the real release from GitHub.

mod common;

use common::*;
use std::io::BufRead;
use std::path::Path;
use std::process::Stdio;

fn fake_install(data: &Path, version: &str) {
    let dir = data.join("ui").join(version);
    std::fs::create_dir_all(&dir).unwrap();
    std::fs::write(
        dir.join("index.html"),
        format!("<!doctype html><title>ganymede-ui {version}</title>"),
    )
    .unwrap();
}

#[test]
fn ui_serves_the_newest_install_and_logs_in() {
    let data = tempfile::tempdir().unwrap();
    let state = tempfile::tempdir().unwrap();
    let root = tempfile::tempdir().unwrap();
    fake_install(data.path(), "0.1.0");
    fake_install(data.path(), "0.2.0");

    let out = run_ok(ganymede(&["ui", "list"]).env("GANYMEDE_DATA_DIR", data.path()));
    let versions: Vec<_> = stdout(&out)
        .lines()
        .map(|l| l.split_whitespace().next().unwrap().to_string())
        .collect();
    assert_eq!(versions, ["0.2.0", "0.1.0"]);

    let mut child = KillOnDrop(
        ganymede(&["ui", "--no-browser", "--port", "0"])
            .arg("--root-dir")
            .arg(root.path())
            .current_dir(root.path())
            .env("GANYMEDE_DATA_DIR", data.path())
            .env("JUPYTER_CONFIG_DIR", state.path().join("config"))
            .env("GANYMEDE_CONFIG_DIR", state.path().join("config"))
            .env("JUPYTER_RUNTIME_DIR", state.path().join("runtime"))
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap(),
    );
    let mut line = String::new();
    std::io::BufReader::new(child.0.stdout.take().unwrap())
        .read_line(&mut line)
        .unwrap();
    let url = line.trim().to_string();
    let (page, token) = url.split_once("?token=").expect(&url);
    assert!(page.ends_with('/'), "{url}");
    assert!(!token.is_empty(), "{url}");

    let rt = tokio::runtime::Runtime::new().unwrap();
    rt.block_on(async {
        let http = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .build()
            .unwrap();
        let r = http.get(&url).send().await.unwrap();
        assert_eq!(r.status(), 302);
        let cookie = r
            .headers()
            .get_all("set-cookie")
            .iter()
            .map(|v| v.to_str().unwrap())
            .find(|c| c.starts_with("username-"))
            .expect("login cookie")
            .split(';')
            .next()
            .unwrap()
            .to_string();

        // The newest install, with the `_xsrf` cookie the app needs.
        let r = http
            .get(page)
            .header("Cookie", &cookie)
            .send()
            .await
            .unwrap();
        assert_eq!(r.status(), 200);
        assert!(r
            .headers()
            .get_all("set-cookie")
            .iter()
            .any(|c| c.to_str().unwrap().starts_with("_xsrf=")));
        let body = r.text().await.unwrap();
        assert!(body.contains("ganymede-ui 0.2.0"), "{body}");
    });
}

#[test]
fn ui_without_install_says_how_to_install() {
    let data = tempfile::tempdir().unwrap();
    let runtime = tempfile::tempdir().unwrap();
    let out = ganymede(&["ui", "--no-browser", "--port", "0"])
        .env("GANYMEDE_DATA_DIR", data.path())
        .env("JUPYTER_RUNTIME_DIR", runtime.path())
        .output()
        .unwrap();
    assert!(!out.status.success());
    assert!(
        stderr(&out).contains("ganymede ui install"),
        "{}",
        stderr(&out)
    );
}

/// A build with no web app of its own (not a release build) can't pick a
/// default version when GANYMEDE_UI_URL points somewhere else; it says so
/// before any network request.
#[test]
fn install_without_version_needs_one_with_a_custom_url() {
    let data = tempfile::tempdir().unwrap();
    let out = ganymede(&["ui", "install"])
        .env("GANYMEDE_DATA_DIR", data.path())
        // Nothing listens here: reaching it would be a different error.
        .env("GANYMEDE_UI_URL", "http://127.0.0.1:9/releases")
        .output()
        .unwrap();
    assert!(!out.status.success());
    assert!(stderr(&out).contains("give --version"), "{}", stderr(&out));
    assert!(!data.path().join("ui").exists());
}

#[test]
fn install_from_github() {
    if std::env::var("GANYMEDE_E2E_UI").as_deref() != Ok("1") {
        eprintln!("skipping: set GANYMEDE_E2E_UI=1 to download ganymede-ui from GitHub");
        return;
    }
    let data = tempfile::tempdir().unwrap();
    let ui = |args: &[&str]| {
        let mut c = ganymede(args);
        c.env("GANYMEDE_DATA_DIR", data.path());
        c
    };
    // A release from ganymede-ui's repository, checked against its
    // SHA256SUMS: the default (this release's, or the latest) is only
    // there once a release of this repository has published it.
    let out = run_ok(ui(&["ui", "install", "--version", "0.23.0"]));
    let dir = std::path::PathBuf::from(stdout(&out).trim());
    assert!(dir.starts_with(data.path()), "{}", dir.display());
    for f in ["index.html", "sw.js", "manifest.webmanifest", "LICENSE"] {
        assert!(dir.join(f).is_file(), "{f}");
    }
    // Again: already installed, nothing downloaded.
    let out = run_ok(ui(&["ui", "install", "--version", "0.23.0"]));
    assert!(
        stderr(&out).contains("already installed"),
        "{}",
        stderr(&out)
    );
    let version = dir.file_name().unwrap().to_str().unwrap().to_owned();
    assert_eq!(version, "0.23.0");
    run_ok(ui(&["ui", "remove", &version]));
    assert!(!dir.exists());

    // No --version: a build of this tree has no web app hash compiled in,
    // so the default is the latest release (update::latest), by its
    // SHA256SUMS. Today that is 0.23.0 from ganymede-ui's repository;
    // once this repository releases, the newer of the two.
    let latest = tempfile::tempdir().unwrap();
    let out = run_ok(ganymede(&["ui", "install"]).env("GANYMEDE_DATA_DIR", latest.path()));
    let dir = std::path::PathBuf::from(stdout(&out).trim());
    assert!(dir.starts_with(latest.path()), "{}", dir.display());
    assert!(dir.join("index.html").is_file());
    let got = dir.file_name().unwrap().to_str().unwrap().to_owned();
    assert!(
        got.split('.').count() == 3 && got.as_str() >= "0.23.0",
        "{got}"
    );
}
