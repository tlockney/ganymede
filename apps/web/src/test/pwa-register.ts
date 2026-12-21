// Stands in for the PWA plugin's `virtual:pwa-register` under Vitest.
export function registerSW(): () => Promise<void> {
  return async () => {};
}
