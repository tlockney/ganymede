# The device package

> [!NOTE]
> This package was tlockney/ganymede-device until it moved here,
> history and all (ganymede-ui#560). Bare issue and PR numbers (`#40`)
> in its code and docs are ganymede-device's; newer ones say
> `ganymede-ui#N`.

The `device` API: native features for TypeScript notebooks in the Ganymede
Mac and iPad apps, in the spirit of [Juno's `juno`
module](https://juno.sh/docs/python/juno/). A cell calls
`await device.clipboard.readText()` and the app answers from Swift.

> [!IMPORTANT]
> **macOS and iOS only, for now.** The native side is the Swift
> `DeviceBridge` in Ganymede's Mac, iPad and iPhone apps (macOS 26 and
> iOS 26). There is no host for Windows, Linux or Android. A notebook
> page in any browser can answer a few methods that need no permission
> with web APIs (the browser fallback); everything else needs one of
> the apps.

```ts
/// <reference types="@tlockney/ganymede-device/globals" />
if (device?.has("clipboard.readText")) {
  const text = await device.clipboard.readText();
}
```

Every method, with its arguments, return value, errors, where it works
and an example, is in [docs/reference.md](docs/reference.md). The design,
scope and phases are in [docs/plan.md](docs/plan.md); the wire format
and the Swift side's contract in [docs/protocol.md](docs/protocol.md).

## Status

Phases 0, 1, 2 and 3 (except shared `device.secrets`, redesigned in
[docs/secrets.md](docs/secrets.md)), Phase R (remote comm + browser
fallback, including modal `ui.*` dialogs), and the
Phase 4 bridge (`hostFunctionTransport`, headless runs, `device.input` /
`device.output`, `device.widget.update`) are built on both sides. The
TypeScript side runs in cdp-kernel's browser Worker through its `preload`
and `host` options
([tlockney/cdp-kernel#384](https://github.com/tlockney/cdp-kernel/issues/384))
and in embedded JavaScriptCore contexts via `hostFunctionTransport`, and
is tested end to end in headless Chromium against a fake Swift bridge. The
Swift `DeviceBridge` answers the same methods; the Mac, iPad and iPhone
apps in this repository (`apple/`) register it on their hidden kernel web
view (and on the experimental Share Sheet, Shortcuts script runner, and
widget extensions).

cdp-kernel running in the app's kernel web view gets `device` as a
global. A kernel elsewhere, such as cdp-kernel on Node behind Ganymede,
gets the remote subset (the methods that need no permission) with
`connectDevice(jupyter.comm)`, answered by the notebook page in the app
(docs/protocol.md, "Over a Jupyter comm"; ganymede-ui#378, and opt-in for
connected-machine windows in ganymede-ui#880). A notebook page in a
browser can answer the same calls with web APIs and modal dialogs
(`/browser`), as ganymede-ui's does outside the app (ganymede-ui#384,
`#568`), and so can JupyterLab with the extension in
`packages/jupyterlab-device` ([In JupyterLab](#in-jupyterlab)).
Publishing the package separately is deferred (ganymede-ui#567).

## Layout

- `src/device.ts`: the `device` object over a `DeviceTransport`.
- `src/preload.ts`: the Worker preload module that installs
  `globalThis.device` when the host answers `hello`.
- `src/webkit.ts`: the page's `host` handler, forwarding to
  `webkit.messageHandlers.device`.
- `src/comm.ts` (`/remote`): `connectDevice(jupyter.comm)`, the kernel
  side of the remote transport over Jupyter comms, for kernels that
  aren't in the app (docs/protocol.md, "Over a Jupyter comm").
- `src/frontend.ts` (`/frontend`): `answerDevice(kernel)`, the app's
  side of that transport, which the notebook page runs for each kernel
  connection and which forwards to the bridge's `deviceRemote` handler.
- `src/browser.ts` (`/browser`): `browserForward({ click, dialog })`, the
  browser fallback: answers those calls with web APIs, running each that
  needs user activation, or would save a file, from a click on a prompt
  the page shows, and rendering `ui.*` dialogs through `dialog`.
- `src/prompt.ts` (exported from `/browser`): the text and date-input
  helpers for a page that draws those prompts and dialogs, shared by
  ganymede-ui's page and the JupyterLab extension.
- `src/support.ts`: which methods work on-device, remotely and in a
  browser, today and planned; the source for docs and tests.
  `npm run support-table` prints it as the Markdown that the repository's
  `docs/device.md` embeds.
- `src/globals.ts`: ambient types for cells.
- `scripts/reference.ts`: generates `docs/reference.md` from the doc
  comments in `src/device.ts` and the rows in `src/support.ts`. After
  changing either, run `node scripts/reference.ts --write`;
  `test/reference.test.ts` fails while the page is out of date, a
  method lacks a summary, `@param` or `@example`, or an example doesn't
  type-check.
- `Package.swift`, `swift/Sources/DeviceBridge/`: the Swift side, a
  `WKScriptMessageHandlerWithReply` named `device`, and a second one,
  `deviceRemote`, limited to the remote subset (`Remote.swift`).

## Using it in a page

```js
import { startBrowserKernel } from "@tlockney/cdp-kernel/browser";
import workerUrl from "@tlockney/cdp-kernel/browser/worker?worker&url";
import { webkitHost } from "@tlockney/ganymede-device/webkit";
import preloadUrl from "@tlockney/ganymede-device/preload.js?url";

startBrowserKernel({
  createWorker: () => new Worker(workerUrl, { type: "module" }),
  preload: [preloadUrl],
  host: webkitHost(),
  // kernel_info_reply's `capabilities`, so a UI knows this kernel can
  // reach the app. Which methods it has comes from `device.has()`.
  capabilities: { device: true },
});
```

Set these options only when `findMessageHandler()` (from
`@tlockney/ganymede-device/webkit`) finds the app's handler, as
ganymede-ui's kernel page does. If the handler is there but `hello`
fails, the kernel starts without `device` and prints one line on stderr
saying why.

## Installing

The package isn't published yet (ganymede-ui#567). In this
repository it is an npm workspace, `@tlockney/ganymede-device`, and
`npm ci` at the root runs its `prepare` script, which builds `dist/`.

Every export resolves to built JavaScript in `dist/` with a `.d.ts`
beside it, so consumers need no TypeScript loader. `npm run build`
builds the same files locally.

## In JupyterLab

> [!NOTE]
> **Unreleased.** Available only from a build of `main` (HEAD), not in
> the latest release.

`packages/jupyterlab-device` in this repository is a JupyterLab 4.6
extension that answers `connectDevice(jupyter.comm)` with
`answerDevice` and `browserForward`, drawing the prompts and `ui.*`
dialogs with JupyterLab's own dialogs (ganymede-ui#1221). It isn't
published; build it and copy it into a `labextensions` folder:

```sh
npm ci                                   # at the root: builds this package
cd packages/jupyterlab-device
npm ci && npm run build                  # writes labextension/
dir="$HOME/.local/share/ganymede/labextensions/@tlockney"   # Ganymede on Linux; `ganymede info` prints it
mkdir -p "$dir" && cp -R labextension "$dir/jupyterlab-ganymede-device"
```

For Jupyter Server, copy it to `$(jupyter --data-dir)/labextensions/`
instead. Its README has the details and its tests.

## Using it in an app

The apps take `Package.swift` here as a local Swift package
(`apple/project.yml`). Register the bridge on the
web view that runs kernels, never on one that renders notebook outputs:

```swift
import DeviceBridge

DeviceBridge().register(in: kernelWebView.configuration.userContentController)
```

## Development

From this directory, after `npm ci` at the repository root:

```sh
npm run check   # type check
npm test        # unit tests; the browser test skips without CDPK_DIR
# The browser test, as CI runs it, against cdp-kernel v0.9.0:
git clone --branch v0.9.0 https://github.com/tlockney/cdp-kernel ../cdp-kernel
(cd ../cdp-kernel && npm ci)
npx playwright install --with-deps chromium
CDPK_DIR=../cdp-kernel node --test test/browser.test.ts
swift test      # the Swift bridge; macOS only
```

In CI (the repository's `.github/workflows/apps.yml`), the `web-device` job
runs the type check, unit tests, build and browser test, and
`apple-device-swift` runs `swift test` and an iOS build. The root
`scripts/apps-ci-changes.sh` runs them only for changes they can affect;
docs need neither (except the generated `docs/reference.md`, which the
`web-device` job checks). A change to `src/` also runs the app jobs, since
the apps bundle it, and the `web-jupyterlab` job, since the JupyterLab
extension bundles it.

## Next

The plan's "Where things stand" has the list, and
[ganymede-ui#566](https://github.com/tlockney/ganymede-ui/issues/566) tracks it.
