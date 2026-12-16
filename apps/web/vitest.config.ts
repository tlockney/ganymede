import { defineConfig } from 'vitest/config';
import react from '@vitejs/plugin-react';
import { kernelModules } from './scripts/kernel-modules.ts';
import { kernelTypescript } from './scripts/kernel-typescript.ts';
import { coincidentPatch, pyodideAssets } from './scripts/pyodide-assets.ts';
import { referenceDocs } from './scripts/reference-docs.ts';
import { sqlPreload } from './scripts/sql-preload.ts';

// Unit tests for the app in src/ and the agent package. Separate from
// vite.config.ts so the PWA and build plugins stay out of the test run.
export default defineConfig({
  plugins: [
    react(),
    kernelModules(),
    kernelTypescript(),
    coincidentPatch(),
    pyodideAssets(),
    referenceDocs(),
    sqlPreload(),
  ],
  // One React, as in vite.config.ts.
  resolve: {
    dedupe: ['react', 'react-dom'],
    // The PWA plugin's virtual module isn't in this run; main.test.tsx boots
    // main.tsx, which imports it, and gets this stub (#1169).
    alias: {
      'virtual:pwa-register': new URL('./src/test/pwa-register.ts', import.meta.url).pathname,
    },
  },
  test: {
    environment: 'jsdom',
    include: [
      'src/**/*.test.{ts,tsx}',
      'packages/agent/src/**/*.test.ts',
      'scripts/**/*.test.mjs',
      'e2e/**/*.test.ts',
    ],
    setupFiles: ['src/test/setup.ts'],
    restoreMocks: true,
    unstubGlobals: true,
    // @jupyter/web-components 0.17 is an ES module package whose icon
    // component imports `./icon.styles` with no extension, which Node
    // refuses to load. @jupyterlite/pyodide-kernel imports extensionless
    // `./_pypi` (handled by pyodideAssets()) and `coincident` needs the
    // `Atomics.waitAsync` patch (handled by coincidentPatch()). Inlined, Vite
    // transforms all three. y-websocket is inlined so a test can mock the
    // `lib0/time` clock it reads (room.test.ts, #1374).
    server: {
      deps: {
        inline: [
          '@jupyter/web-components',
          '@jupyterlite/pyodide-kernel',
          'coincident',
          'y-websocket',
        ],
      },
    },
    // JupyterLab's theme variables are imported with `?inline`; process
    // them so the theme test sees the real stylesheets.
    css: { include: [/theme-(light|dark)-extension/] },
    coverage: {
      provider: 'v8',
      include: ['src/**/*.{ts,tsx}'],
      exclude: ['src/**/*.test.{ts,tsx}', 'src/test/**', 'src/main.tsx'],
      reporter: [['text', { skipFull: false }], 'text-summary', 'html'],
    },
  },
});
