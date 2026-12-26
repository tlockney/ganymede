/**
 * What the page URL asks to open, as the Apple apps pass it for a window
 * opened on a file or folder: `open` names a notebook, `dir` the folder the
 * sidebar starts in (the notebook's folder when only `open` is given).
 * Both are server paths, relative to the server's root; a leading `/` is
 * dropped, so `/Users/me/a.ipynb` works against a server rooted at `/`.
 * `console=duckdb` opens the DuckDB console on `dir` instead (#729): the
 * Mac app's console tabs, whose `session` is the id of the console's record
 * in the recent consoles (#735): the tab's own id, so a restored tab comes
 * back as the same console.
 */
export type Launch = { open?: string; dir: string; console?: 'duckdb'; session?: string };

declare global {
  interface Window {
    /**
     * Set by the Mac app before the page loads, on the one load of a restored
     * tab whose notebook moved while the app was closed (#1224). Never read
     * from the URL, which a link in a notebook's output can choose.
     */
    ganymedeMoved?: unknown;
    /**
     * Set by the Mac app before the page loads: the moves made in its sidebar
     * that no page has confirmed (#1232). Never read from the URL, for the
     * same reason.
     */
    ganymedeUnheardMoves?: unknown;
  }
}

const UUID = /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/i;

/** Whether a path has a `.` or `..` segment (or its percent-encoded form). */
export const hasDotSegment = (path: string) =>
  path.split(/[/\\]/).some(s => /^(\.|%2e){1,2}$/i.test(s));

/**
 * A server path: no leading, trailing or repeated slashes. A path with a
 * `.` or `..` segment is none (''): the server's URL joining would climb out
 * of the place it is read from, as a machine's mount to this device's.
 */
export const clean = (path: string) =>
  hasDotSegment(path) ? '' : path.split('/').filter(Boolean).join('/');

/** The folder a server path is in; '' for the root. */
export const parentOf = (path: string) => path.split('/').slice(0, -1).join('/');

/** Reads `open`, `dir`, `console` and `session` from a query string. Pure. */
export function readLaunch(search: string): Launch {
  const params = new URLSearchParams(search);
  const open = params.get('open');
  const dir = params.get('dir');
  const file = open ? clean(open) : '';
  const session = params.get('session');
  const duck = params.get('console') === 'duckdb' && !file;
  return {
    ...(file ? { open: file } : {}),
    // A console has no notebook, so `open` doesn't mix with it.
    ...(duck ? { console: 'duckdb' as const } : {}),
    // Lower case, as the page writes ids; the Mac app's UUIDs are upper case.
    ...(duck && session && UUID.test(session) ? { session: session.toLowerCase() } : {}),
    dir: dir !== null ? clean(dir) : parentOf(file),
  };
}

/**
 * The query parameters the app reads once and then removes from the URL.
 * `open` and `dir` stay: the app keeps them in step with the open notebook
 * and the sidebar's folder, so a reload comes back to both. So does
 * `console`, so a reload of a console tab keeps its console (#729).
 */
export const LAUNCH_PARAMS = ['token', 'kernels'] as const;

/** `search` with `name` set to `value`, or removed when there is none. */
function withParam(search: string, name: string, value?: string): string {
  const params = new URLSearchParams(search);
  if (value) params.set(name, value);
  else params.delete(name);
  const rest = params.toString();
  return rest ? `?${rest}` : '';
}

/** `search` with `open` set to `path`, or removed when there is none. */
export const withOpen = (search: string, path?: string) => withParam(search, 'open', path);

/**
 * `search` with `dir` set to `folder`, left out when `readLaunch` would
 * start there anyway (the open notebook's folder, or the root).
 */
export function withDir(search: string, folder: string): string {
  const without = withParam(search, 'dir');
  if (readLaunch(without).dir === folder) return without;
  const params = new URLSearchParams(without);
  params.set('dir', folder);
  return `?${params.toString()}`;
}

/**
 * The window title for an open notebook, or the app's name. A notebook on a
 * connected machine carries the machine's name (#701), so its tab can't be
 * taken for a local one.
 */
export function titleFor(path?: string, machine?: string): string {
  const name = path
    ?.split('/')
    .pop()
    ?.replace(/\.ipynb$/, '');
  if (!machine) return name || 'Ganymede';
  return name ? `${name} · ${machine}` : machine;
}

/**
 * Whether this page load is a reload. A reload keeps `open` (see
 * `withOpen`) but is not a window newly opened on one file, so it keeps the
 * usual layout.
 */
export function isReload(): boolean {
  try {
    const [nav] = performance.getEntriesByType('navigation') as PerformanceNavigationTiming[];
    return nav?.type === 'reload';
  } catch {
    return false;
  }
}

/**
 * The move of the notebook this launch opens (`window.ganymedeMoved`,
 * `{from, to, at}`): the path it had before and, if given, when; nothing
 * unless `to` is exactly `open`. Pure.
 */
export function launchMove(
  moved: unknown,
  open: string | undefined,
): { from: string; at?: number } | undefined {
  const { from, to, at } = (moved ?? {}) as { from?: unknown; to?: unknown; at?: unknown };
  if (!open || typeof from !== 'string' || typeof to !== 'string') return undefined;
  const path = clean(from);
  if (clean(to) !== open || !path || path === open) return undefined;
  return Number.isFinite(at) ? { from: path, at: at as number } : { from: path };
}

/**
 * A rename, move (`to` its new path) or trash (`to` null) made at `at`, in ms.
 * `id` is the app's, to apply it once and confirm it.
 */
export type UnheardMove = { id: string; from: string; to: string | null; at: number };

/**
 * The sidebar moves no page has confirmed (`window.ganymedeUnheardMoves`,
 * `[{id, from, to, at}]`), oldest first (#1232). One that names no such move
 * is left out. Pure.
 */
export function unheardMoves(value: unknown): UnheardMove[] {
  if (!Array.isArray(value)) return [];
  return value.flatMap((move: unknown) => {
    const { id, from, to, at } = (move ?? {}) as Record<string, unknown>;
    if (typeof id !== 'string' || !id || typeof from !== 'string' || !Number.isFinite(at)) {
      return [];
    }
    if (to !== null && typeof to !== 'string') return [];
    const path = clean(from);
    const next = to === null ? null : clean(to);
    if (!path || next === '' || next === path) return [];
    return [{ id, from: path, to: next, at: at as number }];
  });
}
