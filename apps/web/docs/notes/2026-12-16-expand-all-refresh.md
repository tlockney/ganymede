## 2026-12-16, Expand all survives a refresh (#1431)

The e2e test 'Expand all opens rows three levels down' failed now and then:
`a` or `b` was open but had no children, so `c` never showed.

- Cause: `load()` runs on every kernel idle. A refresh that committed during
  an Expand All walk bumped `committedSnapRef` and stopped the run. The
  commit's own fill had run before `nest` and `a` were in `expandedRef`, so it
  had no children for them. `rerequestPages` refilled only the expanded nodes
  it saw without children at the top (`nest`), not the levels below that load
  later, and nothing was left to walk them.
- Fix (`src/lib/useVariables.ts`): the walk is `runExpandAll(start)`.
  `load()` reads `expandingAllRef` before it stops the run and, after
  `rerequestPages`, starts a new run on the committed tree through
  `expandAllRef`. The old run's late replies are still dropped (old
  snapshot). A node with children costs no fetch, but the walk fetches once
  more each expanded node that `rerequestPages` just asked for (the walk's
  call supersedes the rerequest's), such as `nest` in the e2e race. Everything else
  that stops a run still does: a new press, Collapse All, a kernel, focus or
  query change, hiding the panel, and an error, unsupported or no-kernel
  commit. A resume needs a commit, which needs a kernel idle, so it cannot
  loop.
- Tests: 'stale runs (row 6)' replaces "a refresh mid-run stops the walk"
  with one that checks the resumed walk and the dropped late reply (it also
  covers a commit that lacks children for an expanded node). Added: an error
  commit mid-run does not resume, and an idle refresh with no run starts
  none.
- Review round 1: a resume must not undo the person's work, and must not
  outlive its press.
  - Closed rows: the press keeps `expandVisitedRef`, the keys its walk opened or
    went through. A resumed walk skips a row that is in that set but no longer
    in `expandedRef` (the person closed it, with `toggle`) and does not go below
    it. A new press resets the set.
  - Budget: `expandFetchedRef` (a set of fetched keys since round 2) counts the walk's fetches for the press and
    carries over resumes, so a press plus refreshes opens at most
    `EXPAND_ALL_BUDGET` containers, as the README says. A new press resets it.
  - Tests for the flag resets: with either `expandingAllRef.current = false`
    removed (in `endExpandRun`, which `stopExpandAll` calls, and in the run's `finally`) a test fails. A root
    that appears after the press is what a stale resume would open, so those
    tests add one and check that it stays shut and unfetched: Collapse All
    mid-run, a focus change mid-run, and a finished run, each followed by a
    refresh.
  - e2e proof: `.github/workflows/e2e-repeat.yml` ("e2e repeat (by hand)",
    dispatch only) runs one spec in Chromium with `--repeat-each` (default 20)
    and no retries, so a flake fix proves itself in CI without changing PR CI.
    `scripts/ci-changes.sh` lists it with the workflows PRs don't run.
  - A race the first fix missed (found at 40 to 100 repeats, about 1 in 20
    failed; 100 of 100 pass after): a refresh that began while a press was
    running, or just before it, and committed after the run ended. The walk
    ran with `variablesReference`s the refresh's `inspectVariables` made stale
    and got no members for `nest` or `a`; the commit lacked their children and
    `load()` saw no run, so nothing walked on (`a` open, `b` shut). `load()` now
    also resumes when a run was going at its start or started while it loaded
    (`expandActivityRef`) and no stop happened meanwhile (a refresh's own
    commit is not a stop). Tests: 'a refresh that began before
    the press ...' and 'a refresh that began during the run ...' resume, and
    'Collapse All after the run stops that refresh ...' does not.
- Review round 2:
  - Budget: the press keeps the set of containers it fetched
    (`expandFetchedRef`, replacing the counter), not a count. A refetch of a key
    in the set costs nothing, so a resume after a commit that lacks children for
    walked rows can fill them even when the press used the whole budget; only
    distinct keys count, so the press still opens at most `EXPAND_ALL_BUDGET`.
    Test: the press spends 98, the resume refetches `a` and needs `b` and `c`
    (100 in all).
  - Stop during a refresh: `load()` resumes when a run started after the last
    stop (`expandActivityAtStopRef`, the run count at `stopExpandAll`) and
    overlapped the load (started after it began, or was going when it began and
    nothing stopped it). So Collapse All during a refresh, then a new press that
    ends before the commit, still resumes. The old test on stops alone dropped
    it. The `expandingAllRef.current ||` term is gone: a run going at commit
    started after the last stop and overlapped the load, so it was always
    covered and removing it fails no test. Tests: the press ends before the
    commit, and the commit lands while the press is held; 'Collapse All after
    the run' and 'Collapse All mid-run, then a refresh' stay green.
  - A new press resets `expandVisitedRef`: test press, close `a`, press again, `a`
    opens.
  - Repeat counts, run locally in Chromium (container, ganymede 0.21.0, no
    retries): 'Expand all opens rows' passed 40 of 40 with `--repeat-each 40`
    at the round 2 commit, and the whole spec passed (9 of 9). The earlier
    100 of 100 was at the commit before round 2 (035b4196).
- Review round 3 (GitHub review of PR 1439):
  - The `!fetched.has(pk)` skip had no test that failed without it: with 96
    fillers the press never spends the budget. New test: the press spends all
    100 (98 fillers), the refresh commits with `a` shut, and the resume must
    refetch `a` (fetched twice, children `b`); without the term `a` stays open
    and empty.
  - The stop counter (`expandStopRef`) is gone: a stop sets
    `expandActivityAtStopRef` to the run count, so the first term already
    rules out a run stopped during the load. Tests pin that branch: a refresh
    begins mid-run, then Collapse All or a focus change before it commits, and
    the commit does not resume.
- Expand All is unreleased, so the docs carry no new note.
