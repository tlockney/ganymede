import type { NotebookModel } from '@jupyterlab/notebook';
import type { Contents } from '@jupyterlab/services';
import { isUnreachable } from './problems';

/** How often a dirty notebook saves itself, as JupyterLab's default. */
export const AUTOSAVE_INTERVAL_MS = 120_000;

/**
 * How often an open notebook asks whether its file changed on disk (#367),
 * as the Apple apps' editor does for other files.
 */
export const DISK_CHECK_INTERVAL_MS = 5_000;

/** How long a save may take to answer before it is treated as unconfirmed (#808). */
export const SAVE_TIMEOUT_MS = 30_000;

/**
 * How much newer than our copy the file may be before a save is a conflict:
 * Ganymede's window, and JupyterLab's, for servers that round mtimes.
 */
const CONFLICT_WINDOW_MS = 500;

/**
 * The file changed on disk since it was loaded or last saved here.
 * `lastModified` is the file's time on disk, when the check read it (a
 * server's 409 doesn't say).
 */
export class SaveConflict extends Error {
  constructor(
    readonly path: string,
    readonly lastModified?: string,
  ) {
    super(`${path} changed on disk since it was opened or last saved`);
    this.name = 'SaveConflict';
  }
}

/**
 * A save request was sent but couldn't be confirmed: the server didn't
 * answer in time or the connection dropped before the reply arrived (#808).
 */
export class SaveUnconfirmed extends Error {
  constructor(message = 'The server didn’t answer the save', options?: ErrorOptions) {
    super(message, options);
    this.name = 'SaveUnconfirmed';
  }
}

/**
 * Whether `e` means a save attempt could not confirm whether the server
 * persisted the write (timeout, mid-save drop, unreachable/aborted request,
 * or 408/504 gateway timeout), as distinct from a confirmed server rejection.
 */
export function isSaveUnconfirmed(e: unknown): boolean {
  if (e instanceof SaveUnconfirmed) return true;
  if (isUnreachable(e)) return true;
  const code = status(e);
  if (code === 408 || code === 504) return true;
  if (e instanceof Error && (e.name === 'TimeoutError' || e.name === 'AbortError')) return true;
  const cause = e instanceof Error ? (e as { cause?: unknown }).cause : undefined;
  if (cause instanceof Error && (cause.name === 'TimeoutError' || cause.name === 'AbortError')) {
    return true;
  }
  return false;
}

type Options = {
  contents: Contents.IManager;
  path: string;
  model: NotebookModel;
  /** The file's `last_modified` as loaded. */
  lastModified?: string;
  /** Runs just before each write: widget state goes into the model. */
  beforeSave?(): void;
  /** Called whenever the in-flight saving state changes (#808). */
  onSaving?(saving: boolean): void;
  /** Called whenever the unconfirmed-save state changes (#808). */
  onUnconfirmed?(unconfirmed: boolean): void;
  /** How long a save may take before rejecting with {@link SaveUnconfirmed}. */
  timeoutMs?: number;
};

export type SaveOptions = {
  /** Write even if the file changed on disk. */
  overwrite?: boolean;
  /** Skip the write when there is nothing unsaved (autosave). */
  ifDirty?: boolean;
};

/**
 * What the notebook pane saves through: {@link NotebookSaver} over the
 * contents API, or a room's (`RoomSaver`, #183).
 */
export interface Saver {
  /** True when the server holds the notebook live (a room). */
  readonly live: boolean;
  readonly path: string;
  /** True while a save write is currently in flight (#808). */
  readonly saving: boolean;
  /** True after a save timed out or dropped before confirmation, until a later save succeeds (#808). */
  readonly unconfirmed: boolean;
  save(options?: SaveOptions): Promise<void>;
  /** Clears {@link unconfirmed} once persistence is confirmed out of band (e.g. room autosave or recovery restore). */
  clearUnconfirmed(): void;
  move(move: () => Promise<{ path: string; lastModified?: string }>): Promise<void>;
  changedOnDisk(): Promise<string | undefined>;
  accept(lastModified?: string): Promise<void>;
  pull(apply: (content: Contents.IModel) => void, canApply?: () => boolean): Promise<boolean>;
  dispose(): void;
}

/**
 * Saves one notebook model to its file, as JupyterLab's document context
 * does: one save at a time, a conflict when the file changed on disk, and
 * the dirty flag cleared only when no edit arrived during the round trip.
 */
export class NotebookSaver implements Saver {
  readonly live = false;
  private o: Options;
  private lastModified?: string;
  /** Bumped on every change to the model, to spot edits during a save. */
  private generation = 0;
  /** Bumped on every write/move/accept/pull so a late timed-out save cannot clobber newer state. */
  private writeSeq = 0;
  private queue: Promise<void> = Promise.resolve();
  private pending = 0;
  private activeWrites = 0;
  private savingState = false;
  private unconfirmedState = false;
  private lastWriteSucceeded = true;
  private disposed = false;
  private readonly timers = new Set<ReturnType<typeof setTimeout>>();

  constructor(options: Options) {
    this.o = options;
    this.lastModified = options.lastModified;
    options.model.contentChanged.connect(this.bump, this);
  }

  get saving(): boolean {
    return this.savingState;
  }

  get unconfirmed(): boolean {
    return this.unconfirmedState;
  }

  clearUnconfirmed(): void {
    this.setUnconfirmed(false);
  }

  /**
   * Save after any save in flight. A save that had to wait skips the write
   * only when the one before it succeeded and left nothing unsaved or
   * unconfirmed. Rejects with {@link SaveConflict} when the file changed on
   * disk, unless `overwrite`, and {@link SaveUnconfirmed} if the server
   * doesn't answer in time.
   */
  save(options: SaveOptions = {}): Promise<void> {
    const queued = this.pending > 0;
    this.pending++;
    const run = this.queue
      .then(() => this.write({ ...options, queued }))
      .finally(() => {
        this.pending--;
        if (this.pending === 0 && this.activeWrites === 0) this.setSaving(false);
      });
    this.queue = run.catch(() => {});
    return run;
  }

  /**
   * Move the file with `move`, which resolves with its new path and, if
   * the backend says, its `last_modified` there (a rename may bump it).
   * Saves wait for it and then go to the new path, so none lands at the
   * old one mid-move (and recreates it there).
   */
  move(move: () => Promise<{ path: string; lastModified?: string }>): Promise<void> {
    const run = this.queue.then(async () => {
      this.writeSeq++;
      const moved = await move();
      this.o.path = moved.path;
      this.lastModified = moved.lastModified || this.lastModified;
    });
    this.queue = run.catch(() => {});
    return run;
  }

  /**
   * The file's newer `last_modified` if it changed on disk since it was
   * loaded or last saved here (#367), else undefined. Waits for any save
   * or move in flight, so our own write isn't taken for someone else's.
   * Undefined when the file is gone or the server can't be reached: a
   * save says why.
   */
  changedOnDisk(): Promise<string | undefined> {
    const run = this.queue.then(() =>
      this.checkDisk().then(
        () => undefined,
        (e: unknown) => {
          if (e instanceof SaveConflict) return e.lastModified;
          throw e;
        },
      ),
    );
    this.queue = run.then(
      () => {},
      () => {},
    );
    return run;
  }

  /**
   * Take the file on disk as of `lastModified` for our copy's base, so
   * saves write over that version but still stop at a newer one (Unlock,
   * #367). Without it, the file's time is read now.
   */
  accept(lastModified?: string): Promise<void> {
    const run = this.queue.then(async () => {
      this.writeSeq++;
      const { contents, path } = this.o;
      this.lastModified =
        lastModified ?? (await contents.get(path, { content: false })).last_modified;
    });
    this.queue = run.then(
      () => {},
      () => {},
    );
    return run;
  }

  /**
   * Load the file's newer version into the model in place, when nothing
   * here would be lost: no unsaved edit, and `canApply` agrees (#508). The
   * model takes the file's content through `apply`, ends up not dirty, and
   * saves go on from the file's new time. False, with the model untouched,
   * when there is an edit here (also one typed during the fetch) or the
   * file can't be read; the caller locks instead.
   */
  pull(apply: (content: Contents.IModel) => void, canApply = () => true): Promise<boolean> {
    const run = this.queue.then(async () => {
      const { contents, path, model } = this.o;
      if (model.dirty || !canApply()) return false;
      let file: Contents.IModel;
      try {
        file = await contents.get(path, { type: 'notebook', content: true });
      } catch {
        return false;
      }
      if (model.dirty || !canApply() || !file.content) return false;
      this.writeSeq++;
      apply(file);
      model.dirty = false;
      this.lastModified = file.last_modified || this.lastModified;
      this.setUnconfirmed(false);
      return true;
    });
    this.queue = run.then(
      () => {},
      () => {},
    );
    return run;
  }

  /** The file it saves to: after a move, the new path. */
  get path(): string {
    return this.o.path;
  }

  dispose() {
    this.disposed = true;
    for (const timer of this.timers) clearTimeout(timer);
    this.timers.clear();
    this.o.model.contentChanged.disconnect(this.bump, this);
  }

  private bump() {
    this.generation++;
  }

  private setSaving(next: boolean) {
    if (this.savingState === next) return;
    this.savingState = next;
    if (!this.disposed) this.o.onSaving?.(next);
  }

  private setUnconfirmed(next: boolean) {
    if (this.unconfirmedState === next) return;
    this.unconfirmedState = next;
    if (!this.disposed) this.o.onUnconfirmed?.(next);
  }

  private raceTimeout<T>(promise: Promise<T>, ms: number, message: string): Promise<T> {
    if (this.disposed) return promise;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const timeout = new Promise<never>((_, reject) => {
      timer = setTimeout(() => {
        if (timer !== undefined) this.timers.delete(timer);
        if (!this.disposed) reject(new SaveUnconfirmed(message));
      }, ms);
      this.timers.add(timer);
    });
    return Promise.race([promise, timeout]).finally(() => {
      if (timer !== undefined) {
        clearTimeout(timer);
        this.timers.delete(timer);
      }
    });
  }

  private async write({ overwrite, ifDirty, queued }: SaveOptions & { queued?: boolean }) {
    const { contents, path, model } = this.o;
    if (this.disposed || model.isDisposed) return;
    if (ifDirty && !model.dirty) return;
    // Skip a redundant queued explicit save only if the preceding write
    // succeeded and nothing remains dirty or unconfirmed.
    if (queued && !model.dirty && !this.unconfirmedState && this.lastWriteSucceeded) return;
    const seq = ++this.writeSeq;
    const timeoutMs = this.o.timeoutMs ?? SAVE_TIMEOUT_MS;
    this.activeWrites++;
    this.setSaving(true);
    try {
      if (!overwrite) {
        try {
          await this.checkDisk(timeoutMs);
        } catch (e) {
          this.lastWriteSucceeded = false;
          if (isSaveUnconfirmed(e)) this.setUnconfirmed(true);
          throw e;
        }
      }
      if (this.disposed || model.isDisposed) return;
      this.o.beforeSave?.();
      const generation = this.generation;
      const savePromise = contents.save(path, {
        type: 'notebook',
        format: 'json',
        content: model.toJSON(),
        // Ganymede refuses (409) a save over a file newer than this, which
        // closes the gap between the check above and the write. Servers
        // without the check ignore it.
        ...(!overwrite && this.lastModified ? { last_modified: this.lastModified } : {}),
      });
      let timedOut = false;
      // Avoid unhandled rejections if `contents.save` settles after a timeout,
      // and if the server eventually confirms this exact write before any newer
      // operation, accept its `last_modified` and clear unconfirmed/dirty state.
      savePromise.then(
        lateSaved => {
          if (!timedOut || this.disposed || model.isDisposed || this.writeSeq !== seq) return;
          this.lastModified = lateSaved.last_modified || this.lastModified;
          if (this.generation === generation) model.dirty = false;
          this.lastWriteSucceeded = true;
          this.setUnconfirmed(false);
        },
        () => {},
      );
      let saved: Contents.IModel;
      try {
        saved = await this.raceTimeout(savePromise, timeoutMs, 'The server didn’t answer the save');
      } catch (e) {
        this.lastWriteSucceeded = false;
        if (e instanceof SaveUnconfirmed) timedOut = true;
        if (status(e) === 409) throw new SaveConflict(path);
        if (isSaveUnconfirmed(e)) this.setUnconfirmed(true);
        throw e;
      }
      if (this.disposed || model.isDisposed) return;
      this.lastModified = saved.last_modified || this.lastModified;
      // An edit made while the save was in flight is not in the file.
      if (this.generation === generation) model.dirty = false;
      this.lastWriteSucceeded = true;
      this.setUnconfirmed(false);
    } finally {
      this.activeWrites--;
      if (this.activeWrites === 0 && this.pending <= 1) this.setSaving(false);
    }
  }

  /** Throw {@link SaveConflict} if the file is newer than our copy. */
  private async checkDisk(timeoutMs?: number) {
    const { contents, path } = this.o;
    const ours = Date.parse(this.lastModified ?? '');
    if (Number.isNaN(ours)) return;
    let disk: Contents.IModel;
    try {
      const req = contents.get(path, { content: false });
      req.catch(() => {});
      disk =
        timeoutMs !== undefined
          ? await this.raceTimeout(req, timeoutMs, 'The server didn’t answer the save')
          : await req;
    } catch (e) {
      if (e instanceof SaveUnconfirmed) throw e;
      // Gone, or unreachable: the save itself recreates it or says why.
      return;
    }
    if (Date.parse(disk.last_modified) - ours > CONFLICT_WINDOW_MS) {
      throw new SaveConflict(path, disk.last_modified);
    }
  }
}

/** The HTTP status of a contents API error, if it has one. */
export function status(e: unknown): number | undefined {
  const response = (e as { response?: { status?: unknown } } | undefined)?.response;
  return typeof response?.status === 'number' ? response.status : undefined;
}
