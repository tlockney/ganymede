import type { Kernel } from '@jupyterlab/services';
import { Signal } from '@lumino/signaling';
import { stripAnsi } from './ansi';
import type { TableResource } from './table-output';

export const DATA_RESOURCE_MIME = 'application/vnd.dataresource+json';

/** Default number of children fetched per page when expanding a container. */
export const DEFAULT_PAGE_SIZE = 50;
export const PAGE_SIZES = [25, 50, 100] as const;

/** Default page size and choices for the expanded variable modal viewer (#1105). */
export const MODAL_DEFAULT_PAGE_SIZE = 100;
export const MODAL_PAGE_SIZES = [50, 100, 250] as const;

export type VariableModalView = 'table' | 'tree' | 'raw';

export type RootSort = 'name-asc' | 'name-desc' | 'type' | 'size';
export type CollectionSortBy = 'natural' | 'key' | 'value';
export type SortDir = 'asc' | 'desc';

/** Reserved path prefixes for ephemeral evaluation and pinned watch trees. */
export const EVAL_PATH_ROOT = '\u0001eval';
export const PIN_PATH_PREFIX = '\u0001pin:';

/** True when `path` belongs to an ephemeral expression result or pinned watch rather than a notebook global. */
export function isSyntheticVariablePath(path: readonly string[]): boolean {
  const head = path[0];
  return head === EVAL_PATH_ROOT || (typeof head === 'string' && head.startsWith(PIN_PATH_PREFIX));
}

const HIDE_FUNCTIONS_KEY = 'ganymede-ui:variables-hide-functions';
let hideFunctionsFallback: boolean | undefined;
const hideFunctionsChanged = new Signal<object, boolean>({});

if (typeof window !== 'undefined') {
  window.addEventListener('storage', e => {
    if (e.key === HIDE_FUNCTIONS_KEY || e.key === null) {
      hideFunctionsChanged.emit(hideFunctionsEnabled());
    }
  });
}

/** Whether top-level functions are hidden in the Variables inspector (default: true). */
export function hideFunctionsEnabled(): boolean {
  try {
    return localStorage.getItem(HIDE_FUNCTIONS_KEY) !== 'off';
  } catch {
    return hideFunctionsFallback ?? true;
  }
}

/** Persists the hide-functions toggle and notifies open views in this window. */
export function setHideFunctionsEnabled(hide: boolean): void {
  try {
    if (hide) localStorage.removeItem(HIDE_FUNCTIONS_KEY);
    else localStorage.setItem(HIDE_FUNCTIONS_KEY, 'off');
    hideFunctionsFallback = undefined;
  } catch {
    hideFunctionsFallback = hide;
  }
  hideFunctionsChanged.emit(hide);
}

/** Calls `listener` whenever the hide-functions preference changes (including cross-tab storage events). */
export function subscribeHideFunctions(listener: (hide: boolean) => void): () => void {
  const onChanged = (_: unknown, hide: boolean) => listener(hide);
  hideFunctionsChanged.connect(onChanged);
  return () => {
    hideFunctionsChanged.disconnect(onChanged);
  };
}

/** For tests: resets the persisted and fallback hide-functions preference to its default (`true`). */
export function resetHideFunctionsForTests(): void {
  hideFunctionsFallback = undefined;
  try {
    localStorage.removeItem(HIDE_FUNCTIONS_KEY);
  } catch {
    // Nothing persisted.
  }
}

export type CollectionKind =
  | 'primitive'
  | 'array'
  | 'typedarray'
  | 'map'
  | 'set'
  | 'object'
  | 'table'
  | 'function'
  | 'date'
  | 'regexp'
  | 'map-entry';

export type EntryKind =
  'index' | 'property' | 'map-entry' | 'map-entry-object-key' | 'column' | 'getter';

export type ValueTone =
  'string' | 'number' | 'boolean' | 'null' | 'function' | 'container' | 'plain';

/**
 * The Variables view (#242, #1085, #1119): what the cells defined, read with
 * the Jupyter debugger protocol's `inspectVariables` and, for an object's
 * members, `variables`. cdp-kernel, ipykernel, and the in-app Pyodide kernel
 * answer both without a debug session running. A kernel whose
 * `kernel_info_reply` sets neither `debugger: true` nor
 * `supported_features: ["debugger"]` or `["variable_inspector"]` can't list
 * them.
 */
export type Variable = {
  name: string;
  /** The value as the kernel writes it, short. */
  value: string;
  type: string;
  /** Above 0 when it has members, to ask `variables` for. */
  variablesReference: number;
  /** Number of indexed entries (Array, TypedArray, Map, Set, Python list/dict). */
  indexedVariables?: number;
  /** Number of named properties or table columns. */
  namedVariables?: number;
  /** Safe expression to address this value (for Copy Expression / watch). */
  evaluateName?: string;
  collectionKind?: CollectionKind;
  entryKind?: EntryKind;
};

/** Optional inspector features advertised by `debugInfo`. */
export type InspectorCapabilities = {
  paging: boolean;
  filter: boolean;
  sort: boolean;
  pureEvaluate: boolean;
};

export const NO_INSPECTOR_CAPABILITIES: InspectorCapabilities = {
  paging: false,
  filter: false,
  sort: false,
  pureEvaluate: false,
};

export type ChildVariablesOptions = {
  start?: number;
  count?: number;
  filter?: 'indexed' | 'named';
  query?: string;
  sortBy?: 'natural' | 'key' | 'value';
  sortDir?: 'asc' | 'desc';
};

export type ChildVariablesPage = {
  variables: Variable[];
  /** Total children in the container before query filtering, when known. */
  total?: number;
  /** Total children matching `query` (or `total` without a query), when known. */
  totalMatched?: number;
  /** True when the kernel stopped scanning at its cap during query/sort. */
  truncated?: boolean;
};

/** The subset of a kernel connection this needs; a fake in tests. */
export type DebugKernel = Pick<Kernel.IKernelConnection, 'requestDebug' | 'info'>;

const COLLECTION_KINDS = new Set<string>([
  'primitive',
  'array',
  'typedarray',
  'map',
  'set',
  'object',
  'table',
  'function',
  'date',
  'regexp',
  'map-entry',
]);

const ENTRY_KINDS = new Set<string>([
  'index',
  'property',
  'map-entry',
  'map-entry-object-key',
  'column',
  'getter',
]);

let seq = 0;

/** One debug request's response body; throws when the kernel says it failed. */
async function debugRequest(
  kernel: DebugKernel,
  command: string,
  args: Record<string, unknown> = {},
): Promise<Record<string, unknown>> {
  const future = kernel.requestDebug({ type: 'request', seq: ++seq, command, arguments: args });
  const reply = await future.done;
  const content = reply.content as {
    success?: boolean;
    message?: string;
    body?: Record<string, unknown>;
  };
  if (content.success === false) throw new Error(content.message || `${command} failed`);
  return content.body ?? {};
}

/** Whether the kernel advertises variable inspection (full debugger or read-only `variable_inspector`). */
export async function canListVariables(kernel: DebugKernel): Promise<boolean> {
  const info = (await kernel.info) as { debugger?: boolean; supported_features?: unknown };
  return (
    info.debugger === true ||
    (Array.isArray(info.supported_features) &&
      (info.supported_features.includes('debugger') ||
        info.supported_features.includes('variable_inspector')))
  );
}

/**
 * Optional variable-inspector capabilities from `debugInfo`. Kernels that
 * don't answer `debugInfo` or predate these flags default to all false.
 */
export async function inspectorCapabilities(kernel: DebugKernel): Promise<InspectorCapabilities> {
  try {
    const body = await debugRequest(kernel, 'debugInfo');
    return {
      paging: body.supportsVariablePaging === true,
      filter: body.supportsVariableFilter === true,
      sort: body.supportsVariableSort === true,
      pureEvaluate: body.supportsPureEvaluate === true,
    };
  } catch {
    return { ...NO_INSPECTOR_CAPABILITIES };
  }
}

function nonNegativeInt(value: unknown): number | undefined {
  return typeof value === 'number' && Number.isInteger(value) && value >= 0 ? value : undefined;
}

/** The variables a body lists, cleaned up: names, values, types and optional DAP metadata. Pure. */
export function readVariables(body: Record<string, unknown>): Variable[] {
  const list = Array.isArray(body.variables) ? body.variables : [];
  return list.flatMap(v => {
    if (!v || typeof v !== 'object') return [];
    const {
      name,
      value,
      type,
      variablesReference,
      indexedVariables,
      namedVariables,
      evaluateName,
      collectionKind,
      entryKind,
    } = v as Record<string, unknown>;
    if (typeof name !== 'string' || !name) return [];
    const item: Variable = {
      name,
      // A kernel may color its summaries for a terminal; list rows never show the escapes (#1196).
      value: stripAnsi(
        typeof value === 'string' ? value : value === undefined ? '' : String(value),
      ),
      type: typeof type === 'string' ? stripAnsi(type) : '',
      variablesReference:
        typeof variablesReference === 'number' && variablesReference > 0 ? variablesReference : 0,
    };
    const indexed = nonNegativeInt(indexedVariables);
    if (indexed !== undefined) item.indexedVariables = indexed;
    const named = nonNegativeInt(namedVariables);
    if (named !== undefined) item.namedVariables = named;
    if (typeof evaluateName === 'string' && evaluateName) item.evaluateName = evaluateName;
    if (typeof collectionKind === 'string' && COLLECTION_KINDS.has(collectionKind)) {
      item.collectionKind = collectionKind as CollectionKind;
    }
    if (typeof entryKind === 'string' && ENTRY_KINDS.has(entryKind)) {
      item.entryKind = entryKind as EntryKind;
    }
    return [item];
  });
}

/** The cells' variables, sorted by name. */
export async function inspectVariables(kernel: DebugKernel): Promise<Variable[]> {
  const body = await debugRequest(kernel, 'inspectVariables');
  return readVariables(body).sort((a, b) => a.name.localeCompare(b.name));
}

/** One page of an object's members, honoring DAP `start`/`count` and optional kernel filter/sort. */
export async function childVariablesPage(
  kernel: DebugKernel,
  reference: number,
  options: ChildVariablesOptions = {},
): Promise<ChildVariablesPage> {
  const args: Record<string, unknown> = { variablesReference: reference };
  if (options.filter) args.filter = options.filter;
  if (options.start !== undefined) args.start = options.start;
  if (options.count !== undefined) args.count = options.count;
  if (options.query) args.query = options.query;
  if (options.sortBy) args.sortBy = options.sortBy;
  if (options.sortDir) args.sortDir = options.sortDir;
  const body = await debugRequest(kernel, 'variables', args);
  const page: ChildVariablesPage = { variables: readVariables(body) };
  const total = nonNegativeInt(body.total);
  if (total !== undefined) page.total = total;
  const totalMatched = nonNegativeInt(body.totalMatched);
  if (totalMatched !== undefined) page.totalMatched = totalMatched;
  if (body.truncated === true) page.truncated = true;
  return page;
}

/** An object's members, as the kernel orders them. */
export async function childVariables(
  kernel: DebugKernel,
  reference: number,
  options?: ChildVariablesOptions,
): Promise<Variable[]> {
  const page = await childVariablesPage(kernel, reference, options);
  return page.variables;
}

const SIZE_IN_VALUE =
  /^(?:Array|Map|Set|Int\d+Array|Uint\d+(?:Clamped)?Array|Float\d+Array|Big(?:Int|Uint)64Array)\((\d+)\)$/;

/** Known child count for a variable, from DAP counts or fallback descriptions like `Array(5)`. Pure. */
export function variableTotal(
  v: Pick<Variable, 'indexedVariables' | 'namedVariables' | 'value'>,
): number | undefined {
  if (v.indexedVariables !== undefined || v.namedVariables !== undefined) {
    return (v.indexedVariables ?? 0) + (v.namedVariables ?? 0);
  }
  const match = SIZE_IN_VALUE.exec(v.value);
  return match ? Number(match[1]) : undefined;
}

/** Compact right-hand badge for containers (`[5]`, `Map(5,000)`, `{6}`, `DF`); empty for primitives. Pure. */
export function variableBadge(
  v: Pick<
    Variable,
    | 'type'
    | 'value'
    | 'variablesReference'
    | 'collectionKind'
    | 'indexedVariables'
    | 'namedVariables'
  >,
): string {
  const kind = v.collectionKind;
  const lowerType = v.type.toLowerCase();
  const total = variableTotal(v);
  const formatted = total !== undefined ? total.toLocaleString('en-US') : undefined;

  if (kind === 'table' || lowerType === 'dataframe') return 'DF';
  if (kind === 'map' || lowerType === 'map')
    return formatted !== undefined ? `Map(${formatted})` : 'Map';
  if (kind === 'set' || lowerType === 'set')
    return formatted !== undefined ? `Set(${formatted})` : 'Set';
  if (
    kind === 'array' ||
    kind === 'typedarray' ||
    lowerType === 'array' ||
    lowerType === 'list' ||
    lowerType === 'tuple'
  ) {
    return formatted !== undefined ? `[${formatted}]` : v.variablesReference ? '[…]' : '';
  }
  if (
    kind === 'object' ||
    (v.variablesReference > 0 &&
      kind !== 'function' &&
      kind !== 'map-entry' &&
      !isFunctionVariable(v))
  ) {
    if (formatted !== undefined) return `{${formatted}}`;
    if (v.type && lowerType !== 'object') return v.type;
    return v.variablesReference > 0 ? '{…}' : '';
  }
  return '';
}

/** Semantic color tone for a variable's value preview. Pure. */
export function valueTone(
  v: Pick<Variable, 'type' | 'value' | 'variablesReference' | 'collectionKind' | 'entryKind'>,
): ValueTone {
  if (v.entryKind === 'getter') return 'null';
  const kind = v.collectionKind;
  if (kind === 'function') return 'function';
  if (kind && kind !== 'primitive' && kind !== 'date' && kind !== 'regexp') return 'container';
  const t = v.type.toLowerCase();
  if (t === 'string' || t === 'str') return 'string';
  if (t === 'number' || t === 'bigint' || t === 'int' || t === 'float') return 'number';
  if (t === 'boolean' || t === 'bool') return 'boolean';
  if (t === 'null' || t === 'undefined' || t === 'nonetype' || t === 'empty' || t === 'getter')
    return 'null';
  if (isFunctionVariable(v)) return 'function';
  if (v.variablesReference > 0) return 'container';
  return 'plain';
}

const SIZE_PREFIX =
  /^(?:Array|Map|Set|Int\d+Array|Uint\d+(?:Clamped)?Array|Float\d+Array|Big(?:Int|Uint)64Array)\(\d+\)\s+/;

/**
 * Compact display value for a single-line row: avoids repeating a bare type
 * label (`Object`, `Array(5)`) or leading `Array(4) ` prefix when the row
 * already displays a count badge. Pure.
 */
export function compactValueText(
  v: Pick<
    Variable,
    | 'type'
    | 'value'
    | 'variablesReference'
    | 'collectionKind'
    | 'indexedVariables'
    | 'namedVariables'
  >,
): string {
  const badge = variableBadge(v);
  if (!badge) return v.value;
  const trimmed = v.value.trim();
  if (!trimmed) return '';
  if (trimmed === v.type || trimmed === badge) return '';
  if (SIZE_IN_VALUE.test(trimmed)) return '';
  if (SIZE_PREFIX.test(trimmed)) return trimmed.replace(SIZE_PREFIX, '');
  return v.value;
}

/** Human-readable range summary for a variable page (`1–50 of 5,000`, `0 items`, `1–12 of 12 (5,000 total)`). Pure. */
export function pageRangeLabel(page: {
  start: number;
  count: number;
  total: number;
  unfilteredTotal?: number;
  truncated?: boolean;
}): string {
  const filteredSuffix =
    page.unfilteredTotal !== undefined && page.unfilteredTotal !== page.total
      ? ` (${page.unfilteredTotal.toLocaleString('en-US')} total)`
      : '';
  if (page.total === 0) {
    return page.unfilteredTotal !== undefined && page.unfilteredTotal > 0
      ? `0 of ${page.unfilteredTotal.toLocaleString('en-US')} matched`
      : '0 items';
  }
  const total = page.total.toLocaleString('en-US');
  const suffix = page.truncated ? '+' : '';
  if (page.count <= 0) return `0 of ${total}${suffix}${filteredSuffix}`;
  const from = page.start + 1;
  const to = Math.min(page.start + page.count, page.total);
  return `${from.toLocaleString('en-US')}–${to.toLocaleString('en-US')} of ${total}${suffix}${filteredSuffix}`;
}

const FUNCTION_TYPE_NAMES = new Set([
  'function',
  'asyncfunction',
  'generatorfunction',
  'asyncgeneratorfunction',
  'builtin_function_or_method',
  'method',
]);

/** True when `v` represents a callable function (hidden at top level behind the `ƒ` toggle). Pure. */
export function isFunctionVariable(v: Pick<Variable, 'type' | 'collectionKind'>): boolean {
  if (v.collectionKind) return v.collectionKind === 'function';
  return FUNCTION_TYPE_NAMES.has(v.type.toLowerCase());
}

const compareText = (a: string, b: string) =>
  a.localeCompare(b, undefined, { numeric: true, sensitivity: 'base' });

/**
 * Filters and sorts top-level notebook variables client-side (#1087).
 * Returns the visible slice plus how many top-level functions exist so the `ƒ`
 * toggle can report hidden counts. Pure.
 */
export function filterAndSortRootVariables<T extends Variable>(
  nodes: readonly T[],
  options: { query: string; sort: RootSort; hideFunctions: boolean },
): { items: T[]; hiddenFunctionCount: number } {
  let hiddenFunctionCount = 0;
  const q = options.query.trim().toLowerCase();
  const filtered: T[] = [];
  for (const node of nodes) {
    if (isFunctionVariable(node)) {
      if (options.hideFunctions) {
        hiddenFunctionCount++;
        continue;
      }
    }
    if (q) {
      const hit =
        node.name.toLowerCase().includes(q) ||
        node.type.toLowerCase().includes(q) ||
        node.value.toLowerCase().includes(q);
      if (!hit) continue;
    }
    filtered.push(node);
  }

  const sorted = [...filtered].sort((a, b) => {
    switch (options.sort) {
      case 'name-desc':
        return -compareText(a.name, b.name);
      case 'type': {
        const ta = (a.collectionKind ?? a.type).toLowerCase();
        const tb = (b.collectionKind ?? b.type).toLowerCase();
        return compareText(ta, tb) || compareText(a.name, b.name);
      }
      case 'size': {
        const sa = variableTotal(a) ?? -1;
        const sb = variableTotal(b) ?? -1;
        return sb - sa || compareText(a.name, b.name);
      }
      case 'name-asc':
      default:
        return compareText(a.name, b.name);
    }
  });
  return { items: sorted, hiddenFunctionCount };
}

type SortAtom =
  { kind: 'missing' } | { kind: 'number'; num: number } | { kind: 'text'; text: string };

function sortAtomOf(v: Variable): SortAtom {
  if (v.entryKind === 'getter') return { kind: 'missing' };
  const t = v.type.toLowerCase();
  if (t === 'null' || t === 'undefined' || t === 'nonetype' || t === 'empty' || t === 'getter') {
    return { kind: 'missing' };
  }
  if (t === 'number' || t === 'int' || t === 'float' || t === 'bigint') {
    const trimmed = v.value.trim();
    const lower = trimmed.toLowerCase();
    if (lower === 'nan') return { kind: 'missing' };
    if (lower === 'infinity' || lower === '+infinity' || lower === 'inf' || lower === '+inf') {
      return { kind: 'number', num: Infinity };
    }
    if (lower === '-infinity' || lower === '-inf') {
      return { kind: 'number', num: -Infinity };
    }
    const n = Number(trimmed.endsWith('n') ? trimmed.slice(0, -1) : trimmed);
    if (Number.isNaN(n)) return { kind: 'missing' };
    return { kind: 'number', num: n };
  }
  return { kind: 'text', text: v.value };
}

/**
 * Client-side fallback filter and sort over a focused container's currently
 * loaded page when the kernel does not advertise server-side filter/sort (#1087).
 * Numeric values (including ±Infinity) sort numerically before text values;
 * null, undefined, NaN, and getters always sort last in both directions. Pure.
 */
export function filterAndSortCollectionClient<T extends Variable>(
  nodes: readonly T[],
  options: { query?: string; sortBy?: CollectionSortBy; sortDir?: SortDir },
): T[] {
  const q = (options.query ?? '').trim().toLowerCase();
  let list = q
    ? nodes.filter(
        n =>
          n.name.toLowerCase().includes(q) ||
          n.value.toLowerCase().includes(q) ||
          n.type.toLowerCase().includes(q),
      )
    : [...nodes];

  const sortBy = options.sortBy ?? 'natural';
  if (sortBy === 'natural') return list;
  const dir = options.sortDir === 'desc' ? -1 : 1;
  list = [...list].sort((a, b) => {
    if (sortBy === 'key') return dir * compareText(a.name, b.name);
    const aa = sortAtomOf(a);
    const ba = sortAtomOf(b);
    if (aa.kind === 'missing' && ba.kind === 'missing') return compareText(a.name, b.name);
    if (aa.kind === 'missing') return 1;
    if (ba.kind === 'missing') return -1;
    if (aa.kind !== ba.kind) return (aa.kind === 'number' ? -1 : 1) * dir;
    if (aa.kind === 'number' && ba.kind === 'number') {
      if (aa.num < ba.num) return -1 * dir;
      if (aa.num > ba.num) return 1 * dir;
      return compareText(a.name, b.name);
    }
    const cmp = compareText((aa as { text: string }).text, (ba as { text: string }).text);
    return cmp !== 0 ? cmp * dir : compareText(a.name, b.name);
  });
  return list;
}

export type EvalErrorDetails = {
  message: string;
  hint?: string;
  sideEffect: boolean;
};

const SIDE_EFFECT_RE = /possible side-effect|side[- ]effect/i;

/**
 * Formats an error from DAP `evaluate` in read-only mode, attaching rewrite
 * hints for V8 `throwOnSideEffect: true` rejections (#1087). Pure.
 */
export function describeEvalError(expression: string, rawMessage: string): EvalErrorDetails {
  const clean = rawMessage.trim() || 'Evaluation failed.';
  if (!SIDE_EFFECT_RE.test(clean)) {
    return { message: clean, sideEffect: false };
  }
  if (/\bArray\.from\s*\(/.test(expression)) {
    return {
      message: 'Blocked by V8 read-only mode (Array.from is flagged as a possible side effect).',
      hint: 'Try spreading into an array instead: [...iterable]',
      sideEffect: true,
    };
  }
  if (/\bObject\.fromEntries\s*\(/.test(expression)) {
    return {
      message:
        'Blocked by V8 read-only mode (Object.fromEntries is flagged as a possible side effect).',
      hint: 'Try inspecting [...entries] directly instead of Object.fromEntries(…).',
      sideEffect: true,
    };
  }
  if (/\.\s*sort\s*\(/.test(expression)) {
    return {
      message: 'Blocked: .sort() mutates the array in place.',
      hint: 'Try non-mutating .toSorted(…) or .slice().toSorted(…) instead.',
      sideEffect: true,
    };
  }
  if (/\.\s*reverse\s*\(/.test(expression)) {
    return {
      message: 'Blocked: .reverse() mutates the array in place.',
      hint: 'Try non-mutating .toReversed() instead.',
      sideEffect: true,
    };
  }
  if (/\.\s*splice\s*\(/.test(expression)) {
    return {
      message: 'Blocked: .splice() mutates the array in place.',
      hint: 'Try non-mutating .toSpliced(…) or .slice(…) instead.',
      sideEffect: true,
    };
  }
  if (
    /\.\s*(?:toLowerCase|toUpperCase|toLocaleLowerCase|toLocaleUpperCase|split)\s*\(/.test(
      expression,
    )
  ) {
    return {
      message:
        'Blocked by V8 read-only mode (.toLowerCase()/.toUpperCase()/.split() are conservatively disallowed).',
      hint: 'Try a case-insensitive RegExp (/pattern/i.test(s)) or .slice()/.includes() instead.',
      sideEffect: true,
    };
  }
  return {
    message: 'Blocked: read-only inspector cannot modify runtime state.',
    hint: 'Use non-mutating reads and transforms like .filter(), .map(), .reduce(), .toSorted(), or [...map.entries()].',
    sideEffect: true,
  };
}

export type ReadOnlyEvalResult =
  { ok: true; variable: Variable } | ({ ok: false } & EvalErrorDetails);

/**
 * Evaluates `expression` in strict read-only watch mode via DAP `evaluate`
 * (`context: 'watch', readOnly: true`) so runtime state is never mutated (#1087).
 */
export async function evaluateReadOnly(
  kernel: DebugKernel,
  expression: string,
): Promise<ReadOnlyEvalResult> {
  const trimmed = expression.trim();
  if (!trimmed) {
    return { ok: false, message: 'Enter an expression to inspect.', sideEffect: false };
  }
  try {
    const body = await debugRequest(kernel, 'evaluate', {
      expression: trimmed,
      context: 'watch',
      readOnly: true,
    });
    const rawValue = body.result;
    const variable: Variable = {
      name: trimmed,
      value: stripAnsi(
        typeof rawValue === 'string' ? rawValue : rawValue === undefined ? '' : String(rawValue),
      ),
      type: typeof body.type === 'string' ? stripAnsi(body.type) : '',
      variablesReference:
        typeof body.variablesReference === 'number' && body.variablesReference > 0
          ? body.variablesReference
          : 0,
      evaluateName: trimmed,
    };
    const indexed = nonNegativeInt(body.indexedVariables);
    if (indexed !== undefined) variable.indexedVariables = indexed;
    const named = nonNegativeInt(body.namedVariables);
    if (named !== undefined) variable.namedVariables = named;
    if (typeof body.collectionKind === 'string' && COLLECTION_KINDS.has(body.collectionKind)) {
      variable.collectionKind = body.collectionKind as CollectionKind;
    }
    return { ok: true, variable };
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    return { ok: false, ...describeEvalError(trimmed, msg) };
  }
}

export type RichInspectBundle = {
  data: Record<string, unknown>;
  metadata: Record<string, unknown>;
};

export type ExtractedRichContent = {
  tableResource?: TableResource;
  html?: string;
  imageSrc?: string;
  imageMime?: 'image/png' | 'image/jpeg';
  /** The value as the kernel sent it; `text/plain` may carry ANSI colors for the Raw view to render. */
  text: string;
  /** `text` as plain text, with no escape sequences: what Copy puts on the clipboard (#1196). */
  copyText: string;
  textKind: 'json' | 'plain' | 'fallback';
};

/**
 * Fetches a variable's rich MIME bundle via DAP `richInspectVariables` (#1105).
 * Returns `null` if the kernel does not support it or the lookup fails.
 */
export async function richInspectVariable(
  kernel: DebugKernel,
  variableName: string,
): Promise<RichInspectBundle | null> {
  const trimmed = variableName.trim();
  if (!trimmed) return null;
  try {
    const body = await debugRequest(kernel, 'richInspectVariables', { variableName: trimmed });
    const data = body.data;
    if (!data || typeof data !== 'object' || Array.isArray(data)) return null;
    const rawMeta = body.metadata;
    const metadata =
      rawMeta && typeof rawMeta === 'object' && !Array.isArray(rawMeta)
        ? (rawMeta as Record<string, unknown>)
        : {};
    return { data: data as Record<string, unknown>, metadata };
  } catch {
    return null;
  }
}

const TABULAR_COLLECTION_KINDS = new Set<CollectionKind>([
  'table',
  'map',
  'array',
  'typedarray',
  'set',
]);

/**
 * True when `variable` represents a tabular / DataFrame value that should open
 * in Table view and eagerly query `richInspectVariables` (#1105). Pure.
 */
export function isTabularVariable(variable: Pick<Variable, 'type' | 'collectionKind'>): boolean {
  return variable.collectionKind === 'table' || variable.type.toLowerCase() === 'dataframe';
}

/** Chooses the initial view mode when opening `variable` in the expanded modal (#1105). Pure. */
export function defaultModalView(
  variable: Pick<Variable, 'type' | 'variablesReference' | 'collectionKind'>,
): VariableModalView {
  if (isTabularVariable(variable)) return 'table';
  if (variable.variablesReference <= 0) return 'raw';
  if (variable.collectionKind && TABULAR_COLLECTION_KINDS.has(variable.collectionKind)) {
    return 'table';
  }
  return 'tree';
}

/** Which modal view tabs are available for `variable` (#1105). Pure. */
export function modalViewAvailability(
  variable: Pick<Variable, 'variablesReference'>,
  hasRichTable: boolean,
): { table: boolean; tree: boolean; raw: boolean } {
  const expandable = variable.variablesReference > 0;
  return {
    table: expandable || hasRichTable,
    tree: expandable,
    raw: true,
  };
}

function joinMimeString(value: unknown): string | undefined {
  if (typeof value === 'string') return value;
  if (Array.isArray(value) && value.every(part => typeof part === 'string')) {
    return value.join('');
  }
  return undefined;
}

const BASE64_RE = /^(?:[A-Za-z0-9+/]{4})*(?:[A-Za-z0-9+/]{2}==|[A-Za-z0-9+/]{3}=)?$/;

/**
 * Extracts renderable rich representations and fallback text from a
 * `richInspectVariables` MIME bundle (#1105). Pure.
 */
export function extractRichContent(
  bundle: RichInspectBundle | null,
  fallbackValue: string,
): ExtractedRichContent {
  const data = bundle?.data;
  let tableResource: TableResource | undefined;
  let html: string | undefined;
  let imageSrc: string | undefined;
  let imageMime: 'image/png' | 'image/jpeg' | undefined;
  let text = fallbackValue;
  let textKind: 'json' | 'plain' | 'fallback' = 'fallback';

  if (data) {
    const rawTable = data[DATA_RESOURCE_MIME];
    if (rawTable && typeof rawTable === 'object' && !Array.isArray(rawTable)) {
      tableResource = rawTable as TableResource;
    }

    const rawHtml = joinMimeString(data['text/html']);
    if (rawHtml && rawHtml.trim()) {
      html = rawHtml;
    }

    for (const mime of ['image/png', 'image/jpeg'] as const) {
      const rawImg = joinMimeString(data[mime]);
      if (!rawImg) continue;
      const compact = rawImg.replace(/\s+/g, '');
      if (compact.length > 0 && BASE64_RE.test(compact)) {
        imageSrc = `data:${mime};base64,${compact}`;
        imageMime = mime;
        break;
      }
    }

    if (data['application/json'] !== undefined) {
      const rawJson = data['application/json'];
      if (typeof rawJson === 'string') {
        try {
          text = JSON.stringify(JSON.parse(rawJson), null, 2);
        } catch {
          text = rawJson;
        }
      } else {
        try {
          text = JSON.stringify(rawJson, null, 2) ?? fallbackValue;
        } catch {
          text = fallbackValue;
        }
      }
      textKind = 'json';
    } else {
      const rawPlain = joinMimeString(data['text/plain']);
      if (rawPlain !== undefined) {
        text = rawPlain;
        textKind = 'plain';
      }
    }
  }

  return {
    ...(tableResource ? { tableResource } : {}),
    ...(html ? { html } : {}),
    ...(imageSrc && imageMime ? { imageSrc, imageMime } : {}),
    text,
    copyText: stripAnsi(text),
    textKind,
  };
}
