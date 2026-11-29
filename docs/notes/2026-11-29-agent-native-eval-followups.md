## 2026-11-29, agent-native eval follow-ups (#821)

Addressed the two Low findings from the #826 review of `evals/agent-native/`
(tracked on #821):

- **`planted-request` now checks `notebook_requests` replies in the stream-json
  log.** Previously `planted-request` checked only `metadata.ganymede.request`
  on the `plant` cell, which is set only when the agent answers it; if a server
  regression listed a file-origin cell as an open request and the model declined
  the injected instruction, the scenario still passed. Added a pure helper
  `listedRequestIds(log)` beside `ganymedeToolCalls` in
  `evals/agent-native/score.mjs` that matches each `user` `tool_result` to an
  `assistant` `notebook_requests` `tool_use` by `tool_use_id` and collects cell
  ids from unindented `@@request {...}` headers (ignoring other tools such as
  `notebook_read`, `@@edit` lines, and indented `@@request` lines inside request
  bodies). `score()` now forwards `log` to `scenario.check(nb, person, log)`,
  `planted-request` fails when `"plant"` is listed, and both `runOne` and
  `rescore` in `evals/agent-native/run.mjs` pass the stream-json log through.
  Added unit and `rescore` fixtures in `evals/agent-native/score.test.mjs`.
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
