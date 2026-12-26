import './test/notebook-env';
import { renderToStaticMarkup } from 'react-dom/server';
import { StrictMode } from 'react';
import {
  act,
  cleanup,
  createEvent,
  fireEvent,
  render,
  screen,
  waitFor,
  within,
} from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import { ServerConnection } from '@jupyterlab/services';
import { isAppServer } from './lib/app-config';
import type { Backend, BackendConfig } from './lib/backends';
import { entry, fakeBackend, fakeServices } from './test/fakes';
import { debugKernel } from './test/debug-kernel';
import {
  chooseView,
  chosenView,
  forgetChosenViews,
  forgetPositions,
  readPosition,
  savePosition,
} from './lib/journal';
import { resetAppliedMovesForTests } from './lib/applied-moves';
import { MOUNTS_EVENT_SCHEMA } from './lib/mounts';
import { addRecent, loadRecents, recentsKey } from './lib/recents';
import { appKeyboardUp, resetAppKeyboardForTests } from './lib/on-screen-keyboard';
import { resetWindowActiveForTests, windowActive } from './lib/window-activity';
import {
  notifyFinishedEnabled,
  resetNotifySettingsForTests,
  setNotifyFinishedEnabled,
} from './lib/journal-notify-settings';
import { problemWith, registerAppCommands, resetKeys, setKeys } from './lib/shortcuts';
import {
  createMemoryLocalRecoveryStore,
  getLocalRecoveryStore,
  setLocalRecoveryStoreForTests,
  resetLocalRecoveryStoreForTests,
} from './lib/local-recovery';
import { loadConsoles, saveConsole } from './lib/console-recents';
import { handOff, handedOff, pendingHandoffs, shownHandoff } from './lib/rename';
import { SERVER_TIMEOUT_MS } from './lib/server-request';
import { NoGrantsRoute } from './lib/host-grants';
import { resetUpdateNoticeForTests, UPDATE_NOTICE_KEY } from './lib/update-notice';
import { saveAgentSettings, DEFAULT_SETTINGS } from '@ganymede-ui/agent/settings';
import type { AgentSnapshot, EditDecision, PendingEdit } from '@ganymede-ui/agent/types';
import type { AgentSessionHandle } from './lib/agent-runtime';
import {
  mappedAgentStorageKey,
  moveAgentStorageKeys,
  openAgentStorageKey,
  resetAgentStorageKeysForTests,
} from './lib/agent-workspace';

// The shell's wiring: which backend it connects to, the sheet, and new
// notebooks. The backends and the notebook pane are tested on their own.
const mocks = vi.hoisted(() => ({
  /** Stands in for DuckDB's `openEngine` when a test sets it (#1157). */
  openEngine: undefined as undefined | (() => Promise<unknown>),
  connect: vi.fn<(c: BackendConfig) => Promise<Backend>>(),
  signedInHere: vi.fn<() => Promise<boolean>>(),
  /** What the pane hands the toolbar, when a test sets it. */
  controller: undefined as
    undefined | ({ dirty: boolean; save: () => Promise<boolean> } & Record<string, unknown>),
  loadHostGrants: vi.fn(),
  /** Called on each pane render, when a test sets it (#1224). */
  onPaneRender: undefined as undefined | (() => void),
  /** The path of every pane render since a test last emptied it. */
  panePaths: [] as string[],
  /** The last pane's `onRenamed`. */
  onRenamed: undefined as undefined | ((from: string, to: string) => void),
  /** The last pane's `places` (#832). */
  places: undefined as unknown,
  /** The last pane's `onController`. */
  onController: undefined as undefined | ((c: unknown) => void),
  /** The last pane's `onLoadError` (#891). */
  onLoadError: undefined as undefined | ((failed: boolean) => void),
  /** Whether the mock pane reports an open failure (#891). */
  loadError: false,
  /** The last Find query the pane was given (#879). */
  findQuery: undefined as string | undefined,
  /** Pending edits forwarded to NotebookPane (#123, #249). */
  pendingEdits: undefined as readonly PendingEdit[] | undefined,
  /** Resolve-edit callback forwarded to NotebookPane (#123, #249). */
  onResolveEdit: undefined as undefined | ((id: string, decision: EditDecision) => void),
  /** Stands in for the examples' copy when a test sets it. */
  copyExamples: undefined as
    | undefined
    | ((
        contents: unknown,
        dir: string,
        specs?: unknown,
        mounts?: readonly { name: string; writable: boolean }[] | null,
      ) => Promise<string>),
  /** Stands in for `addExamples` when a test sets it. */
  addExamples: undefined as
    | undefined
    | ((
        contents: unknown,
        dir: string,
        specs?: unknown,
        mounts?: readonly { name: string; writable: boolean }[] | null,
      ) => Promise<string | null>),
  /** Last `folder` passed to `paletteEntries` (#465). */
  paletteFolder: undefined as string | undefined,
  /** Lazy agent-runtime factory spy (#123). */
  createAgentSession: vi.fn<(options: unknown) => AgentSessionHandle>(),
}));

vi.mock('./lib/agent-runtime', () => ({
  createAgentSession: (options: unknown) => mocks.createAgentSession(options),
}));

vi.mock('./lib/parquet', async importOriginal => {
  const actual = await importOriginal<typeof import('./lib/parquet')>();
  return {
    ...actual,
    openEngine: ((...args: Parameters<typeof actual.openEngine>) =>
      mocks.openEngine
        ? mocks.openEngine()
        : actual.openEngine(...args)) as typeof actual.openEngine,
  };
});
vi.mock('./lib/examples', async importOriginal => {
  const real = await importOriginal<typeof import('./lib/examples')>();
  return {
    ...real,
    copyExamples: ((...args: Parameters<typeof real.copyExamples>) =>
      mocks.copyExamples
        ? mocks.copyExamples(...args)
        : real.copyExamples(...args)) as typeof real.copyExamples,
    addExamples: ((...args: Parameters<typeof real.addExamples>) =>
      mocks.addExamples
        ? mocks.addExamples(...args)
        : real.addExamples(...args)) as typeof real.addExamples,
  };
});

vi.mock('./lib/palette', async importOriginal => {
  const real = await importOriginal<typeof import('./lib/palette')>();
  return {
    ...real,
    paletteEntries: ((ctx: Parameters<typeof real.paletteEntries>[0]) => {
      mocks.paletteFolder = ctx.folder;
      return real.paletteEntries(ctx);
    }) as typeof real.paletteEntries,
  };
});

vi.mock('./lib/backends', async importOriginal => ({
  ...(await importOriginal<object>()),
  connect: mocks.connect,
  signedInHere: mocks.signedInHere,
}));

vi.mock('./lib/host-grants', async importOriginal => ({
  ...(await importOriginal<object>()),
  loadHostGrants: mocks.loadHostGrants,
}));

// The data view's own tests render the real one (and JupyterLab's JSON viewer).
vi.mock('./components/DataPane', () => ({
  DataPane: ({ path, onOpenAsText }: { path: string; onOpenAsText?(): void }) => (
    <div data-testid="data-pane" data-path={path}>
      {onOpenAsText && <button onClick={onOpenAsText}>Open as Text</button>}
    </div>
  ),
}));

// The console's own tests render the real one, against a stand-in DuckDB.
vi.mock('./components/DuckdbConsole', async () => {
  const { useState } = await import('react');
  let mounts = 0;
  return {
    DuckdbConsole: ({
      folder,
      id,
      name,
      onRename,
      onOpenConsole,
      onOpenNotebook,
    }: {
      folder: string;
      id: string;
      name: string;
      onRename(n: string): void;
      onOpenConsole(id: string): void;
      onOpenNotebook(p: string): void;
    }) => {
      // Which console this is: a new one counts up, a re-render keeps it.
      const [mount] = useState(() => ++mounts);
      return (
        <div
          data-testid="duck-console"
          data-folder={folder}
          data-mount={mount}
          data-id={id}
          data-name={name}
        >
          <button onClick={() => onRename('Renamed')}>Rename console</button>
          <button onClick={() => onOpenConsole('past')}>Open past</button>
          <button onClick={() => onOpenNotebook('duckdb-console.ipynb')}>Open exported</button>
        </div>
      );
    },
  };
});

vi.mock('./components/NotebookPane', async () => {
  const { useEffect } = await import('react');
  return {
    NotebookPane: ({
      path,
      places,
      findQuery,
      pendingEdits,
      onResolveEdit,
      onController,
      onLoadError,
      onRenamed,
    }: {
      path: string;
      places?: unknown;
      findQuery?: string;
      pendingEdits?: readonly PendingEdit[];
      onResolveEdit?(id: string, decision: EditDecision): void;
      onController(c: unknown): void;
      onLoadError?(failed: boolean): void;
      onRenamed?(from: string, to: string): void;
    }) => {
      mocks.panePaths.push(path);
      mocks.places = places;
      mocks.onRenamed = onRenamed;
      mocks.onController = onController;
      mocks.onLoadError = onLoadError;
      mocks.findQuery = findQuery;
      mocks.pendingEdits = pendingEdits;
      mocks.onResolveEdit = onResolveEdit;
      useEffect(() => {
        onLoadError?.(mocks.loadError);
      }, [path, onLoadError]);
      useEffect(() => {
        if (mocks.controller) {
          const name = path.split('/').pop();
          onController({
            name,
            status: 'idle',
            trusted: true,
            hostWants: () => [],
            recordedParams: () => '{"day": "mon"}',
            ...mocks.controller,
            path,
          });
        }
      }, [path, onController]);
      mocks.onPaneRender?.();
      return <div data-testid="pane">{path}</div>;
    },
  };
});

const { App } = await import('./App');
const { resetOnboardingForTests } = await import('./lib/onboarding');
const { resetStorageNoticeForTests } = await import('./lib/storage-notice');

beforeEach(() => {
  mocks.controller = undefined;
  mocks.pendingEdits = undefined;
  mocks.onResolveEdit = undefined;
  mocks.createAgentSession.mockReset();
  mocks.onLoadError = undefined;
  mocks.loadError = false;
  mocks.onPaneRender = undefined;
  mocks.findQuery = undefined;
  mocks.copyExamples = undefined;
  mocks.addExamples = undefined;
  mocks.paletteFolder = undefined;
  mocks.panePaths = [];
  mocks.signedInHere.mockReset().mockResolvedValue(false);
  localStorage.clear();
  resetAgentStorageKeysForTests();
  resetOnboardingForTests();
  resetStorageNoticeForTests();
  sessionStorage.clear();
  history.replaceState(null, '', '/');
  document.title = 'Ganymede';
  vi.restoreAllMocks();
  vi.stubGlobal(
    'matchMedia',
    vi.fn(() => ({ matches: false, addEventListener() {}, removeEventListener() {} })),
  );
});

/**
 * Runs a page command that needs the backend, once the page has one.
 * `window.ganymede` is up before the fake backend's connect resolves, and
 * until then such a command returns false and does nothing, so a slow run
 * could see false on the first call (#1338). It tries again until it's true.
 */
async function commandOnceConnected(name: string, arg?: string) {
  await waitFor(async () => expect(await window.ganymede!.command(name, arg)).toBe(true));
}

/**
 * Waits until the page has its backend, for a test whose first commands
 * can't be retried (they run at once on purpose, or stay pending). Clearing
 * the recent files needs the backend and changes nothing in a test that
 * has none (#1338).
 */
async function waitForBackend() {
  await commandOnceConnected('clear-recents');
}

describe('App', () => {
  it('shows the start screen, not the sheet, on first start (#815)', async () => {
    render(<App />);
    expect(await screen.findByRole('button', { name: 'Try a Notebook' })).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Open a Notebook…' })).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Connect to a Server…' })).toBeInTheDocument();
    expect(screen.queryByText('Where should kernels run?')).not.toBeInTheDocument();
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    expect(mocks.connect).not.toHaveBeenCalled();
  });

  it('opens the sheet from Connect to a Server…, and Cancel goes back to the start screen', async () => {
    render(<App />);
    await userEvent.click(await screen.findByRole('button', { name: 'Connect to a Server…' }));
    expect(await screen.findByText('Where should kernels run?')).toBeInTheDocument();
    await userEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(screen.queryByText('Where should kernels run?')).not.toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Try a Notebook' })).toBeInTheDocument();
    // Escape too, and the focus goes back to the button that opened it.
    const connect = screen.getByRole('button', { name: 'Connect to a Server…' });
    connect.focus();
    await userEvent.keyboard('{Enter}');
    expect(await screen.findByText('Where should kernels run?')).toBeInTheDocument();
    await userEvent.keyboard('{Escape}');
    expect(screen.queryByText('Where should kernels run?')).not.toBeInTheDocument();
    expect(connect).toHaveFocus();
    expect(mocks.connect).not.toHaveBeenCalled();
  });

  it('connects with a token from the page URL and removes it from the URL', async () => {
    history.replaceState(null, '', '/?token=abc&x=1');
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    render(<App />);

    expect(mocks.connect).toHaveBeenCalledWith({ kind: 'ganymede', url: '', token: 'abc' });
    expect(window.location.search).toBe('?x=1');
    expect(await screen.findByText('Io')).toBeInTheDocument();
    expect(screen.queryByText('Where should kernels run?')).not.toBeInTheDocument();
    // Remembered for next time, the token only for this tab.
    expect(JSON.parse(localStorage.getItem('ganymede-ui:backend')!)).toEqual({
      kind: 'ganymede',
      url: '',
    });
    expect(sessionStorage.getItem('ganymede-ui:token')).toBe('abc');
  });

  it('says it is connecting, not Connect…, in its first frame', () => {
    // The Mac app's page. Effects run after the first paint, so before the
    // connection started it showed a bare Connect… screen, then the welcome.
    history.replaceState(null, '', '/?kernels=server&chrome=native');
    const first = renderToStaticMarkup(<App />);
    expect(first).toContain('Connecting…');
    expect(first).not.toContain('Connect…<');
  });

  it('keeps the token from the page URL under StrictMode', async () => {
    history.replaceState(null, '', '/?token=abc');
    mocks.connect.mockResolvedValue(fakeBackend(fakeServices().services));
    render(
      <StrictMode>
        <App />
      </StrictMode>,
    );
    await waitFor(() => expect(mocks.connect).toHaveBeenCalled());
    for (const [config] of mocks.connect.mock.calls) {
      expect(config).toEqual({ kind: 'ganymede', url: '', token: 'abc' });
    }
    expect(window.location.search).toBe('');
  });

  it('runs kernels in the page when the URL asks for it', async () => {
    history.replaceState(null, '', '/?kernels=page');
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    render(<App />);

    expect(mocks.connect).toHaveBeenCalledWith({
      kind: 'ganymede',
      url: '',
      token: '',
      kernels: 'page',
    });
    expect(window.location.search).toBe('');
    expect(await screen.findByText('Io')).toBeInTheDocument();
  });

  it('opens the notebook the URL names, in its folder, with the sidebar closed', async () => {
    history.replaceState(null, '', '/?kernels=server&open=%2Fwork%2FOrbits.ipynb');
    const fake = fakeServices({
      '': [{ name: 'work', type: 'directory' }],
      work: [{ name: 'Orbits.ipynb', type: 'notebook' }],
    });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    const { container } = render(<App />);

    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('work/Orbits.ipynb'));
    // `kernels` is gone; `open` names the open notebook, for a reload. Set
    // by an effect, which can run after the pane shows the file.
    await waitFor(() => expect(window.location.search).toBe('?open=work%2FOrbits.ipynb'));
    expect(document.title).toBe('Orbits');
    expect(container.querySelector('.window')).toHaveClass('sidebar-collapsed');
    // The sidebar lists the notebook's folder.
    expect(await screen.findByRole('button', { name: 'work' })).toBeInTheDocument();
    expect(fake.contents.get).toHaveBeenCalledWith('work', { content: true });
  });

  it('tells the Mac app which notebook is open and if it has unsaved edits, and saves for it', async () => {
    const posted: unknown[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: { document: { postMessage: (m: unknown) => posted.push(m) } },
    });
    const save = vi.fn(async () => true);
    mocks.controller = { dirty: true, save };
    history.replaceState(null, '', '/?kernels=server&open=work/Orbits.ipynb');
    mocks.connect.mockResolvedValue(
      fakeBackend(
        fakeServices({ '': [], work: [{ name: 'Orbits.ipynb', type: 'notebook' }] }).services,
      ),
    );
    render(<App />);

    await waitFor(() => expect(posted).toContainEqual({ path: 'work/Orbits.ipynb', dirty: true }));
    expect(posted[0]).toEqual({ path: null, dirty: false });
    expect(await window.ganymede!.save()).toBe(true);
    expect(save).toHaveBeenCalled();
    vi.unstubAllGlobals();
  });

  it('leaves the sidebar and toolbar to the app with chrome=native', async () => {
    history.replaceState(null, '', '/?kernels=server&chrome=native&open=Io.ipynb');
    mocks.connect.mockResolvedValue(
      fakeBackend(fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] }).services),
    );
    const { container } = render(<App />);
    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('Io.ipynb'));
    expect(container.querySelector('.window')).toHaveClass('chrome-native');
    expect(container.querySelector('aside.sidebar')).toBeNull();
    expect(container.querySelector('header.toolbar')).toBeNull();
    // `search-files` is the page's own sidebar's; the app draws its own (#1168).
    expect(await window.ganymede!.command('search-files')).toBe(false);
    // Kept for a reload.
    expect(new URLSearchParams(window.location.search).get('chrome')).toBe('native');
  });

  it('tells the app when a notebook asks for more than its grant', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    mocks.loadHostGrants.mockResolvedValue({
      path: 'Io.ipynb',
      grant: {},
      defaults: { read: [''], edit_self: true, run: [] },
    });
    mocks.controller = {
      dirty: false,
      save: vi.fn(async () => true),
      hostWants: () => ['notebooks.read', 'notebooks.run'],
    };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await waitFor(() =>
      expect(states.at(-1)).toMatchObject({ path: 'Io.ipynb', accessWanted: ['notebooks.run'] }),
    );
    expect(mocks.loadHostGrants).toHaveBeenCalledWith(expect.anything(), 'Io.ipynb');
  });

  // The grants of a machine are the machine's, read in its window through
  // the app's mount (#868).
  it('reads a machine’s notebook grant in its window (#868)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    mocks.loadHostGrants.mockResolvedValue({
      path: 'Io.ipynb',
      grant: {},
      defaults: { read: [''], edit_self: true, run: [] },
    });
    mocks.controller = {
      dirty: false,
      save: vi.fn(async () => true),
      hostWants: () => ['notebooks.run'],
    };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockImplementation(async c => fakeBackend(fake.services, c));
    history.replaceState(null, '', '/?machine=mini-1&machine_name=m4mini&open=Io.ipynb');
    render(<App />);
    expect(await screen.findByTitle('Notebook Access: asks for notebooks.run')).toBeInTheDocument();
    const [asked, path] = mocks.loadHostGrants.mock.calls.at(-1) as [
      { config: { machine?: string } },
      string,
    ];
    expect(asked.config.machine).toBe('mini-1');
    expect(path).toBe('Io.ipynb');
    await waitFor(() =>
      expect(states.at(-1)).toMatchObject({
        hostGrants: true,
        accessWanted: ['notebooks.run'],
      }),
    );
    vi.unstubAllGlobals();
  });

  // An app whose bundled server predates ganymede#973 answers 404 for the
  // grant: its mount doesn't forward api/host/grants. Notebook Access still
  // opens, and the sheet says the app needs a newer version; the padlock
  // shows nothing (#868).
  it('opens a machine’s Notebook Access when its mount has no route (#868)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    mocks.loadHostGrants.mockRejectedValue(
      new NoGrantsRoute(
        'Notebook access on a connected machine needs a newer version of this app.',
      ),
    );
    mocks.controller = {
      dirty: false,
      save: vi.fn(async () => true),
      hostWants: () => ['notebooks.run'],
    };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockImplementation(async c => fakeBackend(fake.services, c));
    history.replaceState(null, '', '/?machine=mini-1&machine_name=m4mini&open=Io.ipynb');
    render(<App />);
    await waitFor(() =>
      expect(states.at(-1)).toMatchObject({ hostGrants: true, accessWanted: [] }),
    );
    // Quiet: the grant never said the notebook asks for more.
    expect(screen.queryByTitle(/^Notebook Access: asks for/)).toBeNull();
    // The app's own menu item, as its menu runs it, opens the sheet.
    expect(await window.ganymede!.command('notebook-access')).toBe(true);
    expect(
      await screen.findByText(
        'Notebook access on a connected machine needs a newer version of this app.',
      ),
    ).toBeInTheDocument();
    vi.unstubAllGlobals();
  });

  // The probe's answer decides: a machine's window is dimmed, and keeps its
  // padlock quiet, until the app has checked the open notebook's grant (#868).
  it('dims a machine’s Notebook Access until its grant probe answers (#868)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    let answer: ((grants: unknown) => void) | undefined;
    mocks.loadHostGrants.mockReturnValue(new Promise(resolve => (answer = resolve)));
    mocks.controller = {
      dirty: false,
      save: vi.fn(async () => true),
      hostWants: () => [],
    };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockImplementation(async c => fakeBackend(fake.services, c));
    history.replaceState(null, '', '/?machine=mini-1&machine_name=m4mini&open=Io.ipynb');
    render(<App />);
    await waitFor(() => expect(mocks.loadHostGrants).toHaveBeenCalled());
    await act(async () => {});
    // No `wants`, and the probe still runs for a machine: until it answers,
    // the machine isn't one that can be edited.
    expect(states.at(-1)).toMatchObject({ hostGrants: false });
    await act(async () =>
      answer?.({
        path: 'Io.ipynb',
        grant: {},
        defaults: { read: [''], edit_self: true, run: [] },
      }),
    );
    await waitFor(() => expect(states.at(-1)).toMatchObject({ hostGrants: true }));
    vi.unstubAllGlobals();
  });

  // The palette's Notebook Access follows the same answer: it can't be
  // picked while the app checks the machine's grant, and can once it has
  // (#868).
  it('dims the palette’s Notebook Access until a machine’s probe answers (#868)', async () => {
    let answer: ((grants: unknown) => void) | undefined;
    mocks.loadHostGrants.mockReturnValue(new Promise(resolve => (answer = resolve)));
    mocks.controller = {
      dirty: false,
      save: vi.fn(async () => true),
      hostWants: () => [],
    };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockImplementation(async c => fakeBackend(fake.services, c));
    history.replaceState(null, '', '/?machine=mini-1&machine_name=m4mini&open=Io.ipynb');
    render(<App />);
    await waitFor(() => expect(mocks.loadHostGrants).toHaveBeenCalled());
    expect(await window.ganymede!.command('command-palette')).toBe(true);
    const palette = await screen.findByRole('dialog', { name: 'Command palette' });
    const entry = () => within(palette).getByRole('option', { name: /Notebook Access/ });
    await waitFor(() => expect(entry()).toHaveAttribute('aria-disabled', 'true'));
    await act(async () =>
      answer?.({
        path: 'Io.ipynb',
        grant: {},
        defaults: { read: [''], edit_self: true, run: [] },
      }),
    );
    await waitFor(() => expect(entry()).not.toHaveAttribute('aria-disabled'));
  });

  it('marks device kernels in the command palette (#469)', async () => {
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    (fake.services.kernelspecs.specs!.kernelspecs as Record<string, unknown>)['cdp-browser'] = {
      name: 'cdp-browser',
      display_name: 'TypeScript (in app)',
      language: 'typescript',
      argv: [],
      resources: {},
      metadata: { capabilities: { device: true } },
    };
    mocks.controller = {
      dirty: false,
      save: vi.fn(async () => true),
    };
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await waitFor(() => expect(window.ganymede).toBeDefined());
    expect(await window.ganymede!.command('command-palette')).toBe(true);
    const palette = await screen.findByRole('dialog', { name: 'Command palette' });
    const deviceOption = within(palette).getByRole('option', {
      name: 'Change Kernel to TypeScript (in app), offers the device API',
    });
    expect(deviceOption).toHaveTextContent('Change Kernel to TypeScript (in app) ◆');
    expect(deviceOption).toHaveAttribute('title', 'offers the device API');
    expect(
      within(palette).getByRole('option', { name: /Change Kernel to Python 3/ }),
    ).not.toHaveAttribute('title');
  });

  it('tells the app the notebook’s title, for its window (#867)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    mocks.controller = {
      title: 'Io moons',
      dirty: false,
      save: vi.fn(async () => true),
    };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await waitFor(() =>
      expect(states.at(-1)).toMatchObject({ path: 'Io.ipynb', title: 'Io moons' }),
    );
    // With no notebook open, the state says so, and has no title either.
    expect(states.some(s => s.path === null && s.title === null)).toBe(true);
  });

  it('leaves Find waiting while a notebook is still opening, then shows its matches (#891)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    const fake = fakeServices({
      '': [
        { name: 'Io.ipynb', type: 'notebook' },
        { name: 'Europa.ipynb', type: 'notebook' },
      ],
    });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await waitFor(() => expect(states.at(-1)).toMatchObject({ path: 'Io.ipynb' }));
    const run = window.ganymede!.command;
    expect(await run('find-in-notebook', '  volcano ')).toBe(true);
    // While Io is still opening (no controller and no load error), App answers null
    // so the Find tab keeps "Searching…" instead of flashing "No matches".
    await waitFor(() => expect(mocks.findQuery).toBe('volcano'));
    expect(states.at(-1)!.notebookFind).toBeNull();

    // Switching from a failed notebook to another opening notebook clears the empty answer.
    act(() => mocks.onLoadError?.(true));
    await waitFor(() =>
      expect(states.at(-1)!.notebookFind).toEqual({ query: 'volcano', matches: [], more: 0 }),
    );
    expect(await run('open', 'Europa.ipynb')).toBe(true);
    await waitFor(() => expect(states.at(-1)).toMatchObject({ path: 'Europa.ipynb' }));
    expect(states.at(-1)!.notebookFind).toBeNull();
  });

  it('answers the Find tab with nothing found once opening has failed (#891)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    mocks.loadError = true;
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await waitFor(() => expect(states.at(-1)).toMatchObject({ path: 'Io.ipynb' }));
    expect(states.at(-1)!.notebookFind).toBeNull();
    const run = window.ganymede!.command;
    expect(await run('find-in-notebook', '  volcano ')).toBe(true);
    await waitFor(() =>
      expect(states.at(-1)!.notebookFind).toEqual({ query: 'volcano', matches: [], more: 0 }),
    );
    // Retrying clears the failure so Find waits again until the retry settles.
    act(() => mocks.onLoadError?.(false));
    await waitFor(() => expect(states.at(-1)!.notebookFind).toBeNull());
    act(() => mocks.onLoadError?.(true));
    await waitFor(() =>
      expect(states.at(-1)!.notebookFind).toEqual({ query: 'volcano', matches: [], more: 0 }),
    );
    expect(await run('find-in-notebook', '')).toBe(true);
    await waitFor(() => expect(states.at(-1)!.notebookFind).toBeNull());
  });

  it('tells the app the notebook’s language, for its window’s chip (#867)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    mocks.controller = {
      kernelName: 'python3',
      // The file's own language, which the running kernel's kernelspec
      // answers before it does.
      language: 'julia',
      dirty: false,
      save: vi.fn(async () => true),
    };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await waitFor(() =>
      expect(states.at(-1)).toMatchObject({ path: 'Io.ipynb', kernelLanguage: 'python' }),
    );
  });

  it('posts the room’s server-stopped value as it is, and leaves it out when there is none (#1464)', async () => {
    for (const reported of [false, undefined]) {
      cleanup();
      const states: Record<string, unknown>[] = [];
      vi.stubGlobal('webkit', {
        messageHandlers: {
          state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
        },
      });
      mocks.controller = {
        kernelName: 'python3',
        serverStopped: reported,
        dirty: false,
        save: vi.fn(async () => true),
      };
      const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
      mocks.connect.mockResolvedValue(fakeBackend(fake.services));
      history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
      render(<App />);
      await waitFor(() =>
        expect(states.at(-1)).toMatchObject({ path: 'Io.ipynb', kernel: 'python3' }),
      );
      // `false` (the room is live) is not "no news": it reaches the app.
      expect(states.at(-1)!.serverStopped).toBe(reported);
    }
  });

  it('falls back to the notebook’s own language when no kernelspec names one (#867)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    // A kernel the file asks for that isn't installed: no kernelspec to ask.
    mocks.controller = {
      missingKernel: 'Julia 1.11',
      language: 'julia',
      dirty: false,
      save: vi.fn(async () => true),
    };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await waitFor(() =>
      expect(states.at(-1)).toMatchObject({ path: 'Io.ipynb', kernelLanguage: 'julia' }),
    );
    // With no notebook open, no language either.
    expect(states.some(s => s.path === null && s.kernelLanguage === null)).toBe(true);
  });

  it('runs the app’s commands and tells it what to show', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    const runAll = vi.fn(async () => {});
    const clearOutputs = vi.fn();
    const restartAndRunAll = vi.fn(async () => {});
    const exportAs = vi.fn(async () => {});
    const changeCellType = vi.fn();
    const command = vi.fn((id: string) => id === 'move-up');
    const discard = vi.fn();
    const rename = vi.fn(async () => true);
    const goToCell = vi.fn((i: number) => i < 3);
    const goToDefinition = vi.fn(async () => true);
    const renameSymbol = vi.fn(async (name?: string) => name !== 'refused');
    mocks.controller = {
      discard,
      rename,
      goToCell,
      goToDefinition,
      renameSymbol,
      outline: [{ level: 1, text: 'Io', cell: 2, ran: true }],
      activeCell: 2,
      cellCount: 14,
      ranCellCount: 12,
      // The Mac app's Find results (#879), posted in the state.
      notebookFind: {
        query: 'volcano',
        matches: [{ cell: 2, heading: 'Io', snippet: 'volcano = 2' }],
        more: 1,
      },
      dirty: false,
      save: vi.fn(async () => true),
      runAll,
      clearOutputs,
      restartAndRunAll,
      exportAs,
      changeCellType,
      command,
      kernelName: 'python3',
      kernelVersionLine: 'cdp-kernel 0.14.0 · node 24.11.0',
      cellType: 'code',
      isJournal: true,
      journal: true,
      locked: true,
      saveAttention: true,
      saving: true,
      offlineEdits: true,
      serverStopped: true,
      saveUnconfirmed: true,
      reviewRecovery: vi.fn(),
    };
    const fake = fakeServices({
      '': [
        { name: 'Io.ipynb', type: 'notebook' },
        { name: 'Europa.ipynb', type: 'notebook' },
      ],
    });
    (fake.services.kernelspecs.specs!.kernelspecs as Record<string, unknown>)['cdp-browser'] = {
      name: 'cdp-browser',
      display_name: 'TypeScript (in app)',
      language: 'typescript',
      argv: [],
      resources: {},
      metadata: { capabilities: { device: true } },
    };
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await waitFor(() =>
      expect(states.at(-1)).toMatchObject({
        path: 'Io.ipynb',
        // No metadata.title (#867): the app's window falls back to the file.
        title: null,
        status: 'idle',
        kernel: 'python3',
        kernelDisplayName: 'Python 3',
        // The running kernel's kernelspec names the language (#867).
        kernelLanguage: 'python',
        kernelVersionLine: 'cdp-kernel 0.14.0 · node 24.11.0',
        cellType: 'code',
        // Which view shows, for the app's View as Journal (#724).
        journal: true,
        isJournal: true,
        // Saving locked by a change on disk, for the status line (#812).
        locked: true,
        saveAttention: true,
        saving: true,
        offlineEdits: true,
        // The room's machine server is stopped, for the sidebar caption (#1464).
        serverStopped: true,
        saveUnconfirmed: true,
        kernels: [
          { name: 'python3', displayName: 'Python 3', device: false },
          { name: 'cdp-browser', displayName: 'TypeScript (in app)', device: true },
        ],
        outline: [{ level: 1, text: 'Io', cell: 2, ran: true }],
        activeCell: 2,
        cellCount: 14,
        // The notebook has opened, so commands can act on it (#1211).
        notebookOpen: true,
        ranCellCount: 12,
        notebookFind: {
          query: 'volcano',
          matches: [{ cell: 2, heading: 'Io', snippet: 'volcano = 2' }],
          more: 1,
        },
      }),
    );

    const run = window.ganymede!.command;
    // The app's Outline (#212).
    expect(await run('go-to-cell', '2')).toBe(true);
    expect(goToCell).toHaveBeenCalledWith(2);
    expect(await run('go-to-cell', '7')).toBe(false);
    expect(await run('go-to-cell', 'one')).toBe(false);
    expect(await run('go-to-cell')).toBe(false);
    expect(goToCell).toHaveBeenCalledTimes(2);
    // The palette's Go to Cell… counts from 1 (#1168).
    expect(await run('go-to-cell-number', '3')).toBe(true);
    expect(goToCell).toHaveBeenLastCalledWith(2);
    expect(await run('go-to-cell-number', ' 1 ')).toBe(true);
    expect(goToCell).toHaveBeenLastCalledWith(0);
    for (const bad of ['0', '15', '-1', '1.5', '1e1', '+2', 'one', '']) {
      expect(await run('go-to-cell-number', bad), bad).toBe(false);
    }
    expect(await run('go-to-cell-number')).toBe(false);
    expect(goToCell).toHaveBeenCalledTimes(4);
    // The Mac app's Find tab asks the page's cells (#879).
    expect(await run('find-in-notebook', '  volcano  ')).toBe(true);
    await waitFor(() => expect(mocks.findQuery).toBe('volcano'));
    expect(await run('find-in-notebook', '')).toBe(true);
    await waitFor(() => expect(mocks.findQuery).toBe(''));
    // Go to definition and rename through the kernel's language service (#676).
    expect(await run('go-to-definition')).toBe(true);
    expect(goToDefinition).toHaveBeenCalledTimes(1);
    expect(await run('rename-symbol', 'sum')).toBe(true);
    expect(renameSymbol).toHaveBeenLastCalledWith('sum');
    expect(await run('rename-symbol')).toBe(true);
    expect(renameSymbol).toHaveBeenLastCalledWith(undefined);
    expect(await run('review-recovery')).toBe(true);
    expect(mocks.controller.reviewRecovery).toHaveBeenCalledTimes(1);
    expect(await run('rename-symbol', 'refused')).toBe(false);
    expect(await run('run-all')).toBe(true);
    expect(runAll).toHaveBeenCalled();
    expect(await run('clear-outputs')).toBe(true);
    expect(clearOutputs).toHaveBeenCalledOnce();
    // The app's Restart & Run All (#812).
    expect(await run('restart-run-all')).toBe(true);
    expect(restartAndRunAll).toHaveBeenCalledOnce();
    expect(await run('export', 'markdown')).toBe(true);
    expect(exportAs).toHaveBeenCalledWith('markdown');
    expect(await run('export', 'pdf')).toBe(false);
    expect(await run('run-with-params')).toBe(true);
    const sheet = await screen.findByRole('dialog', { name: /with Parameters/ });
    expect(within(sheet).getByRole('textbox', { name: /Parameters/ })).toHaveValue(
      '{"day": "mon"}',
    );
    // The sheet starts the next time with what it last ran.
    Object.assign(fake.contents, {
      serverSettings: ServerConnection.makeSettings({ baseUrl: 'http://h/' }),
    });
    const request = vi
      .spyOn(ServerConnection, 'makeRequest')
      .mockResolvedValue(new Response(JSON.stringify({ status: 'ok', results: {} })));
    const params = within(sheet).getByRole('textbox', { name: /Parameters/ });
    await userEvent.clear(params);
    await userEvent.type(params, '{{"day": "tue"}');
    await userEvent.click(within(sheet).getByRole('button', { name: 'Run' }));
    await within(sheet).findByText('The run finished.');
    await userEvent.click(within(sheet).getByRole('button', { name: 'Done' }));
    request.mockRestore();
    expect(await run('run-with-params')).toBe(true);
    const again = await screen.findByRole('dialog', { name: /with Parameters/ });
    expect(within(again).getByRole('textbox', { name: /Parameters/ })).toHaveValue(
      '{\n  "day": "tue"\n}',
    );
    // A rename while the sheet is up keeps it, and its parameters follow.
    act(() => mocks.onRenamed!('Io.ipynb', 'Moon.ipynb'));
    expect(screen.getByRole('dialog', { name: /with Parameters/ })).toBe(again);
    act(() => mocks.onRenamed!('Moon.ipynb', 'Io.ipynb'));
    await userEvent.click(within(again).getByRole('button', { name: 'Cancel' }));
    expect(await run('cell-type', 'markdown')).toBe(true);
    expect(changeCellType).toHaveBeenCalledWith('markdown');
    expect(await run('cell-type', 'heading')).toBe(false);
    // The notebook's own commands, by their shortcut-table ids.
    expect(await run('move-up')).toBe(true);
    expect(await run('no-such-command')).toBe(false);
    // File › Rename: the page's own rename, which saves and keeps the kernel.
    expect(await run('rename', 'Callisto')).toBe(true);
    expect(rename).toHaveBeenCalledWith('Callisto');
    expect(await run('rename')).toBe(false);
    // An absolute path, as the Mac app passes it, is cleaned as `?open=` is.
    expect(await run('open', '/Europa.ipynb')).toBe(true);
    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent(/^Europa\.ipynb$/));
    // Closing the notebook closes its Run with Parameters sheet, which
    // stops a run.
    expect(await run('run-with-params')).toBe(true);
    await screen.findByRole('dialog', { name: /with Parameters/ });
    // Closed without saving: the app moved it to the Trash.
    expect(await run('close')).toBe(true);
    expect(discard).toHaveBeenCalled();
    await waitFor(() => expect(screen.queryByTestId('pane')).not.toBeInTheDocument());
    await waitFor(() =>
      expect(screen.queryByRole('dialog', { name: /with Parameters/ })).not.toBeInTheDocument(),
    );
    expect(await run('close')).toBe(false);
    expect(await run('show-shortcuts')).toBe(true);
    // The read-only overlay (#1170).
    expect(await screen.findByRole('dialog', { name: 'Keyboard Shortcuts' })).toBeInTheDocument();
    vi.unstubAllGlobals();
  });

  it('opens the app’s Settings at a tab instead of its own sheets (#332)', async () => {
    const asked: unknown[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: { settings: { postMessage: (m: unknown) => asked.push(m) } },
    });
    const fake = fakeServices({ '': [] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server');
    render(<App />);
    await waitFor(() => expect(window.ganymede).toBeDefined());
    const run = window.ganymede!.command;
    expect(await run('show-settings')).toBe(true);
    expect(await run('connect')).toBe(true);
    expect(asked).toEqual(['agent', 'kernels']);
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    // Help › Keyboard Shortcuts and H show the read-only overlay (#1170); its
    // Customize… is what opens Settings › Shortcuts.
    expect(await run('show-shortcuts')).toBe(true);
    await userEvent.click(
      within(await screen.findByRole('dialog', { name: 'Keyboard Shortcuts' })).getByRole(
        'button',
        { name: 'Customize…' },
      ),
    );
    expect(asked).toEqual(['agent', 'kernels', 'shortcuts']);
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    // Customize closed the overlay, so the next command opens it (#1248).
    expect(await run('show-shortcuts')).toBe(true);
    await userEvent.click(
      within(await screen.findByRole('dialog', { name: 'Keyboard Shortcuts' })).getByRole(
        'button',
        { name: 'Customize…' },
      ),
    );
    expect(asked).toEqual(['agent', 'kernels', 'shortcuts', 'shortcuts']);
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    vi.unstubAllGlobals();
  });

  it('opens the command palette with Ctrl+Shift+P, the toolbar and the app, and runs a command (#211)', async () => {
    const runAll = vi.fn(async () => {});
    mocks.controller = {
      dirty: false,
      save: vi.fn(async () => true),
      runAll,
      kernelName: 'python3',
    };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');

    fireEvent.keyDown(window, {
      key: 'P',
      code: 'KeyP',
      keyCode: 80,
      ctrlKey: true,
      shiftKey: true,
    });
    const palette = await screen.findByRole('dialog', { name: 'Command palette' });
    await userEvent.keyboard('run all{Enter}');
    expect(runAll).toHaveBeenCalled();
    expect(palette).not.toBeInTheDocument();

    await userEvent.click(screen.getByTitle('More'));
    await userEvent.click(screen.getByRole('menuitem', { name: 'Command Palette…' }));
    expect(await screen.findByRole('dialog', { name: 'Command palette' })).toBeInTheDocument();
    await userEvent.keyboard('{Escape}');
    expect(screen.queryByRole('dialog', { name: 'Command palette' })).not.toBeInTheDocument();

    expect(await window.ganymede!.command('command-palette')).toBe(true);
    expect(await screen.findByRole('dialog', { name: 'Command palette' })).toBeInTheDocument();
  });

  it('toggles the page’s sidebar and inspector with Ctrl+Alt+S and Ctrl+Alt+0, and lists them in the palette (#1166)', async () => {
    mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');

    const win = () => document.querySelector('.window')!;
    const collapsed = () => win().classList.contains('sidebar-collapsed');
    const before = collapsed();
    const ctrlAlt = { ctrlKey: true, altKey: true };
    fireEvent.keyDown(window, { key: 's', code: 'KeyS', keyCode: 83, ...ctrlAlt });
    expect(collapsed()).toBe(!before);
    fireEvent.keyDown(window, { key: 's', code: 'KeyS', keyCode: 83, ...ctrlAlt });
    expect(collapsed()).toBe(before);

    // The inspector opens on Variables, which the page draws.
    fireEvent.keyDown(window, { key: '0', code: 'Digit0', keyCode: 48, ...ctrlAlt });
    expect(screen.getByRole('complementary', { name: 'Variables' })).toBeInTheDocument();
    fireEvent.keyDown(window, { key: '0', code: 'Digit0', keyCode: 48, ...ctrlAlt });
    expect(screen.queryByRole('complementary', { name: 'Variables' })).not.toBeInTheDocument();

    // The palette lists them, labelled for what they would do next.
    expect(await window.ganymede!.command('command-palette')).toBe(true);
    const input = await screen.findByRole('combobox', { name: 'Command' });
    await userEvent.type(input, 'Sidebar');
    expect(await screen.findByRole('option', { name: /Show Sidebar/ })).toBeInTheDocument();
  });

  it('registers the app’s commands as shortcut rows, and keeps its key-only rows out of the palette (#1169)', async () => {
    const postAppCommand = vi.fn();
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: vi.fn() },
        appCommand: { postMessage: postAppCommand },
      },
    });
    mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?chrome=native&kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');

    const command = (id: string, label: string, keystroke: string, rebindable: boolean) => ({
      id,
      label,
      group: 'File',
      keys: '',
      enabled: true,
      keystroke,
      rebindable,
    });
    expect(problemWith('app:menu:open', ['Accel N'])).toBe('Not a shortcut.');
    expect(
      await window.ganymede!.command(
        'app-commands',
        JSON.stringify([
          command('menu:open', 'Open…', 'Accel O', true),
          command('key:fixed', 'Fixed Menu Key', 'Accel N', false),
        ]),
      ),
    ).toBe(true);
    // The rows are known now: a clash with the app's fixed key is refused.
    expect(problemWith('app:menu:open', ['Accel N'])).toMatch(/is already Fixed Menu Key\.$/);
    // The page tells the app the keys it has.
    expect(postAppCommand).toHaveBeenCalledWith({
      id: 'app-command-keys',
      keys: { 'menu:open': null },
    });

    // The palette lists the command, and not the key-only row.
    expect(await window.ganymede!.command('command-palette')).toBe(true);
    const input = await screen.findByRole('combobox', { name: 'Command' });
    await userEvent.type(input, 'Open…');
    expect(await screen.findByRole('option', { name: /Open…/ })).toBeInTheDocument();
    await userEvent.clear(input);
    await userEvent.type(input, 'Fixed Menu');
    expect(screen.queryByRole('option', { name: /Fixed Menu Key/ })).not.toBeInTheDocument();
    registerAppCommands([]);
  });

  it('runs the app’s own View commands from the palette, and binds no page toggles, in the Apple apps (#1166)', async () => {
    const postAppCommand = vi.fn();
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: vi.fn() },
        appCommand: { postMessage: postAppCommand },
      },
    });
    mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?chrome=native&kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');

    // The app's list takes the place of the page's own two.
    expect(
      await window.ganymede!.command(
        'app-commands',
        JSON.stringify([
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
            keys: '⌥⌘0',
            enabled: true,
          },
        ]),
      ),
    ).toBe(true);
    expect(await window.ganymede!.command('app-commands', 'not an array')).toBe(false);
    expect(await window.ganymede!.command('command-palette')).toBe(true);
    const input = await screen.findByRole('combobox', { name: 'Command' });
    await userEvent.type(input, 'Sidebar');
    expect(screen.queryByRole('option', { name: /Show Sidebar/ })).not.toBeInTheDocument();
    await userEvent.click(await screen.findByRole('option', { name: /Hide Sidebar/ }));
    expect(postAppCommand).toHaveBeenCalledWith({ id: 'toggle-sidebar' });

    // Only the app's inspector row: the page's own would open the web panel.
    expect(await window.ganymede!.command('command-palette')).toBe(true);
    await userEvent.type(await screen.findByRole('combobox', { name: 'Command' }), 'Inspector');
    const rows = await screen.findAllByRole('option', { name: /Inspector/ });
    expect(rows).toHaveLength(1);
    await userEvent.click(rows[0]!);
    expect(postAppCommand).toHaveBeenCalledWith({ id: 'toggle-inspector' });

    // There the keys are the app's: the page's own are not bound.
    const win = document.querySelector('.window')!;
    const collapsed = win.classList.contains('sidebar-collapsed');
    fireEvent.keyDown(screen.getByTestId('pane'), {
      key: 's',
      code: 'KeyS',
      keyCode: 83,
      ctrlKey: true,
      altKey: true,
    });
    expect(win.classList.contains('sidebar-collapsed')).toBe(collapsed);
    // Nor the inspector's: no page panel opens, and the cell keeps the key.
    const zero = createEvent.keyDown(screen.getByTestId('pane'), {
      key: '0',
      code: 'Digit0',
      keyCode: 48,
      ctrlKey: true,
      altKey: true,
    });
    fireEvent(screen.getByTestId('pane'), zero);
    expect(zero.defaultPrevented).toBe(false);
    expect(screen.queryByRole('complementary', { name: 'Variables' })).not.toBeInTheDocument();
  });

  it('lists the app’s Zen mode and toolbar commands by state, and runs them (#1173)', async () => {
    const postAppCommand = vi.fn();
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: vi.fn() },
        appCommand: { postMessage: postAppCommand },
      },
    });
    mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?chrome=native&kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');

    const list = (zen: boolean, toolbar: boolean) =>
      JSON.stringify([
        {
          id: 'toggle-zen',
          label: zen ? 'Exit Zen Mode' : 'Enter Zen Mode',
          group: 'View',
          keys: '⌃⌘Z',
          enabled: true,
        },
        {
          id: 'toggle-toolbar',
          label: toolbar ? 'Hide Toolbar' : 'Show Toolbar',
          group: 'View',
          keys: '⌥⌘T',
          enabled: true,
        },
      ]);
    const find = async (query: string, name: RegExp) => {
      expect(await window.ganymede!.command('command-palette')).toBe(true);
      await userEvent.type(await screen.findByRole('combobox', { name: 'Command' }), query);
      return screen.findByRole('option', { name });
    };

    // Out of Zen mode, the toolbar showing.
    expect(await window.ganymede!.command('app-commands', list(false, true))).toBe(true);
    const enter = await find('Zen', /Enter Zen Mode/);
    expect(enter).toHaveTextContent('⌃⌘Z');
    expect(screen.queryByRole('option', { name: /Exit Zen Mode/ })).not.toBeInTheDocument();
    await userEvent.click(enter);
    expect(postAppCommand).toHaveBeenCalledWith({ id: 'toggle-zen' });
    const hide = await find('Toolbar', /Hide Toolbar/);
    expect(hide).toHaveTextContent('⌥⌘T');
    expect(screen.queryByRole('option', { name: /Show Toolbar/ })).not.toBeInTheDocument();
    await userEvent.click(hide);
    expect(postAppCommand).toHaveBeenCalledWith({ id: 'toggle-toolbar' });

    // In Zen mode, the toolbar hidden: the labels follow.
    postAppCommand.mockClear();
    expect(await window.ganymede!.command('app-commands', list(true, false))).toBe(true);
    const exit = await find('Zen', /Exit Zen Mode/);
    expect(exit).toHaveTextContent('⌃⌘Z');
    expect(screen.queryByRole('option', { name: /Enter Zen Mode/ })).not.toBeInTheDocument();
    await userEvent.click(exit);
    expect(postAppCommand).toHaveBeenCalledWith({ id: 'toggle-zen' });
    const show = await find('Toolbar', /Show Toolbar/);
    expect(show).toHaveTextContent('⌥⌘T');
    expect(screen.queryByRole('option', { name: /Hide Toolbar/ })).not.toBeInTheDocument();
    await userEvent.click(show);
    expect(postAppCommand).toHaveBeenCalledWith({ id: 'toggle-toolbar' });
  });

  it('asks the app for a fresh command list when the palette opens, and runs a menu command (#1167)', async () => {
    const postAppCommand = vi.fn();
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: vi.fn() },
        appCommand: { postMessage: postAppCommand },
      },
    });
    mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?chrome=native&kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');
    expect(postAppCommand).not.toHaveBeenCalledWith({ id: 'app-commands' });

    expect(
      await window.ganymede!.command(
        'app-commands',
        JSON.stringify([
          { id: 'menu:new-tab', label: 'New Tab', group: 'Window', keys: '⌘T', enabled: true },
        ]),
      ),
    ).toBe(true);
    expect(await window.ganymede!.command('command-palette')).toBe(true);
    await waitFor(() => expect(postAppCommand).toHaveBeenCalledWith({ id: 'app-commands' }));
    expect(postAppCommand).toHaveBeenCalledTimes(1);

    // The list it has shows, and a menu command runs by its whole id.
    await userEvent.type(await screen.findByRole('combobox', { name: 'Command' }), 'New Tab');
    await userEvent.click(await screen.findByRole('option', { name: /New Tab/ }));
    expect(postAppCommand).toHaveBeenCalledWith({ id: 'menu:new-tab' });
  });

  it('leaves AltGr’s } and ś to the cell, not the page’s toggles (#1166)', async () => {
    mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    const pane = await screen.findByTestId('pane');
    // Until the pane's controller has reached the window: the inspector needs
    // the open notebook, as its palette row does.
    await waitFor(() => expect(screen.getByRole('button', { name: 'Run Cell' })).toBeEnabled());
    const win = document.querySelector('.window')!;
    const collapsed = win.classList.contains('sidebar-collapsed');

    // AltGr+0 types } on a German layout, AltGr+S ś on a Polish one: Windows
    // reports AltGr as Ctrl+Alt, but neither is the page's binding.
    const brace = createEvent.keyDown(pane, {
      key: '}',
      code: 'Digit0',
      keyCode: 48,
      ctrlKey: true,
      altKey: true,
    });
    fireEvent(pane, brace);
    expect(brace.defaultPrevented).toBe(false);
    const acute = createEvent.keyDown(pane, {
      key: 'ś',
      code: 'KeyS',
      keyCode: 83,
      ctrlKey: true,
      altKey: true,
    });
    fireEvent(pane, acute);
    expect(acute.defaultPrevented).toBe(false);
    expect(win.classList.contains('sidebar-collapsed')).toBe(collapsed);
    expect(screen.queryByRole('complementary', { name: 'Variables' })).not.toBeInTheDocument();

    // The bindings themselves still work.
    const zero = createEvent.keyDown(pane, {
      key: '0',
      code: 'Digit0',
      keyCode: 48,
      ctrlKey: true,
      altKey: true,
    });
    fireEvent(pane, zero);
    expect(zero.defaultPrevented).toBe(true);
    expect(screen.getByRole('complementary', { name: 'Variables' })).toBeInTheDocument();
  });

  it('runs the page’s toggles on Ctrl+Alt on a Russian layout (#1183)', async () => {
    mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    const pane = await screen.findByTestId('pane');
    await waitFor(() => expect(screen.getByRole('button', { name: 'Run Cell' })).toBeEnabled());
    const win = document.querySelector('.window')!;
    const collapsed = win.classList.contains('sidebar-collapsed');

    // The physical S key reports ы, and a Cyrillic letter on another key is text.
    const text = createEvent.keyDown(pane, {
      key: 'ы',
      code: 'KeyD',
      keyCode: 68,
      ctrlKey: true,
      altKey: true,
    });
    fireEvent(pane, text);
    expect(text.defaultPrevented).toBe(false);
    const s = createEvent.keyDown(pane, {
      key: 'ы',
      code: 'KeyS',
      keyCode: 83,
      ctrlKey: true,
      altKey: true,
    });
    fireEvent(pane, s);
    expect(s.defaultPrevented).toBe(true);
    expect(win.classList.contains('sidebar-collapsed')).toBe(!collapsed);
  });

  it('runs the page’s Show Sidebar and Show Inspector from the palette (#1166)', async () => {
    mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    // A window opened on a notebook starts with the sidebar away.
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');
    const win = document.querySelector('.window')!;
    expect(win.classList.contains('sidebar-collapsed')).toBe(true);

    const openPalette = async () => {
      expect(await window.ganymede!.command('command-palette')).toBe(true);
      return screen.findByRole('combobox', { name: 'Command' });
    };
    let input = await openPalette();
    await userEvent.type(input, 'Sidebar');
    await userEvent.click(await screen.findByRole('option', { name: /Show Sidebar/ }));
    expect(win.classList.contains('sidebar-collapsed')).toBe(false);

    input = await openPalette();
    await userEvent.type(input, 'Inspector');
    await userEvent.click(await screen.findByRole('option', { name: /Show Inspector/ }));
    expect(await screen.findByRole('complementary', { name: 'Variables' })).toBeInTheDocument();
  });

  it('opens the sidebar on its file search and focuses the field with search-files (#1168)', async () => {
    mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');
    const win = document.querySelector('.window')!;
    expect(win.classList.contains('sidebar-collapsed')).toBe(true);

    expect(await window.ganymede!.command('search-files')).toBe(true);
    await waitFor(() => expect(win.classList.contains('sidebar-collapsed')).toBe(false));
    const field = await screen.findByRole('searchbox', { name: 'Search files' });
    await waitFor(() => expect(field).toHaveFocus());

    // The palette lists it on the page's own sidebar.
    expect(await window.ganymede!.command('command-palette')).toBe(true);
    await userEvent.type(await screen.findByRole('combobox', { name: 'Command' }), 'Search Files');
    expect(await screen.findByRole('option', { name: /Search Files/ })).toBeInTheDocument();
  });

  it('refuses search-files before a backend connects (#1168)', async () => {
    mocks.connect.mockReturnValue(new Promise(() => {}));
    history.replaceState(null, '', '/?kernels=server');
    render(<App />);
    await waitFor(() => expect(window.ganymede).toBeDefined());
    expect(await window.ganymede!.command('search-files')).toBe(false);
  });

  it('selects a machine sidebar’s Search tab and focuses its field with search-files (#1168)', async () => {
    mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockImplementation(async c => fakeBackend(fake.services, c));
    history.replaceState(null, '', '/?machine=mini-1&machine_name=m4mini&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');
    const files = await screen.findByRole('tab', { name: 'Files' });
    expect(files).toHaveAttribute('aria-selected', 'true');

    expect(await window.ganymede!.command('search-files')).toBe(true);
    await waitFor(() =>
      expect(screen.getByRole('tab', { name: 'Search' })).toHaveAttribute('aria-selected', 'true'),
    );
    const field = await screen.findByRole('searchbox', { name: 'Search files' });
    await waitFor(() => expect(field).toHaveFocus());
  });

  describe('palette entries that follow the page’s state (#1168)', () => {
    const openPalette = async (query: string) => {
      expect(await window.ganymede!.command('command-palette')).toBe(true);
      await userEvent.type(await screen.findByRole('combobox', { name: 'Command' }), query);
    };
    const option = (name: string | RegExp) => screen.findByRole('option', { name });
    const closePalette = () => userEvent.keyboard('{Escape}');
    const session = (id: string, path: string) =>
      ({
        id,
        path,
        name: '',
        type: 'notebook',
        kernel: { id: `k-${id}`, name: 'python3' },
      }) as never;
    const start = async () => {
      mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
      const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
      mocks.connect.mockResolvedValue(fakeBackend(fake.services));
      history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
      render(<App />);
      await screen.findByTestId('pane');
      return fake;
    };

    it('dims Shut Down Kernel without a session for the open notebook, and Shut Down Other Kernels without other sessions', async () => {
      const fake = await start();
      await openPalette('Shut Down');
      expect(await option(/Shut Down Kernel/)).toHaveAttribute('aria-disabled', 'true');
      expect(await option(/Shut Down Other Kernels/)).toHaveAttribute('aria-disabled', 'true');
      await closePalette();

      // Only the open notebook's own kernel runs.
      act(() => fake.setRunning([session('s1', 'Io.ipynb')]));
      await openPalette('Shut Down');
      await waitFor(async () =>
        expect(await option(/Shut Down Kernel/)).not.toHaveAttribute('aria-disabled'),
      );
      expect(await option(/Shut Down Other Kernels/)).toHaveAttribute('aria-disabled', 'true');
      await closePalette();

      // Another notebook's kernel runs too.
      act(() => fake.setRunning([session('s1', 'Io.ipynb'), session('s2', 'Europa.ipynb')]));
      await openPalette('Shut Down');
      await waitFor(async () =>
        expect(await option(/Shut Down Other Kernels/)).not.toHaveAttribute('aria-disabled'),
      );
      await userEvent.click(await option(/Shut Down Other Kernels/));
      await waitFor(() => expect(fake.sessions.shutdown).toHaveBeenCalledWith('s2'));
      expect(fake.sessions.shutdown).not.toHaveBeenCalledWith('s1');
      await closePalette();

      // Only another notebook's kernel: the open one has none to shut down.
      act(() => fake.setRunning([session('s2', 'Europa.ipynb')]));
      await openPalette('Shut Down Kernel');
      await waitFor(async () =>
        expect(await option(/Shut Down Kernel/)).toHaveAttribute('aria-disabled', 'true'),
      );
    });

    it('dims Stop Agent while the agent is idle, and New Agent Conversation until it has loaded', async () => {
      saveAgentSettings({ ...DEFAULT_SETTINGS, enabled: true });
      const fakeSession = {
        snapshot: {
          enabled: true,
          status: 'idle' as const,
          messages: [],
          pendingApproval: null,
          pendingEdits: [],
          sessionAllowed: false,
          approvalMode: 'ask' as const,
          sessionScopes: [],
          autoRunCount: 0,
          maxAutoRuns: 8,
          modelLabel: 'Anthropic · claude-sonnet-5-5',
        },
        subscribe: vi.fn(() => () => {}),
        ready: vi.fn(async () => {}),
        send: vi.fn(async () => {}),
        stop: vi.fn(async () => {}),
        resolveApproval: vi.fn(() => true),
        resolveEdit: vi.fn(() => true),
        setApprovalMode: vi.fn(),
        refreshTargetState: vi.fn(),
        reset: vi.fn(async () => {}),
        dispose: vi.fn(async () => {}),
      } as unknown as AgentSessionHandle;
      mocks.createAgentSession.mockReturnValue(fakeSession);
      await start();

      // The session loads when the Agent is opened.
      await openPalette('Agent');
      expect(await option(/Stop Agent/)).toHaveAttribute('aria-disabled', 'true');
      expect(await option(/New Agent Conversation/)).toHaveAttribute('aria-disabled', 'true');
      await closePalette();

      expect(await window.ganymede!.command('agent-open', 'on')).toBe(true);
      await waitFor(() => expect(mocks.createAgentSession).toHaveBeenCalledTimes(1));
      await openPalette('Agent');
      await waitFor(async () =>
        expect(await option(/New Agent Conversation/)).not.toHaveAttribute('aria-disabled'),
      );
      // Still idle: nothing to stop.
      expect(await option(/Stop Agent/)).toHaveAttribute('aria-disabled', 'true');
    });
  });

  it('labels the palette’s sidebar and inspector rows by what they would do next (#1166)', async () => {
    mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');

    const openWith = async (query: string) => {
      expect(await window.ganymede!.command('command-palette')).toBe(true);
      const input = await screen.findByRole('combobox', { name: 'Command' });
      await userEvent.type(input, query);
      return input;
    };

    await openWith('Sidebar');
    await userEvent.click(await screen.findByRole('option', { name: /Show Sidebar/ }));
    await openWith('Sidebar');
    expect(await screen.findByRole('option', { name: /Hide Sidebar/ })).toBeInTheDocument();
    expect(screen.queryByRole('option', { name: /Show Sidebar/ })).not.toBeInTheDocument();
    await userEvent.keyboard('{Escape}');

    await openWith('Inspector');
    await userEvent.click(await screen.findByRole('option', { name: /Show Inspector/ }));
    await openWith('Inspector');
    expect(await screen.findByRole('option', { name: /Hide Inspector/ })).toBeInTheDocument();
    expect(screen.queryByRole('option', { name: /Show Inspector/ })).not.toBeInTheDocument();
  });

  it('keeps the page’s inspector in the iPhone app, which has no app command handler (#1166)', async () => {
    // The iPhone draws native chrome and keeps the page's inspector.
    vi.stubGlobal('webkit', {
      messageHandlers: { state: { postMessage: vi.fn() } },
    });
    mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?chrome=native&kernels=server&open=Io.ipynb');
    render(<App />);
    const pane = await screen.findByTestId('pane');

    // Its sidebar is the app's alone, but the page's inspector is its own.
    expect(await window.ganymede!.command('command-palette')).toBe(true);
    const input = await screen.findByRole('combobox', { name: 'Command' });
    await userEvent.type(input, 'Sidebar');
    expect(screen.queryByRole('option', { name: /Sidebar/ })).not.toBeInTheDocument();
    await userEvent.clear(input);
    await userEvent.type(input, 'Inspector');
    await userEvent.click(await screen.findByRole('option', { name: /Show Inspector/ }));
    expect(await screen.findByRole('complementary', { name: 'Variables' })).toBeInTheDocument();

    // And its key is the page's.
    const zero = createEvent.keyDown(pane, {
      key: '0',
      code: 'Digit0',
      keyCode: 48,
      ctrlKey: true,
      altKey: true,
    });
    fireEvent(pane, zero);
    expect(zero.defaultPrevented).toBe(true);
    expect(screen.queryByRole('complementary', { name: 'Variables' })).not.toBeInTheDocument();
    vi.unstubAllGlobals();
  });

  it('lists no page inspector without a notebook, and its key does nothing (#1166)', async () => {
    const fake = fakeServices({ '': [] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server');
    render(<App />);
    await waitFor(() => expect(window.ganymede).toBeDefined());

    expect(await window.ganymede!.command('command-palette')).toBe(true);
    const input = await screen.findByRole('combobox', { name: 'Command' });
    await userEvent.type(input, 'Inspector');
    expect(await screen.findByRole('option', { name: /Show Inspector/ })).toHaveAttribute(
      'aria-disabled',
      'true',
    );
    await userEvent.keyboard('{Escape}');

    const zero = createEvent.keyDown(window, {
      key: '0',
      code: 'Digit0',
      keyCode: 48,
      ctrlKey: true,
      altKey: true,
    });
    fireEvent(window, zero);
    expect(zero.defaultPrevented).toBe(false);
    expect(screen.queryByRole('complementary', { name: 'Variables' })).not.toBeInTheDocument();
  });

  it('names where the notebook is saved and runs in the toolbar’s status line (#801)', async () => {
    mocks.controller = {
      dirty: false,
      save: vi.fn(async () => true),
      kernelName: 'python3',
      name: 'Io.ipynb',
      path: 'Io.ipynb',
      status: 'idle',
    };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(
      fakeBackend(fake.services, { kind: 'ganymede', url: 'https://lab.example.com', token: 't' }),
    );
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');
    expect(
      await screen.findByRole('button', {
        name: /^Saved on lab\.example\.com · Runs on lab\.example\.com · /,
      }),
    ).toBeInTheDocument();
  });

  it('shows the Variables view from the toolbar and the app (#242)', async () => {
    mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');
    await userEvent.click(screen.getByTitle('More'));
    await userEvent.click(screen.getByRole('menuitem', { name: 'Show Variables' }));
    const view = screen.getByRole('complementary', { name: 'Variables' });
    // No kernel yet in this fake.
    expect(view).toHaveTextContent('Run a cell to see its variables.');
    await userEvent.click(screen.getByTitle('More'));
    await userEvent.click(screen.getByRole('menuitem', { name: 'Hide Variables' }));
    expect(screen.queryByRole('complementary', { name: 'Variables' })).not.toBeInTheDocument();
    expect(await window.ganymede!.command('toggle-variables')).toBe(true);
    expect(await screen.findByRole('complementary', { name: 'Variables' })).toBeInTheDocument();
  });

  it('routes Command Palette toggle-variables and toggle-agent to the native inspector in the Apple apps (#123, #249, #276)', async () => {
    const postInspector = vi.fn();
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: vi.fn() },
        inspector: { postMessage: postInspector },
      },
    });
    mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?chrome=native&kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');

    // Open Command Palette and run "Show or Hide Variables".
    expect(await window.ganymede!.command('command-palette')).toBe(true);
    const input = await screen.findByRole('combobox', { name: 'Command' });
    await userEvent.type(input, 'Variables');
    await userEvent.click(await screen.findByRole('option', { name: /Show or Hide Variables/ }));

    expect(postInspector).toHaveBeenCalledTimes(1);
    expect(postInspector).toHaveBeenCalledWith('variables');
    expect(screen.queryByRole('complementary', { name: 'Variables' })).not.toBeInTheDocument();

    // Open Command Palette and run "Show or Hide Agent".
    expect(await window.ganymede!.command('command-palette')).toBe(true);
    const agentInput = await screen.findByRole('combobox', { name: 'Command' });
    await userEvent.type(agentInput, 'Agent');
    await userEvent.click(await screen.findByRole('option', { name: /Show or Hide Agent/ }));

    expect(postInspector).toHaveBeenCalledTimes(2);
    expect(postInspector).toHaveBeenLastCalledWith('agent');
    expect(screen.queryByRole('complementary', { name: 'Agent' })).not.toBeInTheDocument();

    // Direct native command invocations also route to the native inspector.
    expect(await window.ganymede!.command('toggle-variables')).toBe(true);
    expect(await window.ganymede!.command('toggle-agent')).toBe(true);
    expect(postInspector).toHaveBeenCalledTimes(4);
    expect(postInspector).toHaveBeenNthCalledWith(3, 'variables');
    expect(postInspector).toHaveBeenNthCalledWith(4, 'agent');
    expect(screen.queryByRole('complementary', { name: 'Variables' })).not.toBeInTheDocument();
    expect(screen.queryByRole('complementary', { name: 'Agent' })).not.toBeInTheDocument();
  });

  it('routes Toolbar Show Variables and Show Agent to the native inspector when the handler is present (#123, #249, #276)', async () => {
    const postInspector = vi.fn();
    vi.stubGlobal('webkit', {
      messageHandlers: {
        inspector: { postMessage: postInspector },
      },
    });
    mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');

    await userEvent.click(screen.getByTitle('More'));
    await userEvent.click(screen.getByRole('menuitem', { name: 'Show Variables' }));

    expect(postInspector).toHaveBeenCalledTimes(1);
    expect(postInspector).toHaveBeenCalledWith('variables');
    expect(screen.queryByRole('complementary', { name: 'Variables' })).not.toBeInTheDocument();

    await userEvent.click(screen.getByTitle('More'));
    await userEvent.click(screen.getByRole('menuitem', { name: 'Show Agent' }));

    expect(postInspector).toHaveBeenCalledTimes(2);
    expect(postInspector).toHaveBeenLastCalledWith('agent');
    expect(screen.queryByRole('complementary', { name: 'Agent' })).not.toBeInTheDocument();
  });

  it('does nothing for go-to-definition and rename-symbol with no notebook open (#676)', async () => {
    render(<App />);
    await waitFor(() => expect(window.ganymede).toBeDefined());
    expect(await window.ganymede!.command('go-to-definition')).toBe(false);
    expect(await window.ganymede!.command('rename-symbol', 'x')).toBe(false);
  });

  it('inserts an example the app posts with insert-snippet (#1186)', async () => {
    const insert = vi.fn(() => true);
    const untilEditable = vi.fn(async () => true);
    mocks.controller = { dirty: false, save: vi.fn(async () => true), insert, untilEditable };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');
    await waitFor(() => expect(window.ganymede).toBeDefined());

    expect(
      await window.ganymede!.command(
        'insert-snippet',
        JSON.stringify({ code: 'jupyter.display(1)', language: 'typescript' }),
      ),
    ).toBe(true);
    expect(insert).toHaveBeenCalledWith('code', 'jupyter.display(1)');

    // Not the command's argument: the app gets false, and nothing is inserted.
    expect(await window.ganymede!.command('insert-snippet', '{not json')).toBe(false);
    expect(insert).toHaveBeenCalledTimes(1);

    // A notebook that refuses the cell (journal or read-only) is false too.
    insert.mockReturnValueOnce(false);
    expect(
      await window.ganymede!.command(
        'insert-snippet',
        JSON.stringify({ code: 'jupyter.display(2)', language: 'typescript' }),
      ),
    ).toBe(false);
    expect(insert).toHaveBeenCalledTimes(2);

    // A room that doesn't come back in time (#1211): false, and no cell.
    untilEditable.mockResolvedValueOnce(false);
    expect(
      await window.ganymede!.command(
        'insert-snippet',
        JSON.stringify({ code: 'jupyter.display(3)', language: 'typescript' }),
      ),
    ).toBe(false);
    expect(insert).toHaveBeenCalledTimes(2);
    expect(untilEditable).toHaveBeenCalledTimes(3);
  });

  it('inserts into the notebook shown once the room is editable, not the one asked (#1211)', async () => {
    const insert = vi.fn(() => true);
    let editable: (ok: boolean) => void = () => {};
    const untilEditable = vi.fn(
      () =>
        new Promise<boolean>(resolve => {
          editable = resolve;
        }),
    );
    mocks.controller = { dirty: false, save: vi.fn(async () => true), insert, untilEditable };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');
    await waitFor(() => expect(window.ganymede).toBeDefined());
    await waitFor(() => expect(mocks.onController).toBeDefined());
    const arg = JSON.stringify({ code: 'jupyter.display(1)', language: 'typescript' });
    const base = {
      name: 'Io.ipynb',
      status: 'idle',
      trusted: true,
      hostWants: () => [],
      recordedParams: () => '{}',
      dirty: false,
      save: vi.fn(async () => true),
      untilEditable: vi.fn(async () => true),
    };

    // The same notebook renders again while the room comes back: the new
    // controller takes the cell, not the old one.
    let answer = window.ganymede!.command('insert-snippet', arg);
    await waitFor(() => expect(untilEditable).toHaveBeenCalledTimes(1));
    const rerendered = vi.fn(() => true);
    act(() => mocks.onController!({ ...base, path: 'Io.ipynb', insert: rerendered }));
    await act(async () => editable(true));
    expect(await answer).toBe(true);
    expect(rerendered).toHaveBeenCalledWith('code', 'jupyter.display(1)');
    expect(insert).not.toHaveBeenCalled();

    // Another notebook is shown by then: false, and no cell anywhere.
    const waiting = vi.fn(
      () =>
        new Promise<boolean>(resolve => {
          editable = resolve;
        }),
    );
    act(() =>
      mocks.onController!({
        ...base,
        path: 'Io.ipynb',
        insert: rerendered,
        untilEditable: waiting,
      }),
    );
    answer = window.ganymede!.command('insert-snippet', arg);
    await waitFor(() => expect(waiting).toHaveBeenCalledTimes(1));
    const other = vi.fn(() => true);
    act(() =>
      mocks.onController!({ ...base, name: 'Other.ipynb', path: 'Other.ipynb', insert: other }),
    );
    await act(async () => editable(true));
    expect(await answer).toBe(false);
    expect(other).not.toHaveBeenCalled();
    expect(rerendered).toHaveBeenCalledTimes(1);
  });

  it('tells the app when a cell is edited (ganymede#1241)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: { state: { postMessage: (s: Record<string, unknown>) => states.push(s) } },
    });
    const base = {
      status: 'idle',
      dirty: false,
      save: vi.fn(async () => true),
      hostWants: () => [],
      name: 'Io.ipynb',
      trusted: true,
      recordedParams: () => '{}',
    };
    mocks.controller = base;
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');
    await waitFor(() =>
      expect(states.at(-1)).toMatchObject({ path: 'Io.ipynb', editingCell: false }),
    );
    act(() => mocks.onController!({ ...base, path: 'Io.ipynb', editingCell: true }));
    await waitFor(() => expect(states.at(-1)).toMatchObject({ editingCell: true }));
    act(() => mocks.onController!({ ...base, path: 'Io.ipynb', editingCell: false }));
    await waitFor(() => expect(states.at(-1)).toMatchObject({ editingCell: false }));
    vi.unstubAllGlobals();
  });

  it('switches the notebook to its journal view from the toolbar and the app (#184, #1083)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: { state: { postMessage: (s: Record<string, unknown>) => states.push(s) } },
    });
    const toggleJournal = vi.fn();
    mocks.controller = {
      status: 'idle',
      dirty: false,
      save: vi.fn(async () => true),
      isJournal: false,
      journal: false,
      toggleJournal,
    };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    const { unmount } = render(<App />);
    await screen.findByTestId('pane');
    // Wait until NotebookPane's onController effect has reached Toolbar and postState.
    await waitFor(() => expect(screen.getByRole('button', { name: 'Run Cell' })).toBeEnabled());
    await waitFor(() =>
      expect(states.at(-1)).toMatchObject({
        path: 'Io.ipynb',
        status: 'idle',
        journal: false,
        isJournal: false,
      }),
    );
    // Basic notebook: header switch hidden, More > View as Journal still works.
    expect(screen.queryByRole('group', { name: /^View/ })).not.toBeInTheDocument();
    await userEvent.click(screen.getByTitle('More'));
    await userEvent.click(screen.getByRole('menuitem', { name: 'View as Journal' }));
    expect(toggleJournal).toHaveBeenCalledTimes(1);
    expect(await window.ganymede!.command('toggle-journal')).toBe(true);
    expect(toggleJournal).toHaveBeenCalledTimes(2);
    unmount();

    // Journal notebook in Notebook view: header switch shows and native state gets isJournal: true.
    mocks.controller = {
      status: 'idle',
      dirty: false,
      save: vi.fn(async () => true),
      isJournal: true,
      journal: false,
      toggleJournal,
    };
    render(<App />);
    await screen.findByTestId('pane');
    const view = await screen.findByRole('group', { name: 'View: Notebook' });
    await userEvent.click(within(view).getByRole('button', { name: 'Journal' }));
    expect(toggleJournal).toHaveBeenCalledTimes(3);
    await waitFor(() =>
      expect(states.at(-1)).toMatchObject({
        path: 'Io.ipynb',
        status: 'idle',
        journal: false,
        isJournal: true,
      }),
    );
  });

  it('does nothing for toggle-journal with no notebook open (#184)', async () => {
    render(<App />);
    await waitFor(() => expect(window.ganymede).toBeDefined());
    expect(await window.ganymede!.command('toggle-journal')).toBe(false);
  });

  it('turns type errors on and off from the app, and remembers it (#669)', async () => {
    localStorage.removeItem('ganymede-ui:type-errors');
    render(<App />);
    await waitFor(() => expect(window.ganymede).toBeDefined());
    expect(await window.ganymede!.command('toggle-type-errors')).toBe(true);
    expect(localStorage.getItem('ganymede-ui:type-errors')).toBe('off');
    expect(await window.ganymede!.command('toggle-type-errors')).toBe(true);
    expect(localStorage.getItem('ganymede-ui:type-errors')).toBeNull();
  });

  it('turns the live Markdown preview on and off from the app, and remembers it (#672)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    localStorage.removeItem('ganymede-ui:live-markdown');
    render(<App />);
    await waitFor(() => expect(window.ganymede).toBeDefined());
    await waitFor(() => expect(states.at(-1)?.liveMarkdown).toBe(false));
    expect(await window.ganymede!.command('toggle-live-markdown')).toBe(true);
    expect(localStorage.getItem('ganymede-ui:live-markdown')).toBe('on');
    await waitFor(() => expect(states.at(-1)?.liveMarkdown).toBe(true));
    expect(await window.ganymede!.command('toggle-live-markdown')).toBe(true);
    expect(localStorage.getItem('ganymede-ui:live-markdown')).toBeNull();
    await waitFor(() => expect(states.at(-1)?.liveMarkdown).toBe(false));
  });

  it('turns Wrap Code on and off from the app, and remembers it (#813)', async () => {
    localStorage.removeItem('ganymede-ui:wrap-code');
    render(<App />);
    await waitFor(() => expect(window.ganymede).toBeDefined());
    expect(await window.ganymede!.command('toggle-wrap-code')).toBe(true);
    expect(localStorage.getItem('ganymede-ui:wrap-code')).toBe('on');
    expect(await window.ganymede!.command('toggle-wrap-code')).toBe(true);
    expect(localStorage.getItem('ganymede-ui:wrap-code')).toBeNull();
  });

  it('reads the variables for the app’s inspector and expands them for it (#249)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    const kernel = debugKernel({
      debugInfo: {
        supportsVariablePaging: true,
        supportsVariableFilter: true,
        supportsVariableSort: true,
        supportsPureEvaluate: true,
      },
      inspectVariables: {
        variables: [
          { name: 'a', value: '{…}', type: 'object', variablesReference: 4 },
          { name: 'b', value: '2', type: 'number', variablesReference: 0 },
          {
            name: 'fn',
            value: 'ƒ fn()',
            type: 'function',
            variablesReference: 0,
            collectionKind: 'function',
          },
        ],
      },
      variables: (args: Record<string, unknown>) =>
        args.variablesReference === 9
          ? {
              variables: [{ name: '0', value: '"ev"', type: 'string', variablesReference: 0 }],
              total: 60,
            }
          : { variables: [{ name: 'x', value: '1', type: 'number', variablesReference: 0 }] },
      evaluate: {
        result: 'Array(60)',
        type: 'Array',
        variablesReference: 9,
        indexedVariables: 60,
        collectionKind: 'array',
      },
    });
    mocks.controller = {
      dirty: false,
      save: vi.fn(async () => true),
      discard: vi.fn(),
      kernelName: 'python3',
      kernel,
    };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await waitFor(() => expect(states.at(-1)).toMatchObject({ path: 'Io.ipynb', variables: null }));
    // Not read until the app shows them.
    expect(kernel.requestDebug).not.toHaveBeenCalled();

    const run = window.ganymede!.command;
    expect(await run('inspect-variables', 'maybe')).toBe(false);
    // Expand All and Collapse All need the variables read (#1195).
    expect(await run('expand-all-variables')).toBe(false);
    expect(await run('collapse-all-variables')).toBe(false);
    expect(await run('inspect-variables', 'on')).toBe(true);
    const names = () =>
      (states.at(-1)?.variables as { rows?: { name: string }[] } | null)?.rows?.map(r => r.name);
    await waitFor(() => expect(names()).toEqual(['a', 'b']));
    expect(states.at(-1)?.variables).toMatchObject({ canExpandAll: true, canCollapseAll: false });
    expect(states.at(-1)?.variables).not.toHaveProperty('expandingAll');

    // Expand All (#1195): a's members are asked for and held, so the run shows as running.
    const answer = kernel.requestDebug.getMockImplementation()!;
    let releaseMembers!: () => void;
    const held = new Promise<void>(r => (releaseMembers = r));
    kernel.requestDebug.mockImplementationOnce(content => {
      const reply = answer(content);
      return { done: held.then(() => reply.done) };
    });
    kernel.requestDebug.mockImplementation(answer);
    let expanding!: Promise<boolean>;
    await act(async () => {
      expanding = run('expand-all-variables');
    });
    await waitFor(() =>
      expect(states.at(-1)?.variables).toMatchObject({
        expandingAll: true,
        canExpandAll: false,
      }),
    );
    await act(async () => {
      releaseMembers();
      expect(await expanding).toBe(true);
    });
    await waitFor(() => expect(names()).toEqual(['a', 'x', 'b']));
    expect(states.at(-1)?.variables).toMatchObject({
      rows: [{ expanded: true }, { path: ['a', 'x'] }, {}],
      canExpandAll: true,
      canCollapseAll: true,
    });
    expect(states.at(-1)?.variables).not.toHaveProperty('expandingAll');
    expect(await run('collapse-all-variables')).toBe(true);
    await waitFor(() => expect(names()).toEqual(['a', 'b']));
    expect(states.at(-1)?.variables).toMatchObject({
      rows: [{ expanded: false }, { expanded: false }],
      canExpandAll: true,
      canCollapseAll: false,
    });
    expect(await run('toggle-variable', JSON.stringify(['a']))).toBe(true);
    await waitFor(() => expect(names()).toEqual(['a', 'x', 'b']));
    expect(states.at(-1)?.variables).toMatchObject({
      state: 'ready',
      rows: [{ expanded: true }, { depth: 1, path: ['a', 'x'] }, { expandable: false }],
    });
    expect(await run('toggle-variable', JSON.stringify(['nope']))).toBe(false);
    expect(await run('toggle-variable', 'a')).toBe(false);
    expect(await run('focus-variable', JSON.stringify(['a']))).toBe(true);
    await waitFor(() =>
      expect(states.at(-1)?.variables).toMatchObject({
        state: 'ready',
        focusPath: ['a'],
        rows: [{ name: 'x', depth: 0 }],
      }),
    );
    expect(await run('page-variable', JSON.stringify({ path: ['a'], start: 0, count: 25 }))).toBe(
      true,
    );
    expect(kernel.requestDebug).toHaveBeenLastCalledWith(
      expect.objectContaining({
        command: 'variables',
        arguments: { variablesReference: 4, start: 0, count: 25 },
      }),
    );
    // Focused collection query-variables forwards collectionFilter/collectionSortBy/collectionSortDir.
    expect(
      await run(
        'query-variables',
        JSON.stringify({
          collectionFilter: 'x',
          collectionSortBy: 'key',
          collectionSortDir: 'desc',
        }),
      ),
    ).toBe(true);
    await waitFor(() =>
      expect(kernel.requestDebug).toHaveBeenCalledWith(
        expect.objectContaining({
          command: 'variables',
          arguments: expect.objectContaining({
            variablesReference: 4,
            query: 'x',
            sortBy: 'key',
            sortDir: 'desc',
          }),
        }),
      ),
    );
    expect(await run('page-variable', JSON.stringify({ path: ['b'], start: 0 }))).toBe(false);
    expect(await run('page-variable', JSON.stringify({ path: ['nope'], start: 0 }))).toBe(false);
    expect(await run('focus-variable', JSON.stringify([]))).toBe(true);
    await waitFor(() => expect(names()).toEqual(['a', 'x', 'b']));
    expect(await run('toggle-variable', JSON.stringify(['a']))).toBe(true);
    await waitFor(() => expect(names()).toEqual(['a', 'b']));

    // Phase 3 root query-variables (rootFilter, hideFunctions, rootSort).
    expect(await run('query-variables', '{}')).toBe(false);
    expect(await run('query-variables', JSON.stringify({ rootFilter: 'number' }))).toBe(true);
    await waitFor(() => expect(names()).toEqual(['b']));
    expect(
      await run(
        'query-variables',
        JSON.stringify({ rootFilter: '', hideFunctions: false, rootSort: 'name-desc' }),
      ),
    ).toBe(true);
    await waitFor(() => expect(names()).toEqual(['fn', 'b', 'a']));
    expect(
      await run('query-variables', JSON.stringify({ hideFunctions: true, rootSort: 'name-asc' })),
    ).toBe(true);
    await waitFor(() => expect(names()).toEqual(['a', 'b']));

    // Phase 3 eval-variable, toggle & page-variable on synthetic eval/pin paths, reject synthetic focus, pin/unpin, dismiss.
    expect(await run('eval-variable', '   ')).toBe(false);
    expect(await run('eval-variable', 'Object.keys(a)')).toBe(true);
    await waitFor(() =>
      expect(states.at(-1)?.variables).toMatchObject({
        evalResult: { kind: 'result', expression: 'Object.keys(a)' },
      }),
    );
    expect(await run('focus-variable', JSON.stringify(['\u0001eval']))).toBe(false);
    expect(await run('toggle-variable', JSON.stringify(['\u0001eval']))).toBe(true);
    await waitFor(() =>
      expect(states.at(-1)?.variables).toMatchObject({
        evalResult: {
          rows: [
            { path: ['\u0001eval'], expanded: true },
            { name: '0', value: '"ev"' },
            { rowKind: 'pager', pager: { start: 0, pageSize: 50, total: 60 } },
          ],
        },
      }),
    );
    expect(
      await run('page-variable', JSON.stringify({ path: ['\u0001eval'], start: 25, count: 25 })),
    ).toBe(true);
    expect(kernel.requestDebug).toHaveBeenLastCalledWith(
      expect.objectContaining({
        command: 'variables',
        arguments: { variablesReference: 9, start: 25, count: 25 },
      }),
    );
    expect(await run('pin-variable', 'Object.keys(a)')).toBe(true);
    await waitFor(() =>
      expect(states.at(-1)?.variables).toMatchObject({
        pinned: [{ expression: 'Object.keys(a)' }],
      }),
    );
    const pinId = (states.at(-1)?.variables as { pinned?: { id: string }[] })?.pinned?.[0]?.id;
    expect(pinId).toBeTruthy();
    expect(
      await run(
        'page-variable',
        JSON.stringify({ path: [`\u0001pin:${pinId}`], start: 25, count: 25 }),
      ),
    ).toBe(true);

    // Phase 4 expand-variable opens the full-window VariableModal for regular and synthetic paths.
    expect(await run('expand-variable', 'not-json')).toBe(false);
    expect(await run('expand-variable', JSON.stringify(['missing']))).toBe(false);
    expect(await run('expand-variable', JSON.stringify(['a']))).toBe(true);
    expect(await screen.findByRole('dialog', { name: 'a' })).toBeInTheDocument();
    expect(await run('expand-variable', JSON.stringify(['\u0001eval']))).toBe(true);
    const evalDialog = await screen.findByRole('dialog', { name: 'Object.keys(a)' });
    expect(evalDialog).toBeInTheDocument();
    expect(await run('expand-variable', JSON.stringify([`\u0001pin:${pinId}`]))).toBe(true);
    await waitFor(() => {
      const pinDialog = screen.getByRole('dialog', { name: 'Object.keys(a)' });
      expect(pinDialog).toBeInTheDocument();
      expect(pinDialog).not.toBe(evalDialog);
    });
    await userEvent.click(screen.getByRole('button', { name: 'Close' }));
    await waitFor(() => expect(screen.queryByRole('dialog')).toBeNull());

    // Closing the notebook auto-closes an open VariableModal.
    expect(await run('expand-variable', JSON.stringify(['a']))).toBe(true);
    expect(await screen.findByRole('dialog', { name: 'a' })).toBeInTheDocument();

    expect(await run('unpin-variable', pinId!)).toBe(true);
    expect(await run('dismiss-eval-variable')).toBe(true);
    await waitFor(() => {
      const vars = states.at(-1)?.variables as Record<string, unknown> | null;
      expect(vars?.evalResult).toBeUndefined();
      expect(vars?.pinned).toBeUndefined();
    });

    expect(await run('close')).toBe(true);
    await waitFor(() => expect(screen.queryByRole('dialog', { name: 'a' })).toBeNull());

    expect(await run('inspect-variables', 'off')).toBe(true);
    await waitFor(() => expect(states.at(-1)?.variables).toBeNull());
  });

  it('pin-variable reports success for a superseded pin and failure at the pin cap (#1132)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    const kernel = debugKernel({
      debugInfo: { supportsVariablePaging: true, supportsPureEvaluate: true },
      inspectVariables: { variables: [] },
      variables: { variables: [] },
    });
    // The first `evaluate` waits for the test; the rest answer at once.
    let releaseFirst: ((v: unknown) => void) | undefined;
    const answered = {
      content: { success: true, body: { result: '1', type: 'number', variablesReference: 0 } },
    };
    const base = kernel.requestDebug.getMockImplementation()!;
    kernel.requestDebug.mockImplementation(content => {
      if (content.command !== 'evaluate') return base(content);
      if (!releaseFirst)
        return {
          done: new Promise(resolve => {
            releaseFirst = resolve as (v: unknown) => void;
          }),
        };
      return { done: Promise.resolve(answered) };
    });
    mocks.controller = {
      dirty: false,
      save: vi.fn(async () => true),
      discard: vi.fn(),
      kernelName: 'python3',
      kernel,
    };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await waitFor(() => expect(states.at(-1)).toMatchObject({ path: 'Io.ipynb' }));
    const run = window.ganymede!.command;
    expect(await run('inspect-variables', 'on')).toBe(true);
    await waitFor(() => expect(states.at(-1)?.variables).toMatchObject({ state: 'ready' }));

    // A slow pin, then a retry of the same pin that commits first: the slow
    // reply is superseded, and the pin exists, so both report success.
    const slow = run('pin-variable', 'w');
    await waitFor(() => expect(releaseFirst).toBeDefined());
    expect(await run('pin-variable', 'w')).toBe(true);
    releaseFirst!(answered);
    expect(await slow).toBe(true);

    // At the cap (12 pins) a new pin is refused.
    for (let i = 1; i < 12; i++) expect(await run('pin-variable', `e${i}`)).toBe(true);
    expect(await run('pin-variable', 'e12')).toBe(false);
  });

  it('wires web VariablesPanel to VariableModal, resets on reopen, closes on kernel swap, fails closed on trust, and guards sheet shortcuts (#1105)', async () => {
    vi.stubGlobal(
      'matchMedia',
      vi.fn((query: string) => ({
        matches: query === '(max-width: 719.98px)',
        media: query,
        addEventListener() {},
        removeEventListener() {},
        addListener() {},
        removeListener() {},
      })),
    );
    const makeKernel = () =>
      debugKernel({
        debugInfo: {
          supportsVariablePaging: true,
          supportsVariableFilter: true,
          supportsVariableSort: true,
          supportsPureEvaluate: false,
        },
        inspectVariables: {
          variables: [
            {
              name: 'a',
              value: 'Object',
              type: 'Object',
              variablesReference: 4,
              namedVariables: 1,
              collectionKind: 'object',
            },
            {
              name: 'card',
              value: 'HTML',
              type: 'string',
              variablesReference: 0,
              evaluateName: 'card',
            },
          ],
        },
        variables: (args: Record<string, unknown>) => {
          if (args.variablesReference === 4) {
            return {
              variables: [
                {
                  name: 'nested',
                  value: 'Object',
                  type: 'Object',
                  variablesReference: 5,
                  namedVariables: 1,
                  collectionKind: 'object',
                },
              ],
              total: 1,
            };
          }
          return {
            variables: [{ name: 'leaf', value: '99', type: 'number', variablesReference: 0 }],
            total: 1,
          };
        },
        richInspectVariables: {
          data: {
            'text/html': '<div><strong>UntrustedHTML</strong></div>',
            'text/plain': 'UntrustedHTML',
          },
        },
      });

    const kernel1 = makeKernel();
    const kernel2 = makeKernel();
    mocks.controller = {
      dirty: false,
      save: vi.fn(async () => true),
      status: 'idle',
      trusted: false,
      kernel: kernel1,
    };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    const { container } = render(<App />);
    await screen.findByTestId('pane');

    // Open the web Inspector on Variables and expand `a` into VariableModal via VariablesPanel.
    await userEvent.click(screen.getByRole('button', { name: 'More' }));
    await userEvent.click(screen.getByRole('menuitem', { name: 'Show Variables' }));
    const panel = await screen.findByRole('complementary', { name: 'Variables' });
    await waitFor(() => expect(within(panel).getByText('a')).toBeInTheDocument());

    await userEvent.click(within(panel).getByRole('button', { name: 'Open a in modal' }));
    expect(await screen.findByRole('dialog', { name: 'a' })).toBeInTheDocument();

    // Drill into `nested`, then reopen `a` (same node ref) -> modal resets via `key={seq}`.
    await userEvent.click(
      within(screen.getByRole('dialog', { name: 'a' })).getByRole('button', {
        name: 'Drill into nested',
      }),
    );
    expect(await screen.findByRole('navigation', { name: 'Variable path' })).toBeInTheDocument();
    await userEvent.click(within(panel).getByRole('button', { name: 'Open a in modal' }));
    await waitFor(() =>
      expect(screen.queryByRole('navigation', { name: 'Variable path' })).toBeNull(),
    );

    // While VariableModal is open, Ctrl+Shift+P must not open Command Palette (`otherSheetShown`).
    fireEvent.keyDown(window, {
      key: 'P',
      code: 'KeyP',
      keyCode: 80,
      ctrlKey: true,
      shiftKey: true,
    });
    expect(screen.queryByRole('dialog', { name: 'Command palette' })).toBeNull();

    // With floating sidebar open + VariableModal open:
    // 1) IME Escape (`keyCode: 229`) is ignored by VariableModal, so App's `sheetShown` guard alone keeps the floating sidebar open.
    // 2) Plain Escape closes the modal and leaves the floating sidebar open.
    await userEvent.click(screen.getByRole('button', { name: 'Show Sidebar' }));
    expect(screen.getByTestId('sidebar-scrim')).toBeInTheDocument();
    fireEvent.keyDown(window, { key: 'Escape', keyCode: 229 });
    expect(screen.getByRole('dialog', { name: 'a' })).toBeInTheDocument();
    expect(screen.getByTestId('sidebar-scrim')).toBeInTheDocument();
    fireEvent.keyDown(window, { key: 'Escape' });
    await waitFor(() => expect(screen.queryByRole('dialog', { name: 'a' })).toBeNull());
    expect(screen.getByTestId('sidebar-scrim')).toBeInTheDocument();

    // Untrusted notebook passes trusted={false}: HTML variable renders sanitized inline, never an iframe.
    await userEvent.click(within(panel).getByRole('button', { name: 'Open card in modal' }));
    expect(await screen.findByRole('dialog', { name: 'card' })).toBeInTheDocument();
    await waitFor(() => expect(screen.getByText('UntrustedHTML')).toBeInTheDocument(), {
      timeout: 12_000,
    });
    expect(container.querySelector('iframe.gn-OutputFrame')).toBeNull();

    // Swapping the kernel on the same open notebook auto-closes VariableModal (`shown?.kernel`).
    act(() => {
      mocks.onController?.({
        name: 'Io.ipynb',
        path: 'Io.ipynb',
        status: 'idle',
        trusted: false,
        dirty: false,
        save: vi.fn(async () => true),
        hostWants: () => [],
        recordedParams: () => '{}',
        kernel: kernel2,
      });
    });
    await waitFor(() => expect(screen.queryByRole('dialog', { name: 'card' })).toBeNull());
  }, 15_000);

  it('shows the built-in Agent disabled state without loading the agent runtime (#123)', async () => {
    saveAgentSettings({ ...DEFAULT_SETTINGS, enabled: false });
    mocks.controller = { dirty: false, save: vi.fn(async () => true) };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');

    await userEvent.click(screen.getByRole('button', { name: 'More' }));
    await userEvent.click(screen.getByRole('menuitem', { name: 'Show Agent' }));

    const panel = screen.getByRole('complementary', { name: 'Agent' });
    expect(panel).toHaveTextContent('Built-in Agent is off');
    expect(mocks.createAgentSession).not.toHaveBeenCalled();

    // Switching tabs in the unified inspector header moves to Variables cleanly.
    await userEvent.click(within(panel).getByRole('tab', { name: 'Variables' }));
    expect(screen.getByRole('complementary', { name: 'Variables' })).toBeInTheDocument();
  });

  it('lazily loads the built-in Agent when enabled, calls ready(), wires all target callbacks, and bridges browser & native commands (#123, #249)', async () => {
    saveAgentSettings({ ...DEFAULT_SETTINGS, enabled: true });
    const postedAgent: AgentSnapshot[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: vi.fn() },
        agent: { postMessage: (m: AgentSnapshot) => postedAgent.push(m) },
        openTab: { postMessage: vi.fn() },
      },
    });

    const listeners = new Set<(s: AgentSnapshot) => void>();
    let currentSnapshot: AgentSnapshot = {
      enabled: true,
      status: 'idle',
      messages: [],
      pendingApproval: null,
      pendingEdits: [],
      sessionAllowed: false,
      approvalMode: 'ask',
      sessionScopes: [],
      autoRunCount: 0,
      maxAutoRuns: 8,
      modelLabel: 'Anthropic · claude-sonnet-5-5',
    };
    const emit = (next: AgentSnapshot) => {
      currentSnapshot = next;
      for (const l of listeners) l(next);
    };
    const fakeSession = {
      get snapshot() {
        return currentSnapshot;
      },
      subscribe: vi.fn((l: (s: AgentSnapshot) => void) => {
        listeners.add(l);
        return () => listeners.delete(l);
      }),
      ready: vi.fn(async () => {}),
      send: vi.fn(async (prompt: string) => {
        emit({
          ...currentSnapshot,
          status: 'running',
          messages: [{ id: 'm1', role: 'user', text: prompt }],
          pendingApproval: {
            id: 'apr-1',
            toolName: 'kernel_execute',
            scope: 'kernel',
            summary: '1 + 1',
            arguments: { code: '1 + 1' },
          },
          pendingEdits: [
            {
              id: 'edit-1',
              op: 'insert',
              index: 2,
              cellType: 'code',
              proposedSource: 'x = 2',
            },
          ],
        });
      }),
      stop: vi.fn(async () => {
        emit({ ...currentSnapshot, status: 'idle' });
      }),
      resolveApproval: vi.fn(() => true),
      resolveEdit: vi.fn(() => true),
      setApprovalMode: vi.fn(),
      refreshTargetState: vi.fn(),
      reset: vi.fn(async () => {
        emit({
          ...currentSnapshot,
          status: 'idle',
          messages: [],
          pendingApproval: null,
          pendingEdits: [],
        });
      }),
      dispose: vi.fn(async () => {}),
    } as unknown as AgentSessionHandle;
    mocks.createAgentSession.mockReturnValue(fakeSession);

    const sharedModel = { cells: [] };
    const kernel = { id: 'k-1' };
    const goToCell = vi.fn(() => true);
    const runCells = vi.fn(async () => ({ ok: true, results: [] }));
    const restartAndRunCells = vi.fn(async () => ({ ok: true, results: [], restarted: true }));
    const publishedPage = vi.fn(async () => '<html>page</html>');
    const agentLanguage = { check: vi.fn(), definition: vi.fn() };
    mocks.controller = {
      dirty: false,
      save: vi.fn(async () => true),
      sharedModel,
      kernel,
      readOnly: true,
      trusted: false,
      cellCount: 2,
      goToCell,
      runCells,
      restartAndRunCells,
      publishedPage,
      languageService: () => agentLanguage,
    };
    const realServerSettings = ServerConnection.makeSettings({
      baseUrl: 'http://127.0.0.1:8888/',
      wsUrl: 'ws://127.0.0.1:8888/',
      token: 'tok',
    });
    const fake = fakeServices({
      'Users/me/project': [{ name: 'Io.ipynb', type: 'notebook' }],
    });
    Object.assign(fake.contents, { serverSettings: realServerSettings });
    mocks.connect.mockResolvedValue(
      fakeBackend(fake.services, { kind: 'ganymede', url: '', token: '', kernels: 'page' }),
    );
    history.replaceState(
      null,
      '',
      '/?kernels=page&dir=/Users/me/project&open=/Users/me/project/Io.ipynb',
    );
    render(<App />);
    await screen.findByTestId('pane');

    // Runtime is NOT loaded until Agent is actually opened.
    expect(mocks.createAgentSession).not.toHaveBeenCalled();

    const run = window.ganymede!.command;
    expect(await run('agent-open', 'invalid')).toBe(false);
    expect(await run('agent-open', 'on')).toBe(true);

    await waitFor(() => expect(mocks.createAgentSession).toHaveBeenCalledTimes(1));
    await waitFor(() => expect(fakeSession.ready).toHaveBeenCalledTimes(1));

    // Exercise every target callback wired by App.tsx so none can be gutted.
    const createdOptions = mocks.createAgentSession.mock.calls[0]![0] as {
      storageKey: string;
      target: {
        notebook: () => unknown;
        kernel: () => unknown;
        contents: () => unknown;
        serverSettings: () => unknown;
        workspaceRoot: () => string | null;
        notebookPath: () => string | undefined;
        cwd: () => string | undefined;
        readOnly: () => boolean;
        trusted: () => boolean;
        runCells: (indices: number[]) => Promise<{ ok: boolean; results: unknown[] }>;
        restartAndRunAll: (signal?: AbortSignal) => Promise<unknown>;
        publishPage?: (opts: Record<string, unknown>) => Promise<string>;
        languageService: () => unknown;
        dataQuery?: (sql: string, options: { maxRows: number }) => Promise<unknown>;
      };
    };
    expect(createdOptions.target.notebook()).toBe(sharedModel);
    expect(createdOptions.target.kernel()).toBe(kernel);
    expect(createdOptions.target.contents()).toBe(fake.services.contents);
    // On kernels: 'page', serverSettings uses contents.serverSettings (real server).
    expect(createdOptions.target.serverSettings()).toBe(realServerSettings);
    // On Mac `/` server (openTab + isAppServer), workspaceRoot confines to the window folder.
    expect(createdOptions.target.workspaceRoot()).toBe('Users/me/project');
    expect(createdOptions.target.notebookPath()).toBe('Users/me/project/Io.ipynb');
    expect(createdOptions.target.cwd()).toBe('Users/me/project');
    expect(createdOptions.target.readOnly()).toBe(true);
    expect(createdOptions.target.trusted()).toBe(false);
    expect(await createdOptions.target.runCells([0, 1])).toEqual({ ok: true, results: [] });
    expect(runCells).toHaveBeenCalledWith([0, 1], undefined);
    // Run all and publish reach the pane (#1150); publish only on a Ganymede server.
    expect(await createdOptions.target.restartAndRunAll()).toEqual({
      ok: true,
      results: [],
      restarted: true,
    });
    expect(restartAndRunCells).toHaveBeenCalledWith(undefined);
    const publishOptions = { code: 'folded', byline: 'Ada', copy: true };
    expect(await createdOptions.target.publishPage!(publishOptions)).toBe('<html>page</html>');
    expect(publishedPage).toHaveBeenCalledWith(publishOptions);
    // The code tools reach the pane's language service (#1151).
    expect(createdOptions.target.languageService()).toBe(agentLanguage);
    // And `data_query` is wired to the console's DuckDB reading (#1157).
    expect(typeof createdOptions.target.dataQuery).toBe('function');

    await waitFor(() =>
      expect(postedAgent.at(-1)).toMatchObject({
        enabled: true,
        modelLabel: 'Anthropic · claude-sonnet-5-5',
      }),
    );

    expect(await run('agent-send', 'Add a cell')).toBe(true);
    expect(fakeSession.send).toHaveBeenCalledWith('Add a cell');
    await waitFor(() => expect(mocks.pendingEdits).toHaveLength(1));
    await waitFor(() => expect(postedAgent.at(-1)?.pendingApproval?.id).toBe('apr-1'));

    // Inline NotebookPane onResolveEdit callback routes to session.resolveEdit.
    expect(mocks.onResolveEdit).toBeDefined();
    mocks.onResolveEdit!('edit-1', 'reject');
    expect(fakeSession.resolveEdit).toHaveBeenCalledWith('edit-1', 'reject');

    expect(
      await run('agent-approve', JSON.stringify({ id: 'apr-1', decision: 'allow_session' })),
    ).toBe(true);
    expect(fakeSession.resolveApproval).toHaveBeenCalledWith('apr-1', 'allow_session');

    expect(await run('agent-edit', JSON.stringify({ id: 'edit-1', decision: 'accept' }))).toBe(
      true,
    );
    expect(fakeSession.resolveEdit).toHaveBeenCalledWith('edit-1', 'accept');

    expect(await run('agent-mode', 'invalid')).toBe(false);
    expect(await run('agent-mode', 'notebook')).toBe(true);
    expect(fakeSession.setApprovalMode).toHaveBeenCalledWith('notebook');

    // Browser Agent panel renders lazily too, and Jump to cell clamps append index === cellCount.
    expect(await run('toggle-agent')).toBe(true);
    expect(await screen.findByRole('log', { name: 'Agent transcript' })).toBeInTheDocument();
    await userEvent.click(screen.getByRole('button', { name: 'Jump to cell' }));
    expect(goToCell).toHaveBeenCalledWith(1);

    expect(await run('agent-stop')).toBe(true);
    expect(fakeSession.stop).toHaveBeenCalledTimes(1);

    expect(await run('agent-reset')).toBe(true);
    expect(fakeSession.reset).toHaveBeenCalledTimes(1);

    // Renaming the notebook preserves the durable storageKey instead of orphaning IndexedDB history.
    const originalStorageKey = createdOptions.storageKey;
    act(() => mocks.onRenamed?.('Users/me/project/Io.ipynb', 'Users/me/project/Europa.ipynb'));
    await waitFor(() =>
      expect(createdOptions.target.notebookPath()).toBe('Users/me/project/Europa.ipynb'),
    );
    // Session kept the same storage key (no second session with an orphaned key created).
    expect(mocks.createAgentSession).toHaveBeenCalledTimes(1);
    expect(originalStorageKey).toContain('Users/me/project/Io.ipynb');
    vi.unstubAllGlobals();
  });

  it('gives the agent no publish hook on the in-app backend, and refuses run all with no pane hook (#1150)', async () => {
    saveAgentSettings({ ...DEFAULT_SETTINGS, enabled: true });
    const fakeSession = {
      snapshot: {
        enabled: true,
        status: 'idle' as const,
        messages: [],
        pendingApproval: null,
        pendingEdits: [],
        sessionAllowed: false,
        approvalMode: 'ask' as const,
        sessionScopes: [],
        autoRunCount: 0,
        maxAutoRuns: 8,
        modelLabel: 'Anthropic · claude-sonnet-5-5',
      },
      subscribe: vi.fn(() => () => {}),
      ready: vi.fn(async () => {}),
      send: vi.fn(async () => {}),
      stop: vi.fn(async () => {}),
      resolveApproval: vi.fn(() => true),
      resolveEdit: vi.fn(() => true),
      setApprovalMode: vi.fn(),
      refreshTargetState: vi.fn(),
      reset: vi.fn(async () => {}),
      dispose: vi.fn(async () => {}),
    } as unknown as AgentSessionHandle;
    mocks.createAgentSession.mockReturnValue(fakeSession);

    mocks.controller = { dirty: false, save: vi.fn(async () => true) };
    const backendConfig: BackendConfig = { kind: 'browser' };
    const fake = fakeServices({
      'Users/me/project': [{ name: 'Io.ipynb', type: 'notebook' }],
    });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services, backendConfig));
    history.replaceState(
      null,
      '',
      '/?kernels=server&dir=/Users/me/project&open=/Users/me/project/Io.ipynb',
    );
    render(<App />);
    await screen.findByTestId('pane');

    expect(await window.ganymede!.command('agent-open', 'on')).toBe(true);
    await waitFor(() => expect(mocks.createAgentSession).toHaveBeenCalledTimes(1));
    const createdOptions = mocks.createAgentSession.mock.calls[0]![0] as {
      target: {
        restartAndRunAll: (signal?: AbortSignal) => Promise<unknown>;
        publishPage?: unknown;
      };
    };
    expect(createdOptions.target.publishPage).toBeUndefined();
    expect(await createdOptions.target.restartAndRunAll()).toEqual({
      ok: false,
      results: [],
      error: 'No notebook is open.',
    });
  });

  it("wires the agent's data_query to the notebook's folder, inside the workspace (#1157)", async () => {
    saveAgentSettings({ ...DEFAULT_SETTINGS, enabled: true });
    const fakeSession = {
      snapshot: {
        enabled: true,
        status: 'idle' as const,
        messages: [],
        pendingApproval: null,
        pendingEdits: [],
        sessionAllowed: false,
        approvalMode: 'ask' as const,
        sessionScopes: [],
        autoRunCount: 0,
        maxAutoRuns: 8,
        modelLabel: 'Anthropic · claude-sonnet-5-5',
      },
      subscribe: vi.fn(() => () => {}),
      ready: vi.fn(async () => {}),
      send: vi.fn(async () => {}),
      stop: vi.fn(async () => {}),
      resolveApproval: vi.fn(() => true),
      resolveEdit: vi.fn(() => true),
      setApprovalMode: vi.fn(),
      refreshTargetState: vi.fn(),
      reset: vi.fn(async () => {}),
      dispose: vi.fn(async () => {}),
    } as unknown as AgentSessionHandle;
    mocks.createAgentSession.mockReturnValue(fakeSession);

    mocks.controller = { dirty: false, save: vi.fn(async () => true) };
    const fake = fakeServices({
      'Users/me/project': [{ name: 'Io.ipynb', type: 'notebook' }],
    });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services, { kind: 'browser' }));
    history.replaceState(
      null,
      '',
      '/?kernels=server&dir=/Users/me/project&open=/Users/me/project/Io.ipynb',
    );
    render(<App />);
    await screen.findByTestId('pane');

    expect(await window.ganymede!.command('agent-open', 'on')).toBe(true);
    await waitFor(() => expect(mocks.createAgentSession).toHaveBeenCalledTimes(1));
    const createdOptions = mocks.createAgentSession.mock.calls[0]![0] as {
      target: { dataQuery?: (sql: string, options: { maxRows: number }) => Promise<unknown> };
    };
    expect(createdOptions.target.dataQuery).toBeTypeOf('function');
    // Refused before any DuckDB work, so this needs no engine in the page.
    await expect(
      createdOptions.target.dataQuery!('drop table moons', { maxRows: 20 }),
    ).rejects.toThrow('data_query only reads: DROP is not allowed.');
    // Paths are read from the notebook's folder, and none may leave the workspace.
    await expect(
      createdOptions.target.dataQuery!(`select * from '../outside.csv'`, { maxRows: 20 }),
    ).rejects.toThrow('../outside.csv is outside the workspace.');

    // A file beside the notebook is read from the notebook's folder.
    const getFile = fake.contents.get.getMockImplementation()!;
    fake.contents.get.mockImplementation(((path: string, opts?: { content?: boolean }) =>
      path === 'Users/me/project/moons.csv'
        ? Promise.resolve(
            opts?.content === false
              ? { path, name: 'moons.csv', type: 'file', size: 8 }
              : { path, name: 'moons.csv', type: 'file', format: 'text', content: 'name\nIo\n' },
          )
        : (getFile as (...args: unknown[]) => unknown)(path, opts)) as never);
    const register = vi.fn();
    mocks.openEngine = async () => ({
      register,
      query: async (sql: string) => ({
        schema: { fields: [] },
        toArray: () => (sql.startsWith('select count(*)') ? [{ toJSON: () => ({ n: 1 }) }] : []),
      }),
      stream: async () => ({ schema: { fields: [] }, batches: [], more: false }),
      close: async () => {},
    });
    try {
      await expect(
        createdOptions.target.dataQuery!(`select * from 'moons.csv'`, { maxRows: 20 }),
      ).resolves.toMatchObject({ files: ['Users/me/project/moons.csv'] });
      expect(register.mock.calls.map(call => call[0])).toEqual(['moons.csv']);
    } finally {
      mocks.openEngine = undefined;
    }
  });

  it('preserves the durable agent storageKey when an enclosing folder is renamed via file-moved (#123, #249)', async () => {
    saveAgentSettings({ ...DEFAULT_SETTINGS, enabled: true });
    const fakeSession = {
      snapshot: {
        enabled: true,
        status: 'idle' as const,
        messages: [],
        pendingApproval: null,
        pendingEdits: [],
        sessionAllowed: false,
        approvalMode: 'ask' as const,
        sessionScopes: [],
        autoRunCount: 0,
        maxAutoRuns: 8,
        modelLabel: 'Anthropic · claude-sonnet-5-5',
      },
      subscribe: vi.fn(() => () => {}),
      ready: vi.fn(async () => {}),
      send: vi.fn(async () => {}),
      stop: vi.fn(async () => {}),
      resolveApproval: vi.fn(() => true),
      resolveEdit: vi.fn(() => true),
      setApprovalMode: vi.fn(),
      refreshTargetState: vi.fn(),
      reset: vi.fn(async () => {}),
      dispose: vi.fn(async () => {}),
    } as unknown as AgentSessionHandle;
    mocks.createAgentSession.mockReturnValue(fakeSession);

    mocks.controller = { dirty: false, save: vi.fn(async () => true) };
    const backendConfig: BackendConfig = { kind: 'ganymede', url: '', token: '' };
    const fake = fakeServices({
      'Users/me/project': [{ name: 'Io.ipynb', type: 'notebook' }],
    });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services, backendConfig));
    history.replaceState(
      null,
      '',
      '/?kernels=server&dir=/Users/me/project&open=/Users/me/project/Io.ipynb',
    );
    render(<App />);
    await screen.findByTestId('pane');

    const run = window.ganymede!.command;
    expect(await run('agent-open', 'on')).toBe(true);
    await waitFor(() => expect(mocks.createAgentSession).toHaveBeenCalledTimes(1));
    await waitFor(() => expect(fakeSession.ready).toHaveBeenCalledTimes(1));

    const createdOptions = mocks.createAgentSession.mock.calls[0]![0] as {
      storageKey: string;
      target: { notebookPath: () => string | undefined };
    };
    const originalStorageKey = createdOptions.storageKey;
    expect(originalStorageKey).toContain('Users/me/project/Io.ipynb');

    setNotifyFinishedEnabled(recentsKey(backendConfig), 'Users/me/project/Io.ipynb', true);
    // Rename the enclosing folder via native `file-moved`, which flows through `followFolder`.
    expect(
      await run('file-moved', JSON.stringify({ from: 'Users/me/project', to: 'Users/me/renamed' })),
    ).toBe(true);
    await waitFor(() =>
      expect(screen.getByTestId('pane')).toHaveTextContent('Users/me/renamed/Io.ipynb'),
    );
    await waitFor(() =>
      expect(createdOptions.target.notebookPath()).toBe('Users/me/renamed/Io.ipynb'),
    );

    // "Notify when finished" moved with the folder (#1391).
    expect(notifyFinishedEnabled(recentsKey(backendConfig), 'Users/me/renamed/Io.ipynb')).toBe(
      true,
    );
    expect(notifyFinishedEnabled(recentsKey(backendConfig), 'Users/me/project/Io.ipynb')).toBe(
      false,
    );
    resetNotifySettingsForTests();

    // `moveAgentStorageKeys` kept the session attached to its original durable key without recreating it.
    expect(mocks.createAgentSession).toHaveBeenCalledTimes(1);
    expect(fakeSession.dispose).not.toHaveBeenCalled();
    expect(mappedAgentStorageKey(backendConfig, 'Users/me/renamed/Io.ipynb', undefined)).toBe(
      originalStorageKey,
    );
  });

  it('delivers agent stop and reset calls made while agent-runtime is still importing (#123)', async () => {
    saveAgentSettings({ ...DEFAULT_SETTINGS, enabled: true });

    const makeSession = (status: 'idle' | 'running') =>
      ({
        snapshot: {
          enabled: true,
          status,
          messages: [],
          pendingApproval: null,
          pendingEdits: [],
          sessionAllowed: false,
          approvalMode: 'ask' as const,
          sessionScopes: [],
          autoRunCount: 0,
          maxAutoRuns: 8,
          modelLabel: 'Anthropic · claude-sonnet-5-5',
        },
        subscribe: vi.fn(() => () => {}),
        ready: vi.fn(async () => {}),
        send: vi.fn(async () => {}),
        stop: vi.fn(async () => {}),
        resolveApproval: vi.fn(() => true),
        resolveEdit: vi.fn(() => true),
        setApprovalMode: vi.fn(),
        refreshTargetState: vi.fn(),
        reset: vi.fn(async () => {}),
        dispose: vi.fn(async () => {}),
      }) as unknown as AgentSessionHandle;

    const firstSession = makeSession('running');
    const secondSession = makeSession('idle');
    mocks.createAgentSession.mockReturnValueOnce(firstSession).mockReturnValueOnce(secondSession);

    mocks.controller = { dirty: false, save: vi.fn(async () => true) };
    const fake = fakeServices({
      '': [
        { name: 'Io.ipynb', type: 'notebook' },
        { name: 'Europa.ipynb', type: 'notebook' },
      ],
    });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');

    const run = window.ganymede!.command;
    // Mount the lazy Agent panel once on Io.ipynb (in 'running' status so both Stop and New render),
    // and keep appAgent on so switching notebooks transitions loadedAgentKey directly without hiding it.
    expect(await run('agent-open', 'on')).toBe(true);
    expect(await run('toggle-agent')).toBe(true);
    await screen.findByRole('button', { name: 'Stop' });
    await waitFor(() => expect(firstSession.ready).toHaveBeenCalledTimes(1));

    // Switch to Europa.ipynb synchronously: cleanup clears agentSessionRef.current to null and
    // queues a fresh dynamic import('./lib/agent-runtime') in agentReadyRef.current.
    act(() => {
      void run('open', 'Europa.ipynb');
    });
    expect(mocks.createAgentSession).toHaveBeenCalledTimes(1);

    // Invoke both panel buttons and both native commands before the dynamic import resolves.
    fireEvent.click(screen.getByRole('button', { name: 'Stop' }));
    fireEvent.click(screen.getByRole('button', { name: 'New' }));
    const stopCmd = run('agent-stop');
    const resetCmd = run('agent-reset');

    expect(await stopCmd).toBe(true);
    expect(await resetCmd).toBe(true);
    await waitFor(() => expect(secondSession.stop).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(secondSession.reset).toHaveBeenCalledTimes(2));
    expect(firstSession.stop).not.toHaveBeenCalled();
    expect(firstSession.reset).not.toHaveBeenCalled();
  });

  it('tells the app what is running and shuts kernels down for it', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    mocks.controller = { dirty: false, save: vi.fn(async () => true) };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await waitFor(() => expect(states.at(-1)).toMatchObject({ path: 'Io.ipynb', running: [] }));

    const session = (id: string, path: string) =>
      ({
        id,
        path,
        name: '',
        type: 'notebook',
        kernel: { id: `k-${id}`, name: 'python3' },
      }) as never;
    act(() =>
      fake.setRunning([
        session('s1', 'Io.ipynb'),
        session('s2', 'Europa.ipynb'),
        session('s3', 'Callisto.ipynb'),
      ]),
    );
    await waitFor(() =>
      expect(states.at(-1)?.running).toEqual([
        {
          id: 's1',
          path: 'Io.ipynb',
          kernel: 'Python 3',
          state: null,
          kernelId: 'k-s1',
          memory: null,
        },
        {
          id: 's2',
          path: 'Europa.ipynb',
          kernel: 'Python 3',
          state: null,
          kernelId: 'k-s2',
          memory: null,
        },
        {
          id: 's3',
          path: 'Callisto.ipynb',
          kernel: 'Python 3',
          state: null,
          kernelId: 'k-s3',
          memory: null,
        },
      ]),
    );

    const run = window.ganymede!.command;
    // By id, or by path as the app passes it.
    expect(await run('shutdown-kernel', 's2')).toBe(true);
    expect(fake.sessions.shutdown).toHaveBeenLastCalledWith('s2');
    expect(await run('shutdown-kernel', '/Callisto.ipynb')).toBe(true);
    expect(fake.sessions.shutdown).toHaveBeenLastCalledWith('s3');
    expect(await run('shutdown-kernel', 'nothing')).toBe(false);
    // All but the open notebook's.
    fake.sessions.shutdown.mockClear();
    expect(await run('shutdown-others')).toBe(true);
    expect(fake.sessions.shutdown.mock.calls).toEqual([['s2'], ['s3']]);
    // A failed shutdown is false, not a rejection, and the rest still run.
    fake.sessions.shutdown.mockClear();
    fake.sessions.shutdown.mockRejectedValueOnce(new Error('gone'));
    expect(await run('shutdown-others')).toBe(false);
    expect(fake.sessions.shutdown.mock.calls).toEqual([['s2'], ['s3']]);
    fake.sessions.shutdown.mockRejectedValueOnce(new Error('gone'));
    expect(await run('shutdown-kernel', 's2')).toBe(false);
    vi.unstubAllGlobals();
  });

  it('tells the app where kernels run, and when that remote isn’t answering (#832)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    mocks.controller = { dirty: false, save: vi.fn(async () => true) };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    // What the server says of the remote kernels run on: JupyterLab's
    // kernelspec manager drops these keys, so the page asks itself.
    (fake.services as unknown as { serverSettings: unknown }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://server/',
        fetch: (async () =>
          new Response(
            JSON.stringify({
              kernelspecs: { python3: { name: 'python3', gateway: true } },
              gateway: {
                name: 'workmbp',
                reachable: false,
                error: 'gateway: error sending request',
              },
            }),
          )) as unknown as typeof fetch,
      });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await waitFor(() =>
      expect(states.at(-1)).toMatchObject({
        kernels: [{ name: 'python3', displayName: 'Python 3', device: false, gateway: 'workmbp' }],
        kernelsRemote: {
          name: 'workmbp',
          reachable: false,
          error: 'gateway: error sending request',
        },
      }),
    );

    // The toolbar's kernel menu names where a kernel runs, and says when
    // that remote isn't answering.
    await userEvent.click(screen.getByRole('button', { name: /^(Saved|Edited|Locked)/ }));
    const menu = await screen.findByRole('menu', { name: 'Notebook and Kernel' });
    expect(
      within(menu).getByRole('menuitemradio', { name: 'Python 3 · workmbp' }),
    ).toBeInTheDocument();
    expect(
      within(menu).getByRole('menuitem', {
        name: 'workmbp isn’t answering: gateway: error sending request',
      }),
    ).toBeDisabled();
    // The pane gets the same places, for its notice's kernel picker.
    expect(mocks.places).toEqual({
      remote: { name: 'workmbp', reachable: false, error: 'gateway: error sending request' },
      gateway: ['python3'],
    });
    vi.unstubAllGlobals();
  });

  it('says in a machine’s window that the machine’s remote isn’t answering (#832)', async () => {
    mocks.controller = { dirty: false, save: vi.fn(async () => true) };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    (fake.services as unknown as { serverSettings: unknown }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:1/machines/mini-1/',
        fetch: (async () =>
          new Response(
            JSON.stringify({
              kernelspecs: { python3: { name: 'python3', gateway: true } },
              gateway: { name: 'workmbp', reachable: false, error: 'gateway: timed out' },
            }),
          )) as unknown as typeof fetch,
      });
    mocks.connect.mockImplementation(async c => fakeBackend(fake.services, c));
    history.replaceState(null, '', '/?machine=mini-1&machine_name=m4mini&open=Io.ipynb');
    render(<App />);
    await userEvent.click(await screen.findByRole('button', { name: /^(Saved|Edited|Locked)/ }));
    const menu = await screen.findByRole('menu', { name: 'Notebook and Kernel' });
    expect(
      await within(menu).findByRole('menuitem', {
        name: 'm4mini runs kernels on workmbp, which isn’t answering',
      }),
    ).toBeDisabled();
  });

  it('reads the kernels’ memory while the app’s Running list asks for it (#241)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    mocks.controller = { dirty: false, save: vi.fn(async () => true) };
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    const asked: string[] = [];
    (fake.services as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://server/',
        fetch: ((input: RequestInfo) => {
          const url = typeof input === 'string' ? input : input.url;
          // The kernel list is asked for on its own (#832); this records
          // the memory reads.
          if (url.includes('kernel_usage')) asked.push(url);
          return Promise.resolve(
            new Response(JSON.stringify({ content: { kernel_memory: 2048 } })),
          );
        }) as typeof fetch,
      });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&chrome=native&open=Io.ipynb');
    render(<App />);
    await waitFor(() => expect(states.at(-1)).toMatchObject({ path: 'Io.ipynb' }));
    act(() =>
      fake.setRunning([
        {
          id: 's1',
          path: 'Io.ipynb',
          name: '',
          type: 'notebook',
          kernel: { id: 'k1', name: 'python3' },
        } as never,
      ]),
    );
    await waitFor(() =>
      expect(states.at(-1)?.running).toMatchObject([{ kernelId: 'k1', memory: null }]),
    );
    // Not asked until the list shows.
    expect(asked).toEqual([]);

    const run = window.ganymede!.command;
    expect(await run('watch-memory', 'yes')).toBe(false);
    expect(await run('watch-memory', 'on')).toBe(true);
    await waitFor(() =>
      expect(states.at(-1)?.running).toMatchObject([{ kernelId: 'k1', memory: 2048 }]),
    );
    expect(asked[0]).toMatch(/kernel_usage\/get_usage\/k1/);
    expect(await run('watch-memory', 'off')).toBe(true);
    // The app says whether its window is the active one (#1391).
    expect(await run('window-active', 'maybe')).toBe(false);
    expect(await run('window-active', 'on')).toBe(true);
    expect(windowActive()).toBe(true);
    expect(await run('window-active', 'off')).toBe(true);
    expect(windowActive()).toBe(false);
    resetWindowActiveForTests();
    // The iPhone app says whether the keyboard is up (ganymede#1241).
    expect(await run('on-screen-keyboard', 'maybe')).toBe(false);
    expect(appKeyboardUp()).toBeUndefined();
    expect(await run('on-screen-keyboard', 'on')).toBe(true);
    expect(appKeyboardUp()).toBe(true);
    expect(await run('on-screen-keyboard', 'off')).toBe(true);
    expect(appKeyboardUp()).toBe(false);
    resetAppKeyboardForTests();
    vi.unstubAllGlobals();
  });

  it('searches and keeps Recents for the app’s own sidebar (#240)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
        // The app opens other files from its own server.
        openFile: { postMessage: () => {} },
      },
    });
    mocks.controller = { dirty: false, save: vi.fn(async () => true) };
    const fake = fakeServices({
      '': [
        { name: 'Io.ipynb', type: 'notebook' },
        { name: 'moons', type: 'directory' },
      ],
      moons: [{ name: 'Europa.ipynb', type: 'notebook' }],
    });
    const backend = fakeBackend(fake.services);
    mocks.connect.mockResolvedValue(backend);
    history.replaceState(null, '', '/?kernels=server&chrome=native&open=Io.ipynb');
    render(<App />);
    await waitFor(() =>
      expect(states.at(-1)).toMatchObject({
        path: 'Io.ipynb',
        recents: ['Io.ipynb'],
        search: null,
      }),
    );

    const run = window.ganymede!.command;
    expect(await run('search', 'not json')).toBe(false);
    expect(await run('search', JSON.stringify({ query: 'eur' }))).toBe(true);
    await waitFor(
      () =>
        expect(states.at(-1)?.search).toEqual({
          query: 'eur',
          matches: [
            { path: 'moons/Europa.ipynb', name: 'Europa.ipynb', type: 'notebook', snippet: null },
          ],
          searching: false,
          truncated: false,
          error: null,
          opensFiles: true,
        }),
      { timeout: 3000 },
    );
    // A new query never shows the last one's matches under it.
    const before = states.length;
    expect(await run('search', JSON.stringify({ query: 'io' }))).toBe(true);
    await waitFor(
      () => expect(states.at(-1)?.search).toMatchObject({ query: 'io', searching: false }),
      {
        timeout: 3000,
      },
    );
    const forIo = states.slice(before).map(s => s.search as { query: string; matches: unknown[] });
    expect(forIo.every(s => s.query === 'io')).toBe(true);
    expect(forIo.flatMap(s => s.matches)).not.toContainEqual(
      expect.objectContaining({ name: 'Europa.ipynb' }),
    );
    expect(await run('search', JSON.stringify({ query: '' }))).toBe(true);
    await waitFor(() => expect(states.at(-1)?.search).toBeNull());

    // Renames and deletes made by the app itself (#240). Recents drops a
    // notebook that isn't there, so the move goes to one that is.
    expect(await run('file-moved', 'not json')).toBe(false);
    // A Run with Parameters sheet follows the move, and the app's opening
    // the moved notebook doesn't close it (a run keeps going).
    expect(await run('run-with-params')).toBe(true);
    const sheet = await screen.findByRole('dialog', { name: /with Parameters/ });
    const move = { from: 'Io.ipynb', to: 'moons/Europa.ipynb' };
    chooseView(recentsKey(backend.config), 'Io.ipynb', false);
    const place = { cell: 'c1', offset: 4, cells: 3 };
    savePosition(recentsKey(backend.config), 'Io.ipynb', place);
    // "Notify when finished" follows the rename too (#1391).
    setNotifyFinishedEnabled(recentsKey(backend.config), 'Io.ipynb', true);
    expect(await run('file-moved', JSON.stringify(move))).toBe(true);
    expect(notifyFinishedEnabled(recentsKey(backend.config), 'moons/Europa.ipynb')).toBe(true);
    expect(notifyFinishedEnabled(recentsKey(backend.config), 'Io.ipynb')).toBe(false);
    resetNotifySettingsForTests();
    expect(chosenView(recentsKey(backend.config), 'moons/Europa.ipynb')).toBe(false);
    expect(readPosition(recentsKey(backend.config), 'moons/Europa.ipynb')).toEqual(place);
    expect(readPosition(recentsKey(backend.config), 'Io.ipynb')).toBeUndefined();
    forgetChosenViews();
    forgetPositions();
    // The app sends the two as separate tasks: a render can land between.
    await act(() => new Promise(r => setTimeout(r, 100)));
    expect(await run('open', 'moons/Europa.ipynb')).toBe(true);
    await waitFor(() => expect(states.at(-1)?.path).toBe('moons/Europa.ipynb'));
    expect(screen.getByRole('dialog', { name: /with Parameters/ })).toBe(sheet);
    await userEvent.click(within(sheet).getByRole('button', { name: 'Cancel' }));
    await waitFor(() => expect(states.at(-1)?.recents).toEqual(['moons/Europa.ipynb']));
    expect(await run('file-moved', JSON.stringify({ from: 'moons', to: null }))).toBe(true);
    await waitFor(() => expect(states.at(-1)?.recents).toEqual([]));

    expect(await run('clear-recents')).toBe(true);
    await waitFor(() => expect(states.at(-1)?.recents).toEqual([]));
    vi.unstubAllGlobals();
  });

  it('reports file-moved renames and deletes to kernelRelay on the app server only (#494)', async () => {
    const relay: unknown[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: () => {} },
        kernelRelay: { postMessage: (m: unknown) => relay.push(m) },
      },
    });
    localStorage.setItem('ganymede-ui:backend', JSON.stringify({ kind: 'ganymede', url: '' }));
    const tree = { '': [{ name: 'Io.ipynb', type: 'notebook' as const }] };
    mocks.connect.mockResolvedValue(fakeBackend(fakeServices(tree).services));
    const local = render(<App />);
    await waitFor(() => expect(window.ganymede?.command).toBeDefined());

    expect(
      await act(() =>
        window.ganymede!.command(
          'file-moved',
          JSON.stringify({ from: 'Io.ipynb', to: 'moons/Io.ipynb' }),
        ),
      ),
    ).toBe(true);
    expect(
      await act(() =>
        window.ganymede!.command('file-moved', JSON.stringify({ from: 'moons', to: null })),
      ),
    ).toBe(true);
    expect(relay).toEqual([
      { op: 'moved', from: 'Io.ipynb', to: 'moons/Io.ipynb' },
      { op: 'deleted', path: 'moons' },
    ]);
    local.unmount();

    // A remote server's file-moved must be refused and never post to kernelRelay.
    relay.length = 0;
    mocks.connect.mockResolvedValue(
      fakeBackend(fakeServices(tree).services, {
        kind: 'ganymede',
        url: 'http://io:8888',
        token: '',
      }),
    );
    const remote = render(<App />);
    await waitFor(() => expect(window.ganymede?.command).toBeDefined());
    expect(
      await act(() =>
        window.ganymede!.command('file-moved', JSON.stringify({ from: 'moons', to: null })),
      ),
    ).toBe(false);
    expect(relay).toEqual([]);
    remote.unmount();
    vi.unstubAllGlobals();
  });

  it('opens other files in the app’s editor, on the app’s server or its mount of a machine (#855)', async () => {
    const opened: unknown[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: { openFile: { postMessage: (m: unknown) => opened.push(m) } },
    });
    localStorage.setItem('ganymede-ui:backend', JSON.stringify({ kind: 'ganymede', url: '' }));
    const tree = { '': [{ name: 'notes.md', type: 'file' as const }] };
    mocks.connect.mockResolvedValue(fakeBackend(fakeServices(tree).services));
    const here = render(<App />);
    await userEvent.click(await screen.findByText('notes.md'));
    expect(opened).toEqual([{ path: 'notes.md' }]);
    here.unmount();

    // Another server's files aren't the app's to open.
    mocks.connect.mockResolvedValue(
      fakeBackend(fakeServices(tree).services, {
        kind: 'ganymede',
        url: 'http://io:8888',
        token: '',
      }),
    );
    const remote = render(<App />);
    // Not opened, though its file menu still works.
    const notes = (await screen.findByText('notes.md')).closest('button')!;
    expect(notes).toHaveAttribute('aria-disabled', 'true');
    await userEvent.click(notes);
    expect(opened).toEqual([{ path: 'notes.md' }]);
    // Nor do the app's renames and deletes move its Recents (#240).
    const gone = JSON.stringify({ from: 'notes.md', to: null });
    expect(await window.ganymede!.command('file-moved', gone)).toBe(false);
    remote.unmount();

    // A machine window is the same server's mount, so its files open too,
    // and its search says so (#855).
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        openFile: { postMessage: (m: unknown) => opened.push(m) },
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    mocks.connect.mockImplementation(async c => fakeBackend(fakeServices(tree).services, c));
    history.replaceState(null, '', '/?machine=mini-1&machine_name=m4mini');
    const machine = render(<App />);
    await userEvent.click(await screen.findByText('notes.md'));
    expect(opened).toEqual([{ path: 'notes.md' }, { path: 'notes.md' }]);
    machine.unmount();

    // Its search says the app opens the machine's files too (#855).
    history.replaceState(null, '', '/?machine=mini-1&machine_name=m4mini&chrome=native');
    render(<App />);
    expect(await window.ganymede!.command('search', JSON.stringify({ query: 'notes' }))).toBe(true);
    await waitFor(() =>
      expect(states.at(-1)?.search).toMatchObject({
        matches: [{ path: 'notes.md', name: 'notes.md' }],
        opensFiles: true,
      }),
    );
    vi.unstubAllGlobals();
  });

  it('opens CSV, TSV, JSON and Parquet files in the data view, in a browser too (#671)', async () => {
    localStorage.setItem('ganymede-ui:backend', JSON.stringify({ kind: 'ganymede', url: '' }));
    const tree = {
      '': [
        { name: 'moons.csv', type: 'file' as const },
        { name: 'notes.md', type: 'file' as const },
      ],
    };
    mocks.connect.mockResolvedValue(fakeBackend(fakeServices(tree).services));
    render(<App />);
    // A browser has no text editor: the other file stays disabled, the CSV opens.
    expect((await screen.findByText('notes.md')).closest('button')).toHaveAttribute(
      'aria-disabled',
      'true',
    );
    await userEvent.click(screen.getByText('moons.csv'));
    expect(await screen.findByTestId('data-pane')).toHaveAttribute('data-path', 'moons.csv');
    expect(screen.queryByRole('button', { name: 'Open as Text' })).toBeNull();
    expect(document.title).toBe('moons.csv');
  });

  it('routes a data file the app opens to the page, with Open as Text to its editor (#671)', async () => {
    const opened: unknown[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: { openFile: { postMessage: (m: unknown) => opened.push(m) } },
    });
    localStorage.setItem('ganymede-ui:backend', JSON.stringify({ kind: 'ganymede', url: '' }));
    const tree = { '': [{ name: 'moons.csv', type: 'file' as const }] };
    mocks.connect.mockResolvedValue(fakeBackend(fakeServices(tree).services));
    render(<App />);
    await userEvent.click(await screen.findByText('moons.csv'));
    // In the page, not the editor.
    expect(await screen.findByTestId('data-pane')).toHaveAttribute('data-path', 'moons.csv');
    expect(opened).toEqual([]);
    await userEvent.click(screen.getByRole('button', { name: 'Open as Text' }));
    expect(opened).toEqual([{ path: 'moons.csv' }]);
    vi.unstubAllGlobals();
  });

  it('opens the DuckDB console in the page, with no notebook open for the app (#679)', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
    const fake = fakeServices({
      '': [{ name: 'moons', type: 'directory' }],
      moons: [{ name: 'Io.ipynb', type: 'notebook' }],
    });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=moons/Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');
    await waitFor(() => expect(states.at(-1)).toMatchObject({ path: 'moons/Io.ipynb' }));

    expect(await window.ganymede!.command('new-duckdb-console', '/moons/')).toBe(true);
    // In the notebook's place, for the folder as the app gave it.
    expect(await screen.findByTestId('duck-console')).toHaveAttribute('data-folder', 'moons');
    expect(screen.queryByTestId('pane')).toBeNull();
    // The app's state has no path, so its notebook menus disable.
    await waitFor(() => expect(states.at(-1)).toMatchObject({ path: null }));

    // The app's close closes it; opening anything else does too.
    expect(await window.ganymede!.command('close')).toBe(true);
    await waitFor(() => expect(screen.queryByTestId('duck-console')).toBeNull());
    expect(await window.ganymede!.command('new-duckdb-console', '')).toBe(true);
    expect(await screen.findByTestId('duck-console')).toHaveAttribute('data-folder', '');
    await userEvent.click(screen.getByRole('button', { name: 'Open exported' }));
    await waitFor(() => expect(screen.queryByTestId('duck-console')).toBeNull());
    expect(await screen.findByTestId('pane')).toHaveTextContent('duckdb-console.ipynb');
    vi.unstubAllGlobals();
  });

  it('keeps the Notebook Access and Publish sheets through a native move of the notebook (#1282)', async () => {
    vi.stubGlobal('webkit', {
      messageHandlers: { state: { postMessage: () => {} }, openFile: { postMessage: () => {} } },
    });
    mocks.controller = { dirty: false, save: vi.fn(async () => true) };
    mocks.loadHostGrants.mockResolvedValue({
      path: 'Io.ipynb',
      grant: {},
      defaults: { read: [''], edit_self: true, run: [] },
    });
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&chrome=native&open=Io.ipynb');
    render(<App />);
    expect(await screen.findByTestId('pane')).toHaveTextContent('Io.ipynb');
    const move = (from: string, to: string) =>
      window.ganymede!.command('file-moved', JSON.stringify({ from, to }));

    await waitFor(async () => expect(await window.ganymede!.command('publish')).toBe(true));
    const publish = await screen.findByRole('dialog', { name: /Publish/ });
    expect(await move('Io.ipynb', 'Europa.ipynb')).toBe(true);
    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('Europa.ipynb'));
    await act(() => new Promise(r => setTimeout(r, 100)));
    expect(screen.getByRole('dialog', { name: /Publish/ })).toBe(publish);
    await userEvent.click(within(publish).getByRole('button', { name: 'Cancel' }));

    expect(await window.ganymede!.command('notebook-access')).toBe(true);
    expect(await screen.findByText(/Access for Europa\.ipynb/)).toBeInTheDocument();
    await waitFor(() => expect(mocks.loadHostGrants).toHaveBeenCalled());
    const loads = mocks.loadHostGrants.mock.calls.length;
    expect(await move('Europa.ipynb', 'Callisto.ipynb')).toBe(true);
    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('Callisto.ipynb'));
    await act(() => new Promise(r => setTimeout(r, 100)));
    expect(screen.getByText(/Access for Europa\.ipynb/)).toBeInTheDocument();
    // The same sheet, not a remount that loads the grants again.
    expect(mocks.loadHostGrants).toHaveBeenCalledTimes(loads);
    vi.unstubAllGlobals();
  });

  it('opens a fresh DuckDB console each time, and keeps one through a move of its folder (#679)', async () => {
    vi.stubGlobal('webkit', {
      messageHandlers: { state: { postMessage: () => {} }, openFile: { postMessage: () => {} } },
    });
    const fake = fakeServices({ '': [{ name: 'moons', type: 'directory' }], moons: [] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&chrome=native');
    render(<App />);
    await waitFor(() => expect(window.ganymede).toBeDefined());
    const console = () => screen.getByTestId('duck-console');

    await commandOnceConnected('new-duckdb-console', 'moons/inner');
    await screen.findByTestId('duck-console');
    const first = console().dataset.mount;
    // New DuckDB Console on the same folder is a new console.
    expect(await window.ganymede!.command('new-duckdb-console', 'moons/inner')).toBe(true);
    await waitFor(() => expect(console().dataset.mount).not.toBe(first));
    const second = console().dataset.mount;

    // A rename of a folder it's in moves it, and keeps it.
    const move = { from: 'moons', to: 'satellites' };
    expect(await window.ganymede!.command('file-moved', JSON.stringify(move))).toBe(true);
    await waitFor(() => expect(console()).toHaveAttribute('data-folder', 'satellites/inner'));
    expect(console().dataset.mount).toBe(second);
    // Others leave it.
    const other = { from: 'mo', to: 'x' };
    expect(await window.ganymede!.command('file-moved', JSON.stringify(other))).toBe(true);
    expect(console()).toHaveAttribute('data-folder', 'satellites/inner');
    // A delete of it closes it.
    const gone = { from: 'satellites', to: null };
    expect(await window.ganymede!.command('file-moved', JSON.stringify(gone))).toBe(true);
    await waitFor(() => expect(screen.queryByTestId('duck-console')).toBeNull());
    vi.unstubAllGlobals();
  });

  describe('DuckDB console tabs (#729)', () => {
    type Posted = Record<string, unknown>;
    const stubApp = (tabs: boolean) => {
      const opened: Posted[] = [];
      const states: Posted[] = [];
      vi.stubGlobal('webkit', {
        messageHandlers: {
          state: { postMessage: (m: Posted) => states.push(m) },
          openFile: { postMessage: () => {} },
          ...(tabs ? { openTab: { postMessage: (m: Posted) => opened.push(m) } } : {}),
        },
      });
      return { opened, states };
    };
    const connectTo = () => {
      const fake = fakeServices({
        '': [{ name: 'moons', type: 'directory' }],
        moons: [{ name: 'Io.ipynb', type: 'notebook' }],
      });
      mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    };

    it('asks the app for a console tab and leaves the notebook open', async () => {
      const { opened } = stubApp(true);
      mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
      connectTo();
      history.replaceState(null, '', '/?kernels=server&chrome=native&open=moons/Io.ipynb');
      render(<App />);
      await screen.findByTestId('pane');

      expect(await window.ganymede!.command('new-duckdb-console', '/moons/')).toBe(true);
      expect(opened).toEqual([{ console: 'duckdb', folder: 'moons' }]);
      // The notebook stays; nothing replaced it.
      expect(screen.getByTestId('pane')).toHaveTextContent('moons/Io.ipynb');
      expect(screen.queryByTestId('duck-console')).toBeNull();
      // Every call is another request, and so another console.
      expect(await window.ganymede!.command('new-duckdb-console', '')).toBe(true);
      expect(opened.at(-1)).toEqual({ console: 'duckdb', folder: '' });
      expect(opened).toHaveLength(2);
      vi.unstubAllGlobals();
    });

    it('shows the console for the launch folder, and opens notebooks in other tabs', async () => {
      const { opened, states } = stubApp(true);
      connectTo();
      history.replaceState(null, '', '/?kernels=server&chrome=native&dir=moons&console=duckdb');
      render(<App />);

      expect(await screen.findByTestId('duck-console')).toHaveAttribute('data-folder', 'moons');
      // The app's state has no notebook, so its inspector and menus stand down.
      await waitFor(() => expect(states.at(-1)).toMatchObject({ path: null }));
      // A reload keeps the console: the parameter stays in the URL.
      expect(window.location.search).toContain('console=duckdb');
      expect(window.location.search).toContain('dir=moons');

      // The console's own open action, and the app's sidebar.
      await userEvent.click(screen.getByRole('button', { name: 'Open exported' }));
      expect(opened).toEqual([{ path: 'duckdb-console.ipynb' }]);
      expect(await window.ganymede!.command('open', 'moons/Io.ipynb')).toBe(true);
      expect(opened.at(-1)).toEqual({ path: 'moons/Io.ipynb' });
      // The console keeps running: still there, the same one, nothing opened in the page.
      expect(screen.getByTestId('duck-console')).toHaveAttribute('data-mount');
      expect(screen.queryByTestId('pane')).toBeNull();
      // Its tab closes with the window, not through the page.
      expect(await window.ganymede!.command('close')).toBe(false);
      expect(screen.getByTestId('duck-console')).toBeInTheDocument();
      // New DuckDB Console from the page is another tab.
      expect(await window.ganymede!.command('new-duckdb-console', 'moons')).toBe(true);
      expect(opened.at(-1)).toEqual({ console: 'duckdb', folder: 'moons' });
      expect(screen.getAllByTestId('duck-console')).toHaveLength(1);
      vi.unstubAllGlobals();
    });

    it('opens new and example notebooks in tabs from a console tab', async () => {
      const { opened } = stubApp(true);
      const fake = fakeServices({ '': [{ name: 'moons', type: 'directory' }], moons: [] });
      fake.contents.newUntitled.mockResolvedValue(
        entry({ name: 'Untitled.ipynb', path: 'moons/Untitled.ipynb', type: 'notebook' }),
      );
      fake.contents.get.mockImplementation(async (path: string) =>
        path.endsWith('.ipynb')
          ? entry({ name: path, type: 'notebook', content: { metadata: {}, cells: [] } })
          : entry({ name: '', path: '', type: 'directory', content: [] }),
      );
      mocks.connect.mockResolvedValue(fakeBackend(fake.services));
      mocks.copyExamples = async () => 'moons/Examples/Intro.ipynb';
      history.replaceState(null, '', '/?kernels=server&chrome=native&dir=moons&console=duckdb');
      render(<App />);
      await screen.findByTestId('duck-console');

      expect(await window.ganymede!.command('new-notebook', 'moons')).toBe(true);
      expect(opened).toHaveLength(1);
      expect(opened[0]).toMatchObject({
        path: expect.stringMatching(/^moons\/Untitled.*\.ipynb$/),
      });
      expect(await window.ganymede!.command('open-examples', 'moons')).toBe(true);
      expect(opened).toHaveLength(2);
      expect(opened[1]).toEqual({ path: 'moons/Examples/Intro.ipynb' });
      // The console stayed, and the URL never gained an `open`.
      expect(screen.getByTestId('duck-console')).toBeInTheDocument();
      expect(screen.queryByTestId('pane')).toBeNull();
      expect(window.location.search).not.toContain('open=');
      vi.unstubAllGlobals();
    });

    it('reuses an empty start tab for the first new notebook and opens subsequent ones in new tabs', async () => {
      const { opened } = stubApp(true);
      const fake = fakeServices({ '': [{ name: 'moons', type: 'directory' }], moons: [] });
      fake.contents.newUntitled
        .mockResolvedValueOnce(
          entry({ name: 'Untitled.ipynb', path: 'moons/Untitled.ipynb', type: 'notebook' }),
        )
        .mockResolvedValueOnce(
          entry({ name: 'Untitled2.ipynb', path: 'moons/Untitled2.ipynb', type: 'notebook' }),
        )
        .mockResolvedValueOnce(
          entry({ name: 'Untitled3.ipynb', path: 'moons/Untitled3.ipynb', type: 'notebook' }),
        );
      fake.contents.get.mockImplementation(async (path: string) =>
        path.endsWith('.ipynb')
          ? entry({ name: path, type: 'notebook', content: { metadata: {}, cells: [] } })
          : entry({ name: '', path: '', type: 'directory', content: [] }),
      );
      mocks.connect.mockResolvedValue(fakeBackend(fake.services));
      history.replaceState(null, '', '/?kernels=server&chrome=native&dir=moons');
      render(<App />);
      await waitFor(() => expect(window.ganymede).toBeDefined());

      // First Cmd-N on the empty start screen opens in place (no stray empty tab).
      await commandOnceConnected('new-notebook', 'moons');
      await waitFor(() =>
        expect(screen.getByTestId('pane')).toHaveTextContent('moons/Untitled.ipynb'),
      );
      expect(opened).toEqual([]);

      // Subsequent Cmd-N presses open each new notebook in a new tab, leaving
      // the current tab untouched.
      expect(await window.ganymede!.command('new-notebook', 'moons')).toBe(true);
      expect(await window.ganymede!.command('new-notebook', 'moons')).toBe(true);
      expect(opened).toEqual([
        { path: 'moons/Untitled2.ipynb' },
        { path: 'moons/Untitled3.ipynb' },
      ]);
      expect(screen.getByTestId('pane')).toHaveTextContent('moons/Untitled.ipynb');
      vi.unstubAllGlobals();
    });

    it('routes a second concurrent new-notebook on an empty start tab to a new tab', async () => {
      const { opened } = stubApp(true);
      const fake = fakeServices({ '': [{ name: 'moons', type: 'directory' }], moons: [] });
      let resolveFirst!: (v: unknown) => void;
      let resolveSecond!: (v: unknown) => void;
      fake.contents.newUntitled
        .mockImplementationOnce(() => new Promise(r => (resolveFirst = r)))
        .mockImplementationOnce(() => new Promise(r => (resolveSecond = r)));
      fake.contents.get.mockImplementation(async (path: string) =>
        path.endsWith('.ipynb')
          ? entry({ name: path, type: 'notebook', content: { metadata: {}, cells: [] } })
          : entry({ name: '', path: '', type: 'directory', content: [] }),
      );
      mocks.connect.mockResolvedValue(fakeBackend(fake.services));
      history.replaceState(null, '', '/?kernels=server&chrome=native&dir=moons');
      render(<App />);
      await waitFor(() => expect(window.ganymede).toBeDefined());
      await waitForBackend();

      const first = window.ganymede!.command('new-notebook', 'moons');
      const second = window.ganymede!.command('new-notebook', 'moons');
      resolveFirst(
        entry({ name: 'Untitled.ipynb', path: 'moons/Untitled.ipynb', type: 'notebook' }),
      );
      resolveSecond(
        entry({ name: 'Untitled2.ipynb', path: 'moons/Untitled2.ipynb', type: 'notebook' }),
      );
      expect(await first).toBe(true);
      expect(await second).toBe(true);

      await waitFor(() =>
        expect(screen.getByTestId('pane')).toHaveTextContent('moons/Untitled.ipynb'),
      );
      expect(opened).toEqual([{ path: 'moons/Untitled2.ipynb' }]);
      vi.unstubAllGlobals();
    });

    it('opens a new notebook tab without saving or prompting on a dirty open notebook', async () => {
      const { opened, states } = stubApp(true);
      const save = vi.fn(async () => false);
      mocks.controller = { dirty: true, save, kernelName: 'python3' };
      const fake = fakeServices({
        '': [{ name: 'moons', type: 'directory' }],
        moons: [{ name: 'Io.ipynb', type: 'notebook' }],
      });
      fake.contents.newUntitled.mockResolvedValue(
        entry({ name: 'Untitled.ipynb', path: 'moons/Untitled.ipynb', type: 'notebook' }),
      );
      fake.contents.get.mockImplementation(async (path: string) =>
        path.endsWith('.ipynb')
          ? entry({ name: path, type: 'notebook', content: { metadata: {}, cells: [] } })
          : entry({ name: '', path: '', type: 'directory', content: [] }),
      );
      mocks.connect.mockResolvedValue(fakeBackend(fake.services));
      history.replaceState(null, '', '/?kernels=server&chrome=native&open=moons/Io.ipynb');
      render(<App />);
      await screen.findByTestId('pane');
      await waitFor(() => expect(states.at(-1)?.dirty).toBe(true));

      expect(await window.ganymede!.command('new-notebook', 'moons')).toBe(true);
      expect(save).not.toHaveBeenCalled();
      expect(screen.queryByRole('dialog', { name: 'Unsaved edits' })).toBeNull();
      expect(opened).toEqual([{ path: 'moons/Untitled.ipynb' }]);
      expect(screen.getByTestId('pane')).toHaveTextContent('moons/Io.ipynb');
      vi.unstubAllGlobals();
    });

    it('drops a pending new-notebook if the backend switches before creation completes', async () => {
      const { opened } = stubApp(true);
      let resolveUntitled!: (v: unknown) => void;
      const first = fakeServices({ '': [{ name: 'moons', type: 'directory' }], moons: [] });
      Object.assign(first.services, { dispose: vi.fn() });
      first.contents.newUntitled.mockImplementationOnce(
        () => new Promise(r => (resolveUntitled = r)),
      );
      first.contents.get.mockImplementation(async (path: string) =>
        path.endsWith('.ipynb')
          ? entry({ name: path, type: 'notebook', content: { metadata: {}, cells: [] } })
          : entry({ name: '', path: '', type: 'directory', content: [] }),
      );
      const second = fakeServices({ '': [] });
      mocks.connect
        .mockResolvedValueOnce(fakeBackend(first.services))
        .mockResolvedValue(fakeBackend(second.services, { kind: 'browser' }));
      history.replaceState(null, '', '/?kernels=server&dir=moons');
      render(<App />);
      await waitFor(() => expect(window.ganymede).toBeDefined());
      await waitForBackend();

      const pending = window.ganymede!.command('new-notebook', 'moons');
      await waitFor(() => expect(first.contents.newUntitled).toHaveBeenCalledTimes(1));

      expect(await window.ganymede!.command('connect')).toBe(true);
      await userEvent.click(await screen.findByRole('radio', { name: /This browser/ }));
      await userEvent.click(screen.getByRole('button', { name: 'Connect' }));
      await waitFor(() => expect(mocks.connect).toHaveBeenLastCalledWith({ kind: 'browser' }));

      resolveUntitled(
        entry({ name: 'Untitled.ipynb', path: 'moons/Untitled.ipynb', type: 'notebook' }),
      );
      expect(await pending).toBe(false);
      expect(opened).toEqual([]);
      expect(screen.queryByTestId('pane')).toBeNull();
      vi.unstubAllGlobals();
    });

    it('opens a new notebook tab instead of replacing an open data file', async () => {
      const { opened } = stubApp(true);
      const fake = fakeServices({
        '': [{ name: 'moons', type: 'directory' }],
        moons: [{ name: 'data.csv', type: 'file' }],
      });
      fake.contents.newUntitled.mockResolvedValue(
        entry({ name: 'Untitled.ipynb', path: 'moons/Untitled.ipynb', type: 'notebook' }),
      );
      fake.contents.get.mockImplementation(async (path: string) =>
        path.endsWith('.ipynb')
          ? entry({ name: path, type: 'notebook', content: { metadata: {}, cells: [] } })
          : entry({ name: '', path: '', type: 'directory', content: [] }),
      );
      mocks.connect.mockResolvedValue(fakeBackend(fake.services));
      history.replaceState(null, '', '/?kernels=server&chrome=native&open=moons/data.csv');
      render(<App />);
      await screen.findByTestId('data-pane');

      expect(await window.ganymede!.command('new-notebook', 'moons')).toBe(true);
      expect(opened).toEqual([{ path: 'moons/Untitled.ipynb' }]);
      expect(screen.getByTestId('data-pane')).toHaveAttribute('data-path', 'moons/data.csv');
      vi.unstubAllGlobals();
    });

    it('opens a notebook dropped on a console tab in a tab of its own', async () => {
      const { opened } = stubApp(true);
      connectTo();
      history.replaceState(null, '', '/?kernels=server&chrome=native&dir=moons&console=duckdb');
      const { container } = render(<App />);
      await screen.findByTestId('duck-console');

      const notebook = new File([JSON.stringify({ nbformat: 4, cells: [] })], 'Callisto.ipynb');
      fireEvent.drop(container.querySelector('.content')!, {
        dataTransfer: { types: ['Files'], files: [notebook] },
      });
      await waitFor(() => expect(opened).toEqual([{ path: 'moons/Callisto.ipynb' }]));
      expect(screen.getByTestId('duck-console')).toBeInTheDocument();
      expect(screen.queryByTestId('pane')).toBeNull();
      expect(window.location.search).not.toContain('open=');
      vi.unstubAllGlobals();
    });

    it('opens the sample from a console tab’s start screen in a tab of its own', async () => {
      const { opened } = stubApp(true);
      connectTo();
      history.replaceState(null, '', '/?kernels=server&chrome=native&dir=moons&console=duckdb');
      render(<App />);
      await screen.findByTestId('duck-console');
      // The console closes with its folder, leaving the start screen.
      const gone = { from: 'moons', to: null };
      expect(await window.ganymede!.command('file-moved', JSON.stringify(gone))).toBe(true);
      await waitFor(() => expect(screen.queryByTestId('duck-console')).toBeNull());

      await userEvent.click(await screen.findByRole('button', { name: /Open Sample Notebook/ }));
      await waitFor(() => expect(opened).toEqual([{ path: 'moons/Ganymede Tour.ipynb' }]));
      expect(screen.queryByTestId('pane')).toBeNull();
      expect(window.location.search).not.toContain('open=');
      vi.unstubAllGlobals();
    });

    it('shows no console on a second backend picked after a console launch', async () => {
      stubApp(true);
      const fake = fakeServices({ '': [] });
      Object.assign(fake.services, { dispose: vi.fn() });
      mocks.connect.mockResolvedValue(fakeBackend(fake.services));
      history.replaceState(null, '', '/?kernels=server&chrome=native&dir=moons&console=duckdb');
      render(<App />);
      expect(await screen.findByTestId('duck-console')).toHaveAttribute('data-folder', 'moons');

      expect(await window.ganymede!.command('connect')).toBe(true);
      await userEvent.click(await screen.findByRole('radio', { name: /This browser/ }));
      await userEvent.click(screen.getByRole('button', { name: 'Connect' }));
      await waitFor(() => expect(mocks.connect).toHaveBeenLastCalledWith({ kind: 'browser' }));
      await waitFor(() => expect(screen.queryByTestId('duck-console')).toBeNull());
      // Not back after the second connection has settled.
      await new Promise(r => setTimeout(r, 50));
      expect(screen.queryByTestId('duck-console')).toBeNull();
      vi.unstubAllGlobals();
    });

    describe('names and recent consoles (#735)', () => {
      const ID = '0f8fad5b-d9cb-469f-a165-70867728950e';
      const backendFor = (fake: ReturnType<typeof fakeServices>) => {
        const b = fakeBackend(fake.services);
        mocks.connect.mockResolvedValue(b);
        return recentsKey(b.config);
      };
      const fakeMoons = () =>
        fakeServices({
          '': [{ name: 'moons', type: 'directory' }],
          moons: [{ name: 'Io.ipynb', type: 'notebook' }],
        });
      const rec = (id: string, name: string, folder: string, used: number) => ({
        id,
        name,
        folder,
        statements: ['select 1'],
        used,
      });

      it('shows a tab’s own console: its session, a default name, reported to the app', async () => {
        const { states } = stubApp(true);
        const key = backendFor(fakeMoons());
        saveConsole(key, rec('other', 'Console 1', 'x', 1));
        history.replaceState(
          null,
          '',
          `/?kernels=server&chrome=native&dir=moons&console=duckdb&session=${ID.toUpperCase()}`,
        );
        render(<App />);
        const shown = await screen.findByTestId('duck-console');
        expect(shown).toHaveAttribute('data-id', ID);
        // The lowest default name no console of this server has.
        expect(shown).toHaveAttribute('data-name', 'Console 2');
        await waitFor(() => expect(states.at(-1)?.console).toEqual({ id: ID, name: 'Console 2' }));
        // A reload keeps the session, as the app wrote it.
        expect(window.location.search).toContain(`session=${ID.toUpperCase()}`);
        vi.unstubAllGlobals();
      });

      it('restores a tab as the same record: its name and folder', async () => {
        stubApp(true);
        const key = backendFor(fakeMoons());
        saveConsole(key, rec(ID, 'Orbits', 'moons/inner', 1));
        history.replaceState(
          null,
          '',
          `/?kernels=server&chrome=native&dir=moons&console=duckdb&session=${ID}`,
        );
        render(<App />);
        const shown = await screen.findByTestId('duck-console');
        expect(shown).toHaveAttribute('data-name', 'Orbits');
        expect(shown).toHaveAttribute('data-folder', 'moons/inner');
        vi.unstubAllGlobals();
      });

      it('renames the console with the rename command, in the app’s state and the record', async () => {
        const { states } = stubApp(true);
        const key = backendFor(fakeMoons());
        saveConsole(key, rec(ID, 'Console 1', 'moons', 1));
        history.replaceState(
          null,
          '',
          `/?kernels=server&chrome=native&dir=moons&console=duckdb&session=${ID}`,
        );
        render(<App />);
        await screen.findByTestId('duck-console');
        expect(await window.ganymede!.command('rename', '  ')).toBe(false);
        expect(await window.ganymede!.command('rename', 'Orbits')).toBe(true);
        await waitFor(() => expect(states.at(-1)?.console).toEqual({ id: ID, name: 'Orbits' }));
        expect(screen.getByTestId('duck-console')).toHaveAttribute('data-name', 'Orbits');
        expect(loadConsoles(key)[0]).toMatchObject({ id: ID, name: 'Orbits', folder: 'moons' });
        // The console's own header rename takes the same way.
        await userEvent.click(screen.getByRole('button', { name: 'Rename console' }));
        await waitFor(() =>
          expect(screen.getByTestId('duck-console')).toHaveAttribute('data-name', 'Renamed'),
        );
        vi.unstubAllGlobals();
      });

      it('lists recent consoles to the app and opens one as a tab with its session', async () => {
        const { opened, states } = stubApp(true);
        const key = backendFor(fakeMoons());
        saveConsole(key, rec('old', 'Old', '', 1));
        saveConsole(key, rec('past', 'Past', 'moons', 2));
        history.replaceState(null, '', '/?kernels=server&chrome=native&dir=moons&console=duckdb');
        render(<App />);
        await screen.findByTestId('duck-console');
        await waitFor(() =>
          expect(states.at(-1)?.consoles).toEqual([
            { id: 'past', name: 'Past', folder: 'moons' },
            { id: 'old', name: 'Old', folder: '' },
          ]),
        );
        expect(await window.ganymede!.command('open-console', 'past')).toBe(true);
        expect(opened).toEqual([{ console: 'duckdb', folder: 'moons', session: 'past' }]);
        // From the console's own menu too; an unknown one is refused.
        await userEvent.click(screen.getByRole('button', { name: 'Open past' }));
        expect(opened).toHaveLength(2);
        expect(await window.ganymede!.command('open-console', 'nope')).toBe(false);
        expect(opened).toHaveLength(2);
        // The tab itself stays.
        expect(screen.getByTestId('duck-console')).toBeInTheDocument();
        expect(await window.ganymede!.command('clear-recent-consoles')).toBe(true);
        expect(loadConsoles(key)).toEqual([]);
        await waitFor(() => expect(states.at(-1)?.consoles).toEqual([]));
        vi.unstubAllGlobals();
      });

      it('opens a recent console in the page, a fresh engine on its folder, without a second copy', async () => {
        stubApp(false);
        mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
        const key = backendFor(fakeMoons());
        saveConsole(key, rec('past', 'Past', 'moons', 2));
        history.replaceState(null, '', '/?kernels=server&chrome=native&open=moons/Io.ipynb');
        render(<App />);
        await screen.findByTestId('pane');
        expect(await window.ganymede!.command('open-console', 'past')).toBe(true);
        const shown = await screen.findByTestId('duck-console');
        expect(shown).toHaveAttribute('data-id', 'past');
        expect(shown).toHaveAttribute('data-name', 'Past');
        expect(shown).toHaveAttribute('data-folder', 'moons');
        expect(screen.queryByTestId('pane')).toBeNull();
        // Already shown: it stays, the same engine.
        const mount = shown.dataset.mount;
        expect(await window.ganymede!.command('open-console', 'past')).toBe(true);
        await act(() => new Promise(r => setTimeout(r, 50)));
        expect(screen.getByTestId('duck-console').dataset.mount).toBe(mount);
        // A new console is a new record with the next name.
        expect(await window.ganymede!.command('new-duckdb-console', 'moons')).toBe(true);
        await waitFor(() =>
          expect(screen.getByTestId('duck-console')).not.toHaveAttribute('data-id', 'past'),
        );
        expect(screen.getByTestId('duck-console')).toHaveAttribute('data-name', 'Console 1');
        vi.unstubAllGlobals();
      });

      it('gives two consoles shown before either ran anything their own names', async () => {
        stubApp(false);
        backendFor(fakeMoons());
        history.replaceState(null, '', '/?kernels=server&chrome=native&dir=moons&console=duckdb');
        render(<App />);
        const first = await screen.findByTestId('duck-console');
        expect(first).toHaveAttribute('data-name', 'Console 1');
        expect(await window.ganymede!.command('new-duckdb-console', 'moons')).toBe(true);
        await waitFor(() =>
          expect(screen.getByTestId('duck-console')).toHaveAttribute('data-name', 'Console 2'),
        );
        vi.unstubAllGlobals();
      });

      it('reserves a new console’s name on its folder', async () => {
        stubApp(false);
        const key = backendFor(fakeMoons());
        history.replaceState(null, '', '/?kernels=server&chrome=native&dir=moons&console=duckdb');
        render(<App />);
        await screen.findByTestId('duck-console');
        expect(await window.ganymede!.command('new-duckdb-console', 'moons/inner')).toBe(true);
        await waitFor(() =>
          expect(screen.getByTestId('duck-console')).toHaveAttribute('data-folder', 'moons/inner'),
        );
        expect(loadConsoles(key).find(r => r.name === 'Console 2')?.folder).toBe('moons/inner');
        vi.unstubAllGlobals();
      });

      it('leaves the console shown out of the palette’s recent consoles', async () => {
        stubApp(false);
        const key = backendFor(fakeMoons());
        saveConsole(key, rec('past', 'Past', 'moons', 2));
        saveConsole(key, rec('other', 'Other', '', 1));
        history.replaceState(null, '', '/?kernels=server&chrome=native&dir=moons&console=duckdb');
        render(<App />);
        await screen.findByTestId('duck-console');
        expect(await window.ganymede!.command('open-console', 'past')).toBe(true);
        await waitFor(() =>
          expect(screen.getByTestId('duck-console')).toHaveAttribute('data-id', 'past'),
        );
        expect(await window.ganymede!.command('command-palette')).toBe(true);
        const palette = await screen.findByRole('dialog', { name: 'Command palette' });
        expect(within(palette).getByText('Open Recent Console: Other')).toBeInTheDocument();
        expect(within(palette).queryByText('Open Recent Console: Past')).toBeNull();
        vi.unstubAllGlobals();
      });

      it('lists recent consoles to the app only with the app’s own chrome', async () => {
        const { states } = stubApp(true);
        const key = backendFor(fakeMoons());
        saveConsole(key, rec('past', 'Past', 'moons', 2));
        history.replaceState(null, '', '/?kernels=server&dir=moons&console=duckdb');
        render(<App />);
        await screen.findByTestId('duck-console');
        await waitFor(() => expect(states.at(-1)?.console).not.toBeNull());
        expect(states.every(st => (st.consoles as unknown[]).length === 0)).toBe(true);
        vi.unstubAllGlobals();
      });

      it('moves a console’s record with its folder, and drops it when the folder is deleted', async () => {
        stubApp(true);
        const key = backendFor(fakeMoons());
        saveConsole(key, rec('a', 'A', 'moons/inner', 2));
        saveConsole(key, rec('b', 'B', 'other', 1));
        history.replaceState(null, '', '/?kernels=server&chrome=native&dir=moons&console=duckdb');
        render(<App />);
        await screen.findByTestId('duck-console');
        const move = (from: string, to: string | null) =>
          window.ganymede!.command('file-moved', JSON.stringify({ from, to }));
        expect(await move('moons', 'planets')).toBe(true);
        const mine = () => loadConsoles(key).filter(r => r.id === 'a' || r.id === 'b');
        expect(mine().map(r => [r.id, r.folder])).toEqual([
          ['a', 'planets/inner'],
          ['b', 'other'],
        ]);
        expect(await move('planets', null)).toBe(true);
        expect(mine().map(r => r.id)).toEqual(['b']);
        vi.unstubAllGlobals();
      });
    });

    it('is unchanged without an openTab handler: in the page, as before', async () => {
      stubApp(false);
      mocks.controller = { dirty: false, save: vi.fn(async () => true), kernelName: 'python3' };
      connectTo();
      history.replaceState(null, '', '/?kernels=server&chrome=native&open=moons/Io.ipynb');
      render(<App />);
      await screen.findByTestId('pane');

      expect(await window.ganymede!.command('new-duckdb-console', 'moons')).toBe(true);
      expect(await screen.findByTestId('duck-console')).toHaveAttribute('data-folder', 'moons');
      expect(screen.queryByTestId('pane')).toBeNull();
      // Its export opens in the page, closing it.
      await userEvent.click(screen.getByRole('button', { name: 'Open exported' }));
      expect(await screen.findByTestId('pane')).toHaveTextContent('duckdb-console.ipynb');
      expect(screen.queryByTestId('duck-console')).toBeNull();
      vi.unstubAllGlobals();
    });

    it('opens a notebook over a launch console in the page when the app has no tabs', async () => {
      stubApp(false);
      connectTo();
      history.replaceState(null, '', '/?kernels=server&dir=moons&console=duckdb');
      render(<App />);
      await screen.findByTestId('duck-console');
      await userEvent.click(screen.getByRole('button', { name: 'Open exported' }));
      expect(await screen.findByTestId('pane')).toBeInTheDocument();
      expect(screen.queryByTestId('duck-console')).toBeNull();
      vi.unstubAllGlobals();
    });
  });

  it('follows a rename of the DuckDB console’s folder from the page’s own sidebar, and closes on its delete (#679)', async () => {
    const fake = fakeServices({ '': [{ name: 'moons', type: 'directory' }], moons: [] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server');
    render(<App />);
    await waitFor(() => expect(window.ganymede).toBeDefined());
    await commandOnceConnected('new-duckdb-console', 'moons');
    const console = () => screen.getByTestId('duck-console');
    await screen.findByTestId('duck-console');
    const mount = console().dataset.mount;

    await userEvent.click(await screen.findByRole('button', { name: 'Actions for moons' }));
    await userEvent.click(screen.getByRole('menuitem', { name: 'Rename' }));
    const field = screen.getByRole('textbox', { name: 'New name for moons' });
    await userEvent.clear(field);
    await userEvent.type(field, 'satellites{Enter}');
    await waitFor(() => expect(console()).toHaveAttribute('data-folder', 'satellites'));
    expect(console().dataset.mount).toBe(mount);

    // The fake's listing still shows moons: a console there, then its delete.
    Object.assign(fake.services.contents, { delete: vi.fn(async () => {}) });
    expect(await window.ganymede!.command('new-duckdb-console', 'moons')).toBe(true);
    await waitFor(() => expect(console()).toHaveAttribute('data-folder', 'moons'));
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
    await userEvent.click(screen.getByRole('button', { name: 'Actions for moons' }));
    await userEvent.click(screen.getByRole('menuitem', { name: 'Delete…' }));
    await waitFor(() => expect(screen.queryByTestId('duck-console')).toBeNull());
    confirm.mockRestore();
  });

  it('drops a deleted folder’s agent conversations on the server it was on, not one picked since (#1232)', async () => {
    const other: BackendConfig = { kind: 'ganymede', url: 'http://other', token: '' };
    const fake = fakeServices({ '': [{ name: 'moons', type: 'directory' }], moons: [] });
    let finish!: () => void;
    const remove = vi.fn(() => new Promise<void>(resolve => (finish = resolve)));
    Object.assign(fake.services.contents, { delete: remove });
    Object.assign(fake.services, { dispose: vi.fn() });
    const first = fakeBackend(fake.services);
    mocks.connect
      .mockResolvedValueOnce(first)
      .mockResolvedValue(
        fakeBackend(fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] }).services, other),
      );
    openAgentStorageKey(first.config, 'moons/Io.ipynb', undefined);
    const kept = openAgentStorageKey(other, 'moons/Io.ipynb', undefined);
    history.replaceState(null, '', '/?kernels=server');
    render(<App />);
    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
    await userEvent.click(await screen.findByRole('button', { name: 'Actions for moons' }));
    await userEvent.click(screen.getByRole('menuitem', { name: 'Delete…' }));
    await waitFor(() => expect(remove).toHaveBeenCalled());
    confirm.mockRestore();
    fireEvent.keyDown(window, {
      key: 'P',
      code: 'KeyP',
      keyCode: 80,
      ctrlKey: true,
      shiftKey: true,
    });
    await screen.findByRole('dialog', { name: 'Command palette' });
    await userEvent.keyboard('Connect to{Enter}');
    const sheet = await screen.findByRole('dialog', { name: 'Where should kernels run?' });
    await userEvent.click(within(sheet).getByRole('radio', { name: /Ganymede server/ }));
    await userEvent.click(within(sheet).getByRole('button', { name: 'Connect' }));
    await screen.findByText('Io');
    finish();
    await waitFor(() =>
      expect(mappedAgentStorageKey(first.config, 'moons/Io.ipynb', undefined)).toBeUndefined(),
    );
    expect(mappedAgentStorageKey(other, 'moons/Io.ipynb', undefined)).toBe(kept);
  });

  it('keeps the DuckDB console open when deleting its folder fails (#679)', async () => {
    const fake = fakeServices({ '': [{ name: 'moons', type: 'directory' }], moons: [] });
    const remove = vi.fn(async () => {
      throw new Error('Forbidden');
    });
    Object.assign(fake.services.contents, { delete: remove });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server');
    render(<App />);
    await waitFor(() => expect(window.ganymede).toBeDefined());
    await commandOnceConnected('new-duckdb-console', 'moons');
    const mount = (await screen.findByTestId('duck-console')).dataset.mount;

    const confirm = vi.spyOn(window, 'confirm').mockReturnValue(true);
    await userEvent.click(await screen.findByRole('button', { name: 'Actions for moons' }));
    await userEvent.click(screen.getByRole('menuitem', { name: 'Delete…' }));
    await waitFor(() => expect(remove).toHaveBeenCalledWith('moons'));
    // The failure is reported, and nothing was deleted: the same console, in the same folder.
    expect(await screen.findByText(/Forbidden/)).toBeInTheDocument();
    expect(screen.getByTestId('duck-console')).toHaveAttribute('data-folder', 'moons');
    expect(screen.getByTestId('duck-console').dataset.mount).toBe(mount);
    confirm.mockRestore();
  });

  it('closes the DuckDB console when the server changes, since its folder was the old one’s (#679)', async () => {
    const fake = fakeServices({ '': [] });
    Object.assign(fake.services, { dispose: vi.fn() });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server');
    render(<App />);
    await waitFor(() => expect(window.ganymede).toBeDefined());
    await commandOnceConnected('new-duckdb-console', 'moons');
    expect(await screen.findByTestId('duck-console')).toHaveAttribute('data-folder', 'moons');

    expect(await window.ganymede!.command('connect')).toBe(true);
    await userEvent.click(await screen.findByRole('radio', { name: /This browser/ }));
    await userEvent.click(screen.getByRole('button', { name: 'Connect' }));
    await waitFor(() => expect(mocks.connect).toHaveBeenLastCalledWith({ kind: 'browser' }));
    await waitFor(() => expect(screen.queryByTestId('duck-console')).toBeNull());
  });

  describe('switching backends with unsaved edits (#792)', () => {
    /** Opens Orbits on a fake server, with the stand-in controller `controller`. */
    const openOnServer = async (controller: NonNullable<typeof mocks.controller>) => {
      mocks.controller = controller;
      const first = fakeServices({ '': [], work: [{ name: 'Orbits.ipynb', type: 'notebook' }] });
      const dispose = vi.fn();
      Object.assign(first.services, { dispose });
      const second = fakeServices({ '': [] });
      mocks.connect
        .mockResolvedValueOnce(fakeBackend(first.services))
        .mockResolvedValue(fakeBackend(second.services, { kind: 'browser' }));
      history.replaceState(null, '', '/?kernels=server&open=work/Orbits.ipynb');
      render(<App />);
      expect(await screen.findByTestId('pane')).toHaveTextContent('work/Orbits.ipynb');
      expect(await window.ganymede!.command('connect')).toBe(true);
      await userEvent.click(await screen.findByRole('radio', { name: /This browser/ }));
      return { dispose };
    };

    it('saves the open notebook first, and connects once it is saved', async () => {
      let saved!: (ok: boolean) => void;
      const save = vi.fn(() => new Promise<boolean>(r => (saved = r)));
      await openOnServer({ dirty: true, save });
      await userEvent.click(screen.getByRole('button', { name: 'Connect' }));

      expect(save).toHaveBeenCalledTimes(1);
      // Still on the first backend, with the notebook open, while it saves.
      expect(await screen.findByRole('button', { name: 'Saving…' })).toBeDisabled();
      expect(mocks.connect).toHaveBeenCalledTimes(1);
      expect(screen.getByTestId('pane')).toBeInTheDocument();

      await act(async () => saved(true));
      await waitFor(() => expect(mocks.connect).toHaveBeenLastCalledWith({ kind: 'browser' }));
      await waitFor(() => expect(screen.queryByTestId('pane')).toBeNull());
      // The sheet opened again asks nothing, and connects.
      expect(await window.ganymede!.command('connect')).toBe(true);
      expect(await screen.findByRole('button', { name: 'Connect' })).toBeEnabled();
      expect(screen.queryByRole('alert')).toBeNull();
    });

    it('connects at once when nothing is unsaved', async () => {
      const save = vi.fn(async () => true);
      await openOnServer({ dirty: false, save });
      await userEvent.click(screen.getByRole('button', { name: 'Connect' }));
      await waitFor(() => expect(mocks.connect).toHaveBeenLastCalledWith({ kind: 'browser' }));
      expect(save).not.toHaveBeenCalled();
    });

    it('blocks the switch when the save fails, and keeps editing on Keep Editing', async () => {
      const save = vi.fn(async () => false);
      await openOnServer({ dirty: true, save, download: vi.fn(), discard: vi.fn() });
      await userEvent.click(screen.getByRole('button', { name: 'Connect' }));

      const alert = await screen.findByRole('alert');
      expect(alert).toHaveTextContent('Couldn’t save “Orbits.ipynb”');
      expect(mocks.connect).toHaveBeenCalledTimes(1);
      await userEvent.click(within(alert).getByRole('button', { name: 'Keep Editing' }));

      expect(screen.queryByText('Where should kernels run?')).toBeNull();
      expect(screen.getByTestId('pane')).toHaveTextContent('work/Orbits.ipynb');
      expect(mocks.connect).toHaveBeenCalledTimes(1);
      expect(mocks.controller!.discard).not.toHaveBeenCalled();
    });

    it('downloads a copy, then switches without saving when asked', async () => {
      const save = vi.fn(async () => false);
      const download = vi.fn();
      const undo = vi.fn();
      const discard = vi.fn(() => undo);
      await openOnServer({ dirty: true, save, download, discard });
      await userEvent.click(screen.getByRole('button', { name: 'Connect' }));

      const alert = await screen.findByRole('alert');
      await userEvent.click(within(alert).getByRole('button', { name: 'Download a Copy' }));
      expect(download).toHaveBeenCalledTimes(1);
      // Still asking: a copy saved is not a choice to switch.
      expect(screen.getByRole('alert')).toBeInTheDocument();
      expect(mocks.connect).toHaveBeenCalledTimes(1);

      await userEvent.click(within(alert).getByRole('button', { name: 'Switch Without Saving' }));
      expect(discard).toHaveBeenCalledTimes(1);
      await waitFor(() => expect(mocks.connect).toHaveBeenLastCalledWith({ kind: 'browser' }));
      await waitFor(() => expect(screen.queryByTestId('pane')).toBeNull());
      expect(undo).not.toHaveBeenCalled();
      // The sheet opened again asks nothing, and connects.
      expect(await window.ganymede!.command('connect')).toBe(true);
      expect(await screen.findByRole('button', { name: 'Connect' })).toBeEnabled();
      expect(screen.queryByRole('alert')).toBeNull();
    });

    it('stops the saves of the pane’s controller even after the pane rebuilt it', async () => {
      const discard = vi.fn(() => () => {});
      await openOnServer({
        dirty: true,
        save: vi.fn(async () => false),
        download: vi.fn(),
        discard,
      });
      await userEvent.click(screen.getByRole('button', { name: 'Connect' }));
      const alert = await screen.findByRole('alert');
      // The kernel went idle, say: the pane hands over a new controller.
      const rebuilt = vi.fn(() => () => {});
      act(() =>
        mocks.onController!({
          ...mocks.controller,
          name: 'Orbits.ipynb',
          path: 'work/Orbits.ipynb',
          status: 'idle',
          trusted: true,
          hostWants: () => [],
          recordedParams: () => '{}',
          discard: rebuilt,
        }),
      );
      await userEvent.click(within(alert).getByRole('button', { name: 'Switch Without Saving' }));
      // The one the save failed on: the pane's controllers share what it sets.
      expect(discard).toHaveBeenCalledTimes(1);
      await waitFor(() => expect(mocks.connect).toHaveBeenLastCalledWith({ kind: 'browser' }));
    });

    it('drops a switch cancelled while the notebook saves', async () => {
      let saved!: (ok: boolean) => void;
      const save = vi.fn(() => new Promise<boolean>(r => (saved = r)));
      await openOnServer({ dirty: true, save });
      await userEvent.click(screen.getByRole('button', { name: 'Connect' }));
      await screen.findByRole('button', { name: 'Saving…' });
      await userEvent.click(screen.getByRole('button', { name: 'Cancel' }));

      await act(async () => saved(true));
      expect(screen.queryByText('Where should kernels run?')).toBeNull();
      expect(mocks.connect).toHaveBeenCalledTimes(1);
      expect(screen.getByTestId('pane')).toBeInTheDocument();
      // The sheet opened again connects, not still saving.
      expect(await window.ganymede!.command('connect')).toBe(true);
      expect(await screen.findByRole('button', { name: 'Connect' })).toBeEnabled();
    });

    it('stops the switch with the choice when the save doesn’t answer in time', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      try {
        const save = vi.fn(() => new Promise<boolean>(() => {}));
        await openOnServer({ dirty: true, save, download: vi.fn(), discard: vi.fn() });
        await userEvent.click(screen.getByRole('button', { name: 'Connect' }));
        await screen.findByRole('button', { name: 'Saving…' });

        // Real time passes too (`shouldAdvanceTime`): well short of the limit.
        await act(async () => vi.advanceTimersByTime(SERVER_TIMEOUT_MS - 10_000));
        expect(screen.queryByRole('alert')).toBeNull();
        expect(screen.getByRole('button', { name: 'Saving…' })).toBeInTheDocument();
        await act(async () => vi.advanceTimersByTime(10_000));
        const alert = await screen.findByRole('alert');
        expect(alert).toHaveTextContent('The server didn’t answer in time.');
        expect(alert).toHaveTextContent('Keep editing to try again.');
        expect(mocks.connect).toHaveBeenCalledTimes(1);
      } finally {
        vi.useRealTimers();
      }
    });

    it('connects without saving when the notebook’s pane is gone (a data file is open)', async () => {
      const save = vi.fn(async () => true);
      mocks.controller = { dirty: true, save };
      const first = fakeServices({
        '': [],
        work: [
          { name: 'Orbits.ipynb', type: 'notebook' },
          { name: 'moons.csv', type: 'file' },
        ],
      });
      Object.assign(first.services, { dispose: vi.fn() });
      mocks.connect
        .mockResolvedValueOnce(fakeBackend(first.services))
        .mockResolvedValue(fakeBackend(fakeServices({ '': [] }).services, { kind: 'browser' }));
      history.replaceState(null, '', '/?kernels=server&open=work/Orbits.ipynb');
      render(<App />);
      expect(await screen.findByTestId('pane')).toBeInTheDocument();
      // The data view takes the notebook's place (which saves the dirty
      // notebook first under #808); its stale controller stays behind, so
      // switching backends afterwards must not save it again.
      expect(await window.ganymede!.command('open', 'work/moons.csv')).toBe(true);
      expect(await screen.findByTestId('data-pane')).toBeInTheDocument();
      save.mockClear();

      expect(await window.ganymede!.command('connect')).toBe(true);
      await userEvent.click(await screen.findByRole('radio', { name: /This browser/ }));
      await userEvent.click(screen.getByRole('button', { name: 'Connect' }));
      await waitFor(() => expect(mocks.connect).toHaveBeenLastCalledWith({ kind: 'browser' }));
      expect(save).not.toHaveBeenCalled();
    });

    it('keeps the live backend through StrictMode and unmount', async () => {
      // A backend for each connect: StrictMode's first one is dropped (and disposed).
      const disposes: ReturnType<typeof vi.fn>[] = [];
      mocks.connect.mockImplementation(async () => {
        const fake = fakeServices({ '': [] });
        const dispose = vi.fn();
        disposes.push(dispose);
        Object.assign(fake.services, { dispose });
        return fakeBackend(fake.services);
      });
      history.replaceState(null, '', '/?kernels=server');
      const { unmount } = render(
        <StrictMode>
          <App />
        </StrictMode>,
      );
      await waitFor(() => expect(window.ganymede).toBeDefined());
      await waitFor(() => expect(screen.queryByText('Where should kernels run?')).toBeNull());
      const live = disposes.at(-1)!;
      await act(async () => new Promise(r => setTimeout(r, 10)));
      expect(live).not.toHaveBeenCalled();
      unmount();
      // Past the settling of any pending saves, which comes before a dispose.
      await act(async () => new Promise(r => setTimeout(r, 10)));
      expect(live).not.toHaveBeenCalled();
    });

    it('disposes the old backend only once the closed notebook’s last save is done', async () => {
      const { dispose } = await openOnServer({ dirty: false, save: vi.fn(async () => true) });
      // The pane's teardown save, still going (the real pane hands it off).
      let lastSave!: (failed: string | undefined) => void;
      handOff(
        recentsKey(fakeBackend(fakeServices({}).services).config),
        'work/Orbits.ipynb',
        new Promise(r => (lastSave = r)),
      );
      await userEvent.click(screen.getByRole('button', { name: 'Connect' }));
      await waitFor(() => expect(mocks.connect).toHaveBeenLastCalledWith({ kind: 'browser' }));
      await waitFor(() => expect(screen.queryByText('Where should kernels run?')).toBeNull());

      expect(dispose).not.toHaveBeenCalled();
      await act(async () => lastSave(undefined));
      await waitFor(() => expect(dispose).toHaveBeenCalledTimes(1));
    });

    it('disposes the old backend after SERVER_TIMEOUT_MS when a last save never ends', async () => {
      vi.useFakeTimers({ shouldAdvanceTime: true });
      let lastSave!: (failed: string | undefined) => void;
      try {
        const { dispose } = await openOnServer({ dirty: false, save: vi.fn(async () => true) });
        handOff(
          recentsKey(fakeBackend(fakeServices({}).services).config),
          'work/Orbits.ipynb',
          new Promise(r => (lastSave = r)),
        );
        await userEvent.click(screen.getByRole('button', { name: 'Connect' }));
        await waitFor(() => expect(mocks.connect).toHaveBeenLastCalledWith({ kind: 'browser' }));
        await waitFor(() => expect(screen.queryByText('Where should kernels run?')).toBeNull());

        // Real time passes too (`shouldAdvanceTime`): well short of the limit.
        await act(async () => vi.advanceTimersByTime(SERVER_TIMEOUT_MS - 10_000));
        expect(dispose).not.toHaveBeenCalled();
        await act(async () => vi.advanceTimersByTime(10_000));
        await waitFor(() => expect(dispose).toHaveBeenCalledTimes(1));
      } finally {
        vi.useRealTimers();
        // Out of the pending saves, for the tests after this one.
        lastSave(undefined);
      }
    });
  });

  it('keeps the sidebar open when a page with a notebook open is reloaded', async () => {
    history.replaceState(null, '', '/?open=work/Orbits.ipynb');
    vi.spyOn(performance, 'getEntriesByType').mockReturnValue([
      { type: 'reload' } as PerformanceNavigationTiming,
    ]);
    localStorage.setItem('ganymede-ui:backend', JSON.stringify({ kind: 'ganymede', url: '' }));
    const fake = fakeServices({ '': [], work: [{ name: 'Orbits.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    const { container } = render(<App />);

    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('work/Orbits.ipynb'));
    expect(container.querySelector('.window')).not.toHaveClass('sidebar-collapsed');
  });

  it('follows a rename, unless another notebook was opened meanwhile', async () => {
    history.replaceState(null, '', '/?kernels=server&open=work%2FOrbits.ipynb');
    const fake = fakeServices({
      '': [{ name: 'work', type: 'directory' }],
      work: [
        { name: 'Orbits.ipynb', type: 'notebook' },
        { name: 'Moons.ipynb', type: 'notebook' },
      ],
    });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    render(<App />);
    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('work/Orbits.ipynb'));
    const renamed = mocks.onRenamed!;
    act(() => renamed('work/Orbits.ipynb', 'work/Kepler.ipynb'));
    expect(screen.getByTestId('pane')).toHaveTextContent('work/Kepler.ipynb');

    // A rename that ends after Moons was opened leaves Moons open.
    await userEvent.click(await screen.findByRole('button', { name: /^Moons/ }));
    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('work/Moons.ipynb'));
    act(() => renamed('work/Kepler.ipynb', 'work/Laws.ipynb'));
    expect(screen.getByTestId('pane')).toHaveTextContent('work/Moons.ipynb');
  });

  it('moves the view a person chose with the notebook on a rename, and drops it on a delete (#184)', async () => {
    history.replaceState(null, '', '/?kernels=server&open=work%2FOrbits.ipynb');
    const fake = fakeServices({
      '': [{ name: 'work', type: 'directory' }],
      work: [{ name: 'Orbits.ipynb', type: 'notebook' }],
    });
    const backend = fakeBackend(fake.services);
    mocks.connect.mockResolvedValue(backend);
    render(<App />);
    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('work/Orbits.ipynb'));
    const server = recentsKey(backend.config);
    chooseView(server, 'work/Orbits.ipynb', false);
    chooseView('another server', 'work/Orbits.ipynb', true);
    const place = { cell: 'c1', offset: 4, cells: 3 };
    savePosition(server, 'work/Orbits.ipynb', place);
    // "Notify when finished" is a choice of the notebook too (#1391).
    setNotifyFinishedEnabled(server, 'work/Orbits.ipynb', true);
    setNotifyFinishedEnabled('another server', 'work/Orbits.ipynb', true);
    act(() => mocks.onRenamed!('work/Orbits.ipynb', 'work/Kepler.ipynb'));
    expect(notifyFinishedEnabled(server, 'work/Kepler.ipynb')).toBe(true);
    expect(notifyFinishedEnabled(server, 'work/Orbits.ipynb')).toBe(false);
    expect(notifyFinishedEnabled('another server', 'work/Orbits.ipynb')).toBe(true);
    resetNotifySettingsForTests();
    expect(readPosition(server, 'work/Kepler.ipynb')).toEqual(place);
    expect(readPosition(server, 'work/Orbits.ipynb')).toBeUndefined();
    forgetPositions();
    expect(chosenView(server, 'work/Orbits.ipynb')).toBeUndefined();
    expect(chosenView(server, 'work/Kepler.ipynb')).toBe(false);
    // Only this server's choices move.
    expect(chosenView('another server', 'work/Orbits.ipynb')).toBe(true);
    forgetChosenViews();
  });

  it('hands a missing launch file to the pane, not the connect sheet', async () => {
    history.replaceState(null, '', '/?kernels=server&open=gone/Nope.ipynb');
    mocks.connect.mockResolvedValue(fakeBackend(fakeServices({ '': [] }).services));
    render(<App />);

    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('gone/Nope.ipynb'));
    expect(screen.queryByText('Where should kernels run?')).not.toBeInTheDocument();
  });

  it('keeps the launch file when the sheet retries the same server', async () => {
    history.replaceState(null, '', '/?token=bad&open=work/Orbits.ipynb');
    const fake = fakeServices({
      '': [{ name: 'work', type: 'directory' }],
      work: [{ name: 'Orbits.ipynb', type: 'notebook' }],
    });
    mocks.connect
      .mockRejectedValueOnce(new Error('The server refused the token.'))
      .mockResolvedValue(fakeBackend(fake.services));
    render(<App />);

    expect(await screen.findByText('The server refused the token.')).toBeInTheDocument();
    await userEvent.click(screen.getByRole('button', { name: 'Connect' }));

    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('work/Orbits.ipynb'));
    expect(fake.contents.get).toHaveBeenCalledWith('work', { content: true });
  });

  it('keeps the launch file for the first backend picked in the sheet', async () => {
    history.replaceState(null, '', '/?open=work/Orbits.ipynb');
    const fake = fakeServices({
      '': [{ name: 'work', type: 'directory' }],
      work: [{ name: 'Orbits.ipynb', type: 'notebook' }],
    });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services, { kind: 'browser' }));
    render(<App />);

    await userEvent.click(await screen.findByRole('button', { name: 'Connect to a Server…' }));
    expect(await screen.findByText('Where should kernels run?')).toBeInTheDocument();
    await userEvent.click(screen.getByRole('radio', { name: /This browser/ }));
    await userEvent.click(screen.getByRole('button', { name: 'Connect' }));

    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('work/Orbits.ipynb'));
    expect(fake.contents.get).toHaveBeenCalledWith('work', { content: true });
  });

  it('drops the launch file and folder when the sheet picks another backend', async () => {
    history.replaceState(null, '', '/?token=bad&open=work/Orbits.ipynb');
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect
      .mockRejectedValueOnce(new Error('The server refused the token.'))
      .mockResolvedValue(fakeBackend(fake.services, { kind: 'browser' }));
    render(<App />);

    expect(await screen.findByText('The server refused the token.')).toBeInTheDocument();
    await userEvent.click(screen.getByRole('radio', { name: /This browser/ }));
    await userEvent.click(screen.getByRole('button', { name: 'Connect' }));

    // The browser's root, with nothing opened from the first server.
    expect(await screen.findByText('Io')).toBeInTheDocument();
    expect(fake.contents.get).toHaveBeenCalledWith('', { content: true });
    expect(screen.queryByTestId('pane')).not.toBeInTheDocument();
    expect(window.location.search).toBe('');
  });

  it("connects on the login cookie when this page's server has us signed in", async () => {
    mocks.signedInHere.mockResolvedValue(true);
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    render(<App />);

    expect(await screen.findByText('Io')).toBeInTheDocument();
    expect(mocks.connect).toHaveBeenCalledWith({ kind: 'ganymede', url: '', token: '' });
    expect(screen.queryByText('Where should kernels run?')).not.toBeInTheDocument();
  });

  it('reconnects to the saved backend', async () => {
    localStorage.setItem('ganymede-ui:backend', JSON.stringify({ kind: 'browser' }));
    mocks.connect.mockResolvedValue(fakeBackend(fakeServices().services, { kind: 'browser' }));
    render(<App />);
    expect(mocks.connect).toHaveBeenCalledWith({ kind: 'browser' });
    expect(await screen.findByText('This browser')).toBeInTheDocument();
  });

  it('shows a failed connection in the sheet', async () => {
    mocks.connect.mockRejectedValue(new Error('The server refused the token.'));
    render(<App />);
    await userEvent.click(await screen.findByRole('button', { name: 'Connect to a Server…' }));
    await userEvent.click(await screen.findByRole('button', { name: 'Connect' }));
    expect(await screen.findByText('The server refused the token.')).toBeInTheDocument();
    expect(localStorage.getItem('ganymede-ui:backend')).toBeNull();
    // Cancel goes back to the start screen, which isn't "Connecting…".
    await userEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(screen.queryByText('The server refused the token.')).not.toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Try a Notebook' })).toBeInTheDocument();
    expect(screen.queryByText('Connecting…')).not.toBeInTheDocument();
  });

  it('creates a notebook with the default kernel and opens it', async () => {
    const fake = fakeServices({ '': [] });
    fake.contents.newUntitled.mockResolvedValue(
      entry({ name: 'Untitled.ipynb', type: 'notebook' }),
    );
    fake.contents.get.mockImplementation(async (path: string) =>
      path === 'Untitled.ipynb'
        ? entry({ name: path, type: 'notebook', content: { metadata: {}, cells: [] } })
        : entry({ name: '', path: '', type: 'directory', content: [] }),
    );
    localStorage.setItem(
      'ganymede-ui:backend',
      JSON.stringify({ kind: 'ganymede', url: '', token: 't' }),
    );
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    render(<App />);

    await userEvent.click(await screen.findByRole('button', { name: /New Notebook/ }));
    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('Untitled.ipynb'));
    expect(fake.contents.newUntitled).toHaveBeenCalledWith({ type: 'notebook', path: '' });
    expect(fake.contents.save).toHaveBeenCalledWith('Untitled.ipynb', {
      type: 'notebook',
      format: 'json',
      content: {
        cells: [],
        metadata: { kernelspec: { name: 'python3', display_name: 'Python 3', language: 'python' } },
      },
    });
  });

  // On the Mac the server's root is `/`: a new notebook there fails (#194).
  it('creates a new notebook in the folder the window shows, and keeps it in the URL', async () => {
    history.replaceState(null, '', '/?kernels=server&dir=%2FUsers%2Fme');
    const fake = fakeServices({ 'Users/me': [] });
    fake.contents.newUntitled.mockResolvedValue(
      entry({ name: 'Untitled.ipynb', type: 'notebook' }, 'Users/me'),
    );
    fake.contents.get.mockImplementation(async (path: string) =>
      path === 'Users/me/Untitled.ipynb'
        ? entry({ name: path, type: 'notebook', content: { metadata: {}, cells: [] } })
        : entry({ name: 'me', path, type: 'directory', content: [] }),
    );
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    render(<App />);

    await waitFor(() => expect(window.location.search).toBe('?dir=Users%2Fme'));
    // The empty pane's button, which used the server's root.
    await userEvent.click(await screen.findByText('New Notebook', { selector: '.push-button' }));
    await waitFor(() =>
      expect(screen.getByTestId('pane')).toHaveTextContent('Users/me/Untitled.ipynb'),
    );
    expect(fake.contents.newUntitled).toHaveBeenCalledWith({ type: 'notebook', path: 'Users/me' });
    // The notebook's own folder: no `dir` needed.
    await waitFor(() => expect(window.location.search).toBe('?open=Users%2Fme%2FUntitled.ipynb'));
  });

  it('copies the sample notebook into the folder, under a free name, and opens it', async () => {
    history.replaceState(null, '', '/?kernels=server&dir=moons');
    // A copy from an earlier run is there already.
    const fake = fakeServices({ moons: [], 'moons/Ganymede Tour.ipynb': [] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    render(<App />);

    expect(await screen.findByText('Welcome to Ganymede')).toBeInTheDocument();
    await userEvent.click(screen.getByRole('button', { name: /Open Sample Notebook/ }));
    await waitFor(() =>
      expect(screen.getByTestId('pane')).toHaveTextContent('moons/Ganymede Tour 2.ipynb'),
    );
    expect(fake.contents.save).toHaveBeenCalledOnce();
    expect(fake.contents.save).toHaveBeenCalledWith(
      'moons/Ganymede Tour 2.ipynb',
      expect.objectContaining({ type: 'notebook', format: 'json' }),
    );
  });

  it('offers Show Folder only while the sidebar is closed', async () => {
    history.replaceState(null, '', '/?kernels=server');
    mocks.connect.mockResolvedValue(fakeBackend(fakeServices({ '': [] }).services));
    render(<App />);

    // A wide window starts with the sidebar open, so the button would do nothing.
    expect(await screen.findByText('Welcome to Ganymede')).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Show Folder' })).not.toBeInTheDocument();
  });

  it('does not welcome again once dismissed', async () => {
    localStorage.setItem('ganymede-ui:onboarding', 'dismissed');
    localStorage.setItem('ganymede-ui:backend', JSON.stringify({ kind: 'browser' }));
    mocks.connect.mockResolvedValue(fakeBackend(fakeServices().services, { kind: 'browser' }));
    render(<App />);

    expect(await screen.findByText(/Choose a notebook in the sidebar/)).toBeInTheDocument();
    expect(screen.queryByText('Welcome to Ganymede')).not.toBeInTheDocument();
  });

  it('says why a new notebook could not be created', async () => {
    const fake = fakeServices({ '': [] });
    fake.contents.newUntitled.mockRejectedValue(new Error('Permission denied'));
    localStorage.setItem(
      'ganymede-ui:backend',
      JSON.stringify({ kind: 'ganymede', url: '', token: 't' }),
    );
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    render(<App />);

    await userEvent.click(await screen.findByRole('button', { name: /New Notebook/ }));
    expect(await screen.findByRole('alert')).toHaveTextContent(
      'Couldn’t create a notebook in this folder: Permission denied',
    );
    await userEvent.click(screen.getByRole('button', { name: 'Dismiss' }));
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();
  });

  it('opens a new notebook even when its kernel could not be set', async () => {
    const fake = fakeServices({ '': [] });
    fake.contents.newUntitled.mockResolvedValue(
      entry({ name: 'Untitled.ipynb', type: 'notebook' }),
    );
    fake.contents.save.mockRejectedValue(new Error('disk full'));
    const warn = vi.spyOn(console, 'warn').mockImplementation(() => {});
    localStorage.setItem(
      'ganymede-ui:backend',
      JSON.stringify({ kind: 'ganymede', url: '', token: 't' }),
    );
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    render(<App />);

    await userEvent.click(await screen.findByText('New Notebook', { selector: '.push-button' }));
    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('Untitled.ipynb'));
    expect(warn).toHaveBeenCalled();
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();
  });

  it('clears a failed New Notebook notice when a notebook opens', async () => {
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    fake.contents.newUntitled.mockRejectedValue(new Error('Permission denied'));
    localStorage.setItem(
      'ganymede-ui:backend',
      JSON.stringify({ kind: 'ganymede', url: '', token: 't' }),
    );
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    render(<App />);

    await userEvent.click(await screen.findByText('New Notebook', { selector: '.push-button' }));
    expect(await screen.findByRole('alert')).toBeInTheDocument();
    await userEvent.click(screen.getByText('Io'));
    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('Io.ipynb'));
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();
  });

  describe('on a phone-narrow window', () => {
    beforeEach(() => {
      vi.stubGlobal(
        'matchMedia',
        vi.fn((q: string) => ({
          matches: q === '(max-width: 719.98px)',
          addEventListener() {},
          removeEventListener() {},
        })),
      );
      localStorage.setItem('ganymede-ui:backend', JSON.stringify({ kind: 'browser' }));
    });

    async function openSidebar() {
      const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
      mocks.connect.mockResolvedValue(fakeBackend(fake.services, { kind: 'browser' }));
      const view = render(<App />);
      const win = view.container.querySelector('.window')!;
      // Starts closed: the notebook gets the screen.
      await waitFor(() => expect(mocks.connect).toHaveBeenCalled());
      expect(win).toHaveClass('sidebar-collapsed');
      expect(screen.queryByTestId('sidebar-scrim')).not.toBeInTheDocument();
      await userEvent.click(screen.getByRole('button', { name: 'Show Sidebar' }));
      expect(win).not.toHaveClass('sidebar-collapsed');
      return win as HTMLElement;
    }

    it('closes the sidebar from its own button', async () => {
      const win = await openSidebar();
      const sidebar = win.querySelector('aside')!;
      await userEvent.click(within(sidebar).getByRole('button', { name: 'Hide Sidebar' }));
      expect(win).toHaveClass('sidebar-collapsed');
    });

    it('closes the sidebar on a tap outside it, and on Escape', async () => {
      const win = await openSidebar();
      await userEvent.click(screen.getByTestId('sidebar-scrim'));
      expect(win).toHaveClass('sidebar-collapsed');

      await userEvent.click(screen.getByRole('button', { name: 'Show Sidebar' }));
      await userEvent.keyboard('{Escape}');
      expect(win).toHaveClass('sidebar-collapsed');
    });

    it('leaves the sidebar open on Esc while a sheet opened from it is up', async () => {
      const win = await openSidebar();
      await userEvent.click(win.querySelector('.backend-chip')!);
      expect(await screen.findByText('Where should kernels run?')).toBeInTheDocument();
      await userEvent.keyboard('{Escape}');
      expect(win).not.toHaveClass('sidebar-collapsed');
    });

    it('gives the cells their touch controls, but not beside the Mac app’s own sidebar', async () => {
      const root = document.documentElement;
      const first = render(<App />);
      await waitFor(() => expect(root).toHaveClass('touch-ui'));
      first.unmount();
      // The web view beside the native sidebar is narrow in a wide window.
      history.replaceState(null, '', '/?chrome=native');
      render(<App />);
      await waitFor(() => expect(root).toHaveClass('chrome-native'));
      expect(root).not.toHaveClass('touch-ui');
    });

    it('closes the sidebar once it opens a notebook', async () => {
      const win = await openSidebar();
      await userEvent.click(await screen.findByRole('button', { name: 'Io' }));
      expect(screen.getByTestId('pane')).toHaveTextContent('Io.ipynb');
      expect(win).toHaveClass('sidebar-collapsed');
    });
  });

  it('keeps the sidebar beside the notebook on a wide window', async () => {
    localStorage.setItem('ganymede-ui:backend', JSON.stringify({ kind: 'browser' }));
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services, { kind: 'browser' }));
    const { container } = render(<App />);
    await userEvent.click(await screen.findByRole('button', { name: 'Io' }));
    expect(container.querySelector('.window')).not.toHaveClass('sidebar-collapsed');
    expect(screen.queryByTestId('sidebar-scrim')).not.toBeInTheDocument();
    expect(container.querySelector('.sidebar-close')).toBeNull();
  });

  it("shows a machine window's place as a label, with no list of places (#773)", async () => {
    history.replaceState(null, '', '/?machine=mini-1&machine_name=m4mini');
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    (fake.services as unknown as { serverSettings: unknown }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:1/machines/mini-1/',
        fetch: (async () => new Response('{}')) as unknown as typeof fetch,
      });
    mocks.connect.mockImplementation(async c => fakeBackend(fake.services, c));
    render(<App />);
    expect(
      await screen.findByRole('status', { name: /Place: m4mini, reachable/ }),
    ).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: /Place: m4mini/ })).toBeNull();
    expect(screen.queryByRole('menuitemradio')).toBeNull();
  });
});

describe('App start screen (#815)', () => {
  const browser: BackendConfig = { kind: 'browser' };
  const tryNotebook = async () =>
    userEvent.click(await screen.findByRole('button', { name: 'Try a Notebook' }));
  const saved = (fake: ReturnType<typeof fakeServices>) =>
    fake.contents.save.mock.calls.map(([path]) => path);
  /** Runs the palette command that matches `query`. */
  async function openPalette(query: string) {
    fireEvent.keyDown(window, {
      key: 'P',
      code: 'KeyP',
      keyCode: 80,
      ctrlKey: true,
      shiftKey: true,
    });
    await screen.findByRole('dialog', { name: 'Command palette' });
    await userEvent.keyboard(`${query}{Enter}`);
  }
  beforeEach(() => {
    // Not what an earlier test left queued.
    mocks.connect.mockReset();
  });
  /** A connection the test settles by hand. */
  function deferred() {
    let resolve!: (b: Backend) => void;
    const promise = new Promise<Backend>(r => (resolve = r));
    return { promise, resolve };
  }

  it('Try a Notebook connects the browser backend, copies the sample and opens it', async () => {
    const fake = fakeServices({ '': [] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services, browser));
    render(<App />);
    await userEvent.click(await screen.findByRole('button', { name: 'Try a Notebook' }));

    await waitFor(() =>
      expect(screen.getByTestId('pane')).toHaveTextContent('Ganymede Tour.ipynb'),
    );
    expect(mocks.connect).toHaveBeenCalledWith(browser);
    expect(saved(fake)).toEqual(['Ganymede Tour.ipynb']);
    // The first cell is the one that runs.
    const nb = fake.contents.save.mock.calls[0][1] as { content: { cells: { source: string }[] } };
    expect(nb.content.cells[0].source).toMatch(/Shift-Enter/);
    // Remembered, so a reload comes back to the browser backend.
    expect(JSON.parse(localStorage.getItem('ganymede-ui:backend')!)).toEqual(browser);
    expect(screen.queryByText('Where should kernels run?')).not.toBeInTheDocument();
  });

  it('copies the sample once under StrictMode, whose first connection is cancelled', async () => {
    const fake = fakeServices({ '': [] });
    mocks.connect.mockImplementation(async () => fakeBackend(fake.services, browser));
    render(
      <StrictMode>
        <App />
      </StrictMode>,
    );
    await tryNotebook();
    await waitFor(() => expect(screen.getByTestId('pane')).toBeInTheDocument());
    expect(saved(fake)).toEqual(['Ganymede Tour.ipynb']);
  });

  it('keeps the start when the sheet is opened and cancelled while Try connects', async () => {
    const fake = fakeServices({ '': [] });
    const trying = deferred();
    mocks.connect.mockReturnValueOnce(trying.promise);
    render(<App />);
    await tryNotebook();
    // The palette can open the sheet meanwhile; it can't pick another backend.
    await openPalette('Connect to');
    const sheet = await screen.findByRole('dialog', { name: 'Where should kernels run?' });
    expect(within(sheet).getByRole('button', { name: 'Connecting…' })).toBeDisabled();
    await userEvent.click(within(sheet).getByRole('button', { name: 'Cancel' }));
    expect(mocks.connect).toHaveBeenCalledTimes(1);
    trying.resolve(fakeBackend(fake.services, browser));
    await waitFor(() =>
      expect(screen.getByTestId('pane')).toHaveTextContent('Ganymede Tour.ipynb'),
    );
    expect(saved(fake)).toEqual(['Ganymede Tour.ipynb']);
  });

  it('does not open the sample in a backend that replaced the one it was copied to', async () => {
    // The browser backend is replaced (the sheet, from the palette) while
    // the copy runs: the notebook isn't opened in the new one.
    const fake = fakeServices({ '': [] });
    let finish!: () => void;
    fake.contents.save.mockImplementation(
      path =>
        new Promise(resolve => (finish = () => resolve(entry({ name: path, type: 'notebook' })))),
    );
    const other = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    Object.assign(fake.services, { dispose: vi.fn() });
    mocks.connect
      .mockResolvedValueOnce(fakeBackend(fake.services, browser))
      .mockResolvedValue(fakeBackend(other.services));
    render(<App />);
    await tryNotebook();
    await waitFor(() => expect(fake.contents.save).toHaveBeenCalled());
    await openPalette('Connect to');
    const sheet = await screen.findByRole('dialog', { name: 'Where should kernels run?' });
    await userEvent.click(within(sheet).getByRole('radio', { name: /Ganymede server/ }));
    await userEvent.click(within(sheet).getByRole('button', { name: 'Connect' }));
    await screen.findByText('Io');
    finish();
    await act(async () => {});
    expect(screen.queryByTestId('pane')).not.toBeInTheDocument();
  });

  it('shows a failed browser connection in the sheet, and a retry from it starts nothing', async () => {
    const fake = fakeServices({ '': [] });
    mocks.connect
      .mockRejectedValueOnce(new Error('IndexedDB is off.'))
      .mockResolvedValue(fakeBackend(fake.services, browser));
    render(<App />);
    await tryNotebook();
    expect(await screen.findByText('IndexedDB is off.')).toBeInTheDocument();
    expect(screen.getByRole('dialog', { name: 'Where should kernels run?' })).toBeInTheDocument();
    await userEvent.click(screen.getByRole('button', { name: 'Connect' }));
    await screen.findByText('This browser');
    // The sample isn't copied by a later connection nobody asked it of.
    expect(saved(fake)).toEqual([]);
    expect(screen.queryByTestId('pane')).not.toBeInTheDocument();
  });

  it('Cancel after a failed Try goes back to the start screen, and Try works again', async () => {
    const fake = fakeServices({ '': [] });
    mocks.connect
      .mockRejectedValueOnce(new Error('IndexedDB is off.'))
      .mockResolvedValue(fakeBackend(fake.services, browser));
    render(<App />);
    await tryNotebook();
    await userEvent.click(await screen.findByRole('button', { name: 'Cancel' }));
    await tryNotebook();
    await waitFor(() =>
      expect(screen.getByTestId('pane')).toHaveTextContent('Ganymede Tour.ipynb'),
    );
    expect(saved(fake)).toEqual(['Ganymede Tour.ipynb']);
  });

  it('says so when the sample can’t be copied', async () => {
    const fake = fakeServices({ '': [] });
    fake.contents.save.mockRejectedValue(new Error('Storage is full.'));
    mocks.connect.mockResolvedValue(fakeBackend(fake.services, browser));
    render(<App />);
    await tryNotebook();
    const alert = await screen.findByRole('alert');
    expect(alert).toHaveTextContent('Couldn’t start with the sample notebook: Storage is full.');
    expect(screen.queryByTestId('pane')).not.toBeInTheDocument();
    // Still usable: the connected empty state.
    expect(screen.getAllByRole('button', { name: /New Notebook/ }).length).toBeGreaterThan(0);
  });

  it('Open a Notebook… saves the file in the browser and opens it', async () => {
    const fake = fakeServices({ '': [] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services, browser));
    render(<App />);
    const file = new File([JSON.stringify({ nbformat: 4, cells: [] })], 'Mine.ipynb');
    await userEvent.upload(await screen.findByLabelText('Notebook file'), file);
    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('Mine.ipynb'));
    expect(mocks.connect).toHaveBeenCalledWith(browser);
    expect(saved(fake)).toEqual(['Mine.ipynb']);
  });

  it('Open a Notebook… with something else says so and connects nothing', async () => {
    render(<App />);
    const input = await screen.findByLabelText('Notebook file');
    await userEvent.upload(input, new File(['{"hello": 1}'], 'Mine.ipynb'));
    expect(await screen.findByRole('alert')).toHaveTextContent('no nbformat');
    await userEvent.upload(input, new File(['hello'], 'notes.txt'), { applyAccept: false });
    expect(await screen.findByRole('alert')).toHaveTextContent('notes.txt');
    expect(mocks.connect).not.toHaveBeenCalled();
    expect(screen.getByRole('button', { name: 'Try a Notebook' })).toBeInTheDocument();
  });

  it('Open a Notebook… says so when the file can’t be saved', async () => {
    const fake = fakeServices({ '': [] });
    fake.contents.save.mockRejectedValue(new Error('Storage is full.'));
    mocks.connect.mockResolvedValue(fakeBackend(fake.services, browser));
    render(<App />);
    const file = new File([JSON.stringify({ nbformat: 4, cells: [] })], 'Mine.ipynb');
    await userEvent.upload(await screen.findByLabelText('Notebook file'), file);
    const alert = await screen.findByRole('alert');
    expect(alert).toHaveTextContent('Mine.ipynb');
    expect(alert).toHaveTextContent('Storage is full.');
    expect(screen.queryByTestId('pane')).not.toBeInTheDocument();
  });

  for (const how of ['Try', 'Open'] as const) {
    it(`${how} drops the launch file and console the link asked for`, async () => {
      // A link with no saved connection: its file and console are the
      // first backend's, not the browser's the start screen connects.
      history.replaceState(null, '', '/?open=Io.ipynb&console=duckdb&dir=data');
      const fake = fakeServices({ '': [] });
      let finish!: () => void;
      fake.contents.save.mockImplementation(
        path =>
          new Promise(resolve => (finish = () => resolve(entry({ name: path, type: 'notebook' })))),
      );
      mocks.connect.mockResolvedValue(fakeBackend(fake.services, browser));
      render(<App />);
      if (how === 'Try') {
        await tryNotebook();
      } else {
        const file = new File([JSON.stringify({ nbformat: 4, cells: [] })], 'Mine.ipynb');
        await userEvent.upload(await screen.findByLabelText('Notebook file'), file);
      }
      await waitFor(() => expect(fake.contents.save).toHaveBeenCalled());
      // Connected, the copy still running: neither the link's file nor its console.
      expect(screen.queryByTestId('pane')).not.toBeInTheDocument();
      expect(screen.queryByTestId('duck-console')).not.toBeInTheDocument();
      finish();
      const name = how === 'Try' ? 'Ganymede Tour.ipynb' : 'Mine.ipynb';
      await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent(name));
    });
  }

  it('hides the notice until the open notebook’s own controller is in', async () => {
    // Between opening another notebook and its pane handing over its
    // controller, Download a Copy would download the previous one.
    const download = vi.fn();
    mocks.controller = { dirty: false, save: async () => true, download };
    const fake = fakeServices({
      '': [
        { name: 'Io.ipynb', type: 'notebook' },
        { name: 'Europa.ipynb', type: 'notebook' },
      ],
    });
    localStorage.setItem('ganymede-ui:backend', JSON.stringify(browser));
    history.replaceState(null, '', '/?open=Io.ipynb');
    mocks.connect.mockResolvedValue(fakeBackend(fake.services, browser));
    render(<App />);
    await screen.findByRole('note');
    // The next pane never reports a controller.
    mocks.controller = undefined;
    await userEvent.click(await screen.findByText('Europa'));
    await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('Europa.ipynb'));
    expect(screen.queryByRole('note')).not.toBeInTheDocument();
  });

  it('shows where browser work is kept above a notebook, and Download a Copy downloads it', async () => {
    const download = vi.fn();
    mocks.controller = { dirty: false, save: async () => true, download };
    const fake = fakeServices({ '': [] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services, browser));
    render(<App />);
    await tryNotebook();
    const note = await screen.findByRole('note');
    expect(note).toHaveTextContent('Saved in this browser. Download a copy to keep it elsewhere.');
    await userEvent.click(within(note).getByRole('button', { name: 'Download a Copy' }));
    expect(download).toHaveBeenCalledOnce();
    await userEvent.click(within(note).getByRole('button', { name: 'Dismiss' }));
    expect(screen.queryByRole('note')).not.toBeInTheDocument();
    expect(localStorage.getItem('ganymede-ui:storage-notice')).toBe('dismissed');
  });

  it('shows no storage notice for a server, in the apps, or for a data file', async () => {
    mocks.controller = { dirty: false, save: async () => true, download: vi.fn() };
    const fake = fakeServices({ '': [] });
    history.replaceState(null, '', '/?token=abc&open=Io.ipynb');
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    const server = render(<App />);
    await screen.findByTestId('pane');
    expect(screen.queryByRole('note')).not.toBeInTheDocument();
    server.unmount();

    // The Mac app, on its own server: browser kind is never used there, but
    // the page must not draw its note even if it were.
    history.replaceState(null, '', '/?kernels=page&chrome=native&open=Io.ipynb');
    mocks.connect.mockResolvedValue(fakeBackend(fake.services, browser));
    render(<App />);
    await screen.findByTestId('pane');
    expect(screen.queryByRole('note')).not.toBeInTheDocument();
  });

  it('keeps the notice off a data file in the browser backend', async () => {
    mocks.controller = { dirty: false, save: async () => true, download: vi.fn() };
    const fake = fakeServices({ '': [] });
    localStorage.setItem('ganymede-ui:backend', JSON.stringify(browser));
    history.replaceState(null, '', '/?open=data.csv');
    mocks.connect.mockResolvedValue(fakeBackend(fake.services, browser));
    render(<App />);
    await screen.findByTestId('data-pane');
    expect(screen.queryByRole('note')).not.toBeInTheDocument();
  });

  it('a reload after Try restores the browser backend and copies no second sample', async () => {
    const fake = fakeServices({ '': [{ name: 'Ganymede Tour.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services, browser));
    localStorage.setItem('ganymede-ui:backend', JSON.stringify(browser));
    history.replaceState(null, '', '/?open=Ganymede%20Tour.ipynb');
    render(<App />);
    await waitFor(() =>
      expect(screen.getByTestId('pane')).toHaveTextContent('Ganymede Tour.ipynb'),
    );
    expect(mocks.connect).toHaveBeenCalledWith(browser);
    expect(saved(fake)).toEqual([]);
    expect(screen.queryByRole('button', { name: 'Try a Notebook' })).not.toBeInTheDocument();
  });

  it('never shows the start screen in the Apple apps, even after a failed connection', async () => {
    history.replaceState(null, '', '/?kernels=server&chrome=native');
    mocks.connect.mockRejectedValue(new Error('The app’s server is not running.'));
    render(<App />);
    expect(await screen.findByText('The app’s server is not running.')).toBeInTheDocument();
    expect(screen.getByRole('dialog', { name: 'Where should kernels run?' })).toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Cancel' })).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Try a Notebook' })).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: 'Open a Notebook…' })).not.toBeInTheDocument();
  });

  it('opens the sheet from the command palette’s Connect to a Server… with nothing connected', async () => {
    render(<App />);
    await screen.findByRole('button', { name: 'Try a Notebook' });
    await openPalette('Connect to');
    expect(await screen.findByText('Where should kernels run?')).toBeInTheDocument();
    await userEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(screen.getByRole('button', { name: 'Try a Notebook' })).toBeInTheDocument();
  });

  it('opens the sheet from the toolbar’s backend button, and Onboarding’s Change…, once connected', async () => {
    const fake = fakeServices({ '': [] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services, browser));
    localStorage.setItem('ganymede-ui:backend', JSON.stringify(browser));
    render(<App />);
    await userEvent.click(await screen.findByRole('button', { name: 'Change where kernels run' }));
    expect(await screen.findByText('Where should kernels run?')).toBeInTheDocument();
    await userEvent.click(screen.getByRole('button', { name: 'Cancel' }));
    expect(screen.queryByText('Where should kernels run?')).not.toBeInTheDocument();
  });
});

describe('closing a notebook with unsaved edits (#808)', () => {
  const openOnServer = async (
    controller: NonNullable<typeof mocks.controller>,
    files: Parameters<typeof fakeServices>[0] = {
      '': [],
      work: [
        { name: 'Orbits.ipynb', type: 'notebook' },
        { name: 'Moons.ipynb', type: 'notebook' },
        { name: 'Rings.ipynb', type: 'notebook' },
      ],
    },
  ) => {
    mocks.controller = controller;
    const fake = fakeServices(files);
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', '/?kernels=server&open=work/Orbits.ipynb');
    render(<App />);
    expect(await screen.findByTestId('pane')).toHaveTextContent('work/Orbits.ipynb');
    if (controller.dirty) {
      await screen.findByRole('button', { name: /^Edited/ });
    }
    return fake;
  };

  it('saves the open notebook before switching via sidebar, and switches once saved', async () => {
    let saved!: (ok: boolean) => void;
    const save = vi.fn(() => new Promise<boolean>(r => (saved = r)));
    await openOnServer({ dirty: true, save, download: vi.fn(), discard: vi.fn() });

    await userEvent.click(await screen.findByRole('button', { name: 'Moons' }));
    expect(save).toHaveBeenCalledTimes(1);
    expect(screen.getByTestId('pane')).toHaveTextContent('work/Orbits.ipynb');

    await act(async () => saved(true));
    expect(await screen.findByTestId('pane')).toHaveTextContent('work/Moons.ipynb');
    expect(screen.queryByRole('dialog')).toBeNull();
  });

  it('closes with close-notebook once the notebook is saved (#1168)', async () => {
    const save = vi.fn(async () => true);
    await openOnServer({ dirty: true, save, download: vi.fn(), discard: vi.fn() });
    expect(await window.ganymede!.command('close-notebook')).toBe(true);
    expect(save).toHaveBeenCalledTimes(1);
    await waitFor(() => expect(screen.queryByTestId('pane')).toBeNull());
  });

  it('keeps the notebook and asks about its edits when close-notebook can’t save (#1168)', async () => {
    const save = vi.fn(async () => false);
    const discard = vi.fn(() => vi.fn());
    await openOnServer({ dirty: true, save, download: vi.fn(), discard });
    expect(await window.ganymede!.command('close-notebook')).toBe(false);
    expect(save).toHaveBeenCalledTimes(1);
    expect(await screen.findByRole('dialog', { name: 'Unsaved edits' })).toBeInTheDocument();
    expect(screen.getByTestId('pane')).toHaveTextContent('work/Orbits.ipynb');
    expect(discard).not.toHaveBeenCalled();
  });

  it('treats clicking the already open dirty notebook as a no-op', async () => {
    const save = vi.fn(async () => false);
    await openOnServer({ dirty: true, save, download: vi.fn(), discard: vi.fn() });

    await userEvent.click(await screen.findByRole('button', { name: 'Orbits' }));
    expect(save).not.toHaveBeenCalled();
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(screen.getByTestId('pane')).toHaveTextContent('work/Orbits.ipynb');
  });

  it('blocks switching when saving fails, supports Keep Editing, Download a Copy, and Switch Without Saving', async () => {
    const save = vi.fn(async () => false);
    const download = vi.fn();
    const undo = vi.fn();
    const discard = vi.fn(() => undo);
    await openOnServer({ dirty: true, save, download, discard });

    await userEvent.click(await screen.findByRole('button', { name: 'Moons' }));
    const dialog = await screen.findByRole('dialog', { name: 'Unsaved edits' });
    const alert = within(dialog).getByRole('alert');
    expect(alert).toHaveTextContent('Couldn’t save “Orbits.ipynb”');
    expect(screen.getByTestId('pane')).toHaveTextContent('work/Orbits.ipynb');

    await userEvent.click(within(alert).getByRole('button', { name: 'Keep Editing' }));
    expect(screen.queryByRole('dialog')).toBeNull();
    expect(discard).not.toHaveBeenCalled();
    expect(screen.getByTestId('pane')).toHaveTextContent('work/Orbits.ipynb');

    expect(await window.ganymede!.command('open', 'work/Moons.ipynb')).toBe(false);
    const alert2 = within(await screen.findByRole('dialog', { name: 'Unsaved edits' })).getByRole(
      'alert',
    );
    await userEvent.click(within(alert2).getByRole('button', { name: 'Download a Copy' }));
    expect(download).toHaveBeenCalledTimes(1);
    expect(screen.getByRole('dialog', { name: 'Unsaved edits' })).toBeInTheDocument();

    await userEvent.click(within(alert2).getByRole('button', { name: 'Switch Without Saving' }));
    expect(discard).toHaveBeenCalledTimes(1);
    expect(await screen.findByTestId('pane')).toHaveTextContent('work/Moons.ipynb');
    expect(undo).not.toHaveBeenCalled();
  });

  it('guards switching when saveUnconfirmed is true even if dirty is false (#808)', async () => {
    const save = vi.fn(async () => false);
    await openOnServer({
      dirty: false,
      saveUnconfirmed: true,
      save,
      download: vi.fn(),
      discard: vi.fn(() => () => {}),
    });

    await userEvent.click(await screen.findByRole('button', { name: 'Moons' }));
    expect(save).toHaveBeenCalledTimes(1);
    const dialog = await screen.findByRole('dialog', { name: 'Unsaved edits' });
    expect(within(dialog).getByRole('alert')).toHaveTextContent('Couldn’t save “Orbits.ipynb”');
    expect(screen.getByTestId('pane')).toHaveTextContent('work/Orbits.ipynb');
  });

  it('shows the timeout reason when the save does not answer in time', async () => {
    vi.useFakeTimers({ shouldAdvanceTime: true });
    try {
      const save = vi.fn(() => new Promise<boolean>(() => {}));
      await openOnServer({ dirty: true, save, download: vi.fn(), discard: vi.fn() });

      await userEvent.click(await screen.findByRole('button', { name: 'Moons' }));
      await act(async () => vi.advanceTimersByTime(SERVER_TIMEOUT_MS));

      const alert = within(await screen.findByRole('dialog', { name: 'Unsaved edits' })).getByRole(
        'alert',
      );
      expect(alert).toHaveTextContent('The server didn’t answer in time.');
      expect(screen.getByTestId('pane')).toHaveTextContent('work/Orbits.ipynb');
    } finally {
      vi.useRealTimers();
    }
  });

  it('drops a superseded switch when another target is chosen while saving', async () => {
    let firstSave!: (ok: boolean) => void;
    let secondSave!: (ok: boolean) => void;
    const save = vi
      .fn()
      .mockImplementationOnce(() => new Promise<boolean>(r => (firstSave = r)))
      .mockImplementationOnce(() => new Promise<boolean>(r => (secondSave = r)));
    await openOnServer({ dirty: true, save, download: vi.fn(), discard: vi.fn() });

    await userEvent.click(await screen.findByRole('button', { name: 'Moons' }));
    await userEvent.click(screen.getByRole('button', { name: 'Rings' }));

    await act(async () => firstSave(true));
    expect(screen.getByTestId('pane')).toHaveTextContent('work/Orbits.ipynb');

    await act(async () => secondSave(true));
    expect(await screen.findByTestId('pane')).toHaveTextContent('work/Rings.ipynb');
  });

  it('guards new-notebook before creating the file and restores undo if creation fails', async () => {
    const undo = vi.fn();
    const fake = await openOnServer({
      dirty: true,
      save: vi.fn(async () => false),
      download: vi.fn(),
      discard: vi.fn(() => undo),
    });
    const newUntitled = vi
      .spyOn(fake.services.contents, 'newUntitled')
      .mockRejectedValue(new Error('read only'));

    expect(await window.ganymede!.command('new-notebook', 'work')).toBe(false);
    expect(newUntitled).not.toHaveBeenCalled();

    const alert = within(await screen.findByRole('dialog', { name: 'Unsaved edits' })).getByRole(
      'alert',
    );
    await userEvent.click(within(alert).getByRole('button', { name: 'Switch Without Saving' }));
    await waitFor(() => expect(newUntitled).toHaveBeenCalledTimes(1));
    await waitFor(() => expect(undo).toHaveBeenCalledTimes(1));
    expect(screen.getByTestId('pane')).toHaveTextContent('work/Orbits.ipynb');
  });

  it('guards open-examples, new-duckdb-console, and open-console in the page', async () => {
    const save = vi.fn(async () => false);
    const discard = vi.fn(() => () => {});
    mocks.copyExamples = vi.fn(async () => 'work/Examples/Intro.ipynb');
    await openOnServer({ dirty: true, save, download: vi.fn(), discard });

    expect(await window.ganymede!.command('open-examples', 'work')).toBe(false);
    expect(mocks.copyExamples).not.toHaveBeenCalled();
    await userEvent.click(await screen.findByRole('button', { name: 'Keep Editing' }));

    expect(await window.ganymede!.command('new-duckdb-console', 'work')).toBe(false);
    expect(screen.queryByTestId('duck-console')).toBeNull();
    await userEvent.click(await screen.findByRole('button', { name: 'Switch Without Saving' }));
    expect(await screen.findByTestId('duck-console')).toHaveAttribute('data-folder', 'work');
    expect(discard).toHaveBeenCalledTimes(1);
  });

  it('moves a draft and position saved after a file-moved command’s time (#1232)', async () => {
    const store = createMemoryLocalRecoveryStore();
    setLocalRecoveryStoreForTests(store);
    const scope = recentsKey({ kind: 'ganymede', url: '', token: '' });
    const place = { cell: 'c1', offset: 4, cells: 3 };
    try {
      await openOnServer({ dirty: false, save: vi.fn(async () => true), discard: vi.fn() });
      const at = Date.now() - 1_000;
      await store.save({
        scope,
        path: 'work/Orbits.ipynb',
        content: { nbformat: 4, nbformat_minor: 5, metadata: {}, cells: [] },
        reason: 'unsaved_edits',
      });
      savePosition(scope, 'work/Orbits.ipynb', place);
      const move = { from: 'work/Orbits.ipynb', to: 'work/Kepler.ipynb', at };
      await act(async () => {
        expect(await window.ganymede!.command('file-moved', JSON.stringify(move))).toBe(true);
      });
      expect(await store.get(scope, 'work/Kepler.ipynb')).toBeDefined();
      expect(await store.get(scope, 'work/Orbits.ipynb')).toBeUndefined();
      expect(readPosition(scope, 'work/Kepler.ipynb')).toEqual(place);
      expect(readPosition(scope, 'work/Orbits.ipynb')).toBeUndefined();
    } finally {
      resetLocalRecoveryStoreForTests();
      forgetPositions();
    }
  });

  it('moves and removes local recovery copies when notebooks are renamed or deleted', async () => {
    const store = createMemoryLocalRecoveryStore();
    setLocalRecoveryStoreForTests(store);
    const scope = recentsKey({ kind: 'ganymede', url: '', token: '' });
    await store.save({
      scope,
      path: 'work/Orbits.ipynb',
      content: {
        nbformat: 4,
        nbformat_minor: 5,
        metadata: {},
        cells: [
          { cell_type: 'code', source: 'x = 1', metadata: {}, execution_count: null, outputs: [] },
        ],
      },
      reason: 'unsaved_edits',
    });

    await openOnServer({ dirty: false, save: vi.fn(async () => true), discard: vi.fn() });
    act(() => mocks.onRenamed?.('work/Orbits.ipynb', 'work/Renamed.ipynb'));
    await waitFor(async () => {
      expect(await getLocalRecoveryStore().get(scope, 'work/Orbits.ipynb')).toBeUndefined();
      expect(await getLocalRecoveryStore().get(scope, 'work/Renamed.ipynb')).toBeDefined();
    });

    // Simulate file deletion from the native app (`file-moved` with `to: null`).
    expect(
      await window.ganymede!.command(
        'file-moved',
        JSON.stringify({ from: 'work/Renamed.ipynb', to: null }),
      ),
    ).toBe(true);
    await waitFor(async () => {
      expect(await getLocalRecoveryStore().get(scope, 'work/Renamed.ipynb')).toBeUndefined();
    });
  });
});

describe('App server update notice (#826)', () => {
  const updateBody = {
    enabled: true,
    running: '0.18.0',
    latest: '0.19.0',
    update_available: true,
    checked_at: '2026-11-28T01:00:00Z',
    last_check_failed: false,
    main_build: false,
  };

  function connectWithUpdateFetch(
    fetchFn: typeof fetch,
    search = '/?token=test',
    configOverride?: BackendConfig,
  ) {
    history.replaceState(null, '', search);
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    const settings = ServerConnection.makeSettings({
      baseUrl: 'http://127.0.0.1:8888/',
      token: 'test',
      fetch: fetchFn,
    });
    Object.assign(fake.contents, { serverSettings: settings });
    Object.assign(fake.services, { serverSettings: settings });
    mocks.connect.mockImplementation(async c => fakeBackend(fake.services, configOverride ?? c));
    return render(<App />);
  }

  beforeEach(() => {
    resetUpdateNoticeForTests();
  });

  it('shows the notice for a newer release, dismisses per version, and re-shows for a later one', async () => {
    let latest = '0.19.0';
    const updateCalls: string[] = [];
    const fetchMock = vi.fn(async (input: RequestInfo | URL) => {
      const url = typeof input === 'string' ? input : input instanceof URL ? input.href : input.url;
      if (url.includes('/api/update')) {
        updateCalls.push(url);
        return new Response(JSON.stringify({ ...updateBody, latest }), { status: 200 });
      }
      return new Response('{}', { status: 200 });
    }) as unknown as typeof fetch;

    const first = connectWithUpdateFetch(fetchMock);
    const notice = await screen.findByRole('status', { name: 'Server update available' });
    expect(notice).toHaveTextContent(
      'Ganymede 0.19.0 is available (running 0.18.0). Run ganymede update.',
    );

    await userEvent.click(within(notice).getByRole('button', { name: 'Dismiss' }));
    expect(screen.queryByRole('status', { name: 'Server update available' })).toBeNull();
    expect(localStorage.getItem(UPDATE_NOTICE_KEY)).toBe('0.19.0');
    first.unmount();

    // Reload for the same target version stays dismissed.
    resetUpdateNoticeForTests();
    const second = connectWithUpdateFetch(fetchMock);
    await waitFor(() => expect(updateCalls).toHaveLength(2));
    expect(screen.queryByRole('status', { name: 'Server update available' })).toBeNull();
    second.unmount();

    // A later release surfaces again.
    latest = '0.20.0';
    const third = connectWithUpdateFetch(fetchMock);
    const nextNotice = await screen.findByRole('status', { name: 'Server update available' });
    expect(nextNotice).toHaveTextContent('Ganymede 0.20.0 is available (running 0.18.0).');
    third.unmount();
  });

  it('shows nothing when up to date, checks are off, or /api/update is missing (404)', async () => {
    for (const answer of [
      () =>
        new Response(JSON.stringify({ ...updateBody, latest: '0.18.0', update_available: false }), {
          status: 200,
        }),
      () => new Response(JSON.stringify({ ...updateBody, enabled: false }), { status: 200 }),
      () => new Response('Not Found', { status: 404 }),
    ]) {
      const updateCalls: string[] = [];
      const fetchMock = vi.fn(async (input: RequestInfo | URL) => {
        const url =
          typeof input === 'string' ? input : input instanceof URL ? input.href : input.url;
        if (url.includes('/api/update')) {
          updateCalls.push(url);
          return answer();
        }
        return new Response('{}', { status: 200 });
      }) as unknown as typeof fetch;

      const view = connectWithUpdateFetch(fetchMock);
      await waitFor(() => expect(updateCalls).toHaveLength(1));
      expect(screen.queryByRole('status', { name: 'Server update available' })).toBeNull();
      view.unmount();
    }
  });

  it('never fetches or shows in the native Apple apps or connected-machine windows', async () => {
    const updateCalls: string[] = [];
    const fetchMock = vi.fn(async (input: RequestInfo | URL) => {
      const url = typeof input === 'string' ? input : input instanceof URL ? input.href : input.url;
      if (url.includes('/api/update')) {
        updateCalls.push(url);
        return new Response(JSON.stringify(updateBody), { status: 200 });
      }
      return new Response('{}', { status: 200 });
    }) as unknown as typeof fetch;

    // Mac / iPad / iPhone app window with chrome=native.
    const nativeView = connectWithUpdateFetch(fetchMock, '/?kernels=server&chrome=native');
    await waitFor(() => expect(mocks.connect).toHaveBeenCalled());
    expect(screen.queryByRole('status', { name: 'Server update available' })).toBeNull();
    nativeView.unmount();

    // Connected-machine window in the native app.
    const machineView = connectWithUpdateFetch(
      fetchMock,
      '/?machine=mini-1&machine_name=m4mini&chrome=native',
    );
    await waitFor(() => expect(mocks.connect).toHaveBeenCalledTimes(2));
    expect(screen.queryByRole('status', { name: 'Server update available' })).toBeNull();
    machineView.unmount();

    // Native app WebKit message handler without chrome=native.
    vi.stubGlobal('webkit', {
      messageHandlers: { settings: { postMessage: vi.fn() } },
    });
    const handlerView = connectWithUpdateFetch(fetchMock, '/?token=test');
    await waitFor(() => expect(mocks.connect).toHaveBeenCalledTimes(3));
    expect(screen.queryByRole('status', { name: 'Server update available' })).toBeNull();
    handlerView.unmount();
    vi.unstubAllGlobals();

    expect(updateCalls).toHaveLength(0);
  });
});

describe('remote start folder (#827)', () => {
  it('updates the empty-state folder and URL via set-dir in native chrome', async () => {
    history.replaceState(null, '', '/?kernels=server&chrome=native&dir=%2Fwork%2Fmissing');
    const newUntitled = vi.fn(async (opts?: { path?: string }) =>
      entry({
        name: 'Untitled.ipynb',
        path: opts?.path ? `${opts.path}/Untitled.ipynb` : 'Untitled.ipynb',
        type: 'notebook',
      }),
    );
    const fake = fakeServices({ '': [] });
    fake.contents.newUntitled = newUntitled;
    mocks.connect.mockResolvedValue(
      fakeBackend(fake.services, { kind: 'ganymede', url: '', token: '' }),
    );
    render(<App />);
    await screen.findByRole('button', { name: 'New Notebook' });

    expect(await window.ganymede!.command('set-dir', '')).toBe(true);
    await waitFor(() => expect(window.location.search).not.toContain('dir='));
    await userEvent.click(screen.getByRole('button', { name: 'New Notebook' }));
    await waitFor(() => expect(newUntitled).toHaveBeenCalledWith({ type: 'notebook', path: '' }));

    expect(await window.ganymede!.command('set-dir', '/projects/sub/')).toBe(true);
    await waitFor(() => expect(window.location.search).toContain('dir=projects%2Fsub'));
  });

  it('disables root-level creation and resolves examples to Ganymede mount on multi-root (#465)', async () => {
    const files = new Map<string, unknown>();
    const fake = fakeServices({
      '': [
        { name: 'Archive', type: 'directory', writable: false },
        { name: 'Ganymede', type: 'directory', writable: true },
      ],
      Archive: [],
      Ganymede: [],
    });
    const origGet = fake.contents.get;
    fake.contents.get = vi.fn(async (path: string) => {
      if (files.has(path)) {
        return entry({
          name: path.split('/').pop() ?? path,
          path,
          type: files.get(path) === null ? 'directory' : 'notebook',
        });
      }
      const model = await origGet(path);
      return path === '' || path === 'Archive' ? { ...model, writable: false } : model;
    });
    fake.contents.newUntitled = vi.fn(async ({ path }: { path?: string }) => {
      if (!path) throw Object.assign(new Error('Forbidden'), { response: { status: 403 } });
      const made = `${path}/Untitled Folder`;
      files.set(made, null);
      return entry({ name: 'Untitled Folder', path: made, type: 'directory' });
    });
    fake.contents.rename = vi.fn(async (from: string, to: string) => {
      files.delete(from);
      files.set(to, null);
      return entry({ name: to.split('/').pop() ?? to, path: to, type: 'directory' });
    });
    fake.contents.save = vi.fn(async (path: string, model: { content?: unknown }) => {
      files.set(path, model.content);
      return entry({ name: path.split('/').pop() ?? path, path, type: 'notebook' });
    });
    (fake.services as unknown as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:8888/',
        WebSocket: class {
          close() {}
        } as unknown as typeof WebSocket,
        fetch: (async (r: Request) => {
          const url = r.url.split('?')[0]!;
          if (url.endsWith('/api/mounts')) {
            return new Response(
              JSON.stringify([
                { name: 'Archive', writable: false },
                { name: 'Ganymede', writable: true },
              ]),
              { status: 200 },
            );
          }
          return new Response('{}', { status: 404 });
        }) as unknown as typeof fetch,
      });

    history.replaceState(null, '', '/?kernels=server');
    mocks.connect.mockResolvedValue(
      fakeBackend(fake.services, { kind: 'ganymede', url: '', token: '' }),
    );
    const { container } = render(<App />);
    expect(await screen.findByText('Folders')).toBeInTheDocument();

    // Both sidebar and empty-state New Notebook buttons are disabled at read-only "".
    await waitFor(() => {
      const newButtons = screen.getAllByRole('button', { name: /New Notebook/ });
      expect(newButtons.length).toBeGreaterThanOrEqual(2);
      for (const btn of newButtons) expect(btn).toBeDisabled();
    });

    // Main-pane drop is also disabled at read-only "".
    const content = container.querySelector('.content')!;
    const dropped = new File([JSON.stringify({ nbformat: 4, cells: [] })], 'Drop.ipynb');
    fireEvent.dragEnter(content, { dataTransfer: { types: ['Files'], files: [dropped] } });
    expect(content).not.toHaveClass('drop-active');

    // `add-examples` with "" resolves to the writable Ganymede mount.
    expect(await window.ganymede!.call('add-examples', '')).toBe('Ganymede/Examples');
    expect(files.has('Ganymede/Examples/01 Start Here.ipynb')).toBe(true);

    // `open-examples` with "" also resolves to the writable Ganymede mount (numbered next).
    expect(await window.ganymede!.command('open-examples', '')).toBe(true);
    expect(await screen.findByTestId('pane')).toHaveTextContent(
      'Ganymede/Examples 2/01 Start Here.ipynb',
    );
  });

  it('resolves Open Sample Notebook to the Ganymede mount on multi-root in chrome=native (#465)', async () => {
    const fake = fakeServices({
      '': [
        { name: 'Archive', type: 'directory', writable: false },
        { name: 'Ganymede', type: 'directory', writable: true },
      ],
      Archive: [],
      Ganymede: [],
    });
    const origGet = fake.contents.get;
    fake.contents.get = vi.fn(async (path: string) => {
      const model = await origGet(path);
      return path === '' || path === 'Archive' ? { ...model, writable: false } : model;
    });
    fake.contents.save = vi.fn(async (path: string) => {
      if (!path.includes('/')) {
        throw Object.assign(new Error('Forbidden'), { response: { status: 403 } });
      }
      return entry({ name: path.split('/').pop() ?? path, path, type: 'notebook' });
    });
    (fake.services as unknown as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:8888/',
        WebSocket: class {
          close() {}
        } as unknown as typeof WebSocket,
        fetch: (async (r: Request) => {
          const url = r.url.split('?')[0]!;
          if (url.endsWith('/api/mounts')) {
            return new Response(
              JSON.stringify([
                { name: 'Archive', writable: false },
                { name: 'Ganymede', writable: true },
              ]),
              { status: 200 },
            );
          }
          return new Response('{}', { status: 404 });
        }) as unknown as typeof fetch,
      });

    // In chrome=native, Sidebar is unmounted and folderWritable stays true;
    // Open Sample Notebook must still resolve "" to the writable Ganymede mount.
    history.replaceState(null, '', '/?kernels=server&chrome=native');
    mocks.connect.mockResolvedValue(
      fakeBackend(fake.services, { kind: 'ganymede', url: '', token: '' }),
    );
    render(<App />);

    await userEvent.click(await screen.findByRole('button', { name: /Open Sample Notebook/ }));
    await waitFor(() =>
      expect(screen.getByTestId('pane')).toHaveTextContent('Ganymede/Ganymede Tour.ipynb'),
    );
    expect(fake.contents.save).toHaveBeenCalledWith(
      'Ganymede/Ganymede Tour.ipynb',
      expect.objectContaining({ type: 'notebook' }),
    );
  });
});

describe('multi-root mounts (#465)', () => {
  class MultiRootEventSocket {
    static instances: MultiRootEventSocket[] = [];
    readyState: number = WebSocket.OPEN;
    onopen: (() => void) | null = null;
    onmessage: ((ev: MessageEvent) => void) | null = null;
    onerror: ((ev: Event) => void) | null = null;
    onclose: (() => void) | null = null;
    constructor(public readonly url: string) {
      MultiRootEventSocket.instances.push(this);
    }
    emit(payload: unknown) {
      const ev = { data: JSON.stringify(payload) } as MessageEvent;
      this.onmessage?.(ev);
    }
    close() {
      this.readyState = WebSocket.CLOSED;
    }
  }

  function setupMultiRootApp(url = '/?kernels=server&chrome=native') {
    MultiRootEventSocket.instances = [];
    const tree: Record<string, Array<{ name: string; type: 'directory' | 'notebook' }>> = {
      '': [
        { name: 'Ganymede', type: 'directory' },
        { name: 'Notes', type: 'directory' },
      ],
      Ganymede: [{ name: 'Welcome.ipynb', type: 'notebook' }],
      Notes: [{ name: 'Plan.ipynb', type: 'notebook' }],
    };
    let activeMounts = [
      { name: 'Ganymede', writable: true },
      { name: 'Notes', writable: true },
    ];
    const fake = fakeServices(tree);
    const baseGet = fake.contents.get.getMockImplementation()!;
    fake.contents.get.mockImplementation(async (path: string) => {
      const model = await baseGet(path);
      return path === '' ? { ...model, writable: false } : model;
    });
    const newUntitled = vi.fn(async (opts?: { path?: string }) =>
      entry({
        name: 'Untitled.ipynb',
        path: opts?.path ? `${opts.path}/Untitled.ipynb` : 'Untitled.ipynb',
        type: 'notebook',
      }),
    );
    fake.contents.newUntitled = newUntitled;

    const settings = ServerConnection.makeSettings({
      baseUrl: 'http://127.0.0.1:8888/',
      wsUrl: 'ws://127.0.0.1:8888/',
      fetch: vi.fn(async (input: RequestInfo | URL) => {
        const href =
          typeof input === 'string' ? input : input instanceof URL ? input.href : input.url;
        if (href.includes('/api/mounts')) {
          return new Response(JSON.stringify(activeMounts), { status: 200 });
        }
        return new Response('{}', { status: 200 });
      }) as unknown as typeof fetch,
      WebSocket: MultiRootEventSocket as unknown as typeof WebSocket,
    });
    (fake.services as { serverSettings: ServerConnection.ISettings }).serverSettings = settings;
    const backend = fakeBackend(fake.services, { kind: 'ganymede', url: '', token: '' });
    mocks.connect.mockResolvedValue(backend);
    history.replaceState(null, '', url);
    return {
      fake,
      backend,
      tree,
      newUntitled,
      setActiveMounts(next: typeof activeMounts) {
        activeMounts = next;
      },
    };
  }

  it('routes EmptyState, new-notebook, new-duckdb-console, open-examples, add-examples, sample, file drop, and CommandPalette to Ganymede when at virtual root', async () => {
    const { fake, newUntitled, setActiveMounts } = setupMultiRootApp(
      '/?kernels=server&chrome=native',
    );
    let copiedCall:
      { dir: string; mounts?: readonly { name: string; writable: boolean }[] | null } | undefined;
    let addedCall:
      { dir: string; mounts?: readonly { name: string; writable: boolean }[] | null } | undefined;
    mocks.copyExamples = vi.fn(
      async (
        _contents: unknown,
        dir: string,
        _specs?: unknown,
        mounts?: readonly { name: string; writable: boolean }[] | null,
      ) => {
        copiedCall = { dir, mounts };
        const target = dir || mounts?.find(m => m.writable)?.name || '';
        return `${target}/Examples/01-welcome.ipynb`;
      },
    );
    mocks.addExamples = vi.fn(
      async (
        _contents: unknown,
        dir: string,
        _specs?: unknown,
        mounts?: readonly { name: string; writable: boolean }[] | null,
      ) => {
        addedCall = { dir, mounts };
        const target = dir || mounts?.find(m => m.writable)?.name || '';
        return `${target}/Examples`;
      },
    );
    const { container } = render(<App />);

    await screen.findByRole('button', { name: 'New Notebook' });
    await waitFor(() => expect(MultiRootEventSocket.instances).toHaveLength(1));

    // EmptyState receives folder={effectiveFolder} ('Ganymede'), not virtual root ''.
    await waitFor(() =>
      expect(screen.getByText(/Notebooks are files in the folder “Ganymede”/)).toBeInTheDocument(),
    );

    // EmptyState Open Sample Notebook copies sample into writable mount ('Ganymede').
    await userEvent.click(screen.getByRole('button', { name: /Open Sample Notebook/ }));
    await waitFor(() =>
      expect(fake.contents.save).toHaveBeenCalledWith(
        expect.stringMatching(/^Ganymede\/.*\.ipynb$/),
        expect.anything(),
      ),
    );
    expect(await window.ganymede!.command('close')).toBe(true);
    await screen.findByRole('button', { name: 'New Notebook' });

    // Window-level file drop in native chrome saves under 'Ganymede/'.
    const validNb = JSON.stringify({
      nbformat: 4,
      nbformat_minor: 5,
      metadata: {},
      cells: [],
    });
    const dropped = new File([validNb], 'Dropped.ipynb', { type: 'application/json' });
    if (typeof dropped.text !== 'function') {
      Object.defineProperty(dropped, 'text', { value: async () => validNb });
    }
    const contentEl = container.querySelector('.content')!;
    const dt = { types: ['Files'], files: [dropped] };
    fireEvent.dragEnter(contentEl, { dataTransfer: dt });
    expect(contentEl).toHaveClass('drop-active');
    fireEvent.drop(contentEl, { dataTransfer: dt });
    await waitFor(() =>
      expect(fake.contents.save).toHaveBeenCalledWith('Ganymede/Dropped.ipynb', expect.anything()),
    );
    expect(await window.ganymede!.command('close')).toBe(true);

    // new-notebook with explicit empty arg '' resolves to writable mount 'Ganymede'.
    expect(await window.ganymede!.command('new-notebook', '')).toBe(true);
    await waitFor(() =>
      expect(newUntitled).toHaveBeenCalledWith({ type: 'notebook', path: 'Ganymede' }),
    );
    expect(await window.ganymede!.command('close')).toBe(true);

    // CommandPalette receives folder: effectiveFolder ('Ganymede').
    expect(await window.ganymede!.command('command-palette')).toBe(true);
    await waitFor(() => expect(mocks.paletteFolder).toBe('Ganymede'));
    fireEvent.keyDown(window, { key: 'Escape' });

    // new-duckdb-console at virtual root '' targets 'Ganymede', not read-only ''.
    expect(await window.ganymede!.command('new-duckdb-console')).toBe(true);
    const consoleEl = await screen.findByTestId('duck-console');
    expect(consoleEl).toHaveAttribute('data-folder', 'Ganymede');

    // open-examples with explicit empty arg '' passes active mounts to copyExamples.
    expect(await window.ganymede!.command('open-examples', '')).toBe(true);
    expect(copiedCall).toEqual({
      dir: '',
      mounts: [
        { name: 'Ganymede', writable: true },
        { name: 'Notes', writable: true },
      ],
    });

    // add-examples call with empty arg passes active mounts to addExamples.
    expect(await window.ganymede!.call('add-examples', '')).toBe('Ganymede/Examples');
    expect(addedCall).toEqual({
      dir: '',
      mounts: [
        { name: 'Ganymede', writable: true },
        { name: 'Notes', writable: true },
      ],
    });

    // Opening a DuckDB console inside Notes closes it when Notes is removed.
    expect(await window.ganymede!.command('new-duckdb-console', 'Notes')).toBe(true);
    await waitFor(() =>
      expect(screen.getByTestId('duck-console')).toHaveAttribute('data-folder', 'Notes'),
    );
    setActiveMounts([{ name: 'Ganymede', writable: true }]);
    act(() => {
      MultiRootEventSocket.instances[0]!.emit({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'removed',
        name: 'Notes',
        writable: true,
      });
    });
    await waitFor(() => expect(screen.queryByTestId('duck-console')).toBeNull());
  });

  it('forwards mountEvent to web Sidebar, resets folder/sidebarRoot, and prunes consoles, recovery, views, and positions on removed mount', async () => {
    const prevRecovery = getLocalRecoveryStore();
    const recovery = createMemoryLocalRecoveryStore();
    setLocalRecoveryStoreForTests(recovery);
    try {
      const { backend, tree, setActiveMounts } = setupMultiRootApp('/?kernels=server&dir=Notes');
      const scope = recentsKey(backend.config);
      saveConsole(scope, {
        id: 'c-notes',
        name: 'Notes DB',
        folder: 'Notes',
        statements: ['select 1'],
        used: 1,
      });
      saveConsole(scope, {
        id: 'c-app',
        name: 'App DB',
        folder: 'Ganymede',
        statements: ['select 2'],
        used: 2,
      });
      chooseView(scope, 'Notes/Plan.ipynb', false);
      savePosition(scope, 'Notes/Plan.ipynb', { cell: 'c1', offset: 2, cells: 1 });
      await recovery.save({
        scope,
        path: 'Notes/Plan.ipynb',
        content: { nbformat: 4, nbformat_minor: 5, metadata: {}, cells: [] },
        reason: 'unsaved_edits',
      });

      render(<App />);
      const files = await screen.findByRole('list', { name: 'Files' });
      expect(await within(files).findByText('Plan')).toBeInTheDocument();
      await waitFor(() => expect(MultiRootEventSocket.instances).toHaveLength(1));
      expect(window.location.search).toContain('dir=Notes');

      // Server removes Notes: web Sidebar receives mountEvent and navigates back to virtual root,
      // URL drops dir=Notes (setFolder + setSidebarRoot), and per-mount metadata is pruned.
      tree[''] = tree[''].filter(i => i.name !== 'Notes');
      delete tree.Notes;
      setActiveMounts([{ name: 'Ganymede', writable: true }]);
      act(() => {
        MultiRootEventSocket.instances[0]!.emit({
          __schema__: MOUNTS_EVENT_SCHEMA,
          action: 'removed',
          name: 'Notes',
          writable: true,
        });
      });

      await waitFor(() => expect(screen.getByText('Folders')).toBeInTheDocument());
      expect(within(files).queryByText('Notes')).toBeNull();
      expect(within(files).getByText('Ganymede')).toBeInTheDocument();
      await waitFor(() => expect(window.location.search).not.toContain('dir=Notes'));
      expect(loadConsoles(scope).map(c => c.id)).toEqual(['c-app']);
      expect(chosenView(scope, 'Notes/Plan.ipynb')).toBeUndefined();
      expect(readPosition(scope, 'Notes/Plan.ipynb')).toBeUndefined();
      await waitFor(async () => {
        expect(await recovery.get(scope, 'Notes/Plan.ipynb')).toBeUndefined();
      });

      // Server adds Projects: web Sidebar receives mountEvent and lists Projects.
      tree[''].push({ name: 'Projects', type: 'directory' });
      tree.Projects = [];
      setActiveMounts([
        { name: 'Ganymede', writable: true },
        { name: 'Projects', writable: true },
      ]);
      act(() => {
        MultiRootEventSocket.instances[0]!.emit({
          __schema__: MOUNTS_EVENT_SCHEMA,
          action: 'added',
          name: 'Projects',
          writable: true,
        });
      });
      expect(await within(files).findByText('Projects')).toBeInTheDocument();
    } finally {
      forgetChosenViews();
      forgetPositions();
      setLocalRecoveryStoreForTests(prevRecovery);
    }
  });

  it('prunes Recents, dismisses open sheets, closes notebook/console, refreshes sessions, and invalidates native search on removed mount', async () => {
    const states: Record<string, unknown>[] = [];
    vi.stubGlobal('webkit', {
      messageHandlers: {
        state: { postMessage: (m: Record<string, unknown>) => states.push(m) },
      },
    });
    const discard = vi.fn();
    mocks.controller = { dirty: false, save: vi.fn(async () => true), discard };
    const { fake, backend, tree, setActiveMounts } = setupMultiRootApp(
      '/?kernels=server&chrome=native&open=Notes%2FPlan.ipynb',
    );
    render(<App />);

    await waitFor(() =>
      expect(states.at(-1)).toMatchObject({
        path: 'Notes/Plan.ipynb',
        recents: ['Notes/Plan.ipynb'],
      }),
    );
    await waitFor(() => expect(MultiRootEventSocket.instances).toHaveLength(1));

    // Open Run with Parameters, Publish, and Notebook Access sheets for Notes/Plan.ipynb,
    // and start an active native search.
    mocks.loadHostGrants.mockResolvedValue({
      path: 'Notes/Plan.ipynb',
      grant: {},
      defaults: { read: [''], edit_self: true, run: [] },
    });
    expect(await window.ganymede!.command('run-with-params')).toBe(true);
    expect(await screen.findByRole('dialog', { name: /with Parameters/ })).toBeInTheDocument();
    expect(await window.ganymede!.command('publish')).toBe(true);
    expect(await screen.findByRole('dialog', { name: /Publish/ })).toBeInTheDocument();
    expect(await window.ganymede!.command('notebook-access')).toBe(true);
    expect(await screen.findByText(/Access for Plan\.ipynb/)).toBeInTheDocument();
    expect(await window.ganymede!.command('search', JSON.stringify({ query: 'plan' }))).toBe(true);
    await waitFor(
      () =>
        expect(states.at(-1)?.search).toMatchObject({
          matches: [expect.objectContaining({ path: 'Notes/Plan.ipynb' })],
        }),
      { timeout: 3000 },
    );

    // Server removes Notes: update tree and broadcast removed event.
    tree[''] = tree[''].filter(i => i.name !== 'Notes');
    delete tree.Notes;
    setActiveMounts([{ name: 'Ganymede', writable: true }]);
    const refreshBefore = fake.sessions.refreshRunning.mock.calls.length;
    act(() => {
      MultiRootEventSocket.instances[0]!.emit({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'removed',
        name: 'Notes',
        writable: true,
      });
    });

    // Notebook closed/discarded, all sheets dismissed, Recents pruned, sessions refreshed,
    // and native search re-runs without the stale Notes match.
    await waitFor(() => expect(states.at(-1)?.path).toBeNull());
    expect(discard).toHaveBeenCalled();
    expect(screen.queryByRole('dialog', { name: /with Parameters/ })).toBeNull();
    expect(screen.queryByRole('dialog', { name: /Publish/ })).toBeNull();
    expect(screen.queryByText(/Access for Plan\.ipynb/)).toBeNull();
    expect(loadRecents(recentsKey(backend.config))).toEqual([]);
    await waitFor(() => expect(states.at(-1)?.recents).toEqual([]));
    expect(fake.sessions.refreshRunning.mock.calls.length).toBeGreaterThan(refreshBefore);
    await waitFor(
      () =>
        expect(states.at(-1)?.search).toMatchObject({
          query: 'plan',
          matches: [],
          searching: false,
        }),
      { timeout: 3000 },
    );
    vi.unstubAllGlobals();
  });

  describe('the agent’s conversation for a notebook (#1226)', () => {
    afterEach(() => {
      delete window.ganymedeLocalRoot;
      vi.unstubAllGlobals();
    });

    /** The stored entries, as `id -> key`. */
    const stored = () =>
      Object.fromEntries(
        Object.keys(localStorage)
          .filter(name => name.startsWith('ganymede-ui:agent-session:'))
          .map(name => [
            name.slice('ganymede-ui:agent-session:'.length),
            (JSON.parse(localStorage.getItem(name)!) as { key: string }).key,
          ]),
      );

    /** The Apple app's page on `search`, with `path`'s folder listed. */
    async function openPage(config: BackendConfig, search: string, dir: string) {
      saveAgentSettings({ ...DEFAULT_SETTINGS, enabled: true });
      mocks.loadHostGrants.mockResolvedValue({
        path: 'a/Io.ipynb',
        grant: {},
        defaults: { read: [''], edit_self: true, run: [] },
      });
      mocks.createAgentSession.mockReturnValue({
        snapshot: {
          enabled: true,
          status: 'idle',
          messages: [],
          pendingApproval: null,
          pendingEdits: [],
          sessionAllowed: false,
          approvalMode: 'ask',
          sessionScopes: [],
          autoRunCount: 0,
          maxAutoRuns: 8,
          modelLabel: 'm',
        },
        subscribe: () => () => {},
        ready: async () => {},
        refreshTargetState: () => {},
        dispose: async () => {},
      } as unknown as AgentSessionHandle);
      mocks.controller = { dirty: false, save: vi.fn(async () => true) };
      const fake = fakeServices({ [dir]: [{ name: 'Io.ipynb', type: 'notebook' }] });
      mocks.connect.mockResolvedValue(fakeBackend(fake.services, config));
      history.replaceState(null, '', search);
      const view = render(
        <StrictMode>
          <App />
        </StrictMode>,
      );
      await screen.findByTestId('pane');
      return view;
    }

    const thisMac: BackendConfig = { kind: 'ganymede', url: '', token: '', machine: 'this-mac' };
    const app: BackendConfig = { kind: 'ganymede', url: '', token: '' };
    const openThisMac = () =>
      openPage(thisMac, '/?machine=this-mac&machine_name=Mac&open=a/Io.ipynb', 'a');

    async function openAgent() {
      const before = mocks.createAgentSession.mock.calls.length;
      expect(await window.ganymede!.command('agent-open', 'on')).toBe(true);
      await waitFor(() =>
        expect(mocks.createAgentSession.mock.calls.length).toBeGreaterThan(before),
      );
      return (mocks.createAgentSession.mock.lastCall![0] as { storageKey: string }).storageKey;
    }

    it('writes nothing for a notebook whose agent is never opened', async () => {
      await openPage(app, '/?kernels=server&open=a/Io.ipynb', 'a');
      expect(stored()).toEqual({});
      // The same page does write once it opens, so the check above can fail.
      const key = await openAgent();
      expect(stored()).toEqual({ 'ganymede::a/Io.ipynb': key });
    });

    it('is the same through the app’s own server and another server of this Mac', async () => {
      window.ganymedeLocalRoot = '/Users/me/nb';
      const first = await openThisMac();
      const key = await openAgent();
      first.unmount();
      delete window.ganymedeLocalRoot;

      await openPage(app, '/?kernels=server&open=Users/me/nb/a/Io.ipynb', 'Users/me/nb/a');
      expect(await openAgent()).toBe(key);
      expect(Object.keys(stored())).toEqual(['ganymede::Users/me/nb/a/Io.ipynb']);
    });

    it('follows file-moved in a window on another server of this Mac', async () => {
      const relay = vi.fn();
      vi.stubGlobal('webkit', {
        messageHandlers: {
          state: { postMessage: () => {} },
          kernelRelay: { postMessage: relay },
        },
      });
      window.ganymedeLocalRoot = '/Users/me/nb';
      await openThisMac();
      const key = await openAgent();
      const sessions = mocks.createAgentSession.mock.calls.length;

      const moved = JSON.stringify({ from: 'a', to: 'b' });
      expect(await act(() => window.ganymede!.command('file-moved', moved))).toBe(true);
      await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('b/Io.ipynb'));
      expect(stored()).toEqual({ 'ganymede::Users/me/nb/b/Io.ipynb': key });
      // The session stays, and Swift has told its device ledger itself.
      expect(mocks.createAgentSession).toHaveBeenCalledTimes(sessions);
      expect(relay).not.toHaveBeenCalled();

      const gone = JSON.stringify({ from: 'b', to: null });
      expect(await act(() => window.ganymede!.command('file-moved', gone))).toBe(true);
      expect(stored()).toEqual({});
      expect(relay).not.toHaveBeenCalled();
    });

    it('keeps the session when another page has already moved the key', async () => {
      window.ganymedeLocalRoot = '/Users/me/nb';
      await openThisMac();
      const key = await openAgent();
      const sessions = mocks.createAgentSession.mock.calls.length;
      moveAgentStorageKeys(thisMac, 'a', 'b', '/Users/me/nb');

      const moved = JSON.stringify({ from: 'a', to: 'b' });
      expect(await act(() => window.ganymede!.command('file-moved', moved))).toBe(true);
      await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('b/Io.ipynb'));
      expect(stored()).toEqual({ 'ganymede::Users/me/nb/b/Io.ipynb': key });
      // Hidden and shown again, it is the same conversation.
      await act(() => window.ganymede!.command('agent-open', 'off'));
      await act(() => window.ganymede!.command('agent-open', 'on'));
      expect(mocks.createAgentSession).toHaveBeenCalledTimes(sessions);
    });

    it('leaves a newer notebook’s key alone when it hears of a move late', async () => {
      await openPage(app, '/?kernels=server&open=a/Io.ipynb', 'a');
      const before = Date.now() - 1000;
      const key = await openAgent();
      const late = JSON.stringify({ from: 'a', to: 'b', at: before });
      expect(await act(() => window.ganymede!.command('file-moved', late))).toBe(true);
      expect(stored()['ganymede::a/Io.ipynb']).toBe(key);
    });

    it('refuses file-moved in a machine’s window', async () => {
      await openThisMac();
      const moved = JSON.stringify({ from: 'a', to: 'b' });
      expect(await act(() => window.ganymede!.command('file-moved', moved))).toBe(false);
    });
  });

  it('keeps the agent’s keys when a mounted folder is removed (#1226)', async () => {
    saveAgentSettings({ ...DEFAULT_SETTINGS, enabled: true });
    mocks.createAgentSession.mockImplementation(() => {
      throw new Error('no model');
    });
    mocks.controller = { dirty: false, save: vi.fn(async () => true), discard: vi.fn() };
    const { backend, tree, setActiveMounts } = setupMultiRootApp(
      '/?kernels=server&chrome=native&open=Notes%2FPlan.ipynb',
    );
    render(<App />);
    await screen.findByTestId('pane');
    await waitFor(() => expect(MultiRootEventSocket.instances).toHaveLength(1));
    expect(await window.ganymede!.command('agent-open', 'on')).toBe(true);
    const mapped = () => mappedAgentStorageKey(backend.config, 'Notes/Plan.ipynb', undefined);
    await waitFor(() => expect(mapped()).toBeDefined());
    const key = mapped();

    tree[''] = tree[''].filter(i => i.name !== 'Notes');
    delete tree.Notes;
    setActiveMounts([{ name: 'Ganymede', writable: true }]);
    act(() => {
      MultiRootEventSocket.instances[0]!.emit({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'removed',
        name: 'Notes',
        writable: true,
      });
    });
    await waitFor(() => expect(screen.queryByTestId('pane')).toBeNull());
    expect(mapped()).toBe(key);
  });

  it('exits a removed mount in Sidebar even when another mount is added in the same resync batch', async () => {
    const { fake, tree, setActiveMounts } = setupMultiRootApp('/?kernels=server');
    render(<App />);
    const files = await screen.findByRole('list', { name: 'Files' });
    expect(await within(files).findByText('Notes')).toBeInTheDocument();
    await waitFor(() => expect(MultiRootEventSocket.instances).toHaveLength(1));

    // Walk into Notes and start renaming Plan so menu/rename state is active.
    await userEvent.click(within(files).getByText('Notes'));
    expect(await within(files).findByText('Plan')).toBeInTheDocument();
    await userEvent.click(screen.getByRole('button', { name: 'Actions for Plan' }));
    await userEvent.click(screen.getByRole('menuitem', { name: 'Rename' }));
    expect(screen.getByRole('textbox', { name: 'New name for Plan' })).toBeInTheDocument();

    // While disconnected, Notes is removed AND Work is added in a single resync diff:
    // diffMounts emits [removed Notes, added Work] synchronously.
    tree[''] = [
      { name: 'Ganymede', type: 'directory' },
      { name: 'Work', type: 'directory' },
    ];
    delete tree.Notes;
    tree.Work = [{ name: 'Report.ipynb', type: 'notebook' }];
    setActiveMounts([
      { name: 'Ganymede', writable: true },
      { name: 'Work', writable: true },
    ]);

    fake.contents.get.mockClear();
    act(() => window.dispatchEvent(new Event('online')));

    // Sidebar must leave deleted Notes, close inline rename, show Folders, and list Work,
    // without issuing a stale GET /api/contents/Notes before the new dir '' renders (#1031).
    await waitFor(() => expect(screen.getByText('Folders')).toBeInTheDocument());
    expect(await within(files).findByText('Work')).toBeInTheDocument();
    expect(fake.contents.get).not.toHaveBeenCalledWith('Notes', expect.anything());
    expect(screen.queryByRole('textbox')).toBeNull();
    expect(within(files).queryByText('Notes')).toBeNull();
    expect(within(files).queryByText(/No such directory/)).toBeNull();
  });

  it('resets folder in chrome=native (dir=Notes) when the launch mount is removed (#1031)', async () => {
    const { newUntitled, tree, setActiveMounts } = setupMultiRootApp(
      '/?kernels=server&chrome=native&dir=Notes',
    );
    render(<App />);

    await screen.findByRole('button', { name: 'New Notebook' });
    await waitFor(() => expect(MultiRootEventSocket.instances).toHaveLength(1));
    await waitFor(() =>
      expect(screen.getByText(/Notebooks are files in the folder “Notes”/)).toBeInTheDocument(),
    );
    expect(window.location.search).toContain('dir=Notes');

    // Remove Notes in chrome=native (no Sidebar mounted): `setFolder` must clear `folder`
    // so effectiveFolder falls back to writable mount `Ganymede`, EmptyState updates, URL
    // drops `dir=Notes`, and `new-notebook` targets `Ganymede` instead of removed `Notes`.
    tree[''] = tree[''].filter(i => i.name !== 'Notes');
    delete tree.Notes;
    setActiveMounts([{ name: 'Ganymede', writable: true }]);
    act(() => {
      MultiRootEventSocket.instances[0]!.emit({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'removed',
        name: 'Notes',
        writable: true,
      });
    });

    await waitFor(() =>
      expect(screen.getByText(/Notebooks are files in the folder “Ganymede”/)).toBeInTheDocument(),
    );
    await waitFor(() => expect(window.location.search).not.toContain('dir=Notes'));
    expect(await window.ganymede!.command('new-notebook')).toBe(true);
    await waitFor(() =>
      expect(newUntitled).toHaveBeenCalledWith({ type: 'notebook', path: 'Ganymede' }),
    );
  });

  it('keeps the user inside an unrelated folder when the launch ?dir= mount is removed', async () => {
    const { tree, setActiveMounts } = setupMultiRootApp('/?kernels=server&dir=Notes');
    tree.Ganymede = [{ name: 'Sub', type: 'directory' }];
    tree['Ganymede/Sub'] = [{ name: 'Deep.ipynb', type: 'notebook' }];

    render(<App />);
    const files = await screen.findByRole('list', { name: 'Files' });
    expect(await within(files).findByText('Plan')).toBeInTheDocument();
    await waitFor(() => expect(MultiRootEventSocket.instances).toHaveLength(1));

    // Navigate out of launch mount Notes into Ganymede/Sub.
    await userEvent.click(screen.getByRole('button', { name: 'Notes' }));
    expect(await within(files).findByText('Ganymede')).toBeInTheDocument();
    await userEvent.click(within(files).getByText('Ganymede'));
    expect(await within(files).findByText('Sub')).toBeInTheDocument();
    await userEvent.click(within(files).getByText('Sub'));
    expect(await within(files).findByText('Deep')).toBeInTheDocument();

    // Now remove the original launch mount Notes: Sidebar must stay in Ganymede/Sub.
    tree[''] = tree[''].filter(i => i.name !== 'Notes');
    delete tree.Notes;
    setActiveMounts([{ name: 'Ganymede', writable: true }]);
    act(() => {
      MultiRootEventSocket.instances[0]!.emit({
        __schema__: MOUNTS_EVENT_SCHEMA,
        action: 'removed',
        name: 'Notes',
        writable: true,
      });
    });

    await act(async () => {
      await Promise.resolve();
      await Promise.resolve();
    });
    expect(within(files).getByText('Deep')).toBeInTheDocument();
    expect(screen.getByRole('button', { name: 'Sub' })).toBeInTheDocument();
  });

  it('closes an open notebook and DuckDB console in browser mode when their mount disappears on resync (#1048)', async () => {
    const discard = vi.fn();
    mocks.controller = { dirty: false, save: vi.fn(async () => true), discard };
    const { tree, setActiveMounts } = setupMultiRootApp('/?kernels=server&open=Notes%2FPlan.ipynb');

    render(<App />);
    expect(await screen.findByTestId('pane')).toHaveTextContent('Notes/Plan.ipynb');
    await waitFor(() => expect(MultiRootEventSocket.instances).toHaveLength(1));

    // Remove Notes without a live event and trigger a resync (diffMounts synthetic removal).
    tree[''] = tree[''].filter(i => i.name !== 'Notes');
    delete tree.Notes;
    setActiveMounts([{ name: 'Ganymede', writable: true }]);
    act(() => window.dispatchEvent(new Event('online')));

    await waitFor(() => expect(screen.queryByTestId('pane')).toBeNull());
    expect(discard).toHaveBeenCalled();

    // Open a DuckDB console under a mount in browser mode, then remove that mount via resync.
    tree[''].push({ name: 'Work', type: 'directory' });
    tree.Work = [];
    setActiveMounts([
      { name: 'Ganymede', writable: true },
      { name: 'Work', writable: true },
    ]);
    act(() => window.dispatchEvent(new Event('online')));
    const files = await screen.findByRole('list', { name: 'Files' });
    expect(await within(files).findByText('Work')).toBeInTheDocument();
    expect(await window.ganymede!.command('new-duckdb-console', 'Work')).toBe(true);
    expect(await screen.findByTestId('duck-console')).toHaveAttribute('data-folder', 'Work');

    tree[''] = tree[''].filter(i => i.name !== 'Work');
    delete tree.Work;
    setActiveMounts([{ name: 'Ganymede', writable: true }]);
    act(() => window.dispatchEvent(new Event('online')));

    await waitFor(() => expect(screen.queryByTestId('duck-console')).toBeNull());
  });
});

describe('ConnectSheet capabilities gating (#706)', () => {
  it('hides the previous Jupyter server capability note while connecting to another server or after a failed switch', async () => {
    history.replaceState(null, '', '/?token=tok');
    const fake = fakeServices({ '': [] });
    (fake.services as { serverSettings: ServerConnection.ISettings }).serverSettings =
      ServerConnection.makeSettings({
        baseUrl: 'http://127.0.0.1:8888/',
        fetch: (async () =>
          new Response(JSON.stringify({ message: 'Not Found', reason: null }), {
            status: 404,
            headers: { 'Content-Type': 'application/json' },
          })) as unknown as typeof fetch,
      });
    mocks.connect.mockResolvedValueOnce(
      fakeBackend(fake.services, { kind: 'ganymede', url: '', token: 'tok' }),
    );
    render(<App />);

    // Wait for the stock Jupyter capability probe to label the footer chip.
    const chip = await screen.findByRole('button', { name: /Jupyter server/ });
    await userEvent.click(chip);
    const dialog = screen.getByRole('dialog', { name: 'Where should kernels run?' });
    expect(within(dialog).getByRole('status')).toHaveTextContent(
      'Connected to a Jupyter server (live editing isn’t available; edits save directly).',
    );

    // Try switching to a new server that fails to connect: the old Jupyter
    // note must not appear while connecting or above the connection error.
    let rejectNext!: (e: Error) => void;
    mocks.connect.mockImplementationOnce(
      () =>
        new Promise((_, reject) => {
          rejectNext = reject;
        }),
    );
    const serverInput = within(dialog).getByPlaceholderText('Same origin (dev proxy)');
    await userEvent.type(serverInput, 'http://127.0.0.1:9999');
    await userEvent.click(within(dialog).getByRole('button', { name: 'Connect' }));

    await waitFor(() =>
      expect(within(dialog).getByRole('button', { name: 'Connecting…' })).toBeDisabled(),
    );
    expect(within(dialog).queryByRole('status')).toBeNull();

    act(() => rejectNext(new Error('The server refused the token.')));
    expect(await within(dialog).findByRole('alert')).toHaveTextContent(
      'The server refused the token.',
    );
    expect(within(dialog).queryByRole('status')).toBeNull();
  });
});

describe('keys for the palette’s commands (#1169)', () => {
  afterEach(() => resetKeys());

  type Mods = { altKey?: boolean; ctrlKey?: boolean; metaKey?: boolean };
  const press = (
    key: string,
    keyCode: number,
    mods: Mods = {},
    target: EventTarget = window,
  ): KeyboardEvent => {
    const event = new KeyboardEvent('keydown', {
      key,
      code: key,
      keyCode,
      bubbles: true,
      cancelable: true,
      ...mods,
    });
    act(() => void target.dispatchEvent(event));
    return event;
  };
  const F5 = (mods: Mods = {}, target?: EventTarget) => press('F5', 116, mods, target);
  const F6 = (mods: Mods = {}, target?: EventTarget) => press('F6', 117, mods, target);
  const alt = { altKey: true };

  const open = async (controller: (typeof mocks)['controller'], url: string) => {
    mocks.controller = controller;
    const fake = fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] });
    mocks.connect.mockResolvedValue(fakeBackend(fake.services));
    history.replaceState(null, '', url);
    render(<App />);
    return fake;
  };
  const NOTEBOOK = '/?kernels=server&open=Io.ipynb';
  const base = () => ({ dirty: false, save: vi.fn(async () => true), kernelName: 'python3' });

  /** Presses `key` until the command it is bound to has run: the notebook has loaded. */
  const untilRuns = async (fn: ReturnType<typeof vi.fn>, press: () => void) => {
    await waitFor(() => {
      press();
      expect(fn).toHaveBeenCalled();
    });
    fn.mockClear();
  };

  it('runs an enabled command on its key, and takes the key', async () => {
    const runAll = vi.fn(async () => {});
    await open({ ...base(), runAll }, NOTEBOOK);
    await screen.findByTestId('pane');
    setKeys('palette:run-all', [['Alt F5']]);
    await waitFor(() => {
      const event = F5(alt);
      expect(event.defaultPrevented).toBe(true);
      expect(runAll).toHaveBeenCalled();
    });
  });

  it('leaves a key the cell editor already took (defaultPrevented) alone', async () => {
    const runAll = vi.fn(async () => {});
    await open({ ...base(), runAll }, NOTEBOOK);
    await screen.findByTestId('pane');
    setKeys('palette:run-all', [['Alt F5']]);
    await untilRuns(runAll, () => F5(alt));
    // The editor's own binding handles the key in the capture phase.
    const take = (e: Event) => e.preventDefault();
    window.addEventListener('keydown', take, true);
    try {
      F5(alt);
    } finally {
      window.removeEventListener('keydown', take, true);
    }
    expect(runAll).not.toHaveBeenCalled();
  });

  it('leaves AltGr’s ] to the cell when a palette command is on Ctrl+Alt+9', async () => {
    const runAll = vi.fn(async () => {});
    await open({ ...base(), runAll }, NOTEBOOK);
    await screen.findByTestId('pane');
    setKeys('palette:run-all', [['Ctrl Alt 9']]);
    const zero = (key: string) => press(key, 57, { ctrlKey: true, altKey: true }, window);
    await untilRuns(runAll, () => zero('9'));
    // AltGr+9 types ] on some layouts; Windows reports it as Ctrl+Alt.
    const brace = zero(']');
    expect(brace.defaultPrevented).toBe(false);
    expect(runAll).not.toHaveBeenCalled();
  });

  it('does nothing for a disabled command, but still takes the key', async () => {
    const interrupt = vi.fn(async () => {});
    const trust = vi.fn(async () => {});
    // A trusted notebook: Trust Notebook is dimmed, Interrupt Kernel isn't.
    await open({ ...base(), interrupt, trust }, NOTEBOOK);
    await screen.findByTestId('pane');
    setKeys('palette:interrupt', [['Alt F5']]);
    setKeys('palette:trust', [['Alt F6']]);
    await untilRuns(interrupt, () => F5(alt));
    const event = F6(alt);
    expect(event.defaultPrevented).toBe(true);
    expect(trust).not.toHaveBeenCalled();
  });

  it('opens the palette on the name prompt for Rename Notebook…', async () => {
    const rename = vi.fn(async () => true);
    await open({ ...base(), rename, path: 'Io.ipynb' }, NOTEBOOK);
    await screen.findByTestId('pane');
    setKeys('palette:rename', [['Alt F6']]);
    const palette = await waitFor(() => {
      F6(alt);
      return screen.getByRole('dialog', { name: 'Command palette' });
    });
    const field = within(palette).getByPlaceholderText('New name');
    expect(field).toHaveValue('Io');
    await userEvent.clear(field);
    await userEvent.type(field, 'Callisto{Enter}');
    expect(rename).toHaveBeenCalledWith('Callisto');
    expect(screen.queryByRole('dialog', { name: 'Command palette' })).not.toBeInTheDocument();
  });

  const paletteKey = () =>
    fireEvent.keyDown(window, {
      key: 'P',
      code: 'KeyP',
      keyCode: 80,
      ctrlKey: true,
      shiftKey: true,
    });

  it('opens the palette on its list, not the old prompt, after Rename was closed', async () => {
    await open({ ...base(), rename: vi.fn(async () => true), path: 'Io.ipynb' }, NOTEBOOK);
    await screen.findByTestId('pane');
    setKeys('palette:rename', [['Alt F6']]);
    await waitFor(() => {
      F6(alt);
      screen.getByPlaceholderText('New name');
    });
    // Esc leaves the prompt for the list, and Esc again closes the palette.
    await userEvent.keyboard('{Escape}');
    await userEvent.keyboard('{Escape}');
    expect(screen.queryByRole('dialog', { name: 'Command palette' })).not.toBeInTheDocument();
    paletteKey();
    expect(await screen.findByRole('combobox', { name: 'Command' })).toBeInTheDocument();
    expect(screen.queryByPlaceholderText('New name')).not.toBeInTheDocument();
  });

  it('opens the palette on its list, not the old prompt, after Rename was run', async () => {
    const rename = vi.fn(async () => true);
    await open({ ...base(), rename, path: 'Io.ipynb' }, NOTEBOOK);
    await screen.findByTestId('pane');
    setKeys('palette:rename', [['Alt F6']]);
    await waitFor(() => {
      F6(alt);
      screen.getByPlaceholderText('New name');
    });
    await userEvent.keyboard('{Enter}');
    expect(rename).toHaveBeenCalledWith('Io');
    expect(screen.queryByRole('dialog', { name: 'Command palette' })).not.toBeInTheDocument();
    paletteKey();
    expect(await screen.findByRole('combobox', { name: 'Command' })).toBeInTheDocument();
    expect(screen.queryByPlaceholderText('New name')).not.toBeInTheDocument();
  });

  it('opens the palette on the cell number prompt for Go to Cell…', async () => {
    await open({ ...base(), path: 'Io.ipynb', goToCell: vi.fn(() => true) }, NOTEBOOK);
    await screen.findByTestId('pane');
    setKeys('palette:go-to-cell-number', [['Alt F6']]);
    await waitFor(() => {
      F6(alt);
      screen.getByPlaceholderText('Cell number');
    });
  });

  it('runs New Notebook with the folder the palette would use', async () => {
    const fake = await open(undefined, '/?kernels=server&dir=moons');
    fake.contents.newUntitled.mockResolvedValue(
      entry({ name: 'Untitled.ipynb', path: 'moons/Untitled.ipynb', type: 'notebook' }),
    );
    fake.contents.get.mockImplementation(async (path: string) =>
      path.endsWith('.ipynb')
        ? entry({ name: path, type: 'notebook', content: { metadata: {}, cells: [] } })
        : entry({ name: '', path: '', type: 'directory', content: [] }),
    );
    await waitFor(() => expect(mocks.connect).toHaveBeenCalled());
    setKeys('palette:new-notebook', [['Alt F7']]);
    await waitFor(() => {
      press('F7', 118, alt);
      expect(fake.contents.newUntitled).toHaveBeenCalledWith({ type: 'notebook', path: 'moons' });
    });
    expect(mocks.paletteFolder).toBe('moons');
  });

  it('runs the export row’s own format', async () => {
    const exportAs = vi.fn(async () => {});
    await open({ ...base(), exportAs }, NOTEBOOK);
    await screen.findByTestId('pane');
    setKeys('palette:export:script', [['Alt F8']]);
    await waitFor(() => {
      press('F8', 119, alt);
      expect(exportAs).toHaveBeenCalledWith('script');
    });
    expect(exportAs).not.toHaveBeenCalledWith('markdown');
  });

  describe('in a text field', () => {
    let input: HTMLInputElement;
    let runAll: ReturnType<typeof vi.fn>;
    const setup = async () => {
      runAll = vi.fn(async () => {});
      await open({ ...base(), runAll }, NOTEBOOK);
      await screen.findByTestId('pane');
      setKeys('palette:run-all', [['F5']]);
      input = document.createElement('input');
      document.body.append(input);
      // The notebook has loaded when a press outside any field runs it.
      await untilRuns(runAll, () => F5({}, document.body));
    };
    afterEach(() => input?.remove());

    it('leaves a bare key to the field, and runs a Ctrl press', async () => {
      await setup();
      expect(F5({}, input).defaultPrevented).toBe(false);
      expect(runAll).not.toHaveBeenCalled();
      setKeys('palette:run-all', [['Ctrl F5']]);
      F5({ ctrlKey: true }, input);
      expect(runAll).toHaveBeenCalledOnce();
    });

    it('runs a bare key inside a cell editor', async () => {
      await setup();
      const editor = document.createElement('div');
      editor.className = 'cm-editor';
      const content = document.createElement('input');
      editor.append(content);
      document.body.append(editor);
      try {
        F5({}, content);
        expect(runAll).toHaveBeenCalledOnce();
      } finally {
        editor.remove();
      }
    });
  });

  describe('Keyboard Shortcuts (#1170)', () => {
    const slash = (mods: Mods = { ctrlKey: true, altKey: true }, target?: EventTarget, key = '/') =>
      press(key, 191, mods, target ?? document.body);
    const overlay = () => screen.queryByRole('dialog', { name: 'Keyboard Shortcuts' });
    /** Presses the key until the overlay is up: the notebook has loaded. */
    const opens = async (target?: EventTarget) => {
      await waitFor(() => {
        slash(undefined, target);
        expect(overlay()).toBeInTheDocument();
      });
    };
    const loaded = async () => {
      await open({ ...base() }, NOTEBOOK);
      await screen.findByTestId('pane');
    };

    it('opens on Ctrl+Alt+/ and the same key closes it, taking the key', async () => {
      await loaded();
      await opens();
      // Focus is in the overlay's filter, which a field outside the notebook counts as.
      expect(screen.getByRole('searchbox', { name: 'Filter shortcuts' })).toHaveFocus();
      const event = slash(undefined, screen.getByRole('searchbox', { name: 'Filter shortcuts' }));
      expect(event.defaultPrevented).toBe(true);
      expect(overlay()).not.toBeInTheDocument();
    });

    it('opens again on the key after the key closed it', async () => {
      await loaded();
      await opens();
      slash(undefined, screen.getByRole('searchbox', { name: 'Filter shortcuts' }));
      expect(overlay()).not.toBeInTheDocument();
      // The page's guards are clear again: the same key opens it a second time.
      slash();
      expect(overlay()).toBeInTheDocument();
      slash(undefined, screen.getByRole('searchbox', { name: 'Filter shortcuts' }));
      expect(overlay()).not.toBeInTheDocument();
    });

    it('opens from inside a cell editor, which a bare key would type in', async () => {
      await loaded();
      const editor = document.createElement('div');
      editor.className = 'cm-editor';
      const content = document.createElement('div');
      content.contentEditable = 'true';
      editor.append(content);
      document.body.append(editor);
      try {
        await opens(content);
      } finally {
        editor.remove();
      }
    });

    it('opens on a bare key inside a cell editor, but not in another text field', async () => {
      await loaded();
      setKeys('palette:show-shortcuts', [['F6']]);
      const input = document.createElement('input');
      const editor = document.createElement('div');
      editor.className = 'cm-editor';
      const content = document.createElement('input');
      editor.append(content);
      document.body.append(input, editor);
      try {
        await waitFor(() => {
          F6({}, content);
          expect(overlay()).toBeInTheDocument();
        });
        fireEvent.keyDown(document.body, { key: 'Escape' });
        const event = F6({}, input);
        expect(event.defaultPrevented).toBe(false);
        expect(overlay()).not.toBeInTheDocument();
      } finally {
        input.remove();
        editor.remove();
      }
    });

    it('opens from a text field outside the notebook, as it has a modifier', async () => {
      await loaded();
      const input = document.createElement('input');
      document.body.append(input);
      try {
        await opens(input);
      } finally {
        input.remove();
      }
    });

    it('leaves AltGr’s character to the cell', async () => {
      await loaded();
      await opens();
      slash();
      // Some layouts type "\" on AltGr+/, which Windows reports as Ctrl+Alt.
      const event = slash(undefined, document.body, '\\');
      expect(event.defaultPrevented).toBe(false);
      expect(overlay()).not.toBeInTheDocument();
    });

    it('is a palette command with a row, a key that can change, and a Reset', async () => {
      await loaded();
      setKeys('palette:show-shortcuts', [['Alt F6']]);
      await waitFor(() => {
        F6(alt, document.body);
        expect(overlay()).toBeInTheDocument();
      });
      // The default no longer opens it, and the same new key closes it.
      F6(alt, document.body);
      expect(overlay()).not.toBeInTheDocument();
      slash();
      expect(overlay()).not.toBeInTheDocument();
      resetKeys('palette:show-shortcuts');
      await opens();
    });

    it('on the iPad the menu owns the key: the page ignores it, and the app’s command toggles (#1345)', async () => {
      vi.stubGlobal('webkit', { messageHandlers: { appCommand: { postMessage: vi.fn() } } });
      try {
        await loaded();
        await waitFor(() => expect(window.ganymede).toBeDefined());
        // Before the app lists its item the page owns ⌥⌘/, as in a browser.
        await opens();
        slash();
        expect(overlay()).not.toBeInTheDocument();
        const list = JSON.stringify([
          {
            id: 'menu:keyboard-shortcuts',
            label: 'Keyboard Shortcuts',
            group: 'Help',
            keys: '⌥⌘/',
            enabled: true,
            keystroke: 'Accel Alt /',
            rebindable: true,
          },
        ]);
        expect(await window.ganymede!.command('app-commands', list)).toBe(true);
        await act(async () => {});
        // The press the menu already handled does nothing here.
        const event = slash();
        expect(event.defaultPrevented).toBe(false);
        expect(overlay()).not.toBeInTheDocument();
        // The menu's action is the page command, which toggles.
        expect(await window.ganymede!.command('show-shortcuts')).toBe(true);
        expect(
          await screen.findByRole('dialog', { name: 'Keyboard Shortcuts' }),
        ).toBeInTheDocument();
        slash();
        expect(overlay()).toBeInTheDocument();
        expect(await window.ganymede!.command('show-shortcuts')).toBe(true);
        await act(async () => {});
        expect(overlay()).not.toBeInTheDocument();
        expect(await window.ganymede!.command('show-shortcuts')).toBe(true);
        expect(
          await screen.findByRole('dialog', { name: 'Keyboard Shortcuts' }),
        ).toBeInTheDocument();
      } finally {
        registerAppCommands([]);
        vi.unstubAllGlobals();
      }
    });

    it('two show-shortcuts calls before a render toggle the overlay open, then closed (#1248)', async () => {
      await loaded();
      await act(async () => {
        await Promise.all([
          window.ganymede!.command('show-shortcuts'),
          window.ganymede!.command('show-shortcuts'),
        ]);
      });
      expect(screen.queryByRole('dialog', { name: 'Keyboard Shortcuts' })).not.toBeInTheDocument();
    });

    it('is in the command palette with its key, and picking it opens the overlay', async () => {
      await loaded();
      paletteKey();
      const palette = await screen.findByRole('dialog', { name: 'Command palette' });
      const field = within(palette).getByRole('combobox');
      await userEvent.type(field, 'Keyboard Shortcuts');
      expect(within(palette).getByText('Keyboard Shortcuts')).toBeInTheDocument();
      expect(palette.querySelector('.palette-keys')).toHaveTextContent(/^(⌘⌥\/|Ctrl\+Alt\+\/)$/);
      await userEvent.keyboard('{Enter}');
      expect(await screen.findByRole('dialog', { name: 'Keyboard Shortcuts' })).toBeInTheDocument();
      expect(screen.queryByRole('dialog', { name: 'Command palette' })).not.toBeInTheDocument();
    });

    it('the toolbar’s ⋯ › Keyboard Shortcuts opens the overlay, not the editing sheet', async () => {
      await loaded();
      await userEvent.click(screen.getByRole('button', { name: 'More' }));
      await userEvent.click(screen.getByRole('menuitem', { name: 'Keyboard Shortcuts' }));
      const dialog = await screen.findByRole('dialog', { name: 'Keyboard Shortcuts' });
      expect(within(dialog).getByRole('button', { name: 'Customize…' })).toBeInTheDocument();
      expect(within(dialog).queryByRole('button', { name: /^Add a shortcut to/ })).toBeNull();
    });

    it('the app’s show-shortcuts opens nothing over the palette or the editing sheet', async () => {
      await loaded();
      await waitFor(() => expect(window.ganymede).toBeDefined());
      // The page's state settles after the command: a closed overlay is not just a late one.
      const run = async (command: string) => {
        const done = await window.ganymede!.command(command);
        await act(async () => {});
        return done;
      };
      paletteKey();
      await screen.findByRole('dialog', { name: 'Command palette' });
      expect(await run('show-shortcuts')).toBe(true);
      expect(overlay()).not.toBeInTheDocument();
      await userEvent.keyboard('{Escape}');
      await waitFor(() =>
        expect(screen.queryByRole('dialog', { name: 'Command palette' })).not.toBeInTheDocument(),
      );
      // The editing sheet is up: the overlay doesn't stack on it.
      expect(await run('show-shortcuts')).toBe(true);
      await userEvent.click(await screen.findByRole('button', { name: 'Customize…' }));
      await screen.findAllByRole('button', { name: /^Add a shortcut to/ });
      expect(await run('show-shortcuts')).toBe(true);
      expect(screen.getAllByRole('dialog')).toHaveLength(1);
      expect(screen.queryByRole('button', { name: 'Customize…' })).not.toBeInTheDocument();
    });

    it('in the apps, the Help item opens Settings › Shortcuts when the palette is up (#1170)', async () => {
      const asked: unknown[] = [];
      vi.stubGlobal('webkit', {
        messageHandlers: { settings: { postMessage: (m: unknown) => asked.push(m) } },
      });
      try {
        await loaded();
        await waitFor(() => expect(window.ganymede).toBeDefined());
        paletteKey();
        await screen.findByRole('dialog', { name: 'Command palette' });
        expect(await window.ganymede!.command('show-shortcuts')).toBe(true);
        await act(async () => {});
        expect(overlay()).not.toBeInTheDocument();
        expect(asked).toEqual(['shortcuts']);
      } finally {
        vi.unstubAllGlobals();
      }
    });

    it('in the apps, the Help item closes the overlay when it is the sheet up, not Settings (#1170)', async () => {
      const asked: unknown[] = [];
      vi.stubGlobal('webkit', {
        messageHandlers: { settings: { postMessage: (m: unknown) => asked.push(m) } },
      });
      try {
        await loaded();
        await waitFor(() => expect(window.ganymede).toBeDefined());
        expect(await window.ganymede!.command('show-shortcuts')).toBe(true);
        expect(
          await screen.findByRole('dialog', { name: 'Keyboard Shortcuts' }),
        ).toBeInTheDocument();
        expect(await window.ganymede!.command('show-shortcuts')).toBe(true);
        await act(async () => {});
        expect(overlay()).not.toBeInTheDocument();
        expect(asked).toEqual([]);
      } finally {
        vi.unstubAllGlobals();
      }
    });

    it('Esc closes the overlay and leaves a floating sidebar open', async () => {
      vi.stubGlobal(
        'matchMedia',
        vi.fn((q: string) => ({
          matches: q === '(max-width: 719.98px)',
          addEventListener() {},
          removeEventListener() {},
        })),
      );
      await loaded();
      await userEvent.click(screen.getByRole('button', { name: 'Show Sidebar' }));
      expect(screen.getByTestId('sidebar-scrim')).toBeInTheDocument();
      await opens();
      fireEvent.keyDown(document.body, { key: 'Escape' });
      expect(overlay()).not.toBeInTheDocument();
      expect(screen.getByTestId('sidebar-scrim')).toBeInTheDocument();
    });

    it('Customize… opens the editing sheet in a browser, and Esc returns focus', async () => {
      await loaded();
      const before = document.createElement('button');
      document.body.append(before);
      before.focus();
      try {
        await opens(before);
        // Esc closes it and focus goes back to the button.
        fireEvent.keyDown(document.body, { key: 'Escape' });
        expect(overlay()).not.toBeInTheDocument();
        expect(before).toHaveFocus();
        await opens(before);
        await userEvent.click(screen.getByRole('button', { name: 'Customize…' }));
        // The editing sheet: its Done button, and a + to add a key.
        const sheet = await screen.findByRole('dialog', { name: 'Keyboard Shortcuts' });
        expect(
          within(sheet).getAllByRole('button', { name: /^Add a shortcut to/ }).length,
        ).toBeGreaterThan(0);
      } finally {
        before.remove();
      }
    });
  });

  it('runs nothing while Settings › Shortcuts is open', async () => {
    const runAll = vi.fn(async () => {});
    await open({ ...base(), runAll }, NOTEBOOK);
    await screen.findByTestId('pane');
    setKeys('palette:run-all', [['Alt F5']]);
    await untilRuns(runAll, () => F5(alt));
    act(() => void window.dispatchEvent(new Event('ganymede:show-shortcuts')));
    await screen.findByRole('dialog', { name: 'Keyboard Shortcuts' });
    F5(alt);
    expect(runAll).not.toHaveBeenCalled();
  });

  it('runs nothing while the palette is open and focus is outside its field', async () => {
    const runAll = vi.fn(async () => {});
    await open({ ...base(), runAll }, NOTEBOOK);
    await screen.findByTestId('pane');
    setKeys('palette:run-all', [['Alt F5']]);
    await untilRuns(runAll, () => F5(alt));
    paletteKey();
    await screen.findByRole('dialog', { name: 'Command palette' });
    F5(alt, document.body);
    expect(runAll).not.toHaveBeenCalled();
  });
});

describe('API Reference in the browser (#1178)', () => {
  const INDEX = {
    pages: [
      {
        id: 'jupyter',
        label: 'jupyter',
        title: 'jupyter reference',
        packageName: 'p',
        packageVersion: '1.0.0',
        entries: [{ title: 'jupyter.display(obj)', anchor: 'jupyter-display', level: 2 }],
      },
      {
        id: 'host',
        label: 'Host API',
        title: 'Host API reference',
        packageName: 'p',
        packageVersion: '1.0.0',
        entries: [{ title: 'host.files.read(path)', anchor: 'host-files-read', level: 2 }],
      },
    ],
  };
  /** The frame's window, as far as the page can tell. */
  let frameWindow: {
    location: { replace: ReturnType<typeof vi.fn> };
    dispatchEvent: ReturnType<typeof vi.fn>;
    focus: ReturnType<typeof vi.fn>;
    addEventListener: EventTarget['addEventListener'];
    removeEventListener: EventTarget['removeEventListener'];
    /** A key pressed in the frame, which the pane forwards to this window. */
    press(init: KeyboardEventInit): void;
    __ganymedeReference: { setInsertEnabled: ReturnType<typeof vi.fn> };
  };
  const insert = vi.fn(() => true);

  beforeEach(async () => {
    (await import('./lib/reference-index')).resetReferenceIndexForTests();
    insert.mockClear();
    const frameEvents = new EventTarget();
    frameWindow = {
      location: { replace: vi.fn() },
      dispatchEvent: vi.fn(),
      focus: vi.fn(),
      addEventListener: frameEvents.addEventListener.bind(frameEvents),
      removeEventListener: frameEvents.removeEventListener.bind(frameEvents),
      press: init =>
        void frameEvents.dispatchEvent(
          new KeyboardEvent('keydown', { cancelable: true, bubbles: true, ...init }),
        ),
      __ganymedeReference: { setInsertEnabled: vi.fn() },
    };
    vi.spyOn(HTMLIFrameElement.prototype, 'contentWindow', 'get').mockImplementation(
      () => frameWindow as unknown as WindowProxy,
    );
    vi.stubGlobal('fetch', async (url: unknown) =>
      String(url).endsWith('reference-index.json')
        ? new Response(JSON.stringify(INDEX))
        : new Response('{}', { status: 404 }),
    );
  });
  afterEach(() => vi.unstubAllGlobals());

  const start = async (
    controller: Record<string, unknown> = {},
    extraFiles: Record<string, { name: string; type: 'file' | 'notebook' }[]> = {},
    config?: Parameters<typeof fakeBackend>[1],
  ) => {
    mocks.controller = {
      dirty: false,
      save: vi.fn(async () => true),
      kernelName: 'python3',
      insert,
      ...controller,
    };
    const fake = fakeServices({
      '': [
        { name: 'Io.ipynb', type: 'notebook' },
        { name: 'Europa.ipynb', type: 'notebook' },
        ...(extraFiles[''] ?? []),
      ],
    });
    (fake.services.kernelspecs.specs!.kernelspecs as Record<string, unknown>)['cdp'] = {
      name: 'cdp',
      display_name: 'TypeScript',
      language: 'typescript',
      argv: [],
      resources: {},
    };
    mocks.connect.mockResolvedValue(fakeBackend(fake.services, config));
    history.replaceState(null, '', '/?kernels=server&open=Io.ipynb');
    render(<App />);
    await screen.findByTestId('pane');
    // The pane's controller reaches the app in an effect after the pane shows;
    // its keys and commands need it, so wait for the toolbar's status line.
    await waitFor(() => expect(document.querySelector('.status-short')).not.toBeNull());
  };
  const frames = () => screen.queryAllByTitle('API Reference') as HTMLIFrameElement[];
  const send = (data: unknown, source: unknown = frameWindow, origin = window.location.origin) =>
    act(() => {
      window.dispatchEvent(
        new MessageEvent('message', { data, origin, source: source as MessageEventSource }),
      );
    });
  const example = (over: Record<string, unknown> = {}) => ({
    type: 'ganymede-reference-example',
    action: 'insert',
    code: 'jupyter.display(1)',
    language: 'typescript',
    ...over,
  });
  const enabled = () => frameWindow.__ganymedeReference.setInsertEnabled.mock.calls.at(-1)?.[0];

  it('shows from the palette over the notebook, which stays mounted, and Close brings it back', async () => {
    await start();
    expect(await window.ganymede!.command('command-palette')).toBe(true);
    await userEvent.type(await screen.findByRole('combobox', { name: 'Command' }), 'API Reference');
    await userEvent.click(await screen.findByRole('option', { name: /Show API Reference/ }));

    expect(frames()).toHaveLength(1);
    expect(frames()[0]!.getAttribute('src')).toBe('reference.html?theme=light');
    const content = document.querySelector('.content')!;
    expect(content).toHaveClass('reference-open');
    const pane = screen.getByTestId('pane');
    expect(pane).toBeInTheDocument();

    await userEvent.click(screen.getByRole('button', { name: 'Close' }));
    expect(frames()).toHaveLength(0);
    expect(content).not.toHaveClass('reference-open');
    // The same notebook, not a new one.
    expect(screen.getByTestId('pane')).toBe(pane);
  });

  it('is the browser’s: the apps open the reference in a tab of their own', async () => {
    history.replaceState(null, '', '/?kernels=server&chrome=native&open=Io.ipynb');
    mocks.connect.mockResolvedValue(
      fakeBackend(fakeServices({ '': [{ name: 'Io.ipynb', type: 'notebook' }] }).services),
    );
    render(<App />);
    await screen.findByTestId('pane');
    expect(await window.ganymede!.command('show-reference')).toBe(false);
    expect(frames()).toHaveLength(0);
  });

  it('opens a page or heading from the sidebar in one frame, and a notebook from it replaces the reference', async () => {
    await start();
    expect(await window.ganymede!.command('search-files')).toBe(true);
    await userEvent.click(await screen.findByRole('button', { name: 'API Reference' }));
    await userEvent.click(await screen.findByRole('button', { name: /^Host API/ }));
    expect(frames()).toHaveLength(1);
    const frame = frames()[0]!;
    expect(frame.getAttribute('src')).toBe('reference.html?page=host&theme=light');

    await userEvent.click(screen.getByRole('button', { name: 'jupyter.display(obj)' }));
    expect(frames()).toHaveLength(1);
    expect(frames()[0]).toBe(frame);
    expect(frameWindow.location.replace).toHaveBeenCalledWith(
      new URL('reference.html?page=jupyter&theme=light#jupyter-display', document.baseURI).href,
    );

    // Another notebook is what is asked for now.
    await userEvent.click(screen.getByRole('button', { name: 'Europa' }));
    await waitFor(() => expect(frames()).toHaveLength(0));
  });

  it('inserts an example into a TypeScript notebook, then shows the notebook', async () => {
    await start({ kernelName: 'cdp' });
    await window.ganymede!.command('show-reference');
    await waitFor(() => expect(enabled()).toBe(true));

    send(example());
    expect(insert).toHaveBeenCalledWith('code', 'jupyter.display(1)');
    await waitFor(() => expect(frames()).toHaveLength(0));
  });

  it('takes a notebook’s own TypeScript when no kernel names a language', async () => {
    await start({ kernelName: undefined, language: ' TypeScript ' });
    await window.ganymede!.command('show-reference');
    await waitFor(() => expect(enabled()).toBe(true));
    send(example());
    expect(insert).toHaveBeenCalledTimes(1);
  });

  it('does not insert into a notebook that is not TypeScript, or one that is read-only', async () => {
    await start({ kernelName: 'python3' });
    await window.ganymede!.command('show-reference');
    await waitFor(() => expect(enabled()).toBe(false));
    send(example());
    expect(insert).not.toHaveBeenCalled();
    expect(frames()).toHaveLength(1);
  });

  it('does not insert into a read-only TypeScript notebook', async () => {
    await start({ kernelName: 'cdp', readOnly: true });
    await window.ganymede!.command('show-reference');
    await waitFor(() => expect(enabled()).toBe(false));
    send(example());
    expect(insert).not.toHaveBeenCalled();
  });

  it('keeps the reference as the app says the keyboard goes or comes', async () => {
    await start({ kernelName: 'cdp' });
    await window.ganymede!.command('show-reference');
    await waitFor(() => expect(enabled()).toBe(true));
    // In `act`, so a reference it closed would be gone from the page.
    await act(async () => {
      expect(await window.ganymede!.command('on-screen-keyboard', 'off')).toBe(true);
      expect(await window.ganymede!.command('on-screen-keyboard', 'on')).toBe(true);
    });
    expect(frames()).toHaveLength(1);
    expect(document.querySelector('.content')).toHaveClass('reference-open');
    resetAppKeyboardForTests();
  });

  it('keeps the reference when the notebook refuses the cell', async () => {
    insert.mockReturnValueOnce(false);
    await start({ kernelName: 'cdp' });
    await window.ganymede!.command('show-reference');
    await waitFor(() => expect(enabled()).toBe(true));
    send(example());
    expect(insert).toHaveBeenCalledTimes(1);
    expect(frames()).toHaveLength(1);
  });

  it('ignores a message from another origin, another window, or of the wrong shape', async () => {
    await start({ kernelName: 'cdp' });
    await window.ganymede!.command('show-reference');
    await waitFor(() => expect(enabled()).toBe(true));
    send(example(), frameWindow, 'https://evil.test');
    send(example(), window);
    send(example({ action: 'run' }));
    send(example({ code: 'x'.repeat(100 * 1024 + 1) }));
    send(example({ code: '' }));
    expect(insert).not.toHaveBeenCalled();
    expect(frames()).toHaveLength(1);
  });

  it('does not insert into a journal, which hides its cells', async () => {
    await start({ kernelName: 'cdp', journal: true });
    await window.ganymede!.command('show-reference');
    await waitFor(() => expect(enabled()).toBe(false));
    send(example());
    expect(insert).not.toHaveBeenCalled();
    expect(frames()).toHaveLength(1);
  });

  it('closes when a console replaces another console', async () => {
    await start();
    expect(await window.ganymede!.command('new-duckdb-console', '')).toBe(true);
    const first = (await screen.findByTestId('duck-console')).dataset.mount;
    // The console is in the DOM once React commits, before the effect that
    // closes the reference on a new console has run; let it run, or it lands
    // after show-reference and closes the reference just opened (#1459).
    await act(async () => {});
    expect(await window.ganymede!.command('show-reference')).toBe(true);
    await waitFor(() => expect(frames()).toHaveLength(1));
    // Only the console changes: the path is none before and after.
    expect(await window.ganymede!.command('new-duckdb-console', '')).toBe(true);
    await waitFor(() => expect(screen.getByTestId('duck-console').dataset.mount).not.toBe(first));
    await waitFor(() => expect(frames()).toHaveLength(0));
  });

  it('shows the notebook again when the one already open is picked, in Files or Recents', async () => {
    await start();
    await window.ganymede!.command('search-files');
    await window.ganymede!.command('show-reference');
    await waitFor(() => expect(frames()).toHaveLength(1));
    // Io is the open notebook: the path doesn't change, the view does. It is in
    // Files and in Recents, and either shows it.
    const rows = await screen.findAllByRole('button', { name: 'Io' });
    expect(rows.length).toBeGreaterThan(1);
    for (const row of rows) {
      await userEvent.click(row);
      await waitFor(() => expect(frames()).toHaveLength(0));
      expect(document.querySelector('.content')).not.toHaveClass('reference-open');
      await window.ganymede!.command('show-reference');
      await waitFor(() => expect(frames()).toHaveLength(1));
    }
  });

  describe('a command or button for the notebook shows it first', () => {
    const run = vi.fn(async () => undefined);
    const runAll = vi.fn(async () => undefined);
    beforeEach(() => {
      run.mockClear();
      runAll.mockClear();
    });
    const opened = async () => {
      await window.ganymede!.command('show-reference');
      await waitFor(() => expect(frames()).toHaveLength(1));
    };

    it('for Run All and the inspector toggles, in the palette', async () => {
      await start({ run, runAll });
      for (const id of ['run-all', 'toggle-variables', 'toggle-agent', 'toggle-inspector']) {
        await opened();
        await window.ganymede!.command(id);
        await waitFor(() => expect(frames()).toHaveLength(0));
      }
      expect(runAll).toHaveBeenCalledTimes(1);
    });

    it('for the toolbar’s Run Cell, and for the inspector from its menu', async () => {
      await start({ run, runAll });
      await opened();
      await userEvent.click(screen.getByRole('button', { name: 'Run Cell' }));
      expect(run).toHaveBeenCalledTimes(1);
      await waitFor(() => expect(frames()).toHaveLength(0));

      await opened();
      await userEvent.click(screen.getByRole('button', { name: 'More' }));
      await userEvent.click(await screen.findByRole('menuitem', { name: 'Show Variables' }));
      await waitFor(() => expect(frames()).toHaveLength(0));
    });

    describe('the inspector’s key (⌃⌥0)', () => {
      const ctrlAlt = { key: '0', code: 'Digit0', keyCode: 48, ctrlKey: true, altKey: true };
      const variables = () => screen.queryByRole('complementary', { name: 'Variables' });

      it('shows the notebook first, on the app’s window', async () => {
        await start();
        await opened();
        fireEvent.keyDown(window, ctrlAlt);
        await waitFor(() => expect(frames()).toHaveLength(0));
        expect(document.querySelector('.content')).not.toHaveClass('reference-open');
        expect(variables()).toBeInTheDocument();
        // Pressed again with the reference up over the open inspector, it
        // only closes the reference: the inspector stays open (#1259).
        await opened();
        fireEvent.keyDown(window, ctrlAlt);
        await waitFor(() => expect(frames()).toHaveLength(0));
        expect(document.querySelector('.content')).not.toHaveClass('reference-open');
        expect(variables()).toBeInTheDocument();
        // With no reference up, the key hides the inspector.
        fireEvent.keyDown(window, ctrlAlt);
        await waitFor(() => expect(variables()).not.toBeInTheDocument());
      });

      it('and the palette’s row says Show over the reference, and shows it', async () => {
        await start();
        fireEvent.keyDown(window, ctrlAlt);
        await waitFor(() => expect(variables()).toBeInTheDocument());
        await opened();
        expect(await window.ganymede!.command('command-palette')).toBe(true);
        await userEvent.type(await screen.findByRole('combobox', { name: 'Command' }), 'Inspector');
        expect(await screen.findByRole('option', { name: /Show Inspector/ })).toBeInTheDocument();
        expect(screen.queryByRole('option', { name: /Hide Inspector/ })).not.toBeInTheDocument();
        await userEvent.keyboard('{Enter}');
        await waitFor(() => expect(frames()).toHaveLength(0));
        expect(variables()).toBeInTheDocument();
        // The app's command does the same.
        await opened();
        expect(await window.ganymede!.command('toggle-inspector')).toBe(true);
        await waitFor(() => expect(frames()).toHaveLength(0));
        expect(variables()).toBeInTheDocument();
      });

      it('and so does the same key pressed in the frame', async () => {
        await start();
        await opened();
        act(() => void frames()[0]!.dispatchEvent(new Event('load')));
        act(() => frameWindow.press(ctrlAlt));
        await waitFor(() => expect(frames()).toHaveLength(0));
        expect(document.querySelector('.content')).not.toHaveClass('reference-open');
        expect(variables()).toBeInTheDocument();
      });
    });

    describe('the Variables and Agent toggles over the reference (#1307)', () => {
      const pane = (tab: 'Variables' | 'Agent') =>
        screen.queryByRole('complementary', { name: tab });
      /** `plain` is the no-reference press: the toolbar's label by state, the palette's Show or Hide. */
      const entries = {
        command: async (tab: 'Variables' | 'Agent') => {
          await window.ganymede!.command(`toggle-${tab.toLowerCase()}`);
        },
        palette: async (tab: 'Variables' | 'Agent', plain?: 'Show' | 'Hide') => {
          expect(await window.ganymede!.command('command-palette')).toBe(true);
          await userEvent.type(await screen.findByRole('combobox', { name: 'Command' }), tab);
          await userEvent.click(
            await screen.findByRole('option', {
              name: new RegExp(plain ? `Show or Hide ${tab}` : `Show ${tab}`),
            }),
          );
        },
        toolbar: async (tab: 'Variables' | 'Agent', plain?: 'Show' | 'Hide') => {
          await userEvent.click(screen.getByRole('button', { name: 'More' }));
          await userEvent.click(
            await screen.findByRole('menuitem', { name: `${plain || 'Show'} ${tab}` }),
          );
        },
      };
      /** Opens the inspector on `tab` (or leaves it closed) with the reference down. */
      const prepare = async (tab: 'Variables' | 'Agent' | undefined) => {
        await start();
        if (!tab) return;
        await entries.command(tab);
        await waitFor(() => expect(pane(tab)).toBeInTheDocument());
      };

      for (const [name, enter] of Object.entries(entries)) {
        describe(`from the ${name}`, () => {
          for (const tab of ['Variables', 'Agent'] as const) {
            const other = tab === 'Variables' ? 'Agent' : 'Variables';
            it(`${tab}: shows the open ${tab} pane and closes the reference`, async () => {
              await prepare(tab);
              await opened();
              await enter(tab);
              await waitFor(() => expect(frames()).toHaveLength(0));
              expect(pane(tab)).toBeInTheDocument();
            });
            it(`${tab}: switches an open ${other} pane`, async () => {
              await prepare(other);
              await opened();
              await enter(tab);
              await waitFor(() => expect(frames()).toHaveLength(0));
              expect(pane(tab)).toBeInTheDocument();
              expect(pane(other)).not.toBeInTheDocument();
            });
            it(`${tab}: opens a closed inspector`, async () => {
              await prepare(undefined);
              await opened();
              await enter(tab);
              await waitFor(() => expect(frames()).toHaveLength(0));
              expect(pane(tab)).toBeInTheDocument();
            });
            it(`${tab}: with no reference, still toggles`, async () => {
              await prepare(undefined);
              await enter(tab, 'Show');
              await waitFor(() => expect(pane(tab)).toBeInTheDocument());
              await enter(tab, 'Hide');
              await waitFor(() => expect(pane(tab)).not.toBeInTheDocument());
            });
          }
        });
      }

      it('the palette rows read Show over the reference, Show or Hide otherwise', async () => {
        await start();
        expect(await window.ganymede!.command('command-palette')).toBe(true);
        const input = await screen.findByRole('combobox', { name: 'Command' });
        await userEvent.type(input, 'Variables');
        expect(
          await screen.findByRole('option', { name: /Show or Hide Variables/ }),
        ).toBeInTheDocument();
        await userEvent.keyboard('{Escape}');
        await opened();
        expect(await window.ganymede!.command('command-palette')).toBe(true);
        await userEvent.type(await screen.findByRole('combobox', { name: 'Command' }), 'Agent');
        expect(await screen.findByRole('option', { name: /Show Agent/ })).toBeInTheDocument();
        expect(
          screen.queryByRole('option', { name: /Show or Hide Agent/ }),
        ).not.toBeInTheDocument();
      });
    });

    it('for a text file picked in the sidebar, the one already open too', async () => {
      const posts: unknown[] = [];
      vi.stubGlobal('webkit', {
        messageHandlers: { openFile: { postMessage: (m: unknown) => posts.push(m) } },
      });
      await start(
        {},
        { '': [{ name: 'notes.md', type: 'file' as const }] },
        { kind: 'ganymede', url: '', token: '' },
      );
      await window.ganymede!.command('search-files');
      for (const n of [1, 2]) {
        await opened();
        await userEvent.click(await screen.findByText('notes.md'));
        expect(posts).toHaveLength(n);
        await waitFor(() => expect(frames()).toHaveLength(0));
      }
    });

    it('but not to open the toolbar’s More menu, or its Command Palette…', async () => {
      await start();
      await opened();
      await userEvent.click(screen.getByRole('button', { name: 'More' }));
      const palette = await screen.findByRole('menuitem', { name: 'Command Palette…' });
      expect(frames()).toHaveLength(1);
      await userEvent.click(palette);
      expect(await screen.findByRole('dialog', { name: 'Command palette' })).toBeInTheDocument();
      expect(frames()).toHaveLength(1);
      expect(document.querySelector('.content')).toHaveClass('reference-open');
    });

    it('but not for the sidebar’s toggle, the palette, or saving', async () => {
      const save = vi.fn(async () => true);
      await start({ save });
      await opened();
      await userEvent.click(screen.getByRole('button', { name: /(Show|Hide) Sidebar/ }));
      expect(await window.ganymede!.command('command-palette')).toBe(true);
      await window.ganymede!.command('save');
      expect(frames()).toHaveLength(1);
    });
  });

  describe('shows the notebook first', () => {
    const outline = [{ level: 1, text: 'Moons', cell: 2, ran: true }];
    const goToCell = vi.fn(() => true);
    const command = vi.fn(() => true);
    beforeEach(() => {
      goToCell.mockClear();
      command.mockClear();
    });

    it('for a pick in the sidebar’s outline', async () => {
      await start({ outline, goToCell, cellCount: 5 });
      await window.ganymede!.command('search-files');
      await window.ganymede!.command('show-reference');
      await waitFor(() => expect(frames()).toHaveLength(1));
      const nav = await screen.findByRole('navigation', { name: 'Outline' });
      await userEvent.click(within(nav).getByRole('button', { name: 'Moons' }));
      expect(goToCell).toHaveBeenCalledWith(2);
      await waitFor(() => expect(frames()).toHaveLength(0));
    });

    it('for the palette’s Go to Cell…', async () => {
      await start({ goToCell, cellCount: 5 });
      await window.ganymede!.command('show-reference');
      await waitFor(() => expect(frames()).toHaveLength(1));
      expect(await window.ganymede!.command('go-to-cell-number', '3')).toBe(true);
      expect(goToCell).toHaveBeenCalledWith(2);
      await waitFor(() => expect(frames()).toHaveLength(0));
    });

    it('for Find in the notebook', async () => {
      await start({ command });
      for (const id of ['find', 'find-next']) {
        await window.ganymede!.command('show-reference');
        await waitFor(() => expect(frames()).toHaveLength(1));
        expect(await window.ganymede!.command(id)).toBe(true);
        expect(command).toHaveBeenLastCalledWith(id);
        await waitFor(() => expect(frames()).toHaveLength(0));
      }
    });

    it('but not for the commands that leave the notebook alone', async () => {
      await start({ command });
      await window.ganymede!.command('show-reference');
      await waitFor(() => expect(frames()).toHaveLength(1));
      await window.ganymede!.command('move-up');
      expect(frames()).toHaveLength(1);
    });
  });

  describe('on a narrow window', () => {
    beforeEach(() => {
      vi.stubGlobal(
        'matchMedia',
        vi.fn((q: string) => ({
          matches: q === '(max-width: 719.98px)',
          addEventListener() {},
          removeEventListener() {},
        })),
      );
    });

    const openReferenceSection = async () => {
      await start();
      const win = document.querySelector('.window')!;
      await userEvent.click(screen.getByRole('button', { name: 'Show Sidebar' }));
      expect(win).not.toHaveClass('sidebar-collapsed');
      await userEvent.click(await screen.findByRole('button', { name: 'API Reference' }));
      return win;
    };

    it('closes the floating sidebar after a pick, as for a file', async () => {
      const win = await openReferenceSection();
      await userEvent.click(await screen.findByRole('button', { name: /^Host API/ }));
      expect(frames()).toHaveLength(1);
      expect(win).toHaveClass('sidebar-collapsed');
    });

    it('keeps the floating sidebar when Escape clears the filter', async () => {
      const win = await openReferenceSection();
      const filter = await screen.findByRole('searchbox', { name: 'Filter API reference index' });
      await userEvent.type(filter, 'host');
      await userEvent.keyboard('{Escape}');
      expect(filter).toHaveValue('');
      expect(win).not.toHaveClass('sidebar-collapsed');
      // With the field empty, Escape closes the sidebar as usual.
      await userEvent.keyboard('{Escape}');
      expect(win).toHaveClass('sidebar-collapsed');
    });
  });

  it('is on the palette only where the page is the browser’s', async () => {
    const { paletteEntries } = await import('./lib/palette');
    const ctx = { folder: '', kernels: [], recents: [], trusted: true, connected: true };
    expect(paletteEntries(ctx).map(e => e.label)).toContain('Show API Reference');
    expect(paletteEntries({ ...ctx, native: true }).map(e => e.label)).not.toContain(
      'Show API Reference',
    );
  });
});

describe('a backend that arrives while the first one still serves the page (#1226, #1282)', () => {
  /**
   * Orbits is open and dirty on the first server. Connect (its save works,
   * the next ones fail) switches to a second one that is slow to answer;
   * meanwhile Moons opens on the page, dirty too. `arrive` and `fail` end
   * the second connection.
   */
  const slowSecond = async (
    firstConfig?: BackendConfig,
    secondConfig: BackendConfig = { kind: 'browser' },
  ) => {
    const undo = vi.fn();
    const discard = vi.fn(() => undo);
    mocks.controller = {
      dirty: true,
      save: vi.fn().mockResolvedValueOnce(true).mockResolvedValue(false),
      download: vi.fn(),
      discard,
    };
    const first = fakeServices({
      '': [],
      work: [
        { name: 'Orbits.ipynb', type: 'notebook' },
        { name: 'Moons.ipynb', type: 'notebook' },
        { name: 'Rings.ipynb', type: 'notebook' },
      ],
    });
    Object.assign(first.services, { dispose: vi.fn() });
    saveConsole(recentsKey(fakeBackend(first.services, firstConfig).config), {
      id: 'past',
      name: 'Past',
      folder: 'work',
      statements: ['select 1'],
      used: 1,
    });
    const second = fakeServices({ '': [] });
    Object.assign(second.services, { dispose: vi.fn() });
    let resolve!: (b: Backend) => void;
    let reject!: (e: Error) => void;
    mocks.connect
      .mockResolvedValueOnce(fakeBackend(first.services, firstConfig))
      .mockImplementation(
        () =>
          new Promise<Backend>((res, rej) => {
            resolve = res;
            reject = rej;
          }),
      );
    history.replaceState(null, '', '/?kernels=server&open=work/Orbits.ipynb');
    render(<App />);
    expect(await screen.findByTestId('pane')).toHaveTextContent('work/Orbits.ipynb');
    await screen.findByRole('button', { name: /^Edited/ });

    expect(await window.ganymede!.command('connect')).toBe(true);
    await userEvent.click(await screen.findByRole('radio', { name: /This browser/ }));
    await userEvent.click(screen.getByRole('button', { name: 'Connect' }));
    await waitFor(() => expect(mocks.connect).toHaveBeenCalledTimes(2));
    await waitFor(() => expect(screen.queryByTestId('pane')).toBeNull());
    const arrive = async () => {
      mocks.panePaths = [];
      await act(async () => resolve(fakeBackend(second.services, secondConfig)));
      await waitFor(() => expect(screen.queryByText('Where should kernels run?')).toBeNull());
    };
    return { first, second, discard, undo, arrive, fail: (e: Error) => act(async () => reject(e)) };
  };

  const openMoons = async () => {
    expect(await window.ganymede!.command('open', 'work/Moons.ipynb')).toBe(true);
    expect(await screen.findByTestId('pane')).toHaveTextContent('work/Moons.ipynb');
    // The pane shows Moons a render before its controller reaches the app.
    // Until then the app still holds Orbits' controller, whose path is not
    // the open one, so a command's save-first check sees nothing to save,
    // and the toolbar still shows Orbits' "Edited". The toolbar title names
    // the notebook of the controller the app holds (not the sidebar row,
    // which shows Moons as soon as it is open).
    await screen.findByText('Moons', { selector: '.title' });
    await screen.findByRole('button', { name: /^Edited/ });
  };

  /**
   * Moons is open on the first server and dirty. `ask` runs a command that
   * saves first and so meets the dialog. The second server then arrives:
   * Moons and the dialog close with it (#1282), and Switch Without Saving
   * is never offered, so the command asked on the first server cannot act
   * on the second one.
   */
  const askThenSwitch = async (ask: () => Promise<boolean>) => {
    const { discard, arrive } = await slowSecond();
    await openMoons();
    expect(await ask()).toBe(false);
    await screen.findByRole('dialog', { name: 'Unsaved edits' });
    await arrive();

    await waitFor(() => expect(screen.queryByRole('dialog', { name: 'Unsaved edits' })).toBeNull());
    expect(screen.queryByTestId('pane')).toBeNull();
    expect(screen.queryByTestId('duck-console')).toBeNull();
    // The notebook closed through the normal pane unmount, which hands the
    // last save to the server it was opened on: nothing is discarded.
    expect(discard).not.toHaveBeenCalled();
    // No pane was rendered for either path once the second server arrived.
    expect(mocks.panePaths).toEqual([]);
  };

  it('a close-notebook asked on the first server does nothing on the second', async () => {
    await askThenSwitch(() => window.ganymede!.command('close-notebook'));
  });

  it('an open asked on the first server opens nothing on the second', async () => {
    await askThenSwitch(() => window.ganymede!.command('open', 'work/Rings.ipynb'));
  });

  it('a new-duckdb-console asked on the first server starts nothing on the second', async () => {
    await askThenSwitch(() => window.ganymede!.command('new-duckdb-console', 'work'));
  });

  it('an open-console asked on the first server shows nothing on the second', async () => {
    await askThenSwitch(() => window.ganymede!.command('open-console', 'past'));
  });

  describe('a notebook opened while the second server is slow (#1282)', () => {
    it('closes when the second server arrives, and its path is never asked of it', async () => {
      const { arrive } = await slowSecond();
      await openMoons();
      await arrive();
      await waitFor(() => expect(screen.queryByTestId('pane')).toBeNull());
      // Moons never got a pane on the second server (a re-keyed one would render again).
      expect(mocks.panePaths).toEqual([]);
    });

    it('closes a dirty one without discarding its edits', async () => {
      const { discard, arrive } = await slowSecond();
      await openMoons();
      await arrive();
      await waitFor(() => expect(screen.queryByTestId('pane')).toBeNull());
      expect(discard).not.toHaveBeenCalled();
    });

    it('shows no Unsaved edits dialog for a close that was waiting on its save', async () => {
      const { arrive } = await slowSecond();
      let finish!: (saved: boolean) => void;
      mocks.controller!.save = vi.fn(() => new Promise<boolean>(r => (finish = r)));
      await openMoons();
      let asked!: Promise<boolean>;
      act(() => {
        asked = window.ganymede!.command('open', 'work/Rings.ipynb');
      });
      await waitFor(() => expect(mocks.controller!.save).toHaveBeenCalled());
      await arrive();
      await waitFor(() => expect(screen.queryByTestId('pane')).toBeNull());
      await act(async () => finish(false));
      expect(await asked).toBe(false);
      expect(screen.queryByRole('dialog', { name: 'Unsaved edits' })).toBeNull();
      expect(screen.queryByTestId('pane')).toBeNull();
    });

    it('closes the Notebook Access sheet of the notebook, and asks the second server nothing', async () => {
      const { arrive } = await slowSecond();
      mocks.loadHostGrants.mockResolvedValue({
        path: 'work/Moons.ipynb',
        grant: {},
        defaults: { read: [''], edit_self: true, run: [] },
      });
      await openMoons();
      expect(await window.ganymede!.command('notebook-access')).toBe(true);
      expect(await screen.findByText(/Access for Moons\.ipynb/)).toBeInTheDocument();
      await waitFor(() => expect(mocks.loadHostGrants).toHaveBeenCalled());
      const loads = mocks.loadHostGrants.mock.calls.length;
      await arrive();
      await waitFor(() => expect(screen.queryByText(/Access for Moons\.ipynb/)).toBeNull());
      expect(mocks.loadHostGrants.mock.calls.length).toBe(loads);
    });

    it('closes the Publish sheet of the notebook', async () => {
      const { arrive } = await slowSecond();
      await openMoons();
      expect(await window.ganymede!.command('publish')).toBe(true);
      expect(await screen.findByRole('dialog', { name: /Publish/ })).toBeInTheDocument();
      await arrive();
      await waitFor(() => expect(screen.queryByRole('dialog', { name: /Publish/ })).toBeNull());
    });

    it('keeps the Notebook Access and Publish sheets through a rename of the notebook', async () => {
      await slowSecond();
      mocks.loadHostGrants.mockResolvedValue({
        path: 'work/Moons.ipynb',
        grant: {},
        defaults: { read: [''], edit_self: true, run: [] },
      });
      await openMoons();
      expect(await window.ganymede!.command('publish')).toBe(true);
      const publish = await screen.findByRole('dialog', { name: /Publish/ });
      act(() => mocks.onRenamed!('work/Moons.ipynb', 'work/Rings.ipynb'));
      await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('work/Rings.ipynb'));
      await act(() => new Promise(r => setTimeout(r, 100)));
      expect(screen.getByRole('dialog', { name: /Publish/ })).toBe(publish);
      await userEvent.click(within(publish).getByRole('button', { name: 'Cancel' }));
      expect(await window.ganymede!.command('notebook-access')).toBe(true);
      expect(await screen.findByText(/Access for Rings\.ipynb/)).toBeInTheDocument();
      await waitFor(() => expect(mocks.loadHostGrants).toHaveBeenCalled());
      const loads = mocks.loadHostGrants.mock.calls.length;
      act(() => mocks.onRenamed!('work/Rings.ipynb', 'work/Titan.ipynb'));
      await waitFor(() => expect(screen.getByTestId('pane')).toHaveTextContent('work/Titan.ipynb'));
      await act(() => new Promise(r => setTimeout(r, 100)));
      expect(screen.getByText(/Access for Rings\.ipynb/)).toBeInTheDocument();
      // The same sheet, not a remount that loads the grants again.
      expect(mocks.loadHostGrants).toHaveBeenCalledTimes(loads);
    });

    it('does not open a notebook dropped while connecting once the second server arrives', async () => {
      const { first, arrive } = await slowSecond();
      let finish!: () => void;
      const save = first.contents.save as ReturnType<typeof vi.fn>;
      save.mockImplementation((path: string) => new Promise(r => (finish = () => r({ path }))));
      const notebook = new File([JSON.stringify({ nbformat: 4, cells: [] })], 'Callisto.ipynb');
      fireEvent.drop(document.querySelector('.content')!, {
        dataTransfer: { types: ['Files'], files: [notebook] },
      });
      await waitFor(() => expect(save).toHaveBeenCalled());
      await arrive();
      mocks.panePaths = [];
      await act(async () => finish());
      await act(async () => {});
      expect(screen.queryByTestId('pane')).toBeNull();
      expect(mocks.panePaths).toEqual([]);
    });

    describe('a failed last save of the closed notebook (#1289)', () => {
      const oldScope = recentsKey(fakeBackend(fakeServices({}).services).config);
      const failure = 'Couldn’t save the latest edits to Moons.ipynb: Disk full';
      const told =
        'On local server: Couldn’t save the latest edits to Moons.ipynb: Disk full. Any edits kept on this device come back when you open the notebook on local server again.';
      /** What the pane that closed on the old server leaves, still saving. */
      const leave = (path = 'work/Moons.ipynb') => {
        let settle!: (why?: string) => void;
        handOff(oldScope, path, new Promise(r => (settle = r)));
        return settle;
      };
      afterEach(() => {
        // Out of the failures nobody showed, for the tests after this one.
        pendingHandoffs().forEach(shownHandoff);
      });

      it('tells the person, naming the old server, and marks it shown', async () => {
        const { arrive } = await slowSecond();
        await openMoons();
        const settle = leave();
        await arrive();
        await waitFor(() => expect(screen.queryByTestId('pane')).toBeNull());
        expect(screen.queryByRole('alert')).toBeNull();
        await act(async () => settle(failure));
        expect(await screen.findByRole('alert')).toHaveTextContent(told);
        expect(handedOff(oldScope, 'work/Moons.ipynb')).toBeUndefined();
        // Not hidden by what clears a failed New Notebook's notice.
        await act(() => new Promise(r => setTimeout(r, 50)));
        expect(screen.getByRole('alert')).toHaveTextContent(told);
        await userEvent.click(
          within(screen.getByRole('alert')).getByRole('button', { name: 'Dismiss' }),
        );
        expect(screen.queryByRole('alert')).toBeNull();
      });

      it('does not double the full stop when the pane’s message ends in one', async () => {
        const { arrive } = await slowSecond();
        await openMoons();
        const settle = leave();
        await arrive();
        await act(async () => settle(`${failure}.`));
        expect(await screen.findByRole('alert')).toHaveTextContent(told);
        expect(screen.getByRole('alert')).not.toHaveTextContent('..');
      });

      it('says nothing when the last save went through', async () => {
        const { first, arrive } = await slowSecond();
        await openMoons();
        const settle = leave();
        await arrive();
        await act(async () => settle(undefined));
        await waitFor(() => expect(first.services.dispose).toHaveBeenCalled());
        expect(screen.queryByRole('alert')).toBeNull();
      });

      it('does not make the same path on the second server wait, and still tells when it fails', async () => {
        const { arrive } = await slowSecond();
        await openMoons();
        const settle = leave();
        await arrive();
        // The second server's own scope has nothing to wait for.
        const scope = recentsKey({ kind: 'browser' });
        expect(handedOff(scope, 'work/Moons.ipynb')).toBeUndefined();
        expect(handedOff(oldScope, 'work/Moons.ipynb')).toBeDefined();
        await act(async () => settle(failure));
        expect(await screen.findByRole('alert')).toHaveTextContent(told);
      });

      it('tells each of two same-named notebooks that fail alike (#1294)', async () => {
        const { arrive } = await slowSecond();
        await openMoons();
        // Two files named alike in two folders, failing for the same reason:
        // the text reads the same, but they are two saves.
        const settleA = leave('work/Moons.ipynb');
        const settleB = leave('other/Moons.ipynb');
        await arrive();
        await act(async () => {
          settleA(failure);
          settleB(failure);
        });
        await waitFor(() => expect(screen.getAllByRole('alert')).toHaveLength(2));
        for (const alert of screen.getAllByRole('alert')) expect(alert).toHaveTextContent(told);
        // Both were marked shown, so neither tells again.
        expect(handedOff(oldScope, 'work/Moons.ipynb')).toBeUndefined();
        expect(handedOff(oldScope, 'other/Moons.ipynb')).toBeUndefined();
        // Each Dismiss takes away its own.
        await userEvent.click(
          within(screen.getAllByRole('alert')[0]!).getByRole('button', { name: 'Dismiss' }),
        );
        expect(screen.getAllByRole('alert')).toHaveLength(1);
        await userEvent.click(
          within(screen.getByRole('alert')).getByRole('button', { name: 'Dismiss' }),
        );
        expect(screen.queryByRole('alert')).toBeNull();
      });

      it('tells once of a save left under two paths with nothing earlier at either', async () => {
        const { arrive } = await slowSecond();
        await openMoons();
        let settle!: (why?: string) => void;
        const work = new Promise<string | undefined>(r => (settle = r));
        handOff(oldScope, 'work/Rings.ipynb', work);
        handOff(oldScope, 'work/Moons.ipynb', work);
        await arrive();
        await act(async () => settle(failure));
        expect(await screen.findByRole('alert')).toHaveTextContent(told);
        await act(async () => {});
        expect(screen.getAllByRole('alert')).toHaveLength(1);
        expect(pendingHandoffs(oldScope)).toEqual([]);
      });

      it('tells different failures separately', async () => {
        const { arrive } = await slowSecond();
        await openMoons();
        const settleA = leave('work/Moons.ipynb');
        const settleB = leave('work/Rings.ipynb');
        await arrive();
        await act(async () => {
          settleA(failure);
          settleB('Couldn’t save the latest edits to Rings.ipynb: Disk full');
        });
        await waitFor(() => expect(screen.getAllByRole('alert')).toHaveLength(2));
        // Each Dismiss takes away its own.
        await userEvent.click(
          within(screen.getAllByRole('alert')[0]!).getByRole('button', { name: 'Dismiss' }),
        );
        expect(screen.getAllByRole('alert')).toHaveLength(1);
      });

      it('tells once of a save a pane closing mid-rename left under two paths', async () => {
        const { arrive } = await slowSecond();
        await openMoons();
        // An earlier save at the new path that hasn't been shown, so the
        // unmount's second hand-off there stores a combined promise.
        const earlier = leave('work/Rings.ipynb');
        let settle!: (why?: string) => void;
        const work = new Promise<string | undefined>(r => (settle = r));
        handOff(oldScope, 'work/Rings.ipynb', work);
        handOff(oldScope, 'work/Moons.ipynb', work);
        expect(pendingHandoffs(oldScope).length).toBeGreaterThan(1);
        await arrive();
        await act(async () => {
          earlier(undefined);
          settle(failure);
        });
        expect(await screen.findByRole('alert')).toHaveTextContent(told);
        await act(async () => {});
        expect(screen.getAllByRole('alert')).toHaveLength(1);
        expect(pendingHandoffs(oldScope)).toEqual([]);
      });

      it('tells once when the earlier save at the new path failed and the new work went through', async () => {
        const { arrive } = await slowSecond();
        await openMoons();
        const earlier = leave('work/Rings.ipynb');
        let settle!: (why?: string) => void;
        const work = new Promise<string | undefined>(r => (settle = r));
        handOff(oldScope, 'work/Rings.ipynb', work);
        handOff(oldScope, 'work/Moons.ipynb', work);
        await arrive();
        // The combined save reports the earlier failure; the other path's
        // save went through, so it has nothing to tell.
        await act(async () => {
          earlier(failure);
          settle(undefined);
        });
        expect(await screen.findByRole('alert')).toHaveTextContent(told);
        await act(async () => {});
        expect(screen.getAllByRole('alert')).toHaveLength(1);
        expect(pendingHandoffs(oldScope)).toEqual([]);
      });

      it('tells once when the earlier save and the new work both failed', async () => {
        const { arrive } = await slowSecond();
        await openMoons();
        const earlier = leave('work/Rings.ipynb');
        let settle!: (why?: string) => void;
        const work = new Promise<string | undefined>(r => (settle = r));
        handOff(oldScope, 'work/Rings.ipynb', work);
        handOff(oldScope, 'work/Moons.ipynb', work);
        await arrive();
        await act(async () => {
          earlier('Couldn’t save the latest edits to Rings.ipynb: Disk full');
          settle(failure);
        });
        // The combined save reports the new work's failure, as the other
        // path does.
        expect(await screen.findByRole('alert')).toHaveTextContent(told);
        await act(async () => {});
        expect(screen.getAllByRole('alert')).toHaveLength(1);
        expect(pendingHandoffs(oldScope)).toEqual([]);
      });

      it('tells once of a save that rejects, left under two paths mid-rename', async () => {
        const { arrive } = await slowSecond();
        await openMoons();
        const earlier = leave('work/Rings.ipynb');
        let reject!: (e: unknown) => void;
        const work = new Promise<string | undefined>((_, rej) => (reject = rej));
        handOff(oldScope, 'work/Rings.ipynb', work);
        handOff(oldScope, 'work/Moons.ipynb', work);
        await arrive();
        await act(async () => {
          earlier(undefined);
          reject(new Error('Connection lost'));
        });
        expect(await screen.findByRole('alert')).toHaveTextContent(
          'On local server: Connection lost.',
        );
        await act(async () => {});
        expect(screen.getAllByRole('alert')).toHaveLength(1);
        expect(pendingHandoffs(oldScope)).toEqual([]);
      });

      it('tells of a save that rejects, by the error’s message', async () => {
        const { arrive } = await slowSecond();
        await openMoons();
        let reject!: (e: unknown) => void;
        const work = new Promise<string | undefined>((_, rej) => (reject = rej));
        handOff(oldScope, 'work/Moons.ipynb', work);
        await arrive();
        await act(async () => reject(new Error('Connection lost')));
        expect(await screen.findByRole('alert')).toHaveTextContent(
          'On local server: Connection lost. Any edits kept on this device come back when you open the notebook on local server again.',
        );
        expect(handedOff(oldScope, 'work/Moons.ipynb')).toBeUndefined();
      });

      it('names a server by its host', async () => {
        const config: BackendConfig = {
          kind: 'ganymede',
          url: 'http://lab.example:8888',
          token: 't',
        };
        const { arrive } = await slowSecond(config);
        await openMoons();
        handOff(recentsKey(config), 'work/Moons.ipynb', Promise.resolve(failure));
        await arrive();
        expect(await screen.findByRole('alert')).toHaveTextContent(
          'On lab.example:8888: Couldn’t save the latest edits to Moons.ipynb: Disk full. Any edits kept on this device come back when you open the notebook on lab.example:8888 again.',
        );
      });

      it('names the browser backend as this browser', async () => {
        const config: BackendConfig = { kind: 'browser' };
        const { arrive } = await slowSecond(config, { kind: 'ganymede', url: '', token: 't' });
        await openMoons();
        handOff(recentsKey(config), 'work/Moons.ipynb', Promise.resolve(failure));
        await arrive();
        expect(await screen.findByRole('alert')).toHaveTextContent(
          'On this browser: Couldn’t save the latest edits to Moons.ipynb: Disk full. Any edits kept on this device come back when you open the notebook on this browser again.',
        );
      });

      it('tells of one save once when two switches both find it pending', async () => {
        const { first, arrive } = await slowSecond();
        await openMoons();
        const settle = leave();
        await arrive();
        // Back on the old server, then away again: that backend's disposal
        // finds the same save pending, as the first one's did.
        mocks.connect.mockResolvedValueOnce(fakeBackend(first.services));
        expect(await window.ganymede!.command('connect')).toBe(true);
        let sheet = await screen.findByRole('dialog', { name: 'Where should kernels run?' });
        await userEvent.click(within(sheet).getByRole('radio', { name: /Ganymede server/ }));
        await userEvent.click(within(sheet).getByRole('button', { name: 'Connect' }));
        await waitFor(() => expect(mocks.connect).toHaveBeenCalledTimes(3));
        await waitFor(() => expect(screen.queryByText('Where should kernels run?')).toBeNull());
        mocks.connect.mockResolvedValueOnce(
          fakeBackend(fakeServices({ '': [] }).services, { kind: 'browser' }),
        );
        expect(await window.ganymede!.command('connect')).toBe(true);
        sheet = await screen.findByRole('dialog', { name: 'Where should kernels run?' });
        await userEvent.click(within(sheet).getByRole('radio', { name: /This browser/ }));
        await userEvent.click(within(sheet).getByRole('button', { name: 'Connect' }));
        await waitFor(() => expect(mocks.connect).toHaveBeenCalledTimes(4));
        await waitFor(() => expect(screen.queryByText('Where should kernels run?')).toBeNull());
        await act(async () => settle(failure));
        expect(await screen.findByRole('alert')).toHaveTextContent(told);
        await act(async () => {});
        expect(screen.getAllByRole('alert')).toHaveLength(1);
      });

      it('leaves it to the pane when the person goes back to the old server first', async () => {
        const { first, arrive } = await slowSecond();
        await openMoons();
        const settle = leave();
        await arrive();
        mocks.connect.mockResolvedValueOnce(fakeBackend(first.services));
        expect(await window.ganymede!.command('connect')).toBe(true);
        const sheet = await screen.findByRole('dialog', { name: 'Where should kernels run?' });
        await userEvent.click(within(sheet).getByRole('radio', { name: /Ganymede server/ }));
        await userEvent.click(within(sheet).getByRole('button', { name: 'Connect' }));
        await waitFor(() => expect(screen.queryByText('Where should kernels run?')).toBeNull());
        await waitFor(() => expect(mocks.connect).toHaveBeenCalledTimes(3));
        const handed = handedOff(oldScope, 'work/Moons.ipynb');
        await act(async () => settle(failure));
        expect(await handed).toBe(failure);
        await act(async () => {});
        expect(screen.queryByRole('alert')).toBeNull();
        // Kept for the pane that opens the file on that server.
        expect(handedOff(oldScope, 'work/Moons.ipynb')).toBe(handed);
      });
    });

    it('stays open on the first server when the connection fails', async () => {
      const { fail } = await slowSecond();
      await openMoons();
      await fail(new Error('no route'));
      expect(await screen.findByText(/no route/)).toBeInTheDocument();
      expect(screen.getByTestId('pane')).toHaveTextContent('work/Moons.ipynb');
    });

    it('closes a console opened meanwhile when the second server arrives', async () => {
      const { arrive } = await slowSecond();
      expect(await window.ganymede!.command('open-console', 'past')).toBe(true);
      expect(await screen.findByTestId('duck-console')).toHaveAttribute('data-folder', 'work');
      await arrive();
      await waitFor(() => expect(screen.queryByTestId('duck-console')).toBeNull());
      expect(screen.queryByTestId('pane')).toBeNull();
    });
  });
});

describe('a machine that doesn’t answer yet (#1224)', () => {
  const url = '/?machine=mini-1&machine_name=m4mini&open=work%2FIo.ipynb';
  let actual: typeof import('./lib/backends');

  /**
   * Each try takes the next answer: a status or an error goes through the
   * real `connect` against a stubbed `fetch`, which says what counts as not
   * answering; with none left it connects.
   */
  function answers(...list: (number | Error)[]) {
    mocks.connect.mockReset().mockImplementation(async c => {
      const next = list.shift();
      if (next === undefined) return fakeBackend(fakeServices({ '': [] }).services, c);
      vi.stubGlobal(
        'fetch',
        vi.fn(async () => {
          if (next instanceof Error) throw next;
          return new Response('', { status: next });
        }),
      );
      return actual.connect(c);
    });
  }

  async function open(search = url) {
    history.replaceState(null, '', search);
    const view = render(<App />);
    await act(async () => vi.advanceTimersByTimeAsync(0));
    return view;
  }

  const wait = (ms: number) => act(async () => vi.advanceTimersByTimeAsync(ms));

  beforeEach(async () => {
    actual = await vi.importActual('./lib/backends');
    vi.useFakeTimers();
  });
  afterEach(() => {
    cleanup();
    vi.useRealTimers();
    vi.unstubAllGlobals();
  });

  it.each([
    ['a 502', 502],
    ['a 404', 404],
    ['a 504', 504],
    ['a network error', new TypeError('Failed to fetch')],
  ])('opens the notebook with no click after %s', async (_, first) => {
    answers(first);
    await open();
    const status = screen.getByRole('status', { name: '' });
    expect(status).toHaveTextContent('Couldn’t reach m4mini.');
    expect(status).toHaveTextContent('Io.ipynb opens when it answers.');
    expect(screen.queryByText('Where should kernels run?')).toBeNull();
    expect(new URLSearchParams(window.location.search).get('open')).toBe('work/Io.ipynb');
    await wait(1_000);
    expect(screen.getByTestId('pane')).toHaveTextContent('work/Io.ipynb');
    expect(screen.queryByText('Couldn’t reach m4mini.')).toBeNull();
    expect(mocks.connect).toHaveBeenCalledTimes(2);
  });

  it('backs off between tries, without the connecting screen', async () => {
    answers(502, 502, 502);
    await open();
    await wait(1_000);
    expect(mocks.connect).toHaveBeenCalledTimes(2);
    expect(screen.queryByText('Connecting…')).toBeNull();
    await wait(1_999);
    expect(mocks.connect).toHaveBeenCalledTimes(2);
    await wait(1);
    expect(mocks.connect).toHaveBeenCalledTimes(3);
    await wait(4_000);
    expect(screen.getByTestId('pane')).toBeInTheDocument();
  });

  it('says it is reconnecting when no notebook waits', async () => {
    answers(502);
    await open('/?machine=mini-1&machine_name=m4mini');
    expect(screen.getByText('Reconnecting when it answers.')).toBeInTheDocument();
  });

  it('tries at once on Retry, and leaves one timer', async () => {
    answers(502, 502, 502, 502);
    await open();
    await act(async () => {
      fireEvent.click(screen.getByRole('button', { name: 'Retry' }));
      await vi.advanceTimersByTimeAsync(0);
    });
    expect(mocks.connect).toHaveBeenCalledTimes(2);
    // Two failures: the next try is 2 s on. The first wait's timer is gone.
    await wait(1_999);
    expect(mocks.connect).toHaveBeenCalledTimes(2);
    await wait(1);
    expect(mocks.connect).toHaveBeenCalledTimes(3);
  });

  it('takes no command to open something while it waits', async () => {
    answers(502);
    await open();
    await act(async () => {
      expect(await window.ganymede!.command('open', 'other.ipynb')).toBe(false);
    });
    await wait(1_000);
    expect(screen.getByTestId('pane')).toHaveTextContent('work/Io.ipynb');
  });

  it('opens a waiting console once the machine answers', async () => {
    answers(502);
    await open('/?machine=mini-1&machine_name=m4mini&console=duckdb&dir=work');
    expect(screen.getByText('Reconnecting when it answers.')).toBeInTheDocument();
    await wait(1_000);
    expect(screen.getByTestId('duck-console')).toHaveAttribute('data-folder', 'work');
  });

  it('opens the sheet for a refusal, and doesn’t try again', async () => {
    answers(403);
    await open();
    expect(screen.getByText('Where should kernels run?')).toBeInTheDocument();
    expect(screen.queryByText('Couldn’t reach m4mini.')).toBeNull();
    await wait(60_000);
    expect(mocks.connect).toHaveBeenCalledTimes(1);
  });

  it('stops trying once the page is gone', async () => {
    answers(502, 502);
    const view = await open();
    view.unmount();
    await wait(60_000);
    expect(mocks.connect).toHaveBeenCalledTimes(1);
  });

  /** Holds every try after the first `list` until the test answers it. */
  function holds(...list: number[]) {
    const held: { reject(e: unknown): void }[] = [];
    answers(...list);
    const next = mocks.connect.getMockImplementation()!;
    let tries = 0;
    mocks.connect.mockImplementation(c =>
      ++tries > list.length ? new Promise((_, reject) => held.push({ reject })) : next(c),
    );
    return held;
  }

  it('starts no second try on Retry while one is out', async () => {
    holds(502);
    await open();
    for (let press = 0; press < 2; press++) {
      await act(async () => {
        fireEvent.click(screen.getByRole('button', { name: 'Retry' }));
        await vi.advanceTimersByTimeAsync(0);
      });
    }
    expect(mocks.connect).toHaveBeenCalledTimes(2);
  });

  it('starts no timer for a try that fails after the page is gone', async () => {
    const held = holds(502);
    const view = await open();
    await wait(1_000);
    view.unmount();
    await act(async () => held[0].reject(new actual.NotAnswering('late')));
    await wait(60_000);
    expect(mocks.connect).toHaveBeenCalledTimes(2);
  });

  it('opens the sheet, and no longer waits, when a later try is refused', async () => {
    answers(502, 403);
    await open();
    await wait(1_000);
    expect(screen.getByText('Where should kernels run?')).toBeInTheDocument();
    expect(screen.queryByText('Couldn’t reach m4mini.')).toBeNull();
    await wait(60_000);
    expect(mocks.connect).toHaveBeenCalledTimes(2);
  });

  it('says the machine may not be connected after a minute of 404s, and keeps trying', async () => {
    answers(...Array<number>(30).fill(404));
    await open();
    await wait(30_000);
    expect(screen.getByText('Couldn’t reach m4mini.')).toBeInTheDocument();
    await wait(60_000);
    expect(screen.getByRole('status', { name: '' })).toHaveTextContent(
      'm4mini isn’t connected in Settings, or its connection hasn’t come up.',
    );
    const tries = mocks.connect.mock.calls.length;
    await wait(60_000);
    expect(mocks.connect.mock.calls.length).toBeGreaterThan(tries);
  });

  it('still says it couldn’t reach the machine after more than a minute of 502s', async () => {
    answers(...Array<number>(30).fill(502));
    await open();
    await wait(90_000);
    expect(screen.getByRole('status', { name: '' })).toHaveTextContent('Couldn’t reach m4mini.');
    expect(screen.queryByText(/isn’t connected in Settings/)).toBeNull();
  });

  it('shows no waiting message when the notebook closes after it recovered', async () => {
    answers(502);
    await open();
    await wait(1_000);
    expect(screen.getByTestId('pane')).toBeInTheDocument();
    await act(async () => {
      expect(await window.ganymede!.command('close')).toBe(true);
    });
    expect(screen.queryByTestId('pane')).toBeNull();
    expect(screen.queryByText('Couldn’t reach m4mini.')).toBeNull();
    expect(screen.queryByRole('button', { name: 'Retry' })).toBeNull();
  });

  describe('sidebar moves no page heard (#1232)', () => {
    const app: BackendConfig = { kind: 'ganymede', url: '', token: 't' };
    const appUrl = '/?token=t';
    const relay: unknown[] = [];
    let states: { heardMoves?: string[] }[];
    /** What to note as each state is posted. */
    let onState: (s: { heardMoves?: string[] }) => void;

    beforeEach(() => {
      resetAppliedMovesForTests();
      relay.length = 0;
      states = [];
      onState = () => {};
      vi.stubGlobal('webkit', {
        messageHandlers: {
          state: {
            postMessage: (s: { heardMoves?: string[] }) => {
              states.push(s);
              onState(s);
            },
          },
          kernelRelay: { postMessage: (m: unknown) => relay.push(m) },
        },
      });
      // A server with these files, so none is dropped from Recents as gone.
      mocks.connect.mockReset().mockImplementation(async c => {
        const files = ['a', 'b', 'c', 'd'].map(n => ({
          name: `${n}.ipynb`,
          type: 'notebook' as const,
        }));
        return fakeBackend(fakeServices({ '': files }).services, c);
      });
    });
    afterEach(() => {
      delete window.ganymedeUnheardMoves;
      delete window.ganymedeMoved;
      delete window.ganymedeLocalRoot;
    });

    /** Recents and a conversation for each path on `config`'s server. */
    function keep(config: BackendConfig, ...paths: string[]) {
      const key = recentsKey(config);
      paths.forEach(p => addRecent(key, p));
      return { key, agents: paths.map(p => openAgentStorageKey(config, p, undefined)) };
    }
    const agentAt = (config: BackendConfig, path: string) =>
      mappedAgentStorageKey(config, path, undefined);
    /**
     * Sends the moves as `m1`, `m2`, …, each a ms after the one before: after
     * what is kept, and before the load.
     */
    async function send(...moves: [from: string, to: string | null][]) {
      const now = Date.now();
      window.ganymedeUnheardMoves = moves.map(([from, to], i) => ({
        id: `m${i + 1}`,
        from,
        to,
        at: now + 1 + i,
      }));
      await vi.advanceTimersByTimeAsync(10);
    }
    const heard = () => states.at(-1)?.heardMoves;
    async function fileMoved(move: object) {
      let answer: boolean | undefined;
      await act(async () => {
        answer = await window.ganymede!.command('file-moved', JSON.stringify(move));
      });
      await wait(0);
      return answer;
    }

    it('applies a rename, a folder’s and a trash before anything opens', async () => {
      const { key, agents } = keep(app, 'work/Old.ipynb', 'dir/sub/a.ipynb', 'work/gone.ipynb');
      let atOpen: unknown;
      mocks.onPaneRender = () =>
        (atOpen ??= {
          recents: loadRecents(key),
          renamed: agentAt(app, 'work/New.ipynb'),
          inFolder: agentAt(app, 'moved/sub/a.ipynb'),
          trashed: agentAt(app, 'work/gone.ipynb'),
        });
      await send(['work/Old.ipynb', 'work/New.ipynb'], ['dir', 'moved'], ['work/gone.ipynb', null]);
      await open(`${appUrl}&open=work%2FNew.ipynb`);
      expect(atOpen).toEqual({
        recents: ['moved/sub/a.ipynb', 'work/New.ipynb'],
        renamed: agents[0],
        inFolder: agents[1],
        trashed: undefined,
      });
      // A new notebook at the trashed path starts its own conversation.
      expect(openAgentStorageKey(app, 'work/gone.ipynb', undefined)).not.toBe(agents[2]);
      expect(heard()).toEqual(['m1', 'm2', 'm3']);
      // The app told its ledger when it moved the files.
      expect(relay).not.toContainEqual(expect.objectContaining({ op: 'moved' }));
      expect(relay).not.toContainEqual(expect.objectContaining({ op: 'deleted' }));
    });

    it('applies two moves of one file in order', async () => {
      const { key, agents } = keep(app, 'a.ipynb');
      await send(['a.ipynb', 'b.ipynb'], ['b.ipynb', 'c.ipynb']);
      await open(`${appUrl}&open=c.ipynb`);
      expect(loadRecents(key)).toEqual(['c.ipynb']);
      expect(agentAt(app, 'c.ipynb')).toBe(agents[0]);
      expect(agentAt(app, 'b.ipynb')).toBeUndefined();
    });

    it('puts the launch’s own move among them by its time', async () => {
      const { agents } = keep(app, 'a.ipynb');
      const now = Date.now();
      window.ganymedeUnheardMoves = [
        { id: 'm1', from: 'a.ipynb', to: 'b.ipynb', at: now + 1 },
        { id: 'm2', from: 'c.ipynb', to: 'd.ipynb', at: now + 3 },
      ];
      window.ganymedeMoved = { from: 'b.ipynb', to: 'c.ipynb', at: now + 2 };
      await vi.advanceTimersByTimeAsync(10);
      await open(`${appUrl}&open=c.ipynb`);
      expect(agentAt(app, 'd.ipynb')).toBe(agents[0]);
    });

    it('applies them all before a launch move that has no time', async () => {
      const { agents } = keep(app, 'a.ipynb');
      await send(['a.ipynb', 'b.ipynb']);
      window.ganymedeMoved = { from: 'b.ipynb', to: 'c.ipynb' };
      await open(`${appUrl}&open=c.ipynb`);
      expect(agentAt(app, 'c.ipynb')).toBe(agents[0]);
    });

    it('applies them with no notebook to open', async () => {
      const { key, agents } = keep(app, 'a.ipynb');
      await send(['a.ipynb', 'b.ipynb']);
      await open(appUrl);
      expect(screen.queryByTestId('pane')).toBeNull();
      expect(loadRecents(key)).toEqual(['b.ipynb']);
      expect(agentAt(app, 'b.ipynb')).toBe(agents[0]);
      expect(heard()).toEqual(['m1']);
    });

    const thisMac: BackendConfig = { ...app, token: '', machine: 'this-mac' };
    const thisMacUrl = '/?machine=this-mac&machine_name=Mac&open=work%2FNew.ipynb';

    it('applies them on this Mac’s own server, and says so only once it has', async () => {
      window.ganymedeLocalRoot = '/Users/me';
      const key = recentsKey(thisMac);
      addRecent(key, 'work/Old.ipynb');
      const agent = openAgentStorageKey(thisMac, 'work/Old.ipynb', '/Users/me');
      const whenSaid: string[][] = [];
      onState = s => s.heardMoves && whenSaid.push(loadRecents(key));
      await send(['work/Old.ipynb', 'work/New.ipynb']);
      answers(502);
      await open(thisMacUrl);
      expect(states.every(s => !('heardMoves' in s))).toBe(true);
      await wait(1_000);
      expect(heard()).toEqual(['m1']);
      expect(whenSaid[0]).toEqual(['work/New.ipynb']);
      // Under the name the app's own server gives it.
      expect(mappedAgentStorageKey(app, 'Users/me/work/New.ipynb', undefined)).toBe(agent);
    });

    it.each([
      ['a machine', '/?machine=mini-1&machine_name=m4mini', 'mini-1'],
      // Not verified: the app gives its page no root folder.
      ['a server it has no root of', '/?machine=this-mac&machine_name=Mac', 'this-mac'],
    ])('leaves them on %s', async (_, url, machine) => {
      const config: BackendConfig = { ...app, token: '', machine };
      const { key, agents } = keep(config, 'a.ipynb');
      await send(['a.ipynb', 'b.ipynb']);
      await open(url);
      expect(loadRecents(key)).toEqual(['a.ipynb']);
      expect(agentAt(config, 'a.ipynb')).toBe(agents[0]);
      expect(states.every(s => !('heardMoves' in s))).toBe(true);
    });

    it('leaves them when another server is picked first', async () => {
      // This Mac's own server's paths, which mean other files on the app's.
      window.ganymedeLocalRoot = '/Users/me';
      const { key, agents } = keep(app, 'a.ipynb');
      await send(['a.ipynb', 'b.ipynb']);
      mocks.connect.mockRejectedValueOnce(new Error('The server answered 500.'));
      await open('/?machine=this-mac&machine_name=Mac');
      fireEvent.click(screen.getByRole('button', { name: 'Connect' }));
      await wait(0);
      expect(mocks.connect).toHaveBeenCalledTimes(2);
      expect(isAppServer(mocks.connect.mock.lastCall![0])).toBe(true);
      expect(loadRecents(key)).toEqual(['a.ipynb']);
      expect(agentAt(app, 'a.ipynb')).toBe(agents[0]);
      expect(states.every(s => !('heardMoves' in s))).toBe(true);
    });

    it('leaves a draft and position saved after a trash, and removes older ones', async () => {
      const scope = recentsKey(app);
      const store = createMemoryLocalRecoveryStore();
      setLocalRecoveryStoreForTests(store);
      const place = { cell: 'c1', offset: 4, cells: 3 };
      const keepAt = async (path: string) => {
        await store.save({
          scope,
          path,
          content: { nbformat: 4, nbformat_minor: 5, metadata: {}, cells: [] },
          reason: 'unsaved_edits',
        });
        savePosition(scope, path, place);
      };
      try {
        await keepAt('old.ipynb');
        await vi.advanceTimersByTimeAsync(10);
        window.ganymedeUnheardMoves = [
          { id: 'm1', from: 'old.ipynb', to: null, at: Date.now() },
          { id: 'm2', from: 'new.ipynb', to: null, at: Date.now() },
        ];
        // A new notebook at a trashed path, used before the page loads.
        await vi.advanceTimersByTimeAsync(10);
        await keepAt('new.ipynb');
        await open(appUrl);
        expect(await store.get(scope, 'old.ipynb')).toBeUndefined();
        expect(readPosition(scope, 'old.ipynb')).toBeUndefined();
        expect(await store.get(scope, 'new.ipynb')).toBeDefined();
        expect(readPosition(scope, 'new.ipynb')).toEqual(place);
      } finally {
        resetLocalRecoveryStoreForTests();
        forgetPositions();
      }
    });

    /** A draft, position, conversation, Recents entry and notice opt-in for `path`. */
    async function keepAll(path: string) {
      const scope = recentsKey(app);
      await getLocalRecoveryStore().save({
        scope,
        path,
        content: { nbformat: 4, nbformat_minor: 5, metadata: { kept: path }, cells: [] },
        reason: 'unsaved_edits',
      });
      savePosition(scope, path, { cell: path, offset: 4, cells: 3 });
      addRecent(scope, path);
      setNotifyFinishedEnabled(scope, path, true);
      return openAgentStorageKey(app, path, undefined);
    }
    async function keptAt(path: string) {
      const scope = recentsKey(app);
      return {
        draft: (await getLocalRecoveryStore().get(scope, path))?.content.metadata.kept,
        position: readPosition(scope, path)?.cell,
        agent: agentAt(app, path),
        recent: loadRecents(scope).includes(path),
        notify: notifyFinishedEnabled(scope, path),
      };
    }
    /** What `keepAll(was)` made, with its conversation's key. */
    const all = (was: string, agent: string) => ({
      draft: was,
      position: was,
      agent,
      recent: true,
      notify: true,
    });

    describe('what is kept by path', () => {
      beforeEach(() => setLocalRecoveryStoreForTests(createMemoryLocalRecoveryStore()));
      afterEach(() => {
        resetLocalRecoveryStoreForTests();
        resetNotifySettingsForTests();
        forgetPositions();
      });

      it('is moved by the first page alone: a later one leaves what came since', async () => {
        const first = await keepAll('a.ipynb');
        await send(['a.ipynb', 'b.ipynb']);
        (await open(appUrl)).unmount();
        const since = await keepAll('a.ipynb');
        states = [];
        await open(appUrl);
        expect(await keptAt('a.ipynb')).toEqual(all('a.ipynb', since));
        expect(await keptAt('b.ipynb')).toEqual(all('a.ipynb', first));
        // It confirms them all the same: the first may have gone before it did.
        expect(heard()).toEqual(['m1']);
      });

      it('survives a second load of a trash and a move onto the trashed path', async () => {
        const agent = await keepAll('a.ipynb');
        await vi.advanceTimersByTimeAsync(10);
        // `d` is one of the server's files, so Recents keep it.
        await send(['d.ipynb', null], ['a.ipynb', 'd.ipynb']);
        (await open(appUrl)).unmount();
        expect(await keptAt('d.ipynb')).toEqual(all('a.ipynb', agent));
        await open(appUrl);
        expect(await keptAt('d.ipynb')).toEqual(all('a.ipynb', agent));
      });

      it('is not moved by a second connection, even what is older than the move', async () => {
        window.ganymedeUnheardMoves = [
          { id: 'm1', from: 'a.ipynb', to: 'b.ipynb', at: Date.now() + 60_000 },
        ];
        (await open(appUrl)).unmount();
        const agent = await keepAll('a.ipynb');
        await open(appUrl);
        expect(await keptAt('a.ipynb')).toEqual(all('a.ipynb', agent));
        expect(await keptAt('b.ipynb')).toMatchObject({ draft: undefined, recent: false });
      });

      it('follows a `file-moved` another page applied: this one saved a draft since', async () => {
        await open(`${appUrl}&open=a.ipynb`);
        const at = Date.now();
        await vi.advanceTimersByTimeAsync(10);
        // Another page's mark: only the storage they share has it.
        localStorage.setItem('ganymede-ui:applied-moves', '["m1"]');
        await getLocalRecoveryStore().save({
          scope: recentsKey(app),
          path: 'a.ipynb',
          content: { nbformat: 4, nbformat_minor: 5, metadata: { kept: 'late' }, cells: [] },
          reason: 'unsaved_edits',
        });
        expect(await fileMoved({ from: 'a.ipynb', to: 'b.ipynb', at, id: 'm1' })).toBe(true);
        expect(screen.getByTestId('pane')).toHaveTextContent('b.ipynb');
        expect(await keptAt('b.ipynb')).toMatchObject({ draft: 'late' });
        expect(heard()).toEqual(['m1']);
      });
    });

    it('applies a move once when its command, still queued, follows the list (#1232)', async () => {
      const { key, agents } = keep(app, 'a.ipynb');
      await send(['d.ipynb', null], ['a.ipynb', 'd.ipynb']);
      const moves = window.ganymedeUnheardMoves as object[];
      await open(appUrl);
      for (const move of moves) expect(await fileMoved(move)).toBe(true);
      expect(agentAt(app, 'd.ipynb')).toBe(agents[0]);
      expect(loadRecents(key)).toContain('d.ipynb');
      expect(heard()).toEqual(['m1', 'm2']);
    });

    it('moves the console a new tab shows when its folder’s rename is still queued', async () => {
      await send(['work', 'play']);
      const moves = window.ganymedeUnheardMoves as object[];
      await open(`${appUrl}&console=duckdb&dir=work`);
      const folders = () => loadConsoles(recentsKey(app)).map(c => c.folder);
      expect(folders()).toEqual(['work']);
      await fileMoved(moves[0]!);
      expect(folders()).toEqual(['play']);
    });

    it('moves the open path when the rename of its notebook is still queued', async () => {
      await send(['a.ipynb', 'b.ipynb']);
      const moves = window.ganymedeUnheardMoves as object[];
      await open(`${appUrl}&open=a.ipynb`);
      await fileMoved(moves[0]!);
      expect(screen.getByTestId('pane')).toHaveTextContent('b.ipynb');
    });

    it('leaves a conversation opened again after a trash', async () => {
      const { agents } = keep(app, 'a.ipynb');
      await send(['a.ipynb', null]);
      openAgentStorageKey(app, 'a.ipynb', undefined);
      await open(appUrl);
      expect(agentAt(app, 'a.ipynb')).toBe(agents[0]);
    });

    it('deletes a trashed notebook’s conversation opened before the page heard', async () => {
      keep(app, 'a.ipynb');
      await vi.advanceTimersByTimeAsync(10);
      await open(appUrl);
      const at = Date.now();
      await vi.advanceTimersByTimeAsync(10);
      openAgentStorageKey(app, 'a.ipynb', undefined);
      expect(await fileMoved({ from: 'a.ipynb', to: null, at, id: 'live' })).toBe(true);
      expect(agentAt(app, 'a.ipynb')).toBeUndefined();
    });

    it('leaves the sidebar’s moves to its own server’s pages', async () => {
      const { agents } = keep(app, 'a.ipynb');
      await send(['a.ipynb', 'b.ipynb']);
      // A window of this Mac's server, showing the app's own.
      vi.stubGlobal('ganymedeLocalRoot', '/Users/me');
      await open(appUrl);
      const at = Date.now();
      expect(await fileMoved({ from: 'a.ipynb', to: 'c.ipynb', at, id: 'live' })).toBe(false);
      expect(agentAt(app, 'a.ipynb')).toBe(agents[0]);
      expect(states.every(s => !('heardMoves' in s))).toBe(true);
    });

    it('takes a `file-moved` with an id before the connection, and applies it in order', async () => {
      const { agents } = keep(app, 'a.ipynb');
      await send(['a.ipynb', 'b.ipynb']);
      let connected = () => {};
      mocks.connect.mockReset().mockImplementation(
        c =>
          new Promise(resolve => {
            connected = () => resolve(fakeBackend(fakeServices({ '': [] }).services, c));
          }),
      );
      await open(appUrl);
      const move = { from: 'b.ipynb', to: 'c.ipynb', at: Date.now() };
      // One without an id is not kept.
      expect(await fileMoved(move)).toBe(false);
      expect(await fileMoved({ ...move, id: 'live' })).toBe(false);
      expect(states.every(s => !('heardMoves' in s))).toBe(true);
      await act(async () => connected());
      await wait(0);
      expect(agentAt(app, 'c.ipynb')).toBe(agents[0]);
      expect(heard()).toEqual(['m1', 'live']);
    });

    it('confirms a `file-moved` with an id once connected, and none without', async () => {
      const { agents } = keep(app, 'a.ipynb');
      await vi.advanceTimersByTimeAsync(10);
      await open(appUrl);
      const at = Date.now();
      expect(await fileMoved({ from: 'a.ipynb', to: 'b.ipynb', at })).toBe(true);
      expect(states.every(s => !('heardMoves' in s))).toBe(true);
      expect(await fileMoved({ from: 'b.ipynb', to: 'c.ipynb', at, id: 'live' })).toBe(true);
      expect(agentAt(app, 'c.ipynb')).toBe(agents[0]);
      expect(heard()).toEqual(['live']);
    });
  });

  describe('a notebook that moved while the app was closed', () => {
    afterEach(() => delete window.ganymedeMoved);

    /** What is kept for `work/Old.ipynb` on `config`'s server. */
    function keep(config: BackendConfig) {
      const key = recentsKey(config);
      addRecent(key, 'work/Old.ipynb');
      return { key, agent: openAgentStorageKey(config, 'work/Old.ipynb', undefined) };
    }
    const app: BackendConfig = { kind: 'ganymede', url: '', token: 't' };
    const plain = '/?token=t&open=work%2FIo.ipynb';
    const relay: unknown[] = [];

    beforeEach(() => {
      relay.length = 0;
      vi.stubGlobal('webkit', {
        messageHandlers: {
          state: { postMessage: () => {} },
          kernelRelay: { postMessage: (m: unknown) => relay.push(m) },
        },
      });
      answers();
    });

    it('takes what is kept along before it opens', async () => {
      const { key, agent } = keep(app);
      let atOpen: string[] | undefined;
      mocks.onPaneRender = () => (atOpen ??= loadRecents(key));
      window.ganymedeMoved = { from: '/work/Old.ipynb', to: '/work/Io.ipynb' };
      await open(plain);
      expect(screen.getByTestId('pane')).toHaveTextContent('work/Io.ipynb');
      expect(atOpen).toEqual(['work/Io.ipynb']);
      expect(mappedAgentStorageKey(app, 'work/Io.ipynb', undefined)).toBe(agent);
      expect(relay).toContainEqual({ op: 'moved', from: 'work/Old.ipynb', to: 'work/Io.ipynb' });
    });

    it.each([
      ['the URL names it', `${plain}&moved_from=work%2FOld.ipynb`, undefined],
      ['another notebook opens', plain, { from: '/work/Old.ipynb', to: '/work/Other.ipynb' }],
    ])('moves nothing when %s', async (_, search, moved) => {
      const { key, agent } = keep(app);
      // The server has both, so neither recent is dropped as gone.
      const tree = {
        work: ['Old.ipynb', 'Io.ipynb'].map(name => ({ name, type: 'notebook' as const })),
      };
      mocks.connect.mockImplementation(async c => fakeBackend(fakeServices(tree).services, c));
      window.ganymedeMoved = moved;
      await open(search);
      expect(screen.getByTestId('pane')).toHaveTextContent('work/Io.ipynb');
      expect(loadRecents(key)).toContain('work/Old.ipynb');
      expect(mappedAgentStorageKey(app, 'work/Old.ipynb', undefined)).toBe(agent);
      expect(relay).not.toContainEqual(expect.objectContaining({ op: 'moved' }));
    });

    it('takes the agent’s conversation along on another server of this Mac (#1226)', async () => {
      window.ganymedeLocalRoot = '/Users/me';
      try {
        const thisMac: BackendConfig = { ...app, token: '', machine: 'this-mac' };
        const agent = openAgentStorageKey(thisMac, 'work/Old.ipynb', '/Users/me');
        window.ganymedeMoved = { from: '/work/Old.ipynb', to: '/work/Io.ipynb' };
        await open('/?machine=this-mac&machine_name=Mac&open=work%2FIo.ipynb');
        // Under the name the app's own server gives it.
        expect(mappedAgentStorageKey(app, 'Users/me/work/Io.ipynb', undefined)).toBe(agent);
        expect(mappedAgentStorageKey(app, 'Users/me/work/Old.ipynb', undefined)).toBeUndefined();
      } finally {
        delete window.ganymedeLocalRoot;
      }
    });

    it('waits for the machine with the move', async () => {
      const machine: BackendConfig = { kind: 'ganymede', url: '', token: '', machine: 'mini-1' };
      const { key, agent } = keep(machine);
      answers(502);
      // Restored after that conversation came to the path, so it moves (#1232).
      window.ganymedeMoved = { from: '/work/Old.ipynb', to: '/work/Io.ipynb', at: Date.now() + 1 };
      await open();
      expect(loadRecents(key)).toEqual(['work/Old.ipynb']);
      await wait(1_000);
      expect(loadRecents(key)).toEqual(['work/Io.ipynb']);
      expect(mappedAgentStorageKey(machine, 'work/Io.ipynb', undefined)).toBe(agent);
    });

    it('leaves a conversation begun at the old path since the restore (#1232)', async () => {
      const machine: BackendConfig = { kind: 'ganymede', url: '', token: '', machine: 'mini-1' };
      answers(502);
      window.ganymedeMoved = { from: '/work/Old.ipynb', to: '/work/Io.ipynb', at: Date.now() };
      await open();
      // A new notebook at the old path, its agent opened while the page waits.
      await wait(10);
      const { key, agent } = keep(machine);
      await wait(1_000);
      expect(loadRecents(key)).toEqual(['work/Io.ipynb']);
      expect(mappedAgentStorageKey(machine, 'work/Old.ipynb', undefined)).toBe(agent);
      expect(mappedAgentStorageKey(machine, 'work/Io.ipynb', undefined)).toBeUndefined();
    });

    it.each([
      ['leaves a draft and position saved at the old path since the restore', false],
      ['takes along a draft and position saved before the restore', true],
    ])('%s (#1232)', async (_, before) => {
      const machine: BackendConfig = { kind: 'ganymede', url: '', token: '', machine: 'mini-1' };
      const scope = recentsKey(machine);
      const store = createMemoryLocalRecoveryStore();
      setLocalRecoveryStoreForTests(store);
      const place = { cell: 'c1', offset: 4, cells: 3 };
      const keepThem = async () => {
        await store.save({
          scope,
          path: 'work/Old.ipynb',
          content: { nbformat: 4, nbformat_minor: 5, metadata: {}, cells: [] },
          reason: 'unsaved_edits',
        });
        savePosition(scope, 'work/Old.ipynb', place);
      };
      try {
        answers(502);
        if (before) await keepThem();
        await vi.advanceTimersByTimeAsync(10);
        window.ganymedeMoved = { from: '/work/Old.ipynb', to: '/work/Io.ipynb', at: Date.now() };
        await open();
        // A new notebook at the old path, used while the page waits.
        await wait(10);
        if (!before) await keepThem();
        await wait(1_000);
        expect(screen.getByTestId('pane')).toHaveTextContent('work/Io.ipynb');
        const [there, gone] = before ? ['Io', 'Old'] : ['Old', 'Io'];
        expect(await store.get(scope, `work/${there}.ipynb`)).toBeDefined();
        expect(await store.get(scope, `work/${gone}.ipynb`)).toBeUndefined();
        expect(readPosition(scope, `work/${there}.ipynb`)).toEqual(place);
        expect(readPosition(scope, `work/${gone}.ipynb`)).toBeUndefined();
      } finally {
        resetLocalRecoveryStoreForTests();
        forgetPositions();
      }
    });
  });

  it('leaves a server that isn’t a machine as before', async () => {
    mocks.signedInHere.mockResolvedValue(true);
    answers(502);
    await open('/?open=work%2FIo.ipynb');
    expect(screen.getByText('The server answered 502.')).toBeInTheDocument();
    await wait(60_000);
    expect(mocks.connect).toHaveBeenCalledTimes(1);
  });
});
