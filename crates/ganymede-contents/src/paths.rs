//! API path parsing and validation.
//!
//! An API path is what follows `/api/contents/`: forward-slash separated,
//! relative to the root, `""` for the root. [`ApiPath::parse`] is the only
//! way to turn client input into one, and it rejects everything that could
//! name a location outside the root before any filesystem call is made.

use std::fmt;
use std::path::{Path, PathBuf};

use crate::{Error, Result};

/// Normalize a path taken from a URL into API-path form: strips leading and
/// trailing slashes, collapses repeated slashes and drops `.` components.
///
/// `..` is left in place so that [`crate::Contents`] can reject it. An HTTP
/// layer should call this on the URL's path before calling the trait, since
/// `jupyter_server`'s route always captures a leading slash and strips it.
pub fn normalize_api_path(path: &str) -> String {
    path.split('/')
        .filter(|c| !c.is_empty() && *c != ".")
        .collect::<Vec<_>>()
        .join("/")
}

/// Whether API path `path` is `dir` itself or under it, and if so the
/// rest of `path` after `dir`: `""` for `dir` itself, otherwise starting
/// with `/`. Everything is under the root, `""`; there the rest is all
/// of `path`. File ids and document rooms share this rule for renames
/// and deletes.
pub fn path_under<'a>(path: &'a str, dir: &str) -> Option<&'a str> {
    if path == dir {
        return Some("");
    }
    if dir.is_empty() {
        return Some(path);
    }
    path.strip_prefix(dir)?
        .strip_prefix('/')
        .map(|_| &path[dir.len()..])
}

/// A validated API path: a list of plain components, none of which is empty,
/// `.`, `..`, or contains a slash or backslash.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub(crate) struct ApiPath {
    components: Vec<String>,
}

impl ApiPath {
    /// Parse and validate client input.
    ///
    /// Rejected with [`Error::OutsideRoot`]: backslashes anywhere, a leading
    /// slash (absolute path), any `..` component and, on Windows, a colon
    /// (a drive such as `C:x` or a stream such as `a:b`). Rejected with
    /// [`Error::BadRequest`]: NUL bytes. Empty and `.` components are dropped.
    pub fn parse(path: &str) -> Result<Self> {
        Self::parse_for(path, cfg!(windows))
    }

    /// [`ApiPath::parse`], with Windows' rules when `windows`.
    pub(crate) fn parse_for(path: &str, windows: bool) -> Result<Self> {
        if path.contains('\0') {
            return Err(Error::BadRequest("path contains a NUL byte".into()));
        }
        if path.contains('\\') {
            return Err(Error::OutsideRoot(format!(
                "backslashes are not allowed in paths: {path:?}"
            )));
        }
        if path.starts_with('/') {
            return Err(Error::OutsideRoot(format!(
                "absolute paths are not allowed: {path:?}"
            )));
        }
        // Joined onto the root, `C:x` replaces it with a path on drive C:,
        // and `a:b` names a stream of the file `a`.
        if windows && path.contains(':') {
            return Err(Error::OutsideRoot(format!(
                "colons are not allowed in paths: {path:?}"
            )));
        }
        let mut components = Vec::new();
        for component in path.split('/') {
            match component {
                "" | "." => continue,
                ".." => {
                    return Err(Error::OutsideRoot(format!(
                        "path escapes the contents root: {path:?}"
                    )))
                }
                c => components.push(c.to_owned()),
            }
        }
        Ok(Self { components })
    }

    pub fn is_root(&self) -> bool {
        self.components.is_empty()
    }

    pub(crate) fn components(&self) -> &[String] {
        &self.components
    }

    /// Last component; `""` for the root.
    pub fn name(&self) -> &str {
        self.components.last().map(String::as_str).unwrap_or("")
    }

    /// The containing directory; the root's parent is the root.
    pub fn parent(&self) -> ApiPath {
        let mut components = self.components.clone();
        components.pop();
        ApiPath { components }
    }

    /// `self/name`. `name` must be a plain file name, which internal callers
    /// guarantee (directory entries and generated names).
    pub fn join(&self, name: &str) -> ApiPath {
        let mut components = self.components.clone();
        components.push(name.to_owned());
        ApiPath { components }
    }

    /// True when any component starts with `.`.
    pub fn is_hidden(&self) -> bool {
        self.components.iter().any(|c| c.starts_with('.'))
    }

    /// The path on disk under `root`. Safe because components cannot contain
    /// separators or be `..`.
    pub fn os_path(&self, root: &Path) -> PathBuf {
        let mut p = root.to_path_buf();
        for c in &self.components {
            p.push(c);
        }
        p
    }
}

/// The working directory for a kernel started for `path`, an API path
/// under `root` (`jupyter_server`'s `cwd_for_path`): the nearest existing
/// directory at or above `path` that is inside the root, or the root
/// itself. Input that does not validate as an API path (`..`, absolute,
/// backslashes) and directories that resolve outside the root through a
/// symlink also give the root, so a client can never choose a directory
/// outside it.
pub fn kernel_cwd(root: &Path, path: &str) -> PathBuf {
    let root = root.canonicalize().unwrap_or_else(|_| root.to_path_buf());
    let Ok(api) = ApiPath::parse(&normalize_api_path(path)) else {
        return root;
    };
    let mut os = api.os_path(&root);
    while os != root {
        if os.is_dir() {
            match os.canonicalize() {
                Ok(c) if c.starts_with(&root) => return os,
                _ => return root,
            }
        }
        if !os.pop() {
            break;
        }
    }
    root
}

impl fmt::Display for ApiPath {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.components.join("/"))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalize() {
        assert_eq!(normalize_api_path("/a/b/"), "a/b");
        assert_eq!(normalize_api_path("a//b/./c"), "a/b/c");
        assert_eq!(normalize_api_path("/"), "");
        assert_eq!(normalize_api_path(""), "");
        assert_eq!(normalize_api_path("../x"), "../x");
    }

    #[test]
    fn under() {
        assert_eq!(path_under("a/b", "a/b"), Some(""));
        assert_eq!(path_under("a/b/c.ipynb", "a/b"), Some("/c.ipynb"));
        assert_eq!(path_under("a/bc", "a/b"), None);
        assert_eq!(path_under("a", "a/b"), None);
        assert_eq!(path_under("a/b", ""), Some("a/b"));
    }

    #[test]
    fn parse_accepts_plain_paths() {
        let p = ApiPath::parse("a/b.txt").unwrap();
        assert_eq!(p.to_string(), "a/b.txt");
        assert_eq!(p.name(), "b.txt");
        assert_eq!(p.parent().to_string(), "a");
        assert!(!p.is_hidden());
        assert_eq!(p.os_path(Path::new("/root")), Path::new("/root/a/b.txt"));

        let root = ApiPath::parse("").unwrap();
        assert!(root.is_root());
        assert_eq!(root.name(), "");
        assert_eq!(root.parent(), root);
        assert_eq!(ApiPath::parse("a/./b//").unwrap().to_string(), "a/b");
    }

    #[test]
    fn parse_rejects_escapes() {
        for bad in ["../x", "a/../../x", "a/..", "/etc/passwd", "a\\b", "..\\x"] {
            assert!(
                matches!(ApiPath::parse(bad), Err(Error::OutsideRoot(_))),
                "{bad:?} should be outside the root"
            );
        }
        assert!(matches!(ApiPath::parse("a\0b"), Err(Error::BadRequest(_))));
    }

    #[test]
    fn parse_rejects_drives_and_streams_on_windows() {
        for bad in ["C:.git", "a/C:x", "C:", "notes.txt:secret"] {
            assert!(
                matches!(ApiPath::parse_for(bad, true), Err(Error::OutsideRoot(_))),
                "{bad:?} should be outside the root on Windows"
            );
            assert!(ApiPath::parse_for(bad, false).is_ok(), "{bad:?} elsewhere");
        }
    }

    #[test]
    fn kernel_cwd_stays_inside_root() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        std::fs::create_dir_all(root.join("nb/sub")).unwrap();
        std::fs::write(root.join("nb/x.ipynb"), "{}").unwrap();

        assert_eq!(kernel_cwd(&root, "nb/x.ipynb"), root.join("nb"));
        assert_eq!(kernel_cwd(&root, "/nb/sub"), root.join("nb/sub"));
        assert_eq!(kernel_cwd(&root, "nb/missing/x.ipynb"), root.join("nb"));
        for p in [
            "",
            "x.ipynb",
            "no/such/dir/x.ipynb",
            "../../etc/x.ipynb",
            "nb/../../x.ipynb",
            "/etc/x.ipynb",
            "..\\x.ipynb",
        ] {
            assert_eq!(kernel_cwd(&root, p), root, "{p:?}");
        }
    }

    #[cfg(unix)]
    #[test]
    fn kernel_cwd_rejects_symlink_out_of_root() {
        let dir = tempfile::tempdir().unwrap();
        let outside = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap();
        std::os::unix::fs::symlink(outside.path(), root.join("link")).unwrap();
        assert_eq!(kernel_cwd(&root, "link/x.ipynb"), root);
    }

    #[test]
    fn hidden_detection() {
        assert!(ApiPath::parse(".git/config").unwrap().is_hidden());
        assert!(ApiPath::parse("a/.hidden").unwrap().is_hidden());
        assert!(!ApiPath::parse("a/b.c").unwrap().is_hidden());
    }
}
