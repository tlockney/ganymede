import type { Session } from '@jupyterlab/services';
import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  agentApprovalArg,
  agentEditArg,
  agentModeArg,
  appCommands,
  canOpenFiles,
  canOpenTabs,
  exposeHooks,
  isNativeApp,
  nativeChrome,
  openFile,
  openTab,
  postAgent,
  postDocument,
  fileMove,
  pageSearch,
  pageVariables,
  requestAppCommands,
  PAGE_COMMANDS,
  postState,
  referenceSnippet,
  runningSessions,
  postAppCommandKeys,
  postPageCommandKeys,
  runAppCommand,
  searchRequest,
  showAppSettings,
  showNativeInspector,
  variableFocusPath,
  variablePageRequest,
  variablePath,
  variableQueryUpdate,
} from './native';
import { nodeAt, type VariableNode, type VariablesState } from './useVariables';
import { EVAL_PATH_ROOT, PIN_PATH_PREFIX } from './variables';

afterEach(() => vi.unstubAllGlobals());

describe('native', () => {
  it('posts to the app’s document handler, and does nothing in a browser', () => {
    postDocument({ path: 'a.ipynb', dirty: false });
    const postMessage = vi.fn();
    vi.stubGlobal('webkit', { messageHandlers: { document: { postMessage } } });
    postDocument({ path: 'moons/Io.ipynb', dirty: true });
    expect(postMessage).toHaveBeenCalledWith({ path: 'moons/Io.ipynb', dirty: true });
  });

  it('asks the app for its Settings at a tab, and says when there is no app (#332)', () => {
    expect(showAppSettings('agent')).toBe(false);
    const postMessage = vi.fn();
    vi.stubGlobal('webkit', { messageHandlers: { settings: { postMessage } } });
    expect(showAppSettings('kernels')).toBe(true);
    expect(postMessage).toHaveBeenCalledWith('kernels');
  });

  it('asks the app to toggle its native inspector, and returns false in a browser (#123, #249, #276)', () => {
    expect(showNativeInspector('variables')).toBe(false);
    expect(showNativeInspector('agent')).toBe(false);
    const postMessage = vi.fn();
    vi.stubGlobal('webkit', { messageHandlers: { inspector: { postMessage } } });
    expect(showNativeInspector('variables')).toBe(true);
    expect(showNativeInspector('agent')).toBe(true);
    expect(postMessage).toHaveBeenCalledTimes(2);
    expect(postMessage).toHaveBeenNthCalledWith(1, 'variables');
    expect(postMessage).toHaveBeenNthCalledWith(2, 'agent');
  });

  it('opens files in the app’s editor only when the app has one', () => {
    expect(canOpenFiles()).toBe(false);
    openFile('notes.txt');
    const postMessage = vi.fn();
    vi.stubGlobal('webkit', { messageHandlers: { openFile: { postMessage } } });
    expect(canOpenFiles()).toBe(true);
    openFile('moons/Io.md');
    expect(postMessage).toHaveBeenCalledWith({ path: 'moons/Io.md' });
  });

  it('opens tabs only when the app has an openTab handler (#729)', () => {
    expect(canOpenTabs()).toBe(false);
    expect(() => openTab({ path: 'a.ipynb' })).not.toThrow();
    // The iPad app has an editor but no tabs.
    vi.stubGlobal('webkit', { messageHandlers: { openFile: { postMessage: vi.fn() } } });
    expect(canOpenTabs()).toBe(false);
    const postMessage = vi.fn();
    vi.stubGlobal('webkit', { messageHandlers: { openTab: { postMessage } } });
    expect(canOpenTabs()).toBe(true);
    openTab({ path: 'moons/Io.ipynb' });
    openTab({ console: 'duckdb', folder: 'moons' });
    expect(postMessage).toHaveBeenNthCalledWith(1, { path: 'moons/Io.ipynb' });
    expect(postMessage).toHaveBeenNthCalledWith(2, { console: 'duckdb', folder: 'moons' });
  });

  it('exposes the hooks until they are taken back', async () => {
    const save = vi.fn(async () => true);
    const remove = exposeHooks({ save, command: async () => false, call: async () => null });
    expect(await window.ganymede!.save()).toBe(true);
    remove();
    expect(window.ganymede).toBeUndefined();
  });

  it('posts the page state to the app’s state handler', () => {
    const state = {
      path: 'Io.ipynb',
      title: 'Io moons',
      dirty: true,
      status: 'idle',
      kernel: 'cdp',
      kernelDisplayName: 'TypeScript',
      kernelLanguage: 'typescript',
      kernelVersionLine: 'cdp-kernel 0.14.0 · node 24.11.0',
      kernelMissing: false,
      locked: false,
      readOnly: false,
      trusted: true,
      hostGrants: true,
      publish: true,
      runParams: true,
      accessWanted: [],
      cellType: 'code',
      activeCell: 2,
      cellCount: 14,
      notebookOpen: true,
      ranCellCount: 12,
      journal: false,
      isJournal: false,
      liveMarkdown: false,
      kernels: [{ name: 'cdp', displayName: 'TypeScript', device: false }],
      kernelsRemote: null,
      backend: { label: 'Ganymede', detail: 'local server' },
      running: [
        {
          id: 's1',
          path: 'Io.ipynb',
          kernel: 'TypeScript',
          state: 'idle',
          kernelId: 'k1',
          memory: null,
        },
      ],
      recents: ['Io.ipynb'],
      console: null,
      consoles: [],
      search: null,
      outline: [{ level: 1, text: 'Io', cell: 0, ran: true }],
      notebookFind: null,
      variables: null,
    };
    postState(state);
    const postMessage = vi.fn();
    vi.stubGlobal('webkit', { messageHandlers: { state: { postMessage } } });
    postState(state);
    expect(postMessage).toHaveBeenCalledWith(state);

    const withDocStates = {
      ...state,
      saving: true,
      offlineEdits: false,
      saveUnconfirmed: true,
    };
    postState(withDocStates);
    expect(postMessage).toHaveBeenLastCalledWith(withDocStates);
  });

  it('runs find-in-notebook with a query, and clears it with none (#879)', () => {
    expect(PAGE_COMMANDS['find-in-notebook']).toBe('arg');
    expect(PAGE_COMMANDS['window-active']).toBe('arg');
    expect(PAGE_COMMANDS['on-screen-keyboard']).toBe('arg');
    expect(PAGE_COMMANDS['review-recovery']).toBe('');
  });

  it('takes the app’s commands as an argument, and the toggles without one (#1166)', () => {
    expect(PAGE_COMMANDS['app-commands']).toBe('arg');
    expect(PAGE_COMMANDS['toggle-sidebar']).toBe('');
    expect(PAGE_COMMANDS['toggle-inspector']).toBe('');
  });

  it('reads the app’s commands, dropping the malformed ones (#1166)', () => {
    expect(appCommands(undefined)).toBeNull();
    expect(appCommands('')).toBeNull();
    expect(appCommands('{')).toBeNull();
    expect(appCommands('{"id":"toggle-sidebar"}')).toBeNull();
    expect(appCommands('[]')).toEqual([]);
    const command = {
      id: 'toggle-sidebar',
      label: 'Hide Sidebar',
      group: 'View',
      keys: '⌃⌘S',
      enabled: true,
    };
    // An app that sends no key fields can't take keys (#1169).
    const plain = { ...command, keystroke: '', rebindable: false };
    expect(appCommands(JSON.stringify([command]))).toEqual([plain]);
    expect(
      appCommands(
        JSON.stringify([
          command,
          { ...command, id: 7 },
          { ...command, label: '' },
          { ...command, group: undefined },
          { ...command, keys: 7 },
          { ...command, enabled: 'yes' },
          { ...command, enabled: undefined },
          null,
          'toggle-inspector',
        ]),
      ),
    ).toEqual([plain]);
    const keyed = { ...command, keystroke: 'Accel Ctrl S', rebindable: true };
    expect(appCommands(JSON.stringify([keyed]))).toEqual([keyed]);
  });

  it('tells the app the keys of its commands (#1169)', () => {
    const keys = { 'toggle-zen': 'Accel Shift K', 'toggle-toolbar': null, 'menu:close-tab': '' };
    expect(postAppCommandKeys(keys)).toBe(false);
    const postMessage = vi.fn();
    vi.stubGlobal('webkit', { messageHandlers: { appCommand: { postMessage } } });
    expect(postAppCommandKeys(keys)).toBe(true);
    expect(postMessage).toHaveBeenCalledWith({ id: 'app-command-keys', keys });
  });

  it('tells the app the keys of the page’s commands its controls run (#1684)', () => {
    const keys = { 'run-and-advance': '⇧↩', 'palette:trust': '' };
    expect(postPageCommandKeys(keys)).toBe(false);
    const postMessage = vi.fn();
    vi.stubGlobal('webkit', { messageHandlers: { appCommand: { postMessage } } });
    expect(postPageCommandKeys(keys)).toBe(true);
    expect(postMessage).toHaveBeenCalledWith({ id: 'page-command-keys', keys });
  });

  it('runs an app command through the appCommand handler, and says when there is none (#1166)', () => {
    expect(runAppCommand('toggle-sidebar')).toBe(false);
    const postMessage = vi.fn();
    vi.stubGlobal('webkit', { messageHandlers: { appCommand: { postMessage } } });
    expect(runAppCommand('toggle-inspector')).toBe(true);
    expect(postMessage).toHaveBeenCalledWith({ id: 'toggle-inspector' });
  });

  it('asks the app for a fresh command list through the appCommand handler (#1167)', () => {
    expect(requestAppCommands()).toBe(false);
    const postMessage = vi.fn();
    vi.stubGlobal('webkit', { messageHandlers: { appCommand: { postMessage } } });
    expect(requestAppCommands()).toBe(true);
    expect(postMessage).toHaveBeenCalledWith({ id: 'app-commands' });
  });

  it('lists running sessions by display name, with the kernel’s state', () => {
    const specs = {
      default: 'cdp',
      kernelspecs: {
        cdp: { name: 'cdp', display_name: 'TypeScript', language: 'ts', argv: [], resources: {} },
      },
    };
    const sessions = [
      {
        id: 's1',
        path: 'Io.ipynb',
        name: '',
        type: 'notebook',
        kernel: { id: 'k1', name: 'cdp', execution_state: 'busy' },
      },
      {
        id: 's2',
        path: 'moons/Europa.ipynb',
        name: '',
        type: 'notebook',
        kernel: { id: 'k2', name: 'gone' },
      },
      { id: 's3', path: 'Ganymede.ipynb', name: '', type: 'notebook', kernel: null },
    ] as unknown as Session.IModel[];
    expect(runningSessions(sessions, specs)).toEqual([
      {
        id: 's1',
        path: 'Io.ipynb',
        kernel: 'TypeScript',
        state: 'busy',
        kernelId: 'k1',
        memory: null,
      },
      {
        id: 's2',
        path: 'moons/Europa.ipynb',
        kernel: 'gone',
        state: null,
        kernelId: 'k2',
        memory: null,
      },
      { id: 's3', path: 'Ganymede.ipynb', kernel: null, state: null, kernelId: null, memory: null },
    ]);
    // With the memory the server reported (#241): a kernel without a value has none.
    expect(runningSessions(sessions, specs, new Map([['k1', 2048]])).map(s => s.memory)).toEqual([
      2048,
      null,
      null,
    ]);
  });

  it('reads chrome=native from the URL', () => {
    expect(nativeChrome('?chrome=native&open=a.ipynb')).toBe(true);
    expect(nativeChrome('?chrome=web')).toBe(false);
    expect(nativeChrome('')).toBe(false);
  });

  it('detects the native Apple apps via chrome=native or registered app handlers (#826)', () => {
    expect(isNativeApp('')).toBe(false);
    expect(isNativeApp('?chrome=native')).toBe(true);
    expect(isNativeApp('?machine=mini-1&chrome=native')).toBe(true);

    // Non-Ganymede WKWebView handlers (e.g. third-party iOS browsers) do not count.
    vi.stubGlobal('webkit', { messageHandlers: { crWeb: { postMessage: vi.fn() } } });
    expect(isNativeApp('')).toBe(false);

    for (const name of [
      'state',
      'document',
      'settings',
      'inspector',
      'openFile',
      'openTab',
      'agent',
      'agentKeys',
      'kernelRelay',
      'deviceRemote',
    ]) {
      vi.stubGlobal('webkit', { messageHandlers: { [name]: { postMessage: vi.fn() } } });
      expect(isNativeApp(''), name).toBe(true);
    }
  });

  it('reads the app’s search requests (#240)', () => {
    expect(searchRequest(JSON.stringify({ query: 'io', dir: '/moons/', contents: true }))).toEqual({
      query: 'io',
      dir: 'moons',
      contents: true,
    });
    expect(searchRequest(JSON.stringify({ query: '' }))).toEqual({
      query: '',
      dir: '',
      contents: false,
    });
    expect(searchRequest('io')).toBeNull();
    expect(searchRequest(JSON.stringify({ dir: 'x' }))).toBeNull();
    expect(searchRequest(undefined)).toBeNull();
  });

  it('turns search results into page state (#240)', () => {
    const item = { path: 'moons/Io.ipynb', name: 'Io.ipynb', type: 'notebook' };
    expect(
      pageSearch('  ', { matches: [{ item }], searching: false, truncated: false }),
    ).toBeNull();
    expect(
      pageSearch('io', {
        matches: [{ item }, { item, snippet: 'io = 1' }],
        searching: true,
        truncated: true,
      }),
    ).toEqual({
      query: 'io',
      matches: [
        { ...item, snippet: null },
        { ...item, snippet: 'io = 1' },
      ],
      searching: true,
      truncated: true,
      error: null,
      opensFiles: false,
    });
    expect(
      pageSearch('io', { matches: [], searching: false, truncated: false }, true)?.opensFiles,
    ).toBe(true);
  });

  it('reads the files the app moved or deleted itself (#240)', () => {
    expect(fileMove(JSON.stringify({ from: 'Io.ipynb', to: 'moons/Io.ipynb' }))).toEqual({
      from: 'Io.ipynb',
      to: 'moons/Io.ipynb',
    });
    expect(fileMove(JSON.stringify({ from: 'moons', to: null }))).toEqual({
      from: 'moons',
      to: null,
    });
    expect(fileMove(JSON.stringify({ from: 'a', to: 'b', at: 5 }))).toEqual({
      from: 'a',
      to: 'b',
      at: 5,
    });
    expect(fileMove(JSON.stringify({ from: 'a', to: 'b', at: 'x' }))).toEqual({
      from: 'a',
      to: 'b',
    });
    expect(fileMove(JSON.stringify({ from: 'a', to: null, id: 'm1' }))).toEqual({
      from: 'a',
      to: null,
      id: 'm1',
    });
    expect(fileMove(JSON.stringify({ from: 'a', to: null, id: '' }))).toEqual({
      from: 'a',
      to: null,
    });
    expect(fileMove(JSON.stringify({ from: '', to: null }))).toBeNull();
    expect(fileMove(JSON.stringify({ from: 'a' }))).toBeNull();
    expect(fileMove(JSON.stringify({ from: 'a', to: '' }))).toBeNull();
    expect(fileMove('a')).toBeNull();
    expect(fileMove(undefined)).toBeNull();
  });

  it('flattens the variables for the app’s inspector, expanded rows under their parents', () => {
    const variables: VariableNode[] = [
      {
        name: 'a',
        value: '{…}',
        type: 'object',
        variablesReference: 4,
        path: ['a'],
        children: [
          { name: 'x', value: '1', type: 'number', variablesReference: 0, path: ['a', 'x'] },
        ],
      },
      { name: 'b', value: '[…]', type: 'Array', variablesReference: 5, path: ['b'] },
      { name: 'c', value: '2', type: 'number', variablesReference: 0, path: ['c'] },
    ];
    const caps = { paging: false, filter: false, sort: false, pureEvaluate: false };
    const open = new Set(['a']);
    const shown = pageVariables(
      { kind: 'ready', variables, capabilities: caps, focusPath: [] },
      n => open.has(n.path.join('.')),
    );
    expect(shown.state).toBe('ready');
    expect(shown.message).toBeNull();
    expect(shown.rows.map(r => [r.path.join('.'), r.depth, r.expandable, r.expanded])).toEqual([
      ['a', 0, true, true],
      ['a.x', 1, false, false],
      ['b', 0, true, false],
      ['c', 0, false, false],
    ]);
    // Collapsed, its members stay hidden even when they were read.
    open.clear();
    expect(
      pageVariables({ kind: 'ready', variables, capabilities: caps, focusPath: [] }, () => false)
        .rows,
    ).toHaveLength(3);
    expect(pageVariables({ kind: 'error', message: 'gone' }, () => false)).toEqual({
      state: 'error',
      message: 'gone',
      rows: [],
    });
    expect(pageVariables({ kind: 'no-kernel' }, () => false).rows).toEqual([]);
    expect(nodeAt(variables, ['a', 'x'])?.value).toBe('1');
    expect(nodeAt(variables, ['a', 'y'])).toBeUndefined();
    expect(nodeAt(variables, ['z'])).toBeUndefined();
  });

  it('reads a variable’s path from the toggle-variable command', () => {
    expect(variablePath(JSON.stringify(['a', 'x']))).toEqual(['a', 'x']);
    expect(variablePath('[]')).toBeNull();
    expect(variablePath('[1]')).toBeNull();
    expect(variablePath('"a"')).toBeNull();
    expect(variablePath('a')).toBeNull();
    expect(variablePath(undefined)).toBeNull();
  });

  it('parses agent-approve and agent-edit arguments and posts to the agent handler (#123)', () => {
    expect(agentApprovalArg(JSON.stringify({ id: 'a1', decision: 'allow_once' }))).toEqual({
      id: 'a1',
      decision: 'allow_once',
    });
    expect(agentApprovalArg(JSON.stringify({ id: 'a2', decision: 'allow_session' }))).toEqual({
      id: 'a2',
      decision: 'allow_session',
    });
    expect(agentApprovalArg(JSON.stringify({ id: 'a3', decision: 'deny' }))).toEqual({
      id: 'a3',
      decision: 'deny',
    });
    expect(agentApprovalArg(JSON.stringify({ id: '', decision: 'deny' }))).toBeNull();
    expect(agentApprovalArg(JSON.stringify({ id: 'a1', decision: 'maybe' }))).toBeNull();
    expect(agentApprovalArg('not-json')).toBeNull();
    expect(agentApprovalArg(undefined)).toBeNull();

    expect(agentEditArg(JSON.stringify({ id: 'e1', decision: 'accept' }))).toEqual({
      id: 'e1',
      decision: 'accept',
    });
    expect(agentEditArg(JSON.stringify({ id: 'e2', decision: 'reject' }))).toEqual({
      id: 'e2',
      decision: 'reject',
    });
    expect(agentEditArg(JSON.stringify({ id: 'e1', decision: 'ignore' }))).toBeNull();
    expect(agentEditArg(undefined)).toBeNull();

    expect(agentModeArg('ask')).toBe('ask');
    expect(agentModeArg('notebook')).toBe('notebook');
    expect(agentModeArg('full')).toBe('full');
    expect(agentModeArg('yolo')).toBeNull();
    expect(agentModeArg(undefined)).toBeNull();

    const postMessage = vi.fn();
    vi.stubGlobal('webkit', { messageHandlers: { agent: { postMessage } } });
    const snapshot = {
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
    };
    postAgent(snapshot);
    expect(postMessage).toHaveBeenCalledWith(snapshot);
  });

  it('emits inline pager rows and Focus drill-in metadata in pageVariables', () => {
    const variables: VariableNode[] = [
      {
        name: 'flights',
        value: 'Map(120)',
        type: 'Map',
        variablesReference: 10,
        indexedVariables: 120,
        collectionKind: 'map',
        path: ['flights'],
        loading: true,
        page: { start: 0, count: 50, total: 120, pageSize: 50 },
        children: [
          {
            name: '"JFK"',
            value: '12',
            type: 'number',
            variablesReference: 0,
            entryKind: 'map-entry',
            path: ['flights', '"JFK"'],
          },
        ],
      },
    ];
    const open = new Set(['flights']);
    const inline = pageVariables(
      {
        kind: 'ready',
        variables,
        focusPath: [],
        capabilities: { paging: true, filter: true, sort: true, pureEvaluate: true },
      },
      n => open.has(n.path.join('.')),
    );
    expect(inline.rows).toHaveLength(3);
    expect(inline.rows[0]).toMatchObject({
      name: 'flights',
      badge: 'Map(120)',
      displayValue: '',
      tone: 'container',
      loading: true,
    });
    expect(inline.rows[1]).toMatchObject({
      name: '"JFK"',
      entryKind: 'map-entry',
      tone: 'number',
      depth: 1,
    });
    expect(inline.rows[2]).toMatchObject({
      rowKind: 'pager',
      path: ['flights'],
      depth: 1,
      loading: true,
      pager: { path: ['flights'], start: 0, count: 50, total: 120, pageSize: 50 },
    });
    expect(inline.capabilities).toEqual({
      paging: true,
      filter: true,
      sort: true,
      pureEvaluate: true,
    });

    const focused = pageVariables(
      {
        kind: 'ready',
        variables,
        focusPath: ['flights'],
        capabilities: { paging: true, filter: false, sort: false, pureEvaluate: false },
      },
      () => false,
    );
    expect(focused.focusPath).toEqual(['flights']);
    expect(focused.focusPager).toEqual({
      path: ['flights'],
      start: 0,
      count: 50,
      total: 120,
      pageSize: 50,
    });
    expect(focused.focusLoading).toBe(true);
    expect(focused.rows.map(r => [r.name, r.depth])).toEqual([['"JFK"', 0]]);

    // Raising pageSize to 100 on an 80-item collection must keep focusPager present so the user can change page size back.
    const enlarged: VariableNode[] = [
      {
        ...variables[0],
        indexedVariables: 80,
        page: { start: 0, count: 80, total: 80, pageSize: 100 },
      },
    ];
    expect(
      pageVariables(
        {
          kind: 'ready',
          variables: enlarged,
          focusPath: ['flights'],
          capabilities: { paging: true, filter: false, sort: false, pureEvaluate: false },
        },
        () => false,
      ).focusPager,
    ).toEqual({
      path: ['flights'],
      start: 0,
      count: 80,
      total: 80,
      pageSize: 100,
    });

    // Small collections at the default page size omit focusPager.
    const small: VariableNode[] = [
      {
        ...variables[0],
        indexedVariables: 10,
        page: { start: 0, count: 10, total: 10, pageSize: 50 },
      },
    ];
    expect(
      pageVariables(
        {
          kind: 'ready',
          variables: small,
          focusPath: ['flights'],
          capabilities: { paging: true, filter: false, sort: false, pureEvaluate: false },
        },
        () => false,
      ).focusPager,
    ).toBeUndefined();
  });

  it('parses focus-variable and page-variable arguments', () => {
    expect(variableFocusPath('[]')).toEqual([]);
    expect(variableFocusPath(JSON.stringify(['flights', '"JFK"']))).toEqual(['flights', '"JFK"']);
    expect(variableFocusPath('[1]')).toBeNull();
    expect(variableFocusPath('bad')).toBeNull();
    expect(variableFocusPath(undefined)).toBeNull();

    expect(variablePageRequest(JSON.stringify({ path: ['flights'], start: 50 }))).toEqual({
      path: ['flights'],
      start: 50,
    });
    expect(variablePageRequest(JSON.stringify({ path: ['flights'], start: 0, count: 25 }))).toEqual(
      {
        path: ['flights'],
        start: 0,
        count: 25,
      },
    );
    expect(variablePageRequest(JSON.stringify({ path: [], start: 0 }))).toBeNull();
    expect(variablePageRequest(JSON.stringify({ path: ['a'], start: -1 }))).toBeNull();
    expect(variablePageRequest(JSON.stringify({ path: ['a'], start: 0, count: 0 }))).toBeNull();
    expect(variablePageRequest(undefined)).toBeNull();
  });

  it('emits Phase 3 filtered/sorted rows, client fallback flag, evalResult, and pinned trees in pageVariables', () => {
    const variables: VariableNode[] = [
      {
        name: 'fn',
        value: 'ƒ fn()',
        type: 'function',
        variablesReference: 0,
        collectionKind: 'function',
        path: ['fn'],
      },
      {
        name: 'zeta',
        value: '"z"',
        type: 'string',
        variablesReference: 0,
        path: ['zeta'],
      },
      {
        name: 'alpha',
        value: 'Array(80)',
        type: 'Array',
        variablesReference: 5,
        indexedVariables: 80,
        collectionKind: 'array',
        path: ['alpha'],
        page: { start: 0, count: 2, total: 80, pageSize: 50 },
        children: [
          {
            name: '0',
            value: '"pear"',
            type: 'string',
            variablesReference: 0,
            path: ['alpha', '0'],
          },
          {
            name: '1',
            value: '"apple"',
            type: 'string',
            variablesReference: 0,
            path: ['alpha', '1'],
          },
        ],
      },
    ];

    const rootView = pageVariables(
      {
        kind: 'ready',
        variables,
        focusPath: [],
        capabilities: { paging: true, filter: false, sort: false, pureEvaluate: true },
        query: {
          rootFilter: '',
          rootSort: 'name-desc',
          hideFunctions: true,
          collectionFilter: '',
          collectionSortBy: 'natural',
          collectionSortDir: 'asc',
        },
        evalState: {
          kind: 'result',
          expression: 'alpha.slice(0, 1)',
          node: {
            name: 'alpha.slice(0, 1)',
            value: 'Array(1)',
            type: 'Array',
            variablesReference: 9,
            indexedVariables: 1,
            collectionKind: 'array',
            path: [EVAL_PATH_ROOT],
            children: [
              {
                name: '0',
                value: '"pear"',
                type: 'string',
                variablesReference: 0,
                path: [EVAL_PATH_ROOT, '0'],
              },
            ],
          },
        },
        pinned: [
          {
            id: '1',
            expression: 'alpha.length',
            node: {
              name: 'alpha.length',
              value: '80',
              type: 'number',
              variablesReference: 0,
              path: [`${PIN_PATH_PREFIX}1`],
            },
          },
        ],
      },
      n => n.path[0] === EVAL_PATH_ROOT,
    );

    expect(rootView.rows.map(r => r.name)).toEqual(['zeta', 'alpha']);
    expect(rootView.query?.hiddenFunctionCount).toBe(1);
    expect(rootView.evalResult).toMatchObject({
      kind: 'result',
      expression: 'alpha.slice(0, 1)',
      rows: [
        { path: [EVAL_PATH_ROOT], expanded: true },
        { path: [EVAL_PATH_ROOT, '0'], name: '0', depth: 1 },
      ],
    });
    expect(rootView.pinned).toMatchObject([
      {
        id: '1',
        expression: 'alpha.length',
        rows: [{ path: [`${PIN_PATH_PREFIX}1`], value: '80' }],
      },
    ]);

    // Focused collection on a kernel without filter/sort applies client fallback & flags collectionClientFallback.
    const focusedFallback = pageVariables(
      {
        kind: 'ready',
        variables,
        focusPath: ['alpha'],
        capabilities: { paging: true, filter: false, sort: false, pureEvaluate: false },
        query: {
          rootFilter: '',
          rootSort: 'name-asc',
          hideFunctions: true,
          collectionFilter: 'app',
          collectionSortBy: 'value',
          collectionSortDir: 'asc',
        },
      },
      () => false,
    );
    expect(focusedFallback.rows.map(r => r.value)).toEqual(['"apple"']);
    expect(focusedFallback.query?.collectionClientFallback).toBe(true);
  });

  it('parses query-variables arguments and rejects invalid payloads', () => {
    expect(
      variableQueryUpdate(
        JSON.stringify({
          rootFilter: 'moon',
          rootSort: 'size',
          hideFunctions: false,
          collectionFilter: 'SEA',
          collectionSortBy: 'value',
          collectionSortDir: 'desc',
        }),
      ),
    ).toEqual({
      rootFilter: 'moon',
      rootSort: 'size',
      hideFunctions: false,
      collectionFilter: 'SEA',
      collectionSortBy: 'value',
      collectionSortDir: 'desc',
    });
    expect(variableQueryUpdate('{}')).toBeNull();
    expect(variableQueryUpdate('[]')).toBeNull();
    expect(variableQueryUpdate(JSON.stringify({ rootSort: 'bogus' }))).toBeNull();
    expect(variableQueryUpdate(JSON.stringify({ collectionSortBy: 'bogus' }))).toBeNull();
    expect(variableQueryUpdate(JSON.stringify({ collectionSortDir: 'sideways' }))).toBeNull();
    expect(variableQueryUpdate(JSON.stringify({ hideFunctions: 'yes' }))).toBeNull();
    expect(variableQueryUpdate('not-json')).toBeNull();
    expect(variableQueryUpdate(undefined)).toBeNull();
  });

  it('registers expand-variable as a single-arg page command (#1105)', () => {
    expect(PAGE_COMMANDS['expand-variable']).toBe('arg');
  });

  it('registers the Expand All and Collapse All page commands (#1195)', () => {
    expect(PAGE_COMMANDS['expand-all-variables']).toBe('');
    expect(PAGE_COMMANDS['collapse-all-variables']).toBe('');
  });

  describe('Expand All and Collapse All state (#1195)', () => {
    const caps = { paging: false, filter: false, sort: false, pureEvaluate: true };
    const leaf = (path: string[]): VariableNode => ({
      name: path[path.length - 1]!,
      value: '1',
      type: 'number',
      variablesReference: 0,
      path,
    });
    const box = (path: string[], children?: VariableNode[]): VariableNode => ({
      name: path[path.length - 1]!,
      value: '{…}',
      type: 'object',
      variablesReference: 9,
      path,
      ...(children ? { children } : {}),
    });
    const ready = (
      variables: VariableNode[],
      extra: Partial<Extract<VariablesState, { kind: 'ready' }>> = {},
    ): VariablesState => ({
      kind: 'ready',
      variables,
      capabilities: caps,
      focusPath: [],
      ...extra,
    });
    const openKeys = (...keys: string[]) => {
      const set = new Set(keys);
      return (n: VariableNode) => set.has(n.path.join('.'));
    };

    it('can expand when a shown row is expandable, and not while running', () => {
      const state = ready([leaf(['x']), box(['a'])]);
      expect(pageVariables(state, () => false)).toMatchObject({
        canExpandAll: true,
        canCollapseAll: false,
      });
      const running = pageVariables(state, () => false, true);
      expect(running.canExpandAll).toBe(false);
      expect(running.expandingAll).toBe(true);
      expect(pageVariables(state, () => false)).not.toHaveProperty('expandingAll');
      expect(pageVariables(ready([leaf(['x'])]), () => false).canExpandAll).toBe(false);
    });

    it('counts a pinned root, and an expanded row or descendant, for collapsing', () => {
      const pinned = [{ id: '1', expression: 'p', node: box([`${PIN_PATH_PREFIX}1`]) }];
      const onlyPin = ready([leaf(['x'])], { pinned });
      expect(pageVariables(onlyPin, () => false)).toMatchObject({
        canExpandAll: true,
        canCollapseAll: false,
      });
      expect(pageVariables(onlyPin, openKeys(`${PIN_PATH_PREFIX}1`)).canCollapseAll).toBe(true);
      // A collapsed parent with an expanded child still has something to collapse.
      const nested = ready([box(['a'], [box(['a', 'b'], [leaf(['a', 'b', 'c'])])])]);
      expect(pageVariables(nested, openKeys('a.b')).canCollapseAll).toBe(true);
      expect(pageVariables(nested, openKeys('a')).canCollapseAll).toBe(true);
    });

    it('leaves the eval result out of both', () => {
      const evalOnly = ready([leaf(['x'])], {
        evalState: { kind: 'result', expression: 'e', node: box([EVAL_PATH_ROOT]) },
      });
      expect(pageVariables(evalOnly, () => true)).toMatchObject({
        canExpandAll: false,
        canCollapseAll: false,
      });
    });

    it('follows the shown rows: filtered out at Globals, the focused children when focused', () => {
      const query = {
        rootFilter: 'keep',
        rootSort: 'name-asc' as const,
        hideFunctions: false,
        collectionFilter: '',
        collectionSortBy: 'natural' as const,
        collectionSortDir: 'asc' as const,
      };
      const variables = [leaf(['keep']), box(['other'])];
      expect(pageVariables(ready(variables, { query }), () => false).canExpandAll).toBe(false);
      expect(
        pageVariables(ready(variables, { query: { ...query, rootFilter: '' } }), () => false)
          .canExpandAll,
      ).toBe(true);
      const focusedTree = [box(['f'], [leaf(['f', 'x'])]), box(['g'])];
      expect(
        pageVariables(ready(focusedTree, { focusPath: ['f'] }), () => false).canExpandAll,
      ).toBe(false);
      expect(
        pageVariables(ready(focusedTree, { focusPath: ['f'] }), openKeys('g')).canCollapseAll,
      ).toBe(false);
    });

    it('omits them unless ready', () => {
      expect(pageVariables({ kind: 'loading' }, () => false)).toEqual({
        state: 'loading',
        message: null,
        rows: [],
      });
    });
  });
});

describe('referenceSnippet (#1186)', () => {
  it('takes the reference example the app posts, in TypeScript by default', () => {
    expect(referenceSnippet(undefined)).toBeNull();
    expect(referenceSnippet('')).toBeNull();
    expect(referenceSnippet('{not json')).toBeNull();

    // Only an object carrying a string `code` is an example.
    expect(referenceSnippet('null')).toBeNull();
    expect(referenceSnippet('[]')).toBeNull();
    expect(referenceSnippet('"code"')).toBeNull();
    expect(referenceSnippet('{"language":"typescript"}')).toBeNull();
    expect(referenceSnippet('{"code":1}')).toBeNull();

    expect(referenceSnippet('{"code":"x()","language":"python"}')).toEqual({
      code: 'x()',
      language: 'python',
    });
    expect(referenceSnippet('{"code":"x()"}')).toEqual({ code: 'x()', language: 'typescript' });
    expect(referenceSnippet('{"code":"x()","language":null}')).toEqual({
      code: 'x()',
      language: 'typescript',
    });
  });

  it('is a single-argument page command', () => {
    expect(PAGE_COMMANDS['insert-snippet']).toBe('arg');
  });
});
