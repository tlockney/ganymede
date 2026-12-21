## 2026-12-15, menu bar helper termination and CoreUI fault (#1181)

Two findings from the 2026-12-03 blink diagnosis on build 0.19.0 (40.314).

**Automatic termination.** Already done on `main` before this change:
`apple/project.yml` sets `NSSupportsAutomaticTermination: false` and
`NSSupportsSuddenTermination: false` in the GanymedeMenuBar Info.plist, and
`apple/scripts/check-app-bundle.sh` (run by the macOS CI job on the built
app) fails if either key is missing or not `false`. Nothing to add.

**CoreUI fault.** `MenuBarIconRenderer` looked up its SF Symbol with
`NSImage(systemSymbolName:)` inside the `NSImage` drawing handler. The
handler runs on every redraw: each status refresh, appearance change or tint
pass. The likely trigger is that `NSImage(systemSymbolName:)` consults the
running app's own bundle catalog before the system's, so after Sparkle
replaced `GanymedeMenuBar.app` on disk each redraw made CoreUI reopen a
catalog it could no longer find, hence the log line every ~16 s (the poll
interval). This is a hypothesis: it has not been reproduced here. The fix
removes the per-redraw lookups whatever the exact CoreUI path.
`apple/scripts/check-menubar-bundle-swap.sh`, run by ui-tests.yml, swaps the
bundle under a running helper, launches a second helper from the new copy
(the issue's case), and fails on any `CUICatalog` log line from either, or if
`log show` itself fails. It is a regression guard only: it has not been shown
to fail with the old renderer. Proof runs of ui-tests.yml on 2026-12-15
both passed: one with `main`'s renderer (claude/ui-1181-proof, UI Tests
run 49654809548) and one with the fix (claude/ui-1181-proof-fixed, run
49654814265). So the hosted runner doesn't reproduce the fault, and the
by-hand check below is the real proof.
`exitIfUpdatedOnDisk()` is not the cause: it reads only Info.plist and the
executable's inode, no images, and it already runs first in `performRefresh`.
It cannot help here either, because it only exits when launchd is the parent
and the on-disk identity differs from the launch snapshot, and a helper
launched after the swap matches the new bundle.

Fix: the renderer loads its two symbols (`book.closed`, `book.closed.fill`)
once, on the first `image(for:)` call at launch, and the handlers only draw
from that cache. It also caches one `NSImage` per state (and per
Differentiate Without Color setting for the busy badge, the only state that
depends on it), so a refresh that sets the same state reuses the image
instead of building a new one. Handlers still read dynamic colors, so
Dark/Light and tint changes keep working.

Test: `MenuBarIconRendererTests` (added to the GanymedeTests sources in
`project.yml`) checks the symbols are cached and that images are reused per
state. It cannot reproduce the bundle swap, so the CoreUI line itself needs a
by-hand check: install an update over a running helper and watch
`log stream --predicate 'process == "GanymedeMenuBar"'` for 60 s; expect no
`CUICatalog` lines.

Not changed: launchd still reporting the old parent bundle version after an
update (stale SMAppService registration, harmless so far).
