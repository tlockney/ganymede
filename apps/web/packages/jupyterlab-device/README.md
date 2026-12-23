# The JupyterLab extension for `device`

> [!NOTE]
> It isn't published to npm or PyPI: build it from a checkout of
> ganymede-ui's `main`, as below.

A JupyterLab 4 extension that answers `connectDevice(jupyter.comm)`
from cdp-kernel cells (the device package's remote transport,
[docs/protocol.md](../device/docs/protocol.md), "Over a Jupyter comm")
the way ganymede-ui's notebook page does in a browser: with web APIs,
behind a click-through prompt for the calls a browser allows only after
a click, and with JupyterLab dialogs for `device.ui.*`
([#1221](https://github.com/tlockney/ganymede-ui/issues/1221)).

Import `connectDevice` as [docs/device.md](../../docs/device.md#from-a-server-kernel)
says (from a URL on Deno; from a checkout's `packages/device/dist/remote.js`
on Node until the package is published):

```ts
import { connectDevice } from 'https://raw.githubusercontent.com/tlockney/ganymede/main/apps/web/packages/device/src/comm.ts';
const device = await connectDevice(jupyter.comm);
await device.clipboard.writeText('from JupyterLab'); // JupyterLab asks: "Copy to clipboard"
await device.ui.confirm('Go on?');
```

- It answers only the methods marked "yes" or "after a click" in the
  Browser column of [docs/device.md](../../docs/device.md#methods), the
  remote subset that needs no permission.
- Each notebook answers only a kernel's announce from a cell it ran.
  Another JupyterLab tab on the same kernel, another client, or a run
  through the REST API gets no answer from it, and a console's cells
  get none either. The link it opens is the kernel's, though: later
  cells reuse it, whoever runs them, so a cell another tab runs on
  that kernel afterwards shows its prompt in this tab (as in the app;
  docs/protocol.md).
- Every prompt and dialog names the notebook that asks, and comes down
  when the call is cancelled (`{ signal: jupyter.signal }` and an
  interrupt).
- Without it, JupyterLab closes the kernel's announce and every call
  fails `unavailable`.

## Install

It needs JupyterLab 4.6 or later and cdp-kernel 0.8.0 or later. It is
tested with JupyterLab served by `ganymede serve`.

Build it from a checkout of [Ganymede](https://github.com/tlockney/ganymede)
(Node 22.18 or later; no Python):

```sh
cd apps/web
npm ci                     # builds packages/device, which it bundles
cd packages/jupyterlab-device
npm ci
npm run build              # writes labextension/
```

Then copy `labextension/` into a `labextensions` folder that the server
searches, as `@tlockney/jupyterlab-ganymede-device`:

- **Ganymede.** `ganymede info` prints its `labextensions dir`
  (`~/.local/share/ganymede/labextensions` on Linux), which `ganymede
serve` always searches:

  ```sh
  dir="$HOME/.local/share/ganymede/labextensions/@tlockney"
  mkdir -p "$dir" && cp -R labextension "$dir/jupyterlab-ganymede-device"
  ```

  Or leave it where it is and start the server with
  `--labextensions-path`, pointing at a folder that holds it as
  `@tlockney/jupyterlab-ganymede-device`.

- **Jupyter Server.** Copy it to
  `$(jupyter --data-dir)/labextensions/@tlockney/jupyterlab-ganymede-device`.

Reload JupyterLab; the Extension Manager lists it. To remove it, delete
that folder.

## Layout

- `src/index.ts`: the plugin. For each notebook it answers the
  notebook's kernel with `answerDevice` and `browserForward` from
  `@tlockney/ganymede-device`.
- `src/attach.ts`: follows a notebook's kernel as it changes, once for
  all of the notebook's views (File > New View for Notebook), which
  share one kernel connection.
- `src/dialogs.ts`: the click-through prompt and the `ui.*` dialogs,
  drawn with JupyterLab's `Dialog`. The prompt runs the call inside the
  click (or Enter) that accepts it, so the browser's user activation
  covers it.

## Tests

`npm run check` type-checks, `npm test` runs the unit tests, and
`npm run e2e` runs the Playwright tests in Chromium and WebKit
(`e2e/`). Those start two `ganymede serve`s, one whose JupyterLab loads
the built extension and one whose doesn't, with their own empty data
and config dirs, and need:

- `npm run build` first;
- `ganymede` on `PATH` (or `GANYMEDE_BIN`) with JupyterLab installed
  (`ganymede lab install`); the newest installed one is used, or set
  `E2E_LAB_STATIC_DIR` to a JupyterLab's `static` dir;
- cdp-kernel's `cdp-node` kernelspec (`npm install -g
@tlockney/cdp-kernel && cdp-kernel install --runtime node`);
- the browsers (`npx playwright install chromium webkit`).

CI's `web-jupyterlab` job (`.github/workflows/apps.yml`) runs all of them
when this package, the device package's sources or CI change
(`scripts/apps-ci-changes.sh`).
