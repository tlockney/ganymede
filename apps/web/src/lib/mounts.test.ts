import { createElement } from 'react';
import { act, render, waitFor } from '@testing-library/react';
import { ServerConnection } from '@jupyterlab/services';
import { Stream } from '@lumino/signaling';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { fakeBackend, fakeServices } from '../test/fakes';
import {
  MOUNTS_EVENT_SCHEMA,
  type Mount,
  type MountEvent,
  applyMountEvent,
  diffMounts,
  fetchMounts,
  isValidMountName,
  mountsSettings,
  openMountEventsSocket,
  parseMountEvent,
  parseMounts,
  pickWritableMount,
  resolveWritableRoot,
  useMounts,
} from './mounts';

class FakeSocket {
  static instances: FakeSocket[] = [];
  readonly url: string;
  onopen: (() => void) | null = null;
  onmessage: ((ev: { data: unknown }) => void) | null = null;
  onerror: ((ev: unknown) => void) | null = null;
  onclose: (() => void) | null = null;
  closed = false;

  constructor(url: string) {
    this.url = url;
    FakeSocket.instances.push(this);
  }

  open() {
    this.onopen?.();
  }

  receive(data: unknown) {
    this.onmessage?.({ data: typeof data === 'string' ? data : JSON.stringify(data) });
  }

  close() {
    if (this.closed) return;
    this.closed = true;
    this.onclose?.();
  }
}

afterEach(() => {
  FakeSocket.instances = [];
  vi.useRealTimers();
});

describe('isValidMountName', () => {
  it('accepts safe single-segment names including spaces', () => {
    expect(isValidMountName('Ganymede')).toBe(true);
    expect(isValidMountName('On My iPad')).toBe(true);
    expect(isValidMountName('Work-2026')).toBe(true);
  });

  it('rejects empty, hidden, traversal, separator, colon, and null-byte names', () => {
    for (const bad of ['', '.', '..', '.hidden', 'a/b', 'a\\b', 'C:', 'bad\0name']) {
      expect(isValidMountName(bad), JSON.stringify(bad)).toBe(false);
    }
  });
});

describe('parseMounts', () => {
  it('parses valid public mount entries and deduplicates case-insensitively', () => {
    expect(
      parseMounts([
        { name: 'Archive', writable: false },
        { name: 'Ganymede', writable: true },
        { name: 'ganymede', writable: false },
      ]),
    ).toEqual([
      { name: 'Archive', writable: false },
      { name: 'Ganymede', writable: true },
    ]);
  });

  it('returns an empty array for [] and null for non-array payloads', () => {
    expect(parseMounts([])).toEqual([]);
    expect(parseMounts(null)).toBeNull();
    expect(parseMounts({})).toBeNull();
    expect(parseMounts('not-an-array')).toBeNull();
  });

  it('drops malformed or traversal entries without throwing', () => {
    expect(
      parseMounts([
        null,
        { name: '../escape', writable: true },
        { name: '.hidden', writable: true },
        { name: 'MissingFlag' },
        { name: 'Work', writable: true },
      ]),
    ).toEqual([{ name: 'Work', writable: true }]);
  });
});

describe('parseMountEvent', () => {
  it('parses added and removed events matching the Ganymede mounts schema', () => {
    expect(
      parseMountEvent({
        __schema__: MOUNTS_EVENT_SCHEMA,
        __schema_version__: 1,
        action: 'added',
        name: 'Work',
        writable: true,
      }),
    ).toEqual({ action: 'added', name: 'Work', writable: true });

    expect(
      parseMountEvent({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'removed',
        name: 'Archive',
        writable: false,
      }),
    ).toEqual({ action: 'removed', name: 'Archive', writable: false });
  });

  it('ignores unrelated schemas, unknown actions, and unsafe names', () => {
    expect(
      parseMountEvent({
        __schema__: 'https://ganymede-server.com/events/write/v1',
        action: 'added',
        name: 'Work',
        writable: true,
      }),
    ).toBeNull();
    expect(
      parseMountEvent({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'renamed',
        name: 'Work',
        writable: true,
      }),
    ).toBeNull();
    expect(
      parseMountEvent({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'added',
        name: '../etc',
        writable: true,
      }),
    ).toBeNull();
    expect(parseMountEvent(null)).toBeNull();
  });
});

describe('fetchMounts', () => {
  it('fetches GET /api/mounts and parses the JSON array', async () => {
    const requested: string[] = [];
    const settings = ServerConnection.makeSettings({
      baseUrl: 'http://127.0.0.1:8888/',
      token: 'secret',
      fetch: (async (input: RequestInfo) => {
        requested.push(typeof input === 'string' ? input : input.url);
        return new Response(
          JSON.stringify([
            { name: 'Ganymede', writable: true },
            { name: 'ReadOnly', writable: false },
          ]),
          { status: 200 },
        );
      }) as typeof fetch,
    });
    expect(await fetchMounts(settings)).toEqual([
      { name: 'Ganymede', writable: true },
      { name: 'ReadOnly', writable: false },
    ]);
    expect(requested[0]).toMatch(/^http:\/\/127\.0\.0\.1:8888\/api\/mounts/);
  });

  it('returns [] on 200 [] (single-root Ganymede v0.19+ or empty multi-root)', async () => {
    const settings = ServerConnection.makeSettings({
      baseUrl: 'http://127.0.0.1:8888/',
      fetch: (async () => new Response('[]', { status: 200 })) as typeof fetch,
    });
    expect(await fetchMounts(settings)).toEqual([]);
  });

  it('returns null gracefully on 404, 500, invalid JSON, or network error', async () => {
    const forStatus = (status: number, body = 'not found') =>
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:8888/',
        fetch: (async () => new Response(body, { status })) as typeof fetch,
      });
    expect(await fetchMounts(forStatus(404))).toBeNull();
    expect(await fetchMounts(forStatus(500))).toBeNull();
    expect(await fetchMounts(forStatus(200, 'not-json'))).toBeNull();
    expect(await fetchMounts(forStatus(200, '{"message":"ok"}'))).toBeNull();

    const failing = ServerConnection.makeSettings({
      baseUrl: 'http://127.0.0.1:8888/',
      fetch: (async () => {
        throw new TypeError('Failed to fetch');
      }) as typeof fetch,
    });
    expect(await fetchMounts(failing)).toBeNull();
  });
});

describe('mountsSettings', () => {
  it('returns undefined for browser backends and prefers contents.serverSettings for page kernels', () => {
    const fake = fakeServices();
    expect(mountsSettings(undefined)).toBeUndefined();
    expect(mountsSettings(fakeBackend(fake.services, { kind: 'browser' }))).toBeUndefined();

    const realSettings = ServerConnection.makeSettings({ baseUrl: 'http://ganymede.local/' });
    const liteSettings = ServerConnection.makeSettings({ baseUrl: 'http://lite.local/' });
    (fake.services as unknown as { serverSettings: ServerConnection.ISettings }).serverSettings =
      liteSettings;
    (fake.contents as unknown as { serverSettings: ServerConnection.ISettings }).serverSettings =
      realSettings;
    const backend = fakeBackend(fake.services, {
      kind: 'ganymede',
      url: 'http://ganymede.local',
      token: 't',
      kernels: 'page',
    });
    expect(mountsSettings(backend)).toBe(realSettings);
  });
});

describe('pickWritableMount and resolveWritableRoot', () => {
  it('prefers writable Ganymede, else first writable mount, else null', () => {
    expect(
      pickWritableMount([
        { name: 'Archive', writable: false },
        { name: 'Work', writable: true },
        { name: 'Ganymede', writable: true },
      ]),
    ).toBe('Ganymede');
    expect(
      pickWritableMount([
        { name: 'Archive', writable: false },
        { name: 'Ganymede', writable: false },
        { name: 'Work', writable: true },
      ]),
    ).toBe('Work');
    expect(pickWritableMount([{ name: 'Archive', writable: false }])).toBeNull();
    expect(pickWritableMount([])).toBeNull();
    expect(pickWritableMount(null)).toBeNull();
  });

  it('resolves single-root writable "" to "" and read-only virtual root to writable mount', async () => {
    const single = fakeServices({ '': [] });
    expect(await resolveWritableRoot(single.services.contents)).toBe('');
    expect(await resolveWritableRoot(single.services.contents, [])).toBe('');

    const multi = fakeServices({
      '': [
        { name: 'Archive', type: 'directory', writable: false },
        { name: 'Work', type: 'directory', writable: true },
        { name: 'Ganymede', type: 'directory', writable: true },
      ],
    });
    const origGet = multi.contents.get;
    multi.contents.get = vi.fn(async (path: string) => {
      const res = await origGet(path);
      return path === '' ? { ...res, writable: false } : res;
    });
    expect(await resolveWritableRoot(multi.services.contents)).toBe('Ganymede');
    expect(await resolveWritableRoot(multi.services.contents, [])).toBeNull();
  });
});

describe('openMountEventsSocket', () => {
  it('forwards mount events, ignores non-mount/invalid frames, and closes cleanly', () => {
    const received: MountEvent[] = [];
    const settings = ServerConnection.makeSettings({
      baseUrl: 'http://127.0.0.1:8888/',
      wsUrl: 'ws://127.0.0.1:8888/',
      token: 'tok',
      appendToken: true,
      WebSocket: FakeSocket as unknown as typeof WebSocket,
    });
    const dispose = openMountEventsSocket(settings, e => received.push(e));
    expect(FakeSocket.instances).toHaveLength(1);
    const ws = FakeSocket.instances[0]!;
    expect(ws.url).toBe('ws://127.0.0.1:8888/api/events/subscribe?token=tok');

    ws.open();
    ws.receive('not-json');
    ws.receive({ __schema__: 'other', action: 'added', name: 'X', writable: true });
    ws.receive({
      __schema__: MOUNTS_EVENT_SCHEMA,
      action: 'added',
      name: 'Work',
      writable: true,
    });
    expect(received).toEqual([{ action: 'added', name: 'Work', writable: true }]);

    dispose();
    expect(ws.closed).toBe(true);
    // Does not reconnect after dispose.
    expect(FakeSocket.instances).toHaveLength(1);
  });

  it('does not reconnect when the socket never opened, and reconnects after an open drop', () => {
    vi.useFakeTimers();
    const settings = ServerConnection.makeSettings({
      baseUrl: 'http://127.0.0.1:8888/',
      wsUrl: 'ws://127.0.0.1:8888/',
      WebSocket: FakeSocket as unknown as typeof WebSocket,
    });

    // Endpoint unavailable (closes before ever opening): no reconnect loop.
    const disposeUnavailable = openMountEventsSocket(settings, vi.fn());
    expect(FakeSocket.instances).toHaveLength(1);
    FakeSocket.instances[0]!.close();
    vi.advanceTimersByTime(60_000);
    expect(FakeSocket.instances).toHaveLength(1);
    disposeUnavailable();

    // Established socket drops: reconnects with backoff and triggers onReconnect.
    FakeSocket.instances = [];
    const onReconnect = vi.fn();
    const disposeLive = openMountEventsSocket(settings, vi.fn(), onReconnect);
    expect(FakeSocket.instances).toHaveLength(1);
    FakeSocket.instances[0]!.open();
    expect(onReconnect).not.toHaveBeenCalled();

    FakeSocket.instances[0]!.close();
    vi.advanceTimersByTime(1_000);
    expect(FakeSocket.instances).toHaveLength(2);
    FakeSocket.instances[1]!.open();
    expect(onReconnect).toHaveBeenCalledOnce();
    disposeLive();
  });

  it('handles a WebSocket constructor that throws without crashing', () => {
    const settings = ServerConnection.makeSettings({
      baseUrl: 'http://127.0.0.1:8888/',
      wsUrl: 'ws://127.0.0.1:8888/',
      WebSocket: class {
        constructor() {
          throw new Error('blocked');
        }
      } as unknown as typeof WebSocket,
    });
    expect(() => openMountEventsSocket(settings, vi.fn())()).not.toThrow();
  });

  it('retries initial handshake failures when retryInitial is set, calls onReconnect, and ignores stale socket close', () => {
    vi.useFakeTimers();
    const settings = ServerConnection.makeSettings({
      baseUrl: 'http://127.0.0.1:8888/',
      wsUrl: 'ws://127.0.0.1:8888/',
      WebSocket: FakeSocket as unknown as typeof WebSocket,
    });
    const onReconnect = vi.fn();
    const dispose = openMountEventsSocket(settings, vi.fn(), onReconnect, globalThis, {
      retryInitial: true,
    });
    expect(FakeSocket.instances).toHaveLength(1);
    const first = FakeSocket.instances[0]!;
    const staleFirstClose = first.onclose!;
    // Transient initial handshake failure before open still schedules retry.
    first.close();
    vi.advanceTimersByTime(1_000);
    expect(FakeSocket.instances).toHaveLength(2);
    const second = FakeSocket.instances[1]!;
    second.open();
    expect(onReconnect).toHaveBeenCalledOnce();

    // Delayed close callback from stale first socket must NOT detach second or spawn a third socket.
    staleFirstClose();
    vi.advanceTimersByTime(60_000);
    expect(FakeSocket.instances).toHaveLength(2);
    expect(second.onclose).not.toBeNull();

    dispose();
  });

  it('calls onGiveUp when constructor throws or non-retrying socket fails before open', () => {
    const onGiveUpThrow = vi.fn();
    const throwing = ServerConnection.makeSettings({
      baseUrl: 'http://127.0.0.1:8888/',
      wsUrl: 'ws://127.0.0.1:8888/',
      WebSocket: class {
        constructor() {
          throw new Error('blocked');
        }
      } as unknown as typeof WebSocket,
    });
    openMountEventsSocket(throwing, vi.fn(), undefined, globalThis, {
      retryInitial: true,
      onGiveUp: onGiveUpThrow,
    })();
    expect(onGiveUpThrow).toHaveBeenCalledOnce();

    const onGiveUpClosed = vi.fn();
    const normal = ServerConnection.makeSettings({
      baseUrl: 'http://127.0.0.1:8888/',
      wsUrl: 'ws://127.0.0.1:8888/',
      WebSocket: FakeSocket as unknown as typeof WebSocket,
    });
    const dispose = openMountEventsSocket(normal, vi.fn(), undefined, globalThis, {
      onGiveUp: onGiveUpClosed,
    });
    FakeSocket.instances[0]!.close();
    expect(onGiveUpClosed).toHaveBeenCalledOnce();
    dispose();
  });
});

describe('useMounts', () => {
  function Probe({
    backend,
    onEvent,
    onValue,
  }: {
    backend: ReturnType<typeof fakeBackend> | undefined;
    onEvent?: (e: MountEvent) => void;
    onValue(m: Mount[] | null): void;
  }) {
    const mounts = useMounts(backend, onEvent);
    onValue(mounts);
    return null;
  }

  it('fetches mounts and reloads on services.events.stream mount events', async () => {
    let list: Mount[] = [{ name: 'Ganymede', writable: true }];
    const fake = fakeServices({ '': [] });
    const stream = new Stream<unknown, unknown>({});
    (fake.services as unknown as { events: { stream: typeof stream } }).events = { stream };
    (fake.services as unknown as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:8888/',
        fetch: (async () => new Response(JSON.stringify(list), { status: 200 })) as typeof fetch,
      });
    const backend = fakeBackend(fake.services);
    const seen: (Mount[] | null)[] = [];
    const events: MountEvent[] = [];

    const { unmount } = render(
      createElement(Probe, {
        backend,
        onEvent: (e: MountEvent) => events.push(e),
        onValue: (m: Mount[] | null) => seen.push(m),
      }),
    );
    await waitFor(() => expect(seen.at(-1)).toEqual([{ name: 'Ganymede', writable: true }]));

    list = [
      { name: 'Ganymede', writable: true },
      { name: 'Work', writable: true },
    ];
    act(() => {
      stream.emit({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'added',
        name: 'Work',
        writable: true,
      });
    });

    await waitFor(() =>
      expect(seen.at(-1)).toEqual([
        { name: 'Ganymede', writable: true },
        { name: 'Work', writable: true },
      ]),
    );
    expect(events).toEqual([{ action: 'added', name: 'Work', writable: true }]);

    // Clean teardown: events after unmount are ignored.
    unmount();
    act(() => {
      stream.emit({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'removed',
        name: 'Work',
        writable: true,
      });
    });
    expect(events).toHaveLength(1);
  });

  it('uses fallback WebSocket in kernels: page mode, and skips it on 404', async () => {
    let list: Mount[] = [{ name: 'Ganymede', writable: true }];
    const makePageBackend = (status: number) => {
      const fake = fakeServices({ '': [] });
      const localStream = new Stream<unknown, unknown>({});
      (fake.services as unknown as { events: { stream: typeof localStream } }).events = {
        stream: localStream,
      };
      (fake.contents as unknown as { serverSettings: ServerConnection.ISettings }).serverSettings =
        ServerConnection.makeSettings({
          baseUrl: 'http://127.0.0.1:8888/',
          wsUrl: 'ws://127.0.0.1:8888/',
          WebSocket: FakeSocket as unknown as typeof WebSocket,
          fetch: (async () =>
            status === 200
              ? new Response(JSON.stringify(list), { status: 200 })
              : new Response('not found', { status })) as typeof fetch,
        });
      return fakeBackend(fake.services, {
        kind: 'ganymede',
        url: 'http://127.0.0.1:8888',
        token: '',
        kernels: 'page',
      });
    };

    // 404: never opens fallback WebSocket.
    const seen404: (Mount[] | null)[] = [];
    const first = render(
      createElement(Probe, {
        backend: makePageBackend(404),
        onValue: (m: Mount[] | null) => seen404.push(m),
      }),
    );
    await waitFor(() => expect(seen404.length).toBeGreaterThanOrEqual(1));
    await act(async () => {
      await Promise.resolve();
    });
    expect(FakeSocket.instances).toHaveLength(0);
    first.unmount();

    // 200 in kernels: 'page' mode: opens fallback WebSocket and reloads on events + reconnect.
    const seen: (Mount[] | null)[] = [];
    const events: MountEvent[] = [];
    const { unmount } = render(
      createElement(Probe, {
        backend: makePageBackend(200),
        onEvent: (e: MountEvent) => events.push(e),
        onValue: (m: Mount[] | null) => seen.push(m),
      }),
    );
    await waitFor(() => expect(FakeSocket.instances).toHaveLength(1));
    const ws = FakeSocket.instances[0]!;
    ws.open();

    list = [
      { name: 'Ganymede', writable: true },
      { name: 'Work', writable: true },
    ];
    act(() => {
      ws.receive({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'added',
        name: 'Work',
        writable: true,
      });
    });
    await waitFor(() => expect(seen.at(-1)).toHaveLength(2));
    expect(events).toEqual([{ action: 'added', name: 'Work', writable: true }]);

    unmount();
    expect(ws.closed).toBe(true);
  });

  it('recovers fallback WebSocket in kernels: page mode after a transient initial handshake failure', async () => {
    let list: Mount[] = [{ name: 'Ganymede', writable: true }];
    let throwOnce = true;
    class FlakySocket extends FakeSocket {
      constructor(url: string) {
        if (throwOnce) {
          throwOnce = false;
          throw new Error('transient blocked');
        }
        super(url);
      }
    }
    const fake = fakeServices({ '': [] });
    (fake.contents as unknown as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:8888/',
        wsUrl: 'ws://127.0.0.1:8888/',
        WebSocket: FlakySocket as unknown as typeof WebSocket,
        fetch: (async () => new Response(JSON.stringify(list), { status: 200 })) as typeof fetch,
      });
    const backend = fakeBackend(fake.services, {
      kind: 'ganymede',
      url: 'http://127.0.0.1:8888',
      token: '',
      kernels: 'page',
    });

    const seen: (Mount[] | null)[] = [];
    const events: MountEvent[] = [];
    const { unmount } = render(
      createElement(Probe, {
        backend,
        onEvent: (e: MountEvent) => events.push(e),
        onValue: (m: Mount[] | null) => seen.push(m),
      }),
    );
    await waitFor(() => expect(seen.at(-1)).toEqual([{ name: 'Ganymede', writable: true }]));
    // First constructor threw, clearing closeFallbackSocket so next load re-opens it.
    expect(FakeSocket.instances).toHaveLength(0);

    vi.useFakeTimers();
    try {
      act(() => window.dispatchEvent(new Event('focus')));
      await act(async () => {
        await Promise.resolve();
        await Promise.resolve();
      });
      expect(FakeSocket.instances).toHaveLength(1);

      // Initial WS closes before opening: retryInitial reconnects and reconciles.
      list = [
        { name: 'Ganymede', writable: true },
        { name: 'Work', writable: true },
      ];
      act(() => FakeSocket.instances[0]!.close());
      act(() => {
        vi.advanceTimersByTime(1_000);
      });
      expect(FakeSocket.instances).toHaveLength(2);
      await act(async () => {
        FakeSocket.instances[1]!.open();
        await Promise.resolve();
        await Promise.resolve();
      });
      expect(seen.at(-1)).toEqual([
        { name: 'Ganymede', writable: true },
        { name: 'Work', writable: true },
      ]);
      expect(events).toEqual([{ action: 'added', name: 'Work', writable: true }]);
    } finally {
      vi.useRealTimers();
    }

    unmount();
  });

  it('aborts in-flight fetch on backend switch and never leaks prior backend mounts', async () => {
    let resolveA!: (res: Response) => void;
    let signalA: AbortSignal | undefined;
    const fakeA = fakeServices({ '': [] });
    (fakeA.services as unknown as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://a.local/',
        WebSocket: FakeSocket as unknown as typeof WebSocket,
        fetch: ((input: RequestInfo, init?: RequestInit) => {
          signalA = input instanceof Request ? input.signal : (init?.signal ?? undefined);
          return new Promise<Response>(r => {
            resolveA = r;
          });
        }) as typeof fetch,
      });
    const backendA = fakeBackend(fakeA.services, {
      kind: 'ganymede',
      url: 'http://a.local',
      token: '',
    });

    const fakeB = fakeServices({ '': [] });
    (fakeB.services as unknown as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://b.local/',
        WebSocket: FakeSocket as unknown as typeof WebSocket,
        fetch: (async () =>
          new Response(JSON.stringify([{ name: 'OnlyB', writable: true }]), {
            status: 200,
          })) as typeof fetch,
      });
    const backendB = fakeBackend(fakeB.services, {
      kind: 'ganymede',
      url: 'http://b.local',
      token: '',
    });

    // 1. Switch while A's fetch is still in-flight: signalA aborts and A's late response is ignored.
    const seen: (Mount[] | null)[] = [];
    const { rerender, unmount } = render(
      createElement(Probe, { backend: backendA, onValue: (m: Mount[] | null) => seen.push(m) }),
    );
    await waitFor(() => expect(signalA).toBeDefined());
    rerender(
      createElement(Probe, { backend: backendB, onValue: (m: Mount[] | null) => seen.push(m) }),
    );
    expect(signalA?.aborted).toBe(true);
    act(() => {
      resolveA(new Response(JSON.stringify([{ name: 'StaleA', writable: true }]), { status: 200 }));
    });
    await waitFor(() => expect(seen.at(-1)).toEqual([{ name: 'OnlyB', writable: true }]));

    // 2. Switch from settled B to a fresh backend C: very first render for C sees null, not B's mounts.
    const fakeC = fakeServices({ '': [] });
    const backendC = fakeBackend(fakeC.services, { kind: 'browser' });
    seen.length = 0;
    rerender(
      createElement(Probe, { backend: backendC, onValue: (m: Mount[] | null) => seen.push(m) }),
    );
    expect(seen[0]).toBeNull();
    unmount();
  });

  it('resyncs on focus and visible visibilitychange, preserves mounts on transient 502, and clears on 404', async () => {
    let status = 200;
    let list: Mount[] = [{ name: 'Ganymede', writable: true }];
    let calls = 0;
    const fake = fakeServices({ '': [] });
    const stream = new Stream<unknown, unknown>({});
    (fake.services as unknown as { events: { stream: typeof stream } }).events = { stream };
    (fake.services as unknown as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:8888/',
        fetch: (async () => {
          calls += 1;
          return status === 200
            ? new Response(JSON.stringify(list), { status: 200 })
            : new Response('err', { status });
        }) as typeof fetch,
      });
    const backend = fakeBackend(fake.services);
    const seen: (Mount[] | null)[] = [];

    const { unmount } = render(
      createElement(Probe, { backend, onValue: (m: Mount[] | null) => seen.push(m) }),
    );
    await waitFor(() => expect(seen.at(-1)).toEqual([{ name: 'Ganymede', writable: true }]));
    expect(calls).toBe(1);

    // Transient 502 on focus keeps established mounts instead of wiping to null.
    status = 502;
    act(() => {
      window.dispatchEvent(new Event('focus'));
    });
    await waitFor(() => expect(calls).toBe(2));
    await act(async () => {
      await Promise.resolve();
    });
    expect(seen.at(-1)).toEqual([{ name: 'Ganymede', writable: true }]);

    // Recovery on visible visibilitychange picks up new mount list.
    status = 200;
    list = [
      { name: 'Ganymede', writable: true },
      { name: 'Work', writable: true },
    ];
    const origVisibility = Object.getOwnPropertyDescriptor(document, 'visibilityState');
    try {
      Object.defineProperty(document, 'visibilityState', { value: 'hidden', configurable: true });
      act(() => {
        document.dispatchEvent(new Event('visibilitychange'));
      });
      expect(calls).toBe(2); // ignored while hidden

      Object.defineProperty(document, 'visibilityState', { value: 'visible', configurable: true });
      act(() => {
        document.dispatchEvent(new Event('visibilitychange'));
      });
      await waitFor(() =>
        expect(seen.at(-1)).toEqual([
          { name: 'Ganymede', writable: true },
          { name: 'Work', writable: true },
        ]),
      );
      expect(calls).toBe(3);

      // Genuine 404 clears mounts to null and stops further focus resyncs.
      status = 404;
      act(() => {
        window.dispatchEvent(new Event('focus'));
      });
      await waitFor(() => expect(seen.at(-1)).toBeNull());
      expect(calls).toBe(4);
      act(() => {
        window.dispatchEvent(new Event('focus'));
      });
      expect(calls).toBe(4);
    } finally {
      if (origVisibility) Object.defineProperty(document, 'visibilityState', origVisibility);
      else delete (document as unknown as Record<string, unknown>).visibilityState;
    }

    // Cleanup on unmount removes listeners cleanly.
    unmount();
  });

  it('emits synthetic removed/added events on resync after missed events and zero removals on transient errors', async () => {
    let list: Mount[] = [
      { name: 'Ganymede', writable: true },
      { name: 'Notes', writable: true },
    ];
    let mode: 'ok' | '500' | 'network' = 'ok';
    let calls = 0;
    const fake = fakeServices({ '': [] });
    const stream = new Stream<unknown, unknown>({});
    (fake.services as unknown as { events: { stream: typeof stream } }).events = { stream };
    (fake.services as unknown as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:8888/',
        fetch: (async () => {
          calls += 1;
          if (mode === 'network') throw new TypeError('offline');
          if (mode === '500') return new Response('err', { status: 500 });
          return new Response(JSON.stringify(list), { status: 200 });
        }) as typeof fetch,
      });
    const backend = fakeBackend(fake.services);
    const seen: (Mount[] | null)[] = [];
    const events: MountEvent[] = [];

    const { unmount } = render(
      createElement(Probe, {
        backend,
        onEvent: (e: MountEvent) => events.push(e),
        onValue: (m: Mount[] | null) => seen.push(m),
      }),
    );
    await waitFor(() => expect(seen.at(-1)).toHaveLength(2));
    expect(events).toEqual([]);

    // Transient 500 and network failure on resync emit ZERO synthetic removed events.
    mode = '500';
    act(() => window.dispatchEvent(new Event('online')));
    await waitFor(() => expect(calls).toBe(2));
    mode = 'network';
    act(() => window.dispatchEvent(new Event('online')));
    await waitFor(() => expect(calls).toBe(3));
    await act(async () => {
      await Promise.resolve();
    });
    expect(seen.at(-1)).toHaveLength(2);
    expect(events).toEqual([]);

    // Recovery after a missed removal emits a synthetic removed event and updates mounts.
    mode = 'ok';
    list = [
      { name: 'Ganymede', writable: true },
      { name: 'Work', writable: false },
    ];
    act(() => window.dispatchEvent(new Event('online')));
    await waitFor(() =>
      expect(seen.at(-1)).toEqual([
        { name: 'Ganymede', writable: true },
        { name: 'Work', writable: false },
      ]),
    );
    expect(events).toEqual([
      { action: 'removed', name: 'Notes', writable: true },
      { action: 'added', name: 'Work', writable: false },
    ]);

    unmount();
  });

  it('discards stale in-flight HTTP resync snapshots superseded by a newer live WebSocket event', async () => {
    const pending: Array<{
      signal: AbortSignal | undefined;
      resolve: (res: Response) => void;
    }> = [];
    const fake = fakeServices({ '': [] });
    const stream = new Stream<unknown, unknown>({});
    (fake.services as unknown as { events: { stream: typeof stream } }).events = { stream };
    (fake.services as unknown as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:8888/',
        fetch: ((input: RequestInfo, init?: RequestInit) => {
          const signal = input instanceof Request ? input.signal : (init?.signal ?? undefined);
          return new Promise<Response>(resolve => {
            pending.push({ signal, resolve });
          });
        }) as typeof fetch,
      });
    const backend = fakeBackend(fake.services);
    const seen: (Mount[] | null)[] = [];
    const events: MountEvent[] = [];

    const { unmount } = render(
      createElement(Probe, {
        backend,
        onEvent: (e: MountEvent) => events.push(e),
        onValue: (m: Mount[] | null) => seen.push(m),
      }),
    );

    // 1. Initial load resolves with [Ganymede].
    await waitFor(() => expect(pending).toHaveLength(1));
    await act(async () => {
      pending[0]!.resolve(
        new Response(JSON.stringify([{ name: 'Ganymede', writable: true }]), { status: 200 }),
      );
    });
    await waitFor(() => expect(seen.at(-1)).toEqual([{ name: 'Ganymede', writable: true }]));

    // 2. Online resync starts fetch #2 (will carry stale [Ganymede]).
    act(() => window.dispatchEvent(new Event('online')));
    await waitFor(() => expect(pending).toHaveLength(2));
    const staleResync = pending[1]!;

    // 3. Before fetch #2 returns, live WS delivers `added Work`.
    act(() => {
      stream.emit({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'added',
        name: 'Work',
        writable: true,
      });
    });
    expect(staleResync.signal?.aborted).toBe(true);
    expect(pending).toHaveLength(3);
    expect(seen.at(-1)).toEqual([
      { name: 'Ganymede', writable: true },
      { name: 'Work', writable: true },
    ]);
    expect(events).toEqual([{ action: 'added', name: 'Work', writable: true }]);

    // 4. Stale HTTP resync resolves late (ignoring AbortSignal): must NOT overwrite
    //    `Work` or emit an inverse synthetic `removed Work` event.
    await act(async () => {
      staleResync.resolve(
        new Response(JSON.stringify([{ name: 'Ganymede', writable: true }]), { status: 200 }),
      );
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(seen.at(-1)).toEqual([
      { name: 'Ganymede', writable: true },
      { name: 'Work', writable: true },
    ]);
    expect(events).toEqual([{ action: 'added', name: 'Work', writable: true }]);

    // 5. Post-event fetch #3 resolves with [Ganymede, Work] cleanly.
    await act(async () => {
      pending[2]!.resolve(
        new Response(
          JSON.stringify([
            { name: 'Ganymede', writable: true },
            { name: 'Work', writable: true },
          ]),
          { status: 200 },
        ),
      );
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(seen.at(-1)).toEqual([
      { name: 'Ganymede', writable: true },
      { name: 'Work', writable: true },
    ]);
    expect(events).toEqual([{ action: 'added', name: 'Work', writable: true }]);

    unmount();
  });

  it('reconciles missed mounts after established fallback WS drop without letting stale reconnect HTTP overwrite a newer live event', async () => {
    const pending: Array<{
      signal: AbortSignal | undefined;
      resolve: (res: Response) => void;
    }> = [];
    const fake = fakeServices({ '': [] });
    (fake.contents as unknown as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:8888/',
        wsUrl: 'ws://127.0.0.1:8888/',
        WebSocket: FakeSocket as unknown as typeof WebSocket,
        fetch: ((input: RequestInfo, init?: RequestInit) => {
          const signal = input instanceof Request ? input.signal : (init?.signal ?? undefined);
          return new Promise<Response>(resolve => {
            pending.push({ signal, resolve });
          });
        }) as typeof fetch,
      });
    const backend = fakeBackend(fake.services, {
      kind: 'ganymede',
      url: 'http://127.0.0.1:8888',
      token: '',
      kernels: 'page',
    });
    const seen: (Mount[] | null)[] = [];
    const events: MountEvent[] = [];

    const { unmount } = render(
      createElement(Probe, {
        backend,
        onEvent: (e: MountEvent) => events.push(e),
        onValue: (m: Mount[] | null) => seen.push(m),
      }),
    );

    // 1. Initial load resolves with [Ganymede, Notes] and opens fallback ws1.
    await waitFor(() => expect(pending).toHaveLength(1));
    await act(async () => {
      pending[0]!.resolve(
        new Response(
          JSON.stringify([
            { name: 'Ganymede', writable: true },
            { name: 'Notes', writable: true },
          ]),
          { status: 200 },
        ),
      );
    });
    await waitFor(() => expect(FakeSocket.instances).toHaveLength(1));
    const ws1 = FakeSocket.instances[0]!;
    ws1.open();

    // 2. Established ws1 drops; while disconnected, Notes is removed and Projects is added.
    vi.useFakeTimers();
    try {
      act(() => ws1.close());
      act(() => {
        vi.advanceTimersByTime(1_000);
      });
      expect(FakeSocket.instances).toHaveLength(2);
      const ws2 = FakeSocket.instances[1]!;

      // Reconnect opens ws2 and starts HTTP reconcile fetch #2.
      act(() => ws2.open());
      expect(pending).toHaveLength(2);
      const staleReconnectFetch = pending[1]!;

      // Live WS event `added Work` arrives on ws2 while fetch #2 is still in flight.
      act(() => {
        ws2.receive({
          __schema__: MOUNTS_EVENT_SCHEMA,
          action: 'added',
          name: 'Work',
          writable: true,
        });
      });
      expect(staleReconnectFetch.signal?.aborted).toBe(true);
      expect(pending).toHaveLength(3);
      expect(events).toEqual([{ action: 'added', name: 'Work', writable: true }]);

      // Stale fetch #2 ([Ganymede, Projects], predating Work) resolves late and is ignored.
      await act(async () => {
        staleReconnectFetch.resolve(
          new Response(
            JSON.stringify([
              { name: 'Ganymede', writable: true },
              { name: 'Projects', writable: true },
            ]),
            { status: 200 },
          ),
        );
        await Promise.resolve();
        await Promise.resolve();
      });
      expect(seen.at(-1)).toEqual([
        { name: 'Ganymede', writable: true },
        { name: 'Notes', writable: true },
        { name: 'Work', writable: true },
      ]);
      expect(events).toEqual([{ action: 'added', name: 'Work', writable: true }]);

      // Newer fetch #3 ([Ganymede, Projects, Work]) reconciles the missed Notes->Projects diff.
      await act(async () => {
        pending[2]!.resolve(
          new Response(
            JSON.stringify([
              { name: 'Ganymede', writable: true },
              { name: 'Projects', writable: true },
              { name: 'Work', writable: true },
            ]),
            { status: 200 },
          ),
        );
        await Promise.resolve();
        await Promise.resolve();
      });
      expect(seen.at(-1)).toEqual([
        { name: 'Ganymede', writable: true },
        { name: 'Projects', writable: true },
        { name: 'Work', writable: true },
      ]);
      expect(events).toEqual([
        { action: 'added', name: 'Work', writable: true },
        { action: 'removed', name: 'Notes', writable: true },
        { action: 'added', name: 'Projects', writable: true },
      ]);
    } finally {
      vi.useRealTimers();
    }

    unmount();
  });

  it('does not start a follow-up fetch if onEvent unmounts the hook', async () => {
    let calls = 0;
    const fake = fakeServices({ '': [] });
    const stream = new Stream<unknown, unknown>({});
    (fake.services as unknown as { events: { stream: typeof stream } }).events = { stream };
    (fake.services as unknown as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:8888/',
        fetch: (async () => {
          calls += 1;
          return new Response(JSON.stringify([{ name: 'Ganymede', writable: true }]), {
            status: 200,
          });
        }) as typeof fetch,
      });
    const backend = fakeBackend(fake.services);
    const seen: (Mount[] | null)[] = [];
    const handle: { unmount?: () => void } = {};

    const { unmount } = render(
      createElement(Probe, {
        backend,
        onEvent: () => handle.unmount?.(),
        onValue: (m: Mount[] | null) => seen.push(m),
      }),
    );
    handle.unmount = unmount;
    await waitFor(() => expect(seen.at(-1)).toEqual([{ name: 'Ganymede', writable: true }]));
    expect(calls).toBe(1);

    act(() => {
      stream.emit({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'added',
        name: 'Work',
        writable: true,
      });
    });
    expect(calls).toBe(1);
  });

  it('stops delivering remaining synthetic resync changes if onEvent unmounts the hook', async () => {
    let list: Mount[] = [
      { name: 'Ganymede', writable: true },
      { name: 'Notes', writable: true },
    ];
    let calls = 0;
    const fake = fakeServices({ '': [] });
    const stream = new Stream<unknown, unknown>({});
    (fake.services as unknown as { events: { stream: typeof stream } }).events = { stream };
    (fake.services as unknown as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:8888/',
        fetch: (async () => {
          calls += 1;
          return new Response(JSON.stringify(list), { status: 200 });
        }) as typeof fetch,
      });
    const backend = fakeBackend(fake.services);
    const seen: (Mount[] | null)[] = [];
    const received: MountEvent[] = [];
    const handle: { unmount?: () => void } = {};

    const { unmount } = render(
      createElement(Probe, {
        backend,
        onEvent: (e: MountEvent) => {
          received.push(e);
          handle.unmount?.();
        },
        onValue: (m: Mount[] | null) => seen.push(m),
      }),
    );
    handle.unmount = unmount;
    await waitFor(() => expect(seen.at(-1)).toHaveLength(2));
    expect(calls).toBe(1);

    // Multi-change resync batch [removed Notes, added Work]: unmounting on the first
    // change must stop delivery of the remaining synthetic change.
    list = [
      { name: 'Ganymede', writable: true },
      { name: 'Work', writable: true },
    ];
    act(() => window.dispatchEvent(new Event('online')));
    await waitFor(() => expect(calls).toBe(2));
    await act(async () => {
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(received).toEqual([{ action: 'removed', name: 'Notes', writable: true }]);
  });
});

describe('applyMountEvent and diffMounts', () => {
  it('applies case-insensitive updates and computes added/removed/writability diffs', () => {
    const start: Mount[] = [
      { name: 'Ganymede', writable: true },
      { name: 'Notes', writable: true },
    ];
    expect(applyMountEvent(start, { action: 'removed', name: 'notes', writable: true })).toEqual([
      { name: 'Ganymede', writable: true },
    ]);
    expect(applyMountEvent(start, { action: 'added', name: 'Work', writable: false })).toEqual([
      { name: 'Ganymede', writable: true },
      { name: 'Notes', writable: true },
      { name: 'Work', writable: false },
    ]);
    expect(
      diffMounts(start, [
        { name: 'Ganymede', writable: false },
        { name: 'Work', writable: true },
      ]),
    ).toEqual([
      { action: 'removed', name: 'Notes', writable: true },
      { action: 'added', name: 'Ganymede', writable: false },
      { action: 'added', name: 'Work', writable: true },
    ]);
  });
});
