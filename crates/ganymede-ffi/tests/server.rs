//! The C ABI, called as an app calls it.

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::io::{Read, Write};
use std::net::TcpStream;
use std::sync::atomic::{AtomicPtr, AtomicUsize, Ordering};
use std::sync::Mutex;
use std::time::Duration;

use ganymede_ffi::{
    ganymede_kernel_deliver, ganymede_kernel_ended, ganymede_kernel_register,
    ganymede_server_add_machine, ganymede_server_add_machine_password, ganymede_server_add_mount,
    ganymede_server_machines, ganymede_server_mounts, ganymede_server_remove_machine,
    ganymede_server_remove_mount, ganymede_server_set_write_callbacks,
    ganymede_server_set_write_observer, ganymede_server_start, ganymede_server_stop,
    ganymede_server_url, ganymede_string_free, GanymedeKernelCallbacks, GanymedeServer,
    GanymedeWriteCallbacks,
};

/// `GET path` with the token as a header; the status line and body.
fn get(url: &str, path: &str) -> String {
    request(url, "GET", path, "")
}

/// `method path` with `body` as JSON and the token as a header; the
/// status line and body.
fn request(url: &str, method: &str, path: &str, body: &str) -> String {
    let rest = url.strip_prefix("http://").unwrap();
    let (addr, query) = rest.split_once('/').unwrap();
    let token = query.strip_prefix("?token=").unwrap();
    let mut s = TcpStream::connect(addr).unwrap();
    write!(
        s,
        "{method} {path} HTTP/1.1\r\nHost: {addr}\r\nAuthorization: token {token}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
        body.len()
    )
    .unwrap();
    let mut out = String::new();
    s.read_to_string(&mut out).unwrap();
    out
}

/// A well-formed iopub status message.
const STATUS: &std::ffi::CStr = c"{\"header\": {\"msg_id\": \"m\", \"msg_type\": \"status\", \"username\": \"\", \"session\": \"s\", \"date\": \"2026-01-01T00:00:00Z\", \"version\": \"5.3\"}, \"parent_header\": {}, \"metadata\": {}, \"content\": {\"execution_state\": \"idle\"}}";

/// The Jupyter runtime dir for this test run's servers: a temp dir, set
/// once before any of them starts, so their rooms lock there and not in
/// the real one (`~/Library/Jupyter/runtime`). The servers run in this
/// process, so the var can't be set per server as the CLI tests set it
/// per command; set once and never changed, parallel tests can't race
/// it. Kept, not deleted: the locks outlive the call that set it.
fn temp_runtime_dir() {
    static RUNTIME_DIR: std::sync::OnceLock<()> = std::sync::OnceLock::new();
    RUNTIME_DIR.get_or_init(|| {
        let dir = tempfile::tempdir().expect("a temp runtime dir");
        std::env::set_var("JUPYTER_RUNTIME_DIR", dir.keep());
    });
}

#[test]
fn starts_serves_and_stops() {
    temp_runtime_dir();
    let root = tempfile::tempdir().unwrap();
    let cfg = CString::new(format!(
        r#"{{"root_dir": {:?}, "cookie_secret_file": {:?}}}"#,
        root.path(),
        root.path().join("secret")
    ))
    .unwrap();
    let mut err: *mut c_char = std::ptr::null_mut();
    let server = unsafe { ganymede_server_start(cfg.as_ptr(), &mut err) };
    assert!(err.is_null());
    assert!(!server.is_null());
    let url = unsafe { CStr::from_ptr(ganymede_server_url(server)) }
        .to_str()
        .unwrap()
        .to_string();
    assert!(url.starts_with("http://127.0.0.1:"), "{url}");
    let reply = get(&url, "/api/status");
    assert!(reply.starts_with("HTTP/1.1 200"), "{reply}");
    unsafe { ganymede_server_stop(server) };
    let addr = url.trim_start_matches("http://").split('/').next().unwrap();
    assert!(
        TcpStream::connect(addr).is_err(),
        "still listening after stop"
    );
}

#[test]
fn failure_returns_null_and_a_message() {
    temp_runtime_dir();
    let cfg = CString::new(r#"{"root_dir": "/no/such/dir"}"#).unwrap();
    let mut err: *mut c_char = std::ptr::null_mut();
    let server = unsafe { ganymede_server_start(cfg.as_ptr(), &mut err) };
    assert!(server.is_null());
    let msg = unsafe { CStr::from_ptr(err) }.to_str().unwrap().to_string();
    assert!(msg.contains("/no/such/dir"), "{msg}");
    unsafe { ganymede_string_free(err) };
    // A null error_out is allowed too.
    assert!(unsafe { ganymede_server_start(cfg.as_ptr(), std::ptr::null_mut()) }.is_null());
}

/// Built as for iOS (`--no-default-features --features gateway`), the
/// server starts with no kernels instead of failing.
#[cfg(not(all(feature = "zmq", feature = "subprocess")))]
#[test]
fn starts_with_no_kernels_without_processes() {
    temp_runtime_dir();
    let root = tempfile::tempdir().unwrap();
    let cfg = CString::new(format!(
        r#"{{"root_dir": {:?}, "cookie_secret_file": {:?}}}"#,
        root.path(),
        root.path().join("secret")
    ))
    .unwrap();
    let mut err: *mut c_char = std::ptr::null_mut();
    let server = unsafe { ganymede_server_start(cfg.as_ptr(), &mut err) };
    assert!(!server.is_null(), "{}", unsafe {
        CStr::from_ptr(err).to_string_lossy()
    });
    let url = unsafe { CStr::from_ptr(ganymede_server_url(server)) }
        .to_str()
        .unwrap()
        .to_string();
    let reply = get(&url, "/api/kernelspecs");
    assert!(reply.starts_with("HTTP/1.1 200"), "{reply}");
    assert!(reply.contains(r#""kernelspecs":{}"#), "{reply}");
    unsafe { ganymede_server_stop(server) };
}

/// What the fake app's callbacks saw.
#[derive(Default)]
struct App {
    server: AtomicPtr<GanymedeServer>,
    starts: Mutex<Vec<serde_json::Value>>,
    stops: AtomicUsize,
    released: AtomicUsize,
}

fn str_of<'a>(s: *const c_char) -> &'a str {
    unsafe { CStr::from_ptr(s) }.to_str().unwrap()
}

extern "C" fn start(ctx: *mut c_void, _id: *const c_char, launch: *const c_char) -> c_int {
    let app = unsafe { &*(ctx as *const App) };
    app.starts
        .lock()
        .unwrap()
        .push(serde_json::from_str(str_of(launch)).unwrap());
    0
}

/// Answers kernel_info and shutdown requests as a kernel would, through
/// `ganymede_kernel_deliver`, from inside the callback.
extern "C" fn send(
    ctx: *mut c_void,
    id: *const c_char,
    channel: *const c_char,
    msg: *const c_char,
) {
    let app = unsafe { &*(ctx as *const App) };
    let msg: serde_json::Value = serde_json::from_str(str_of(msg)).unwrap();
    let reply_type = match msg["header"]["msg_type"].as_str().unwrap() {
        "kernel_info_request" => "kernel_info_reply",
        "shutdown_request" => "shutdown_reply",
        _ => return,
    };
    let header = |msg_type: &str| {
        serde_json::json!({
            "msg_id": format!("{msg_type}-{}", msg["header"]["msg_id"].as_str().unwrap()),
            "msg_type": msg_type,
            "session": "fake",
            "username": "fake",
            "date": "2026-11-10T00:00:00Z",
            "version": "5.3",
        })
    };
    let status = |state: &str| {
        serde_json::json!({
            "header": header("status"),
            "parent_header": msg["header"],
            "metadata": {},
            "content": {"execution_state": state},
        })
    };
    let content = if reply_type == "kernel_info_reply" {
        serde_json::json!({
            "status": "ok",
            "protocol_version": "5.3",
            "implementation": "fake",
            "implementation_version": "1",
            "language_info": {"name": "typescript", "version": "5", "file_extension": ".ts"},
            "banner": "",
            "capabilities": {"device": true},
        })
    } else {
        serde_json::json!({"status": "ok", "restart": false})
    };
    let reply = serde_json::json!({
        "header": header(reply_type),
        "parent_header": msg["header"],
        "metadata": {},
        "content": content,
        "buffers": ["AAEC"],
    });
    let server = app.server.load(Ordering::SeqCst);
    let id = unsafe { CStr::from_ptr(id) };
    for (channel, m) in [
        (c"iopub", status("busy")),
        (unsafe { CStr::from_ptr(channel) }, reply),
        (c"iopub", status("idle")),
    ] {
        // Nonzero when the server has stopped the kernel meanwhile, which
        // an app has to accept; the test checks what arrived instead.
        let m = CString::new(m.to_string()).unwrap();
        unsafe { ganymede_kernel_deliver(server, id.as_ptr(), channel.as_ptr(), m.as_ptr()) };
    }
}

extern "C" fn stop(ctx: *mut c_void, _id: *const c_char) {
    let app = unsafe { &*(ctx as *const App) };
    app.stops.fetch_add(1, Ordering::SeqCst);
}

extern "C" fn release(ctx: *mut c_void) {
    let app = unsafe { &*(ctx as *const App) };
    app.released.fetch_add(1, Ordering::SeqCst);
}

/// Waits up to five seconds for `ok`.
fn eventually(what: &str, mut ok: impl FnMut() -> bool) {
    for _ in 0..100 {
        if ok() {
            return;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    panic!("timed out waiting for {what}");
}

#[test]
fn runs_a_kernel_the_app_registers() {
    temp_runtime_dir();
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("a.ipynb"), "").unwrap();
    let cfg = CString::new(format!(
        r#"{{"root_dir": {:?}, "cookie_secret_file": {:?}, "kernel_restart_limit": 1}}"#,
        root.path(),
        root.path().join("secret")
    ))
    .unwrap();
    let mut err: *mut c_char = std::ptr::null_mut();
    let server = unsafe { ganymede_server_start(cfg.as_ptr(), &mut err) };
    assert!(!server.is_null());
    let url = str_of(unsafe { ganymede_server_url(server) }).to_string();

    let app = Box::leak(Box::<App>::default());
    app.server.store(server, Ordering::SeqCst);
    let callbacks = GanymedeKernelCallbacks {
        ctx: app as *mut App as *mut c_void,
        start: Some(start),
        send: Some(send),
        stop: Some(stop),
        release: Some(release),
    };
    let spec =
        CString::new(r#"{"name": "app-ts", "display_name": "TypeScript (app)", "language": "typescript", "metadata": {"capabilities": {"device": true}}}"#)
            .unwrap();
    assert_eq!(
        unsafe { ganymede_kernel_register(server, spec.as_ptr(), &callbacks, &mut err) },
        0
    );
    // The same name again fails, with a message, and never releases.
    assert_ne!(
        unsafe { ganymede_kernel_register(server, spec.as_ptr(), &callbacks, &mut err) },
        0
    );
    assert!(
        str_of(err).contains("already registered"),
        "{}",
        str_of(err)
    );
    unsafe { ganymede_string_free(err) };

    let specs = get(&url, "/api/kernelspecs");
    assert!(specs.contains(r#""app-ts""#), "{specs}");
    assert!(specs.contains(r#""interrupt_mode":"message""#), "{specs}");
    // It has no directory, so no files: not even ones in the working
    // directory.
    let file = get(&url, "/kernelspecs/app-ts/Cargo.toml");
    assert!(file.starts_with("HTTP/1.1 404"), "{file}");

    // A session starts the kernel with the notebook's path.
    let reply = request(
        &url,
        "POST",
        "/api/sessions",
        r#"{"path": "a.ipynb", "type": "notebook", "name": "a.ipynb", "kernel": {"name": "app-ts"}}"#,
    );
    assert!(reply.starts_with("HTTP/1.1 201"), "{reply}");
    let body: serde_json::Value =
        serde_json::from_str(reply.split("\r\n\r\n").nth(1).unwrap()).unwrap();
    let id = body["kernel"]["id"].as_str().unwrap().to_string();
    {
        let starts = app.starts.lock().unwrap();
        assert_eq!(starts.len(), 1);
        assert_eq!(starts[0]["kernelspec"], "app-ts");
        let notebook = starts[0]["env"]["JPY_SESSION_NAME"].as_str().unwrap();
        assert!(notebook.ends_with("a.ipynb"), "{notebook}");
    }

    // Started once it answers; until then a death is a failed start.
    eventually("the kernel", || {
        get(&url, &format!("/api/kernels/{id}")).contains(r#""execution_state":"idle""#)
    });

    // The platform ends it: the server starts it again, under the same id.
    let cid = CString::new(id.clone()).unwrap();
    unsafe { ganymede_kernel_ended(server, cid.as_ptr(), c"lost".as_ptr()) };
    eventually("the restart", || app.starts.lock().unwrap().len() == 2);
    eventually("the restarted kernel", || {
        get(&url, &format!("/api/kernels/{id}")).contains(r#""execution_state":"idle""#)
    });
    // Twice within ten seconds, with a restart limit of one: a crash
    // would now be left dead, but a loss has its own limit.
    unsafe { ganymede_kernel_ended(server, cid.as_ptr(), c"lost".as_ptr()) };
    eventually("the second restart", || {
        app.starts.lock().unwrap().len() == 3
    });
    eventually("the kernel again", || {
        get(&url, &format!("/api/kernels/{id}")).contains(r#""execution_state":"idle""#)
    });
    assert_eq!(app.stops.load(Ordering::SeqCst), 0);

    // A shutdown asks the kernel, then stops it.
    let reply = request(&url, "DELETE", &format!("/api/kernels/{id}"), "");
    assert!(reply.starts_with("HTTP/1.1 204"), "{reply}");
    assert_eq!(app.stops.load(Ordering::SeqCst), 1);
    // A message for it now has no kernel to go to.
    assert_eq!(
        unsafe {
            ganymede_kernel_deliver(server, cid.as_ptr(), c"iopub".as_ptr(), STATUS.as_ptr())
        },
        2
    );

    assert_eq!(app.released.load(Ordering::SeqCst), 0);
    unsafe { ganymede_server_stop(server) };
    assert_eq!(app.released.load(Ordering::SeqCst), 1);
}

/// With the default limits, three losses in a row restart the kernel and
/// the fourth leaves it dead (#844).
#[test]
fn a_kernel_the_platform_keeps_ending_is_left_dead() {
    temp_runtime_dir();
    let root = tempfile::tempdir().unwrap();
    std::fs::write(root.path().join("a.ipynb"), "").unwrap();
    let cfg = CString::new(format!(
        r#"{{"root_dir": {:?}, "cookie_secret_file": {:?}}}"#,
        root.path(),
        root.path().join("secret")
    ))
    .unwrap();
    let mut err: *mut c_char = std::ptr::null_mut();
    let server = unsafe { ganymede_server_start(cfg.as_ptr(), &mut err) };
    assert!(!server.is_null());
    let url = str_of(unsafe { ganymede_server_url(server) }).to_string();

    let app = Box::leak(Box::<App>::default());
    app.server.store(server, Ordering::SeqCst);
    let callbacks = GanymedeKernelCallbacks {
        ctx: app as *mut App as *mut c_void,
        start: Some(start),
        send: Some(send),
        stop: Some(stop),
        release: Some(release),
    };
    let spec = CString::new(
        r#"{"name": "app-ts", "display_name": "TypeScript (app)", "language": "typescript"}"#,
    )
    .unwrap();
    assert_eq!(
        unsafe { ganymede_kernel_register(server, spec.as_ptr(), &callbacks, &mut err) },
        0
    );
    let reply = request(
        &url,
        "POST",
        "/api/sessions",
        r#"{"path": "a.ipynb", "type": "notebook", "name": "a.ipynb", "kernel": {"name": "app-ts"}}"#,
    );
    assert!(reply.starts_with("HTTP/1.1 201"), "{reply}");
    let body: serde_json::Value =
        serde_json::from_str(reply.split("\r\n\r\n").nth(1).unwrap()).unwrap();
    let id = body["kernel"]["id"].as_str().unwrap().to_string();
    let cid = CString::new(id.clone()).unwrap();
    let idle =
        |url: &str| get(url, &format!("/api/kernels/{id}")).contains(r#""execution_state":"idle""#);
    eventually("the kernel", || idle(&url));

    for n in 2..=4 {
        unsafe { ganymede_kernel_ended(server, cid.as_ptr(), c"lost".as_ptr()) };
        eventually("the restart", || app.starts.lock().unwrap().len() == n);
        eventually("the restarted kernel", || idle(&url));
    }
    // The fourth loss in a row is left dead.
    unsafe { ganymede_kernel_ended(server, cid.as_ptr(), c"lost".as_ptr()) };
    eventually("the kernel to be removed", || {
        get(&url, &format!("/api/kernels/{id}")).starts_with("HTTP/1.1 404")
    });
    assert_eq!(app.starts.lock().unwrap().len(), 4);

    unsafe { ganymede_server_stop(server) };
}

/// A server started through the C ABI, its URL and its token.
fn start_server(root: &std::path::Path, name: &str) -> (*mut GanymedeServer, String) {
    temp_runtime_dir();
    let cfg = CString::new(format!(
        r#"{{"root_dir": {:?}, "cookie_secret_file": {:?}, "notary_dir": {:?}}}"#,
        root,
        root.join(format!("{name}-secret")),
        root.join(format!("{name}-notary")),
    ))
    .unwrap();
    let mut err: *mut c_char = std::ptr::null_mut();
    let server = unsafe { ganymede_server_start(cfg.as_ptr(), &mut err) };
    assert!(!server.is_null(), "{}", unsafe {
        CStr::from_ptr(err).to_string_lossy()
    });
    let url = unsafe { CStr::from_ptr(ganymede_server_url(server)) }
        .to_str()
        .unwrap()
        .to_string();
    (server, url)
}

/// The status code in a raw reply.
fn code(reply: &str) -> &str {
    &reply[9..12]
}

/// The ids `ganymede_server_machines` lists, freeing its string.
fn machines(server: *mut GanymedeServer) -> Vec<String> {
    let list = unsafe { ganymede_server_machines(server) };
    assert!(!list.is_null());
    let json = unsafe { CStr::from_ptr(list) }
        .to_str()
        .unwrap()
        .to_string();
    unsafe { ganymede_string_free(list) };
    serde_json::from_str(&json).unwrap()
}

#[test]
fn mounts_and_unmounts_a_machine() {
    let root = tempfile::tempdir().unwrap();
    let mini_dir = root.path().join("mini");
    std::fs::create_dir(&mini_dir).unwrap();
    std::fs::write(mini_dir.join("hello.txt"), "from the mini").unwrap();
    let local_dir = root.path().join("local");
    std::fs::create_dir(&local_dir).unwrap();
    let (mini, mini_url) = start_server(&mini_dir, "mini");
    let (local, local_url) = start_server(&local_dir, "local");
    let (mini_base, mini_token) = mini_url.split_once("?token=").unwrap();
    let c = |s: &str| CString::new(s).unwrap();
    let (id, base, token) = (c("mini"), c(mini_base), c(mini_token));
    let mut err: *mut c_char = std::ptr::null_mut();

    // Nothing is mounted until the app adds it.
    let path = "/machines/mini/api/contents/hello.txt";
    assert_eq!(code(&get(&local_url, path)), "404");
    assert!(machines(local).is_empty());
    assert!(unsafe { ganymede_server_machines(std::ptr::null()) }.is_null());

    let added = unsafe {
        ganymede_server_add_machine(local, id.as_ptr(), base.as_ptr(), token.as_ptr(), &mut err)
    };
    assert_eq!(added, 0);
    let reply = get(&local_url, path);
    assert_eq!(code(&reply), "200", "{reply}");
    assert!(reply.contains("from the mini"), "{reply}");
    // The machine's token isn't what the page sees, and the local server
    // doesn't have the file.
    assert!(!reply.contains(mini_token), "{reply}");
    assert_eq!(code(&get(&local_url, "/api/contents/hello.txt")), "404");

    // Without the token a machine that wants one refuses, and the answer
    // is the machine's own 403.
    let bare = c("bare");
    let added = unsafe {
        ganymede_server_add_machine(
            local,
            bare.as_ptr(),
            base.as_ptr(),
            std::ptr::null(),
            &mut err,
        )
    };
    assert_eq!(added, 0);
    assert_eq!(code(&get(&local_url, "/machines/bare/api/status")), "403");
    // A bad id or URL is refused with a message, and NULL is not a crash.
    for (id, url) in [("a/b", "http://h/"), ("", "http://h/"), ("ok", "ftp://h/")] {
        let (id, url) = (c(id), c(url));
        let added = unsafe {
            ganymede_server_add_machine(
                local,
                id.as_ptr(),
                url.as_ptr(),
                std::ptr::null(),
                &mut err,
            )
        };
        assert_ne!(added, 0);
        let msg = unsafe { CStr::from_ptr(err) }.to_str().unwrap().to_string();
        assert!(!msg.is_empty());
        unsafe { ganymede_string_free(err) };
        err = std::ptr::null_mut();
    }
    let added = unsafe {
        ganymede_server_add_machine(
            local,
            std::ptr::null(),
            base.as_ptr(),
            std::ptr::null(),
            std::ptr::null_mut(),
        )
    };
    assert_ne!(added, 0);
    assert_eq!(
        unsafe { ganymede_server_remove_machine(local, std::ptr::null()) },
        0
    );

    // The mounted ones are listed, sorted, and the refused adds are not.
    // `a` is added last and sorts first, so the order is the sort's.
    let a = c("a");
    let added = unsafe {
        ganymede_server_add_machine(
            local,
            a.as_ptr(),
            base.as_ptr(),
            std::ptr::null(),
            std::ptr::null_mut(),
        )
    };
    assert_eq!(added, 0);
    assert_eq!(machines(local), ["a", "bare", "mini"]);
    assert_eq!(
        unsafe { ganymede_server_remove_machine(local, a.as_ptr()) },
        1
    );

    // Removing says whether it was mounted, and unmounts it.
    assert_eq!(
        unsafe { ganymede_server_remove_machine(local, id.as_ptr()) },
        1
    );
    assert_eq!(
        unsafe { ganymede_server_remove_machine(local, id.as_ptr()) },
        0
    );
    assert_eq!(code(&get(&local_url, path)), "404");
    // The other machine is still mounted.
    assert_eq!(code(&get(&local_url, "/machines/bare/api/status")), "403");
    assert_eq!(machines(local), ["bare"]);

    unsafe { ganymede_server_stop(local) };
    unsafe { ganymede_server_stop(mini) };
}

/// A machine that logs in by password like `jupyter_server` (a `_xsrf`
/// cookie from `GET /login`, a session cookie and a 302 from `POST /login`
/// with the right form), on a thread of its own. Answers `/api/status`
/// 200 to the session cookie and a matching `X-XSRFToken`, else 403.
/// Returns its address and the request lines it saw.
fn password_machine(password: &'static str) -> (String, std::sync::Arc<Mutex<Vec<String>>>) {
    let listener = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let addr = listener.local_addr().unwrap().to_string();
    let log = std::sync::Arc::new(Mutex::new(Vec::new()));
    let seen = log.clone();
    std::thread::spawn(move || {
        for stream in listener.incoming() {
            let Ok(mut s) = stream else { return };
            let mut raw = Vec::new();
            let mut buf = [0u8; 4096];
            let (head, body) = loop {
                let n = s.read(&mut buf).unwrap_or(0);
                raw.extend_from_slice(&buf[..n]);
                let text = String::from_utf8_lossy(&raw).to_string();
                if let Some((head, body)) = text.split_once("\r\n\r\n") {
                    let want = head
                        .lines()
                        .find_map(|l| {
                            l.to_ascii_lowercase()
                                .strip_prefix("content-length: ")
                                .map(|v| v.parse::<usize>().unwrap())
                        })
                        .unwrap_or(0);
                    if body.len() >= want || n == 0 {
                        break (head.to_string(), body.to_string());
                    }
                }
                if n == 0 {
                    return;
                }
            };
            let line = head.lines().next().unwrap().to_string();
            seen.lock().unwrap().push(line.clone());
            let header = |name: &str| {
                head.lines().find_map(|l| {
                    let (k, v) = l.split_once(": ")?;
                    k.eq_ignore_ascii_case(name).then(|| v.to_string())
                })
            };
            let reply = match line.as_str() {
                "GET /login HTTP/1.1" => "HTTP/1.1 200 OK\r\nSet-Cookie: _xsrf=x1; Path=/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_string(),
                "POST /login HTTP/1.1" => {
                    let right = body == format!("password={}&_xsrf=x1", password.replace('&', "%26").replace(' ', "+"))
                        && header("cookie").as_deref() == Some("_xsrf=x1");
                    if right {
                        "HTTP/1.1 302 Found\r\nLocation: /\r\nSet-Cookie: sess=s1; Path=/\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_string()
                    } else {
                        "HTTP/1.1 200 OK\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".to_string()
                    }
                }
                _ => {
                    let ok = header("cookie").as_deref() == Some("_xsrf=x1; sess=s1")
                        && header("x-xsrftoken").as_deref() == Some("x1");
                    let (status, body) = if ok { ("200 OK", "{}") } else { ("403 Forbidden", "") };
                    format!("HTTP/1.1 {status}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}", body.len())
                }
            };
            let _ = s.write_all(reply.as_bytes());
        }
    });
    (addr, log)
}

#[test]
fn mounts_a_machine_by_password() {
    let root = tempfile::tempdir().unwrap();
    let (local, local_url) = start_server(root.path(), "local");
    let c = |s: &str| CString::new(s).unwrap();
    let mut err: *mut c_char = std::ptr::null_mut();
    let (addr, log) = password_machine("p&w 1");
    let url = c(&format!("http://{addr}/"));

    // Adding makes no request; an empty password and NULLs are refused with
    // a message, and nothing is mounted by them.
    let added = unsafe {
        ganymede_server_add_machine_password(
            local,
            c("pw").as_ptr(),
            url.as_ptr(),
            c("p&w 1").as_ptr(),
            &mut err,
        )
    };
    assert_eq!(added, 0);
    assert!(log.lock().unwrap().is_empty());
    let refused = |id: *const c_char, url: *const c_char, password: *const c_char| {
        let mut err: *mut c_char = std::ptr::null_mut();
        let added =
            unsafe { ganymede_server_add_machine_password(local, id, url, password, &mut err) };
        assert_ne!(added, 0);
        let msg = unsafe { CStr::from_ptr(err) }.to_str().unwrap().to_string();
        unsafe { ganymede_string_free(err) };
        msg
    };
    let (empty, other) = (c(""), c("other"));
    assert!(refused(other.as_ptr(), url.as_ptr(), empty.as_ptr()).contains("password"));
    assert!(!refused(std::ptr::null(), url.as_ptr(), other.as_ptr()).is_empty());
    assert!(!refused(other.as_ptr(), std::ptr::null(), other.as_ptr()).is_empty());
    assert!(!refused(other.as_ptr(), url.as_ptr(), std::ptr::null()).is_empty());
    assert!(!refused(c("a/b").as_ptr(), url.as_ptr(), other.as_ptr()).is_empty());
    // A NULL `error_out` is not a crash.
    let added = unsafe {
        ganymede_server_add_machine_password(
            local,
            other.as_ptr(),
            url.as_ptr(),
            empty.as_ptr(),
            std::ptr::null_mut(),
        )
    };
    assert_ne!(added, 0);
    assert_eq!(machines(local), ["pw"]);

    // The first request logs in, and the page gets the machine's answer.
    let reply = get(&local_url, "/machines/pw/api/status");
    assert_eq!(code(&reply), "200", "{reply}");
    // The local server's own login cookie may be there; the machine's are not.
    assert!(
        !reply.contains("sess=") && !reply.contains("_xsrf"),
        "{reply}"
    );
    let lines = log.lock().unwrap().clone();
    assert_eq!(
        lines,
        [
            "GET /login HTTP/1.1",
            "POST /login HTTP/1.1",
            "GET /api/status HTTP/1.1"
        ]
    );

    // A wrong password is a 502 that says so and does not repeat the
    // password.
    let wrong = c("wrong");
    let added = unsafe {
        ganymede_server_add_machine_password(
            local,
            c("bad").as_ptr(),
            url.as_ptr(),
            wrong.as_ptr(),
            &mut err,
        )
    };
    assert_eq!(added, 0);
    let reply = get(&local_url, "/machines/bad/api/status");
    assert_eq!(code(&reply), "502", "{reply}");
    assert!(
        reply.contains("machine bad refused the password"),
        "{reply}"
    );
    assert!(!reply.contains("wrong"), "{reply}");
    unsafe { ganymede_server_stop(local) };
}

/// What the write callback was given.
type Wrote = Vec<(String, Option<String>, Option<String>)>;

extern "C" fn record_write(
    ctx: *mut c_void,
    path: *const c_char,
    before: *const c_char,
    after: *const c_char,
) {
    let opt = |s: *const c_char| {
        (!s.is_null()).then(|| unsafe { CStr::from_ptr(s) }.to_str().unwrap().to_string())
    };
    // SAFETY: the test passes a `WriteCtx` that outlives the server.
    let wrote = &unsafe { &*(ctx as *const WriteCtx) }.wrote;
    let path = opt(path).expect("a path");
    wrote.lock().unwrap().push((path, opt(before), opt(after)));
}

/// The test's context for the write callback: what it was given, and how
/// many times it was released.
#[derive(Default)]
struct WriteCtx {
    wrote: Mutex<Wrote>,
    released: std::sync::atomic::AtomicUsize,
}

extern "C" fn release_write_ctx(ctx: *mut c_void) {
    // SAFETY: the test passes a `WriteCtx` that outlives the server.
    let ctx = unsafe { &*(ctx as *const WriteCtx) };
    ctx.released
        .fetch_add(1, std::sync::atomic::Ordering::SeqCst);
}

/// `PUT` of text to a file through REST: a write the server makes.
fn put_text(url: &str, name: &str, text: &str) {
    let body = format!(r#"{{"type": "file", "format": "text", "content": {text:?}}}"#);
    let reply = request(url, "PUT", &format!("/api/contents/{name}"), &body);
    assert!(code(&reply) == "200" || code(&reply) == "201", "{reply}");
}

#[test]
fn reports_the_servers_writes_to_the_app() {
    let root = tempfile::tempdir().unwrap();
    let dir = root.path().canonicalize().unwrap();
    let (server, url) = start_server(&dir, "observed");
    let (first, second) = (WriteCtx::default(), WriteCtx::default());
    let ctx = |m: &WriteCtx| m as *const WriteCtx as *mut c_void;
    let released = |m: &WriteCtx| m.released.load(std::sync::atomic::Ordering::SeqCst);
    let set = |server, c: &WriteCtx| unsafe {
        ganymede_server_set_write_observer(
            server,
            Some(record_write),
            Some(release_write_ctx),
            ctx(c),
        )
    };

    // Nothing is set: a write is not reported, and goes on.
    put_text(&url, "a.txt", "none");

    set(server, &first);
    put_text(&url, "a.txt", "one");
    put_text(&url, "new.txt", "made");
    {
        let calls = first.wrote.lock().unwrap();
        assert_eq!(calls.len(), 2, "{calls:?}");
        let path = dir.join("a.txt").to_str().unwrap().to_string();
        assert_eq!(calls[0].0, path);
        let before = calls[0].1.as_deref().expect("the file was there");
        // size:mtime ns:inode, the stamp of a four-byte file, then three.
        assert!(before.starts_with("4:"), "{before}");
        let after = calls[0].2.as_deref().expect("a stamp after");
        assert!(after.starts_with("3:") && after != before, "{after}");
        assert_eq!(calls[1].0, dir.join("new.txt").to_str().unwrap());
        assert_eq!(calls[1].1, None, "a new file has no stamp before");
        assert!(calls[1].2.is_some());
    }
    // The next write starts from the stamp the last one left.
    put_text(&url, "a.txt", "three");
    let after_one = first.wrote.lock().unwrap()[0].2.clone();
    assert_eq!(first.wrote.lock().unwrap()[2].1, after_one);

    // Replaced: the later writes go to the new callback and context.
    set(server, &second);
    put_text(&url, "a.txt", "four");
    assert_eq!(first.wrote.lock().unwrap().len(), 3);
    assert_eq!(second.wrote.lock().unwrap().len(), 1);
    assert_eq!((released(&first), released(&second)), (1, 0), "replaced");

    // Removed.
    unsafe { ganymede_server_set_write_observer(server, None, None, std::ptr::null_mut()) };
    put_text(&url, "a.txt", "five");
    assert_eq!(first.wrote.lock().unwrap().len(), 3);
    assert_eq!(second.wrote.lock().unwrap().len(), 1);
    assert_eq!((released(&first), released(&second)), (1, 1), "removed");

    // A write that fails is not reported.
    set(server, &second);
    let bad = request(
        &url,
        "PUT",
        "/api/contents/no-such-dir/x.txt",
        r#"{"type": "file", "format": "text", "content": "x"}"#,
    );
    assert!(!code(&bad).starts_with('2'), "{bad}");
    assert_eq!(second.wrote.lock().unwrap().len(), 1);

    // Stopping the server releases the one still set, once.
    assert_eq!(released(&second), 1);
    unsafe { ganymede_server_stop(server) };
    assert_eq!((released(&first), released(&second)), (1, 2), "stopped");
}

type FullWriteEvent = (
    &'static str,
    String,
    Option<String>,
    Option<String>,
    Option<String>,
);

#[derive(Default)]
struct FullWriteCtx {
    events: Mutex<Vec<FullWriteEvent>>,
    known_stamps: Mutex<std::collections::HashSet<String>>,
    released: std::sync::atomic::AtomicUsize,
}

fn disk_stamp(path: &std::path::Path) -> Option<String> {
    let meta = std::fs::metadata(path).ok()?;
    let mtime = meta
        .modified()
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map_or(0, |d| d.as_nanos());
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        Some(format!("{}:{mtime}:{}", meta.len(), meta.ino()))
    }
    #[cfg(not(unix))]
    Some(format!("{}:{mtime}", meta.len()))
}

unsafe fn opt_str(s: *const c_char) -> Option<String> {
    (!s.is_null()).then(|| unsafe { CStr::from_ptr(s) }.to_str().unwrap().to_string())
}

fn record_full(
    kind: &'static str,
    ctx: *mut c_void,
    path: *const c_char,
    before: *const c_char,
    after: *const c_char,
) {
    let ctx = unsafe { &*(ctx as *const FullWriteCtx) };
    let path = unsafe { opt_str(path) }.expect("a path");
    let before = unsafe { opt_str(before) };
    let after = unsafe { opt_str(after) };
    let disk = disk_stamp(std::path::Path::new(&path));
    if kind == "pending" {
        if let Some(a) = &after {
            ctx.known_stamps.lock().unwrap().insert(a.clone());
        }
    }
    if let Some(b) = &before {
        ctx.known_stamps.lock().unwrap().insert(b.clone());
    }
    ctx.events
        .lock()
        .unwrap()
        .push((kind, path, before, after, disk));
}

extern "C" fn record_pending(
    ctx: *mut c_void,
    path: *const c_char,
    before: *const c_char,
    after: *const c_char,
) {
    record_full("pending", ctx, path, before, after);
}

extern "C" fn record_committed(
    ctx: *mut c_void,
    path: *const c_char,
    before: *const c_char,
    after: *const c_char,
) {
    record_full("wrote", ctx, path, before, after);
}

extern "C" fn record_cancelled(
    ctx: *mut c_void,
    path: *const c_char,
    before: *const c_char,
    after: *const c_char,
) {
    record_full("cancelled", ctx, path, before, after);
}

extern "C" fn release_full_ctx(ctx: *mut c_void) {
    let ctx = unsafe { &*(ctx as *const FullWriteCtx) };
    ctx.released.fetch_add(1, Ordering::SeqCst);
}

#[test]
fn pending_callback_explains_every_stamp_before_the_file_is_in_place() {
    let root = tempfile::tempdir().unwrap();
    let dir = root.path().canonicalize().unwrap();
    let target = dir.join("a.txt");
    std::fs::write(&target, "seed").unwrap();
    let initial = disk_stamp(&target).unwrap();

    let (server, url) = start_server(&dir, "pending");
    let first = FullWriteCtx::default();
    first.known_stamps.lock().unwrap().insert(initial.clone());

    let cbs = GanymedeWriteCallbacks {
        ctx: &first as *const FullWriteCtx as *mut c_void,
        pending: Some(record_pending),
        wrote: Some(record_committed),
        cancelled: Some(record_cancelled),
        release: Some(release_full_ctx),
    };
    unsafe { ganymede_server_set_write_callbacks(server, &cbs) };

    // Poll disk stamp on a separate thread during writes: every stamp ever
    // observed on disk must already be in `known_stamps` (never unexplained).
    let stop_polling = std::sync::atomic::AtomicBool::new(false);
    struct Stop<'a>(&'a std::sync::atomic::AtomicBool);
    impl Drop for Stop<'_> {
        fn drop(&mut self) {
            self.0.store(true, Ordering::Relaxed);
        }
    }
    std::thread::scope(|s| {
        let _stop_guard = Stop(&stop_polling);
        let target_poll = target.clone();
        let first_ref = &first;
        let stop_ref = &stop_polling;
        let handle = s.spawn(move || {
            while !stop_ref.load(Ordering::Relaxed) {
                if let Some(stamp) = disk_stamp(&target_poll) {
                    let known = first_ref.known_stamps.lock().unwrap();
                    assert!(
                        known.contains(&stamp),
                        "saw unexplained stamp {stamp} on disk; known: {known:?}"
                    );
                }
                std::thread::yield_now();
            }
        });

        for i in 0..10 {
            put_text(&url, "a.txt", &format!("write-{i}-payload"));
        }
        stop_polling.store(true, Ordering::Relaxed);
        handle.join().unwrap();
    });

    {
        let events = first.events.lock().unwrap();
        assert_eq!(events.len(), 20, "{events:?}");
        let canonical = target.to_str().unwrap();
        let mut prev = initial;
        let (pairs, rem) = events.as_chunks::<2>();
        assert!(rem.is_empty());
        for [p, w] in pairs {
            assert_eq!(p.0, "pending");
            assert_eq!(w.0, "wrote");
            assert_eq!(p.1, canonical);
            assert_eq!(w.1, canonical);
            assert_eq!(p.2.as_deref(), Some(prev.as_str()));
            assert_eq!(w.2.as_deref(), Some(prev.as_str()));
            // During `pending`, the old stamp was still on disk; the
            // temp file's stamp in `after` matches `wrote`'s `after` and
            // what `wrote` sees on disk.
            assert_eq!(p.4.as_deref(), Some(prev.as_str()));
            let after = p.3.as_deref().expect("pending after stamp");
            assert_eq!(w.3.as_deref(), Some(after));
            assert_eq!(w.4.as_deref(), Some(after));
            prev = after.to_string();
        }
    }

    // Creating a new file reports `pending` with `before: None` and the new
    // stamp in `after`, followed by `wrote` with the same stamps.
    first.events.lock().unwrap().clear();
    put_text(&url, "new.txt", "brand-new");
    {
        let events = first.events.lock().unwrap();
        assert_eq!(events.len(), 2, "{events:?}");
        let new_path = dir.join("new.txt").to_str().unwrap().to_string();
        let made = disk_stamp(&dir.join("new.txt")).unwrap();
        assert_eq!(events[0].0, "pending");
        assert_eq!(events[0].1, new_path);
        assert_eq!(events[0].2, None);
        assert_eq!(events[0].3.as_deref(), Some(made.as_str()));
        assert_eq!(events[0].4, None);
        assert_eq!(events[1].0, "wrote");
        assert_eq!(events[1].2, None);
        assert_eq!(events[1].3.as_deref(), Some(made.as_str()));
    }

    // A failed write calls neither `pending`, `wrote`, nor `cancelled`.
    first.events.lock().unwrap().clear();
    let bad = request(
        &url,
        "PUT",
        "/api/contents/missing/x.txt",
        r#"{"type": "file", "format": "text", "content": "x"}"#,
    );
    assert!(!code(&bad).starts_with('2'), "{bad}");
    assert!(first.events.lock().unwrap().is_empty());

    // Replacing with an all-NULL callbacks struct clears the observer
    // (releasing the old ctx once) without registering the new release.
    let ignored = FullWriteCtx::default();
    let empty = GanymedeWriteCallbacks {
        ctx: &ignored as *const FullWriteCtx as *mut c_void,
        pending: None,
        wrote: None,
        cancelled: None,
        release: Some(release_full_ctx),
    };
    unsafe { ganymede_server_set_write_callbacks(server, &empty) };
    assert_eq!(first.released.load(Ordering::SeqCst), 1);

    // Re-registering and stopping releases it at stop.
    unsafe { ganymede_server_set_write_callbacks(server, &cbs) };
    unsafe { ganymede_server_stop(server) };
    assert_eq!(first.released.load(Ordering::SeqCst), 2);
    assert_eq!(ignored.released.load(Ordering::SeqCst), 0);
}

/// The server the app starts honours another process's room lock (#966):
/// while one is held on a notebook, the app's server reports it as not
/// writable, as a CLI server's does. (On iOS the app takes no locks.)
#[cfg(not(target_os = "ios"))]
#[test]
fn the_apps_server_honours_another_servers_room_lock() {
    use sha2::{Digest, Sha256};
    let root = tempfile::tempdir().unwrap();
    std::fs::write(
        root.path().join("a.ipynb"),
        r#"{"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}"#,
    )
    .unwrap();
    let (server, url) = start_server(root.path(), "locks");
    let writable = || {
        let reply = get(&url, "/api/contents/a.ipynb?content=0");
        assert_eq!(code(&reply), "200", "{reply}");
        let body = &reply[reply.find("\r\n\r\n").unwrap() + 4..];
        let model: serde_json::Value = serde_json::from_str(body).unwrap();
        model["writable"].as_bool().unwrap()
    };
    assert!(writable(), "no other server owns it yet");

    // Another server's room holds the lock, as room_lock.rs names it.
    let canonical = root.path().join("a.ipynb").canonicalize().unwrap();
    let dir = std::path::PathBuf::from(std::env::var_os("JUPYTER_RUNTIME_DIR").unwrap())
        .join("ganymede-rooms");
    std::fs::create_dir_all(&dir).unwrap();
    let name = hex::encode(Sha256::digest(canonical.as_os_str().as_encoded_bytes()));
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join(format!("{name}.lock")))
        .unwrap();
    lock.try_lock().unwrap();
    assert!(!writable(), "another server owns it");

    drop(lock);
    assert!(writable(), "the other server let go");
    unsafe { ganymede_server_stop(server) };
}

#[test]
fn starts_in_multi_root_mode_with_empty_and_named_mounts() {
    temp_runtime_dir();
    let scratch = tempfile::tempdir().unwrap();

    // Empty mounts starts cleanly without root_dir and lists [].
    let cfg = CString::new(format!(
        r#"{{"mounts": [], "cookie_secret_file": {:?}}}"#,
        scratch.path().join("secret-empty")
    ))
    .unwrap();
    let mut err: *mut c_char = std::ptr::null_mut();
    let server = unsafe { ganymede_server_start(cfg.as_ptr(), &mut err) };
    assert!(err.is_null());
    assert!(!server.is_null());
    let url = unsafe { CStr::from_ptr(ganymede_server_url(server)) }
        .to_str()
        .unwrap()
        .to_string();
    let reply = get(&url, "/api/contents");
    assert!(reply.starts_with("HTTP/1.1 200"), "{reply}");
    let body = &reply[reply.find("\r\n\r\n").unwrap() + 4..];
    let model: serde_json::Value = serde_json::from_str(body).unwrap();
    assert_eq!(model["writable"], false);
    assert_eq!(model["content"], serde_json::json!([]));
    unsafe { ganymede_server_stop(server) };

    // Named mounts are listed sorted under /api/contents.
    let dir_a = tempfile::tempdir().unwrap();
    let dir_b = tempfile::tempdir().unwrap();
    let cfg = CString::new(format!(
        r#"{{"mounts": [{{"name": "Work", "path": {:?}}}, {{"name": "Docs", "path": {:?}, "read_only": true}}], "cookie_secret_file": {:?}}}"#,
        dir_a.path(),
        dir_b.path(),
        scratch.path().join("secret-mounts")
    ))
    .unwrap();
    let server = unsafe { ganymede_server_start(cfg.as_ptr(), &mut err) };
    assert!(err.is_null());
    assert!(!server.is_null());
    let url = unsafe { CStr::from_ptr(ganymede_server_url(server)) }
        .to_str()
        .unwrap()
        .to_string();
    let reply = get(&url, "/api/contents");
    assert!(reply.starts_with("HTTP/1.1 200"), "{reply}");
    let body = &reply[reply.find("\r\n\r\n").unwrap() + 4..];
    let model: serde_json::Value = serde_json::from_str(body).unwrap();
    let names: Vec<&str> = model["content"]
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["name"].as_str().unwrap())
        .collect();
    assert_eq!(names, vec!["Docs", "Work"]);
    unsafe { ganymede_server_stop(server) };

    // Explicit root_dir + mounts fails cleanly.
    let bad = CString::new(format!(
        r#"{{"root_dir": {:?}, "mounts": []}}"#,
        dir_a.path()
    ))
    .unwrap();
    let server = unsafe { ganymede_server_start(bad.as_ptr(), &mut err) };
    assert!(server.is_null());
    let msg = unsafe { CStr::from_ptr(err) }.to_str().unwrap().to_string();
    assert!(msg.contains("root_dir"), "{msg}");
    unsafe { ganymede_string_free(err) };
}

#[test]
fn multi_root_ffi_add_remove_and_list_mounts() {
    temp_runtime_dir();
    let scratch = tempfile::tempdir().unwrap();
    let dir_a = tempfile::tempdir().unwrap();
    let dir_b = tempfile::tempdir().unwrap();
    let dir_c = tempfile::tempdir().unwrap();
    let sub_a = dir_a.path().join("nested");
    std::fs::create_dir(&sub_a).unwrap();
    let nb = r#"{"cells": [], "metadata": {}, "nbformat": 4, "nbformat_minor": 5}"#;
    std::fs::write(dir_a.path().join("a.ipynb"), nb).unwrap();
    std::fs::write(dir_b.path().join("b.ipynb"), nb).unwrap();

    // NULL server is handled safely.
    assert!(unsafe { ganymede_server_mounts(std::ptr::null()) }.is_null());
    let mut err: *mut c_char = std::ptr::null_mut();
    assert_ne!(
        unsafe {
            ganymede_server_add_mount(
                std::ptr::null_mut(),
                c"Work".as_ptr(),
                CString::new(dir_a.path().to_str().unwrap())
                    .unwrap()
                    .as_ptr(),
                0,
                &mut err,
            )
        },
        0
    );
    assert!(!err.is_null());
    unsafe { ganymede_string_free(err) };
    err = std::ptr::null_mut();

    // Single-root server reports [] and rejects runtime mount mutations.
    let single_cfg = CString::new(format!(
        r#"{{"root_dir": {:?}, "cookie_secret_file": {:?}}}"#,
        dir_a.path(),
        scratch.path().join("secret-single")
    ))
    .unwrap();
    let single = unsafe { ganymede_server_start(single_cfg.as_ptr(), &mut err) };
    assert!(!single.is_null());
    let list_ptr = unsafe { ganymede_server_mounts(single) };
    assert_eq!(str_of(list_ptr), "[]");
    unsafe { ganymede_string_free(list_ptr) };
    assert_ne!(
        unsafe {
            ganymede_server_add_mount(
                single,
                c"Docs".as_ptr(),
                CString::new(dir_b.path().to_str().unwrap())
                    .unwrap()
                    .as_ptr(),
                0,
                &mut err,
            )
        },
        0
    );
    assert!(str_of(err).contains("multi-root"), "{}", str_of(err));
    unsafe { ganymede_string_free(err) };
    err = std::ptr::null_mut();
    assert_ne!(
        unsafe { ganymede_server_remove_mount(single, c"Docs".as_ptr(), &mut err) },
        0
    );
    assert!(str_of(err).contains("multi-root"), "{}", str_of(err));
    unsafe { ganymede_string_free(err) };
    err = std::ptr::null_mut();
    unsafe { ganymede_server_stop(single) };

    // Multi-root server starts empty, dynamically attaches & detaches mounts,
    // stops detached mount's registered kernel, and leaves other mounts intact.
    let cfg = CString::new(format!(
        r#"{{"mounts": [], "cookie_secret_file": {:?}, "kernel_restart_limit": 0}}"#,
        scratch.path().join("secret-multi")
    ))
    .unwrap();
    let server = unsafe { ganymede_server_start(cfg.as_ptr(), &mut err) };
    assert!(err.is_null());
    assert!(!server.is_null());
    let url = str_of(unsafe { ganymede_server_url(server) }).to_string();

    let empty_ptr = unsafe { ganymede_server_mounts(server) };
    assert_eq!(str_of(empty_ptr), "[]");
    unsafe { ganymede_string_free(empty_ptr) };

    // Register an in-app kernel so this test runs identically on iOS-like builds
    // without zmq/subprocess.
    let app = Box::into_raw(Box::new(App::default()));
    unsafe { (*app).server.store(server, Ordering::SeqCst) };
    let spec = c"{\"name\": \"app-fake\", \"display_name\": \"App Fake\", \"language\": \"typescript\", \"argv\": []}";
    let callbacks = GanymedeKernelCallbacks {
        ctx: app.cast(),
        start: Some(start),
        send: Some(send),
        stop: Some(stop),
        release: Some(release),
    };
    assert_eq!(
        unsafe { ganymede_kernel_register(server, spec.as_ptr(), &callbacks, &mut err) },
        0
    );

    let path_a = CString::new(dir_a.path().to_str().unwrap()).unwrap();
    let path_b = CString::new(dir_b.path().to_str().unwrap()).unwrap();
    let path_c = CString::new(dir_c.path().to_str().unwrap()).unwrap();
    let path_sub_a = CString::new(sub_a.to_str().unwrap()).unwrap();

    assert_eq!(
        unsafe {
            ganymede_server_add_mount(server, c"Work".as_ptr(), path_a.as_ptr(), 0, &mut err)
        },
        0
    );
    assert_eq!(
        unsafe {
            ganymede_server_add_mount(server, c"Docs".as_ptr(), path_b.as_ptr(), 1, &mut err)
        },
        0
    );

    // Reject case-insensitive collision and canonical overlap.
    assert_ne!(
        unsafe {
            ganymede_server_add_mount(server, c"work".as_ptr(), path_c.as_ptr(), 0, &mut err)
        },
        0
    );
    assert!(str_of(err).contains("collides"), "{}", str_of(err));
    unsafe { ganymede_string_free(err) };
    err = std::ptr::null_mut();

    assert_ne!(
        unsafe {
            ganymede_server_add_mount(server, c"Nested".as_ptr(), path_sub_a.as_ptr(), 0, &mut err)
        },
        0
    );
    assert!(str_of(err).contains("overlap"), "{}", str_of(err));
    unsafe { ganymede_string_free(err) };
    err = std::ptr::null_mut();

    // FFI mounts() includes canonical OS paths and is sorted by name.
    let mounts_ptr = unsafe { ganymede_server_mounts(server) };
    let ffi_mounts: serde_json::Value = serde_json::from_str(str_of(mounts_ptr)).unwrap();
    unsafe { ganymede_string_free(mounts_ptr) };
    assert_eq!(
        ffi_mounts,
        serde_json::json!([
            {
                "name": "Docs",
                "path": dir_b.path().canonicalize().unwrap(),
                "writable": false
            },
            {
                "name": "Work",
                "path": dir_a.path().canonicalize().unwrap(),
                "writable": true
            }
        ])
    );

    // HTTP GET /api/mounts is read-only and omits raw OS paths.
    let http_mounts = get(&url, "/api/mounts");
    assert!(http_mounts.starts_with("HTTP/1.1 200"), "{http_mounts}");
    let body = &http_mounts[http_mounts.find("\r\n\r\n").unwrap() + 4..];
    let parsed: serde_json::Value = serde_json::from_str(body).unwrap();
    assert_eq!(
        parsed,
        serde_json::json!([
            {"name": "Docs", "writable": false},
            {"name": "Work", "writable": true}
        ])
    );

    // Start sessions on both mounts.
    let s_work = request(
        &url,
        "POST",
        "/api/sessions",
        r#"{"path":"Work/a.ipynb","name":"a.ipynb","type":"notebook","kernel":{"name":"app-fake"}}"#,
    );
    assert!(s_work.starts_with("HTTP/1.1 201"), "{s_work}");
    let s_docs = request(
        &url,
        "POST",
        "/api/sessions",
        r#"{"path":"Docs/b.ipynb","name":"b.ipynb","type":"notebook","kernel":{"name":"app-fake"}}"#,
    );
    assert!(s_docs.starts_with("HTTP/1.1 201"), "{s_docs}");

    // Detach Docs: stops Docs's session & kernel while Work keeps running.
    assert_eq!(
        unsafe { ganymede_server_remove_mount(server, c"Docs".as_ptr(), &mut err) },
        0
    );
    assert!(err.is_null());

    // Docs is now 404; Work is still 200; only Work's session remains.
    let gone = get(&url, "/api/contents/Docs/b.ipynb");
    assert!(gone.starts_with("HTTP/1.1 404"), "{gone}");
    let kept = get(&url, "/api/contents/Work/a.ipynb");
    assert!(kept.starts_with("HTTP/1.1 200"), "{kept}");

    let sessions_reply = get(&url, "/api/sessions");
    let sessions_body = &sessions_reply[sessions_reply.find("\r\n\r\n").unwrap() + 4..];
    let sessions: serde_json::Value = serde_json::from_str(sessions_body).unwrap();
    let paths: Vec<&str> = sessions
        .as_array()
        .unwrap()
        .iter()
        .map(|s| s["path"].as_str().unwrap())
        .collect();
    assert_eq!(paths, vec!["Work/a.ipynb"]);
    assert!(
        unsafe { (*app).stops.load(Ordering::SeqCst) } >= 1,
        "detached mount's kernel was not stopped"
    );

    // Removing a non-existent mount fails with an error message.
    assert_ne!(
        unsafe { ganymede_server_remove_mount(server, c"Docs".as_ptr(), &mut err) },
        0
    );
    assert!(!err.is_null());
    unsafe { ganymede_string_free(err) };

    unsafe { ganymede_server_stop(server) };
    // Safe to reclaim `App` now that the server stopped and `release` ran.
    let app = unsafe { Box::from_raw(app) };
    assert_eq!(app.released.load(Ordering::SeqCst), 1);
}
