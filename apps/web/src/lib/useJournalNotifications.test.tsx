import { act, renderHook } from '@testing-library/react';
import { afterEach, beforeEach, describe, expect, it, vi } from 'vitest';
import type { JournalCellData } from './journal';
import {
  resetNotifySettingsForTests,
  setNotifyAsksEnabled,
  setNotifyFinishedEnabled,
} from './journal-notify-settings';
import { FINISHED_CONFIRMATIONS, useJournalNotifications } from './useJournalNotifications';
import { resetWindowActiveForTests, setWindowActive } from './window-activity';

const key = { server: 'http://s', path: 'Trend.ipynb' };
const post = vi.fn();

const ask = (id: string, source = 'Which file should I use?'): JournalCellData => ({
  id,
  cell_type: 'markdown',
  source,
  metadata: { ganymede: { agent: { by: 'claude-code', mode: 'note' } } },
});

type Props = {
  cells: JournalCellData[];
  agents: string[] | undefined;
  answer: object | undefined;
};

/** The hook, rendered once per rooms answer or change of cells, as the page does. */
function mount(agents: string[] | undefined, cells: JournalCellData[] = []) {
  let state: Props = { cells, agents, answer: agents ? {} : undefined };
  const hook = renderHook(
    (props: Props) => useJournalNotifications({ ...props, key, title: 'Trend' }),
    { initialProps: state },
  );
  const render = (next: Partial<Props>) => {
    state = { ...state, ...next };
    hook.rerender(state);
  };
  return {
    hook,
    /** A rooms answer that lists these agents; undefined is one that can't say. */
    rooms: (agents: string[] | undefined) => render({ agents, answer: {} }),
    cells: (cells: JournalCellData[]) => render({ cells }),
  };
}

const visibility = (state: DocumentVisibilityState) =>
  Object.defineProperty(document, 'visibilityState', { value: state, configurable: true });

beforeEach(() => {
  post.mockClear();
  (globalThis as { webkit?: unknown }).webkit = {
    messageHandlers: { notify: { postMessage: post } },
  };
  vi.spyOn(document, 'hasFocus').mockReturnValue(false);
  visibility('visible');
  resetNotifySettingsForTests();
  resetWindowActiveForTests();
});
afterEach(() => {
  delete (globalThis as { webkit?: unknown }).webkit;
  vi.restoreAllMocks();
  delete (document as { visibilityState?: unknown }).visibilityState;
  resetNotifySettingsForTests();
  resetWindowActiveForTests();
});

describe('the agent finishing', () => {
  const finished = {
    id: 'http://s#Trend.ipynb#finished:1',
    title: 'Trend',
    body: 'The agent’s session ended.',
    path: 'Trend.ipynb',
  };

  it('notifies once the agent is gone from enough rooms answers in a row, with the opt-in', () => {
    setNotifyFinishedEnabled(key.server, key.path, true);
    const m = mount(['claude']);
    for (let i = 1; i < FINISHED_CONFIRMATIONS; i++) {
      m.rooms([]);
      expect(post).not.toHaveBeenCalled();
    }
    m.rooms([]);
    expect(post).toHaveBeenCalledTimes(1);
    expect(post).toHaveBeenCalledWith(finished);
    // Still gone: not told again.
    m.rooms([]);
    m.rooms([]);
    expect(post).toHaveBeenCalledTimes(1);
  });

  it('says nothing without the journal’s opt-in', () => {
    const m = mount(['claude']);
    m.rooms([]);
    m.rooms([]);
    m.rooms([]);
    expect(post).not.toHaveBeenCalled();
  });

  it('does not count an agent that left and came back between answers (a reconnect)', () => {
    setNotifyFinishedEnabled(key.server, key.path, true);
    const m = mount(['claude']);
    m.rooms([]);
    m.rooms(['claude']);
    m.rooms([]);
    m.rooms(['claude']);
    expect(post).not.toHaveBeenCalled();
  });

  it('does not count absences an answer that could not say separates', () => {
    setNotifyFinishedEnabled(key.server, key.path, true);
    const m = mount(['claude']);
    m.rooms([]);
    m.rooms(undefined);
    m.rooms([]);
    expect(post).not.toHaveBeenCalled();
  });

  it('says nothing for a room that never had an agent', () => {
    setNotifyFinishedEnabled(key.server, key.path, true);
    const m = mount([]);
    m.rooms([]);
    m.rooms([]);
    m.rooms([]);
    expect(post).not.toHaveBeenCalled();
  });

  it('says nothing while the journal is in view', () => {
    setNotifyFinishedEnabled(key.server, key.path, true);
    setWindowActive(true);
    const m = mount(['claude']);
    m.rooms([]);
    m.rooms([]);
    expect(post).not.toHaveBeenCalled();
  });
});

describe('seen is seen', () => {
  it('does not notify later for an ask that arrived while the journal was in view', () => {
    setWindowActive(true);
    const m = mount([]);
    m.cells([ask('c1')]);
    expect(post).not.toHaveBeenCalled();
    act(() => setWindowActive(false));
    // The same cell comes round again, with another after it.
    m.cells([ask('c1'), ask('c2')]);
    expect(post).toHaveBeenCalledTimes(1);
    expect(post.mock.calls[0]![0]).toMatchObject({ id: 'http://s#Trend.ipynb#c2' });
  });

  it('does not notify later for an ask that arrived with the setting off', () => {
    setNotifyAsksEnabled(false);
    const m = mount([]);
    m.cells([ask('c1')]);
    setNotifyAsksEnabled(true);
    m.cells([ask('c1')]);
    expect(post).not.toHaveBeenCalled();
    m.cells([ask('c1'), ask('c2')]);
    expect(post).toHaveBeenCalledTimes(1);
  });

  it('notifies once for an ask, however often its cell comes round', () => {
    const m = mount([]);
    m.cells([ask('c1')]);
    m.cells([ask('c1', 'Which file should I use? Please say.?')]);
    expect(post).toHaveBeenCalledTimes(1);
  });
});

describe('what counts as in view', () => {
  it('needs the page shown: a hidden page notifies even in an active window', () => {
    setWindowActive(true);
    visibility('hidden');
    const m = mount([]);
    m.cells([ask('c1')]);
    expect(post).toHaveBeenCalledTimes(1);
  });

  it('is quiet for a shown page in an active window', () => {
    setWindowActive(true);
    const m = mount([]);
    m.cells([ask('c1')]);
    expect(post).not.toHaveBeenCalled();
  });

  it('takes the app’s word for its window over the page’s own focus', () => {
    // A web view's `hasFocus()` follows its first responder.
    vi.spyOn(document, 'hasFocus').mockReturnValue(true);
    setWindowActive(false);
    const m = mount([]);
    m.cells([ask('c1')]);
    expect(post).toHaveBeenCalledTimes(1);
  });

  it('uses the page’s focus in a browser, which the app never tells', () => {
    vi.spyOn(document, 'hasFocus').mockReturnValue(true);
    const m = mount([]);
    m.cells([ask('c1')]);
    expect(post).not.toHaveBeenCalled();
  });

  it('follows the app when it says the window became active, then notifies again for the next ask', () => {
    setWindowActive(false);
    const m = mount([]);
    act(() => setWindowActive(true));
    m.cells([ask('c1')]);
    expect(post).not.toHaveBeenCalled();
    act(() => setWindowActive(false));
    m.cells([ask('c1'), ask('c2')]);
    expect(post).toHaveBeenCalledTimes(1);
  });
});
