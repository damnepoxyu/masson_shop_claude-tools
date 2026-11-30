import { spawn, type ChildProcessWithoutNullStreams } from 'node:child_process';
import { EventEmitter } from 'node:events';
import crypto from 'node:crypto';
import type { PermissionMode } from './types.js';

export interface ClaudeProcessOptions {
  claudePath: string;
  cwd: string;
  permissionMode: PermissionMode;
  model: string | null;
  effort: string | null;
  /** Start a brand new conversation with this id. */
  newSessionId?: string;
  /** Resume an existing conversation. */
  resumeSessionId?: string;
  extraArgs?: string[];
  env?: NodeJS.ProcessEnv;
}

/** A raw JSON message from the CLI's stream-json output. */
export type CliMessage = { type: string; [k: string]: any };

/**
 * One running `claude -p --input-format stream-json --output-format stream-json` process.
 *
 * Emits:
 *  - 'message' (msg: CliMessage) for every stdout line that is not a reply to our own control request
 *  - 'stderr' (text)
 *  - 'exit' (code, signal)
 */
export class ClaudeProcess extends EventEmitter {
  private child: ChildProcessWithoutNullStreams;
  private buf = '';
  private pending = new Map<string, { resolve: (v: any) => void; reject: (e: Error) => void }>();
  private exited = false;
  readonly args: string[];

  constructor(opts: ClaudeProcessOptions) {
    super();
    const args = [
      '-p',
      '--input-format', 'stream-json',
      '--output-format', 'stream-json',
      '--verbose',
      '--include-partial-messages',
      '--permission-prompt-tool', 'stdio',
      '--permission-mode', opts.permissionMode,
      '--allow-dangerously-skip-permissions',
    ];
    if (opts.model) args.push('--model', opts.model);
    if (opts.effort) args.push('--effort', opts.effort);
    if (opts.resumeSessionId) args.push('--resume', opts.resumeSessionId);
    else if (opts.newSessionId) args.push('--session-id', opts.newSessionId);
    if (opts.extraArgs?.length) args.push(...opts.extraArgs);
    this.args = args;

    // Never let the daemon's own environment leak an API key into the CLI:
    // the CLI must use the subscription login stored in ~/.claude.
    const env = { ...process.env, ...opts.env };
    delete env.ANTHROPIC_API_KEY;
    delete env.CLAUDECODE;

    this.child = spawn(opts.claudePath, args, { cwd: opts.cwd, env, stdio: ['pipe', 'pipe', 'pipe'] });
    this.child.stdout.setEncoding('utf8');
    this.child.stderr.setEncoding('utf8');
    this.child.stdout.on('data', (d: string) => this.onData(d));
    this.child.stderr.on('data', (d: string) => this.emit('stderr', d));
    this.child.stdin.on('error', () => {
      /* process went away; 'exit' will report it */
    });
    this.child.on('error', (err) => {
      this.emit('stderr', `failed to start claude: ${err.message}`);
      this.finish(null, null);
    });
    this.child.on('exit', (code, signal) => this.finish(code, signal));
  }

  get alive(): boolean {
    return !this.exited;
  }

  private finish(code: number | null, signal: NodeJS.Signals | null) {
    if (this.exited) return;
    this.exited = true;
    for (const p of this.pending.values()) p.reject(new Error('claude process exited'));
    this.pending.clear();
    this.emit('exit', code, signal);
  }

  private onData(chunk: string) {
    this.buf += chunk;
    let i: number;
    while ((i = this.buf.indexOf('\n')) >= 0) {
      const line = this.buf.slice(0, i).trim();
      this.buf = this.buf.slice(i + 1);
      if (!line) continue;
      let msg: CliMessage;
      try {
        msg = JSON.parse(line);
      } catch {
        this.emit('stderr', line);
        continue;
      }
      if (msg.type === 'control_response') {
        const id = msg.response?.request_id;
        const p = id && this.pending.get(id);
        if (p) {
          this.pending.delete(id);
          if (msg.response.subtype === 'error') p.reject(new Error(msg.response.error || 'control request failed'));
          else p.resolve(msg.response.response);
          continue;
        }
      }
      this.emit('message', msg);
    }
  }

  private write(obj: unknown) {
    if (this.exited) throw new Error('claude process is not running');
    this.child.stdin.write(JSON.stringify(obj) + '\n');
  }

  /** Send a user turn. `content` is an Anthropic content block array. */
  sendUser(content: unknown[]) {
    this.write({ type: 'user', message: { role: 'user', content }, parent_tool_use_id: null, session_id: '' });
  }

  /** Send a control request (interrupt, set_permission_mode, set_model, initialize ...). */
  control(request: Record<string, unknown>, timeoutMs = 15000): Promise<any> {
    const request_id = crypto.randomUUID();
    return new Promise((resolve, reject) => {
      const t = setTimeout(() => {
        this.pending.delete(request_id);
        reject(new Error(`control request ${String(request.subtype)} timed out`));
      }, timeoutMs);
      this.pending.set(request_id, {
        resolve: (v) => (clearTimeout(t), resolve(v)),
        reject: (e) => (clearTimeout(t), reject(e)),
      });
      try {
        this.write({ type: 'control_request', request_id, request });
      } catch (e) {
        clearTimeout(t);
        this.pending.delete(request_id);
        reject(e as Error);
      }
    });
  }

  /** Answer a `can_use_tool` request coming from the CLI. */
  respondPermission(requestId: string, response: Record<string, unknown>) {
    this.write({ type: 'control_response', response: { subtype: 'success', request_id: requestId, response } });
  }

  /** Answer an unknown control request with an error so the CLI does not hang. */
  respondError(requestId: string, error: string) {
    this.write({ type: 'control_response', response: { subtype: 'error', request_id: requestId, error } });
  }

  kill() {
    if (this.exited) return;
    try {
      this.child.stdin.end();
    } catch {
      /* ignore */
    }
    this.child.kill('SIGTERM');
    const c = this.child;
    setTimeout(() => {
      if (!this.exited) c.kill('SIGKILL');
    }, 5000).unref();
  }
}
