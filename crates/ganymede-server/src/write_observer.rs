//! Letting an app see the server's own writes (#916, #942, #978).
//!
//! An app that keeps answers per notebook file (a link allowed "always", a
//! device permission) forgets them when the file is replaced outside
//! Ganymede, and keeps them when Ganymede writes it. It can stamp a file
//! itself ([`ganymede_contents::file_stamp`]), but most writes on its
//! server come from the server, with no window involved: a room's
//! autosave, a run saving its outputs, MCP. So the server reports each
//! such write where the app can hear of it, with the file's stamp just
//! before the write and just after it, and (for an embedding app) just
//! before the new file lands on disk: to callbacks the app sets in a
//! [`WriteObserver`] when it embeds the server, and to any client of
//! `/api/events/subscribe` as a write event, so a client of a server it
//! does not embed hears the same.
//!
//! Reported, once each and after it succeeded, when the contents are a
//! local directory: any save of a regular file, a new file's included, a
//! checkpoint restore, and a copy to a named destination path. Not reported: a write that fails; a
//! copy into a directory, a new untitled file, a rename and a delete; a
//! directory save. Renames are not reported, so an app that keys its
//! answers by path loses them on a rename it did not make itself, which
//! fails safe.

use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, RwLock};
use tokio::sync::broadcast;

/// The schema id of a write event on `/api/events/subscribe`
/// ([`WriteEvent::envelope`]): a client that knows it acts on the event,
/// and one that doesn't ignores it.
pub const WRITE_SCHEMA: &str = "https://ganymede-server.com/events/write/v1";

/// What an app hears about each local file write (#916, #942).
///
/// Called on a server thread (never the main thread, maybe at once for
/// different files), after/before the write as documented below, with the
/// path's turn held: the next write or a rename of that path waits for it,
/// so callbacks should return quickly. The observer's own lock is not held,
/// so callbacks may call [`WriteObserver::set`] or
/// [`WriteObserver::set_callbacks`].
pub trait WriteCallbacks: Send + Sync {
    /// A server write is about to put the new file in place on disk (right
    /// before the temp-file rename into place, or before an in-place chunk
    /// append). `path` is the file's canonical absolute path (links
    /// resolved; on Windows it has the `\\?\` prefix). `before` is its stamp
    /// before the write (`None` for a new file), and `after` is the stamp
    /// the file will have once in place (`None` when not known beforehand,
    /// as for an in-place chunk append).
    fn pending(&self, _path: &Path, _before: Option<&str>, _after: Option<&str>) {}

    /// The write succeeded and the server has restamped its own grants:
    /// `path` is the file's canonical absolute path, `before` and `after` are
    /// its stamps just before and just after the write (`None` when it
    /// could not be read, such as `before` for a new file).
    fn wrote(&self, path: &Path, before: Option<&str>, after: Option<&str>);

    /// A write for which [`WriteCallbacks::pending`] ran failed or did not
    /// leave a regular file. `before` and `after` are the stamps passed to
    /// `pending`. Not called if the observer was replaced or removed first.
    fn cancelled(&self, _path: &Path, _before: Option<&str>, _after: Option<&str>) {}
}

/// What the app is called with after a write: the file's canonical
/// absolute path (links resolved), its stamp just before the write and just
/// after (`None` when it could not be read, such as a file that did not
/// exist before). On Windows the canonical path has the `\\?\` prefix.
/// Called on a thread of the server, after the write and its
/// restamp, with the path's turn held: the next write or a rename of that
/// path waits for it, so it should return quickly. The observer's own lock
/// is not held, so it may call [`WriteObserver::set`].
pub type WriteObserverFn = dyn Fn(&Path, Option<&str>, Option<&str>) + Send + Sync;

struct LegacyCallbacks(Arc<WriteObserverFn>);

impl WriteCallbacks for LegacyCallbacks {
    fn wrote(&self, path: &Path, before: Option<&str>, after: Option<&str>) {
        (self.0)(path, before, after);
    }
}

/// One write the server made of a file, as `/api/events/subscribe` reports
/// it: the file's contents-API path as the write named it, relative to the
/// server's root and `/`-separated (never canonical or absolute, so the
/// event says nothing a client could not already list), and its stamps
/// just before and just after the write.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct WriteEvent {
    pub path: String,
    pub before: Option<String>,
    pub after: Option<String>,
    /// When the write was reported, once for every subscriber.
    pub at: jiff::Timestamp,
}

impl WriteEvent {
    /// The write in `jupyter_events`' envelope: its schema id and
    /// versions, when the write was reported, and its data. A client that
    /// doesn't know the schema ignores it, as JupyterLab's event manager
    /// does. The timestamp is RFC 3339 in UTC, as the server's own time
    /// crate, `jiff`, writes it.
    pub fn envelope(&self) -> serde_json::Value {
        serde_json::json!({
            "__schema__": WRITE_SCHEMA,
            "__schema_version__": 1,
            "__metadata_version__": 1,
            "__timestamp__": self.at.to_string(),
            "path": self.path,
            "before": self.before,
            "after": self.after,
        })
    }
}

/// How many writes the events channel holds for a subscriber that falls
/// behind before it is told it missed some.
const EVENTS: usize = 256;

struct RegisteredCallbacks {
    generation: u64,
    callbacks: Arc<dyn WriteCallbacks>,
}

/// The callbacks notified for each write of a local file, which an app can
/// replace or remove while the server runs, and the channel the events
/// socket reads the same writes from. Kept by the app and passed in
/// [`crate::serve::Startup::write_observer`], as the machines are; a
/// server built without one makes its own, so the socket works either way.
pub struct WriteObserver {
    callbacks: RwLock<Option<RegisteredCallbacks>>,
    next_generation: AtomicU64,
    events: broadcast::Sender<WriteEvent>,
}

impl Default for WriteObserver {
    fn default() -> Self {
        Self::new()
    }
}

impl WriteObserver {
    /// An observer with no callbacks: no write is reported to an embedding
    /// app, though a client of the events socket still hears of them.
    pub fn new() -> Self {
        Self::with_capacity(EVENTS)
    }

    /// [`WriteObserver::new`], with room for `capacity` writes to wait for
    /// a subscriber that falls behind: a small one lets a test show what
    /// happens when one does.
    pub fn with_capacity(capacity: usize) -> Self {
        let (events, _) = broadcast::channel(capacity.max(1));
        WriteObserver {
            callbacks: RwLock::new(None),
            next_generation: AtomicU64::new(0),
            events,
        }
    }

    /// Reports later writes to `callbacks` instead of the ones set before,
    /// or to no one when `None`. A write that began while none was set is
    /// not reported; one that began while one was set is reported to
    /// whatever is set when it ends (with `cancelled` skipped if the
    /// observer changed after `pending`).
    pub fn set_callbacks(&self, callbacks: Option<Arc<dyn WriteCallbacks>>) {
        let next = callbacks.map(|callbacks| RegisteredCallbacks {
            generation: self.next_generation.fetch_add(1, Ordering::Relaxed) + 1,
            callbacks,
        });
        // The old callbacks drop after the lock is let go: an app's
        // `release` may run then, and may call `set` or `set_callbacks`.
        let old = std::mem::replace(
            &mut *self.callbacks.write().unwrap_or_else(|e| e.into_inner()),
            next,
        );
        drop(old);
    }

    /// Reports later writes to `f` instead of the one set before, or to no
    /// one when `None`. A write that began while none was set is not
    /// reported; one that began while one was set is reported to whatever
    /// is set when it ends.
    pub fn set(&self, f: Option<Arc<WriteObserverFn>>) {
        self.set_callbacks(f.map(|f| Arc::new(LegacyCallbacks(f)) as Arc<dyn WriteCallbacks>));
    }

    /// The writes the server makes from now on, for one client of
    /// `/api/events/subscribe`. Holding the receiver is what makes a write
    /// worth stamping before, so a server nobody listens to stamps
    /// nothing.
    pub fn subscribe(&self) -> broadcast::Receiver<WriteEvent> {
        self.events.subscribe()
    }

    /// Whether a write is worth stamping before: callbacks are set to hear
    /// of it, or the events socket has a subscriber.
    pub(crate) fn is_set(&self) -> bool {
        self.events.receiver_count() > 0 || self.has_function()
    }

    /// Whether callbacks are set now: a write that begins without them is
    /// not reported to ones set before it ends (#916), even when an events
    /// socket's subscriber had its stamp taken.
    pub(crate) fn has_function(&self) -> bool {
        self.callbacks
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .is_some()
    }

    /// Notifies the current callbacks that a write is about to take effect
    /// on disk, returning the registration generation if callbacks were set.
    pub(crate) fn pending(
        &self,
        path: &Path,
        before: Option<&str>,
        after: Option<&str>,
    ) -> Option<u64> {
        let registered = self
            .callbacks
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .map(|r| (r.generation, r.callbacks.clone()));
        let (generation, callbacks) = registered?;
        callbacks.pending(path, before, after);
        Some(generation)
    }

    /// Notifies the callbacks that saw `pending` (same `generation`) that
    /// the write failed or did not leave a regular file.
    pub(crate) fn cancel(
        &self,
        path: &Path,
        before: Option<&str>,
        after: Option<&str>,
        generation: u64,
    ) {
        let callbacks = self
            .callbacks
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .filter(|r| r.generation == generation)
            .map(|r| r.callbacks.clone());
        if let Some(callbacks) = callbacks {
            callbacks.cancelled(path, before, after);
        }
    }

    /// Sends the event to the events socket, and calls `wrote` on the
    /// callbacks if set and `to_function` (callbacks were set when the
    /// write began). The callbacks are cloned out of the lock first, so
    /// they may replace the observer. The caller's path turn is still held
    /// while both run. `api` is the file's contents-API path, which is what
    /// the event carries; the callbacks keep the canonical one.
    pub(crate) fn notify(
        &self,
        path: &Path,
        api: &str,
        before: Option<&str>,
        after: Option<&str>,
        to_function: bool,
    ) {
        // Sent first, so an app's callbacks hold up no events socket. The
        // error is a write no socket is subscribed to.
        let _ = self.events.send(WriteEvent {
            path: api.to_string(),
            before: before.map(str::to_string),
            after: after.map(str::to_string),
            at: jiff::Timestamp::now(),
        });
        if !to_function {
            return;
        }
        let callbacks = self
            .callbacks
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .as_ref()
            .map(|r| r.callbacks.clone());
        if let Some(callbacks) = callbacks {
            callbacks.wrote(path, before, after);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc;
    use std::time::Duration;

    /// Calls `set` on its observer when dropped, as an app's `release`
    /// may when its function is replaced.
    struct SetsOnDrop(Arc<WriteObserver>);

    impl Drop for SetsOnDrop {
        fn drop(&mut self) {
            self.0.set(None);
        }
    }

    /// Dropping the replaced function runs outside the lock (#918): a
    /// drop that calls `set` would otherwise deadlock on it.
    #[test]
    fn a_replaced_function_may_set_the_observer_when_dropped() {
        let observer = Arc::new(WriteObserver::new());
        let guard = SetsOnDrop(observer.clone());
        observer.set(Some(Arc::new(
            move |_: &Path, _: Option<&str>, _: Option<&str>| {
                let _ = &guard;
            },
        )));
        let (done, finished) = mpsc::channel();
        let replacing = observer.clone();
        std::thread::spawn(move || {
            replacing.set(Some(Arc::new(
                |_: &Path, _: Option<&str>, _: Option<&str>| {},
            )));
            let _ = done.send(());
        });
        finished
            .recv_timeout(Duration::from_secs(10))
            .expect("set deadlocked or panicked dropping the old function");
        // The old function's drop cleared what the call had just set.
        assert!(!observer.is_set());
    }

    /// A write goes to the app's function with its canonical path and to
    /// the events socket with its contents-API path, both once.
    #[tokio::test]
    async fn a_write_reaches_the_function_and_the_socket() {
        let observer = WriteObserver::new();
        let mut events = observer.subscribe();
        assert!(observer.is_set(), "a subscriber is listening");
        let calls: Arc<std::sync::Mutex<Vec<std::path::PathBuf>>> = Default::default();
        let into = calls.clone();
        observer.set(Some(Arc::new(move |p, b, a| {
            assert_eq!((b, a), (Some("before"), Some("after")));
            into.lock().unwrap().push(p.to_path_buf());
        })));
        observer.notify(
            Path::new("/root/demo.ipynb"),
            "demo.ipynb",
            Some("before"),
            Some("after"),
            true,
        );
        assert_eq!(*calls.lock().unwrap(), [Path::new("/root/demo.ipynb")]);
        let event = tokio::time::timeout(Duration::from_secs(10), events.recv())
            .await
            .expect("an event")
            .expect("not lagged");
        assert_eq!(event.path, "demo.ipynb");
        assert_eq!(event.before.as_deref(), Some("before"));
        assert_eq!(event.after.as_deref(), Some("after"));
        // In jupyter_events' envelope, with the timestamp in UTC.
        let envelope = event.envelope();
        assert_eq!(envelope["__schema__"], WRITE_SCHEMA);
        assert_eq!(envelope["__schema_version__"], 1);
        assert_eq!(envelope["__metadata_version__"], 1);
        let at = envelope["__timestamp__"].as_str().unwrap();
        assert_eq!(
            at.parse::<jiff::Timestamp>().unwrap().to_string(),
            at,
            "RFC 3339 UTC: {at}"
        );
        assert_eq!(envelope["path"], "demo.ipynb");
        assert_eq!(envelope["before"], "before");
        assert_eq!(envelope["after"], "after");
    }

    /// Nothing is worth stamping until a subscriber or a function is
    /// there, and a dropped subscriber stops it again.
    #[tokio::test]
    async fn no_listener_no_write_is_worth_stamping() {
        let observer = WriteObserver::new();
        assert!(!observer.is_set());
        let events = observer.subscribe();
        assert!(observer.is_set());
        drop(events);
        assert!(!observer.is_set());
        observer.set(Some(Arc::new(
            |_: &Path, _: Option<&str>, _: Option<&str>| {},
        )));
        assert!(observer.is_set());
    }

    /// Pending, wrote, and cancelled lifecycle, including skipping `cancelled`
    /// when the observer is replaced or removed after `pending`.
    #[test]
    fn pending_wrote_and_cancelled_follow_observer_generation() {
        type Event = (
            &'static str,
            std::path::PathBuf,
            Option<String>,
            Option<String>,
        );
        #[derive(Default)]
        struct Log {
            events: std::sync::Mutex<Vec<Event>>,
        }
        struct Rec(Arc<Log>);
        impl WriteCallbacks for Rec {
            fn pending(&self, path: &Path, before: Option<&str>, after: Option<&str>) {
                self.0.events.lock().unwrap().push((
                    "pending",
                    path.to_path_buf(),
                    before.map(str::to_string),
                    after.map(str::to_string),
                ));
            }
            fn wrote(&self, path: &Path, before: Option<&str>, after: Option<&str>) {
                self.0.events.lock().unwrap().push((
                    "wrote",
                    path.to_path_buf(),
                    before.map(str::to_string),
                    after.map(str::to_string),
                ));
            }
            fn cancelled(&self, path: &Path, before: Option<&str>, after: Option<&str>) {
                self.0.events.lock().unwrap().push((
                    "cancelled",
                    path.to_path_buf(),
                    before.map(str::to_string),
                    after.map(str::to_string),
                ));
            }
        }

        let observer = WriteObserver::new();
        let a = Arc::new(Log::default());
        observer.set_callbacks(Some(Arc::new(Rec(a.clone()))));
        let gen1 = observer
            .pending(Path::new("/r/a.ipynb"), Some("s0"), Some("s1"))
            .unwrap();
        observer.cancel(Path::new("/r/a.ipynb"), Some("s0"), Some("s1"), gen1);
        assert_eq!(
            *a.events.lock().unwrap(),
            [
                (
                    "pending",
                    Path::new("/r/a.ipynb").to_path_buf(),
                    Some("s0".into()),
                    Some("s1".into())
                ),
                (
                    "cancelled",
                    Path::new("/r/a.ipynb").to_path_buf(),
                    Some("s0".into()),
                    Some("s1".into())
                ),
            ]
        );

        // If replaced between pending and cancel, the new observer does not
        // get a spurious cancel for a pending it never saw.
        let gen1 = observer
            .pending(Path::new("/r/a.ipynb"), Some("s0"), Some("s1"))
            .unwrap();
        let b = Arc::new(Log::default());
        observer.set_callbacks(Some(Arc::new(Rec(b.clone()))));
        observer.cancel(Path::new("/r/a.ipynb"), Some("s0"), Some("s1"), gen1);
        assert!(b.events.lock().unwrap().is_empty());
    }

    /// `pending` and `cancelled` drop the observer lock before calling into
    /// the app, so either callback may replace or clear the observer.
    #[test]
    fn pending_and_cancelled_may_replace_the_observer_when_called() {
        struct SelfClearing(Arc<WriteObserver>);
        impl WriteCallbacks for SelfClearing {
            fn pending(&self, _: &Path, _: Option<&str>, _: Option<&str>) {
                self.0.set_callbacks(None);
            }
            fn wrote(&self, _: &Path, _: Option<&str>, _: Option<&str>) {}
            fn cancelled(&self, _: &Path, _: Option<&str>, _: Option<&str>) {
                self.0.set_callbacks(None);
            }
        }

        let observer = Arc::new(WriteObserver::new());
        observer.set_callbacks(Some(Arc::new(SelfClearing(observer.clone()))));
        let g = observer
            .pending(Path::new("/r/a.ipynb"), None, Some("s1"))
            .unwrap();
        assert!(!observer.is_set());
        observer.cancel(Path::new("/r/a.ipynb"), None, Some("s1"), g);

        struct CancelClearing(Arc<WriteObserver>);
        impl WriteCallbacks for CancelClearing {
            fn wrote(&self, _: &Path, _: Option<&str>, _: Option<&str>) {}
            fn cancelled(&self, _: &Path, _: Option<&str>, _: Option<&str>) {
                self.0.set_callbacks(None);
            }
        }
        observer.set_callbacks(Some(Arc::new(CancelClearing(observer.clone()))));
        let g = observer
            .pending(Path::new("/r/a.ipynb"), None, Some("s1"))
            .unwrap();
        observer.cancel(Path::new("/r/a.ipynb"), None, Some("s1"), g);
        assert!(!observer.is_set());
    }
}
