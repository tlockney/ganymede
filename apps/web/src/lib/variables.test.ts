import { afterEach, describe, expect, it, vi } from 'vitest';
import { debugKernel } from '../test/debug-kernel';
import {
  DATA_RESOURCE_MIME,
  canListVariables,
  childVariables,
  childVariablesPage,
  compactValueText,
  defaultModalView,
  describeEvalError,
  evaluateReadOnly,
  extractRichContent,
  filterAndSortCollectionClient,
  filterAndSortRootVariables,
  hideFunctionsEnabled,
  inspectVariables,
  inspectorCapabilities,
  modalViewAvailability,
  pageRangeLabel,
  readVariables,
  resetHideFunctionsForTests,
  richInspectVariable,
  setHideFunctionsEnabled,
  subscribeHideFunctions,
  valueTone,
  variableBadge,
  type Variable,
} from './variables';

afterEach(() => {
  resetHideFunctionsForTests();
  vi.restoreAllMocks();
});

describe('variables', () => {
  it('reads the variables a body lists, skipping what isn’t one', () => {
    expect(
      readVariables({
        variables: [
          { name: 'x', value: '1', type: 'number', variablesReference: 0 },
          {
            name: 'moons',
            value: 'Array(4)',
            type: 'object',
            variablesReference: 7,
            indexedVariables: 4,
            namedVariables: 2,
            evaluateName: 'moons',
            collectionKind: 'array',
          },
          { name: 'n', value: 3, type: undefined, variablesReference: -1 },
          { value: 'nameless' },
          null,
        ],
      }),
    ).toEqual([
      { name: 'x', value: '1', type: 'number', variablesReference: 0 },
      {
        name: 'moons',
        value: 'Array(4)',
        type: 'object',
        variablesReference: 7,
        indexedVariables: 4,
        namedVariables: 2,
        evaluateName: 'moons',
        collectionKind: 'array',
      },
      { name: 'n', value: '3', type: '', variablesReference: 0 },
    ]);
    expect(readVariables({})).toEqual([]);
  });

  it('asks inspectVariables and sorts by name', async () => {
    const kernel = debugKernel({
      inspectVariables: {
        variables: [
          { name: 'b', value: '2', type: 'number', variablesReference: 0 },
          { name: 'a', value: '1', type: 'number', variablesReference: 0 },
        ],
      },
    });
    expect((await inspectVariables(kernel)).map(v => v.name)).toEqual(['a', 'b']);
    expect(kernel.requestDebug).toHaveBeenCalledWith(
      expect.objectContaining({ type: 'request', command: 'inspectVariables', arguments: {} }),
    );
  });

  it('asks variables for an object’s members and paged slices', async () => {
    const kernel = debugKernel({
      variables: (args: Record<string, unknown>) => ({
        variables: [
          {
            name: String(args.start ?? 0),
            value: `"Io" of ${String(args.variablesReference)}`,
            type: 'string',
            entryKind: 'index',
          },
        ],
        total: 5000,
        totalMatched: 120,
        truncated: true,
      }),
    });
    expect(await childVariables(kernel, 7)).toEqual([
      {
        name: '0',
        value: '"Io" of 7',
        type: 'string',
        variablesReference: 0,
        entryKind: 'index',
      },
    ]);

    const page = await childVariablesPage(kernel, 7, { start: 50, count: 25 });
    expect(page).toEqual({
      variables: [
        {
          name: '50',
          value: '"Io" of 7',
          type: 'string',
          variablesReference: 0,
          entryKind: 'index',
        },
      ],
      total: 5000,
      totalMatched: 120,
      truncated: true,
    });
    expect(kernel.requestDebug).toHaveBeenLastCalledWith(
      expect.objectContaining({
        command: 'variables',
        arguments: { variablesReference: 7, start: 50, count: 25 },
      }),
    );
  });

  it('throws what a failed request says', async () => {
    await expect(inspectVariables(debugKernel({}))).rejects.toThrow('no inspectVariables');
  });

  it('knows a kernel with or without the debugger (legacy, protocol 5.5, and variable_inspector)', async () => {
    expect(await canListVariables(debugKernel({}))).toBe(true);
    expect(await canListVariables(debugKernel({}, { supported_features: ['debugger'] }))).toBe(
      true,
    );
    expect(
      await canListVariables(
        debugKernel({}, { debugger: false, supported_features: ['variable_inspector'] }),
      ),
    ).toBe(true);
    expect(await canListVariables(debugKernel({}, { debugger: false }))).toBe(false);
    expect(await canListVariables(debugKernel({}, { supported_features: ['other'] }))).toBe(false);
    expect(await canListVariables(debugKernel({}, {}))).toBe(false);
  });

  it('recognizes async, generator, builtin, and method function types when collectionKind is absent (#1119)', () => {
    const fnTypes = [
      'function',
      'AsyncFunction',
      'GeneratorFunction',
      'AsyncGeneratorFunction',
      'builtin_function_or_method',
      'method',
    ];
    const vars: Variable[] = [
      ...fnTypes.map((type, i) => ({
        name: `fn_${i}`,
        value: `ƒ fn_${i}()`,
        type,
        variablesReference: 0,
      })),
      // Explicit non-function collectionKind takes precedence over type name.
      {
        name: 'customMethodObj',
        value: 'method {}',
        type: 'method',
        variablesReference: 2,
        collectionKind: 'object',
      },
      { name: 'x', value: '42', type: 'number', variablesReference: 0 },
    ];

    const hidden = filterAndSortRootVariables(vars, {
      query: '',
      sort: 'name-asc',
      hideFunctions: true,
    });
    expect(hidden.hiddenFunctionCount).toBe(fnTypes.length);
    expect(hidden.items.map(v => v.name)).toEqual(['customMethodObj', 'x']);

    for (const type of fnTypes) {
      const v: Variable = { name: 'f', value: 'ƒ f()', type, variablesReference: 0 };
      expect(valueTone(v)).toBe('function');
      expect(variableBadge({ ...v, variablesReference: 3 })).toBe('');
    }
    expect(
      valueTone({
        value: 'method {}',
        type: 'method',
        variablesReference: 2,
        collectionKind: 'object',
      }),
    ).toBe('container');
  });

  it('reads optional inspector capabilities from debugInfo with safe defaults', async () => {
    const rich = debugKernel({
      debugInfo: {
        supportsVariablePaging: true,
        supportsVariableFilter: true,
        supportsVariableSort: true,
        supportsPureEvaluate: true,
      },
    });
    expect(await inspectorCapabilities(rich)).toEqual({
      paging: true,
      filter: true,
      sort: true,
      pureEvaluate: true,
    });
    // Older kernels without debugInfo or flags default to all false.
    expect(await inspectorCapabilities(debugKernel({}))).toEqual({
      paging: false,
      filter: false,
      sort: false,
      pureEvaluate: false,
    });
  });

  it('formats compact badges, tones, and preview values', () => {
    const mk = (partial: Partial<Variable>): Variable => ({
      name: 'v',
      value: '',
      type: '',
      variablesReference: 0,
      ...partial,
    });

    const mapVar = mk({
      name: 'flights',
      type: 'Map',
      value: 'Map(5000)',
      variablesReference: 3,
      indexedVariables: 5000,
      collectionKind: 'map',
    });
    expect(variableBadge(mapVar)).toBe('Map(5,000)');
    expect(compactValueText(mapVar)).toBe('');
    expect(valueTone(mapVar)).toBe('container');

    const arrVar = mk({
      name: 'moons',
      type: 'Array',
      value: 'Array(4) ["Io", "Europa", …]',
      variablesReference: 4,
      indexedVariables: 4,
      collectionKind: 'array',
    });
    expect(variableBadge(arrVar)).toBe('[4]');
    expect(compactValueText(arrVar)).toBe('["Io", "Europa", …]');

    const dfVar = mk({
      name: 'df',
      type: 'DataFrame',
      value: '1,200 × 8 [id, name]',
      variablesReference: 5,
      collectionKind: 'table',
    });
    expect(variableBadge(dfVar)).toBe('DF');
    expect(compactValueText(dfVar)).toBe('1,200 × 8 [id, name]');

    expect(valueTone(mk({ type: 'string', value: '"hello"' }))).toBe('string');
    expect(valueTone(mk({ type: 'number', value: '42' }))).toBe('number');
    expect(valueTone(mk({ type: 'boolean', value: 'true' }))).toBe('boolean');
    expect(valueTone(mk({ type: 'null', value: 'null' }))).toBe('null');
    expect(valueTone(mk({ type: 'function', value: 'ƒ sum(a, b)' }))).toBe('function');
  });

  it('persists hideFunctions with default true, cross-tab storage sync, and private-mode fallback', () => {
    expect(hideFunctionsEnabled()).toBe(true);
    const seen: boolean[] = [];
    const unsubscribe = subscribeHideFunctions(v => seen.push(v));
    setHideFunctionsEnabled(false);
    expect(hideFunctionsEnabled()).toBe(false);
    expect(localStorage.getItem('ganymede-ui:variables-hide-functions')).toBe('off');
    expect(seen).toEqual([false]);

    // Simulate another tab resetting the preference back to default (true).
    localStorage.removeItem('ganymede-ui:variables-hide-functions');
    window.dispatchEvent(new StorageEvent('storage', { key: 'unrelated-key' }));
    expect(seen).toEqual([false]);
    window.dispatchEvent(
      new StorageEvent('storage', { key: 'ganymede-ui:variables-hide-functions' }),
    );
    expect(seen).toEqual([false, true]);
    unsubscribe();

    // Private mode where localStorage throws still tracks value in memory.
    vi.spyOn(Storage.prototype, 'setItem').mockImplementation(() => {
      throw new Error('blocked');
    });
    vi.spyOn(Storage.prototype, 'getItem').mockImplementation(() => {
      throw new Error('blocked');
    });
    setHideFunctionsEnabled(false);
    expect(hideFunctionsEnabled()).toBe(false);
  });

  it('filters and sorts root variables and client-side collections', () => {
    const vars: Variable[] = [
      {
        name: 'helper',
        value: 'ƒ helper()',
        type: 'function',
        variablesReference: 0,
        collectionKind: 'function',
      },
      { name: 'alpha', value: '"moon"', type: 'string', variablesReference: 0 },
      {
        name: 'zebra',
        value: 'Array(10)',
        type: 'Array',
        variablesReference: 2,
        indexedVariables: 10,
        collectionKind: 'array',
      },
      {
        name: 'mid',
        value: 'Map(500)',
        type: 'Map',
        variablesReference: 3,
        indexedVariables: 500,
        collectionKind: 'map',
      },
    ];

    const hidden = filterAndSortRootVariables(vars, {
      query: '',
      sort: 'name-asc',
      hideFunctions: true,
    });
    expect(hidden.hiddenFunctionCount).toBe(1);
    expect(hidden.items.map(v => v.name)).toEqual(['alpha', 'mid', 'zebra']);

    const shown = filterAndSortRootVariables(vars, {
      query: '',
      sort: 'name-desc',
      hideFunctions: false,
    });
    expect(shown.hiddenFunctionCount).toBe(0);
    expect(shown.items.map(v => v.name)).toEqual(['zebra', 'mid', 'helper', 'alpha']);

    expect(
      filterAndSortRootVariables(vars, { query: '', sort: 'size', hideFunctions: true }).items.map(
        v => v.name,
      ),
    ).toEqual(['mid', 'zebra', 'alpha']);

    // Type order (`array` < `map` < `string`) is distinct from alphabetical name-asc (`alpha`, `mid`, `zebra`).
    expect(
      filterAndSortRootVariables(vars, { query: '', sort: 'type', hideFunctions: true }).items.map(
        v => v.name,
      ),
    ).toEqual(['zebra', 'mid', 'alpha']);

    expect(
      filterAndSortRootVariables(vars, {
        query: 'MOON',
        sort: 'name-asc',
        hideFunctions: true,
      }).items.map(v => v.name),
    ).toEqual(['alpha']);

    expect(
      filterAndSortRootVariables(vars, {
        query: 'string',
        sort: 'name-asc',
        hideFunctions: true,
      }).items.map(v => v.name),
    ).toEqual(['alpha']);

    const entries: Variable[] = [
      { name: 'k10', value: '2', type: 'number', variablesReference: 0 },
      { name: 'k2', value: '10', type: 'number', variablesReference: 0 },
      { name: 'k1', value: '5', type: 'number', variablesReference: 0 },
    ];
    expect(
      filterAndSortCollectionClient(entries, { sortBy: 'key', sortDir: 'asc' }).map(e => e.name),
    ).toEqual(['k1', 'k2', 'k10']);
    expect(
      filterAndSortCollectionClient(entries, { sortBy: 'value', sortDir: 'asc' }).map(e => e.value),
    ).toEqual(['2', '5', '10']);
    expect(
      filterAndSortCollectionClient(entries, { sortBy: 'value', sortDir: 'desc' }).map(
        e => e.value,
      ),
    ).toEqual(['10', '5', '2']);
    expect(
      filterAndSortCollectionClient(entries, { query: 'k2', sortBy: 'natural' }).map(e => e.name),
    ).toEqual(['k2']);

    // Transitive ordering across negative numbers, ±Infinity, strings, and missing values (NaN/null always last).
    const mixed: Variable[] = [
      { name: 'a', value: '-10', type: 'number', variablesReference: 0 },
      { name: 'b', value: '-Infinity', type: 'number', variablesReference: 0 },
      { name: 'c', value: '5', type: 'number', variablesReference: 0 },
      { name: 'd', value: 'NaN', type: 'number', variablesReference: 0 },
      { name: 'e', value: 'Infinity', type: 'number', variablesReference: 0 },
      { name: 'f', value: 'null', type: 'null', variablesReference: 0 },
      { name: 'g', value: '"-5"', type: 'string', variablesReference: 0 },
    ];
    expect(
      filterAndSortCollectionClient(mixed, { sortBy: 'value', sortDir: 'asc' }).map(e => e.value),
    ).toEqual(['-Infinity', '-10', '5', 'Infinity', '"-5"', 'NaN', 'null']);
    expect(
      filterAndSortCollectionClient(mixed, { sortBy: 'value', sortDir: 'desc' }).map(e => e.value),
    ).toEqual(['"-5"', 'Infinity', '5', '-10', '-Infinity', 'NaN', 'null']);

    // Python float representations (inf / -inf / nan) sort numerically with nan last in both directions.
    const pyFloats: Variable[] = [
      { name: 'p1', value: 'nan', type: 'float', variablesReference: 0 },
      { name: 'p2', value: '3.5', type: 'float', variablesReference: 0 },
      { name: 'p3', value: '-inf', type: 'float', variablesReference: 0 },
      { name: 'p4', value: 'inf', type: 'float', variablesReference: 0 },
      { name: 'p5', value: '-2.5', type: 'float', variablesReference: 0 },
    ];
    expect(
      filterAndSortCollectionClient(pyFloats, { sortBy: 'value', sortDir: 'asc' }).map(
        e => e.value,
      ),
    ).toEqual(['-inf', '-2.5', '3.5', 'inf', 'nan']);
    expect(
      filterAndSortCollectionClient(pyFloats, { sortBy: 'value', sortDir: 'desc' }).map(
        e => e.value,
      ),
    ).toEqual(['inf', '3.5', '-2.5', '-inf', 'nan']);
  });

  it('formats V8 read-only side-effect errors with rewrite hints and runs evaluateReadOnly', async () => {
    expect(describeEvalError('x + 1', 'ReferenceError: x is not defined')).toEqual({
      message: 'ReferenceError: x is not defined',
      sideEffect: false,
    });
    expect(
      describeEvalError(
        'Array.from(bigMap)',
        'EvalError: Possible side-effect in debug-evaluation',
      ),
    ).toMatchObject({
      sideEffect: true,
      hint: expect.stringContaining('[...iterable]'),
    });
    expect(
      describeEvalError('Object.fromEntries(m)', 'EvalError: Possible side-effect'),
    ).toMatchObject({
      sideEffect: true,
      hint: expect.stringContaining('[...entries]'),
    });
    expect(describeEvalError('arr.sort()', 'EvalError: Possible side-effect')).toMatchObject({
      sideEffect: true,
      hint: expect.stringContaining('.toSorted'),
    });
    expect(describeEvalError('arr.reverse()', 'EvalError: Possible side-effect')).toMatchObject({
      sideEffect: true,
      hint: expect.stringContaining('.toReversed'),
    });
    expect(describeEvalError('arr.splice(0, 1)', 'EvalError: Possible side-effect')).toMatchObject({
      sideEffect: true,
      hint: expect.stringContaining('.toSpliced'),
    });
    expect(describeEvalError('s.toLowerCase()', 'EvalError: Possible side-effect')).toMatchObject({
      sideEffect: true,
      hint: expect.stringContaining('RegExp'),
    });
    expect(describeEvalError('x = 1', 'EvalError: Possible side-effect')).toMatchObject({
      sideEffect: true,
      message: expect.stringContaining('cannot modify runtime state'),
    });

    const kernel = debugKernel({
      evaluate: (args: Record<string, unknown>) => {
        if (args.expression === 'arr.push(1)') {
          throw new Error('EvalError: Possible side-effect in debug-evaluation');
        }
        return {
          result: 'Array(2) [10, 20]',
          type: 'Array',
          variablesReference: 9,
          indexedVariables: 2,
          collectionKind: 'array',
        };
      },
    });

    expect(await evaluateReadOnly(kernel, '   ')).toEqual({
      ok: false,
      message: 'Enter an expression to inspect.',
      sideEffect: false,
    });
    expect(kernel.requestDebug).not.toHaveBeenCalled();

    const ok = await evaluateReadOnly(kernel, 'arr.slice(0, 2)');
    expect(ok).toEqual({
      ok: true,
      variable: {
        name: 'arr.slice(0, 2)',
        value: 'Array(2) [10, 20]',
        type: 'Array',
        variablesReference: 9,
        indexedVariables: 2,
        collectionKind: 'array',
        evaluateName: 'arr.slice(0, 2)',
      },
    });
    expect(kernel.requestDebug).toHaveBeenCalledWith(
      expect.objectContaining({
        command: 'evaluate',
        arguments: { expression: 'arr.slice(0, 2)', context: 'watch', readOnly: true },
      }),
    );

    const blocked = await evaluateReadOnly(kernel, 'arr.push(1)');
    expect(blocked).toMatchObject({ ok: false, sideEffect: true });
  });

  it('formats filtered pageRangeLabel summaries with unfilteredTotal', () => {
    expect(pageRangeLabel({ start: 0, count: 12, total: 12, unfilteredTotal: 5000 })).toBe(
      '1–12 of 12 (5,000 total)',
    );
    expect(pageRangeLabel({ start: 0, count: 0, total: 0, unfilteredTotal: 5000 })).toBe(
      '0 of 5,000 matched',
    );
    expect(pageRangeLabel({ start: 0, count: 0, total: 12, unfilteredTotal: 5000 })).toBe(
      '0 of 12 (5,000 total)',
    );
  });

  it('fetches richInspectVariables bundles and returns null on missing or failed responses (#1105)', async () => {
    const kernel = debugKernel({
      richInspectVariables: (args: Record<string, unknown>) => {
        if (args.variableName === 'boom') throw new Error('unsupported');
        if (args.variableName === 'empty') return { data: null };
        return {
          data: { 'text/plain': 'hello', 'text/html': '<b>hello</b>' },
          metadata: { 'text/html': { isolated: false } },
        };
      },
    });

    expect(await richInspectVariable(kernel, '   ')).toBeNull();
    expect(kernel.requestDebug).not.toHaveBeenCalled();

    expect(await richInspectVariable(kernel, 'df')).toEqual({
      data: { 'text/plain': 'hello', 'text/html': '<b>hello</b>' },
      metadata: { 'text/html': { isolated: false } },
    });
    expect(kernel.requestDebug).toHaveBeenCalledWith(
      expect.objectContaining({
        command: 'richInspectVariables',
        arguments: { variableName: 'df' },
      }),
    );

    expect(await richInspectVariable(kernel, 'empty')).toBeNull();
    expect(await richInspectVariable(kernel, 'boom')).toBeNull();
  });

  it('chooses defaultModalView and modalViewAvailability by variable shape (#1105)', () => {
    expect(
      defaultModalView({ type: 'Table', variablesReference: 0, collectionKind: 'table' }),
    ).toBe('table');
    expect(defaultModalView({ type: 'DataFrame', variablesReference: 5 })).toBe('table');
    expect(defaultModalView({ type: 'DataFrame', variablesReference: 0 })).toBe('table');
    expect(
      defaultModalView({ type: 'number', variablesReference: 0, collectionKind: 'primitive' }),
    ).toBe('raw');
    expect(
      defaultModalView({ type: 'Array', variablesReference: 5, collectionKind: 'array' }),
    ).toBe('table');
    expect(defaultModalView({ type: 'Map', variablesReference: 5, collectionKind: 'map' })).toBe(
      'table',
    );
    expect(defaultModalView({ type: 'Set', variablesReference: 5, collectionKind: 'set' })).toBe(
      'table',
    );
    expect(
      defaultModalView({
        type: 'Float64Array',
        variablesReference: 5,
        collectionKind: 'typedarray',
      }),
    ).toBe('table');
    expect(
      defaultModalView({ type: 'Object', variablesReference: 5, collectionKind: 'object' }),
    ).toBe('tree');
    expect(defaultModalView({ type: 'dict', variablesReference: 5 })).toBe('tree');

    expect(modalViewAvailability({ variablesReference: 0 }, false)).toEqual({
      table: false,
      tree: false,
      raw: true,
    });
    expect(modalViewAvailability({ variablesReference: 0 }, true)).toEqual({
      table: true,
      tree: false,
      raw: true,
    });
    expect(modalViewAvailability({ variablesReference: 7 }, false)).toEqual({
      table: true,
      tree: true,
      raw: true,
    });
  });

  it('extracts DataResource tables, HTML, valid base64 images, JSON, plain text, and fallback (#1105)', () => {
    expect(extractRichContent(null, 'fallback text')).toEqual({
      text: 'fallback text',
      copyText: 'fallback text',
      textKind: 'fallback',
    });

    const tableRes = {
      schema: { fields: [{ name: 'a', type: 'number' }] },
      data: [{ a: 1 }],
    };
    const rich = extractRichContent(
      {
        data: {
          [DATA_RESOURCE_MIME]: tableRes,
          'text/html': ['<div>', 'hi', '</div>'],
          'image/png': 'iVBORw0K\nGg==',
          'application/json': '{"a":1}',
        },
        metadata: {},
      },
      'fallback',
    );
    expect(rich.tableResource).toEqual(tableRes);
    expect(rich.html).toBe('<div>hi</div>');
    expect(rich.imageSrc).toBe('data:image/png;base64,iVBORw0KGg==');
    expect(rich.imageMime).toBe('image/png');
    expect(rich.text).toBe('{\n  "a": 1\n}');
    expect(rich.textKind).toBe('json');

    // Rejects invalid base64 image payloads (including malformed padding) and formats object JSON / text/plain properly.
    const badImg = extractRichContent(
      {
        data: {
          'image/png': 'not valid base64 <script>',
          'image/jpeg': '====',
          'text/plain': 'plain body',
        },
        metadata: {},
      },
      'fallback',
    );
    expect(badImg.imageSrc).toBeUndefined();
    expect(badImg.text).toBe('plain body');
    expect(badImg.textKind).toBe('plain');

    const objJson = extractRichContent(
      { data: { 'application/json': { nested: [1, 2] } }, metadata: {} },
      'fallback',
    );
    expect(objJson.text).toBe('{\n  "nested": [\n    1,\n    2\n  ]\n}');
    expect(objJson.textKind).toBe('json');
    expect(objJson.copyText).toBe(objJson.text);
    expect(rich.copyText).toBe('{\n  "a": 1\n}');
  });

  it('keeps colored text/plain for rendering and gives plain copyText (#1196)', () => {
    const colored = "{ name: \u001b[32m'Io'\u001b[39m, n: \u001b[33m1.5\u001b[39m }";
    const rich = extractRichContent(
      { data: { 'text/plain': [colored] }, metadata: {} },
      'Array(4)',
    );
    expect(rich.text).toBe(colored);
    expect(rich.copyText).toBe("{ name: 'Io', n: 1.5 }");
    expect(rich.textKind).toBe('plain');
    // A kernel with no rich text: the fallback value is copied as plain text too.
    expect(extractRichContent(null, '\u001b[31mred\u001b[0m').copyText).toBe('red');
  });

  it('strips ANSI escapes from variable values and types at the source (#1196)', () => {
    const [v] = readVariables({
      variables: [
        {
          name: 'o',
          value: "{ a: \u001b[33m1\u001b[39m, s: \u001b[32m'x'\u001b[39m }",
          type: '\u001b[1mObject\u001b[22m',
          variablesReference: 3,
        },
      ],
    });
    expect(v?.value).toBe("{ a: 1, s: 'x' }");
    expect(v?.type).toBe('Object');
  });

  it('strips ANSI escapes from the result and type of evaluateReadOnly (#1196)', async () => {
    const kernel = debugKernel({
      evaluate: {
        result: "[ { name: \u001b[32m'Io'\u001b[39m } ]",
        type: '\u001b[1mArray\u001b[22m',
        variablesReference: 4,
      },
    });
    const res = await evaluateReadOnly(kernel, 'moons');
    expect(res.ok).toBe(true);
    if (!res.ok) return;
    expect(res.variable.value).toBe("[ { name: 'Io' } ]");
    expect(res.variable.type).toBe('Array');
  });
});
