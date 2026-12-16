import { useCallback, useEffect, useRef, useState } from 'react';
import {
  type ChildVariablesOptions,
  type CollectionSortBy,
  DEFAULT_PAGE_SIZE,
  EVAL_PATH_ROOT,
  NO_INSPECTOR_CAPABILITIES,
  PIN_PATH_PREFIX,
  type RootSort,
  type SortDir,
  type DebugKernel,
  type InspectorCapabilities,
  type Variable,
  canListVariables,
  childVariablesPage,
  evaluateReadOnly,
  filterAndSortCollectionClient,
  filterAndSortRootVariables,
  hideFunctionsEnabled,
  inspectVariables,
  inspectorCapabilities,
  isSyntheticVariablePath,
  setHideFunctionsEnabled,
  subscribeHideFunctions,
  variableTotal,
} from './variables';
import { messageOf } from './problems';

const MAX_PINNED = 12;
const MAX_HISTORY = 50;
const COLLECTION_FILTER_DEBOUNCE_MS = 150;
/** Expand All makes this many levels below the shown rows visible (#1195). */
export const EXPAND_ALL_DEPTH = 3;
/** Expand All fetches at most this many containers per press (#1195). */
export const EXPAND_ALL_BUDGET = 100;

/** Pagination window for an expanded or focused container. */
export type VariablePageInfo = {
  start: number;
  count: number;
  total: number;
  pageSize: number;
  /** Unfiltered collection size when a kernel-side filter narrowed `total`. */
  unfilteredTotal?: number;
  truncated?: boolean;
};

/** A row of the tree: a variable, where it is (its names from the top), and its current page of members once asked for. */
export type VariableNode = Variable & {
  path: string[];
  children?: VariableNode[];
  page?: VariablePageInfo;
  loading?: boolean;
};

/** Filter, sort, and visibility controls for the Variables inspector (#1087). */
export type VariablesQuery = {
  rootFilter: string;
  rootSort: RootSort;
  hideFunctions: boolean;
  collectionFilter: string;
  collectionSortBy: CollectionSortBy;
  collectionSortDir: SortDir;
};

/** State of the ephemeral bottom read-only expression bar (#1087). */
export type EvalState =
  | { kind: 'loading'; expression: string }
  | { kind: 'result'; expression: string; node: VariableNode }
  | { kind: 'error'; expression: string; message: string; hint?: string; sideEffect: boolean };

/** A pinned watch expression re-evaluated automatically when the kernel returns to idle (#1087). */
export type PinnedExpression = {
  id: string;
  expression: string;
  loading?: boolean;
  node?: VariableNode;
  error?: string;
  hint?: string;
  sideEffect?: boolean;
};

export type ReadyVariablesState = {
  kind: 'ready';
  variables: VariableNode[];
  capabilities: InspectorCapabilities;
  focusPath: string[];
  query?: VariablesQuery;
  evalState?: EvalState | null;
  pinned?: PinnedExpression[];
};

export type VariablesState =
  | { kind: 'no-kernel' }
  | { kind: 'unsupported' }
  | { kind: 'loading' }
  | { kind: 'error'; message: string }
  | ReadyVariablesState;

const key = (path: string[]) => path.join('\u0000');

export function defaultVariablesQuery(hideFunctions = hideFunctionsEnabled()): VariablesQuery {
  return {
    rootFilter: '',
    rootSort: 'name-asc',
    hideFunctions,
    collectionFilter: '',
    collectionSortBy: 'natural',
    collectionSortDir: 'asc',
  };
}

/** Cached capabilities per kernel connection so refreshes don't repeat `debugInfo`. */
const capabilityCache = new WeakMap<DebugKernel, InspectorCapabilities>();

async function capabilitiesOf(kernel: DebugKernel): Promise<InspectorCapabilities> {
  const cached = capabilityCache.get(kernel);
  if (cached) return cached;
  const caps = await inspectorCapabilities(kernel);
  capabilityCache.set(kernel, caps);
  return caps;
}

/** Kernels observed to ignore `count` and return full collections starting from 0. */
export const nonPagingKernels = new WeakSet<DebugKernel>();

type ServerQueryOpts = Pick<ChildVariablesOptions, 'query' | 'sortBy' | 'sortDir'>;

function serverQueryOptionsFor(
  path: string[],
  focusPath: string[],
  query: VariablesQuery,
  capabilities: InspectorCapabilities,
): ServerQueryOpts | undefined {
  if (!focusPath.length || key(path) !== key(focusPath)) return undefined;
  const opts: ServerQueryOpts = {};
  const trimmed = query.collectionFilter.trim();
  if (capabilities.filter && trimmed) opts.query = trimmed;
  if (capabilities.sort && query.collectionSortBy !== 'natural') {
    opts.sortBy = query.collectionSortBy;
    opts.sortDir = query.collectionSortDir;
  }
  return Object.keys(opts).length > 0 ? opts : undefined;
}

/**
 * Reads one page `[start, start + pageSize)` of `node`'s children.
 * If a kernel is observed ignoring `count` and returning the full collection,
 * slices client-side so the UI and native bridge stay bounded to `pageSize`
 * rows and shrink-clamping works reliably.
 */
async function fetchNodePage(
  kernel: DebugKernel,
  node: VariableNode,
  start: number,
  pageSize: number,
  queryOpts?: ServerQueryOpts,
): Promise<{ children: VariableNode[]; page: VariablePageInfo }> {
  const safeSize = Math.max(1, Math.floor(pageSize));
  const fallbackTotal = queryOpts?.query ? undefined : variableTotal(node);
  let safeStart = Math.max(0, Math.floor(start));
  if (fallbackTotal === 0) {
    safeStart = 0;
  } else if (fallbackTotal !== undefined && safeStart >= fallbackTotal) {
    safeStart = Math.floor((fallbackTotal - 1) / safeSize) * safeSize;
  }

  const reply = await childVariablesPage(kernel, node.variablesReference, {
    start: safeStart,
    count: safeSize,
    ...(queryOpts ?? {}),
  });

  if (reply.variables.length > safeSize) nonPagingKernels.add(kernel);
  // Older kernels or non-paging adapters ignore `start`/`count` and return the
  // entire collection starting at 0, even once the collection shrinks to <= safeSize.
  const clientSlice = nonPagingKernels.has(kernel) || reply.variables.length > safeSize;

  const unfilteredTotal =
    reply.total !== undefined &&
    reply.totalMatched !== undefined &&
    reply.totalMatched !== reply.total
      ? reply.total
      : undefined;

  if (clientSlice) {
    const total = reply.totalMatched ?? reply.total ?? reply.variables.length;
    const clampedStart =
      total === 0
        ? 0
        : safeStart >= total
          ? Math.floor((total - 1) / safeSize) * safeSize
          : safeStart;
    const slice = reply.variables.slice(clampedStart, clampedStart + safeSize);
    return {
      children: slice.map(c => ({ ...c, path: [...node.path, c.name] })),
      page: {
        start: clampedStart,
        count: slice.length,
        total,
        pageSize: safeSize,
        ...(unfilteredTotal !== undefined ? { unfilteredTotal } : {}),
        ...(reply.truncated ? { truncated: true } : {}),
      },
    };
  }

  const total =
    reply.totalMatched ??
    reply.total ??
    (reply.variables.length > 0
      ? Math.max(safeStart + reply.variables.length, fallbackTotal ?? 0)
      : (fallbackTotal ?? 0));

  if (total === 0) {
    return {
      children: [],
      page: {
        start: 0,
        count: 0,
        total: 0,
        pageSize: safeSize,
        ...(unfilteredTotal !== undefined ? { unfilteredTotal } : {}),
        ...(reply.truncated ? { truncated: true } : {}),
      },
    };
  }

  // If the collection shrank past the remembered offset on refresh, clamp to the last valid page.
  if (safeStart >= total) {
    const clampedStart = Math.floor((total - 1) / safeSize) * safeSize;
    if (clampedStart !== safeStart) {
      return fetchNodePage(kernel, node, clampedStart, safeSize, queryOpts);
    }
  }

  return {
    children: reply.variables.map(c => ({ ...c, path: [...node.path, c.name] })),
    page: {
      start: safeStart,
      count: reply.variables.length,
      total,
      pageSize: safeSize,
      ...(unfilteredTotal !== undefined ? { unfilteredTotal } : {}),
      ...(reply.truncated ? { truncated: true } : {}),
    },
  };
}

/**
 * What `pinExpression` did (#1132): `pinned` (its reply committed, or the
 * expression was already pinned with a value), `superseded` (a newer request
 * for the same pin, a retry or an idle refresh, owns its value now),
 * `limit` (the pin limit is reached), `unsupported` (empty expression, no
 * kernel, or no pure evaluate), `dropped` (the pin was removed or the kernel
 * changed while it evaluated).
 */
export type PinResult = 'pinned' | 'superseded' | 'limit' | 'unsupported' | 'dropped';

/** Whether a pin command succeeded: the pin exists, and this request or a newer one owns its value. */
export function pinSucceeded(result: PinResult): boolean {
  return result === 'pinned' || result === 'superseded';
}

/** Finds a node in root variables, pinned watch trees, or the ephemeral eval tree. Pure. */
export function findVariableNode(state: VariablesState, path: string[]): VariableNode | undefined {
  if (state.kind !== 'ready' || !path.length) return undefined;
  const head = path[0]!;
  if (head === EVAL_PATH_ROOT) {
    if (state.evalState?.kind !== 'result') return undefined;
    if (path.length === 1) return state.evalState.node;
    return nodeAt(state.evalState.node.children ?? [], path.slice(1));
  }
  if (head.startsWith(PIN_PATH_PREFIX)) {
    const pinId = head.slice(PIN_PATH_PREFIX.length);
    const entry = state.pinned?.find(p => p.id === pinId);
    if (!entry?.node) return undefined;
    if (path.length === 1) return entry.node;
    return nodeAt(entry.node.children ?? [], path.slice(1));
  }
  return nodeAt(state.variables, path);
}

function updateRootNode(
  root: VariableNode,
  path: string[],
  update: (node: VariableNode) => VariableNode,
): VariableNode {
  return path.length === 1
    ? update(root)
    : { ...root, children: withNode(root.children ?? [], path.slice(1), update) };
}

function updateVariableTree(
  state: ReadyVariablesState,
  path: string[],
  update: (node: VariableNode) => VariableNode,
): ReadyVariablesState {
  const head = path[0];
  if (!head) return state;
  if (head === EVAL_PATH_ROOT) {
    if (state.evalState?.kind !== 'result') return state;
    return {
      ...state,
      evalState: { ...state.evalState, node: updateRootNode(state.evalState.node, path, update) },
    };
  }
  if (head.startsWith(PIN_PATH_PREFIX)) {
    const pinId = head.slice(PIN_PATH_PREFIX.length);
    if (!state.pinned) return state;
    return {
      ...state,
      pinned: state.pinned.map(entry =>
        entry.id === pinId && entry.node
          ? { ...entry, node: updateRootNode(entry.node, path, update) }
          : entry,
      ),
    };
  }
  return { ...state, variables: withNode(state.variables, path, update) };
}

/**
 * The rows the Variables inspector shows at depth 0 (#1195): at Globals, the
 * root variables after the root filter and sort; when focused, the focused
 * node's children, filtered and sorted client-side when the kernel can't.
 * One function for the web panel, the native page state, and Expand All, so
 * they can't drift. Pure.
 */
export function shownVariableNodes(state: ReadyVariablesState): {
  focused: VariableNode | undefined;
  nodes: VariableNode[];
  hiddenFunctionCount?: number;
  collectionClientFallback?: boolean;
} {
  const focusPath = state.focusPath ?? [];
  const focused = focusPath.length > 0 ? nodeAt(state.variables, focusPath) : undefined;
  const q = state.query;
  if (focused) {
    let nodes = focused.children ?? [];
    let collectionClientFallback: boolean | undefined;
    if (q) {
      const clientFilter = !state.capabilities.filter && q.collectionFilter.trim().length > 0;
      const clientSort = !state.capabilities.sort && q.collectionSortBy !== 'natural';
      if (clientFilter || clientSort) {
        nodes = filterAndSortCollectionClient(nodes, {
          query: clientFilter ? q.collectionFilter : '',
          sortBy: clientSort ? q.collectionSortBy : 'natural',
          sortDir: q.collectionSortDir,
        });
        if (focused.page && focused.page.total > focused.page.count) {
          collectionClientFallback = true;
        }
      }
    }
    return { focused, nodes, ...(collectionClientFallback ? { collectionClientFallback } : {}) };
  }
  if (q) {
    const filtered = filterAndSortRootVariables(state.variables, {
      query: q.rootFilter,
      sort: q.rootSort,
      hideFunctions: q.hideFunctions,
    });
    return { focused, nodes: filtered.items, hiddenFunctionCount: filtered.hiddenFunctionCount };
  }
  return { focused, nodes: state.variables };
}

/** The shown rows plus each pinned watch's root node: where Expand All starts (#1195). Pure. */
export function expandAllRoots(
  state: ReadyVariablesState,
  shown: VariableNode[] = shownVariableNodes(state).nodes,
): VariableNode[] {
  const roots = [...shown];
  for (const entry of state.pinned ?? []) if (entry.node) roots.push(entry.node);
  return roots;
}

/**
 * Whether Expand All and Collapse All would do anything (#1195): some shown
 * row or pinned root is expandable and no run is going; some shown row, pinned
 * root or a descendant of one is expanded. The eval result doesn't count. Pure.
 */
export function expandControls(
  state: ReadyVariablesState,
  expanded: (node: VariableNode) => boolean,
  expandingAll: boolean,
  shown?: VariableNode[],
): { canExpandAll: boolean; canCollapseAll: boolean } {
  const roots = expandAllRoots(state, shown);
  const anyExpanded = (list: VariableNode[]): boolean =>
    list.some(
      node =>
        (!!node.variablesReference && expanded(node)) ||
        (!!node.children && anyExpanded(node.children)),
    );
  return {
    canExpandAll: !expandingAll && roots.some(node => !!node.variablesReference),
    canCollapseAll: anyExpanded(roots),
  };
}

const isUnderEvalRoot = (k: string) =>
  k === EVAL_PATH_ROOT || k.startsWith(`${EVAL_PATH_ROOT}\u0000`);

const isStrictAncestorKey = (ancestorKey: string, targetKey: string | null): boolean =>
  targetKey !== null && targetKey.startsWith(`${ancestorKey}\u0000`);

function dropPathsUnder(set: Set<string>, rootSegment: string): Set<string> {
  const prefix = `${rootSegment}\u0000`;
  let changed = false;
  const next = new Set<string>();
  for (const entry of set) {
    if (entry === rootSegment || entry.startsWith(prefix)) {
      changed = true;
    } else {
      next.add(entry);
    }
  }
  return changed ? next : set;
}

function deleteMapKeysUnder<T>(map: Map<string, T>, rootSegment: string): void {
  const prefix = `${rootSegment}\u0000`;
  for (const k of [...map.keys()]) {
    if (k === rootSegment || k.startsWith(prefix)) map.delete(k);
  }
}

/**
 * The kernel's variables while `active`, read again each time the kernel
 * goes idle (after a run). Objects expand one level at a time, paged
 * (default 50 items) and optionally focused via breadcrumbs; supports
 * root and focused-collection filtering/sorting, sticky function hiding,
 * read-only expression evaluation, and pinned watch expressions (#1085, #1087).
 */
export function useVariables(
  kernel: DebugKernel | undefined,
  status: string | undefined,
  active: boolean,
) {
  const [state, setState] = useState<VariablesState>({ kind: 'no-kernel' });
  const stateRef = useRef(state);
  stateRef.current = state;

  const [expanded, setExpanded] = useState<Set<string>>(new Set());
  const expandedRef = useRef(expanded);
  expandedRef.current = expanded;

  const [history, setHistory] = useState<string[]>([]);

  // Expand All (#1195): `expandRunRef` names the run that may still act; a new
  // run, Collapse All, a kernel change, a focus change, any query change, hiding
  // the panel, or an error / unsupported / no-kernel commit moves it on and stops
  // the old one. A refresh that commits a tree does not end the person's press
  // (#1431): `load()` reads `expandingAllRef` before it stops the run, then
  // starts a new run on the committed tree through `expandAllRef`.
  const [expandingAll, setExpandingAll] = useState(false);
  const expandingAllRef = useRef(false);
  const expandRunRef = useRef(0);
  const expandAllRef = useRef<((start: ReadyVariablesState) => Promise<void>) | null>(null);
  // What one press (and the resumes after refreshes, #1431) has done: the keys it
  // opened or walked, so a row the person then closed is not reopened, and the
  // containers it fetched, so resumes share the one budget (a refetch of a key it
  // already fetched costs nothing). A new press resets both.
  const expandVisitedRef = useRef<Set<string>>(new Set());
  const expandFetchedRef = useRef<Set<string>>(new Set());
  // `expandActivityRef` counts the runs started. A refresh that overlapped a run
  // (a run was going when it began, or one started while it loaded) and commits
  // after that run ended has a tree that may lack what the run opened, and the
  // run's own fetches may have used references the refresh made stale (#1431).
  // So it resumes the press if nothing stopped it meanwhile. `expandActivityAtStopRef` is the run
  // count at the last stop: only a run started after it belongs to a live press.
  const expandActivityRef = useRef(0);
  const expandActivityAtStopRef = useRef(0);
  const endExpandRun = useCallback(() => {
    expandRunRef.current++;
    expandingAllRef.current = false;
    setExpandingAll(false);
  }, []);
  const stopExpandAll = useCallback(() => {
    expandActivityAtStopRef.current = expandActivityRef.current;
    endExpandRun();
  }, [endExpandRun]);

  const focusPathRef = useRef<string[]>([]);
  const capabilitiesRef = useRef<InspectorCapabilities>(NO_INSPECTOR_CAPABILITIES);
  const queryRef = useRef<VariablesQuery>(defaultVariablesQuery());
  const queryVersionRef = useRef(0);
  const evalStateRef = useRef<EvalState | null>(null);
  const pinnedRef = useRef<PinnedExpression[]>([]);
  const pagesRef = useRef<Map<string, { start: number; pageSize: number }>>(new Map());
  const nextNodeSeqRef = useRef(0);
  const nodeSeqRef = useRef<Map<string, number>>(new Map());
  const filteredPathsRef = useRef<Map<string, string[]>>(new Map());
  const collectionFilterTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);
  const lastKernelRef = useRef<DebugKernel | undefined>(kernel);
  // Results for an older kernel or refresh are dropped.
  const generation = useRef(0);
  // Bumped whenever a fresh `load()` commits (or resets) so in-flight page loads
  // started against a pre-refresh snapshot cannot overwrite newer children.
  const committedSnapRef = useRef(0);
  const evalSeqRef = useRef(0);
  const pinIdRef = useRef(0);
  const pinSeqRef = useRef<Map<string, number>>(new Map());
  // Monotonic, so a stale pin reply never matches a newer request after `load()`
  // deletes the pin's entry (#1101).
  const nextPinSeqRef = useRef(0);

  const cancelCollectionFilterTimer = useCallback(() => {
    if (collectionFilterTimerRef.current !== null) {
      clearTimeout(collectionFilterTimerRef.current);
      collectionFilterTimerRef.current = null;
    }
  }, []);

  useEffect(() => () => cancelCollectionFilterTimer(), [cancelCollectionFilterTimer]);

  // Keep sticky hideFunctions synced across tabs and components (#1087).
  useEffect(
    () =>
      subscribeHideFunctions(hide => {
        if (queryRef.current.hideFunctions === hide) return;
        stopExpandAll();
        const nextQuery = { ...queryRef.current, hideFunctions: hide };
        queryRef.current = nextQuery;
        setState(s => (s.kind === 'ready' ? { ...s, query: nextQuery } : s));
      }),
    [stopExpandAll],
  );

  // Reset per-kernel UI state when switching notebooks or after a kernel restart.
  useEffect(() => {
    if (lastKernelRef.current !== kernel) {
      lastKernelRef.current = kernel;
      cancelCollectionFilterTimer();
      stopExpandAll();
      committedSnapRef.current++;
      queryVersionRef.current++;
      evalSeqRef.current++;
      expandedRef.current = new Set();
      setExpanded(new Set());
      focusPathRef.current = [];
      capabilitiesRef.current = NO_INSPECTOR_CAPABILITIES;
      queryRef.current = defaultVariablesQuery(queryRef.current.hideFunctions);
      evalStateRef.current = null;
      pinnedRef.current = [];
      pagesRef.current.clear();
      nodeSeqRef.current.clear();
      filteredPathsRef.current.clear();
      pinSeqRef.current.clear();
    }
  }, [kernel, cancelCollectionFilterTimer, stopExpandAll]);

  const loadNodePage = useCallback(
    async (
      node: VariableNode,
      start: number,
      pageSize: number,
      explicitQueryOpts?: ServerQueryOpts,
    ): Promise<VariableNode[] | undefined> => {
      if (!kernel || !node.variablesReference) return undefined;
      const pk = key(node.path);
      const head = node.path[0];
      const snap = committedSnapRef.current;
      const evalSeq = head === EVAL_PATH_ROOT ? evalSeqRef.current : null;
      const seq = ++nextNodeSeqRef.current;
      nodeSeqRef.current.set(pk, seq);
      const isStale = () =>
        snap !== committedSnapRef.current ||
        nodeSeqRef.current.get(pk) !== seq ||
        (evalSeq !== null && evalSeqRef.current !== evalSeq);
      const queryOpts =
        explicitQueryOpts ??
        serverQueryOptionsFor(
          node.path,
          focusPathRef.current,
          queryRef.current,
          capabilitiesRef.current,
        );
      setState(s =>
        s.kind === 'ready' ? updateVariableTree(s, node.path, n => ({ ...n, loading: true })) : s,
      );
      // Record the page asked for now, so a refresh that lands while it loads
      // fetches this page, not the old one (#1233).
      pagesRef.current.set(pk, { start, pageSize });
      try {
        const { children, page } = await fetchNodePage(kernel, node, start, pageSize, queryOpts);
        if (isStale()) return undefined;
        pagesRef.current.set(pk, { start: page.start, pageSize: page.pageSize });
        if (queryOpts) filteredPathsRef.current.set(pk, node.path);
        else filteredPathsRef.current.delete(pk);
        const commitNode = (n: VariableNode): VariableNode => ({
          ...n,
          children,
          page,
          loading: false,
        });
        if (head === EVAL_PATH_ROOT && evalStateRef.current?.kind === 'result') {
          evalStateRef.current = {
            ...evalStateRef.current,
            node: updateRootNode(evalStateRef.current.node, node.path, commitNode),
          };
        } else if (head?.startsWith(PIN_PATH_PREFIX)) {
          const pinId = head.slice(PIN_PATH_PREFIX.length);
          pinnedRef.current = pinnedRef.current.map(entry =>
            entry.id === pinId && entry.node
              ? { ...entry, node: updateRootNode(entry.node, node.path, commitNode) }
              : entry,
          );
        }
        setState(s => (s.kind === 'ready' ? updateVariableTree(s, node.path, commitNode) : s));
        return children;
      } catch (e) {
        if (isStale()) return undefined;
        setState({ kind: 'error', message: messageOf(e) });
        return undefined;
      }
    },
    [kernel],
  );

  const load = useCallback(async () => {
    cancelCollectionFilterTimer();
    const mine = ++generation.current;
    const activityAtStart = expandActivityRef.current;
    const runningAtStart = expandingAllRef.current;
    if (!kernel) {
      committedSnapRef.current++;
      stopExpandAll();
      return setState({ kind: 'no-kernel' });
    }
    // Rows already shown stay until the new ones come.
    setState(s => (s.kind === 'ready' ? s : { kind: 'loading' }));
    try {
      if (!(await canListVariables(kernel))) {
        if (mine === generation.current) {
          committedSnapRef.current++;
          stopExpandAll();
          setState({ kind: 'unsupported' });
        }
        return;
      }
      const [top, capabilities] = await Promise.all([
        inspectVariables(kernel),
        capabilitiesOf(kernel),
      ]);
      if (mine !== generation.current) return;
      const nodes: VariableNode[] = top.map(v => ({ ...v, path: [v.name] }));

      const loadedPaths = new Set<string>();
      const nextFilteredPaths = new Map<string, string[]>();
      const prefixesOf = (path: string[]) => {
        const prefixes = new Set<string>();
        for (let i = 1; i <= path.length; i++) prefixes.add(key(path.slice(0, i)));
        return prefixes;
      };

      const fill = async (
        list: VariableNode[],
        focusPrefixes: Set<string>,
        activeFocusPath: string[],
      ) => {
        for (const node of list) {
          const pk = key(node.path);
          const wantsChildren = expandedRef.current.has(pk) || focusPrefixes.has(pk);
          if (!node.variablesReference || !wantsChildren) continue;
          if (!loadedPaths.has(pk)) {
            loadedPaths.add(pk);
            const stored = pagesRef.current.get(pk);
            const queryOpts = serverQueryOptionsFor(
              node.path,
              activeFocusPath,
              queryRef.current,
              capabilities,
            );
            const { children, page } = await fetchNodePage(
              kernel,
              node,
              stored?.start ?? 0,
              stored?.pageSize ?? DEFAULT_PAGE_SIZE,
              queryOpts,
            );
            if (mine !== generation.current) return;
            // A page request made during the fetch keeps its entry.
            if (pagesRef.current.get(pk) === stored) {
              pagesRef.current.set(pk, { start: page.start, pageSize: page.pageSize });
            }
            if (queryOpts) nextFilteredPaths.set(pk, node.path);
            else nextFilteredPaths.delete(pk);
            node.children = children;
            node.page = page;
          }
          if (node.children) await fill(node.children, focusPrefixes, activeFocusPath);
        }
      };

      let lastQueryVersion = queryVersionRef.current;
      const initialFocus = focusPathRef.current;
      await fill(nodes, prefixesOf(initialFocus), initialFocus);
      if (mine !== generation.current) return;

      const reconcileFocusAndQuery = async (): Promise<boolean> => {
        const attempted = new Set<string>();
        for (let pass = 0; pass < 8; pass++) {
          const curFocus = focusPathRef.current;
          const curFocusKey = curFocus.length > 0 ? key(curFocus) : null;
          const curQv = queryVersionRef.current;
          let needsRefill = false;

          // Clear or reload any filtered container whose focus or query changed mid-load.
          for (const [fk, fpath] of [...nextFilteredPaths.entries()]) {
            if (isStrictAncestorKey(fk, curFocusKey)) continue;
            if (fk === curFocusKey && curQv === lastQueryVersion) continue;
            nextFilteredPaths.delete(fk);
            loadedPaths.delete(fk);
            pagesRef.current.delete(fk);
            const staleNode = nodeAt(nodes, fpath);
            if (staleNode) {
              staleNode.children = undefined;
              staleNode.page = undefined;
            }
            if (expandedRef.current.has(fk) || fk === curFocusKey) needsRefill = true;
          }

          if (curFocusKey !== null) {
            const stamp = `${curFocusKey}\u0001${curQv}`;
            if (
              (!loadedPaths.has(curFocusKey) || curQv !== lastQueryVersion) &&
              !attempted.has(stamp)
            ) {
              attempted.add(stamp);
              if (curQv !== lastQueryVersion) {
                loadedPaths.delete(curFocusKey);
                pagesRef.current.delete(curFocusKey);
              }
              needsRefill = true;
            }
          }

          lastQueryVersion = curQv;
          if (!needsRefill) return true;
          await fill(nodes, prefixesOf(curFocus), curFocus);
          if (mine !== generation.current) return false;
          if (
            (focusPathRef.current.length > 0 ? key(focusPathRef.current) : null) === curFocusKey &&
            queryVersionRef.current === curQv
          ) {
            return true;
          }
        }
        return true;
      };

      if (!(await reconcileFocusAndQuery())) return;

      // Auto-re-evaluate pinned watch expressions on kernel idle refresh (#1087).
      const refreshedById = new Map<string, PinnedExpression>();
      // Each pin's request number when its refresh was sent: a retry sent after
      // that may commit first, and the older refresh must not overwrite it.
      const pinSeqAtRefresh = new Map<string, number | undefined>();
      if (capabilities.pureEvaluate && pinnedRef.current.length > 0) {
        const snapshot = pinnedRef.current.map(p => ({ id: p.id, expression: p.expression }));
        for (const item of snapshot) {
          pinSeqAtRefresh.set(item.id, pinSeqRef.current.get(item.id));
          const res = await evaluateReadOnly(kernel, item.expression);
          if (mine !== generation.current) return;
          if (res.ok) {
            const pinRoot: VariableNode = {
              ...res.variable,
              path: [`${PIN_PATH_PREFIX}${item.id}`],
            };
            await fill([pinRoot], new Set(), []);
            if (mine !== generation.current) return;
            refreshedById.set(item.id, {
              id: item.id,
              expression: item.expression,
              node: pinRoot,
            });
          } else {
            refreshedById.set(item.id, {
              id: item.id,
              expression: item.expression,
              error: res.message,
              ...(res.hint ? { hint: res.hint } : {}),
              sideEffect: res.sideEffect,
            });
          }
        }
      }

      // Re-reconcile focusPath and collection query after awaiting pinned evaluations
      // so user interactions during pinned refreshes are never reverted at commit.
      if (!(await reconcileFocusAndQuery())) return;

      let activeFocus = focusPathRef.current;
      if (activeFocus.length > 0 && !nodeAt(nodes, activeFocus)?.variablesReference) {
        activeFocus = [];
        focusPathRef.current = [];
        queryVersionRef.current++;
        queryRef.current = {
          ...queryRef.current,
          collectionFilter: '',
          collectionSortBy: 'natural',
          collectionSortDir: 'asc',
        };
        if (nextFilteredPaths.size > 0) {
          if (!(await reconcileFocusAndQuery())) return;
          activeFocus = focusPathRef.current;
          if (activeFocus.length > 0 && !nodeAt(nodes, activeFocus)?.variablesReference) {
            activeFocus = [];
            focusPathRef.current = [];
          }
        }
      }

      // Reconcile with live pinnedRef so unpins/adds during `load()` are never clobbered.
      // A pin retried since its refresh was sent keeps the retry's result.
      for (const id of [...refreshedById.keys()]) {
        if (pinSeqRef.current.get(id) !== pinSeqAtRefresh.get(id)) refreshedById.delete(id);
      }
      const mergedPinned = pinnedRef.current.map(live => refreshedById.get(live.id) ?? live);
      pinnedRef.current = mergedPinned;
      for (const id of refreshedById.keys()) pinSeqRef.current.delete(id);

      cancelCollectionFilterTimer();
      // An Expand All that is running when the refresh commits, or that ran while
      // it loaded and was not stopped, resumes on the new tree below (#1431); the
      // old run ends here.
      // A stop sets the count at the last stop to the run count, so the first term
      // holds only for a run started after the last stop; the second asks that such
      // a run overlapped this load. That counts even when a stop came during the
      // load (Collapse All, then a new press).
      const resume =
        expandActivityRef.current > expandActivityAtStopRef.current &&
        (expandActivityRef.current !== activityAtStart || runningAtStart);
      committedSnapRef.current++;
      endExpandRun();
      nodeSeqRef.current.clear();
      capabilitiesRef.current = capabilities;
      filteredPathsRef.current = nextFilteredPaths;
      const committed: ReadyVariablesState = {
        kind: 'ready',
        variables: nodes,
        capabilities,
        focusPath: activeFocus,
        query: { ...queryRef.current },
        evalState: evalStateRef.current,
        pinned: mergedPinned,
      };
      setState(committed);

      // A page the user asked for during this refresh may differ from the page
      // just committed (#1233). A node expanded for the first time during the
      // refresh has no children in the commit, and the commit dropped its load
      // (#1352). Ask for either again, once per refresh.
      const rerequestPages = (list: VariableNode[]) => {
        for (const node of list) {
          const pk = key(node.path);
          const wanted = pagesRef.current.get(pk);
          if (!node.children && node.variablesReference && expandedRef.current.has(pk)) {
            void loadNodePage(node, wanted?.start ?? 0, wanted?.pageSize ?? DEFAULT_PAGE_SIZE);
          } else if (
            wanted &&
            node.page &&
            (wanted.start !== node.page.start || wanted.pageSize !== node.page.pageSize)
          ) {
            void loadNodePage(node, wanted.start, wanted.pageSize);
          }
          if (node.children) rerequestPages(node.children);
        }
      };
      rerequestPages(nodes);
      for (const pin of mergedPinned) if (pin.node) rerequestPages([pin.node]);
      // load() doesn't re-fetch the eval result, but the commit drops its pending page
      // load: a page step (#1233) or a first expand (#1352).
      if (evalStateRef.current?.kind === 'result') rerequestPages([evalStateRef.current.node]);
      // Resume after the rerequests, so the walk's own fetches are the latest for
      // each node. The old run's late replies stay dropped (old snapshot). A node
      // with children costs no fetch, but one `rerequestPages` just asked for is
      // fetched again by the walk, whose call supersedes the rerequest's. The press's
      // visited set and budget carry over. A resume needs a commit, which needs a
      // kernel idle, so this cannot loop.
      if (resume) void expandAllRef.current?.(committed);
    } catch (e) {
      if (mine === generation.current) {
        committedSnapRef.current++;
        stopExpandAll();
        setState({ kind: 'error', message: messageOf(e) });
      }
    }
  }, [kernel, cancelCollectionFilterTimer, loadNodePage, stopExpandAll, endExpandRun]);

  // On showing, on a new kernel, and when a run ends (the kernel goes idle).
  useEffect(() => {
    if (!active) {
      // Nothing is read while hidden, so the kernel may change unseen:
      // shown again, it says it is reading rather than keep old rows.
      cancelCollectionFilterTimer();
      generation.current++;
      committedSnapRef.current++;
      stopExpandAll();
      setState(s => (s.kind === 'loading' ? s : { kind: 'loading' }));
      return;
    }
    if (!kernel) {
      cancelCollectionFilterTimer();
      generation.current++;
      committedSnapRef.current++;
      stopExpandAll();
      setState({ kind: 'no-kernel' });
      return;
    }
    if (status && status !== 'idle') return;
    const timer = setTimeout(() => void load(), 150);
    return () => clearTimeout(timer);
  }, [active, kernel, status, load, cancelCollectionFilterTimer, stopExpandAll]);

  const toggle = useCallback(
    async (node: VariableNode) => {
      const pk = key(node.path);
      const next = new Set(expandedRef.current);
      if (next.has(pk)) {
        next.delete(pk);
        expandedRef.current = next;
        setExpanded(next);
        return;
      }
      next.add(pk);
      expandedRef.current = next;
      setExpanded(next);
      if (node.children || !kernel || !node.variablesReference) return;
      const stored = pagesRef.current.get(pk);
      await loadNodePage(node, stored?.start ?? 0, stored?.pageSize ?? DEFAULT_PAGE_SIZE);
    },
    [kernel, loadNodePage],
  );

  const runExpandAll = useCallback(
    async (start: ReadyVariablesState) => {
      if (!kernel) return;
      const run = ++expandRunRef.current;
      const snap = committedSnapRef.current;
      const alive = () => run === expandRunRef.current && snap === committedSnapRef.current;
      expandActivityRef.current++;
      expandingAllRef.current = true;
      setExpandingAll(true);
      try {
        const visited = expandVisitedRef.current;
        let level = expandAllRoots(start);
        for (let depth = 0; depth < EXPAND_ALL_DEPTH && level.length > 0; depth++) {
          const next: VariableNode[] = [];
          for (const node of level) {
            if (!alive()) return;
            if (!node.variablesReference) continue;
            const pk = key(node.path);
            // This press walked the row and it is shut now: the person closed it
            // (#1431). Leave it shut and don't descend.
            if (visited.has(pk) && !expandedRef.current.has(pk)) continue;
            let children = node.children;
            const fetched = expandFetchedRef.current;
            if (!children && !fetched.has(pk) && fetched.size >= EXPAND_ALL_BUDGET) continue;
            visited.add(pk);
            if (!expandedRef.current.has(pk)) {
              const nextExpanded = new Set(expandedRef.current);
              nextExpanded.add(pk);
              expandedRef.current = nextExpanded;
              setExpanded(nextExpanded);
            }
            if (!children) {
              fetched.add(pk);
              const stored = pagesRef.current.get(pk);
              children = await loadNodePage(
                node,
                stored?.start ?? 0,
                stored?.pageSize ?? DEFAULT_PAGE_SIZE,
              );
              if (!children || !alive()) return;
            }
            next.push(...children);
          }
          level = next;
        }
      } finally {
        if (run === expandRunRef.current) {
          expandingAllRef.current = false;
          setExpandingAll(false);
        }
      }
    },
    [kernel, loadNodePage],
  );
  expandAllRef.current = runExpandAll;

  const expandAll = useCallback(async () => {
    const start = stateRef.current;
    if (start.kind !== 'ready') return;
    expandVisitedRef.current = new Set();
    expandFetchedRef.current = new Set();
    await runExpandAll(start);
  }, [runExpandAll]);

  const collapseAll = useCallback(() => {
    stopExpandAll();
    const kept = new Set([...expandedRef.current].filter(isUnderEvalRoot));
    if (kept.size === expandedRef.current.size) return;
    expandedRef.current = kept;
    setExpanded(kept);
  }, [stopExpandAll]);

  const setPage = useCallback(
    async (node: VariableNode, start: number, pageSize?: number) => {
      const pk = key(node.path);
      const size =
        pageSize ?? pagesRef.current.get(pk)?.pageSize ?? node.page?.pageSize ?? DEFAULT_PAGE_SIZE;
      await loadNodePage(node, start, size);
    },
    [loadNodePage],
  );

  const focus = useCallback(
    async (path: string[], node?: VariableNode) => {
      if (isSyntheticVariablePath(path)) return;
      cancelCollectionFilterTimer();
      const prevFocus = focusPathRef.current;
      const prevKey = prevFocus.length > 0 ? key(prevFocus) : null;
      const nextKey = path.length > 0 ? key(path) : null;
      const focusChanged = prevKey !== nextKey;

      focusPathRef.current = path;
      let nextQuery = queryRef.current;
      if (focusChanged) {
        stopExpandAll();
        queryVersionRef.current++;
        nextQuery = {
          ...queryRef.current,
          collectionFilter: '',
          collectionSortBy: 'natural',
          collectionSortDir: 'asc',
        };
        queryRef.current = nextQuery;
      }

      let reloadTarget = false;
      const nodesToReload: VariableNode[] = [];
      const pathsToClear: string[][] = [];
      if (focusChanged) {
        const current = stateRef.current;
        for (const [fk, fpath] of [...filteredPathsRef.current.entries()]) {
          // Keep filtered ancestors intact while drilling deeper into their subtree.
          if (isStrictAncestorKey(fk, nextKey)) continue;
          filteredPathsRef.current.delete(fk);
          pagesRef.current.delete(fk);
          if (fk === nextKey) {
            reloadTarget = true;
          } else if (current.kind === 'ready' && expandedRef.current.has(fk)) {
            const ancNode = nodeAt(current.variables, fpath);
            if (ancNode) nodesToReload.push(ancNode);
          } else {
            pathsToClear.push(fpath);
          }
        }
      }

      setState(s => {
        if (s.kind !== 'ready') return s;
        let variables = s.variables;
        for (const fpath of pathsToClear) {
          variables = withNode(variables, fpath, n => ({
            ...n,
            children: undefined,
            page: undefined,
          }));
        }
        return { ...s, variables, focusPath: path, query: nextQuery };
      });

      for (const ancNode of nodesToReload) {
        void loadNodePage(ancNode, 0, DEFAULT_PAGE_SIZE, undefined);
      }

      if (!path.length) return;
      const target =
        node ??
        (reloadTarget && stateRef.current.kind === 'ready'
          ? nodeAt(stateRef.current.variables, path)
          : undefined);
      if (!target || !target.variablesReference) return;
      if (target.children && !reloadTarget) return;
      const pk = key(target.path);
      const stored = pagesRef.current.get(pk);
      await loadNodePage(target, stored?.start ?? 0, stored?.pageSize ?? DEFAULT_PAGE_SIZE);
    },
    [loadNodePage, cancelCollectionFilterTimer, stopExpandAll],
  );

  const setRootFilter = useCallback(
    (rootFilter: string) => {
      stopExpandAll();
      const nextQuery = { ...queryRef.current, rootFilter };
      queryRef.current = nextQuery;
      setState(s => (s.kind === 'ready' ? { ...s, query: nextQuery } : s));
    },
    [stopExpandAll],
  );

  const setRootSort = useCallback(
    (rootSort: RootSort) => {
      stopExpandAll();
      const nextQuery = { ...queryRef.current, rootSort };
      queryRef.current = nextQuery;
      setState(s => (s.kind === 'ready' ? { ...s, query: nextQuery } : s));
    },
    [stopExpandAll],
  );

  const setHideFunctions = useCallback((hide: boolean) => {
    setHideFunctionsEnabled(hide);
  }, []);

  const fetchFocusedWithCurrentQuery = useCallback(() => {
    const current = stateRef.current;
    const activeFocus = focusPathRef.current;
    if (current.kind !== 'ready' || !activeFocus.length) return;
    const focused = nodeAt(current.variables, activeFocus);
    if (!focused?.variablesReference) return;
    const fk = key(focused.path);
    const pageSize =
      pagesRef.current.get(fk)?.pageSize ?? focused.page?.pageSize ?? DEFAULT_PAGE_SIZE;
    pagesRef.current.set(fk, { start: 0, pageSize });
    void loadNodePage(focused, 0, pageSize);
  }, [loadNodePage]);

  const setCollectionFilter = useCallback(
    (collectionFilter: string) => {
      stopExpandAll();
      cancelCollectionFilterTimer();
      queryVersionRef.current++;
      const nextQuery = { ...queryRef.current, collectionFilter };
      queryRef.current = nextQuery;
      setState(s => (s.kind === 'ready' ? { ...s, query: nextQuery } : s));
      if (!capabilitiesRef.current.filter || !focusPathRef.current.length) return;
      collectionFilterTimerRef.current = setTimeout(() => {
        collectionFilterTimerRef.current = null;
        fetchFocusedWithCurrentQuery();
      }, COLLECTION_FILTER_DEBOUNCE_MS);
    },
    [cancelCollectionFilterTimer, fetchFocusedWithCurrentQuery, stopExpandAll],
  );

  const setCollectionSort = useCallback(
    (collectionSortBy: CollectionSortBy, collectionSortDir: SortDir = 'asc') => {
      stopExpandAll();
      cancelCollectionFilterTimer();
      queryVersionRef.current++;
      const nextQuery = { ...queryRef.current, collectionSortBy, collectionSortDir };
      queryRef.current = nextQuery;
      setState(s => (s.kind === 'ready' ? { ...s, query: nextQuery } : s));
      if (!capabilitiesRef.current.sort || !focusPathRef.current.length) return;
      fetchFocusedWithCurrentQuery();
    },
    [cancelCollectionFilterTimer, fetchFocusedWithCurrentQuery, stopExpandAll],
  );

  const evaluate = useCallback(
    async (expression: string) => {
      const trimmed = expression.trim();
      if (!trimmed || !kernel) return;
      if (!capabilitiesRef.current.pureEvaluate) {
        const unsupported: EvalState = {
          kind: 'error',
          expression: trimmed,
          message: 'Read-only expression evaluation is not supported by this kernel.',
          sideEffect: false,
        };
        evalStateRef.current = unsupported;
        setState(s => (s.kind === 'ready' ? { ...s, evalState: unsupported } : s));
        return;
      }

      setHistory(prev => {
        if (prev[prev.length - 1] === trimmed) return prev;
        const next = [...prev, trimmed];
        return next.length > MAX_HISTORY ? next.slice(next.length - MAX_HISTORY) : next;
      });

      const seq = ++evalSeqRef.current;
      const snapKernel = kernel;
      const loading: EvalState = { kind: 'loading', expression: trimmed };
      evalStateRef.current = loading;
      setState(s => (s.kind === 'ready' ? { ...s, evalState: loading } : s));

      const res = await evaluateReadOnly(kernel, trimmed);
      if (seq !== evalSeqRef.current || lastKernelRef.current !== snapKernel) return;

      const cleanedExpanded = dropPathsUnder(expandedRef.current, EVAL_PATH_ROOT);
      if (cleanedExpanded !== expandedRef.current) {
        expandedRef.current = cleanedExpanded;
        setExpanded(cleanedExpanded);
      }
      deleteMapKeysUnder(pagesRef.current, EVAL_PATH_ROOT);
      deleteMapKeysUnder(nodeSeqRef.current, EVAL_PATH_ROOT);

      const nextEval: EvalState = res.ok
        ? {
            kind: 'result',
            expression: trimmed,
            node: { ...res.variable, path: [EVAL_PATH_ROOT] },
          }
        : {
            kind: 'error',
            expression: trimmed,
            message: res.message,
            ...(res.hint ? { hint: res.hint } : {}),
            sideEffect: res.sideEffect,
          };
      evalStateRef.current = nextEval;
      setState(s => (s.kind === 'ready' ? { ...s, evalState: nextEval } : s));
    },
    [kernel],
  );

  const dismissEval = useCallback(() => {
    evalSeqRef.current++;
    evalStateRef.current = null;
    const cleanedExpanded = dropPathsUnder(expandedRef.current, EVAL_PATH_ROOT);
    if (cleanedExpanded !== expandedRef.current) {
      expandedRef.current = cleanedExpanded;
      setExpanded(cleanedExpanded);
    }
    deleteMapKeysUnder(pagesRef.current, EVAL_PATH_ROOT);
    deleteMapKeysUnder(nodeSeqRef.current, EVAL_PATH_ROOT);
    setState(s => (s.kind === 'ready' ? { ...s, evalState: null } : s));
  }, []);

  const pinExpression = useCallback(
    async (expression: string): Promise<PinResult> => {
      const trimmed = expression.trim();
      if (!trimmed || !kernel || !capabilitiesRef.current.pureEvaluate) return 'unsupported';
      const existing = pinnedRef.current.find(p => p.expression === trimmed);
      if (existing && !existing.error && existing.node) return 'pinned';
      if (!existing && pinnedRef.current.length >= MAX_PINNED) return 'limit';

      const id = existing ? existing.id : String(++pinIdRef.current);
      const seq = ++nextPinSeqRef.current;
      pinSeqRef.current.set(id, seq);
      const snapKernel = kernel;

      const nextList: PinnedExpression[] = existing
        ? pinnedRef.current.map(p => (p.id === id ? { ...p, loading: true } : p))
        : [...pinnedRef.current, { id, expression: trimmed, loading: true }];
      pinnedRef.current = nextList;
      setState(s => (s.kind === 'ready' ? { ...s, pinned: nextList } : s));

      const res = await evaluateReadOnly(kernel, trimmed);
      if (lastKernelRef.current !== snapKernel || !pinnedRef.current.some(p => p.id === id)) {
        return 'dropped';
      }
      // A newer request for this pin (a retry, or an idle refresh) owns it now:
      // the pin exists and that request's reply is the one that commits.
      if (pinSeqRef.current.get(id) !== seq) return 'superseded';

      const rootSegment = `${PIN_PATH_PREFIX}${id}`;
      const updated: PinnedExpression = res.ok
        ? { id, expression: trimmed, node: { ...res.variable, path: [rootSegment] } }
        : {
            id,
            expression: trimmed,
            error: res.message,
            ...(res.hint ? { hint: res.hint } : {}),
            sideEffect: res.sideEffect,
          };
      const committed = pinnedRef.current.map(p => (p.id === id ? updated : p));
      pinnedRef.current = committed;
      setState(s => (s.kind === 'ready' ? { ...s, pinned: committed } : s));
      return 'pinned';
    },
    [kernel],
  );

  const unpinExpression = useCallback((id: string): boolean => {
    if (!pinnedRef.current.some(p => p.id === id)) return false;
    pinSeqRef.current.delete(id);
    const rootSegment = `${PIN_PATH_PREFIX}${id}`;
    const cleanedExpanded = dropPathsUnder(expandedRef.current, rootSegment);
    if (cleanedExpanded !== expandedRef.current) {
      expandedRef.current = cleanedExpanded;
      setExpanded(cleanedExpanded);
    }
    deleteMapKeysUnder(pagesRef.current, rootSegment);
    deleteMapKeysUnder(nodeSeqRef.current, rootSegment);
    const nextList = pinnedRef.current.filter(p => p.id !== id);
    pinnedRef.current = nextList;
    setState(s => (s.kind === 'ready' ? { ...s, pinned: nextList } : s));
    return true;
  }, []);

  const isExpanded = useCallback((node: VariableNode) => expanded.has(key(node.path)), [expanded]);

  return {
    state,
    expanded: isExpanded,
    history,
    toggle,
    expandAll,
    collapseAll,
    expandingAll,
    setPage,
    focus,
    setRootFilter,
    setRootSort,
    setHideFunctions,
    setCollectionFilter,
    setCollectionSort,
    evaluate,
    dismissEval,
    pinExpression,
    unpinExpression,
    refresh: load,
    /** Bumped whenever the rows are replaced (a refresh commits) or the kernel changes. */
    snapshot: committedSnapRef,
  };
}

/** The node at `path` in `nodes`, or undefined. Pure. */
export function nodeAt(nodes: VariableNode[], path: string[]): VariableNode | undefined {
  if (!path.length) return undefined;
  const node = nodes.find(n => n.name === path[0]);
  if (!node || path.length === 1) return node;
  return nodeAt(node.children ?? [], path.slice(1));
}

/** `nodes` with the node at `path` transformed by `update`. Pure. */
export function withNode(
  nodes: VariableNode[],
  path: string[],
  update: (node: VariableNode) => VariableNode,
): VariableNode[] {
  return nodes.map(n => {
    if (n.name !== path[0]) return n;
    if (path.length === 1) return update(n);
    return { ...n, children: withNode(n.children ?? [], path.slice(1), update) };
  });
}

/** `nodes` with the node at `path` given `children`. Pure. */
export function withChildren(
  nodes: VariableNode[],
  path: string[],
  children: VariableNode[],
): VariableNode[] {
  return withNode(nodes, path, n => ({ ...n, children }));
}

export { NO_INSPECTOR_CAPABILITIES };
