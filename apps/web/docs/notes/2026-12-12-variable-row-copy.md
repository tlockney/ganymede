## 2026-12-12, Variable dialog rows copy their whole value (#1304)

In the variable dialog, the Tree and Table views' per-row Copy wrote the
row's one-line summary (`Array(4)`, `Object`, a truncated string), the
same defect #1196 fixed for the dialog's main Copy button.

**What a row copies.** `useVariableModal` has a new `copyTextForNode(node)`.
It names the row by its `evaluateName` and fetches `richInspectVariables`
for that name, without touching `richContent`, `richStatus` or the view.
The text is the bundle's `text/plain`, ANSI stripped (`extractRichContent`
falls back to the summary when the bundle has no text). A row with no
`evaluateName`, or no kernel, copies its summary with ANSI stripped; the
kernel can't name it, so nothing better exists. Fetches are cached per
row for the session (keyed by inspect name, replaced when the session
changes: drill-in, breadcrumb, refresh). A failed fetch is dropped, so the
next Copy asks again. It resolves null when the session changed or the
dialog closed while it fetched, and then nothing is written.

**The write.** The clipboard code of the main button moved into one
`writeClipboard(ready, pending)` in `VariableModal.tsx`, used by the main
button and every row. It starts the write inside the click: ready text
through `writeText`, otherwise a promise-valued `ClipboardItem`, or
waiting then `writeText` where `ClipboardItem` is missing or rejects a
promise. The old fire-and-forget `copyText` helper is gone.

**"Copied".** A row's button reads `Copied` for 1.5 s after its own write
resolved, never after a refusal or a stale fetch. Only that row shows it
(state keyed by the row's path). Its `aria-label` is still `Copy value of
<name>`. The Raw view's copy is unchanged.

**Tests.** `VariableModal.test.tsx` has one test per case: Tree and Table
rows, one request per row per session, a new request after a refresh, a
failed fetch asked again, a row with no name, refused writes (`writeText`
and `ClipboardItem`), the write starting in the click, a session change or
an unmount while fetching, two rows copied quickly, and the "Copied" timers
(fake timers: a second row keeps its full 1.5 s; no timer starts after an
unmount). Each of the new fetch and timer guards was checked by removing
its line alone and watching its test fail. Most tests fail without the
change; "shows no Copied when the write is refused" and the no-name test
also pass on `main`, which never showed "Copied" and wrote the summary. The
no-name test does not reach the `stripAnsi` in `copyTextForNode`, because
child values arrive from `variables.ts` already stripped.
`e2e/variable-viewer.spec.ts` copies `ships[0]` (an object) from Tree and
Table and, on Chromium, clears the clipboard first and checks it then holds
the fetched `name: 'later'` (single quotes; the summary has double quotes)
and not the parent's `id: 1`.

**Left for a follow-up.** The Variables sidebar's own row Copy
(`VariablesPanel.tsx`, `copyText(node.value)`) still copies the summary. It
is outside this dialog change and gets its own issue.
