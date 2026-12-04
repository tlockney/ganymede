/**
 * Lazy runtime bridge to `@ganymede-ui/agent/controller` (#123).
 *
 * `App.tsx` loads this module ONLY through dynamic `import('./lib/agent-runtime')`
 * once the agent is enabled in Settings and opened. Keeping Pi Durable behind
 * this dynamic boundary ensures zero agent code lands in the main bundle or
 * Workbox precache while the agent is off (`vite.config.ts`).
 *
 * The bundled cell API reference (#1158) comes with it: this module gives the
 * agent the same pages Help > API Reference renders, without the Markdown
 * entering the main page's start-up chunks.
 */
import {
  AgentSessionController,
  type AgentSessionControllerOptions,
} from '@ganymede-ui/agent/controller';
import pages from 'virtual:reference-docs';

export type AgentSessionHandle = AgentSessionController;

export function createAgentSession(options: AgentSessionControllerOptions): AgentSessionHandle {
  return new AgentSessionController({ ...options, reference: options.reference ?? pages });
}
