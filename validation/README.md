# Validation against real clients

Scripts that drive real Jupyter clients against a running server. They
need a kernel and a browser. CI's `workstation` job runs `login.mjs`,
`trust.mjs`, `widgets.mjs`, `jupyterlab.mjs`, and `nb-cli.sh` on
cdp-kernel, and `page-zoom.mjs` (no kernel or server), through
[`../scripts/test-workstation.sh`](../scripts/test-workstation.sh); the
rest, and the python3 runs, are by hand. Results and what broke are recorded in
the [development log](../docs/notes.md), one file per entry in
[`../docs/notes/`](../docs/notes/).

```
npm install
# JupyterLab 4 in headless Chromium. Serve it first: `ganymede lab
# install`, then `ganymede serve --root-dir <scratch dir> --token tok`, or another bundle with
#   ganymede serve --root-dir <scratch dir> \
#     --static-dir <prefix>/share/jupyter/lab/static \
#     --labextensions-path <prefix>/share/jupyter/labextensions --token tok
node jupyterlab.mjs http://127.0.0.1:8888 tok <kernel> out/lab.json
# The URL `ganymede lab` printed logs in: lands on /lab with the cookie.
node login.mjs 'http://127.0.0.1:8888/lab?token=tok' cdp-node out/login.png
# A cdp-kernel widget (anywidget) rendering in JupyterLab, clicked, and
# read back from the kernel. Needs `ganymede lab install`'s extensions.
# RELOAD=1 also saves, reopens, and checks the widget renders again.
RELOAD=1 node widgets.mjs http://127.0.0.1:8888 tok cdp-node out/widgets.json
# Notebook trust: HTML and JavaScript outputs run again when a saved
# notebook is reopened, and not in a copy no client vouched for.
WS_TOKEN=1 node trust.mjs http://127.0.0.1:8888 tok python3 out/trust.json
# The VS Code Jupyter extension's remote-server flow, replayed with the
# same @jupyterlab/services settings, Request, and WebSocket overrides.
CODE='print(6*7)' STDIN_CODE='print(input())' SLEEP_CODE='import time; time.sleep(30)' \
  node vscode.cjs 'http://127.0.0.1:8888/?token=tok' <kernel>
# Image zoom in a page `ganymede nb publish` wrote, opened from file://
# (no server). CHROMIUM=<binary> uses another Chromium.
node page-zoom.mjs ganymede out/page-zoom
```

`lsp.mjs` opens a `.ts` file and a Python notebook in JupyterLab with
`jupyterlab-lsp` and waits for a diagnostic from
typescript-language-server and pyright. CI's `lsp` job runs it through
[`../scripts/test-lsp.sh`](../scripts/test-lsp.sh), on `ganymede serve`
and on `jupyter lab` with jupyter-lsp as the oracle:

```
scripts/test-lsp.sh target/release/ganymede
```

`nb-cli.sh` runs [nb-cli](https://github.com/jupyter-ai-contrib/nb-cli),
the notebook CLI for agents, against a server it starts itself: remote
mode (`nb connect --server --token`, then create, edit, execute, search,
clear) and gateway mode (`nb execute --gateway`). It needs `nb` (`cargo
install nb-cli`, or set `NB`) and Node, not npm:

```
validation/nb-cli.sh target/release/ganymede cdp-node
KERNELSPEC_ROOT=<dir holding kernels/> validation/nb-cli.sh target/release/ganymede python3
```

`jupyterlab.mjs` writes every request the page made to the output JSON,
with a screenshot next to it. It opens the page with `?token=` and relies
on the login cookie for websockets, as a browser does. After the cell it
ran in the page is saved, it has the server run that cell while the page
is open, saves again, and fails unless the run's
`metadata.ganymede.ran_source_hash` is still in the file: a client that
receives a server run's outputs, and writes them back, did not run the
cell (#958). The `CODE`, `EXPECT`, `STDIN_CODE`, and `SLEEP_CODE`
defaults are Python; set them for other kernels.
