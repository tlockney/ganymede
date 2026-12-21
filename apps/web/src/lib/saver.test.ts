import '../test/notebook-env';
import { describe, expect, it, vi } from 'vitest';
import type * as nbformat from '@jupyterlab/nbformat';
import { NotebookModel } from '@jupyterlab/notebook';
import { ServerConnection, type Contents } from '@jupyterlab/services';
import {
  isSaveUnconfirmed,
  NotebookSaver,
  SAVE_TIMEOUT_MS,
  SaveConflict,
  SaveUnconfirmed,
} from './saver';

const LOADED = '2026-10-20T10:00:00.000000Z';

const NOTEBOOK: nbformat.INotebookContent = {
  nbformat: 4,
  nbformat_minor: 5,
  metadata: {},
  cells: [
    { cell_type: 'code', id: 'a1', source: '1', metadata: {}, outputs: [], execution_count: null },
  ],
};

/** A promise and its resolver, to hold a save in flight. */
function deferred<T>() {
  let resolve!: (v: T) => void;
  let reject!: (e: unknown) => void;
  const promise = new Promise<T>((res, rej) => ((resolve = res), (reject = rej)));
  return { promise, resolve, reject };
}

function setup(
  disk = LOADED,
  options: {
    onSaving?: (saving: boolean) => void;
    onUnconfirmed?: (unconfirmed: boolean) => void;
    timeoutMs?: number;
  } = {},
) {
  const model = new NotebookModel();
  model.fromJSON(structuredClone(NOTEBOOK));
  model.dirty = false;
  const state = { disk };
  const contents = {
    get: vi.fn(async () => ({ last_modified: state.disk })),
    save: vi.fn<(path: string, model: Partial<Contents.IModel>) => Promise<Contents.IModel>>(
      async () => {
        state.disk = new Date(Date.parse(state.disk) + 60_000).toISOString();
        return { last_modified: state.disk } as Contents.IModel;
      },
    ),
  };
  const saver = new NotebookSaver({
    contents: contents as unknown as Contents.IManager,
    path: 'Io.ipynb',
    model,
    lastModified: LOADED,
    ...options,
  });
  const edit = (source: string) => model.cells.get(0).sharedModel.setSource(source);
  return { model, contents, saver, state, edit };
}

describe('NotebookSaver', () => {
  it('saves the model and clears the dirty flag', async () => {
    const { model, contents, saver, edit } = setup();
    edit('2');
    expect(model.dirty).toBe(true);
    await saver.save();
    expect(contents.save).toHaveBeenCalledWith('Io.ipynb', {
      type: 'notebook',
      format: 'json',
      content: expect.objectContaining({ cells: [expect.objectContaining({ source: '2' })] }),
      last_modified: LOADED,
    });
    expect(model.dirty).toBe(false);
  });

  it('holds saves while the file moves, then writes to the new path', async () => {
    const { contents, saver, edit } = setup();
    const move = deferred<{ path: string }>();
    const moving = saver.move(() => move.promise);
    edit('2');
    const saving = saver.save();
    await Promise.resolve();
    expect(contents.save).not.toHaveBeenCalled();
    move.resolve({ path: 'moons/Io.ipynb' });
    await moving;
    await saving;
    expect(contents.save).toHaveBeenCalledOnce();
    expect(contents.save.mock.calls[0]![0]).toBe('moons/Io.ipynb');
  });

  it('takes the moved file’s last_modified, so the next save isn’t a conflict', async () => {
    const { contents, saver, state, edit } = setup();
    // A backend whose rename bumps the file's time.
    state.disk = '2026-10-20T11:00:00.000000Z';
    await saver.move(async () => ({ path: 'moons/Io.ipynb', lastModified: state.disk }));
    edit('2');
    await saver.save();
    expect(contents.save).toHaveBeenCalledOnce();
  });

  it('keeps the path when the move fails', async () => {
    const { contents, saver, edit } = setup();
    await expect(saver.move(async () => Promise.reject(new Error('taken')))).rejects.toThrow(
      'taken',
    );
    edit('2');
    await saver.save();
    expect(contents.save.mock.calls[0]![0]).toBe('Io.ipynb');
  });

  it('keeps the notebook dirty for an edit made during the save', async () => {
    const { model, contents, saver, edit } = setup();
    const write = deferred<Contents.IModel>();
    contents.save.mockReturnValueOnce(write.promise);
    edit('2');
    const saving = saver.save();
    await vi.waitFor(() => expect(contents.save).toHaveBeenCalled());
    edit('3');
    write.resolve({ last_modified: LOADED } as Contents.IModel);
    await saving;
    expect(model.dirty).toBe(true);
  });

  it('runs one save at a time, and skips a queued one with nothing left to save', async () => {
    const { contents, saver, edit } = setup();
    const write = deferred<Contents.IModel>();
    contents.save.mockReturnValueOnce(write.promise);
    edit('2');
    const first = saver.save();
    const second = saver.save();
    await vi.waitFor(() => expect(contents.save).toHaveBeenCalledOnce());
    write.resolve({ last_modified: LOADED } as Contents.IModel);
    await Promise.all([first, second]);
    expect(contents.save).toHaveBeenCalledOnce();
  });

  it('writes a queued save that has edits from during the first', async () => {
    const { contents, saver, edit } = setup();
    const write = deferred<Contents.IModel>();
    contents.save.mockReturnValueOnce(write.promise);
    edit('2');
    const first = saver.save();
    await vi.waitFor(() => expect(contents.save).toHaveBeenCalledOnce());
    edit('3');
    const second = saver.save();
    write.resolve({ last_modified: LOADED } as Contents.IModel);
    await Promise.all([first, second]);
    expect(contents.save).toHaveBeenCalledTimes(2);
    const content = contents.save.mock.calls[1]![1].content as nbformat.INotebookContent;
    expect(content.cells[0]!.source).toBe('3');
  });

  it('sends the last_modified of its own last save next time', async () => {
    const { contents, saver, state, edit } = setup();
    edit('2');
    await saver.save();
    const after = state.disk;
    edit('3');
    await saver.save();
    expect(contents.save.mock.calls[1]![1]).toMatchObject({ last_modified: after });
  });

  it('refuses to save over a file that changed on disk, until told to overwrite', async () => {
    const { model, contents, saver, state, edit } = setup();
    state.disk = '2026-10-20T10:05:00Z';
    edit('2');
    await expect(saver.save()).rejects.toBeInstanceOf(SaveConflict);
    expect(contents.save).not.toHaveBeenCalled();
    expect(model.dirty).toBe(true);

    await saver.save({ overwrite: true });
    expect(contents.save).toHaveBeenCalledOnce();
    expect(contents.save.mock.calls[0]![1]).not.toHaveProperty('last_modified');
    expect(model.dirty).toBe(false);
  });

  it('says whether the file changed on disk, after the save in flight', async () => {
    const { saver, state, edit } = setup();
    expect(await saver.changedOnDisk()).toBeUndefined();
    // Our own save moves the mtime on; the check waits for it and isn't fooled.
    edit('2');
    const saving = saver.save();
    expect(await saver.changedOnDisk()).toBeUndefined();
    await saving;
    state.disk = new Date(Date.parse(state.disk) + 60_000).toISOString();
    expect(await saver.changedOnDisk()).toBe(state.disk);
  });

  it('accepts the version on disk as its base, and still stops at a newer one', async () => {
    const { contents, saver, state, edit } = setup();
    const theirs = '2026-10-20T10:05:00.000Z';
    state.disk = theirs;
    edit('2');
    await expect(saver.save()).rejects.toBeInstanceOf(SaveConflict);
    await saver.accept(theirs);
    expect(await saver.changedOnDisk()).toBeUndefined();
    state.disk = '2026-10-20T10:10:00.000Z';
    expect(await saver.changedOnDisk()).toBe(state.disk);
    // Without a time, it reads the file's.
    await saver.accept();
    await saver.save();
    expect(contents.save).toHaveBeenCalledOnce();
    expect(contents.save.mock.calls[0]![1]).toMatchObject({
      last_modified: '2026-10-20T10:10:00.000Z',
    });
  });

  it('doesn’t call a file it can’t check changed', async () => {
    const { contents, saver } = setup();
    contents.get.mockRejectedValueOnce(new Error('Not found'));
    expect(await saver.changedOnDisk()).toBeUndefined();
  });

  it('allows a file within half a second of its copy, for rounded mtimes', async () => {
    const { contents, saver, state, edit } = setup();
    state.disk = '2026-10-20T10:00:00.400Z';
    edit('2');
    await saver.save();
    expect(contents.save).toHaveBeenCalledOnce();
  });

  it('turns the server’s 409 into a conflict', async () => {
    const { contents, saver, edit } = setup();
    contents.save.mockRejectedValueOnce(
      Object.assign(new Error('changed on disk'), { response: { status: 409 } }),
    );
    edit('2');
    await expect(saver.save()).rejects.toBeInstanceOf(SaveConflict);
  });

  it('passes other failures through, and stays dirty', async () => {
    const { model, contents, saver, edit } = setup();
    contents.save.mockRejectedValueOnce(new Error('Disk full'));
    edit('2');
    await expect(saver.save()).rejects.toThrow('Disk full');
    expect(model.dirty).toBe(true);
    // The queue goes on after a failure.
    await saver.save();
    expect(model.dirty).toBe(false);
  });

  it('saves when the file cannot be checked, as for a deleted file', async () => {
    const { contents, saver, edit } = setup();
    contents.get.mockRejectedValueOnce(new Error('Not found'));
    edit('2');
    await saver.save();
    expect(contents.save).toHaveBeenCalledOnce();
  });

  describe('pull (#508)', () => {
    const NEWER = '2026-10-20T10:05:00.000000Z';
    const file = { last_modified: NEWER, content: { ...NOTEBOOK } } as Contents.IModel;

    it('takes the file in place when clean, and saves from its time', async () => {
      const { model, contents, saver, edit } = setup();
      contents.get.mockResolvedValueOnce(file as never);
      const apply = vi.fn();
      expect(await saver.pull(apply)).toBe(true);
      expect(apply).toHaveBeenCalledWith(file);
      expect(model.dirty).toBe(false);
      edit('2');
      contents.get.mockResolvedValueOnce({ last_modified: NEWER } as never);
      await saver.save();
      expect(contents.save.mock.calls[0]![1]).toMatchObject({ last_modified: NEWER });
    });

    it('leaves an edited model alone', async () => {
      const { contents, saver, edit } = setup();
      edit('2');
      const apply = vi.fn();
      expect(await saver.pull(apply)).toBe(false);
      expect(apply).not.toHaveBeenCalled();
      expect(contents.get).not.toHaveBeenCalled();
    });

    it('leaves the model alone when an edit comes in during the fetch', async () => {
      const { contents, saver, edit } = setup();
      const held = deferred<Contents.IModel>();
      contents.get.mockReturnValueOnce(held.promise as never);
      const apply = vi.fn();
      const pulled = saver.pull(apply);
      await vi.waitFor(() => expect(contents.get).toHaveBeenCalled());
      edit('2');
      held.resolve(file);
      expect(await pulled).toBe(false);
      expect(apply).not.toHaveBeenCalled();
    });

    it('leaves the model alone when the caller says not now', async () => {
      const { saver } = setup();
      const apply = vi.fn();
      expect(await saver.pull(apply, () => false)).toBe(false);
      expect(apply).not.toHaveBeenCalled();
    });
  });

  it('skips a clean notebook when asked to save only if dirty', async () => {
    const savingEvents: boolean[] = [];
    const { contents, saver } = setup(LOADED, { onSaving: s => savingEvents.push(s) });
    await saver.save({ ifDirty: true });
    expect(contents.save).not.toHaveBeenCalled();
    expect(saver.saving).toBe(false);
    expect(savingEvents).toEqual([]);
  });

  describe('saving and unconfirmed states (#808)', () => {
    it('tracks saving state across an in-flight write and clears on completion or error', async () => {
      const savingEvents: boolean[] = [];
      const { contents, saver, edit } = setup(LOADED, { onSaving: s => savingEvents.push(s) });
      const write = deferred<Contents.IModel>();
      contents.save.mockReturnValueOnce(write.promise);

      edit('2');
      expect(saver.saving).toBe(false);
      const saving = saver.save();
      await vi.waitFor(() => expect(contents.save).toHaveBeenCalledOnce());
      expect(saver.saving).toBe(true);
      expect(savingEvents).toEqual([true]);

      write.resolve({ last_modified: LOADED } as Contents.IModel);
      await saving;
      expect(saver.saving).toBe(false);
      expect(savingEvents).toEqual([true, false]);

      // Also clears saving on confirmed failure without marking unconfirmed.
      contents.save.mockRejectedValueOnce(new Error('Disk full'));
      edit('3');
      await expect(saver.save()).rejects.toThrow('Disk full');
      expect(saver.saving).toBe(false);
      expect(saver.unconfirmed).toBe(false);
      expect(savingEvents).toEqual([true, false, true, false]);
    });

    it('keeps saving true across back-to-back overlapping saves without flickering false', async () => {
      const savingEvents: boolean[] = [];
      const { contents, saver, edit } = setup(LOADED, { onSaving: s => savingEvents.push(s) });
      const firstWrite = deferred<Contents.IModel>();
      const secondWrite = deferred<Contents.IModel>();
      contents.save
        .mockReturnValueOnce(firstWrite.promise)
        .mockReturnValueOnce(secondWrite.promise);

      edit('2');
      const first = saver.save();
      await vi.waitFor(() => expect(contents.save).toHaveBeenCalledTimes(1));
      expect(saver.saving).toBe(true);

      edit('3');
      const second = saver.save();
      firstWrite.resolve({ last_modified: LOADED } as Contents.IModel);
      await first;
      await vi.waitFor(() => expect(contents.save).toHaveBeenCalledTimes(2));
      // Still saving throughout the queued second write: no false flicker between writes.
      expect(saver.saving).toBe(true);
      expect(savingEvents).toEqual([true]);

      secondWrite.resolve({ last_modified: LOADED } as Contents.IModel);
      await second;
      expect(saver.saving).toBe(false);
      expect(savingEvents).toEqual([true, false]);
    });

    it('clears saving cleanly when a queued save skips after the first cleared dirty', async () => {
      const savingEvents: boolean[] = [];
      const { contents, saver, edit } = setup(LOADED, { onSaving: s => savingEvents.push(s) });
      const firstWrite = deferred<Contents.IModel>();
      contents.save.mockReturnValueOnce(firstWrite.promise);

      edit('2');
      const first = saver.save();
      const second = saver.save();
      await vi.waitFor(() => expect(contents.save).toHaveBeenCalledOnce());
      expect(saver.saving).toBe(true);

      firstWrite.resolve({ last_modified: LOADED } as Contents.IModel);
      await Promise.all([first, second]);
      expect(contents.save).toHaveBeenCalledOnce();
      expect(saver.saving).toBe(false);
      expect(savingEvents).toEqual([true, false]);
    });

    it('marks unconfirmed when a save times out and clears once a subsequent save confirms', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      try {
        const unconfirmedEvents: boolean[] = [];
        const savingEvents: boolean[] = [];
        const { model, contents, saver, edit } = setup(LOADED, {
          onSaving: s => savingEvents.push(s),
          onUnconfirmed: u => unconfirmedEvents.push(u),
        });
        const hung = deferred<Contents.IModel>();
        contents.save.mockReturnValueOnce(hung.promise);

        edit('2');
        const first = saver.save();
        await vi.waitFor(() => expect(contents.save).toHaveBeenCalledOnce());
        expect(saver.saving).toBe(true);
        expect(saver.unconfirmed).toBe(false);

        const outcome = first.catch(e => e);
        await vi.advanceTimersByTimeAsync(SAVE_TIMEOUT_MS);
        const err = await outcome;
        expect(err).toBeInstanceOf(SaveUnconfirmed);
        expect(saver.saving).toBe(false);
        expect(saver.unconfirmed).toBe(true);
        expect(model.dirty).toBe(true);
        expect(unconfirmedEvents).toEqual([true]);

        // A confirmed server failure (500 Disk full) does not falsely clear unconfirmed.
        contents.save.mockRejectedValueOnce(new Error('Disk full'));
        await expect(saver.save()).rejects.toThrow('Disk full');
        expect(saver.unconfirmed).toBe(true);

        // Next save succeeds -> clears unconfirmed and dirty.
        await saver.save();
        expect(saver.saving).toBe(false);
        expect(saver.unconfirmed).toBe(false);
        expect(model.dirty).toBe(false);
        expect(unconfirmedEvents).toEqual([true, false]);

        // A late rejection from the original hung write does not disturb state or reject unhandled.
        hung.reject(new Error('late reset'));
        await Promise.resolve();
        expect(saver.unconfirmed).toBe(false);
      } finally {
        vi.useRealTimers();
      }
    });

    it('accepts a late confirmation from a timed-out write when no newer operation ran', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      try {
        const unconfirmedEvents: boolean[] = [];
        const { model, contents, saver, edit } = setup(LOADED, {
          onUnconfirmed: u => unconfirmedEvents.push(u),
          timeoutMs: 1_000,
        });
        const slow = deferred<Contents.IModel>();
        contents.save.mockReturnValueOnce(slow.promise);

        edit('2');
        const first = saver.save().catch(e => e);
        await vi.waitFor(() => expect(contents.save).toHaveBeenCalledOnce());
        await vi.advanceTimersByTimeAsync(1_000);
        expect(await first).toBeInstanceOf(SaveUnconfirmed);
        expect(saver.unconfirmed).toBe(true);
        expect(model.dirty).toBe(true);

        // The slow HTTP response finally arrives with the server's new mtime.
        const serverMtime = '2026-10-20T10:02:00.000000Z';
        slow.resolve({ last_modified: serverMtime } as Contents.IModel);
        await vi.waitFor(() => expect(saver.unconfirmed).toBe(false));
        expect(model.dirty).toBe(false);
        expect(unconfirmedEvents).toEqual([true, false]);

        // Subsequent save uses the late response's mtime and does not conflict.
        contents.get.mockResolvedValueOnce({ last_modified: serverMtime });
        edit('3');
        await saver.save();
        expect(contents.save.mock.calls[1]![1]).toMatchObject({ last_modified: serverMtime });
      } finally {
        vi.useRealTimers();
      }
    });

    it('ignores a stale late confirmation once a newer save has started, and clears unconfirmed on pull', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      try {
        const { model, contents, saver, edit } = setup(LOADED, { timeoutMs: 1_000 });
        const stale = deferred<Contents.IModel>();
        contents.save.mockReturnValueOnce(stale.promise);

        edit('2');
        const first = saver.save().catch(e => e);
        await vi.waitFor(() => expect(contents.save).toHaveBeenCalledTimes(1));
        await vi.advanceTimersByTimeAsync(1_000);
        expect(await first).toBeInstanceOf(SaveUnconfirmed);
        expect(saver.unconfirmed).toBe(true);

        // Start and complete a newer save with a newer server mtime.
        const newerMtime = '2026-10-20T10:05:00.000000Z';
        contents.save.mockResolvedValueOnce({ last_modified: newerMtime } as Contents.IModel);
        await saver.save();
        expect(saver.unconfirmed).toBe(false);

        // Now edit again and resolve the stale save with an older mtime: must NOT clobber dirty or lastModified.
        edit('3');
        stale.resolve({ last_modified: '2026-10-20T10:01:00.000000Z' } as Contents.IModel);
        await Promise.resolve();
        expect(model.dirty).toBe(true);
        contents.get.mockResolvedValueOnce({ last_modified: newerMtime });
        await saver.save();
        expect(contents.save.mock.calls[2]![1]).toMatchObject({ last_modified: newerMtime });

        // pull() on a clean unconfirmed notebook clears unconfirmed.
        contents.save.mockRejectedValueOnce(new TypeError('Failed to fetch'));
        await expect(saver.save()).rejects.toThrow('Failed to fetch');
        expect(saver.unconfirmed).toBe(true);
        expect(model.dirty).toBe(false);
        contents.get.mockResolvedValueOnce({
          last_modified: '2026-10-20T10:10:00.000000Z',
          content: structuredClone(NOTEBOOK),
        } as never);
        expect(await saver.pull(() => {})).toBe(true);
        expect(saver.unconfirmed).toBe(false);
      } finally {
        vi.useRealTimers();
      }
    });

    it('marks unconfirmed on unreachable network errors and 504s, not on 409 or 500', async () => {
      const { contents, saver, edit } = setup();

      edit('2');
      contents.save.mockRejectedValueOnce(new TypeError('Failed to fetch'));
      await expect(saver.save()).rejects.toThrow('Failed to fetch');
      expect(saver.unconfirmed).toBe(true);

      saver.clearUnconfirmed();
      expect(saver.unconfirmed).toBe(false);

      contents.save.mockRejectedValueOnce(
        Object.assign(new Error('Gateway timeout'), { response: { status: 504 } }),
      );
      await expect(saver.save()).rejects.toThrow('Gateway timeout');
      expect(saver.unconfirmed).toBe(true);

      // Pulling a clean copy clears unconfirmed.
      saver.clearUnconfirmed();
      contents.save.mockRejectedValueOnce(
        Object.assign(new Error('conflict'), { response: { status: 409 } }),
      );
      await expect(saver.save()).rejects.toBeInstanceOf(SaveConflict);
      expect(saver.unconfirmed).toBe(false);

      expect(isSaveUnconfirmed(new SaveUnconfirmed())).toBe(true);
      expect(isSaveUnconfirmed(new ServerConnection.NetworkError(new TypeError('down')))).toBe(
        true,
      );
      expect(isSaveUnconfirmed(Object.assign(new Error('t'), { name: 'TimeoutError' }))).toBe(true);
      expect(isSaveUnconfirmed(Object.assign(new Error('a'), { name: 'AbortError' }))).toBe(true);
      expect(
        isSaveUnconfirmed(
          new Error('wrapped', { cause: Object.assign(new Error('t'), { name: 'TimeoutError' }) }),
        ),
      ).toBe(true);
      expect(
        isSaveUnconfirmed(
          new Error('wrapped', { cause: Object.assign(new Error('a'), { name: 'AbortError' }) }),
        ),
      ).toBe(true);
      expect(isSaveUnconfirmed(new Error('wrapped', { cause: new Error('disk full') }))).toBe(
        false,
      );
      expect(isSaveUnconfirmed(Object.assign(new Error('r'), { response: { status: 408 } }))).toBe(
        true,
      );
      expect(isSaveUnconfirmed(new SaveConflict('Io.ipynb'))).toBe(false);
      expect(isSaveUnconfirmed(Object.assign(new Error('s'), { response: { status: 500 } }))).toBe(
        false,
      );
    });

    it('retries a queued explicit save on a clean model after a preceding SaveUnconfirmed failure', async () => {
      const { model, contents, saver } = setup();
      expect(model.dirty).toBe(false);

      const firstWrite = deferred<Contents.IModel>();
      const secondWrite = deferred<Contents.IModel>();
      contents.save
        .mockReturnValueOnce(firstWrite.promise)
        .mockReturnValueOnce(secondWrite.promise);

      const first = saver.save();
      await vi.waitFor(() => expect(contents.save).toHaveBeenCalledTimes(1));
      // Queue an explicit save (e.g., guardClose / guardReload) while the first save is in flight.
      const second = saver.save();

      // First save fails with an unconfirmed error while the model is still clean.
      firstWrite.reject(new TypeError('Failed to fetch'));
      await expect(first).rejects.toThrow('Failed to fetch');
      expect(saver.unconfirmed).toBe(true);

      // The queued explicit save MUST NOT skip on `!model.dirty`: it retries the write.
      await vi.waitFor(() => expect(contents.save).toHaveBeenCalledTimes(2));
      secondWrite.resolve({ last_modified: LOADED } as Contents.IModel);
      await second;
      expect(saver.unconfirmed).toBe(false);
      expect(saver.saving).toBe(false);
    });

    it('marks unconfirmed when checkDisk times out before writing', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      try {
        const { contents, saver, edit } = setup(LOADED, { timeoutMs: 1_000 });
        contents.get.mockReturnValueOnce(new Promise(() => {}) as never);

        edit('2');
        const outcome = saver.save().catch(e => e);
        await vi.waitFor(() => expect(contents.get).toHaveBeenCalledOnce());
        await vi.advanceTimersByTimeAsync(1_000);

        expect(await outcome).toBeInstanceOf(SaveUnconfirmed);
        expect(contents.save).not.toHaveBeenCalled();
        expect(saver.unconfirmed).toBe(true);
        expect(saver.saving).toBe(false);
      } finally {
        vi.useRealTimers();
      }
    });

    it('preserves dirty when a timed-out write confirms late after a subsequent edit', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      try {
        const { model, contents, saver, edit } = setup(LOADED, { timeoutMs: 1_000 });
        const slow = deferred<Contents.IModel>();
        contents.save.mockReturnValueOnce(slow.promise);

        edit('2');
        const first = saver.save().catch(e => e);
        await vi.waitFor(() => expect(contents.save).toHaveBeenCalledOnce());
        await vi.advanceTimersByTimeAsync(1_000);
        expect(await first).toBeInstanceOf(SaveUnconfirmed);
        expect(saver.unconfirmed).toBe(true);

        // User makes another edit before the slow response arrives.
        edit('3');
        const serverMtime = '2026-10-20T10:02:00.000000Z';
        slow.resolve({ last_modified: serverMtime } as Contents.IModel);
        await vi.waitFor(() => expect(saver.unconfirmed).toBe(false));
        // The earlier save confirmed, but the newer edit is still unsaved.
        expect(model.dirty).toBe(true);

        // Next save sends the late confirmation's mtime and does not falsely conflict.
        contents.get.mockResolvedValueOnce({ last_modified: serverMtime });
        await saver.save();
        expect(contents.save.mock.calls[1]![1]).toMatchObject({ last_modified: serverMtime });
        expect(model.dirty).toBe(false);
      } finally {
        vi.useRealTimers();
      }
    });

    it('clears active timeout timers on dispose so no timeout fires or leaks after dispose', async () => {
      vi.useFakeTimers();
      const setTimeoutSpy = vi.spyOn(globalThis, 'setTimeout');
      const clearTimeoutSpy = vi.spyOn(globalThis, 'clearTimeout');
      try {
        const onSaving = vi.fn();
        const onUnconfirmed = vi.fn();
        const { contents, saver, edit } = setup(LOADED, { onSaving, onUnconfirmed });
        const hung = deferred<Contents.IModel>();
        contents.save.mockReturnValueOnce(hung.promise);

        edit('2');
        setTimeoutSpy.mockClear();
        clearTimeoutSpy.mockClear();
        const rejected = vi.fn();
        void saver.save().catch(rejected);
        await vi.waitFor(() => expect(contents.save).toHaveBeenCalledOnce());
        const saveTimerIndices = setTimeoutSpy.mock.calls
          .map((c, i) => (c[1] === SAVE_TIMEOUT_MS ? i : -1))
          .filter(i => i >= 0);
        expect(saveTimerIndices.length).toBeGreaterThanOrEqual(2);
        const activeSaveTimer = setTimeoutSpy.mock.results[saveTimerIndices.at(-1)!]!.value;
        expect(clearTimeoutSpy).not.toHaveBeenCalledWith(activeSaveTimer);
        onSaving.mockClear();
        clearTimeoutSpy.mockClear();

        saver.dispose();
        expect(clearTimeoutSpy).toHaveBeenCalledWith(activeSaveTimer);

        await vi.advanceTimersByTimeAsync(SAVE_TIMEOUT_MS + 1_000);
        expect(rejected).not.toHaveBeenCalled();
        expect(onSaving).not.toHaveBeenCalled();
        expect(onUnconfirmed).not.toHaveBeenCalled();
        expect(saver.unconfirmed).toBe(false);
      } finally {
        setTimeoutSpy.mockRestore();
        clearTimeoutSpy.mockRestore();
        vi.useRealTimers();
      }
    });

    it('stops notifying saving and unconfirmed callbacks after dispose', async () => {
      const onSaving = vi.fn();
      const onUnconfirmed = vi.fn();
      const { contents, saver, edit } = setup(LOADED, { onSaving, onUnconfirmed });
      const write = deferred<Contents.IModel>();
      contents.save.mockReturnValueOnce(write.promise);

      edit('2');
      const saving = saver.save();
      await vi.waitFor(() => expect(contents.save).toHaveBeenCalledOnce());
      expect(onSaving).toHaveBeenCalledWith(true);
      onSaving.mockClear();

      saver.dispose();
      write.resolve({ last_modified: LOADED } as Contents.IModel);
      await saving;
      expect(onSaving).not.toHaveBeenCalled();
      expect(onUnconfirmed).not.toHaveBeenCalled();
    });
  });
});
