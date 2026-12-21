// Pi's models for the agent's settings (ganymede-ui#165). The app loads this
// module, and with it pi-ai's providers, only once the agent is on.

import type { CredentialStore, Model, Models } from '@earendil-works/pi-ai';
import { createModels, createProvider } from '@earendil-works/pi-ai/models';
import { openAICompletionsApi } from '@earendil-works/pi-ai/api/openai-completions.lazy';
import { anthropicProvider } from '@earendil-works/pi-ai/providers/anthropic';
import { googleProvider } from '@earendil-works/pi-ai/providers/google';
import { openaiProvider } from '@earendil-works/pi-ai/providers/openai';
import type { AgentSettings } from './settings';

/**
 * A custom server's URL, checked: a blank one would make the OpenAI client
 * fall back to api.openai.com and send the key there.
 */
function serverUrl(baseUrl: string): string {
  const trimmed = baseUrl.trim();
  let url: URL;
  try {
    url = new URL(trimmed);
  } catch {
    throw new Error(`Not a server URL: "${baseUrl}"`);
  }
  if (url.protocol !== 'http:' && url.protocol !== 'https:') {
    throw new Error(`Not an http(s) server URL: "${baseUrl}"`);
  }
  return trimmed;
}

/** An OpenAI-compatible server, with the one model the settings name. */
function openAICompatibleProvider(
  settings: AgentSettings,
  options: { id: 'local' | 'openai-compatible'; name: string; keyOptional: boolean },
) {
  const baseUrl = serverUrl(settings.baseUrl);
  const modelId = settings.model.trim();
  if (!modelId) {
    throw new Error('Enter a model name.');
  }
  const model: Model<'openai-completions'> = {
    id: modelId,
    name: modelId,
    api: 'openai-completions',
    provider: options.id,
    baseUrl,
    reasoning: false,
    input: ['text'],
    cost: { input: 0, output: 0, cacheRead: 0, cacheWrite: 0 },
    contextWindow: 128000,
    maxTokens: 16000,
    // Ollama, LM Studio and many OpenAI-compatible endpoints take neither the
    // `developer` role nor `reasoning_effort`.
    compat: { supportsDeveloperRole: false, supportsReasoningEffort: false },
  };
  return createProvider({
    id: options.id,
    name: options.name,
    baseUrl,
    // For local servers, a key is optional: pi-ai's OpenAI client won't send a
    // request without one, so a server that takes none gets a placeholder,
    // which Ollama and LM Studio ignore. External OpenAI-compatible servers
    // require a stored key.
    auth: {
      apiKey: {
        name: `${options.name} key`,
        resolve: async ({ credential }) => {
          if (credential?.key) {
            return { auth: { apiKey: credential.key }, source: 'stored credential' };
          }
          if (options.keyOptional) {
            return { auth: { apiKey: 'none' }, source: 'none' };
          }
          return undefined;
        },
      },
    },
    models: [model],
    api: openAICompletionsApi(),
  });
}

/** Pi's models for the settings' provider, reading keys from `credentials`. */
export function modelsFor(settings: AgentSettings, credentials: CredentialStore): Models {
  const models = createModels({ credentials });
  switch (settings.provider) {
    case 'anthropic':
      models.setProvider(anthropicProvider());
      break;
    case 'openai':
      models.setProvider(openaiProvider());
      break;
    case 'google':
      models.setProvider(googleProvider());
      break;
    case 'openai-compatible':
      models.setProvider(
        openAICompatibleProvider(settings, {
          id: 'openai-compatible',
          name: 'OpenAI-compatible server',
          keyOptional: false,
        }),
      );
      break;
    case 'local':
      models.setProvider(
        openAICompatibleProvider(settings, {
          id: 'local',
          name: 'Local server',
          keyOptional: true,
        }),
      );
      break;
  }
  return models;
}

/** The chat models a provider offers, for the Settings sheet's list. Empty for custom-URL servers. */
export function modelIds(settings: AgentSettings, credentials: CredentialStore): string[] {
  if (settings.provider === 'local' || settings.provider === 'openai-compatible') return [];
  return modelsFor(settings, credentials)
    .getModels(settings.provider)
    .filter(m => m.type === undefined || m.type === 'chat')
    .map(m => m.id);
}

export interface TestResult {
  ok: boolean;
  message: string;
}

/**
 * A blocked or failed request says nothing about why: the SDKs report
 * "Connection error.", pi-ai 1.5.2 and later append the fetch error's cause
 * ("Connection error.: Failed to fetch"), and Google's provider passes the
 * browser's own text on. The browser texts are the ones `isUnreachable()` in
 * src/lib/problems.ts matches: keep the two in step.
 */
const UNEXPLAINED =
  /^(?:connection error\.?(?::.*)?|failed to fetch|load failed|(?:the )?network connection was lost\.?|network ?error\b.*)$/i;

function explain(message: string, baseUrl: string, local: boolean): string {
  if (!UNEXPLAINED.test(message.trim())) return message;
  let host = baseUrl;
  try {
    host = new URL(baseUrl).host;
  } catch {
    // Show the URL as given.
  }
  return local
    ? `Couldn't reach ${host}: it isn't running, or it doesn't let this page call it (CORS).`
    : `Couldn't reach ${host}: check the network, or the provider doesn't let this page call it (CORS).`;
}

/**
 * Sends one short request to the settings' model: checks the key, the model
 * name, and that the browser lets the page reach the provider (CORS).
 */
export async function testModel(
  settings: AgentSettings,
  credentials: CredentialStore,
  signal?: AbortSignal,
): Promise<TestResult> {
  try {
    const models = modelsFor(settings, credentials);
    const modelId = settings.model.trim();
    const model = models.getModel(settings.provider, modelId);
    if (!model) {
      return { ok: false, message: `${settings.provider} has no model ${modelId}.` };
    }
    const reply = await models.complete(
      model,
      { messages: [{ role: 'user', content: 'Reply with the word OK.', timestamp: Date.now() }] },
      { maxTokens: 16, signal },
    );
    if (reply.stopReason === 'error' || reply.stopReason === 'aborted') {
      return {
        ok: false,
        message: explain(
          reply.errorMessage ?? reply.stopReason,
          model.baseUrl,
          settings.provider === 'local',
        ),
      };
    }
    return { ok: true, message: `${model.name} answered.` };
  } catch (e) {
    return { ok: false, message: e instanceof Error ? e.message : String(e) };
  }
}
