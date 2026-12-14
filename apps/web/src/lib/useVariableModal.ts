import { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import {
  type CollectionSortBy,
  type DebugKernel,
  type ExtractedRichContent,
  type InspectorCapabilities,
  MODAL_DEFAULT_PAGE_SIZE,
  type SortDir,
  type Variable,
  type VariableModalView,
  childVariablesPage,
  defaultModalView,
  evaluateReadOnly,
  extractRichContent,
  filterAndSortCollectionClient,
  inspectVariables,
  isSyntheticVariablePath,
  isTabularVariable,
  modalViewAvailability,
  richInspectVariable,
  variableTotal,
} from './variables';
import { stripAnsi } from './ansi';
import { fetchVariableCopyText } from './variable-copy';
import { messageOf } from './problems';
import {
  type VariableNode,
  type VariablePageInfo,
  nonPagingKernels,
  withNode,
} from './useVariables';

const FILTER_DEBOUNCE_MS = 150;
const MAX_WALK_PAGES = 20;
const NOT_DEFINED_RE =
  /\b(?:ReferenceError|NameError|KeyError|AttributeError)\b|is not defined\b|Cannot read propert/i;
const key = (path: readonly string[]) => path.join('\u0000');

export type ModalPageInfo = VariablePageInfo & {
  /** True when the kernel did not report an exact total and more pages may exist. */
  hasMore: boolean;
  /** True when `total` is an exact known total (vs lower-bound estimate). */
  totalKnown: boolean;
};

/**
 * What a trail level looked like when the user drilled in from it, so a breadcrumb can
 * return to the same page, filter, sort, view and scroll position (#1135).
 */
export type ModalLevelState = {
  start: number;
  pageSize: number;
  /** One past the last index shown on that page, for the breadcrumb's range label. */
  end: number;
  filter: string;
  sortBy: CollectionSortBy;
  sortDir: SortDir;
  view: VariableModalView;
  /**
   * Whether the person chose `view` (a view button) rather than the app, so a restore keeps a
   * chosen Raw but may still move an app-chosen view to Table (#1252).
   */
  viewPicked: boolean;
  scrollTop: number;
  /**
   * The row (its path key) that was drilled from, at this level's top. When Tree branches
   * were open, the restored list is shorter, so the restore scrolls this row into view
   * instead of applying `scrollTop`.
   */
  anchor: string | null;
  branchesOpen: boolean;
};

/** Where to put the list once a restored level's page has rendered. */
export type ModalPendingScroll = { top: number; anchor: string | null };

type FetchPageResult = {
  children: VariableNode[];
  page: ModalPageInfo;
  /** True when reply looks like an evicted cdp-kernel ref (`{ variables: [] }` with no total metadata). */
  possiblyEvicted: boolean;
};

function richInspectName(
  target: Variable,
  trailLength: number,
  rootPath: readonly string[],
): string {
  const evalName = target.evaluateName?.trim();
  if (evalName) return evalName;
  if (trailLength === 1 && rootPath.length === 1 && !isSyntheticVariablePath(rootPath)) {
    return target.name.trim();
  }
  return '';
}

async function fetchModalNodePage(
  kernel: DebugKernel,
  parent: Variable,
  parentPath: string[],
  start: number,
  pageSize: number,
  queryOpts?: { query?: string; sortBy?: CollectionSortBy; sortDir?: SortDir },
): Promise<FetchPageResult> {
  const safeSize = Math.max(1, Math.floor(pageSize));
  const rawStart = Math.max(0, Math.floor(start));
  const isFiltered = Boolean(queryOpts?.query?.trim());
  const fallbackTotal = isFiltered ? undefined : variableTotal(parent);
  const reqStart =
    fallbackTotal !== undefined
      ? fallbackTotal <= 0
        ? 0
        : rawStart >= fallbackTotal
          ? Math.floor((fallbackTotal - 1) / safeSize) * safeSize
          : rawStart
      : rawStart;
  const reply = await childVariablesPage(kernel, parent.variablesReference, {
    start: reqStart,
    count: safeSize,
    ...queryOpts,
  });
  if (reply.variables.length > safeSize) nonPagingKernels.add(kernel);
  const clientSlice = nonPagingKernels.has(kernel) || reply.variables.length > safeSize;
  const total = reply.totalMatched ?? reply.total ?? fallbackTotal;
  const unfilteredTotal =
    isFiltered && reply.total !== undefined && reply.totalMatched !== undefined
      ? reply.total
      : undefined;

  if (
    !clientSlice &&
    reply.variables.length === 0 &&
    reqStart > 0 &&
    total !== undefined &&
    total <= reqStart
  ) {
    const clampedStart = total <= 0 ? 0 : Math.floor((total - 1) / safeSize) * safeSize;
    if (clampedStart !== reqStart) {
      const retry = await childVariablesPage(kernel, parent.variablesReference, {
        start: clampedStart,
        count: safeSize,
        ...queryOpts,
      });
      if (retry.variables.length > safeSize) nonPagingKernels.add(kernel);
      const retryClientSlice = nonPagingKernels.has(kernel) || retry.variables.length > safeSize;
      const retryTotal = retry.totalMatched ?? retry.total ?? total;
      const retryUnfiltered =
        isFiltered && retry.total !== undefined && retry.totalMatched !== undefined
          ? retry.total
          : unfilteredTotal;
      const retryPossiblyEvicted =
        !retryClientSlice &&
        retry.variables.length === 0 &&
        retry.total === undefined &&
        retry.totalMatched === undefined;
      return buildModalPage(
        parentPath,
        retry.variables,
        clampedStart,
        safeSize,
        retryTotal,
        retryUnfiltered,
        retry.truncated,
        retryClientSlice,
        retryPossiblyEvicted,
      );
    }
  }

  const possiblyEvicted =
    !clientSlice &&
    reply.variables.length === 0 &&
    reply.total === undefined &&
    reply.totalMatched === undefined;

  return buildModalPage(
    parentPath,
    reply.variables,
    reqStart,
    safeSize,
    total,
    unfilteredTotal,
    reply.truncated,
    clientSlice,
    possiblyEvicted,
  );
}

function buildModalPage(
  parentPath: string[],
  variables: Variable[],
  reqStart: number,
  safeSize: number,
  total: number | undefined,
  unfilteredTotal: number | undefined,
  truncated: boolean | undefined,
  clientSlice: boolean,
  possiblyEvicted: boolean,
): FetchPageResult {
  let shown: Variable[];
  let actualStart = reqStart;
  let actualTotal = total;
  let totalKnown = total !== undefined;
  if (clientSlice) {
    actualTotal = variables.length;
    totalKnown = true;
    if (variables.length === 0) {
      actualStart = 0;
    } else if (actualStart >= variables.length) {
      actualStart = Math.floor((variables.length - 1) / safeSize) * safeSize;
    }
    shown = variables.slice(actualStart, actualStart + safeSize);
  } else {
    shown = variables;
    if (actualTotal === undefined) {
      actualTotal = actualStart + shown.length;
      if (shown.length < safeSize) totalKnown = true;
    }
  }
  const hasMore = totalKnown ? actualStart + shown.length < actualTotal : shown.length >= safeSize;
  const children: VariableNode[] = shown.map(v => ({ ...v, path: [...parentPath, v.name] }));
  const page: ModalPageInfo = {
    start: actualStart,
    pageSize: safeSize,
    count: shown.length,
    total: actualTotal,
    ...(unfilteredTotal !== undefined ? { unfilteredTotal } : {}),
    ...(truncated || (!totalKnown && hasMore) ? { truncated: true } : {}),
    hasMore,
    totalKnown,
  };
  return { children, page, possiblyEvicted };
}

async function findChildByName(
  kernel: DebugKernel,
  parentRef: number,
  name: string,
  useFilter: boolean,
  session: number,
  sessionSeqRef: { current: number },
): Promise<Variable | undefined> {
  if (useFilter) {
    const filtered = await childVariablesPage(kernel, parentRef, {
      start: 0,
      count: MODAL_DEFAULT_PAGE_SIZE,
      query: name,
    });
    if (session !== sessionSeqRef.current) return undefined;
    const hit = filtered.variables.find(v => v.name === name);
    if (hit) return hit;
  }
  let start = 0;
  for (let p = 0; p < MAX_WALK_PAGES; p++) {
    const kids = await childVariablesPage(kernel, parentRef, {
      start,
      count: MODAL_DEFAULT_PAGE_SIZE,
    });
    if (session !== sessionSeqRef.current) return undefined;
    if (kids.variables.length > MODAL_DEFAULT_PAGE_SIZE) {
      nonPagingKernels.add(kernel);
    }
    const hit = kids.variables.find(v => v.name === name);
    if (hit) return hit;
    if (nonPagingKernels.has(kernel)) return undefined;
    if (kids.variables.length === 0 || kids.variables.length < MODAL_DEFAULT_PAGE_SIZE) {
      return undefined;
    }
    start += kids.variables.length;
    const total = kids.totalMatched ?? kids.total;
    if (total !== undefined && start >= total) return undefined;
  }
  return undefined;
}

export type ModalFallbackMode = 'both' | 'filter' | 'sort' | null;

export type UseVariableModalOptions = {
  kernel: DebugKernel | undefined;
  capabilities: InspectorCapabilities;
  initialVariable: Variable;
  rootPath: readonly string[];
};

/**
 * Independent state machine for the Phase 4 expanded variable modal viewer (#1105).
 * Manages breadcrumb drill-in, wider paging (100 default; 50/100/250), server-side
 * or client-fallback filtering/sorting, Tree inline expansion, lazy `richInspectVariables`
 * loading, and live refresh isolated from the sidebar's `useVariables` state.
 */
export function useVariableModal({
  kernel,
  capabilities,
  initialVariable,
  rootPath,
}: UseVariableModalOptions) {
  const [trail, setTrailState] = useState<Variable[]>(() => [initialVariable]);
  const [view, setViewState] = useState<VariableModalView>(() => defaultModalView(initialVariable));
  const [filter, setFilterState] = useState('');
  const [sortBy, setSortByState] = useState<CollectionSortBy>('natural');
  const [sortDir, setSortDirState] = useState<SortDir>('asc');
  const [pageSize, setPageSizeState] = useState<number>(MODAL_DEFAULT_PAGE_SIZE);
  const [items, setItems] = useState<VariableNode[]>([]);
  const [page, setPage] = useState<ModalPageInfo | null>(null);
  const [loading, setLoading] = useState(false);
  const [refreshing, setRefreshing] = useState(false);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [expanded, setExpanded] = useState<Set<string>>(() => new Set());
  const [richStatus, setRichStatus] = useState<'idle' | 'loading' | 'ready'>('idle');
  const [richContent, setRichContent] = useState<ExtractedRichContent>(() =>
    extractRichContent(null, initialVariable.value),
  );

  // Saved state per trail level, indexed like `trail`; the active (last) level has none.
  const [levelStates, setLevelStatesState] = useState<ModalLevelState[]>([]);
  // Scroll offset to apply once a restored level's page has rendered.
  const [pendingScroll, setPendingScroll] = useState<ModalPendingScroll | null>(null);

  const active = trail[trail.length - 1] ?? initialVariable;
  const activeRef = useRef(active);
  activeRef.current = active;
  const trailRef = useRef(trail);
  trailRef.current = trail;
  const viewRef = useRef(view);
  viewRef.current = view;
  const filterRef = useRef(filter);
  filterRef.current = filter;
  const sortByRef = useRef(sortBy);
  sortByRef.current = sortBy;
  const sortDirRef = useRef(sortDir);
  sortDirRef.current = sortDir;
  const pageSizeRef = useRef(pageSize);
  pageSizeRef.current = pageSize;
  const expandedRef = useRef(expanded);
  expandedRef.current = expanded;
  const pageRef = useRef(page);
  pageRef.current = page;
  const levelStatesRef = useRef(levelStates);
  levelStatesRef.current = levelStates;

  const setLevelStates = useCallback((next: ModalLevelState[]) => {
    levelStatesRef.current = next;
    setLevelStatesState(next);
  }, []);

  const setTrail = useCallback((next: Variable[] | ((prev: Variable[]) => Variable[])) => {
    const resolved = typeof next === 'function' ? next(trailRef.current) : next;
    trailRef.current = resolved;
    activeRef.current = resolved[resolved.length - 1] ?? activeRef.current;
    setTrailState(resolved);
  }, []);

  const setView = useCallback(
    (next: VariableModalView | ((prev: VariableModalView) => VariableModalView)) => {
      const resolved = typeof next === 'function' ? next(viewRef.current) : next;
      viewRef.current = resolved;
      setViewState(resolved);
    },
    [],
  );

  // True once the person chose the view at the current level (a view button, or a breadcrumb
  // restore of a level where they had). `loadRich` only switches to Table on its own while
  // this is false, and clears it when it has to leave the view because it became unavailable.
  const viewPickedRef = useRef(false);
  const pickView = useCallback(
    (next: VariableModalView | ((prev: VariableModalView) => VariableModalView)) => {
      viewPickedRef.current = true;
      setView(next);
    },
    [setView],
  );

  const sessionSeqRef = useRef(0);
  const pageSeqRef = useRef(0);
  const nextTreeSeqRef = useRef(0);
  const treeSeqRef = useRef<Map<string, number>>(new Map());
  const treePagesRef = useRef<Map<string, { start: number; pageSize: number }>>(new Map());
  const richSeqRef = useRef(0);
  const richLoadedForSeqRef = useRef(-1);
  const richStatusRef = useRef(richStatus);
  richStatusRef.current = richStatus;
  const richContentRef = useRef(richContent);
  richContentRef.current = richContent;
  // The text Copy fetched for a session, so two clicks before it arrives make one request.
  const copyFetchRef = useRef<{ session: number; promise: Promise<string | null> } | null>(null);
  // Per-row Copy fetches (#1304), keyed by the row's inspect name; replaced when the session changes.
  const nodeCopyRef = useRef<{ session: number; byName: Map<string, Promise<string | null>> }>({
    session: 0,
    byName: new Map(),
  });
  const mountedRef = useRef(true);
  useEffect(() => {
    mountedRef.current = true;
    return () => {
      mountedRef.current = false;
    };
  }, []);
  const filterTimerRef = useRef<ReturnType<typeof setTimeout> | null>(null);

  const cancelFilterTimer = useCallback(() => {
    if (filterTimerRef.current !== null) {
      clearTimeout(filterTimerRef.current);
      filterTimerRef.current = null;
    }
  }, []);

  useEffect(() => () => cancelFilterTimer(), [cancelFilterTimer]);

  const serverQueryFor = useCallback(
    (q: string, by: CollectionSortBy, dir: SortDir) => {
      const trimmed = q.trim();
      const useFilter = capabilities.filter && trimmed.length > 0;
      const useSort = capabilities.sort && by !== 'natural';
      if (!useFilter && !useSort) return undefined;
      return {
        ...(useFilter ? { query: trimmed } : {}),
        ...(useSort ? { sortBy: by, sortDir: dir } : {}),
      };
    },
    [capabilities.filter, capabilities.sort],
  );

  const loadPage = useCallback(
    async (
      target: Variable,
      nextStart: number,
      nextSize: number,
      q: string,
      by: CollectionSortBy,
      dir: SortDir,
      sessionSeq: number,
    ) => {
      if (!kernel || target.variablesReference <= 0) {
        setItems([]);
        setPage(null);
        setLoading(false);
        return;
      }
      const seq = ++pageSeqRef.current;
      treeSeqRef.current.clear();
      treePagesRef.current.clear();
      expandedRef.current = new Set();
      setExpanded(new Set());
      setLoading(true);
      setError(null);
      const queryOpts = serverQueryFor(q, by, dir);

      const recoverAndRetry = async (): Promise<FetchPageResult | null> => {
        if (!capabilities.pureEvaluate || !target.evaluateName?.trim()) return null;
        const recovered = await evaluateReadOnly(kernel, target.evaluateName);
        if (sessionSeq !== sessionSeqRef.current || seq !== pageSeqRef.current) return null;
        if (!recovered.ok || recovered.variable.variablesReference <= 0) return null;
        const freshTarget: Variable = {
          ...recovered.variable,
          name: target.name,
          evaluateName: target.evaluateName,
        };
        setTrail(prev => (prev.length > 0 ? [...prev.slice(0, -1), freshTarget] : [freshTarget]));
        return fetchModalNodePage(kernel, freshTarget, [], nextStart, nextSize, queryOpts);
      };

      try {
        const res = await fetchModalNodePage(kernel, target, [], nextStart, nextSize, queryOpts);
        if (sessionSeq !== sessionSeqRef.current || seq !== pageSeqRef.current) return;
        // cdp-kernel returns `{ variables: [] }` with no total metadata when a
        // variablesReference was evicted rather than failing the DAP request.
        if (res.possiblyEvicted && capabilities.pureEvaluate && target.evaluateName?.trim()) {
          try {
            const retry = await recoverAndRetry();
            if (sessionSeq !== sessionSeqRef.current || seq !== pageSeqRef.current) return;
            if (retry) {
              setItems(retry.children);
              setPage(retry.page);
              setLoading(false);
              return;
            }
          } catch (retryErr) {
            if (sessionSeq !== sessionSeqRef.current || seq !== pageSeqRef.current) return;
            setError(messageOf(retryErr));
            setLoading(false);
            return;
          }
        }
        setItems(res.children);
        setPage(res.page);
        setLoading(false);
      } catch (e) {
        if (sessionSeq !== sessionSeqRef.current || seq !== pageSeqRef.current) return;
        // Self-heal if an ancestor or eval-group reference was evicted and rejected.
        if (capabilities.pureEvaluate && target.evaluateName?.trim()) {
          try {
            const retry = await recoverAndRetry();
            if (sessionSeq !== sessionSeqRef.current || seq !== pageSeqRef.current) return;
            if (retry) {
              setItems(retry.children);
              setPage(retry.page);
              setLoading(false);
              return;
            }
          } catch (retryErr) {
            if (sessionSeq !== sessionSeqRef.current || seq !== pageSeqRef.current) return;
            setError(messageOf(retryErr));
            setLoading(false);
            return;
          }
        }
        setError(messageOf(e));
        setLoading(false);
      }
    },
    [kernel, capabilities.pureEvaluate, serverQueryFor, setTrail],
  );

  const loadRich = useCallback(
    async (target: Variable, trailLength: number, sessionSeq: number) => {
      const seq = ++richSeqRef.current;
      richLoadedForSeqRef.current = sessionSeq;
      const inspectName = richInspectName(target, trailLength, rootPath);
      if (!kernel || !inspectName) {
        setRichContent(extractRichContent(null, target.value));
        setRichStatus('ready');
        if (!modalViewAvailability(target, false)[viewRef.current]) {
          viewPickedRef.current = false;
          setView('raw');
        }
        return;
      }
      setRichStatus('loading');
      const bundle = await richInspectVariable(kernel, inspectName);
      if (sessionSeq !== sessionSeqRef.current || seq !== richSeqRef.current) return;
      const extracted = extractRichContent(bundle, target.value);
      setRichContent(extracted);
      setRichStatus('ready');
      // A view that is gone (Table with no table in the new bundle, Tree on a value that
      // is no longer expandable) means the person's pick of it no longer applies, so a
      // table can still take over below, and a later table may switch back to Table.
      const available = modalViewAvailability(target, Boolean(extracted.tableResource));
      if (!available[viewRef.current]) viewPickedRef.current = false;
      // A value that is not expandable (a `jupyter.table`) opens in Raw before its bundle
      // arrives; once the bundle has a DataResource table, show it unless the person chose.
      if (
        extracted.tableResource &&
        viewRef.current !== 'table' &&
        !viewPickedRef.current &&
        target.variablesReference <= 0
      ) {
        setView('table');
      } else if (!available[viewRef.current]) {
        setView('raw');
      }
    },
    [kernel, rootPath, setView],
  );

  /**
   * The full plain text Copy puts on the clipboard, when the view's rich content is already
   * loaded for this session (Raw, or a tabular value's bundle); null otherwise (#1196).
   */
  const readyCopyText = useCallback((): string | null => {
    if (
      richStatusRef.current !== 'ready' ||
      richLoadedForSeqRef.current !== sessionSeqRef.current
    ) {
      return null;
    }
    return richContentRef.current.copyText;
  }, []);

  /**
   * The fetch behind both Copy paths (#1196, #1304): the bundle for `inspectName` as plain text,
   * `fallback` (the value's summary) when the bundle has no text. Resolves null when the session
   * changed or the dialog closed meanwhile, so nothing is copied. A failed fetch (no bundle) calls
   * `drop`, so the caller forgets the promise and the next Copy asks the kernel again.
   */
  const fetchCopyText = useCallback(
    (
      kernel: DebugKernel,
      inspectName: string,
      fallback: string,
      session: number,
      drop: () => void,
    ): Promise<string | null> =>
      fetchVariableCopyText(kernel, inspectName, fallback).then(({ text, found }) => {
        if (!mountedRef.current || session !== sessionSeqRef.current) return null;
        if (!found) drop();
        return text;
      }),
    [],
  );

  /**
   * The text Copy puts on the clipboard: the whole value as plain text in every view (#1196).
   * Uses the view's content when it is loaded; otherwise fetches the bundle itself, without
   * touching `richContent`, `richStatus` or the view, so copying never changes what the
   * dialog shows or races the view's own load. Resolves null when the session changed (a
   * drill-in, breadcrumb, refresh or close) while it fetched, so nothing is copied.
   */
  const copyTextForActive = useCallback((): Promise<string | null> => {
    const ready = readyCopyText();
    if (ready !== null) return Promise.resolve(ready);
    const session = sessionSeqRef.current;
    const cached = copyFetchRef.current;
    if (cached && cached.session === session) return cached.promise;
    const target = activeRef.current;
    const inspectName = richInspectName(target, trailRef.current.length, rootPath);
    if (!kernel || !inspectName) return Promise.resolve(stripAnsi(target.value));
    const promise: Promise<string | null> = fetchCopyText(
      kernel,
      inspectName,
      target.value,
      session,
      () => {
        if (copyFetchRef.current?.promise === promise) copyFetchRef.current = null;
      },
    );
    copyFetchRef.current = { session, promise };
    return promise;
  }, [kernel, rootPath, readyCopyText, fetchCopyText]);

  /**
   * The text a row's Copy puts on the clipboard: the row's whole value as plain text (#1304).
   * Fetches the row's bundle by its `evaluateName` without touching `richContent`,
   * `richStatus` or the view, once per row per session; a failed fetch is asked again by the
   * next Copy. A row the kernel can't name copies its summary. Resolves null when the session
   * changed or the dialog closed while it fetched, so nothing is copied.
   */
  const copyTextForNode = useCallback(
    (node: Variable): Promise<string | null> => {
      const inspectName = node.evaluateName?.trim() ?? '';
      if (!kernel || !inspectName) return Promise.resolve(stripAnsi(node.value));
      const session = sessionSeqRef.current;
      if (nodeCopyRef.current.session !== session) {
        nodeCopyRef.current = { session, byName: new Map() };
      }
      const { byName } = nodeCopyRef.current;
      const cached = byName.get(inspectName);
      if (cached) return cached;
      const promise: Promise<string | null> = fetchCopyText(
        kernel,
        inspectName,
        node.value,
        session,
        () => {
          if (byName.get(inspectName) === promise) byName.delete(inspectName);
        },
      );
      byName.set(inspectName, promise);
      return promise;
    },
    [kernel, fetchCopyText],
  );

  // Open / re-initialize when initialVariable or kernel changes.
  // When `capabilities.pureEvaluate` and `evaluateName` are available, also acquire an
  // eval-group ref so subsequent sidebar `inspectVariables` refreshes cannot invalidate it.
  useEffect(() => {
    cancelFilterTimer();
    const session = ++sessionSeqRef.current;
    pageSeqRef.current++;
    richSeqRef.current++;
    richLoadedForSeqRef.current = -1;
    viewPickedRef.current = false;
    treeSeqRef.current.clear();
    treePagesRef.current.clear();
    expandedRef.current = new Set();
    setExpanded(new Set());
    filterRef.current = '';
    sortByRef.current = 'natural';
    sortDirRef.current = 'asc';
    pageSizeRef.current = MODAL_DEFAULT_PAGE_SIZE;
    setFilterState('');
    setSortByState('natural');
    setSortDirState('asc');
    setPageSizeState(MODAL_DEFAULT_PAGE_SIZE);
    setError(null);
    setNotice(null);
    setItems([]);
    setPage(null);
    setLoading(Boolean(kernel && initialVariable.variablesReference > 0));
    setTrail([initialVariable]);
    setLevelStates([]);
    setPendingScroll(null);
    const initialView = defaultModalView(initialVariable);
    setView(initialView);
    setRichContent(extractRichContent(null, initialVariable.value));
    setRichStatus('idle');
    const eagerRich =
      initialView === 'raw' ||
      isTabularVariable(initialVariable) ||
      initialVariable.variablesReference <= 0;
    if (eagerRich) {
      // Reserve this session so the post-commit lazy effect doesn't fire a duplicate
      // `richInspectVariables` while `bootstrap()` awaits `evaluateReadOnly`.
      richLoadedForSeqRef.current = session;
    }

    let cancelled = false;
    const bootstrap = async () => {
      let target = initialVariable;
      if (
        kernel &&
        capabilities.pureEvaluate &&
        initialVariable.evaluateName?.trim() &&
        initialVariable.variablesReference > 0
      ) {
        const isolated = await evaluateReadOnly(kernel, initialVariable.evaluateName);
        if (cancelled || session !== sessionSeqRef.current) return;
        if (isolated.ok && isolated.variable.variablesReference > 0) {
          target = {
            ...isolated.variable,
            name: initialVariable.name,
            evaluateName: initialVariable.evaluateName,
          };
          setTrail([target]);
        }
      }
      if (cancelled || session !== sessionSeqRef.current) return;
      if (target.variablesReference > 0) {
        void loadPage(target, 0, MODAL_DEFAULT_PAGE_SIZE, '', 'natural', 'asc', session);
      } else {
        setLoading(false);
      }
      if (eagerRich || isTabularVariable(target) || target.variablesReference <= 0) {
        void loadRich(target, 1, session);
      }
    };
    void bootstrap();
    return () => {
      cancelled = true;
    };
    // Intentionally reset only on a newly opened root target or kernel change.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [kernel, initialVariable]);

  // Lazily load rich/raw representation when switching to Raw view (or Table for a tabular variable).
  useEffect(() => {
    if (view !== 'raw' && !(view === 'table' && isTabularVariable(activeRef.current))) return;
    if (richLoadedForSeqRef.current === sessionSeqRef.current) return;
    void loadRich(activeRef.current, trailRef.current.length, sessionSeqRef.current);
  }, [view, loadRich]);

  const navigateTo = useCallback(
    (nextTrail: Variable[], restore?: ModalLevelState) => {
      const target = nextTrail[nextTrail.length - 1];
      if (!target) return;
      cancelFilterTimer();
      const session = ++sessionSeqRef.current;
      pageSeqRef.current++;
      richSeqRef.current++;
      richLoadedForSeqRef.current = -1;
      viewPickedRef.current = restore?.viewPicked ?? false;
      treeSeqRef.current.clear();
      treePagesRef.current.clear();
      expandedRef.current = new Set();
      setExpanded(new Set());
      const nextFilter = restore?.filter ?? '';
      const nextSortBy = restore?.sortBy ?? 'natural';
      const nextSortDir = restore?.sortDir ?? 'asc';
      const nextSize = restore?.pageSize ?? pageSizeRef.current;
      filterRef.current = nextFilter;
      sortByRef.current = nextSortBy;
      sortDirRef.current = nextSortDir;
      pageSizeRef.current = nextSize;
      setFilterState(nextFilter);
      setSortByState(nextSortBy);
      setSortDirState(nextSortDir);
      setPageSizeState(nextSize);
      setError(null);
      setNotice(null);
      setItems([]);
      setPage(null);
      setTrail(nextTrail);
      setPendingScroll(
        !restore
          ? null
          : restore.branchesOpen && restore.anchor
            ? { top: 0, anchor: restore.anchor }
            : restore.scrollTop > 0
              ? { top: restore.scrollTop, anchor: null }
              : null,
      );
      const nextView = restore?.view ?? defaultModalView(target);
      setView(nextView);
      setRichContent(extractRichContent(null, target.value));
      setRichStatus('idle');
      if (target.variablesReference > 0) {
        void loadPage(
          target,
          restore?.start ?? 0,
          nextSize,
          nextFilter,
          nextSortBy,
          nextSortDir,
          session,
        );
      } else {
        setLoading(false);
      }
      if (nextView === 'raw' || isTabularVariable(target) || target.variablesReference <= 0) {
        void loadRich(target, nextTrail.length, session);
      }
    },
    [cancelFilterTimer, loadPage, loadRich, setTrail, setView],
  );

  const drillInto = useCallback(
    (child: Variable, scrollTop = 0) => {
      const level = trailRef.current.length - 1;
      const current = pageRef.current;
      const start = current?.start ?? 0;
      const childPath = (child as Partial<VariableNode>).path;
      const saved: ModalLevelState = {
        start,
        pageSize: pageSizeRef.current,
        end: start + (current?.count ?? 0),
        filter: filterRef.current,
        sortBy: sortByRef.current,
        sortDir: sortDirRef.current,
        view: viewRef.current,
        viewPicked: viewPickedRef.current,
        scrollTop: Math.max(0, scrollTop),
        anchor: childPath && childPath.length > 0 ? key(childPath.slice(0, 1)) : null,
        // Table never shows nested rows, so its saved offset stays exact.
        branchesOpen: viewRef.current === 'tree' && expandedRef.current.size > 0,
      };
      const states = levelStatesRef.current.slice(0, level);
      states[level] = saved;
      setLevelStates(states);
      navigateTo([...trailRef.current, child]);
    },
    [navigateTo, setLevelStates],
  );

  const jumpToBreadcrumb = useCallback(
    (index: number) => {
      if (index < 0 || index >= trailRef.current.length - 1) return;
      const restore = levelStatesRef.current[index];
      setLevelStates(levelStatesRef.current.slice(0, index));
      navigateTo(trailRef.current.slice(0, index + 1), restore);
    },
    [navigateTo, setLevelStates],
  );

  const consumePendingScroll = useCallback(() => setPendingScroll(null), []);

  const setFilter = useCallback(
    (next: string) => {
      cancelFilterTimer();
      setPendingScroll(null);
      filterRef.current = next;
      setFilterState(next);
      if (!capabilities.filter || activeRef.current.variablesReference <= 0) return;
      const session = sessionSeqRef.current;
      filterTimerRef.current = setTimeout(() => {
        filterTimerRef.current = null;
        if (session !== sessionSeqRef.current) return;
        void loadPage(
          activeRef.current,
          0,
          pageSizeRef.current,
          filterRef.current,
          sortByRef.current,
          sortDirRef.current,
          session,
        );
      }, FILTER_DEBOUNCE_MS);
    },
    [cancelFilterTimer, capabilities.filter, loadPage],
  );

  const setSort = useCallback(
    (by: CollectionSortBy, dir: SortDir = 'asc') => {
      cancelFilterTimer();
      setPendingScroll(null);
      sortByRef.current = by;
      sortDirRef.current = dir;
      setSortByState(by);
      setSortDirState(dir);
      if (!capabilities.sort || activeRef.current.variablesReference <= 0) return;
      void loadPage(
        activeRef.current,
        0,
        pageSizeRef.current,
        filterRef.current,
        by,
        dir,
        sessionSeqRef.current,
      );
    },
    [cancelFilterTimer, capabilities.sort, loadPage],
  );

  const cycleColumnSort = useCallback(
    (column: 'key' | 'value') => {
      if (sortByRef.current !== column) {
        setSort(column, 'asc');
      } else if (sortDirRef.current === 'asc') {
        setSort(column, 'desc');
      } else {
        setSort('natural', 'asc');
      }
    },
    [setSort],
  );

  const goToPage = useCallback(
    (nextStart: number, nextSize?: number) => {
      cancelFilterTimer();
      setPendingScroll(null);
      const size = Math.max(1, Math.floor(nextSize ?? pageSizeRef.current));
      const start =
        nextSize !== undefined && size !== pageSizeRef.current ? 0 : Math.max(0, nextStart);
      pageSizeRef.current = size;
      setPageSizeState(size);
      void loadPage(
        activeRef.current,
        start,
        size,
        filterRef.current,
        sortByRef.current,
        sortDirRef.current,
        sessionSeqRef.current,
      );
    },
    [cancelFilterTimer, loadPage],
  );

  const loadTreeNodePage = useCallback(
    async (node: VariableNode, start: number, nextSize: number) => {
      if (!kernel || node.variablesReference <= 0) return;
      const pk = key(node.path);
      const session = sessionSeqRef.current;
      const pageSeq = pageSeqRef.current;
      const seq = ++nextTreeSeqRef.current;
      treeSeqRef.current.set(pk, seq);
      setItems(prev => withNode(prev, node.path, n => ({ ...n, loading: true })));
      try {
        const { children, page: childPage } = await fetchModalNodePage(
          kernel,
          node,
          node.path,
          start,
          nextSize,
        );
        if (
          session !== sessionSeqRef.current ||
          pageSeq !== pageSeqRef.current ||
          treeSeqRef.current.get(pk) !== seq
        ) {
          return;
        }
        treePagesRef.current.set(pk, { start: childPage.start, pageSize: childPage.pageSize });
        setItems(prev =>
          withNode(prev, node.path, n => ({
            ...n,
            children,
            page: childPage,
            loading: false,
          })),
        );
      } catch (e) {
        if (
          session !== sessionSeqRef.current ||
          pageSeq !== pageSeqRef.current ||
          treeSeqRef.current.get(pk) !== seq
        ) {
          return;
        }
        setItems(prev => withNode(prev, node.path, n => ({ ...n, loading: false })));
        setError(messageOf(e));
      }
    },
    [kernel],
  );

  const toggleTreeNode = useCallback(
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
      if (node.children || !kernel || node.variablesReference <= 0) return;
      const stored = treePagesRef.current.get(pk);
      await loadTreeNodePage(node, stored?.start ?? 0, stored?.pageSize ?? pageSizeRef.current);
    },
    [kernel, loadTreeNodePage],
  );

  const setTreeNodePage = useCallback(
    async (node: VariableNode, start: number, nextSize?: number) => {
      const pk = key(node.path);
      const size =
        nextSize ??
        treePagesRef.current.get(pk)?.pageSize ??
        node.page?.pageSize ??
        pageSizeRef.current;
      await loadTreeNodePage(node, start, size);
    },
    [loadTreeNodePage],
  );

  const refresh = useCallback(async () => {
    if (!kernel) return;
    cancelFilterTimer();
    const session = ++sessionSeqRef.current;
    pageSeqRef.current++;
    richSeqRef.current++;
    richLoadedForSeqRef.current = -1;
    setRefreshing(true);
    setError(null);
    setNotice(null);
    setPendingScroll(null);

    const current = activeRef.current;
    let resolved: Variable | null = null;
    let nextTrail: Variable[] | null = null;
    let evalError: string | null = null;
    try {
      let needPathWalk = true;
      if (capabilities.pureEvaluate && current.evaluateName?.trim()) {
        const res = await evaluateReadOnly(kernel, current.evaluateName);
        if (session !== sessionSeqRef.current) return;
        if (res.ok) {
          resolved = {
            ...res.variable,
            name: current.name,
            evaluateName: current.evaluateName,
          };
          const priorAncestors = trailRef.current.slice(0, -1);
          const refreshedAncestors =
            priorAncestors.length > 0
              ? await Promise.all(
                  priorAncestors.map(async crumb => {
                    if (!crumb.evaluateName?.trim()) return crumb;
                    const anc = await evaluateReadOnly(kernel, crumb.evaluateName);
                    if (anc.ok) {
                      return {
                        ...anc.variable,
                        name: crumb.name,
                        evaluateName: crumb.evaluateName,
                      };
                    }
                    return crumb;
                  }),
                )
              : [];
          if (session !== sessionSeqRef.current) return;
          nextTrail = [...refreshedAncestors, resolved];
          needPathWalk = false;
        } else if (res.sideEffect) {
          evalError = res.message;
        } else if (NOT_DEFINED_RE.test(res.message)) {
          needPathWalk = false;
        } else {
          evalError = res.message;
          needPathWalk = false;
        }
      }
      if (needPathWalk && rootPath.length > 0 && !isSyntheticVariablePath(rootPath)) {
        const globals = await inspectVariables(kernel);
        if (session !== sessionSeqRef.current) return;
        let cursor = globals.find(v => v.name === rootPath[0]);
        for (let i = 1; i < rootPath.length && cursor; i++) {
          if (cursor.variablesReference <= 0) {
            cursor = undefined;
            break;
          }
          cursor = await findChildByName(
            kernel,
            cursor.variablesReference,
            rootPath[i]!,
            capabilities.filter,
            session,
            sessionSeqRef,
          );
          if (session !== sessionSeqRef.current) return;
        }
        if (cursor) {
          const rebuilt: Variable[] = [cursor];
          const drilledNames = trailRef.current.slice(1).map(v => v.name);
          let allFound = true;
          for (const seg of drilledNames) {
            if (!cursor || cursor.variablesReference <= 0) {
              allFound = false;
              break;
            }
            const child = await findChildByName(
              kernel,
              cursor.variablesReference,
              seg,
              capabilities.filter,
              session,
              sessionSeqRef,
            );
            if (session !== sessionSeqRef.current) return;
            if (!child) {
              allFound = false;
              break;
            }
            rebuilt.push(child);
            cursor = child;
          }
          if (allFound) {
            nextTrail = rebuilt;
            resolved = rebuilt[rebuilt.length - 1] ?? null;
          }
        }
      }
    } catch (e) {
      if (session !== sessionSeqRef.current) return;
      setLoading(false);
      setRefreshing(false);
      setError(messageOf(e));
      return;
    }

    if (session !== sessionSeqRef.current) return;
    if (!resolved || !nextTrail) {
      setLoading(false);
      setRefreshing(false);
      if (evalError) {
        setError(evalError);
      } else {
        setNotice(`${current.name} is no longer defined in this kernel.`);
      }
      return;
    }

    setTrail(nextTrail);
    setRefreshing(false);
    setRichContent(extractRichContent(null, resolved.value));
    setRichStatus('idle');

    if (resolved.variablesReference > 0) {
      void loadPage(
        resolved,
        0,
        pageSizeRef.current,
        filterRef.current,
        sortByRef.current,
        sortDirRef.current,
        session,
      );
    } else {
      setItems([]);
      setPage(null);
      setLoading(false);
      if (isTabularVariable(resolved)) {
        if (viewRef.current === 'tree') setView('table');
      } else if (viewRef.current !== 'table') {
        // Table stays: `loadRich` falls back to Raw when the new bundle has no table. A
        // picked Tree is gone on a value that is no longer expandable, so the pick no
        // longer applies and a table in the new bundle can take over.
        if (viewRef.current === 'tree') viewPickedRef.current = false;
        setView('raw');
      }
    }
    if (
      viewRef.current === 'raw' ||
      isTabularVariable(resolved) ||
      resolved.variablesReference <= 0
    ) {
      void loadRich(resolved, nextTrail.length, session);
    }
  }, [
    kernel,
    capabilities.pureEvaluate,
    capabilities.filter,
    rootPath,
    cancelFilterTimer,
    loadPage,
    loadRich,
    setTrail,
    setView,
  ]);

  // While the bundle reloads (a refresh clears it) a value shown in Table keeps Table enabled,
  // so the pressed button is not also disabled; `loadRich` falls back to Raw if no table returns.
  const tableKept = view === 'table' && richStatus !== 'ready';
  const availability = useMemo(
    () => modalViewAvailability(active, Boolean(richContent.tableResource) || tableKept),
    [active, richContent.tableResource, tableKept],
  );

  // Client-side filter/sort fallback when kernel does not advertise server-side filter/sort.
  const clientFallbackMode: ModalFallbackMode = useMemo(() => {
    if (!page || active.variablesReference <= 0) return null;
    const isMultiPage = page.hasMore || page.start > 0;
    if (!isMultiPage) return null;
    const missingFilter = !capabilities.filter && filter.trim().length > 0;
    const missingSort = !capabilities.sort && sortBy !== 'natural';
    if (missingFilter && missingSort) return 'both';
    if (missingFilter) return 'filter';
    if (missingSort) return 'sort';
    return null;
  }, [page, active.variablesReference, capabilities.filter, capabilities.sort, filter, sortBy]);

  const visibleItems = useMemo(() => {
    const applyFilter = !capabilities.filter && filter.trim().length > 0;
    const applySort = !capabilities.sort && sortBy !== 'natural';
    if (!applyFilter && !applySort) return items;
    return filterAndSortCollectionClient(items, {
      ...(applyFilter ? { query: filter } : {}),
      ...(applySort ? { sortBy, sortDir } : { sortBy: 'natural' }),
    });
  }, [items, capabilities.filter, capabilities.sort, filter, sortBy, sortDir]);

  const isExpanded = useCallback((node: VariableNode) => expanded.has(key(node.path)), [expanded]);

  return {
    trail,
    active,
    view,
    setView: pickView,
    availability,
    filter,
    setFilter,
    sortBy,
    sortDir,
    setSort,
    cycleColumnSort,
    pageSize,
    items: visibleItems,
    page,
    loading,
    refreshing,
    error,
    notice,
    clientFallbackMode,
    richStatus,
    richContent,
    readyCopyText,
    copyTextForActive,
    copyTextForNode,
    expanded: isExpanded,
    drillInto,
    jumpToBreadcrumb,
    levelStates,
    pendingScroll,
    consumePendingScroll,
    goToPage,
    toggleTreeNode,
    setTreeNodePage,
    refresh,
  };
}
