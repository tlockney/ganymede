/**
 * The `device` API for kernels that aren't in the app (ganymede-device
 * Phase R; its docs/protocol.md, "Over a Jupyter comm"): a cell on a
 * server kernel calls `connectDevice(jupyter.comm)`, and this page answers
 * for the cells it runs, forwarding the calls to the app's `deviceRemote`
 * handler (DeviceBridge.registerRemote, registered by KernelHost). Only
 * the remote subset, the methods that need no permission, gets through.
 *
 * In a browser there is no handler, so the page answers with web APIs
 * instead (ganymede-device's `browserForward`). Most of those need a click,
 * so it shows a prompt (`DevicePrompt`) and runs the call from the click.
 *
 * Every prompt and dialog offers "Mute <host> for this session" (#1222):
 * the host's calls already waiting fail `unavailable`, its prompts and
 * dialogs close, and its kernels are turned away until the page reloads
 * (`device-mute.ts`).
 */
import type { ISessionContext } from '@jupyterlab/apputils';
import type { Kernel } from '@jupyterlab/services';
import type { IDisposable } from '@lumino/disposable';
import {
  answerDevice,
  canAnswer,
  type AnswerOptions,
  type DeviceAnswerer,
  type Forward,
  type KernelConnectionLike,
} from '@tlockney/ganymede-device/frontend';
import {
  browserForward,
  previewText,
  type Click,
  type DialogHandler,
  type DialogRequest,
  type DialogResult,
} from '@tlockney/ganymede-device/browser';
import { type DeviceHost, type DeviceMutes, deviceMutes, mutedMessage } from './device-mute';

// The prompt's text and the date picker's helpers live in the device
// package, shared with the JupyterLab extension (#1221).
export {
  askMessage,
  clampDate,
  formatDateInput,
  parseDateInput,
  PREVIEW_LENGTH,
  previewText,
} from '@tlockney/ganymede-device/browser';

export interface AttachDeviceOptions {
  /** Answers nothing: a kernel on another machine gets no `device` of this one. */
  disabled?: boolean;
  /** Whether the page is in the app; `canAnswer()` by default. */
  available?: () => boolean;
  /**
   * Shows a click-through prompt, for the browser fallback. Without one, a
   * page outside the app answers only what needs no click.
   */
  click?: Click;
  /**
   * Shows modal `ui.*` dialogs, for the browser fallback. Without one, a
   * page outside the app omits `ui.*` from its capabilities.
   */
  dialog?: DialogHandler;
  /**
   * The server the session's kernels run on (#1222). With one, the page
   * turns its kernels away while `mutes` has it muted, and a mute fails
   * their waiting calls `unavailable`.
   */
  host?: DeviceHost;
  /** The page's muted hosts; `deviceMutes` by default. */
  mutes?: DeviceMutes;
  /**
   * Answers one kernel connection; `answerDevice` by default. `forward` is
   * the browser fallback's, outside the app; `mute`, given with a host, is
   * `accept`, false while the host is muted, and the message its calls
   * then fail with.
   */
  answer?: (kernel: KernelConnectionLike, forward?: Forward, mute?: MuteOptions) => DeviceAnswerer;
}

/** What `answerDevice` turns a muted host's kernels away by (#1222). */
export type MuteOptions = Required<Pick<AnswerOptions, 'accept' | 'mutedMessage'>>;

/** A prompt's or dialog's "Mute <host> for this session" (#1222). */
export interface MuteAction {
  /** The host's name, for the button. */
  name: string;
  /** Mutes the host: this prompt or dialog closes with the host's others. */
  mute(): void;
}

/** "Mute mini.local:8888 for this session" */
export function muteLabel(name: string): string {
  return `Mute ${name} for this session`;
}

/** The `MuteAction` for `host` in `mutes`, which prompts and dialogs take. */
export function muteAction(host: DeviceHost, mutes: DeviceMutes = deviceMutes): MuteAction {
  return { name: host.name, mute: () => mutes.mute(host) };
}

/** A prompt the pane shows for a call that needs a click. */
export interface DevicePromptState {
  /** The button's label, such as "Copy to clipboard". */
  label: string;
  /**
   * What is asking, such as "Io.ipynb (Python 3)", so a person with
   * several notebooks open knows which one it is (#389).
   */
  asker?: string;
  /**
   * What the call carries, shortened for display: the text a clipboard
   * write would copy, or what a share would send (#389).
   */
  preview?: string;
  /** Mutes the host the asking kernel runs on (#1222). */
  mute?: MuteAction;
  /** Runs the call; the button's click handler calls it. */
  accept(): void;
  dismiss(): void;
}

/** A modal `ui.*` dialog the pane shows for a server kernel, in a browser (#568). */
export interface DeviceDialogState {
  /** Unique per dialog so queued dialogs mount fresh. */
  id: number;
  /** What the cell asked to show. */
  request: DialogRequest;
  /**
   * What is asking, such as "Io.ipynb (Python 3)", so a person with
   * several notebooks open knows which one it is (#389).
   */
  asker?: string;
  /** Mutes the host the asking kernel runs on (#1222). */
  mute?: MuteAction;
  /** Finishes the dialog with the person's answer (or null/false on cancel). */
  resolve(result: DialogResult): void;
}

/**
 * A `Click` that shows each prompt through `show` (the pane's state
 * setter) and takes it down when answered, dismissed or cancelled.
 * `asker` names what is asking, read when each prompt shows, and `mute`,
 * when given, is the prompt's mute button (#1222).
 */
export function promptClick(
  show: (update: (current: DevicePromptState | undefined) => DevicePromptState | undefined) => void,
  asker?: () => string | undefined,
  mute?: MuteAction,
): Click {
  return (request, run) =>
    new Promise((resolve, reject) => {
      const close = () => show(current => (current === prompt ? undefined : current));
      const prompt: DevicePromptState = {
        label: request.label,
        asker: asker?.(),
        preview: previewText(request.detail),
        mute,
        accept() {
          close();
          // In the click's handler, before any await: the browser's user
          // activation covers the call.
          run().then(resolve, reject);
        },
        dismiss() {
          close();
          reject(new Error('dismissed'));
        },
      };
      request.signal.addEventListener('abort', () => prompt.dismiss(), { once: true });
      show(() => prompt);
    });
}

let nextDialogId = 0;

/**
 * A `DialogHandler` that shows each `ui.*` dialog through `show` (the pane's
 * state setter) and takes it down when answered, dismissed or cancelled.
 * `asker` names what is asking, read when each dialog shows, and `mute`,
 * when given, is the dialog's mute button (#1222).
 */
export function promptDialog(
  show: (update: (current: DeviceDialogState | undefined) => DeviceDialogState | undefined) => void,
  asker?: () => string | undefined,
  mute?: MuteAction,
): DialogHandler {
  return request =>
    new Promise<DialogResult>((resolve, reject) => {
      if (request.signal.aborted) {
        reject(new Error('cancelled'));
        return;
      }
      let settled = false;
      const close = () => show(current => (current === dialog ? undefined : current));
      const onAbort = () => {
        if (settled) return;
        settled = true;
        close();
        reject(new Error('cancelled'));
      };
      const dialog: DeviceDialogState = {
        id: ++nextDialogId,
        request,
        asker: asker?.(),
        mute,
        resolve(result) {
          if (settled) return;
          settled = true;
          request.signal.removeEventListener('abort', onAbort);
          close();
          resolve(result);
        },
      };
      request.signal.addEventListener('abort', onAbort, { once: true });
      show(() => dialog);
    });
}

/**
 * Answers `connectDevice` from the session's kernel, following it as it
 * changes. With `options.host`, a muted host's kernels are turned away,
 * and muting it fails the calls they have waiting `unavailable` (#1222).
 */
export function attachDevice(
  session: ISessionContext,
  options: AttachDeviceOptions = {},
): IDisposable {
  if (options.disabled) return { isDisposed: false, dispose() {} };
  const inApp = options.available ?? (() => canAnswer());
  const answer =
    options.answer ??
    ((kernel: KernelConnectionLike, forward?: Forward, mute?: MuteOptions) =>
      answerDevice(kernel, { ...(forward && { forward }), ...mute }));
  const { host } = options;
  const mutes = options.mutes ?? deviceMutes;
  // A call on a link already open says how to unmute, as a waiting call
  // a mute failed does.
  const mute: MuteOptions | undefined = host
    ? { accept: () => !mutes.isMuted(host.key), mutedMessage: mutedMessage(host) }
    : undefined;
  let kernel: Kernel.IKernelConnection | null = null;
  let answerer: DeviceAnswerer | undefined;
  let disposed = false;
  // Every kernel of the host at once, this one among them. An unmute
  // leaves the calls waiting alone.
  const unsubscribe = host
    ? mutes.subscribe((muted, on) => {
        if (on && muted.key === host.key)
          answerer?.rejectPending('unavailable', mutedMessage(host));
      })
    : undefined;
  const update = () => {
    const next = session.session?.kernel ?? null;
    if (next === kernel) return;
    answerer?.dispose();
    answerer = undefined;
    kernel = next;
    // In the app, the bridge answers; in a browser, web APIs do.
    if (kernel)
      answerer = answer(
        kernel,
        inApp() ? undefined : browserForward({ click: options.click, dialog: options.dialog }),
        mute,
      );
  };
  update();
  session.kernelChanged.connect(update);
  return {
    get isDisposed() {
      return disposed;
    },
    dispose() {
      if (disposed) return;
      disposed = true;
      session.kernelChanged.disconnect(update);
      unsubscribe?.();
      answerer?.dispose();
      answerer = undefined;
    },
  };
}
