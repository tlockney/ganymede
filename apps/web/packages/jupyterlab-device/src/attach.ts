/**
 * Follows one notebook's kernel: answers `connectDevice` for the kernel
 * connection the notebook has now, and moves to the next one when the
 * kernel changes (a restart into a new kernel, a kernel switch, a shut
 * down). Each connection has its own `clientId`, the session id its
 * execute requests carry, so `answerDevice` answers only cells this
 * notebook in this page ran: another tab, another notebook on the same
 * kernel, or a run through the REST API gets no answer here.
 *
 * JupyterLab registers one comm target per kernel connection, so every
 * view of a notebook (File > New View for Notebook) shares one attachment:
 * `shareDevice` attaches once per session context, for as long as a view
 * of it is open.
 *
 * Typed against the few members it uses, so the tests need no JupyterLab.
 */
import type { DeviceAnswerer, KernelConnectionLike } from '@tlockney/ganymede-device/frontend';

/** A JupyterLab `ISignal`, as far as this uses it. */
interface SignalLike {
  connect(slot: () => void): unknown;
  disconnect(slot: () => void): unknown;
}

/** The part of JupyterLab's `ISessionContext` this uses. */
export interface SessionContextLike {
  readonly session: { readonly kernel: KernelConnectionLike | null } | null;
  readonly kernelChanged: SignalLike;
  /** Emitted when the context goes, after its last view closes. */
  readonly disposed?: SignalLike;
}

export interface Attached {
  readonly isDisposed: boolean;
  dispose(): void;
}

/**
 * Answers the session's kernel with `answer`, following it as it changes,
 * until disposed or the session context is.
 */
export function attachDevice(
  session: SessionContextLike,
  answer: (kernel: KernelConnectionLike) => DeviceAnswerer,
): Attached {
  let kernel: KernelConnectionLike | null = null;
  let answerer: DeviceAnswerer | undefined;
  let disposed = false;
  const update = () => {
    const next = session.session?.kernel ?? null;
    if (next === kernel) return;
    answerer?.dispose();
    answerer = undefined;
    kernel = next;
    if (kernel) answerer = answer(kernel);
  };
  const dispose = () => {
    if (disposed) return;
    disposed = true;
    session.kernelChanged.disconnect(update);
    session.disposed?.disconnect(dispose);
    answerer?.dispose();
    answerer = undefined;
    kernel = null;
  };
  update();
  session.kernelChanged.connect(update);
  session.disposed?.connect(dispose);
  return {
    get isDisposed() {
      return disposed;
    },
    dispose,
  };
}

const shared = new WeakMap<SessionContextLike, { attached: Attached; users: number }>();

/**
 * `attachDevice` shared by every view of one session context: the first
 * call attaches, and the attachment lasts until each call's handle is
 * disposed or the context is. Later calls' `answer` is not used.
 *
 * Attaching per view instead would break the views that stay open: the
 * kernel connection keeps one callback per comm target, so a second
 * view's registration replaces the first's, and its dispose removes the
 * target the others answer with.
 */
export function shareDevice(
  session: SessionContextLike,
  answer: (kernel: KernelConnectionLike) => DeviceAnswerer,
): Attached {
  let entry = shared.get(session);
  if (!entry || entry.attached.isDisposed) {
    entry = { attached: attachDevice(session, answer), users: 0 };
    shared.set(session, entry);
  }
  const mine = entry;
  mine.users++;
  let released = false;
  return {
    get isDisposed() {
      return released || mine.attached.isDisposed;
    },
    dispose() {
      if (released) return;
      released = true;
      if (--mine.users > 0) return;
      mine.attached.dispose();
      if (shared.get(session) === mine) shared.delete(session);
    },
  };
}
