import { useEffect, useRef, useState } from 'react';
import { askBody, isAgentAsk, shouldNotify, type NotifyEvent } from './journal-notify';
import { deliverNotification } from './journal-notify-deliver';
import {
  notifyAsksEnabled,
  notifyFinishedEnabled,
  setNotifyFinishedEnabled,
  subscribeNotifySettings,
} from './journal-notify-settings';
import type { JournalCellData } from './journal';
import { subscribeWindowActive, windowActive } from './window-activity';

/**
 * Whether the person can see this page now: shown, and its window active
 * (the app's word in the apps, the page's own focus in a browser).
 */
export function pageInView(): boolean {
  return document.visibilityState === 'visible' && windowActive();
}

/**
 * How many rooms answers in a row must show no agent before "finished" is
 * said: a reconnecting agent leaves the room for a moment, and one missed
 * answer isn't the end of its session.
 */
export const FINISHED_CONFIRMATIONS = 2;

/** `pageInView`, kept up to date. */
function useViewing(): boolean {
  const [viewing, setViewing] = useState(pageInView);
  useEffect(() => {
    const update = () => setViewing(pageInView());
    window.addEventListener('focus', update);
    window.addEventListener('blur', update);
    document.addEventListener('visibilitychange', update);
    const unsubscribe = subscribeWindowActive(update);
    return () => {
      unsubscribe();
      window.removeEventListener('focus', update);
      window.removeEventListener('blur', update);
      document.removeEventListener('visibilitychange', update);
    };
  }, []);
  return viewing;
}

/**
 * Notifies for one open journal (#1391): the agent's questions, and, when
 * this journal's "Notify when finished" is on, the agent leaving. The
 * decision is `shouldNotify`; this keeps its state. `agents` is the names
 * of the agents in the room, undefined while the server hasn't said, and
 * `answer` is whatever changes with each rooms answer (the result itself),
 * so the agent's absence can be counted in answers, not renders.
 *
 * Returns this journal's "Notify when finished" setting and its setter.
 */
export function useJournalNotifications(input: {
  cells: readonly JournalCellData[];
  agents: readonly string[] | undefined;
  answer?: unknown;
  /** Where the journal is kept: `positionKey` and the notebook's path. */
  key?: { server: string; path: string };
  title: string;
}): { finished: boolean; setFinished(on: boolean): void } {
  const { cells, agents, answer, key, title } = input;
  const viewing = useViewing();
  const viewingRef = useRef(viewing);
  viewingRef.current = viewing;
  const titleRef = useRef(title);
  titleRef.current = title;
  const keyRef = useRef(key);
  keyRef.current = key;

  // History: the cells there when it opened never notify.
  const history = useRef<Set<string> | undefined>(undefined);
  history.current ??= new Set(cells.flatMap(c => (c.id ? [c.id] : [])));
  const notified = useRef(new Set<string>());

  const [finished, setFinishedState] = useState(() =>
    key ? notifyFinishedEnabled(key.server, key.path) : false,
  );
  useEffect(() => {
    const read = () => setFinishedState(key ? notifyFinishedEnabled(key.server, key.path) : false);
    read();
    return subscribeNotifySettings(read);
  }, [key?.server, key?.path]); // eslint-disable-line react-hooks/exhaustive-deps

  const send = (event: NotifyEvent, body: string, heading: string) => {
    const where = keyRef.current;
    if (!where) return;
    const decision = shouldNotify(event, {
      askEnabled: notifyAsksEnabled(),
      finishedOptIn: notifyFinishedEnabled(where.server, where.path),
      viewing: viewingRef.current,
      history: history.current!,
      notified: notified.current,
    });
    // Seen is seen: an ask the person was looking at, or had turned off,
    // doesn't notify later.
    if (decision.notify) {
      notified.current.add(decision.key);
      deliverNotification({
        id: `${where.server}#${where.path}#${decision.key}`,
        title: heading,
        body,
        path: where.path,
      });
    } else if (
      event.type === 'cell' &&
      event.cell.id !== undefined &&
      decision.reason !== 'history'
    ) {
      if (isAgentAsk(event.cell)) notified.current.add(event.cell.id);
    }
  };

  useEffect(() => {
    for (const cell of cells) {
      send({ type: 'cell', cell }, askBody(cell), `Agent asks in ${titleRef.current}`);
    }
    // `send` reads refs; only the cells are news.
  }, [cells]);

  // The agent is gone once FINISHED_CONFIRMATIONS answers in a row show the
  // room without one after it was there. An answer that can't say
  // (`agents` undefined) breaks the run.
  const seen = useRef(!!agents && agents.length > 0);
  const absent = useRef(0);
  const endings = useRef(0);
  useEffect(() => {
    if (agents === undefined) {
      absent.current = 0;
      return;
    }
    if (agents.length > 0) {
      seen.current = true;
      absent.current = 0;
      return;
    }
    if (!seen.current) return;
    absent.current += 1;
    if (absent.current >= FINISHED_CONFIRMATIONS) {
      seen.current = false;
      absent.current = 0;
      send(
        { type: 'finished', key: String(++endings.current) },
        'The agent’s session ended.',
        titleRef.current,
      );
    }
    // One run per rooms answer.
  }, [answer ?? agents]); // eslint-disable-line react-hooks/exhaustive-deps

  return {
    finished,
    setFinished: on => {
      if (key) setNotifyFinishedEnabled(key.server, key.path, on);
    },
  };
}
