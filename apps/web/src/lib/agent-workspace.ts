/**
 * Lightweight helpers for built-in agent workspace scoping and IndexedDB key
 * persistence across notebook/folder renames (#123, #249).
 *
 * Pure TypeScript with zero Pi runtime imports so `App.tsx` can call these
 * eagerly without pulling any agent chunks into the main bundle.
 */

import { isAppServer } from './app-config';
import type { BackendConfig } from './backends';
import { within } from './file-actions';
import { recentsKey } from './recents';
import { newRunId } from './run';

const KEYS_STORAGE_KEY = 'ganymede-ui:agent-keys';
// A dropped entry loses its conversation for good: keys are minted, so
// nothing can derive one again (#1226).
const MAX_STORED_KEYS = 5000;
/** The scope of the app's own server, rooted at `/`. */
const APP_SCOPE = recentsKey({ kind: 'ganymede', url: '', token: '' });
/** The Mac app's mount of its background server (`ThisMacServer.backgroundMountID`). */
const BACKGROUND_SCOPE = recentsKey({
  kind: 'ganymede',
  url: '',
  token: '',
  machine: 'this-mac',
});

/** In-memory mirror used when `localStorage` is unavailable or blocked. */
const memoryKeys = new Map<string, string>();
/** The last write failed (a full quota), so what is stored is behind memory. */
let storeBehind = false;

declare global {
  interface Window {
    /**
     * The Mac app, in a window on a server of this Mac other than its own:
     * that server's root folder (#1226).
     */
    ganymedeLocalRoot?: unknown;
  }
}

/** `window.ganymedeLocalRoot`, if it is an absolute path. */
export function agentLocalRoot(
  win: { ganymedeLocalRoot?: unknown } | null = typeof window === 'undefined' ? null : window,
): string | undefined {
  const root = win?.ganymedeLocalRoot;
  return typeof root === 'string' && root.startsWith('/') ? root : undefined;
}

/** A page on the app's origin showing another server of this Mac (#1226). */
export function isThisMacPage(config: BackendConfig, localRoot: string | undefined): boolean {
  return (
    config.kind === 'ganymede' &&
    config.url === '' &&
    !!config.machine &&
    !!agentLocalRoot({
      ganymedeLocalRoot: localRoot,
    })
  );
}

/** `path` under `root`, as the app's own server (rooted at `/`) names it. */
function fromSlash(root: string, path: string): string {
  return [root, path]
    .map(part => part.replace(/^\/+|\/+$/g, ''))
    .filter(Boolean)
    .join('/');
}

/**
 * Which notebook a conversation belongs to. A file of this Mac has one id
 * through the app's own server and through any other server here (#1226).
 */
export function agentNotebookId(
  config: BackendConfig,
  path: string,
  localRoot: string | undefined,
): string {
  return isThisMacPage(config, localRoot)
    ? fullKey(APP_SCOPE, fromSlash(localRoot!, path))
    : fullKey(recentsKey(config), path);
}

function readKeyMap(): Map<string, string> {
  if (storeBehind) return new Map(memoryKeys);
  try {
    const raw = localStorage.getItem(KEYS_STORAGE_KEY);
    if (!raw) return new Map(memoryKeys);
    const parsed: unknown = JSON.parse(raw);
    if (!parsed || typeof parsed !== 'object' || Array.isArray(parsed)) {
      return new Map(memoryKeys);
    }
    const map = new Map<string, string>();
    for (const [k, v] of Object.entries(parsed as Record<string, unknown>)) {
      if (typeof v === 'string' && v) map.set(k, v);
    }
    return map;
  } catch {
    return new Map(memoryKeys);
  }
}

function writeKeyMap(map: Map<string, string>): void {
  while (map.size > MAX_STORED_KEYS) {
    const oldest = map.keys().next().value;
    if (oldest === undefined) break;
    map.delete(oldest);
  }
  memoryKeys.clear();
  for (const [k, v] of map) memoryKeys.set(k, v);
  try {
    if (map.size === 0) localStorage.removeItem(KEYS_STORAGE_KEY);
    else localStorage.setItem(KEYS_STORAGE_KEY, JSON.stringify(Object.fromEntries(map)));
    storeBehind = false;
  } catch {
    // Private mode / blocked storage: keep in-memory map for this session.
    storeBehind = true;
  }
}

function fullKey(scope: string, path: string): string {
  return `${scope}:${path}`;
}

/**
 * The entry a session saved under the notebook's other name: its path on the
 * background server, as the latest release keyed it (#1226).
 */
function otherEntry(
  map: Map<string, string>,
  config: BackendConfig,
  path: string,
  id: string,
  localRoot: string | undefined,
): string | undefined {
  if (isThisMacPage(config, localRoot)) return fullKey(recentsKey(config), path);
  // The app's own page doesn't know the background server's root: take an
  // entry whose path the id ends with, if only one does. Not a bare file
  // name: that is any new `Untitled.ipynb`, which must start empty.
  if (map.has(id) || !isAppServer(config)) return undefined;
  const prefix = `${BACKGROUND_SCOPE}:`;
  const matches = [...map.keys()].filter(key => {
    const rel = key.slice(prefix.length);
    return key.startsWith(prefix) && !!rel && (path === rel || path.endsWith(`/${rel}`));
  });
  const only = matches.length === 1 ? matches[0]! : undefined;
  return only?.slice(prefix.length).includes('/') ? only : undefined;
}

/**
 * The IndexedDB storage key for a notebook whose agent is opening. A notebook
 * seen for the first time gets a key of its own, so a new file at a renamed
 * notebook's old path doesn't share its conversation (#1226). The entry moves
 * to the end of the map: the least recently opened is the first evicted.
 */
export function openAgentStorageKey(
  config: BackendConfig,
  path: string,
  localRoot: string | undefined,
): string {
  const map = readKeyMap();
  const id = agentNotebookId(config, path, localRoot);
  const other = otherEntry(map, config, path, id, localRoot);
  let key = map.get(id);
  let adopted = false;
  if (other !== undefined && map.has(other)) {
    // Both names saved a session: the later entry wins. The other's database stays.
    const order = [...map.keys()];
    if (key === undefined || order.indexOf(other) > order.indexOf(id)) key = map.get(other);
    map.delete(other);
    adopted = true;
  }
  key ??= `${id}#${newRunId()}`;
  if (adopted || map.get(id) !== key || [...map.keys()].at(-1) !== id) {
    map.delete(id);
    map.set(id, key);
    writeKeyMap(map);
  }
  return key;
}

/** The notebook's storage key if it has one; writes nothing. */
export function mappedAgentStorageKey(
  config: BackendConfig,
  path: string,
  localRoot: string | undefined,
): string | undefined {
  return readKeyMap().get(agentNotebookId(config, path, localRoot));
}

/**
 * Updates remembered agent storage keys when a file or folder moves from `from`
 * to `to` (or is deleted when `to === null`), under both of a notebook's names
 * on a page that has two (#1226). An entry keeps its place in the map.
 */
export function moveAgentStorageKeys(
  config: BackendConfig,
  from: string,
  to: string | null,
  localRoot: string | undefined,
): void {
  if (!from) return;
  const moves = [{ prefix: `${recentsKey(config)}:`, from, to }];
  if (isThisMacPage(config, localRoot)) {
    moves.push({
      prefix: `${APP_SCOPE}:`,
      from: fromSlash(localRoot!, from),
      to: to === null ? null : fromSlash(localRoot!, to),
    });
  }
  const map = readKeyMap();
  const renamed = new Map<string, string | null>();
  for (const key of map.keys()) {
    for (const move of moves) {
      if (!key.startsWith(move.prefix)) continue;
      const path = key.slice(move.prefix.length);
      if (!within(path, move.from)) continue;
      const next = move.to === null ? null : move.prefix + move.to + path.slice(move.from.length);
      renamed.set(key, next);
    }
  }
  if (!renamed.size) return;
  const taken = new Set(renamed.values());
  const moved = new Map<string, string>();
  for (const [key, storageKey] of map) {
    const next = renamed.get(key);
    if (next === undefined) {
      if (!taken.has(key)) moved.set(key, storageKey);
    } else if (next !== null) {
      moved.set(next, storageKey);
    }
  }
  writeKeyMap(moved);
}

/** Clears stored agent key mappings (tests). */
export function resetAgentStorageKeysForTests(): void {
  memoryKeys.clear();
  storeBehind = false;
  try {
    localStorage.removeItem(KEYS_STORAGE_KEY);
  } catch {
    // Nothing to clear.
  }
}

export interface AgentWorkspaceRootOptions {
  /** Active window/sidebar root folder ('' when unscoped / project-rooted). */
  sidebarRoot: string;
  /** Server-relative path of the open notebook, if any. */
  notebookPath?: string;
  /**
   * True when talking to the Mac app's embedded server, which serves `/`
   * (`apple/Sources/Ganymede/AppModel.swift`). On a `/` server, file tools
   * must NEVER fall back to `''` (`/`).
   */
  macRootServer: boolean;
}

/**
 * Computes the confining workspace root passed to `NotebookTarget.workspaceRoot`:
 * - On a Mac `/` embedded server, confines strictly to `sidebarRoot` (when it
 *   encloses the open notebook) or the notebook's folder; returns `null` when
 *   neither is available so `/` is never exposed.
 * - On a folder-scoped window (`sidebarRoot` non-empty), confines to
 *   `sidebarRoot` (or the notebook's folder if opened in a different mount).
 * - On a project-rooted server (`ganymede serve`, `jupyter_server`, browser
 *   storage) with no `sidebarRoot`, returns `''`.
 */
export function resolveAgentWorkspaceRoot({
  sidebarRoot,
  notebookPath,
  macRootServer,
}: AgentWorkspaceRootOptions): string | null {
  const notebookDir =
    notebookPath && notebookPath.includes('/')
      ? notebookPath.slice(0, notebookPath.lastIndexOf('/'))
      : '';
  const scoped =
    sidebarRoot && (!notebookPath || within(notebookPath, sidebarRoot))
      ? sidebarRoot
      : sidebarRoot
        ? notebookDir
        : '';
  if (macRootServer) {
    return scoped || notebookDir || null;
  }
  return scoped;
}

/** Clamps a proposed edit's cell index to an existing cell when jumping (append proposals use `cellCount`). */
export function clampJumpCellIndex(index: number, cellCount?: number): number {
  if (cellCount === undefined || cellCount <= 0) return Math.max(0, index);
  return Math.max(0, Math.min(index, cellCount - 1));
}
