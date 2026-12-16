//! Which server on this machine owns a notebook's room (#272).
//!
//! Two servers with a room open on one file would both autosave it and
//! each see the other's saves as outside changes. So a room takes an
//! exclusive lock on a file in the Jupyter runtime dir named for the
//! notebook's canonical path (`flock` on Unix, `LockFileEx` on Windows,
//! through [`std::fs::File::try_lock`]) and holds it while it is open. A
//! room that can't take it is read-only: it shows the owner's saves and
//! refuses edits. The operating system drops the lock when its process
//! exits, however it exits, so a crashed owner leaves nothing stale.
//!
//! The lock files are empty and are never deleted: removing one while
//! another server is about to lock it would let two servers own the file.
//!
//! A read-only room someone has open retries the lock every second and, on
//! each try, marks the file as wanted: it touches `<hash>.want` beside the `.lock` file
//! ([`Locks::want`]). The owner's room, once it has no clients, keeps the
//! lock for a minute in case a client reconnects; when the mark is fresh
//! ([`Locks::wanted`]) it retires after about a second instead, so the
//! waiting room turns writable on its next retry (#1150). A server that
//! predates the mark never writes one, so its waiting rooms still wait out
//! the owner's minute. A room that takes the lock removes the mark.
//!
//! The mark is only a hint. A forged or stale `.want` file can at most
//! shorten an empty room's grace from a minute to about a second: the owner
//! still keeps a room that has clients, unsaved edits or running cells, and
//! never releases the lock because of the mark alone. Unlike the lock
//! files, `.want` files are removed freely, since losing one costs a
//! waiter at most a second before the next retry writes it again.

use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::fs::{File, OpenOptions, TryLockError};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};

/// What [`Locks::acquire`] found.
pub(crate) enum Acquire {
    /// This room owns the file while it holds this.
    Held(RoomLock),
    /// Another process owns it.
    Elsewhere,
    /// Another room of this server holds it. A retiring room releases its
    /// lock before a new room can open, so this means two file ids for one
    /// file (a symlinked directory, a hard link, a case-insensitive name),
    /// which this doesn't solve: the room is writable and tries again
    /// (#400).
    HeldHere,
    /// No locking here: no lock dir, a file not on disk, or an error
    /// (logged). The room is writable, as before #272.
    Unavailable,
}

/// The locks one server holds, by canonical path, so it can tell its own
/// lock from another process's: a second `flock` on the same file in this
/// process fails just as one from elsewhere would.
#[derive(Default)]
pub(crate) struct Locks {
    dir: Option<PathBuf>,
    held: Arc<Mutex<HashSet<PathBuf>>>,
}

/// A held lock; dropping it releases the file.
pub(crate) struct RoomLock {
    /// `None` only while dropping.
    file: Option<File>,
    path: PathBuf,
    held: Arc<Mutex<HashSet<PathBuf>>>,
}

impl Drop for RoomLock {
    fn drop(&mut self) {
        // Release the file under the guard, before it leaves the held set:
        // a probe in between would find it locked and not held here, and
        // report another process.
        let mut held = self.held.lock().expect("held locks");
        drop(self.file.take());
        held.remove(&self.path);
    }
}

impl Locks {
    /// Locks kept in `dir`, or none when `None` (iOS, which has no runtime
    /// dir; #966).
    pub(crate) fn new(dir: Option<PathBuf>) -> Self {
        Locks {
            dir,
            held: Arc::default(),
        }
    }

    /// Try to own `file` (an absolute path on disk).
    pub(crate) fn acquire(&self, file: &Path) -> Acquire {
        let Some(dir) = &self.dir else {
            return Acquire::Unavailable;
        };
        let Ok(canonical) = file.canonicalize() else {
            return Acquire::Unavailable;
        };
        // Held through the `try_lock`, so it never overlaps a probe of
        // this server's (`owned_elsewhere`): flock locks belong to the open
        // file, so the probe's lock would turn this room away as if
        // another process owned the file.
        let mut held = self.held.lock().expect("held locks");
        if held.contains(&canonical) {
            // Another room of this server owns it, under another file id.
            return Acquire::HeldHere;
        }
        let lock_file = match open(dir, &canonical) {
            Ok(f) => f,
            Err(e) => {
                tracing::warn!("cannot open a room lock in {}: {e}", dir.display());
                return Acquire::Unavailable;
            }
        };
        match lock_file.try_lock() {
            Ok(()) => {
                // The waiter got it: its mark is spent. Best effort, as
                // the mark is only a hint.
                let _ = std::fs::remove_file(dir.join(format!("{}.want", name_for(&canonical))));
                held.insert(canonical.clone());
                Acquire::Held(RoomLock {
                    file: Some(lock_file),
                    path: canonical,
                    held: self.held.clone(),
                })
            }
            Err(TryLockError::WouldBlock) => Acquire::Elsewhere,
            Err(TryLockError::Error(e)) => {
                tracing::warn!("cannot lock a room lock in {}: {e}", dir.display());
                Acquire::Unavailable
            }
        }
    }

    /// Mark `file` as wanted by a room of this server that can't take its
    /// lock, so the owner can release it promptly (#1150). A hint only:
    /// errors are logged and ignored.
    pub(crate) fn want(&self, file: &Path) {
        let Some(dir) = &self.dir else {
            return;
        };
        let Ok(canonical) = file.canonicalize() else {
            return;
        };
        let result = crate::server_info::create_private_dir(dir).and_then(|()| {
            OpenOptions::new()
                .create(true)
                .truncate(false)
                .write(true)
                .open(dir.join(format!("{}.want", name_for(&canonical))))?
                .set_modified(SystemTime::now())
        });
        if let Err(e) = result {
            tracing::debug!("cannot mark {} as wanted: {e}", file.display());
        }
    }

    /// Whether a room elsewhere marked `file` as wanted within `within`.
    /// A mark dated in the future counts as fresh, so a clock step
    /// doesn't hide a waiter for long.
    pub(crate) fn wanted(&self, file: &Path, within: Duration) -> bool {
        let Some(dir) = &self.dir else {
            return false;
        };
        let Ok(canonical) = file.canonicalize() else {
            return false;
        };
        let Ok(modified) = std::fs::metadata(dir.join(format!("{}.want", name_for(&canonical))))
            .and_then(|m| m.modified())
        else {
            return false;
        };
        SystemTime::now()
            .duration_since(modified)
            .map_or(true, |age| age <= within)
    }

    /// Whether another process owns `file`, for the contents API's
    /// `writable`. Takes and drops the lock to find out, holding this
    /// server's held set throughout, so a room of this server opening at
    /// the same moment waits rather than being turned away. While the
    /// probe holds it, another server's room opening on the file finds it
    /// owned and starts read-only; it takes the lock on its next retry,
    /// within a second.
    pub(crate) fn owned_elsewhere(&self, file: &Path) -> bool {
        let Some(dir) = &self.dir else {
            return false;
        };
        let Ok(canonical) = file.canonicalize() else {
            return false;
        };
        let held = self.held.lock().expect("held locks");
        if held.contains(&canonical) {
            return false;
        }
        match open(dir, &canonical).map(|f| f.try_lock()) {
            Ok(Err(TryLockError::WouldBlock)) => true,
            // Ok(Ok(())): free; the lock drops with the file here.
            _ => false,
        }
    }
}

fn open(dir: &Path, canonical: &Path) -> std::io::Result<File> {
    crate::server_info::create_private_dir(dir)?;
    OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join(format!("{}.lock", name_for(canonical))))
}

/// The file name stem, in the lock dir, for a notebook's canonical path:
/// `<stem>.lock` is its lock and `<stem>.want` its mark.
fn name_for(canonical: &Path) -> String {
    hex::encode(Sha256::digest(canonical.as_os_str().as_encoded_bytes()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn one_owner_at_a_time_across_processes() {
        let dir = tempfile::tempdir().unwrap();
        let nb = dir.path().join("a.ipynb");
        std::fs::write(&nb, "{}").unwrap();
        let locks_dir = Some(dir.path().join("locks"));
        // Two servers: separate lock sets, as in two processes.
        let one = Locks::new(locks_dir.clone());
        let two = Locks::new(locks_dir);

        let Acquire::Held(held) = one.acquire(&nb) else {
            panic!("the first server owns it")
        };
        assert!(matches!(two.acquire(&nb), Acquire::Elsewhere));
        assert!(two.owned_elsewhere(&nb));
        // Its own lock is not "elsewhere" to the owner.
        assert!(!one.owned_elsewhere(&nb));
        // The same file however it is spelled.
        let spelled = dir.path().join(".").join("a.ipynb");
        assert!(matches!(two.acquire(&spelled), Acquire::Elsewhere));

        drop(held);
        assert!(!two.owned_elsewhere(&nb));
        assert!(matches!(two.acquire(&nb), Acquire::Held(_)));
    }

    #[test]
    fn a_probe_never_turns_this_servers_own_room_away() {
        let dir = tempfile::tempdir().unwrap();
        let nb = dir.path().join("a.ipynb");
        std::fs::write(&nb, "{}").unwrap();
        let locks = Arc::new(Locks::new(Some(dir.path().join("locks"))));
        let stop = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let prober = {
            let (locks, stop, nb) = (locks.clone(), stop.clone(), nb.clone());
            std::thread::spawn(move || {
                while !stop.load(std::sync::atomic::Ordering::Relaxed) {
                    assert!(!locks.owned_elsewhere(&nb));
                }
            })
        };
        for _ in 0..2000 {
            match locks.acquire(&nb) {
                Acquire::Held(lock) => drop(lock),
                Acquire::Elsewhere => panic!("this server's probe turned its room away"),
                _ => panic!("no locking"),
            }
        }
        stop.store(true, std::sync::atomic::Ordering::Relaxed);
        prober.join().unwrap();
    }

    #[test]
    fn a_second_room_in_one_server_is_told_to_retry() {
        let dir = tempfile::tempdir().unwrap();
        let nb = dir.path().join("a.ipynb");
        std::fs::write(&nb, "{}").unwrap();
        let locks = Locks::new(Some(dir.path().join("locks")));
        let Acquire::Held(held) = locks.acquire(&nb) else {
            panic!("the first room owns it")
        };
        assert!(matches!(locks.acquire(&nb), Acquire::HeldHere));
        drop(held);
        assert!(matches!(locks.acquire(&nb), Acquire::Held(_)));
    }

    #[test]
    fn no_dir_or_no_file_means_no_locking() {
        let dir = tempfile::tempdir().unwrap();
        let nb = dir.path().join("a.ipynb");
        std::fs::write(&nb, "{}").unwrap();
        assert!(matches!(
            Locks::new(None).acquire(&nb),
            Acquire::Unavailable
        ));
        let locks = Locks::new(Some(dir.path().join("locks")));
        assert!(matches!(
            locks.acquire(&dir.path().join("missing.ipynb")),
            Acquire::Unavailable
        ));
    }

    #[test]
    fn a_want_mark_is_fresh_until_it_ages() {
        let dir = tempfile::tempdir().unwrap();
        let nb = dir.path().join("a.ipynb");
        std::fs::write(&nb, "{}").unwrap();
        let locks_dir = dir.path().join("locks");
        let locks = Locks::new(Some(locks_dir.clone()));
        let within = Duration::from_secs(5);
        assert!(!locks.wanted(&nb, within), "no mark yet");
        locks.want(&nb);
        assert!(locks.wanted(&nb, within));
        let mark = locks_dir.join(format!("{}.want", name_for(&nb.canonicalize().unwrap())));
        let set = |t: SystemTime| {
            OpenOptions::new()
                .write(true)
                .open(&mark)
                .unwrap()
                .set_modified(t)
                .unwrap()
        };
        set(SystemTime::now() - Duration::from_secs(10));
        assert!(!locks.wanted(&nb, within), "an old mark is stale");
        set(SystemTime::now() + Duration::from_secs(3600));
        assert!(locks.wanted(&nb, within), "a future mark counts as fresh");
        locks.want(&nb);
        assert!(locks.wanted(&nb, within), "wanting again refreshes it");
    }

    #[test]
    fn taking_the_lock_removes_the_mark() {
        let dir = tempfile::tempdir().unwrap();
        let nb = dir.path().join("a.ipynb");
        std::fs::write(&nb, "{}").unwrap();
        let locks = Locks::new(Some(dir.path().join("locks")));
        locks.want(&nb);
        assert!(locks.wanted(&nb, Duration::from_secs(5)));
        let Acquire::Held(_held) = locks.acquire(&nb) else {
            panic!("free to take")
        };
        assert!(!locks.wanted(&nb, Duration::from_secs(5)));
    }

    #[test]
    fn a_mark_needs_a_dir_and_a_file() {
        let dir = tempfile::tempdir().unwrap();
        let nb = dir.path().join("a.ipynb");
        std::fs::write(&nb, "{}").unwrap();
        let none = Locks::new(None);
        none.want(&nb);
        assert!(!none.wanted(&nb, Duration::from_secs(5)));
        let locks = Locks::new(Some(dir.path().join("locks")));
        locks.want(&dir.path().join("missing.ipynb"));
        assert!(!dir.path().join("locks").exists(), "nothing to mark");
    }
}
