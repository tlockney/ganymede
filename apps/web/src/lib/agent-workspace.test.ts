import { beforeEach, describe, expect, it } from 'vitest';
import {
  moveAgentStorageKeys,
  rememberAgentStorageKey,
  resetAgentStorageKeysForTests,
  resolveAgentStorageKey,
  resolveAgentWorkspaceRoot,
} from './agent-workspace';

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

describe('agent storage key migration across renames', () => {
  it('preserves storageKey across file rename, parent folder rename, and clears on delete', () => {
    const scope = 'ganymede:http://localhost:8888';
    const initial = resolveAgentStorageKey(scope, 'moons/Io.ipynb');
    expect(initial).toBe(`${scope}:moons/Io.ipynb`);

    rememberAgentStorageKey(scope, 'moons/Io.ipynb', initial);

    // Notebook rename keeps the exact original storage key.
    moveAgentStorageKeys(scope, 'moons/Io.ipynb', 'moons/Europa.ipynb');
    expect(resolveAgentStorageKey(scope, 'moons/Europa.ipynb')).toBe(initial);
    expect(resolveAgentStorageKey(scope, 'moons/Io.ipynb')).toBe(`${scope}:moons/Io.ipynb`);

    // Parent folder rename keeps the exact original storage key too.
    moveAgentStorageKeys(scope, 'moons', 'galilean');
    expect(resolveAgentStorageKey(scope, 'galilean/Europa.ipynb')).toBe(initial);

    // Another backend scope with the same path is unaffected.
    const otherScope = 'ganymede:http://other:8888';
    rememberAgentStorageKey(otherScope, 'galilean/Europa.ipynb', `${otherScope}:orig.ipynb`);
    moveAgentStorageKeys(scope, 'galilean', null);
    expect(resolveAgentStorageKey(scope, 'galilean/Europa.ipynb')).toBe(
      `${scope}:galilean/Europa.ipynb`,
    );
    expect(resolveAgentStorageKey(otherScope, 'galilean/Europa.ipynb')).toBe(
      `${otherScope}:orig.ipynb`,
    );
  });
});
