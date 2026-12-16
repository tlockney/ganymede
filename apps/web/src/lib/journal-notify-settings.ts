/**
 * The settings behind journal notifications (#1391), kept in local storage
 * like the other page settings (`wrap-code.ts`): "Notify when the agent
 * asks" for every journal (on unless turned off), and "Notify when
 * finished" for each journal (off unless turned on).
 */
import { Signal } from '@lumino/signaling';

export const NOTIFY_ASKS_LABEL = 'Notify when the agent asks';
export const NOTIFY_FINISHED_LABEL = 'Notify when finished';

const ASKS_KEY = 'ganymede-ui:notify-asks';
const FINISHED_KEY = 'ganymede-ui:notify-finished';

const changed = new Signal<object, void>({});
/** The settings for this page when local storage can't hold them. */
let asksFallback: boolean | undefined;
let finishedFallback: string[] | undefined;

if (typeof window !== 'undefined') {
  window.addEventListener('storage', e => {
    if (e.key === ASKS_KEY || e.key === FINISHED_KEY || e.key === null) changed.emit();
  });
}

/** Whether the agent's questions notify; on unless the person turned it off. */
export function notifyAsksEnabled(): boolean {
  try {
    return localStorage.getItem(ASKS_KEY) !== 'off';
  } catch {
    return asksFallback ?? true;
  }
}

export function setNotifyAsksEnabled(on: boolean): void {
  try {
    if (on) localStorage.removeItem(ASKS_KEY);
    else localStorage.setItem(ASKS_KEY, 'off');
    asksFallback = undefined;
  } catch {
    asksFallback = on;
  }
  changed.emit();
}

const entry = (server: string, path: string) => `${server}\n${path}`;

function loadFinished(): string[] {
  try {
    const parsed: unknown = JSON.parse(localStorage.getItem(FINISHED_KEY) ?? '[]');
    return Array.isArray(parsed) ? parsed.filter((e): e is string => typeof e === 'string') : [];
  } catch {
    return finishedFallback ?? [];
  }
}

function storeFinished(list: string[]): void {
  try {
    if (list.length > 0) localStorage.setItem(FINISHED_KEY, JSON.stringify(list));
    else localStorage.removeItem(FINISHED_KEY);
    finishedFallback = undefined;
  } catch {
    finishedFallback = list;
  }
  changed.emit();
}

/** Whether `path` on `server` has "Notify when finished" on. */
export function notifyFinishedEnabled(server: string, path: string): boolean {
  return loadFinished().includes(entry(server, path));
}

export function setNotifyFinishedEnabled(server: string, path: string, on: boolean): void {
  const key = entry(server, path);
  const rest = loadFinished().filter(e => e !== key);
  storeFinished(on ? [...rest, key] : rest);
}

/** The opt-ins follow a file or folder moved to `to`, or go when it was deleted (`to` null). */
export function moveNotifyFinished(server: string, from: string, to: string | null): void {
  const prefix = `${server}\n`;
  const list = loadFinished();
  let touched = false;
  const next = list.flatMap(e => {
    if (!e.startsWith(prefix)) return [e];
    const path = e.slice(prefix.length);
    if (path !== from && !path.startsWith(`${from}/`)) return [e];
    touched = true;
    return to === null ? [] : [entry(server, to + path.slice(from.length))];
  });
  if (touched) storeFinished(next);
}

/** Calls `listener` when either setting changes (here or in another tab). */
export function subscribeNotifySettings(listener: () => void): () => void {
  const on = () => listener();
  changed.connect(on);
  return () => {
    changed.disconnect(on);
  };
}

/** For tests: forget both settings. */
export function resetNotifySettingsForTests(): void {
  asksFallback = undefined;
  finishedFallback = undefined;
  try {
    localStorage.removeItem(ASKS_KEY);
    localStorage.removeItem(FINISHED_KEY);
  } catch {
    // Nothing kept.
  }
}
