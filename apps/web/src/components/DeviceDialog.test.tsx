import { fireEvent, render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { StrictMode } from 'react';
import { describe, expect, it, vi } from 'vitest';
import type { DialogRequest } from '@tlockney/ganymede-device/browser';
import type { DeviceDialogState } from '../lib/device-remote';
import { DeviceDialog } from './DeviceDialog';

let testDialogId = 0;

function makeDialog(
  request: DialogRequest,
  asker: string | null = 'Io.ipynb (Python 3)',
): { dialog: DeviceDialogState; resolve: ReturnType<typeof vi.fn> } {
  const resolve = vi.fn();
  return {
    resolve,
    dialog: {
      id: ++testDialogId,
      request,
      asker: asker ?? undefined,
      resolve,
    },
  };
}

const signal = () => new AbortController().signal;

describe('DeviceDialog', () => {
  describe('mute (#1222)', () => {
    it('offers to mute the host when given, and mutes without answering', async () => {
      const { dialog, resolve } = makeDialog({ kind: 'alert', message: 'Hi', signal: signal() });
      const mute = vi.fn();
      render(<DeviceDialog dialog={{ ...dialog, mute: { name: 'mini:8888', mute } }} />);
      // OK keeps the focus: the mute is never the default.
      expect(screen.getByRole('button', { name: 'OK' })).toHaveFocus();
      await userEvent.click(
        screen.getByRole('button', { name: 'Mute mini:8888 for this session' }),
      );
      expect(mute).toHaveBeenCalledOnce();
      expect(resolve).not.toHaveBeenCalled();
    });

    it('has no mute button without one', () => {
      const { dialog } = makeDialog({ kind: 'alert', message: 'Hi', signal: signal() });
      render(<DeviceDialog dialog={dialog} />);
      expect(screen.queryByRole('button', { name: /^Mute / })).toBeNull();
    });
  });

  describe('alert', () => {
    it('renders title, message, asker attribution, focuses OK, and resolves null on click/Escape/Enter', async () => {
      const { dialog, resolve } = makeDialog({
        kind: 'alert',
        title: 'Export finished',
        message: 'Wrote 1,204 rows.',
        signal: signal(),
      });
      render(<DeviceDialog dialog={dialog} />);

      const modal = screen.getByRole('dialog', { name: 'Export finished' });
      expect(modal).toHaveAttribute('aria-modal', 'true');
      expect(modal).toHaveTextContent('A cell in Io.ipynb (Python 3) asks to use this device.');
      expect(modal).toHaveTextContent('Wrote 1,204 rows.');

      const ok = screen.getByRole('button', { name: 'OK' });
      expect(ok).toHaveFocus();
      await userEvent.click(ok);
      expect(resolve).toHaveBeenCalledWith(null);
    });

    it('renders message as heading when title is omitted, and resolves null on Escape', async () => {
      const { dialog, resolve } = makeDialog(
        { kind: 'alert', message: 'All done', signal: signal() },
        null,
      );
      render(<DeviceDialog dialog={dialog} />);
      expect(screen.getByRole('dialog', { name: 'All done' })).toHaveTextContent(
        'A cell asks to use this device.',
      );
      await userEvent.keyboard('{Escape}');
      expect(resolve).toHaveBeenCalledWith(null);
    });

    it('does not repeat askerId in both aria-labelledby and aria-describedby when heading is absent', () => {
      const { dialog } = makeDialog({ kind: 'alert', message: '', signal: signal() });
      render(<DeviceDialog dialog={dialog} />);
      const modal = screen.getByRole('dialog');
      expect(modal).toHaveAttribute('aria-labelledby');
      expect(modal).not.toHaveAttribute('aria-describedby');
    });
  });

  describe('confirm', () => {
    it('focuses OK for non-destructive confirm, supports custom okLabel, Enter confirms and Escape cancels', async () => {
      const { dialog, resolve } = makeDialog({
        kind: 'confirm',
        title: 'Publish',
        message: 'Send this report?',
        destructive: false,
        okLabel: 'Send',
        signal: signal(),
      });
      render(<DeviceDialog dialog={dialog} />);
      const send = screen.getByRole('button', { name: 'Send' });
      expect(send).toHaveFocus();
      expect(send).toHaveClass('primary');

      await userEvent.keyboard('{Enter}');
      expect(resolve).toHaveBeenCalledWith(true);

      resolve.mockClear();
      await userEvent.keyboard('{Escape}');
      expect(resolve).toHaveBeenCalledWith(false);
    });

    it('styles destructive action button and focuses Cancel by default so Enter cancels safely', async () => {
      const { dialog, resolve } = makeDialog({
        kind: 'confirm',
        message: 'Delete scratch files?',
        destructive: true,
        okLabel: 'Delete',
        signal: signal(),
      });
      render(<DeviceDialog dialog={dialog} />);
      const cancel = screen.getByRole('button', { name: 'Cancel' });
      const del = screen.getByRole('button', { name: 'Delete' });
      expect(cancel).toHaveFocus();
      expect(del).toHaveClass('destructive');
      expect(del).not.toHaveClass('primary');

      await userEvent.keyboard('{Enter}');
      expect(resolve).toHaveBeenCalledWith(false);

      resolve.mockClear();
      await userEvent.click(del);
      expect(resolve).toHaveBeenCalledWith(true);
    });
  });

  describe('prompt', () => {
    it('focuses text input with placeholder and defaultValue, submits on Enter, cancels on Escape/Cancel', async () => {
      const { dialog, resolve } = makeDialog({
        kind: 'prompt',
        title: 'Name run',
        message: 'Enter a label',
        placeholder: 'baseline',
        defaultValue: 'v1',
        secure: false,
        signal: signal(),
      });
      render(<DeviceDialog dialog={dialog} />);
      const input = screen.getByPlaceholderText('baseline');
      expect(input).toHaveAttribute('type', 'text');
      expect(input).toHaveValue('v1');
      expect(input).toHaveFocus();

      await userEvent.type(input, '-final{Enter}');
      expect(resolve).toHaveBeenCalledWith('v1-final');

      resolve.mockClear();
      await userEvent.click(screen.getByRole('button', { name: 'Cancel' }));
      expect(resolve).toHaveBeenCalledWith(null);
    });

    it('uses password input when secure is true and submits empty string when cleared', async () => {
      const { dialog, resolve } = makeDialog({
        kind: 'prompt',
        message: 'API token',
        secure: true,
        signal: signal(),
      });
      render(<DeviceDialog dialog={dialog} />);
      const input = screen.getByLabelText('API token', { selector: 'input' });
      expect(input).toHaveAttribute('type', 'password');
      expect(input).toHaveAttribute('autocomplete', 'off');
      expect(input).toHaveFocus();

      await userEvent.keyboard('{Enter}');
      expect(resolve).toHaveBeenCalledWith('');
    });
  });

  describe('actionSheet', () => {
    it('renders options with destructive styling, custom cancel label, index resolution, and arrow navigation', async () => {
      const { dialog, resolve } = makeDialog({
        kind: 'actionSheet',
        title: 'Export as',
        message: 'Choose a format',
        options: ['CSV', 'JSON', 'Delete draft'],
        cancel: 'Never mind',
        destructive: 2,
        signal: signal(),
      });
      render(<DeviceDialog dialog={dialog} />);
      const modal = screen.getByRole('dialog', { name: 'Export as' });
      expect(modal).toHaveTextContent('Choose a format');

      const csv = screen.getByRole('button', { name: 'CSV' });
      const json = screen.getByRole('button', { name: 'JSON' });
      const del = screen.getByRole('button', { name: 'Delete draft' });
      const cancel = screen.getByRole('button', { name: 'Never mind' });

      expect(csv).toHaveFocus();
      expect(del).toHaveClass('destructive');
      expect(csv).not.toHaveClass('destructive');

      await userEvent.keyboard('{ArrowDown}');
      expect(json).toHaveFocus();
      await userEvent.keyboard('{ArrowDown}');
      expect(del).toHaveFocus();
      await userEvent.keyboard('{ArrowDown}');
      expect(cancel).toHaveFocus();
      await userEvent.keyboard('{ArrowUp}');
      expect(del).toHaveFocus();

      await userEvent.click(json);
      expect(resolve).toHaveBeenCalledWith(1);

      resolve.mockClear();
      await userEvent.click(cancel);
      expect(resolve).toHaveBeenCalledWith(null);
    });

    it('focuses Cancel instead of option 0 when option 0 is destructive so Enter cancels safely', async () => {
      const { dialog, resolve } = makeDialog({
        kind: 'actionSheet',
        title: 'Danger',
        options: ['Delete everything', 'Keep'],
        destructive: 0,
        signal: signal(),
      });
      render(<DeviceDialog dialog={dialog} />);
      const cancel = screen.getByRole('button', { name: 'Cancel' });
      const del = screen.getByRole('button', { name: 'Delete everything' });
      expect(del).toHaveClass('destructive');
      expect(cancel).toHaveFocus();

      await userEvent.keyboard('{Enter}');
      expect(resolve).toHaveBeenCalledWith(null);
    });
  });

  describe('pickDate', () => {
    it('renders date input with min/max bounds and resolves local Date on submit', async () => {
      const { dialog, resolve } = makeDialog({
        kind: 'pickDate',
        mode: 'date',
        title: 'Report from',
        value: new Date(2026, 10, 4, 12, 0),
        min: new Date(2026, 0, 1, 0, 0),
        max: new Date(2026, 11, 31, 23, 59),
        signal: signal(),
      });
      render(<DeviceDialog dialog={dialog} />);
      const input = screen.getByLabelText('Report from', { selector: 'input' }) as HTMLInputElement;
      expect(input.type).toBe('date');
      expect(input.value).toBe('2026-11-04');
      expect(input.min).toBe('2026-01-01');
      expect(input.max).toBe('2026-12-31');
      expect(input).toHaveFocus();

      fireEvent.change(input, { target: { value: '2026-06-15' } });
      await userEvent.click(screen.getByRole('button', { name: 'OK' }));
      expect(resolve).toHaveBeenCalledOnce();
      const chosen = resolve.mock.calls[0][0] as Date;
      expect(chosen).toBeInstanceOf(Date);
      expect(chosen.getFullYear()).toBe(2026);
      expect(chosen.getMonth()).toBe(5);
      expect(chosen.getDate()).toBe(15);
    });

    it('renders time input preserving base date and disables OK when empty', async () => {
      const { dialog, resolve } = makeDialog({
        kind: 'pickDate',
        mode: 'time',
        value: new Date(2026, 4, 20, 9, 30),
        signal: signal(),
      });
      render(<DeviceDialog dialog={dialog} />);
      const input = screen.getByLabelText('Choose a time', {
        selector: 'input',
      }) as HTMLInputElement;
      expect(input.type).toBe('time');
      expect(input.value).toBe('09:30');

      fireEvent.change(input, { target: { value: '' } });
      expect(screen.getByRole('button', { name: 'OK' })).toBeDisabled();

      fireEvent.change(input, { target: { value: '16:45' } });
      await userEvent.click(screen.getByRole('button', { name: 'OK' }));
      const chosen = resolve.mock.calls[0][0] as Date;
      expect(chosen.getFullYear()).toBe(2026);
      expect(chosen.getMonth()).toBe(4);
      expect(chosen.getDate()).toBe(20);
      expect(chosen.getHours()).toBe(16);
      expect(chosen.getMinutes()).toBe(45);
    });

    it('renders datetime-local input, clamps initial value into bounds, and cancels on Escape', async () => {
      const max = new Date(2020, 5, 10, 15, 0);
      const { dialog, resolve } = makeDialog({
        kind: 'pickDate',
        mode: 'datetime',
        max,
        signal: signal(),
      });
      render(<DeviceDialog dialog={dialog} />);
      const input = screen.getByLabelText('Choose a date', {
        selector: 'input',
      }) as HTMLInputElement;
      expect(input.type).toBe('datetime-local');
      expect(input.value).toBe('2020-06-10T15:00');
      expect(input.max).toBe('2020-06-10T15:00');

      await userEvent.keyboard('{Escape}');
      expect(resolve).toHaveBeenCalledWith(null);
    });

    it('omits cross-day min/max attributes in time mode so valid times are not blocked', async () => {
      // Cross-day bounds (yesterday 22:00 to tomorrow 06:00) with value today 12:00:
      // stripping dates would create an inverted min="22:00" max="06:00" range.
      const { dialog, resolve } = makeDialog({
        kind: 'pickDate',
        mode: 'time',
        value: new Date(2026, 4, 20, 12, 0),
        min: new Date(2026, 4, 19, 22, 0),
        max: new Date(2026, 4, 21, 6, 0),
        signal: signal(),
      });
      const { unmount } = render(<DeviceDialog dialog={dialog} />);
      const input = screen.getByLabelText('Choose a time', {
        selector: 'input',
      }) as HTMLInputElement;
      expect(input.value).toBe('12:00');
      expect(input).not.toHaveAttribute('min');
      expect(input).not.toHaveAttribute('max');
      await userEvent.click(screen.getByRole('button', { name: 'OK' }));
      expect(resolve).toHaveBeenCalledOnce();
      const chosen = resolve.mock.calls[0][0] as Date;
      expect(chosen.getHours()).toBe(12);
      expect(chosen.getMinutes()).toBe(0);
      unmount();

      // Same-day min (09:00) with next-day max (06:00): emits min only.
      const { dialog: sameMinDialog } = makeDialog({
        kind: 'pickDate',
        mode: 'time',
        value: new Date(2026, 4, 20, 12, 0),
        min: new Date(2026, 4, 20, 9, 0),
        max: new Date(2026, 4, 21, 6, 0),
        signal: signal(),
      });
      const { unmount: unmount2 } = render(<DeviceDialog dialog={sameMinDialog} />);
      const input2 = screen.getByLabelText('Choose a time', {
        selector: 'input',
      }) as HTMLInputElement;
      expect(input2).toHaveAttribute('min', '09:00');
      expect(input2).not.toHaveAttribute('max');
      unmount2();

      // Same-day min and max: emits both.
      const { dialog: sameBothDialog } = makeDialog({
        kind: 'pickDate',
        mode: 'time',
        value: new Date(2026, 4, 20, 12, 0),
        min: new Date(2026, 4, 20, 9, 0),
        max: new Date(2026, 4, 20, 17, 0),
        signal: signal(),
      });
      render(<DeviceDialog dialog={sameBothDialog} />);
      const input3 = screen.getByLabelText('Choose a time', {
        selector: 'input',
      }) as HTMLInputElement;
      expect(input3).toHaveAttribute('min', '09:00');
      expect(input3).toHaveAttribute('max', '17:00');
    });
  });

  describe('focus trap, keyboard isolation, and backdrop', () => {
    it('traps Tab and Shift+Tab inside the dialog and ignores backdrop mousedown', async () => {
      const outside = document.createElement('button');
      outside.textContent = 'Outside';
      document.body.append(outside);
      try {
        const { dialog } = makeDialog({
          kind: 'confirm',
          message: 'Stay inside?',
          destructive: false,
          signal: signal(),
        });
        const { container } = render(<DeviceDialog dialog={dialog} />);
        const cancel = screen.getByRole('button', { name: 'Cancel' });
        const ok = screen.getByRole('button', { name: 'OK' });
        expect(ok).toHaveFocus();

        // Tab wraps from last button (OK) to first button (Cancel).
        await userEvent.tab();
        expect(cancel).toHaveFocus();
        await userEvent.tab();
        expect(ok).toHaveFocus();
        await userEvent.tab({ shift: true });
        expect(cancel).toHaveFocus();

        const backdrop = container.querySelector('.sheet-backdrop')!;
        expect(fireEvent.mouseDown(backdrop)).toBe(false);
        expect(cancel).toHaveFocus();
      } finally {
        outside.remove();
      }
    });

    it('stops Escape propagation so behind listeners do not fire', async () => {
      const behind = vi.fn();
      window.addEventListener('keydown', behind);
      try {
        const { dialog, resolve } = makeDialog({
          kind: 'confirm',
          message: 'Close?',
          destructive: false,
          signal: signal(),
        });
        render(<DeviceDialog dialog={dialog} />);
        await userEvent.keyboard('{Escape}');
        expect(resolve).toHaveBeenCalledWith(false);
        expect(behind).not.toHaveBeenCalled();
      } finally {
        window.removeEventListener('keydown', behind);
      }
    });

    it('ignores Escape while composing text', () => {
      const { dialog, resolve } = makeDialog({
        kind: 'confirm',
        message: 'Close?',
        destructive: false,
        signal: signal(),
      });
      render(<DeviceDialog dialog={dialog} />);
      fireEvent.keyDown(document.activeElement!, { key: 'Escape', isComposing: true });
      expect(resolve).not.toHaveBeenCalled();
      fireEvent.keyDown(document.activeElement!, { key: 'Escape' });
      expect(resolve).toHaveBeenCalledWith(false);
    });

    it('restores focus to the opener under StrictMode on unmount', () => {
      const opener = document.createElement('button');
      document.body.append(opener);
      opener.focus();
      try {
        const { dialog } = makeDialog({
          kind: 'alert',
          message: 'Done',
          signal: signal(),
        });
        const { unmount } = render(
          <StrictMode>
            <DeviceDialog dialog={dialog} />
          </StrictMode>,
        );
        expect(screen.getByRole('button', { name: 'OK' })).toHaveFocus();
        unmount();
        expect(opener).toHaveFocus();
      } finally {
        opener.remove();
      }
    });
  });
});
