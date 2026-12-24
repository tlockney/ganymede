import { defineConfig, type ProxyOptions, type UserConfig } from 'vite';
import react from '@vitejs/plugin-react';
import { kernelModules } from './scripts/kernel-modules.ts';
import { kernelTypescript } from './scripts/kernel-typescript.ts';
import { coincidentPatch, pyodideAssets } from './scripts/pyodide-assets.ts';
import { referenceDocs } from './scripts/reference-docs.ts';
import { sqlPreload } from './scripts/sql-preload.ts';
import { VitePWA } from 'vite-plugin-pwa';
import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';

// The release error reports carry (src/lib/crash-reports.ts, #319):
// `ganymede-ui@<version>+<commit>`, so a TestFlight build from main and
// the release it follows don't share one.
function release(): string {
  const { version } = JSON.parse(readFileSync('package.json', 'utf8')) as { version: string };
  let commit = process.env.GITHUB_SHA ?? '';
  if (!commit) {
    try {
      commit = execFileSync('git', ['rev-parse', 'HEAD'], { encoding: 'utf8' }).trim();
    } catch {
      // Not a checkout: the version alone.
    }
  }
  return commit ? `ganymede-ui@${version}+${commit.slice(0, 12)}` : `ganymede-ui@${version}`;
}
process.env.VITE_RELEASE ??= release();

// The build's HTML pages. Every page but the app's own is left out of the
// service worker's navigation fallback, which would answer it with the
// notebook app (#518, #521). kernel.html is the Apple apps' hidden kernel
// web view (#99); in the apps no worker controls it (#557), but in a
// browser on the same origin the notebook page's worker does.
// reference.html is the offline cell API reference (#423).
const PAGES = { main: 'index.html', kernel: 'kernel.html', reference: 'reference.html' };
const escapeRegExp = (text: string) => text.replace(/[.*+?^${}()|[\]\\]/g, '\\$&');
const OTHER_PAGES = Object.values(PAGES)
  .filter(page => page !== 'index.html')
  .map(page => new RegExp(`^/${escapeRegExp(page)}(\\?|$)`));

// Where `npm run dev` proxies /api to. Start Ganymede with
// `ganymede serve --port 8888 --token <token>`.
const GANYMEDE = process.env.GANYMEDE_URL ?? 'http://127.0.0.1:8888';

// The optional agent's code: Pi, packages/agent (except settings.ts and
// storage-name.ts, which the app imports up front with no Pi runtime), and the
// lazy agent panel/runtime.
export function isAgentModule(id: string): boolean {
  if (id.includes('/@earendil-works/')) return true;
  if (id.includes('/packages/agent/src/') && !/\/(settings|storage-name)\.ts$/.test(id)) {
    return true;
  }
  return id.endsWith('/src/components/AgentPanel.tsx') || id.endsWith('/src/lib/agent-runtime.ts');
}

type ModuleInfo = { importers: readonly string[]; dynamicImporters: readonly string[] } | null;

/** Rollup's module graph, kept from the build for naming chunks at output. */
const agentGraph: { info: (id: string) => ModuleInfo } = { info: () => null };

/** Whether every import path to `id` runs through the agent's code. */
export function onlyForAgent(id: string, info: (id: string) => ModuleInfo): boolean {
  const seen = new Set<string>();
  const queue = [id];
  while (queue.length) {
    const next = queue.pop()!;
    if (seen.has(next)) continue;
    seen.add(next);
    if (next !== id && isAgentModule(next)) continue;
    const m = info(next);
    const importers = m ? [...m.importers, ...m.dynamicImporters] : [];
    // An entry, or a module the app reaches without the agent.
    if (importers.length === 0) return false;
    queue.push(...importers);
  }
  return true;
}

/** Names chunks that belong exclusively to the optional agent with the `agent-` prefix. */
export function agentChunkFileName(
  moduleIds: readonly string[],
  info: (id: string) => ModuleInfo = agentGraph.info,
): string {
  return moduleIds.some(isAgentModule) ||
    (moduleIds.length > 0 && moduleIds.every(id => onlyForAgent(id, info)))
    ? 'assets/agent-[name]-[hash].js'
    : 'assets/[name]-[hash].js';
}

// Proxy the API so the page and the server share an origin. Ganymede checks
// Origin against Host, as jupyter_server does, so rewrite both.
const toServer: ProxyOptions = {
  target: GANYMEDE,
  ws: true,
  changeOrigin: true,
  configure: p => {
    p.on('proxyReq', req => req.setHeader('origin', GANYMEDE));
    p.on('proxyReqWs', req => req.setHeader('origin', GANYMEDE));
  },
};
const proxy: Record<string, ProxyOptions> = {
  '/api': toServer,
  // Server terminals WebSocket (`/terminals/websocket/<name>`, #123).
  '/terminals': toServer,
  // Publish as Web Page (#563): the server's HTML export.
  '/nbconvert': { ...toServer, ws: false },
  // The data view (#671) reads a file's bytes from the server's /files.
  '/files': { ...toServer, ws: false },
};

// Cross-origin isolation enables SharedArrayBuffer so in-browser Pyodide
// kernels can interrupt running cells in place (#295).
const crossOriginIsolationHeaders = {
  'Cross-Origin-Opener-Policy': 'same-origin',
  'Cross-Origin-Embedder-Policy': 'require-corp',
};

const config: UserConfig = {
  plugins: [
    react(),
    kernelModules(),
    kernelTypescript(),
    coincidentPatch(),
    pyodideAssets(),
    referenceDocs(),
    sqlPreload(),
    {
      name: 'agent-module-graph',
      buildEnd() {
        agentGraph.info = id => this.getModuleInfo(id);
      },
    },
    // JupyterLab's icons import SVG files as strings (webpack's raw
    // loader); in Vite a bare `.svg` import is a URL. Ask for `?raw` instead
    // for JupyterLab's own packages.
    {
      name: 'jupyterlab-svg-as-string',
      enforce: 'pre',
      async resolveId(source, importer) {
        if (!source.endsWith('.svg') || !importer?.includes('/node_modules/@jupyterlab/')) {
          return null;
        }
        const resolved = await this.resolve(source + '?raw', importer, { skipSelf: true });
        return resolved ? resolved.id : null;
      },
    },
    // Not in the Quick Look build (quickLook below).
    VitePWA({
      registerType: 'autoUpdate',
      includeAssets: ['icons/icon.svg', 'icons/apple-touch-icon.png'],
      manifest: {
        name: 'Ganymede',
        short_name: 'Ganymede',
        description: 'Notebooks for Ganymede and in-browser kernels.',
        display: 'standalone',
        // Chromium on macOS: draw our own titlebar next to the window controls.
        display_override: ['window-controls-overlay', 'standalone'],
        // The window's own colors (#845); the manifest has no dark pair.
        background_color: '#fbf9f5',
        theme_color: '#fbf9f5',
        icons: [
          { src: 'icons/icon-192.png', sizes: '192x192', type: 'image/png' },
          { src: 'icons/icon-512.png', sizes: '512x512', type: 'image/png' },
          {
            src: 'icons/icon-512.png',
            sizes: '512x512',
            type: 'image/png',
            purpose: 'maskable',
          },
        ],
      },
      workbox: {
        // JupyterLab and MathJax make large chunks.
        maximumFileSizeToCacheInBytes: 30 * 1024 * 1024,
        // SVGs only from icons/ and bundled reference-images/: the others are legacy font fallbacks.
        globPatterns: [
          '**/*.{js,css,html,png,jpg,jpeg,gif,webp,woff2,wasm}',
          '{icons/*.svg,reference-images/**/*.svg}',
          // The API Reference's contents for the sidebar (#1178), offline too.
          'reference-index.json',
        ],
        // Font Awesome (ipywidgets' icons, src/styles/fontawesome.css): only
        // notebooks with icon widgets need it, so cache each font on first
        // use instead of precaching 170 kB for everyone.
        // The agent (packages/agent) is off by default: cache its chunks
        // on first use too, not for everyone (ganymede-ui#165).
        // The code fonts (public/fonts, #354): each page uses one, if any.
        // TypeScript for the kernel's typed help (#668, 9 MB): only a
        // notebook that asks for it fetches it, and keeps it from then on.
        // Pyodide core and bundled Python wheels (#291, ~34 MB): only a
        // notebook using Python fetches them, cached on first use.
        globIgnores: [
          '**/fa-*.woff2',
          '**/agent-*.js',
          'fonts/**',
          'kernel-typescript/**',
          'pyodide/**',
        ],
        runtimeCaching: [
          {
            urlPattern: /\/assets\/fa-[\w-]+\.woff2$/,
            handler: 'CacheFirst',
            options: { cacheName: 'font-awesome' },
          },
          {
            // Versioned by `?v=<hash>` (catalog.json), so a rebuilt font gets a new URL.
            urlPattern: /\/fonts\/[\w-]+\.woff2(\?v=\w+)?$/,
            handler: 'CacheFirst',
            options: { cacheName: 'code-fonts', expiration: { maxEntries: 20 } },
          },
          {
            // Named by version (scripts/kernel-typescript.ts): one release's
            // files are never another's.
            urlPattern: /\/kernel-typescript\//,
            handler: 'CacheFirst',
            options: { cacheName: 'kernel-typescript', expiration: { maxEntries: 200 } },
          },
          {
            // Named by version (scripts/pyodide-assets.ts), with `?v=<hash>` on
            // lockfile and wheel index URLs so updates never hit a stale entry.
            urlPattern: /\/pyodide\//,
            handler: 'CacheFirst',
            options: { cacheName: 'pyodide', expiration: { maxEntries: 200 } },
          },
          {
            urlPattern: /\/assets\/agent-[\w.-]+\.js$/,
            handler: 'CacheFirst',
            // Hashed names: each release adds new ones, so keep the cache bounded.
            options: { cacheName: 'agent', expiration: { maxEntries: 40 } },
          },
        ],
        // Offline reference.html links carry `?page=` and `?theme=`; ignore them
        // when matching precached entries (#423). Keep `?token=` unignored so the
        // server's login cookie exchange on `/?token=…` still hits the network.
        // Likewise `_xsrf_refresh` must stay unignored: `xsrfFetch` (#1418) gets a
        // fresh `_xsrf` cookie with `/?_xsrf_refresh=…`, which must not hit the precache.
        ignoreURLParametersMatching: [/^utm_/, /^fbclid$/, /^page$/, /^theme$/],
        // The server API is never cached. The other pages (kernel.html,
        // reference.html, when a browser opens them under this worker): with a
        // non-ignored query they miss the precache, and the fallback would load
        // the notebook app in their place (#518).
        navigateFallbackDenylist: [/^\/api\//, ...OTHER_PAGES],
        // JupyterLite's service-worker relay (kernel file access and
        // stdin, public/lite-service-worker.js) runs inside this worker:
        // one origin gets one worker at `/`, and a narrower scope wouldn't
        // control the kernel Workers. `npm run dev` has no Workbox worker
        // and registers the relay alone (src/lib/lite-sw.ts).
        importScripts: ['lite-service-worker.js'],
      },
    }),
  ],
  resolve: {
    // One React: JupyterLab's packages pin React 18 copies of their own,
    // and hooks fail across copies. @vitejs/plugin-react set this before
    // version 5.
    dedupe: ['react', 'react-dom'],
    // JupyterLab stylesheets import packages webpack-style, `url('~pkg/...')`
    // (MathJax's fonts, for one).
    alias: [{ find: /^~(.*)$/, replacement: '$1' }],
  },
  define: {
    // Some CommonJS dependencies still read Node's `global` (seen under
    // `npm run dev`, where they are pre-bundled as is).
    global: 'globalThis',
    // MathJax's CommonJS build (@jupyterlab/mathjax-extension) reads
    // __dirname before it looks at the page.
    __dirname: '""',
  },
  worker: { format: 'es', plugins: () => [coincidentPatch()] },
  build: {
    // Source maps for Sentry (scripts/sentry-sourcemaps.sh), which uploads
    // and then deletes them: `hidden` leaves no reference in the bundles.
    sourcemap: process.env.SENTRY_SOURCEMAPS === '1' ? 'hidden' : false,
    rolldownOptions: {
      input: PAGES,
      output: {
        // The agent's lazy chunks (Pi and its providers) get an `agent-`
        // prefix, which the PWA's precache leaves out.
        // A chunk counts as the agent's when it holds Pi, or when every
        // module in it is reached only through Pi (Pi's own dependencies).
        chunkFileNames: chunk => agentChunkFileName(chunk.moduleIds, agentGraph.info),
      },
    },
  },
  optimizeDeps: {
    // Both JupyterLite kernels start their Workers with `new URL('./...worker...', import.meta.url)`;
    // pre-bundling moves the modules away from those files, so serve them as is in `npm run dev`.
    // `coincident` is pure ESM and excluded so `coincidentPatch()` patches its `Atomics.waitAsync`
    // race in `npm run dev` as well as production builds (#295).
    exclude: ['@jupyterlite/javascript-kernel', '@jupyterlite/pyodide-kernel', 'coincident'],
    // Their dependencies still need pre-bundling (CommonJS among them).
    include: [
      '@jupyterlite/javascript-kernel > @jupyterlab/coreutils',
      '@jupyterlite/javascript-kernel > @lumino/coreutils',
      '@jupyterlite/javascript-kernel > @jupyterlite/services',
      '@jupyterlite/javascript-kernel > comlink',
      '@jupyterlite/javascript-kernel > meriyah',
      '@jupyterlite/javascript-kernel > astring',
      '@jupyterlite/pyodide-kernel > @jupyterlab/coreutils',
      '@jupyterlite/pyodide-kernel > @lumino/coreutils',
      '@jupyterlite/pyodide-kernel > @jupyterlite/services',
      '@jupyterlite/pyodide-kernel > comlink',
      // MathJax's CommonJS modules, which mathjax-extension loads with
      // dynamic imports: pre-bundled on their own they keep their named
      // exports (inside the extension's bundle `{ mathjax }` came back empty).
      ...[
        'mathjax',
        'output/chtml',
        'input/tex',
        'output/chtml/fonts/tex',
        'input/tex/AllPackages',
        'input/tex/require/RequireConfiguration',
        'ui/safe/SafeHandler',
        'handlers/html/HTMLHandler',
        'adaptors/browserAdaptor',
        'a11y/assistive-mml',
      ].map(m => `@jupyterlab/mathjax-extension > mathjax-full/js/${m}`),
    ],
  },
  server: { proxy, headers: crossOriginIsolationHeaders },
  preview: { proxy, headers: crossOriginIsolationHeaders },
};

/**
 * `vite build --mode quicklook`: the Mac app's Quick Look preview page
 * (preview.html, #135) alone, into dist-quicklook/. The extension bundles
 * it and serves it to its web view. No PWA: the page never has a server.
 */
function quickLook(base: UserConfig): UserConfig {
  return {
    ...base,
    plugins: base
      .plugins!.flat()
      .filter(p => !(p && 'name' in p && p.name.startsWith('vite-plugin-pwa'))),
    // public/ holds the PWA's icons and service-worker relay.
    publicDir: false,
    build: {
      ...base.build,
      outDir: 'dist-quicklook',
      // The preview page sends no error reports, so it needs no source maps.
      sourcemap: false,
      rolldownOptions: { input: { preview: 'preview.html' } },
    },
  };
}

/**
 * `vite build --mode runner`: the script runner's engine (src/runner, a
 * spike for #69) as one IIFE file in dist-runner/engine.js, which the
 * apps evaluate in a JavaScriptCore context with no web view.
 */
function runner(): UserConfig {
  return {
    publicDir: false,
    build: {
      outDir: 'dist-runner',
      emptyOutDir: true,
      sourcemap: false,
      minify: true,
      // JavaScriptCore on macOS 26 and iOS 26.
      target: 'safari26',
      lib: {
        entry: 'src/runner/engine.ts',
        formats: ['iife'],
        name: 'GanymedeRunner',
        fileName: () => 'engine.js',
      },
    },
  };
}

// Any other mode is the normal app: `--mode e2e` adds the e2e hooks (src/lib/e2e-hooks.ts).
export default defineConfig(({ mode }) =>
  mode === 'quicklook' ? quickLook(config) : mode === 'runner' ? runner() : config,
);
