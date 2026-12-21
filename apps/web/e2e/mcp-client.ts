// A small MCP client over the server's streamable HTTP `/mcp` (JSON-RPC, one
// session per client), for specs that play an agent in a notebook's room.
import { GANYMEDE_URL, TOKEN } from './env';

export interface McpTool {
  text: string;
  isError: boolean;
}

export class McpClient {
  private id = 0;
  private session?: string;

  constructor(readonly name: string) {}

  private async post(body: unknown): Promise<unknown> {
    const res = await fetch(`${GANYMEDE_URL}/mcp?token=${TOKEN}`, {
      method: 'POST',
      headers: {
        'content-type': 'application/json',
        accept: 'application/json, text/event-stream',
        ...(this.session ? { 'mcp-session-id': this.session } : {}),
      },
      body: JSON.stringify(body),
    });
    this.session ??= res.headers.get('mcp-session-id') ?? undefined;
    const raw = await res.text();
    if (!res.ok) throw new Error(`MCP ${res.status}: ${raw}`);
    // The answer is an SSE stream (or plain JSON); the last JSON `data:` line is the reply.
    const lines = raw
      .split('\n')
      .map(l => (l.startsWith('data:') ? l.slice(5).trim() : ''))
      .filter(l => l.startsWith('{'));
    const json = lines.length ? lines[lines.length - 1]! : raw.trim();
    return json ? JSON.parse(json) : undefined;
  }

  async connect(): Promise<this> {
    await this.post({
      jsonrpc: '2.0',
      id: ++this.id,
      method: 'initialize',
      params: {
        protocolVersion: '2025-06-18',
        capabilities: {},
        clientInfo: { name: this.name, version: '1' },
      },
    });
    await this.post({ jsonrpc: '2.0', method: 'notifications/initialized' });
    return this;
  }

  async call(tool: string, args: Record<string, unknown> = {}): Promise<McpTool> {
    const reply = (await this.post({
      jsonrpc: '2.0',
      id: ++this.id,
      method: 'tools/call',
      params: { name: tool, arguments: args },
    })) as {
      result?: { content?: { type: string; text?: string }[]; isError?: boolean };
      error?: { message: string };
    };
    if (reply.error) throw new Error(`${tool}: ${reply.error.message}`);
    const text = (reply.result?.content ?? []).map(c => c.text ?? '').join('\n');
    return { text, isError: reply.result?.isError === true };
  }

  /** Ends the session, which takes the client out of its rooms. */
  async close(): Promise<void> {
    if (!this.session) return;
    await fetch(`${GANYMEDE_URL}/mcp?token=${TOKEN}`, {
      method: 'DELETE',
      headers: { 'mcp-session-id': this.session },
    }).catch(() => {});
    this.session = undefined;
  }
}
