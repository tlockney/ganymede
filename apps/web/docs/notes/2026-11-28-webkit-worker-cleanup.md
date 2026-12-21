## 2026-11-28, WebKit browser kernel worker cleanup (#945)

Prevents orphaned Web Workers when switching away from or reconnecting `This browser` kernels in WebKit:

- **Tracked worker lifecycle (`src/lib/kernel-workers.ts`, `src/lib/cdp-kernel.ts`, `src/kernel-host.ts`)**: `createWorkerTracker` wraps both the `cdp-kernel` eval Worker factory and `kernelTypescript().createWorker` so `CdpBrowserKernel.dispose()` (and `kernel-host.ts` `stop()`) synchronously terminates every spawned Worker, prevents late relaunches once stopped/shutting down (blocking the WebKit race where a queued unmount `comm_close` reached `KernelCore.#ensureTarget()` after `shutdown_request` cleared the target and before `exit()` fired 100 ms later), and cleans up any remaining workers on `kernel.closed`.
- **Tests (`src/lib/kernel-workers.test.ts`, `src/kernel-host.test.ts`, `e2e/browser-kernel.spec.ts`)**: Added unit tests for `createWorkerTracker`, `CdpBrowserKernel`, and `kernel-host`, and removed the `#945` WebKit skip in `e2e/browser-kernel.spec.ts`.
