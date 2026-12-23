import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import {
  agentLocalRoot,
  agentNotebookId,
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

const STORE = 'ganymede-ui:agent-keys';
const app: BackendConfig = { kind: 'ganymede', url: '', token: '' };
const thisMac: BackendConfig = { ...app, machine: 'this-mac' };
const remote: BackendConfig = { kind: 'ganymede', url: 'http://io:8888', token: '' };
const ROOT = '/Users/me/nb';

const seed = (entries: [string, string][]) =>
  localStorage.setItem(STORE, JSON.stringify(Object.fromEntries(entries)));
const stored = () => JSON.parse(localStorage.getItem(STORE) ?? '{}') as Record<string, string>;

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
    ['the browser', { kind: 'browser' }, 'Io.ipynb', ROOT, 'browser:Io.ipynb'],
  ])('%s', (_name, config, path, root, id) => {
    expect(agentNotebookId(config, path, root)).toBe(id);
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

  afterEach(() => vi.restoreAllMocks());

  it('mints a key of its own, stores it at once, and reuses it', () => {
    expect(mappedAgentStorageKey(app, 'Io.ipynb', undefined)).toBeUndefined();
    expect(localStorage.getItem(STORE)).toBeNull();
    const key = openAgentStorageKey(app, 'Io.ipynb', undefined);
    expect(key).toMatch(/^ganymede::Io\.ipynb#[0-9a-f-]{32,36}$/);
    expect(stored()).toEqual({ 'ganymede::Io.ipynb': key });
    expect(openAgentStorageKey(app, 'Io.ipynb', undefined)).toBe(key);
  });

  it('gives a new file at a renamed notebook’s path its own key', () => {
    const first = openAgentStorageKey(app, 'Untitled.ipynb', undefined);
    moveAgentStorageKeys(app, 'Untitled.ipynb', 'Io.ipynb', undefined);
    const second = openAgentStorageKey(app, 'Untitled.ipynb', undefined);
    expect(second).not.toBe(first);
    expect(openAgentStorageKey(app, 'Io.ipynb', undefined)).toBe(first);
  });

  it.each<[string, [string, string][], string]>([
    ['only the background server’s entry', [[raw, 'old-raw']], 'old-raw'],
    ['only the app’s own entry', [[id, 'old-own']], 'old-own'],
    [
      'both, the background server’s later',
      [
        [id, 'old-own'],
        [raw, 'old-raw'],
      ],
      'old-raw',
    ],
    [
      'both, the app’s own later',
      [
        [raw, 'old-raw'],
        [id, 'old-own'],
      ],
      'old-own',
    ],
  ])('on a server of this Mac finds %s', (_name, entries, want) => {
    seed(entries);
    expect(openAgentStorageKey(thisMac, 'a/Io.ipynb', ROOT)).toBe(want);
    expect(stored()).toEqual({ [id]: want });
  });

  it('on the app’s own server adopts the one background entry the path ends with', () => {
    seed([
      [raw, 'old-raw'],
      ['machine:this-mac:o.ipynb', 'not-a-segment'],
      ['machine:mini:a/Io.ipynb', 'other-machine'],
    ]);
    expect(openAgentStorageKey(app, 'Users/me/nb/a/Io.ipynb', undefined)).toBe('old-raw');
    expect(stored()).toEqual({
      'machine:this-mac:o.ipynb': 'not-a-segment',
      'machine:mini:a/Io.ipynb': 'other-machine',
      [id]: 'old-raw',
    });
  });

  it('adopts an entry whose path is the whole path', () => {
    seed([['machine:this-mac:a/Io.ipynb', 'old-raw']]);
    expect(openAgentStorageKey(app, 'a/Io.ipynb', undefined)).toBe('old-raw');
  });

  it('leaves a background entry that is a bare file name, which any new notebook could match', () => {
    seed([['machine:this-mac:Untitled.ipynb', 'old-raw']]);
    expect(openAgentStorageKey(app, 'Users/me/other/Untitled.ipynb', undefined)).toContain(
      'ganymede::Users/me/other/Untitled.ipynb#',
    );
    expect(stored()['machine:this-mac:Untitled.ipynb']).toBe('old-raw');
  });

  it('adopts neither of two background entries the path ends with', () => {
    seed([
      [raw, 'one'],
      ['machine:this-mac:Io.ipynb', 'two'],
    ]);
    expect(openAgentStorageKey(app, 'Users/me/nb/a/Io.ipynb', undefined)).toContain(`${id}#`);
    expect(Object.values(stored())).toEqual(['one', 'two', expect.any(String)]);
  });

  it('leaves background entries to a remote server’s page', () => {
    seed([[raw, 'old-raw']]);
    expect(openAgentStorageKey(remote, 'a/Io.ipynb', undefined)).not.toBe('old-raw');
    expect(stored()[raw]).toBe('old-raw');
  });

  it('moves both names with a folder, and not a lookalike', () => {
    seed([
      ['machine:this-mac:foo/Io.ipynb', 'raw'],
      ['ganymede::Users/me/nb/foo/Europa.ipynb', 'own'],
      ['machine:this-mac:foobar/Io.ipynb', 'other-raw'],
      ['ganymede::Users/me/nb/foobar/Io.ipynb', 'other-own'],
      ['ganymede::foo/Io.ipynb', 'outside-root'],
    ]);
    moveAgentStorageKeys(thisMac, 'foo', 'bar', ROOT);
    expect(Object.entries(stored())).toEqual([
      ['machine:this-mac:bar/Io.ipynb', 'raw'],
      ['ganymede::Users/me/nb/bar/Europa.ipynb', 'own'],
      ['machine:this-mac:foobar/Io.ipynb', 'other-raw'],
      ['ganymede::Users/me/nb/foobar/Io.ipynb', 'other-own'],
      ['ganymede::foo/Io.ipynb', 'outside-root'],
    ]);
  });

  it('drops both names on a delete', () => {
    seed([
      [raw, 'raw'],
      [id, 'own'],
      ['ganymede::Users/me/nb/ab.ipynb', 'other'],
    ]);
    moveAgentStorageKeys(thisMac, 'a', null, ROOT);
    expect(stored()).toEqual({ 'ganymede::Users/me/nb/ab.ipynb': 'other' });
  });

  it('evicts the least recently opened past 5000 notebooks', () => {
    seed(Array.from({ length: 5000 }, (_, i) => [`ganymede::${i}.ipynb`, `k${i}`]));
    // Opening the oldest moves it to the end.
    expect(openAgentStorageKey(app, '0.ipynb', undefined)).toBe('k0');
    openAgentStorageKey(app, 'new.ipynb', undefined);
    const map = stored();
    expect(Object.keys(map)).toHaveLength(5000);
    expect(map['ganymede::0.ipynb']).toBe('k0');
    expect(map['ganymede::1.ipynb']).toBeUndefined();
  });

  it.each(['not json', '[1]', '"x"', 'null'])('starts over from stored %s', junk => {
    localStorage.setItem(STORE, junk);
    const key = openAgentStorageKey(app, 'Io.ipynb', undefined);
    expect(stored()).toEqual({ 'ganymede::Io.ipynb': key });
  });

  it('skips stored values that aren’t keys', () => {
    localStorage.setItem(STORE, JSON.stringify({ 'ganymede::Io.ipynb': 7, 'ganymede::b': '' }));
    expect(openAgentStorageKey(app, 'Io.ipynb', undefined)).toContain('ganymede::Io.ipynb#');
  });

  it('keeps a key for the page’s life when storage is full', () => {
    seed([['ganymede::other.ipynb', 'other']]);
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
      throw new DOMException('full', 'QuotaExceededError');
    });
    const key = openAgentStorageKey(app, 'Io.ipynb', undefined);
    expect(openAgentStorageKey(app, 'Io.ipynb', undefined)).toBe(key);
  });
});
