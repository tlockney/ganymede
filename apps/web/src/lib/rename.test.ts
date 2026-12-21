import { describe, expect, it, vi } from 'vitest';
import type { Contents } from '@jupyterlab/services';
import {
  handOff,
  handoffFailureOrigin,
  handedOff,
  pendingHandoffs,
  renameFile,
  renamedPath,
  shownHandoff,
  wasShown,
} from './rename';

const SCOPE = 'ganymede:http://old';
const OTHER = 'ganymede:http://new';

describe('handOff', () => {
  it('leaves a save for every pane that opens the file until it is done', async () => {
    let finish!: (failed?: string) => void;
    handOff(SCOPE, 'moons/Io.ipynb', new Promise(r => (finish = r)));
    // Twice, as StrictMode runs the pane's effect.
    const first = handedOff(SCOPE, 'moons/Io.ipynb');
    expect(first).toBeDefined();
    expect(handedOff(SCOPE, 'moons/Io.ipynb')).toBe(first);
    expect(handedOff(SCOPE, 'moons/Europa.ipynb')).toBeUndefined();
    finish('Couldn’t save');
    expect(await first).toBe('Couldn’t save');
    // A failure stays until it is shown, however late the file reopens.
    await new Promise(r => setTimeout(r, 0));
    expect(handedOff(SCOPE, 'moons/Io.ipynb')).toBe(first);
    shownHandoff(first!);
    expect(handedOff(SCOPE, 'moons/Io.ipynb')).toBeUndefined();
  });

  it('drops a save that went through once it is done', async () => {
    handOff(SCOPE, 'moons/Io.ipynb', Promise.resolve(undefined));
    expect(handedOff(SCOPE, 'moons/Io.ipynb')).toBeDefined();
    await new Promise(r => setTimeout(r, 0));
    expect(handedOff(SCOPE, 'moons/Io.ipynb')).toBeUndefined();
  });

  it('waits for every save left at the path, keeping a failure', async () => {
    let finish!: () => void;
    handOff(SCOPE, 'Io.ipynb', Promise.resolve('Couldn’t save'));
    handOff(SCOPE, 'Io.ipynb', new Promise<undefined>(r => (finish = () => r(undefined))));
    let settled = false;
    const handed = handedOff(SCOPE, 'Io.ipynb')!.then(f => ((settled = true), f));
    await new Promise(r => setTimeout(r, 0));
    expect(settled).toBe(false);
    finish();
    expect(await handed).toBe('Couldn’t save');
    shownHandoff(handedOff(SCOPE, 'Io.ipynb')!);
  });

  it('leaves one save at both paths when a pane closes mid-rename', async () => {
    let finish!: (failed?: string) => void;
    const save = new Promise<string | undefined>(r => (finish = r));
    handOff(SCOPE, 'Io.ipynb', save);
    handOff(SCOPE, 'moons/Io.ipynb', save);
    expect(handedOff(SCOPE, 'Io.ipynb')).toBe(save);
    expect(handedOff(SCOPE, 'moons/Io.ipynb')).toBe(save);
    finish();
    await save;
    await new Promise(r => setTimeout(r, 0));
    expect(handedOff(SCOPE, 'Io.ipynb')).toBeUndefined();
    expect(handedOff(SCOPE, 'moons/Io.ipynb')).toBeUndefined();
  });
});

describe('handOff by server (#1289)', () => {
  it('keeps the same path on two servers apart', async () => {
    let finishA!: (failed?: string) => void;
    const a = new Promise<string | undefined>(r => (finishA = r));
    handOff(SCOPE, 'Io.ipynb', a);
    // Another server's file at the same path has nothing to wait for.
    expect(handedOff(OTHER, 'Io.ipynb')).toBeUndefined();
    const b = Promise.resolve('Couldn’t save the latest edits to Io.ipynb: Gone');
    handOff(OTHER, 'Io.ipynb', b);
    expect(handedOff(SCOPE, 'Io.ipynb')).toBe(a);
    expect(handedOff(OTHER, 'Io.ipynb')).toBe(b);
    expect(pendingHandoffs(SCOPE)).toEqual([a]);
    expect(pendingHandoffs(OTHER)).toEqual([b]);
    expect(pendingHandoffs()).toHaveLength(2);
    expect(pendingHandoffs('ganymede:http://none')).toEqual([]);
    // Showing one leaves the other.
    shownHandoff(b);
    expect(handedOff(OTHER, 'Io.ipynb')).toBeUndefined();
    expect(handedOff(SCOPE, 'Io.ipynb')).toBe(a);
    finishA();
    await a;
    await new Promise(r => setTimeout(r, 0));
    expect(pendingHandoffs()).toEqual([]);
  });

  it('remembers which saves were shown', () => {
    const a = new Promise<string | undefined>(() => {});
    handOff(SCOPE, 'Io.ipynb', a);
    expect(wasShown(a)).toBe(false);
    shownHandoff(a);
    expect(wasShown(a)).toBe(true);
  });

  it('does not mix a scope and a path that join to the same text', () => {
    const a = new Promise<string | undefined>(() => {});
    handOff('ab', 'c', a);
    expect(handedOff('a', 'bc')).toBeUndefined();
    expect(handedOff('ab', 'c')).toBe(a);
    shownHandoff(a);
  });
});

describe('renamedPath', () => {
  it('renames in the same folder and adds .ipynb', () => {
    expect(renamedPath('moons/Untitled.ipynb', 'Io')).toBe('moons/Io.ipynb');
    expect(renamedPath('Untitled.ipynb', ' Io.ipynb ')).toBe('Io.ipynb');
  });

  it('is undefined for the same name or none', () => {
    expect(renamedPath('moons/Io.ipynb', 'Io')).toBeUndefined();
    expect(renamedPath('moons/Io.ipynb', 'Io.ipynb')).toBeUndefined();
    expect(renamedPath('moons/Io.ipynb', '   ')).toBeUndefined();
  });

  it('refuses names that leave the folder or hide the file', () => {
    expect(() => renamedPath('Io.ipynb', '../Io')).toThrow(/can’t contain/);
    expect(() => renamedPath('Io.ipynb', 'a\\b')).toThrow(/can’t contain/);
    expect(() => renamedPath('Io.ipynb', '.Io')).toThrow(/can’t start with/);
  });
});

describe('renameFile', () => {
  /** Files by path; two paths with the same id are one file (a case-insensitive disk). */
  function contents(existing: string[] | Record<string, string>) {
    const ids = Array.isArray(existing) ? Object.fromEntries(existing.map(p => [p, p])) : existing;
    return {
      get: vi.fn(async (path: string) => {
        const id = ids[path];
        if (!id) throw new Error(`Could not find file with path ${path}`);
        return { path, name: path, created: id, last_modified: id };
      }),
      rename: vi.fn(async () => ({})),
    };
  }

  it('renames through the contents API', async () => {
    const c = contents(['Io.ipynb']);
    await renameFile(c as unknown as Contents.IManager, 'Io.ipynb', 'Europa.ipynb');
    expect(c.rename).toHaveBeenCalledWith('Io.ipynb', 'Europa.ipynb');
  });

  it('refuses to replace a file that is there', async () => {
    const c = contents(['Io.ipynb', 'Europa.ipynb']);
    await expect(
      renameFile(c as unknown as Contents.IManager, 'Io.ipynb', 'Europa.ipynb'),
    ).rejects.toThrow('“Europa.ipynb” already exists. Choose another name.');
    expect(c.rename).not.toHaveBeenCalled();
  });

  it('lets a change of case through when the new name finds this file', async () => {
    // On a case-insensitive disk, `io.ipynb` is found: it is this file.
    const c = contents({ 'Io.ipynb': 'a', 'io.ipynb': 'a' });
    await renameFile(c as unknown as Contents.IManager, 'Io.ipynb', 'io.ipynb');
    expect(c.rename).toHaveBeenCalled();
  });

  it('refuses a change of case onto another file', async () => {
    // Case-sensitive storage (the browser's) can hold both.
    const c = contents({ 'Io.ipynb': 'a', 'io.ipynb': 'b' });
    await expect(
      renameFile(c as unknown as Contents.IManager, 'Io.ipynb', 'io.ipynb'),
    ).rejects.toThrow(/already exists/);
    expect(c.rename).not.toHaveBeenCalled();
  });

  it('stops when it can’t tell whether the name is taken', async () => {
    const c = contents(['Io.ipynb']);
    c.get.mockRejectedValueOnce(
      Object.assign(new Error('Forbidden'), { response: { status: 403 } }),
    );
    await expect(
      renameFile(c as unknown as Contents.IManager, 'Io.ipynb', 'Europa.ipynb'),
    ).rejects.toThrow('Forbidden');
    expect(c.rename).not.toHaveBeenCalled();
  });

  it('takes a 404 as nothing there', async () => {
    const c = contents(['Io.ipynb']);
    c.get.mockRejectedValueOnce(Object.assign(new Error('x'), { response: { status: 404 } }));
    await renameFile(c as unknown as Contents.IManager, 'Io.ipynb', 'Europa.ipynb');
    expect(c.rename).toHaveBeenCalled();
  });
});

describe('handoffFailureOrigin (#1294)', () => {
  const settled = () => new Promise(r => setTimeout(r, 0));
  const clear = () => pendingHandoffs().forEach(shownHandoff);

  it('is undefined for a save that went through', async () => {
    handOff(SCOPE, 'a/Io.ipynb', Promise.resolve(undefined));
    const [save] = pendingHandoffs(SCOPE);
    expect(await handoffFailureOrigin(save!)).toBeUndefined();
    clear();
  });

  it('is the same for one failing save under two paths, and not for two saves alike', async () => {
    const work = Promise.resolve('Couldn’t save');
    handOff(SCOPE, 'a/Io.ipynb', work);
    handOff(SCOPE, 'b/Io.ipynb', work);
    handOff(SCOPE, 'c/Io.ipynb', Promise.resolve('Couldn’t save'));
    const [a, c] = await Promise.all(pendingHandoffs(SCOPE).map(handoffFailureOrigin));
    expect(a).toBeDefined();
    expect(c).toBeDefined();
    expect(a).not.toBe(c);
    expect(pendingHandoffs(SCOPE)).toHaveLength(2);
    clear();
  });

  it('is the new work when an earlier save went through and the work failed', async () => {
    handOff(SCOPE, 'a/Io.ipynb', Promise.resolve(undefined));
    const work = Promise.resolve('Couldn’t save');
    handOff(SCOPE, 'a/Io.ipynb', work);
    handOff(SCOPE, 'b/Io.ipynb', work);
    await settled();
    const saves = pendingHandoffs(SCOPE);
    const origins = await Promise.all(saves.map(handoffFailureOrigin));
    expect(origins.every(o => o === origins[0] && o !== undefined)).toBe(true);
    clear();
  });

  it('is the earlier save’s origin when it failed and the new work went through', async () => {
    let finish!: (why?: string) => void;
    handOff(SCOPE, 'a/Io.ipynb', new Promise(r => (finish = r)));
    handOff(SCOPE, 'a/Io.ipynb', Promise.resolve(undefined));
    const [combined] = pendingHandoffs(SCOPE);
    const earlier = handoffFailureOrigin(combined!);
    finish('Couldn’t save');
    expect(await earlier).toBeDefined();
    expect(await combined).toBe('Couldn’t save');
    clear();
  });

  it('is the work when both failed, as the combined message is', async () => {
    handOff(SCOPE, 'a/Io.ipynb', Promise.resolve('Earlier'));
    const work = Promise.resolve('Later');
    handOff(SCOPE, 'a/Io.ipynb', work);
    handOff(SCOPE, 'b/Io.ipynb', work);
    const saves = pendingHandoffs(SCOPE);
    expect(saves).toHaveLength(2);
    const [x, y] = await Promise.all(saves.map(handoffFailureOrigin));
    expect(x).toBeDefined();
    expect(x).toBe(y);
    expect(await saves[0]).toBe('Later');
    clear();
  });

  it('is the rejecting promise for a rejection, and never rejects', async () => {
    const rejecting = Promise.reject(new Error('Gone'));
    handOff(SCOPE, 'a/Io.ipynb', rejecting);
    handOff(SCOPE, 'b/Io.ipynb', rejecting);
    handOff(SCOPE, 'c/Io.ipynb', Promise.reject(new Error('Gone')));
    const saves = pendingHandoffs(SCOPE);
    const [x, z] = await Promise.all(saves.map(handoffFailureOrigin));
    expect(x).toBeDefined();
    expect(z).toBeDefined();
    expect(x).not.toBe(z);
    // A rejection combined with an earlier save is the rejecting one.
    handOff(SCOPE, 'd/Io.ipynb', Promise.resolve('Earlier'));
    handOff(SCOPE, 'd/Io.ipynb', rejecting);
    const combined = pendingHandoffs(SCOPE).at(-1)!;
    expect(await handoffFailureOrigin(combined)).toBe(x);
    clear();
  });

  it('is the earlier save when it rejects and the new work goes through', async () => {
    handOff(SCOPE, 'e/Io.ipynb', Promise.reject(new Error('Earlier')));
    const [earlier] = pendingHandoffs(SCOPE);
    let finish!: (why?: string) => void;
    handOff(SCOPE, 'e/Io.ipynb', new Promise<string | undefined>(r => (finish = r)));
    const [combined] = pendingHandoffs(SCOPE);
    expect(combined).not.toBe(earlier);
    const origin = handoffFailureOrigin(combined!);
    finish(undefined);
    const o = await origin;
    expect(o).toBeDefined();
    expect(o).toBe(await handoffFailureOrigin(earlier!));
    await expect(combined).rejects.toThrow('Earlier');
    clear();
  });

  it('follows whichever rejects first when the earlier save and the new work both reject', async () => {
    for (const first of ['earlier', 'work'] as const) {
      let failEarlier!: (e: unknown) => void;
      handOff(
        SCOPE,
        'f/Io.ipynb',
        new Promise<string | undefined>((_, rej) => (failEarlier = rej)),
      );
      const [earlier] = pendingHandoffs(SCOPE);
      let failWork!: (e: unknown) => void;
      const work = new Promise<string | undefined>((_, rej) => (failWork = rej));
      // Mid-rename: the new work at the new path (combined) and the old one.
      handOff(SCOPE, 'f/Io.ipynb', work);
      handOff(SCOPE, 'g/Io.ipynb', work);
      const [combined, alone] = pendingHandoffs(SCOPE);
      expect(alone).toBe(work);
      const origins = Promise.all([combined!, alone!, earlier!].map(handoffFailureOrigin));
      if (first === 'earlier') {
        failEarlier(new Error('Earlier'));
        await settled();
        failWork(new Error('Work'));
      } else {
        failWork(new Error('Work'));
        await settled();
        failEarlier(new Error('Earlier'));
      }
      const [c, a, e] = await origins;
      expect(c).toBeDefined();
      if (first === 'earlier') {
        expect(c).toBe(e);
        expect(c).not.toBe(a);
      } else {
        expect(c).toBe(a);
        expect(c).not.toBe(e);
      }
      clear();
    }
  });

  it('stands a promise handOff did not store for itself', async () => {
    const own = Promise.resolve('Couldn’t save');
    expect(await handoffFailureOrigin(own)).toBe(await handoffFailureOrigin(own));
    expect(await handoffFailureOrigin(Promise.resolve(undefined))).toBeUndefined();
  });
});
