// @vitest-environment node
import { YNotebook } from '@jupyter/ydoc';
import type { Kernel } from '@jupyterlab/services';
import { afterEach, describe, expect, it, vi } from 'vitest';
import {
  codePointLength,
  codePointToOffset,
  lineColumnToCodePoint,
  lineText,
  offsetToCodePoint,
  offsetToLineColumn,
} from './code-points';
import { CODE_TOOL_TIMEOUT_MS, MAX_COMPLETIONS } from './code-tools';
import { createNotebookExtension, RUNS_CODE, type NotebookTarget } from './index';
import type { AgentLanguageService } from './types';

function notebookWith(cells: { type: 'code' | 'markdown'; source: string }[]) {
  const notebook = YNotebook.create();
  cells.forEach((cell, index) =>
    notebook.insertCell(index, { cell_type: cell.type, source: cell.source }),
  );
  return notebook;
}

function target(overrides: Partial<NotebookTarget> = {}): NotebookTarget {
  return {
    notebook: () => undefined,
    kernel: () => null,
    ...overrides,
  };
}

type Result = { output?: { type: string; text: string }[]; isError?: boolean };

async function run(
  name: string,
  args: Record<string, unknown>,
  at: NotebookTarget,
  signal?: AbortSignal,
): Promise<{ text: string; error: boolean }> {
  const found = createNotebookExtension(at, async () => true).tools!.find(
    tool => tool.name === name,
  );
  if (!found) throw new Error(`No tool named ${name}`);
  const result = (await found.execute(
    args,
    {} as never,
    {
      abortSignal: signal,
    } as never,
  )) as Result;
  return {
    text: (result.output ?? []).map(block => block.text).join('\n'),
    error: !!result.isError,
  };
}

/** A kernel that answers inspection with `reply`, synchronously or not. */
function inspectingKernel(reply: unknown | Promise<unknown>) {
  return {
    requestInspect: vi.fn(() => Promise.resolve(reply)),
  } as unknown as Kernel.IKernelConnection;
}

/** A kernel that answers completion with `reply`. */
function completingKernel(reply: unknown) {
  return {
    requestComplete: vi.fn(async () => reply),
  } as unknown as Kernel.IKernelConnection;
}

function languageWith(answer: {
  check?: Awaited<ReturnType<AgentLanguageService['check']>>;
  definition?: Awaited<ReturnType<AgentLanguageService['definition']>>;
}): AgentLanguageService {
  return {
    check: vi.fn(async () => answer.check ?? null),
    definition: vi.fn(async () => answer.definition ?? null),
  } as unknown as AgentLanguageService;
}

afterEach(() => {
  vi.useRealTimers();
});

describe('code points', () => {
  it('counts a surrogate pair as one code point and converts both ways', () => {
    const code = 'a😀b';
    expect(codePointLength(code)).toBe(3);
    expect(codePointToOffset(code, 1)).toBe(1);
    expect(codePointToOffset(code, 2)).toBe(3);
    expect(codePointToOffset(code, 3)).toBe(4);
    expect(offsetToCodePoint(code, 3)).toBe(2);
    expect(codePointToOffset(code, 99)).toBe(code.length);
  });

  it('reports 1-based lines and columns in code points across é, CJK and an emoji', () => {
    const code = 'aé\n😀中';
    expect(codePointLength(code)).toBe(5);
    expect(offsetToLineColumn(code, 0)).toEqual({ line: 1, column: 1 });
    expect(offsetToLineColumn(code, 1)).toEqual({ line: 1, column: 2 });
    expect(offsetToLineColumn(code, 2)).toEqual({ line: 1, column: 3 });
    expect(offsetToLineColumn(code, 3)).toEqual({ line: 2, column: 1 });
    expect(offsetToLineColumn(code, 5)).toEqual({ line: 2, column: 2 });
    expect(offsetToLineColumn(code, 6)).toEqual({ line: 2, column: 3 });
    expect(lineText(code, 2)).toBe('😀中');
    expect(lineText(code, 3)).toBe('');
  });

  it('converts a line and column back to a code-point offset, null outside the code', () => {
    const code = 'aé\n😀中';
    expect(lineColumnToCodePoint(code, 1, 1)).toBe(0);
    expect(lineColumnToCodePoint(code, 1, 2)).toBe(1);
    expect(lineColumnToCodePoint(code, 2, 1)).toBe(3);
    expect(lineColumnToCodePoint(code, 2, 2)).toBe(4);
    expect(lineColumnToCodePoint(code, 2, 3)).toBe(5);
    expect(lineColumnToCodePoint('😀\n😀x', 2, 2)).toBe(3);
    expect(lineColumnToCodePoint(code, 2, 4)).toBeNull();
    expect(lineColumnToCodePoint(code, 3, 1)).toBeNull();
    expect(lineColumnToCodePoint(code, 0, 1)).toBeNull();
  });
});

describe('code_check', () => {
  it('reports each type error as line:column severity TS<code>: message', async () => {
    const service = languageWith({
      check: [
        {
          start: 6,
          end: 7,
          severity: 'error',
          code: 2322,
          message: 'Type number is not assignable',
        },
        { start: 0, end: 5, severity: 'warning', message: 'Unused' },
      ],
    });
    const { text, error } = await run(
      'code_check',
      { code: 'const n: string = 1;' },
      target({ languageService: () => service }),
    );
    expect(error).toBe(false);
    expect(text).toBe('1:7 error TS2322: Type number is not assignable\n1:1 warning: Unused');
  });

  it('counts lines and columns in code points on non-ASCII lines', async () => {
    const code = 'const é = 1;\nconst 中 = "😀";\nconst n: string = 1;';
    const start = [...code].length - 2;
    const service = languageWith({
      check: [{ start, end: start + 1, severity: 'error', code: 2322, message: 'bad' }],
    });
    const { text } = await run('code_check', { code }, target({ languageService: () => service }));
    expect(text).toBe('3:19 error TS2322: bad');
  });

  it('checks an existing cell by index, counting Markdown cells', async () => {
    const notebook = notebookWith([
      { type: 'markdown', source: '# Notes' },
      { type: 'code', source: 'let n = 1;' },
    ]);
    const check = vi.fn(async () => []);
    const { text } = await run(
      'code_check',
      { cell: 1 },
      target({ notebook: () => notebook, languageService: () => ({ check }) as never }),
    );
    expect(text).toBe('No type errors.');
    expect(check).toHaveBeenCalledWith('let n = 1;', undefined);
  });

  it('says so when the kernel cannot check, cannot tell yet, or gives up', async () => {
    const code = 'const n = 1;';
    const missing = await run('code_check', { code }, target());
    expect(missing.error).toBe(true);
    expect(missing.text).toContain('Type checking is not available on this kernel');

    const closed = await run(
      'code_check',
      { code },
      target({ languageService: () => ({ check: async () => 'unavailable' }) as never }),
    );
    expect(closed.error).toBe(true);
    expect(closed.text).toContain('Show or Hide Type Errors');

    const unknown = await run(
      'code_check',
      { code },
      target({ languageService: () => ({ check: async () => null }) as never }),
    );
    expect(unknown.error).toBe(false);
    expect(unknown.text).toContain("can't tell yet");
  });

  it('rejects both code and a cell, a Markdown cell, and an index past the end', async () => {
    const notebook = notebookWith([
      { type: 'markdown', source: '# Notes' },
      { type: 'code', source: 'x' },
    ]);
    const at = target({
      notebook: () => notebook,
      languageService: () => ({ check: async () => [] }) as never,
    });
    expect((await run('code_check', { code: 'x', cell: 1 }, at)).text).toContain('not both');
    expect((await run('code_check', { cell: 0 }, at)).text).toContain('is a markdown cell');
    expect((await run('code_check', { cell: 9 }, at)).text).toContain('No cell 9 (2 cells)');
    expect((await run('code_check', {}, at)).text).toContain('not both');
  });
});

describe('code_inspect', () => {
  it('returns the plain text the kernel found, without ANSI escapes', async () => {
    const kernel = inspectingKernel({
      content: {
        status: 'ok',
        found: true,
        data: { 'text/plain': '\u001b[1m(property) n: number\u001b[0m\n' },
      },
    });
    const { text, error } = await run(
      'code_inspect',
      { code: 'const n = 1;' },
      target({ kernel: () => kernel }),
    );
    expect(error).toBe(false);
    expect(text).toBe('(property) n: number');
    expect(kernel.requestInspect).toHaveBeenCalledWith({
      code: 'const n = 1;',
      cursor_pos: 12,
      detail_level: 0,
    });
  });

  it('sends the cursor in code points, unchanged, and defaults it to the end', async () => {
    const kernel = inspectingKernel({
      content: { status: 'ok', found: true, data: { 'text/plain': 'é' } },
    });
    const at = target({ kernel: () => kernel });
    const code = 'const é = "😀"';
    await run('code_inspect', { code, cursor: 5 }, at);
    expect(kernel.requestInspect).toHaveBeenCalledWith({
      code,
      cursor_pos: 5,
      detail_level: 0,
    });

    await run('code_inspect', { code: 'a😀中' }, at);
    expect(kernel.requestInspect).toHaveBeenLastCalledWith({
      code: 'a😀中',
      cursor_pos: 3,
      detail_level: 0,
    });
  });

  it('says nothing is there, or what the kernel answered with, without failing', async () => {
    const nothing = await run(
      'code_inspect',
      { code: 'x', cursor: 0 },
      target({ kernel: () => inspectingKernel({ content: { status: 'ok', found: false } }) }),
    );
    expect(nothing).toEqual({ text: 'Nothing found at the cursor.', error: false });

    const failed = await run(
      'code_inspect',
      { code: 'x' },
      target({
        kernel: () =>
          inspectingKernel({ content: { status: 'error', ename: 'NameError', evalue: 'nope' } }),
      }),
    );
    expect(failed).toEqual({ text: 'NameError: nope', error: true });
  });

  it('fails without a kernel, past the end of the code, after 10 seconds, or when stopped', async () => {
    expect((await run('code_inspect', { code: 'x' }, target())).text).toContain(
      'no running kernel',
    );

    expect(
      (
        await run(
          'code_inspect',
          { code: 'x', cursor: 5 },
          target({ kernel: () => inspectingKernel({}) }),
        )
      ).text,
    ).toContain('past the end of the code');

    vi.useFakeTimers();
    const never = new Promise(() => {});
    const waiting = run(
      'code_inspect',
      { code: 'x' },
      target({ kernel: () => inspectingKernel(never) }),
    );
    await vi.advanceTimersByTimeAsync(CODE_TOOL_TIMEOUT_MS);
    expect((await waiting).text).toContain('did not answer in 10 seconds');
    vi.useRealTimers();

    const controller = new AbortController();
    const stopped = run(
      'code_inspect',
      { code: 'x' },
      target({ kernel: () => inspectingKernel(never) }),
      controller.signal,
    );
    controller.abort();
    expect((await stopped).text).toContain('stopped');
  });
});

describe('code_complete', () => {
  it('lists matches with their types, what it left out, and what they replace', async () => {
    const matches = Array.from({ length: MAX_COMPLETIONS + 2 }, (_, i) => `name${i}`);
    const kernel = completingKernel({
      content: {
        status: 'ok',
        matches,
        cursor_start: 2,
        cursor_end: 2,
        metadata: { _jupyter_types_experimental: [{ text: 'name0', type: 'function' }] },
      },
    });
    const { text, error } = await run(
      'code_complete',
      { code: 'const n = 1;', cursor: 2 },
      target({ kernel: () => kernel }),
    );
    expect(error).toBe(false);
    const lines = text.split('\n');
    expect(lines[0]).toBe('name0\tfunction');
    expect(lines[1]).toBe('name1');
    expect(lines).toHaveLength(MAX_COMPLETIONS + 2);
    expect(lines[MAX_COMPLETIONS]).toBe('2 more');
    expect(lines[MAX_COMPLETIONS + 1]).toBe('Replaces code points 2-2.');
  });

  it('says there are no completions, and still names the range', async () => {
    const { text } = await run(
      'code_complete',
      { code: 'x.' },
      target({
        kernel: () =>
          completingKernel({
            content: { status: 'ok', matches: [], cursor_start: 2, cursor_end: 2 },
          }),
      }),
    );
    expect(text).toBe('No completions.\nReplaces code points 2-2.');
  });

  it('fails a cursor past the end of the code', async () => {
    const { text, error } = await run(
      'code_complete',
      { code: 'x', cursor: 2 },
      target({ kernel: () => completingKernel({}) }),
    );
    expect(error).toBe(true);
    expect(text).toContain('past the end of the code');
  });
  it('fails without a kernel, after 10 seconds, when stopped, or when the request fails', async () => {
    const missing = await run('code_complete', { code: 'x' }, target());
    expect(missing.error).toBe(true);
    expect(missing.text).toContain('no running kernel');

    const never = new Promise(() => {});
    const hanging = {
      requestComplete: vi.fn(() => never),
    } as unknown as Kernel.IKernelConnection;
    vi.useFakeTimers();
    const waiting = run('code_complete', { code: 'x' }, target({ kernel: () => hanging }));
    await vi.advanceTimersByTimeAsync(CODE_TOOL_TIMEOUT_MS);
    const timedOut = await waiting;
    expect(timedOut.error).toBe(true);
    expect(timedOut.text).toContain('did not answer in 10 seconds');
    vi.useRealTimers();

    const controller = new AbortController();
    const stopped = run(
      'code_complete',
      { code: 'x' },
      target({ kernel: () => hanging }),
      controller.signal,
    );
    controller.abort();
    expect(await stopped).toEqual({ text: 'The request was stopped.', error: true });

    const already = new AbortController();
    already.abort();
    expect(
      await run('code_complete', { code: 'x' }, target({ kernel: () => hanging }), already.signal),
    ).toEqual({ text: 'The request was stopped.', error: true });

    const disposed = {
      requestComplete: vi.fn(() => Promise.reject(new Error('Kernel is disposed'))),
    } as unknown as Kernel.IKernelConnection;
    expect(await run('code_complete', { code: 'x' }, target({ kernel: () => disposed }))).toEqual({
      text: 'The kernel did not answer: Kernel is disposed',
      error: true,
    });
  });
});

describe('code_definition cursor', () => {
  it('sends a code-point cursor past astral characters earlier in the cell', async () => {
    const source = 'const s = "😀"; foo\n😀 bar';
    const notebook = notebookWith([{ type: 'code', source }]);
    const service = languageWith({ definition: [] });
    const at = target({ notebook: () => notebook, languageService: () => service });
    // `foo` ends at line 1, column 19 (code points); `bar` starts at line 2, column 3.
    await run('code_definition', { cell: 0, line: 1, column: 19 }, at);
    await run('code_definition', { cell: 0, line: 2, column: 3 }, at);
    expect(vi.mocked(service.definition).mock.calls.map(call => call[1])).toEqual([18, 21]);
  });
});

describe('code_check and code_definition when stopped', () => {
  it('say the request stopped instead of "try again" or "no definition"', async () => {
    const controller = new AbortController();
    const service: AgentLanguageService = {
      check: async () => {
        controller.abort();
        return null;
      },
      definition: async () => {
        controller.abort();
        return null;
      },
    };
    const notebook = notebookWith([{ type: 'code', source: 'const n = 1;' }]);
    const at = target({ notebook: () => notebook, languageService: () => service });
    expect(await run('code_check', { code: 'n' }, at, controller.signal)).toEqual({
      text: 'The request was stopped.',
      error: true,
    });
    const second = new AbortController();
    service.definition = async () => {
      second.abort();
      return null;
    };
    expect(
      await run('code_definition', { cell: 0, line: 1, column: 7 }, at, second.signal),
    ).toEqual({ text: 'The request was stopped.', error: true });
  });
});

describe('code_definition', () => {
  it('names each place by notebook cell, counting Markdown cells, with that line', async () => {
    const notebook = notebookWith([
      { type: 'code', source: 'const total = 1;' },
      { type: 'markdown', source: '# Notes' },
      { type: 'code', source: 'console.log(total);' },
    ]);
    const definition = vi.fn(async () => [{ cell: 0, start: 6, end: 11 }]);
    const languageService = () =>
      ({ check: async () => [], definition }) as unknown as AgentLanguageService;
    const { text, error } = await run(
      'code_definition',
      { cell: 2, line: 1, column: 13 },
      target({ notebook: () => notebook, languageService }),
    );
    expect(error).toBe(false);
    expect(text).toBe('cell 0, line 1, column 7: const total = 1;');
    expect(definition).toHaveBeenCalledWith(2, 12, undefined);
  });

  it('names a definition in a later cell with that cell’s line', async () => {
    const notebook = notebookWith([
      { type: 'code', source: 'const total = 1;' },
      { type: 'markdown', source: '# Notes' },
      { type: 'code', source: 'console.log(total);' },
    ]);
    const definition = vi.fn(async () => [{ cell: 2, start: 12, end: 17 }]);
    const { text } = await run(
      'code_definition',
      { cell: 0, line: 1, column: 7 },
      target({
        notebook: () => notebook,
        languageService: () =>
          ({ check: async () => [], definition }) as unknown as AgentLanguageService,
      }),
    );
    expect(text).toBe('cell 2, line 1, column 13: console.log(total);');
  });

  it('says there is no definition, or that go-to-definition is unavailable', async () => {
    const notebook = notebookWith([{ type: 'code', source: 'const total = 1;' }]);
    const none = await run(
      'code_definition',
      { cell: 0, line: 1, column: 7 },
      target({ notebook: () => notebook, languageService: () => languageWith({ definition: [] }) }),
    );
    expect(none).toEqual({ text: 'No definition found in the notebook.', error: false });

    const unavailable = await run(
      'code_definition',
      { cell: 0, line: 1, column: 7 },
      target({ notebook: () => notebook }),
    );
    expect(unavailable.error).toBe(true);
    expect(unavailable.text).toContain('Go to definition is not available');
  });

  it('fails a Markdown cell, a bad line or column, and a missing notebook', async () => {
    const notebook = notebookWith([
      { type: 'markdown', source: '# Notes' },
      { type: 'code', source: 'const total = 1;' },
    ]);
    const at = target({
      notebook: () => notebook,
      languageService: () => languageWith({ definition: [] }),
    });
    expect((await run('code_definition', { cell: 0, line: 1, column: 1 }, at)).text).toContain(
      'is a markdown cell',
    );
    expect((await run('code_definition', { cell: 1, line: 9, column: 1 }, at)).text).toContain(
      'outside cell 1',
    );
    expect((await run('code_definition', { cell: 9, line: 1, column: 1 }, at)).text).toContain(
      'No cell 9',
    );
    expect(
      (await run('code_definition', { cell: 1, line: 1, column: 1 }, target())).text,
    ).toContain('No notebook is open');
  });
});

describe('the code tools in the extension', () => {
  it('are four read-only tools outside RUNS_CODE', () => {
    const names = createNotebookExtension(target(), async () => true).tools!.map(tool => tool.name);
    for (const name of ['code_check', 'code_inspect', 'code_complete', 'code_definition']) {
      expect(names).toContain(name);
      expect(RUNS_CODE.has(name)).toBe(false);
    }
  });
});
