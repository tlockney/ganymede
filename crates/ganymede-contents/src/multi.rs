//! Multi-root named mounts [`Contents`] router (`docs/multi-root.md`).
//!
//! Serves a read-only virtual directory at `""` whose entries are active named
//! mounts backed by independent [`FsContents`] instances. Requests targeting
//! `<mount>/<rel>` strip `<mount>/`, delegate to that mount's [`FsContents`],
//! and re-prefix every returned path with `<mount>/` (or `<mount>` for the
//! mount root itself).

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, RwLock};
use std::time::SystemTime;

use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::fs::format_time;
use crate::model::{Checkpoint, ContentType, ContentsModel, Format, GetOptions, SaveRequest};
use crate::paths::ApiPath;
use crate::{Contents, Error, FsContents, FsOptions, OpenFile, Result};

/// Configuration entry for a single named mount (`[[mounts]]` in TOML or an
/// element of `"mounts"` in FFI JSON).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct MountSpec {
    pub name: String,
    pub path: PathBuf,
    #[serde(default)]
    pub read_only: bool,
}

/// A mount spec that has passed name, uniqueness, directory, and non-overlap
/// validation, with its canonical filesystem path.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidatedMount {
    pub name: String,
    pub root: PathBuf,
    pub read_only: bool,
}

/// Validate a single mount name.
///
/// A mount name must be a single path segment accepted by `ApiPath::parse`
/// across all platforms (non-empty, not `.` or `..`, no `/`, `\`, `\0`, or
/// `:`), and must not start with `.` so it never collides with hidden-file
/// filtering or `.ipynb_checkpoints` / `.virtual_documents`.
pub fn validate_mount_name(name: &str) -> Result<()> {
    if name.is_empty() {
        return Err(Error::BadRequest("mount name must not be empty".into()));
    }
    if name.starts_with('.') {
        return Err(Error::BadRequest(format!(
            "mount name {name:?} must not start with '.'"
        )));
    }
    if name.contains('/') {
        return Err(Error::BadRequest(format!(
            "mount name {name:?} must be a single path segment"
        )));
    }
    let parsed = ApiPath::parse_for(name, true)
        .map_err(|_| Error::BadRequest(format!("invalid mount name {name:?}")))?;
    if parsed.components().len() != 1 || parsed.components()[0] != name {
        return Err(Error::BadRequest(format!(
            "mount name {name:?} must be a single path segment"
        )));
    }
    Ok(())
}

/// Validate mount names and case-insensitive uniqueness without touching the
/// filesystem. Used when parsing configuration files and merging CLI flags.
pub fn validate_mount_specs_syntax(specs: &[MountSpec]) -> Result<()> {
    let mut seen: HashMap<String, &str> = HashMap::with_capacity(specs.len());
    for spec in specs {
        validate_mount_name(&spec.name)?;
        let lower = spec.name.to_lowercase();
        if let Some(prev) = seen.insert(lower, &spec.name) {
            return Err(Error::BadRequest(format!(
                "mount name {:?} collides with {:?} (names must be unique case-insensitively)",
                spec.name, prev
            )));
        }
    }
    Ok(())
}

/// Validate mount specs completely: names, case-insensitive uniqueness,
/// existing canonicalizable directories, and non-overlapping canonical paths.
///
/// Returned mounts are sorted by `name`.
pub fn validate_mounts(specs: &[MountSpec]) -> Result<Vec<ValidatedMount>> {
    validate_mount_specs_syntax(specs)?;

    let mut validated = Vec::with_capacity(specs.len());
    for spec in specs {
        let root = fs::canonicalize(&spec.path).map_err(|e| {
            Error::BadRequest(format!(
                "mount {:?} path {}: {e}",
                spec.name,
                spec.path.display()
            ))
        })?;
        if !root.is_dir() {
            return Err(Error::BadRequest(format!(
                "mount {:?} path {} is not a directory",
                spec.name,
                root.display()
            )));
        }
        validated.push(ValidatedMount {
            name: spec.name.clone(),
            root,
            read_only: spec.read_only,
        });
    }

    for (i, a) in validated.iter().enumerate() {
        for b in &validated[i + 1..] {
            if a.root == b.root || a.root.starts_with(&b.root) || b.root.starts_with(&a.root) {
                return Err(Error::BadRequest(format!(
                    "mounts {:?} ({}) and {:?} ({}) overlap on disk",
                    a.name,
                    a.root.display(),
                    b.name,
                    b.root.display()
                )));
            }
        }
    }

    validated.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(validated)
}

/// The per-mount checkpoint directory under `checkpoint_dir`:
/// `<checkpoint_dir>/<sha256(canonical_root)>`, matching `recovery::Store` so
/// checkpoints never collide across mounts and stay tied to the physical
/// folder across mount renames.
pub fn mount_checkpoint_dir(checkpoint_dir: &Path, canonical_root: &Path) -> PathBuf {
    use sha2::Digest;
    let key = hex::encode(sha2::Sha256::digest(
        canonical_root.as_os_str().as_encoded_bytes(),
    ));
    checkpoint_dir.join(key)
}

/// One active mount inside [`MultiRootContents`].
#[derive(Debug, Clone)]
pub struct MountedRoot {
    name: String,
    root: PathBuf,
    read_only: bool,
    contents: FsContents,
}

impl MountedRoot {
    pub fn name(&self) -> &str {
        &self.name
    }

    /// Canonical filesystem path of this mount.
    pub fn root(&self) -> &Path {
        &self.root
    }

    pub fn read_only(&self) -> bool {
        self.read_only
    }

    pub fn contents(&self) -> &FsContents {
        &self.contents
    }
}

#[derive(Debug)]
struct MountTable {
    /// Active mounts, sorted by name.
    active: Vec<MountedRoot>,
    /// Mounts currently draining during runtime unmount: hidden from public
    /// dispatch while open rooms flush and in-flight writes finish.
    draining: HashMap<String, MountedRoot>,
}

/// [`Contents`] router serving named filesystem mounts under a read-only
/// virtual root `""`. Supports live runtime mount attach and draining detach
/// while keeping public dispatch lock-free of I/O.
#[derive(Debug, Clone)]
pub struct MultiRootContents {
    table: Arc<RwLock<MountTable>>,
    /// Base filesystem options applied to every mount added at startup or runtime.
    options: FsOptions,
    /// Deterministic RFC 3339 UTC timestamp for the synthetic virtual root.
    started_at: String,
}

fn build_mounted_root(m: ValidatedMount, options: &FsOptions) -> Result<MountedRoot> {
    let mount_opts = FsOptions {
        checkpoint_dir: options
            .checkpoint_dir
            .as_deref()
            .map(|dir| mount_checkpoint_dir(dir, &m.root)),
        allow_hidden: options.allow_hidden,
        read_only: options.read_only || m.read_only,
        notary: options.notary.clone(),
    };
    let contents = FsContents::new(&m.root, mount_opts)?;
    let read_only = contents.options().read_only;
    Ok(MountedRoot {
        name: m.name,
        root: m.root,
        read_only,
        contents,
    })
}

fn paths_overlap(a: &Path, b: &Path) -> bool {
    a == b || a.starts_with(b) || b.starts_with(a)
}

fn validate_one_spec(spec: &MountSpec) -> Result<ValidatedMount> {
    validate_mount_name(&spec.name)?;
    let root = fs::canonicalize(&spec.path).map_err(|e| {
        Error::BadRequest(format!(
            "mount {:?} path {}: {e}",
            spec.name,
            spec.path.display()
        ))
    })?;
    if !root.is_dir() {
        return Err(Error::BadRequest(format!(
            "mount {:?} path {} is not a directory",
            spec.name,
            root.display()
        )));
    }
    Ok(ValidatedMount {
        name: spec.name.clone(),
        root,
        read_only: spec.read_only,
    })
}

fn check_mount_conflicts(candidate: &ValidatedMount, table: &MountTable) -> Result<()> {
    let lower = candidate.name.to_lowercase();
    for existing in table.active.iter().chain(table.draining.values()) {
        if existing.name.to_lowercase() == lower {
            return Err(Error::BadRequest(format!(
                "mount name {:?} collides with {:?} (names must be unique case-insensitively)",
                candidate.name, existing.name
            )));
        }
        if paths_overlap(&candidate.root, &existing.root) {
            return Err(Error::BadRequest(format!(
                "mounts {:?} ({}) and {:?} ({}) overlap on disk",
                candidate.name,
                candidate.root.display(),
                existing.name,
                existing.root.display()
            )));
        }
    }
    Ok(())
}

impl MultiRootContents {
    /// Validate `specs` and construct a [`MultiRootContents`] with one
    /// [`FsContents`] per mount.
    ///
    /// When `options.checkpoint_dir` is set, each mount's checkpoints are
    /// namespaced under `<checkpoint_dir>/<sha256(canonical_root)>/`.
    pub fn new(specs: &[MountSpec], options: FsOptions) -> Result<Self> {
        let validated = validate_mounts(specs)?;
        let mut active = Vec::with_capacity(validated.len());
        for m in validated {
            active.push(build_mounted_root(m, &options)?);
        }
        Ok(Self {
            table: Arc::new(RwLock::new(MountTable {
                active,
                draining: HashMap::new(),
            })),
            options,
            started_at: format_time(SystemTime::now()),
        })
    }

    /// Snapshot of active mounts, sorted by name.
    pub fn mounts(&self) -> Vec<MountedRoot> {
        self.table
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .active
            .clone()
    }

    /// Look up an active mount by exact name.
    pub fn find_mount(&self, name: &str) -> Option<MountedRoot> {
        self.table
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .active
            .iter()
            .find(|m| m.name == name)
            .cloned()
    }

    /// Validate `spec` against active and draining mounts without publishing
    /// it yet: checks mount name syntax, canonicalizes `spec.path`, verifies
    /// it is a directory, and checks case-insensitive uniqueness and canonical
    /// non-overlap.
    pub fn validate_new_mount(&self, spec: &MountSpec) -> Result<ValidatedMount> {
        let validated = validate_one_spec(spec)?;
        let table = self.table.read().unwrap_or_else(|e| e.into_inner());
        check_mount_conflicts(&validated, &table)?;
        Ok(validated)
    }

    /// Validate and attach a new mount at runtime. Rejects invalid names,
    /// case-insensitive name collisions, non-directory paths, and canonical
    /// path overlaps against both active and draining mounts.
    pub fn add_mount(&self, spec: &MountSpec) -> Result<MountedRoot> {
        let validated = validate_one_spec(spec)?;
        let mut table = self.table.write().unwrap_or_else(|e| e.into_inner());
        check_mount_conflicts(&validated, &table)?;
        let mounted = build_mounted_root(validated, &self.options)?;
        table.active.push(mounted.clone());
        table.active.sort_by(|a, b| a.name.cmp(&b.name));
        Ok(mounted)
    }

    /// Hide `name` from public dispatch immediately (new requests return
    /// `404 NotFound`) while moving its handle into the internal draining table
    /// so closing rooms can flush via [`Self::draining_contents`].
    pub fn begin_remove_mount(&self, name: &str) -> Result<MountedRoot> {
        let mut table = self.table.write().unwrap_or_else(|e| e.into_inner());
        let Some(pos) = table.active.iter().position(|m| m.name == name) else {
            return Err(Error::NotFound(name.to_string()));
        };
        let removed = table.active.remove(pos);
        table.draining.insert(removed.name.clone(), removed.clone());
        Ok(removed)
    }

    /// Drop the internal draining handle for `name` once all rooms, writes,
    /// kernels, and terminals for that mount have finished draining.
    pub fn finish_remove_mount(&self, name: &str) -> Option<MountedRoot> {
        self.table
            .write()
            .unwrap_or_else(|e| e.into_inner())
            .draining
            .remove(name)
    }

    /// Return a prefixed [`Contents`] handle backed directly by a draining
    /// mount's [`FsContents`], so closing rooms can flush dirty edits to disk
    /// even after `name` is hidden from public requests.
    pub fn draining_contents(&self, name: &str) -> Option<Arc<dyn Contents>> {
        let mount = self
            .table
            .read()
            .unwrap_or_else(|e| e.into_inner())
            .draining
            .get(name)
            .cloned()?;
        Some(Arc::new(DrainingMountContents(mount)))
    }

    /// Split a validated API path into `(mount, relative_path)` or return
    /// `None` for the virtual root `""`. Returns `NotFound` when the first
    /// segment does not match an active mount.
    fn route(&self, api: &ApiPath) -> Result<Option<(MountedRoot, String)>> {
        let Some((first, rest)) = api.components().split_first() else {
            return Ok(None);
        };
        let mount = self
            .find_mount(first)
            .ok_or_else(|| Error::NotFound(api.to_string()))?;
        Ok(Some((mount, rest.join("/"))))
    }
}

/// Internal [`Contents`] adapter for flushing a single draining mount during
/// runtime unmount. Routes only `<mount>/<rel>` paths into that mount's
/// [`FsContents`] and re-prefixes returned models.
struct DrainingMountContents(MountedRoot);

impl DrainingMountContents {
    fn route(&self, path: &str) -> Result<String> {
        let api = ApiPath::parse(path)?;
        let Some((first, rest)) = api.components().split_first() else {
            return Err(Error::NotFound(api.to_string()));
        };
        if first != &self.0.name {
            return Err(Error::NotFound(api.to_string()));
        }
        Ok(rest.join("/"))
    }
}

#[async_trait]
impl Contents for DrainingMountContents {
    async fn get(&self, path: &str, options: GetOptions) -> Result<ContentsModel> {
        let rel = self.route(path)?;
        let model = self.0.contents.get(&rel, options).await?;
        Ok(prefix_model(model, &self.0.name))
    }

    async fn open_file(&self, path: &str) -> Result<Option<OpenFile>> {
        let rel = self.route(path)?;
        if rel.is_empty() {
            return Err(Error::BadRequest(format!(
                "{} is a directory, not a file",
                self.0.name
            )));
        }
        self.0.contents.open_file(&rel).await
    }

    async fn save(&self, path: &str, request: SaveRequest) -> Result<ContentsModel> {
        let rel = self.route(path)?;
        if rel.is_empty() {
            return Err(Error::Forbidden(format!(
                "cannot modify mount root: {}",
                self.0.name
            )));
        }
        let model = self.0.contents.save(&rel, request).await?;
        Ok(prefix_model(model, &self.0.name))
    }

    async fn delete(&self, path: &str) -> Result<()> {
        let rel = self.route(path)?;
        if rel.is_empty() {
            return Err(Error::Forbidden(format!(
                "cannot delete mount root: {}",
                self.0.name
            )));
        }
        self.0.contents.delete(&rel).await
    }

    async fn rename(&self, old_path: &str, new_path: &str) -> Result<ContentsModel> {
        let old_rel = self.route(old_path)?;
        let new_rel = self.route(new_path)?;
        if old_rel.is_empty() || new_rel.is_empty() {
            return Err(Error::Forbidden(format!(
                "cannot rename mount root: {}",
                self.0.name
            )));
        }
        let model = self.0.contents.rename(&old_rel, &new_rel).await?;
        Ok(prefix_model(model, &self.0.name))
    }

    async fn new_untitled(
        &self,
        parent_dir: &str,
        kind: ContentType,
        ext: Option<&str>,
    ) -> Result<ContentsModel> {
        let rel = self.route(parent_dir)?;
        let model = self.0.contents.new_untitled(&rel, kind, ext).await?;
        Ok(prefix_model(model, &self.0.name))
    }

    async fn copy(&self, from_path: &str, to_dir: Option<&str>) -> Result<ContentsModel> {
        let from_rel = self.route(from_path)?;
        let to_rel = match to_dir {
            Some(d) => Some(self.route(d)?),
            None => None,
        };
        let model = self.0.contents.copy(&from_rel, to_rel.as_deref()).await?;
        Ok(prefix_model(model, &self.0.name))
    }

    async fn list_checkpoints(&self, path: &str) -> Result<Vec<Checkpoint>> {
        let rel = self.route(path)?;
        self.0.contents.list_checkpoints(&rel).await
    }

    async fn create_checkpoint(&self, path: &str) -> Result<Checkpoint> {
        let rel = self.route(path)?;
        self.0.contents.create_checkpoint(&rel).await
    }

    async fn restore_checkpoint(&self, path: &str, checkpoint_id: &str) -> Result<()> {
        let rel = self.route(path)?;
        self.0
            .contents
            .restore_checkpoint(&rel, checkpoint_id)
            .await
    }

    async fn delete_checkpoint(&self, path: &str, checkpoint_id: &str) -> Result<()> {
        let rel = self.route(path)?;
        self.0.contents.delete_checkpoint(&rel, checkpoint_id).await
    }

    async fn trust(&self, path: &str) -> Result<()> {
        let rel = self.route(path)?;
        self.0.contents.trust(&rel).await
    }
}

/// Prefix `model.path` (and child `path` entries when `model` is a directory)
/// with `mount`. When `model.path` is `""` (a mount's own root), both `path`
/// and `name` become `mount`.
fn prefix_model(mut model: ContentsModel, mount: &str) -> ContentsModel {
    if model.path.is_empty() {
        model.path = mount.to_owned();
        model.name = mount.to_owned();
    } else {
        model.path = format!("{mount}/{}", model.path);
    }
    if model.kind == ContentType::Directory {
        if let Some(Value::Array(children)) = &mut model.content {
            for child in children {
                if let Some(obj) = child.as_object_mut() {
                    if let Some(Value::String(p)) = obj.get_mut("path") {
                        if p.is_empty() {
                            *p = mount.to_owned();
                        } else {
                            *p = format!("{mount}/{p}");
                        }
                    }
                }
            }
        }
    }
    model
}

#[async_trait]
impl Contents for MultiRootContents {
    async fn get(&self, path: &str, options: GetOptions) -> Result<ContentsModel> {
        let api = ApiPath::parse(path)?;
        let Some((mount, rel)) = self.route(&api)? else {
            if let Some(hint @ (ContentType::File | ContentType::Notebook)) = options.type_hint {
                return Err(Error::BadRequest(format!(
                    "root is a directory, not a {hint}"
                )));
            }
            let (format, content) = if options.content {
                let active = self.mounts();
                let mut entries = Vec::with_capacity(active.len());
                for mount in &active {
                    match mount.contents.get("", GetOptions::default()).await {
                        Ok(model) => {
                            entries.push(serde_json::to_value(prefix_model(model, &mount.name))?);
                        }
                        Err(e) => {
                            tracing::warn!(
                                mount = %mount.name,
                                error = %e,
                                "skipping unreadable mount in root listing"
                            );
                        }
                    }
                }
                (Some(Format::Json), Some(Value::Array(entries)))
            } else {
                (None, None)
            };
            return Ok(ContentsModel {
                name: String::new(),
                path: String::new(),
                kind: ContentType::Directory,
                created: self.started_at.clone(),
                last_modified: self.started_at.clone(),
                mimetype: None,
                format,
                content,
                writable: false,
                size: None,
                hash: None,
                hash_algorithm: None,
                message: None,
            });
        };
        let model = mount.contents.get(&rel, options).await?;
        Ok(prefix_model(model, &mount.name))
    }

    async fn open_file(&self, path: &str) -> Result<Option<OpenFile>> {
        let api = ApiPath::parse(path)?;
        let Some((mount, rel)) = self.route(&api)? else {
            return Err(Error::BadRequest("root is a directory, not a file".into()));
        };
        if rel.is_empty() {
            return Err(Error::BadRequest(format!(
                "{} is a directory, not a file",
                mount.name
            )));
        }
        mount.contents.open_file(&rel).await
    }

    async fn save(&self, path: &str, request: SaveRequest) -> Result<ContentsModel> {
        let api = ApiPath::parse(path)?;
        let Some((first, rest)) = api.components().split_first() else {
            return Err(Error::Forbidden("cannot modify the virtual root".into()));
        };
        if rest.is_empty() {
            return Err(match self.find_mount(first) {
                Some(mount) => {
                    Error::Forbidden(format!("cannot modify mount root: {}", mount.name))
                }
                None => Error::Forbidden("virtual root is read-only".into()),
            });
        }
        let mount = self
            .find_mount(first)
            .ok_or_else(|| Error::NotFound(first.clone()))?;
        let rel = rest.join("/");
        let model = mount.contents.save(&rel, request).await?;
        Ok(prefix_model(model, &mount.name))
    }

    async fn delete(&self, path: &str) -> Result<()> {
        let api = ApiPath::parse(path)?;
        let Some((mount, rel)) = self.route(&api)? else {
            return Err(Error::Forbidden("cannot delete the virtual root".into()));
        };
        if rel.is_empty() {
            return Err(Error::Forbidden(format!(
                "cannot delete mount root: {}",
                mount.name
            )));
        }
        mount.contents.delete(&rel).await
    }

    async fn rename(&self, old_path: &str, new_path: &str) -> Result<ContentsModel> {
        let old = ApiPath::parse(old_path)?;
        let new = ApiPath::parse(new_path)?;
        if old.is_root() || new.is_root() {
            return Err(Error::Forbidden("cannot rename the virtual root".into()));
        }
        let (old_first, old_rest) = old
            .components()
            .split_first()
            .expect("checked non-root above");
        let src_mount = self
            .find_mount(old_first)
            .ok_or_else(|| Error::NotFound(old.to_string()))?;
        if old_rest.is_empty() {
            return Err(Error::Forbidden(format!(
                "cannot rename mount root: {}",
                src_mount.name
            )));
        }

        let (new_first, new_rest) = new
            .components()
            .split_first()
            .expect("checked non-root above");
        if new_first.as_str() != src_mount.name {
            if let Some(dst_mount) = self.find_mount(new_first) {
                return Err(Error::BadRequest(format!(
                    "cannot rename across mounts ({} -> {})",
                    src_mount.name, dst_mount.name
                )));
            }
            if new_rest.is_empty() {
                return Err(Error::Forbidden("virtual root is read-only".into()));
            }
            return Err(Error::BadRequest(format!(
                "cannot rename across mounts ({} -> {})",
                src_mount.name, new_first
            )));
        }
        if new_rest.is_empty() {
            return Err(Error::Forbidden(format!(
                "cannot rename onto mount root: {}",
                src_mount.name
            )));
        }

        let old_rel = old_rest.join("/");
        let new_rel = new_rest.join("/");
        let model = src_mount.contents.rename(&old_rel, &new_rel).await?;
        Ok(prefix_model(model, &src_mount.name))
    }

    async fn new_untitled(
        &self,
        parent_dir: &str,
        kind: ContentType,
        ext: Option<&str>,
    ) -> Result<ContentsModel> {
        let api = ApiPath::parse(parent_dir)?;
        let Some((mount, rel)) = self.route(&api)? else {
            return Err(Error::Forbidden(
                "cannot create entries in the virtual root".into(),
            ));
        };
        let model = mount.contents.new_untitled(&rel, kind, ext).await?;
        Ok(prefix_model(model, &mount.name))
    }

    async fn copy(&self, from_path: &str, to_dir: Option<&str>) -> Result<ContentsModel> {
        let from = ApiPath::parse(from_path)?;
        let to = match to_dir {
            Some(d) => Some(ApiPath::parse(d)?),
            None => None,
        };

        // Check root/read-only virtual destination early.
        if let Some(to_api) = &to {
            if to_api.is_root() {
                return Err(Error::Forbidden("cannot copy into the virtual root".into()));
            }
        }

        let Some((src_first, src_rest)) = from.components().split_first() else {
            return Err(Error::BadRequest("Can't copy directories".into()));
        };
        let src_mount = self
            .find_mount(src_first)
            .ok_or_else(|| Error::NotFound(from.to_string()))?;
        if src_rest.is_empty() {
            return Err(Error::BadRequest("Can't copy directories".into()));
        }
        let src_rel = src_rest.join("/");

        let Some(to_api) = to else {
            let model = src_mount.contents.copy(&src_rel, None).await?;
            return Ok(prefix_model(model, &src_mount.name));
        };

        let (dst_first, dst_rest) = to_api
            .components()
            .split_first()
            .expect("checked non-root above");
        let dst_mount = match self.find_mount(dst_first) {
            Some(m) => m,
            None if dst_rest.is_empty() => {
                return Err(Error::Forbidden("virtual root is read-only".into()));
            }
            None => return Err(Error::NotFound(dst_first.clone())),
        };
        let dst_rel = dst_rest.join("/");

        if dst_mount.name == src_mount.name {
            let model = src_mount.contents.copy(&src_rel, Some(&dst_rel)).await?;
            return Ok(prefix_model(model, &src_mount.name));
        }

        // Cross-mount copy: check destination writability first, then read from
        // source mount and write atomically into destination mount.
        if dst_mount.contents.options().read_only {
            return Err(Error::Forbidden("contents root is read-only".into()));
        }
        let (source_name, bytes) = src_mount.contents.read_for_copy(&src_rel).await?;
        let model = dst_mount
            .contents
            .write_copy(&source_name, &dst_rel, bytes)
            .await?;
        Ok(prefix_model(model, &dst_mount.name))
    }

    async fn list_checkpoints(&self, path: &str) -> Result<Vec<Checkpoint>> {
        let api = ApiPath::parse(path)?;
        let Some((mount, rel)) = self.route(&api)? else {
            return Ok(Vec::new());
        };
        mount.contents.list_checkpoints(&rel).await
    }

    async fn create_checkpoint(&self, path: &str) -> Result<Checkpoint> {
        let api = ApiPath::parse(path)?;
        let Some((mount, rel)) = self.route(&api)? else {
            return Err(Error::Forbidden("virtual root is read-only".into()));
        };
        mount.contents.create_checkpoint(&rel).await
    }

    async fn restore_checkpoint(&self, path: &str, checkpoint_id: &str) -> Result<()> {
        let api = ApiPath::parse(path)?;
        let Some((mount, rel)) = self.route(&api)? else {
            return Err(Error::Forbidden("virtual root is read-only".into()));
        };
        mount.contents.restore_checkpoint(&rel, checkpoint_id).await
    }

    async fn delete_checkpoint(&self, path: &str, checkpoint_id: &str) -> Result<()> {
        let api = ApiPath::parse(path)?;
        let Some((mount, rel)) = self.route(&api)? else {
            return Err(Error::Forbidden("virtual root is read-only".into()));
        };
        mount.contents.delete_checkpoint(&rel, checkpoint_id).await
    }

    async fn trust(&self, path: &str) -> Result<()> {
        let api = ApiPath::parse(path)?;
        let Some((mount, rel)) = self.route(&api)? else {
            return Err(Error::BadRequest("root is not a notebook".into()));
        };
        mount.contents.trust(&rel).await
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Notary;
    use ganymede_nbformat::Notebook;
    use std::sync::Arc;

    fn spec(name: &str, path: &Path) -> MountSpec {
        MountSpec {
            name: name.to_owned(),
            path: path.to_path_buf(),
            read_only: false,
        }
    }

    #[test]
    fn mount_name_validation() {
        for ok in ["Work", "On My iPhone", "ganymede-1", "a_b", "notes.v2"] {
            assert!(validate_mount_name(ok).is_ok(), "{ok:?} should be valid");
        }
        for bad in [
            "",
            ".",
            "..",
            ".hidden",
            ".ipynb_checkpoints",
            "a/b",
            "/a",
            "a/",
            "a\\b",
            "a\0b",
            "C:",
            "a:b",
        ] {
            let err = validate_mount_name(bad).unwrap_err();
            assert_eq!(err.status(), 400, "{bad:?}: {err}");
        }
    }

    #[test]
    fn mount_validation_rejects_case_collisions_missing_files_and_overlaps() {
        let a = tempfile::tempdir().unwrap();
        let b = tempfile::tempdir().unwrap();

        // Case-insensitive collision.
        let err = validate_mounts(&[spec("Work", a.path()), spec("work", b.path())]).unwrap_err();
        assert!(err.to_string().contains("collides"), "{err}");

        // Non-existent directory.
        let err = validate_mounts(&[spec("Missing", &a.path().join("nope"))]).unwrap_err();
        assert_eq!(err.status(), 400, "{err}");

        // Regular file instead of directory.
        let file = a.path().join("f.txt");
        fs::write(&file, "hi").unwrap();
        let err = validate_mounts(&[spec("File", &file)]).unwrap_err();
        assert!(err.to_string().contains("not a directory"), "{err}");

        // Identical path.
        let err = validate_mounts(&[spec("A", a.path()), spec("B", a.path())]).unwrap_err();
        assert!(err.to_string().contains("overlap"), "{err}");

        // Parent / child nesting (both orders).
        let child = a.path().join("sub");
        fs::create_dir(&child).unwrap();
        let err = validate_mounts(&[spec("Parent", a.path()), spec("Child", &child)]).unwrap_err();
        assert!(err.to_string().contains("overlap"), "{err}");
        let err = validate_mounts(&[spec("Child", &child), spec("Parent", a.path())]).unwrap_err();
        assert!(err.to_string().contains("overlap"), "{err}");

        // Sibling directories whose names share a string prefix are NOT overlapping.
        let parent = tempfile::tempdir().unwrap();
        let d1 = parent.path().join("foo");
        let d2 = parent.path().join("foobar");
        fs::create_dir(&d1).unwrap();
        fs::create_dir(&d2).unwrap();
        assert!(validate_mounts(&[spec("Foo", &d1), spec("Foobar", &d2)]).is_ok());
    }

    #[cfg(unix)]
    #[test]
    fn mount_validation_rejects_symlink_overlap() {
        let parent = tempfile::tempdir().unwrap();
        let real = parent.path().join("real");
        let alias = parent.path().join("alias");
        fs::create_dir(&real).unwrap();
        std::os::unix::fs::symlink(&real, &alias).unwrap();

        let err = validate_mounts(&[spec("A", &real), spec("B", &alias)]).unwrap_err();
        assert!(err.to_string().contains("overlap"), "{err}");
    }

    #[tokio::test]
    async fn virtual_root_lists_mounts_sorted_with_deterministic_timestamps() {
        let z = tempfile::tempdir().unwrap();
        let a = tempfile::tempdir().unwrap();
        let multi = MultiRootContents::new(
            &[
                MountSpec {
                    name: "Zebra".into(),
                    path: z.path().into(),
                    read_only: true,
                },
                spec("Alpha", a.path()),
            ],
            FsOptions::default(),
        )
        .unwrap();

        let first = multi.get("", GetOptions::with_content()).await.unwrap();
        let second = multi.get("", GetOptions::with_content()).await.unwrap();
        assert_eq!(first.name, "");
        assert_eq!(first.path, "");
        assert_eq!(first.kind, ContentType::Directory);
        assert!(!first.writable);
        assert_eq!(first.mimetype, None);
        assert_eq!(first.size, None);
        assert_eq!(first.format, Some(Format::Json));
        assert_eq!(first.created, second.created);
        assert_eq!(first.last_modified, second.last_modified);

        let entries = first.content.unwrap();
        let arr = entries.as_array().unwrap();
        assert_eq!(arr.len(), 2);
        assert_eq!(arr[0]["name"], "Alpha");
        assert_eq!(arr[0]["path"], "Alpha");
        assert_eq!(arr[0]["type"], "directory");
        assert_eq!(arr[0]["writable"], true);
        assert_eq!(arr[1]["name"], "Zebra");
        assert_eq!(arr[1]["path"], "Zebra");
        assert_eq!(arr[1]["type"], "directory");
        assert_eq!(arr[1]["writable"], false);

        let meta_only = multi.get("", GetOptions::default()).await.unwrap();
        assert_eq!(meta_only.content, None);
        assert_eq!(meta_only.format, None);

        let err = multi
            .get(
                "",
                GetOptions {
                    type_hint: Some(ContentType::File),
                    ..Default::default()
                },
            )
            .await
            .unwrap_err();
        assert_eq!(err.status(), 400);
    }

    #[tokio::test]
    async fn empty_multi_root_serves_empty_virtual_directory() {
        let multi = MultiRootContents::new(&[], FsOptions::default()).unwrap();
        let root = multi.get("", GetOptions::with_content()).await.unwrap();
        assert_eq!(root.content, Some(Value::Array(vec![])));
        assert!(!root.writable);
        assert_eq!(
            multi
                .get("Missing", GetOptions::default())
                .await
                .unwrap_err()
                .status(),
            404
        );
    }

    #[tokio::test]
    async fn mutations_on_virtual_root_and_mount_roots_are_forbidden() {
        let a = tempfile::tempdir().unwrap();
        let b = tempfile::tempdir().unwrap();
        fs::write(a.path().join("x.txt"), "hi").unwrap();
        let multi = MultiRootContents::new(
            &[spec("A", a.path()), spec("B", b.path())],
            FsOptions::default(),
        )
        .unwrap();

        // Virtual root mutations.
        assert_eq!(
            multi
                .new_untitled("", ContentType::Notebook, None)
                .await
                .unwrap_err()
                .status(),
            403
        );
        assert_eq!(
            multi
                .save("", SaveRequest::directory())
                .await
                .unwrap_err()
                .status(),
            403
        );
        assert_eq!(
            multi
                .save("top.txt", SaveRequest::text("nope"))
                .await
                .unwrap_err()
                .status(),
            403
        );
        assert_eq!(
            multi.copy("A/x.txt", Some("")).await.unwrap_err().status(),
            403
        );
        assert_eq!(multi.delete("").await.unwrap_err().status(), 403);
        assert_eq!(multi.rename("", "A/y").await.unwrap_err().status(), 403);

        // Mount root mutations.
        assert_eq!(
            multi
                .save("A", SaveRequest::directory())
                .await
                .unwrap_err()
                .status(),
            403
        );
        assert_eq!(multi.delete("A").await.unwrap_err().status(), 403);
        assert_eq!(multi.rename("A", "C").await.unwrap_err().status(), 403);
        assert_eq!(multi.rename("A", "A").await.unwrap_err().status(), 403);
        assert_eq!(
            multi.rename("A/x.txt", "A").await.unwrap_err().status(),
            403
        );
        assert_eq!(
            multi.rename("A/x.txt", "x.txt").await.unwrap_err().status(),
            403
        );
    }

    #[tokio::test]
    async fn prefixing_same_mount_rename_and_cross_mount_copy_and_rename() {
        let a = tempfile::tempdir().unwrap();
        let b = tempfile::tempdir().unwrap();
        let ro = tempfile::tempdir().unwrap();
        fs::create_dir(a.path().join("sub")).unwrap();
        fs::write(a.path().join("sub/hello.txt"), "world").unwrap();
        let multi = MultiRootContents::new(
            &[
                spec("A", a.path()),
                spec("B", b.path()),
                MountSpec {
                    name: "RO".into(),
                    path: ro.path().into(),
                    read_only: true,
                },
            ],
            FsOptions::default(),
        )
        .unwrap();

        // Mount root listing prefixes children.
        let m_a = multi.get("A", GetOptions::with_content()).await.unwrap();
        assert_eq!(m_a.name, "A");
        assert_eq!(m_a.path, "A");
        let children = m_a.content.unwrap();
        assert_eq!(children[0]["path"], "A/sub");
        assert_eq!(children[0]["name"], "sub");

        // Nested file get & open_file.
        let f = multi
            .get("A/sub/hello.txt", GetOptions::with_content())
            .await
            .unwrap();
        assert_eq!(f.path, "A/sub/hello.txt");
        assert_eq!(f.name, "hello.txt");
        assert_eq!(f.content, Some(Value::String("world".into())));
        let open = multi.open_file("A/sub/hello.txt").await.unwrap().unwrap();
        assert_eq!(open.name, "hello.txt");
        assert_eq!(open.len, 5);
        assert_eq!(multi.open_file("").await.unwrap_err().status(), 400);
        assert_eq!(multi.open_file("A").await.unwrap_err().status(), 400);

        // Cross-mount copy into writable mount succeeds.
        let copied = multi.copy("A/sub/hello.txt", Some("B")).await.unwrap();
        assert_eq!(copied.path, "B/hello.txt");
        assert_eq!(
            fs::read_to_string(b.path().join("hello.txt")).unwrap(),
            "world"
        );

        // Second cross-mount copy reserves -Copy1.
        let copied2 = multi.copy("A/sub/hello.txt", Some("B")).await.unwrap();
        assert_eq!(copied2.path, "B/hello-Copy1.txt");

        // Cross-mount copy to read-only mount fails with 403.
        assert_eq!(
            multi
                .copy("A/sub/hello.txt", Some("RO"))
                .await
                .unwrap_err()
                .status(),
            403
        );

        // Cross-mount rename fails with 400.
        let err = multi
            .rename("A/sub/hello.txt", "B/moved.txt")
            .await
            .unwrap_err();
        assert_eq!(err.status(), 400, "{err}");

        // Same-mount rename succeeds and re-prefixes path.
        let moved = multi
            .rename("A/sub/hello.txt", "A/sub/renamed.txt")
            .await
            .unwrap();
        assert_eq!(moved.path, "A/sub/renamed.txt");
        assert_eq!(moved.name, "renamed.txt");

        // new_untitled inside mount root and subdir.
        let untitled = multi
            .new_untitled("B", ContentType::Notebook, None)
            .await
            .unwrap();
        assert_eq!(untitled.path, "B/Untitled.ipynb");
    }

    #[tokio::test]
    async fn checkpoint_dir_is_namespaced_per_mount_canonical_hash() {
        let a = tempfile::tempdir().unwrap();
        let b = tempfile::tempdir().unwrap();
        let cp_dir = tempfile::tempdir().unwrap();
        fs::write(a.path().join("shared.txt"), "from-a-v1").unwrap();
        fs::write(b.path().join("shared.txt"), "from-b-v1").unwrap();

        let multi = MultiRootContents::new(
            &[spec("A", a.path()), spec("B", b.path())],
            FsOptions {
                checkpoint_dir: Some(cp_dir.path().to_path_buf()),
                notary: Some(Arc::new(Notary::ephemeral().unwrap())),
                ..Default::default()
            },
        )
        .unwrap();

        let cp_a = multi.create_checkpoint("A/shared.txt").await.unwrap();
        let cp_b = multi.create_checkpoint("B/shared.txt").await.unwrap();

        // Overwrite both files with different content.
        multi
            .save("A/shared.txt", SaveRequest::text("from-a-v2"))
            .await
            .unwrap();
        multi
            .save("B/shared.txt", SaveRequest::text("from-b-v2"))
            .await
            .unwrap();

        // Restore each and verify checkpoints did not collide.
        multi
            .restore_checkpoint("A/shared.txt", &cp_a.id)
            .await
            .unwrap();
        multi
            .restore_checkpoint("B/shared.txt", &cp_b.id)
            .await
            .unwrap();
        assert_eq!(
            fs::read_to_string(a.path().join("shared.txt")).unwrap(),
            "from-a-v1"
        );
        assert_eq!(
            fs::read_to_string(b.path().join("shared.txt")).unwrap(),
            "from-b-v1"
        );

        // Verify the on-disk layout uses <checkpoint_dir>/<sha256(canonical_root)>.
        let expected_a = mount_checkpoint_dir(cp_dir.path(), &a.path().canonicalize().unwrap())
            .join("shared-checkpoint.txt");
        let expected_b = mount_checkpoint_dir(cp_dir.path(), &b.path().canonicalize().unwrap())
            .join("shared-checkpoint.txt");
        assert!(expected_a.is_file(), "{}", expected_a.display());
        assert!(expected_b.is_file(), "{}", expected_b.display());

        // Deleting A's checkpoint does not affect B's.
        multi
            .delete_checkpoint("A/shared.txt", &cp_a.id)
            .await
            .unwrap();
        assert!(multi
            .list_checkpoints("A/shared.txt")
            .await
            .unwrap()
            .is_empty());
        assert_eq!(
            multi.list_checkpoints("B/shared.txt").await.unwrap().len(),
            1
        );

        // Trust works through the mount.
        let nb = serde_json::to_value(Notebook::new()).unwrap();
        multi
            .save("A/nb.ipynb", SaveRequest::notebook(nb))
            .await
            .unwrap();
        multi.trust("A/nb.ipynb").await.unwrap();
    }

    #[cfg(unix)]
    #[tokio::test]
    async fn symlinks_cannot_escape_one_mount_into_another_mount() {
        let a = tempfile::tempdir().unwrap();
        let b = tempfile::tempdir().unwrap();
        fs::write(b.path().join("secret.txt"), "in-b").unwrap();
        std::os::unix::fs::symlink(b.path().join("secret.txt"), a.path().join("leak.txt")).unwrap();
        std::os::unix::fs::symlink(b.path(), a.path().join("b-dir")).unwrap();

        let multi = MultiRootContents::new(
            &[spec("A", a.path()), spec("B", b.path())],
            FsOptions::default(),
        )
        .unwrap();

        let err = multi
            .get("A/leak.txt", GetOptions::with_content())
            .await
            .unwrap_err();
        assert!(matches!(err, Error::OutsideRoot(_)), "{err:?}");
        assert_eq!(err.status(), 404);

        let err = multi
            .get("A/b-dir/secret.txt", GetOptions::with_content())
            .await
            .unwrap_err();
        assert!(matches!(err, Error::OutsideRoot(_)), "{err:?}");
        assert_eq!(err.status(), 404);

        let err = multi.open_file("A/leak.txt").await.unwrap_err();
        assert!(matches!(err, Error::OutsideRoot(_)), "{err:?}");

        let err = multi.copy("A/leak.txt", Some("B")).await.unwrap_err();
        assert!(matches!(err, Error::OutsideRoot(_)), "{err:?}");

        let err = multi
            .save("A/b-dir/pwn.txt", SaveRequest::text("bad"))
            .await
            .unwrap_err();
        assert!(matches!(err, Error::OutsideRoot(_)), "{err:?}");
        assert!(!b.path().join("pwn.txt").exists());

        // Directory listing of A skips symlinks pointing outside A.
        let listing = multi.get("A", GetOptions::with_content()).await.unwrap();
        assert_eq!(listing.content, Some(Value::Array(vec![])));

        // Lexical traversal across mounts is also OutsideRoot.
        let err = multi
            .get("A/../B/secret.txt", GetOptions::default())
            .await
            .unwrap_err();
        assert!(matches!(err, Error::OutsideRoot(_)), "{err:?}");
    }

    #[tokio::test]
    async fn runtime_add_and_draining_remove_mounts() {
        let a = tempfile::tempdir().unwrap();
        let b = tempfile::tempdir().unwrap();
        let sub = a.path().join("nested");
        fs::create_dir(&sub).unwrap();
        fs::write(a.path().join("note.txt"), "v1").unwrap();

        let multi =
            MultiRootContents::new(&[spec("Alpha", a.path())], FsOptions::default()).unwrap();

        // Reject case-insensitive collision and canonical overlap.
        let err = multi.add_mount(&spec("alpha", b.path())).unwrap_err();
        assert_eq!(err.status(), 400, "{err}");
        let err = multi.add_mount(&spec("Nested", &sub)).unwrap_err();
        assert_eq!(err.status(), 400, "{err}");

        // Attach Beta at runtime (sorted alphabetically after Alpha).
        let beta = multi
            .add_mount(&MountSpec {
                name: "Beta".into(),
                path: b.path().into(),
                read_only: true,
            })
            .unwrap();
        assert!(beta.read_only());
        assert_eq!(
            multi
                .mounts()
                .iter()
                .map(|m| m.name().to_string())
                .collect::<Vec<_>>(),
            vec!["Alpha", "Beta"]
        );

        // Begin removing Alpha: public dispatch immediately 404s while draining_contents
        // still flushes to disk and blocks re-adding Alpha or an overlapping path.
        let removed = multi.begin_remove_mount("Alpha").unwrap();
        assert_eq!(removed.name(), "Alpha");
        assert_eq!(
            multi
                .get("Alpha/note.txt", GetOptions::default())
                .await
                .unwrap_err()
                .status(),
            404
        );
        assert!(multi.add_mount(&spec("Alpha", a.path())).is_err());
        assert!(multi.add_mount(&spec("Sub", &sub)).is_err());

        let draining = multi.draining_contents("Alpha").expect("draining handle");
        let saved = draining
            .save("Alpha/note.txt", SaveRequest::text("flushed"))
            .await
            .unwrap();
        assert_eq!(saved.path, "Alpha/note.txt");
        assert_eq!(
            fs::read_to_string(a.path().join("note.txt")).unwrap(),
            "flushed"
        );
        assert_eq!(
            draining
                .get("Beta/other.txt", GetOptions::default())
                .await
                .unwrap_err()
                .status(),
            404
        );

        // Finishing removal drops the draining slot and lets Alpha be re-attached.
        assert!(multi.finish_remove_mount("Alpha").is_some());
        assert!(multi.draining_contents("Alpha").is_none());
        assert!(multi.add_mount(&spec("Alpha", a.path())).is_ok());

        // Removing an unknown mount fails with 404.
        assert_eq!(
            multi.begin_remove_mount("Missing").unwrap_err().status(),
            404
        );
    }
}
