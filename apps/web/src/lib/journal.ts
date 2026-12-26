/**
 * The journal view's logic (#184), apart from React: what a cell's
 * provenance is, how a folded code cell reads, when the view follows new
 * cells, the status line, and the `@agent` request cell the composer adds.
 *
 * A journal is a notebook an agent keeps through `ganymede mcp`. The cells it
 * writes carry `metadata.ganymede.agent = {by, mode, at, history}`; see
 * Ganymede's docs/mcp.md ("Provenance"). Requests are Markdown cells that
 * start with `@agent`, docs/live-agent-edits.md.
 */

import { outlineOf, type OutlineCell, type OutlineItem } from './outline';

/** A cell as the view reads it: nbformat's JSON, loosely typed. */
export type JournalCellData = {
  id?: string;
  cell_type: string;
  source: string | string[];
  metadata?: unknown;
  execution_count?: number | null;
  outputs?: unknown[];
};

/** Who wrote a cell, in the words the view shows. */
export type ProvenanceKind =
  /** The agent ran it (`mode: executed`). */
  | 'executed'
  /** The agent recorded a step it didn't run here (`mode: recorded`). */
  | 'recorded'
  /** The agent's own note (`mode: note`). */
  | 'note'
  /** Agent metadata without a mode this app knows. */
  | 'agent'
  /** No agent metadata: a person wrote it. */
  | 'person';

export type Provenance = {
  kind: ProvenanceKind;
  /** "Agent ran it", "Recorded step", "Agent note", "Agent", "Person". */
  label: string;
  /** The client's name (`by`), when the cell says. */
  by?: string;
  /** When (`at`), as the cell wrote it. */
  at?: string;
  /** The execution count of a cell the agent ran, when it has one. */
  count?: number;
};

/** An earlier source of a cell the agent revised. */
export type Revision = { source: string; by?: string; at?: string };

const LABELS: Record<ProvenanceKind, string> = {
  executed: 'Agent ran it',
  recorded: 'Recorded step',
  note: 'Agent note',
  agent: 'Agent',
  person: 'Person',
};

const isRecord = (v: unknown): v is Record<string, unknown> =>
  !!v && typeof v === 'object' && !Array.isArray(v);

const text = (v: unknown): string | undefined => (typeof v === 'string' && v ? v : undefined);

/** `metadata.ganymede.agent` if the cell has one. */
function agentMetadata(
  cell: Pick<JournalCellData, 'metadata'>,
): Record<string, unknown> | undefined {
  const ganymede = isRecord(cell.metadata) ? cell.metadata.ganymede : undefined;
  const agent = isRecord(ganymede) ? ganymede.agent : undefined;
  return isRecord(agent) ? agent : undefined;
}

/** A cell's source as one string (nbformat allows a list of lines). */
export function sourceOf(cell: Pick<JournalCellData, 'source'>): string {
  return Array.isArray(cell.source) ? cell.source.join('') : (cell.source ?? '');
}

/**
 * Where a cell came from. Agent metadata says so by `mode`; a cell without
 * any is a person's. `count` is the execution count, only for a cell the
 * agent ran.
 */
export function classifyProvenance(cell: JournalCellData): Provenance {
  const agent = agentMetadata(cell);
  if (!agent) return { kind: 'person', label: LABELS.person };
  const mode = agent.mode;
  const kind: ProvenanceKind =
    mode === 'executed' || mode === 'recorded' || mode === 'note' ? mode : 'agent';
  const count =
    kind === 'executed' && typeof cell.execution_count === 'number'
      ? cell.execution_count
      : undefined;
  return { kind, label: LABELS[kind], by: text(agent.by), at: text(agent.at), count };
}

/** Whether any cell was written by an agent (#184); combined with `hasJournalFlag` in `isJournalNotebook`. */
export function hasAgentCells(cells: readonly Pick<JournalCellData, 'metadata'>[]): boolean {
  return cells.some(c => agentMetadata(c) !== undefined);
}

/** Whether the notebook's metadata explicitly marks it as a journal (`metadata.ganymede.journal === true`). */
export function hasJournalFlag(metadata: unknown): boolean {
  const ganymede = isRecord(metadata) ? metadata.ganymede : undefined;
  return isRecord(ganymede) && ganymede.journal === true;
}

/**
 * Whether a notebook is a journal: either its metadata marks it as one
 * (`metadata.ganymede.journal === true`) or any cell carries agent provenance
 * (`metadata.ganymede.agent`, covering older journals and notebooks an agent
 * wrote into).
 */
export function isJournalNotebook(
  metadata: unknown,
  cells: readonly Pick<JournalCellData, 'metadata'>[],
): boolean {
  return hasJournalFlag(metadata) || hasAgentCells(cells);
}

/**
 * The sources `cell_edit` replaced, oldest first, from
 * `metadata.ganymede.agent.history`. Entries that aren't `{source, by, at}`
 * objects are skipped.
 */
export function revisionsOf(cell: Pick<JournalCellData, 'metadata'>): Revision[] {
  const history = agentMetadata(cell)?.history;
  if (!Array.isArray(history)) return [];
  return history.flatMap(h =>
    isRecord(h) && typeof h.source === 'string'
      ? [{ source: h.source, by: text(h.by), at: text(h.at) }]
      : [],
  );
}

/** The "rev N" the chip shows: the earlier sources, and this one. */
export const revisionNumber = (revisions: readonly Revision[]): number => revisions.length + 1;

/** How long a folded cell's first line may be before it is cut. */
const FOLD_WIDTH = 80;

/** What a folded code cell shows. */
export type FoldSummary = { first: string; lines: number };

/**
 * The first non-blank line of a code cell (trimmed, cut at 80 characters
 * with an ellipsis) and its number of lines; a trailing newline isn't a
 * line.
 */
export function foldSummary(source: string): FoldSummary {
  const all = source.split(/\r\n|\r|\n/);
  if (all.length > 1 && all[all.length - 1] === '') all.pop();
  const lines = source === '' ? 0 : all.length;
  const first = (all.find(l => l.trim() !== '') ?? '').trim();
  const chars = [...first];
  return {
    first: chars.length > FOLD_WIDTH ? `${chars.slice(0, FOLD_WIDTH - 1).join('')}…` : first,
    lines,
  };
}

/** "▸ <first line> · N lines". */
export function foldLabel(source: string): string {
  const { first, lines } = foldSummary(source);
  return `▸ ${first || '(empty)'} · ${lines} ${lines === 1 ? 'line' : 'lines'}`;
}

// Following along ---------------------------------------------------------

/**
 * Whether the view scrolls to each new cell. Following is on until the
 * person scrolls up; `pausedAt` is how many cells there were then, so the
 * button can say how many came since.
 */
export type Follow = { following: true } | { following: false; pausedAt: number };

export const FOLLOWING: Follow = { following: true };

/** How far from the bottom still counts as at the bottom, in pixels. */
export const BOTTOM_SLACK = 48;

/** Whether a scroller is at (or within a little of) its end. */
export function atBottom(
  s: { scrollTop: number; clientHeight: number; scrollHeight: number },
  slack = BOTTOM_SLACK,
): boolean {
  return s.scrollHeight - s.scrollTop - s.clientHeight <= slack;
}

export type FollowEvent =
  /** The person scrolled: the view reports whether it is at the bottom, with `cells` cells. */
  | { type: 'scroll'; atBottom: boolean; cells: number }
  /** The Follow button, or the person added a cell. */
  | { type: 'resume' };

/** The next state; the same object when nothing changes. */
export function nextFollow(state: Follow, event: FollowEvent): Follow {
  if (event.type === 'resume') return state.following ? state : FOLLOWING;
  if (event.atBottom) return state.following ? state : FOLLOWING;
  return state.following ? { following: false, pausedAt: event.cells } : state;
}

/** Cells added since following paused; 0 while following. */
export function newCellCount(state: Follow, cells: number): number {
  return state.following ? 0 : Math.max(0, cells - state.pausedAt);
}

/**
 * The Follow button's text: "3 new · Follow live" when cells came while
 * paused, "Follow live" when none did but the journal is active.
 */
export function followLabel(count: number): string {
  return count > 0 ? `${count} new · Follow live` : 'Follow live';
}

/**
 * Whether the Follow button shows: while paused, when cells were added
 * since or the journal is active (a cell running, an agent in the room, a
 * change from someone else). A finished journal read from the start has none.
 */
export function showFollow(state: Follow, cells: number, active: boolean): boolean {
  return !state.following && (newCellCount(state, cells) > 0 || active);
}

// Where reading starts ------------------------------------------------------

/** Where a person was reading a journal: a cell, and how far into it. */
export type ReadingPosition = {
  /** The cell's id. */
  cell: string;
  /** Pixels from the cell's top to the scroller's top, 0 or more. */
  offset: number;
  /** How many cells the journal had then. */
  cells: number;
};

/** How a journal opens, and what it says of why (a late agent may change it). */
export type Opening = {
  follow: Follow;
  /** Where to scroll: a cell (by index) and the offset into it, the start, or the end. */
  scroll: { to: 'cell'; index: number; offset: number } | { to: 'start' } | { to: 'end' };
  /**
   * Why: `from-notebook` (the reader switched from the notebook), `saved`
   * (the reader's last position), `active` (work is going on), `start`.
   */
  reason: 'from-notebook' | 'saved' | 'active' | 'start';
};

/**
 * How a journal opens, decided once when it shows: at the cell the reader
 * switched from (`startAt`, an index), else at the end, following, when the
 * journal is active (live work is what to watch), else where the reader was
 * last (`saved`, when its cell is still there), else at the start. Paused
 * openings count new cells from `pausedAt`: the cells there were when the
 * reader left (at most as many as there are now), or now.
 */
export function initialFollow(input: {
  /** The cells' ids, in order; undefined for a cell without one. */
  ids: readonly (string | undefined)[];
  startAt?: number;
  saved?: ReadingPosition;
  active: boolean;
}): Opening {
  const { ids, startAt, saved, active } = input;
  const total = ids.length;
  if (startAt !== undefined && Number.isInteger(startAt) && startAt >= 0 && startAt < total) {
    return {
      follow: { following: false, pausedAt: total },
      scroll: { to: 'cell', index: startAt, offset: 0 },
      reason: 'from-notebook',
    };
  }
  if (active) return { follow: FOLLOWING, scroll: { to: 'end' }, reason: 'active' };
  const at = saved ? ids.indexOf(saved.cell) : -1;
  if (saved && at >= 0) {
    return {
      follow: { following: false, pausedAt: Math.min(Math.max(0, saved.cells), total) },
      scroll: { to: 'cell', index: at, offset: Math.max(0, saved.offset) },
      reason: 'saved',
    };
  }
  return {
    follow: { following: false, pausedAt: total },
    scroll: { to: 'start' },
    reason: 'start',
  };
}

/**
 * Whether a journal that opened at the start or at the reader's saved place,
 * and then learned an agent is in its room, should follow after all: only
 * when the reader has not scrolled or done anything since it opened. A
 * journal opened from the notebook stays where the reader asked.
 */
export function followsLate(opening: Opening['reason'], touched: boolean): boolean {
  return (opening === 'start' || opening === 'saved') && !touched;
}

/**
 * A cell showing less than this much at the top doesn't count as the one
 * being read: a cell scrolled to the top can leave a sub-pixel sliver of
 * the one above it when text heights are fractional (#816).
 */
export const SLIVER_PX = 2;

/** One cell's box, as the scroller sees it. */
export type CellBox = { id?: string; top: number; bottom: number };

/**
 * The first cell whose bottom is below the scroller's top, as a reading
 * position; undefined when there is none or it has no id.
 */
export function readingPosition(
  scrollerTop: number,
  boxes: readonly CellBox[],
): ReadingPosition | undefined {
  const first = boxes.find(b => b.bottom > scrollerTop + SLIVER_PX);
  if (!first?.id) return undefined;
  return {
    cell: first.id,
    offset: Math.max(0, Math.round(scrollerTop - first.top)),
    cells: boxes.length,
  };
}

/** The index of the first box showing more than a sliver below `top` (the last one when all are above). */
export function firstVisibleIndex(
  top: number,
  boxes: readonly { bottom: number }[],
): number | undefined {
  if (boxes.length === 0) return undefined;
  const i = boxes.findIndex(b => b.bottom > top + SLIVER_PX);
  return i < 0 ? boxes.length - 1 : i;
}

/** A journal scroll area's top, and its cells' boxes. */
function journalBoxes(scroller: Element): { top: number; boxes: CellBox[] } {
  const boxes = [...scroller.querySelectorAll<HTMLElement>('.journal-cell')].map(a => {
    const r = a.getBoundingClientRect();
    return { id: a.dataset.cellId, top: r.top, bottom: r.bottom };
  });
  return { top: scroller.getBoundingClientRect().top, boxes };
}

/** The first journal cell showing at the top of the journal's scroll area, by index. */
export function firstVisibleJournalCell(root: ParentNode = document): number | undefined {
  const scroller = root.querySelector('.journal-scroll');
  if (!scroller) return undefined;
  const { top, boxes } = journalBoxes(scroller);
  return firstVisibleIndex(top, boxes);
}

/** Where the reader is in a journal's scroll area. */
export function positionIn(scroller: Element): ReadingPosition | undefined {
  const { top, boxes } = journalBoxes(scroller);
  return readingPosition(top, boxes);
}

const POSITIONS_KEY = 'ganymede.journal.positions';
/** How many journals' positions are kept; the oldest go first. */
export const MAX_POSITIONS = 200;

/** `at`: when it was saved (ms); positions from earlier versions have none. */
type StoredPosition = ReadingPosition & { server: string; path: string; at?: number };

/** The stored positions, oldest first; none when unreadable. */
function loadPositions(): StoredPosition[] {
  try {
    const parsed: unknown = JSON.parse(localStorage.getItem(POSITIONS_KEY) ?? '[]');
    if (!Array.isArray(parsed)) return [];
    return parsed.flatMap(e =>
      isRecord(e) &&
      typeof e.server === 'string' &&
      typeof e.path === 'string' &&
      typeof e.cell === 'string' &&
      typeof e.offset === 'number' &&
      Number.isFinite(e.offset) &&
      typeof e.cells === 'number' &&
      Number.isFinite(e.cells)
        ? [
            {
              server: e.server,
              path: e.path,
              cell: e.cell,
              offset: e.offset,
              cells: e.cells,
              ...(typeof e.at === 'number' && Number.isFinite(e.at) ? { at: e.at } : {}),
            },
          ]
        : [],
    );
  } catch {
    return [];
  }
}

/** Store the list; false when the browser wouldn't (private mode, no room). */
function storePositions(list: readonly StoredPosition[]): boolean {
  try {
    localStorage.setItem(POSITIONS_KEY, JSON.stringify(list.slice(-MAX_POSITIONS)));
    return true;
  } catch {
    return false;
  }
}

/** Where the reader was in `path` on `server` the last time, if known. */
export function readPosition(server: string, path: string): ReadingPosition | undefined {
  const e = loadPositions().find(p => p.server === server && p.path === path);
  return e ? { cell: e.cell, offset: e.offset, cells: e.cells } : undefined;
}

/**
 * Remember where the reader is. A convenience: false when it could not be
 * stored, which the view does not report (it works the same without).
 */
export function savePosition(server: string, path: string, pos: ReadingPosition): boolean {
  const list = loadPositions().filter(p => !(p.server === server && p.path === path));
  const { cell, offset, cells } = pos;
  list.push({ server, path, cell, offset, cells, at: Date.now() });
  return storePositions(list);
}

/** Paths moved or deleted from, whose open view must not save under them again. */
const retired: { server: string; from: string }[] = [];

const covers = (from: string, path: string) => path === from || path.startsWith(`${from}/`);

/**
 * Whether `path` on `server` was renamed, moved or deleted since a view
 * last claimed it: the view still open on it saves nothing under it.
 */
export function positionRetired(server: string, path: string): boolean {
  return retired.some(r => r.server === server && covers(r.from, path));
}

/** A view opens on `path`: what was moved from it earlier no longer bars it. */
export function claimPosition(server: string, path: string): void {
  for (let i = retired.length - 1; i >= 0; i--) {
    if (retired[i]!.server === server && covers(retired[i]!.from, path)) retired.splice(i, 1);
  }
}

/**
 * The positions follow a file or folder moved from `from` to `to`, or go
 * when it was deleted (`to` null). A view still open on the old path
 * doesn't write its position back there ({@link positionRetired}). With
 * `keptSince` (ms), a position saved after it stays: it is of another file
 * that has taken the old path since.
 */
export function movePositions(
  server: string,
  from: string,
  to: string | null,
  keptSince?: number,
): void {
  retired.push({ server, from });
  if (retired.length > 50) retired.shift();
  const list = loadPositions();
  let changed = false;
  const next = list.flatMap(p => {
    if (p.server !== server || !covers(from, p.path)) return [p];
    if (keptSince !== undefined && p.at !== undefined && p.at > keptSince) return [p];
    changed = true;
    return to === null ? [] : [{ ...p, path: to + p.path.slice(from.length) }];
  });
  if (changed) storePositions(next);
}

/** Forget every position (tests). */
export function forgetPositions(): void {
  retired.length = 0;
  try {
    localStorage.removeItem(POSITIONS_KEY);
  } catch {
    // Nothing stored that could be forgotten.
  }
}

// The status line -----------------------------------------------------------

/** One awareness state, as far as the status line reads it. */
export type AwarenessState = {
  user?: { display_name?: unknown; name?: unknown; username?: unknown };
};

/**
 * Who is in the room, by awareness names: this client first, as "You",
 * then the others, sorted, once each; a client with no name is "A person".
 */
export function presenceNames(
  states: ReadonlyMap<number, AwarenessState>,
  selfId: number,
): string[] {
  const others = new Set<string>();
  let self = false;
  for (const [id, state] of states) {
    if (id === selfId) {
      self = true;
      continue;
    }
    const user = isRecord(state) ? state.user : undefined;
    const name =
      (isRecord(user) && (text(user.display_name) ?? text(user.name) ?? text(user.username))) ||
      'A person';
    others.add(name);
  }
  return [...(self ? ['You'] : []), ...[...others].sort((a, b) => a.localeCompare(b))];
}

/** "just now", "5 min ago", "2 h ago", "3 d ago". */
export function timeAgo(then: number, now: number): string {
  const s = Math.max(0, Math.round((now - then) / 1000));
  if (s < 10) return 'just now';
  if (s < 60) return `${s} s ago`;
  const m = Math.floor(s / 60);
  if (m < 60) return `${m} min ago`;
  const h = Math.floor(m / 60);
  if (h < 48) return `${h} h ago`;
  return `${Math.floor(h / 24)} d ago`;
}

/**
 * The latest `at` among the cells' agent metadata, as a time: where "last
 * change" starts before the view has seen one.
 */
export function latestAgentTime(
  cells: readonly Pick<JournalCellData, 'metadata'>[],
): number | undefined {
  let latest: number | undefined;
  for (const c of cells) {
    const at = text(agentMetadata(c)?.at);
    const t = at ? Date.parse(at) : NaN;
    if (!Number.isNaN(t) && (latest === undefined || t > latest)) latest = t;
  }
  return latest;
}

/**
 * The cell being run, as "<name> is running cell N" (N counts from 1), from
 * the cells' execution state: the first running one. The name is the runner
 * (`execution_by`) while the cell runs, else "Someone".
 */
export function runningLine(
  cells: readonly { running?: boolean; executionBy?: string; metadata?: unknown }[],
): string | undefined {
  const i = cells.findIndex(c => c.running);
  if (i < 0) return undefined;
  const by = text(cells[i]!.executionBy)?.trim();
  return `${by || 'Someone'} is running cell ${i + 1}`;
}

// Writing to the journal ----------------------------------------------------

/** The cell the composer adds at the end of the notebook. */
export type NewCell = { cell_type: 'markdown'; source: string; metadata: Record<string, never> };

/** A Markdown note: the text as typed, trimmed. Undefined when it is blank. */
export function noteCell(input: string): NewCell | undefined {
  const source = input.trim();
  return source ? { cell_type: 'markdown', source, metadata: {} } : undefined;
}

/**
 * A request to the agent: a Markdown cell starting with `@agent`
 * (docs/live-agent-edits.md), which `ganymede mcp watch` reports once it
 * has stayed the same for a few seconds. Text that already starts with
 * `@agent` isn't given a second one. Undefined when blank.
 */
export function requestCell(input: string): NewCell | undefined {
  const body = input.trim();
  if (!body) return undefined;
  const source = /^@agent(?![\w-])/i.test(body) ? body : `@agent ${body}`;
  return { cell_type: 'markdown', source, metadata: {} };
}

/**
 * The names agents wrote cells under (`metadata.ganymede.agent.by`): the
 * client names a request can be addressed to besides `@agent`.
 */
export function agentNames(cells: readonly Pick<JournalCellData, 'metadata'>[]): string[] {
  const names = new Set<string>();
  for (const c of cells) {
    const by = text(agentMetadata(c)?.by);
    if (by) names.add(by);
  }
  return [...names];
}

/**
 * Whether a Markdown cell is a request, and whether the agent answered it.
 * As the server reads it (`mcp/marks.rs`): the text starts with `@agent`, or
 * `@` and a client's name (`@claude-code`) or its first part (`@claude`),
 * ignoring case, in a cell a person wrote (one without agent metadata);
 * it is answered when `metadata.ganymede.request` has `done`
 * and this cell's own `id` (a copy of an answered request keeps the
 * metadata under a new id, and is a new request). `clients` are the
 * names the page knows agents by (see {@link agentNames}); the server's
 * is the connected client's, which the page doesn't see.
 */
export function requestState(
  cell: JournalCellData,
  clients: readonly string[] = [],
): 'open' | 'answered' | undefined {
  if (cell.cell_type !== 'markdown') return undefined;
  // Only a person's cell is a request: the server skips what an agent wrote.
  if (agentMetadata(cell)) return undefined;
  const word = /^@([\p{L}\p{N}_-]+)/u.exec(sourceOf(cell).trimStart())?.[1]?.toLowerCase();
  if (!word) return undefined;
  const ganymede = isRecord(cell.metadata) ? cell.metadata.ganymede : undefined;
  const request = isRecord(ganymede) ? ganymede.request : undefined;
  if (isRecord(request) && 'done' in request && cell.id !== undefined && request.id === cell.id) {
    return 'answered';
  }
  const asked = (name: string) => {
    const client = name.toLowerCase();
    return word === client || word === client.split(/[-_ ]/)[0];
  };
  return word === 'agent' || clients.some(asked) ? 'open' : undefined;
}

/**
 * The id of the cell that answered a request (`metadata.ganymede.request.answer`,
 * which the server writes with `done`), when the request is answered.
 */
export function requestAnswer(cell: JournalCellData): string | undefined {
  if (requestState(cell) !== 'answered') return undefined;
  const ganymede = isRecord(cell.metadata) ? cell.metadata.ganymede : undefined;
  const request = isRecord(ganymede) ? ganymede.request : undefined;
  return isRecord(request) ? text(request.answer) : undefined;
}

/** What saving a request came to: the chip says it. */
export type RequestSave = 'saving' | 'saved' | 'not saved';

/** The chip's text for a request: `request`, `request · saving…`, `request · saved`, ... */
export function requestChip(state: 'open' | 'answered', save?: RequestSave): string {
  if (state === 'answered') return 'request · answered';
  return save ? `request · ${save === 'saving' ? 'saving…' : save}` : 'request';
}

// Trust ---------------------------------------------------------------------

/** What the trust helpers read of a notebook model: its cells. */
type CellsModel = {
  cells: { length: number; get(i: number): { id: string; type: string; trusted?: boolean } };
};

/** The ids of the cells trusted in this page: code cells the model trusts. */
export function trustedCellIds(model: CellsModel): Set<string> {
  const ids = new Set<string>();
  for (let i = 0; i < model.cells.length; i++) {
    const cell = model.cells.get(i);
    if (cell.type === 'code' && cell.trusted) ids.add(cell.id);
  }
  return ids;
}

/** Whether the cell with `id` is trusted in this page; a cell not in the model is not. */
export function cellTrusted(model: CellsModel, id: string): boolean {
  for (let i = 0; i < model.cells.length; i++) {
    const cell = model.cells.get(i);
    if (cell.id === id) return cell.type === 'code' && !!cell.trusted;
  }
  return false;
}

// Attachments ---------------------------------------------------------------

/** The image types a Markdown cell's attachment may be, as JupyterLab's. */
const ATTACHMENT_IMAGES = new Set(['image/png', 'image/jpeg', 'image/gif', 'image/webp']);

/**
 * The `data:` URL for an `attachment:<name>` URL, from a cell's
 * `attachments` ({name: {mime: base64}}); undefined when the cell has no
 * such attachment or it isn't a known image type.
 */
export function attachmentDataUrl(attachments: unknown, url: string): string | undefined {
  if (!isRecord(attachments) || !url.startsWith('attachment:')) return undefined;
  const bundle = attachments[url.slice('attachment:'.length)];
  if (!isRecord(bundle)) return undefined;
  const mime = Object.keys(bundle)[0];
  if (!mime || !ATTACHMENT_IMAGES.has(mime)) return undefined;
  const data = bundle[mime];
  const base64 = Array.isArray(data) ? data.join('') : data;
  return typeof base64 === 'string'
    ? `data:${mime};base64,${base64.replace(/\s/g, '')}`
    : undefined;
}

// The view a person chose ---------------------------------------------------

/** Keyed by server, then path. */
const chosen = new Map<string, Map<string, boolean>>();

/** The view the person chose for `path` on `server` this session: true for the journal. */
export function chosenView(server: string, path: string): boolean | undefined {
  return chosen.get(server)?.get(path);
}

/** Remember the person's choice for `path` on `server`; a reopen of the file keeps it. */
export function chooseView(server: string, path: string, journal: boolean): void {
  let paths = chosen.get(server);
  if (!paths) chosen.set(server, (paths = new Map()));
  paths.set(path, journal);
}

/**
 * The choices follow a file or folder moved from `from` to `to`, or are
 * dropped when it was deleted (`to` null).
 */
export function moveChosenViews(server: string, from: string, to: string | null): void {
  const paths = chosen.get(server);
  if (!paths) return;
  for (const [p, journal] of [...paths]) {
    if (p !== from && !p.startsWith(`${from}/`)) continue;
    paths.delete(p);
    if (to !== null) paths.set(to + p.slice(from.length), journal);
  }
}

/** Forget every choice (tests). */
export function forgetChosenViews(): void {
  chosen.clear();
}

// The header -------------------------------------------------------------------

/** What the header says of the notebook. */
export type JournalHeaderData = {
  /** The mono line above the title: "PYTHON · 9 NOV 2026 · KEPT WITH CLAUDE". */
  eyebrow: string;
  title: string;
  /** Who started it and the cell count: each a short phrase. */
  details: string[];
};

/**
 * The eyebrow's day, as the header shows it: "9 Nov 2026" (the CSS uppercases
 * it). `toLocaleDateString()` wrote it as the reader's locale does, which is
 * "11/26/2026" in the US (#852).
 */
export function eyebrowDate(at: Date): string {
  return at.toLocaleDateString('en-GB', {
    day: 'numeric',
    month: 'short',
    year: 'numeric',
  });
}

/**
 * A notebook's `metadata.title`, when it is a non-empty string (#867):
 * the name a journal's header, a page or a window gives it, where the
 * file's name isn't the title.
 */
export function notebookTitle(metadata: unknown): string | undefined {
  const meta = isRecord(metadata) ? metadata : {};
  return text(meta.title)?.trim() || undefined;
}

/**
 * What the app calls a notebook (#892, Thomas's rule of 2026-11-27): its
 * `metadata.title`, else the text of its first level-1 heading — `#`,
 * a setext `===` heading or an `<h1>` — with its markup stripped, else
 * undefined for the file's name. The tabs, the Mac toolbar and the window
 * title follow it; the sidebar and its tooltips keep the file's name,
 * which says where the notebook is.
 *
 * `outline` is `outlineOf(cells)`, so a caller that keeps an outline
 * (`NotebookPane` does, for the outline tab) doesn't compute it twice.
 */
export function displayTitle(
  metadata: unknown,
  outline: readonly OutlineItem[],
): string | undefined {
  return notebookTitle(metadata) ?? outline.find(item => item.level === 1)?.text;
}

/** `displayTitle` from a notebook's cells, when nothing else has the outline. */
export function displayTitleOf(
  metadata: unknown,
  cells: Iterable<OutlineCell>,
): string | undefined {
  return displayTitle(metadata, outlineOf(cells));
}

/**
 * A notebook's language, from its metadata (#867): `kernelspec.language`,
 * else `language_info.name`; undefined when it names none. The app's Mac
 * chip calls the notebook by it, where the kernel's display name says more
 * than its language does ("Python 3").
 */
export function notebookLanguage(metadata: unknown): string | undefined {
  const meta = isRecord(metadata) ? metadata : {};
  const kernelspec = isRecord(meta.kernelspec) ? meta.kernelspec : {};
  const info = isRecord(meta.language_info) ? meta.language_info : {};
  return text(kernelspec.language)?.trim() || text(info.name)?.trim() || undefined;
}

/**
 * The header's text: an eyebrow of the language, the day the earliest
 * agent cell was written (#852), and who kept it when known (#897); the
 * notebook's `metadata.title` or else the file name without its extension;
 * who started it (the agent of the earliest-dated agent cell) and the cell
 * count.
 */
export function journalHeader(
  metadata: unknown,
  cells: readonly Pick<JournalCellData, 'metadata'>[],
  fileName: string,
  formatDate: (at: Date) => string = eyebrowDate,
): JournalHeaderData {
  const meta = isRecord(metadata) ? metadata : {};
  const title = notebookTitle(metadata) ?? (fileName.replace(/\.ipynb$/i, '') || fileName);
  const kernelspec = isRecord(meta.kernelspec) ? meta.kernelspec : {};
  const language = notebookLanguage(metadata) ?? text(kernelspec.display_name);
  // The agent and time of the earliest-dated agent cell; with no dates, the
  // first agent in document order.
  let by: string | undefined;
  let first: number | undefined;
  for (const c of cells) {
    const agent = agentMetadata(c);
    const at = text(agent?.at);
    const t = at ? Date.parse(at) : NaN;
    if (!Number.isNaN(t) && (first === undefined || t < first)) {
      first = t;
      by = text(agent?.by);
    }
  }
  by ??= agentNames(cells)[0];
  const eyebrow = [
    language,
    first !== undefined ? formatDate(new Date(first)) : undefined,
    by ? `Kept with ${by}` : undefined,
  ]
    .filter((part): part is string => part !== undefined)
    .join(' · ');
  const details: string[] = [];
  if (by) details.push(`Started by ${by}`);
  details.push(cells.length === 1 ? '1 cell' : `${cells.length} cells`);
  return { eyebrow, title, details };
}

// Clean-run fingerprint and stamp (#702, ganymede#944) -----------------------

const MURMUR2_M = 0x5bd1e995;
const UTF8 = new TextEncoder();

/**
 * Unsigned 32-bit MurmurHash2 (seed 0 by default), matching Ganymede's
 * `ganymede_nbformat::hash::murmur2` for clean-run cell fingerprinting.
 */
export function murmur2(data: Uint8Array, seed = 0): number {
  let h = (seed ^ data.length) >>> 0;
  let i = 0;
  while (i + 4 <= data.length) {
    let k = (data[i]! | (data[i + 1]! << 8) | (data[i + 2]! << 16) | (data[i + 3]! << 24)) >>> 0;
    k = Math.imul(k, MURMUR2_M) >>> 0;
    k ^= k >>> 24;
    k = Math.imul(k, MURMUR2_M) >>> 0;
    h = Math.imul(h, MURMUR2_M) >>> 0;
    h = (h ^ k) >>> 0;
    i += 4;
  }
  const rem = data.length - i;
  if (rem >= 3) h = (h ^ (data[i + 2]! << 16)) >>> 0;
  if (rem >= 2) h = (h ^ (data[i + 1]! << 8)) >>> 0;
  if (rem >= 1) {
    h = (h ^ data[i]!) >>> 0;
    h = Math.imul(h, MURMUR2_M) >>> 0;
  }
  h = (h ^ (h >>> 13)) >>> 0;
  h = Math.imul(h, MURMUR2_M) >>> 0;
  h = (h ^ (h >>> 15)) >>> 0;
  return h >>> 0;
}

/**
 * The `v1:` fingerprint of a notebook's cell types, sources and order, per
 * Ganymede's `docs/rooms.md`: MurmurHash2 (seed 0) over `{type_len}:{cell_type}{source_len}:{source}\n`
 * per cell in UTF-8 byte lengths. Outputs, counts, ids and metadata are excluded.
 */
export function sourceFingerprint(
  cells: readonly Pick<JournalCellData, 'cell_type' | 'source'>[],
): string {
  const chunks: Uint8Array[] = [];
  let total = 0;
  for (const cell of cells) {
    const type = typeof cell.cell_type === 'string' ? cell.cell_type : '';
    const typeBytes = UTF8.encode(type);
    const source =
      typeof cell.source === 'string' || Array.isArray(cell.source) ? sourceOf(cell) : '';
    const sourceBytes = UTF8.encode(source);
    const typePrefix = UTF8.encode(`${typeBytes.length}:`);
    const sourcePrefix = UTF8.encode(`${sourceBytes.length}:`);
    const newline = new Uint8Array([0x0a]);
    for (const part of [typePrefix, typeBytes, sourcePrefix, sourceBytes, newline]) {
      chunks.push(part);
      total += part.length;
    }
  }
  const bytes = new Uint8Array(total);
  let offset = 0;
  for (const part of chunks) {
    bytes.set(part, offset);
    offset += part.length;
  }
  const hash = murmur2(bytes, 0);
  return `v1:${hash.toString(16).padStart(8, '0')}`;
}

export type CleanRunState = 'current' | 'stale' | 'unverified';

export type CleanRunStamp = {
  state: CleanRunState;
  at?: string;
  by?: string;
  kernel?: string;
  fingerprint?: string;
};

export type CleanRunBadge = {
  label: string;
  detail?: string;
};

function fingerprintVersion(fp: string): string | undefined {
  const colon = fp.indexOf(':');
  if (colon < 2 || colon >= fp.length - 1) return undefined;
  const prefix = fp.slice(0, colon);
  return /^v[0-9]+$/.test(prefix) ? prefix : undefined;
}

/**
 * Evaluate `metadata.ganymede.clean_run` against the notebook's cells.
 * Only a `v1:` fingerprint matching the current cells when verified through an
 * open room (`inRoom: true`) is `'current'`. Missing/malformed/mismatched
 * fingerprints are `'stale'`; unknown `v<digits>:` versions and non-room
 * `GET /api/contents` reads are `'unverified'`.
 */
export function cleanRunStatus(
  metadata: unknown,
  cells: readonly Pick<JournalCellData, 'cell_type' | 'source'>[],
  { inRoom = false }: { inRoom?: boolean } = {},
): CleanRunStamp | undefined {
  const meta = isRecord(metadata) ? metadata : {};
  const ganymede = isRecord(meta.ganymede) ? meta.ganymede : undefined;
  const raw = ganymede && isRecord(ganymede.clean_run) ? ganymede.clean_run : undefined;
  if (!raw) return undefined;
  const at = text(raw.at)?.trim() || undefined;
  const by = text(raw.by)?.trim() || undefined;
  const kernel = text(raw.kernel)?.trim() || undefined;
  const fingerprint = text(raw.fingerprint)?.trim() || undefined;
  const base = {
    ...(at ? { at } : {}),
    ...(by ? { by } : {}),
    ...(kernel ? { kernel } : {}),
    ...(fingerprint ? { fingerprint } : {}),
  };
  if (!fingerprint) return { state: 'stale', ...base };
  const version = fingerprintVersion(fingerprint);
  if (!version) return { state: 'stale', ...base };
  if (version !== 'v1') return { state: 'unverified', ...base };
  if (fingerprint !== sourceFingerprint(cells)) return { state: 'stale', ...base };
  if (!inRoom) return { state: 'unverified', ...base };
  return { state: 'current', ...base };
}

/**
 * The badge for a clean-run stamp when current ("Ran from a fresh kernel"), or
 * undefined when stale or unverified so an unchecked stamp is never presented
 * as current (#702, ganymede#944).
 */
export function cleanRunBadge(
  stamp: CleanRunStamp | undefined,
  now: number,
): CleanRunBadge | undefined {
  if (stamp?.state !== 'current') return undefined;
  const ms = stamp.at ? Date.parse(stamp.at) : NaN;
  const when = !Number.isNaN(ms) ? timeAgo(ms, now) : undefined;
  const detail = [stamp.by, stamp.kernel, when]
    .filter((part): part is string => part !== undefined)
    .join(' · ');
  return {
    label: 'Ran from a fresh kernel',
    ...(detail ? { detail } : {}),
  };
}
