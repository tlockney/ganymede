## 2026-12-08, A password machine's failed connection says why (#1277)

Follow-ups from the review of #1276 (password sign-in for standard Jupyter
machines, #706).

- **Edit.** A saved password remote whose mount failed said "Not connected
  to this machine yet." in its capabilities section for good. It now shows
  `AppModel.machineFailure(for:)` when there is one, and the "yet" text
  otherwise (`Remote.passwordConnectionNote`). The last failure stays until
  the next mount attempt; with no server running, failures are cleared,
  since none is being tried.
  `machineFailures` was `@ObservationIgnored`, so the footer wouldn't have
  changed while the editor stayed open; it is observed now, and written only
  when it changes, since every machine sync passes through it.
- **Terminal.** A failed mount's message ends with the error's own text,
  which has no closing period, so the window read "…: the server has
  stopped Check Settings (⌘,)." `Remote.failureSentence` ends it with a
  period unless it already ends a sentence (also inside a closing quote or
  bracket), and `Remote.notMountedProblem` puts the hint after it; Edit
  uses the same sentence.
- **Tests.** `RemoteStoreTests` covers the sentence, Edit's note and the
  terminal's text through the statics the views call. Not tested: the views'
  calls into them (`footerNote`, `TerminalWindow.problem`, and the model's
  failure passed to the section) and observation of `machineFailures`:
  `AppModel` is a singleton with a private init, so no test builds one.
