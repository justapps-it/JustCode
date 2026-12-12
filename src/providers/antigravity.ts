import { spawn, type ChildProcess } from 'node:child_process';
import readline from 'node:readline';
import { ProviderError, type ChatResult, type Message, type ModelInfo, type Provider, type ToolDef } from './types.js';

/**
 * Google Antigravity through its official CLI, driven over the Agent Client Protocol
 * (ACP: JSON-RPC 2.0, one message per line on stdin/stdout). The CLI is installed and
 * signed in by the user; just-Code never touches its credentials. Usage counts against
 * the user's own Antigravity plan.
 *
 * Antigravity is a full agent with its own tools, so it runs as a sub-agent: it gets a
 * task and works on it (`runTask`). Its permission requests go through just-Code's
 * confirmation (or TURBO).
 */

export const DEFAULT_AGY_COMMAND = 'agy acp';

export interface AcpPermission {
  /** Short description of what the agent wants to do. */
  title: string;
  kind?: string;
  detail?: string;
}

export interface AcpTaskOptions {
  cwd: string;
  model: string;
  prompt: string;
  signal?: AbortSignal;
  /** Resolves true to allow. Without it every request is denied. */
  requestPermission?: (p: AcpPermission) => Promise<boolean>;
  onTool?: (kind: string, title: string) => void;
  onThinking?: (text: string) => void;
  onText?: (text: string) => void;
}

export interface AcpTaskResult {
  text: string;
  thinking: string;
  stopReason: string;
}

/** Splits a command line ("agy acp", '"C:\\Program Files\\agy.exe" acp') into argv. */
export function splitCommand(cmd: string): string[] {
  const out: string[] = [];
  const re = /"([^"]*)"|'([^']*)'|(\S+)/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(cmd))) out.push(m[1] ?? m[2] ?? m[3]);
  return out;
}

type Pending = { resolve: (v: any) => void; reject: (e: Error) => void };

/** Minimal ACP client over a child process. */
export class AcpConnection {
  private proc: ChildProcess;
  private nextId = 1;
  private pending = new Map<number, Pending>();
  private stderr = '';
  private closed: Error | null = null;
  /** Handlers for requests the agent sends to us (session/request_permission…). */
  onRequest: (method: string, params: any) => Promise<any> = async (method) => {
    throw Object.assign(new Error(`Method not found: ${method}`), { code: -32601 });
  };
  onNotification: (method: string, params: any) => void = () => {};

  constructor(command: string, cwd: string) {
    const [cmd, ...args] = splitCommand(command);
    if (!cmd) throw new ProviderError('antigravity: empty command');
    this.proc = spawn(cmd, args, {
      cwd,
      stdio: ['pipe', 'pipe', 'pipe'],
      // agy is usually a .cmd shim on Windows
      shell: process.platform === 'win32',
      windowsHide: true,
    });
    this.proc.on('error', (e: NodeJS.ErrnoException) =>
      this.fail(
        e.code === 'ENOENT'
          ? new ProviderError(`antigravity: "${cmd}" not found. Install the Antigravity CLI and sign in, or set the command with /antigravity <command>.`)
          : new ProviderError(`antigravity: ${e.message}`),
      ),
    );
    this.proc.on('exit', (code, sig) => {
      const tail = this.stderr.trim().split('\n').slice(-5).join('\n');
      this.fail(new ProviderError(`antigravity exited (${sig ?? code})${tail ? `: ${tail}` : ''}`));
    });
    this.proc.stderr!.on('data', (d) => (this.stderr = (this.stderr + d).slice(-4000)));
    readline.createInterface({ input: this.proc.stdout! }).on('line', (line) => this.receive(line));
  }

  private fail(e: Error) {
    if (this.closed) return;
    this.closed = e;
    for (const p of this.pending.values()) p.reject(e);
    this.pending.clear();
  }

  private write(msg: object) {
    if (this.closed) return;
    this.proc.stdin!.write(JSON.stringify({ jsonrpc: '2.0', ...msg }) + '\n');
  }

  private receive(line: string) {
    let msg: any;
    try {
      msg = JSON.parse(line);
    } catch {
      return; // not protocol output (logs)
    }
    if (msg.method && msg.id !== undefined) {
      this.onRequest(msg.method, msg.params).then(
        (result) => this.write({ id: msg.id, result: result ?? null }),
        (e) => this.write({ id: msg.id, error: { code: e?.code ?? -32603, message: String(e?.message ?? e) } }),
      );
    } else if (msg.method) {
      this.onNotification(msg.method, msg.params);
    } else if (msg.id !== undefined) {
      const p = this.pending.get(msg.id);
      if (!p) return;
      this.pending.delete(msg.id);
      if (msg.error) p.reject(new ProviderError(`antigravity: ${msg.error.message ?? 'error'}${msg.error.data ? ` (${JSON.stringify(msg.error.data)})` : ''}`));
      else p.resolve(msg.result);
    }
  }

  request<T = any>(method: string, params: object): Promise<T> {
    if (this.closed) return Promise.reject(this.closed);
    const id = this.nextId++;
    return new Promise<T>((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.write({ id, method, params });
    });
  }

  notify(method: string, params: object) {
    this.write({ method, params });
  }

  close() {
    this.fail(new ProviderError('antigravity: closed'));
    try {
      this.proc.stdin!.end();
    } catch {
      /* ignore */
    }
    const p = this.proc;
    setTimeout(() => {
      if (p.exitCode === null && p.signalCode === null) p.kill();
    }, 1500).unref();
  }
}

const textOf = (content: any): string =>
  content?.type === 'text' && typeof content.text === 'string' ? content.text : '';

/** Opens a connection, initializes and creates a session in `cwd`. */
async function openSession(command: string, cwd: string, signal?: AbortSignal) {
  const conn = new AcpConnection(command, cwd);
  const stop = () => conn.close();
  signal?.addEventListener('abort', stop, { once: true });
  try {
    await conn.request('initialize', {
      protocolVersion: 1,
      // no fs/terminal: Antigravity uses its own tools and asks permission for them
      clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false },
      clientInfo: { name: 'just-code', version: '1' },
    });
    // just-Code never signs in on the user's behalf: an unauthenticated CLI is reported
    const session = await conn.request('session/new', { cwd, mcpServers: [] }).catch((e: Error) => {
      if (/auth/i.test(e.message)) throw new ProviderError('antigravity: the CLI is not signed in. Run it once in a terminal and sign in, then retry.');
      throw e;
    });
    if (!session?.sessionId) throw new ProviderError('antigravity: no session id from the CLI');
    return { conn, sessionId: String(session.sessionId), models: session.models as any };
  } catch (e) {
    conn.close();
    throw e;
  } finally {
    signal?.removeEventListener('abort', stop);
  }
}

/** Picks the option of a permission request that matches the decision. */
export function pickOption(options: any[], allow: boolean): string | undefined {
  const order = allow ? ['allow_once', 'allow_always'] : ['reject_once', 'reject_always'];
  for (const kind of order) {
    const o = options.find((x) => x?.kind === kind);
    if (o) return o.optionId;
  }
  return undefined;
}

/** Runs one prompt in a fresh Antigravity session and returns its final message. */
export async function runAcpTask(command: string, o: AcpTaskOptions): Promise<AcpTaskResult> {
  if (o.signal?.aborted) throw new Error('Interrupted');
  const { conn, sessionId, models } = await openSession(command, o.cwd, o.signal);
  let text = '';
  let thinking = '';
  const titles = new Map<string, string>();
  conn.onNotification = (method, p) => {
    if (method !== 'session/update' || p?.sessionId !== sessionId) return;
    const u = p.update ?? {};
    switch (u.sessionUpdate) {
      case 'agent_message_chunk': {
        const t = textOf(u.content);
        text += t;
        if (t) o.onText?.(t);
        break;
      }
      case 'agent_thought_chunk':
        thinking += textOf(u.content);
        break;
      case 'tool_call':
        titles.set(u.toolCallId, u.title ?? '');
        o.onTool?.(u.kind ?? 'tool', u.title ?? '');
        break;
      case 'tool_call_update':
        // a new tool title arrives with the first update in some agents
        if (u.title && u.title !== titles.get(u.toolCallId)) {
          titles.set(u.toolCallId, u.title);
          o.onTool?.(u.kind ?? 'tool', u.title);
        }
        break;
    }
  };
  conn.onRequest = async (method, p) => {
    if (method === 'session/request_permission') {
      const options: any[] = Array.isArray(p?.options) ? p.options : [];
      const tc = p?.toolCall ?? {};
      const detail = Array.isArray(tc.content)
        ? tc.content.map((c: any) => (c?.type === 'diff' ? `${c.path}\n${String(c.newText ?? '').slice(0, 2000)}` : textOf(c?.content))).filter(Boolean).join('\n')
        : undefined;
      const allowed = o.requestPermission
        ? await o.requestPermission({ title: tc.title ?? titles.get(tc.toolCallId) ?? 'action', kind: tc.kind, detail: detail || undefined })
        : false;
      const optionId = pickOption(options, allowed);
      return optionId ? { outcome: { outcome: 'selected', optionId } } : { outcome: { outcome: 'cancelled' } };
    }
    throw Object.assign(new Error(`Method not found: ${method}`), { code: -32601 });
  };

  const onAbort = () => {
    conn.notify('session/cancel', { sessionId });
    setTimeout(() => conn.close(), 2000).unref();
  };
  o.signal?.addEventListener('abort', onAbort, { once: true });
  try {
    const current = models?.currentModelId;
    if (o.model && o.model !== 'default' && o.model !== current) {
      await conn.request('session/set_model', { sessionId, modelId: o.model }).catch((e: Error) => {
        throw new ProviderError(`antigravity: cannot use model "${o.model}" (${e.message}). Use antigravity:default or one from /models antigravity.`);
      });
    }
    const res = await conn.request('session/prompt', { sessionId, prompt: [{ type: 'text', text: o.prompt }] });
    if (o.signal?.aborted) throw new Error('Interrupted');
    const stopReason = String(res?.stopReason ?? 'end_turn');
    if (stopReason === 'refusal') throw new ProviderError('antigravity refused the task');
    return { text: text.trim(), thinking: thinking.trim(), stopReason };
  } catch (e) {
    if (o.signal?.aborted) throw new Error('Interrupted');
    throw e;
  } finally {
    o.signal?.removeEventListener('abort', onAbort);
    conn.close();
  }
}

/** Renders a short conversation (no tools) as one prompt. */
function promptOf(messages: Message[]): string {
  return messages
    .map((m) => (m.role === 'system' ? `Instructions:\n${m.content}` : m.role === 'user' ? m.content : m.role === 'assistant' ? `(your earlier reply) ${m.content}` : ''))
    .filter(Boolean)
    .join('\n\n');
}

export class AntigravityProvider implements Provider {
  id = 'antigravity';
  constructor(
    public command: string,
    private cwd = process.cwd(),
  ) {}

  /** Plain question/answer only (connection test). As an agent use `runTask`. */
  async chat(model: string, messages: Message[], tools: ToolDef[], signal?: AbortSignal): Promise<ChatResult> {
    if (tools.length)
      throw new ProviderError(
        'antigravity can only run as a sub-agent (it uses its own tools). Pick another orchestrator and set the sub-agent with /model sub antigravity:default.',
      );
    const r = await runAcpTask(this.command, { cwd: this.cwd, model, prompt: promptOf(messages), signal });
    return { text: r.text, thinking: r.thinking || undefined, toolCalls: [] };
  }

  runTask(o: AcpTaskOptions): Promise<AcpTaskResult> {
    return runAcpTask(this.command, o);
  }

  /** The models the CLI offers in a new session ("default" = the CLI's own choice). */
  async listModels(signal?: AbortSignal): Promise<ModelInfo[]> {
    const { conn, models } = await openSession(this.command, this.cwd, signal);
    conn.close();
    const list: any[] = Array.isArray(models?.availableModels) ? models.availableModels : [];
    const free = { in: 0, out: 0 };
    return [{ id: 'default', price: free }, ...list.map((m) => ({ id: String(m?.modelId ?? ''), price: free })).filter((m) => m.id && m.id !== 'default')];
  }
}
