import { ServerConnection } from '@jupyterlab/services';
import { renderHook, waitFor } from '@testing-library/react';
import { describe, expect, it, vi } from 'vitest';
import { fakeBackend, fakeServices } from '../test/fakes';
import {
  describeServerCapabilities,
  isMountedBaseUrl,
  probeServerCapabilities,
  useServerCapabilities,
  type ServerCapabilities,
} from './server-capabilities';

type RouteHandler = (req: Request, path: string) => Response | Promise<Response>;

function server(handler: RouteHandler, baseUrl = 'http://127.0.0.1:8888/') {
  const seen: { method: string; path: string; signal?: AbortSignal }[] = [];
  const fetch = vi.fn(async (input: RequestInfo | URL, init?: RequestInit) => {
    const req = input instanceof Request ? input : new Request(input, init);
    const url = new URL(req.url);
    seen.push({
      method: req.method,
      path: url.pathname,
      signal: init?.signal ?? req.signal,
    });
    return handler(req, url.pathname);
  });
  const settings = ServerConnection.makeSettings({
    baseUrl,
    token: 't',
    fetch: fetch as unknown as typeof globalThis.fetch,
  });
  return { settings, seen, fetch };
}

const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });

const notFound = () => json({ message: 'Not Found', reason: null }, 404);

describe('isMountedBaseUrl', () => {
  it('recognizes connected machine mount URLs and ignores direct servers', () => {
    expect(isMountedBaseUrl('http://127.0.0.1:8123/machines/mini-1/')).toBe(true);
    expect(isMountedBaseUrl('http://127.0.0.1:8123/machines/mini-1')).toBe(true);
    expect(
      isMountedBaseUrl('https://host.local/machines/3f2b8c1e-aaaa-4bbb-8ccc-0123456789ab/'),
    ).toBe(true);
    expect(isMountedBaseUrl('/machines/mini-1/')).toBe(true);
    expect(isMountedBaseUrl('/machines/mini-1')).toBe(true);
    expect(isMountedBaseUrl('http://127.0.0.1:8888/')).toBe(false);
    expect(isMountedBaseUrl('http://127.0.0.1:8888/lab/')).toBe(false);
    expect(isMountedBaseUrl('https://hub.example/user/alice/')).toBe(false);
  });
});

describe('probeServerCapabilities', () => {
  it('identifies a current Ganymede server with only two clean GET requests', async () => {
    const { settings, seen } = server((_req, path) => {
      if (path === '/api/collaboration/rooms') return json({ rooms: [] });
      if (path === '/api/metrics/v1') return json({ rss: 1024, limits: {}, cpu_percent: 0 });
      return notFound();
    });

    const caps = await probeServerCapabilities(settings);
    expect(caps).toEqual({
      serverKind: 'ganymede',
      roomsList: true,
      collaboration: true,
      resourceUsage: true,
    });
    expect(seen.every(r => r.method === 'GET')).toBe(true);
    expect(seen.map(r => r.path).sort()).toEqual(['/api/collaboration/rooms', '/api/metrics/v1']);
  });

  it('identifies stock jupyter_server without extensions via read-only GETs', async () => {
    const { settings, seen } = server(() => notFound());

    const caps = await probeServerCapabilities(settings);
    expect(caps).toEqual({
      serverKind: 'jupyter',
      roomsList: false,
      collaboration: false,
      resourceUsage: false,
    });
    expect(seen.every(r => r.method === 'GET')).toBe(true);
    expect(seen.map(r => r.path)).toEqual([
      '/api/collaboration/rooms',
      '/api/metrics/v1',
      '/api/collaboration/session/_probe',
    ]);
  });

  it('identifies jupyter_server with jupyter-collaboration (405 on GET session)', async () => {
    const { settings, seen } = server((_req, path) => {
      if (path === '/api/collaboration/session/_probe') {
        return new Response('Method Not Allowed', { status: 405 });
      }
      return notFound();
    });

    const caps = await probeServerCapabilities(settings);
    expect(caps).toEqual({
      serverKind: 'jupyter',
      roomsList: false,
      collaboration: true,
      resourceUsage: false,
    });
    expect(seen.every(r => r.method === 'GET')).toBe(true);
    expect(seen.map(r => r.path)).toContain('/api/notebooks/run');
  });

  it('identifies jupyter_server with jupyter-collaboration and jupyter-resource-usage', async () => {
    const { settings } = server((_req, path) => {
      if (path === '/api/collaboration/session/_probe') {
        return new Response('', { status: 405 });
      }
      if (path === '/api/metrics/v1') {
        return json({ rss: 4096, limits: { memory: { rss: 0 } } });
      }
      return notFound();
    });

    expect(await probeServerCapabilities(settings)).toEqual({
      serverKind: 'jupyter',
      roomsList: false,
      collaboration: true,
      resourceUsage: true,
    });
  });

  it('identifies an older Ganymede server lacking /api/collaboration/rooms', async () => {
    const { settings } = server((_req, path) => {
      if (path === '/api/collaboration/session/_probe') {
        return new Response('', { status: 405 });
      }
      if (path === '/api/notebooks/run') {
        return new Response('', { status: 405 });
      }
      if (path === '/api/metrics/v1') {
        return json({ rss: 2048 });
      }
      return notFound();
    });

    expect(await probeServerCapabilities(settings)).toEqual({
      serverKind: 'ganymede',
      roomsList: false,
      collaboration: true,
      resourceUsage: true,
    });
  });

  it('skips /api/metrics/v1 through a connected machine mount and detects Ganymede vs Jupyter', async () => {
    const ganymede = server((_req, path) => {
      if (path === '/machines/m1/api/collaboration/rooms') return json({ rooms: [] });
      return notFound();
    }, 'http://127.0.0.1:1/machines/m1/');
    expect(await probeServerCapabilities(ganymede.settings)).toEqual({
      serverKind: 'ganymede',
      roomsList: true,
      collaboration: true,
      resourceUsage: null,
    });
    expect(ganymede.seen.map(r => r.path)).toEqual(['/machines/m1/api/collaboration/rooms']);

    const jupyter = server(() => notFound(), 'http://127.0.0.1:1/machines/m2/');
    expect(await probeServerCapabilities(jupyter.settings)).toEqual({
      serverKind: 'jupyter',
      roomsList: false,
      collaboration: false,
      resourceUsage: null,
    });
    expect(jupyter.seen.map(r => r.path)).toEqual([
      '/machines/m2/api/collaboration/rooms',
      '/machines/m2/api/collaboration/session/_probe',
    ]);
  });

  it('returns unknown without throwing on network errors, 500, 403, or unexpected 200 HTML', async () => {
    const net = server(() => Promise.reject(new TypeError('Failed to fetch')));
    expect(await probeServerCapabilities(net.settings)).toEqual({
      serverKind: 'unknown',
      roomsList: null,
      collaboration: null,
      resourceUsage: null,
    });

    const err500 = server(() => new Response('boom', { status: 500 }));
    expect(await probeServerCapabilities(err500.settings)).toEqual({
      serverKind: 'unknown',
      roomsList: null,
      collaboration: null,
      resourceUsage: null,
    });

    const auth403 = server(() => new Response('Forbidden', { status: 403 }));
    expect(await probeServerCapabilities(auth403.settings)).toEqual({
      serverKind: 'unknown',
      roomsList: null,
      collaboration: null,
      resourceUsage: null,
    });

    // Reverse proxy returning 200 HTML (SPA fallback) or empty JSON is indeterminate, not false.
    const html200 = server(() => new Response('<html></html>', { status: 200 }));
    expect(await probeServerCapabilities(html200.settings)).toEqual({
      serverKind: 'unknown',
      roomsList: null,
      collaboration: null,
      resourceUsage: null,
    });

    // SPA HTML 200 on PUT/POST-only method probes must be indeterminate (`null`), never `true`.
    const spaSession = server((_req, path) => {
      if (path === '/api/collaboration/session/_probe') {
        return new Response('<html>login</html>', {
          status: 200,
          headers: { 'Content-Type': 'text/html' },
        });
      }
      return notFound();
    });
    expect(await probeServerCapabilities(spaSession.settings)).toEqual({
      serverKind: 'unknown',
      roomsList: false,
      collaboration: null,
      resourceUsage: false,
    });

    const spaRun = server((_req, path) => {
      if (path === '/api/collaboration/session/_probe') {
        return new Response('', { status: 405 });
      }
      if (path === '/api/notebooks/run') {
        return new Response('<html>login</html>', {
          status: 200,
          headers: { 'Content-Type': 'text/html' },
        });
      }
      return notFound();
    });
    expect(await probeServerCapabilities(spaRun.settings)).toEqual({
      serverKind: 'unknown',
      roomsList: false,
      collaboration: true,
      resourceUsage: false,
    });
  });

  it('honors AbortSignal before and during probing without throwing', async () => {
    const preAborted = new AbortController();
    preAborted.abort();
    const { settings, seen } = server(() => notFound());
    expect(await probeServerCapabilities(settings, { signal: preAborted.signal })).toEqual({
      serverKind: 'unknown',
      roomsList: null,
      collaboration: null,
      resourceUsage: null,
    });
    expect(seen).toHaveLength(0);

    const mid = new AbortController();
    const midServer = server((_req, path) => {
      if (path === '/api/collaboration/rooms') {
        mid.abort();
        return notFound();
      }
      return notFound();
    });
    expect(await probeServerCapabilities(midServer.settings, { signal: mid.signal })).toEqual({
      serverKind: 'unknown',
      roomsList: null,
      collaboration: null,
      resourceUsage: null,
    });
    expect(midServer.seen.map(r => r.path)).not.toContain('/api/collaboration/session/_probe');
  });
});

describe('describeServerCapabilities', () => {
  it('returns concise descriptions for Jupyter servers and nothing for Ganymede or unknown', () => {
    const base: ServerCapabilities = {
      serverKind: 'jupyter',
      roomsList: false,
      collaboration: false,
      resourceUsage: false,
    };
    expect(describeServerCapabilities(base)).toBe(
      'Connected to a Jupyter server (live editing isn’t available; edits save directly).',
    );
    expect(describeServerCapabilities({ ...base, collaboration: true })).toBe(
      'Connected to a Jupyter server with live editing.',
    );
    expect(describeServerCapabilities({ ...base, collaboration: null })).toBe(
      'Connected to a Jupyter server.',
    );
    expect(describeServerCapabilities({ ...base, serverKind: 'ganymede' })).toBeUndefined();
    expect(describeServerCapabilities({ ...base, serverKind: 'unknown' })).toBeUndefined();
    expect(describeServerCapabilities(undefined)).toBeUndefined();
  });
});

describe('useServerCapabilities', () => {
  it('skips probing for the browser backend and probes HTTP server backends', async () => {
    const browser = fakeServices();
    const { result: browserRes } = renderHook(() =>
      useServerCapabilities(fakeBackend(browser.services, { kind: 'browser' })),
    );
    expect(browserRes.current).toBeUndefined();

    const fake = fakeServices();
    const { settings } = server(() => notFound());
    (fake.services as { serverSettings: ServerConnection.ISettings }).serverSettings = settings;
    const backend = fakeBackend(fake.services);

    const { result } = renderHook(() => useServerCapabilities(backend));
    await waitFor(() =>
      expect(result.current).toEqual({
        serverKind: 'jupyter',
        roomsList: false,
        collaboration: false,
        resourceUsage: false,
      }),
    );
  });

  it('clears previous capabilities synchronously on backend switch and aborts in-flight probes (#706)', async () => {
    const fake1 = fakeServices();
    const s1 = server(() => notFound(), 'http://127.0.0.1:8888/');
    (fake1.services as { serverSettings: ServerConnection.ISettings }).serverSettings = s1.settings;
    const jupyterBackend = fakeBackend(fake1.services, {
      kind: 'ganymede',
      url: 'http://127.0.0.1:8888',
      token: 't1',
    });

    const signals2: AbortSignal[] = [];
    let release2: (() => void) | undefined;
    const fake2 = fakeServices();
    const s2 = server((req, path) => {
      if (req.signal) signals2.push(req.signal);
      return new Promise<Response>(resolve => {
        const done = () =>
          resolve(
            path === '/api/collaboration/rooms'
              ? json({ rooms: [] })
              : path === '/api/metrics/v1'
                ? json({ rss: 512 })
                : notFound(),
          );
        if (path === '/api/collaboration/rooms') release2 = done;
        else done();
      });
    }, 'http://127.0.0.1:9999/');
    (fake2.services as { serverSettings: ServerConnection.ISettings }).serverSettings = s2.settings;
    const ganymedeBackend = fakeBackend(fake2.services, {
      kind: 'ganymede',
      url: 'http://127.0.0.1:9999',
      token: 't2',
    });

    const fake3 = fakeServices();
    const browserBackend = fakeBackend(fake3.services, { kind: 'browser' });

    const observed: (ServerCapabilities | undefined)[] = [];
    const { result, rerender } = renderHook(
      ({ b }) => {
        const caps = useServerCapabilities(b);
        observed.push(caps);
        return caps;
      },
      { initialProps: { b: jupyterBackend } },
    );

    await waitFor(() => expect(result.current?.serverKind).toBe('jupyter'));

    // Switching to another server must not bleed the old capabilities even for one render.
    observed.length = 0;
    rerender({ b: ganymedeBackend });
    expect(observed[0]).toBeUndefined();
    expect(result.current).toBeUndefined();

    // Switching again while backend 2's probe is still in flight aborts it and stays undefined.
    await waitFor(() => expect(signals2.length).toBeGreaterThan(0));
    rerender({ b: browserBackend });
    expect(result.current).toBeUndefined();
    expect(signals2.every(sig => sig.aborted)).toBe(true);

    // Late resolution from the aborted probe must not leak into state.
    release2?.();
    await Promise.resolve();
    expect(result.current).toBeUndefined();
  });
});
