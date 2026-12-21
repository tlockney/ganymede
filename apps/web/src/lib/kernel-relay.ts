/**
 * The Apple apps run in-app kernels — cdp-kernel's TypeScript kernel and
 * Pyodide's Python kernel (#292) — in a hidden web view of their own
 * (`kernel.html`, `src/kernel-host.ts`) and register them with the app's
 * server (ganymede#266), so this page reaches them through the server's API
 * like any kernel. Only that web view gets the native `device` bridge, so no
 * output, widget or Markdown rendered here can reach it. Swift carries the
 * kernel page's messages to the server:
 *
 *   server → Swift → ganymedeKernelHost.deliver(m) in the kernel page
 *   kernel page → webkit.messageHandlers.kernelHost → Swift → server
 *
 * This page still tells the app what the permission ledger needs
 * (`kernelRelay`): renames and a notebook's declared capabilities. Swift
 * accepts only main-frame messages, so sandboxed output frames, which
 * WebKit also gives message handlers, can't post them.
 */
export const RELAY_HANDLER = 'kernelRelay';
export const HOST_HANDLER = 'kernelHost';

/**
 * In-process server connection details given to a Pyodide kernel so Python's
 * `open()` reads and writes the notebook's folder through DriveFS (#292).
 * Authenticated with a header and `credentials: 'omit'` so the kernel web view
 * never acquires a login cookie (#557).
 */
export type KernelContentsConfig = {
  baseUrl: string;
  token?: string;
};

/**
 * From the server, through Swift, to the kernel page. Each start has a run
 * number, which the kernel page puts on what it sends back: a restart
 * reuses the kernel id, and Swift drops what an earlier run sends late.
 * Messages are Jupyter JSON, binary buffers as base64 strings.
 */
export type ToKernel =
  | {
      kernel: string;
      op: 'start';
      run: number;
      /**
       * Kernelspec name (`'cdp-browser'` or `'python'`, #292). Defaults to
       * `'cdp-browser'` when omitted.
       */
      name?: string;
      /**
       * The run's parameters (`GANYMEDE_PARAMS` in the server's launch),
       * as a JSON object's text: what cells read as `jupyter.params` (or
       * `os.environ["GANYMEDE_PARAMS"]` in Python).
       */
      params?: string;
      /**
       * Whether a Pyodide kernel started from this host may install packages
       * from PyPI and the Pyodide package index (#294); defaults to `true`.
       */
      allowPackageInstalls?: boolean;
      /**
       * Notebook folder path relative to the server's contents root (for
       * example `""` or `"Ganymede/trips"`), used as Pyodide's working
       * directory under `/drive` (#292).
       */
      location?: string;
      /**
       * Server contents API settings for a Pyodide kernel's DriveFS (#292).
       * Never sent to cdp-kernel and never persisted in cookies (#557).
       */
      contents?: KernelContentsConfig;
    }
  | { kernel: string; op: 'send'; channel: string; json: string }
  | { kernel: string; op: 'stop' };

/**
 * From this page to Swift, for ganymede-device's permission ledger (#383):
 * renames, and what a notebook declares it uses. Paths are the server's,
 * as the contents API has them.
 */
export type ToApp =
  | { op: 'moved'; from: string; to: string }
  | { op: 'deleted'; path: string }
  | { op: 'declared'; path: string; capabilities: string[] };

/**
 * From the kernel page to Swift: `ready`; `owner`, the kernel's `device`
 * owner, for the ledger; a message for the server; and `closed`, a kernel
 * that ended without being stopped.
 */
export type FromKernel =
  | { op: 'ready' }
  | { kernel: string; op: 'owner'; owner: number }
  | { kernel: string; run: number; op: 'message'; channel: string; json: string }
  | { kernel: string; run: number; op: 'closed' };

interface MessageHandler {
  postMessage(message: unknown): void;
}

export function messageHandler(name: string): MessageHandler | undefined {
  const webkit = (globalThis as { webkit?: { messageHandlers?: Record<string, MessageHandler> } })
    .webkit;
  return webkit?.messageHandlers?.[name];
}

/** Whether this page is in an Apple app, which keeps the permission ledger. */
export function relayAvailable(): boolean {
  return messageHandler(RELAY_HANDLER) !== undefined;
}

/**
 * Messages cross to Swift as JSON, which can't hold `ArrayBuffer`s; binary
 * buffers (widgets') travel as base64 strings, as the server takes them.
 */
export function encodeMessage(msg: unknown): unknown {
  const buffers = (msg as { buffers?: unknown[] } | null)?.buffers;
  if (!Array.isArray(buffers) || buffers.length === 0) return msg;
  return { ...(msg as object), buffers: buffers.map(toBase64) };
}

export function decodeMessage(msg: unknown): unknown {
  const buffers = (msg as { buffers?: unknown[] } | null)?.buffers;
  if (!Array.isArray(buffers) || buffers.length === 0) return msg;
  return {
    ...(msg as object),
    buffers: buffers.map(b => (typeof b === 'string' ? fromBase64(b) : b)),
  };
}

function toBase64(buffer: unknown): unknown {
  const bytes = ArrayBuffer.isView(buffer)
    ? new Uint8Array(buffer.buffer, buffer.byteOffset, buffer.byteLength)
    : buffer instanceof ArrayBuffer
      ? new Uint8Array(buffer)
      : null;
  if (!bytes) return buffer;
  let text = '';
  for (let i = 0; i < bytes.length; i += 0x8000) {
    text += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  }
  return btoa(text);
}

function fromBase64(text: string): ArrayBuffer {
  const raw = atob(text);
  const bytes = new Uint8Array(raw.length);
  for (let i = 0; i < raw.length; i++) bytes[i] = raw.charCodeAt(i);
  return bytes.buffer;
}

function tellApp(message: ToApp): void {
  messageHandler(RELAY_HANDLER)?.postMessage(message);
}

/** A file or folder moved from `from` to `to`: kept permissions follow. */
export function reportMoved(from: string, to: string): void {
  if (from !== to) tellApp({ op: 'moved', from, to });
}

/** A file or folder at `path` was deleted: published widgets drop (#494). */
export function reportDeleted(path: string): void {
  if (path !== '') tellApp({ op: 'deleted', path });
}

/**
 * The notebook at `path` opened; `metadata` is its metadata. When it lists
 * the device capabilities it uses (`ganymede.device`), the app asks for
 * the ones not yet decided, now rather than mid-run.
 */
export function declareDevice(path: string, metadata: unknown): void {
  const capabilities = declaredDevice(metadata);
  if (capabilities.length > 0) tellApp({ op: 'declared', path, capabilities });
}

/** `metadata.ganymede.device`'s strings, or none. */
export function declaredDevice(metadata: unknown): string[] {
  const ganymede = (metadata as { ganymede?: unknown } | null | undefined)?.ganymede;
  const device = (ganymede as { device?: unknown } | null | undefined)?.device;
  if (!Array.isArray(device)) return [];
  return [...new Set(device.filter((c): c is string => typeof c === 'string' && c !== ''))];
}
