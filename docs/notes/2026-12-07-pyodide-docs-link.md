## 2026-12-07, link ganymede-ui's Python (Pyodide) page (#1095)

ganymede-ui added `docs/python.md` (ganymede-ui#1262), a user page for
its Pyodide Python kernel. `levels.ts` now places it in "Use the apps"
as "Python in the apps (Pyodide)", after the apps page, instead of the
catch-all "ganymede-ui" group. "Other kernels" points to it before the
ipykernel steps, as the option with nothing to install, and the app
page links it from its table, the iPad and iPhone section and "With no
server". `levels.test.mjs` checks the placement.
