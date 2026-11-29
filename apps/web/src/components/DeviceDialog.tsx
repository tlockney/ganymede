import {
  type FormEvent,
  type KeyboardEvent as ReactKeyboardEvent,
  useEffect,
  useId,
  useRef,
  useState,
} from 'react';
import type { DateMode } from '@tlockney/ganymede-device';
import {
  askMessage,
  clampDate,
  type DeviceDialogState,
  formatDateInput,
  parseDateInput,
} from '../lib/device-remote';
import { useModalFocus } from '../lib/modal-focus';

function pickerInputType(mode: DateMode): 'date' | 'time' | 'datetime-local' {
  if (mode === 'date') return 'date';
  if (mode === 'time') return 'time';
  return 'datetime-local';
}

function defaultPickerTitle(mode: DateMode): string {
  return mode === 'time' ? 'Choose a time' : 'Choose a date';
}

function sameLocalDay(a: Date, b: Date): boolean {
  return (
    a.getFullYear() === b.getFullYear() &&
    a.getMonth() === b.getMonth() &&
    a.getDate() === b.getDate()
  );
}

/**
 * Accessible modal dialog for `device.ui.*` calls in a browser (Phase R
 * browser fallback, #568): renders `alert`, `confirm`, `prompt`, `actionSheet`,
 * and `pickDate` over the notebook without `window.alert`/`confirm`/`prompt`.
 */
export function DeviceDialog({ dialog }: { dialog: DeviceDialogState }) {
  const { request } = dialog;
  const headingId = useId();
  const askerId = useId();
  const messageId = useId();
  const inputId = useId();

  const sheetRef = useRef<HTMLDivElement>(null);
  const initialFocusRef = useRef<HTMLElement | null>(null);
  const optionRefs = useRef<(HTMLButtonElement | null)[]>([]);
  const cancelButtonRef = useRef<HTMLButtonElement>(null);

  const [promptValue, setPromptValue] = useState(() =>
    request.kind === 'prompt' ? (request.defaultValue ?? '') : '',
  );

  const [baseDate] = useState<Date>(() =>
    request.kind === 'pickDate'
      ? clampDate(request.value ?? new Date(), request.min, request.max)
      : new Date(),
  );
  const [dateValue, setDateValue] = useState(() =>
    request.kind === 'pickDate' ? formatDateInput(baseDate, request.mode) : '',
  );

  useModalFocus(sheetRef, () => initialFocusRef.current);

  const cancel = () => dialog.resolve(request.kind === 'confirm' ? false : null);
  const cancelRef = useRef(cancel);
  cancelRef.current = cancel;

  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      if (e.isComposing) return;
      if (e.key === 'Escape') {
        e.preventDefault();
        e.stopPropagation();
        cancelRef.current();
        return;
      }
      if (
        e.key === 'Enter' &&
        !e.shiftKey &&
        !e.altKey &&
        !e.ctrlKey &&
        !e.metaKey &&
        (request.kind === 'alert' || (request.kind === 'confirm' && !request.destructive))
      ) {
        if (
          e.target instanceof Element &&
          e.target.closest('button, input, select, textarea, a[href]')
        ) {
          return;
        }
        e.preventDefault();
        e.stopPropagation();
        dialog.resolve(request.kind === 'confirm' ? true : null);
      }
    };
    window.addEventListener('keydown', onKey, true);
    return () => window.removeEventListener('keydown', onKey, true);
  }, [dialog, request]);

  const setInitialRef = (el: HTMLElement | null) => {
    initialFocusRef.current = el;
  };

  let heading: string | undefined;
  let bodyMessage: string | undefined;
  switch (request.kind) {
    case 'alert':
    case 'confirm':
    case 'prompt':
      if (request.title) {
        heading = request.title;
        if (request.message !== '') bodyMessage = request.message;
      } else if (request.message !== '') {
        heading = request.message;
      }
      break;
    case 'actionSheet':
      if (request.title !== '') heading = request.title;
      if (request.message) bodyMessage = request.message;
      break;
    case 'pickDate':
      heading = request.title || defaultPickerTitle(request.mode);
      break;
  }

  const describedBy = heading
    ? bodyMessage
      ? `${askerId} ${messageId}`
      : askerId
    : bodyMessage
      ? messageId
      : undefined;

  const submitPrompt = (e: FormEvent) => {
    e.preventDefault();
    dialog.resolve(promptValue);
  };

  const validBounds =
    request.kind === 'pickDate' &&
    !(request.min && request.max && request.min.getTime() > request.max.getTime());
  const minAttr =
    request.kind === 'pickDate' &&
    validBounds &&
    request.min &&
    (request.mode !== 'time' || sameLocalDay(request.min, baseDate))
      ? formatDateInput(request.min, request.mode)
      : undefined;
  const maxAttr =
    request.kind === 'pickDate' &&
    validBounds &&
    request.max &&
    (request.mode !== 'time' || sameLocalDay(request.max, baseDate))
      ? formatDateInput(request.max, request.mode)
      : undefined;
  const parsedDate =
    request.kind === 'pickDate' ? parseDateInput(dateValue, request.mode, baseDate) : null;

  const submitDate = (e: FormEvent) => {
    e.preventDefault();
    if (!parsedDate) return;
    dialog.resolve(parsedDate);
  };

  const onActionKeyDown = (e: ReactKeyboardEvent<HTMLDivElement>) => {
    if (request.kind !== 'actionSheet') return;
    if (e.key !== 'ArrowDown' && e.key !== 'ArrowUp') return;
    const buttons = [
      ...optionRefs.current.slice(0, request.options.length),
      cancelButtonRef.current,
    ].filter((b): b is HTMLButtonElement => b !== null);
    if (buttons.length === 0) return;
    const active = document.activeElement as HTMLButtonElement | null;
    const index = active ? buttons.indexOf(active) : -1;
    e.preventDefault();
    const step = e.key === 'ArrowDown' ? 1 : -1;
    const next =
      index >= 0
        ? (index + step + buttons.length) % buttons.length
        : step > 0
          ? 0
          : buttons.length - 1;
    buttons[next].focus();
  };

  return (
    <div
      className="sheet-backdrop device-dialog-backdrop"
      // A click on the dimmed page keeps focus in the dialog and never drops edits.
      onMouseDown={e => e.target === e.currentTarget && e.preventDefault()}
    >
      <div
        ref={sheetRef}
        className={`sheet device-dialog device-dialog-${request.kind}`}
        role="dialog"
        aria-modal="true"
        aria-labelledby={heading ? headingId : askerId}
        aria-describedby={describedBy}
      >
        <p className="device-dialog-asker" id={askerId}>
          {askMessage(dialog.asker)}
        </p>
        {heading && (
          <h2 id={headingId} className="device-dialog-heading">
            {heading}
          </h2>
        )}
        {bodyMessage && (
          <p className="device-dialog-message" id={messageId}>
            {bodyMessage}
          </p>
        )}

        {request.kind === 'alert' && (
          <div className="sheet-buttons">
            <button
              ref={setInitialRef}
              type="button"
              className="push-button primary"
              onClick={() => dialog.resolve(null)}
            >
              OK
            </button>
          </div>
        )}

        {request.kind === 'confirm' && (
          <div className="sheet-buttons">
            <button
              ref={request.destructive ? setInitialRef : undefined}
              type="button"
              className="push-button"
              onClick={cancel}
            >
              Cancel
            </button>
            <button
              ref={request.destructive ? undefined : setInitialRef}
              type="button"
              className={`push-button ${request.destructive ? 'destructive' : 'primary'}`}
              onClick={() => dialog.resolve(true)}
            >
              {request.okLabel ?? 'OK'}
            </button>
          </div>
        )}

        {request.kind === 'prompt' && (
          <form className="device-dialog-form" onSubmit={submitPrompt}>
            <div className="device-dialog-field">
              <input
                ref={setInitialRef}
                id={inputId}
                className="device-dialog-input"
                type={request.secure ? 'password' : 'text'}
                value={promptValue}
                placeholder={request.placeholder}
                autoComplete={request.secure ? 'off' : undefined}
                aria-label={heading || request.message || 'Response'}
                onChange={e => setPromptValue(e.target.value)}
              />
            </div>
            <div className="sheet-buttons">
              <button type="button" className="push-button" onClick={cancel}>
                Cancel
              </button>
              <button type="submit" className="push-button primary">
                OK
              </button>
            </div>
          </form>
        )}

        {request.kind === 'actionSheet' && (
          <div className="device-dialog-actions" onKeyDown={onActionKeyDown}>
            <div className="device-dialog-options">
              {request.options.map((label, index) => (
                <button
                  key={index}
                  ref={el => {
                    optionRefs.current[index] = el;
                    if (index === 0 && request.destructive !== 0) setInitialRef(el);
                  }}
                  type="button"
                  className={`device-dialog-option${index === request.destructive ? ' destructive' : ''}`}
                  onClick={() => dialog.resolve(index)}
                >
                  {label}
                </button>
              ))}
            </div>
            <div className="sheet-buttons">
              <button
                ref={el => {
                  cancelButtonRef.current = el;
                  if (request.destructive === 0) setInitialRef(el);
                }}
                type="button"
                className="push-button device-dialog-cancel"
                onClick={cancel}
              >
                {request.cancel ?? 'Cancel'}
              </button>
            </div>
          </div>
        )}

        {request.kind === 'pickDate' && (
          <form className="device-dialog-form" onSubmit={submitDate}>
            <div className="device-dialog-field">
              <input
                ref={setInitialRef}
                id={inputId}
                className="device-dialog-input"
                type={pickerInputType(request.mode)}
                value={dateValue}
                min={minAttr}
                max={maxAttr}
                required
                aria-label={heading ?? defaultPickerTitle(request.mode)}
                onChange={e => setDateValue(e.target.value)}
              />
            </div>
            <div className="sheet-buttons">
              <button type="button" className="push-button" onClick={cancel}>
                Cancel
              </button>
              <button type="submit" className="push-button primary" disabled={!parsedDate}>
                OK
              </button>
            </div>
          </form>
        )}
      </div>
    </div>
  );
}
