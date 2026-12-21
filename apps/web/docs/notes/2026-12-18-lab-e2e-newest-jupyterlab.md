## 2026-12-18, JupyterLab extension e2e takes the newest JupyterLab (#1501)

The extension e2e's global setup took the last of `ganymede info --json`'s
`lab_versions` as the newest JupyterLab, but Ganymede lists them newest
first, so with two installed a local run tested the oldest one. That hid the
JupyterLab 4.7 break (#1500) once 4.6.7 was also installed. It now picks the
highest version itself (`e2e/lab-version.ts`, release numbers compared as
numbers, a release newer than its pre-releases), so the list's order no
longer matters. CI installs one JupyterLab and wasn't affected.
