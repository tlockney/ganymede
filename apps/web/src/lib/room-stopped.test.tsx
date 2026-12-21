import { act, renderHook } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';

import { SERVER_STOPPED_AFTER_MS, useServerStopped } from './room-stopped';

function fakeRoom(serverStopped = false) {
  const listeners = new Set<() => void>();
  return {
    closed: false,
    serverStopped,
    onServerStopped: vi.fn((cb: () => void) => {
      listeners.add(cb);
      return () => void listeners.delete(cb);
    }),
    reconnect: vi.fn(),
    listeners,
    stop() {
      this.serverStopped = true;
      listeners.forEach(cb => cb());
    },
  };
}

describe('useServerStopped (#1383)', () => {
  beforeEach(() => vi.useFakeTimers());
  afterEach(() => vi.useRealTimers());

  it('is stopped at once when the server said it is shutting down', () => {
    const room = fakeRoom(true);
    const { result } = renderHook(() => useServerStopped(room, true));
    expect(result.current.stopped).toBe(true);
  });

  it('is stopped when the shutdown arrives while the room is down', () => {
    const room = fakeRoom();
    const { result } = renderHook(() => useServerStopped(room, true));
    expect(result.current.stopped).toBe(false);
    act(() => room.stop());
    expect(result.current.stopped).toBe(true);
  });

  it('is never stopped for a room closed for good, at once or after 30 s', () => {
    const room = fakeRoom(true);
    room.closed = true;
    const { result } = renderHook(() => useServerStopped(room, true));
    expect(result.current.stopped).toBe(false);
    const later = fakeRoom();
    const { result: second } = renderHook(() => useServerStopped(later, true));
    // It closes for good while the clock runs.
    later.closed = true;
    act(() => void vi.advanceTimersByTime(SERVER_STOPPED_AFTER_MS));
    expect(second.current.stopped).toBe(false);
  });

  it('is reconnecting, then stopped after 30 s of being down', () => {
    const room = fakeRoom();
    const { result } = renderHook(() => useServerStopped(room, true));
    act(() => void vi.advanceTimersByTime(SERVER_STOPPED_AFTER_MS - 1));
    expect(result.current.stopped).toBe(false);
    act(() => void vi.advanceTimersByTime(1));
    expect(result.current.stopped).toBe(true);
  });

  it('starts the timer when the room drops, and reconnecting clears and restarts it', () => {
    const room = fakeRoom();
    const { result, rerender } = renderHook(({ offline }) => useServerStopped(room, offline), {
      initialProps: { offline: false },
    });
    act(() => void vi.advanceTimersByTime(SERVER_STOPPED_AFTER_MS * 2));
    expect(result.current.stopped).toBe(false);
    rerender({ offline: true });
    act(() => void vi.advanceTimersByTime(20_000));
    // Back for a moment: the clock resets.
    rerender({ offline: false });
    rerender({ offline: true });
    act(() => void vi.advanceTimersByTime(20_000));
    expect(result.current.stopped).toBe(false);
    act(() => void vi.advanceTimersByTime(10_000));
    expect(result.current.stopped).toBe(true);
    rerender({ offline: false });
    expect(result.current.stopped).toBe(false);
  });

  it('clears the timer and listener on unmount and when the room changes', () => {
    const a = fakeRoom();
    const b = fakeRoom();
    const { result, rerender, unmount } = renderHook(({ room }) => useServerStopped(room, true), {
      initialProps: { room: a },
    });
    act(() => void vi.advanceTimersByTime(25_000));
    rerender({ room: b });
    expect(a.listeners.size).toBe(0);
    expect(b.listeners.size).toBe(1);
    // The new room's own 30 s, not what was left of the old one's.
    act(() => void vi.advanceTimersByTime(10_000));
    expect(result.current.stopped).toBe(false);
    unmount();
    expect(b.listeners.size).toBe(0);
    expect(vi.getTimerCount()).toBe(0);
  });

  it('retry asks the room to reconnect', () => {
    const room = fakeRoom(true);
    const { result } = renderHook(() => useServerStopped(room, true));
    result.current.retry();
    expect(room.reconnect).toHaveBeenCalledTimes(1);
  });
});
