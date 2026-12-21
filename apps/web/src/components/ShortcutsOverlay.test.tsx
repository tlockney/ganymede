import { act, createEvent, fireEvent, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { AppCommand } from '../lib/native';
import { registerAppCommands, resetKeys, setKeys } from '../lib/shortcuts';
import { ShortcutsOverlay } from './ShortcutsOverlay';

// The default key of the Keyboard Shortcuts command: Accel Alt /, which is
// Ctrl+Alt+/ where jsdom isn't a Mac.
const toggle = (extra: Partial<KeyboardEventInit> = {}) =>
  fireEvent.keyDown(document.body, {
    key: '/',
    code: 'Slash',
    keyCode: 191,
    ctrlKey: true,
    altKey: true,
    ...extra,
  });

const app = (
  id: string,
  label: string,
  keystroke: string,
  more: Partial<AppCommand> = {},
): AppCommand => ({
  id,
  label,
  group: 'View',
  keys: '',
  enabled: true,
  keystroke,
  rebindable: true,
  ...more,
});

describe('ShortcutsOverlay (#1170)', () => {
  afterEach(() => {
    resetKeys();
    registerAppCommands([]);
    vi.unstubAllGlobals();
    history.replaceState(null, '', '/');
  });

  const show = (onClose = vi.fn(), onCustomize = vi.fn()) => {
    const view = render(<ShortcutsOverlay onClose={onClose} onCustomize={onCustomize} />);
    return {
      onClose,
      onCustomize,
      unmount: () => view.unmount(),
      dialog: screen.getByRole('dialog', { name: 'Keyboard Shortcuts' }),
    };
  };

  it('is a labelled modal dialog with each group a heading and each key in a kbd', () => {
    const { dialog } = show();
    expect(dialog).toHaveAttribute('aria-modal', 'true');
    for (const group of ['Notebook', 'Command mode', 'Edit mode', 'App']) {
      expect(within(dialog).getByRole('heading', { name: group })).toBeInTheDocument();
    }
    const row = screen.getByText('Select cell above').closest('.shortcut-row') as HTMLElement;
    expect(row.querySelectorAll('kbd')).toHaveLength(2);
    expect(row.querySelectorAll('kbd')[1]).toHaveTextContent('K');
    // The palette's Keyboard Shortcuts is in the list with its own key.
    const own = screen.getByText('Keyboard Shortcuts', { selector: 'dt' }).closest('.shortcut-row');
    expect(own?.querySelector('kbd')).toHaveTextContent(/^(⌘⌥\/|Ctrl\+Alt\+\/)$/);
    // Read-only: nothing records or removes a key.
    expect(within(dialog).queryByRole('button', { name: /Add a shortcut|Remove/ })).toBeNull();
  });

  it('shows the person’s own bindings, and leaves out a palette command with no key', () => {
    setKeys('run-cell', [['Alt F5']]);
    setKeys('palette:run-all', [['Ctrl Alt 9']]);
    show();
    const run = screen.getByText('Run cell').closest('.shortcut-row') as HTMLElement;
    expect(run.querySelector('kbd')).toHaveTextContent(/^(⌥F5|Alt\+F5)$/);
    const all = screen.getByText('Run All Cells').closest('.shortcut-row') as HTMLElement;
    expect(all.querySelector('kbd')).toHaveTextContent(/^(⌃⌥9|Ctrl\+Alt\+9)$/);
    expect(screen.getByRole('heading', { name: 'Cell' })).toBeInTheDocument();
    expect(screen.queryByText('Interrupt Kernel')).not.toBeInTheDocument();
  });

  it('shows None for a notebook shortcut whose key was removed', () => {
    setKeys('run-cell', []);
    show();
    expect(screen.getByText('Run cell').closest('.shortcut-row')).toHaveTextContent('None');
  });

  it('focuses the filter, and filters by command name and by key', async () => {
    show();
    const filter = screen.getByRole('searchbox', { name: 'Filter shortcuts' });
    expect(filter).toHaveFocus();
    await userEvent.type(filter, 'collapse');
    expect(screen.getByText('Collapse code')).toBeInTheDocument();
    expect(screen.queryByText('Select cell above')).not.toBeInTheDocument();
    expect(screen.queryByRole('heading', { name: 'Edit mode' })).not.toBeInTheDocument();
    await userEvent.clear(filter);
    await userEvent.type(filter, 'ctrl+alt+/');
    // The key's own text matches too: the Keyboard Shortcuts row, none other.
    expect(screen.getByText('Keyboard Shortcuts', { selector: 'dt' })).toBeInTheDocument();
    expect(screen.queryByText('Collapse code')).not.toBeInTheDocument();
    await userEvent.clear(filter);
    await userEvent.type(filter, 'zzzz');
    expect(screen.getByRole('status')).toHaveTextContent('No matching shortcuts');
  });

  it('asks the app to give the keyboard back to the page once it has closed', async () => {
    const postMessage = vi.fn();
    vi.stubGlobal('webkit', { messageHandlers: { appCommand: { postMessage } } });
    const { unmount } = show();
    unmount();
    await vi.waitFor(() => expect(postMessage).toHaveBeenCalledWith({ id: 'focus-page' }));
  });

  it('leaves the keyboard with Settings when Customize… closed it', async () => {
    const postMessage = vi.fn();
    vi.stubGlobal('webkit', { messageHandlers: { appCommand: { postMessage } } });
    const { unmount } = show();
    await userEvent.click(screen.getByRole('button', { name: 'Customize…' }));
    unmount();
    await new Promise(r => setTimeout(r, 150));
    expect(postMessage).not.toHaveBeenCalled();
  });

  it('closes with Escape, with the same key, and with Done', async () => {
    const { onClose } = show();
    fireEvent.keyDown(document.body, { key: 'Escape' });
    expect(onClose).toHaveBeenCalledTimes(1);
    toggle();
    expect(onClose).toHaveBeenCalledTimes(2);
    await userEvent.click(screen.getByRole('button', { name: 'Done' }));
    expect(onClose).toHaveBeenCalledTimes(3);
  });

  it('closes on the key the person gave it, and not on the default then', () => {
    setKeys('palette:show-shortcuts', [['Alt F6']]);
    const { onClose } = show();
    toggle();
    expect(onClose).not.toHaveBeenCalled();
    fireEvent.keyDown(document.body, { key: 'F6', code: 'F6', keyCode: 117, altKey: true });
    expect(onClose).toHaveBeenCalledTimes(1);
  });

  it('leaves the key to the iPad’s menu once the app lists its item (#1345)', () => {
    const { onClose } = show();
    registerAppCommands([app('menu:keyboard-shortcuts', 'Keyboard Shortcuts', 'Accel Alt /')]);
    // The menu closes the overlay itself: the page acting too would reopen it.
    toggle();
    expect(onClose).not.toHaveBeenCalled();
    // Esc is still the page's.
    fireEvent.keyDown(document.body, { key: 'Escape' });
    expect(onClose).toHaveBeenCalledTimes(1);
    registerAppCommands([]);
    toggle();
    expect(onClose).toHaveBeenCalledTimes(2);
  });

  it('leaves AltGr typing a character to the field', () => {
    const { onClose } = show();
    // Some layouts type "\" on AltGr+/, which Windows reports as Ctrl+Alt.
    toggle({ key: '\\' });
    expect(onClose).not.toHaveBeenCalled();
  });

  it('calls Customize… and returns focus to where it was when it goes', async () => {
    const before = document.createElement('button');
    document.body.append(before);
    before.focus();
    const onCustomize = vi.fn();
    const view = render(<ShortcutsOverlay onClose={vi.fn()} onCustomize={onCustomize} />);
    expect(before).not.toHaveFocus();
    await userEvent.click(screen.getByRole('button', { name: 'Customize…' }));
    expect(onCustomize).toHaveBeenCalledTimes(1);
    view.unmount();
    expect(before).toHaveFocus();
    before.remove();
  });

  it('gives focus to the notebook when nothing in particular had it', () => {
    const notebook = document.createElement('div');
    notebook.className = 'jp-Notebook';
    notebook.tabIndex = -1;
    document.body.append(notebook);
    (document.activeElement as HTMLElement | null)?.blur();
    expect(document.activeElement).toBe(document.body);
    const view = render(<ShortcutsOverlay onClose={vi.fn()} onCustomize={vi.fn()} />);
    view.unmount();
    expect(notebook).toHaveFocus();
    notebook.remove();
  });

  it('keeps Tab inside the dialog', async () => {
    show();
    const done = screen.getByRole('button', { name: 'Done' });
    done.focus();
    await userEvent.tab();
    expect(screen.getByRole('searchbox')).toHaveFocus();
    await userEvent.tab({ shift: true });
    expect(done).toHaveFocus();
  });

  it('takes Tab back into the dialog when focus is outside it', () => {
    show();
    const outside = document.createElement('button');
    document.body.append(outside);
    outside.focus();
    const tab = createEvent.keyDown(outside, { key: 'Tab', code: 'Tab', keyCode: 9 });
    fireEvent(outside, tab);
    expect(tab.defaultPrevented).toBe(true);
    expect(screen.getByRole('searchbox')).toHaveFocus();
    outside.remove();
  });

  it('keeps Esc and its key from reaching the page’s own handlers', () => {
    show();
    const heard = vi.fn();
    window.addEventListener('keydown', heard);
    try {
      fireEvent.keyDown(document.body, { key: 'Escape' });
      toggle();
      expect(heard).not.toHaveBeenCalled();
    } finally {
      window.removeEventListener('keydown', heard);
    }
  });

  describe('the app’s menu keys', () => {
    it('lists the keys it sent, under the data’s groups, and none when it sent none', () => {
      show();
      expect(screen.queryByText('Merge All Windows')).not.toBeInTheDocument();
      expect(screen.queryByRole('heading', { name: 'Window and tabs' })).not.toBeInTheDocument();
      act(() =>
        registerAppCommands([
          app('toggle-zen', 'Enter Zen Mode', 'Accel Ctrl Z'),
          app('menu:merge-all-windows', 'Merge All Windows', 'Accel Shift M', {
            group: 'Window',
          }),
          // No key: nothing to show.
          app('menu:show-all-tabs', 'Show All Tabs', '', { group: 'Window' }),
          // Fixed: Select Tab 2 stays; Save repeats a key the page lists; Quit is the system's.
          app('key:select-tab-2', 'Select Tab 2', 'Accel 2', {
            group: 'Window',
            rebindable: false,
          }),
          app('key:save', 'Save', 'Accel S', { group: 'File', rebindable: false }),
          app('key:quit', 'Quit', 'Accel Q', { group: 'App', rebindable: false }),
        ]),
      );
      const heading = screen.getByRole('heading', { name: 'Window and tabs' });
      const section = heading.parentElement!;
      expect(within(section).getByText('Merge All Windows')).toBeInTheDocument();
      expect(within(section).getByText('Select Tab 2')).toBeInTheDocument();
      expect(within(section).queryByText('Show All Tabs')).not.toBeInTheDocument();
      // The View group is one section of the notebook's and the app's rows.
      expect(screen.getAllByRole('heading', { name: 'View' })).toHaveLength(1);
      const view = screen.getByRole('heading', { name: 'View' }).parentElement!;
      const zen = within(view).getByText('Enter Zen Mode').closest('.shortcut-row')!;
      expect(zen.querySelector('kbd')).toHaveTextContent(/^(⌃⌘Z|Ctrl\+Z)$/);
      expect(screen.queryByText('Quit')).not.toBeInTheDocument();
      expect(screen.getAllByText('Save')).toHaveLength(1);
    });

    it('shows the key the person gave a menu command', () => {
      show();
      act(() => registerAppCommands([app('toggle-zen', 'Enter Zen Mode', 'Accel Ctrl Z')]));
      act(() => setKeys('app:toggle-zen', [['Ctrl Alt Z']]));
      const row = screen.getByText('Enter Zen Mode').closest('.shortcut-row') as HTMLElement;
      expect(row.querySelector('kbd')).toHaveTextContent(/^(⌃⌥Z|Ctrl\+Alt\+Z)$/);
    });
  });

  it('leaves the browser’s sidebar and inspector rows out in the Mac and iPad apps', () => {
    history.replaceState(null, '', '/?chrome=native');
    vi.stubGlobal('webkit', { messageHandlers: { appCommand: { postMessage: vi.fn() } } });
    show();
    expect(screen.queryByText('Toggle Sidebar')).not.toBeInTheDocument();
    expect(screen.queryByText('Toggle Inspector')).not.toBeInTheDocument();
    expect(screen.getByText('Command palette')).toBeInTheDocument();
  });

  it('lists Toggle Inspector but not Toggle Sidebar on the iPhone (#1183)', () => {
    // Native chrome and no `appCommand` handler.
    history.replaceState(null, '', '/?chrome=native');
    show();
    expect(screen.queryByText('Toggle Sidebar')).not.toBeInTheDocument();
    expect(screen.getByText('Toggle Inspector')).toBeInTheDocument();
  });

  it('lists the browser’s inspector row in a browser (#1183)', () => {
    show();
    expect(screen.getByText('Toggle Inspector')).toBeInTheDocument();
  });

  it('leaves a palette command that is for a browser out in the apps', () => {
    setKeys('palette:search-files', [['Accel Alt F']]);
    setKeys('palette:rename', [['Accel Alt R']]);
    const view = show();
    expect(screen.getByText('Search Files…')).toBeInTheDocument();
    view.unmount();
    history.replaceState(null, '', '/?chrome=native');
    show();
    expect(screen.queryByText('Search Files…')).not.toBeInTheDocument();
    // One for the app too stays.
    expect(screen.getByText('Rename Notebook…')).toBeInTheDocument();
  });

  it('lists the browser’s sidebar row in a browser, where no app rows exist', () => {
    show();
    expect(screen.getByText('Toggle Sidebar')).toBeInTheDocument();
    expect(screen.queryByRole('heading', { name: 'Window and tabs' })).not.toBeInTheDocument();
  });
});
