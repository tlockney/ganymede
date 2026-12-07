//! A C ABI for running the Ganymede server inside an app.
//!
//! The Swift shell starts the server on loopback, loads the URL it gets
//! back in a web view, and stops the server when the app quits. The
//! server runs on its own thread with its own tokio runtime, so the app
//! needs no Rust or async code of its own. `include/ganymede.h` declares
//! these functions for C and Swift.
//!
//! Strings passed in are UTF-8 and owned by the caller. Strings returned
//! are owned by the caller and freed with [`ganymede_string_free`].
//!
//! An app can also run kernels itself and register them with the server
//! ([`ganymede_kernel_register`]), as the iPad app will with its in-app
//! kernel (#266, `docs/in-app-kernel.md`).
//!
//! An app can mount other Ganymede servers, its connected machines, under
//! `/machines/{id}/` ([`ganymede_server_add_machine`],
//! [`ganymede_server_add_machine_password`], [`ganymede_server_remove_machine`],
//! [`ganymede_server_machines`]); the
//! server forwards an allowlist of routes to them for the app's own pages
//! (#894, `docs/embedding.md`).
//!
//! An app that keeps answers per notebook file can watch the server's own
//! writes of them ([`ganymede_server_set_write_observer`],
//! [`ganymede_server_set_write_callbacks`]): the callbacks get each
//! written file's path and its stamps before and after (including before
//! the new file is renamed into place), so the app can tell the server's
//! writes from a file replaced outside (#916, #942, `docs/embedding.md`).
//!
//! Built without the `zmq` or `subprocess` feature, as the iOS slices
//! of the XCFramework are, the server can't run kernelspecs itself. It
//! then lists no kernels and refuses to start one, unless the config
//! sets `gateway_url`, whose kernels it runs as usual.

use std::ffi::{c_char, c_int, c_void, CStr, CString};
use std::sync::{mpsc, Arc, Once, RwLock};
use std::thread::JoinHandle;
use std::time::Duration;

use async_trait::async_trait;
use ganymede_api::StaticKernelspecs;
use ganymede_kernel_host::protocol::{self, Channel, Message};
use ganymede_kernel_host::{
    AppKernel, Ended, Kernelspec, LaunchOptions, LaunchedKernel, Origin, Provisioner,
    RegisteredKernels, TransportFactory,
};
use ganymede_server::config::Config;
use ganymede_server::mount::Machines;
use ganymede_server::mounts::{MountRegistry, MountSpec};
use ganymede_server::serve::{gateway_configured, run_with, RoomLocks, Startup};
use ganymede_server::write_observer::{WriteCallbacks, WriteObserver};

/// A running server. Opaque to C.
pub struct GanymedeServer {
    url: CString,
    /// The kernels the app registers, which the server lists after its own.
    registered: Arc<RegisteredKernels>,
    /// The machines mounted under `/machines/{id}/`.
    machines: Arc<Machines>,
    /// Named filesystem mounts for a multi-root server.
    mounts: Arc<MountRegistry>,
    /// Told of the server's writes of files.
    write_observer: Arc<WriteObserver>,
    stop: tokio::sync::mpsc::Sender<()>,
    thread: Option<JoinHandle<()>>,
}

/// Starts a server and returns once it is listening, or failed to.
///
/// `config_json` is a JSON object with the keys of `ganymede.toml`
/// (`root_dir`, `static_dir`, `kernelspec_roots`, `token`, ...), or NULL
/// for the defaults. `port` defaults to 0 here, so the OS picks a free
/// one; `ip` defaults to `127.0.0.1` and `token` to a random one, as in
/// `ganymede serve`.
///
/// Gives up after [`START_TIMEOUT`] if the server has not listened by
/// then, and asks it to stop when it does.
///
/// Returns NULL on failure, and then, if `error_out` is not NULL, sets
/// `*error_out` to a message to free with [`ganymede_string_free`].
///
/// # Safety
///
/// `config_json` is NULL or a NUL-terminated string; `error_out` is NULL
/// or valid for a write.
#[no_mangle]
pub unsafe extern "C" fn ganymede_server_start(
    config_json: *const c_char,
    error_out: *mut *mut c_char,
) -> *mut GanymedeServer {
    let json = if config_json.is_null() {
        None
    } else {
        // SAFETY: the caller passes a NUL-terminated string.
        Some(
            unsafe { CStr::from_ptr(config_json) }
                .to_string_lossy()
                .into_owned(),
        )
    };
    match start(json.as_deref()) {
        Ok(server) => Box::into_raw(Box::new(server)),
        Err(e) => {
            if !error_out.is_null() {
                // SAFETY: the caller passes a pointer valid for a write.
                unsafe { *error_out = into_c(format!("{e:#}")) };
            }
            std::ptr::null_mut()
        }
    }
}

/// The server's URL with its token, such as
/// `http://127.0.0.1:52011/?token=...`. Valid until the server is stopped;
/// do not free it.
///
/// # Safety
///
/// `server` came from [`ganymede_server_start`] and was not stopped.
#[no_mangle]
pub unsafe extern "C" fn ganymede_server_url(server: *const GanymedeServer) -> *const c_char {
    // SAFETY: the caller passes a live server.
    unsafe { &*server }.url.as_ptr()
}

/// Mounts the Ganymede server at `url` as machine `id`: requests from
/// the app's own pages to `/machines/{id}/...` on this server go to it
/// (HTTP and websocket, an allowlist of routes), with `token` added, or,
/// when `token` is NULL, with only a `Ganymede-Client` header, which a
/// machine that lets this device in by tailnet identity accepts. The
/// page's own cookie, token and `Origin` are never forwarded. Nothing is
/// mounted until this is called; the token is never given to the page.
///
/// `id` is 1 to 64 of `A-Z a-z 0-9 _ -`; `url` is `http(s)://host[:port]
/// [/base]`. No request is made now. Adding an `id` that is mounted
/// replaces it (a changed URL or token) and ends what the old one had
/// open, as [`ganymede_server_remove_machine`] does. Takes any thread.
///
/// Returns 0 on success. On failure (a bad id or URL) returns nonzero and,
/// if `error_out` is not NULL, sets `*error_out` to a message to free with
/// [`ganymede_string_free`].
///
/// # Safety
///
/// `server` is live; `id` and `url` are NUL-terminated strings; `token` is
/// NULL or one; `error_out` is NULL or valid for a write.
#[no_mangle]
pub unsafe extern "C" fn ganymede_server_add_machine(
    server: *mut GanymedeServer,
    id: *const c_char,
    url: *const c_char,
    token: *const c_char,
    error_out: *mut *mut c_char,
) -> c_int {
    // SAFETY: the caller passes a live server and strings or NULL.
    let (server, id, url, token) = unsafe { (&*server, from_c(id), from_c(url), from_c(token)) };
    let result = match (id, url) {
        (Some(id), Some(url)) => server.machines.add(&id, &url, token.as_deref()),
        _ => Err("id and url must not be NULL".to_string()),
    };
    match result {
        Ok(()) => 0,
        Err(e) => {
            if !error_out.is_null() {
                // SAFETY: the caller passes a pointer valid for a write.
                unsafe { *error_out = into_c(e) };
            }
            1
        }
    }
}

/// [`ganymede_server_add_machine`] for a machine that logs in with a
/// password, as a stock `jupyter_server` with a password does (#1094).
/// On the first request the mount logs in at the machine's `login` page
/// and then sends the session's cookies and XSRF token in place of a
/// token; it logs in again, once, when the machine ends the session. A
/// refused password is a 502 from `/machines/{id}/...` saying so, and is
/// not tried again for 10 seconds. The password and the session stay in
/// this process's memory and never reach the page. Nothing is sent now.
///
/// `password` must not be NULL or empty. Returns 0 on success; otherwise
/// nonzero and, if `error_out` is not NULL, `*error_out` is a message to
/// free with [`ganymede_string_free`]. Takes any thread.
///
/// # Safety
///
/// `server` is live; `id`, `url` and `password` are NUL-terminated
/// strings; `error_out` is NULL or valid for a write.
#[no_mangle]
pub unsafe extern "C" fn ganymede_server_add_machine_password(
    server: *mut GanymedeServer,
    id: *const c_char,
    url: *const c_char,
    password: *const c_char,
    error_out: *mut *mut c_char,
) -> c_int {
    // SAFETY: the caller passes a live server and strings or NULL.
    let (server, id, url, password) =
        unsafe { (&*server, from_c(id), from_c(url), from_c(password)) };
    let result = match (id, url, password) {
        (Some(id), Some(url), Some(password)) => {
            server.machines.add_with_password(&id, &url, &password)
        }
        _ => Err("id, url and password must not be NULL".to_string()),
    };
    match result {
        Ok(()) => 0,
        Err(e) => {
            if !error_out.is_null() {
                // SAFETY: the caller passes a pointer valid for a write.
                unsafe { *error_out = into_c(e) };
            }
            1
        }
    }
}

/// Unmounts machine `id` and closes its open websockets; requests to
/// `/machines/{id}/...` then get 404. Its requests still waiting for an
/// answer end with a 502, and its response bodies still streaming end with
/// an error. Returns 1 if it was mounted, 0 if not (or `id` is NULL).
/// Takes any thread.
///
/// # Safety
///
/// `server` is live; `id` is NULL or a NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn ganymede_server_remove_machine(
    server: *mut GanymedeServer,
    id: *const c_char,
) -> c_int {
    // SAFETY: the caller passes a live server and a string or NULL.
    let (server, id) = unsafe { (&*server, from_c(id)) };
    match id {
        Some(id) => c_int::from(server.machines.remove(&id)),
        None => 0,
    }
}

/// The ids of the machines mounted now, sorted, as a JSON array of
/// strings (`["laptop","mini"]`; `[]` when none is, or the build has no
/// `gateway` feature). The string is owned by the caller: free it with
/// [`ganymede_string_free`]. Returns NULL when `server` is NULL. Takes any
/// thread.
///
/// # Safety
///
/// `server` is NULL or live.
#[no_mangle]
pub unsafe extern "C" fn ganymede_server_machines(server: *const GanymedeServer) -> *mut c_char {
    // SAFETY: the caller passes a live server or NULL.
    let Some(server) = (unsafe { server.as_ref() }) else {
        return std::ptr::null_mut();
    };
    let ids = serde_json::to_string(&server.machines.ids()).unwrap_or_else(|_| "[]".to_string());
    into_c(ids)
}

/// Attaches directory `path` under virtual mount `name` on a multi-root
/// server (started with `"mounts"` in `config_json`). Validates `name`,
/// case-insensitive uniqueness, directory existence, and canonical non-overlap
/// against active and draining mounts. Nonzero `read_only` mounts it
/// read-only. Emits a mount event on `/api/events/subscribe`. Callers on iOS
/// must start security-scoped access before calling this. Takes any thread.
///
/// Returns 0 on success. On failure (including when the server is not in
/// multi-root mode) returns nonzero and, if `error_out` is not NULL, sets
/// `*error_out` to a message to free with [`ganymede_string_free`].
///
/// # Safety
///
/// `server` is live; `name` and `path` are NUL-terminated strings;
/// `error_out` is NULL or valid for a write.
#[no_mangle]
pub unsafe extern "C" fn ganymede_server_add_mount(
    server: *mut GanymedeServer,
    name: *const c_char,
    path: *const c_char,
    read_only: c_int,
    error_out: *mut *mut c_char,
) -> c_int {
    let result = (|| -> Result<(), String> {
        // SAFETY: the caller passes a live server or NULL, and strings or NULL.
        let Some(server) = (unsafe { server.as_ref() }) else {
            return Err("server is NULL".to_string());
        };
        let (name, path) = unsafe { (from_c(name), from_c(path)) };
        let name = name.ok_or_else(|| "name must not be NULL".to_string())?;
        let path = path.ok_or_else(|| "path must not be NULL".to_string())?;
        server
            .mounts
            .add_mount_blocking(MountSpec {
                name: name.into_owned(),
                path: path.into_owned().into(),
                read_only: read_only != 0,
            })
            .map(|_| ())
    })();
    match result {
        Ok(()) => 0,
        Err(e) => {
            if !error_out.is_null() {
                // SAFETY: the caller passes a pointer valid for a write.
                unsafe { *error_out = into_c(e) };
            }
            1
        }
    }
}

/// Detaches mount `name` from a multi-root server without disturbing other
/// mounts. Immediately hides it from public requests (`404`), flushes dirty
/// rooms (writing a recovery copy if disk save fails), closes their
/// websockets and file watchers, shuts down the mount's sessions, kernels and
/// terminals and waits for them to exit, drains in-flight writes and notebook
/// runs, and emits a mount event on `/api/events/subscribe`.
///
/// Blocks until done so callers on iOS may safely stop security-scoped access
/// once it returns; call it off the main thread when registered kernels need
/// the main thread. Takes any thread.
///
/// Returns 0 on success. On failure (not in multi-root mode, unknown mount)
/// returns nonzero and, if `error_out` is not NULL, sets `*error_out` to a
/// message to free with [`ganymede_string_free`].
///
/// # Safety
///
/// `server` is live; `name` is a NUL-terminated string; `error_out` is NULL
/// or valid for a write.
#[no_mangle]
pub unsafe extern "C" fn ganymede_server_remove_mount(
    server: *mut GanymedeServer,
    name: *const c_char,
    error_out: *mut *mut c_char,
) -> c_int {
    let result = (|| -> Result<(), String> {
        // SAFETY: the caller passes a live server or NULL, and a string or NULL.
        let Some(server) = (unsafe { server.as_ref() }) else {
            return Err("server is NULL".to_string());
        };
        let name = unsafe { from_c(name) }.ok_or_else(|| "name must not be NULL".to_string())?;
        server.mounts.remove_mount_blocking(&name)
    })();
    match result {
        Ok(()) => 0,
        Err(e) => {
            if !error_out.is_null() {
                // SAFETY: the caller passes a pointer valid for a write.
                unsafe { *error_out = into_c(e) };
            }
            1
        }
    }
}

/// The mounts active now, sorted by name, as a JSON array of objects:
/// `[{"name": "...", "path": "...", "writable": true}, ...]` (or `[]` in
/// single-root mode or when none are mounted). Free it with
/// [`ganymede_string_free`]. Returns NULL when `server` is NULL. Takes any
/// thread.
///
/// # Safety
///
/// `server` is NULL or live.
#[no_mangle]
pub unsafe extern "C" fn ganymede_server_mounts(server: *const GanymedeServer) -> *mut c_char {
    // SAFETY: the caller passes a live server or NULL.
    let Some(server) = (unsafe { server.as_ref() }) else {
        return std::ptr::null_mut();
    };
    let json = serde_json::to_string(&server.mounts.list()).unwrap_or_else(|_| "[]".to_string());
    into_c(json)
}

/// Called for a write of a file: `path` is the file's absolute path,
/// `before` and `after` its stamp (size, modification time in nanoseconds
/// and, on Unix, inode, as `ganymede_contents::file_stamp` makes it), or
/// NULL when it could not be read, as `before` for a file that is new. All
/// three strings are valid only during the call.
pub type GanymedeWriteCallback = extern "C" fn(
    ctx: *mut c_void,
    path: *const c_char,
    before: *const c_char,
    after: *const c_char,
);

/// An app's callbacks for observing the server's file writes (#916, #942).
///
/// The server calls `pending`, `wrote` and `cancelled` on its own threads,
/// never the main thread, maybe at once for different files, with the
/// path's turn held; they must not block. `ctx` must be usable from any
/// thread until the observer is replaced or the server stopped.
#[repr(C)]
pub struct GanymedeWriteCallbacks {
    /// Passed to each callback; the app's until `release`.
    pub ctx: *mut c_void,
    /// Called before the file on disk changes (right before an atomic
    /// write's rename into place, or before an in-place chunk append).
    /// `before` is the stamp before the write (`NULL` for a new file);
    /// `after` is the temp file's stamp (which survives the rename), or
    /// `NULL` when not known beforehand (an in-place chunk append).
    pub pending: Option<GanymedeWriteCallback>,
    /// Called once after the write succeeds and the server has restamped
    /// its own grants.
    pub wrote: Option<GanymedeWriteCallback>,
    /// Called if a write for which `pending` ran failed or did not leave
    /// a regular file, with the same `before` and `after` passed to
    /// `pending`. Not called if the observer was replaced or removed first.
    pub cancelled: Option<GanymedeWriteCallback>,
    /// Called with `ctx` once after the last call using `ctx` returns and
    /// none follows. NULL if there is nothing to free.
    pub release: Option<extern "C" fn(ctx: *mut c_void)>,
}

/// An app's write callbacks and context, as the server calls them.
struct CWriteCallbacks {
    ctx: *mut c_void,
    pending: Option<GanymedeWriteCallback>,
    wrote: Option<GanymedeWriteCallback>,
    cancelled: Option<GanymedeWriteCallback>,
    release: Option<extern "C" fn(*mut c_void)>,
}

// SAFETY: the C contract (`ganymede_server_set_write_observer` and
// `ganymede_server_set_write_callbacks`) has the app accept calls with `ctx`
// on any of the server's threads, until the observer is replaced or the
// server stopped; the server never touches what `ctx` points to.
unsafe impl Send for CWriteCallbacks {}
// SAFETY: as above; concurrent calls are part of the same contract.
unsafe impl Sync for CWriteCallbacks {}

impl Drop for CWriteCallbacks {
    /// The last clone of the observer is gone, and no call is under way
    /// or follows: the app may free `ctx`.
    fn drop(&mut self) {
        if let Some(release) = self.release {
            release(self.ctx);
        }
    }
}

impl CWriteCallbacks {
    fn call(
        &self,
        cb: Option<GanymedeWriteCallback>,
        path: &std::path::Path,
        before: Option<&str>,
        after: Option<&str>,
    ) {
        let Some(cb) = cb else {
            return;
        };
        // A path that isn't UTF-8, or has a NUL, can't be passed as a C
        // string without changing it; no file name on the platforms the
        // apps run on is either, so the call is skipped rather than given
        // a different path.
        let Some(Ok(path)) = path.to_str().map(CString::new) else {
            return;
        };
        let stamp = |s: Option<&str>| s.and_then(|s| CString::new(s).ok());
        let (before, after) = (stamp(before), stamp(after));
        let ptr = |s: &Option<CString>| s.as_ref().map_or(std::ptr::null(), |s| s.as_ptr());
        cb(self.ctx, path.as_ptr(), ptr(&before), ptr(&after));
    }
}

impl WriteCallbacks for CWriteCallbacks {
    fn pending(&self, path: &std::path::Path, before: Option<&str>, after: Option<&str>) {
        self.call(self.pending, path, before, after);
    }

    fn wrote(&self, path: &std::path::Path, before: Option<&str>, after: Option<&str>) {
        self.call(self.wrote, path, before, after);
    }

    fn cancelled(&self, path: &std::path::Path, before: Option<&str>, after: Option<&str>) {
        self.call(self.cancelled, path, before, after);
    }
}

/// Calls `callback` with `ctx` after each write the server makes of a
/// file under its root: a save from the REST API, a room's autosave, a
/// run saving its outputs, MCP: any successful save of a regular file (a
/// new one's included), a checkpoint restore, and a copy to a named
/// destination path. Not
/// reported: a write that failed, a copy into a directory, a new untitled
/// file, a rename, a delete, a directory save, and any write when the root
/// is not a local directory. The path is the file's canonical absolute
/// path (links resolved). Reported once per write, after it, with the
/// file's stamp just before it was written and just after, so the app can
/// move what it keeps for the file from the one stamp to the other, and
/// still tell a file replaced outside from a write of the server's. A
/// stamp that can't be read, such as `before` for a new file, is NULL.
///
/// The callback runs on a thread of the server, never the main thread,
/// maybe at once for different files; it must not block. `ctx` must be
/// usable from any thread until the observer is replaced or the server
/// stopped: a call already under way may still use the old `ctx` when
/// this returns. A path with a NUL byte, or that is not UTF-8, is not
/// reported. NULL `callback` removes the observer. Takes any thread, and
/// replaces the one set before: a write is reported to whatever is set when
/// it ends, and one that began while none was set is not reported.
///
/// `release` (may be NULL) is called with `ctx` once, after the last call
/// of `callback` that uses that `ctx` has returned and none follows: when
/// the observer is replaced or removed (after any call under way ends), or
/// when the server stops. The app frees `ctx` there, and not before. It
/// runs on a server thread or on the thread of this call or of
/// `ganymede_server_stop`, and must not block. With a NULL `callback`,
/// `release` is ignored.
///
/// # Safety
///
/// `server` is live; `callback` is NULL or a function the app accepts calls
/// of on any thread, with `ctx`, as above.
#[no_mangle]
pub unsafe extern "C" fn ganymede_server_set_write_observer(
    server: *mut GanymedeServer,
    callback: Option<GanymedeWriteCallback>,
    release: Option<extern "C" fn(ctx: *mut c_void)>,
    ctx: *mut c_void,
) {
    // SAFETY: the caller passes a live server.
    let server = unsafe { &*server };
    server.write_observer.set_callbacks(callback.map(|wrote| {
        Arc::new(CWriteCallbacks {
            ctx,
            pending: None,
            wrote: Some(wrote),
            cancelled: None,
            release,
        }) as Arc<dyn WriteCallbacks>
    }));
}

/// Like [`ganymede_server_set_write_observer`], taking `pending`, `wrote`
/// and `cancelled` callbacks in `callbacks` (copied before this returns).
///
/// Passing NULL or all three callbacks NULL removes the observer (and
/// `release` is then ignored). Replaces any observer set before by either
/// function. Any thread.
///
/// # Safety
///
/// `server` is live; `callbacks` is NULL or points to a valid
/// [`GanymedeWriteCallbacks`] whose non-NULL function pointers the app
/// accepts calls of on any thread, with `ctx`, until `release`.
#[no_mangle]
pub unsafe extern "C" fn ganymede_server_set_write_callbacks(
    server: *mut GanymedeServer,
    callbacks: *const GanymedeWriteCallbacks,
) {
    // SAFETY: the caller passes a live server and NULL or a valid struct.
    let (server, cb) = unsafe { (&*server, callbacks.as_ref()) };
    let next = cb.and_then(|cb| {
        if cb.pending.is_none() && cb.wrote.is_none() && cb.cancelled.is_none() {
            return None;
        }
        Some(Arc::new(CWriteCallbacks {
            ctx: cb.ctx,
            pending: cb.pending,
            wrote: cb.wrote,
            cancelled: cb.cancelled,
            release: cb.release,
        }) as Arc<dyn WriteCallbacks>)
    });
    server.write_observer.set_callbacks(next);
}

/// Stops the server: open requests get a moment to finish, every kernel
/// is shut down, and the call returns when that is done. Frees `server`.
/// NULL is ignored.
///
/// # Safety
///
/// `server` came from [`ganymede_server_start`] and is not used again.
#[no_mangle]
pub unsafe extern "C" fn ganymede_server_stop(server: *mut GanymedeServer) {
    if server.is_null() {
        return;
    }
    // SAFETY: the caller hands back ownership of a live server.
    let mut server = unsafe { Box::from_raw(server) };
    let _ = server.stop.try_send(());
    if let Some(t) = server.thread.take() {
        let _ = t.join();
    }
    // The server's runtime ended with its thread, so this is the last
    // reference: each registration's `release` runs now, after every
    // other callback.
    drop(server);
}

/// The keys of `ganymede.toml` in `dir` (NULL: Ganymede's config dir) as a
/// JSON object, `"{}"` when there is no file. Free it with
/// [`ganymede_string_free`]. NULL on failure, with `*error_out` (when
/// `error_out` is not NULL) set to a message to free with
/// [`ganymede_string_free`]. Any thread; no server needed.
///
/// The keys are the file's, not checked against the server's: an unknown
/// key from a newer Ganymede is returned as it is. With `dir` NULL and no
/// file in Ganymede's config dir, this reads the one `ganymede serve`
/// would: the legacy file in the Jupyter config dir, when it exists.
///
/// # Safety
///
/// `dir` is NULL or a NUL-terminated string; `error_out` is NULL or valid
/// for a write.
#[no_mangle]
pub unsafe extern "C" fn ganymede_config_read(
    dir: *const c_char,
    error_out: *mut *mut c_char,
) -> *mut c_char {
    let result = (|| -> anyhow::Result<String> {
        // SAFETY: the caller passes a string or NULL.
        let dir = unsafe { from_c(dir) };
        let keys = ganymede_server::config_file::read(dir.as_deref().map(std::path::Path::new))?;
        Ok(serde_json::to_string(&keys)?)
    })();
    match result {
        Ok(json) => into_c(json),
        Err(e) => {
            if !error_out.is_null() {
                // SAFETY: the caller passes a pointer valid for a write.
                unsafe { *error_out = into_c(format!("{e:#}")) };
            }
            std::ptr::null_mut()
        }
    }
}

/// Applies `json`, a JSON object, to `ganymede.toml` in `dir` (NULL:
/// Ganymede's config dir): a value sets a key, `null` removes it, an
/// object merges into that table. Comments, order and other keys are
/// kept. An edit that would make the config invalid is refused and the
/// file is left as it was. The file is written atomically, mode 0600, and
/// its dir created 0700. Returns 0, or nonzero with `*error_out` set as
/// above. Any thread; no server needed.
///
/// The file is the one `ganymede serve` reads, so the app's settings and
/// the server's are one file: read it with [`ganymede_config_read`], add
/// the keys only the app's launch needs, and pass the JSON to
/// [`ganymede_server_start`]. A symlinked file is written where it points.
///
/// # Safety
///
/// `dir` and `json` are NULL or NUL-terminated strings; `error_out` is
/// NULL or valid for a write.
#[no_mangle]
pub unsafe extern "C" fn ganymede_config_set(
    dir: *const c_char,
    json: *const c_char,
    error_out: *mut *mut c_char,
) -> c_int {
    let result = (|| -> anyhow::Result<()> {
        // SAFETY: the caller passes strings or NULL.
        let (dir, json) = unsafe { (from_c(dir), from_c(json)) };
        let json = json.ok_or_else(|| anyhow::anyhow!("json is NULL"))?;
        let patch: serde_json::Value = serde_json::from_str(&json)?;
        ganymede_server::config_file::set(dir.as_deref().map(std::path::Path::new), &patch)
    })();
    match result {
        Ok(()) => 0,
        Err(e) => {
            if !error_out.is_null() {
                // SAFETY: the caller passes a pointer valid for a write.
                unsafe { *error_out = into_c(format!("{e:#}")) };
            }
            1
        }
    }
}

/// Frees a string this library returned. NULL is ignored.
///
/// # Safety
///
/// `s` came from this library and is not used again.
#[no_mangle]
pub unsafe extern "C" fn ganymede_string_free(s: *mut c_char) {
    if !s.is_null() {
        // SAFETY: the string was made by `CString::into_raw`.
        drop(unsafe { CString::from_raw(s) });
    }
}

/// Called with a panic's message and location, such as
/// `panicked at crates/x/src/y.rs:10:5: oops`, on the panicking thread.
/// The string is valid only during the call.
pub type GanymedePanicCallback = extern "C" fn(message: *const c_char);

/// The callback [`ganymede_set_panic_callback`] installed.
static PANIC_CALLBACK: RwLock<Option<GanymedePanicCallback>> = RwLock::new(None);
static PANIC_HOOK: Once = Once::new();

/// Calls `callback` on every panic in this library, after the default
/// hook (which prints the panic to stderr), on the panicking thread: the
/// app's crash reporter can then report it with the thread's stack,
/// Rust frames included (ganymede-ui#318). Panics in the server's tasks
/// don't end the app, so this is how the app hears of them. NULL removes
/// the callback. The library sends nothing itself.
#[no_mangle]
pub extern "C" fn ganymede_set_panic_callback(callback: Option<GanymedePanicCallback>) {
    if let Ok(mut slot) = PANIC_CALLBACK.write() {
        *slot = callback;
    }
    PANIC_HOOK.call_once(|| {
        let previous = std::panic::take_hook();
        std::panic::set_hook(Box::new(move |info| {
            previous(info);
            // Copied out, so the lock isn't held during the call.
            let callback = PANIC_CALLBACK.read().ok().and_then(|slot| *slot);
            if let Some(callback) = callback {
                let message =
                    CString::new(panic_message(info).replace('\0', " ")).expect("NULs replaced");
                callback(message.as_ptr());
            }
        }));
    });
}

/// `panicked at <file>:<line>:<column>: <payload>`, as the default hook
/// prints it.
fn panic_message(info: &std::panic::PanicHookInfo<'_>) -> String {
    let payload = info
        .payload()
        .downcast_ref::<&str>()
        .copied()
        .or_else(|| info.payload().downcast_ref::<String>().map(String::as_str))
        .unwrap_or("Box<dyn Any>");
    match info.location() {
        Some(l) => format!(
            "panicked at {}:{}:{}: {payload}",
            l.file(),
            l.line(),
            l.column()
        ),
        None => format!("panicked: {payload}"),
    }
}

/// Panics on the calling thread, for checking crash reports, then aborts
/// the process. The panic is caught before it reaches the `extern "C"`
/// boundary, where std would panic a second time ("panic in a function
/// that cannot unwind") and run the hook again: so the callback runs once.
#[no_mangle]
#[inline(never)]
pub extern "C" fn ganymede_debug_panic() {
    let _ =
        std::panic::catch_unwind(|| panic!("ganymede_debug_panic: a test panic the app asked for"));
    std::process::abort();
}

/// An app's callbacks for a kernel it runs itself. See
/// [`ganymede_kernel_register`] for when each is called.
#[repr(C)]
pub struct GanymedeKernelCallbacks {
    /// Passed to each callback; the app's until `release`.
    pub ctx: *mut c_void,
    /// Start kernel `kernel_id`. `launch_json` is
    /// `{"kernelspec": name, "cwd": path or null, "env": {name: value}}`;
    /// `env` has `JPY_SESSION_NAME`, the notebook's path, when the kernel
    /// is a notebook's. Return 0 once the start is under way, nonzero to
    /// fail it.
    pub start: Option<
        extern "C" fn(
            ctx: *mut c_void,
            kernel_id: *const c_char,
            launch_json: *const c_char,
        ) -> c_int,
    >,
    /// A Jupyter message for the kernel, as JSON, on `"shell"`,
    /// `"control"` or `"stdin"`.
    pub send: Option<
        extern "C" fn(
            ctx: *mut c_void,
            kernel_id: *const c_char,
            channel: *const c_char,
            msg_json: *const c_char,
        ),
    >,
    /// End the kernel now.
    pub stop: Option<extern "C" fn(ctx: *mut c_void, kernel_id: *const c_char)>,
    /// No callback follows: `ctx` may be freed. NULL if there is nothing
    /// to free.
    pub release: Option<extern "C" fn(ctx: *mut c_void)>,
}

/// A registration's callbacks, as the server calls them.
struct CKernel {
    ctx: *mut c_void,
    start: extern "C" fn(*mut c_void, *const c_char, *const c_char) -> c_int,
    send: extern "C" fn(*mut c_void, *const c_char, *const c_char, *const c_char),
    stop: extern "C" fn(*mut c_void, *const c_char),
    release: Option<extern "C" fn(*mut c_void)>,
}

// SAFETY: the C contract (`ganymede_kernel_register`) has the app accept
// calls with `ctx` on any of the server's threads; the server never
// touches what `ctx` points to.
unsafe impl Send for CKernel {}
// SAFETY: as above; concurrent calls are part of the same contract.
unsafe impl Sync for CKernel {}

impl Drop for CKernel {
    fn drop(&mut self) {
        if let Some(release) = self.release {
            release(self.ctx);
        }
    }
}

/// `s` as a C string, with any NUL replaced, for the length of a call.
fn c_str(s: &str) -> CString {
    CString::new(s.replace('\0', " ")).expect("NULs replaced")
}

impl AppKernel for CKernel {
    fn start(
        &self,
        kernel_id: &str,
        spec: &Kernelspec,
        opts: &LaunchOptions,
    ) -> Result<(), String> {
        let launch = serde_json::json!({
            "kernelspec": spec.name,
            "cwd": opts.cwd.as_ref().map(|p| p.to_string_lossy()),
            "env": opts
                .env
                .iter()
                .map(|(k, v)| (k.clone(), serde_json::Value::from(v.as_str())))
                .collect::<serde_json::Map<_, _>>(),
        });
        let (id, launch) = (c_str(kernel_id), c_str(&launch.to_string()));
        match (self.start)(self.ctx, id.as_ptr(), launch.as_ptr()) {
            0 => Ok(()),
            n => Err(format!("its start callback returned {n}")),
        }
    }

    fn send(&self, kernel_id: &str, channel: Channel, msg: &Message) {
        let json = match message_json(msg) {
            Ok(j) => j,
            Err(e) => {
                tracing::warn!(kernel = %kernel_id, "message not sent to the app's kernel: {e}");
                return;
            }
        };
        let (id, channel, json) = (c_str(kernel_id), c_str(channel.as_str()), c_str(&json));
        (self.send)(self.ctx, id.as_ptr(), channel.as_ptr(), json.as_ptr());
    }

    fn stop(&self, kernel_id: &str) {
        let id = c_str(kernel_id);
        (self.stop)(self.ctx, id.as_ptr());
    }
}

/// `msg` in the websocket's JSON shape, with its buffers as base64
/// strings in `buffers`.
fn message_json(msg: &Message) -> anyhow::Result<String> {
    Ok(serde_json::to_string(&protocol::message_to_json(msg)?)?)
}

/// The other way: base64 strings in `buffers` become the buffers.
fn parse_message(json: &str) -> anyhow::Result<Message> {
    Ok(protocol::message_from_json(serde_json::from_str(json)?)?)
}

/// A UTF-8 string from C, or None for NULL.
///
/// # Safety
///
/// `s` is NULL or a NUL-terminated string.
unsafe fn from_c<'a>(s: *const c_char) -> Option<std::borrow::Cow<'a, str>> {
    // SAFETY: as the caller promises.
    (!s.is_null()).then(|| unsafe { CStr::from_ptr(s) }.to_string_lossy())
}

/// Lists `spec_json` as a kernelspec whose kernels the app runs through
/// `callbacks`, after the server's other kernels and in place of one of
/// the same name. `spec_json` has `kernel.json`'s keys plus `"name"`; `argv`
/// may be left out. The kernelspec's interrupts go over the control
/// channel, whatever it says.
///
/// Register after [`ganymede_server_start`] and before loading the page,
/// so the first kernel list includes it.
///
/// The server calls `start`, `send` and `stop` on its own threads, never
/// the app's main thread, possibly at once for different kernels; they
/// must not block. Calls to `send` for one kernel don't overlap and come
/// in order. Strings passed to a callback are valid during the call. The
/// server calls `release` once, when it stops, after every other
/// callback.
///
/// Returns 0 on success. On failure (a bad spec, a NULL `start`, `send`
/// or `stop`, a name already registered) returns nonzero, never calls
/// any callback, `release` included, so `ctx` stays the app's, and, if
/// `error_out` is not NULL, sets `*error_out` to a message to free with
/// [`ganymede_string_free`].
///
/// # Safety
///
/// `server` is live; `spec_json` is a NUL-terminated string;
/// `callbacks` points to a valid struct, copied before this returns;
/// `error_out` is NULL or valid for a write.
#[no_mangle]
pub unsafe extern "C" fn ganymede_kernel_register(
    server: *mut GanymedeServer,
    spec_json: *const c_char,
    callbacks: *const GanymedeKernelCallbacks,
    error_out: *mut *mut c_char,
) -> c_int {
    // SAFETY: the caller passes a live server, a string or NULL, and a
    // struct or NULL.
    let result = unsafe { register(&*server, from_c(spec_json), callbacks.as_ref()) };
    match result {
        Ok(()) => 0,
        Err(e) => {
            if !error_out.is_null() {
                // SAFETY: the caller passes a pointer valid for a write.
                unsafe { *error_out = into_c(format!("{e:#}")) };
            }
            1
        }
    }
}

fn register(
    server: &GanymedeServer,
    spec_json: Option<std::borrow::Cow<'_, str>>,
    callbacks: Option<&GanymedeKernelCallbacks>,
) -> anyhow::Result<()> {
    let spec_json = spec_json.ok_or_else(|| anyhow::anyhow!("spec_json is NULL"))?;
    let cb = callbacks.ok_or_else(|| anyhow::anyhow!("callbacks is NULL"))?;
    let (Some(start), Some(send), Some(stop)) = (cb.start, cb.send, cb.stop) else {
        anyhow::bail!("start, send and stop must not be NULL");
    };
    let mut value: serde_json::Value = serde_json::from_str(&spec_json)?;
    let Some(map) = value.as_object_mut() else {
        anyhow::bail!("the kernelspec must be a JSON object");
    };
    let name = match map.remove("name") {
        Some(serde_json::Value::String(n)) => n,
        _ => anyhow::bail!("the kernelspec needs a \"name\""),
    };
    map.entry("argv").or_insert(serde_json::json!([]));
    let mut spec: Kernelspec = serde_json::from_value(value)?;
    spec.name = name;
    let (ctx, release) = (cb.ctx, cb.release);
    server.registered.register(spec, Origin::App, || {
        Arc::new(CKernel {
            ctx,
            start,
            send,
            stop,
            release,
        })
    })?;
    Ok(())
}

/// A message from kernel `kernel_id` on `"shell"`, `"control"`,
/// `"stdin"` or `"iopub"`, as JSON in the websocket's shape with buffers
/// as base64 strings. Takes any thread and doesn't block. Messages for one
/// kernel reach the server in the order they are delivered.
///
/// Returns 0 on success, 1 for a NULL string or a message or channel
/// that can't be read, 2 when the kernel isn't running (it ended, or was
/// never started).
///
/// # Safety
///
/// `server` is live; the strings are NUL-terminated.
#[no_mangle]
pub unsafe extern "C" fn ganymede_kernel_deliver(
    server: *mut GanymedeServer,
    kernel_id: *const c_char,
    channel: *const c_char,
    msg_json: *const c_char,
) -> c_int {
    // SAFETY: the caller passes a live server and strings.
    let (server, id, channel, json) = unsafe {
        (
            &*server,
            from_c(kernel_id),
            from_c(channel),
            from_c(msg_json),
        )
    };
    let (Some(id), Some(channel), Some(json)) = (id, channel, json) else {
        return 1;
    };
    let channel: Channel = match channel.parse() {
        Ok(c) => c,
        Err(e) => {
            tracing::warn!(kernel = %id, "the app's kernel sent a message on {channel}: {e}");
            return 1;
        }
    };
    let msg = match parse_message(&json) {
        Ok(m) => m,
        Err(e) => {
            tracing::warn!(kernel = %id, "a message from the app's kernel can't be read: {e:#}");
            return 1;
        }
    };
    match server.registered.deliver(&id, channel, msg) {
        Ok(()) => 0,
        Err(_) => 2,
    }
}

/// Kernel `kernel_id` ended without the server asking. `reason` is
/// `"lost"` when the platform ended it, as iOS ends a suspended app's web
/// content: the server restarts it, counted against its own limit (3,
/// each within 60 s of the last) and not as a crash, and tells clients
/// `"reason": "lost"` with `status: restarting`; past the limit it leaves
/// the kernel dead, with `"reason": "lost"` on `status: dead`. Anything else,
/// NULL included, is a crash, restarted as the server's restart limit
/// says. Takes any thread; an unknown kernel is ignored.
///
/// # Safety
///
/// `server` is live; `kernel_id` is a NUL-terminated string; `reason` is
/// NULL or one.
#[no_mangle]
pub unsafe extern "C" fn ganymede_kernel_ended(
    server: *mut GanymedeServer,
    kernel_id: *const c_char,
    reason: *const c_char,
) {
    // SAFETY: the caller passes a live server and strings.
    let (server, id, reason) = unsafe { (&*server, from_c(kernel_id), from_c(reason)) };
    let Some(id) = id else { return };
    let why = match reason.as_deref() {
        Some("lost") => Ended::Lost,
        _ => Ended::Exited,
    };
    server.registered.ended(&id, why);
}

fn into_c(s: String) -> *mut c_char {
    CString::new(s.replace('\0', " "))
        .expect("NULs replaced")
        .into_raw()
}

fn config(json: Option<&str>) -> anyhow::Result<Config> {
    let mut value: serde_json::Value = match json {
        Some(j) => serde_json::from_str(j)?,
        None => serde_json::json!({}),
    };
    let Some(map) = value.as_object_mut() else {
        anyhow::bail!("the config must be a JSON object");
    };
    map.entry("port").or_insert(0.into());
    Ok(serde_json::from_value(value)?)
}

/// How a build that can't run kernelspecs starts kernels: it doesn't.
/// Paired with an empty kernelspec list, so the server never asks.
struct NoKernels;

const NO_KERNELS: &str = "this build of ganymede-ffi starts no kernels of its own";

#[async_trait]
impl Provisioner for NoKernels {
    async fn launch(
        &self,
        _: &Kernelspec,
        _: LaunchOptions,
    ) -> ganymede_kernel_host::Result<LaunchedKernel> {
        Err(ganymede_kernel_host::Error::Unsupported(NO_KERNELS))
    }
}

#[async_trait]
impl TransportFactory for NoKernels {
    async fn connect(
        &self,
        _: &LaunchedKernel,
    ) -> ganymede_kernel_host::Result<ganymede_kernel_host::KernelTransport> {
        Err(ganymede_kernel_host::Error::Unsupported(NO_KERNELS))
    }
}

/// What `run_with` is given for kernels. A build without `zmq` or
/// `subprocess` has no default kernels, so without a gateway it gets
/// [`NoKernels`] rather than failing to start: the app may run its
/// kernels elsewhere, as the iPad app runs them in the web page.
///
/// The server's rooms lock their files like any server's (#966), so the
/// Mac app's server and a `ganymede serve` on one notebook can't both
/// autosave it. iOS is the exception: it has no runtime dir to lock in.
fn startup(cfg: &Config) -> Startup {
    let room_locks = if cfg!(target_os = "ios") {
        tracing::info!("iOS: rooms take no file locks");
        RoomLocks::Off
    } else {
        RoomLocks::RuntimeDir
    };
    if cfg!(all(feature = "zmq", feature = "subprocess")) || gateway_configured(cfg) {
        return Startup {
            room_locks,
            ..Default::default()
        };
    }
    tracing::info!("built without zmq or subprocess and no gateway_url: no kernels to list");
    let none = std::sync::Arc::new(NoKernels);
    Startup {
        kernelspecs: Some(std::sync::Arc::new(StaticKernelspecs(Vec::new()))),
        provisioner: Some(none.clone()),
        transports: Some(none),
        room_locks,
        ..Default::default()
    }
}

fn start(json: Option<&str>) -> anyhow::Result<GanymedeServer> {
    let cfg = config(json)?;
    let kernels = startup(&cfg);
    let registered = Arc::new(RegisteredKernels::new());
    let for_server = registered.clone();
    let machines = Arc::new(Machines::new());
    let machines_for_server = machines.clone();
    let mounts = Arc::new(MountRegistry::new());
    let mounts_for_server = mounts.clone();
    let write_observer = Arc::new(WriteObserver::new());
    let write_observer_for_server = write_observer.clone();
    let (stop_tx, stop_rx) = tokio::sync::mpsc::channel(4);
    let (url_tx, url_rx) = mpsc::channel::<anyhow::Result<String>>();
    let thread = std::thread::Builder::new()
        .name("ganymede-server".into())
        .spawn(move || {
            let rt = match tokio::runtime::Builder::new_multi_thread()
                .enable_all()
                .thread_name("ganymede")
                .build()
            {
                Ok(rt) => rt,
                Err(e) => {
                    let _ = url_tx.send(Err(e.into()));
                    return;
                }
            };
            let listening = url_tx.clone();
            let startup = Startup {
                on_listening: Some(Box::new(move |url: &str| {
                    let _ = listening.send(Ok(url.to_string()));
                })),
                stop: Some(stop_rx),
                registered: Some(for_server),
                machines: Some(machines_for_server),
                mounts: Some(mounts_for_server),
                write_observer: Some(write_observer_for_server),
                ..kernels
            };
            if let Err(e) = rt.block_on(run_with(cfg, startup)) {
                tracing::error!("server stopped: {e:#}");
                // Ignored once the URL went out: nobody is waiting.
                let _ = url_tx.send(Err(e));
            }
        })?;
    match wait_for_url(&url_rx, START_TIMEOUT) {
        Ok(Ok(url)) => Ok(GanymedeServer {
            url: CString::new(url)?,
            registered,
            machines,
            mounts,
            write_observer,
            stop: stop_tx,
            thread: Some(thread),
        }),
        Ok(Err(e)) => {
            let _ = thread.join();
            Err(e)
        }
        Err(Waited::Exited) => {
            let _ = thread.join();
            anyhow::bail!("the server thread exited before listening")
        }
        Err(Waited::TimedOut) => {
            // The thread is stuck before it listens, so it can't be
            // joined. The stop message waits in the channel: should the
            // server listen after all, it stops at once.
            let _ = stop_tx.try_send(());
            tracing::error!("the server did not listen within {START_TIMEOUT:?}");
            anyhow::bail!(
                "the server did not start listening within {} seconds",
                START_TIMEOUT.as_secs()
            )
        }
    }
}

/// How long [`ganymede_server_start`] waits for the server to listen.
/// It reads the root dir, opens its databases and binds a port first,
/// which takes well under a second unless something is stuck.
pub const START_TIMEOUT: Duration = Duration::from_secs(30);

/// Why no URL came.
#[derive(Debug, PartialEq)]
enum Waited {
    Exited,
    TimedOut,
}

/// The server thread's first report, within `timeout`.
fn wait_for_url<T>(rx: &mpsc::Receiver<T>, timeout: Duration) -> Result<T, Waited> {
    rx.recv_timeout(timeout).map_err(|e| match e {
        mpsc::RecvTimeoutError::Timeout => Waited::TimedOut,
        mpsc::RecvTimeoutError::Disconnected => Waited::Exited,
    })
}

#[cfg(test)]
mod tests {
    use super::{config, ganymede_set_panic_callback, startup, wait_for_url, Waited};
    use std::ffi::{c_char, CStr};
    use std::sync::{mpsc, Mutex};
    use std::time::Duration;

    static PANICS: Mutex<Vec<String>> = Mutex::new(Vec::new());

    extern "C" fn record(message: *const c_char) {
        // SAFETY: the hook passes a NUL-terminated string.
        let message = unsafe { CStr::from_ptr(message) }
            .to_string_lossy()
            .into_owned();
        PANICS.lock().unwrap().push(message);
    }

    static WRITES: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);

    extern "C" fn count_write(
        _ctx: *mut std::ffi::c_void,
        _path: *const c_char,
        _before: *const c_char,
        _after: *const c_char,
    ) {
        WRITES.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
    }

    /// A path that can't be passed as a C string unchanged (not UTF-8, or
    /// with a NUL) is skipped, as the docs say (#918); others are passed.
    #[test]
    fn the_write_callback_skips_paths_it_cannot_pass() {
        use ganymede_server::write_observer::WriteCallbacks;
        let observer = super::CWriteCallbacks {
            ctx: std::ptr::null_mut(),
            pending: Some(count_write),
            wrote: Some(count_write),
            cancelled: Some(count_write),
            release: None,
        };
        observer.pending(std::path::Path::new("/a\0b.ipynb"), None, None);
        observer.wrote(std::path::Path::new("/a\0b.ipynb"), None, None);
        observer.cancelled(std::path::Path::new("/a\0b.ipynb"), None, None);
        #[cfg(unix)]
        {
            use std::os::unix::ffi::OsStrExt;
            let bytes = std::ffi::OsStr::from_bytes(b"/\xff.ipynb");
            observer.pending(std::path::Path::new(bytes), None, None);
            observer.wrote(std::path::Path::new(bytes), None, None);
            observer.cancelled(std::path::Path::new(bytes), None, None);
        }
        assert_eq!(WRITES.load(std::sync::atomic::Ordering::SeqCst), 0);
        observer.pending(std::path::Path::new("/a.ipynb"), None, Some("1:2:3"));
        observer.wrote(std::path::Path::new("/a.ipynb"), None, Some("1:2:3"));
        observer.cancelled(std::path::Path::new("/a.ipynb"), None, Some("1:2:3"));
        assert_eq!(WRITES.load(std::sync::atomic::Ordering::SeqCst), 3);
    }

    #[test]
    fn panic_callback_gets_the_message() {
        ganymede_set_panic_callback(Some(record));
        let _ = std::thread::spawn(|| panic!("test panic {}", 42)).join();
        ganymede_set_panic_callback(None);
        let _ = std::thread::spawn(|| panic!("after removing")).join();
        let panics = PANICS.lock().unwrap();
        assert_eq!(panics.len(), 1, "{panics:?}");
        assert!(
            panics[0].starts_with("panicked at crates/ganymede-ffi/src/lib.rs:"),
            "{}",
            panics[0]
        );
        assert!(panics[0].ends_with(": test panic 42"), "{}", panics[0]);
    }

    #[test]
    fn start_gives_up() {
        let (tx, rx) = mpsc::channel::<()>();
        let short = Duration::from_millis(10);
        assert_eq!(wait_for_url(&rx, short), Err(Waited::TimedOut));
        tx.send(()).unwrap();
        assert_eq!(wait_for_url(&rx, short), Ok(()));
        drop(tx);
        assert_eq!(wait_for_url(&rx, short), Err(Waited::Exited));
    }

    #[test]
    fn port_defaults_to_any() {
        assert_eq!(config(None).unwrap().port, 0);
        assert_eq!(config(Some(r#"{"port": 9999}"#)).unwrap().port, 9999);
        assert_eq!(config(Some("{}")).unwrap().ip, "127.0.0.1");
    }

    #[test]
    fn static_headers_come_through_the_json_config() {
        let cfg = config(Some(
            r#"{"static_headers": {"/kernel.html": {"Cross-Origin-Opener-Policy": "same-origin"}}}"#,
        ))
        .unwrap();
        assert_eq!(
            cfg.static_headers["/kernel.html"]["Cross-Origin-Opener-Policy"],
            "same-origin"
        );
    }

    #[test]
    fn bad_config_is_an_error() {
        assert!(config(Some("[]")).is_err());
        assert!(config(Some(r#"{"no_such_key": 1}"#)).is_err());
        assert!(config(Some(r#"{"root_dir": "/a", "mounts": []}"#)).is_err());
        assert!(config(Some(r#"{"mounts": [{"name": ".bad", "path": "/a"}]}"#)).is_err());
    }

    #[test]
    fn mounts_come_through_the_json_config() {
        let empty = config(Some(r#"{"mounts": []}"#)).unwrap();
        assert_eq!(empty.mounts, Some(vec![]));
        assert!(!empty.root_dir_explicit);

        let populated = config(Some(
            r#"{"mounts": [{"name": "Ganymede", "path": "/srv/g"}, {"name": "RO", "path": "/srv/ro", "read_only": true}]}"#,
        ))
        .unwrap();
        let mounts = populated.mounts.unwrap();
        assert_eq!(mounts.len(), 2);
        assert_eq!(mounts[0].name, "Ganymede");
        assert!(!mounts[0].read_only);
        assert_eq!(mounts[1].name, "RO");
        assert!(mounts[1].read_only);
    }

    #[test]
    fn kernels_without_processes() {
        let local = startup(&config(None).unwrap());
        let remote = startup(&config(Some(r#"{"gateway_url": "http://k:8888"}"#)).unwrap());
        assert!(remote.kernelspecs.is_none() && remote.provisioner.is_none());
        let full = cfg!(all(feature = "zmq", feature = "subprocess"));
        assert_eq!(local.kernelspecs.is_none(), full);
        assert_eq!(local.provisioner.is_none(), full);
        assert_eq!(local.transports.is_none(), full);
        if let Some(specs) = local.kernelspecs {
            assert!(specs.list().unwrap().is_empty());
        }
    }
}
