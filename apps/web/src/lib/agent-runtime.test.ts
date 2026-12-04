import { describe, expect, it, vi } from 'vitest';

const state = vi.hoisted(() => ({ constructed: [] as unknown[] }));

vi.mock('@ganymede-ui/agent/controller', () => ({
  AgentSessionController: class {
    constructor(options: unknown) {
      state.constructed.push(options);
    }
  },
}));

import pages from 'virtual:reference-docs';
import { createAgentSession } from './agent-runtime';
import type { ReferencePage } from '@ganymede-ui/agent/types';

const target = {} as never;

function lastOptions(): { reference?: readonly ReferencePage[] } {
  return state.constructed.at(-1) as { reference?: readonly ReferencePage[] };
}

describe('createAgentSession', () => {
  it('passes the bundled reference pages when the caller gives none', () => {
    createAgentSession({ storageKey: 'test', target });

    expect(pages.map(page => page.id)).toContain('jupyter');
    expect(pages.map(page => page.id)).toContain('widgets');
    expect(lastOptions().reference).toBe(pages);
  });

  it('keeps the pages the caller gives', () => {
    const reference: ReferencePage[] = [
      {
        id: 'demo',
        title: 'Demo reference',
        packageName: '@example/demo',
        packageVersion: '1.0.0',
        markdown: '# Demo\n\n## One\n',
      },
    ];

    createAgentSession({ storageKey: 'test', target, reference });

    expect(lastOptions().reference).toBe(reference);
  });
});
