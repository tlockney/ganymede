/**
 * Journal notifications (#1391): when the app tells the person that the
 * agent in a journal asked them something, or finished. The decision is
 * here, apart from React and from how a notification is shown
 * (`journal-notify-deliver.ts`).
 *
 * Thomas's rules (#697, 2026-11-20): on by default when the agent asks a
 * question or makes an `@` request back; "Notify when finished" is an
 * opt-in per journal; never for the journal the person is looking at.
 */

import { classifyProvenance, sourceOf, type JournalCellData } from './journal';

/**
 * The non-blank lines of Markdown outside fenced code, trimmed. Fences follow
 * CommonMark: up to three spaces of indent, a run of 3+ backticks or tildes
 * (a backtick opener's info string has no backtick), closed by a run of the
 * same character at least as long with nothing but whitespace after it.
 */
function proseLines(markdown: string): string[] {
  const out: string[] = [];
  let fence: { ch: string; len: number } | undefined;
  for (const raw of markdown.split(/\r\n|\r|\n/)) {
    const run = /^ {0,3}(`{3,}|~{3,})(.*)$/.exec(raw);
    const ch = run?.[1]![0];
    if (fence) {
      if (run && ch === fence.ch && run[1]!.length >= fence.len && run[2]!.trim() === '') {
        fence = undefined;
      }
    } else if (run && !(ch === '`' && run[2]!.includes('`'))) {
      fence = { ch: ch!, len: run[1]!.length };
    } else if (raw.trim() !== '') {
      out.push(raw.trim());
    }
  }
  return out;
}

/**
 * A line that starts with an `@` mention of a person: `@name` followed by
 * whitespace, punctuation or the end, and not by `/`, so a line that starts
 * with an npm scope (`@types/node needs an update`) is not a request back.
 */
const MENTION = /^@[\p{L}\p{N}_-]+(?=[\s,:;.!?]|$)/u;

/**
 * The line of an agent's cell that asks, or undefined when none does: the
 * last prose line when it ends with `?` (a question), else the first line
 * that starts with an `@` mention. Fenced code is not prose.
 */
function askingLine(cell: JournalCellData): string | undefined {
  const lines = proseLines(sourceOf(cell));
  const last = lines[lines.length - 1];
  if (last !== undefined && /[?？]$/.test(last)) return last;
  return lines.find(l => MENTION.test(l));
}

/**
 * Whether an agent's cell asks the person something. The journal marks an
 * ask in Markdown the agent wrote (a note; never code it ran or a step it
 * recorded): its last line ends with `?` (a question), or a line starts
 * with an `@` mention (`@thomas can you check…`, the request-back form of
 * the person's own `@agent`). Fenced code is ignored.
 */
export function isAgentAsk(cell: JournalCellData): boolean {
  if (cell.cell_type !== 'markdown') return false;
  const { kind, by } = classifyProvenance(cell);
  if (kind === 'person') return false;
  // A recorded step is never an ask, fenced or not (the server leaves one
  // unfenced when its source has a fence of its own); nor is a cell the
  // notebook's own code wrote through the host API (`by: 'kernel'`).
  if (kind === 'recorded' || by === 'kernel') return false;
  return askingLine(cell) !== undefined;
}

/**
 * What a notification says of an ask: the line that asks (not the cell's
 * first line, which may be a heading or a summary), cut to fit.
 */
export function askBody(cell: JournalCellData, max = 140): string {
  const line = (askingLine(cell) ?? '').replace(/^#+\s*/, '').trim();
  const chars = [...line];
  return chars.length > max ? `${chars.slice(0, max - 1).join('')}…` : line;
}

/** What happened in a journal. */
export type NotifyEvent =
  /** A cell appeared or changed. */
  | { type: 'cell'; cell: JournalCellData }
  /**
   * The agent's session ended: the last agent left the room. `key` tells
   * one ending from another (the same one reported twice has the same key).
   */
  | { type: 'finished'; key: string };

/** What the decision knows. */
export type NotifyState = {
  /** The "Notify when the agent asks" setting. */
  askEnabled: boolean;
  /** This journal's "Notify when finished" opt-in. */
  finishedOptIn: boolean;
  /** The person is looking at this journal: shown, and the page focused. */
  viewing: boolean;
  /** The ids of the cells that were there when the journal opened: history. */
  history: ReadonlySet<string>;
  /** The keys of what was notified already: a cell's id, or `finished:<key>`. */
  notified: ReadonlySet<string>;
};

/** What to do: say it, or why not (the reason is for tests and logs). */
export type NotifyDecision =
  | { notify: true; key: string; kind: 'ask' | 'finished' }
  | {
      notify: false;
      reason:
        'not-an-ask' | 'no-id' | 'history' | 'duplicate' | 'viewing' | 'disabled' | 'no-opt-in';
    };

const no = (reason: Extract<NotifyDecision, { notify: false }>['reason']): NotifyDecision => ({
  notify: false,
  reason,
});

/** Whether to notify for `event`, given `state`. The caller records `key` in `notified` when it does. */
export function shouldNotify(event: NotifyEvent, state: NotifyState): NotifyDecision {
  if (event.type === 'finished') {
    const key = `finished:${event.key}`;
    if (!state.finishedOptIn) return no('no-opt-in');
    if (state.notified.has(key)) return no('duplicate');
    if (state.viewing) return no('viewing');
    return { notify: true, key, kind: 'finished' };
  }
  const { cell } = event;
  if (!isAgentAsk(cell)) return no('not-an-ask');
  // Without an id the same cell can't be told from itself the next time.
  if (cell.id === undefined) return no('no-id');
  if (state.history.has(cell.id)) return no('history');
  if (state.notified.has(cell.id)) return no('duplicate');
  if (!state.askEnabled) return no('disabled');
  if (state.viewing) return no('viewing');
  return { notify: true, key: cell.id, kind: 'ask' };
}
