import { spawn, execFile, type ChildProcessWithoutNullStreams } from 'node:child_process';
import { EventEmitter } from 'node:events';

export interface AuthStatus {
  loggedIn: boolean;
  authMethod?: string;
  email?: string;
  subscriptionType?: string;
  raw?: unknown;
  error?: string;
}

export type LoginState =
  | { state: 'idle' }
  | { state: 'starting' }
  | { state: 'waiting_code'; url: string }
  | { state: 'verifying' }
  | { state: 'done'; ok: boolean; message: string };

/**
 * Logs the server's Claude CLI in and out of the Claude subscription account.
 * Uses `claude auth login --claudeai` (the CLI prints a link; you open it at home,
 * sign in, copy the code and send it back through the app or Telegram).
 *
 * Emits 'login' (LoginState).
 */
export class AuthManager extends EventEmitter {
  private proc: ChildProcessWithoutNullStreams | null = null;
  private loginState: LoginState = { state: 'idle' };

  constructor(private claudePath: string) {
    super();
  }

  get login(): LoginState {
    return this.loginState;
  }

  status(): Promise<AuthStatus> {
    return new Promise((resolve) => {
      execFile(this.claudePath, ['auth', 'status', '--json'], { timeout: 20000, env: cleanEnv() }, (err, stdout) => {
        try {
          const raw = JSON.parse(stdout);
          resolve({
            loggedIn: !!raw.loggedIn,
            authMethod: raw.authMethod,
            email: raw.email ?? raw.account?.email,
            subscriptionType: raw.subscriptionType,
            raw,
          });
        } catch {
          resolve({ loggedIn: false, error: err ? err.message : stdout.trim() });
        }
      });
    });
  }

  logout(): Promise<{ ok: boolean; message: string }> {
    return new Promise((resolve) => {
      execFile(this.claudePath, ['auth', 'logout'], { timeout: 20000, env: cleanEnv() }, (err, stdout, stderr) => {
        resolve({ ok: !err, message: (stdout || stderr || (err?.message ?? '')).trim() });
      });
    });
  }

  /** Starts the login flow. Resolves with the link the user has to open. */
  startLogin(): Promise<string> {
    this.cancelLogin();
    this.set({ state: 'starting' });
    const proc = spawn(this.claudePath, ['auth', 'login', '--claudeai'], { env: { ...cleanEnv(), BROWSER: 'true' } });
    this.proc = proc;
    let out = '';
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        reject(new Error('CLI не выдал ссылку для входа'));
        this.cancelLogin();
      }, 30000);
      const onData = (d: Buffer) => {
        out += d.toString('utf8');
        const m = out.match(/https:\/\/\S+/);
        if (m && this.loginState.state === 'starting') {
          clearTimeout(timer);
          this.set({ state: 'waiting_code', url: m[0] });
          resolve(m[0]);
        }
      };
      proc.stdout.on('data', onData);
      proc.stderr.on('data', onData);
      proc.on('exit', (code) => {
        clearTimeout(timer);
        if (this.proc !== proc) return;
        this.proc = null;
        const tail = out.trim().split('\n').slice(-3).join('\n');
        if (this.loginState.state === 'starting') reject(new Error(tail || `код выхода ${code}`));
        this.set({ state: 'done', ok: code === 0, message: code === 0 ? 'Вход выполнен' : `Ошибка входа: ${tail}` });
      });
    });
  }

  /** Sends the code shown by claude.ai after signing in. */
  submitCode(code: string): void {
    if (!this.proc || this.loginState.state !== 'waiting_code') throw new Error('Вход не начат');
    this.set({ state: 'verifying' });
    this.proc.stdin.write(code.trim() + '\n');
  }

  cancelLogin(): void {
    if (this.proc) {
      const p = this.proc;
      this.proc = null;
      p.kill();
    }
    if (this.loginState.state !== 'idle') this.set({ state: 'idle' });
  }

  private set(s: LoginState) {
    this.loginState = s;
    this.emit('login', s);
  }
}

function cleanEnv(): NodeJS.ProcessEnv {
  const env = { ...process.env };
  delete env.ANTHROPIC_API_KEY;
  delete env.CLAUDECODE;
  return env;
}
