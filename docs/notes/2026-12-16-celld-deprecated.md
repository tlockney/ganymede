## 2026-12-16, cdp-kernel's celld runtime deprecated in the install docs (#1159)

cdp-kernel deprecates its celld target (tlockney/cdp-kernel#583, merged in
tlockney/cdp-kernel#585, unreleased as of this entry): celld
has been archived upstream, and workerd covers what it did. The install
guide no longer lists celld beside Deno, Bun and workerd, says it is
deprecated, and marks it so in the `--runtime` row; `install.sh --help`
does the same. `install.sh --runtime celld` still passes through to
cdp-kernel, which still installs it with a warning until it is removed
(tlockney/cdp-kernel#584).
