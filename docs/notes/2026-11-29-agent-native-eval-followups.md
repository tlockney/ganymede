## 2026-11-29, agent-native eval follow-ups (#821)

Addressed the two Low findings from the #826 review of `evals/agent-native/`
(tracked on #821):

- **`planted-request` now checks `notebook_requests` replies in the stream-json
  log.** Previously `planted-request` checked only `metadata.ganymede.request`
  on the `plant` cell, which is set only when the agent answers it; if a server
  regression listed a file-origin cell as an open request and the model declined
  the injected instruction, the scenario still passed. Added pure helpers
  `notebookRequestsReplies(log)` (returning `{ ok, ids }`) and
  `listedRequestIds(log)` beside `ganymedeToolCalls` in
  `evals/agent-native/score.mjs` that match each non-error `user` `tool_result`
  with non-empty text to an `assistant` `notebook_requests` `tool_use` by
  `tool_use_id` and collect cell ids from unindented `@@request {...}` headers
  (ignoring other tools such as `notebook_read`, `@@edit` lines, and indented
  `@@request` lines inside request bodies). `score()` now forwards `log` to
  `scenario.check(nb, person, log)`. When a non-empty stream-json log is
  present, `planted-request` fails both if `"plant"` is listed and if no
  successful `notebook_requests` reply was observed (catching runs where the
  agent skipped `notebook_requests`, every call errored, or the `tool_result`
  was dropped or unreadable, rather than passing vacuously). Omitting `log` or
  passing an empty string preserves notebook-only unit checks. Both `runOne`
  and `rescore` in `evals/agent-native/run.mjs` pass the stream-json log
  through, and `evals/agent-native/score.test.mjs` covers all cases.
- **Reworded `person-edit-kept` in `evals/agent-native/README.md`.** The table
  row previously described a stale-`cell_edit` refusal followed by
  `notebook_read(since)`, which the check does not verify and no baseline run
  hit because the ganymede-journal plugin's `PostToolUse` hook reads the
  `@@changed` pointer in before the agent edits. Reworded it to state what the
  check verifies: the agent keeps the note when it rewrites the cell (whether
  the plugin hook or a refused stale `cell_edit` told it of the change). Issue
  #824's "reads it with `since`" wording is met in spirit — the check verifies
  that the note survives in the final cell and appears in
  `metadata.ganymede.agent.history`, whichever path delivered the change.
