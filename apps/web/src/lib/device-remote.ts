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
 */
import type { ISessionContext } from '@jupyterlab/apputils';
import type { Kernel } from '@jupyterlab/services';
import type { IDisposable } from '@lumino/disposable';
import type { DateMode } from '@tlockney/ganymede-device';
import {
  answerDevice,
  canAnswer,
  type DeviceAnswerer,
  type Forward,
  type KernelConnectionLike,
} from '@tlockney/ganymede-device/frontend';
import {
  browserForward,
  type Click,
  type DialogHandler,
  type DialogRequest,
  type DialogResult,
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
  /** Answers one kernel connection; `answerDevice` by default. `forward` is the browser fallback's, outside the app. */
  answer?: (kernel: KernelConnectionLike, forward?: Forward) => DeviceAnswerer;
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
  /** Finishes the dialog with the person's answer (or null/false on cancel). */
  resolve(result: DialogResult): void;
}

/** "A cell in Io.ipynb (Python 3) asks to use this device." */
export function askMessage(asker?: string): string {
  return asker ? `A cell in ${asker} asks to use this device.` : 'A cell asks to use this device.';
}

/** Longest preview a prompt shows, in characters. */
export const PREVIEW_LENGTH = 80;

// Control and format characters: they don't show, and the bidi ones
// reorder what follows them. The zero-width joiner stays, so joined
// emoji keep their shape.
const HIDDEN = /(?!\u200d)[\p{Cc}\p{Cf}]/gu;

/**
 * `detail` on one line, at most `max` characters, ending in "…" when
 * shortened. `undefined` for no detail; an empty text previews as "", and
 * a text of only spaces as " ". Control and format characters (bidi
 * overrides, zero-width and tag characters) are left out, so the preview
 * can't read differently from what is copied.
 */
export function previewText(detail: string | undefined, max = PREVIEW_LENGTH): string | undefined {
  if (detail === undefined) return undefined;
  // Whitespace becomes spaces before the hidden characters go, and runs
  // of spaces fold after, so a removed character leaves no double space.
  const line = detail.replace(/\s/g, ' ').replace(HIDDEN, '').replace(/ +/g, ' ').trim();
  if (line === '' && detail !== '') return ' ';
  const chars = Array.from(line);
  return chars.length > max
    ? `${chars
        .slice(0, max - 1)
        .join('')
        .trimEnd()}…`
    : line;
}

/**
 * A `Click` that shows each prompt through `show` (the pane's state
 * setter) and takes it down when answered, dismissed or cancelled.
 * `asker` names what is asking, read when each prompt shows.
 */
export function promptClick(
  show: (update: (current: DevicePromptState | undefined) => DevicePromptState | undefined) => void,
  asker?: () => string | undefined,
): Click {
  return (request, run) =>
    new Promise((resolve, reject) => {
      const close = () => show(current => (current === prompt ? undefined : current));
      const prompt: DevicePromptState = {
        label: request.label,
        asker: asker?.(),
        preview: previewText(request.detail),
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

const pad2 = (n: number) => String(n).padStart(2, '0');
const pad4 = (n: number) => String(n).padStart(4, '0');

/** Formats a Date for `<input type="date"|"time"|"datetime-local">` in local time. */
export function formatDateInput(date: Date, mode: DateMode): string {
  const y = pad4(date.getFullYear());
  const m = pad2(date.getMonth() + 1);
  const d = pad2(date.getDate());
  const hh = pad2(date.getHours());
  const mm = pad2(date.getMinutes());
  if (mode === 'date') return `${y}-${m}-${d}`;
  if (mode === 'time') return `${hh}:${mm}`;
  return `${y}-${m}-${d}T${hh}:${mm}`;
}

/** Parses `<input type="date"|"time"|"datetime-local">` text back into a local Date. */
export function parseDateInput(value: string, mode: DateMode, base: Date): Date | null {
  if (!value) return null;
  if (mode === 'date') {
    const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(value);
    if (!match) return null;
    const y = Number(match[1]);
    const m = Number(match[2]);
    const d = Number(match[3]);
    const parsed = new Date(0);
    parsed.setFullYear(y, m - 1, d);
    parsed.setHours(0, 0, 0, 0);
    if (parsed.getFullYear() !== y || parsed.getMonth() !== m - 1 || parsed.getDate() !== d) {
      return null;
    }
    return parsed;
  }
  if (mode === 'time') {
    const match = /^(\d{2}):(\d{2})(?::(\d{2}))?$/.exec(value);
    if (!match) return null;
    const hh = Number(match[1]);
    const mm = Number(match[2]);
    const ss = match[3] ? Number(match[3]) : 0;
    if (hh > 23 || mm > 59 || ss > 59) return null;
    const parsed = new Date(base.getTime());
    parsed.setHours(hh, mm, ss, 0);
    return parsed;
  }
  const match = /^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2})(?::(\d{2}))?$/.exec(value);
  if (!match) return null;
  const y = Number(match[1]);
  const m = Number(match[2]);
  const d = Number(match[3]);
  const hh = Number(match[4]);
  const mm = Number(match[5]);
  const ss = match[6] ? Number(match[6]) : 0;
  if (hh > 23 || mm > 59 || ss > 59) return null;
  const parsed = new Date(0);
  parsed.setFullYear(y, m - 1, d);
  parsed.setHours(hh, mm, ss, 0);
  if (parsed.getFullYear() !== y || parsed.getMonth() !== m - 1 || parsed.getDate() !== d) {
    return null;
  }
  return parsed;
}

/** Clamps `date` into `[min, max]` when the bounds are ordered. */
export function clampDate(date: Date, min?: Date, max?: Date): Date {
  if (min && max && min.getTime() > max.getTime()) return date;
  let time = date.getTime();
  if (min && time < min.getTime()) time = min.getTime();
  if (max && time > max.getTime()) time = max.getTime();
  return new Date(time);
}

/**
 * A `DialogHandler` that shows each `ui.*` dialog through `show` (the pane's
 * state setter) and takes it down when answered, dismissed or cancelled.
 * `asker` names what is asking, read when each dialog shows.
 */
export function promptDialog(
  show: (update: (current: DeviceDialogState | undefined) => DeviceDialogState | undefined) => void,
  asker?: () => string | undefined,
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

/** Answers `connectDevice` from the session's kernel, following it as it changes. */
export function attachDevice(
  session: ISessionContext,
  options: AttachDeviceOptions = {},
): IDisposable {
  if (options.disabled) return { isDisposed: false, dispose() {} };
  const inApp = options.available ?? (() => canAnswer());
  const answer =
    options.answer ??
    ((kernel: KernelConnectionLike, forward?: Forward) =>
      answerDevice(kernel, forward ? { forward } : {}));
  let kernel: Kernel.IKernelConnection | null = null;
  let answerer: DeviceAnswerer | undefined;
  let disposed = false;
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
      answerer?.dispose();
      answerer = undefined;
    },
  };
}
