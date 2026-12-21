/**
 * Test-only hooks for the end-to-end suite (#1174). `npm run build:e2e`
 * builds with `--mode e2e`, and only that build exposes them on
 * `window.__ganymedeE2E`; `E2E_HOOKS` is a compile-time constant, so the
 * production build drops every call site (`scripts/check-no-e2e-hooks.mjs`,
 * run by CI, fails if one survives). Wrap each call in `if (E2E_HOOKS)`.
 */
export const E2E_HOOKS = import.meta.env.MODE === 'e2e';

/**
 * Expose `value` as `window.__ganymedeE2E[name]` in the e2e build. Returns
 * a function that removes it, only if it still holds `value`.
 */
export function exposeForE2E(name: string, value: unknown): () => void {
  if (!E2E_HOOKS) return () => {};
  const w = window as unknown as { __ganymedeE2E?: Record<string, unknown> };
  const hooks = (w.__ganymedeE2E ??= {});
  hooks[name] = value;
  return () => {
    if (hooks[name] === value) delete hooks[name];
  };
}
