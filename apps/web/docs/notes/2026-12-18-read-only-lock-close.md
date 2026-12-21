## 2026-12-18, Read-only lock: closing the notebook releases it (#1419)

`e2e/read-only-lock.spec.ts` gains the close-not-stop case: the second
server's page closes the notebook with the palette's Close Notebook while
its server keeps running, and the first server's page loses the read-only
banner within 10 s and takes edits. It needs Ganymede v0.22.0, where an
empty owner room lets go of its lock about a second after its last client
leaves when another server's room waits (tlockney/ganymede#1150); CI's e2e
job pins that release since ganymede-ui v0.22.0.

The spec's tests now close their browser contexts after each test. Before,
pages from earlier tests stayed open and kept the notebook's room on the
first server, which made the new test fail when run after the others.
