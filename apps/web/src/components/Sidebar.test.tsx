import { act, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ServerConnection, type Session } from '@jupyterlab/services';
import { Stream } from '@lumino/signaling';
import { MOUNTS_EVENT_SCHEMA, type Mount } from '../lib/mounts';
import { entry, fakeBackend, fakeServices } from '../test/fakes';
import { Sidebar } from './Sidebar';
import { resetReferenceIndexForTests } from '../lib/reference-index';

const TREE = {
  '': [
    { name: 'Saturn.ipynb', type: 'notebook' as const },
    { name: 'notes.txt', type: 'file' as const },
    { name: 'moons', type: 'directory' as const },
    { name: '.hidden.ipynb', type: 'notebook' as const },
    { name: 'Jupiter.ipynb', type: 'notebook' as const },
    { name: 'archive', type: 'directory' as const },
  ],
  moons: [{ name: 'Io.ipynb', type: 'notebook' as const }],
  'moons/empty': [],
};

function renderSidebar(props: Partial<Parameters<typeof Sidebar>[0]> = {}, tree = TREE) {
  const fake = fakeServices(structuredClone(tree));
  const handlers = { onOpen: vi.fn(), onNew: vi.fn(), onConnect: vi.fn() };
  const utils = render(
    <Sidebar backend={fakeBackend(fake.services)} connecting={false} {...handlers} {...props} />,
  );
  return { ...utils, ...handlers, fake };
}

const names = () =>
  [...document.querySelectorAll('.source-list:first-of-type .item-name')].map(n => n.textContent);

// Recents are kept in local storage (#215).
beforeEach(() => localStorage.clear());

describe('Sidebar', () => {
  it('lists folders first, then files by name, without hidden files or .ipynb', async () => {
    renderSidebar();
    expect(await screen.findByText('Saturn')).toBeInTheDocument();
    const listed = names();
    expect(listed.slice(0, 2)).toEqual(['archive', 'moons']);
    expect(listed.filter(n => n !== 'notes.txt').slice(2)).toEqual(['Jupiter', 'Saturn']);
    // Notebooks and plain files compare equal to each other (the comparator
    // returns 0), so their relative order is the server's; not pinned here.
    expect(listed).toContain('notes.txt');
    expect(listed).toHaveLength(5);
    // Without an editor, only notebooks and folders can be opened.
    expect(screen.getByText('notes.txt').closest('button')).toBeDisabled();
    expect(screen.getByText('Jupiter').closest('button')).toBeEnabled();
  });

  it('opens a notebook and marks the open one', async () => {
    const { onOpen } = renderSidebar({ openPath: 'Jupiter.ipynb' });
    // In the folder list: Recents lists the open notebook too.
    const files = await screen.findByRole('list', { name: 'Files' });
    const jupiter = (await within(files).findByText('Jupiter')).closest('button')!;
    expect(jupiter).toHaveClass('selected');
    expect(within(files).getByText('Saturn').closest('button')).not.toHaveClass('selected');

    await userEvent.click(screen.getByText('Saturn'));
    expect(onOpen).toHaveBeenCalledWith('Saturn.ipynb');
  });

  it('opens other files in the app’s editor when it has one', async () => {
    const onOpenFile = vi.fn();
    const { onOpen } = renderSidebar({ onOpenFile });
    const notes = (await screen.findByText('notes.txt')).closest('button')!;
    expect(notes).toBeEnabled();
    await userEvent.click(notes);
    expect(onOpenFile).toHaveBeenCalledWith('notes.txt');
    await userEvent.click(screen.getByText('Saturn'));
    expect(onOpen).toHaveBeenCalledWith('Saturn.ipynb');
    expect(onOpenFile).toHaveBeenCalledTimes(1);
  });

  it('opens data files in the page, through onOpen, with or without an editor (#671)', async () => {
    const onOpenFile = vi.fn();
    const tree = {
      ...TREE,
      '': [
        { name: 'moons.csv', type: 'file' as const },
        { name: 'a.parquet', type: 'file' as const },
      ],
    };
    const { onOpen } = renderSidebar({ onOpenFile }, tree);
    const csv = (await screen.findByText('moons.csv')).closest('button')!;
    expect(csv).toBeEnabled();
    await userEvent.click(csv);
    await userEvent.click(screen.getByText('a.parquet'));
    expect(onOpen.mock.calls).toEqual([['moons.csv'], ['a.parquet']]);
    expect(onOpenFile).not.toHaveBeenCalled();
  });

  it('walks into a folder and back out', async () => {
    const { fake, onNew, onOpen } = renderSidebar();
    await userEvent.click(await screen.findByText('moons'));
    expect(await screen.findByText('Io')).toBeInTheDocument();
    expect(fake.contents.get).toHaveBeenLastCalledWith('moons', { content: true });

    // New notebooks go into the folder shown.
    await userEvent.click(screen.getByTitle('New Notebook'));
    expect(onNew).toHaveBeenCalledWith('moons');
    await userEvent.click(screen.getByText('Io'));
    expect(onOpen).toHaveBeenCalledWith('moons/Io.ipynb');

    await userEvent.click(screen.getByRole('button', { name: 'moons' }));
    expect(await screen.findByText('Saturn')).toBeInTheDocument();
    expect(screen.getByText('Notebooks')).toBeInTheDocument();
  });

  it('starts a new notebook at the top level', async () => {
    const { onNew } = renderSidebar();
    await screen.findByText('Saturn');
    await userEvent.click(screen.getByTitle('New Notebook'));
    expect(onNew).toHaveBeenCalledWith('');
  });

  it('says when a folder is empty or cannot be read', async () => {
    renderSidebar({}, { '': [] } as never);
    expect(await screen.findByText('No files')).toBeInTheDocument();

    const fake = fakeServices({});
    render(
      <Sidebar
        backend={fakeBackend(fake.services)}
        connecting={false}
        onOpen={vi.fn()}
        onNew={vi.fn()}
        onConnect={vi.fn()}
      />,
    );
    expect(await screen.findByText(/No such directory/)).toBeInTheDocument();
  });

  it('refreshes when a file changes', async () => {
    const { fake } = renderSidebar();
    await screen.findByText('Saturn');
    fake.tree['']!.push({ name: 'Europa.ipynb', type: 'notebook' });
    await act(async () => {
      fake.contents.fileChanged.emit({
        type: 'new',
        oldValue: null,
        newValue: entry({ name: 'Europa.ipynb', type: 'notebook' }),
      });
    });
    expect(await screen.findByText('Europa')).toBeInTheDocument();
  });

  it('outlines the open notebook and goes to a heading (#212)', async () => {
    const onOutline = vi.fn();
    const outline = [
      { level: 2, text: 'Io', cell: 0 },
      { level: 3, text: 'Volcanoes', cell: 0 },
      { level: 2, text: 'Europa', cell: 4 },
    ];
    renderSidebar({ openPath: 'Jupiter.ipynb', outline, onOutline });
    const nav = await screen.findByRole('navigation', { name: 'Outline' });
    const items = within(nav).getAllByRole('button');
    expect(items.map(b => b.textContent)).toEqual(['Io', 'Volcanoes', 'Europa']);
    // Indented from the top level present (## here), not from #.
    expect(items[0]).toHaveStyle({ paddingLeft: '8px' });
    expect(items[1]).toHaveStyle({ paddingLeft: '20px' });
    await userEvent.click(items[2]);
    expect(onOutline).toHaveBeenCalledWith(outline[2]);
  });

  it('shows no Outline without headings', async () => {
    renderSidebar({ openPath: 'Jupiter.ipynb', outline: [], onOutline: vi.fn() });
    await screen.findByText('Saturn');
    expect(screen.queryByRole('navigation', { name: 'Outline' })).not.toBeInTheDocument();
  });

  it('lists running sessions and shuts one down', async () => {
    const { fake, onOpen } = renderSidebar();
    await screen.findByText('Saturn');
    expect(screen.queryByText('Running')).not.toBeInTheDocument();

    act(() =>
      fake.setRunning([
        {
          id: 's1',
          name: 'Io.ipynb',
          path: 'moons/Io.ipynb',
          type: 'notebook',
          kernel: { id: 'k1', name: 'python3' },
        } as Session.IModel,
      ]),
    );
    const item = screen.getByText('Running').parentElement!.nextElementSibling as HTMLElement;
    expect(within(item).getByText('Io')).toBeInTheDocument();
    expect(within(item).getByText('python3')).toBeInTheDocument();

    await userEvent.click(within(item).getByText('Io'));
    expect(onOpen).toHaveBeenCalledWith('moons/Io.ipynb');
    await userEvent.click(within(item).getByTitle('Shut Down'));
    expect(fake.sessions.shutdown).toHaveBeenCalledWith('s1');
  });

  it("shows a running kernel's memory from the server (#241)", async () => {
    const { fake } = renderSidebar();
    await screen.findByText('Saturn');
    const asked: string[] = [];
    (fake.services as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://server/',
        fetch: ((input: RequestInfo) => {
          asked.push(typeof input === 'string' ? input : input.url);
          return Promise.resolve(
            new Response(JSON.stringify({ content: { kernel_memory: 61865984 } })),
          );
        }) as typeof fetch,
      });
    act(() =>
      fake.setRunning([
        {
          id: 's1',
          name: 'Io.ipynb',
          path: 'moons/Io.ipynb',
          type: 'notebook',
          kernel: { id: 'k1', name: 'python3' },
        } as Session.IModel,
      ]),
    );
    expect(await screen.findByTitle('Kernel memory')).toHaveTextContent('59.0 MB');
    expect(asked[0]).toMatch(/^http:\/\/server\/api\/metrics\/v1\/kernel_usage\/get_usage\/k1/);
  });

  it('hides kernel memory and skips usage polling when capabilities report resourceUsage false (#706)', async () => {
    const asked: string[] = [];
    const fake = fakeServices(structuredClone(TREE));
    (fake.services as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://server/',
        fetch: ((input: RequestInfo) => {
          asked.push(typeof input === 'string' ? input : input.url);
          return Promise.resolve(new Response('', { status: 404 }));
        }) as typeof fetch,
      });
    render(
      <Sidebar
        backend={fakeBackend(fake.services)}
        capabilities={{
          serverKind: 'jupyter',
          roomsList: false,
          collaboration: false,
          resourceUsage: false,
        }}
        connecting={false}
        onOpen={vi.fn()}
        onNew={vi.fn()}
        onConnect={vi.fn()}
      />,
    );
    await screen.findByText('Saturn');
    expect(screen.getByText('Jupyter server')).toBeInTheDocument();
    act(() =>
      fake.setRunning([
        {
          id: 's1',
          name: 'Io.ipynb',
          path: 'moons/Io.ipynb',
          type: 'notebook',
          kernel: { id: 'k1', name: 'python3' },
        } as Session.IModel,
      ]),
    );
    expect(screen.getByText('Running')).toBeInTheDocument();
    expect(screen.queryByTitle('Kernel memory')).toBeNull();
    // Multi-root discovery (#1015) may issue a one-time GET /api/mounts,
    // but kernel-usage metrics polling must be skipped completely.
    expect(asked.filter(url => url.includes('/api/metrics/'))).toEqual([]);
  });

  it('shows the backend, and opens the connect sheet from it', async () => {
    const { onConnect, rerender, fake } = renderSidebar();
    await screen.findByText('Saturn');
    expect(screen.getByText('Ganymede')).toBeInTheDocument();
    expect(screen.getByText('local server')).toBeInTheDocument();
    await userEvent.click(screen.getByText('Ganymede'));
    expect(onConnect).toHaveBeenCalled();

    rerender(
      <Sidebar
        backend={fakeBackend(fake.services)}
        connecting
        onOpen={vi.fn()}
        onNew={vi.fn()}
        onConnect={onConnect}
      />,
    );
    expect(screen.getByText('Connecting…')).toBeInTheDocument();
    expect(screen.queryByText('local server')).not.toBeInTheDocument();
  });

  it('has nothing to list without a backend', () => {
    render(<Sidebar connecting={false} onOpen={vi.fn()} onNew={vi.fn()} onConnect={vi.fn()} />);
    expect(screen.getByText('Not connected')).toBeInTheDocument();
    expect(screen.getByTitle('New Notebook')).toBeDisabled();
    expect(screen.queryByText('No files')).not.toBeInTheDocument();
  });

  it('opens Settings when it can', async () => {
    const onSettings = vi.fn();
    renderSidebar({ onSettings });
    await userEvent.click(screen.getByRole('button', { name: 'Settings' }));
    expect(onSettings).toHaveBeenCalled();
  });

  it('has no Settings button without a handler', () => {
    renderSidebar();
    expect(screen.queryByRole('button', { name: 'Settings' })).not.toBeInTheDocument();
  });
});

describe('Sidebar file menu', () => {
  function actions() {
    return {
      rename: vi.fn(async () => true),
      duplicate: vi.fn(async () => {}),
      remove: vi.fn(async () => {}),
      newFolder: vi.fn(async (dir: string) => (dir ? `${dir}/Untitled Folder` : 'Untitled Folder')),
    };
  }
  const openMenu = async (name: string) => {
    await userEvent.click(await screen.findByRole('button', { name: `Actions for ${name}` }));
    return screen.getByRole('menu');
  };
  const item = (name: string) => screen.getByRole('menuitem', { name });

  it('has no menu without actions', async () => {
    renderSidebar();
    await screen.findByText('Saturn');
    expect(screen.queryByRole('button', { name: /^Actions for/ })).not.toBeInTheDocument();
  });

  it('renames in place: Enter renames, Escape cancels', async () => {
    const a = actions();
    renderSidebar({ actions: a });
    await openMenu('Saturn');
    await userEvent.click(item('Rename'));
    const field = screen.getByRole('textbox', { name: 'New name for Saturn' });
    expect(field).toHaveFocus();
    await userEvent.type(field, '{Escape}');
    expect(a.rename).not.toHaveBeenCalled();
    expect(screen.queryByRole('textbox')).not.toBeInTheDocument();

    await openMenu('Saturn');
    await userEvent.click(item('Rename'));
    await userEvent.clear(screen.getByRole('textbox'));
    await userEvent.type(screen.getByRole('textbox'), 'Titan{Enter}');
    expect(a.rename).toHaveBeenCalledOnce();
    expect(a.rename).toHaveBeenCalledWith(
      expect.objectContaining({ path: 'Saturn.ipynb' }),
      'Titan',
    );
  });

  it('duplicates files but not folders', async () => {
    const a = actions();
    renderSidebar({ actions: a });
    await openMenu('notes.txt');
    await userEvent.click(item('Duplicate'));
    expect(a.duplicate).toHaveBeenCalledWith(expect.objectContaining({ path: 'notes.txt' }));
    await openMenu('moons');
    expect(screen.queryByRole('menuitem', { name: 'Duplicate' })).not.toBeInTheDocument();
  });

  it('deletes only after confirmation', async () => {
    const a = actions();
    const confirm = vi.fn(() => false);
    vi.stubGlobal('confirm', confirm);
    renderSidebar({ actions: a });
    await openMenu('moons');
    await userEvent.click(item('Delete…'));
    expect(confirm).toHaveBeenCalledWith(expect.stringMatching(/^Delete the folder “moons”/));
    expect(a.remove).not.toHaveBeenCalled();
    confirm.mockReturnValue(true);
    await openMenu('Jupiter');
    await userEvent.click(item('Delete…'));
    expect(confirm).toHaveBeenLastCalledWith(expect.stringMatching(/^Delete “Jupiter”\?/));
    expect(a.remove).toHaveBeenCalledWith(expect.objectContaining({ path: 'Jupiter.ipynb' }));
  });

  it('makes a notebook or folder in a folder, and names the folder', async () => {
    const a = actions();
    const { onNew } = renderSidebar({ actions: a });
    await openMenu('moons');
    await userEvent.click(item('New Notebook in “moons”'));
    expect(onNew).toHaveBeenCalledWith('moons');
    await openMenu('Saturn');
    await userEvent.click(item('New Notebook'));
    expect(onNew).toHaveBeenLastCalledWith('');

    await openMenu('moons');
    await userEvent.click(item('New Folder in “moons”'));
    expect(a.newFolder).toHaveBeenCalledWith('moons');
    // Into the folder, to name the new one once it is listed.
    expect(await screen.findByRole('button', { name: /moons/ })).toBeInTheDocument();
  });

  it('opens on right-click and on a long press, which doesn’t open the item', async () => {
    const a = actions();
    const { onOpen } = renderSidebar({ actions: a });
    const saturn = (await screen.findByText('Saturn')).closest('button')!;
    await userEvent.pointer({ keys: '[MouseRight]', target: saturn });
    expect(screen.getByRole('menu', { name: 'Actions for Saturn.ipynb' })).toBeInTheDocument();
    await userEvent.keyboard('{Escape}');
    expect(screen.queryByRole('menu')).not.toBeInTheDocument();

    vi.useFakeTimers();
    try {
      act(() => {
        saturn.dispatchEvent(
          new PointerEvent('pointerdown', {
            bubbles: true,
            pointerType: 'touch',
          } as PointerEventInit),
        );
      });
      act(() => vi.advanceTimersByTime(600));
      expect(screen.getByRole('menu')).toBeInTheDocument();
      act(() => {
        saturn.dispatchEvent(new PointerEvent('pointerup', { bubbles: true }));
        saturn.click();
      });
      expect(onOpen).not.toHaveBeenCalled();
    } finally {
      vi.useRealTimers();
    }
  });

  it('lets a mouse click through after a long press whose click never came', async () => {
    const a = actions();
    const { onOpen } = renderSidebar({ actions: a });
    const saturn = (await screen.findByText('Saturn')).closest('button')!;
    vi.useFakeTimers();
    try {
      act(() => {
        saturn.dispatchEvent(
          new PointerEvent('pointerdown', {
            bubbles: true,
            pointerType: 'touch',
          } as PointerEventInit),
        );
      });
      act(() => vi.advanceTimersByTime(600));
      // The menu opened under the finger, which lifts there: no click on the row.
      act(() => saturn.dispatchEvent(new PointerEvent('pointerup', { bubbles: true })));
    } finally {
      vi.useRealTimers();
    }
    await userEvent.keyboard('{Escape}');
    // Then a trackpad click opens the notebook, and a right-click the menu.
    await userEvent.click(saturn);
    expect(onOpen).toHaveBeenCalledWith('Saturn.ipynb');
    await userEvent.pointer({ keys: '[MouseRight]', target: saturn });
    expect(screen.getByRole('menu')).toBeInTheDocument();
  });

  it('moves between items with the arrow keys, and gives focus back on Escape', async () => {
    renderSidebar({ actions: actions() });
    const more = await screen.findByRole('button', { name: 'Actions for Saturn' });
    await userEvent.click(more);
    expect(item('Rename')).toHaveFocus();
    await userEvent.keyboard('{ArrowDown}');
    expect(item('Duplicate')).toHaveFocus();
    await userEvent.keyboard('{ArrowUp}{ArrowUp}');
    expect(item('New Folder')).toHaveFocus();
    await userEvent.keyboard('{Home}');
    expect(item('Rename')).toHaveFocus();
    await userEvent.keyboard('{Escape}');
    expect(screen.queryByRole('menu')).not.toBeInTheDocument();
    expect(more).toHaveFocus();
  });

  it('says why an action failed', async () => {
    const a = actions();
    a.duplicate.mockRejectedValueOnce(new Error('Disk full'));
    renderSidebar({ actions: a });
    await openMenu('notes.txt');
    await userEvent.click(item('Duplicate'));
    expect(await screen.findByRole('alert')).toHaveTextContent(
      'Couldn’t duplicate notes.txt: Disk full',
    );
  });
});

describe('Sidebar search and Recents', () => {
  const nb = (text: string) => ({
    cells: [{ cell_type: 'code', source: [text], metadata: {}, outputs: [] }],
    metadata: {},
    nbformat: 4,
    nbformat_minor: 5,
  });
  const tree = {
    '': [
      { name: 'Saturn.ipynb', type: 'notebook' as const, content: nb('titan = moon()') },
      { name: 'moons', type: 'directory' as const },
    ],
    moons: [
      { name: 'Io.ipynb', type: 'notebook' as const, content: nb('volcanoes = 400') },
      { name: 'inner', type: 'directory' as const },
    ],
    'moons/inner': [{ name: 'Europa.ipynb', type: 'notebook' as const, content: nb('ice') }],
  };
  const results = () =>
    within(screen.getByRole('list', { name: 'Search results' }))
      .queryAllByRole('button')
      .map(b => b.textContent);

  it('finds file names in the folder and its subfolders', async () => {
    const { onOpen } = renderSidebar({}, tree as never);
    await screen.findByText('Saturn');
    const field = screen.getByRole('searchbox', { name: 'Search files' });
    await userEvent.type(field, 'EUR');
    await waitFor(() => expect(results()).toEqual(['Europamoons/inner']));
    // The folder's own listing is out of the way.
    expect(screen.getByText('Saturn').closest('ul')).not.toBeVisible();

    await userEvent.clear(field);
    await userEvent.type(field, 'o');
    await waitFor(() => expect(results()).toHaveLength(3));
    expect(results()).toEqual(expect.arrayContaining(['moons', 'Iomoons', 'Europamoons/inner']));
    await userEvent.click(screen.getByRole('button', { name: /^Io/ }));
    expect(onOpen).toHaveBeenCalledWith('moons/Io.ipynb');

    // A folder opens in the sidebar and ends the search; Escape clears it.
    await userEvent.click(
      within(screen.getByRole('list', { name: 'Search results' })).getByRole('button', {
        name: 'moons',
      }),
    );
    expect(field).toHaveValue('');
    expect(await screen.findByText('Io')).toBeVisible();
    await userEvent.type(field, 'zzz');
    expect(await screen.findByText('No matches')).toBeInTheDocument();
    await userEvent.type(field, '{Escape}');
    expect(field).toHaveValue('');
  });

  it('opens a found data file in the page, and leaves another file disabled without an editor (#671)', async () => {
    const files = {
      '': [
        { name: 'moons.csv', type: 'file' as const },
        { name: 'moons.txt', type: 'file' as const },
      ],
    };
    const { onOpen } = renderSidebar({}, files as never);
    await screen.findByText('moons.csv');
    await userEvent.type(screen.getByRole('searchbox', { name: 'Search files' }), 'moons');
    await waitFor(() => expect(results()).toHaveLength(2));
    const list = within(screen.getByRole('list', { name: 'Search results' }));
    expect(list.getByRole('button', { name: /moons\.txt/ })).toBeDisabled();
    const csv = list.getByRole('button', { name: /moons\.csv/ });
    expect(csv).toBeEnabled();
    await userEvent.click(csv);
    expect(onOpen).toHaveBeenCalledWith('moons.csv');
  });

  it('searches inside notebooks when asked', async () => {
    renderSidebar({}, tree as never);
    await screen.findByText('Saturn');
    await userEvent.type(screen.getByRole('searchbox'), 'volcano');
    expect(await screen.findByText('No matches')).toBeInTheDocument();
    await userEvent.click(screen.getByRole('checkbox', { name: 'Search notebook contents' }));
    await waitFor(() => expect(results()).toEqual(['Iovolcanoes = 400']));
  });

  it('lists recently opened notebooks, opens one, and clears them', async () => {
    const { fake, onOpen, onNew, onConnect, rerender } = renderSidebar(
      { openPath: 'moons/Io.ipynb' },
      tree as never,
    );
    const recents = () =>
      within(screen.getByRole('list', { name: 'Recents' }))
        .getAllByRole('button')
        .map(b => b.textContent);
    await waitFor(() => expect(recents()).toEqual(['Iomoons']));
    rerender(
      <Sidebar
        backend={fakeBackend(fake.services)}
        connecting={false}
        openPath="Saturn.ipynb"
        {...{ onOpen, onNew, onConnect }}
      />,
    );
    await waitFor(() => expect(recents()).toEqual(['Saturn', 'Iomoons']));
    await userEvent.click(within(screen.getByRole('list', { name: 'Recents' })).getByText('Io'));
    expect(onOpen).toHaveBeenCalledWith('moons/Io.ipynb');
    await userEvent.click(screen.getByRole('button', { name: 'Clear' }));
    expect(screen.queryByRole('list', { name: 'Recents' })).not.toBeInTheDocument();
  });
});

describe('Sidebar on a connected machine (#701)', () => {
  const config = {
    kind: 'ganymede',
    url: '',
    token: '',
    machine: 'mini-1',
    machineName: 'm4mini',
  } as const;

  function renderMachine(rooms: unknown = { rooms: [] }, roomsStatus = 200) {
    const fake = fakeServices(structuredClone(TREE));
    const requested: string[] = [];
    (fake.services as unknown as { serverSettings: unknown }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:1/machines/mini-1/',
        fetch: (async (r: Request) => {
          const url = r.url.split('?')[0]!;
          requested.push(url);
          return url.endsWith('/api/collaboration/rooms')
            ? new Response(JSON.stringify(rooms), { status: roomsStatus })
            : new Response('{}');
        }) as unknown as typeof fetch,
      });
    const onOpen = vi.fn();
    render(
      <Sidebar
        backend={fakeBackend(fake.services, config)}
        connecting={false}
        onOpen={onOpen}
        onNew={vi.fn()}
        onConnect={vi.fn()}
      />,
    );
    return { onOpen, requested };
  }

  it('names the place with its reachability, and lists Files, Journals, Running and Search', async () => {
    renderMachine();
    // A plain label, not a menu: the app's native menus switch places.
    const place = await screen.findByRole('status', { name: /Place: m4mini, reachable/ });
    expect(place).toHaveTextContent('m4mini');
    // The hidden state text is what a screen reader announces on change.
    expect(place.querySelector('.visually-hidden')).toHaveTextContent('reachable');
    expect(place).toHaveAttribute('aria-atomic', 'true');
    expect(place.querySelector('.status-dot.s-idle')).not.toBeNull();
    expect(screen.queryByRole('button', { name: /Place: m4mini/ })).toBeNull();
    const tabs = within(screen.getByRole('tablist', { name: 'Place' })).getAllByRole('tab');
    expect(tabs.map(t => t.textContent)).toEqual(['Files', 'Journals', 'Running', 'Search']);
    expect(screen.getByText('Saved on m4mini')).toBeInTheDocument();
    // Files: the machine's folder, no search field until Search.
    expect(await screen.findByText('Saturn')).toBeInTheDocument();
    expect(screen.queryByRole('searchbox')).toBeNull();
  });

  it('lists the journals among the rooms, and opens one', async () => {
    const { onOpen, requested } = renderMachine({
      rooms: [
        {
          path: 'journal/Day 1.ipynb',
          clients: [{ name: 'Claude', kind: 'agent' }],
          last_change: null,
        },
        { path: 'people.ipynb', clients: [{ name: 'T', kind: 'person' }], last_change: null },
      ],
    });
    await userEvent.click(await screen.findByRole('tab', { name: 'Journals' }));
    const list = await screen.findByRole('list', { name: 'Journals' });
    expect(within(list).getAllByRole('listitem')).toHaveLength(1);
    expect(within(list).getByText('Claude')).toBeInTheDocument();
    expect(within(list).getByText('running')).toBeInTheDocument();
    // Asked of the machine, through the mount.
    expect(requested).toContain('http://127.0.0.1:1/machines/mini-1/api/collaboration/rooms');
    await userEvent.click(within(list).getByText('Day 1'));
    expect(onOpen).toHaveBeenCalledWith('journal/Day 1.ipynb');
  });

  it('says nothing is running on the machine when its Running tab is empty', async () => {
    renderMachine();
    await userEvent.click(await screen.findByRole('tab', { name: 'Running' }));
    expect(await screen.findByText('Nothing is running on m4mini.')).toBeInTheDocument();
  });

  it('uses server-neutral copy when the server cannot list journals (#706)', async () => {
    renderMachine({}, 404);
    await userEvent.click(await screen.findByRole('tab', { name: 'Journals' }));
    expect(
      await screen.findByText('Journals aren’t available on this server.'),
    ).toBeInTheDocument();
    expect(screen.queryByText(/too old/)).toBeNull();
  });

  it('labels a connected stock Jupyter machine as Jupyter in the footer (#706)', async () => {
    const fake = fakeServices(structuredClone(TREE));
    (fake.services as unknown as { serverSettings: unknown }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:1/machines/mini-1/',
        fetch: (async () => new Response('{}', { status: 404 })) as unknown as typeof fetch,
      });
    render(
      <Sidebar
        backend={fakeBackend(fake.services, config)}
        capabilities={{
          serverKind: 'jupyter',
          roomsList: false,
          collaboration: false,
          resourceUsage: null,
        }}
        connecting={false}
        onOpen={vi.fn()}
        onNew={vi.fn()}
        onConnect={vi.fn()}
      />,
    );
    expect(await screen.findByText('Jupyter · 0 kernels')).toBeInTheDocument();
  });

  it('shows the folder again on Files after a search on Search', async () => {
    renderMachine();
    await userEvent.click(await screen.findByRole('tab', { name: 'Search' }));
    await userEvent.type(screen.getByRole('searchbox', { name: 'Search files' }), 'moons');
    await userEvent.click(screen.getByRole('tab', { name: 'Files' }));
    expect(screen.queryByRole('list', { name: 'Search results' })).toBeNull();
    expect(await screen.findByText('Saturn')).toBeVisible();
  });

  it('has no place switcher or tabs for this device', async () => {
    renderSidebar();
    await screen.findByText('Saturn');
    expect(screen.queryByRole('tablist', { name: 'Place' })).toBeNull();
  });
});

describe('Sidebar multi-root mounts (#465)', () => {
  function actions() {
    return {
      rename: vi.fn(async () => true),
      duplicate: vi.fn(async () => {}),
      remove: vi.fn(async () => {}),
      newFolder: vi.fn(async (dir: string) => (dir ? `${dir}/Untitled Folder` : 'Untitled Folder')),
    };
  }

  function renderMultiRoot({
    mounts = [
      { name: 'Archive', writable: false },
      { name: 'Ganymede', writable: true },
      { name: 'Work', writable: true },
    ] as Mount[],
    readOnlyDirs = ['', 'Archive'],
    tree = {
      '': [
        { name: 'Archive', type: 'directory' as const, writable: false },
        { name: 'Ganymede', type: 'directory' as const, writable: true },
        { name: 'Work', type: 'directory' as const, writable: true },
      ],
      Ganymede: [{ name: 'Start.ipynb', type: 'notebook' as const, writable: true }],
      Work: [
        { name: 'sub', type: 'directory' as const, writable: true },
        { name: 'Io.ipynb', type: 'notebook' as const, writable: true },
      ],
      'Work/sub': [],
      Archive: [{ name: 'Report.ipynb', type: 'notebook' as const, writable: false }],
    },
    mountsStatus = 200,
    onDirWritableChange = vi.fn(),
  } = {}) {
    let activeMounts = [...mounts];
    const ro = new Set(readOnlyDirs);
    const fake = fakeServices(structuredClone(tree));
    const origGet = fake.contents.get;
    fake.contents.get = vi.fn(async (path: string) => {
      const model = await origGet(path);
      return ro.has(path) ? { ...model, writable: false } : model;
    });
    const stream = new Stream<unknown, unknown>({});
    (fake.services as unknown as { events: { stream: typeof stream } }).events = { stream };
    (fake.services as unknown as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:8888/',
        fetch: (async (r: Request) => {
          const url = r.url.split('?')[0]!;
          if (url.endsWith('/api/mounts')) {
            return mountsStatus === 200
              ? new Response(JSON.stringify(activeMounts), { status: 200 })
              : new Response('not found', { status: mountsStatus });
          }
          return new Response('{}', { status: 404 });
        }) as unknown as typeof fetch,
      });

    const a = actions();
    a.newFolder.mockImplementation(async (dir: string) => {
      const path = dir ? `${dir}/Untitled Folder` : 'Untitled Folder';
      fake.tree[dir]?.push({ name: 'Untitled Folder', type: 'directory', writable: true });
      fake.tree[path] = [];
      return path;
    });
    const handlers = { onOpen: vi.fn(), onNew: vi.fn(), onConnect: vi.fn() };
    const utils = render(
      <Sidebar
        backend={fakeBackend(fake.services)}
        connecting={false}
        actions={a}
        onDirWritableChange={onDirWritableChange}
        {...handlers}
      />,
    );
    return {
      ...utils,
      ...handlers,
      actions: a,
      fake,
      stream,
      onDirWritableChange,
      setMounts(next: Mount[]) {
        activeMounts = [...next];
      },
    };
  }

  it('disables New Notebook and file drop at read-only virtual root and shows Folders header', async () => {
    const { container, fake, onDirWritableChange } = renderMultiRoot();
    expect(await screen.findByText('Folders')).toBeInTheDocument();
    const filesList = screen.getByRole('list', { name: 'Files' });
    expect(within(filesList).getByText('Ganymede')).toBeInTheDocument();

    const newBtn = screen.getByRole('button', { name: /New Notebook/ });
    expect(newBtn).toBeDisabled();
    expect(newBtn).toHaveAttribute('title', 'Open a folder to create a notebook');
    // Reported from an effect, which can land after the header renders (#1156).
    await waitFor(() => expect(onDirWritableChange).toHaveBeenLastCalledWith(false));

    // Dragging and dropping a notebook onto the virtual root is disabled.
    const sidebar = container.querySelector('.sidebar')!;
    const nb = new File([JSON.stringify({ nbformat: 4, cells: [] })], 'Drop.ipynb');
    const files = { dataTransfer: { types: ['Files'], files: [nb] } };
    fireEvent.dragEnter(sidebar, files);
    expect(sidebar).not.toHaveClass('drop-active');
    await act(async () => {
      fireEvent.drop(sidebar, files);
    });
    expect(fake.contents.save).not.toHaveBeenCalled();
  });

  it('omits Rename and Delete on mount roots while keeping New Notebook/Folder in writable mounts and full menus inside mounts', async () => {
    const { onNew } = renderMultiRoot();
    expect(await screen.findByText('Folders')).toBeInTheDocument();

    // Writable mount root: only create-inside actions, no Rename/Delete or leading separator.
    await userEvent.click(screen.getByRole('button', { name: 'Actions for Work' }));
    const menu = screen.getByRole('menu');
    expect(within(menu).queryByRole('menuitem', { name: 'Rename' })).not.toBeInTheDocument();
    expect(within(menu).queryByRole('menuitem', { name: 'Delete…' })).not.toBeInTheDocument();
    expect(within(menu).queryByRole('separator')).not.toBeInTheDocument();
    expect(
      within(menu).getByRole('menuitem', { name: 'New Notebook in “Work”' }),
    ).toBeInTheDocument();
    expect(
      within(menu).getByRole('menuitem', { name: 'New Folder in “Work”' }),
    ).toBeInTheDocument();
    await userEvent.click(within(menu).getByRole('menuitem', { name: 'New Notebook in “Work”' }));
    expect(onNew).toHaveBeenCalledWith('Work');

    // Read-only mount root: shows Read-only badge and has no Actions button.
    const archiveBtn = screen.getByText('Archive').closest('button')!;
    expect(within(archiveBtn).getByText('Read-only')).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Actions for Archive' })).not.toBeInTheDocument();

    // New Folder in a writable mount enters it and opens the inline rename input.
    await userEvent.click(screen.getByRole('button', { name: 'Actions for Work' }));
    await userEvent.click(
      within(screen.getByRole('menu')).getByRole('menuitem', { name: 'New Folder in “Work”' }),
    );
    const renameField = await screen.findByRole('textbox', {
      name: 'New name for Untitled Folder',
    });
    expect(renameField).toHaveFocus();
    await userEvent.keyboard('{Escape}');
    expect(screen.queryByRole('textbox')).not.toBeInTheDocument();
    await userEvent.click(screen.getByRole('button', { name: 'Work' }));

    // Enter writable mount: New Notebook re-enables, and subdirectories keep Rename & Delete.
    await userEvent.click(await screen.findByText('Work'));
    expect(await screen.findByText('Io')).toBeInTheDocument();
    const newBtn = screen.getByRole('button', { name: 'New Notebook' });
    expect(newBtn).toBeEnabled();

    await userEvent.click(screen.getByRole('button', { name: 'Actions for sub' }));
    const subMenu = screen.getByRole('menu');
    expect(within(subMenu).getByRole('menuitem', { name: 'Rename' })).toBeInTheDocument();
    expect(within(subMenu).getByRole('menuitem', { name: 'Delete…' })).toBeInTheDocument();
    expect(
      within(subMenu).getByRole('menuitem', { name: 'New Notebook in “sub”' }),
    ).toBeInTheDocument();
    await userEvent.keyboard('{Escape}');

    // Enter read-only mount: New Notebook stays disabled, Read-only shows, notebooks still open.
    await userEvent.click(screen.getByRole('button', { name: 'Work' }));
    await userEvent.click(await screen.findByText('Archive'));
    expect(await screen.findByText('Report')).toBeInTheDocument();
    const archiveNew = screen.getByRole('button', { name: /New Notebook/ });
    expect(archiveNew).toBeDisabled();
    expect(archiveNew).toHaveAttribute('title', 'This folder is read-only');
    expect(screen.getByText('Read-only')).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Actions for Report' })).not.toBeInTheDocument();
    expect(screen.getByText('Report').closest('button')).toBeEnabled();
  });

  it('refreshes mounts and listing on live add_mount and remove_mount events', async () => {
    const { fake, stream, setMounts } = renderMultiRoot();
    expect(await screen.findByText('Folders')).toBeInTheDocument();
    expect(screen.queryByText('Scratch')).not.toBeInTheDocument();

    // Add a mount at runtime.
    const nextMounts: Mount[] = [
      { name: 'Archive', writable: false },
      { name: 'Ganymede', writable: true },
      { name: 'Scratch', writable: true },
      { name: 'Work', writable: true },
    ];
    setMounts(nextMounts);
    fake.tree['']!.push({ name: 'Scratch', type: 'directory', writable: true });
    fake.tree.Scratch = [];

    act(() => {
      stream.emit({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'added',
        name: 'Scratch',
        writable: true,
      });
    });
    expect(await screen.findByText('Scratch')).toBeInTheDocument();

    // Navigate into Work, then remove Work at runtime: returns cleanly to virtual root.
    await userEvent.click(screen.getByText('Work'));
    expect(await screen.findByText('Io')).toBeInTheDocument();

    setMounts(nextMounts.filter(m => m.name !== 'Work'));
    fake.tree[''] = fake.tree['']!.filter(e => e.name !== 'Work');
    delete fake.tree.Work;

    act(() => {
      stream.emit({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'removed',
        name: 'Work',
        writable: true,
      });
    });

    expect(await screen.findByText('Folders')).toBeInTheDocument();
    expect(screen.queryByText('Work')).not.toBeInTheDocument();
    expect(screen.getByText('Scratch')).toBeInTheDocument();
  });

  it('keeps single-root behavior unchanged when /api/mounts returns 404', async () => {
    renderMultiRoot({
      mounts: [],
      mountsStatus: 404,
      readOnlyDirs: [],
      tree: {
        '': [
          { name: 'moons', type: 'directory', writable: true },
          { name: 'Saturn.ipynb', type: 'notebook', writable: true },
        ],
        moons: [],
      } as never,
    });
    expect(await screen.findByText('Saturn')).toBeInTheDocument();
    expect(screen.getByText('Notebooks')).toBeInTheDocument();
    expect(screen.getByTitle('New Notebook')).toBeEnabled();

    await userEvent.click(screen.getByRole('button', { name: 'Actions for moons' }));
    const menu = screen.getByRole('menu');
    expect(within(menu).getByRole('menuitem', { name: 'Rename' })).toBeInTheDocument();
    expect(within(menu).getByRole('menuitem', { name: 'Delete…' })).toBeInTheDocument();
  });

  it('closes open menu/rename and returns to root when removing a nested mount, without affecting sibling prefix Work2', async () => {
    const { fake, stream, setMounts } = renderMultiRoot({
      mounts: [
        { name: 'Ganymede', writable: true },
        { name: 'Work', writable: true },
        { name: 'Work2', writable: true },
      ],
      readOnlyDirs: [''],
      tree: {
        '': [
          { name: 'Ganymede', type: 'directory' as const, writable: true },
          { name: 'Work', type: 'directory' as const, writable: true },
          { name: 'Work2', type: 'directory' as const, writable: true },
        ],
        Ganymede: [],
        Work: [{ name: 'sub', type: 'directory' as const, writable: true }],
        'Work/sub': [{ name: 'Deep.ipynb', type: 'notebook' as const, writable: true }],
        Work2: [{ name: 'Sibling.ipynb', type: 'notebook' as const, writable: true }],
      } as never,
    });
    expect(await screen.findByText('Folders')).toBeInTheDocument();

    // Navigate into Work/sub and open the context menu on Deep.ipynb.
    await userEvent.click(screen.getByText('Work'));
    await userEvent.click(await screen.findByText('sub'));
    expect(await screen.findByText('Deep')).toBeInTheDocument();
    await userEvent.click(screen.getByRole('button', { name: 'Actions for Deep' }));
    expect(screen.getByRole('menu')).toBeInTheDocument();

    // Remove Work while viewing Work/sub: closes menu and returns cleanly to "".
    setMounts([
      { name: 'Ganymede', writable: true },
      { name: 'Work2', writable: true },
    ]);
    fake.tree[''] = fake.tree['']!.filter(e => e.name !== 'Work');
    delete fake.tree.Work;
    delete fake.tree['Work/sub'];
    act(() => {
      stream.emit({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'removed',
        name: 'Work',
        writable: true,
      });
    });
    expect(await screen.findByText('Folders')).toBeInTheDocument();
    expect(screen.queryByRole('menu')).not.toBeInTheDocument();
    expect(screen.queryByText('Work')).not.toBeInTheDocument();

    // Prefix-collision check: re-add Work, enter Work2, then remove Work -> stays in Work2!
    setMounts([
      { name: 'Ganymede', writable: true },
      { name: 'Work', writable: true },
      { name: 'Work2', writable: true },
    ]);
    await userEvent.click(screen.getByText('Work2'));
    expect(await screen.findByText('Sibling')).toBeInTheDocument();

    setMounts([
      { name: 'Ganymede', writable: true },
      { name: 'Work2', writable: true },
    ]);
    act(() => {
      stream.emit({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'removed',
        name: 'Work',
        writable: true,
      });
    });
    await act(async () => {
      await Promise.resolve();
    });
    expect(screen.getByText('Sibling')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Work2' })).toBeInTheDocument();
  });

  it('recovers from a mount removed while disconnected when resyncing on window focus', async () => {
    const { fake, setMounts } = renderMultiRoot();
    expect(await screen.findByText('Folders')).toBeInTheDocument();

    // Navigate into Work/sub and start renaming Io or open menu.
    await userEvent.click(screen.getByText('Work'));
    expect(await screen.findByText('Io')).toBeInTheDocument();
    await userEvent.click(screen.getByRole('button', { name: 'Actions for Io' }));
    await userEvent.click(screen.getByRole('menuitem', { name: 'Rename' }));
    expect(screen.getByRole('textbox', { name: 'New name for Io' })).toBeInTheDocument();

    // Mount Work is removed while events socket missed the frame (no stream.emit!).
    setMounts([
      { name: 'Archive', writable: false },
      { name: 'Ganymede', writable: true },
    ]);
    fake.tree[''] = fake.tree['']!.filter(e => e.name !== 'Work');
    delete fake.tree.Work;

    // Tab regains focus: useMounts resyncs GET /api/mounts and Sidebar returns to "".
    act(() => {
      window.dispatchEvent(new Event('focus'));
    });

    expect(await screen.findByText('Folders')).toBeInTheDocument();
    expect(screen.queryByRole('textbox')).not.toBeInTheDocument();
    expect(screen.queryByText('Work')).not.toBeInTheDocument();
  });

  it('ignores stale directory listings when navigating rapidly (refreshSeq guard)', async () => {
    let resolveRoot!: () => void;
    let firstRoot = true;
    const fake = fakeServices({
      '': [{ name: 'Work', type: 'directory' as const, writable: true }],
      Work: [{ name: 'Io.ipynb', type: 'notebook' as const, writable: true }],
    });
    const origGet = fake.contents.get;
    fake.contents.get = vi.fn(async (path: string) => {
      if (path === '' && !firstRoot) {
        await new Promise<void>(r => {
          resolveRoot = r;
        });
      }
      if (path === '') firstRoot = false;
      const model = await origGet(path);
      return path === '' ? { ...model, writable: false } : model;
    });

    render(
      <Sidebar
        backend={fakeBackend(fake.services)}
        connecting={false}
        onOpen={vi.fn()}
        onNew={vi.fn()}
        onConnect={vi.fn()}
      />,
    );
    expect(await screen.findByText('Work')).toBeInTheDocument();

    // Trigger a slow root refresh via fileChanged, then immediately navigate into Work.
    act(() => {
      fake.contents.fileChanged.emit({
        type: 'new',
        oldValue: null,
        newValue: entry({ name: 'Late.ipynb', type: 'notebook' }),
      });
    });
    await userEvent.click(screen.getByText('Work'));
    expect(await screen.findByText('Io')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'New Notebook' })).toBeEnabled();

    // Now the older slow root listing resolves; Work's listing and enabled state must stay.
    await act(async () => {
      resolveRoot();
      await Promise.resolve();
    });
    expect(screen.getByText('Io')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'New Notebook' })).toBeEnabled();
  });

  it('refreshes active sidebar search results when mounts are added or removed', async () => {
    const { fake, stream, setMounts } = renderMultiRoot();
    expect(await screen.findByText('Folders')).toBeInTheDocument();

    const searchBox = screen.getByRole('searchbox', { name: 'Search files' });
    await userEvent.type(searchBox, 'io');
    const results = await screen.findByRole('list', { name: 'Search results' });
    expect(await within(results).findByText('Io')).toBeInTheDocument();

    // Add a new mount containing a matching notebook while search is open.
    fake.tree['']!.push({ name: 'Notes', type: 'directory', writable: true });
    fake.tree.Notes = [{ name: 'Io2.ipynb', type: 'notebook', writable: true }];
    setMounts([
      { name: 'Archive', writable: false },
      { name: 'Ganymede', writable: true },
      { name: 'Notes', writable: true },
      { name: 'Work', writable: true },
    ]);
    act(() => {
      stream.emit({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'added',
        name: 'Notes',
        writable: true,
      });
    });
    expect(await within(results).findByText('Io2')).toBeInTheDocument();

    // Remove Work while search is open: stale Io match disappears.
    fake.tree[''] = fake.tree['']!.filter(e => e.name !== 'Work');
    delete fake.tree.Work;
    setMounts([
      { name: 'Archive', writable: false },
      { name: 'Ganymede', writable: true },
      { name: 'Notes', writable: true },
    ]);
    act(() => {
      stream.emit({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'removed',
        name: 'Work',
        writable: true,
      });
    });
    await waitFor(() => {
      expect(results).toHaveAttribute('aria-busy', 'false');
      expect(within(results).getByText('Io2')).toBeInTheDocument();
      expect(within(results).queryByText('Io')).toBeNull();
    });
  });

  it('refreshes active sidebar search results when controlled mounts change via HTTP resync', async () => {
    const fake = fakeServices({
      '': [
        { name: 'Ganymede', type: 'directory', writable: true },
        { name: 'Work', type: 'directory', writable: true },
      ],
      Ganymede: [],
      Work: [{ name: 'Io.ipynb', type: 'notebook', writable: true }],
    });
    const origGet = fake.contents.get;
    fake.contents.get = vi.fn(async (path: string) => {
      const model = await origGet(path);
      return path === '' ? { ...model, writable: false } : model;
    });
    const backend = fakeBackend(fake.services);
    const props = {
      backend,
      connecting: false,
      onOpen: vi.fn(),
      onNew: vi.fn(),
      onConnect: vi.fn(),
    };
    const { rerender } = render(
      <Sidebar
        {...props}
        mounts={[
          { name: 'Ganymede', writable: true },
          { name: 'Work', writable: true },
        ]}
      />,
    );
    expect(await screen.findByText('Folders')).toBeInTheDocument();

    const searchBox = screen.getByRole('searchbox', { name: 'Search files' });
    await userEvent.type(searchBox, 'io');
    const results = await screen.findByRole('list', { name: 'Search results' });
    expect(await within(results).findByText('Io')).toBeInTheDocument();

    // Controlled mounts prop changes without mountEvents (HTTP resync): search invalidates and finds Io2.
    fake.tree['']!.push({ name: 'Notes', type: 'directory', writable: true });
    fake.tree.Notes = [{ name: 'Io2.ipynb', type: 'notebook', writable: true }];
    rerender(
      <Sidebar
        {...props}
        mounts={[
          { name: 'Ganymede', writable: true },
          { name: 'Work', writable: true },
          { name: 'Notes', writable: true },
        ]}
      />,
    );
    expect(await within(results).findByText('Io2')).toBeInTheDocument();
  });
});

describe('Sidebar API Reference (#1178)', () => {
  const INDEX = {
    pages: [
      {
        id: 'jupyter',
        label: 'jupyter',
        title: 'jupyter reference',
        packageName: '@tlockney/cdp-kernel',
        packageVersion: '0.18.0',
        entries: [
          { title: 'jupyter', anchor: 'jupyter', level: 2 },
          { title: 'jupyter.display(obj)', anchor: 'jupyter-display-obj', level: 3 },
        ],
      },
      {
        id: 'host',
        label: 'Host API',
        title: 'Host API reference',
        packageName: '@tlockney/host',
        packageVersion: '1.0.0',
        entries: [
          { title: 'host.notebooks.run(path)', anchor: 'host-notebooks-run', level: 2 },
          { title: 'host.files.read(path)', anchor: 'host-files-read', level: 2 },
        ],
      },
    ],
  };

  const fetchMock = vi.fn();
  beforeEach(() => {
    resetReferenceIndexForTests();
    fetchMock.mockReset();
    fetchMock.mockImplementation(async () => new Response(JSON.stringify(INDEX)));
    vi.stubGlobal('fetch', fetchMock);
  });
  afterEach(() => vi.unstubAllGlobals());

  const indexFetches = () =>
    fetchMock.mock.calls.filter(([url]) => String(url).endsWith('reference-index.json'));

  it('is a section that starts collapsed, and fetches the index only when first opened', async () => {
    const onOpenReference = vi.fn();
    renderSidebar({ onOpenReference });
    await screen.findByText('Saturn');
    const toggle = screen.getByRole('button', { name: 'API Reference' });
    expect(toggle).toHaveAttribute('aria-expanded', 'false');
    expect(screen.queryByRole('searchbox', { name: 'Filter API reference index' })).toBeNull();
    expect(indexFetches()).toHaveLength(0);

    await userEvent.click(toggle);
    expect(toggle).toHaveAttribute('aria-expanded', 'true');
    expect(toggle).toHaveAttribute('aria-controls', 'sidebar-reference-body');
    expect(await screen.findByRole('list', { name: 'API reference pages' })).toBeInTheDocument();
    expect(indexFetches()).toHaveLength(1);
    expect(screen.getByText('@tlockney/cdp-kernel@0.18.0')).toBeInTheDocument();
    expect(screen.getByRole('list', { name: 'jupyter sections' })).toBeInTheDocument();

    // Collapsing and opening again doesn't ask again, and keeps the filter.
    await userEvent.type(
      screen.getByRole('searchbox', { name: 'Filter API reference index' }),
      'host',
    );
    await userEvent.click(toggle);
    expect(
      screen.getByRole('searchbox', { name: 'Filter API reference index', hidden: true }),
    ).not.toBeVisible();
    await userEvent.click(toggle);
    expect(screen.getByRole('searchbox', { name: 'Filter API reference index' })).toHaveValue(
      'host',
    );
    expect(indexFetches()).toHaveLength(1);
  });

  it('has no Reference without a way to open it (the apps draw their own)', async () => {
    renderSidebar();
    await screen.findByText('Saturn');
    expect(screen.queryByRole('button', { name: 'API Reference' })).toBeNull();
    expect(indexFetches()).toHaveLength(0);
  });

  it('opens a page, or a heading on it, through onOpenReference', async () => {
    const onOpenReference = vi.fn();
    renderSidebar({ onOpenReference });
    await userEvent.click(await screen.findByRole('button', { name: 'API Reference' }));
    await userEvent.click(await screen.findByRole('button', { name: /^Host API/ }));
    expect(onOpenReference).toHaveBeenLastCalledWith({ page: 'host' });

    await userEvent.click(screen.getByRole('button', { name: 'jupyter.display(obj)' }));
    expect(onOpenReference).toHaveBeenLastCalledWith({
      page: 'jupyter',
      anchor: 'jupyter-display-obj',
    });
  });

  it('filters as the apps do: ignoring case, accents, spaces and dots; a page match keeps its headings', async () => {
    renderSidebar({ onOpenReference: vi.fn() });
    await userEvent.click(await screen.findByRole('button', { name: 'API Reference' }));
    const filter = await screen.findByRole('searchbox', { name: 'Filter API reference index' });

    await userEvent.type(filter, 'Host Notebooks');
    expect(screen.getByRole('button', { name: 'host.notebooks.run(path)' })).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'host.files.read(path)' })).toBeNull();
    expect(screen.queryByRole('button', { name: 'jupyter.display(obj)' })).toBeNull();

    await userEvent.clear(filter);
    await userEvent.type(filter, 'host api');
    expect(screen.getByRole('button', { name: 'host.files.read(path)' })).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'host.notebooks.run(path)' })).toBeInTheDocument();

    await userEvent.clear(filter);
    await userEvent.type(filter, 'nothing like it');
    expect(screen.getByRole('status')).toHaveTextContent('No matches');

    // Escape clears the field.
    await userEvent.type(filter, '{Escape}');
    expect(filter).toHaveValue('');
    expect(screen.getByRole('button', { name: 'jupyter.display(obj)' })).toBeInTheDocument();
  });

  it('says the reference is not bundled when the index is missing', async () => {
    fetchMock.mockImplementation(async () => new Response('missing', { status: 404 }));
    renderSidebar({ onOpenReference: vi.fn() });
    await userEvent.click(await screen.findByRole('button', { name: 'API Reference' }));
    expect(
      await screen.findByText('API reference isn’t bundled in this build.'),
    ).toBeInTheDocument();
  });

  it('says to check the connection when the index can’t be fetched, and retries on the next expand', async () => {
    fetchMock.mockImplementationOnce(async () => {
      throw new TypeError('offline');
    });
    renderSidebar({ onOpenReference: vi.fn() });
    const toggle = await screen.findByRole('button', { name: 'API Reference' });
    await userEvent.click(toggle);
    expect(
      await screen.findByText('Couldn’t load the API reference index. Check your connection.'),
    ).toBeInTheDocument();
    expect(screen.queryByText('API reference isn’t bundled in this build.')).toBeNull();

    // Collapse and expand again: it asks again, and the failure wasn't kept.
    await userEvent.click(toggle);
    await userEvent.click(toggle);
    expect(
      await screen.findByRole('searchbox', { name: 'Filter API reference index' }),
    ).toBeInTheDocument();
  });

  it('tries again when the browser comes back online', async () => {
    fetchMock.mockImplementationOnce(async () => {
      throw new TypeError('offline');
    });
    renderSidebar({ onOpenReference: vi.fn() });
    await userEvent.click(await screen.findByRole('button', { name: 'API Reference' }));
    await screen.findByText('Couldn’t load the API reference index. Check your connection.');
    act(() => {
      window.dispatchEvent(new Event('online'));
    });
    expect(
      await screen.findByRole('searchbox', { name: 'Filter API reference index' }),
    ).toBeInTheDocument();
  });

  it('is the same collapsed section under a machine’s Files tab, with no fifth place tab', async () => {
    const onOpenReference = vi.fn();
    const fake = fakeServices(structuredClone(TREE));
    render(
      <Sidebar
        backend={fakeBackend(fake.services, {
          kind: 'ganymede',
          url: '',
          token: '',
          machine: 'mini-1',
          machineName: 'm4mini',
        })}
        connecting={false}
        onOpen={vi.fn()}
        onNew={vi.fn()}
        onConnect={vi.fn()}
        onOpenReference={onOpenReference}
      />,
    );
    const tabs = within(screen.getByRole('tablist', { name: 'Place' })).getAllByRole('tab');
    expect(tabs.map(t => t.textContent)).toEqual(['Files', 'Journals', 'Running', 'Search']);
    const toggle = screen.getByRole('button', { name: 'API Reference' });
    expect(toggle).toHaveAttribute('aria-expanded', 'false');
    expect(indexFetches()).toHaveLength(0);

    await userEvent.click(toggle);
    await userEvent.click(await screen.findByRole('button', { name: 'host.files.read(path)' }));
    expect(onOpenReference).toHaveBeenCalledWith({ page: 'host', anchor: 'host-files-read' });

    // Only under Files: another tab hides it, with its filter kept.
    await userEvent.click(screen.getByRole('tab', { name: 'Running' }));
    expect(screen.queryByRole('button', { name: 'API Reference' })).toBeNull();
    expect(screen.queryByRole('searchbox', { name: 'Filter API reference index' })).toBeNull();
    await userEvent.click(screen.getByRole('tab', { name: 'Files' }));
    expect(screen.getByRole('button', { name: 'API Reference' })).toHaveAttribute(
      'aria-expanded',
      'true',
    );
    expect(screen.getByRole('searchbox', { name: 'Filter API reference index' })).toBeVisible();
    expect(indexFetches()).toHaveLength(1);
  });

  it('Escape in the filter clears it without reaching the sidebar’s own Escape', async () => {
    const outer = vi.fn();
    const { container } = renderSidebar({ onOpenReference: vi.fn() });
    container.ownerDocument.addEventListener('keydown', outer);
    await userEvent.click(await screen.findByRole('button', { name: 'API Reference' }));
    const filter = await screen.findByRole('searchbox', { name: 'Filter API reference index' });
    await userEvent.type(filter, 'host');
    outer.mockClear();
    await userEvent.type(filter, '{Escape}');
    expect(filter).toHaveValue('');
    expect(outer).not.toHaveBeenCalled();
    // With nothing to clear, it goes on to whoever closes the sidebar.
    await userEvent.type(filter, '{Escape}');
    expect(outer).toHaveBeenCalledTimes(1);
    container.ownerDocument.removeEventListener('keydown', outer);
  });
});

describe('Sidebar searchFocus on a machine (#1226)', () => {
  const machineConfig = (machine: string) =>
    ({ kind: 'ganymede', url: '', token: '', machine, machineName: machine }) as const;

  function renderMachine(searchFocus: number) {
    const fake = fakeServices(structuredClone(TREE));
    const props = { connecting: false, onOpen: vi.fn(), onNew: vi.fn(), onConnect: vi.fn() };
    const view = (machine: string, focus: number) => (
      <Sidebar
        backend={fakeBackend(fake.services, machineConfig(machine))}
        searchFocus={focus}
        {...props}
      />
    );
    const utils = render(view('mini-1', searchFocus));
    return { ...utils, view };
  }

  const selected = (name: string) =>
    expect(screen.getByRole('tab', { name })).toHaveAttribute('aria-selected', 'true');

  it('selects Search and focuses its field for a new bump, then again for the next', async () => {
    const { rerender, view } = renderMachine(1);
    await waitFor(() => expect(screen.getByRole('searchbox')).toHaveFocus());
    selected('Search');

    await userEvent.click(screen.getByRole('tab', { name: 'Files' }));
    selected('Files');
    rerender(view('mini-1', 2));
    await waitFor(() => expect(screen.getByRole('searchbox')).toHaveFocus());
    selected('Search');
  });

  it('keeps the tab the person chose when the machine changes after a bump', async () => {
    const { rerender, view } = renderMachine(1);
    await waitFor(() => expect(screen.getByRole('searchbox')).toHaveFocus());
    await userEvent.click(screen.getByRole('tab', { name: 'Files' }));
    selected('Files');

    rerender(view('mini-2', 1));
    selected('Files');
    expect(screen.queryByRole('searchbox')).toBeNull();
  });

  it('does not refocus the field from an old bump when the Search tab is chosen again', async () => {
    renderMachine(1);
    await waitFor(() => expect(screen.getByRole('searchbox')).toHaveFocus());
    await userEvent.click(screen.getByRole('tab', { name: 'Files' }));
    await userEvent.click(screen.getByRole('tab', { name: 'Search' }));
    expect(screen.getByRole('searchbox')).not.toHaveFocus();
  });
});
