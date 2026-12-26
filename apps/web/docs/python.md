# Python (Pyodide)

The Mac, iPad and iPhone apps and the browser web app run Python
without a server or a Python install, through
[Pyodide](https://pyodide.org): CPython compiled to WebAssembly,
running in a Web Worker. The kernel is
[`@jupyterlite/pyodide-kernel`](https://github.com/jupyterlite/pyodide-kernel),
with IPython on top, so cells behave much like they do in ipykernel.
Today that is Python 3.14 on Pyodide 314.

This page covers using it: packages, magic commands, files, and what
doesn't work in a browser sandbox. How it's built is in
[Architecture](architecture.md).

## Where it runs

| Where                                      | Kernel name in the picker    |
| ------------------------------------------ | ---------------------------- |
| Mac app                                    | **Python (Pyodide, in app)** |
| iPad and iPhone apps                       | **Python (Pyodide, in app)** |
| Browser, **This browser** (no server)      | **Python (Pyodide)**         |
| Browser, Ganymede with kernels in the page | **Python (Pyodide)**         |

Its kernelspec name is `python` everywhere. A notebook saved with it
opens on it again on any of these.

On a Mac that has a real Python kernel installed (an ipykernel
registered as `python3`; see
[Other kernels](https://ganymede-server.com/docs/kernels)), `python3`
stays the default for new Python notebooks, and Pyodide is the one you
pick by name. A notebook that names `python3` on a device without one,
such as an iPad, asks which kernel to use and offers **Python (Pyodide,
in app)**; it doesn't switch on its own.

The first start loads the runtime and takes a few seconds (the status
shows **Starting**). Later starts are faster, since the files are
cached.

## Packages

### Bundled packages

These come with the app and work offline:

- `numpy`, `pandas`, `matplotlib` and `ipywidgets`
- what they need, such as `pillow`, `python-dateutil`, `pytz`,
  `contourpy`, `kiwisolver`, `fonttools` and `pyparsing`
- the kernel's own: `ipython`, `jedi`, `micropip`, `comm`, `traitlets`
- Python's standard library, including `sqlite3`, `json`, `csv`,
  `decimal` and `asyncio`

A bundled package loads the first time a cell imports it:

```python
import pandas as pd
```

Starting Python and importing bundled packages never makes a request to
PyPI or a CDN.

> [!TIP]
> A bundled package loads only when Python can parse the cell that
> imports it. Any line it can't parse, such as a magic other than
> `%pip`, a `!` command or a `?` help line, stops the cell's bundled
> imports: `%time import pandas`, or `%matplotlib inline` above
> `import matplotlib`, fails with `ModuleNotFoundError`. Import the
> package in a cell of plain Python first. A `%pip install` line is
> fine.

### Installing other packages

Install anything else from a cell, with `%pip install` or `micropip`:

```python
%pip install scipy
```

```python
import micropip
await micropip.install("snowballstemmer")
```

`%pip install` takes several names, `-r requirements.txt` (a path from
the notebook's folder; put any names before `-r`, since names after it
are read as more files), `--no-deps`, `--pre` and `--force-reinstall`.
Other `pip` commands (`list`, `uninstall`, `show`, `freeze`) do
nothing. `%pip install --help` lists what's supported. To see what's
installed, run `import micropip; micropip.list()`.

Packages come from two places, tried in this order:

1. **Pyodide's own builds** of about 260 packages, many with compiled code,
   such as `scipy`, `scikit-learn`, `statsmodels`, `pyarrow`,
   `shapely` and `lxml`, from Pyodide's package index on jsDelivr.
   [Packages built in Pyodide](https://pyodide.org/en/stable/usage/packages-in-pyodide.html)
   lists them.
2. **PyPI**, for any package that ships a pure-Python wheel
   (`py3-none-any`), or a wheel built for this Pyodide
   (`pyemscripten_2026_0`).

A package with compiled code that neither has, such as `torch` or
`psutil`, can't be installed; the error says no pure-Python wheel was
found. A package that isn't bundled has to be installed before it can be
imported, even if Pyodide builds it.

An install lasts until the kernel restarts. Put the `%pip install` line
at the top of the notebook, so **Restart & Run All** installs it again.
After the first download, the browser's cache usually serves it.

### Turning off internet installs

The setting **Install Python packages from the internet** decides
whether `%pip` and `micropip` may download anything. It's on by
default:

- **Mac:** Settings › Kernels › Python (Pyodide)
- **iPad and iPhone:** Settings › Python (Pyodide)
- **Browser:** Settings › Python (Pyodide)

With it off, Python never goes to the internet for packages: bundled
packages still work, and an install of anything else fails with an
error naming the setting. A change applies when a Python kernel starts
or restarts, not to one already running.

## Magic commands

IPython's magics work, except those that start a process:

| Works                                                          | Doesn't                                   |
| -------------------------------------------------------------- | ----------------------------------------- |
| `%time`, `%%time`, `%timeit`                                   | `!ls` and any other `!` command           |
| `%who`, `%whos`, `%env`, `%pwd`, `%cd`                         | `%ls`, `%%bash`, `%%sh`, `%sx`, `%system` |
| `%%writefile`, `%run`                                          | `%pip` other than `install` (see above)   |
| `%%capture`, `%%html`, `%%javascript`, `%%markdown`, `%config` |                                           |
| `%load_ext`, `%autoreload`, `%lsmagic`                         |                                           |
| `?` and `??` help (`len?`)                                     |                                           |

The `!` commands, `%ls`, `%sx` and `%system` fail with
`OSError: Not available`, and `%%bash` with
`RuntimeError: can't start new thread`. `%%sh` can leave the cell
running; restart the kernel if it does. `%matplotlib inline` is
unnecessary, since plots show inline already; if you use it,
import `matplotlib` in an earlier cell (see the tip under
[Bundled packages](#bundled-packages)).

Top-level `await` works in any cell.

## Files

Python starts in the notebook's folder (in a browser, only when the
condition below holds). `open()`, `pandas.read_csv("data.csv")`,
`%%writefile` and the rest read and write files there, and they show up
in the file list. How far Python can reach from there depends on where
it runs:

- **Mac app:** `/drive` is the notebook's folder on disk. Python can
  reach that folder and the folders inside it, nothing else.
- **iPad and iPhone apps:** the same, for the notebook's folder in the
  app's Documents or in a folder you added.
- **Browser, This browser:** `/drive` is all of the browser's storage,
  and Python starts in the notebook's folder inside it, so it can reach
  other folders there too.
- **Browser, Ganymede with kernels in the page:** `/drive` is the whole
  folder the Ganymede server serves. Python can read and write anything
  in it, as a kernel on that server could.

In a browser, file access and `input()` need the page to be
cross-origin isolated with `SharedArrayBuffer` available (see
[Interrupt and restart](#interrupt-and-restart)) or its service worker to
be running. An isolated page without `SharedArrayBuffer` needs the service
worker, like a page that isn't isolated. Without either, `/drive` isn't
mounted, Python doesn't start in the notebook's folder, and files it
writes stay in memory.

Paths outside `/drive`, such as `/tmp`, are in memory and are gone when
the kernel restarts.

## Output

- **Plots:** `matplotlib` draws inline, at the end of the cell or at
  `plt.show()`.
- **Tables and HTML:** a `DataFrame` as the last expression renders as a
  table; `IPython.display` handles HTML, Markdown, images and JSON.
- **Charts:** Vega-Lite and Vega outputs draw as charts, offline and in the
  app's light or dark theme: `application/vnd.vegalite.v5+json`,
  `application/vnd.vegalite.v6+json`, `application/vnd.vega.v5+json` and
  `application/vnd.vega.v6+json`, as Altair emits them. A spec that loads
  data from a URL fetches it only when the notebook is trusted. Altair isn't
  in the in-app Python's packages yet, so use it on a server kernel.

- **Widgets:** `ipywidgets` controls render, and changes flow both ways
  between the control and Python.
- **Input:** `input()` and `getpass()` show a prompt under the cell.
- **Variables:** the Variables inspector lists the kernel's variables,
  with previews of DataFrames, HTML and images.

## Notebooks as programs

In the Mac, iPad and iPhone apps, when a run passes parameters, the
kernel sets `GANYMEDE_PARAMS` in `os.environ`, as any kernel does. Read
it and publish named results the same way as in other Python kernels;
[Getting started](https://ganymede-server.com/docs/getting-started#parameters-and-named-results)
shows how. The browser web app doesn't offer runs with parameters.

The [device API](device.md) (`device`) is for TypeScript cells only.

## While a cell is awaiting

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release, where the in-app Python has no kernel subshells:
> what the page or server sends waits for the cell to end.

Python runs one cell at a time, on one event loop. While a cell waits at
an `await`, the loop is free, and comm messages reach it: a widget's
callback runs, and a reply the cell is waiting for arrives. The next cell
still waits its turn. `time.sleep` and `run_sync` free the loop too, in a
browser with WebAssembly stack switching (JSPI). A cell that computes
without waiting blocks everything until it ends.

```python
import asyncio, ipywidgets
from IPython.display import display

clicked = asyncio.get_running_loop().create_future()
button = ipywidgets.Button(description="Continue")
button.on_click(lambda _: clicked.set_result(True))
display(button)
await clicked
```

This is also what the server's
[host API](https://ganymede-server.com/docs/host-api) needs, so in-app
Python run by a Ganymede server (as in the Mac, iPad and iPhone apps) can
call it. Python has no `host` client yet: open a comm to
`ganymede.host.v1` with the `comm` package and send the
[messages](https://ganymede-server.com/docs/host-api#transport-a-comm-the-server-opens)
yourself. A comm opened by the first cell run as the kernel starts can be
closed with `{"error": "taken"}`; open it again.

## Interrupt and restart

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release, where Interrupt can't stop an `await` until it
> finishes, and interrupting `time.sleep` can leave the cell running.

**Interrupt** stops the running cell with `KeyboardInterrupt` and keeps
your variables, whether the cell is computing, at an `await` or in
`time.sleep`. That needs cross-origin isolation with `SharedArrayBuffer`
available:

- In the apps, it always works.
- In a browser, it works when the page is served with
  `Cross-Origin-Opener-Policy: same-origin` and
  `Cross-Origin-Embedder-Policy: require-corp` (`npm run dev`,
  `npm run preview`, or `ganymede serve` with those headers set for the
  page's paths under `[static_headers."/path"]` in `ganymede.toml`; see
  [Static headers](https://ganymede-server.com/docs/reference#static-headers)).
  Without them, or on an isolated page where the browser has no
  `SharedArrayBuffer`, Interrupt restarts the kernel instead, and a notice
  says the variables are gone.

**Restart** clears variables and installed packages, as in any kernel.

## Limits

Python here runs in a browser sandbox, so some things aren't there:

- **No threads or processes.** `threading.Thread.start()` raises
  `RuntimeError: can't start new thread`; `subprocess` raises
  `OSError`; a `multiprocessing` pool fails with
  `ModuleNotFoundError: No module named '_multiprocessing'`. Libraries
  that use a thread pool internally may run single-threaded or fail.
- **No direct sockets.** `urllib.request` and other socket-based
  clients fail, over `http` or `https`. Fetch over HTTP with
  `pyodide.http.pyfetch`, which goes through the browser and follows its
  rules, including CORS:

  ```python
  from pyodide.http import pyfetch
  r = await pyfetch("https://api.github.com/repos/pyodide/pyodide")
  data = await r.json()
  ```

- **Memory.** Python's memory is what the browser gives a web page,
  and the iPad and iPhone give an app's web view much less than a Mac.
  Large DataFrames can end the kernel there. If the system ends it, the
  app restarts it and the notebook shows a notice with **Restart & Run
  All**.
- **Speed.** Pure Python runs slower than native CPython. `numpy` and
  `pandas` operations run compiled code and come much closer.
- **Packages:** only those described under [Packages](#packages).

For anything these rule out, use a Python kernel on a server: on a Mac,
install ipykernel
([Other kernels](https://ganymede-server.com/docs/kernels)); on an iPad
or iPhone, connect to a Mac or another server as a remote
([Connected machines](apps-machines.md)).
