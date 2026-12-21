/**
 * The page of the Apple apps' hidden kernel web view (`kernel.html`):
 * in-app kernels — cdp-kernel's TypeScript kernel and Pyodide's Python kernel
 * (#292) — one per kernel the app's server starts, with Jupyter messages
 * carried by Swift (see `src/lib/kernel-relay.ts`). Nothing renders here, so
 * the native bridges this web view gets reach kernels only.
 *
 * When Swift registers ganymede-device's `device` handler on this web view,
 * each cdp-kernel gets its preload, which installs `globalThis.device` in the
 * cells' Worker, and reports `capabilities.device` in kernel_info_reply.
 */
import { startBrowserKernel, type BrowserKernel } from '@tlockney/cdp-kernel/browser';
import workerUrl from '@tlockney/cdp-kernel/browser/worker?worker&url';
import { findMessageHandler, webkitHost } from '@tlockney/ganymede-device/webkit';
import devicePreloadUrl from '@tlockney/ganymede-device/preload.js?url&no-inline';
import sqlPreloadUrl from 'virtual:sql-preload';
import {
  decodeMessage,
  encodeMessage,
  type FromKernel,
  HOST_HANDLER,
  messageHandler,
  type ToKernel,
} from './lib/kernel-relay';
import { noteKernelRequest } from './lib/duckdb-files';
import { kernelModules } from './lib/kernel-modules';
import { kernelTypescript } from './lib/kernel-typescript';
import { createWorkerTracker } from './lib/kernel-workers';
import {
  type HostIncomingChannel,
  type HostKernel,
  startPyodideHostKernel,
} from './lib/pyodide-host';
import { PYODIDE_KERNEL_NAME } from './lib/pyodide-kernel';

type StartOp = Extract<ToKernel, { op: 'start' }>;

interface RunningKernel {
  kernel: HostKernel;
  run: number;
  name: string;
  onShutdownRequest?: () => void;
}

/** The running kernels, by id, each with the run Swift gave its start. */
const kernels = new Map<string, RunningKernel>();
/**
 * Kernels the server asked to shut down. It knows they end, and stops
 * them, so their end isn't news (#394).
 */
const shutDown = new WeakSet<HostKernel>();

function post(message: FromKernel): void {
  messageHandler(HOST_HANDLER)?.postMessage(message);
}

/** The `device` options, or none outside an app that registered the handler. */
export function deviceOptions() {
  if (!findMessageHandler()) return {};
  return {
    preload: [new URL(devicePreloadUrl, location.href).href],
    host: webkitHost(),
    capabilities: { device: true },
  };
}

/** Whether `kernel` is still the one running under `id`. */
function current(id: string, kernel: HostKernel): boolean {
  return kernels.get(id)?.kernel === kernel;
}

/**
 * The run's parameters from a start's JSON text: an object, or none. The
 * server sends only objects; anything else runs with none.
 */
export function parseParams(text: string | undefined): { [name: string]: unknown } | undefined {
  if (!text) return undefined;
  try {
    const value: unknown = JSON.parse(text);
    return value && typeof value === 'object' && !Array.isArray(value)
      ? (value as { [name: string]: unknown })
      : undefined;
  } catch {
    return undefined;
  }
}

function startCdpHostKernel(
  id: string,
  params?: string,
): {
  kernel: HostKernel;
  onShutdownRequest: () => void;
} {
  const device = deviceOptions();
  const workers = createWorkerTracker();
  const browserKernel = startBrowserKernel({
    createWorker: workers.wrap(() => new Worker(workerUrl, { type: 'module' })),
    modules: kernelModules(),
    // Typed help from TypeScript 6, loaded on the first request (#668).
    typescript: workers.wrapTypescript(kernelTypescript()),
    // `ganymede://run` with parameters and Run Notebook with Parameters
    // start a kernel with them (ganymede-ui#303).
    params: parseParams(params),
    ...device,
    // Register files in the notebook's folder with DuckDB wasm (#678).
    preload: [new URL(sqlPreloadUrl, location.href).href, ...(device.preload ?? [])],
  });
  // Which `device` owner is this kernel, so Swift can tell the permission
  // ledger which notebook its calls come from (#383).
  if (device.host) post({ kernel: id, op: 'owner', owner: device.host.owner });

  const closed = browserKernel.closed.then(() => {
    workers.terminateAll();
    // Swift stops this kernel's sounds and closes its players. A restart
    // closes the kernel too, so this runs then as well, before the new
    // Worker's hello would do it (ganymede-device#37).
    device.host?.release();
  });

  const kernel: HostKernel = {
    send(channel, msg) {
      browserKernel.send(channel as Parameters<BrowserKernel['send']>[0], msg as never);
    },
    onMessage(listener) {
      return browserKernel.onMessage(listener);
    },
    stop() {
      workers.terminateAll();
      browserKernel.send('control', {
        header: {
          msg_id: crypto.randomUUID(),
          msg_type: 'shutdown_request',
          session: 'ganymede-app',
          username: '',
          date: new Date().toISOString(),
          version: '5.3',
        },
        parent_header: {},
        metadata: {},
        content: { restart: false },
      } as never);
    },
    closed,
  };
  return { kernel, onShutdownRequest: () => workers.stop() };
}

function start(m: StartOp): void {
  const id = m.kernel;
  const run = m.run;
  const name = m.name ?? 'cdp-browser';
  // A restart reuses the id: the server stopped the old run first, but
  // a start without one replaces it all the same.
  stop(id);

  let kernel: HostKernel;
  let onShutdownRequest: (() => void) | undefined;
  if (name === PYODIDE_KERNEL_NAME) {
    kernel = startPyodideHostKernel({
      id,
      location: m.location,
      params: m.params,
      allowPackageInstalls: m.allowPackageInstalls,
      contents: m.contents,
    });
  } else {
    const started = startCdpHostKernel(id, m.params);
    kernel = started.kernel;
    onShutdownRequest = started.onShutdownRequest;
  }

  kernels.set(id, { kernel, run, name, onShutdownRequest });
  kernel.onMessage((channel, msg) => {
    if (!current(id, kernel)) return;
    post({ kernel: id, run, op: 'message', channel, json: JSON.stringify(encodeMessage(msg)) });
  });
  void kernel.closed.then(() => {
    if (!current(id, kernel) || shutDown.has(kernel)) return;
    kernels.delete(id);
    // It ended without the server asking: the server hears it died.
    post({ kernel: id, run, op: 'closed' });
  });
}

/**
 * The server stopped kernel `id`, after asking it to shut down: nothing it
 * sends from now on goes anywhere. A kernel still running is asked to end and
 * its Workers are terminated.
 */
function stop(id: string): void {
  const running = kernels.get(id);
  if (!running) return;
  kernels.delete(id);
  running.kernel.stop();
}

/** Called by Swift with each start, message and stop from the server. */
export function deliver(m: ToKernel): void {
  if (m.op === 'start') {
    start(m);
  } else if (m.op === 'stop') {
    stop(m.kernel);
  } else if (m.op === 'send' && m.channel !== 'iopub') {
    const running = kernels.get(m.kernel);
    if (!running) return;
    const msg = decodeMessage(JSON.parse(m.json)) as { header?: { msg_type?: string } };
    // On either channel: the kernel ends once it answers, which is asked
    // for, not a crash.
    if (msg.header?.msg_type === 'shutdown_request') {
      shutDown.add(running.kernel);
      running.onShutdownRequest?.();
    }
    // A cdp-kernel cell that may run SQL fetches DuckDB's files for later kernels (#794).
    if (running.name !== PYODIDE_KERNEL_NAME) {
      noteKernelRequest(msg);
    }
    running.kernel.send(m.channel as HostIncomingChannel, msg);
  }
}

(window as { ganymedeKernelHost?: { deliver: typeof deliver } }).ganymedeKernelHost = { deliver };
// No service worker controls this page (the app's kernel web view has its
// own data store, #557), so it is ready at once.
post({ op: 'ready' });
