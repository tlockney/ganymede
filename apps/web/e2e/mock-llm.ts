// A tiny OpenAI-compatible chat server for the agent panel's e2e tests: it
// answers `POST /v1/chat/completions` with a streamed completion that the
// test scripts, turn by turn, and records every request body.
import { createServer, type IncomingMessage, type Server } from 'node:http';
import type { AddressInfo } from 'node:net';

export interface ChatMessage {
  role: string;
  content?: unknown;
  tool_calls?: { id: string; function: { name: string; arguments: string } }[];
  tool_call_id?: string;
}

export interface ChatRequest {
  model?: string;
  stream?: boolean;
  messages: ChatMessage[];
  tools?: { function: { name: string } }[];
}

/** What the mock model says next: some text, then optionally tool calls. */
export interface Turn {
  text?: string;
  tools?: { name: string; args?: Record<string, unknown> }[];
}

export interface MockLlm {
  /** The base URL to give the agent's settings: ends in `/v1`. */
  url: string;
  requests: ChatRequest[];
  close(): Promise<void>;
}

/** The text of a message's content (a string, or OpenAI's parts). */
export function contentText(message: ChatMessage | undefined): string {
  const c = message?.content;
  if (typeof c === 'string') return c;
  if (Array.isArray(c)) {
    return c.map(p => (typeof p === 'object' && p && 'text' in p ? String(p.text) : '')).join('');
  }
  return '';
}

const CORS = {
  'access-control-allow-origin': '*',
  'access-control-allow-headers': '*',
  'access-control-allow-methods': 'POST, GET, OPTIONS',
  'access-control-allow-private-network': 'true',
};

const body = (req: IncomingMessage) =>
  new Promise<string>(resolve => {
    let data = '';
    req.on('data', d => (data += d));
    req.on('end', () => resolve(data));
  });

/**
 * Starts the server. `script` gets each request (and its number, from 0) and
 * says what the model answers.
 */
export async function startMockLlm(
  script: (request: ChatRequest, n: number) => Turn,
): Promise<MockLlm> {
  const requests: ChatRequest[] = [];
  const server: Server = createServer(async (req, res) => {
    if (req.method === 'OPTIONS') {
      res.writeHead(204, CORS).end();
      return;
    }
    if (req.method !== 'POST' || !req.url?.includes('/chat/completions')) {
      res.writeHead(404, CORS).end();
      return;
    }
    const request = JSON.parse(await body(req)) as ChatRequest;
    const n = requests.push(request) - 1;
    const turn = script(request, n);
    res.writeHead(200, {
      ...CORS,
      'content-type': 'text/event-stream',
      'cache-control': 'no-cache',
    });
    const chunk = (delta: Record<string, unknown>, finish: string | null = null) =>
      res.write(
        `data: ${JSON.stringify({
          id: `mock-${n}`,
          object: 'chat.completion.chunk',
          created: 0,
          model: request.model ?? 'mock',
          choices: [{ index: 0, delta, finish_reason: finish }],
        })}\n\n`,
      );
    chunk({ role: 'assistant', content: '' });
    if (turn.text) chunk({ content: turn.text });
    (turn.tools ?? []).forEach((tool, i) =>
      chunk({
        tool_calls: [
          {
            index: i,
            id: `call_${n}_${i}`,
            type: 'function',
            function: { name: tool.name, arguments: JSON.stringify(tool.args ?? {}) },
          },
        ],
      }),
    );
    chunk({}, turn.tools?.length ? 'tool_calls' : 'stop');
    res.write('data: [DONE]\n\n');
    res.end();
  });
  await new Promise<void>(resolve => server.listen(0, '127.0.0.1', resolve));
  const { port } = server.address() as AddressInfo;
  return {
    url: `http://127.0.0.1:${port}/v1`,
    requests,
    close: () =>
      new Promise<void>(resolve => {
        server.closeAllConnections();
        server.close(() => resolve());
      }),
  };
}
