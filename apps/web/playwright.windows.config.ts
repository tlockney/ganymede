import { defineConfig } from '@playwright/test';
import { APP_URL, PREVIEW_PORT } from './e2e/env';

// The Windows keyboard-layout check (#1390): real Chrome and real OS key
// strokes. Only `.github/workflows/web-windows-keyboard-layouts.yml` and
// `npm run e2e:windows` use it; the main config's `*.spec.ts` match never
// sees `e2e/*.windows.ts`. Needs `npm run build` first.
export default defineConfig({
  testDir: 'e2e',
  testMatch: '**/*.windows.ts',
  outputDir: 'test-results-windows',
  workers: 1,
  fullyParallel: false,
  retries: 0,
  timeout: 240_000,
  expect: { timeout: 30_000 },
  reporter: [['list']],
  use: { baseURL: APP_URL },
  webServer: {
    command: `npx vite preview --host 127.0.0.1 --port ${PREVIEW_PORT} --strictPort`,
    url: APP_URL,
    reuseExistingServer: false,
    timeout: 60_000,
  },
});
