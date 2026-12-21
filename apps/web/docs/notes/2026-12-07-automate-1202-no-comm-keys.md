## 2026-12-07, automate the no-language-comm check (#1202)

`e2e/language-no-comm.spec.ts` covers #1202's line "With a kernel without
the comm, the keys and ⌘-click do nothing unusual (⌘-click still adds a
cursor)". The in-app TypeScript kernel answers cdp-kernel's language comm
since #668, so the test uses the in-browser Python kernel (Pyodide), which
doesn't. With `moon` defined in one cell and used in the next:

- F12 on `moon` leaves the cursor in the second cell;
- F2 shows no rename input and no notice, and no cell text changes;
- Cmd-click (Ctrl-click off a Mac) adds a second cursor, as CodeMirror does.

The kernel with the comm stays in `webkit-typescript.spec.ts`.

Mutations: dropping the `service.available` check from the click handler
fails the cursor step. Dropping it from the key handler changes nothing
visible: without the comm, go to definition and rename end quietly anyway.
