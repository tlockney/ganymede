## 2026-12-07, Python (Pyodide) user docs (#1262)

Added [`docs/python.md`](../python.md), a user page for the Pyodide
Python kernel shipped in v0.20.0: where it runs and its picker names,
bundled packages, `%pip install` and `micropip` (Pyodide's index, then
PyPI), the **Install Python packages from the internet** setting on each
platform, magic commands, files under `/drive`, output, parameters,
interrupt, and limits. `docs/apps.md` and the README link to it.

Facts came from the code (`src/lib/pyodide-kernel.ts`,
`scripts/pyodide-assets.ts`, the `pyodide_kernel` and `piplite` wheels)
and from running cells against the production build in Chromium, with
the setting on and off. Findings worth knowing:

- A bundled package loads on `import` only in a cell Pyodide can parse
  as Python: `pyodide_kernel` scans imports before IPython transforms
  magics, so `%time import pandas`, or `%matplotlib inline` above an
  import, raises `ModuleNotFoundError`. `%pip` lines are transformed
  first, so they don't block it.
- `%pip` supports only `install` (and `--help`); `list`, `uninstall`,
  `show` and `freeze` print nothing and do nothing.
- `%%sh` leaves the kernel busy; `%%bash` raises "can't start new
  thread"; `!`, `%ls`, `%sx` and `%system` raise
  `OSError: Not available`.
- piplite 0.8.7's `%pip install -c constraints.txt` raises
  `KeyError: 'constraints'` (its CLI never creates the key), so the page
  leaves `-c` out.

The page's sidebar slot and a link from Ganymede's "Other kernels" page
are tlockney/ganymede#1095.
