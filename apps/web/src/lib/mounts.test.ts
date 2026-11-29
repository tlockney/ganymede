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
});
