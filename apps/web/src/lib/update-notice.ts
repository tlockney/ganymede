import { URLExt } from '@jupyterlab/coreutils';
import { ServerConnection } from '@jupyterlab/services';
import { useCallback, useEffect, useState } from 'react';
import type { Backend } from './backends';
import { isNativeApp } from './native';

/** Command the user runs to update the local `ganymede` binary (#826). */
export const UPDATE_COMMAND = 'ganymede update';

/**
 * Target version the user dismissed, kept in local storage so dismissal
 * lasts across reloads for that version and surfaces again on a newer one.
 */
export const UPDATE_NOTICE_KEY = 'ganymede-ui:update-notice';

/**
 * Wait before asking `/api/update` again while a freshly started server's
 * first check is still in flight (the server's check times out at 20 s).
 */
export const PENDING_RETRY_MS = 3_000;

/** Maximum retries while the server's first check is in flight. */
export const MAX_PENDING_RETRIES = 5;

/** Re-check on tab return once this much time has passed (server checks daily). */
export const RECHECK_AFTER_MS = 60 * 60 * 1_000;

/** A newer `ganymede` release reported by `GET /api/update`. */
export type AvailableUpdate = {
  running: string;
  latest: string;
};

/**
 * Outcome of asking `GET /api/update`:
 * - `available`: a newer release is available to show.
 * - `pending`: checks are on, not a main build, and the startup check has not
 *   answered yet (`checked_at === null && !last_check_failed`).
 * - `up-to-date`: checks are on and answered (or failed), with no newer release.
 * - `unavailable`: endpoint missing (404), checks off, main build, or error.
 */
export type UpdateCheckResult =
  | { kind: 'available'; update: AvailableUpdate }
  | { kind: 'pending' }
  | { kind: 'up-to-date' }
  | { kind: 'unavailable' };

/** Dismissed target version kept in memory only when localStorage is unavailable. */
let dismissedHere: string | null = null;

function readStoredDismissedVersion(): { ok: true; value: string | null } | { ok: false } {
  try {
    const value = localStorage.getItem(UPDATE_NOTICE_KEY);
    return { ok: true, value: value && value.trim().length > 0 ? value.trim() : null };
  } catch {
    return { ok: false };
  }
}

/** The version most recently dismissed, or null. */
export function dismissedUpdateVersion(): string | null {
  const stored = readStoredDismissedVersion();
  if (stored.ok) return stored.value ?? dismissedHere;
  return dismissedHere;
}

/** Whether the notice for `version` was already dismissed. */
export function isUpdateDismissed(version: string): boolean {
  const target = version.trim();
  if (!target) return false;
  return dismissedUpdateVersion() === target;
}

/** Remembers dismissal for `version` in local storage, falling back to this page in private mode. */
export function dismissUpdateVersion(version: string): void {
  const target = version.trim();
  if (!target) return;
  try {
    localStorage.setItem(UPDATE_NOTICE_KEY, target);
    dismissedHere = null;
  } catch {
    // Private mode: dismissed for this page only.
    dismissedHere = target;
  }
}

/** For tests: forget a dismissal kept only in this page. */
export function resetUpdateNoticeForTests(): void {
  dismissedHere = null;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

/**
 * Narrow and interpret a `GET /api/update` JSON body without trusting its
 * shape. Matches `UpdateModel` in `ganymede-server/src/update.rs`.
 */
export function parseUpdateResponse(body: unknown): UpdateCheckResult {
  if (!isRecord(body)) return { kind: 'unavailable' };
  const { enabled, running, latest, update_available, checked_at, last_check_failed, main_build } =
    body;
  if (enabled !== true || main_build === true) return { kind: 'unavailable' };

  if (update_available === true && typeof running === 'string' && typeof latest === 'string') {
    const runningTrimmed = running.trim();
    const latestTrimmed = latest.trim();
    if (runningTrimmed && latestTrimmed && runningTrimmed !== latestTrimmed) {
      return { kind: 'available', update: { running: runningTrimmed, latest: latestTrimmed } };
    }
    return { kind: 'up-to-date' };
  }

  if (checked_at === null && last_check_failed !== true) {
    return { kind: 'pending' };
  }

  return { kind: 'up-to-date' };
}

/**
 * Ask the server's `GET /api/update` endpoint. Missing endpoints (404 on older
 * servers), network failures, aborts, and invalid payloads all resolve quietly
 * to `{ kind: 'unavailable' }` with no console errors.
 */
export async function fetchServerUpdate(
  settings: ServerConnection.ISettings,
  signal?: AbortSignal,
): Promise<UpdateCheckResult> {
  const url = URLExt.join(settings.baseUrl, 'api/update');
  try {
    const res = await ServerConnection.makeRequest(
      url,
      signal ? { method: 'GET', signal } : { method: 'GET' },
      settings,
    );
    if (!res.ok) return { kind: 'unavailable' };
    const body: unknown = await res.json();
    return parseUpdateResponse(body);
  } catch {
    return { kind: 'unavailable' };
  }
}

/**
 * Whether the UI should check `GET /api/update` for `backend`: web UI only,
 * connected to a Ganymede server that is not a connected-machine mount, and
 * never inside the native Apple apps (Mac, iPad, iPhone).
 */
export function shouldCheckServerUpdate(
  backend: Backend | undefined,
  nativeApp: boolean = isNativeApp(),
): boolean {
  if (!backend || nativeApp) return false;
  return backend.config.kind === 'ganymede' && !backend.config.machine;
}

/**
 * Polls `GET /api/update` for an eligible web UI Ganymede connection and
 * returns the visible update (if any and not dismissed for its target version)
 * along with a `dismiss` callback.
 */
export function useServerUpdate(backend: Backend | undefined): {
  update: AvailableUpdate | null;
  dismiss(): void;
} {
  const [candidate, setCandidate] = useState<AvailableUpdate | null>(null);
  const [dismissed, setDismissed] = useState<string | null>(dismissedUpdateVersion);

  const eligible = shouldCheckServerUpdate(backend);
  // Use contents.serverSettings when available: in `kernels: 'page'` mode,
  // `services.serverSettings` points to the in-page JupyterLite server while
  // `contents.serverSettings` points to the real Ganymede server.
  const settings = eligible
    ? (backend?.services.contents?.serverSettings ?? backend?.services.serverSettings)
    : undefined;

  useEffect(() => {
    const onStorage = (e: StorageEvent) => {
      if (e.key === null || e.key === UPDATE_NOTICE_KEY) {
        dismissedHere = null;
        setDismissed(dismissedUpdateVersion());
      }
    };
    window.addEventListener('storage', onStorage);
    return () => window.removeEventListener('storage', onStorage);
  }, []);

  useEffect(() => {
    setCandidate(null);
    if (!settings) return;

    let stopped = false;
    let timer: ReturnType<typeof setTimeout> | undefined;
    let controller = new AbortController();
    let pendingRetries = 0;
    let canRecheck = false;
    let lastCheckedAt = 0;

    const ask = async () => {
      controller.abort();
      const current = new AbortController();
      controller = current;
      lastCheckedAt = Date.now();
      const result = await fetchServerUpdate(settings, current.signal);
      if (stopped || current.signal.aborted) return;
      lastCheckedAt = Date.now();

      if (result.kind === 'available') {
        canRecheck = true;
        setCandidate(result.update);
        return;
      }

      setCandidate(null);

      if (result.kind === 'pending') {
        canRecheck = true;
        if (pendingRetries < MAX_PENDING_RETRIES) {
          pendingRetries += 1;
          timer = setTimeout(() => {
            void ask();
          }, PENDING_RETRY_MS);
        }
        return;
      }

      canRecheck = result.kind === 'up-to-date';
    };

    const onVisibilityChange = () => {
      if (
        stopped ||
        !canRecheck ||
        document.visibilityState === 'hidden' ||
        Date.now() - lastCheckedAt < RECHECK_AFTER_MS
      ) {
        return;
      }
      pendingRetries = 0;
      clearTimeout(timer);
      void ask();
    };

    void ask();
    document.addEventListener('visibilitychange', onVisibilityChange);
    return () => {
      stopped = true;
      clearTimeout(timer);
      controller.abort();
      document.removeEventListener('visibilitychange', onVisibilityChange);
    };
  }, [settings]);

  const dismiss = useCallback(() => {
    if (!candidate) return;
    dismissUpdateVersion(candidate.latest);
    setDismissed(candidate.latest);
  }, [candidate]);

  const visible =
    candidate && dismissed !== candidate.latest && !isUpdateDismissed(candidate.latest)
      ? candidate
      : null;

  return { update: visible, dismiss };
}
