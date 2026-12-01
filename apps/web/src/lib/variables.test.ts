import { describe, expect, it } from 'vitest';
import { debugKernel } from '../test/debug-kernel';
import {
  canListVariables,
  childVariables,
  childVariablesPage,
  compactValueText,
  inspectVariables,
  inspectorCapabilities,
  readVariables,
  valueTone,
  variableBadge,
  type Variable,
} from './variables';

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

  it('knows a kernel with or without the debugger (legacy and protocol 5.5)', async () => {
    expect(await canListVariables(debugKernel({}))).toBe(true);
    expect(await canListVariables(debugKernel({}, { supported_features: ['debugger'] }))).toBe(
      true,
    );
    expect(await canListVariables(debugKernel({}, { debugger: false }))).toBe(false);
    expect(await canListVariables(debugKernel({}, {}))).toBe(false);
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
});
