import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

// @jupyterlab/services takes the page's WebSocket when it loads, so the fake
// has to be in place before the import below. It records every socket the
// service manager opens (the events stream, for one) instead of dialing out.
const sockets = vi.hoisted(() => {
  const opened: string[] = [];
  class FakeWebSocket {
    static CONNECTING = 0;
    static OPEN = 1;
    static CLOSING = 2;
    static CLOSED = 3;
    readyState = 0;
    onopen: ((e: unknown) => void) | null = null;
    onclose: ((e: unknown) => void) | null = null;
    onerror: ((e: unknown) => void) | null = null;
    onmessage: ((e: unknown) => void) | null = null;
    constructor(readonly url: string) {
      opened.push(url);
    }
    send() {}
    close() {
      this.readyState = 3;
    }
  }
  globalThis.WebSocket = FakeWebSocket as unknown as typeof WebSocket;
  return { opened };
});

import { ServerConnection, ServiceManager } from '@jupyterlab/services';
import { fakeBackend, fakeServices } from '../test/fakes';
import { NotebookRoom } from './room';
import {
  type Backend,
  connect,
  NotAnswering,
  type BackendConfig,
  isMachineId,
  loadConfig,
  machineFromSearch,
  machinePrefix,
  saveConfig,
  serverBase,
  settingsFor,
  SAME_ORIGIN,
  signedInHere,
  trustNotebook,
} from './backends';

const KERNELSPECS = {
  default: 'python3',
  kernelspecs: {
    python3: {
      name: 'python3',
      spec: { display_name: 'Python 3', language: 'python', argv: [] },
      resources: {},
    },
  },
};

type Seen = { url: string; authorization: string | null; credentials: RequestCredentials };

/** A Ganymede server that answers the REST calls a ServiceManager makes. */
function fakeServer(status = 200) {
  const seen: Seen[] = [];
  const fetch = vi.fn(async (req: Request) => {
    const url = new URL(req.url);
    seen.push({
      url: req.url,
      authorization: req.headers.get('Authorization'),
      credentials: req.credentials,
    });
    const path = url.pathname;
    const json = (body: unknown, code = 200) =>
      new Response(JSON.stringify(body), {
        status: code,
        headers: { 'Content-Type': 'application/json' },
      });
    if (path.endsWith('/api/status')) return json({}, status);
    if (path.endsWith('/api/kernelspecs')) return json(KERNELSPECS);
    if (path.endsWith('/api/me')) {
      return json({ identity: { username: 'u', name: 'U', display_name: 'U' }, permissions: {} });
    }
    if (/\/api\/(sessions|kernels|terminals)$/.test(path)) return json([]);
    return json({});
  });
  vi.stubGlobal('fetch', fetch);
  return { fetch, seen };
}

let opened: Backend | undefined;
const keep = (b: Backend) => (opened = b);

afterEach(() => {
  opened?.services.dispose();
  opened = undefined;
  sockets.opened.length = 0;
});

describe('connect: ganymede', () => {
  it('talks to this page’s origin when no server is given', async () => {
    const { seen } = fakeServer();
    const backend = keep(await connect({ kind: 'ganymede', url: '', token: 'secret' }));

    const settings = backend.services.serverSettings;
    expect(settings.baseUrl).toBe(`${window.location.origin}/`);
    expect(settings.wsUrl).toBe(`${window.location.origin.replace(/^http/, 'ws')}/`);
    expect(settings.token).toBe('secret');
    expect(settings.appendToken).toBe(true);
    expect(settings.init.credentials).toBe('same-origin');
    expect(backend.label).toBe('Ganymede');
    expect(backend.detail).toBe('local server');

    // The status check comes first, with the token.
    expect(seen[0]!.url.split('?')[0]).toBe(`${window.location.origin}/api/status`);
    expect(seen[0]!.authorization).toBe('token secret');
    expect(seen.every(r => r.authorization === 'token secret')).toBe(true);
    expect(seen.some(r => r.url.includes('/api/kernelspecs'))).toBe(true);
    expect(backend.services.kernelspecs.specs?.default).toBe('python3');
  });

  it('uses the given server and trims trailing slashes; a token means no cookies', async () => {
    const { seen } = fakeServer();
    const backend = keep(
      await connect({ kind: 'ganymede', url: 'https://kernels.example:9999//', token: 't0k' }),
    );

    const settings = backend.services.serverSettings;
    expect(settings.baseUrl).toBe('https://kernels.example:9999/');
    expect(settings.wsUrl).toBe('wss://kernels.example:9999/');
    expect(settings.init.credentials).toBe('same-origin');
    expect(backend.detail).toBe('kernels.example:9999');
    expect(seen.every(r => r.url.startsWith('https://kernels.example:9999/api/'))).toBe(true);
    expect(seen[0]!.credentials).toBe('same-origin');
  });

  it('sends cookies to another server when there is no token', async () => {
    const { seen } = fakeServer();
    const backend = keep(
      await connect({ kind: 'ganymede', url: 'https://kernels.example:9999', token: '' }),
    );
    expect(backend.services.serverSettings.init.credentials).toBe('include');
    expect(seen[0]!.credentials).toBe('include');
  });

  it('puts the token on websocket URLs', async () => {
    fakeServer();
    keep(await connect({ kind: 'ganymede', url: 'http://127.0.0.1:8888', token: 'abc' }));
    await vi.waitFor(() => expect(sockets.opened.length).toBeGreaterThan(0));
    for (const url of sockets.opened) {
      expect(url.startsWith('ws://127.0.0.1:8888/api/')).toBe(true);
      expect(new URL(url).searchParams.get('token')).toBe('abc');
    }
  });

  it.each([
    [401, 'The server refused the token.'],
    [403, 'The server refused the token.'],
    [500, 'The server answered 500.'],
  ])('reports a %i from the status check', async (status, message) => {
    const { fetch } = fakeServer(status);
    await expect(connect({ kind: 'ganymede', url: '', token: 'x' })).rejects.toThrow(message);
    // Nothing else is asked before the status check passes.
    expect(fetch).toHaveBeenCalledTimes(1);
  });

  it('in the Apple apps, tells the app of renames made here, for kept permissions (#383)', async () => {
    fakeServer();
    const posted: unknown[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: { kernelRelay: { postMessage: (m: unknown) => posted.push(m) } },
    });
    const backend = keep(await connect({ kind: 'ganymede', url: '', token: 'secret' }));
    const contents = backend.services.contents as unknown as {
      _fileChanged: { emit(change: unknown): void };
    };
    contents._fileChanged.emit({
      type: 'rename',
      oldValue: { path: 'a.ipynb' },
      newValue: { path: 'b.ipynb' },
    });
    contents._fileChanged.emit({
      type: 'delete',
      oldValue: { path: 'b.ipynb' },
      newValue: null,
    });
    contents._fileChanged.emit({ type: 'save', oldValue: null, newValue: { path: 'b.ipynb' } });
    expect(posted).toEqual([
      { op: 'moved', from: 'a.ipynb', to: 'b.ipynb' },
      { op: 'deleted', path: 'b.ipynb' },
    ]);
  });

  it("doesn't report renames or deletes on a remote server, which may hold a local notebook's path", async () => {
    fakeServer();
    const posted: unknown[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: { kernelRelay: { postMessage: (m: unknown) => posted.push(m) } },
    });
    const backend = keep(
      await connect({ kind: 'ganymede', url: 'http://remote.example:8888', token: 'secret' }),
    );
    const contents = backend.services.contents as unknown as {
      _fileChanged: { emit(change: unknown): void };
    };
    contents._fileChanged.emit({
      type: 'rename',
      oldValue: { path: 'a.ipynb' },
      newValue: { path: 'b.ipynb' },
    });
    contents._fileChanged.emit({
      type: 'delete',
      oldValue: { path: 'b.ipynb' },
      newValue: null,
    });
    expect(posted).toEqual([]);
  });

  it('reports an unreachable server', async () => {
    vi.stubGlobal('fetch', vi.fn().mockRejectedValue(new TypeError('Failed to fetch')));
    await expect(connect({ kind: 'ganymede', url: '', token: 'x' })).rejects.toThrow();
  });
});

describe('connected machines (#701)', () => {
  const id = '3f2b8c1e-aaaa-4bbb-8ccc-0123456789ab';

  it('builds the machine’s mount on the page’s own origin', () => {
    expect(machinePrefix(id)).toBe(`/machines/${id}/`);
    const machine = { kind: 'ganymede', url: '', token: '', machine: id } as const;
    expect(serverBase(machine, 'http://127.0.0.1:8123')).toBe(
      `http://127.0.0.1:8123/machines/${id}/`,
    );
    expect(serverBase(machine, 'http://127.0.0.1:8123/')).toBe(
      `http://127.0.0.1:8123/machines/${id}/`,
    );
    // The others are unchanged.
    expect(serverBase({ kind: 'ganymede', url: '', token: '' }, 'http://h:1')).toBe('http://h:1/');
    expect(
      serverBase({ kind: 'ganymede', url: 'https://k.example//', token: '' }, 'http://h:1'),
    ).toBe('https://k.example/');
  });

  it('reads the machine from the page URL, and only a well-formed id', () => {
    expect(machineFromSearch(`?kernels=server&machine=${id}&machine_name=Mac%20mini`)).toEqual({
      machine: id,
      machineName: 'Mac mini',
    });
    expect(machineFromSearch(`?machine=${id}`)).toEqual({ machine: id });
    expect(machineFromSearch('?open=a.ipynb')).toBeUndefined();
    for (const bad of ['', '..', 'a/b', 'a b', '../x', 'a%2Fb', 'x'.repeat(65)]) {
      expect(machineFromSearch(`?machine=${encodeURIComponent(bad)}`)).toBeUndefined();
      expect(isMachineId(bad)).toBe(false);
    }
    expect(isMachineId('A_b-9')).toBe(true);
    expect(isMachineId('x'.repeat(64))).toBe(true);
  });

  it('connects through the mount, with no token and the page’s own cookie', async () => {
    const { seen } = fakeServer();
    const backend = keep(
      await connect({ kind: 'ganymede', url: '', token: '', machine: id, machineName: 'm4mini' }),
    );
    const settings = backend.services.serverSettings;
    expect(settings.baseUrl).toBe(`${window.location.origin}/machines/${id}/`);
    expect(settings.wsUrl).toBe(`${window.location.origin.replace(/^http/, 'ws')}/machines/${id}/`);
    expect(settings.init.credentials).toBe('same-origin');
    expect(backend.detail).toBe('m4mini');
    expect(seen[0]!.url.split('?')[0]).toBe(`${window.location.origin}/machines/${id}/api/status`);
    // Every request stays under the mount.
    expect(seen.every(r => r.url.startsWith(`${window.location.origin}/machines/${id}/api/`))).toBe(
      true,
    );
  });

  describe('the settings connect() hands out are confined to the mount', () => {
    const machine = {
      kind: 'ganymede',
      url: '',
      token: '',
      machine: id,
      machineName: 'm',
    } as const;
    const wsOrigin = () => window.location.origin.replace(/^http/, 'ws');

    it('refuses a request that climbs out, before it reaches fetch', async () => {
      const { fetch } = fakeServer();
      const { services } = keep(await connect(machine));
      const settings = services.serverSettings;
      fetch.mockClear();
      // A concatenated string passes handleRequest's string-prefix check, so
      // only the transport guard stops it.
      const climbing = `${settings.baseUrl}api/contents/../../../api/contents/x`;
      await expect(ServerConnection.makeRequest(climbing, {}, settings)).rejects.toThrow(
        /outside the machine/,
      );
      expect(fetch).not.toHaveBeenCalled();
      // A request inside the mount still goes out.
      await ServerConnection.makeRequest(`${settings.baseUrl}api/contents/a`, {}, settings);
      expect(fetch).toHaveBeenCalledTimes(1);
    });

    it('refuses a socket that climbs out, and opens one inside', async () => {
      fakeServer();
      const { services } = keep(await connect(machine));
      const settings = services.serverSettings;
      sockets.opened.length = 0;
      const wsBase = `${wsOrigin()}/machines/${id}/`;
      expect(
        () => new settings.WebSocket(`${wsBase}api/collaboration/room/a/../../../../../../api/x`),
      ).toThrow(/outside the machine/);
      expect(sockets.opened).toEqual([]);
      new settings.WebSocket(`${wsBase}api/kernels/k/channels`);
      expect(sockets.opened).toEqual([`${wsBase}api/kernels/k/channels`]);
    });

    it('opens no room socket outside the mount for a climbing fileId', async () => {
      const { fetch } = fakeServer();
      const { services } = keep(await connect(machine));
      const settings = services.serverSettings;
      const answer = fetch.getMockImplementation()!;
      // y-websocket joins `<room url>/<format>:<type>:<fileId>`; the `/`
      // after the colons makes the climb real.
      fetch.mockImplementation(async (req: Request) =>
        req.url.includes('/api/collaboration/session/')
          ? new Response(
              JSON.stringify({
                format: 'json',
                type: 'notebook',
                fileId: '/../../../../../../../api/x',
                sessionId: 's1',
              }),
              { status: 200, headers: { 'Content-Type': 'application/json' } },
            )
          : answer(req),
      );
      sockets.opened.length = 0;
      await expect(NotebookRoom.join({ settings, path: 'a.ipynb' })).rejects.toThrow(
        /outside the machine/,
      );
      expect(sockets.opened).toEqual([]);
    });
  });

  it('reports renames and deletes through kernelRelay when Swift attaches it (.thisMac, #494)', async () => {
    fakeServer();
    const posted: unknown[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: { kernelRelay: { postMessage: (m: unknown) => posted.push(m) } },
    });
    const backend = keep(
      await connect({ kind: 'ganymede', url: '', token: '', machine: id, machineName: 'This Mac' }),
    );
    const contents = backend.services.contents as unknown as {
      _fileChanged: { emit(change: unknown): void };
    };
    contents._fileChanged.emit({
      type: 'rename',
      oldValue: { path: 'a.ipynb' },
      newValue: { path: 'b.ipynb' },
    });
    contents._fileChanged.emit({
      type: 'delete',
      oldValue: { path: 'b.ipynb' },
      newValue: null,
    });
    contents._fileChanged.emit({ type: 'save', oldValue: null, newValue: { path: 'b.ipynb' } });
    expect(posted).toEqual([
      { op: 'moved', from: 'a.ipynb', to: 'b.ipynb' },
      { op: 'deleted', path: 'b.ipynb' },
    ]);
  });

  it('reports nothing on a remote machine window where Swift omits kernelRelay', async () => {
    fakeServer();
    const remotePost = vi.fn();
    vi.stubGlobal('webkit', {
      messageHandlers: { deviceRemote: { postMessage: remotePost } },
    });
    const backend = keep(
      await connect({ kind: 'ganymede', url: '', token: '', machine: id, machineName: 'm4mini' }),
    );
    const contents = backend.services.contents as unknown as {
      _fileChanged: { emit(change: unknown): void };
    };
    contents._fileChanged.emit({
      type: 'rename',
      oldValue: { path: 'a.ipynb' },
      newValue: { path: 'b.ipynb' },
    });
    contents._fileChanged.emit({
      type: 'delete',
      oldValue: { path: 'b.ipynb' },
      newValue: null,
    });
    expect(remotePost).not.toHaveBeenCalled();
  });

  it('never saves a machine as the page’s next backend', () => {
    localStorage.clear();
    sessionStorage.clear();
    saveConfig({ kind: 'ganymede', url: '', token: '', machine: id });
    expect(localStorage.getItem('ganymede-ui:backend')).toBeNull();
    expect(loadConfig()).toBeUndefined();
  });
});

describe('connect: browser', () => {
  let services: ServiceManager.IManager;

  beforeEach(async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn().mockRejectedValue(new Error('no network in the browser backend')),
    );
    const backend = keep(await connect({ kind: 'browser' }));
    expect(backend.label).toBe('This browser');
    expect(backend.detail).toBe('Kernels in this page, no server');
    services = backend.services;
  });

  it('builds the in-page server without the network', () => {
    const settings = services.serverSettings;
    expect(settings.baseUrl).toBe(`${window.location.origin}/`);
    expect(settings.wsUrl).toBe(`${window.location.origin.replace(/^http/, 'ws')}/`);
    // Kernel websockets go to mock-socket, not the page's WebSocket.
    expect(settings.WebSocket).not.toBe(globalThis.WebSocket);
    expect(globalThis.fetch).not.toHaveBeenCalled();
  });

  it('offers cdp-kernel first, plus the JavaScript and Python (Pyodide) kernels', () => {
    const specs = services.kernelspecs.specs;
    // JupyterLite's default is the first name in order.
    expect(specs?.default).toBe('cdp-browser');
    expect(specs?.kernelspecs['cdp-browser']?.display_name).toBe('TypeScript (cdp-kernel)');
    expect(specs?.kernelspecs.javascript?.display_name).toBe('JavaScript (Web Worker)');
    expect(specs?.kernelspecs.python?.display_name).toBe('Python (Pyodide)');
    expect(specs?.kernelspecs.python?.language).toBe('python');
  });

  it('stores notebooks in browser storage', async () => {
    const model = await services.contents.newUntitled({ type: 'notebook', path: '' });
    expect(model.path).toMatch(/\.ipynb$/);
    const listing = await services.contents.get('', { content: true });
    expect(listing.content.map((m: { path: string }) => m.path)).toContain(model.path);
    await services.contents.delete(model.path);
  });
});

describe('connect: ganymede, kernels in the page', () => {
  it('keeps notebooks on the server and runs the browser kernels', async () => {
    const { fetch, seen } = fakeServer();
    const backend = keep(
      await connect({
        kind: 'ganymede',
        url: 'https://ipad.example:8888',
        token: 't0k',
        kernels: 'page',
      }),
    );
    expect(backend.label).toBe('Ganymede');
    expect(backend.detail).toBe('ipad.example:8888, kernels in this page');

    const specs = backend.services.kernelspecs.specs;
    expect(specs?.default).toBe('cdp-browser');
    // Only the status check went to the server; kernels never do.
    expect(seen.map(s => new URL(s.url).pathname)).toEqual(['/api/status']);

    const contents = backend.services.contents.serverSettings;
    expect(contents.baseUrl).toBe('https://ipad.example:8888/');
    expect(contents.token).toBe('t0k');

    fetch.mockClear();
    await trustNotebook(backend, 'Io.ipynb');
    const req = fetch.mock.calls[0]![0] as Request;
    expect(req.url.split('?')[0]).toBe('https://ipad.example:8888/api/contents/Io.ipynb/trust');
    expect(req.headers.get('Authorization')).toBe('token t0k');
  });
});

describe('trustNotebook', () => {
  const lastRequest = (fetch: ReturnType<typeof vi.fn>) =>
    fetch.mock.calls[fetch.mock.calls.length - 1]![0] as Request;

  it('asks Ganymede to sign the notebook', async () => {
    const { fetch } = fakeServer();
    const backend = keep(await connect({ kind: 'ganymede', url: '', token: 'secret' }));
    fetch.mockClear();
    await trustNotebook(backend, 'moons/Galilean moons.ipynb');
    expect(fetch).toHaveBeenCalledTimes(1);
    const req = lastRequest(fetch);
    expect(req.method).toBe('POST');
    expect(req.url.split('?')[0]).toBe(
      `${window.location.origin}/api/contents/moons/Galilean%20moons.ipynb/trust`,
    );
    expect(req.headers.get('Authorization')).toBe('token secret');
  });

  it('reports a refusal', async () => {
    const { fetch } = fakeServer();
    const backend = keep(await connect({ kind: 'ganymede', url: '', token: 'secret' }));
    fetch.mockResolvedValueOnce(new Response('', { status: 404 }));
    await expect(trustNotebook(backend, 'gone.ipynb')).rejects.toThrow('404');
  });

  it('does nothing for the browser backend', async () => {
    const fetch = vi.fn();
    vi.stubGlobal('fetch', fetch);
    const { services } = fakeServices();
    await trustNotebook(fakeBackend(services, { kind: 'browser' }), 'Untitled.ipynb');
    expect(fetch).not.toHaveBeenCalled();
  });
});

describe('signedInHere', () => {
  it("asks this page's server for its status on the login cookie", async () => {
    const fetch = vi.fn(async () => new Response('{}', { status: 200 }));
    vi.stubGlobal('fetch', fetch);
    expect(await signedInHere()).toBe(true);
    const [url, init] = fetch.mock.calls[0] as unknown as [URL, RequestInit];
    expect(url.href).toBe(`${window.location.origin}/api/status`);
    expect(init.credentials).toBe('same-origin');
  });

  it('is false when the server refuses, or there is none', async () => {
    vi.stubGlobal(
      'fetch',
      vi.fn(async () => new Response('', { status: 403 })),
    );
    expect(await signedInHere()).toBe(false);
    vi.stubGlobal(
      'fetch',
      vi.fn(async () => Promise.reject(new TypeError('Failed to fetch'))),
    );
    expect(await signedInHere()).toBe(false);
  });
});

describe('saved config', () => {
  beforeEach(() => {
    localStorage.clear();
    sessionStorage.clear();
  });

  it('round-trips, with the token in sessionStorage only', () => {
    expect(loadConfig()).toBeUndefined();
    saveConfig({ kind: 'ganymede', url: 'https://x.example', token: 't' });
    expect(JSON.parse(localStorage.getItem('ganymede-ui:backend')!)).toEqual({
      kind: 'ganymede',
      url: 'https://x.example',
    });
    expect(sessionStorage.getItem('ganymede-ui:token')).toBe('t');
    expect(loadConfig()).toEqual({ kind: 'ganymede', url: 'https://x.example', token: 't' });
    saveConfig({ kind: 'browser' });
    expect(loadConfig()).toEqual({ kind: 'browser' });
    expect(sessionStorage.getItem('ganymede-ui:token')).toBeNull();
  });

  it('loads a server without its token once the tab is gone', () => {
    saveConfig({ kind: 'ganymede', url: 'https://x.example', token: 't', kernels: 'page' });
    sessionStorage.clear();
    expect(loadConfig()).toEqual({
      kind: 'ganymede',
      url: 'https://x.example',
      token: '',
      kernels: 'page',
    });
  });

  it('drops a token an older version left in localStorage', () => {
    localStorage.setItem(
      'ganymede-ui:backend',
      JSON.stringify({ kind: 'ganymede', url: 'https://x.example', token: 'old' }),
    );
    expect(loadConfig()).toEqual({ kind: 'ganymede', url: 'https://x.example', token: '' });
    expect(localStorage.getItem('ganymede-ui:backend')).not.toContain('old');
  });

  it('ignores a corrupt entry', () => {
    localStorage.setItem('ganymede-ui:backend', '{not json');
    expect(loadConfig()).toBeUndefined();
  });

  it('survives storage that throws', () => {
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
      throw new DOMException('quota', 'QuotaExceededError');
    });
    vi.spyOn(Storage.prototype, 'getItem').mockImplementation(() => {
      throw new DOMException('denied', 'SecurityError');
    });
    expect(() => saveConfig({ kind: 'browser' })).not.toThrow();
    expect(loadConfig()).toBeUndefined();
  });
});

describe('settingsFor: XSRF refresh (#1418)', () => {
  /** Posts through `settings.fetch` with no `_xsrf` cookie and returns the URLs fetched. */
  async function postUrls(make: () => ServerConnection.ISettings, url: string) {
    const { fetch } = fakeServer();
    const settings = make();
    await settings.fetch(new Request(url, { method: 'POST', body: '{}' }));
    return fetch.mock.calls.map(c => new Request(c[0]).url);
  }
  const origin = () => window.location.origin;

  it('gives the page’s own server on its cookie the XSRF fetch', async () => {
    const make = () => settingsFor(SAME_ORIGIN as never, origin());
    const urls = await postUrls(make, `${origin()}/api/x`);
    expect(urls[0]).toMatch(/\/\?_xsrf_refresh=\d+$/);
  });

  it('does not give it to a token connection', async () => {
    const make = () => settingsFor({ kind: 'ganymede', url: '', token: 't' }, origin());
    expect(await postUrls(make, `${origin()}/api/x`)).toEqual([`${origin()}/api/x`]);
  });

  it('does not give it to another server on a cookie', async () => {
    const make = () =>
      settingsFor({ kind: 'ganymede', url: 'https://k.example', token: '' }, origin());
    expect(await postUrls(make, 'https://k.example/api/x')).toEqual(['https://k.example/api/x']);
  });

  it('keeps a machine’s confined fetch', async () => {
    const make = () =>
      settingsFor({ kind: 'ganymede', url: '', token: '', machine: 'm1' }, origin());
    expect(await postUrls(make, `${origin()}/machines/m1/api/x`)).toEqual([
      `${origin()}/machines/m1/api/x`,
    ]);
    await expect(
      make().fetch(new Request(`${origin()}/api/x`, { method: 'POST' })),
    ).rejects.toThrow(/outside the machine/);
  });
});

describe('a machine that isn’t answering (#1224)', () => {
  const machine = { kind: 'ganymede', url: '', token: '', machine: 'mini-1' } as const;
  afterEach(() => vi.unstubAllGlobals());

  const failure = async (config: BackendConfig, answer: number | Error) => {
    vi.stubGlobal(
      'fetch',
      vi.fn(async () => {
        if (answer instanceof Error) throw answer;
        return new Response('', { status: answer });
      }),
    );
    return connect(config).then(
      () => undefined,
      (e: unknown) => e,
    );
  };

  it.each([404, 502, 504, new TypeError('Failed to fetch')])('is %s', async answer => {
    expect(await failure(machine, answer)).toBeInstanceOf(NotAnswering);
  });

  /** `api/status` answers, then every other request does `later`. */
  const startup = async (later: number | Error, kernels?: 'both') => {
    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL) => {
        const url = input instanceof Request ? input.url : String(input);
        if (url.includes('api/status')) return new Response('{}', { status: 200 });
        if (later instanceof Error) throw later;
        return new Response('', { status: later });
      }),
    );
    return connect({ ...machine, ...(kernels ? { kernels } : {}) }).then(
      b => b,
      (e: unknown) => e,
    );
  };

  it.each([502, 504, new TypeError('Failed to fetch')])(
    'is %s while the services start, and they are disposed',
    async later => {
      const dispose = vi.spyOn(ServiceManager.prototype, 'dispose');
      expect(await startup(later)).toBeInstanceOf(NotAnswering);
      expect(dispose).toHaveBeenCalled();
      dispose.mockRestore();
    },
  );

  it('is a 502 while services with kernels in the page too start', async () => {
    expect(await startup(502, 'both')).toBeInstanceOf(NotAnswering);
  });

  /** `api/kernelspecs` answers 404, and `api/status` `statuses` in turn. */
  const withoutSpecs = async (...statuses: number[]) => {
    vi.stubGlobal(
      'fetch',
      vi.fn(async (input: RequestInfo | URL) => {
        const url = input instanceof Request ? input.url : String(input);
        const status = url.includes('api/status') ? (statuses.shift() ?? 404) : 404;
        return new Response('{}', { status });
      }),
    );
    return connect(machine).then(
      b => b,
      (e: unknown) => e,
    );
  };

  it('is a mount that goes while the services start (404)', async () => {
    const e = await withoutSpecs(200);
    expect(e).toBeInstanceOf(NotAnswering);
    expect((e as NotAnswering).status).toBe(404);
  });

  it('is not a server without kernel specs', async () => {
    const backend = (await withoutSpecs(200, 200)) as Backend;
    expect(backend).not.toBeInstanceOf(Error);
    backend.services.dispose();
  });

  it('asks a machine that answers for its kernel specs once', async () => {
    const { seen } = fakeServer();
    const backend = keep(await connect(machine));
    expect(backend.services.kernelspecs.specs?.default).toBe('python3');
    expect(seen.filter(r => r.url.includes('/api/kernelspecs'))).toHaveLength(1);
  });

  it('leaves a server that is no machine alone when its kernel specs answer 502', async () => {
    const fetch = vi.fn(async (input: RequestInfo | URL) => {
      const url = input instanceof Request ? input.url : String(input);
      return new Response('{}', { status: url.includes('api/kernelspecs') ? 502 : 200 });
    });
    vi.stubGlobal('fetch', fetch);
    const backend = keep(await connect({ kind: 'ganymede', url: '', token: 'x' }));
    expect(backend.label).toBe('Ganymede');
  });

  it('is not a 500 while the services start', async () => {
    const backend = (await startup(500)) as Backend;
    expect(backend).not.toBeInstanceOf(Error);
    backend.services.dispose();
  });

  it.each([401, 403, 500])('is not %s', async status => {
    const e = await failure(machine, status);
    expect(e).toBeInstanceOf(Error);
    expect(e).not.toBeInstanceOf(NotAnswering);
  });

  it.each([404, 502, new TypeError('Failed to fetch')])(
    'is never a server that is no machine (%s)',
    async answer => {
      const e = await failure({ kind: 'ganymede', url: '', token: 'x' }, answer);
      expect(e).toBeInstanceOf(Error);
      expect(e).not.toBeInstanceOf(NotAnswering);
    },
  );
});
