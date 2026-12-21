import { beforeEach, describe, expect, it } from 'vitest';
import { type PaletteContext, filterEntries, paletteEntries } from './palette';
import { PALETTE_COMMANDS, paletteRowId } from './palette-commands';
import { SHORTCUTS, formatKeys, keysFor, resetKeys, setKeys } from './shortcuts';

const CONTEXT: PaletteContext = {
  path: 'moons/Io.ipynb',
  folder: 'moons',
  kernels: [
    { name: 'python3', displayName: 'Python 3' },
    { name: 'cdp', displayName: 'TypeScript' },
  ],
  kernel: 'python3',
  recents: ['moons/Io.ipynb', 'Europa.ipynb'],
  trusted: true,
  connected: true,
};

beforeEach(() => {
  localStorage.clear();
  resetKeys();
});

const find = (label: string, context = CONTEXT) =>
  paletteEntries(context).find(e => e.label === label);

describe('paletteEntries', () => {
  it('lists the app’s commands, the notebook’s, kernels and recents', () => {
    const labels = paletteEntries(CONTEXT).map(e => e.label);
    expect(labels).toEqual(
      expect.arrayContaining([
        'New Notebook',
        'Save',
        'Rename Notebook…',
        'Run All Cells',
        'Clear All Outputs',
        'Restart Kernel',
        'Change Kernel to TypeScript',
        'Move cells up',
        'Change to Markdown',
        'Find',
        'Open Europa',
        'Keyboard Shortcuts',
        'Show or Hide Type Errors',
        'Show or Hide Live Markdown Preview',
        'Wrap Code',
      ]),
    );
    // Only in a cell editor, or the palette itself.
    expect(labels).not.toContain('Complete');
    expect(labels).not.toContain('Command palette');
    // The open notebook isn't offered again.
    expect(labels).not.toContain('Open Io');
  });

  it('lists the page commands menus and buttons already run (#1168)', () => {
    const firstKeys = (id: string) => (keysFor(id)[0] ? formatKeys(keysFor(id)[0]!) : '');
    const ctx: PaletteContext = {
      ...CONTEXT,
      hasSession: true,
      otherSessions: 2,
      agentAvailable: true,
      agentRunning: true,
    };
    const expected: [string, string, string, string?][] = [
      ['Restart Kernel and Run All Cells', 'restart-run-all', 'Kernel'],
      ['Shut Down Kernel', 'shutdown-kernel', 'Kernel'],
      ['Shut Down Other Kernels', 'shutdown-others', 'Kernel'],
      ['Close Notebook', 'close-notebook', 'File'],
      ['Refresh Kernel List', 'refresh-kernels', 'Kernel'],
      ['Clear Recent Notebooks', 'clear-recents', 'File'],
      ['Stop Agent', 'agent-stop', 'Agent'],
      ['New Agent Conversation', 'agent-reset', 'Agent'],
      ['Go to Cell…', 'go-to-cell-number', 'Cell'],
      ['Search Files…', 'search-files', 'File'],
    ];
    for (const [label, id, group] of expected) {
      const entry = find(label, ctx);
      expect(entry, label).toMatchObject({ id, group, keys: firstKeys(id) });
      expect(entry!.disabled, label).toBeFalsy();
      // Listed once, whatever the shortcuts table holds.
      expect(paletteEntries(ctx).filter(e => e.id === id && e.arg === entry!.arg)).toHaveLength(1);
    }
    expect(find('Shut Down Kernel', ctx)!.arg).toBe('moons/Io.ipynb');
    expect(find('Go to Cell…', ctx)!.prompt).toBe('Cell number');
  });

  it('disables the new page commands where their menu items are (#1168)', () => {
    const ctx: PaletteContext = {
      ...CONTEXT,
      hasSession: true,
      otherSessions: 1,
      agentAvailable: true,
      agentRunning: true,
    };
    const off = (label: string, c: PaletteContext) => find(label, c)?.disabled === true;
    // No notebook.
    const none = { ...ctx, path: undefined };
    for (const l of [
      'Restart Kernel and Run All Cells',
      'Shut Down Kernel',
      'Close Notebook',
      'Go to Cell…',
    ])
      expect(off(l, none), l).toBe(true);
    expect(off('Shut Down Other Kernels', none)).toBe(false);
    expect(off('Refresh Kernel List', none)).toBe(false);
    // Read-only: only what edits is off.
    const ro = { ...ctx, readOnly: true };
    expect(off('Restart Kernel and Run All Cells', ro)).toBe(true);
    expect(off('Go to Cell…', ro)).toBe(false);
    expect(off('Shut Down Kernel', ro)).toBe(false);
    // The journal hides the cells.
    const journal = { ...ctx, journal: true };
    expect(off('Restart Kernel and Run All Cells', journal)).toBe(true);
    expect(off('Go to Cell…', journal)).toBe(true);
    expect(off('Close Notebook', journal)).toBe(false);
    // No connection.
    expect(off('Refresh Kernel List', { ...ctx, connected: false })).toBe(true);
    expect(off('Search Files…', { ...ctx, connected: false })).toBe(true);
    expect(off('Search Files…', none)).toBe(false);
    // No session, no other sessions.
    expect(off('Shut Down Kernel', { ...ctx, hasSession: false })).toBe(true);
    expect(off('Shut Down Other Kernels', { ...ctx, otherSessions: 0 })).toBe(true);
    expect(off('Shut Down Other Kernels', { ...ctx, otherSessions: undefined })).toBe(true);
    // The agent: off in Settings, or idle.
    expect(off('Stop Agent', { ...ctx, agentRunning: false })).toBe(true);
    expect(off('Stop Agent', { ...ctx, agentAvailable: false })).toBe(true);
    expect(off('New Agent Conversation', { ...ctx, agentAvailable: false })).toBe(true);
    expect(off('New Agent Conversation', { ...ctx, agentRunning: false })).toBe(false);
  });

  it('leaves Search Files… to the apps, which draw their own sidebar (#1168)', () => {
    expect(find('Search Files…', { ...CONTEXT, native: true })).toBeUndefined();
  });

  it('lists Clear Recent Notebooks only with recents (#1168)', () => {
    expect(find('Clear Recent Notebooks')).toMatchObject({ id: 'clear-recents', group: 'File' });
    expect(find('Clear Recent Notebooks', { ...CONTEXT, recents: [] })).toBeUndefined();
  });

  it('offers Wrap Code as the page command that runs it (#813)', () => {
    expect(find('Wrap Code')).toMatchObject({ id: 'toggle-wrap-code', group: 'View' });
    expect(find('Wrap Code')!.disabled).toBeFalsy();
  });

  it('offers the type errors switch as the page command that runs it (#669)', () => {
    expect(find('Show or Hide Type Errors')).toMatchObject({
      id: 'toggle-type-errors',
      group: 'View',
    });
    expect(find('Show or Hide Type Errors')!.disabled).toBeFalsy();
  });

  it('offers Show or Hide Agent as a View command enabled when a notebook is open (#123)', () => {
    expect(find('Show or Hide Agent')).toMatchObject({
      id: 'toggle-agent',
      group: 'View',
    });
    expect(find('Show or Hide Agent')!.disabled).toBeFalsy();
    expect(find('Show or Hide Agent', { ...CONTEXT, path: undefined })?.disabled).toBe(true);
  });

  it('offers the page’s sidebar and inspector with the state in their labels (#1166)', () => {
    const firstKeys = (id: string) => formatKeys(keysFor(id)[0]!);
    expect(find('Show Sidebar')).toMatchObject({
      id: 'toggle-sidebar',
      group: 'View',
      keys: firstKeys('toggle-sidebar'),
    });
    expect(find('Show Inspector')).toMatchObject({
      id: 'toggle-inspector',
      group: 'View',
      keys: firstKeys('toggle-inspector'),
    });
    expect(find('Hide Sidebar', { ...CONTEXT, sidebarOpen: true })?.id).toBe('toggle-sidebar');
    expect(find('Hide Inspector', { ...CONTEXT, inspectorOpen: true })?.id).toBe(
      'toggle-inspector',
    );
    expect(find('Show Sidebar')!.disabled).toBeFalsy();
  });

  it('lists the app’s own commands in place of the page’s, as app: entries (#1166)', () => {
    const appCommands = [
      {
        id: 'toggle-sidebar',
        label: 'Hide Sidebar',
        group: 'View',
        keys: '⌃⌘S',
        enabled: true,
      },
      {
        id: 'toggle-inspector',
        label: 'Show Inspector',
        group: 'View',
        keys: '⌃⌘0',
        enabled: false,
      },
    ];
    // A Mac or iPad: it draws its own sidebar and inspector, and its own commands.
    const native = { ...CONTEXT, native: true, appCommandsAvailable: true, appCommands };
    const entries = paletteEntries(native);
    expect(entries.find(e => e.id === 'app:toggle-sidebar')).toMatchObject({
      label: 'Hide Sidebar',
      group: 'View',
      keys: '⌃⌘S',
    });
    expect(entries.find(e => e.id === 'app:toggle-inspector')).toMatchObject({
      disabled: true,
    });
    // The page's own would toggle what the app doesn't draw.
    expect(entries.map(e => e.id)).not.toContain('toggle-sidebar');
    expect(entries.map(e => e.id)).not.toContain('toggle-inspector');
    expect(entries.find(e => e.id === 'app:toggle-inspector')!.disabled).toBe(true);
  });

  it('lists the iPad’s Keyboard Shortcuts menu item once, as the page’s own row (#1345)', () => {
    const ipad = paletteEntries({
      ...CONTEXT,
      native: true,
      appCommandsAvailable: true,
      appCommands: [
        {
          id: 'menu:keyboard-shortcuts',
          label: 'Keyboard Shortcuts',
          group: 'Help',
          keys: '⌥⌘/',
          enabled: true,
        },
      ],
    });
    expect(ipad.filter(e => e.label === 'Keyboard Shortcuts').map(e => e.id)).toEqual([
      'show-shortcuts',
    ]);
  });

  it('replaces the page’s Settings… with the Mac app’s own, and keeps it elsewhere (#1167)', () => {
    const settings = {
      id: 'menu:settings',
      label: 'Settings…',
      group: 'App',
      keys: '⌘,',
      enabled: true,
    };
    const mac = paletteEntries({
      ...CONTEXT,
      native: true,
      appCommandsAvailable: true,
      appCommands: [settings],
    });
    expect(mac.map(e => e.id)).toContain('app:menu:settings');
    expect(mac.map(e => e.id)).not.toContain('show-settings');
    // A browser, and an app that sends no Settings… (the iPad and iPhone).
    expect(paletteEntries(CONTEXT).map(e => e.id)).toContain('show-settings');
    const ipad = paletteEntries({
      ...CONTEXT,
      native: true,
      appCommandsAvailable: true,
      appCommands: [],
    });
    expect(ipad.map(e => e.id)).toContain('show-settings');
  });

  it('offers go to definition and rename symbol as page commands, the second asking for the name (#676)', () => {
    expect(find('Go to Definition')).toMatchObject({
      id: 'go-to-definition',
      group: 'Cell',
      keys: 'F12',
    });
    expect(find('Rename Symbol…')).toMatchObject({
      id: 'rename-symbol',
      group: 'Cell',
      keys: 'F2',
      prompt: 'New name',
    });
    expect(find('Go to Definition')!.disabled).toBeFalsy();
    const none = { ...CONTEXT, path: undefined, kernel: undefined };
    expect(find('Go to Definition', none)?.disabled).toBe(true);
    expect(find('Rename Symbol…', none)?.disabled).toBe(true);
  });

  it('shows the keys the shortcuts table has for go to definition and rename symbol', () => {
    try {
      setKeys('go-to-definition', [['Accel Shift D']]);
      setKeys('rename-symbol', [['Accel Shift R']]);
      expect(find('Go to Definition')!.keys).not.toBe('F12');
      expect(find('Go to Definition')!.keys).toMatch(/D$/);
      expect(find('Rename Symbol…')!.keys).not.toBe('F2');
      expect(find('Rename Symbol…')!.keys).toMatch(/R$/);
    } finally {
      resetKeys();
    }
    expect(find('Go to Definition')!.keys).toBe('F12');
    expect(find('Rename Symbol…')!.keys).toBe('F2');
  });

  it('offers the live Markdown preview switch as the page command that runs it (#672)', () => {
    expect(find('Show or Hide Live Markdown Preview')).toMatchObject({
      id: 'toggle-live-markdown',
      group: 'View',
    });
    expect(find('Show or Hide Live Markdown Preview')!.disabled).toBeFalsy();
  });

  it('offers the journal view as the page command that switches it, named for the view it goes to (#184)', () => {
    expect(find('View as Journal')).toMatchObject({ id: 'toggle-journal', group: 'View' });
    expect(find('View as Journal')!.disabled).toBeFalsy();
    expect(find('Open as Notebook', { ...CONTEXT, journal: true })).toMatchObject({
      id: 'toggle-journal',
    });
    expect(find('View as Journal', { ...CONTEXT, journal: true })).toBeUndefined();
    expect(find('View as Journal', { ...CONTEXT, path: undefined })?.disabled).toBe(true);
  });

  it('lists the commands that run or edit cells as disabled while the journal shows (#184)', () => {
    const journal = { ...CONTEXT, journal: true };
    for (const label of [
      'Run All Cells',
      'Clear All Outputs',
      'Insert Code Cell',
      'Insert Markdown Cell',
      'Expand Source',
      'Run cell',
      'Insert cell above',
      'Delete cells',
      'Change to Markdown',
      'Go to Definition',
      'Rename Symbol…',
    ]) {
      expect(find(label)?.disabled, `${label} in the notebook`).toBeFalsy();
      expect(find(label, journal)?.disabled, `${label} in the journal`).toBe(true);
    }
    // What doesn't touch the cells stays on.
    expect(find('Save', journal)!.disabled).toBeFalsy();
    expect(find('Restart Kernel', journal)!.disabled).toBeFalsy();
  });

  it('disables editing, running, saving, renaming and kernel changes while read-only (#839)', () => {
    const ro = { ...CONTEXT, readOnly: true, runParams: true };
    for (const label of [
      'Save',
      'Rename Notebook…',
      'Run All Cells',
      'Run with Parameters…',
      'Clear All Outputs',
      'Insert Code Cell',
      'Insert Markdown Cell',
      'Change Kernel to TypeScript',
      'Run cell',
      'Insert cell above',
      'Delete cells',
      'Change to Markdown',
      'Rename Symbol…',
    ]) {
      expect(find(label, ro)?.disabled, `${label} while read-only`).toBe(true);
    }
    // Navigation, find, view toggles and download stay enabled.
    for (const label of [
      'Find',
      'Download Notebook',
      'View as Journal',
      'Go to Definition',
      'Expand Source',
    ]) {
      expect(find(label, ro)?.disabled, `${label} while read-only`).toBeFalsy();
    }
  });

  it('gives each its key and its argument', () => {
    expect(find('Save')).toMatchObject({ id: 'save', keys: expect.stringMatching(/S$/) });
    expect(find('Move cells up')).toMatchObject({ id: 'move-up', group: 'Command mode' });
    expect(find('Change Kernel to TypeScript')).toMatchObject({ id: 'change-kernel', arg: 'cdp' });
    expect(find('New Notebook')).toMatchObject({ id: 'new-notebook', arg: 'moons' });
    expect(find('New DuckDB Console')).toMatchObject({
      id: 'new-duckdb-console',
      arg: 'moons',
      group: 'File',
      disabled: false,
    });
    expect(find('Open Europa')).toMatchObject({ id: 'open', arg: 'Europa.ipynb', keys: '' });
    expect(find('Rename Notebook…')).toMatchObject({ prompt: 'New name', initial: 'Io' });
  });

  it('lists recent consoles by name and folder, and clears them (#735)', () => {
    const consoles = [
      { id: 'a', name: 'Orbits', folder: 'moons' },
      { id: 'b', name: 'Console 2', folder: '' },
    ];
    const withConsoles = { ...CONTEXT, consoles };
    expect(find('Open Recent Console: Orbits', withConsoles)).toMatchObject({
      id: 'open-console',
      arg: 'a',
      group: 'Console · moons',
      disabled: false,
    });
    expect(find('Open Recent Console: Console 2', withConsoles)).toMatchObject({
      arg: 'b',
      group: 'Console · /',
    });
    expect(find('Clear Recent Consoles', withConsoles)).toMatchObject({
      id: 'clear-recent-consoles',
    });
    // Typing the console's name or folder finds it.
    expect(
      filterEntries(paletteEntries(withConsoles), 'orbits')
        .map(e => e.label)
        .includes('Open Recent Console: Orbits'),
    ).toBe(true);
    // None, none listed; and not without a connection.
    expect(find('Clear Recent Consoles')).toBeUndefined();
    expect(
      find('Open Recent Console: Orbits', { ...withConsoles, connected: false })?.disabled,
    ).toBe(true);
  });

  it('disables the DuckDB console without a connection', () => {
    expect(find('New DuckDB Console', { ...CONTEXT, connected: false })?.disabled).toBe(true);
  });

  it('disables what can’t run now', () => {
    expect(find('Change Kernel to Python 3')?.disabled).toBe(true);
    expect(find('Trust Notebook')?.disabled).toBe(true);
    expect(find('Trust Notebook', { ...CONTEXT, trusted: false })?.disabled).toBe(false);
    const none = { ...CONTEXT, path: undefined, kernel: undefined };
    expect(find('Save', none)?.disabled).toBe(true);
    expect(find('Move cells up', none)?.disabled).toBe(true);
    expect(find('New Notebook', none)?.disabled).toBe(false);
    expect(find('Open Io', none)).toBeDefined();
    expect(find('New Notebook', { ...none, connected: false })?.disabled).toBe(true);
    expect(find('New Notebook', { ...none, canCreate: false })?.disabled).toBe(true);
    expect(find('Open Example Notebooks', { ...none, canCreate: false })?.disabled).toBe(false);
  });
});

describe('filterEntries', () => {
  const entries = paletteEntries(CONTEXT);
  const labels = (query: string) => filterEntries(entries, query).map(e => e.label);

  it('keeps everything for an empty query', () => {
    expect(filterEntries(entries, '  ')).toBe(entries);
  });

  it('puts a label that starts with the query first', () => {
    expect(labels('restart')[0]).toBe('Restart Kernel');
    expect(labels('run all')[0]).toBe('Run All Cells');
  });

  it('matches every word, at word starts or inside, and the group', () => {
    expect(labels('ker type')).toEqual(['Change Kernel to TypeScript']);
    expect(labels('kernel')).toContain('Interrupt Kernel');
    // "recent" is a group.
    expect(labels('recent')).toEqual(['Clear Recent Notebooks', 'Open Europa']);
    expect(labels('arkdow')).toEqual(expect.arrayContaining(['Change to Markdown']));
    expect(labels('zzz')).toEqual([]);
  });

  it('offers the exports only where the server makes them', () => {
    expect(find('Export as Markdown')?.disabled).toBe(true);
    const entry = find('Export as Script', { ...CONTEXT, publish: true });
    expect(entry?.disabled).toBe(false);
    expect(entry?.arg).toBe('script');
  });

  it('offers Run with Parameters only on a server that runs notebooks', () => {
    expect(find('Run with Parameters…')?.disabled).toBe(true);
    expect(find('Run with Parameters…', { ...CONTEXT, runParams: true })?.disabled).toBe(false);
  });
});

describe('keys for the palette’s commands (#1169)', () => {
  // Rows that name an item (a recent notebook or console, a kernel), not a command.
  const PER_ITEM = new Set(['open', 'open-console', 'change-kernel']);

  it('has a Settings row for every fixed command, or says why not', () => {
    const full: PaletteContext = {
      ...CONTEXT,
      consoles: [{ id: 'c1', name: 'Scratch', folder: '' }],
      appCommands: [
        { id: 'menu:settings', label: 'Settings…', group: 'App', keys: '', enabled: true },
      ],
      publish: true,
      runParams: true,
      hostGrants: true,
    };
    const inTable = new Set(PALETTE_COMMANDS.map(c => c.id));
    const inShortcuts = new Set(SHORTCUTS.map(s => s.id));
    const missing = paletteEntries(full)
      .filter(e => !e.id.startsWith('app:'))
      .filter(e => !inTable.has(e.id) && !inShortcuts.has(e.id) && !PER_ITEM.has(e.id))
      .map(e => e.id);
    expect(missing).toEqual([]);
    // The Mac lists its own Settings…; without it the page's row is there.
    const noApp = paletteEntries({ ...full, appCommands: [] }).map(e => e.id);
    expect(noApp).toContain('show-settings');
  });

  it('takes the label and group of a fixed row from the table', () => {
    const entries = paletteEntries({
      ...CONTEXT,
      publish: true,
      consoles: [{ id: 'c1', name: 'Scratch', folder: '' }],
    });
    for (const c of PALETTE_COMMANDS) {
      const entry = entries.find(e => e.id === c.id && (c.arg === undefined || e.arg === c.arg));
      expect(entry, paletteRowId(c)).toBeDefined();
      expect(entry!.group, paletteRowId(c)).toBe(c.group);
      // The journal's label follows its state; the table's is the neutral one.
      if (c.id !== 'toggle-journal') expect(entry!.label, paletteRowId(c)).toBe(c.label);
    }
    expect(find('View as Journal')).toMatchObject({ id: 'toggle-journal', group: 'View' });
    expect(find('Open as Notebook', { ...CONTEXT, journal: true })).toMatchObject({
      id: 'toggle-journal',
    });
  });

  it('shows the key the person gave a row', () => {
    expect(find('Run All Cells')!.keys).toBe('');
    setKeys('palette:run-all', [['Accel Shift R']]);
    setKeys('palette:export:script', [['Alt F5']]);
    expect(find('Run All Cells')!.keys).toBe(formatKeys(['Accel Shift R']));
    // One export row's key isn't the other's.
    expect(find('Export as Script')!.keys).toBe(formatKeys(['Alt F5']));
    expect(find('Export as Markdown')!.keys).toBe('');
  });
});
