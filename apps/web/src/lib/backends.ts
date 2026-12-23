import { URLExt } from '@jupyterlab/coreutils';
import { hostLabel } from './backend-host';
import {
  type Contents,
  ContentsManager,
  ServerConnection,
  ServiceManager,
} from '@jupyterlab/services';
import { isUnreachable } from './problems';
import { xsrfFetch } from './xsrf';
import { relayAvailable, reportDeleted, reportMoved } from './kernel-relay';

/**
 * Where notebooks, kernels and sessions come from.
 *
 * The UI only ever talks to a `ServiceManager.IManager`, so anything that can
 * produce one is a backend: a Ganymede server over REST and websocket, or an
 * in-browser JupyterLite server whose kernels run in Web Workers. A future
 * cdp-kernel Worker target plugs in as one more JupyterLite kernel, or as a
 * backend of its own once Ganymede's engine runs in the page.
 */
export type BackendConfig =
  | {
      kind: 'ganymede';
      /** Server origin; empty means this page's origin (the dev proxy). */
      url: string;
      token: string;
      /**
       * `page` keeps notebooks on the server but runs kernels in this page,
       * as the browser backend does: for a server with no kernels of its
       * own. `both` lists the server's kernels and the page's together.
       * The Apple apps use neither: their TypeScript kernel is one of
       * their server's (ganymede#266).
       */
      kernels?: 'page' | 'both';
      /**
       * A connected machine (#701): the id of a machine the app's own
       * server mounts under `/machines/{id}/`. The page talks to that
       * prefix on its own origin, so `url` stays empty and `token` unused:
       * the app's server adds the machine's credential.
       */
      machine?: string;
      /** The machine's name, for titles, the sidebar and the offline banner. */
      machineName?: string;
    }
  | {
      kind: 'browser';
    };

export type Backend = {
  config: BackendConfig;
  label: string;
  detail: string;
  services: ServiceManager.IManager;
};

/** Machine ids the app's server accepts: the Remote's UUID string, or any `[A-Za-z0-9_-]{1,64}`. */
const MACHINE_ID = /^[A-Za-z0-9_-]{1,64}$/;

export function isMachineId(id: string | null | undefined): id is string {
  return !!id && MACHINE_ID.test(id);
}

/** The path a machine's server is mounted at on the app's own server. */
export function machinePrefix(id: string): string {
  return `/machines/${id}/`;
}

/**
 * The server base URL, with a trailing slash, a config talks to from a page
 * at `origin`: a machine's mount on the page's own origin, another server's
 * URL, or the page's own server.
 */
export function serverBase(config: BackendConfig, origin: string): string {
  if (config.kind !== 'ganymede') return origin.replace(/\/+$/, '') + '/';
  if (config.machine) return origin.replace(/\/+$/, '') + machinePrefix(config.machine);
  return (config.url || origin).replace(/\/+$/, '') + '/';
}

/**
 * Whether `url`, as the browser would resolve it, is on `origin` under the
 * machine's mount. `new URL` removes `.`, `..` and `%2e` segments, so a path
 * a machine's answer climbs with (`../../api/...`) is judged by where it
 * lands, not by how it is spelled. `scheme` is `http` for fetch (the page's
 * protocol), `ws` for a socket (ws for an http page, wss for https). The
 * prefix ends in a slash, so another machine's `/machines/<id>x/` doesn't
 * match.
 */
export function isUnderMount(
  url: string,
  origin: string,
  id: string,
  scheme: 'http' | 'ws',
): boolean {
  try {
    const page = new URL(origin);
    const target = new URL(url, page);
    const protocol = scheme === 'http' ? page.protocol : page.protocol.replace(/^http/, 'ws');
    return (
      target.protocol === protocol &&
      target.host === page.host &&
      target.pathname.startsWith(machinePrefix(id))
    );
  } catch {
    return false;
  }
}

const REFUSED = 'Refused a request outside the machine’s mount.';

/**
 * A `fetch` for a machine's page that refuses, before any network call, a
 * request that lands outside the machine's mount. A machine is less trusted
 * than this device: its answers hold paths the page joins onto its base URL,
 * and one could climb out to this device's own server, which the app token
 * authenticates. `underlying` defaults to the global `fetch` when this is
 * called (the `fetch` the settings would have used).
 */
export function confinedFetch(
  origin: string,
  id: string,
  underlying?: typeof fetch,
): (input: RequestInfo, init?: RequestInit) => Promise<Response> {
  const send = underlying ?? globalThis.fetch;
  return (input, init) => {
    const url = typeof input === 'string' ? input : input instanceof URL ? input.href : input.url;
    if (!isUnderMount(url, origin, id, 'http')) return Promise.reject(new Error(REFUSED));
    return send(input, init);
  };
}

/** A `WebSocket` class that throws, before dialing, on a URL outside the machine's mount. */
export function confinedWebSocket(
  origin: string,
  id: string,
  underlying?: typeof WebSocket,
): typeof WebSocket {
  return class extends (underlying ?? globalThis.WebSocket) {
    constructor(url: string | URL, protocols?: string | string[]) {
      if (!isUnderMount(String(url), origin, id, 'ws')) throw new Error(REFUSED);
      super(url, protocols);
    }
  };
}

/**
 * The connection settings for a ganymede config on a page at `origin`. A
 * machine's are confined to its mount (see `confinedFetch`). The 'page' and
 * 'both' kernel variants reuse them; 'both' (`createMixedServices`) opens
 * its server sockets through these settings' `WebSocket`, so the
 * confinement holds there too.
 */
export function settingsFor(config: BackendConfig & { kind: 'ganymede' }, origin: string) {
  const base = serverBase(config, origin);
  return ServerConnection.makeSettings({
    baseUrl: base,
    wsUrl: base.replace(/^http/, 'ws'),
    token: config.token,
    appendToken: true,
    // The token authenticates; cookies cross origins only without one.
    // A credentialed cross-origin request needs the server to answer
    // `Access-Control-Allow-Credentials: true`, which Ganymede doesn't.
    init: {
      credentials: config.url && !config.token ? 'include' : 'same-origin',
    },
    ...(config.machine
      ? {
          fetch: confinedFetch(origin, config.machine),
          WebSocket: confinedWebSocket(origin, config.machine),
        }
      : {}),
    // The page's own server on its login cookie (the served build, the Apple
    // apps' This Mac window): a write after `_xsrf` is gone refreshes it
    // (#1418). Token connections never need XSRF, the token authenticates.
    // Machine windows keep `confinedFetch` above: their credential is added
    // by the app's server, and the page never sends a cookie of its own.
    ...(!config.url && !config.token && !config.machine ? { fetch: xsrfFetch(base) } : {}),
  });
}

/**
 * The machine the page URL names (`machine=<id>`, with `machine_name=` for
 * titles), as the Apple apps load a machine window's page. A malformed id
 * is ignored, so the page falls back to its own server rather than build a
 * path from it.
 */
export function machineFromSearch(
  search: string,
): { machine: string; machineName?: string } | undefined {
  const params = new URLSearchParams(search);
  const machine = params.get('machine');
  if (!isMachineId(machine)) return undefined;
  const name = params.get('machine_name')?.trim();
  return { machine, ...(name ? { machineName: name } : {}) };
}

/**
 * A connected machine isn't answering yet, as at launch, before the app has
 * mounted it: worth trying again (#1224).
 */
export class NotAnswering extends Error {
  /** The status that said so; none for a network error. */
  constructor(
    message: string,
    readonly status?: number,
  ) {
    super(message);
  }
}

export async function connect(config: BackendConfig): Promise<Backend> {
  const backend = await connectTo(config);
  // In the Apple apps, kept device permissions and published widgets follow
  // renames and deletes made here (#383, #494); the app's sidebar reports its
  // own. Only on the app's own origin (`url === ''`): an external server may
  // hold the same path as a local notebook. For mounted machines (`machine`),
  // Swift enforces the boundary via `Place.allows(.deviceLedger)`, attaching
  // `kernelRelay` only on `.thisDevice` and `.thisMac` (never on untrusted
  // `.machine` windows, and removing it in `KernelHost.downgrade`).
  if (relayAvailable() && config.kind === 'ganymede' && config.url === '')
    backend.services.contents.fileChanged.connect(reportRename);
  return backend;
}

function reportRename(_: unknown, change: Contents.IChangedArgs): void {
  const from = change.oldValue?.path;
  const to = change.newValue?.path;
  if (change.type === 'rename' && from && to) reportMoved(from, to);
  if (change.type === 'delete' && from) reportDeleted(from);
}

async function connectTo(config: BackendConfig): Promise<Backend> {
  if (config.kind === 'ganymede') {
    const base = serverBase(config, window.location.origin);
    const serverSettings = settingsFor(config, window.location.origin);
    // Fail fast with a readable error instead of a hung kernel list.
    const res = await ServerConnection.makeRequest(base + 'api/status', {}, serverSettings).catch(
      e => {
        // No answer at all (a refused request isn't one: `confinedFetch`).
        if (config.machine && isUnreachable(e)) throw new NotAnswering(e.message);
        throw e;
      },
    );
    if (!res.ok) {
      // Not mounted yet (404), or the mount can't reach it (502, 504).
      const notYet = !!config.machine && [404, 502, 504].includes(res.status);
      const message =
        res.status === 403 || res.status === 401
          ? config.machine
            ? 'The app refused to reach the machine. Check that it is still connected.'
            : 'The server refused the token.'
          : config.machine && res.status === 404
            ? 'The app’s server has no connected machine with that id.'
            : config.machine && res.status === 502
              ? `${config.machineName ?? 'The machine'} didn’t answer.`
              : `The server answered ${res.status}.`;
      throw notYet ? new NotAnswering(message, res.status) : new Error(message);
    }
    const host = hostLabel(config);
    // A machine can stop answering between the check and the services (#1224).
    // `ready` never rejects: a failed start leaves no kernel specs, so ask
    // again for why. Kernels in the page only start without the server.
    const stillAnswering = async (services: ServiceManager.IManager) => {
      if (!config.machine || services.kernelspecs.specs) return services;
      const statusOf = (path: string) =>
        ServerConnection.makeRequest(base + path, {}, serverSettings).then(
          r => r.status,
          e => (isUnreachable(e) ? 0 : undefined),
        );
      const again = await statusOf('api/kernelspecs');
      // A 404 is a mount that went, or a server without kernel specs: only
      // the first answers `api/status` with it too.
      const gone = again === 404 && (await statusOf('api/status')) === 404;
      if (!gone && again !== 0 && again !== 502 && again !== 504) return services;
      services.dispose();
      throw new NotAnswering(
        `${config.machineName ?? 'The machine'} didn’t answer.`,
        again || undefined,
      );
    };
    if (config.kernels === 'page') {
      const { createLiteServices } = await import('./lite');
      const services = await createLiteServices({
        contents: new ContentsManager({ serverSettings }),
      });
      return { config, label: 'Ganymede', detail: `${host}, kernels in this page`, services };
    }
    if (config.kernels === 'both') {
      const { createMixedServices } = await import('./mixed');
      const services = await stillAnswering(await createMixedServices(serverSettings));
      return { config, label: 'Ganymede', detail: `${host}, and kernels in this page`, services };
    }
    const services = new ServiceManager({ serverSettings });
    await services.ready;
    await stillAnswering(services);
    return { config, label: 'Ganymede', detail: host, services };
  }
  // Loaded on demand: the in-browser server and its kernels are only
  // needed when this backend is picked.
  const { createLiteServices } = await import('./lite');
  const services = await createLiteServices();
  return {
    config,
    label: 'This browser',
    detail: 'Kernels in this page, no server',
    services,
  };
}

/**
 * Trust a notebook on the backend, so its HTML and JavaScript outputs render
 * when it is opened again. Ganymede signs the saved file
 * (`POST /api/contents/{path}/trust`, as jupyter_server); the browser
 * backend keeps no signatures, so trust lasts as long as the open notebook.
 */
export async function trustNotebook(backend: Backend, path: string): Promise<void> {
  if (backend.config.kind !== 'ganymede') return;
  // The contents' settings: with kernels in the page, the manager's own
  // settings point at the page's fake server.
  const settings = backend.services.contents.serverSettings;
  const url = URLExt.join(settings.baseUrl, 'api/contents', URLExt.encodeParts(path), 'trust');
  const res = await ServerConnection.makeRequest(url, { method: 'POST' }, settings);
  if (!res.ok) throw new Error(`The server answered ${res.status} to the trust request.`);
}

/**
 * Whether this page's own server already has us signed in. Opened from the
 * URL `ganymede serve` prints, the server trades the token for a login
 * cookie and redirects, so the page arrives with no token to read; the
 * cookie (and the `_xsrf` cookie the server sets with the page) is enough.
 */
export async function signedInHere(): Promise<boolean> {
  try {
    const res = await fetch(new URL('api/status', window.location.origin + '/'), {
      credentials: 'same-origin',
    });
    return res.ok;
  } catch {
    return false;
  }
}

/** This page's server, on its login cookie. */
export const SAME_ORIGIN: BackendConfig = { kind: 'ganymede', url: '', token: '' };

const KEY = 'ganymede-ui:backend';
const TOKEN_KEY = 'ganymede-ui:token';

/**
 * The last backend, from localStorage, with its token from sessionStorage.
 * The token never goes in localStorage: script on this origin can read
 * either store, but sessionStorage ends with the tab, so a leaked token
 * doesn't outlive it (#55). A token an older version saved is dropped.
 */
export function loadConfig(): BackendConfig | undefined {
  try {
    const raw = localStorage.getItem(KEY);
    if (!raw) return undefined;
    const config = JSON.parse(raw) as BackendConfig;
    if (config.kind !== 'ganymede') return config;
    if (config.token) localStorage.setItem(KEY, JSON.stringify(withoutToken(config)));
    return { ...config, token: sessionStorage.getItem(TOKEN_KEY) ?? '' };
  } catch {
    return undefined;
  }
}

export function saveConfig(config: BackendConfig): void {
  // A machine window's page URL names its machine; saving it would send the
  // next plain load of this origin to that machine.
  if (config.kind === 'ganymede' && config.machine) return;
  try {
    localStorage.setItem(KEY, JSON.stringify(withoutToken(config)));
    if (config.kind === 'ganymede' && config.token) sessionStorage.setItem(TOKEN_KEY, config.token);
    else sessionStorage.removeItem(TOKEN_KEY);
  } catch {
    // Private mode: the choice lasts for this page only.
  }
}

function withoutToken(config: BackendConfig): object {
  if (config.kind !== 'ganymede') return config;
  const { token: _token, ...rest } = config;
  return rest;
}
