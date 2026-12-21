import { act, fireEvent, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { AppCommand } from '../lib/native';
import { keysFor, registerAppCommands, resetKeys } from '../lib/shortcuts';
import { ShortcutsSheet } from './ShortcutsSheet';

// Lumino reads the key from keyCode, which user-event leaves out.
const press = (key: string) =>
  fireEvent.keyDown(window, {
    key: key.toLowerCase(),
    code: `Key${key}`,
    keyCode: key.charCodeAt(0),
  });

describe('ShortcutsSheet', () => {
  afterEach(() => {
    resetKeys();
    registerAppCommands([]);
    vi.unstubAllGlobals();
  });

  it('lists the shortcuts by group', () => {
    render(<ShortcutsSheet onClose={vi.fn()} />);
    const dialog = screen.getByRole('dialog', { name: 'Keyboard Shortcuts' });
    for (const group of ['Notebook', 'Command mode', 'Edit mode', 'App']) {
      expect(within(dialog).getByRole('heading', { name: group })).toBeInTheDocument();
    }
    const row = screen.getByText('Select cell above').closest('.shortcut-row') as HTMLElement;
    // Two bindings, each its own key cap.
    expect(row.querySelectorAll('kbd')).toHaveLength(2);
    expect(row.querySelectorAll('kbd')[1]).toHaveTextContent('K');
    expect(screen.getByText('Delete cells').nextSibling).toHaveTextContent('D D');
    expect(
      (screen.getByText('Toggle Sidebar').nextSibling as HTMLElement).querySelector('kbd'),
    ).toHaveTextContent(/^(⌃⌥S|Ctrl\+Alt\+S)$/);
  });

  it('leaves the browser’s sidebar and inspector rows out in the Mac and iPad apps (#1166)', () => {
    // The URL Settings › Shortcuts loads: `view=shortcuts`, `chrome=native`;
    // the Mac and iPad register an `appCommand` handler.
    history.replaceState(null, '', '/?view=shortcuts&chrome=native');
    vi.stubGlobal('webkit', { messageHandlers: { appCommand: { postMessage: vi.fn() } } });
    try {
      render(<ShortcutsSheet embedded onClose={vi.fn()} />);
      expect(screen.queryByText('Toggle Sidebar')).not.toBeInTheDocument();
      expect(screen.queryByText('Toggle Inspector')).not.toBeInTheDocument();
      // The Mac lists its own Settings…, and the other apps' palettes keep the page's (#1169).
      expect(screen.queryByText('Settings…')).not.toBeInTheDocument();
      expect(screen.queryByText('Search Files…')).not.toBeInTheDocument();
      expect(screen.getByText('Close Notebook')).toBeInTheDocument();
      expect(screen.getByText('Connect to a Server…')).toBeInTheDocument();
      // The rest of the App group stays.
      expect(screen.getByText('Command palette')).toBeInTheDocument();
    } finally {
      vi.unstubAllGlobals();
      history.replaceState(null, '', '/');
    }
  });

  it('lists Toggle Inspector but not Toggle Sidebar on the iPhone (#1183)', async () => {
    // Native chrome and no `appCommand` handler: the page binds the inspector.
    history.replaceState(null, '', '/?view=shortcuts&chrome=native');
    try {
      render(<ShortcutsSheet embedded onClose={vi.fn()} />);
      expect(screen.queryByText('Toggle Sidebar')).not.toBeInTheDocument();
      const row = screen.getByText('Toggle Inspector').closest('.shortcut-row') as HTMLElement;
      expect(row.querySelector('kbd')).toHaveTextContent(/^(⌃⌥0|Ctrl\+Alt\+0)$/);
      // It can be rebound, and the key is checked for clashes as in a browser.
      await userEvent.click(
        screen.getByRole('button', { name: 'Add a shortcut to Toggle Inspector' }),
      );
      fireEvent.keyDown(window, { key: 's', code: 'KeyS', keyCode: 83, ctrlKey: true });
      expect(screen.getByRole('alert')).toHaveTextContent(/is already Save\./);
      expect(keysFor('toggle-inspector')).toEqual([['Ctrl Alt 0']]);
    } finally {
      history.replaceState(null, '', '/');
    }
  });

  it('lists both in a browser (#1183)', () => {
    render(<ShortcutsSheet embedded onClose={vi.fn()} />);
    expect(screen.getByText('Toggle Sidebar')).toBeInTheDocument();
    expect(screen.getByText('Toggle Inspector')).toBeInTheDocument();
  });

  it('fills the page with no title or Done when embedded in the app’s Settings (#332)', () => {
    const onClose = vi.fn();
    render(<ShortcutsSheet embedded onClose={onClose} />);
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Done' })).not.toBeInTheDocument();
    expect(screen.getByRole('heading', { name: 'Command mode' })).toBeInTheDocument();
    fireEvent.keyDown(window, { key: 'Escape' });
    expect(onClose).not.toHaveBeenCalled();
  });

  it('says how to reach command mode', () => {
    render(<ShortcutsSheet onClose={vi.fn()} />);
    expect(screen.getByText(/press Esc/)).toBeInTheDocument();
    expect(screen.getByText('Leave the cell (command mode)').nextSibling).toHaveTextContent('Esc');
  });

  it('closes with Done and with Escape', async () => {
    const onClose = vi.fn();
    render(<ShortcutsSheet onClose={onClose} />);
    expect(screen.getByRole('button', { name: 'Done' })).toHaveFocus();
    await userEvent.click(screen.getByRole('button', { name: 'Done' }));
    await userEvent.keyboard('{Escape}');
    expect(onClose).toHaveBeenCalledTimes(2);
  });

  it('adds a recorded keystroke, removes a binding, and resets', async () => {
    render(<ShortcutsSheet onClose={vi.fn()} />);
    await userEvent.click(
      screen.getByRole('button', { name: 'Add a shortcut to Insert cell below' }),
    );
    expect(screen.getByText('Type a shortcut…')).toBeInTheDocument();
    press('N');
    expect(keysFor('insert-below')).toEqual([['B'], ['N']]);

    await userEvent.click(screen.getByRole('button', { name: 'Remove B from Insert cell below' }));
    expect(keysFor('insert-below')).toEqual([['N']]);

    await userEvent.click(screen.getByRole('button', { name: 'Reset' }));
    expect(keysFor('insert-below')).toEqual([['B']]);
    expect(screen.queryByRole('button', { name: 'Reset All' })).not.toBeInTheDocument();
  });

  it('explains a keystroke it refuses, and Escape stops recording without closing', async () => {
    const onClose = vi.fn();
    render(<ShortcutsSheet onClose={onClose} />);
    await userEvent.click(
      screen.getByRole('button', { name: 'Add a shortcut to Insert cell below' }),
    );
    press('A');
    expect(screen.getByRole('alert')).toHaveTextContent('A is already Insert cell above.');
    expect(keysFor('insert-below')).toEqual([['B']]);

    await userEvent.click(screen.getByRole('button', { name: 'Add a shortcut to Run cell' }));
    await userEvent.keyboard('{Escape}');
    expect(screen.queryByText('Type a shortcut…')).not.toBeInTheDocument();
    expect(onClose).not.toHaveBeenCalled();
  });

  it('lists the palette’s other commands by group, with no key (#1169)', () => {
    render(<ShortcutsSheet onClose={vi.fn()} />);
    const dialog = screen.getByRole('dialog', { name: 'Keyboard Shortcuts' });
    for (const group of ['File', 'Cell', 'Kernel', 'View', 'Agent', 'App']) {
      expect(
        within(dialog).getByRole('heading', { name: `${group} commands` }),
      ).toBeInTheDocument();
    }
    // In a browser, Settings… is the page's own.
    expect(screen.getByText('Settings…')).toBeInTheDocument();
    expect(screen.getByText('Search Files…')).toBeInTheDocument();
    const row = screen.getByText('Run All Cells').closest('.shortcut-row') as HTMLElement;
    expect(row).toHaveTextContent('None');
    expect(
      within(screen.getByRole('heading', { name: 'File commands' }).parentElement!).getByText(
        'Export as Script',
      ),
    ).toBeInTheDocument();
    expect(keysFor('palette:run-all')).toEqual([]);
  });

  it('records a key on a palette row, refuses a bare letter, and Reset All clears it (#1169)', async () => {
    render(<ShortcutsSheet onClose={vi.fn()} />);
    await userEvent.click(screen.getByRole('button', { name: 'Add a shortcut to Run All Cells' }));
    press('Q');
    expect(screen.getByRole('alert')).toHaveTextContent(/Q types a character/);
    expect(keysFor('palette:run-all')).toEqual([]);

    await userEvent.click(screen.getByRole('button', { name: 'Add a shortcut to Run All Cells' }));
    fireEvent.keyDown(window, { key: 'q', code: 'KeyQ', keyCode: 81, altKey: true });
    expect(keysFor('palette:run-all')).toEqual([['Alt Q']]);

    await userEvent.click(screen.getByRole('button', { name: 'Reset All' }));
    expect(keysFor('palette:run-all')).toEqual([]);
    expect(screen.queryByRole('button', { name: 'Reset All' })).not.toBeInTheDocument();
  });

  describe('the app’s own commands (#1169)', () => {
    const app = (id: string, label: string, keystroke = '', extra: Partial<AppCommand> = {}) =>
      ({
        id,
        label,
        group: 'View',
        keys: '',
        enabled: true,
        keystroke,
        rebindable: true,
        ...extra,
      }) satisfies AppCommand;
    const ctrl = (key: string, extra: KeyboardEventInit = {}) =>
      fireEvent.keyDown(window, {
        key: key.toLowerCase(),
        code: `Key${key}`,
        keyCode: key.charCodeAt(0),
        ctrlKey: true,
        ...extra,
      });
    let post: ReturnType<typeof vi.fn>;
    const inApp = () => {
      post = vi.fn();
      vi.stubGlobal('webkit', { messageHandlers: { appCommand: { postMessage: post } } });
    };

    it('lists them only when the app sent some, and not the system’s items', () => {
      render(<ShortcutsSheet embedded onClose={vi.fn()} />);
      expect(screen.queryByText('View commands (app)')).not.toBeInTheDocument();
      expect(screen.queryByText('Enter Zen Mode')).not.toBeInTheDocument();
      act(() =>
        registerAppCommands([
          app('toggle-zen', 'Enter Zen Mode', 'Accel Ctrl Z'),
          app('toggle-sidebar', 'Show Sidebar', 'Accel Ctrl S', { rebindable: false }),
          app('menu:merge-all-windows', 'Merge All Windows', '', { group: 'Window' }),
        ]),
      );
      expect(screen.getByRole('heading', { name: 'View commands (app)' })).toBeInTheDocument();
      expect(screen.getByRole('heading', { name: 'Window commands (app)' })).toBeInTheDocument();
      const row = screen.getByText('Enter Zen Mode').closest('.shortcut-row') as HTMLElement;
      expect(row.querySelectorAll('kbd')).toHaveLength(1);
      expect(screen.queryByText('Show Sidebar')).not.toBeInTheDocument();
      expect(keysFor('app:toggle-zen')).toEqual([['Accel Ctrl Z']]);
    });

    it('sends a recorded key, one key per command, and Reset sends null', async () => {
      inApp();
      render(<ShortcutsSheet embedded onClose={vi.fn()} />);
      act(() => registerAppCommands([app('toggle-zen', 'Enter Zen Mode', 'Accel Ctrl Z')]));
      // Once after the list arrives, with the app's own key.
      expect(post).toHaveBeenLastCalledWith({
        id: 'app-command-keys',
        keys: { 'toggle-zen': null },
      });
      // It has a key: remove it to choose another.
      expect(
        screen.queryByRole('button', { name: 'Add a shortcut to Enter Zen Mode' }),
      ).not.toBeInTheDocument();
      await userEvent.click(
        screen.getByRole('button', { name: /^Remove .* from Enter Zen Mode$/ }),
      );
      expect(post).toHaveBeenLastCalledWith({ id: 'app-command-keys', keys: { 'toggle-zen': '' } });

      await userEvent.click(
        screen.getByRole('button', { name: 'Add a shortcut to Enter Zen Mode' }),
      );
      ctrl('K', { shiftKey: true });
      expect(keysFor('app:toggle-zen')).toEqual([['Ctrl Shift K']]);
      expect(post).toHaveBeenLastCalledWith({
        id: 'app-command-keys',
        keys: { 'toggle-zen': 'Ctrl Shift K' },
      });

      await userEvent.click(screen.getByRole('button', { name: 'Reset' }));
      expect(keysFor('app:toggle-zen')).toEqual([['Accel Ctrl Z']]);
      expect(post).toHaveBeenLastCalledWith({
        id: 'app-command-keys',
        keys: { 'toggle-zen': null },
      });
    });

    it('holds Keyboard Shortcuts to one key once the iPad menu owns it (#1345)', () => {
      inApp();
      render(<ShortcutsSheet embedded onClose={vi.fn()} />);
      const addName = 'Add a shortcut to Keyboard Shortcuts';
      // In a browser or the Mac the row takes more keys.
      expect(screen.getByRole('button', { name: addName })).toBeInTheDocument();
      act(() =>
        registerAppCommands([
          app('menu:keyboard-shortcuts', 'Keyboard Shortcuts', 'Accel Alt /', { group: 'Help' }),
        ]),
      );
      // It has its default key, so a menu item's one key leaves no +.
      expect(keysFor('palette:show-shortcuts')).toEqual([['Accel Alt /']]);
      expect(screen.queryByRole('button', { name: addName })).not.toBeInTheDocument();
      expect(screen.getAllByText('Keyboard Shortcuts')).toHaveLength(1);
    });

    it('refuses a key the app’s fixed menu key has, and the other way round', async () => {
      inApp();
      render(<ShortcutsSheet embedded onClose={vi.fn()} />);
      act(() =>
        registerAppCommands([
          app('toggle-zen', 'Enter Zen Mode', 'Ctrl Alt Z'),
          app('toggle-sidebar', 'Show Sidebar', 'Ctrl Alt X', { rebindable: false }),
        ]),
      );
      // A page row onto the app's fixed key (the system's item is taken too).
      await userEvent.click(
        screen.getByRole('button', { name: 'Add a shortcut to Run All Cells' }),
      );
      ctrl('Z', { altKey: true });
      expect(screen.getByRole('alert')).toHaveTextContent('is already Enter Zen Mode.');
      expect(keysFor('palette:run-all')).toEqual([]);
      await userEvent.click(
        screen.getByRole('button', { name: 'Add a shortcut to Run All Cells' }),
      );
      ctrl('X', { altKey: true });
      expect(screen.getByRole('alert')).toHaveTextContent('is already Show Sidebar.');

      // An app row onto a page row's key.
      await userEvent.click(
        screen.getByRole('button', { name: 'Add a shortcut to Run All Cells' }),
      );
      ctrl('J', { altKey: true });
      expect(keysFor('palette:run-all')).toEqual([['Ctrl Alt J']]);
      await userEvent.click(
        screen.getByRole('button', { name: /^Remove .* from Enter Zen Mode$/ }),
      );
      await userEvent.click(
        screen.getByRole('button', { name: 'Add a shortcut to Enter Zen Mode' }),
      );
      ctrl('J', { altKey: true });
      expect(screen.getByRole('alert')).toHaveTextContent('is already Run All Cells.');
      expect(keysFor('app:toggle-zen')).toEqual([]);
    });

    it('refuses a bare letter and a function key', async () => {
      inApp();
      render(<ShortcutsSheet embedded onClose={vi.fn()} />);
      act(() => registerAppCommands([app('toggle-zen', 'Enter Zen Mode')]));
      await userEvent.click(
        screen.getByRole('button', { name: 'Add a shortcut to Enter Zen Mode' }),
      );
      press('Q');
      expect(screen.getByRole('alert')).toHaveTextContent(/Q types a character/);
      await userEvent.click(
        screen.getByRole('button', { name: 'Add a shortcut to Enter Zen Mode' }),
      );
      fireEvent.keyDown(window, { key: 'F5', code: 'F5', keyCode: 116, ctrlKey: true });
      expect(screen.getByRole('alert')).toHaveTextContent(/can't be a menu key/);
      expect(keysFor('app:toggle-zen')).toEqual([]);
    });
  });
});
