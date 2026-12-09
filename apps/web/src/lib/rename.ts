/**
 * Renaming the open notebook from its title (#202): the new path from what
 * the user typed, and the rename through the contents API, with messages a
 * person can read; and what a rename takes along (#224): the outgoing
 * pane's last save, and the sessions of notebooks that aren't open.
 */
import type { Contents, Session } from '@jupyterlab/services';
import { parentOf, titleFor } from './launch';
import { status } from './saver';

const EXT = '.ipynb';

/**
 * The path `input` renames `path` to, in the same folder, or undefined when
 * it names the file as it is (or nothing). A notebook's name is shown and
 * typed without `.ipynb`, which is added; another file or folder keeps the
 * name as typed. Throws when it can't be a name.
 */
export function renamedPath(path: string, input: string, notebook = true): string | undefined {
  const name = input.trim();
  const shown = notebook ? titleFor(path) : (path.split('/').pop() ?? path);
  if (!name || name === shown) return undefined;
  if (name.includes('/') || name.includes('\\')) {
    throw new Error('A name can’t contain “/” or “\\”.');
  }
  if (name.startsWith('.')) throw new Error('A name can’t start with “.”.');
  const file = !notebook || name.endsWith(EXT) ? name : name + EXT;
  const dir = parentOf(path);
  const next = dir ? `${dir}/${file}` : file;
  return next === path ? undefined : next;
}

/** Whether an error from the contents API says there is nothing there. */
export function notFound(e: unknown): boolean {
  const code = status(e);
  if (code !== undefined) return code === 404;
  // JupyterLite's in-browser drive throws a plain Error.
  return e instanceof Error && /could not find|not found|no such/i.test(e.message);
}

/** What is at `path`, or undefined when nothing is. Other errors are thrown. */
export async function lookUp(
  contents: Contents.IManager,
  path: string,
): Promise<Contents.IModel | undefined> {
  try {
    return await contents.get(path, { content: false });
  } catch (e) {
    if (notFound(e)) return undefined;
    throw e;
  }
}

/**
 * Rename `path` to `next`, refusing to replace a file that is there. A
 * change of case alone is let through when `next` finds this same file,
 * as on a Mac's case-insensitive disk; not when it is another file, as in
 * the browser's case-sensitive storage.
 */
export async function renameFile(
  contents: Contents.IManager,
  path: string,
  next: string,
): Promise<Contents.IModel> {
  const there = await lookUp(contents, next);
  if (there) {
    const self = next.toLowerCase() === path.toLowerCase() && (await lookUp(contents, path));
    const same =
      !!self &&
      self.created === there.created &&
      self.last_modified === there.last_modified &&
      self.name.toLowerCase() === there.name.toLowerCase();
    if (!same) {
      throw new Error(`“${next.split('/').pop()}” already exists. Choose another name.`);
    }
  }
  return contents.rename(path, next);
}

/**
 * What a notebook pane on its way out leaves for the pane that opens its
 * file next on the same server, by the server's scope (`recentsKey`) and
 * the file's path (after a rename, the new one): its last save, which the
 * next pane loads after so it neither misses those edits nor saves over
 * them, and why that save failed, which the next pane shows. The same
 * path on another server is another file, so it has its own entry (#1289).
 * Keyed by the JSON of `[scope, path]`, which two pairs can't share.
 */
const handoffs = new Map<string, { scope: string; save: Promise<string | undefined> }>();

const keyOf = (scope: string, path: string) => JSON.stringify([scope, path]);

/**
 * Leave `work` for the next pane at `path` on the server `scope`: a save,
 * resolving with why it failed (a notice), or undefined when it didn't. A
 * save that went through is dropped once it is done: a pane opening the
 * file later has nothing to wait for. A failure stays until a pane, the
 * page (`App` when it lets the server go) or a reload shows it
 * (`shownHandoff`), however long the file stays closed.
 */
export function handOff(scope: string, path: string, work: Promise<string | undefined>): void {
  const key = keyOf(scope, path);
  const before = handoffs.get(key)?.save;
  const all = before ? Promise.all([before, work]).then(([a, b]) => b ?? a) : work;
  origins.set(all, before ? combinedOrigin(before, work) : failureOf(work));
  handoffs.set(key, { scope, save: all });
  void all.then(
    failed => {
      if (!failed && handoffs.get(key)?.save === all) handoffs.delete(key);
    },
    // A save that rejects stays, for whoever shows it; this chain is only
    // the cleanup of one that went through.
    () => {},
  );
}

/**
 * Which underlying save a stored one reports the failure of (#1294): a
 * save stored by `handOff` to the promise of its failure origin, which
 * resolves to the same object for every stored save that reports one
 * `work`'s failure.
 */
const origins = new WeakMap<Promise<string | undefined>, Promise<object | undefined>>();

/** One object for each promise, to stand for it: a promise can't be resolved with a promise. */
const tokens = new WeakMap<object, object>();
const tokenOf = (p: object): object => {
  let token = tokens.get(p);
  if (!token) tokens.set(p, (token = {}));
  return token;
};

/** The origin of a save of its own: itself, if it resolves with a message or rejects. */
function failureOf(work: Promise<string | undefined>): Promise<object | undefined> {
  return work.then(
    why => (why === undefined ? undefined : tokenOf(work)),
    () => tokenOf(work),
  );
}

/**
 * The origin of `before` combined with `work`, as `handOff` combines them:
 * `work`'s failure if it has one, else `before`'s origin (the `b ?? a` of
 * the combined promise). If either rejects, the one that rejects first,
 * which is the one `Promise.all` rejects with. Never rejects.
 */
function combinedOrigin(
  before: Promise<string | undefined>,
  work: Promise<string | undefined>,
): Promise<object | undefined> {
  const fromBefore = handoffFailureOrigin(before);
  const fromWork = failureOf(work);
  return new Promise<object | undefined>(resolve => {
    // Resolving with a promise adopts its value; the first call wins.
    before.catch(() => resolve(fromBefore));
    work.catch(() => resolve(fromWork));
    void Promise.all([before, work]).then(
      ([a, b]) => resolve(b !== undefined ? fromWork : a !== undefined ? fromBefore : undefined),
      () => {},
    );
  });
}

/**
 * Which underlying save `save` (from `pendingHandoffs`) reports the
 * failure of, once it settles: an object that is the same for two saves
 * that report one failure, as a pane closing mid-rename leaves one `work`
 * under two paths, in promises that differ when an earlier save was
 * waiting at one of them (#1294); and different for two saves that don't,
 * however alike their messages read. Undefined when it went through.
 * Never rejects. A promise `handOff` didn't store stands for itself.
 */
export function handoffFailureOrigin(
  save: Promise<string | undefined>,
): Promise<object | undefined> {
  return origins.get(save) ?? failureOf(save);
}

/**
 * The last saves panes left, finished or not, that haven't gone through
 * or been shown, each resolving with why it failed or undefined. With a
 * `scope`, only that server's; without, every server's: a reload the page
 * starts waits for them all and says why they failed (#375), since the
 * panes that made them are gone.
 */
export function pendingHandoffs(scope?: string): Promise<string | undefined>[] {
  const saves = [...handoffs.values()]
    .filter(h => scope === undefined || h.scope === scope)
    .map(h => h.save);
  return [...new Set(saves)];
}

/** Saves whose failure was shown, so the page and a reload don't both say it. */
const shown = new WeakSet<Promise<string | undefined>>();

/** Forgets `handed` (from `handedOff` or `pendingHandoffs`) once its failure was shown. */
export function shownHandoff(handed: Promise<string | undefined>): void {
  shown.add(handed);
  for (const [key, h] of handoffs) if (h.save === handed) handoffs.delete(key);
}

/**
 * Whether `handed`'s failure was already shown (`shownHandoff`): for a
 * caller that got it from `pendingHandoffs` before the failure was shown
 * by another, such as a reload waiting while the page tells the person.
 */
export function wasShown(handed: Promise<string | undefined>): boolean {
  return shown.has(handed);
}

/**
 * For a pane opening `path` on the server `scope`: what the last one there
 * left, to wait for before loading the file, or undefined when nothing is
 * pending. Another server's save at the same path isn't waited for. Left
 * in place, not taken: under StrictMode the pane's effect runs twice, and
 * the second run has to wait too. The pane calls `shownHandoff` once it
 * shows the failure.
 */
export function handedOff(scope: string, path: string): Promise<string | undefined> | undefined {
  return handoffs.get(keyOf(scope, path))?.save;
}

/**
 * After `from` (a file or folder) was renamed to `to`, point the sessions
 * of the notebooks in it at their new paths, so Running shows where they
 * are and reopening one rejoins its kernel. `skip` is a path whose session
 * moves another way (the open notebook's, with its pane). A session that
 * can't be moved stays where it was; the file has moved regardless.
 */
export async function moveSessions(
  sessions: Pick<Session.IManager, 'running' | 'refreshRunning' | 'connectTo'>,
  from: string,
  to: string,
  skip?: string,
): Promise<void> {
  const inside = (p: string) => p === from || p.startsWith(`${from}/`);
  // running() is polled: catch sessions started elsewhere since.
  await sessions.refreshRunning().catch((e: unknown) => console.warn('Couldn’t list sessions:', e));
  const models = [...sessions.running()].filter(m => inside(m.path) && m.path !== skip);
  await Promise.all(
    models.map(async model => {
      const path = to + model.path.slice(from.length);
      // Comms off: this connection only renames, and must not answer
      // another client's comm_open by closing it.
      const session = sessions.connectTo({
        model,
        kernelConnectionOptions: { handleComms: false },
      });
      try {
        await session.setPath(path);
        await session.setName(path.split('/').pop() ?? path);
      } catch (e) {
        console.warn(`Couldn’t move the session to ${path}:`, e);
      } finally {
        session.dispose();
      }
    }),
  );
}
