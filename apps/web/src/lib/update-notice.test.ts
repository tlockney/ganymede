import { ServerConnection } from '@jupyterlab/services';
import { act, renderHook, waitFor } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { Backend, BackendConfig } from './backends';
import { fakeBackend, fakeServices } from '../test/fakes';
import {
  dismissedUpdateVersion,
  dismissUpdateVersion,
  fetchServerUpdate,
  isUpdateDismissed,
  parseUpdateResponse,
  PENDING_RETRY_MS,
  RECHECK_AFTER_MS,
  resetUpdateNoticeForTests,
  shouldCheckServerUpdate,
  UPDATE_NOTICE_KEY,
  useServerUpdate,
} from './update-notice';

function settingsWithFetch(fetchFn: typeof fetch): ServerConnection.ISettings {
  return ServerConnection.makeSettings({
    baseUrl: 'http://127.0.0.1:8888/',
    token: 'test-token',
    fetch: fetchFn,
  });
}

function backendWithUpdateFetch(
  fetchFn: typeof fetch,
  config: BackendConfig = { kind: 'ganymede', url: '', token: 'test-token' },
): Backend {
  const fake = fakeServices();
  const settings = settingsWithFetch(fetchFn);
  Object.assign(fake.contents, { serverSettings: settings });
  Object.assign(fake.services, { serverSettings: settings });
  return fakeBackend(fake.services, config);
}

const UPDATE_AVAILABLE_BODY = {
  enabled: true,
  running: '0.18.0',
  latest: '0.19.0',
  update_available: true,
  checked_at: '2026-11-28T01:00:00Z',
  last_check_failed: false,
  main_build: false,
};

beforeEach(() => {
  localStorage.clear();
  resetUpdateNoticeForTests();
  history.replaceState(null, '', '/');
});

afterEach(() => {
  vi.useRealTimers();
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

describe('parseUpdateResponse (#826)', () => {
  it('returns available when enabled and a newer version is reported', () => {
    expect(parseUpdateResponse(UPDATE_AVAILABLE_BODY)).toEqual({
      kind: 'available',
      update: { running: '0.18.0', latest: '0.19.0' },
    });
  });

  it('returns up-to-date when enabled and already current', () => {
    expect(
      parseUpdateResponse({
        ...UPDATE_AVAILABLE_BODY,
        latest: '0.18.0',
        update_available: false,
      }),
    ).toEqual({ kind: 'up-to-date' });
  });

  it('returns pending when enabled and the startup check has not answered yet', () => {
    expect(
      parseUpdateResponse({
        enabled: true,
        running: '0.18.0',
        latest: null,
        update_available: false,
        checked_at: null,
        last_check_failed: false,
        main_build: false,
      }),
    ).toEqual({ kind: 'pending' });
  });

  it('returns up-to-date when the last check failed with no prior latest', () => {
    expect(
      parseUpdateResponse({
        enabled: true,
        running: '0.18.0',
        latest: null,
        update_available: false,
        checked_at: null,
        last_check_failed: true,
        main_build: false,
      }),
    ).toEqual({ kind: 'up-to-date' });
  });

  it('returns unavailable when checks are off or server is a main build', () => {
    expect(parseUpdateResponse({ ...UPDATE_AVAILABLE_BODY, enabled: false })).toEqual({
      kind: 'unavailable',
    });
    expect(parseUpdateResponse({ ...UPDATE_AVAILABLE_BODY, main_build: true })).toEqual({
      kind: 'unavailable',
    });
  });

  it('handles malformed payloads safely', () => {
    expect(parseUpdateResponse(null)).toEqual({ kind: 'unavailable' });
    expect(parseUpdateResponse('0.19.0')).toEqual({ kind: 'unavailable' });
    expect(parseUpdateResponse([])).toEqual({ kind: 'unavailable' });
    expect(
      parseUpdateResponse({
        ...UPDATE_AVAILABLE_BODY,
        running: '0.18.0',
        latest: '0.18.0',
      }),
    ).toEqual({ kind: 'up-to-date' });
    expect(
      parseUpdateResponse({
        ...UPDATE_AVAILABLE_BODY,
        running: '  ',
      }),
    ).toEqual({ kind: 'up-to-date' });
  });
});

describe('fetchServerUpdate (#826)', () => {
  it('requests GET /api/update and returns available for a newer release', async () => {
    const requested: string[] = [];
    const settings = settingsWithFetch((async (input: RequestInfo | URL) => {
      requested.push(
        typeof input === 'string' ? input : input instanceof URL ? input.href : input.url,
      );
      return new Response(JSON.stringify(UPDATE_AVAILABLE_BODY), { status: 200 });
    }) as typeof fetch);

    const result = await fetchServerUpdate(settings);
    expect(result).toEqual({
      kind: 'available',
      update: { running: '0.18.0', latest: '0.19.0' },
    });
    expect(requested).toHaveLength(1);
    expect(requested[0]).toContain('/api/update');
  });

  it('returns unavailable cleanly on 404, 500, invalid JSON, or network error without console errors', async () => {
    const errorSpy = vi.spyOn(console, 'error').mockImplementation(() => {});
    const warnSpy = vi.spyOn(console, 'warn').mockImplementation(() => {});

    expect(
      await fetchServerUpdate(
        settingsWithFetch((async () => new Response('Not Found', { status: 404 })) as typeof fetch),
      ),
    ).toEqual({ kind: 'unavailable' });

    expect(
      await fetchServerUpdate(
        settingsWithFetch(
          (async () => new Response('Server Error', { status: 500 })) as typeof fetch,
        ),
      ),
    ).toEqual({ kind: 'unavailable' });

    expect(
      await fetchServerUpdate(
        settingsWithFetch((async () => new Response('not json', { status: 200 })) as typeof fetch),
      ),
    ).toEqual({ kind: 'unavailable' });

    expect(
      await fetchServerUpdate(
        settingsWithFetch((async () => {
          throw new TypeError('Failed to fetch');
        }) as typeof fetch),
      ),
    ).toEqual({ kind: 'unavailable' });

    expect(errorSpy).not.toHaveBeenCalled();
    expect(warnSpy).not.toHaveBeenCalled();
  });
});

describe('dismissal persistence (#826)', () => {
  it('remembers dismissal per target version and surfaces newer releases', () => {
    expect(dismissedUpdateVersion()).toBeNull();
    expect(isUpdateDismissed('0.19.0')).toBe(false);

    dismissUpdateVersion('0.19.0');
    expect(localStorage.getItem(UPDATE_NOTICE_KEY)).toBe('0.19.0');
    expect(isUpdateDismissed('0.19.0')).toBe(true);
    expect(isUpdateDismissed('0.20.0')).toBe(false);

    // Persisted in localStorage across fresh page state.
    resetUpdateNoticeForTests();
    expect(isUpdateDismissed('0.19.0')).toBe(true);
    expect(isUpdateDismissed('0.20.0')).toBe(false);
  });

  it('keeps dismissal for this page when localStorage throws', () => {
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
      throw new Error('denied');
    });
    vi.spyOn(Storage.prototype, 'getItem').mockImplementation(() => {
      throw new Error('denied');
    });

    expect(isUpdateDismissed('0.19.0')).toBe(false);
    dismissUpdateVersion('0.19.0');
    expect(isUpdateDismissed('0.19.0')).toBe(true);
    expect(isUpdateDismissed('0.20.0')).toBe(false);
  });
});

describe('shouldCheckServerUpdate (#826)', () => {
  it('checks only web UI connections to a non-machine Ganymede server', () => {
    const fake = fakeServices();
    const localServer = fakeBackend(fake.services, { kind: 'ganymede', url: '', token: 't' });
    const browser = fakeBackend(fake.services, { kind: 'browser' });
    const machine = fakeBackend(fake.services, {
      kind: 'ganymede',
      url: '',
      token: '',
      machine: 'mini-1',
      machineName: 'm4 mini',
    });

    expect(shouldCheckServerUpdate(undefined, false)).toBe(false);
    expect(shouldCheckServerUpdate(localServer, false)).toBe(true);
    expect(shouldCheckServerUpdate(localServer, true)).toBe(false);
    expect(shouldCheckServerUpdate(browser, false)).toBe(false);
    expect(shouldCheckServerUpdate(machine, false)).toBe(false);
  });
});

describe('useServerUpdate (#826)', () => {
  it('shows the update notice when GET /api/update reports a newer release', async () => {
    const backend = backendWithUpdateFetch(
      (async () =>
        new Response(JSON.stringify(UPDATE_AVAILABLE_BODY), { status: 200 })) as typeof fetch,
    );

    const { result } = renderHook(() => useServerUpdate(backend));
    await waitFor(() =>
      expect(result.current.update).toEqual({ running: '0.18.0', latest: '0.19.0' }),
    );
  });

  it('stays hidden when up to date, checks are off, or endpoint returns 404', async () => {
    for (const response of [
      () =>
        new Response(
          JSON.stringify({ ...UPDATE_AVAILABLE_BODY, latest: '0.18.0', update_available: false }),
          { status: 200 },
        ),
      () =>
        new Response(JSON.stringify({ ...UPDATE_AVAILABLE_BODY, enabled: false }), { status: 200 }),
      () => new Response('Not Found', { status: 404 }),
    ]) {
      const fetchMock = vi.fn(async () => response()) as unknown as typeof fetch;
      const backend = backendWithUpdateFetch(fetchMock);
      const { result, unmount } = renderHook(() => useServerUpdate(backend));
      await waitFor(() => expect(fetchMock).toHaveBeenCalledTimes(1));
      expect(result.current.update).toBeNull();
      unmount();
    }
  });

  it('never fetches or shows in native Apple apps or connected-machine windows', async () => {
    const fetchMock = vi.fn(
      async () => new Response(JSON.stringify(UPDATE_AVAILABLE_BODY), { status: 200 }),
    );
    const localBackend = backendWithUpdateFetch(fetchMock as unknown as typeof fetch);
    const machineBackend = backendWithUpdateFetch(fetchMock as unknown as typeof fetch, {
      kind: 'ganymede',
      url: '',
      token: '',
      machine: 'mini-1',
      machineName: 'm4 mini',
    });

    // 1. chrome=native
    history.replaceState(null, '', '/?chrome=native');
    const a = renderHook(() => useServerUpdate(localBackend));
    expect(a.result.current.update).toBeNull();
    a.unmount();

    // 2. WebKit native app handler without chrome=native
    history.replaceState(null, '', '/');
    vi.stubGlobal('webkit', { messageHandlers: { settings: { postMessage: vi.fn() } } });
    const b = renderHook(() => useServerUpdate(localBackend));
    expect(b.result.current.update).toBeNull();
    b.unmount();
    vi.unstubAllGlobals();

    // 3. Connected-machine window
    const c = renderHook(() => useServerUpdate(machineBackend));
    expect(c.result.current.update).toBeNull();
    c.unmount();

    expect(fetchMock).not.toHaveBeenCalled();
  });

  it('persists dismissal per target version and re-shows for a newer release', async () => {
    let version = '0.19.0';
    const fetchMock = vi.fn(
      async () =>
        new Response(JSON.stringify({ ...UPDATE_AVAILABLE_BODY, latest: version }), {
          status: 200,
        }),
    );

    const backendA = backendWithUpdateFetch(fetchMock as unknown as typeof fetch);
    const first = renderHook(() => useServerUpdate(backendA));
    await waitFor(() =>
      expect(first.result.current.update).toEqual({ running: '0.18.0', latest: '0.19.0' }),
    );

    act(() => first.result.current.dismiss());
    expect(first.result.current.update).toBeNull();
    expect(localStorage.getItem(UPDATE_NOTICE_KEY)).toBe('0.19.0');
    first.unmount();

    // Same version stays hidden on a new mount / reload.
    resetUpdateNoticeForTests();
    const backendB = backendWithUpdateFetch(fetchMock as unknown as typeof fetch);
    const second = renderHook(() => useServerUpdate(backendB));
    await waitFor(() => expect(fetchMock).toHaveBeenCalledTimes(2));
    expect(second.result.current.update).toBeNull();
    second.unmount();

    // A newer release surfaces again.
    version = '0.20.0';
    const backendC = backendWithUpdateFetch(fetchMock as unknown as typeof fetch);
    const third = renderHook(() => useServerUpdate(backendC));
    await waitFor(() =>
      expect(third.result.current.update).toEqual({ running: '0.18.0', latest: '0.20.0' }),
    );
    third.unmount();
  });

  it('retries briefly while the server startup check is still pending', async () => {
    vi.useFakeTimers();
    let calls = 0;
    const fetchMock = vi.fn(async () => {
      calls += 1;
      if (calls === 1) {
        return new Response(
          JSON.stringify({
            enabled: true,
            running: '0.18.0',
            latest: null,
            update_available: false,
            checked_at: null,
            last_check_failed: false,
            main_build: false,
          }),
          { status: 200 },
        );
      }
      return new Response(JSON.stringify(UPDATE_AVAILABLE_BODY), { status: 200 });
    });

    const backend = backendWithUpdateFetch(fetchMock as unknown as typeof fetch);
    const { result, unmount } = renderHook(() => useServerUpdate(backend));

    await act(async () => {
      await Promise.resolve();
    });
    expect(fetchMock).toHaveBeenCalledTimes(1);
    expect(result.current.update).toBeNull();

    await act(async () => {
      await vi.advanceTimersByTimeAsync(PENDING_RETRY_MS);
    });
    expect(fetchMock).toHaveBeenCalledTimes(2);
    expect(result.current.update).toEqual({ running: '0.18.0', latest: '0.19.0' });
    unmount();
  });

  it('syncs dismissal from another tab via storage event and clears on backend switch', async () => {
    const backend = backendWithUpdateFetch(
      (async () =>
        new Response(JSON.stringify(UPDATE_AVAILABLE_BODY), { status: 200 })) as typeof fetch,
    );
    const browserBackend = fakeBackend(fakeServices().services, { kind: 'browser' });

    const { result, rerender } = renderHook(({ b }) => useServerUpdate(b), {
      initialProps: { b: backend as Backend | undefined },
    });
    await waitFor(() =>
      expect(result.current.update).toEqual({ running: '0.18.0', latest: '0.19.0' }),
    );

    // Switching to browser backend clears the notice immediately.
    rerender({ b: browserBackend });
    expect(result.current.update).toBeNull();

    // Switching back shows it again until another tab dismisses it.
    rerender({ b: backend });
    await waitFor(() =>
      expect(result.current.update).toEqual({ running: '0.18.0', latest: '0.19.0' }),
    );
    localStorage.setItem(UPDATE_NOTICE_KEY, '0.19.0');
    act(() => {
      window.dispatchEvent(new StorageEvent('storage', { key: UPDATE_NOTICE_KEY }));
    });
    expect(result.current.update).toBeNull();
  });

  it('syncs cross-tab dismissal of a newer version after an earlier dismissal in this tab', async () => {
    vi.useFakeTimers();
    let latest = '0.19.0';
    const fetchMock = vi.fn(
      async () =>
        new Response(JSON.stringify({ ...UPDATE_AVAILABLE_BODY, latest }), { status: 200 }),
    );
    const backend = backendWithUpdateFetch(fetchMock as unknown as typeof fetch);
    const { result, unmount } = renderHook(() => useServerUpdate(backend));

    await act(async () => {
      await Promise.resolve();
    });
    expect(result.current.update).toEqual({ running: '0.18.0', latest: '0.19.0' });

    // Dismiss 0.19.0 in this tab.
    act(() => result.current.dismiss());
    expect(result.current.update).toBeNull();

    // Later, 0.20.0 arrives on a visibility recheck.
    latest = '0.20.0';
    vi.advanceTimersByTime(RECHECK_AFTER_MS);
    await act(async () => {
      document.dispatchEvent(new Event('visibilitychange'));
      await Promise.resolve();
    });
    expect(result.current.update).toEqual({ running: '0.18.0', latest: '0.20.0' });

    // Another tab dismisses 0.20.0: this tab must pick up the new value rather than stale 0.19.0.
    localStorage.setItem(UPDATE_NOTICE_KEY, '0.20.0');
    act(() => {
      window.dispatchEvent(new StorageEvent('storage', { key: UPDATE_NOTICE_KEY }));
    });
    expect(result.current.update).toBeNull();

    // Clearing storage in another tab restores the notice for 0.20.0.
    localStorage.clear();
    act(() => {
      window.dispatchEvent(new StorageEvent('storage', { key: null }));
    });
    expect(result.current.update).toEqual({ running: '0.18.0', latest: '0.20.0' });
    unmount();
  });

  it('ignores an aborted in-flight check when a visibility recheck overlaps it', async () => {
    vi.useFakeTimers();
    let call = 0;
    const abortResolvers: Array<() => void> = [];
    const fetchMock = vi.fn((input: RequestInfo | URL, init?: RequestInit) => {
      call += 1;
      if (call === 1) {
        return Promise.resolve(
          new Response(JSON.stringify(UPDATE_AVAILABLE_BODY), { status: 200 }),
        );
      }
      if (call === 2) {
        // Stalled second request that gets aborted when a later visibility recheck starts.
        const signal = init?.signal ?? (input instanceof Request ? input.signal : undefined);
        return new Promise<Response>((_resolve, reject) => {
          signal?.addEventListener('abort', () => {
            abortResolvers.push(() => reject(new DOMException('Aborted', 'AbortError')));
          });
        });
      }
      return Promise.resolve(
        new Response(JSON.stringify({ ...UPDATE_AVAILABLE_BODY, latest: '0.20.0' }), {
          status: 200,
        }),
      );
    });

    const backend = backendWithUpdateFetch(fetchMock as unknown as typeof fetch);
    const { result, unmount } = renderHook(() => useServerUpdate(backend));

    await act(async () => {
      await Promise.resolve();
    });
    expect(result.current.update).toEqual({ running: '0.18.0', latest: '0.19.0' });

    // First visibility recheck starts (call 2, stays in flight).
    vi.advanceTimersByTime(RECHECK_AFTER_MS);
    await act(async () => {
      document.dispatchEvent(new Event('visibilitychange'));
      await Promise.resolve();
    });
    expect(fetchMock).toHaveBeenCalledTimes(2);

    // Another immediate visibilitychange does not double-fire while within RECHECK_AFTER_MS.
    await act(async () => {
      document.dispatchEvent(new Event('visibilitychange'));
      await Promise.resolve();
    });
    expect(fetchMock).toHaveBeenCalledTimes(2);

    // After RECHECK_AFTER_MS elapses while call 2 is still in flight, call 3 aborts call 2.
    vi.advanceTimersByTime(RECHECK_AFTER_MS);
    await act(async () => {
      document.dispatchEvent(new Event('visibilitychange'));
      await Promise.resolve();
    });
    expect(fetchMock).toHaveBeenCalledTimes(3);
    expect(result.current.update).toEqual({ running: '0.18.0', latest: '0.20.0' });

    // Letting the aborted call 2 finish late must not clear candidate or break rechecks.
    expect(abortResolvers).toHaveLength(1);
    await act(async () => {
      abortResolvers[0]();
      await Promise.resolve();
    });
    expect(result.current.update).toEqual({ running: '0.18.0', latest: '0.20.0' });
    unmount();
  });
});
