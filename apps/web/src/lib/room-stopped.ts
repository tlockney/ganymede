import { useCallback, useEffect, useState } from 'react';

import type { NotebookRoom } from './room';

/**
 * How long a machine stays unreachable before the banner says its server
 * isn't running. Older servers send no shutdown close, and a crash sends
 * none either (#1383).
 */
export const SERVER_STOPPED_AFTER_MS = 30_000;

type StoppedRoom = Partial<
  Pick<NotebookRoom, 'closed' | 'serverStopped' | 'onServerStopped' | 'reconnect'>
>;

/**
 * Whether a room that is down looks stopped rather than reconnecting: the
 * server said it is shutting down, or the room has been down for
 * {@link SERVER_STOPPED_AFTER_MS} straight. The timer starts when the room
 * goes down and is cleared when it comes back, when `room` changes (another
 * notebook or machine) and on unmount. `retry` asks the room's own
 * provider to connect at once; its reconnect loop keeps running.
 */
export function useServerStopped(
  room: StoppedRoom | undefined,
  offline: boolean,
  afterMs: number = SERVER_STOPPED_AFTER_MS,
): { stopped: boolean; retry: () => void } {
  const [stopped, setStopped] = useState(false);
  useEffect(() => {
    if (!room || !offline) {
      setStopped(false);
      return;
    }
    setStopped(room.serverStopped === true);
    const off = room.onServerStopped?.(() => setStopped(true));
    // A room closed for good never comes back, so it is never "stopped".
    const timer = setTimeout(() => setStopped(room.closed !== true), afterMs);
    return () => {
      clearTimeout(timer);
      off?.();
    };
  }, [room, offline, afterMs]);
  const retry = useCallback(() => room?.reconnect?.(), [room]);
  return { stopped: offline && stopped && room?.closed !== true, retry };
}
