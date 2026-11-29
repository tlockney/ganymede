//! Local-filesystem [`Contents`].

use std::collections::HashMap;
use std::fs::{self, Metadata};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, PoisonError};
use std::time::SystemTime;

use async_trait::async_trait;
use base64::engine::general_purpose::STANDARD as BASE64;
use base64::Engine;
use ganymede_nbformat::Notebook;
use jiff::{SignedDuration, Timestamp};
use serde_json::Value;

use crate::model::{
    Checkpoint, ContentType, ContentsModel, Format, GetOptions, IfMatch, SaveRequest,
};
use crate::paths::{path_under, ApiPath};
use crate::trust::{self, Notary};
use crate::{Contents, Error, OpenFile, Result};

/// The one checkpoint id `jupyter_server`'s `FileCheckpoints` uses.
pub const CHECKPOINT_ID: &str = "checkpoint";
/// Name of the per-directory checkpoint folder when no
/// [`FsOptions::checkpoint_dir`] is configured.
pub const DEFAULT_CHECKPOINT_DIR: &str = ".ipynb_checkpoints";

/// How much newer than the client's `last_modified` the file on disk may be
/// before a save is a conflict. A client echoing the `last_modified` the
/// server reported is within it (that value is the mtime cut to
/// microseconds); the slack covers clients that round it to coarser units.
const CONFLICT_WINDOW: SignedDuration = SignedDuration::from_millis(500);

// Lenient base64 decoder for uploads: `jupyter_server` uses
// `base64.decodebytes`, which ignores padding problems and whitespace.
// Shared with the notebook export, so the two accept the same input.
use ganymede_nbformat::BASE64_LENIENT;

/// Callback invoked on the write's blocking thread right before a write takes
/// effect on disk: `(canonical_path, planned_after)`, where `planned_after` is
/// the temp file's [`file_stamp`](crate::file_stamp) right before the rename,
/// or `None` when the file is modified in place (a later chunk append).
pub type WriteHook = Arc<dyn Fn(&Path, Option<&str>) + Send + Sync>;

tokio::task_local! {
    static WRITE_HOOK: WriteHook;
}

/// Runs `fut` with `hook` invoked right before any local file write inside
/// [`FsContents`] puts new bytes into place (other than new untitled files,
/// copies into a directory, and checkpoints).
pub async fn with_write_hook<F>(hook: WriteHook, fut: F) -> F::Output
where
    F: std::future::Future,
{
    WRITE_HOOK.scope(hook, fut).await
}

fn current_hook() -> Option<WriteHook> {
    WRITE_HOOK.try_with(Arc::clone).ok()
}

/// The canonical path of `resolved`, which has already followed symlinks.
/// When the file does not exist yet (a new file or dangling symlink target),
/// canonicalizes its existing parent directory and keeps its file name.
fn canonical_target(resolved: &Path) -> PathBuf {
    if let Ok(c) = fs::canonicalize(resolved) {
        return c;
    }
    match (
        resolved.parent().and_then(|p| fs::canonicalize(p).ok()),
        resolved.file_name(),
    ) {
        (Some(dir), Some(name)) => dir.join(name),
        _ => resolved.to_path_buf(),
    }
}

/// Options for [`FsContents`].
#[derive(Debug, Clone, Default)]
pub struct FsOptions {
    /// Where checkpoints live.
    ///
    /// `None` (the default) is `jupyter_server`'s layout: the checkpoint of
    /// `dir/name.ext` is `<root>/dir/.ipynb_checkpoints/name-checkpoint.ext`.
    ///
    /// `Some(dir)` keeps checkpoints out of the root, which matters when the
    /// root is an iCloud-synced folder: the checkpoint of `dir/name.ext` is
    /// then `<dir>/dir/name-checkpoint.ext`, mirroring the root's layout so
    /// that files of the same name in different directories do not collide.
    pub checkpoint_dir: Option<PathBuf>,
    /// Serve paths with a component starting with `.`. Off by default: such
    /// paths are 404 on read and 400 on write, and skipped in listings.
    pub allow_hidden: bool,
    /// Refuse every mutation with `Forbidden` and report `writable: false`.
    pub read_only: bool,
    /// Notebook trust. With a notary, notebooks are served with
    /// `metadata.trusted` on every code cell and signed on save when all
    /// their code cells are trusted, as `jupyter_server` does (see
    /// [`crate::trust`]). `None` serves notebooks as they are on disk and
    /// refuses [`Contents::trust`].
    pub notary: Option<Arc<Notary>>,
}

/// [`Contents`] over a directory on the local filesystem.
///
/// All I/O is `std::fs` on a `spawn_blocking` thread. Every call starts from
/// the disk; nothing is cached, so files changed underneath the server (by
/// iCloud, an editor, another client) are seen on the next request.
#[derive(Debug, Clone)]
pub struct FsContents {
    inner: Arc<Inner>,
}

#[derive(Debug)]
struct Inner {
    /// Canonical root; everything served resolves under it.
    root: PathBuf,
    options: FsOptions,
    /// One lock per path being saved, so the conflict check and the write
    /// of one save are not interleaved with another save of the same path.
    save_locks: Mutex<HashMap<PathBuf, Arc<Mutex<()>>>>,
    /// `options.checkpoint_dir`, canonicalized once it exists.
    checkpoint_base: std::sync::OnceLock<PathBuf>,
}

impl FsContents {
    /// Serve `root_dir`, which must exist and be a directory. The root is
    /// canonicalized so that symlink checks compare like with like.
    pub fn new(root_dir: impl AsRef<Path>, options: FsOptions) -> Result<Self> {
        let root = root_dir.as_ref().canonicalize()?;
        if !root.is_dir() {
            return Err(Error::Io(io::Error::new(
                io::ErrorKind::NotADirectory,
                format!("contents root is not a directory: {}", root.display()),
            )));
        }
        Ok(Self {
            inner: Arc::new(Inner {
                root,
                options,
                save_locks: Mutex::default(),
                checkpoint_base: std::sync::OnceLock::new(),
            }),
        })
    }

    /// The canonical root directory.
    pub fn root(&self) -> &Path {
        &self.inner.root
    }

    pub fn options(&self) -> &FsOptions {
        &self.inner.options
    }

    /// Read a regular file for a cross-mount copy, enforcing read-side
    /// containment and hidden-file rules. Returns `(source_name, bytes)`.
    pub(crate) async fn read_for_copy(&self, from_path: &str) -> Result<(String, Vec<u8>)> {
        let from_path = from_path.to_owned();
        self.run(move |i| i.read_for_copy(&from_path)).await
    }

    /// Write bytes from a cross-mount copy into `to_path` (either reserving a
    /// `-CopyN` name inside an existing directory or writing directly to a
    /// named file path), enforcing write-side containment, read-only, and
    /// notebook trust signing rules.
    pub(crate) async fn write_copy(
        &self,
        source_name: &str,
        to_path: &str,
        bytes: Vec<u8>,
    ) -> Result<ContentsModel> {
        let source_name = source_name.to_owned();
        let to_path = to_path.to_owned();
        self.run(move |i| i.write_copy(&source_name, &to_path, &bytes))
            .await
    }

    async fn run<T, F>(&self, f: F) -> Result<T>
    where
        T: Send + 'static,
        F: FnOnce(&Inner) -> Result<T> + Send + 'static,
    {
        let inner = Arc::clone(&self.inner);
        let hook = current_hook();
        tokio::task::spawn_blocking(move || match hook {
            Some(hook) => WRITE_HOOK.sync_scope(hook, || f(&inner)),
            None => f(&inner),
        })
        .await
        .map_err(|e| Error::Io(io::Error::other(e)))?
    }
}

#[async_trait]
impl Contents for FsContents {
    async fn get(&self, path: &str, options: GetOptions) -> Result<ContentsModel> {
        let path = path.to_owned();
        self.run(move |i| i.get(&path, options)).await
    }

    async fn open_file(&self, path: &str) -> Result<Option<OpenFile>> {
        let path = path.to_owned();
        self.run(move |i| i.open_file(&path).map(Some)).await
    }

    async fn save(&self, path: &str, request: SaveRequest) -> Result<ContentsModel> {
        let path = path.to_owned();
        self.run(move |i| i.save(&path, request)).await
    }

    async fn delete(&self, path: &str) -> Result<()> {
        let path = path.to_owned();
        self.run(move |i| i.delete(&path)).await
    }

    async fn rename(&self, old_path: &str, new_path: &str) -> Result<ContentsModel> {
        let (old_path, new_path) = (old_path.to_owned(), new_path.to_owned());
        self.run(move |i| i.rename(&old_path, &new_path)).await
    }

    async fn new_untitled(
        &self,
        parent_dir: &str,
        kind: ContentType,
        ext: Option<&str>,
    ) -> Result<ContentsModel> {
        let parent_dir = parent_dir.to_owned();
        let ext = ext.map(str::to_owned);
        self.run(move |i| i.new_untitled(&parent_dir, kind, ext.as_deref()))
            .await
    }

    async fn copy(&self, from_path: &str, to_dir: Option<&str>) -> Result<ContentsModel> {
        let from_path = from_path.to_owned();
        let to_dir = to_dir.map(str::to_owned);
        self.run(move |i| i.copy(&from_path, to_dir.as_deref()))
            .await
    }

    async fn list_checkpoints(&self, path: &str) -> Result<Vec<Checkpoint>> {
        let path = path.to_owned();
        self.run(move |i| i.list_checkpoints(&path)).await
    }

    async fn create_checkpoint(&self, path: &str) -> Result<Checkpoint> {
        let path = path.to_owned();
        self.run(move |i| i.create_checkpoint(&path)).await
    }

    async fn restore_checkpoint(&self, path: &str, checkpoint_id: &str) -> Result<()> {
        let (path, id) = (path.to_owned(), checkpoint_id.to_owned());
        self.run(move |i| i.restore_checkpoint(&path, &id)).await
    }

    async fn delete_checkpoint(&self, path: &str, checkpoint_id: &str) -> Result<()> {
        let (path, id) = (path.to_owned(), checkpoint_id.to_owned());
        self.run(move |i| i.delete_checkpoint(&path, &id)).await
    }

    async fn trust(&self, path: &str) -> Result<()> {
        let path = path.to_owned();
        self.run(move |i| i.trust(&path)).await
    }
}

/// A validated API path together with its location on disk.
#[derive(Debug, Clone)]
struct Resolved {
    api: ApiPath,
    os: PathBuf,
}

// Path resolution and safety.
impl Inner {
    /// Validate `path` and check that nothing on disk (a symlink) makes it
    /// resolve outside the root. Does not apply the hidden-path policy.
    fn resolve(&self, path: &str) -> Result<Resolved> {
        let api = ApiPath::parse(path)?;
        let os = api.os_path(&self.root);
        self.check_inside_root(&os)?;
        Ok(Resolved { api, os })
    }

    /// [`Inner::resolve`] plus the read-side hidden policy: hidden paths are
    /// a 404, as `jupyter_server` answers a GET, with [`Error::Hidden`]
    /// saying why.
    fn resolve_for_read(&self, path: &str) -> Result<Resolved> {
        let r = self.resolve(path)?;
        if r.api.is_hidden() && !self.options.allow_hidden {
            return Err(if fs::symlink_metadata(&r.os).is_ok() {
                Error::Hidden(r.api.to_string())
            } else {
                Error::NotFound(r.api.to_string())
            });
        }
        Ok(r)
    }

    /// [`Inner::resolve`] plus the write-side policies: `Forbidden` when the
    /// root is read-only, `BadRequest` for hidden paths (as `jupyter_server`
    /// answers a save, delete or rename of one).
    fn resolve_for_write(&self, path: &str) -> Result<Resolved> {
        if self.options.read_only {
            return Err(Error::Forbidden("contents root is read-only".into()));
        }
        let r = self.resolve(path)?;
        if r.api.is_hidden() && !self.options.allow_hidden {
            return Err(Error::BadRequest(format!(
                "Cannot create, modify or delete hidden file or directory: {}",
                r.api
            )));
        }
        Ok(r)
    }

    /// Whether `to` lies inside the directory `from` once every alias is
    /// resolved: `Sub` to `sub/x` on a case-insensitive volume, or to
    /// `link/x` where `link` is a symlink to `Sub` or to a directory inside
    /// it. `rename(2)` answers those with EINVAL. Canonicalizes the deepest
    /// existing ancestor of `to`'s parent, then compares each directory
    /// from there up to the root with `from`.
    fn lands_in(&self, to: &Path, from: &Path, from_meta: &Metadata) -> bool {
        let Some(existing) = to.ancestors().skip(1).find(|p| p.exists()) else {
            return false;
        };
        let Ok(target) = existing.canonicalize() else {
            return false;
        };
        let from_canonical = from.canonicalize().ok();
        target
            .ancestors()
            .take_while(|p| *p != self.root && p.starts_with(&self.root))
            .any(|p| same_dir(p, from_canonical.as_deref(), from_meta))
    }

    /// `os` was built from the canonical root and validated components, so
    /// the only way it can point outside the root is through a symlink.
    /// Canonicalize the deepest existing ancestor (the path itself if it
    /// exists) and check it is under the root. A dangling symlink is
    /// rejected too: writing through it would create a file at its target.
    fn check_inside_root(&self, os: &Path) -> Result<()> {
        // Name the API path, not the OS path: clients should not learn
        // where the root is on disk.
        let escape = || {
            let api = os.strip_prefix(&self.root).unwrap_or(Path::new(""));
            let api = api.to_string_lossy().replace('\\', "/");
            Error::OutsideRoot(format!("{api} is outside the contents root"))
        };
        if resolves_under(&self.root, os)? {
            Ok(())
        } else {
            Err(escape())
        }
    }

    fn stat(&self, r: &Resolved) -> Result<Metadata> {
        fs::metadata(&r.os).map_err(|e| io_to_error(e, &r.api))
    }
}

// Models.
impl Inner {
    fn base_model(&self, r: &Resolved, meta: &Metadata, kind: ContentType) -> ContentsModel {
        ContentsModel {
            name: r.api.name().to_owned(),
            path: r.api.to_string(),
            kind,
            created: format_time(created_time(meta)),
            last_modified: format_time(meta.modified().unwrap_or(SystemTime::UNIX_EPOCH)),
            mimetype: None,
            format: None,
            content: None,
            writable: !self.options.read_only && !meta.permissions().readonly(),
            size: (kind != ContentType::Directory).then_some(meta.len()),
            hash: None,
            hash_algorithm: None,
            message: None,
        }
    }

    /// Model of a directory entry, never with content.
    fn entry_model(&self, r: &Resolved, meta: &Metadata) -> ContentsModel {
        if meta.is_dir() {
            self.base_model(r, meta, ContentType::Directory)
        } else if r.api.name().ends_with(".ipynb") {
            self.base_model(r, meta, ContentType::Notebook)
        } else {
            let mut model = self.base_model(r, meta, ContentType::File);
            model.mimetype = guess_mime(&r.os);
            model
        }
    }

    /// Open a regular file for streaming, under the rules of [`Inner::get`]
    /// with a file type hint. The length is the open handle's.
    fn open_file(&self, path: &str) -> Result<OpenFile> {
        let r = self.resolve_for_read(path)?;
        let meta = self.stat(&r)?;
        if meta.is_dir() {
            return Err(Error::BadRequest(format!(
                "{} is a directory, not a file",
                r.api
            )));
        }
        if !meta.is_file() {
            return Err(Error::NotFound(r.api.to_string()));
        }
        let file = fs::File::open(&r.os).map_err(|e| io_to_error(e, &r.api))?;
        let len = file.metadata().map_err(|e| io_to_error(e, &r.api))?.len();
        Ok(OpenFile {
            name: r.api.name().to_owned(),
            file,
            len,
        })
    }

    fn get(&self, path: &str, options: GetOptions) -> Result<ContentsModel> {
        let r = self.resolve_for_read(path)?;
        let meta = self.stat(&r)?;
        if meta.is_dir() {
            if let Some(hint @ (ContentType::File | ContentType::Notebook)) = options.type_hint {
                return Err(Error::BadRequest(format!(
                    "{} is a directory, not a {hint}",
                    r.api
                )));
            }
            self.dir_model(&r, &meta, options.content)
        } else if meta.is_file() {
            if options.type_hint == Some(ContentType::Directory) {
                return Err(Error::BadRequest(format!("{} is not a directory", r.api)));
            }
            let as_notebook = options.type_hint == Some(ContentType::Notebook)
                || (options.type_hint.is_none() && r.api.name().ends_with(".ipynb"));
            // Read once, so the hash is of the bytes the content came from.
            let bytes = if options.content || options.hash {
                Some(fs::read(&r.os).map_err(|e| io_to_error(e, &r.api))?)
            } else {
                None
            };
            let hash = match (&bytes, options.hash) {
                (Some(bytes), true) => Some(sha256_hex(bytes)),
                _ => None,
            };
            let content = bytes.filter(|_| options.content);
            let mut model = if as_notebook {
                self.notebook_model(&r, &meta, content)?
            } else {
                self.file_model(&r, &meta, content, options.format)?
            };
            if let Some(hash) = hash {
                model.hash = Some(hash);
                model.hash_algorithm = Some("sha256".into());
            }
            Ok(model)
        } else {
            Err(Error::NotFound(r.api.to_string()))
        }
    }

    fn get_without_content(&self, api: &ApiPath) -> Result<ContentsModel> {
        self.get(&api.to_string(), GetOptions::default())
    }

    fn dir_model(&self, r: &Resolved, meta: &Metadata, content: bool) -> Result<ContentsModel> {
        let mut model = self.base_model(r, meta, ContentType::Directory);
        if !content {
            return Ok(model);
        }
        let mut children = Vec::new();
        for entry in fs::read_dir(&r.os).map_err(|e| io_to_error(e, &r.api))? {
            let entry = entry?;
            let os_name = entry.file_name();
            let Some(name) = os_name.to_str() else {
                tracing::warn!(dir = %r.api, "skipping entry with non-UTF-8 name");
                continue;
            };
            if !self.options.allow_hidden && name.starts_with('.') {
                continue;
            }
            let child = Resolved {
                api: r.api.join(name),
                os: entry.path(),
            };
            if self.check_inside_root(&child.os).is_err() {
                tracing::debug!(path = %child.api, "skipping entry that resolves outside the root");
                continue;
            }
            let child_meta = match fs::metadata(&child.os) {
                Ok(m) => m,
                Err(e) => {
                    tracing::warn!(path = %child.api, error = %e, "skipping unreadable entry");
                    continue;
                }
            };
            if !(child_meta.is_dir() || child_meta.is_file()) {
                continue;
            }
            children.push(self.entry_model(&child, &child_meta));
        }
        children.sort_by(|a, b| a.name.cmp(&b.name));
        let children = children
            .into_iter()
            .map(serde_json::to_value)
            .collect::<std::result::Result<Vec<_>, _>>()?;
        model.format = Some(Format::Json);
        model.content = Some(Value::Array(children));
        Ok(model)
    }

    fn file_model(
        &self,
        r: &Resolved,
        meta: &Metadata,
        content: Option<Vec<u8>>,
        format: Option<Format>,
    ) -> Result<ContentsModel> {
        let mut model = self.base_model(r, meta, ContentType::File);
        let guessed = guess_mime(&r.os);
        let Some(bytes) = content else {
            model.mimetype = guessed;
            return Ok(model);
        };
        let (value, format) = match format {
            None | Some(Format::Text) => match String::from_utf8(bytes) {
                Ok(text) => (text, Format::Text),
                Err(e) => {
                    if format == Some(Format::Text) {
                        return Err(Error::BadRequest(format!("{} is not UTF-8 encoded", r.api)));
                    }
                    (BASE64.encode(e.into_bytes()), Format::Base64)
                }
            },
            // jupyter_server base64-encodes for any format other than text.
            Some(Format::Base64) | Some(Format::Json) => (BASE64.encode(&bytes), Format::Base64),
        };
        let default_mime = match format {
            Format::Text => "text/plain",
            _ => "application/octet-stream",
        };
        model.mimetype = Some(guessed.unwrap_or_else(|| default_mime.to_owned()));
        model.format = Some(format);
        model.content = Some(Value::String(value));
        Ok(model)
    }

    fn notebook_model(
        &self,
        r: &Resolved,
        meta: &Metadata,
        content: Option<Vec<u8>>,
    ) -> Result<ContentsModel> {
        let mut model = self.base_model(r, meta, ContentType::Notebook);
        let Some(bytes) = content else {
            return Ok(model);
        };
        let (notebook, report) = Notebook::from_slice_with_report(&bytes)
            .map_err(|e| Error::BadRequest(format!("Unreadable Notebook: {} {e}", r.api)))?;
        // `nbformat.read` output, as jupyter_server serves it: multi-line
        // sources rejoined into strings, transient metadata stripped.
        let mut content = serde_json::to_value(&notebook)?;
        if let Some(notary) = &self.options.notary {
            // jupyter_server's mark_trusted_cells.
            let trusted = notary.check_signature(&content);
            if !trusted {
                tracing::debug!("Notebook {} is not trusted", r.api);
            }
            trust::mark_cells(&mut content, trusted);
        }
        model.content = Some(content);
        model.format = Some(Format::Json);
        model.message = report.validation_message();
        Ok(model)
    }
}

// Writes.
impl Inner {
    fn save(&self, path: &str, request: SaveRequest) -> Result<ContentsModel> {
        self.save_with_notify(path, request, true)
    }

    fn save_with_notify(
        &self,
        path: &str,
        request: SaveRequest,
        notify: bool,
    ) -> Result<ContentsModel> {
        let r = self.resolve_for_write(path)?;
        let (message, hash) =
            self.with_save_lock(&r.os, || self.save_locked(&r, request, notify))?;
        let mut model = self.get_without_content(&r.api)?;
        model.message = message;
        if let Some(hash) = hash {
            model.hash = Some(hash);
            model.hash_algorithm = Some("sha256".into());
        }
        Ok(model)
    }

    /// Run `f` holding the save lock of `os`. Entries are dropped once no
    /// save of that path is running or waiting. The lock is the file's,
    /// not the name's: two paths to one file (a symlink, another case on
    /// a case-insensitive volume) share it, see [`save_lock_key`].
    fn with_save_lock<T>(&self, os: &Path, f: impl FnOnce() -> Result<T>) -> Result<T> {
        let key = save_lock_key(os);
        let os = key.as_path();
        let lock = {
            let mut locks = self
                .save_locks
                .lock()
                .unwrap_or_else(PoisonError::into_inner);
            Arc::clone(locks.entry(os.to_path_buf()).or_default())
        };
        let result = {
            let _guard = lock.lock().unwrap_or_else(PoisonError::into_inner);
            f()
        };
        let mut locks = self
            .save_locks
            .lock()
            .unwrap_or_else(PoisonError::into_inner);
        // The map's reference and ours: nobody else holds or waits on it.
        if Arc::strong_count(&lock) == 2 {
            locks.remove(os);
        }
        result
    }

    /// Returns the validation message of a notebook that broke the schema
    /// and the sha256 of the bytes written for a file or notebook.
    fn save_locked(
        &self,
        r: &Resolved,
        request: SaveRequest,
        notify: bool,
    ) -> Result<(Option<String>, Option<String>)> {
        if let Some(cond) = &request.if_match {
            // Later chunks append to the upload in progress.
            if request.chunk.is_none_or(|c| c == 1) {
                check_precondition(r, cond)?;
            }
        }
        let hook = notify.then(current_hook).flatten();
        if let Some(chunk) = request.chunk {
            return self
                .save_chunk(r, chunk, request, hook.as_ref())
                .map(|()| (None, None));
        }
        let mut message = None;
        let mut hash = None;
        match request.kind {
            ContentType::Directory => self.save_directory(r)?,
            ContentType::Notebook | ContentType::File => {
                let content = request
                    .content
                    .ok_or_else(|| Error::BadRequest("No file content provided".into()))?;
                if let Some(ts) = &request.last_modified {
                    self.check_conflict(r, ts)?;
                }
                let mut sign = None;
                let bytes = match request.kind {
                    ContentType::Notebook => {
                        let mut content = content;
                        // jupyter_server's check_and_sign: trusted when every
                        // code cell is, judged on the client's `trusted` flags.
                        let trusted =
                            self.options.notary.is_some() && trust::check_cells(&mut content);
                        let (notebook, report) = Notebook::from_value_with_report(content)
                            .map_err(|e| Error::BadRequest(format!("Invalid notebook: {e}")))?;
                        message = report.validation_message();
                        if self.options.notary.is_some() && !trusted {
                            tracing::debug!("Notebook {} is not trusted", r.api);
                        }
                        let bytes = notebook.to_file_string().into_bytes();
                        if trusted {
                            // Sign the notebook as `get` will serve it: read
                            // back from what is written, which leaves out
                            // what writing strips (an upgraded nbformat 3
                            // notebook's `orig_nbformat`).
                            sign = Some(serde_json::to_value(Notebook::from_slice(&bytes)?)?);
                        }
                        bytes
                    }
                    _ => file_bytes(&r.api, request.format, content)?,
                };
                if r.os.is_dir() {
                    return Err(Error::BadRequest(format!("{} is a directory", r.api)));
                }
                // Sign before writing, as jupyter_server's save calls
                // check_and_sign before _save_notebook: a reader that
                // sees the new file then finds its signature (#617).
                if let Some(nb) = sign {
                    self.sign(&r.api, &nb);
                }
                self.atomic_write_observed(&r.os, &r.api, &bytes, hook.as_ref())?;
                hash = Some(sha256_hex(&bytes));
                // jupyter_server: "One checkpoint should always exist for
                // notebooks", so the first save can be reverted to.
                if request.kind == ContentType::Notebook && !self.checkpoint_path(&r.api).is_file()
                {
                    if let Err(e) = self.write_checkpoint(r) {
                        tracing::warn!(path = %r.api, error = %e, "could not create the first checkpoint");
                    }
                }
            }
        }
        Ok((message, hash))
    }

    /// One piece of a chunked upload, as jupyter_server's
    /// `LargeFileManager.save`: chunk 1 writes the file, any other chunk
    /// (2, 3, ... and -1 for the last) appends to it.
    fn save_chunk(
        &self,
        r: &Resolved,
        chunk: i64,
        request: SaveRequest,
        hook: Option<&WriteHook>,
    ) -> Result<()> {
        if request.kind != ContentType::File {
            return Err(Error::BadRequest(format!(
                "File type \"{}\" is not supported for large file transfer",
                request.kind.as_str()
            )));
        }
        let content = request
            .content
            .ok_or_else(|| Error::BadRequest("No file content provided".into()))?;
        let bytes = file_bytes(&r.api, request.format, content)?;
        if r.os.is_dir() {
            return Err(Error::BadRequest(format!("{} is a directory", r.api)));
        }
        if chunk == 1 {
            return self.atomic_write_observed(&r.os, &r.api, &bytes, hook);
        }
        let mut file = fs::OpenOptions::new()
            .append(true)
            .create(true)
            .open(&r.os)
            .map_err(|e| io_to_error(e, &r.api.parent()))?;
        if let Some(hook) = hook {
            let canonical = canonical_target(&r.os);
            hook(&canonical, None);
        }
        file.write_all(&bytes)?;
        Ok(())
    }

    fn save_directory(&self, r: &Resolved) -> Result<()> {
        match fs::metadata(&r.os) {
            Ok(meta) if meta.is_dir() => Ok(()),
            Ok(_) => Err(Error::BadRequest(format!("Not a directory: {}", r.api))),
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                fs::create_dir(&r.os).map_err(|e| io_to_error(e, &r.api.parent()))
            }
            Err(e) => Err(Error::Io(e)),
        }
    }

    /// The external-change check. The file on disk must not be newer than
    /// the client's `last_modified` by more than [`CONFLICT_WINDOW`].
    fn check_conflict(&self, r: &Resolved, client_ts: &str) -> Result<()> {
        let client: Timestamp = client_ts
            .parse()
            .map_err(|e| Error::BadRequest(format!("invalid last_modified {client_ts:?}: {e}")))?;
        let meta = match fs::metadata(&r.os) {
            Ok(meta) => meta,
            Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(e) => return Err(Error::Io(e)),
        };
        let disk = Timestamp::try_from(meta.modified()?)
            .map_err(|e| Error::Io(io::Error::new(io::ErrorKind::InvalidData, e)))?;
        if disk > client && disk.duration_since(client) > CONFLICT_WINDOW {
            return Err(Error::Conflict(format!(
                "{} changed on disk at {} after the client's copy from {}",
                r.api,
                format_datetime(disk),
                format_datetime(client)
            )));
        }
        Ok(())
    }

    /// Write `bytes` to `target` atomically with the shared
    /// [`ganymede_nbformat::atomic_write`]: temp file, fsync, rename. The
    /// mode of an existing target is kept, and a symlink (already checked to
    /// stay inside the root) has its target replaced, not the link.
    fn atomic_write(&self, target: &Path, api: &ApiPath, bytes: &[u8]) -> Result<()> {
        self.atomic_write_observed(target, api, bytes, None)
    }

    fn atomic_write_observed(
        &self,
        target: &Path,
        api: &ApiPath,
        bytes: &[u8],
        hook: Option<&WriteHook>,
    ) -> Result<()> {
        if target == self.root {
            return Err(Error::Forbidden("cannot write the contents root".into()));
        }
        let result = match hook {
            Some(hook) => {
                ganymede_nbformat::atomic_write_with(target, bytes, |temp_path, resolved| {
                    let canonical = canonical_target(resolved);
                    let stamp = crate::file_stamp(temp_path);
                    hook(&canonical, stamp.as_deref());
                })
            }
            None => ganymede_nbformat::atomic_write(target, bytes),
        };
        result.map_err(|e| {
            // An existing file is refused for itself; otherwise the
            // directory is what couldn't be written.
            if target.is_file() {
                io_to_error(e, api)
            } else {
                io_to_error(e, &api.parent())
            }
        })
    }

    fn delete(&self, path: &str) -> Result<()> {
        let r = self.resolve_for_write(path)?;
        if r.api.is_root() {
            return Err(Error::Forbidden("cannot delete the contents root".into()));
        }
        let meta = fs::symlink_metadata(&r.os).map_err(|e| io_to_error(e, &r.api))?;
        if meta.is_dir() {
            // A directory holding only its own checkpoint folder counts as
            // empty, as in jupyter_server.
            let checkpoint_folder = self
                .options
                .checkpoint_dir
                .is_none()
                .then_some(DEFAULT_CHECKPOINT_DIR);
            let non_empty = fs::read_dir(&r.os)?
                .filter_map(std::result::Result::ok)
                .any(|entry| checkpoint_folder.is_none_or(|cp| entry.file_name() != cp));
            if non_empty {
                return Err(Error::BadRequest(format!("Directory {} not empty", r.api)));
            }
            fs::remove_dir_all(&r.os)?;
        } else {
            fs::remove_file(&r.os)?;
        }
        self.delete_all_checkpoints(&r.api, meta.is_dir());
        Ok(())
    }

    fn rename(&self, old_path: &str, new_path: &str) -> Result<ContentsModel> {
        let from = self.resolve_for_write(old_path)?;
        let to = self.resolve_for_write(new_path)?;
        if from.api == to.api {
            return self.get_without_content(&to.api);
        }
        if from.api.is_root() || to.api.is_root() {
            return Err(Error::Forbidden("cannot rename the contents root".into()));
        }
        let meta = fs::symlink_metadata(&from.os).map_err(|e| io_to_error(e, &from.api))?;
        if meta.is_dir()
            && (path_under(&to.api.to_string(), &from.api.to_string()).is_some()
                || self.lands_in(&to.os, &from.os, &meta))
        {
            return Err(Error::BadRequest(format!(
                "Cannot move {} into itself ({})",
                from.api, to.api
            )));
        }
        // On a case-insensitive volume `to` exists when only the case
        // changes, as the source itself; the no-replace rename would call
        // that a conflict. jupyter_server allows it (`samefile`).
        let moved = if is_case_change(&from, &to, &meta) {
            fs::rename(&from.os, &to.os)
        } else {
            rename_noreplace(&from.os, &to.os)
        };
        moved.map_err(|e| match e.kind() {
            io::ErrorKind::AlreadyExists => {
                Error::Conflict(format!("File already exists: {}", to.api))
            }
            _ => io_to_error(e, &to.api.parent()),
        })?;
        self.rename_all_checkpoints(&from.api, &to.api, meta.is_dir());
        self.get_without_content(&to.api)
    }

    fn new_untitled(
        &self,
        parent_dir: &str,
        kind: ContentType,
        ext: Option<&str>,
    ) -> Result<ContentsModel> {
        let dir = self.resolve_for_write(parent_dir)?;
        if !self.stat(&dir)?.is_dir() {
            return Err(Error::NotFound(format!("No such directory: {}", dir.api)));
        }
        let (base, ext, insert) = match kind {
            ContentType::Notebook => ("Untitled", ".ipynb".to_owned(), ""),
            ContentType::File => ("untitled", normalize_ext(ext), ""),
            ContentType::Directory => ("Untitled Folder", String::new(), " "),
        };
        // Claim the name with an exclusive create, so a file another writer
        // makes between picking the name and writing it is not replaced.
        let name = if kind == ContentType::Directory {
            reserve_filename(&dir, &format!("{base}{ext}"), insert, |p| fs::create_dir(p))?
        } else {
            reserve_filename(&dir, &format!("{base}{ext}"), insert, create_new_file)?
        };
        let path = dir.api.join(&name).to_string();
        let request = match kind {
            ContentType::Notebook => SaveRequest::notebook(serde_json::to_value(Notebook::new())?),
            ContentType::File => SaveRequest::text(""),
            ContentType::Directory => SaveRequest::directory(),
        };
        self.save_with_notify(&path, request, false)
            .inspect_err(|_| {
                if kind != ContentType::Directory {
                    let _ = fs::remove_file(dir.os.join(&name));
                }
            })
    }

    fn read_for_copy(&self, from_path: &str) -> Result<(String, Vec<u8>)> {
        let from = self.resolve_for_read(from_path)?;
        let meta = self.stat(&from)?;
        if meta.is_dir() {
            return Err(Error::BadRequest("Can't copy directories".into()));
        }
        // A FIFO or device would block or never end the read (#489); `get`
        // doesn't serve one either.
        if !meta.is_file() {
            return Err(Error::NotFound(from.api.to_string()));
        }
        let bytes = fs::read(&from.os).map_err(|e| io_to_error(e, &from.api))?;
        Ok((from.api.name().to_owned(), bytes))
    }

    fn write_copy(&self, source_name: &str, to_path: &str, bytes: &[u8]) -> Result<ContentsModel> {
        let to = self.resolve_for_write(to_path)?;
        let reserved = fs::metadata(&to.os).is_ok_and(|m| m.is_dir());
        let dest = if reserved {
            let name = strip_copy_suffix(source_name);
            let to_name = reserve_filename(&to, &name, "-Copy", create_new_file)?;
            Resolved {
                os: to.os.join(&to_name),
                api: to.api.join(&to_name),
            }
        } else {
            to
        };
        if let Some(notary) = &self.options.notary {
            // jupyter_server copies through get and save, so the copy is
            // signed if the source was trusted or would be on save. The
            // bytes are the same, so is the signature. Signed before the
            // write, as `save` does (#617).
            if dest.api.name().ends_with(".ipynb") {
                let nb = Notebook::from_slice(bytes)
                    .ok()
                    .and_then(|n| serde_json::to_value(&n).ok());
                if let Some(nb) = nb {
                    if notary.check_signature(&nb) || trust::check_cells(&mut nb.clone()) {
                        self.sign(&dest.api, &nb);
                    }
                }
            }
        }
        let hook = (!reserved).then(current_hook).flatten();
        self.atomic_write_observed(&dest.os, &dest.api, bytes, hook.as_ref())
            .inspect_err(|_| {
                if reserved {
                    let _ = fs::remove_file(&dest.os);
                }
            })?;
        self.get_without_content(&dest.api)
    }

    fn copy(&self, from_path: &str, to_dir: Option<&str>) -> Result<ContentsModel> {
        if self.options.read_only {
            return Err(Error::Forbidden("contents root is read-only".into()));
        }
        let from = self.resolve_for_read(from_path)?;
        let meta = self.stat(&from)?;
        if meta.is_dir() {
            return Err(Error::BadRequest("Can't copy directories".into()));
        }
        // A FIFO or device would block or never end the read (#489); `get`
        // doesn't serve one either.
        if !meta.is_file() {
            return Err(Error::NotFound(from.api.to_string()));
        }
        let to_path = match to_dir {
            Some(dir) => dir.to_owned(),
            None => from.api.parent().to_string(),
        };
        let bytes = fs::read(&from.os).map_err(|e| io_to_error(e, &from.api))?;
        self.write_copy(from.api.name(), &to_path, &bytes)
    }

    /// Record the signature of `nb`, the notebook as served. A store error
    /// does not fail the save; the notebook is just not trusted next time.
    fn sign(&self, api: &ApiPath, nb: &Value) {
        if let Some(notary) = &self.options.notary {
            if let Err(e) = notary.sign(nb) {
                tracing::warn!(path = %api, error = %e, "could not sign notebook");
            }
        }
    }

    /// `jupyter_server`'s `trust_notebook`: sign the notebook as it is on
    /// disk, whatever its outputs.
    fn trust(&self, path: &str) -> Result<()> {
        let Some(notary) = &self.options.notary else {
            return Err(Error::BadRequest("notebook trust is not enabled".into()));
        };
        let r = self.resolve_for_read(path)?;
        let meta = self.stat(&r)?;
        if !meta.is_file() || !r.api.name().ends_with(".ipynb") {
            return Err(Error::BadRequest(format!("{} is not a notebook", r.api)));
        }
        let bytes = fs::read(&r.os).map_err(|e| io_to_error(e, &r.api))?;
        let notebook = Notebook::from_slice(&bytes)
            .map_err(|e| Error::BadRequest(format!("Unreadable Notebook: {} {e}", r.api)))?;
        tracing::info!("Trusting notebook {}", r.api);
        notary.sign(&serde_json::to_value(&notebook)?)
    }
}

// Checkpoints.
impl Inner {
    /// Where the checkpoint of `api` lives. See [`FsOptions::checkpoint_dir`].
    fn checkpoint_path(&self, api: &ApiPath) -> PathBuf {
        let (stem, ext) = splitext(api.name());
        let filename = format!("{stem}-{CHECKPOINT_ID}{ext}");
        let parent = api.parent();
        match &self.options.checkpoint_dir {
            None => parent
                .os_path(&self.root)
                .join(DEFAULT_CHECKPOINT_DIR)
                .join(filename),
            Some(dir) => parent.os_path(dir).join(filename),
        }
    }

    /// [`Inner::checkpoint_path`], refused when a symlink (the checkpoint
    /// folder, or the checkpoint file itself) would take it outside the
    /// root, or outside the checkpoint dir when one is set.
    /// `jupyter_server` follows such links; here the contents API stays in
    /// its root for checkpoints too.
    fn checkpoint_path_checked(&self, api: &ApiPath) -> Result<PathBuf> {
        let cp = self.checkpoint_path(api);
        if self.in_checkpoint_base(&cp)? {
            Ok(cp)
        } else {
            Err(Error::OutsideRoot(format!(
                "the checkpoint of {api} is outside the checkpoint folder"
            )))
        }
    }

    /// Whether `p`, a checkpoint path or a mirrored checkpoint directory,
    /// stays under the root (or under `--checkpoint-dir` when one is set)
    /// once symlinks are resolved.
    fn in_checkpoint_base(&self, p: &Path) -> Result<bool> {
        let base: &Path = match &self.options.checkpoint_dir {
            None => &self.root,
            Some(dir) => match self.checkpoint_base.get() {
                Some(base) => base,
                None => match dir.canonicalize() {
                    Ok(base) => self.checkpoint_base.get_or_init(|| base),
                    // Nothing under it exists yet, so no link can lead out.
                    Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(true),
                    Err(e) => return Err(Error::Io(e)),
                },
            },
        };
        resolves_under(base, p)
    }

    /// For the best-effort checkpoint upkeep of a delete or rename: whether
    /// `p` may be touched. One that leads out of the root is left alone.
    fn safe_to_touch(&self, p: &Path, api: &ApiPath) -> bool {
        match self.in_checkpoint_base(p) {
            Ok(true) => true,
            Ok(false) => {
                tracing::warn!(path = %api, "checkpoint leads outside the checkpoint folder; left alone");
                false
            }
            Err(e) => {
                tracing::warn!(path = %api, error = %e, "could not check checkpoint");
                false
            }
        }
    }

    /// The mirrored directory under an external checkpoint dir for the API
    /// directory `api`; `None` with the default per-directory layout.
    fn mirrored_checkpoint_dir(&self, api: &ApiPath) -> Option<PathBuf> {
        self.options
            .checkpoint_dir
            .as_ref()
            .map(|dir| api.os_path(dir))
    }

    fn checkpoint_file(&self, api: &ApiPath, id: &str) -> Result<PathBuf> {
        let missing = || Error::NotFound(format!("No such checkpoint: {id} for {api}"));
        if id != CHECKPOINT_ID {
            return Err(missing());
        }
        let cp = self.checkpoint_path_checked(api)?;
        if !cp.is_file() {
            return Err(missing());
        }
        Ok(cp)
    }

    fn checkpoint_model(&self, cp: &Path) -> Result<Checkpoint> {
        let meta = fs::metadata(cp)?;
        Ok(Checkpoint {
            id: CHECKPOINT_ID.to_owned(),
            last_modified: format_time(meta.modified()?),
        })
    }

    fn list_checkpoints(&self, path: &str) -> Result<Vec<Checkpoint>> {
        let r = self.resolve_for_read(path)?;
        // A checkpoint that leads out of the root isn't listed; listing it
        // is no error, since JupyterLab lists on every open.
        let cp = match self.checkpoint_path_checked(&r.api) {
            Ok(cp) => cp,
            Err(Error::OutsideRoot(_)) => return Ok(Vec::new()),
            Err(e) => return Err(e),
        };
        if cp.is_file() {
            Ok(vec![self.checkpoint_model(&cp)?])
        } else {
            Ok(Vec::new())
        }
    }

    fn create_checkpoint(&self, path: &str) -> Result<Checkpoint> {
        let r = self.resolve_for_write(path)?;
        if self.stat(&r)?.is_dir() {
            return Err(Error::BadRequest(format!(
                "Checkpoints are not supported for directories: {}",
                r.api
            )));
        }
        let cp = self.write_checkpoint(&r)?;
        self.checkpoint_model(&cp)
    }

    /// Copy the file at `r` to its checkpoint; returns the checkpoint path.
    fn write_checkpoint(&self, r: &Resolved) -> Result<PathBuf> {
        let cp = self.checkpoint_path_checked(&r.api)?;
        // Only a regular file: reading a FIFO would block (#489).
        if !self.stat(r)?.is_file() {
            return Err(Error::NotFound(r.api.to_string()));
        }
        if let Some(parent) = cp.parent() {
            fs::create_dir_all(parent)?;
        }
        let bytes = fs::read(&r.os).map_err(|e| io_to_error(e, &r.api))?;
        self.atomic_write(&cp, &r.api, &bytes)?;
        Ok(cp)
    }

    fn restore_checkpoint(&self, path: &str, id: &str) -> Result<()> {
        let r = self.resolve_for_write(path)?;
        let cp = self.checkpoint_file(&r.api, id)?;
        let bytes = fs::read(&cp)?;
        let hook = current_hook();
        self.atomic_write_observed(&r.os, &r.api, &bytes, hook.as_ref())
    }

    fn delete_checkpoint(&self, path: &str, id: &str) -> Result<()> {
        let r = self.resolve_for_write(path)?;
        let cp = self.checkpoint_file(&r.api, id)?;
        fs::remove_file(cp)?;
        Ok(())
    }

    /// Best effort: the file or directory itself is already gone.
    fn delete_all_checkpoints(&self, api: &ApiPath, was_dir: bool) {
        let cp = self.checkpoint_path(api);
        if cp.is_file() && self.safe_to_touch(&cp, api) {
            if let Err(e) = fs::remove_file(&cp) {
                tracing::warn!(path = %api, error = %e, "could not delete checkpoint");
            }
        }
        if was_dir {
            if let Some(mirror) = self.mirrored_checkpoint_dir(api) {
                if mirror.is_dir() && self.safe_to_touch(&mirror, api) {
                    if let Err(e) = fs::remove_dir_all(&mirror) {
                        tracing::warn!(path = %api, error = %e, "could not delete checkpoints");
                    }
                }
            }
        }
    }

    /// Best effort: the rename itself already happened.
    fn rename_all_checkpoints(&self, from: &ApiPath, to: &ApiPath, is_dir: bool) {
        let mut moves = Vec::new();
        let (cp_from, cp_to) = (self.checkpoint_path(from), self.checkpoint_path(to));
        if cp_from.is_file() {
            moves.push((cp_from, cp_to));
        }
        if is_dir {
            if let (Some(a), Some(b)) = (
                self.mirrored_checkpoint_dir(from),
                self.mirrored_checkpoint_dir(to),
            ) {
                if a.is_dir() {
                    moves.push((a, b));
                }
            }
        }
        for (a, b) in moves {
            if !self.safe_to_touch(&a, from) || !self.safe_to_touch(&b, to) {
                continue;
            }
            let result = b
                .parent()
                .map(fs::create_dir_all)
                .unwrap_or(Ok(()))
                .and_then(|()| fs::rename(&a, &b));
            if let Err(e) = result {
                tracing::warn!(from = %from, to = %to, error = %e, "could not move checkpoint");
            }
        }
    }
}

/// The file `os` names, for keying its save lock: canonical when it
/// exists, else its canonical parent joined with its name (a new file;
/// two saves creating it race on the parent's entry), else `os` itself.
fn save_lock_key(os: &Path) -> PathBuf {
    if let Ok(p) = os.canonicalize() {
        return p;
    }
    match (os.parent().map(Path::canonicalize), os.file_name()) {
        (Some(Ok(dir)), Some(name)) => dir.join(name),
        _ => os.to_path_buf(),
    }
}

/// Whether `os` stays under the canonical directory `base` once symlinks
/// are resolved. Canonicalizes the deepest existing ancestor (the path
/// itself if it exists). A dangling symlink counts as outside: writing
/// through it would create a file at its target.
fn resolves_under(base: &Path, os: &Path) -> Result<bool> {
    let mut p = os;
    loop {
        match fs::symlink_metadata(p) {
            Ok(_) => {
                return match p.canonicalize() {
                    Ok(canonical) => Ok(canonical.starts_with(base)),
                    Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
                    Err(e) => Err(Error::Io(e)),
                };
            }
            Err(e) if e.kind() == io::ErrorKind::NotFound => match p.parent() {
                Some(parent) => p = parent,
                None => return Ok(false),
            },
            Err(e) => return Err(Error::Io(e)),
        }
    }
}

/// Lowercase hex sha256, the `hash` jupyter_server reports for `?hash=1`.
fn sha256_hex(bytes: &[u8]) -> String {
    use sha2::Digest;
    hex::encode(sha2::Sha256::digest(bytes))
}

/// The `If-Match` check of a save: [`IfMatch::Any`] needs the path to
/// exist, [`IfMatch::Hashes`] a file whose sha256 is listed.
fn check_precondition(r: &Resolved, cond: &IfMatch) -> Result<()> {
    let failed = |why: &str| Err(Error::PreconditionFailed(format!("{}: {why}", r.api)));
    let meta = match fs::metadata(&r.os) {
        Ok(meta) => meta,
        Err(e) if e.kind() == io::ErrorKind::NotFound => return failed("does not exist"),
        Err(e) => return Err(Error::Io(e)),
    };
    let IfMatch::Hashes(tags) = cond else {
        return Ok(());
    };
    if !meta.is_file() {
        return failed("is not a file");
    }
    let current = sha256_hex(&fs::read(&r.os).map_err(|e| io_to_error(e, &r.api))?);
    if tags.contains(&current) {
        Ok(())
    } else {
        failed(&format!("content changed, sha256 is now {current}"))
    }
}

/// Map an I/O error on `api` to the explicit variant when it has one.
fn io_to_error(e: io::Error, api: &ApiPath) -> Error {
    match e.kind() {
        io::ErrorKind::NotFound => Error::NotFound(api.to_string()),
        io::ErrorKind::PermissionDenied => Error::Forbidden(format!("permission denied: {api}")),
        _ => Error::Io(e),
    }
}

/// Bytes to write for a file save, per `jupyter_server`'s `_save_file`.
fn file_bytes(api: &ApiPath, format: Option<Format>, content: Value) -> Result<Vec<u8>> {
    let format = match format {
        Some(f @ (Format::Text | Format::Base64)) => f,
        _ => {
            return Err(Error::BadRequest(
                "Must specify format of file contents as 'text' or 'base64'".into(),
            ))
        }
    };
    let Value::String(text) = content else {
        return Err(Error::BadRequest(format!(
            "Encoding error saving {api}: file content must be a string"
        )));
    };
    match format {
        Format::Text => Ok(text.into_bytes()),
        _ => {
            let cleaned: String = text.chars().filter(|c| !c.is_ascii_whitespace()).collect();
            BASE64_LENIENT
                .decode(cleaned)
                .map_err(|e| Error::BadRequest(format!("Encoding error saving {api}: {e}")))
        }
    }
}

fn guess_mime(path: &Path) -> Option<String> {
    mime_guess::from_path(path).first_raw().map(str::to_owned)
}

/// RFC 3339 UTC with microseconds, `jupyter_server`'s timestamp form.
pub(crate) fn format_time(t: SystemTime) -> String {
    // A time outside jiff's range (years -9999 to 9999) is clamped to its
    // nearest end, not an error: a stat call that worked must not fail a
    // listing.
    let ts = Timestamp::try_from(t).unwrap_or(if t < SystemTime::UNIX_EPOCH {
        Timestamp::MIN
    } else {
        Timestamp::MAX
    });
    format_datetime(ts)
}

fn format_datetime(ts: Timestamp) -> String {
    ts.strftime("%Y-%m-%dT%H:%M:%S.%6fZ").to_string()
}

/// Birth time where the platform reports one, else the inode change time on
/// Unix, else the modification time.
fn created_time(meta: &Metadata) -> SystemTime {
    if let Ok(t) = meta.created() {
        return t;
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        use std::time::Duration;
        if let (Ok(secs), Ok(nanos)) = (
            u64::try_from(meta.ctime()),
            u32::try_from(meta.ctime_nsec()),
        ) {
            return SystemTime::UNIX_EPOCH + Duration::new(secs, nanos);
        }
    }
    meta.modified().unwrap_or(SystemTime::UNIX_EPOCH)
}

/// Whether `to` is `from` under a name that differs only in case, in the
/// same directory: what a case-insensitive volume shows for a case-only
/// rename. On a case-sensitive volume `to` would be listed by its own
/// name, a separate entry (or a hard link to `from`), and stays a conflict.
fn is_case_change(from: &Resolved, to: &Resolved, from_meta: &Metadata) -> bool {
    from.api.parent() == to.api.parent()
        && from.api.name().to_lowercase() == to.api.name().to_lowercase()
        && same_entry(&from.os, &to.os, from_meta)
        && to.os.parent().is_some_and(|dir| !lists(dir, to.api.name()))
}

/// Whether `dir` has an entry spelled exactly `name`.
fn lists(dir: &Path, name: &str) -> bool {
    // Unreadable: assume it does, which keeps the rename a conflict.
    let Ok(entries) = fs::read_dir(dir) else {
        return true;
    };
    entries.flatten().any(|e| e.file_name() == name)
}

#[cfg(unix)]
fn same_entry(_: &Path, to: &Path, from: &Metadata) -> bool {
    use std::os::unix::fs::MetadataExt;
    // Not followed: a symlink named `to` is its own entry.
    fs::symlink_metadata(to).is_ok_and(|m| m.dev() == from.dev() && m.ino() == from.ino())
}

#[cfg(not(unix))]
fn same_entry(from: &Path, to: &Path, _: &Metadata) -> bool {
    matches!((from.canonicalize(), to.canonicalize()), (Ok(a), Ok(b)) if a == b)
}

/// Whether the canonical directory `dir` is `from`: by device and inode
/// on Unix, which holds however the volume folds case.
#[cfg(unix)]
fn same_dir(dir: &Path, _: Option<&Path>, from: &Metadata) -> bool {
    use std::os::unix::fs::MetadataExt;
    fs::metadata(dir).is_ok_and(|m| m.dev() == from.dev() && m.ino() == from.ino())
}

/// Elsewhere by canonical path: `std` has no stable file id on Windows,
/// but its canonical paths carry the on-disk case.
#[cfg(not(unix))]
fn same_dir(dir: &Path, from: Option<&Path>, _: &Metadata) -> bool {
    from == Some(dir)
}

/// `.txt` for `txt` or `.txt`; `""` for `None`.
fn normalize_ext(ext: Option<&str>) -> String {
    match ext {
        None | Some("") => String::new(),
        Some(e) if e.starts_with('.') => e.to_owned(),
        Some(e) => format!(".{e}"),
    }
}

/// `jupyter_server`'s `increment_filename`: the first of `name`,
/// `stem<insert>1<suffix>`, `stem<insert>2<suffix>`, ... that does not exist
/// in `dir`. The suffix is `.ipynb` for notebooks and everything from the
/// first dot otherwise (`a.tar.gz` -> `a`, `.tar.gz`).
fn increment_filename(dir: &Path, filename: &str, insert: &str) -> String {
    let (stem, suffix) = match filename.strip_suffix(".ipynb") {
        Some(stem) => (stem, ".ipynb"),
        None => filename.split_at(filename.find('.').unwrap_or(filename.len())),
    };
    let mut i = 0u32;
    loop {
        let name = if i == 0 {
            format!("{stem}{suffix}")
        } else {
            format!("{stem}{insert}{i}{suffix}")
        };
        if fs::symlink_metadata(dir.join(&name)).is_err() {
            return name;
        }
        i += 1;
    }
}

/// [`increment_filename`], then claim the name with `create` (which must
/// fail with `AlreadyExists` if the name is taken), trying the next name
/// when another writer got there first.
fn reserve_filename(
    dir: &Resolved,
    filename: &str,
    insert: &str,
    create: impl Fn(&Path) -> io::Result<()>,
) -> Result<String> {
    loop {
        let name = increment_filename(&dir.os, filename, insert);
        match create(&dir.os.join(&name)) {
            Ok(()) => return Ok(name),
            Err(e) if e.kind() == io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(io_to_error(e, &dir.api)),
        }
    }
}

/// Rename `from` to `to`, failing with `AlreadyExists` when `to` exists
/// (jupyter_server's "File already exists" 409), for files and directories.
///
/// Atomic where the OS offers a no-replace rename: `renameat2` with
/// `RENAME_NOREPLACE` on Linux and Android, `renamex_np` with `RENAME_EXCL`
/// on macOS and iOS. Elsewhere, or on a filesystem that does not support
/// the flag, it checks and then renames, so a `to` created in between is
/// replaced (a file) or the rename fails (a non-empty directory).
fn rename_noreplace(from: &Path, to: &Path) -> io::Result<()> {
    if let Some(result) = sys::rename_noreplace(from, to) {
        return result;
    }
    if fs::symlink_metadata(to).is_ok() {
        return Err(io::Error::from(io::ErrorKind::AlreadyExists));
    }
    fs::rename(from, to)
}

#[cfg(any(
    target_os = "linux",
    target_os = "android",
    target_os = "macos",
    target_os = "ios"
))]
mod sys {
    use std::ffi::CString;
    use std::io;
    use std::os::unix::ffi::OsStrExt;
    use std::path::Path;

    /// The OS's no-replace rename, or `None` when it is not available for
    /// these paths (old kernel, filesystem without support).
    pub(super) fn rename_noreplace(from: &Path, to: &Path) -> Option<io::Result<()>> {
        let (Ok(from), Ok(to)) = (
            CString::new(from.as_os_str().as_bytes()),
            CString::new(to.as_os_str().as_bytes()),
        ) else {
            return Some(Err(io::Error::from(io::ErrorKind::InvalidInput)));
        };
        if call(&from, &to) == 0 {
            return Some(Ok(()));
        }
        let err = io::Error::last_os_error();
        match err.raw_os_error() {
            Some(libc::ENOSYS | libc::EINVAL | libc::ENOTSUP) => None,
            _ => Some(Err(err)),
        }
    }

    #[cfg(any(target_os = "linux", target_os = "android"))]
    fn call(from: &CString, to: &CString) -> libc::c_long {
        // The raw syscall: the libc wrapper needs glibc 2.28.
        // SAFETY: both paths are NUL-terminated and outlive the call.
        unsafe {
            libc::syscall(
                libc::SYS_renameat2 as libc::c_long,
                libc::AT_FDCWD,
                from.as_ptr(),
                libc::AT_FDCWD,
                to.as_ptr(),
                libc::RENAME_NOREPLACE as libc::c_uint,
            )
        }
    }

    #[cfg(any(target_os = "macos", target_os = "ios"))]
    fn call(from: &CString, to: &CString) -> libc::c_long {
        // SAFETY: both paths are NUL-terminated and outlive the call.
        libc::c_long::from(unsafe {
            libc::renamex_np(from.as_ptr(), to.as_ptr(), libc::RENAME_EXCL)
        })
    }
}

#[cfg(not(any(
    target_os = "linux",
    target_os = "android",
    target_os = "macos",
    target_os = "ios"
)))]
mod sys {
    use std::io;
    use std::path::Path;

    pub(super) fn rename_noreplace(_: &Path, _: &Path) -> Option<io::Result<()>> {
        None
    }
}

fn create_new_file(path: &Path) -> io::Result<()> {
    fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(path)
        .map(drop)
}

/// `jupyter_server`'s `copy_pat = re.compile(r"\-Copy\d*\.")`, substituted
/// with `.`: `x-Copy1.ipynb` -> `x.ipynb`, `x-Copy.txt` -> `x.txt`.
fn strip_copy_suffix(name: &str) -> String {
    const MARKER: &str = "-Copy";
    let mut out = String::with_capacity(name.len());
    let mut rest = name;
    while let Some(i) = rest.find(MARKER) {
        let after = &rest[i + MARKER.len()..];
        let digits = after.len() - after.trim_start_matches(|c: char| c.is_ascii_digit()).len();
        if after[digits..].starts_with('.') {
            out.push_str(&rest[..i]);
            rest = &after[digits..];
        } else {
            out.push_str(&rest[..i + MARKER.len()]);
            rest = after;
        }
    }
    out.push_str(rest);
    out
}

/// Python's `os.path.splitext`: the extension starts at the last dot, unless
/// every character before that dot is also a dot (`.bashrc` has none).
fn splitext(name: &str) -> (&str, &str) {
    match name.rfind('.') {
        Some(i) if !name[..i].trim_start_matches('.').is_empty() => name.split_at(i),
        _ => (name, ""),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[tokio::test]
    async fn open_file_opens_a_file_with_its_length() {
        let dir = tempfile::tempdir().unwrap();
        fs::create_dir(dir.path().join("sub")).unwrap();
        fs::write(dir.path().join("sub/a b.txt"), "hello").unwrap();
        let c = FsContents::new(dir.path(), FsOptions::default()).unwrap();
        let open = c.open_file("sub/a b.txt").await.unwrap().unwrap();
        assert_eq!(open.name, "a b.txt");
        assert_eq!(open.len, 5);
    }

    #[tokio::test]
    async fn open_file_refuses_a_directory_and_a_hidden_file() {
        let dir = tempfile::tempdir().unwrap();
        fs::create_dir(dir.path().join("sub")).unwrap();
        fs::write(dir.path().join(".secret"), "no").unwrap();
        let c = FsContents::new(dir.path(), FsOptions::default()).unwrap();
        let e = c.open_file("sub").await.unwrap_err();
        assert_eq!(e.status(), 400, "{e}");
        let e = c.open_file(".secret").await.unwrap_err();
        assert_eq!(e.status(), 404, "{e}");
        let e = c.open_file("missing").await.unwrap_err();
        assert_eq!(e.status(), 404, "{e}");
    }

    /// Opening a FIFO for reading blocks until a writer comes, which would
    /// hold a blocking-pool thread: it is refused before `open`.
    #[cfg(unix)]
    #[tokio::test]
    async fn open_file_refuses_a_fifo_without_blocking() {
        let dir = tempfile::tempdir().unwrap();
        let made = std::process::Command::new("mkfifo")
            .arg(dir.path().join("pipe"))
            .status();
        if !made.is_ok_and(|s| s.success()) {
            eprintln!("skipped: mkfifo is not available");
            return;
        }
        let c = FsContents::new(dir.path(), FsOptions::default()).unwrap();
        let e = tokio::time::timeout(Duration::from_secs(5), c.open_file("pipe"))
            .await
            .expect("open_file blocked on a FIFO")
            .unwrap_err();
        assert_eq!(e.status(), 404, "{e}");
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn open_file_refuses_a_symlink_out_of_the_root() {
        let outside = tempfile::tempdir().unwrap();
        fs::write(outside.path().join("x.txt"), "secret").unwrap();
        let dir = tempfile::tempdir().unwrap();
        std::os::unix::fs::symlink(outside.path().join("x.txt"), dir.path().join("l.txt")).unwrap();
        let c = FsContents::new(dir.path(), FsOptions::default()).unwrap();
        let e = c.open_file("l.txt").await.unwrap_err();
        assert!(matches!(e, Error::OutsideRoot(_)), "{e}");
        assert_eq!(e.status(), 404);
    }

    /// Two paths to one file share a save lock, a new file included.
    #[cfg(unix)]
    #[test]
    fn save_lock_keys_follow_symlinks() {
        let dir = tempfile::tempdir().unwrap();
        let p = |n: &str| dir.path().join(n);
        fs::create_dir(p("d")).unwrap();
        fs::write(p("d/a.ipynb"), "{}").unwrap();
        std::os::unix::fs::symlink(p("d/a.ipynb"), p("link.ipynb")).unwrap();
        std::os::unix::fs::symlink(p("d"), p("e")).unwrap();
        let key = save_lock_key(&p("d/a.ipynb"));
        assert_eq!(save_lock_key(&p("link.ipynb")), key);
        assert_eq!(save_lock_key(&p("e/a.ipynb")), key);
        // Not there yet: the canonical directory and the name.
        assert_eq!(
            save_lock_key(&p("e/new.ipynb")),
            save_lock_key(&p("d/new.ipynb"))
        );
        assert_ne!(save_lock_key(&p("d/new.ipynb")), key);
    }

    #[test]
    fn rename_noreplace_refuses_an_existing_target() {
        let dir = tempfile::tempdir().unwrap();
        let p = |n: &str| dir.path().join(n);
        fs::write(p("a"), "a").unwrap();
        fs::write(p("b"), "b").unwrap();
        fs::create_dir(p("d")).unwrap();
        fs::create_dir(p("e")).unwrap();
        // `fs::rename` would replace the file `b` and the empty dir `e`.
        for (from, to) in [("a", "b"), ("d", "e"), ("a", "e"), ("d", "b")] {
            let err = rename_noreplace(&p(from), &p(to)).unwrap_err();
            assert_eq!(err.kind(), io::ErrorKind::AlreadyExists, "{from} -> {to}");
            // On these platforms the OS refuses, not a check made before.
            #[cfg(any(target_os = "linux", target_os = "macos"))]
            assert_eq!(
                sys::rename_noreplace(&p(from), &p(to))
                    .expect("supported on the test filesystem")
                    .unwrap_err()
                    .kind(),
                io::ErrorKind::AlreadyExists
            );
        }
        assert_eq!(fs::read_to_string(p("b")).unwrap(), "b");
        assert!(p("e").is_dir() && p("d").is_dir());

        rename_noreplace(&p("a"), &p("c")).unwrap();
        rename_noreplace(&p("d"), &p("f")).unwrap();
        assert_eq!(fs::read_to_string(p("c")).unwrap(), "a");
        assert!(!p("a").exists() && !p("d").exists() && p("f").is_dir());
        let missing = rename_noreplace(&p("a"), &p("g")).unwrap_err();
        assert_eq!(missing.kind(), io::ErrorKind::NotFound);
    }

    #[test]
    fn copy_suffix_stripping() {
        assert_eq!(strip_copy_suffix("x-Copy1.ipynb"), "x.ipynb");
        assert_eq!(strip_copy_suffix("x-Copy12.txt"), "x.txt");
        assert_eq!(strip_copy_suffix("x-Copy.txt"), "x.txt");
        assert_eq!(strip_copy_suffix("x.txt"), "x.txt");
        assert_eq!(strip_copy_suffix("-Copyright.txt"), "-Copyright.txt");
        assert_eq!(strip_copy_suffix("a-Copy1-Copy2.md"), "a-Copy1.md");
    }

    #[test]
    fn splitext_like_python() {
        assert_eq!(splitext("a.ipynb"), ("a", ".ipynb"));
        assert_eq!(splitext("a.tar.gz"), ("a.tar", ".gz"));
        assert_eq!(splitext(".bashrc"), (".bashrc", ""));
        assert_eq!(splitext("..foo"), ("..foo", ""));
        assert_eq!(splitext(".a.b"), (".a", ".b"));
        assert_eq!(splitext("noext"), ("noext", ""));
    }

    #[test]
    fn increment_in_empty_dir_is_identity() {
        let dir = tempfile::tempdir().unwrap();
        assert_eq!(
            increment_filename(dir.path(), "Untitled.ipynb", ""),
            "Untitled.ipynb"
        );
        fs::write(dir.path().join("a.tar.gz"), b"").unwrap();
        assert_eq!(
            increment_filename(dir.path(), "a.tar.gz", "-Copy"),
            "a-Copy1.tar.gz"
        );
    }

    #[test]
    fn timestamp_format() {
        let t = SystemTime::UNIX_EPOCH + Duration::new(1_792_483_200, 123_456_789);
        assert_eq!(format_time(t), "2026-10-20T08:00:00.123456Z");
        assert_eq!(
            format_time(SystemTime::UNIX_EPOCH),
            "1970-01-01T00:00:00.000000Z"
        );
    }

    #[test]
    fn ext_normalization() {
        assert_eq!(normalize_ext(None), "");
        assert_eq!(normalize_ext(Some("")), "");
        assert_eq!(normalize_ext(Some(".txt")), ".txt");
        assert_eq!(normalize_ext(Some("txt")), ".txt");
    }

    /// The `created` and `last_modified` format, pinned at fixed instants:
    /// the expected strings are what chrono's formatting gave before the
    /// port to jiff.
    #[test]
    fn contents_time_format_is_pinned() {
        // 2026-01-02T03:04:05Z
        let at = |nanos: u32| SystemTime::UNIX_EPOCH + Duration::new(1_767_323_045, nanos);
        for (nanos, want) in [
            (0, "2026-01-02T03:04:05.000000Z"),
            (123_000_000, "2026-01-02T03:04:05.123000Z"),
            (123_456_000, "2026-01-02T03:04:05.123456Z"),
            (123_456_789, "2026-01-02T03:04:05.123456Z"),
            (1_000, "2026-01-02T03:04:05.000001Z"),
            (999_999_999, "2026-01-02T03:04:05.999999Z"),
        ] {
            assert_eq!(format_time(at(nanos)), want, "nanos {nanos}");
        }
        assert_eq!(
            format_time(SystemTime::UNIX_EPOCH - Duration::from_millis(1500)),
            "1969-12-31T23:59:58.500000Z"
        );
    }
}
