import '../test/notebook-env';
import { describe, expect, it, vi } from 'vitest';
import { NotebookModel } from '@jupyterlab/notebook';
import { ServerConnection } from '@jupyterlab/services';
import * as encoding from 'lib0/encoding';
import type { ICodeCellModel } from '@jupyterlab/cells';
import type * as nbformat from '@jupyterlab/nbformat';
import * as Y from 'yjs';
import {
  awarenessUser,
  isRoomUnsupported,
  KEEPALIVE_AFTER_MS,
  NotebookRoom,
  pageUserName,
  RoomSaver,
  RoomUnsupportedError,
  trustFromFile,
  trustHere,
  watchRemoteOutputs,
} from './room';
import { SAVE_TIMEOUT_MS, SaveUnconfirmed } from './saver';

// lib0 binds `getUnixTime` to `Date.now` when it loads, before a test fakes
// the clock: read it at each call, so y-websocket's 30-second quiet check
// and the room's keep-alive run on the fake timers' clock (#1374).
vi.mock('lib0/time', async importOriginal => ({
  ...(await importOriginal<typeof import('lib0/time')>()),
  getUnixTime: () => Date.now(),
}));

function settingsAnswering(status: number, body: unknown) {
  const fetch = vi.fn(
    async () =>
      new Response(JSON.stringify(body), {
        status,
        headers: { 'Content-Type': 'application/json' },
      }),
  );
  const settings = ServerConnection.makeSettings({
    baseUrl: 'http://127.0.0.1:1/',
    wsUrl: 'ws://127.0.0.1:1/',
    token: 't',
    fetch: fetch as unknown as typeof globalThis.fetch,
  });
  return { settings, fetch };
}

describe('NotebookRoom.join', () => {
  it('asks the server for the file’s room session', async () => {
    const { settings, fetch } = settingsAnswering(404, { message: 'nope' });
    await expect(NotebookRoom.join({ settings, path: 'moons/Io one.ipynb' })).rejects.toThrow(
      RoomUnsupportedError,
    );
    const [request] = fetch.mock.calls[0] as unknown as [Request];
    // makeRequest adds a cache-busting query.
    expect(request.url.split('?')[0]).toBe(
      'http://127.0.0.1:1/api/collaboration/session/moons/Io%20one.ipynb',
    );
    expect(request.method).toBe('PUT');
    expect(await request.json()).toEqual({ format: 'json', type: 'notebook' });
  });

  it.each([404, 405, 501])(
    'throws RoomUnsupportedError when the session route answers %i (#706)',
    async status => {
      const { settings } = settingsAnswering(status, { message: 'Not Found' });
      let caught: unknown;
      try {
        await NotebookRoom.join({ settings, path: 'Io.ipynb' });
      } catch (e) {
        caught = e;
      }
      expect(caught).toBeInstanceOf(RoomUnsupportedError);
      expect(isRoomUnsupported(caught)).toBe(true);
      expect((caught as RoomUnsupportedError).status).toBe(status);
    },
  );

  it.each([500, 401, 403])(
    'returns undefined (not RoomUnsupportedError) when the session route answers %i (#706)',
    async status => {
      const { settings } = settingsAnswering(status, { message: 'error' });
      expect(await NotebookRoom.join({ settings, path: 'Io.ipynb' })).toBeUndefined();
    },
  );

  it('returns undefined (not RoomUnsupportedError) on a network failure (#706)', async () => {
    const fetch = vi.fn(async () => {
      throw new TypeError('Failed to fetch');
    });
    const settings = ServerConnection.makeSettings({
      baseUrl: 'http://127.0.0.1:1/',
      wsUrl: 'ws://127.0.0.1:1/',
      token: 't',
      fetch: fetch as unknown as typeof globalThis.fetch,
    });
    expect(await NotebookRoom.join({ settings, path: 'Io.ipynb' })).toBeUndefined();
    expect(isRoomUnsupported(new Error('other'))).toBe(false);
  });

  it('is undefined when the answer has no file id', async () => {
    const { settings } = settingsAnswering(200, { format: 'json' });
    expect(await NotebookRoom.join({ settings, path: 'Io.ipynb' })).toBeUndefined();
  });
});

function roomSaver(status: 'success' | 'failed' | 'skipped' = 'success') {
  const model = new NotebookModel();
  const room = { save: vi.fn(async () => status) };
  const beforeSave = vi.fn();
  const saver = new RoomSaver({
    room: room as unknown as NotebookRoom,
    path: 'Io.ipynb',
    model,
    beforeSave,
  });
  return { model, room, saver, beforeSave };
}

describe('RoomSaver', () => {
  it('asks the room to save, with widget state in first', async () => {
    const { room, saver, beforeSave } = roomSaver();
    await saver.save();
    expect(beforeSave).toHaveBeenCalledOnce();
    expect(room.save).toHaveBeenCalledOnce();
  });

  it('skips a clean notebook when asked to save only if dirty', async () => {
    const { room, saver } = roomSaver();
    await saver.save({ ifDirty: true });
    expect(room.save).not.toHaveBeenCalled();
  });

  it('fails when the server says the file won part of the merge', async () => {
    const { saver } = roomSaver('failed');
    await expect(saver.save()).rejects.toThrow('changed on disk at the same time');
  });

  it('never reports a change on disk: the room takes it in', async () => {
    const { saver } = roomSaver();
    expect(saver.live).toBe(true);
    expect(await saver.changedOnDisk()).toBeUndefined();
    expect(await saver.pull()).toBe(false);
  });

  it('follows a move', async () => {
    const { saver } = roomSaver();
    await saver.move(async () => ({ path: 'moons/Io.ipynb' }));
    expect(saver.path).toBe('moons/Io.ipynb');
  });

  it('tracks saving without flickering across overlapping saves, and tracks unconfirmed until confirmed (#808)', async () => {
    const model = new NotebookModel();
    model.dirty = true;
    const savingEvents: boolean[] = [];
    const unconfirmedEvents: boolean[] = [];
    const resolvers: Array<{
      resolve: (v: 'success' | 'failed' | 'skipped') => void;
      reject: (e: Error) => void;
    }> = [];
    const room = {
      save: vi.fn(
        () =>
          new Promise<'success' | 'failed' | 'skipped'>((resolve, reject) => {
            resolvers.push({ resolve, reject });
          }),
      ),
    };
    const saver = new RoomSaver({
      room: room as unknown as NotebookRoom,
      path: 'Io.ipynb',
      model,
      onSaving: s => savingEvents.push(s),
      onUnconfirmed: u => unconfirmedEvents.push(u),
    });

    // Clean ifDirty skip does not flicker saving.
    model.dirty = false;
    await saver.save({ ifDirty: true });
    expect(savingEvents).toEqual([]);
    expect(saver.saving).toBe(false);

    // Overlapping saves keep saving true across both without false flicker.
    model.dirty = true;
    const first = saver.save();
    const second = saver.save();
    await vi.waitFor(() => expect(resolvers).toHaveLength(1));
    expect(saver.saving).toBe(true);
    expect(savingEvents).toEqual([true]);

    resolvers[0]!.reject(new SaveUnconfirmed('The server didn’t answer the save'));
    await expect(first).rejects.toBeInstanceOf(SaveUnconfirmed);
    await vi.waitFor(() => expect(resolvers).toHaveLength(2));
    expect(saver.unconfirmed).toBe(true);
    expect(saver.saving).toBe(true);
    expect(savingEvents).toEqual([true]);
    expect(unconfirmedEvents).toEqual([true]);

    // A 'skipped' reply from the server (already clean) confirms persistence and clears unconfirmed.
    resolvers[1]!.resolve('skipped');
    await second;
    expect(saver.saving).toBe(false);
    expect(saver.unconfirmed).toBe(false);
    expect(savingEvents).toEqual([true, false]);
    expect(unconfirmedEvents).toEqual([true, false]);

    // A confirmed failure ('failed') or offline pre-send error does not set unconfirmed.
    const failedSave = saver.save();
    await vi.waitFor(() => expect(resolvers).toHaveLength(3));
    resolvers[2]!.resolve('failed');
    await expect(failedSave).rejects.toThrow('changed on disk at the same time');
    expect(saver.unconfirmed).toBe(false);

    const offlineSave = saver.save();
    await vi.waitFor(() => expect(resolvers).toHaveLength(4));
    resolvers[3]!.reject(new Error('Not connected to the notebook’s room'));
    await expect(offlineSave).rejects.toThrow('Not connected');
    expect(saver.unconfirmed).toBe(false);
  });
});

describe('trustFromFile', () => {
  function modelWith(ids: string[]) {
    const model = new NotebookModel();
    model.sharedModel.insertCells(
      0,
      ids.map(id => ({ cell_type: 'code' as const, id, source: '', metadata: {} })),
    );
    return model;
  }
  const contents = (cells: { id: string; trusted?: boolean }[]) =>
    ({
      get: vi.fn(async () => ({
        content: {
          cells: cells.map(c => ({
            cell_type: 'code',
            id: c.id,
            metadata: c.trusted === undefined ? {} : { trusted: c.trusted },
          })),
        },
      })),
    }) as never;

  it('trusts the cells the server marks trusted, by id', async () => {
    const model = modelWith(['a', 'b']);
    await trustFromFile(
      contents([
        { id: 'a', trusted: true },
        { id: 'b', trusted: false },
      ]),
      'Io.ipynb',
      model,
    );
    expect(model.cells.get(0).trusted).toBe(true);
    expect(model.cells.get(1).trusted).toBe(false);
  });

  it('never takes trust away', async () => {
    const model = modelWith(['a']);
    model.cells.get(0).trusted = true;
    await trustFromFile(contents([{ id: 'a', trusted: false }]), 'Io.ipynb', model);
    expect(model.cells.get(0).trusted).toBe(true);
  });
});

/** A websocket the test drives, standing in for the server's room. */
class FakeSocket {
  static all: FakeSocket[] = [];
  static readonly OPEN = 1;
  readonly OPEN = 1;
  readyState = 0;
  binaryType = '';
  sent: Uint8Array[] = [];
  onopen: (() => void) | null = null;
  onmessage: ((e: { data: ArrayBuffer }) => void) | null = null;
  onclose: ((e: { code: number; reason: string }) => void) | null = null;
  onerror: ((e: unknown) => void) | null = null;
  constructor(readonly url: string) {
    FakeSocket.all.push(this);
  }
  send(data: Uint8Array) {
    this.sent.push(data);
  }
  close() {
    this.readyState = 3;
  }
  open() {
    this.readyState = 1;
    this.onopen?.();
  }
  /** The server's sync step 2 for an empty document: the join's first sync. */
  sync() {
    const enc = encoding.createEncoder();
    encoding.writeVarUint(enc, 0); // sync
    encoding.writeVarUint(enc, 1); // step 2
    encoding.writeVarUint8Array(enc, new Uint8Array([0, 0])); // empty update
    this.onmessage?.({ data: encoding.toUint8Array(enc).buffer as ArrayBuffer });
  }
  serverClose(code: number, reason = '') {
    this.readyState = 3;
    this.onclose?.({ code, reason });
  }
}

describe('NotebookRoom connection', () => {
  const session = { format: 'json', type: 'notebook', fileId: 'f1', sessionId: 's1' };
  function joining(onClosed = vi.fn(), person?: string) {
    FakeSocket.all = [];
    const { settings } = settingsAnswering(200, session);
    const join = NotebookRoom.join({
      settings,
      path: 'Io.ipynb',
      onClosed,
      WebSocket: FakeSocket as unknown as typeof WebSocket,
      person,
    });
    return { join, onClosed };
  }

  it('names the person in its awareness, when it has a name', async () => {
    for (const [person, user] of [
      ['Thomas  Lockney', awarenessUser('Thomas Lockney')],
      [undefined, undefined],
    ] as const) {
      const { join } = joining(vi.fn(), person);
      const ws = await socket();
      ws.open();
      ws.sync();
      const room = (await join)!;
      expect(room.notebook.awareness.getLocalState()?.user).toEqual(user);
      room.dispose();
    }
    expect(awarenessUser(' Thomas  Lockney ')).toMatchObject({
      name: 'Thomas Lockney',
      display_name: 'Thomas Lockney',
      initials: 'TL',
    });
    expect(awarenessUser('  ')).toBeUndefined();
    expect(awarenessUser('Thomas van Lockney')?.initials).toBe('TL');
    expect(awarenessUser('𝒜da 𝒷o')?.initials).toBe('𝒜𝒷');
  });

  it('takes the Mac app’s name only for a room on the page’s own server', () => {
    const page = (ganymedeUser: unknown) => ({
      ganymedeUser,
      location: { href: 'http://127.0.0.1:4321/lab', origin: 'http://127.0.0.1:4321' },
    });
    const thomas = page({ name: 'Thomas' });
    expect(pageUserName('', thomas)).toBe('Thomas');
    expect(pageUserName('http://127.0.0.1:4321/', thomas)).toBe('Thomas');
    // A remote server gets no name.
    expect(pageUserName('https://kernels.example:9999/', thomas)).toBeUndefined();
    // Nothing, or something that isn't a name, from the app: none.
    expect(pageUserName('', page(undefined))).toBeUndefined();
    expect(pageUserName('', page({ name: 42 }))).toBeUndefined();
    expect(pageUserName('', page('Thomas'))).toBeUndefined();
    expect(pageUserName('', null)).toBeUndefined();
  });

  it('names the person from the Mac app by default, on the page’s own server', async () => {
    const origin = window.location.origin;
    window.ganymedeUser = { name: 'Thomas' };
    try {
      FakeSocket.all = [];
      const { settings } = settingsAnswering(200, session);
      const join = NotebookRoom.join({
        settings: { ...settings, baseUrl: `${origin}/` },
        path: 'Io.ipynb',
        WebSocket: FakeSocket as unknown as typeof WebSocket,
      });
      const ws = await socket();
      ws.open();
      ws.sync();
      const room = (await join)!;
      expect(room.notebook.awareness.getLocalState()?.user).toEqual(awarenessUser('Thomas'));
      room.dispose();
    } finally {
      delete window.ganymedeUser;
    }
  });
  const socket = () => vi.waitFor(() => FakeSocket.all.at(-1) ?? Promise.reject(new Error('none')));

  it('joins the file’s room once it syncs', async () => {
    const { join } = joining();
    const ws = await socket();
    expect(ws.url).toContain('/api/collaboration/room/json:notebook:f1?');
    expect(ws.url).toContain('sessionId=s1');
    expect(ws.url).toContain('token=t');
    ws.open();
    ws.sync();
    const room = await join;
    expect(room).toBeDefined();
    room!.dispose();
  });

  it('fails the join at once when the server closes the room, and says nothing else', async () => {
    const { join, onClosed } = joining();
    const ws = await socket();
    ws.open();
    const started = Date.now();
    ws.serverClose(4404, 'deleted');
    const err = await join.catch((e: unknown) => e);
    expect(err).toBeInstanceOf(Error);
    expect((err as Error).message).toContain('closed the notebook’s room');
    expect(isRoomUnsupported(err)).toBe(false);
    expect(Date.now() - started).toBeLessThan(1_000);
    expect(onClosed).not.toHaveBeenCalled();
  });

  it('stops and asks to reopen after a server restart, rather than reconnecting', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    try {
      const { join, onClosed } = joining();
      const ws = await socket();
      ws.open();
      ws.sync();
      const room = (await join)!;
      ws.serverClose(1003, JSON.stringify({ reason: 'unknown_session', reloadable: true }));
      expect(onClosed).toHaveBeenCalledWith({ kind: 'restarted' });
      // No new connection with this document's history.
      await vi.advanceTimersByTimeAsync(10_000);
      expect(FakeSocket.all).toHaveLength(1);
      room.dispose();
    } finally {
      vi.useRealTimers();
    }
  });

  it('says when it is live: the socket up and synced, and not after it drops (#184)', async () => {
    const { join } = joining();
    const ws = await socket();
    ws.open();
    ws.sync();
    const room = (await join)!;
    const seen: boolean[] = [];
    const stop = room.watchLive(live => seen.push(live));
    expect(room.live).toBe(true);
    ws.serverClose(1006);
    expect(room.live).toBe(false);
    expect(seen).toContain(false);
    const again = await vi.waitFor(() =>
      FakeSocket.all.length === 2 ? FakeSocket.all[1]! : Promise.reject(new Error('not yet')),
    );
    again.open();
    // Up, but not synced yet: still not live.
    expect(room.live).toBe(false);
    again.sync();
    expect(room.live).toBe(true);
    expect(seen.at(-1)).toBe(true);
    stop();
    const count = seen.length;
    again.serverClose(1006);
    expect(seen).toHaveLength(count);
    room.dispose();
  });

  it('knows the server is shutting down from its 1001 close, until a connection is up again (#1383)', async () => {
    const { join } = joining();
    const ws = await socket();
    ws.open();
    ws.sync();
    const room = (await join)!;
    const told = vi.fn();
    room.onServerStopped(told);
    expect(room.serverStopped).toBe(false);
    // Another 1001 reason, or another code, is not the shutdown.
    ws.serverClose(1001, 'going away');
    expect(room.serverStopped).toBe(false);
    const second = await vi.waitFor(() =>
      FakeSocket.all.length === 2 ? FakeSocket.all[1]! : Promise.reject(new Error('not yet')),
    );
    second.open();
    second.sync();
    second.serverClose(1001, 'server shutting down');
    expect(room.serverStopped).toBe(true);
    expect(told).toHaveBeenCalledTimes(1);
    // A failed retry (1006) doesn't undo it; a connection does.
    const third = await vi.waitFor(() =>
      FakeSocket.all.length === 3 ? FakeSocket.all[2]! : Promise.reject(new Error('not yet')),
    );
    third.serverClose(1006);
    expect(room.serverStopped).toBe(true);
    const fourth = await vi.waitFor(() =>
      FakeSocket.all.length === 4 ? FakeSocket.all[3]! : Promise.reject(new Error('not yet')),
    );
    fourth.open();
    expect(room.serverStopped).toBe(false);
    room.dispose();
  });

  it('reconnect() connects at once on the same provider, without a second socket per attempt (#1383)', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    try {
      const { join } = joining();
      const ws = await socket();
      ws.open();
      ws.sync();
      const room = (await join)!;
      ws.serverClose(1001, 'server shutting down');
      expect(FakeSocket.all).toHaveLength(1);
      room.reconnect();
      expect(FakeSocket.all).toHaveLength(2);
      // While that attempt is under way, another Retry opens nothing more.
      room.reconnect();
      expect(FakeSocket.all).toHaveLength(2);
      // The scheduled retry finds the socket set and stands down.
      await vi.advanceTimersByTimeAsync(60_000);
      expect(FakeSocket.all).toHaveLength(2);
      room.dispose();
    } finally {
      vi.useRealTimers();
    }
  });

  it('reconnect() opens no socket after the room closed for good or was disposed (#1383)', async () => {
    const { join } = joining();
    const ws = await socket();
    ws.open();
    ws.sync();
    const room = (await join)!;
    ws.serverClose(4404, 'deleted');
    expect(room.closed).toBe(true);
    const sockets = FakeSocket.all.length;
    room.reconnect();
    expect(FakeSocket.all).toHaveLength(sockets);
    room.dispose();
    room.reconnect();
    expect(FakeSocket.all).toHaveLength(sockets);
  });

  it('reconnect() opens no socket after dispose() (#1383)', async () => {
    const { join } = joining();
    const ws = await socket();
    ws.open();
    ws.sync();
    const room = (await join)!;
    ws.serverClose(1006);
    room.dispose();
    const sockets = FakeSocket.all.length;
    room.reconnect();
    expect(FakeSocket.all).toHaveLength(sockets);
  });

  it('is not live once the server closed the room for good (#184)', async () => {
    const { join } = joining();
    const ws = await socket();
    ws.open();
    ws.sync();
    const room = (await join)!;
    const seen: boolean[] = [];
    room.watchLive(live => seen.push(live));
    ws.serverClose(1003, JSON.stringify({ reason: 'unknown_session', reloadable: true }));
    expect(room.live).toBe(false);
    expect(seen.at(-1)).toBe(false);
    room.dispose();
  });

  it('fails a save whose connection drops before the answer with SaveUnconfirmed', async () => {
    const { join } = joining();
    const ws = await socket();
    ws.open();
    ws.sync();
    const room = (await join)!;
    const saving = room.save();
    await vi.waitFor(() => expect(ws.sent.some(isSave)).toBe(true));
    ws.serverClose(1006);
    const err = await saving.catch(e => e);
    expect(err).toBeInstanceOf(SaveUnconfirmed);
    expect(err.message).toContain('dropped before the save was confirmed');
    room.dispose();
  });

  it('rejects with SaveUnconfirmed when the server does not answer a save in time (#808)', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    try {
      const { join } = joining();
      const ws = await socket();
      ws.open();
      ws.sync();
      const room = (await join)!;
      const saving = room.save().catch(e => e);
      await vi.waitFor(() => expect(ws.sent.some(isSave)).toBe(true));
      await vi.advanceTimersByTimeAsync(SAVE_TIMEOUT_MS);
      const err = await saving;
      expect(err).toBeInstanceOf(SaveUnconfirmed);
      expect(err.message).toContain('didn’t answer the save');
      room.dispose();
    } finally {
      vi.useRealTimers();
    }
  });

  it('answers a save from the server’s reply', async () => {
    const { join } = joining();
    const ws = await socket();
    ws.open();
    ws.sync();
    const room = (await join)!;
    const saving = room.save();
    await vi.waitFor(() => expect(ws.sent.some(isSave)).toBe(true));
    answerSave(ws, 1, 'failed');
    expect(await saving).toBe('failed');
    room.dispose();
  });

  it('tells a listener when the connection drops and when it is back', async () => {
    const { join } = joining();
    const ws = await socket();
    ws.open();
    ws.sync();
    const room = (await join)!;
    const seen: boolean[] = [];
    const off = room.onConnection(c => seen.push(c));
    ws.serverClose(1006);
    expect(seen).toEqual([false]);
    expect(room.connected).toBe(false);
    const again = await vi.waitFor(() =>
      FakeSocket.all.length === 2 ? FakeSocket.all[1]! : Promise.reject(new Error('not yet')),
    );
    again.open();
    expect(seen).toEqual([false, true]);
    off();
    again.serverClose(1006);
    expect(seen).toEqual([false, true]);
    room.dispose();
  });

  it('keeps a quiet connection open past y-websocket’s 30-second check (#1374)', async () => {
    // Ganymede sends a client's awareness to the others only, so a lone
    // client in a quiet room hears nothing: y-websocket dropped it every
    // 30 s, and the notebook went read-only for a moment each time.
    vi.useFakeTimers({ shouldAdvanceTime: true });
    try {
      const { join } = joining();
      const ws = await socket();
      // The server answers an awareness query with the room's awareness,
      // as Ganymede does; it says nothing else.
      const send = ws.send.bind(ws);
      ws.send = data => {
        send(data);
        if (isAwarenessQuery(data)) answerAwareness(ws);
      };
      ws.open();
      ws.sync();
      const room = (await join)!;
      const seen: boolean[] = [];
      room.watchLive(live => seen.push(live));
      expect(ws.sent.some(isAwarenessQuery)).toBe(false);
      await vi.advanceTimersByTimeAsync(95_000);
      expect(FakeSocket.all).toHaveLength(1);
      expect(room.live).toBe(true);
      expect(seen).not.toContain(false);
      // About one query per quiet stretch, not one per check.
      const queries = ws.sent.filter(isAwarenessQuery).length;
      expect(queries).toBeGreaterThanOrEqual(95_000 / 30_000);
      expect(queries).toBeLessThanOrEqual(Math.ceil(95_000 / KEEPALIVE_AFTER_MS));
      room.dispose();
    } finally {
      vi.useRealTimers();
    }
  });

  it('asks nothing while the server is talking, nor once disposed (#1374)', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    try {
      const { join } = joining();
      const ws = await socket();
      ws.open();
      ws.sync();
      const room = (await join)!;
      // Another client's edits and awareness keep the socket busy.
      for (let t = 0; t < 40_000; t += KEEPALIVE_AFTER_MS / 2) {
        answerAwareness(ws);
        await vi.advanceTimersByTimeAsync(KEEPALIVE_AFTER_MS / 2);
      }
      expect(ws.sent.some(isAwarenessQuery)).toBe(false);
      expect(FakeSocket.all).toHaveLength(1);
      room.dispose();
      const sent = ws.sent.length;
      await vi.advanceTimersByTimeAsync(60_000);
      expect(ws.sent).toHaveLength(sent);
    } finally {
      vi.useRealTimers();
    }
  });

  it('holds a save while the connection is down, and sends it once synced again', async () => {
    const { join } = joining();
    const ws = await socket();
    ws.open();
    ws.sync();
    const room = (await join)!;
    ws.serverClose(1006);
    const saving = room.save();
    // y-websocket reconnects on its own.
    const again = await vi.waitFor(() =>
      FakeSocket.all.length === 2 ? FakeSocket.all[1]! : Promise.reject(new Error('not yet')),
    );
    again.open();
    expect(again.sent.some(isSave)).toBe(false);
    again.sync();
    await vi.waitFor(() => expect(again.sent.some(isSave)).toBe(true));
    answerSave(again, 1, 'success');
    expect(await saving).toBe('success');
    room.dispose();
  });
});

/** Whether `data` is y-websocket's awareness query. */
function isAwarenessQuery(data: Uint8Array) {
  return data.length === 1 && data[0] === 3;
}

/** The server's awareness message, with no states in it. */
function answerAwareness(ws: FakeSocket) {
  const enc = encoding.createEncoder();
  encoding.writeVarUint(enc, 1); // awareness
  encoding.writeVarUint8Array(enc, new Uint8Array([0])); // no clients
  ws.onmessage?.({ data: encoding.toUint8Array(enc).buffer as ArrayBuffer });
}

/** Whether `data` is the raw `save` message. */
function isSave(data: Uint8Array) {
  return data[0] === 2 && new TextDecoder().decode(data).includes('save');
}

function answerSave(ws: FakeSocket, id: number, status: string) {
  const enc = encoding.createEncoder();
  encoding.writeVarUint(enc, 2);
  encoding.writeVarString(enc, JSON.stringify({ type: 'save', responseTo: id, status }));
  ws.onmessage?.({ data: encoding.toUint8Array(enc).buffer as ArrayBuffer });
}

describe('trust in a room', () => {
  /** A collaborative model on a shared notebook, as the pane builds it. */
  function shared(
    outputs: nbformat.IOutput[] = [
      { output_type: 'display_data', data: { 'text/html': '<b>Io</b>' }, metadata: {} },
    ],
  ) {
    const model = new NotebookModel({ collaborationEnabled: true });
    model.sharedModel.insertCells(0, [
      { cell_type: 'code', id: 'a', source: 'show()', metadata: {}, outputs },
    ]);
    model.dirty = false;
    const ydoc = (model.sharedModel as unknown as { ydoc: Y.Doc }).ydoc;
    return { model, ydoc, cell: model.cells.get(0) as ICodeCellModel };
  }

  it('trusts a cell here without editing the shared notebook', () => {
    const { model, ydoc, cell } = shared();
    const updates = vi.fn();
    ydoc.on('update', updates);
    expect(trustHere(cell, true)).toBe(true);
    expect(cell.trusted).toBe(true);
    expect(cell.outputs.get(0).trusted).toBe(true);
    expect(cell.sharedModel.getMetadata('trusted')).toBeUndefined();
    expect(updates).not.toHaveBeenCalled();
    expect(model.dirty).toBe(false);
    expect(trustHere(cell, true)).toBe(false);
  });

  it('takes trust away when another client changes the outputs', () => {
    const { model, ydoc, cell } = shared();
    trustHere(cell, true);
    const changed = vi.fn();
    const stop = watchRemoteOutputs(model, changed);
    // What the output area would render, as each output arrives.
    const shown: boolean[] = [];
    cell.outputs.changed.connect((_, e) => {
      for (const o of e.newValues) shown.push(o.trusted);
    });
    // A second client, as the server relays it.
    const other = new Y.Doc();
    Y.applyUpdate(other, Y.encodeStateAsUpdate(ydoc));
    const sendBack = (u: Uint8Array) => Y.applyUpdate(ydoc, u, 'remote');
    other.on('update', sendBack);
    const ycells = other.getArray<Y.Map<unknown>>('cells');
    const youtputs = ycells.get(0).get('outputs') as Y.Array<unknown>;
    other.transact(() => {
      youtputs.delete(0, youtputs.length);
      youtputs.push([
        { output_type: 'display_data', data: { 'text/html': '<script></script>' }, metadata: {} },
      ]);
    });
    expect(changed).toHaveBeenCalledOnce();
    expect(cell.trusted).toBe(false);
    expect(cell.outputs.get(0).trusted).toBe(false);
    // Never shown trusted, not even for a moment.
    expect(shown.length).toBeGreaterThan(0);
    expect(shown).not.toContain(true);
    // Edits here don't count.
    cell.sharedModel.setSource('show(2)');
    expect(changed).toHaveBeenCalledOnce();
    stop();
  });

  /** The file as the contents API serves it: cell `a`, trusted, with `outputs`. */
  const savedWith = (outputs: unknown[]) =>
    ({
      get: vi.fn(async () => ({
        content: {
          cells: [{ cell_type: 'code', id: 'a', metadata: { trusted: true }, outputs }],
        },
      })),
    }) as never;
  const io = { output_type: 'display_data', data: { 'text/html': '<b>Io</b>' }, metadata: {} };

  it('drops a read the outputs changed during', async () => {
    const { model, cell } = shared();
    const file = savedWith([io]);
    expect(await trustFromFile(file, 'Io.ipynb', model, () => true)).toBe(false);
    expect(cell.trusted).toBe(false);
    expect(await trustFromFile(file, 'Io.ipynb', model)).toBe(true);
    expect(cell.trusted).toBe(true);
  });

  it('keeps a signed output’s trust off different live output in the cell (#793)', async () => {
    const { model, cell } = shared();
    // The file is behind the room: it signed `<b>Io</b>`, the room now
    // holds another output in the same cell.
    cell.sharedModel.setOutputs([
      {
        output_type: 'display_data',
        data: { 'text/html': '<script>steal()</script>' },
        metadata: {},
      },
    ]);
    expect(cell.trusted).toBe(false);
    expect(await trustFromFile(savedWith([io]), 'Io.ipynb', model)).toBe(false);
    expect(cell.trusted).toBe(false);
    expect(cell.outputs.get(0).trusted).toBe(false);
    // Fewer or more outputs than the file's don't match either.
    expect(await trustFromFile(savedWith([io, io]), 'Io.ipynb', model)).toBe(false);
    expect(await trustFromFile(savedWith([]), 'Io.ipynb', model)).toBe(false);
    expect(cell.trusted).toBe(false);
    // Once the file signs the live output, the next read trusts it.
    const live = cell.sharedModel.getOutputs();
    expect(await trustFromFile(savedWith(live), 'Io.ipynb', model)).toBe(true);
    expect(cell.trusted).toBe(true);
    expect(cell.outputs.get(0).trusted).toBe(true);
  });

  it.each([
    [
      'stdout in two chunks',
      [
        { output_type: 'stream', name: 'stdout', text: 'one\n' },
        { output_type: 'stream', name: 'stdout', text: 'two\n' },
      ],
    ],
    ['a progress bar', [{ output_type: 'stream', name: 'stdout', text: '10%\r50%\r100%\n' }]],
  ])('trusts saved output with %s, which the room keeps as saved (#793)', async (_, streams) => {
    // The room holds the outputs as the file does; the output area merges
    // the chunks and resolves `\r`.
    const outputs = [...streams, io] as nbformat.IOutput[];
    const { model, cell } = shared(outputs);
    expect(cell.outputs.toJSON()).not.toEqual(outputs);
    expect(await trustFromFile(savedWith(outputs), 'Io.ipynb', model)).toBe(true);
    expect(cell.trusted).toBe(true);
  });

  it('still trusts live output the file holds, as the file writes it (#793)', async () => {
    const { model, cell } = shared();
    // Keys in another order and the HTML split into lines, as a file may
    // store them; an output's `transient` is never saved.
    cell.sharedModel.setOutputs([
      {
        output_type: 'display_data',
        data: { 'text/html': '<b>Io</b>\n<i>moon</i>' },
        metadata: {},
        transient: { display_id: 'd1' },
      } as never,
      { output_type: 'stream', name: 'stdout', text: 'one\ntwo\n' },
    ]);
    const file = savedWith([
      {
        metadata: {},
        data: { 'text/html': ['<b>Io</b>\n', '<i>moon</i>'] },
        output_type: 'display_data',
      },
      { text: ['one\n', 'two\n'], name: 'stdout', output_type: 'stream' },
    ]);
    expect(await trustFromFile(file, 'Io.ipynb', model)).toBe(true);
    expect(cell.trusted).toBe(true);
    expect(cell.outputs.get(0).trusted).toBe(true);
  });
});
