/**
 * The ids of the Mac sidebar moves (#1232) a page of this origin has applied,
 * so that each is applied once. Kept in this browser's local storage, which
 * the pages share, newest last.
 */

const KEY = 'ganymede-ui:applied-moves';
/** More than the app keeps (500), so no move it can still send is forgotten. */
export const MAX_APPLIED_MOVES = 1000;

/** This page's own, also for when storage is refused. */
const mine = new Set<string>();

/** Read each time: another page may have added to it. */
function stored(): string[] {
  try {
    const parsed: unknown = JSON.parse(localStorage.getItem(KEY) ?? '[]');
    return Array.isArray(parsed) ? parsed.filter((id): id is string => typeof id === 'string') : [];
  } catch {
    return [];
  }
}

export function isMoveApplied(id: string): boolean {
  return mine.has(id) || stored().includes(id);
}

/** Whether this page itself has marked it. */
export function isMoveAppliedHere(id: string): boolean {
  return mine.has(id);
}

export function markMoveApplied(id: string): void {
  mine.add(id);
  try {
    const ids = [...stored().filter(other => other !== id), id];
    localStorage.setItem(KEY, JSON.stringify(ids.slice(-MAX_APPLIED_MOVES)));
  } catch {
    // Storage full or blocked: only this page knows.
  }
}

/** Forgets every id (tests). */
export function resetAppliedMovesForTests(): void {
  mine.clear();
  try {
    localStorage.removeItem(KEY);
  } catch {
    // Nothing stored that could be forgotten.
  }
}
