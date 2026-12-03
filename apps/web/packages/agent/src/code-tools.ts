// Read-only code tools for the built-in agent (#1151): ask the open
// notebook's kernel about code before editing or running a cell, the way an
// editor's language server answers a hover, a completion or a go-to, plus a
// type check for a cell that hasn't run yet.
//
// Nothing here runs in the runtime, in the kernel or on disk, so the tools
// need no approval: `code_check` goes through the type-errors comm the
// app's own type errors use, and `code_inspect` / `code_complete` through
// `kernel.requestInspect` / `requestComplete`, as the editor's tooltip and
// completer do. `code_definition` goes through the TypeScript language
// service the app runs for go-to-definition. All of them fail, rather than
// guess, when the kernel doesn't serve them.

import { type Kernel, type KernelMessage } from '@jupyterlab/services';
import type { ISharedNotebook } from '@jupyter/ydoc';
import { defineTool } from '@earendil-works/pi-durable';
import { int, obj, opt, str } from '@earendil-works/pi-schema';
import { stripAnsi } from './ansi';
import {
  codePointLength,
  codePointToOffset,
  lineColumnToCodePoint,
  lineText,
  offsetToLineColumn,
} from './code-points';
import { clip, fail, text } from './output';
import type { AgentLanguageService, DefinitionSpot, KernelDiagnostic } from './types';

/** How long a kernel request may take before the tool gives up (#1151). */
export const CODE_TOOL_TIMEOUT_MS = 10_000;

/** The most completions one `code_complete` result lists (#1151). */
export const MAX_COMPLETIONS = 50;

/** The most characters one definition line keeps in a `code_definition` result (#1151). */
export const MAX_DEFINITION_LINE = 200;

/**
 * What the code tools act on: the same getters the notebook tools read, so
 * they follow the notebook the person has open now (#1151).
 */
export interface CodeToolTarget {
  notebook(): ISharedNotebook | undefined;
  kernel(): Kernel.IKernelConnection | null | undefined;
  languageService?(): AgentLanguageService | undefined;
}

const NO_TYPE_CHECK =
  'Type checking is not available on this kernel: it needs a TypeScript or JavaScript ' +
  'cdp-kernel notebook with type errors on (View > Show or Hide Type Errors).';

const NO_DEFINITION =
  'Go to definition is not available on this kernel: it needs a TypeScript or JavaScript ' +
  'cdp-kernel notebook.';

const STOPPED = 'The request was stopped.';

type Waited<T> =
  | { kind: 'reply'; reply: T }
  | { kind: 'timeout' }
  | { kind: 'aborted' }
  | { kind: 'failed'; message: string };

/**
 * `done`, or whichever comes first of a timeout, the run's abort signal and
 * the request failing: the kernel may be gone, and a tool mustn't hold a run
 * up on it.
 */
function waitForReply<T>(done: Promise<T>, signal: AbortSignal | undefined): Promise<Waited<T>> {
  if (signal?.aborted) return Promise.resolve({ kind: 'aborted' });
  return new Promise(resolve => {
    let settled = false;
    const finish = (waited: Waited<T>) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      signal?.removeEventListener('abort', onAbort);
      resolve(waited);
    };
    const timer = setTimeout(() => finish({ kind: 'timeout' }), CODE_TOOL_TIMEOUT_MS);
    const onAbort = () => finish({ kind: 'aborted' });
    signal?.addEventListener('abort', onAbort, { once: true });
    done.then(
      reply => finish({ kind: 'reply', reply }),
      (err: unknown) => finish({ kind: 'failed', message: errorMessage(err) }),
    );
  });
}

function errorMessage(err: unknown): string {
  return err instanceof Error ? err.message : String(err);
}

/** The failure a waited-for reply that never came gets (#1151). */
function unanswered(waited: Waited<unknown>): string | undefined {
  if (waited.kind === 'aborted') return STOPPED;
  if (waited.kind === 'timeout') {
    return `The kernel did not answer in ${CODE_TOOL_TIMEOUT_MS / 1000} seconds.`;
  }
  if (waited.kind === 'failed') return `The kernel did not answer: ${waited.message}`;
  return undefined;
}

/** The error a reply reports, or undefined when it succeeded (#1151). */
function replyError(content: { status?: unknown; ename?: unknown; evalue?: unknown }) {
  if (content.status === 'ok') return undefined;
  const name = typeof content.ename === 'string' ? content.ename : 'Error';
  const value = typeof content.evalue === 'string' ? content.evalue : '';
  return value ? `${name}: ${value}` : name;
}

/** A cursor for a kernel request, or the failure when it is past the code (#1151). */
function cursorFor(code: string, cursor: number | undefined): number | string {
  const length = codePointLength(code);
  if (cursor !== undefined && cursor > length) {
    return `cursor ${cursor} is past the end of the code (${length} code points).`;
  }
  return cursor ?? length;
}

/** The MIME bundle's plain text, as a string (#1151). */
function plainText(data: unknown): string {
  if (!data || typeof data !== 'object') return '';
  const value = (data as Record<string, unknown>)['text/plain'];
  if (typeof value === 'string') return value;
  if (Array.isArray(value)) return value.filter(v => typeof v === 'string').join('');
  return '';
}

/** A completion's type by its text, when the kernel sends them (#1151). */
function completionTypes(metadata: unknown): Map<string, string> {
  const types = new Map<string, string>();
  if (!metadata || typeof metadata !== 'object') return types;
  const list = (metadata as Record<string, unknown>)['_jupyter_types_experimental'];
  if (!Array.isArray(list)) return types;
  for (const item of list) {
    if (!item || typeof item !== 'object') continue;
    const { text: name, type } = item as { text?: unknown; type?: unknown };
    if (typeof name === 'string' && typeof type === 'string' && type) types.set(name, type);
  }
  return types;
}

/** One type error as the tool reports it: `line:column severity [TS<code>:] message` (#1151). */
function describeDiagnostic(code: string, diagnostic: KernelDiagnostic): string {
  const { line, column } = offsetToLineColumn(code, codePointToOffset(code, diagnostic.start));
  const type = diagnostic.code === undefined ? '' : ` TS${diagnostic.code}`;
  return `${line}:${column} ${diagnostic.severity}${type}: ${diagnostic.message}`;
}

/** One definition as the tool reports it: where it is and the line it is on (#1151). */
function describeSpot(notebook: ISharedNotebook, spot: DefinitionSpot): string {
  const cell = notebook.cells[spot.cell];
  const where = `cell ${spot.cell}`;
  if (!cell) return where;
  const source = cell.getSource();
  const { line, column } = offsetToLineColumn(source, codePointToOffset(source, spot.start));
  const found = lineText(source, line).trim().slice(0, MAX_DEFINITION_LINE);
  return found
    ? `${where}, line ${line}, column ${column}: ${found}`
    : `${where}, line ${line}, column ${column}`;
}

/** The four code tools, in the order the agent lists them (#1151). */
export function createCodeTools(target: CodeToolTarget) {
  const check = defineTool({
    name: 'code_check',
    description:
      'Type-check code without running it: give `code` (a cell you are about to insert or edit) ' +
      'or `cell` (an existing code cell), not both. Each error comes as `line:column severity ' +
      'TS<code>: message`, lines and columns counting from 1 in code points, against the cells ' +
      'that already ran. Failures are worth fixing before you run the cell; a kernel that cannot ' +
      'check says so. Use it instead of running code just to see whether it compiles.',
    parameters: obj({
      code: opt(str()),
      cell: opt(int({ minimum: 0 })),
    }),
    replay: 'safe',
    execute: async (args, _api, context) => {
      const hasCode = typeof args.code === 'string';
      const hasCell = args.cell !== undefined;
      if (hasCode === hasCell) return fail('Give either code or a cell index, not both.');
      let code: string;
      if (hasCode) {
        code = args.code!;
      } else {
        const notebook = target.notebook();
        if (!notebook) return fail('No notebook is open.');
        const cell = notebook.cells[args.cell!];
        if (!cell) return fail(`No cell ${args.cell} (${notebook.cells.length} cells).`);
        if (cell.cell_type !== 'code') {
          return fail(`Cell ${args.cell} is a ${cell.cell_type} cell, not a code cell.`);
        }
        code = cell.getSource();
      }
      const service = target.languageService?.();
      if (!service) return fail(NO_TYPE_CHECK);
      const errors = await service.check(code, context.abortSignal);
      // A stopped check answers `null`; say it stopped, not "try again".
      if (context.abortSignal?.aborted) return fail(STOPPED);
      if (errors === 'unavailable') return fail(NO_TYPE_CHECK);
      if (errors === null) {
        return text(
          "The kernel can't tell yet (TypeScript may still be loading, or the check went over its budget). Try again shortly.",
        );
      }
      if (errors.length === 0) return text('No type errors.');
      return text(clip(errors.map(error => describeDiagnostic(code, error)).join('\n')));
    },
  });

  const inspect = defineTool({
    name: 'code_inspect',
    description:
      "Describe the name at `cursor` in `code`, the way an editor's hover does: its documentation " +
      'and type, as the kernel knows it. Ask about a name you have not used in this notebook before ' +
      'writing a cell that calls it. `cursor` is a code-point offset into `code`, default the end of ' +
      '`code`, so code that ends at the name to ask about works. Works on any Jupyter kernel.',
    parameters: obj({
      code: str(),
      cursor: opt(int({ minimum: 0 })),
    }),
    replay: 'safe',
    execute: async (args, _api, context) => {
      const kernel = target.kernel();
      if (!kernel) return fail('The notebook has no running kernel.');
      const cursor = cursorFor(args.code, args.cursor);
      if (typeof cursor === 'string') return fail(cursor);
      const waited = await waitForReply(
        kernel.requestInspect({ code: args.code, cursor_pos: cursor, detail_level: 0 }),
        context.abortSignal,
      );
      const failure = unanswered(waited);
      if (failure) return fail(failure);
      const content = (waited as { reply: KernelMessage.IInspectReplyMsg }).reply.content as {
        status?: unknown;
        found?: unknown;
        data?: unknown;
        ename?: unknown;
        evalue?: unknown;
      };
      const error = replyError(content);
      if (error) return fail(error);
      if (content.found !== true) return text('Nothing found at the cursor.');
      const found = stripAnsi(plainText(content.data)).trim();
      return text(clip(found) || 'Nothing found at the cursor.');
    },
  });

  const complete = defineTool({
    name: 'code_complete',
    description:
      "List what could come next at `cursor` in `code`, as the editor's completer does: the " +
      "kernel's matches, with their types when it sends them. `cursor` is a code-point offset into " +
      '`code`, default the end of `code`. The result says how many matches it left out and which ' +
      'code points a chosen completion replaces.',
    parameters: obj({
      code: str(),
      cursor: opt(int({ minimum: 0 })),
    }),
    replay: 'safe',
    execute: async (args, _api, context) => {
      const kernel = target.kernel();
      if (!kernel) return fail('The notebook has no running kernel.');
      const cursor = cursorFor(args.code, args.cursor);
      if (typeof cursor === 'string') return fail(cursor);
      const waited = await waitForReply(
        kernel.requestComplete({ code: args.code, cursor_pos: cursor }),
        context.abortSignal,
      );
      const failure = unanswered(waited);
      if (failure) return fail(failure);
      const content = (waited as { reply: KernelMessage.ICompleteReplyMsg }).reply.content as {
        status?: unknown;
        matches?: unknown;
        cursor_start?: unknown;
        cursor_end?: unknown;
        metadata?: unknown;
        ename?: unknown;
        evalue?: unknown;
      };
      const error = replyError(content);
      if (error) return fail(error);
      const matches = Array.isArray(content.matches)
        ? content.matches.filter((match): match is string => typeof match === 'string')
        : [];
      const types = completionTypes(content.metadata);
      const lines = matches.slice(0, MAX_COMPLETIONS).map(match => {
        const type = types.get(match);
        return type ? `${match}\t${type}` : match;
      });
      if (lines.length === 0) lines.push('No completions.');
      if (matches.length > MAX_COMPLETIONS) lines.push(`${matches.length - MAX_COMPLETIONS} more`);
      const start = typeof content.cursor_start === 'number' ? content.cursor_start : cursor;
      const end = typeof content.cursor_end === 'number' ? content.cursor_end : cursor;
      lines.push(`Replaces code points ${start}-${end}.`);
      return text(clip(lines.join('\n')));
    },
  });

  const definition = defineTool({
    name: 'code_definition',
    description:
      'Find where the name at `line` and `column` in code cell `cell` is defined, as go-to-definition ' +
      'does. `line` counts from 1, and `column` from 1 in code points, as the app and the kernel ' +
      'report positions; the answer names each place by notebook cell index, line and column, with ' +
      "that line's text.",
    parameters: obj({
      cell: int({ minimum: 0 }),
      line: int({ minimum: 1 }),
      column: int({ minimum: 1 }),
    }),
    replay: 'safe',
    execute: async (args, _api, context) => {
      const notebook = target.notebook();
      if (!notebook) return fail('No notebook is open.');
      const cell = notebook.cells[args.cell];
      if (!cell) return fail(`No cell ${args.cell} (${notebook.cells.length} cells).`);
      if (cell.cell_type !== 'code') {
        return fail(`Cell ${args.cell} is a ${cell.cell_type} cell, not a code cell.`);
      }
      const source = cell.getSource();
      const cursor = lineColumnToCodePoint(source, args.line, args.column);
      if (cursor === null) {
        return fail(
          `Line ${args.line}, column ${args.column} is outside cell ${args.cell}'s code.`,
        );
      }
      const service = target.languageService?.();
      if (!service) return fail(NO_DEFINITION);
      const answer = await service.definition(args.cell, cursor, context.abortSignal);
      if (context.abortSignal?.aborted) return fail(STOPPED);
      if (answer === 'unavailable') return fail(NO_DEFINITION);
      if (!answer || answer.length === 0) return text('No definition found in the notebook.');
      return text(clip(answer.map(spot => describeSpot(notebook, spot)).join('\n')));
    },
  });

  return [check, inspect, complete, definition];
}
