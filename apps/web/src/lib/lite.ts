import {
  ContentsManager,
  Event,
  KernelManager,
  KernelMessage,
  KernelSpecManager,
  ServerConnection,
  ServiceManager,
  SessionManager,
  UserManager,
} from '@jupyterlab/services';
import {
  BrowserStorageDrive,
  KernelSpecs,
  LiteKernelClient,
  LiteKernelSpecClient,
  LiteSessionClient,
} from '@jupyterlite/services';
import { deserialize } from '@jupyterlab/services/lib/kernel/serialize';
import { supportedKernelWebSocketProtocols } from '@jupyterlab/services/lib/kernel/messages';
import { JavaScriptKernel } from '@jupyterlite/javascript-kernel';
import { Signal, Stream } from '@lumino/signaling';
import localforage from 'localforage';
import { WebSocket } from 'mock-socket';
import { CDP_KERNEL_SPEC, CdpBrowserKernel } from './cdp-kernel';
import { ServiceWorkerBridge } from './lite-sw';
import {
  canInterruptInPlace,
  createPyodideKernel,
  GanymedePyodideKernel,
  PYODIDE_KERNEL_SPEC,
  wrapDriveContents,
} from './pyodide-kernel';
import { skipsKernelQueue } from './pyodide-subshells';
import { loadPyodideSettings } from './pyodide-settings';
import { UNISOLATED_INTERRUPT_REASON } from './state-reset';

/**
 * JupyterLite's in-page server, assembled by hand.
 *
 * JupyterLite builds this from its `@jupyterlite/services-extension`
 * plugins inside a Lumino application. The app has no plugin system, so the
 * same pieces are wired here directly: kernels, sessions and kernel specs
 * answered in the page, kernel websockets faked with mock-socket, and
 * notebooks stored in IndexedDB through localforage. Everything else the
 * `ServiceManager` holds (terminals, settings, nbconvert, …) is the stock
 * client, which nothing here calls.
 *
 * Kernels are JupyterLite kernel factories. A Worker cdp-kernel is one more
 * `kernelSpecs.register(...)` call next to the JavaScript one.
 */
export async function createLiteServices(
  options: {
    /** Where notebooks live; IndexedDB in this browser when left out. */
    contents?: ContentsManager;
  } = {},
): Promise<ServiceManager.IManager> {
  const parts = await createLiteParts(options);
  const { serverSettings, contents, kernelClient, sessionClient, kernelSpecClient } = parts;
  const kernels = new KernelManager({
    kernelAPIClient: kernelClient,
    kernelSpecAPIClient: kernelSpecClient,
    serverSettings,
  });
  const sessions = new SessionManager({
    kernelManager: kernels,
    serverSettings,
    sessionAPIClient: sessionClient,
  });
  const kernelspecs = new KernelSpecManager({
    kernelSpecAPIClient: kernelSpecClient,
    serverSettings,
  });
  const services = new LiteServiceManager(parts, {
    serverSettings,
    contents,
    kernels,
    sessions,
    kernelspecs,
    events: new LocalEvents(serverSettings),
    user: new LocalUser({ serverSettings }),
  });
  await services.ready;
  return services;
}

/**
 * The in-page server's API clients, without managers of their own, for a
 * backend that combines them with a real server's (`mixed.ts`).
 */
export type LiteParts = {
  /** The fake server's settings: this page's origin, mock-socket websockets. */
  serverSettings: ServerConnection.ISettings;
  contents: ContentsManager;
  kernelClient: LiteKernelClient;
  sessionClient: LiteSessionClient;
  kernelSpecClient: LiteKernelSpecClient;
  /** Whether `id` is one of this page's running kernels. */
  hasKernel(id: string): boolean;
  /** Shuts this page's kernels down and stops the relay (see LiteServiceManager). */
  dispose(): void;
};

export async function createLiteParts(
  options: { contents?: ContentsManager } = {},
): Promise<LiteParts> {
  // The fake server answers at this page's origin. LiteKernelClient computes
  // its websocket base from PageConfig (this origin, since nothing sets it),
  // so the settings must agree with that.
  const base = window.location.origin + '/';
  const serverSettings = ServerConnection.makeSettings({
    baseUrl: base,
    wsUrl: base.replace(/^http/, 'ws'),
    WebSocket: WebSocket as unknown as typeof globalThis.WebSocket,
  });

  const contents = options.contents ?? (await browserContents(serverSettings));
  const driveContents = options.contents ? wrapDriveContents(options.contents) : contents;

  const kernelSpecs = new KernelSpecs();
  const kernelClient = new CdpAwareKernelClient({ kernelSpecs, serverSettings });

  // Relays kernels' synchronous file and stdin requests through the service
  // worker (see lite-sw.ts). Set up in the background: kernels that never
  // use it shouldn't wait for it.
  const bridge = new ServiceWorkerBridge({
    contents: driveContents,
    handleStdin: msg => kernelClient.handleStdin(msg),
  });
  bridge.ready.catch(err => console.info('Kernel file access is off:', err));

  kernelSpecs.register({
    spec: {
      // The name jupyter-react's kernel used, so notebooks made with it
      // still open on this one.
      name: 'javascript',
      display_name: 'JavaScript (Web Worker)',
      language: 'javascript',
      argv: [],
      resources: {},
    },
    create: async options => new DriveJavaScriptKernel({ ...options, runtime: 'worker' }, bridge),
  });
  kernelSpecs.register({
    spec: CDP_KERNEL_SPEC,
    create: async options => new CdpBrowserKernel(options),
  });
  let disposed = false;
  let swTimedOut = false;
  const disposeController = new AbortController();

  kernelSpecs.register({
    spec: PYODIDE_KERNEL_SPEC,
    create: async options => {
      if (disposed) throw new Error('Lite backend has been disposed');
      // Wait briefly for the service worker to claim this page before spawning
      // the Pyodide Worker so synchronous DriveFS and stdin XHRs are intercepted.
      // Once a wait has timed out with no controller (e.g. service workers
      // blocked), don't stall subsequent restarts for another 5 s. Only the
      // coincident Worker (isolated and `SharedArrayBuffer`) mounts /drive
      // without the service worker; the Comlink Worker needs it (#1311).
      const mountDrive = canInterruptInPlace()
        ? true
        : typeof navigator !== 'undefined' && navigator.serviceWorker?.controller
          ? true
          : swTimedOut
            ? false
            : await waitForServiceWorker(bridge, 5_000, disposeController.signal).then(ok => {
                if (!ok && !disposeController.signal.aborted) swTimedOut = true;
                return ok;
              });
      if (disposed) throw new Error('Lite backend has been disposed');
      return createPyodideKernel({
        ...options,
        contentsManager: driveContents,
        browsingContextId: bridge.browsingContextId,
        mountDrive,
        allowPackageInstalls: loadPyodideSettings().allowPackageInstalls,
        onWaitingForReady: () => {
          const send = kernelSends(kernelClient).get(options.id);
          const session = kernelClients(kernelClient).get(options.id)?.values().next().value;
          if (send && session) {
            send(
              KernelMessage.createMessage({
                channel: 'iopub',
                msgType: 'status',
                session,
                parentHeader: {},
                content: { execution_state: 'starting' },
              }),
            );
          }
        },
      });
    },
  });

  return {
    serverSettings,
    contents,
    kernelClient,
    sessionClient: new LiteSessionClient({ kernelClient, serverSettings }),
    kernelSpecClient: new LiteKernelSpecClient({ kernelSpecs, serverSettings }),
    hasKernel: id => runningKernels(kernelClient).has(id),
    dispose() {
      if (disposed) return;
      disposed = true;
      disposeController.abort();
      // Synchronous underneath: each kernel is disposed on the spot.
      void kernelClient.shutdownAll();
      bridge.dispose();
    },
  };
}

/** LiteKernelClient's private map of running kernels, by id. */
function runningKernels(client: LiteKernelClient): Map<string, unknown> {
  return (client as unknown as { _kernels: Map<string, unknown> })._kernels;
}

/** LiteKernelClient's private map of kernel message emitters, by id. */
function kernelSends(client: LiteKernelClient): Map<string, (msg: KernelMessage.IMessage) => void> {
  return (
    client as unknown as {
      _kernelSends: Map<string, (msg: KernelMessage.IMessage) => void>;
    }
  )._kernelSends;
}

/** LiteKernelClient's private map of connected client session ids, by kernel id. */
function kernelClients(client: LiteKernelClient): Map<string, Set<string>> {
  return (client as unknown as { _kernelClients: Map<string, Set<string>> })._kernelClients;
}

/**
 * Waits briefly for the page's service worker to claim this window so a newly
 * created Worker inherits it for synchronous DriveFS and stdin XHRs. Bounded
 * and abortable so browsers with service workers blocked or a disposed backend
 * never stall kernel start or leak a timer/Worker.
 */
async function waitForServiceWorker(
  bridge: ServiceWorkerBridge,
  timeoutMs = 5_000,
  signal?: AbortSignal,
): Promise<boolean> {
  if (signal?.aborted) return false;
  if (typeof navigator === 'undefined' || !navigator.serviceWorker) return false;
  if (navigator.serviceWorker.controller) return true;
  let timer: ReturnType<typeof setTimeout> | undefined;
  let onAbort: (() => void) | undefined;
  try {
    const ok = await Promise.race([
      bridge.ready.then(
        () => true,
        () => false,
      ),
      new Promise<boolean>(resolve => {
        timer = setTimeout(() => resolve(false), timeoutMs);
        if (signal) {
          onAbort = () => resolve(false);
          signal.addEventListener('abort', onAbort, { once: true });
        }
      }),
    ]);
    return !signal?.aborted && ok && Boolean(navigator.serviceWorker.controller);
  } finally {
    clearTimeout(timer);
    if (signal && onAbort) signal.removeEventListener('abort', onAbort);
  }
}

async function browserContents(serverSettings: ServerConnection.ISettings) {
  // The drive only asks the server for seed files
  // (`api/contents/<path>/all.json`, which through the dev proxy reached
  // Ganymede and got 403) when PageConfig's `contentsAllJsonFile` option
  // names one. jupyter-react set it; nothing here sets PageConfig, nor
  // should index.html ever carry a `jupyter-config-data` script with it.
  const drive = new BrowserStorageDrive({
    // jupyter-react's storage name, so notebooks made before still show.
    storageName: 'JupyterLite Storage',
    localforage,
  });
  await drive.initialize();
  return new ContentsManager({ defaultDrive: drive, serverSettings });
}

/**
 * JupyterLite interrupts a kernel by cancelling its own message queue,
 * which neither cdp-kernel nor running Python in Pyodide stops:
 * - cdp-kernel gets an `interrupt_request` on its control channel.
 * - Pyodide gets `SIGINT` (2) via `SharedArrayBuffer` when cross-origin
 *   isolated, or falls back to restarting the kernel with a `status` notice
 *   explaining why when the page isn't isolated (#295).
 *
 * It also lets Pyodide's subshell messages past JupyterLite's per-kernel lock,
 * which a running cell holds, as `input_reply` already is (#1277).
 */
class CdpAwareKernelClient extends LiteKernelClient {
  private _interruptRestarting = new Set<string>();

  constructor(options: LiteKernelClient.IOptions) {
    super(options);
    skipLockForSubshells(this);
  }

  async interrupt(kernelId: string): Promise<void> {
    const kernel = runningKernels(this).get(kernelId);
    if (kernel instanceof CdpBrowserKernel) {
      kernel.interrupt();
      return;
    }
    if (kernel instanceof GanymedePyodideKernel) {
      if (kernel.isDisposed) return;
      if (kernel.interrupt()) return;
      if (this.isRestarting(kernelId) || this._interruptRestarting.has(kernelId)) return;
      this._interruptRestarting.add(kernelId);
      try {
        // Stop the runaway Worker right away so it cannot keep flooding output.
        kernel.terminateWorker();
        // Tell connected clients that interrupting Python requires a restart
        // because the page isn't cross-origin isolated. `DefaultKernelConnection`
        // responds to `execution_state: 'restarting'` by clearing in-flight
        // futures, detaching the old socket's `onclose`, and reconnecting.
        const send = kernelSends(this).get(kernelId);
        // LiteKernelClient.sendMessage validates `header.session` against
        // `_clients` before broadcasting on iopub. Verify `parentHeader.session`
        // is still connected so a rejoined client isn't dropped after an earlier
        // client disconnected, and emit `parentHeader: {}` so the kernel-wide
        // status doesn't detour through an active cell's `future.handleMsg`.
        const clients = kernelClients(this).get(kernelId);
        const parentSession = kernel.parentHeader?.session;
        const session =
          parentSession && clients?.has(parentSession)
            ? parentSession
            : clients?.values().next().value;
        if (send && session) {
          send(
            KernelMessage.createMessage({
              channel: 'iopub',
              msgType: 'status',
              session,
              parentHeader: {},
              content: {
                execution_state: 'restarting',
                reason: UNISOLATED_INTERRUPT_REASON,
              } as KernelMessage.IStatusMsg['content'],
            }),
          );
        }
        // Yield a macrotask so DefaultKernelConnection's async `_msgChain`
        // (including any active `execute_request` future) processes the status
        // message, calls `_clearKernelState()`, and detaches `_ws.onclose`
        // before `kernel.dispose()` closes the old mock-socket server with code
        // 1000. Scheduled synchronously before `_reconnect()` queues its own
        // `setTimeout(this._createSocket, 0)` in microtasks, so `restart()`
        // opens the replacement server before reconnect fires.
        await new Promise<void>(resolve => setTimeout(resolve, 0));
        // Guard against shutdown or replacement while we yielded.
        if (runningKernels(this).get(kernelId) !== kernel || kernel.isDisposed) return;
        await this.restart(kernelId);
      } finally {
        this._interruptRestarting.delete(kernelId);
      }
      return;
    }
    return super.interrupt(kernelId);
  }
}

/** The server end of a kernel's fake websocket, as mock-socket proxies it. */
type ServerSocket = {
  url: string;
  target: { addEventListener(type: string, listener: (data: unknown) => void): void };
};

/**
 * `LiteKernelClient` handles one message per kernel at a time, inside a
 * closure in `startNew` with no seam. It records each client's socket in
 * `_clients` just before `socket.on('message', …)`, which mock-socket turns
 * into `target.addEventListener('server::message', …)`, so that listener is
 * wrapped. Wrapping at this end keeps the socket's own delivery order.
 */
function skipLockForSubshells(client: LiteKernelClient): void {
  const clients = (client as unknown as { _clients: Map<string, ServerSocket> })._clients;
  const set = clients.set.bind(clients);
  clients.set = (clientId, socket) => {
    const { target } = socket;
    const add = target.addEventListener.bind(target);
    target.addEventListener = (type, listener) =>
      add(
        type,
        type !== 'server::message'
          ? listener
          : data => {
              if (!deliverPastLock(client, socket.url, data)) listener(data);
            },
      );
    return set(clientId, socket);
  };
}

/** Hands a Pyodide subshell message to its kernel; false for any other. */
function deliverPastLock(client: LiteKernelClient, url: string, data: unknown): boolean {
  if (!(data instanceof ArrayBuffer)) return false;
  const id = decodeURIComponent(/\/api\/kernels\/([^/]+)\/channels/.exec(url)?.[1] ?? '');
  const kernel = runningKernels(client).get(id);
  if (!(kernel instanceof GanymedePyodideKernel)) return false;
  const msg = deserialize(data, supportedKernelWebSocketProtocols.v1KernelWebsocketJupyterOrg);
  if (!skipsKernelQueue(msg)) return false;
  void kernel.handleMessage(msg).catch(err => console.warn('Python subshell message failed', err));
  return true;
}

/**
 * Ends this page's kernels and the relay when the backend is switched.
 *
 * `ServiceManager.dispose()` leaves running kernels alone, which suits a
 * server: they stay listed under Running when the app connects to it again.
 * Kernels in this page have no such home, and their Workers would run on,
 * unreachable, until the tab closes. So they are shut down first, which
 * terminates their Workers, and then the relay answers whatever is still
 * pending (lite-sw.ts).
 */
class LiteServiceManager extends ServiceManager {
  constructor(
    private _parts: LiteParts,
    options: Partial<ServiceManager.IOptions>,
  ) {
    super(options);
  }
  dispose(): void {
    if (this.isDisposed) return;
    this._parts.dispose();
    super.dispose();
  }
}

/**
 * The JavaScript kernel, told where the drive is: in its Worker,
 * `globalThis.jupyterlite` holds `driveUrl` and `browsingContextId`, what
 * JupyterLite hands its Pyodide kernel for DriveFS. The JavaScript kernel
 * has no file system of its own, so code uses it directly, e.g. a
 * synchronous `POST` of `{ browsingContextId, data: { method: 'get',
 * path } }` to `driveUrl`; see the dev log of #8.
 */
class DriveJavaScriptKernel extends JavaScriptKernel {
  constructor(
    options: JavaScriptKernel.IOptions,
    private _bridge: ServiceWorkerBridge,
  ) {
    super(options);
  }
  protected async onRuntimeReady(context: JavaScriptKernel.IRuntimeReadyContext) {
    const { driveUrl, browsingContextId } = this._bridge;
    await context.execute(
      `globalThis.jupyterlite = ${JSON.stringify({ driveUrl, browsingContextId })}; void 0`,
    );
  }
}

/** No server to ask who the user is. */
class LocalUser extends UserManager {
  protected async requestUser(): Promise<void> {}
}

/**
 * Events stay in the page. The stock manager would open a websocket to
 * `/api/events/subscribe` at this origin, where nothing answers.
 */
class LocalEvents implements Event.IManager {
  constructor(readonly serverSettings: ServerConnection.ISettings) {}
  private _stream = new Stream<this, Event.Emission>(this);
  private _disposed = false;
  get stream(): Event.Stream {
    return this._stream;
  }
  get isDisposed() {
    return this._disposed;
  }
  async emit({ data, schema_id }: Event.Request): Promise<void> {
    this._stream.emit({ ...data, schema_id });
  }
  dispose(): void {
    if (this._disposed) return;
    this._disposed = true;
    this._stream.stop();
    Signal.clearData(this);
  }
}
