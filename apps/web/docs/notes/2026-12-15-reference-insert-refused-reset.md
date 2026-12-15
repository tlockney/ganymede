## 2026-12-15, Reference Insert: each refused button resets on its own (#1375)

Follow-ups from the round 2 review of PR 1371 (#1211).

- `src/lib/reference.ts`: a refused Insert button read "Couldn't insert"
  under one shared reset timer, so a second refusal within `COPY_RESET_MS`
  cancelled the first button's reset and left it reading "Couldn't insert"
  until the page reloaded. Each button now keeps its own timer in a
  `WeakMap<HTMLButtonElement, number>`; a second refusal of the same button
  restarts only that button's wait.
- `src/lib/reference.test.ts`: a new test refuses two in-flight Inserts
  within one wait and checks each resets on its own schedule, and that the
  same button refused again restarts its wait.
- `docs/apps-ipad-iphone.md`: the Help bullet now says a refused Insert on
  the iPhone also stays on the reference and reads "Couldn't insert". The
  existing "Unreleased" note already covers it.
