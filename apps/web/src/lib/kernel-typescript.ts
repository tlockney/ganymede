import urls from 'virtual:kernel-typescript';
import languageWorkerUrl from '@tlockney/cdp-kernel/browser/language-worker?worker&url';

/**
 * The browser kernel's `typescript` option (#668): TypeScript 6 and its lib
 * files, served by the app (scripts/kernel-typescript.ts), for typed
 * completion, tooltips, type errors, signature help, definition and rename
 * in the in-app and browser kernels. The language service runs in a Worker
 * of its own, started on the first request for typed help, so a notebook
 * that never asks fetches nothing.
 */
export function kernelTypescript() {
  // cdp-kernel resolves these against the page; absolute, they say where.
  const at = (url: string) => new URL(url, location.href).href;
  return {
    createWorker: () => {
      const worker = new Worker(languageWorkerUrl, { type: 'module' });
      warmWhenControlled(globalThis.navigator?.serviceWorker, urls.files.map(at));
      return worker;
    },
    module: at(urls.module),
    libs: at(urls.libs),
    runtimeTypes: at(urls.runtimeTypes),
  };
}

/** How many of the files `warmWhenControlled` fetches at once. */
const WARM_CONCURRENCY = 6;

let warmPending = false;

/**
 * Fills the `kernel-typescript` cache when a language worker started before
 * the service worker controlled the page (#1333). A worker keeps the
 * controller its page had when it was created, so on a first visit its
 * TypeScript fetches can go past Workbox and leave the cache empty: typed
 * help then fails offline until a later visit. Once the page is controlled,
 * fetching the files from the page goes through Workbox's CacheFirst route,
 * which stores them (most come from the HTTP cache the worker just filled).
 * Nothing to do when the page is already controlled, or has no service
 * worker (the Apple apps' custom scheme); at most one wait per page.
 */
export function warmWhenControlled(
  sw: ServiceWorkerContainer | undefined,
  files: readonly string[],
  // The body is read, so the cap below holds over whole transfers.
  fetchFile: (url: string) => Promise<unknown> = url => fetch(url).then(r => r.arrayBuffer()),
): void {
  if (!sw || sw.controller || warmPending) return;
  warmPending = true;
  sw.addEventListener('controllerchange', () => void warm(files, fetchFile), { once: true });
}

async function warm(files: readonly string[], fetchFile: (url: string) => Promise<unknown>) {
  let next = 0;
  const worker = async () => {
    while (next < files.length) {
      const url = files[next++]!;
      try {
        await fetchFile(url);
      } catch {
        // Offline or refused: this file waits until a later visit's worker fetches it.
      }
    }
  };
  await Promise.all(Array.from({ length: Math.min(WARM_CONCURRENCY, files.length) }, worker));
}

/** Test hook: forget a pending wait. */
export function resetWarmForTests() {
  warmPending = false;
}
