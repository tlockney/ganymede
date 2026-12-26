import { IDBFactory } from 'fake-indexeddb';
import { afterEach, beforeEach, describe, expect, it, vi, type MockInstance } from 'vitest';
import { BrowserCredentialStore } from '@ganymede-ui/agent/settings';
import { agentStorageName } from '@ganymede-ui/agent/storage-name';
import {
  agentLocalRoot,
  agentNotebookId,
  isThisMacPage,
  mappedAgentStorageKey,
  moveAgentStorageKeys,
  openAgentStorageKey,
  resetAgentStorageKeysForTests,
  resolveAgentWorkspaceRoot,
} from './agent-workspace';
import type { BackendConfig } from './backends';

beforeEach(() => {
  resetAgentStorageKeysForTests();
});

describe('resolveAgentWorkspaceRoot', () => {
  it('confines Mac / server windows strictly under sidebarRoot or notebookDir and refuses empty root', () => {
    expect(
      resolveAgentWorkspaceRoot({
        sidebarRoot: 'Users/me/project',
        notebookPath: 'Users/me/project/sub/demo.ipynb',
        macRootServer: true,
      }),
    ).toBe('Users/me/project');

    // Notebook outside sidebarRoot falls back to its own folder, never /.
    expect(
      resolveAgentWorkspaceRoot({
        sidebarRoot: 'Users/me/project',
        notebookPath: 'Users/me/other/demo.ipynb',
        macRootServer: true,
      }),
    ).toBe('Users/me/other');

    // Without sidebarRoot, uses the notebook's folder.
    expect(
      resolveAgentWorkspaceRoot({
        sidebarRoot: '',
        notebookPath: 'Users/me/project/demo.ipynb',
        macRootServer: true,
      }),
    ).toBe('Users/me/project');

    // With neither folder nor nested notebook on a Mac / server, refuses file access (null).
    expect(
      resolveAgentWorkspaceRoot({
        sidebarRoot: '',
        notebookPath: undefined,
        macRootServer: true,
      }),
    ).toBeNull();
    expect(
      resolveAgentWorkspaceRoot({
        sidebarRoot: '',
        notebookPath: 'root.ipynb',
        macRootServer: true,
      }),
    ).toBeNull();
  });

  it('uses project root "" on ganymede serve and confines folder-scoped windows', () => {
    expect(
      resolveAgentWorkspaceRoot({
        sidebarRoot: '',
        notebookPath: 'sub/demo.ipynb',
        macRootServer: false,
      }),
    ).toBe('');

    expect(
      resolveAgentWorkspaceRoot({
        sidebarRoot: 'Ganymede',
        notebookPath: 'Ganymede/demo.ipynb',
        macRootServer: false,
      }),
    ).toBe('Ganymede');

    // Alternate mount outside sidebarRoot scopes to that notebook's folder.
    expect(
      resolveAgentWorkspaceRoot({
        sidebarRoot: 'Ganymede',
        notebookPath: 'Picked/sub/demo.ipynb',
        macRootServer: false,
      }),
    ).toBe('Picked/sub');
  });
});

const OLD_MAP = 'ganymede-ui:agent-keys';
const ITEM = 'ganymede-ui:agent-session:';
const app: BackendConfig = { kind: 'ganymede', url: '', token: '' };
const thisMac: BackendConfig = { ...app, machine: 'this-mac' };
const remote: BackendConfig = { kind: 'ganymede', url: 'http://io:8888', token: '' };
const ROOT = '/Users/me/nb';

/** The latest release's map: the input that is converted on first use. */
const seed = (entries: [string, string][]) =>
  localStorage.setItem(OLD_MAP, JSON.stringify(Object.fromEntries(entries)));
const put = (id: string, key: string, at: number) =>
  localStorage.setItem(ITEM + id, JSON.stringify({ key, at }));
const item = (id: string) =>
  JSON.parse(localStorage.getItem(ITEM + id) ?? 'null') as {
    key: string;
    at: number;
    since?: number;
  } | null;
/** Every stored item, as `id -> key`. */
const stored = () =>
  Object.fromEntries(
    Object.keys(localStorage)
      .filter(name => name.startsWith(ITEM))
      .map(name => [name.slice(ITEM.length), item(name.slice(ITEM.length))!.key]),
  );
/** Storage refuses to write the items `refuses` answers true for. */
function fillStorage(refuses: (name: string) => boolean = () => true) {
  const real = Storage.prototype.setItem;
  return vi.spyOn(Storage.prototype, 'setItem').mockImplementation(function (
    this: Storage,
    name,
    value,
  ) {
    if (refuses(name)) throw new DOMException('full', 'QuotaExceededError');
    real.call(this, name, value);
  });
}

describe('which notebook a conversation belongs to (#1226)', () => {
  const own = 'ganymede::Users/me/nb/a/Io.ipynb';
  it.each<[string, BackendConfig, string, string | undefined, string]>([
    ['the app’s own server', app, 'Users/me/nb/a/Io.ipynb', undefined, own],
    ['a server of this Mac', thisMac, 'a/Io.ipynb', ROOT, own],
    ['a root with a trailing slash', thisMac, '/a/Io.ipynb', `${ROOT}/`, own],
    ['the root /', thisMac, 'a/Io.ipynb', '/', 'ganymede::a/Io.ipynb'],
    ['another machine', thisMac, 'a/Io.ipynb', undefined, 'machine:this-mac:a/Io.ipynb'],
    ['a relative root', thisMac, 'a/Io.ipynb', 'nb', 'machine:this-mac:a/Io.ipynb'],
    ['a root on the app’s own page', app, 'a/Io.ipynb', ROOT, 'ganymede::a/Io.ipynb'],
    ['a root on a remote page', remote, 'a/Io.ipynb', ROOT, 'ganymede:http://io:8888:a/Io.ipynb'],
    [
      'a root on a remote page with a machine id',
      { ...remote, machine: 'io' },
      'a/Io.ipynb',
      ROOT,
      'machine:io:a/Io.ipynb',
    ],
    ['the browser', { kind: 'browser' }, 'Io.ipynb', ROOT, 'browser:Io.ipynb'],
  ])('%s', (_name, config, path, root, id) => {
    expect(agentNotebookId(config, path, root)).toBe(id);
  });

  it('treats no page of another address as this Mac’s, whatever its machine id', () => {
    const elsewhere = { ...remote, machine: 'this-mac' };
    expect(isThisMacPage(thisMac, ROOT)).toBe(true);
    expect(isThisMacPage(elsewhere, ROOT)).toBe(false);
    agentNotebookId(thisMac, 'a/Io.ipynb', ROOT);
    expect(agentNotebookId(elsewhere, 'a/Io.ipynb', undefined)).toBe('machine:this-mac:a/Io.ipynb');
  });

  it('reads the root only when the app gave an absolute path', () => {
    expect(agentLocalRoot({ ganymedeLocalRoot: ROOT })).toBe(ROOT);
    for (const bad of [undefined, 7, '', 'nb', { root: ROOT }]) {
      expect(agentLocalRoot({ ganymedeLocalRoot: bad })).toBeUndefined();
    }
  });
});

describe('agent storage keys (#1226)', () => {
  const id = 'ganymede::Users/me/nb/a/Io.ipynb';
  const raw = 'machine:this-mac:a/Io.ipynb';
  const minted = (n: number) => `x#00000000-0000-4000-8000-00000000000${n}`;

  afterEach(() => vi.restoreAllMocks());

  it('mints a key of its own, stores it at once, and reuses it', () => {
    vi.spyOn(Date, 'now').mockReturnValue(1000);
    expect(mappedAgentStorageKey(app, 'Io.ipynb', undefined)).toBeUndefined();
    expect(localStorage).toHaveLength(0);
    const key = openAgentStorageKey(app, 'Io.ipynb', undefined);
    expect(key).toMatch(/^ganymede::Io\.ipynb#[0-9a-f-]{32,36}$/);
    expect(item('ganymede::Io.ipynb')).toEqual({ key, at: 1000, since: 1000 });
    vi.spyOn(Date, 'now').mockReturnValue(2000);
    expect(openAgentStorageKey(app, 'Io.ipynb', undefined)).toBe(key);
    expect(item('ganymede::Io.ipynb')).toEqual({ key, at: 2000, since: 1000 });
  });

  it('leaves other notebooks’ items alone, those another page added included', () => {
    openAgentStorageKey(app, 'Io.ipynb', undefined);
    put('ganymede::other-page.ipynb', 'theirs', 5);
    const write = vi.spyOn(Storage.prototype, 'setItem');
    openAgentStorageKey(app, 'Europa.ipynb', undefined);
    expect(write.mock.calls.map(c => c[0])).toEqual([`${ITEM}ganymede::Europa.ipynb`]);
    expect(item('ganymede::other-page.ipynb')).toEqual({ key: 'theirs', at: 5 });
  });

  it('gives a new file at a renamed notebook’s path its own key', () => {
    const first = openAgentStorageKey(app, 'Untitled.ipynb', undefined);
    moveAgentStorageKeys(app, 'Untitled.ipynb', 'Io.ipynb', undefined);
    const second = openAgentStorageKey(app, 'Untitled.ipynb', undefined);
    expect(second).not.toBe(first);
    expect(openAgentStorageKey(app, 'Io.ipynb', undefined)).toBe(first);
  });

  describe('the latest release’s map', () => {
    it('becomes one item an entry, in its order, and goes', () => {
      seed([
        ['ganymede::a', 'one'],
        ['ganymede::b', 'two'],
      ]);
      expect(mappedAgentStorageKey(app, 'b', undefined)).toBe('two');
      expect(item('ganymede::a')).toEqual({ key: 'one', at: 0, since: 0 });
      expect(item('ganymede::b')).toEqual({ key: 'two', at: 1, since: 0 });
      expect(localStorage.getItem(OLD_MAP)).toBeNull();
    });

    it('doesn’t replace an item that exists', () => {
      put('ganymede::a', 'newer', 50);
      seed([['ganymede::a', 'old']]);
      expect(openAgentStorageKey(app, 'a', undefined)).toBe('newer');
    });

    it('stays until every entry is stored, then goes', () => {
      seed([
        ['ganymede::a', 'one'],
        ['ganymede::b', 'two'],
      ]);
      const full = fillStorage(name => name === `${ITEM}ganymede::b`);
      expect(mappedAgentStorageKey(app, 'b', undefined)).toBe('two');
      expect(mappedAgentStorageKey(app, 'b', undefined)).toBe('two');
      expect(localStorage.getItem(OLD_MAP)).not.toBeNull();
      full.mockRestore();
      expect(mappedAgentStorageKey(app, 'b', undefined)).toBe('two');
      expect(stored()).toEqual({ 'ganymede::a': 'one', 'ganymede::b': 'two' });
      expect(localStorage.getItem(OLD_MAP)).toBeNull();
    });

    it('doesn’t bring back an entry removed while it stays', () => {
      seed([
        ['ganymede::a', 'one'],
        ['ganymede::b', 'two'],
      ]);
      fillStorage(name => name === `${ITEM}ganymede::b`);
      moveAgentStorageKeys(app, 'a', null, undefined);
      expect(localStorage.getItem(OLD_MAP)).not.toBeNull();
      expect(mappedAgentStorageKey(app, 'a', undefined)).toBeUndefined();
      expect(mappedAgentStorageKey(app, 'b', undefined)).toBe('two');
    });

    it.each(['not json', '[1]', '"x"', 'null'])('is ignored when it is %s', junk => {
      localStorage.setItem(OLD_MAP, junk);
      const key = openAgentStorageKey(app, 'Io.ipynb', undefined);
      expect(stored()).toEqual({ 'ganymede::Io.ipynb': key });
    });
  });

  it.each(['not json', '[1]', 'null', '{"key":7,"at":1}', '{"key":"","at":1}', '{"key":"k"}'])(
    'replaces an item that is %s',
    junk => {
      localStorage.setItem(`${ITEM}ganymede::Io.ipynb`, junk);
      seed([['ganymede::Europa.ipynb', 'seeded']]);
      expect(mappedAgentStorageKey(app, 'Io.ipynb', undefined)).toBeUndefined();
      expect(openAgentStorageKey(app, 'Io.ipynb', undefined)).toContain('ganymede::Io.ipynb#');
    },
  );

  it('converts every background-server entry, each by its root', () => {
    seed([
      [raw, 'old-raw'],
      ['machine:this-mac:b/Europa.ipynb', 'old-europa'],
      ['machine:mini:a/Io.ipynb', 'other-machine'],
    ]);
    openAgentStorageKey(thisMac, 'new.ipynb', ROOT);
    expect(stored()).toEqual({
      [id]: 'old-raw',
      'ganymede::Users/me/nb/b/Europa.ipynb': 'old-europa',
      'machine:mini:a/Io.ipynb': 'other-machine',
      'ganymede::Users/me/nb/new.ipynb': expect.any(String),
    });
    // So the app's own server finds them.
    expect(openAgentStorageKey(app, 'Users/me/nb/b/Europa.ipynb', undefined)).toBe('old-europa');
  });

  it('converts them when files move, too', () => {
    seed([[raw, 'old-raw']]);
    moveAgentStorageKeys(thisMac, 'elsewhere', 'there', ROOT);
    expect(stored()).toEqual({ [id]: 'old-raw' });
  });

  it('never takes a background-server entry by the end of a path', () => {
    seed([[raw, 'old-raw']]);
    expect(openAgentStorageKey(app, 'Users/me/nb/a/Io.ipynb', undefined)).not.toBe('old-raw');
    expect(openAgentStorageKey(app, 'a/Io.ipynb', undefined)).not.toBe('old-raw');
    expect(openAgentStorageKey(remote, 'a/Io.ipynb', undefined)).not.toBe('old-raw');
    expect(stored()[raw]).toBe('old-raw');
  });

  it('with both names, keeps the app’s and leaves the other stored', () => {
    put(id, 'own', 1);
    put(raw, 'raw', 2);
    for (let i = 0; i < 2; i++) {
      expect(openAgentStorageKey(thisMac, 'a/Io.ipynb', ROOT)).toBe('own');
      expect(item(raw)!.key).toBe('raw');
    }
  });

  it('finds the same conversation when the page loads without its root', () => {
    const key = openAgentStorageKey(thisMac, 'a/Io.ipynb', ROOT);
    expect(mappedAgentStorageKey(thisMac, 'a/Io.ipynb', undefined)).toBe(key);
    expect(openAgentStorageKey(thisMac, 'a/Io.ipynb', undefined)).toBe(key);
    moveAgentStorageKeys(thisMac, 'a', 'b', undefined);
    expect(openAgentStorageKey(thisMac, 'b/Io.ipynb', ROOT)).toBe(key);
    // A new root names other files.
    expect(openAgentStorageKey(thisMac, 'b/Io.ipynb', '/Users/me/other')).not.toBe(key);
    expect(mappedAgentStorageKey(thisMac, 'nb/b/Io.ipynb', undefined)).toBeUndefined();
  });

  it('forgets the root of a saved connection, which may be another computer’s next', () => {
    const saved: BackendConfig = { ...app, machine: 'b7d1' };
    const key = openAgentStorageKey(saved, 'x.ipynb', ROOT);
    expect(stored()).toEqual({ 'ganymede::Users/me/nb/x.ipynb': key });
    // Its address now names another computer: the page gets no root.
    moveAgentStorageKeys(saved, 'x.ipynb', null, undefined);
    expect(openAgentStorageKey(saved, 'x.ipynb', undefined)).not.toBe(key);
    expect(stored()['ganymede::Users/me/nb/x.ipynb']).toBe(key);
  });

  describe('a page that runs a move late', () => {
    const clock = (ms: number) => vi.spyOn(Date, 'now').mockReturnValue(ms);

    it.each<[string, string | null]>([
      ['rename', 'b'],
      ['trash', null],
    ])('leaves the notebook that came after the %s alone', (_name, to) => {
      clock(100);
      const old = openAgentStorageKey(app, 'a/U.ipynb', undefined);
      moveAgentStorageKeys(app, 'a', to, undefined, 200);
      clock(300);
      const fresh = openAgentStorageKey(app, 'a/U.ipynb', undefined);
      moveAgentStorageKeys(app, 'a', to, undefined, 200);
      expect(stored()).toEqual({
        'ganymede::a/U.ipynb': fresh,
        ...(to ? { 'ganymede::b/U.ipynb': old } : {}),
      });
    });

    it('and an old notebook moved there since', () => {
      clock(100);
      const first = openAgentStorageKey(app, 'a.ipynb', undefined);
      const other = openAgentStorageKey(app, 'c.ipynb', undefined);
      moveAgentStorageKeys(app, 'a.ipynb', 'b.ipynb', undefined, 200);
      moveAgentStorageKeys(app, 'c.ipynb', 'a.ipynb', undefined, 300);
      moveAgentStorageKeys(app, 'a.ipynb', 'b.ipynb', undefined, 200);
      expect(stored()).toEqual({ 'ganymede::b.ipynb': first, 'ganymede::a.ipynb': other });
    });

    it('but moves one whose agent was only opened again since', () => {
      clock(100);
      const key = openAgentStorageKey(app, 'a.ipynb', undefined);
      clock(300);
      openAgentStorageKey(app, 'a.ipynb', undefined);
      moveAgentStorageKeys(app, 'a.ipynb', 'b.ipynb', undefined, 200);
      expect(stored()).toEqual({ 'ganymede::b.ipynb': key });
    });

    it('doesn’t replace a conversation started at the new path since', () => {
      clock(100);
      const old = openAgentStorageKey(app, 'a.ipynb', undefined);
      clock(300);
      const fresh = openAgentStorageKey(app, 'b.ipynb', undefined);
      moveAgentStorageKeys(app, 'a.ipynb', 'b.ipynb', undefined, 200);
      expect(stored()).toEqual({ 'ganymede::a.ipynb': old, 'ganymede::b.ipynb': fresh });
    });

    it('deletes one opened again since a trash only if told of it at once', () => {
      clock(100);
      const key = openAgentStorageKey(app, 'a.ipynb', undefined);
      clock(300);
      openAgentStorageKey(app, 'a.ipynb', undefined);
      moveAgentStorageKeys(app, 'a.ipynb', null, undefined, 200, true);
      expect(stored()).toEqual({ 'ganymede::a.ipynb': key });
      moveAgentStorageKeys(app, 'a.ipynb', null, undefined, 200);
      expect(stored()).toEqual({});
    });
  });

  it('writes what a move freed the room for', () => {
    put('ganymede::a/Io.ipynb', 'moving', 1);
    put('ganymede::a/Europa.ipynb', 'moving-too', 2);
    // Full until an item goes.
    const real = Storage.prototype.setItem;
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(function (this: Storage, n, v) {
      if (this.length >= 2 && this.getItem(n) === null) {
        throw new DOMException('full', 'QuotaExceededError');
      }
      real.call(this, n, v);
    });
    moveAgentStorageKeys(app, 'a', 'b', undefined);
    expect(stored()).toEqual({
      'ganymede::b/Io.ipynb': 'moving',
      'ganymede::b/Europa.ipynb': 'moving-too',
    });
  });

  it('keeps the old name stored until the new one is', () => {
    put(raw, 'old-raw', 1);
    const full = fillStorage(name => name === ITEM + id);
    // Twice: the second time finds the new one, held in memory only.
    for (let i = 0; i < 2; i++) {
      expect(openAgentStorageKey(thisMac, 'a/Io.ipynb', ROOT)).toBe('old-raw');
      expect(item(raw)!.key).toBe('old-raw');
    }
    full.mockRestore();
    expect(openAgentStorageKey(thisMac, 'a/Io.ipynb', ROOT)).toBe('old-raw');
    expect(stored()).toEqual({ [id]: 'old-raw' });
  });

  it('moves both names with a folder, and not a lookalike', () => {
    put('ganymede::Users/me/nb/foo/Io.ipynb', minted(1), 1);
    put('machine:this-mac:foo/Io.ipynb', 'loser', 2);
    put('ganymede::Users/me/nb/foobar/Io.ipynb', 'other-own', 3);
    put('ganymede::foo/Io.ipynb', 'outside-root', 4);
    moveAgentStorageKeys(thisMac, 'foo', 'bar', ROOT);
    const after = {
      'ganymede::Users/me/nb/bar/Io.ipynb': minted(1),
      'machine:this-mac:bar/Io.ipynb': 'loser',
      'ganymede::Users/me/nb/foobar/Io.ipynb': 'other-own',
      'ganymede::foo/Io.ipynb': 'outside-root',
    };
    expect(stored()).toEqual(after);
    // Each page of the server is told, so it runs again.
    moveAgentStorageKeys(thisMac, 'foo', 'bar', ROOT);
    moveAgentStorageKeys(thisMac, 'bar', 'bar', ROOT);
    expect(stored()).toEqual(after);
  });

  it('replaces the entry of the path moved onto', () => {
    put('ganymede::a', 'moving', 1);
    put('ganymede::b', 'taken', 2);
    moveAgentStorageKeys(app, 'a', 'b', undefined);
    expect(stored()).toEqual({ 'ganymede::b': 'moving' });
    moveAgentStorageKeys(app, 'a', 'b', undefined);
    expect(stored()).toEqual({ 'ganymede::b': 'moving' });
  });

  it('drops both names on a delete', () => {
    put(raw, 'raw', 1);
    put(id, 'own', 2);
    put('ganymede::Users/me/nb/ab.ipynb', 'other', 3);
    moveAgentStorageKeys(thisMac, 'a', null, ROOT);
    expect(stored()).toEqual({ 'ganymede::Users/me/nb/ab.ipynb': 'other' });
  });

  it('doesn’t bring back a key another page removed', () => {
    openAgentStorageKey(app, 'Io.ipynb', undefined);
    localStorage.removeItem(`${ITEM}ganymede::Io.ipynb`);
    expect(mappedAgentStorageKey(app, 'Io.ipynb', undefined)).toBeUndefined();
    openAgentStorageKey(app, 'Europa.ipynb', undefined);
    expect(Object.keys(stored())).toEqual(['ganymede::Europa.ipynb']);
  });

  it('nor one whose new time it couldn’t store', () => {
    openAgentStorageKey(app, 'Io.ipynb', undefined);
    const full = fillStorage();
    openAgentStorageKey(app, 'Io.ipynb', undefined);
    full.mockRestore();
    localStorage.removeItem(`${ITEM}ganymede::Io.ipynb`);
    openAgentStorageKey(app, 'Europa.ipynb', undefined);
    expect(Object.keys(stored())).toEqual(['ganymede::Europa.ipynb']);
  });

  it('holds a key storage refused, and writes it later beside the others', () => {
    put('ganymede::other.ipynb', 'other', 1);
    const full = fillStorage();
    const key = openAgentStorageKey(app, 'Io.ipynb', undefined);
    expect(openAgentStorageKey(app, 'Io.ipynb', undefined)).toBe(key);
    expect(mappedAgentStorageKey(app, 'Io.ipynb', undefined)).toBe(key);
    full.mockRestore();
    put('ganymede::other-page.ipynb', 'theirs', 2);
    openAgentStorageKey(app, 'Europa.ipynb', undefined);
    expect(stored()).toEqual({
      'ganymede::other.ipynb': 'other',
      'ganymede::other-page.ipynb': 'theirs',
      'ganymede::Io.ipynb': key,
      'ganymede::Europa.ipynb': expect.any(String),
    });
  });

  it('keeps keys for the page’s life when storage is blocked', () => {
    vi.spyOn(window, 'localStorage', 'get').mockImplementation(() => {
      throw new DOMException('blocked', 'SecurityError');
    });
    const key = openAgentStorageKey(app, 'Io.ipynb', undefined);
    moveAgentStorageKeys(app, 'Io.ipynb', 'Europa.ipynb', undefined);
    expect(mappedAgentStorageKey(app, 'Io.ipynb', undefined)).toBeUndefined();
    expect(openAgentStorageKey(app, 'Europa.ipynb', undefined)).toBe(key);
  });

  it('evicts the least recently opened past 5000 notebooks', () => {
    for (let i = 0; i < 5000; i++) put(`ganymede::${i}.ipynb`, `k${i}`, 100 + i);
    // Opening the oldest makes it the latest.
    vi.spyOn(Date, 'now').mockReturnValue(10_000);
    expect(openAgentStorageKey(app, '0.ipynb', undefined)).toBe('k0');
    // The one just opened stays, even if the clock makes it the oldest.
    vi.spyOn(Date, 'now').mockReturnValue(1);
    openAgentStorageKey(app, 'new.ipynb', undefined);
    const ids = Object.keys(stored());
    expect(ids).toHaveLength(5000);
    expect(item('ganymede::new.ipynb')).not.toBeNull();
    expect(item('ganymede::0.ipynb')!.key).toBe('k0');
    expect(item('ganymede::1.ipynb')).toBeNull();
  });
});

describe('a conversation’s database (#1232)', () => {
  let deleted: MockInstance<IDBFactory['deleteDatabase']>;
  const names = () => deleted.mock.calls.map(([name]) => name);

  beforeEach(() => {
    vi.stubGlobal('indexedDB', new IDBFactory());
    deleted = vi.spyOn(indexedDB, 'deleteDatabase');
  });
  afterEach(() => {
    vi.unstubAllGlobals();
    vi.restoreAllMocks();
  });

  const open = (name: string) =>
    new Promise<IDBDatabase>((resolve, reject) => {
      const request = indexedDB.open(name);
      request.onsuccess = () => resolve(request.result);
      request.onerror = () => reject(request.error);
    });
  const databases = async () => (await indexedDB.databases()).map(db => db.name);

  it('goes when its notebook is trashed, once no page has it open', async () => {
    const key = openAgentStorageKey(app, 'Io.ipynb', undefined);
    const session = await open(agentStorageName(key));
    moveAgentStorageKeys(app, 'Io.ipynb', null, undefined);
    expect(names()).toEqual([agentStorageName(key)]);
    expect(await databases()).toEqual([agentStorageName(key)]);
    session.close();
    await vi.waitFor(async () => expect(await databases()).toEqual([]));
  });

  it('goes for each notebook of a trashed folder, under both of its names', () => {
    put('ganymede::Users/me/nb/a/Io.ipynb', 'own', 1);
    put('machine:this-mac:a/Europa.ipynb', 'raw', 2);
    put('ganymede::Users/me/nb/b.ipynb', 'other', 3);
    moveAgentStorageKeys(thisMac, 'a', null, ROOT);
    expect(names().sort()).toEqual([agentStorageName('own'), agentStorageName('raw')].sort());
  });

  it('stays while another notebook shares its key', () => {
    put('ganymede::a', 'shared', 1);
    put('ganymede::b', 'shared', 2);
    moveAgentStorageKeys(app, 'a', null, undefined);
    expect(names()).toEqual([]);
    moveAgentStorageKeys(app, 'b', null, undefined);
    expect(names()).toEqual([agentStorageName('shared')]);
  });

  it('goes when its entry is evicted', () => {
    for (let i = 0; i < 5000; i++) put(`ganymede::${i}.ipynb`, `k${i}`, 100 + i);
    openAgentStorageKey(app, 'new.ipynb', undefined);
    expect(names()).toEqual([agentStorageName('k0')]);
  });

  it('stays when a rename replaces its entry, whichever is newer', () => {
    put('ganymede::a', 'moving', 1);
    put('ganymede::b', 'taken', 2);
    moveAgentStorageKeys(app, 'a', 'b', undefined);
    expect(stored()).toEqual({ 'ganymede::b': 'moving' });
    expect(names()).toEqual([]);
  });

  it('goes when its entry was never stored and its notebook is trashed', () => {
    fillStorage();
    const key = openAgentStorageKey(app, 'Io.ipynb', undefined);
    moveAgentStorageKeys(app, 'Io.ipynb', null, undefined);
    expect(names()).toEqual([agentStorageName(key)]);
  });

  it('stays when it was itself renamed before, then replaced', () => {
    put('ganymede::a', 'first', 1);
    put('ganymede::c', 'second', 2);
    moveAgentStorageKeys(app, 'a', 'b', undefined);
    moveAgentStorageKeys(app, 'c', 'b', undefined);
    mappedAgentStorageKey(app, 'b', undefined);
    expect(stored()).toEqual({ 'ganymede::b': 'second' });
    expect(names()).toEqual([]);
  });

  it('isn’t held up, or let go, by another notebook’s refused removal', () => {
    for (const [i, name] of ['stuck', 'a', 'c', 'gone'].entries())
      put(`ganymede::${name}`, name, i);
    const real = Storage.prototype.removeItem;
    vi.spyOn(Storage.prototype, 'removeItem').mockImplementation(function (this: Storage, name) {
      if (name === `${ITEM}ganymede::stuck`) throw new DOMException('blocked', 'SecurityError');
      real.call(this, name);
    });
    moveAgentStorageKeys(app, 'stuck', null, undefined);
    moveAgentStorageKeys(app, 'gone', null, undefined);
    expect(names()).toEqual([agentStorageName('gone')]);
    moveAgentStorageKeys(app, 'a', 'b', undefined);
    moveAgentStorageKeys(app, 'c', 'b', undefined);
    expect(names()).toEqual([agentStorageName('gone')]);
  });

  it('stays when another page stored it over a write this page had refused', () => {
    const full = fillStorage();
    openAgentStorageKey(app, 'Io.ipynb', undefined);
    full.mockRestore();
    put('ganymede::Io.ipynb', 'theirs', 5);
    mappedAgentStorageKey(app, 'Io.ipynb', undefined);
    expect(names()).toEqual([]);
  });

  it('stays when another page stored it after a removal this page had refused', () => {
    put('ganymede::a', 'gone', 1);
    const full = vi.spyOn(Storage.prototype, 'removeItem').mockImplementation(() => {
      throw new DOMException('blocked', 'SecurityError');
    });
    moveAgentStorageKeys(app, 'a', null, undefined);
    full.mockRestore();
    put('ganymede::a', 'theirs', 5);
    mappedAgentStorageKey(app, 'a', undefined);
    expect(names()).toEqual([agentStorageName('gone')]);
  });

  it('stays through a rename', () => {
    put('ganymede::a/Io.ipynb', 'moving', 1);
    moveAgentStorageKeys(app, 'a', 'b', undefined);
    expect(names()).toEqual([]);
  });

  it('stays when a rename’s new name couldn’t be stored', () => {
    put('ganymede::a', 'moving', 1);
    const full = fillStorage();
    moveAgentStorageKeys(app, 'a', 'b', undefined);
    full.mockRestore();
    expect(mappedAgentStorageKey(app, 'b', undefined)).toBe('moving');
    expect(names()).toEqual([]);
  });

  it('goes only once a refused removal is stored', () => {
    put('ganymede::a', 'gone', 1);
    const full = vi.spyOn(Storage.prototype, 'removeItem').mockImplementation(() => {
      throw new DOMException('blocked', 'SecurityError');
    });
    moveAgentStorageKeys(app, 'a', null, undefined);
    expect(mappedAgentStorageKey(app, 'a', undefined)).toBeUndefined();
    expect(names()).toEqual([]);
    full.mockRestore();
    mappedAgentStorageKey(app, 'a', undefined);
    expect(names()).toEqual([agentStorageName('gone')]);
  });

  it('stays while the old map still has its key', () => {
    // The map stays while one of its entries can't become an item. Its `kept`
    // has another key than the item, so only the map names `k`.
    seed([
      ['ganymede::kept', 'k'],
      ['ganymede::stuck', 's'],
    ]);
    put('ganymede::kept', 'newer', 1);
    put('ganymede::a', 'k', 1);
    fillStorage(name => name === `${ITEM}ganymede::stuck`);
    moveAgentStorageKeys(app, 'a', null, undefined);
    expect(item('ganymede::a')).toBeNull();
    expect(names()).toEqual([]);
  });

  it.each([
    ['missing', () => vi.stubGlobal('indexedDB', undefined)],
    [
      'refusing',
      () =>
        deleted.mockImplementation(() => {
          throw new DOMException('private', 'InvalidStateError');
        }),
    ],
  ])('is left when IndexedDB is %s', (_, broken) => {
    put('ganymede::a', 'k', 1);
    broken();
    moveAgentStorageKeys(app, 'a', null, undefined);
    expect(stored()).toEqual({});
  });
});

describe('stored items', () => {
  it('are not taken for saved API keys, which Settings lists and deletes', async () => {
    const config: BackendConfig = { kind: 'ganymede', url: '', token: '' };
    const key = openAgentStorageKey(config, 'a.ipynb', undefined);
    const store = new BrowserCredentialStore();
    expect(await store.list()).toEqual([]);
    for (const { providerId } of await store.list()) await store.delete(providerId);
    expect(mappedAgentStorageKey(config, 'a.ipynb', undefined)).toBe(key);
  });
});
