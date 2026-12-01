import type { Kernel } from '@jupyterlab/services';

/** Default number of children fetched per page when expanding a container. */
export const DEFAULT_PAGE_SIZE = 50;
export const PAGE_SIZES = [25, 50, 100] as const;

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
 * The Variables view (#242, #1085): what the cells defined, read with the
 * Jupyter debugger protocol's `inspectVariables` and, for an object's
 * members, `variables`. cdp-kernel (src/debugger.ts) and ipykernel answer
 * both without a debug session running. A kernel whose `kernel_info_reply`
 * sets neither `debugger: true` nor `supported_features: ["debugger"]`
 * can't list them.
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

/** Whether the kernel says it speaks the debugger protocol. */
export async function canListVariables(kernel: DebugKernel): Promise<boolean> {
  const info = (await kernel.info) as { debugger?: boolean; supported_features?: unknown };
  return (
    info.debugger === true ||
    (Array.isArray(info.supported_features) && info.supported_features.includes('debugger'))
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
      value: typeof value === 'string' ? value : value === undefined ? '' : String(value),
      type: typeof type === 'string' ? type : '',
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
      lowerType !== 'function')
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
  if (t === 'function') return 'function';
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

/** Human-readable range summary for a variable page (`1–50 of 5,000`, `0 items`, `0 of 120`). Pure. */
export function pageRangeLabel(page: {
  start: number;
  count: number;
  total: number;
  truncated?: boolean;
}): string {
  if (page.total === 0) return '0 items';
  const total = page.total.toLocaleString('en-US');
  const suffix = page.truncated ? '+' : '';
  if (page.count <= 0) return `0 of ${total}${suffix}`;
  const from = page.start + 1;
  const to = Math.min(page.start + page.count, page.total);
  return `${from.toLocaleString('en-US')}–${to.toLocaleString('en-US')} of ${total}${suffix}`;
}
