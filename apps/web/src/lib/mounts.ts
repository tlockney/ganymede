/**
 * Multi-root named mounts (ganymede#1010–#1013, #465): read-only mount
 * discovery (`GET /api/mounts`), mount-change events on
 * `/api/events/subscribe`, and writable mount selection when the virtual root
 * `""` is read-only.
 */
import { URLExt } from '@jupyterlab/coreutils';
import { type Contents, ServerConnection } from '@jupyterlab/services';
import { useEffect, useRef, useState } from 'react';
import type { Backend } from './backends';
import { notFound } from './rename';

/** The `jupyter_events` schema id for Ganymede runtime mount add/remove events. */
export const MOUNTS_EVENT_SCHEMA = 'https://ganymede-server.com/events/mounts/v1';

/** The default mount that receives example notebooks when present and writable. */
export const DEFAULT_EXAMPLES_MOUNT = 'Ganymede';

/** Initial reconnect wait after an established events socket drops. */
const RECONNECT_INITIAL_MS = 1_000;
/** Cap on reconnect backoff for the fallback mount-events socket. */
const RECONNECT_MAX_MS = 30_000;

/** One public mount entry from `GET /api/mounts` (never carries OS paths). */
export type Mount = {
  name: string;
  writable: boolean;
};

/** One runtime mount change from `/api/events/subscribe`. */
export type MountEvent = {
  action: 'added' | 'removed';
  name: string;
  writable: boolean;
};

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

/**
 * Whether `name` is a safe single-segment mount name matching Ganymede's
 * server rules: non-empty, not hidden (`.` prefix), and containing no path
 * separators, drive colons, or null bytes.
 */
export function isValidMountName(name: string): boolean {
  if (!name || name === '.' || name === '..' || name.startsWith('.')) return false;
  return !name.includes('\0') && !/[\\/:]/.test(name);
}

/**
 * Narrow and parse a `GET /api/mounts` JSON body (`[{"name", "writable"}]`).
 * Returns `null` when the payload is not an array (such as an error object).
 * Malformed or unsafe entries are dropped.
 */
export function parseMounts(body: unknown): Mount[] | null {
  if (!Array.isArray(body)) return null;
  const mounts: Mount[] = [];
  const seen = new Set<string>();
  for (const raw of body) {
    if (!isRecord(raw)) continue;
    const { name, writable } = raw;
    if (typeof name !== 'string' || !isValidMountName(name) || typeof writable !== 'boolean') {
      continue;
    }
    const key = name.toLowerCase();
    if (seen.has(key)) continue;
    seen.add(key);
    mounts.push({ name, writable });
  }
  return mounts;
}

/**
 * Narrow and parse a mount-change event from `/api/events/subscribe`.
 * Returns `null` for unrelated events or malformed payloads.
 */
export function parseMountEvent(raw: unknown): MountEvent | null {
  if (!isRecord(raw)) return null;
  const schema = raw.__schema__ ?? raw.schema_id;
  if (schema !== MOUNTS_EVENT_SCHEMA) return null;
  const { action, name, writable } = raw;
  if (action !== 'added' && action !== 'removed') return null;
  if (typeof name !== 'string' || !isValidMountName(name) || typeof writable !== 'boolean') {
    return null;
  }
  return { action, name, writable };
}

/**
 * The server settings to query `/api/mounts` and `/api/events/subscribe`
 * against for `backend`, or `undefined` for non-server backends (browser
 * storage) or test fakes without server settings.
 */
export function mountsSettings(
  backend: Backend | undefined,
): ServerConnection.ISettings | undefined {
  if (!backend || backend.config.kind !== 'ganymede') return undefined;
  // In `kernels: 'page'` mode, `services.serverSettings` points to the in-page
  // JupyterLite server while `contents.serverSettings` points to Ganymede.
  return backend.services.contents?.serverSettings ?? backend.services.serverSettings;
}

type FetchMountsResult =
  { kind: 'ok'; mounts: Mount[] } | { kind: 'unsupported' } | { kind: 'error' };

async function fetchMountsResult(
  settings: ServerConnection.ISettings,
  signal?: AbortSignal,
): Promise<FetchMountsResult> {
  const url = URLExt.join(settings.baseUrl, 'api/mounts');
  try {
    const res = await ServerConnection.makeRequest(
      url,
      signal ? { method: 'GET', signal } : { method: 'GET' },
      settings,
    );
    if (res.status === 404) return { kind: 'unsupported' };
    if (!res.ok) return { kind: 'error' };
    const body: unknown = await res.json();
    const mounts = parseMounts(body);
    return mounts ? { kind: 'ok', mounts } : { kind: 'error' };
  } catch {
    return { kind: 'error' };
  }
}

/**
 * Fetches `GET /api/mounts`. Returns `null` on 404 (older Ganymede or
 * non-Ganymede servers), non-OK statuses, network failures, aborts, or
 * non-array JSON — never throwing or spamming console errors.
 */
export async function fetchMounts(
  settings: ServerConnection.ISettings,
  signal?: AbortSignal,
): Promise<Mount[] | null> {
  const result = await fetchMountsResult(settings, signal);
  return result.kind === 'ok' ? result.mounts : null;
}

/** Whether two mount lists have the same names and writability in the same order. */
export function sameMounts(a: readonly Mount[], b: readonly Mount[]): boolean {
  return (
    a.length === b.length &&
    a.every((m, i) => m.name === b[i]?.name && m.writable === b[i]?.writable)
  );
}

/** Applies a live mount add/remove event to an existing mount list. */
export function applyMountEvent(mounts: readonly Mount[], event: MountEvent): Mount[] {
  const key = event.name.toLowerCase();
  const next = mounts.filter(m => m.name.toLowerCase() !== key);
  if (event.action === 'added') {
    next.push({ name: event.name, writable: event.writable });
  }
  return next;
}

/** Computes synthetic mount events needed to reconcile `before` with `after` after reconnect or resync. */
export function diffMounts(before: readonly Mount[], after: readonly Mount[]): MountEvent[] {
  const events: MountEvent[] = [];
  const afterByName = new Map(after.map(m => [m.name, m]));
  const beforeByName = new Map(before.map(m => [m.name, m]));
  for (const prev of before) {
    if (!afterByName.has(prev.name)) {
      events.push({ action: 'removed', name: prev.name, writable: prev.writable });
    }
  }
  for (const curr of after) {
    const prev = beforeByName.get(curr.name);
    if (!prev || prev.writable !== curr.writable) {
      events.push({ action: 'added', name: curr.name, writable: curr.writable });
    }
  }
  return events;
}

/**
 * Chooses the mount name to write into when the virtual root `""` is
 * read-only: `preferred` (`"Ganymede"` by default) if present and writable,
 * otherwise the first writable mount, or `null` when none is writable.
 */
export function pickWritableMount(
  mounts: readonly Mount[] | null | undefined,
  preferred: string = DEFAULT_EXAMPLES_MOUNT,
): string | null {
  if (!mounts || mounts.length === 0) return null;
  const exact = mounts.find(m => m.writable && m.name === preferred);
  if (exact) return exact.name;
  const lower = preferred.toLowerCase();
  const folded = mounts.find(m => m.writable && m.name.toLowerCase() === lower);
  if (folded) return folded.name;
  return mounts.find(m => m.writable)?.name ?? null;
}

/**
 * Resolves the target directory when writing at the root (`""`): single-root
 * writable servers return `""`; on a read-only multi-root virtual root,
 * returns `preferred` (`"Ganymede"`) if present and writable, else the first
 * writable mount, or `null` when no writable mount exists.
 */
export async function resolveWritableRoot(
  contents: Contents.IManager,
  mounts?: readonly Mount[] | null,
  preferred: string = DEFAULT_EXAMPLES_MOUNT,
): Promise<string | null> {
  if (mounts && mounts.length > 0) {
    return pickWritableMount(mounts, preferred);
  }
  let root: Contents.IModel;
  try {
    root = await contents.get('', { content: true });
  } catch (e) {
    if (notFound(e)) return '';
    throw e;
  }
  if (root.writable !== false) return '';
  // An explicit empty mount list means no writable mount exists (either
  // multi-root with zero mounts or a read-only single-root server).
  if (Array.isArray(mounts)) return null;
  const candidates: Mount[] = Array.isArray(root.content)
    ? (root.content as Contents.IModel[])
        .filter(
          m => m.type === 'directory' && typeof m.name === 'string' && isValidMountName(m.name),
        )
        .map(m => ({ name: m.name, writable: m.writable !== false }))
    : [];
  return pickWritableMount(candidates, preferred);
}

export type MountEventsSocketOptions = {
  /**
   * When true, keep retrying with exponential backoff even if the very first
   * WebSocket handshake closes before opening (safe once `GET /api/mounts`
   * already confirmed the server supports Ganymede v0.19+ mounts).
   */
  retryInitial?: boolean;
  /** Called if the socket stops trying (e.g. constructor threw or `!retryInitial` before open). */
  onGiveUp?: () => void;
};

/**
 * Opens a direct WebSocket to `/api/events/subscribe` and forwards parsed
 * mount-change events to `onEvent`. Used when `ServiceManager`'s built-in
 * `events` stream is not connected to the Ganymede server (for example
 * `kernels: 'page'` mode).
 *
 * By default fails silently without reconnecting if the endpoint never opens
 * (e.g. 404 or unavailable); with `retryInitial: true` (used after
 * `GET /api/mounts` returned 200 OK), retries initial transient handshake
 * failures with capped exponential backoff too. Whenever an established or
 * retried connection opens after a drop/failure, calls `onReconnect`.
 */
export function openMountEventsSocket(
  settings: ServerConnection.ISettings,
  onEvent: (event: MountEvent) => void,
  onReconnect?: () => void,
  timers: Pick<typeof globalThis, 'setTimeout' | 'clearTimeout'> = globalThis,
  options: MountEventsSocketOptions = {},
): () => void {
  const { retryInitial = false, onGiveUp } = options;
  if (typeof settings.WebSocket !== 'function') {
    onGiveUp?.();
    return () => {};
  }
  const wsBase = settings.wsUrl || settings.baseUrl.replace(/^http/, 'ws');
  let url = URLExt.join(wsBase, 'api/events/subscribe');
  if (settings.appendToken && settings.token) {
    url += `?token=${encodeURIComponent(settings.token)}`;
  }

  let disposed = false;
  let everOpened = false;
  let needsReconnect = false;
  let failures = 0;
  let socket: WebSocket | null = null;
  let retryTimer: ReturnType<typeof setTimeout> | undefined;

  const detach = (ws: WebSocket) => {
    ws.onopen = null;
    ws.onmessage = null;
    ws.onerror = null;
    ws.onclose = null;
  };

  const connect = () => {
    retryTimer = undefined;
    if (disposed) return;
    let ws: WebSocket;
    try {
      ws = new settings.WebSocket(url);
    } catch {
      onGiveUp?.();
      return;
    }
    socket = ws;
    ws.onopen = () => {
      if (disposed || socket !== ws) return;
      const reconnected = everOpened || needsReconnect;
      everOpened = true;
      needsReconnect = false;
      failures = 0;
      if (reconnected) onReconnect?.();
    };
    ws.onmessage = msg => {
      if (disposed || socket !== ws || typeof msg.data !== 'string' || !msg.data) return;
      try {
        const parsed: unknown = JSON.parse(msg.data);
        const event = parseMountEvent(parsed);
        if (event) onEvent(event);
      } catch {
        // Ignore malformed frames.
      }
    };
    ws.onerror = () => {
      // Swallow socket errors; onclose decides whether to reconnect.
    };
    ws.onclose = () => {
      if (socket !== ws) return;
      detach(ws);
      socket = null;
      if (disposed) return;
      if (!everOpened && !retryInitial) {
        onGiveUp?.();
        return;
      }
      needsReconnect = true;
      const delay = Math.min(RECONNECT_MAX_MS, RECONNECT_INITIAL_MS * 2 ** failures);
      failures += 1;
      retryTimer = timers.setTimeout(connect, delay);
    };
  };

  connect();

  return () => {
    disposed = true;
    if (retryTimer !== undefined) {
      timers.clearTimeout(retryTimer);
      retryTimer = undefined;
    }
    if (socket) {
      const ws = socket;
      socket = null;
      detach(ws);
      try {
        ws.close();
      } catch {
        // Ignore close errors during teardown.
      }
    }
  };
}

/**
 * Fetches `GET /api/mounts` for `backend` and keeps the list up to date via
 * `/api/events/subscribe`, resyncing on tab visibility/focus return (which also
 * catches silent `EventManager` reconnects after standby or `1011 missed
 * events`). Returns `null` for single-root non-Ganymede / browser / older
 * backends or while loading; returns `Mount[]` (`[]` on single-root Ganymede
 * v0.19+ or 0-mount multi-root, non-empty on multi-root with active mounts).
 *
 * State is keyed by `backend` so switching backends never leaks the previous
 * backend's mounts into the new backend's first render. Transient fetch errors
 * (e.g. 502/network blip) preserve an already-established mount list instead
 * of flickering multi-root mode off, while a genuine 404 clears it to `null`.
 */
export function useMounts(
  backend: Backend | undefined,
  onEvent?: (event: MountEvent) => void,
): Mount[] | null {
  const [state, setState] = useState<{ backend?: Backend; mounts: Mount[] | null }>({
    backend,
    mounts: null,
  });
  const onEventRef = useRef(onEvent);
  onEventRef.current = onEvent;

  useEffect(() => {
    const settings = mountsSettings(backend);
    if (!backend || backend.config.kind !== 'ganymede' || !settings) {
      setState({ backend, mounts: null });
      return;
    }

    let stopped = false;
    let seq = 0;
    let controller = new AbortController();
    let closeFallbackSocket: (() => void) | undefined;
    let establishedMounts: Mount[] | null = null;
    let supported = true;

    // Reuse ServiceManager's existing `/api/events/subscribe` stream when
    // connected to the server; only open a dedicated socket when `events` is
    // absent or local-only (`kernels: 'page'`) and `/api/mounts` answered.
    const stream = backend.config.kernels !== 'page' ? backend.services.events?.stream : undefined;

    const load = async (): Promise<FetchMountsResult | null> => {
      if (stopped) return null;
      controller.abort();
      const current = new AbortController();
      controller = current;
      const id = ++seq;
      const result = await fetchMountsResult(settings, current.signal);
      if (stopped || current.signal.aborted || id !== seq) return null;

      if (result.kind === 'ok') {
        const changes =
          establishedMounts !== null ? diffMounts(establishedMounts, result.mounts) : [];
        establishedMounts = result.mounts;
        setState(prev =>
          prev.backend === backend && prev.mounts && sameMounts(prev.mounts, result.mounts)
            ? prev
            : { backend, mounts: result.mounts },
        );
        if (!stream && !closeFallbackSocket) {
          let gaveUp = false;
          const close = openMountEventsSocket(
            settings,
            handleEvent,
            () => {
              if (!stopped) void load();
            },
            globalThis,
            {
              retryInitial: true,
              onGiveUp: () => {
                gaveUp = true;
                closeFallbackSocket = undefined;
              },
            },
          );
          closeFallbackSocket = gaveUp ? undefined : close;
        }
        for (const change of changes) {
          if (stopped) break;
          onEventRef.current?.(change);
        }
        return result;
      }

      if (result.kind === 'unsupported') {
        establishedMounts = null;
        supported = false;
        closeFallbackSocket?.();
        closeFallbackSocket = undefined;
        setState({ backend, mounts: null });
        return result;
      }

      // Transient network / 5xx error: keep established mounts for this
      // backend instead of flickering multi-root off or emitting synthetic removals.
      if (establishedMounts === null) {
        setState({ backend, mounts: null });
      }
      return result;
    };

    const handleEvent = (event: MountEvent) => {
      if (stopped) return;
      if (establishedMounts !== null) {
        const next = applyMountEvent(establishedMounts, event);
        establishedMounts = next;
        setState({ backend, mounts: next });
      }
      onEventRef.current?.(event);
      // Re-fetch canonical mounts and abort/supersede any older in-flight
      // `load()` via `controller.abort()` / `++seq` so a stale HTTP snapshot
      // can never overwrite this live WebSocket event (#1031).
      void load();
    };

    const onReturn = () => {
      if (stopped || !supported || document.visibilityState === 'hidden') return;
      void load();
    };

    const onEmission = (_sender: unknown, emission: unknown) => {
      const event = parseMountEvent(emission);
      if (event) handleEvent(event);
    };
    if (stream) {
      stream.connect(onEmission);
    }

    window.addEventListener('focus', onReturn);
    window.addEventListener('online', onReturn);
    document.addEventListener('visibilitychange', onReturn);

    void load();

    return () => {
      stopped = true;
      seq += 1;
      controller.abort();
      if (stream) stream.disconnect(onEmission);
      closeFallbackSocket?.();
      window.removeEventListener('focus', onReturn);
      window.removeEventListener('online', onReturn);
      document.removeEventListener('visibilitychange', onReturn);
    };
  }, [backend]);

  return state.backend === backend ? state.mounts : null;
}
