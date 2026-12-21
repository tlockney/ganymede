/**
 * Tracks the Web Workers a browser cdp-kernel spawns (both its eval Worker and
 * its lazy TypeScript language-service Worker) so stopping or disposing the
 * kernel terminates them immediately and rejects late relaunches (#945).
 *
 * Without this guard, a shell message queued before `shutdown_request` (such as
 * `comm_close` sent as React unmounts a notebook pane on backend switch) can
 * reach `KernelCore.#ensureTarget()` in WebKit after `target.kill()` cleared
 * the old target and before `host.exit()` fires 100 ms later, leaving an
 * untracked Worker alive.
 */
export interface WorkerTracker {
  wrap(create: () => Worker): () => Worker;
  wrapTypescript<T extends { createWorker: () => Worker }>(ts: T): T;
  stop(): void;
  terminateAll(): void;
}

export function createWorkerTracker(): WorkerTracker {
  const workers = new Set<Worker>();
  let stopped = false;

  const wrap = (create: () => Worker): (() => Worker) => {
    return () => {
      if (stopped) throw new Error('Browser kernel has stopped');
      const worker = create();
      workers.add(worker);
      return worker;
    };
  };

  return {
    wrap,
    wrapTypescript<T extends { createWorker: () => Worker }>(ts: T): T {
      return { ...ts, createWorker: wrap(ts.createWorker) };
    },
    stop(): void {
      stopped = true;
    },
    terminateAll(): void {
      stopped = true;
      for (const worker of workers) {
        worker.terminate();
      }
      workers.clear();
    },
  };
}
