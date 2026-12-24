// Verifies Vite manual chunking and Workbox precache exclusions keep all
// built-in agent runtime code strictly out of the main bundle and PWA precache
// while the agent is off (#123, #165).
import { readFileSync } from 'node:fs';
import { join } from 'node:path';
import { describe, expect, it } from 'vitest';
import viteConfig, { agentChunkFileName, isAgentModule, onlyForAgent } from '../vite.config.ts';

describe('vite.config.ts built-in agent chunking & Workbox precache exclusion', () => {
  it('classifies Pi, packages/agent (except settings.ts and storage-name.ts), AgentPanel, and agent-runtime as agent modules', () => {
    expect(isAgentModule('/repo/node_modules/@earendil-works/pi-durable/dist/index.js')).toBe(true);
    expect(isAgentModule('/repo/node_modules/@earendil-works/pi-ai/dist/index.js')).toBe(true);
    expect(isAgentModule('/repo/packages/agent/src/controller.ts')).toBe(true);
    expect(isAgentModule('/repo/packages/agent/src/tools.ts')).toBe(true);
    expect(isAgentModule('/repo/packages/agent/src/models.ts')).toBe(true);
    expect(isAgentModule('/repo/src/components/AgentPanel.tsx')).toBe(true);
    expect(isAgentModule('/repo/src/lib/agent-runtime.ts')).toBe(true);

    // Settings, types-only helpers, and main app stay outside agent chunks.
    expect(isAgentModule('/repo/packages/agent/src/settings.ts')).toBe(false);
    expect(isAgentModule('/repo/packages/agent/src/storage-name.ts')).toBe(false);
    expect(isAgentModule('/repo/src/lib/agent-workspace.ts')).toBe(false);
    expect(isAgentModule('/repo/src/App.tsx')).toBe(false);
  });

  it('names agent-only transitive dependency chunks with the agent- prefix and leaves shared chunks normal', () => {
    const graph = new Map([
      ['/repo/src/main.tsx', { importers: [], dynamicImporters: [] }],
      ['/repo/src/App.tsx', { importers: ['/repo/src/main.tsx'], dynamicImporters: [] }],
      [
        '/repo/src/lib/agent-runtime.ts',
        { importers: [], dynamicImporters: ['/repo/src/App.tsx'] },
      ],
      [
        '/repo/packages/agent/src/controller.ts',
        { importers: ['/repo/src/lib/agent-runtime.ts'], dynamicImporters: [] },
      ],
      [
        '/repo/node_modules/agent-only-dep/index.js',
        { importers: ['/repo/packages/agent/src/controller.ts'], dynamicImporters: [] },
      ],
      [
        '/repo/src/components/AgentPanel.tsx',
        { importers: [], dynamicImporters: ['/repo/src/App.tsx'] },
      ],
      [
        '/repo/src/components/AgentMarkdown.tsx',
        { importers: ['/repo/src/components/AgentPanel.tsx'], dynamicImporters: [] },
      ],
      [
        '/repo/node_modules/shared-dep/index.js',
        {
          importers: ['/repo/src/App.tsx', '/repo/packages/agent/src/controller.ts'],
          dynamicImporters: [],
        },
      ],
    ]);
    const info = id => graph.get(id) ?? null;

    expect(onlyForAgent('/repo/node_modules/agent-only-dep/index.js', info)).toBe(true);
    expect(onlyForAgent('/repo/src/components/AgentMarkdown.tsx', info)).toBe(true);
    expect(onlyForAgent('/repo/node_modules/shared-dep/index.js', info)).toBe(false);
    expect(onlyForAgent('/repo/src/App.tsx', info)).toBe(false);

    expect(agentChunkFileName(['/repo/src/components/AgentPanel.tsx'], info)).toBe(
      'assets/agent-[name]-[hash].js',
    );
    expect(agentChunkFileName(['/repo/src/components/AgentMarkdown.tsx'], info)).toBe(
      'assets/agent-[name]-[hash].js',
    );
    expect(agentChunkFileName(['/repo/node_modules/agent-only-dep/index.js'], info)).toBe(
      'assets/agent-[name]-[hash].js',
    );
    expect(agentChunkFileName(['/repo/node_modules/shared-dep/index.js'], info)).toBe(
      'assets/[name]-[hash].js',
    );
    expect(agentChunkFileName(['/repo/src/App.tsx'], info)).toBe('assets/[name]-[hash].js');
  });

  it('excludes **/agent-*.js from Workbox precache and caches it lazily on demand', () => {
    const resolved =
      typeof viteConfig === 'function'
        ? viteConfig({ mode: 'production', command: 'build' })
        : viteConfig;

    // Rollup chunkFileNames uses agentChunkFileName.
    const chunkFileNames = resolved.build?.rolldownOptions?.output?.chunkFileNames;
    expect(typeof chunkFileNames).toBe('function');
    expect(
      chunkFileNames({
        moduleIds: ['/repo/src/lib/agent-runtime.ts'],
      }),
    ).toBe('assets/agent-[name]-[hash].js');
    expect(
      chunkFileNames({
        moduleIds: ['/repo/packages/agent/src/settings.ts'],
      }),
    ).toBe('assets/[name]-[hash].js');

    // Verify VitePWA Workbox configuration in vite.config.ts excludes agent-*.js from precache.
    const configSource = readFileSync(join(process.cwd(), 'vite.config.ts'), 'utf8');
    expect(configSource).toContain("'**/agent-*.js'");
    expect(configSource).toMatch(/urlPattern:\s*\/\\\/assets\\\/agent-/);
  });

  it('keeps App.tsx and packages/agent/src/settings.ts free of static Pi runtime imports', () => {
    const appSource = readFileSync(join(process.cwd(), 'src/App.tsx'), 'utf8');
    const settingsSource = readFileSync(
      join(process.cwd(), 'packages/agent/src/settings.ts'),
      'utf8',
    );

    // App.tsx only imports AgentPanel and agent-runtime dynamically (or type-only).
    expect(appSource).not.toMatch(
      /^import\s+(?!type\s).*from\s+['"]\.\/components\/AgentPanel['"]/m,
    );
    expect(appSource).not.toMatch(
      /^import\s+(?!type\s).*from\s+['"]\.\/components\/AgentMarkdown['"]/m,
    );
    expect(appSource).not.toMatch(/^import\s+(?!type\s).*from\s+['"]\.\/lib\/agent-runtime['"]/m);
    expect(appSource).not.toMatch(
      /^import\s+(?!type\s).*from\s+['"]@ganymede-ui\/agent\/controller['"]/m,
    );
    expect(appSource).toContain("import('./components/AgentPanel')");
    expect(appSource).toContain("import('./lib/agent-runtime')");

    // settings.ts has only type-only imports from @earendil-works/*.
    expect(settingsSource).not.toMatch(/^import\s+(?!type\s).*@earendil-works\//m);
  });
});
