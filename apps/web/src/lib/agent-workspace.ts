/**
 * Lightweight helpers for built-in agent workspace scoping and IndexedDB key
 * persistence across notebook/folder renames (#123, #249). A trash or an
 * eviction deletes the conversation's database too (ganymede#1232).
 *
 * Pure TypeScript with zero Pi runtime imports so `App.tsx` can call these
 * eagerly without pulling any agent chunks into the main bundle.
 */

import { agentStorageName } from '@ganymede-ui/agent/storage-name';
import type { BackendConfig } from './backends';
import { within } from './file-actions';
import { recentsKey } from './recents';
import { newRunId } from './run';

/**
 * One item per notebook, so no page rewrites another's entries (#1226). Not
 * `ganymede-ui:agent-key:`, whose items Settings takes for saved API keys.
 */
const ITEM_PREFIX = 'ganymede-ui:agent-session:';
/** The one map of the latest release, converted to items on first use. */
const OLD_MAP_KEY = 'ganymede-ui:agent-keys';
// A dropped entry loses its conversation for good: keys are minted, so
// nothing can derive one again (#1226).
const MAX_STORED_KEYS = 5000;
/** The scope of the app's own server, rooted at `/`. */
const APP_SCOPE = recentsKey({ kind: 'ganymede', url: '', token: '' });
/** The Mac app's background server: a machine id no other server can have. */
const BACKGROUND_SERVER = 'this-mac';
/** The root the background server last had. */
const ROOT_KEY = 'ganymede-ui:agent-background-root';

interface Entry {
  key: string;
  /** When the notebook's agent was last opened, in ms. */
  at: number;
  /**
   * When the notebook came to this name, in ms: its key was minted or its
   * file was moved here. 0 for an entry of the latest release.
   */
  since: number;
}

/**
 * Changes that storage refused (full or blocked), an entry or a removal
 * (`null`), kept for the page's life and written when it takes them again.
 * Only these: an item that is simply missing was removed, maybe by another
 * page, and must stay so.
 */
const pending = new Map<string, Entry | null>();

/** The entries removed, id to key. A key's database goes if nothing else names it. */
const dropped = new Map<string, string>();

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

/**
 * The root that names this page's notebooks. The background server may load
 * before the app has verified it, and its page then gets no root: its last one
 * still names the same conversations. Not so for a saved connection, whose id
 * stays when its address is changed to another computer's.
 */
function namingRoot(config: BackendConfig, localRoot: string | undefined): string | undefined {
  const given = isThisMacPage(config, localRoot) ? localRoot : undefined;
  if (config.kind !== 'ganymede' || config.url !== '' || config.machine !== BACKGROUND_SERVER) {
    return given;
  }
  try {
    const last = localStorage.getItem(ROOT_KEY) ?? undefined;
    if (!given) return agentLocalRoot({ ganymedeLocalRoot: last });
    if (last !== given) localStorage.setItem(ROOT_KEY, given);
  } catch {
    // Storage full or blocked: only the root given.
  }
  return given;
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
  const root = namingRoot(config, localRoot);
  return root ? fullKey(APP_SCOPE, fromSlash(root, path)) : fullKey(recentsKey(config), path);
}

function fullKey(scope: string, path: string): string {
  return `${scope}:${path}`;
}

function parseJson(raw: string | null): Record<string, unknown> | undefined {
  try {
    const value: unknown = JSON.parse(raw ?? 'null');
    return value && typeof value === 'object' && !Array.isArray(value)
      ? (value as Record<string, unknown>)
      : undefined;
  } catch {
    return undefined;
  }
}

function readEntry(id: string): Entry | undefined {
  if (pending.has(id)) return pending.get(id) ?? undefined;
  try {
    const item = parseJson(localStorage.getItem(ITEM_PREFIX + id));
    const key = item?.key;
    const at = item?.at;
    const since = item?.since;
    return typeof key === 'string' && key && typeof at === 'number'
      ? { key, at, since: typeof since === 'number' ? since : 0 }
      : undefined;
  } catch {
    return undefined;
  }
}

/** Takes `id` out of the old map, if still there, so converting it can't bring it back. */
function forgetInOldMap(id: string): void {
  const map = parseJson(localStorage.getItem(OLD_MAP_KEY));
  if (!map || !Object.hasOwn(map, id)) return;
  delete map[id];
  localStorage.setItem(OLD_MAP_KEY, JSON.stringify(map));
}

/** Stores an entry, or removes it (`null`). False if storage refused. */
function writeEntry(id: string, entry: Entry | null): boolean {
  // Only a removal: a rename onto a name that has a conversation leaves that
  // one's database, since nothing here says which of the two is wanted. And
  // only what this page read, not what another page has stored since.
  const removed = entry ? undefined : readEntry(id)?.key;
  if (removed) dropped.set(id, removed);
  try {
    if (entry) localStorage.setItem(ITEM_PREFIX + id, JSON.stringify(entry));
    else {
      forgetInOldMap(id);
      localStorage.removeItem(ITEM_PREFIX + id);
    }
    pending.delete(id);
    return true;
  } catch {
    pending.set(id, entry);
    return false;
  }
}

function entryIds(): string[] {
  const ids = new Set<string>();
  try {
    for (let i = 0; i < localStorage.length; i++) {
      const name = localStorage.key(i);
      if (name?.startsWith(ITEM_PREFIX)) ids.add(name.slice(ITEM_PREFIX.length));
    }
  } catch {
    // Blocked storage: only what this page holds.
  }
  for (const [id, entry] of pending) {
    if (entry) ids.add(id);
    else ids.delete(id);
  }
  return [...ids];
}

/** Retries refused writes and converts the old map; call before any lookup. */
function syncStorage(): void {
  for (const [id, entry] of [...pending]) writeEntry(id, entry);
  try {
    const map = parseJson(localStorage.getItem(OLD_MAP_KEY));
    if (!map) return;
    let stored = true;
    // Its order is by first open or last move; an index is older than any time.
    Object.entries(map).forEach(([id, key], at) => {
      if (typeof key !== 'string' || !key) return;
      if (!readEntry(id)) writeEntry(id, { key, at, since: 0 });
      if (pending.has(id)) stored = false;
    });
    // Only once every entry is an item: until then it is the one stored copy.
    if (stored) localStorage.removeItem(OLD_MAP_KEY);
  } catch {
    // Blocked storage: nothing to convert.
  }
}

/** Every key named by a stored item, a held entry or the old map. */
function namedKeys(): Set<unknown> {
  const keys = new Set<unknown>(Object.values(parseJson(localStorage.getItem(OLD_MAP_KEY)) ?? {}));
  for (const entry of pending.values()) keys.add(entry?.key);
  for (let i = 0; i < localStorage.length; i++) {
    const name = localStorage.key(i);
    if (name?.startsWith(ITEM_PREFIX)) keys.add(parseJson(localStorage.getItem(name))?.key);
  }
  return keys;
}

/**
 * Deletes the databases of dropped keys that nothing names now. A key two
 * notebooks share keeps its database, and one whose removal storage refused
 * keeps it until the removal is stored. One still open, here or in another
 * page, goes once it closes.
 */
function deleteDroppedDatabases(): void {
  if (!dropped.size) return;
  try {
    const named = namedKeys();
    const gone = new Set<string>();
    for (const [id, key] of [...dropped]) {
      // Its removal was refused: the item is still there.
      if (named.has(key) && pending.get(id) === null) continue;
      dropped.delete(id);
      if (!named.has(key)) gone.add(key);
    }
    for (const key of gone) indexedDB.deleteDatabase(agentStorageName(key));
  } catch {
    // No IndexedDB or storage (private mode): the database stays, and nothing
    // else depends on it.
  }
}

/**
 * Gives every entry saved under this server's own name the id the app's own
 * server gives the file, so both find it (#1226). If both names have an entry,
 * the app's stays: nothing stored says which conversation was used more.
 */
function adoptRawEntries(config: BackendConfig, root: string): void {
  const prefix = `${recentsKey(config)}:`;
  for (const id of entryIds()) {
    if (!id.startsWith(prefix)) continue;
    const raw = readEntry(id);
    if (!raw) continue;
    const canonical = fullKey(APP_SCOPE, fromSlash(root, id.slice(prefix.length)));
    const own = readEntry(canonical);
    if (own && own.key !== raw.key) continue;
    // The old name goes only once the new one is stored.
    if (own ? !pending.has(canonical) : writeEntry(canonical, raw)) writeEntry(id, null);
  }
}

/** Drops the least recently opened past the cap, never `keep`. */
function evictOldest(keep: string): void {
  const ids = entryIds();
  if (ids.length <= MAX_STORED_KEYS) return;
  ids
    .filter(id => id !== keep)
    .map(id => [id, readEntry(id)?.at ?? 0] as const)
    .sort((a, b) => a[1] - b[1])
    .slice(0, ids.length - MAX_STORED_KEYS)
    .forEach(([id]) => writeEntry(id, null));
}

/**
 * The IndexedDB storage key for a notebook whose agent is opening. A notebook
 * seen for the first time gets a key of its own, so a new file at a renamed
 * notebook's old path doesn't share its conversation (#1226).
 */
export function openAgentStorageKey(
  config: BackendConfig,
  path: string,
  localRoot: string | undefined,
): string {
  syncStorage();
  const root = namingRoot(config, localRoot);
  if (root) adoptRawEntries(config, root);
  const id = agentNotebookId(config, path, localRoot);
  const entry = readEntry(id);
  const key = entry?.key ?? `${id}#${newRunId()}`;
  const unstored = pending.has(id);
  const now = Date.now();
  // A refused new time alone isn't worth holding: written later, it would
  // bring back an entry another page had since removed.
  if (!writeEntry(id, { key, at: now, since: entry?.since ?? now }) && entry && !unstored) {
    pending.delete(id);
  }
  evictOldest(id);
  deleteDroppedDatabases();
  return key;
}

/** The notebook's storage key if it has one; mints none. */
export function mappedAgentStorageKey(
  config: BackendConfig,
  path: string,
  localRoot: string | undefined,
): string | undefined {
  syncStorage();
  deleteDroppedDatabases();
  return readEntry(agentNotebookId(config, path, localRoot))?.key;
}

/**
 * Updates remembered agent storage keys when a file or folder moves from `from`
 * to `to` (or is deleted when `to === null`), under both of a notebook's names
 * on a page that has two (#1226). Every page told of one move calls this, and
 * one still loading does so late: `movedAt`, when the file moved, keeps it off
 * a notebook that has come to `from` since.
 * A page of this Mac's other server may have used the conversations since
 * (#1232). One begun at `to` stays, and so does the one at `from`: neither can
 * be told to be the one to delete. With `late`, for a move this page learns of
 * as it loads, one opened after a trash isn't deleted; otherwise that opening
 * was of the trashed notebook, by a page that hadn't heard yet.
 */
export function moveAgentStorageKeys(
  config: BackendConfig,
  from: string,
  to: string | null,
  localRoot: string | undefined,
  movedAt: number = Date.now(),
  late = false,
): void {
  if (!from || from === to) return;
  syncStorage();
  const moves = [{ prefix: `${recentsKey(config)}:`, from, to }];
  const root = namingRoot(config, localRoot);
  if (root) {
    adoptRawEntries(config, root);
    moves.push({
      prefix: `${APP_SCOPE}:`,
      from: fromSlash(root, from),
      to: to === null ? null : fromSlash(root, to),
    });
  }
  for (const id of entryIds()) {
    for (const move of moves) {
      if (!id.startsWith(move.prefix)) continue;
      const path = id.slice(move.prefix.length);
      const entry = within(path, move.from) ? readEntry(id) : undefined;
      if (!entry || entry.since > movedAt) continue;
      if (move.to === null) {
        if (late && entry.at > movedAt) continue;
      } else {
        const target = move.prefix + move.to + path.slice(move.from.length);
        if ((readEntry(target)?.since ?? 0) > movedAt) continue;
        // The new item first: another page never sees the key under neither.
        writeEntry(target, { ...entry, since: movedAt });
      }
      writeEntry(id, null);
    }
  }
  // A removal may have made room for a write refused just now.
  syncStorage();
  deleteDroppedDatabases();
}

/** Clears stored agent key mappings (tests). */
export function resetAgentStorageKeysForTests(): void {
  pending.clear();
  dropped.clear();
  try {
    localStorage.removeItem(OLD_MAP_KEY);
    for (const id of entryIds()) localStorage.removeItem(ITEM_PREFIX + id);
    localStorage.removeItem(ROOT_KEY);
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
   * (`apps/apple/Sources/Ganymede/AppModel.swift`). On a `/` server, file tools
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
