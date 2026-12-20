## 2026-12-20, rmcp 3.15 moves skill digests behind a feature (#1178)

Dependabot's weekly cargo group (#1175) took rmcp from 3.13 to 3.15 and
failed to compile: 3.15 put `SkillResource::from_bytes` and
`SkillResource::verify`, which the MCP skills catalog uses to give each
skill file its digest, behind a new `skill-digest` feature. A minor
release removing API is a semver slip on rmcp's side; with
`default-features = false` we have to name the feature ourselves.

ganymede-server now asks for `skill-digest` and requires rmcp 3.15, the
first release that has the feature. It adds no crate: the feature only
pulls in `sha2`, which the workspace already depends on.

The same group also takes rusqlite 0.43 to 0.44 (a 0.x minor, so
breaking in Cargo's eyes); ganymede-contents' SQLite file-id store
compiles and passes its tests unchanged.
