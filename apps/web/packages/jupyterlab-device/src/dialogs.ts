/**
 * The browser fallback's prompts and `ui.*` dialogs, drawn with
 * JupyterLab's own `Dialog` (ganymede-device's `browserForward({ click,
 * dialog })`). Each names the notebook that asks, and each comes down
 * when the kernel cancels its call.
 */
import { Dialog } from '@jupyterlab/apputils';
import { Widget } from '@lumino/widgets';
import {
  askMessage,
  clampDate,
  dateInputBounds,
  dateInputType,
  formatDateInput,
  parseDateInput,
  previewText,
  type Click,
  type DialogHandler,
  type DialogRequest,
  type DialogResult,
} from '@tlockney/ganymede-device/browser';

/** What is asking, such as "Io.ipynb", read when each prompt shows. */
export type Asker = () => string | undefined;

/** The class on every dialog this draws, for styles and tests. */
export const DIALOG_CLASS = 'jp-GanymedeDevice-dialog';

/** A dialog body: who asks, the message, and any input; `getValue` reads the input. */
class Body<T> extends Widget implements Dialog.IBodyWidget<T> {
  private readonly read: () => T;
  constructor(
    asker: string | undefined,
    message: string | undefined,
    extra: HTMLElement | undefined,
    read: () => T,
  ) {
    super();
    this.read = read;
    this.addClass('jp-GanymedeDevice-body');
    const who = document.createElement('p');
    who.className = 'jp-GanymedeDevice-asker';
    who.textContent = askMessage(asker);
    this.node.append(who);
    if (message) {
      const text = document.createElement('p');
      text.className = 'jp-GanymedeDevice-message';
      text.textContent = message;
      this.node.append(text);
    }
    if (extra) this.node.append(extra);
  }
  getValue(): T {
    return this.read();
  }
}

/**
 * Launches `dialog` and resolves with its result, or with null when
 * `signal` aborts (the dialog is taken down, or leaves the queue). Never
 * leaves it open.
 */
async function launch<T>(
  dialog: Dialog<T>,
  signal: AbortSignal,
): Promise<Dialog.IResult<T> | null> {
  dialog.addClass(DIALOG_CLASS);
  // No already-aborted check: ganymede-device's browserForward checks
  // `signal.aborted` right before it calls a handler, with nothing between
  // (its own tests cover that), so the signal is live here.
  // Rejected (not disposed) on abort: a disposed dialog rejects its place
  // in JupyterLab's launch queue, which rejects every dialog queued behind
  // it, such as another notebook's prompt, before it ever shows. Rejected,
  // it leaves the queue cleanly whether shown or still queued, and its
  // `launch()` answers at once even while queued behind another dialog.
  const onAbort = () => dialog.reject();
  signal.addEventListener('abort', onAbort, { once: true });
  try {
    return await dialog.launch().catch(() => null);
  } finally {
    signal.removeEventListener('abort', onAbort);
    if (!dialog.isDisposed) dialog.dispose();
  }
}

/**
 * The click-through prompt: a dialog with the call's button and Dismiss.
 * The call runs inside the click's (or Enter's) event handler, before the
 * dialog closes, so the browser's user activation covers it.
 */
export function clickPrompt(asker: Asker): Click {
  return async (request, run) => {
    let ran: Promise<unknown> | undefined;
    const preview = previewText(request.detail);
    let extra: HTMLElement | undefined;
    if (preview !== undefined) {
      extra = document.createElement('blockquote');
      extra.className = 'jp-GanymedeDevice-preview';
      extra.textContent = `“${preview}”`;
    }
    const dialog = new Dialog<null>({
      title: request.label,
      body: new Body(asker(), undefined, extra, () => null),
      buttons: [
        Dialog.cancelButton({ label: 'Dismiss' }),
        Dialog.okButton({ label: request.label }),
      ],
      defaultButton: 1,
    });
    const accept = dialog.node.querySelector<HTMLButtonElement>('.jp-Dialog-button.jp-mod-accept');
    if (!accept) throw new Error('the prompt has no accept button');
    const go = () => {
      ran ??= run();
    };
    // On the dialog's node in the capture phase, added before the dialog
    // adds its own there when it is shown, so these run first: the
    // dialog closes on the same click, and turns Enter on its default
    // button into a close and cancels the key's click.
    dialog.node.addEventListener(
      'click',
      event => {
        if (event.target instanceof Node && accept.contains(event.target)) go();
      },
      true,
    );
    dialog.node.addEventListener(
      'keydown',
      event => {
        if (event.key !== 'Enter' || event.isComposing) return;
        const active = document.activeElement;
        if (active === accept || event.target === dialog.node) go();
      },
      true,
    );
    await launch(dialog, request.signal);
    if (ran) return ran;
    throw new Error(request.signal.aborted ? 'cancelled' : 'dismissed');
  };
}

/** The heading and message, as the app's dialogs split them. */
function words(request: DialogRequest): { heading?: string; message?: string } {
  switch (request.kind) {
    case 'alert':
    case 'confirm':
    case 'prompt':
      if (request.title) return { heading: request.title, message: request.message || undefined };
      return { heading: request.message || undefined };
    case 'actionSheet':
      return { heading: request.title || undefined, message: request.message || undefined };
    case 'pickDate':
      return {
        heading: request.title || (request.mode === 'time' ? 'Choose a time' : 'Choose a date'),
      };
  }
}

/** Shows `ui.*` calls as JupyterLab dialogs; a dismissed dialog answers null (false for confirm). */
export function dialogPrompt(asker: Asker): DialogHandler {
  return async (request): Promise<DialogResult> => {
    const { heading, message } = words(request);
    const title = heading ?? 'Ganymede device';
    const who = asker();
    switch (request.kind) {
      case 'alert': {
        const dialog = new Dialog<null>({
          title,
          body: new Body(who, message, undefined, () => null),
          buttons: [Dialog.okButton({ label: 'OK' })],
        });
        await launch(dialog, request.signal);
        return null;
      }
      case 'confirm': {
        const dialog = new Dialog<null>({
          title,
          body: new Body(who, message, undefined, () => null),
          buttons: [
            Dialog.cancelButton(),
            Dialog.okButton({
              label: request.okLabel ?? 'OK',
              displayType: request.destructive ? 'warn' : 'default',
            }),
          ],
          // Enter never confirms a destructive action.
          defaultButton: request.destructive ? 0 : 1,
        });
        const result = await launch(dialog, request.signal);
        return result?.button.accept ?? false;
      }
      case 'prompt': {
        const input = document.createElement('input');
        input.className = 'jp-mod-styled jp-GanymedeDevice-input';
        input.type = request.secure ? 'password' : 'text';
        if (request.placeholder !== undefined) input.placeholder = request.placeholder;
        input.value = request.defaultValue ?? '';
        input.setAttribute('aria-label', heading ?? 'Answer');
        const dialog = new Dialog<string>({
          title,
          body: new Body(who, message, input, () => input.value),
          buttons: [Dialog.cancelButton(), Dialog.okButton({ label: 'OK' })],
          focusNodeSelector: 'input',
        });
        const result = await launch(dialog, request.signal);
        return result?.button.accept ? (result.value ?? '') : null;
      }
      case 'actionSheet': {
        const options = request.options.map((label, i) =>
          Dialog.createButton({
            label,
            accept: true,
            displayType: i === request.destructive ? 'warn' : 'default',
          }),
        );
        const dialog = new Dialog<null>({
          title,
          body: new Body(who, message, undefined, () => null),
          buttons: [...options, Dialog.cancelButton({ label: request.cancel ?? 'Cancel' })],
          defaultButton: options.length,
        });
        const result = await launch(dialog, request.signal);
        const index = result ? options.indexOf(result.button) : -1;
        return index >= 0 ? index : null;
      }
      case 'pickDate': {
        const base = clampDate(request.value ?? new Date(), request.min, request.max);
        const input = document.createElement('input');
        input.className = 'jp-mod-styled jp-GanymedeDevice-input';
        input.type = dateInputType(request.mode);
        input.required = true;
        input.value = formatDateInput(base, request.mode);
        const bounds = dateInputBounds(request.mode, base, request.min, request.max);
        if (bounds.min) input.min = bounds.min;
        if (bounds.max) input.max = bounds.max;
        input.setAttribute('aria-label', title);
        const dialog = new Dialog<Date | null>({
          title,
          body: new Body(who, undefined, input, () =>
            parseDateInput(input.value, request.mode, base),
          ),
          buttons: [Dialog.cancelButton(), Dialog.okButton({ label: 'OK' })],
          focusNodeSelector: 'input',
        });
        const result = await launch(dialog, request.signal);
        return result?.button.accept ? (result.value ?? null) : null;
      }
    }
  };
}
