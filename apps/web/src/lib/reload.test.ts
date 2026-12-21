import { afterEach, describe, expect, it, vi } from 'vitest';
import { UNSAVED_RELOAD, guardReload, reloadPage } from './reload';
import { handOff, handedOff, pendingHandoffs, shownHandoff } from './rename';

const SCOPE = 'ganymede:http://old';
const OTHER = 'ganymede:http://new';

const undo: (() => void)[] = [];
afterEach(() => undo.splice(0).forEach(f => f()));

describe('reloadPage (#375)', () => {
  it('saves every guarded notebook, then reloads without asking', async () => {
    const save = vi.fn(async () => true);
    undo.push(
      guardReload(() => save()),
      guardReload(() => save()),
    );
    const reload = vi.fn();
    const ask = vi.fn(() => false);
    expect(await reloadPage(reload, ask)).toBe(true);
    expect(save).toHaveBeenCalledTimes(2);
    expect(ask).not.toHaveBeenCalled();
    expect(reload).toHaveBeenCalledOnce();
  });

  it('asks when a notebook stays unsaved, and keeps the page on No', async () => {
    undo.push(
      guardReload(async () => true),
      guardReload(async () => {
        throw new Error('disk full');
      }),
    );
    const reload = vi.fn();
    const ask = vi.fn(() => false);
    expect(await reloadPage(reload, ask)).toBe(false);
    expect(ask).toHaveBeenCalledWith(UNSAVED_RELOAD);
    expect(reload).not.toHaveBeenCalled();
    expect(await reloadPage(reload, () => true)).toBe(true);
    expect(reload).toHaveBeenCalledOnce();
  });

  it('forgets a guard once it is removed', async () => {
    const save = vi.fn(async () => false);
    guardReload(save)();
    const reload = vi.fn();
    expect(await reloadPage(reload, () => false)).toBe(true);
    expect(save).not.toHaveBeenCalled();
  });
});

describe('reloadPage and a closed notebook’s last save (#375)', () => {
  it('waits for the save, and asks with why it failed', async () => {
    let finish!: (why?: string) => void;
    handOff(SCOPE, 'moons/Io.ipynb', new Promise(r => (finish = r)));
    const reload = vi.fn();
    const ask = vi.fn(() => false);
    const reloading = reloadPage(reload, ask);
    await Promise.resolve();
    expect(reload).not.toHaveBeenCalled();
    finish('Couldn’t save the latest edits to Io.ipynb: Disk full');
    expect(await reloading).toBe(false);
    expect(ask).toHaveBeenCalledWith(
      `Couldn’t save the latest edits to Io.ipynb: Disk full\n\n${UNSAVED_RELOAD}`,
    );
    expect(reload).not.toHaveBeenCalled();
    // Said once: neither the next reload nor the reopened pane says it again.
    expect(handedOff(SCOPE, 'moons/Io.ipynb')).toBeUndefined();
    expect(await reloadPage(reload, ask)).toBe(true);
    expect(ask).toHaveBeenCalledOnce();
  });

  it('reports a save that failed before Reload was clicked', async () => {
    handOff(
      SCOPE,
      'moons/Io.ipynb',
      Promise.resolve('Couldn’t save the latest edits to Io.ipynb: Gone'),
    );
    await new Promise(r => setTimeout(r, 0));
    const ask = vi.fn(() => true);
    const reload = vi.fn();
    expect(await reloadPage(reload, ask)).toBe(true);
    expect(ask).toHaveBeenCalledWith(
      `Couldn’t save the latest edits to Io.ipynb: Gone\n\n${UNSAVED_RELOAD}`,
    );
    expect(reload).toHaveBeenCalledOnce();
  });

  it('waits for and reports the saves of every server', async () => {
    handOff(
      SCOPE,
      'moons/Io.ipynb',
      Promise.resolve('Couldn’t save the latest edits to Io.ipynb: Old'),
    );
    handOff(
      OTHER,
      'moons/Io.ipynb',
      Promise.resolve('Couldn’t save the latest edits to Io.ipynb: New'),
    );
    await new Promise(r => setTimeout(r, 0));
    const ask = vi.fn(() => true);
    expect(await reloadPage(vi.fn(), ask)).toBe(true);
    expect(ask).toHaveBeenCalledWith(
      `Couldn’t save the latest edits to Io.ipynb: Old\n\nCouldn’t save the latest edits to Io.ipynb: New\n\n${UNSAVED_RELOAD}`,
    );
    expect(handedOff(SCOPE, 'moons/Io.ipynb')).toBeUndefined();
    expect(handedOff(OTHER, 'moons/Io.ipynb')).toBeUndefined();
  });

  it('lists each of two same-named notebooks that fail alike, and a save under two paths once (#1294)', async () => {
    const why = 'Couldn’t save the latest edits to Io.ipynb: Disk full';
    handOff(SCOPE, 'a/Io.ipynb', Promise.resolve(why));
    handOff(SCOPE, 'b/Io.ipynb', Promise.resolve(why));
    const work = Promise.resolve('Couldn’t save the latest edits to Ganymede.ipynb: Gone');
    handOff(SCOPE, 'c/Ganymede.ipynb', Promise.resolve(undefined));
    handOff(SCOPE, 'c/Ganymede.ipynb', work);
    handOff(SCOPE, 'd/Ganymede.ipynb', work);
    await new Promise(r => setTimeout(r, 0));
    const ask = vi.fn(() => true);
    expect(await reloadPage(vi.fn(), ask)).toBe(true);
    expect(ask).toHaveBeenCalledWith(
      `${why}\n\n${why}\n\nCouldn’t save the latest edits to Ganymede.ipynb: Gone\n\n${UNSAVED_RELOAD}`,
    );
  });

  it('lists a failure the page also told while it waited (#1289)', async () => {
    let finish!: (why?: string) => void;
    handOff(SCOPE, 'moons/Io.ipynb', new Promise(r => (finish = r)));
    const [pending] = pendingHandoffs();
    // The page tells the person as soon as the save fails, as App does.
    void pending!.then(why => why && shownHandoff(pending!));
    const ask = vi.fn(() => false);
    const reload = vi.fn();
    const reloading = reloadPage(reload, ask);
    finish('Couldn’t save the latest edits to Io.ipynb: Gone');
    // The page's notice goes with the page: the confirm still says why.
    expect(await reloading).toBe(false);
    expect(ask).toHaveBeenCalledOnce();
    expect(ask).toHaveBeenCalledWith(expect.stringContaining('Io.ipynb: Gone'));
    expect(reload).not.toHaveBeenCalled();
  });

  it('reloads without asking once the save is done', async () => {
    handOff(SCOPE, 'moons/Io.ipynb', Promise.resolve(undefined));
    const reload = vi.fn();
    const ask = vi.fn(() => false);
    expect(await reloadPage(reload, ask)).toBe(true);
    expect(ask).not.toHaveBeenCalled();
    expect(reload).toHaveBeenCalledOnce();
  });
});

describe('reloadPage clicked twice', () => {
  it('joins the run in progress instead of asking twice', async () => {
    let finish!: (saved: boolean) => void;
    undo.push(guardReload(() => new Promise(r => (finish = r))));
    const reload = vi.fn();
    const ask = vi.fn(() => true);
    const first = reloadPage(reload, ask);
    const second = reloadPage(reload, ask);
    expect(second).toBe(first);
    finish(false);
    expect(await second).toBe(true);
    expect(ask).toHaveBeenCalledOnce();
    expect(reload).toHaveBeenCalledOnce();
  });
});
