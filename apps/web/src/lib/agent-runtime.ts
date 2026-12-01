/**
 * Lazy runtime bridge to `@ganymede-ui/agent/controller` (#123).
 *
 * `App.tsx` loads this module ONLY through dynamic `import('./lib/agent-runtime')`
 * once the agent is enabled in Settings and opened. Keeping Pi Durable behind
 * this dynamic boundary ensures zero agent code lands in the main bundle or
 * Workbox precache while the agent is off (`vite.config.ts`).
 */
import {
  AgentSessionController,
  type AgentSessionControllerOptions,
} from '@ganymede-ui/agent/controller';

export type AgentSessionHandle = AgentSessionController;

export function createAgentSession(options: AgentSessionControllerOptions): AgentSessionHandle {
  return new AgentSessionController(options);
}
