/**
 * Lightweight helpers for built-in agent workspace scoping and IndexedDB key
 * persistence across notebook/folder renames (#123, #249).
 *
 * Pure TypeScript with zero Pi runtime imports so `App.tsx` can call these
 * eagerly without pulling any agent chunks into the main bundle.
 */

import { within } from './file-actions';

const KEYS_STORAGE_KEY = 'ganymede-ui:agent-keys';
const MAX_STORED_KEYS = 500;

/** In-memory mirror used when `localStorage` is unavailable or blocked. */
const memoryKeys = new Map<string, string>();

function readKeyMap(): Map<string, string> {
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
  } catch {
    // Private mode / blocked storage: keep in-memory map for this session.
  }
}

function fullKey(scope: string, path: string): string {
  return `${scope}:${path}`;
}

/**
 * Returns the durable IndexedDB storage key for `(scope, path)`. If the
 * notebook (or an enclosing folder) was previously renamed, returns its
 * preserved original storage key so IndexedDB history stays attached.
 */
export function resolveAgentStorageKey(scope: string, path: string): string {
  const key = fullKey(scope, path);
  return readKeyMap().get(key) ?? key;
}

/** Records `(scope, path) -> storageKey` once an agent session opens for that notebook. */
export function rememberAgentStorageKey(scope: string, path: string, storageKey: string): void {
  const key = fullKey(scope, path);
  const map = readKeyMap();
  if (map.get(key) === storageKey) return;
  map.delete(key);
  map.set(key, storageKey);
  writeKeyMap(map);
}

/**
 * Updates remembered agent storage keys when a file or folder moves from `from`
 * to `to` (or is deleted when `to === null`).
 */
export function moveAgentStorageKeys(scope: string, from: string, to: string | null): void {
  if (!from) return;
  const prefix = `${scope}:`;
  const map = readKeyMap();
  let changed = false;
  for (const [entryKey, storageKey] of [...map]) {
    if (!entryKey.startsWith(prefix)) continue;
    const entryPath = entryKey.slice(prefix.length);
    if (!within(entryPath, from)) continue;
    map.delete(entryKey);
    if (to !== null) {
      const nextPath = to + entryPath.slice(from.length);
      map.set(fullKey(scope, nextPath), storageKey);
    }
    changed = true;
  }
  if (changed) writeKeyMap(map);
}

/** Clears stored agent key mappings (tests). */
export function resetAgentStorageKeysForTests(): void {
  memoryKeys.clear();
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
