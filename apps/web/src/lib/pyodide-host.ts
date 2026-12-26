import { URLExt } from '@jupyterlab/coreutils';
import { Contents, ContentsManager, KernelMessage, ServerConnection } from '@jupyterlab/services';
import type { KernelContentsConfig } from './kernel-relay';
import {
  canInterruptInPlace,
  createPyodideKernel,
  type GanymedePyodideKernel,
  normalizeConfinedRoot,
  PYODIDE_KERNEL_NAME,
  wrapDriveContents,
} from './pyodide-kernel';
import { skipsKernelQueue } from './pyodide-subshells';
import { UNISOLATED_INTERRUPT_REASON } from './state-reset';

export type HostChannel = 'shell' | 'control' | 'stdin' | 'iopub';
export type HostIncomingChannel = 'shell' | 'control' | 'stdin';

/**
 * Uniform lifecycle and messaging interface used by `src/kernel-host.ts` for
 * every in-app kernel type (both cdp-kernel and Pyodide, #292).
 */
export interface HostKernel {
  send(channel: HostIncomingChannel, msg: unknown): void;
  onMessage(listener: (channel: HostChannel, msg: unknown) => void): () => void;
  stop(): void;
  readonly closed: Promise<void>;
}

export interface PyodideHostOptions {
  id: string;
  /** Notebook folder relative to the server's contents root (for `/drive`). */
  location?: string;
  /** Run parameters (`GANYMEDE_PARAMS` JSON text), if any. */
  params?: string;
  /** Whether `%pip` / `micropip` may install unbundled packages (#294). */
  allowPackageInstalls?: boolean;
  /** Server contents API connection for DriveFS (`open()`, #292). */
  contents?: KernelContentsConfig;
  /** Test seam: provide a pre-built contents manager. */
  contentsManager?: Contents.IManager;
  /** Test seam: provide a custom kernel factory. */
  createKernel?: typeof createPyodideKernel;
  /** Test seam: override cross-origin isolation detection. */
  canInterruptInPlace?: () => boolean;
}

/**
 * Builds a confined `ContentsManager` talking to the app's in-process server
 * with header token authentication and `credentials: 'omit'`.
 *
 * Security boundaries (#292, #557):
 * 1. `ganymede-server` sets a login cookie on token-authenticated API responses
 *    that arrive without one; `credentials: 'omit'` prevents WebKit from storing
 *    that cookie in `kernel.html`'s separate `WKWebsiteDataStore`, so cdp-kernel
 *    cells running in the same web view still have no server cookies.
 * 2. Every path is validated and chrooted beneath `root` (the notebook's folder)
 *    via `wrapDriveContents`, so macOS's `/` server root is never exposed and
 *    `..` / encoded traversal can never escape `/api/contents/<root>`.
 * 3. A confined `fetch` wrapper checks the final resolved `URL` origin and
 *    pathname before sending any request, guaranteeing token-authenticated calls
 *    can never reach `/api/kernels`, `/api/terminals`, `/api/host/grants`, or
 *    sibling folders.
 */
export function makeHostContentsManager(
  contents?: KernelContentsConfig,
  root?: string,
  fetchImpl?: typeof globalThis.fetch,
): Contents.IManager {
  if (!contents) {
    return wrapDriveContents(
      new ContentsManager({
        serverSettings: ServerConnection.makeSettings({
          init: { cache: 'no-store', credentials: 'omit' },
        }),
      }),
    );
  }
  const confinedRoot = normalizeConfinedRoot(root);
  if (!confinedRoot) {
    throw new Error('Cannot mount host DriveFS without a valid non-empty notebook folder root');
  }
  const baseUrlObj = new URL(contents.baseUrl);
  const allowedPathname = new URL(
    URLExt.join(contents.baseUrl, 'api/contents', URLExt.encodeParts(confinedRoot)),
  ).pathname.replace(/\/+$/, '');
  const underlyingFetch = fetchImpl ?? globalThis.fetch.bind(globalThis);
  const confinedFetch: typeof globalThis.fetch = (input, init) => {
    const rawUrl =
      typeof input === 'string' ? input : input instanceof URL ? input.href : input.url;
    const resolved = new URL(rawUrl, baseUrlObj);
    const pathname = resolved.pathname.replace(/\/+$/, '');
    const inRoot = pathname === allowedPathname || pathname.startsWith(`${allowedPathname}/`);
    const suffix = pathname === allowedPathname ? '' : pathname.slice(allowedPathname.length + 1);
    const unsafeSuffix =
      suffix !== '' &&
      suffix.split('/').some(seg => {
        if (seg === '' || /%(?:2e|2f|5c|0[0-9a-f]|1[0-9a-f]|7f)/i.test(seg)) return true;
        try {
          decodeURIComponent(seg);
          return false;
        } catch {
          return true;
        }
      });
    if (resolved.origin !== baseUrlObj.origin || !inRoot || unsafeSuffix) {
      return Promise.reject(
        new Error(`Blocked DriveFS request outside confined folder: ${resolved.pathname}`),
      );
    }
    return underlyingFetch(input, init);
  };
  const serverSettings = ServerConnection.makeSettings({
    baseUrl: contents.baseUrl,
    token: contents.token ?? '',
    appendToken: false,
    fetch: confinedFetch,
    init: { cache: 'no-store', credentials: 'omit' },
  });
  return wrapDriveContents(new ContentsManager({ serverSettings }), { root: confinedRoot });
}

function statusMessage(
  executionState: KernelMessage.Status,
  parentHeader: KernelMessage.IHeader | Record<string, never> = {},
  extra?: Record<string, unknown>,
): KernelMessage.IStatusMsg {
  const session = 'session' in parentHeader ? parentHeader.session : '';
  return KernelMessage.createMessage({
    channel: 'iopub',
    msgType: 'status',
    session,
    parentHeader,
    content: {
      execution_state: executionState,
      ...extra,
    } as KernelMessage.IStatusMsg['content'],
  });
}

function replyMessage(
  channel: 'shell' | 'control',
  msgType: KernelMessage.MessageType,
  parentHeader: KernelMessage.IHeader,
  content: unknown,
): KernelMessage.IMessage {
  return {
    channel,
    header: {
      msg_id: crypto.randomUUID(),
      msg_type: msgType,
      session: parentHeader.session ?? '',
      username: parentHeader.username ?? '',
      date: new Date().toISOString(),
      version: '5.3',
    },
    parent_header: parentHeader,
    metadata: {},
    content,
  } as KernelMessage.IMessage;
}

/**
 * Runs a `GanymedePyodideKernel` behind the `HostKernel` protocol expected by
 * `src/kernel-host.ts` and `ganymede-kernel-host` (#292).
 *
 * Bridges the protocol gaps between JupyterLite's `BaseKernel` and a real
 * Jupyter kernel host:
 * - Emits `iopub` `status: starting` while Pyodide loads so toolbars show a
 *   loading state.
 * - Answers `kernel_info_request` on whichever channel (`shell` or `control`)
 *   it arrived on, required by `ganymede-kernel-host`'s startup nudge.
 * - Answers `comm_info_request` on `shell`.
 * - Delivers `input_reply`, `interrupt_request`, `shutdown_request`, subshell
 *   management and comm messages on a subshell out of band so they never
 *   deadlock behind a running cell.
 * - Handles `interrupt_request` in place via `SharedArrayBuffer` when
 *   cross-origin isolated, or terminates and restarts the Worker in place with
 *   `UNISOLATED_INTERRUPT_REASON` when not isolated (#295).
 */
export function startPyodideHostKernel(options: PyodideHostOptions): HostKernel {
  const isolated = options.canInterruptInPlace ?? canInterruptInPlace;
  const factory = options.createKernel ?? createPyodideKernel;
  const confinedRoot = normalizeConfinedRoot(options.location);
  // `kernel.html` intentionally runs with no service worker (#557), so DriveFS
  // only mounts when `coincident` (`crossOriginIsolated`) is available AND we
  // have a validated non-empty notebook folder to confine `/drive` to (never
  // exposing macOS's `/` server root or iOS's unmounted root, #292).
  const canMountHostContents = Boolean(options.contents && confinedRoot && isolated());
  const mountDrive = Boolean((options.contentsManager && isolated()) || canMountHostContents);
  const contentsManager = options.contentsManager
    ? wrapDriveContents(options.contentsManager, confinedRoot ? { root: confinedRoot } : {})
    : canMountHostContents
      ? makeHostContentsManager(options.contents, confinedRoot!)
      : makeHostContentsManager();

  const listeners = new Set<(channel: HostChannel, msg: unknown) => void>();
  let resolveClosed!: () => void;
  const closed = new Promise<void>(resolve => {
    resolveClosed = resolve;
  });

  interface QueuedRequest {
    generation: number;
    executeMsg?: KernelMessage.IExecuteRequestMsg;
    run: (kernel: GanymedePyodideKernel) => Promise<void>;
  }

  let stopped = false;
  let shutDown = false;
  let restarting = false;
  let generation = 0;
  let runningGen: number | null = null;
  let activeItem: QueuedRequest | undefined;
  let pending: QueuedRequest[] = [];

  const emit = (channel: HostChannel, msg: unknown) => {
    if (stopped) return;
    for (const listener of listeners) {
      listener(channel, msg);
    }
  };

  const finish = () => {
    resolveClosed();
  };

  const abortExecute = (msg: KernelMessage.IExecuteRequestMsg, executionCount: number) => {
    emit(
      'shell',
      replyMessage('shell', 'execute_reply', msg.header, {
        status: 'abort',
        execution_count: executionCount,
      }),
    );
    emit('iopub', statusMessage('idle', msg.header));
  };

  let currentKernel!: GanymedePyodideKernel;

  const spawn = (): GanymedePyodideKernel => {
    const kernel = factory({
      id: options.id,
      name: PYODIDE_KERNEL_NAME,
      location: '',
      // When confined, `/drive` is already chrooted to the notebook's folder,
      // so Python stays in `/drive` without traversing parent paths (#292, #557).
      initialDirectory: '',
      params: options.params,
      contentsManager,
      mountDrive,
      allowPackageInstalls: options.allowPackageInstalls ?? true,
      sendMessage(msg) {
        if (stopped || kernel !== currentKernel) return;
        emit(msg.channel as HostChannel, msg);
      },
    });
    // If Pyodide fails to initialize unexpectedly (for example missing assets
    // or Worker crash), report the kernel closed rather than hanging startup.
    void kernel.ready.catch(() => {
      if (stopped || shutDown || restarting || kernel !== currentKernel || kernel.isDisposed) {
        return;
      }
      generation += 1;
      pending = [];
      activeItem = undefined;
      kernel.terminateWorker();
      kernel.dispose();
      finish();
    });
    return kernel;
  };

  currentKernel = spawn();

  const pump = (gen: number) => {
    if (runningGen === gen || stopped || shutDown || restarting) return;
    runningGen = gen;
    void (async () => {
      try {
        while (!stopped && !shutDown && !restarting && gen === generation && pending.length > 0) {
          const item = pending.shift()!;
          if (item.generation !== gen) continue;
          const kernel = currentKernel;
          if (kernel.isDisposed) continue;
          activeItem = item;
          try {
            await kernel.ready;
            if (
              stopped ||
              shutDown ||
              restarting ||
              gen !== generation ||
              kernel !== currentKernel ||
              kernel.isDisposed
            ) {
              continue;
            }
            await item.run(kernel);
          } catch {
            // Never surface an unhandled rejection if a worker is torn down or a request rejects.
          } finally {
            if (activeItem === item) activeItem = undefined;
          }
        }
      } finally {
        if (runningGen === gen) {
          runningGen = null;
          if (!stopped && !shutDown && !restarting && pending.length > 0) {
            pump(generation);
          }
        }
      }
    })();
  };

  const enqueue = (
    run: (kernel: GanymedePyodideKernel) => Promise<void>,
    executeMsg?: KernelMessage.IExecuteRequestMsg,
  ) => {
    pending.push({ generation, executeMsg, run });
    if (!restarting) {
      pump(generation);
    }
  };

  const handleInterrupt = (channel: 'shell' | 'control', msg: KernelMessage.IMessage) => {
    const kernel = currentKernel;
    if (stopped || shutDown) return;
    if (kernel.interrupt()) {
      emit('iopub', statusMessage('busy', msg.header));
      emit(channel, replyMessage(channel, 'interrupt_reply', msg.header, { status: 'ok' }));
      emit('iopub', statusMessage('idle', msg.header));
      return;
    }
    // Non-isolated fallback (#295): terminate the runaway Worker, abort any
    // in-flight and queued execute requests cleanly, notify clients why state
    // was reset, answer interrupt_reply, and restart a fresh kernel in place.
    if (restarting) {
      emit('iopub', statusMessage('busy', msg.header));
      emit(channel, replyMessage(channel, 'interrupt_reply', msg.header, { status: 'ok' }));
      emit('iopub', statusMessage('idle', msg.header));
      return;
    }
    restarting = true;
    generation += 1;
    const nextGen = generation;
    runningGen = null;
    const abortedItems: QueuedRequest[] = [];
    if (activeItem) {
      abortedItems.push(activeItem);
      activeItem = undefined;
    }
    if (pending.length > 0) {
      abortedItems.push(...pending);
      pending = [];
    }
    const execCount = kernel.executionCount;
    kernel.terminateWorker();
    kernel.dispose();
    for (const item of abortedItems) {
      if (item.executeMsg) {
        abortExecute(item.executeMsg, execCount);
      }
    }
    emit('iopub', statusMessage('restarting', {}, { reason: UNISOLATED_INTERRUPT_REASON }));
    emit('iopub', statusMessage('busy', msg.header));
    emit(channel, replyMessage(channel, 'interrupt_reply', msg.header, { status: 'ok' }));
    emit('iopub', statusMessage('idle', msg.header));

    const replacement = spawn();
    currentKernel = replacement;
    void replacement.ready
      .then(() => {
        if (
          stopped ||
          shutDown ||
          nextGen !== generation ||
          currentKernel !== replacement ||
          replacement.isDisposed
        ) {
          return;
        }
        restarting = false;
        emit('iopub', statusMessage('idle'));
        pump(nextGen);
      })
      .catch(() => {
        if (stopped || shutDown || nextGen !== generation || currentKernel !== replacement) return;
        restarting = false;
        generation += 1;
        pending = [];
        activeItem = undefined;
        replacement.terminateWorker();
        replacement.dispose();
        finish();
      });
  };

  const handleShutdown = (channel: 'shell' | 'control', msg: KernelMessage.IMessage) => {
    if (stopped || shutDown) return;
    shutDown = true;
    generation += 1;
    runningGen = null;
    activeItem = undefined;
    pending = [];
    const restart = Boolean((msg.content as { restart?: unknown } | undefined)?.restart);
    emit('iopub', statusMessage('busy', msg.header));
    emit(channel, replyMessage(channel, 'shutdown_reply', msg.header, { status: 'ok', restart }));
    emit('iopub', statusMessage('idle', msg.header));
    currentKernel.terminateWorker();
    currentKernel.dispose();
    finish();
  };

  return {
    send(channel, raw) {
      if (stopped || shutDown) return;
      const msg = raw as KernelMessage.IMessage;
      const msgType = msg?.header?.msg_type;
      if (!msgType) return;

      if (msgType === 'input_reply') {
        void currentKernel.inputReply(msg.content as KernelMessage.IInputReplyMsg['content']);
        return;
      }
      if (msgType === 'interrupt_request') {
        handleInterrupt(channel === 'control' ? 'control' : 'shell', msg);
        return;
      }
      if (msgType === 'shutdown_request') {
        handleShutdown(channel === 'control' ? 'control' : 'shell', msg);
        return;
      }
      // Subshell messages don't wait for the running cell, which may be
      // awaiting one of them (#1277). The kernel answers and drops as needed.
      if (skipsKernelQueue(msg)) {
        void currentKernel.handleMessage(msg).catch(() => {
          // The Worker was torn down mid-request.
        });
        return;
      }
      if (msgType === 'kernel_info_request') {
        if (!currentKernel.isReady) {
          emit('iopub', statusMessage('starting'));
        }
        const replyChannel: 'shell' | 'control' = channel === 'control' ? 'control' : 'shell';
        enqueue(async kernel => {
          emit('iopub', statusMessage('busy', msg.header));
          try {
            const content = await kernel.kernelInfoRequest();
            if (stopped || shutDown || kernel !== currentKernel || kernel.isDisposed) return;
            emit(
              replyChannel,
              replyMessage(replyChannel, 'kernel_info_reply', msg.header, content),
            );
          } finally {
            if (!stopped && !shutDown && kernel === currentKernel && !kernel.isDisposed) {
              emit('iopub', statusMessage('idle', msg.header));
            }
          }
        });
        return;
      }
      if (msgType === 'comm_info_request') {
        enqueue(async kernel => {
          emit('iopub', statusMessage('busy', msg.header));
          try {
            const content = await kernel.commInfoRequest(
              msg.content as KernelMessage.ICommInfoRequestMsg['content'],
            );
            if (stopped || shutDown || kernel !== currentKernel || kernel.isDisposed) return;
            emit('shell', replyMessage('shell', 'comm_info_reply', msg.header, content));
          } finally {
            if (!stopped && !shutDown && kernel === currentKernel && !kernel.isDisposed) {
              emit('iopub', statusMessage('idle', msg.header));
            }
          }
        });
        return;
      }

      enqueue(
        async kernel => {
          await kernel.handleMessage(msg);
        },
        msgType === 'execute_request' ? (msg as KernelMessage.IExecuteRequestMsg) : undefined,
      );
    },

    onMessage(listener) {
      listeners.add(listener);
      if (!stopped && !shutDown && !currentKernel.isReady) {
        listener('iopub', statusMessage('starting'));
      }
      return () => {
        listeners.delete(listener);
      };
    },

    stop() {
      if (stopped) return;
      stopped = true;
      generation += 1;
      runningGen = null;
      activeItem = undefined;
      pending = [];
      currentKernel.terminateWorker();
      currentKernel.dispose();
      finish();
    },

    closed,
  };
}
