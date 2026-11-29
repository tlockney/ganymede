import { URLExt } from '@jupyterlab/coreutils';
import { ServerConnection } from '@jupyterlab/services';
import { useEffect, useState } from 'react';
import type { Backend } from './backends';

/**
 * What kind of Jupyter-API server the UI is talking to (#706):
 * - `'ganymede'`: Ganymede server (exposes `/api/collaboration/rooms` or
 *   `/api/notebooks/run`).
 * - `'jupyter'`: standard `jupyter_server` (with or without extensions like
 *   `jupyter-collaboration` or `jupyter-resource-usage`).
 * - `'unknown'`: could not be determined (network error, auth error, abort, or
 *   unexpected response shape).
 */
export type ServerKind = 'ganymede' | 'jupyter' | 'unknown';

/**
 * Capabilities detected for an HTTP Jupyter / Ganymede server (#706).
 *
 * Each feature flag is tri-state:
 * - `true`: endpoint confirmed present and answering with expected shape.
 * - `false`: endpoint confirmed absent (HTTP 404, 405 where GET is supported,
 *   or 501).
 * - `null`: indeterminate (not probed, network error, 5xx, 401/403, or aborted).
 */
export type ServerCapabilities = {
  serverKind: ServerKind;
  /** `GET /api/collaboration/rooms` (Ganymede rooms list / Journals tab, ganymede#893). */
  roomsList: boolean | null;
  /** Document rooms (`jupyter-collaboration` / Ganymede collab). */
  collaboration: boolean | null;
  /** Resource usage metrics (`jupyter-resource-usage` / Ganymede `/api/metrics/v1`). */
  resourceUsage: boolean | null;
};

export type ProbeOptions = {
  signal?: AbortSignal;
  /**
   * True when talking to a connected machine through `/machines/{id}/`.
   * The machine mount's allowlist does not forward `/api/metrics/v1`, so
   * probing it there would always return 404 and is skipped.
   */
  mounted?: boolean;
};

const UNKNOWN: ServerCapabilities = {
  serverKind: 'unknown',
  roomsList: null,
  collaboration: null,
  resourceUsage: null,
};

const MOUNT_PATH = /^\/machines\/[A-Za-z0-9_-]{1,64}\/?$/;

/** Whether `baseUrl` points at a connected machine mount (`/machines/{id}/`). */
export function isMountedBaseUrl(baseUrl: string): boolean {
  try {
    return MOUNT_PATH.test(new URL(baseUrl, 'http://localhost').pathname);
  } catch {
    return false;
  }
}

function isUnsupportedStatus(status: number): boolean {
  return status === 404 || status === 405 || status === 501;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

async function safeGet(
  settings: ServerConnection.ISettings,
  path: string,
  signal?: AbortSignal,
): Promise<Response | undefined> {
  if (signal?.aborted) return undefined;
  const url = URLExt.join(settings.baseUrl, path);
  try {
    return await ServerConnection.makeRequest(
      url,
      signal ? { method: 'GET', signal } : { method: 'GET' },
      settings,
    );
  } catch {
    return undefined;
  }
}

async function probeRoomsList(
  settings: ServerConnection.ISettings,
  signal?: AbortSignal,
): Promise<boolean | null> {
  const res = await safeGet(settings, 'api/collaboration/rooms', signal);
  if (!res) return null;
  if (isUnsupportedStatus(res.status)) return false;
  if (!res.ok) return null;
  const body: unknown = await res.json().catch(() => undefined);
  return isRecord(body) && Array.isArray(body.rooms) ? true : null;
}

async function probeResourceUsage(
  settings: ServerConnection.ISettings,
  signal?: AbortSignal,
): Promise<boolean | null> {
  const res = await safeGet(settings, 'api/metrics/v1', signal);
  if (!res) return null;
  if (isUnsupportedStatus(res.status)) return false;
  if (!res.ok) return null;
  const body: unknown = await res.json().catch(() => undefined);
  return isRecord(body) && typeof body.rss === 'number' ? true : null;
}

/**
 * Read-only probe for a PUT/POST-only route (`api/collaboration/session/_probe`
 * or `api/notebooks/run`): both Axum (Ganymede) and Tornado (`jupyter_server`)
 * answer `405 Method Not Allowed` when the route exists and `404 Not Found`
 * when it is not registered, without creating sessions or running code.
 */
async function probeMethodRoute(
  settings: ServerConnection.ISettings,
  path: string,
  signal?: AbortSignal,
): Promise<boolean | null> {
  const res = await safeGet(settings, path, signal);
  if (!res) return null;
  // Neither PUT-only `/api/collaboration/session/...` nor POST-only
  // `/api/notebooks/run` legitimately answers 2xx to GET; treat 2xx (such as
  // an SPA HTML fallback or login redirect) as indeterminate (`null`).
  if (res.status === 405) return true;
  if (res.status === 404 || res.status === 501) return false;
  return null;
}

/**
 * Lightweight, read-only, non-throwing probe for what an HTTP Jupyter or
 * Ganymede server supports (#706).
 *
 * On a current Ganymede server this issues only `GET /api/collaboration/rooms`
 * (plus `GET /api/metrics/v1` when not behind a machine mount) with zero 404s.
 * Only when `/api/collaboration/rooms` is missing does it probe
 * `GET /api/collaboration/session/_probe` (expecting 405 when
 * `jupyter-collaboration` is installed, 404 when absent) and, if collaboration
 * is present, `GET /api/notebooks/run` (405 on older Ganymede, 404 on
 * `jupyter_server` + `jupyter-collaboration`).
 */
export async function probeServerCapabilities(
  settings: ServerConnection.ISettings,
  options: ProbeOptions = {},
): Promise<ServerCapabilities> {
  const { signal } = options;
  if (signal?.aborted) return UNKNOWN;
  const mounted = options.mounted ?? isMountedBaseUrl(settings.baseUrl);

  const [roomsList, resourceUsage] = await Promise.all([
    probeRoomsList(settings, signal),
    mounted ? Promise.resolve(null) : probeResourceUsage(settings, signal),
  ]);
  if (signal?.aborted) return UNKNOWN;

  if (roomsList === true) {
    return {
      serverKind: 'ganymede',
      roomsList: true,
      collaboration: true,
      resourceUsage,
    };
  }

  if (roomsList === null) {
    return {
      serverKind: 'unknown',
      roomsList: null,
      collaboration: null,
      resourceUsage,
    };
  }

  // `roomsList === false`: either stock jupyter_server (with or without
  // jupyter-collaboration) or an older Ganymede predating ganymede#893.
  const collaboration = await probeMethodRoute(
    settings,
    'api/collaboration/session/_probe',
    signal,
  );
  if (signal?.aborted) return UNKNOWN;

  if (collaboration === false) {
    return {
      serverKind: 'jupyter',
      roomsList: false,
      collaboration: false,
      resourceUsage,
    };
  }

  if (collaboration === true) {
    const hasRunRoute = await probeMethodRoute(settings, 'api/notebooks/run', signal);
    if (signal?.aborted) return UNKNOWN;
    return {
      serverKind: hasRunRoute === true ? 'ganymede' : hasRunRoute === false ? 'jupyter' : 'unknown',
      roomsList: false,
      collaboration: true,
      resourceUsage,
    };
  }

  return {
    serverKind: 'unknown',
    roomsList: false,
    collaboration: null,
    resourceUsage,
  };
}

/**
 * Short summary of detected capabilities for a standard Jupyter server, or
 * undefined for Ganymede / unknown servers so normal Ganymede UI stays quiet.
 */
export function describeServerCapabilities(
  capabilities: ServerCapabilities | undefined,
): string | undefined {
  if (!capabilities || capabilities.serverKind !== 'jupyter') return undefined;
  if (capabilities.collaboration === false) {
    return 'Connected to a Jupyter server (live editing isn’t available; edits save directly).';
  }
  if (capabilities.collaboration === true) {
    return 'Connected to a Jupyter server with live editing.';
  }
  return 'Connected to a Jupyter server.';
}

/**
 * Probes server capabilities once per connected server backend (`kind === 'ganymede'`),
 * aborting cleanly if the backend changes or the component unmounts.
 */
export function useServerCapabilities(
  backend: Backend | undefined,
): ServerCapabilities | undefined {
  const [state, setState] = useState<{
    settings: ServerConnection.ISettings;
    mounted: boolean;
    capabilities: ServerCapabilities;
  }>();

  const mounted = backend?.config.kind === 'ganymede' ? Boolean(backend.config.machine) : false;
  // Use contents.serverSettings when available: in `kernels: 'page'` mode,
  // `services.serverSettings` points to the in-page JupyterLite server while
  // `contents.serverSettings` points to the real HTTP server.
  const settings =
    backend?.config.kind === 'ganymede'
      ? (backend.services.contents?.serverSettings ?? backend.services.serverSettings)
      : undefined;

  useEffect(() => {
    if (!settings) return;
    const controller = new AbortController();
    void probeServerCapabilities(settings, { signal: controller.signal, mounted }).then(
      capabilities => {
        if (!controller.signal.aborted) setState({ settings, mounted, capabilities });
      },
    );
    return () => {
      controller.abort();
    };
  }, [settings, mounted]);

  return settings && state?.settings === settings && state.mounted === mounted
    ? state.capabilities
    : undefined;
}
