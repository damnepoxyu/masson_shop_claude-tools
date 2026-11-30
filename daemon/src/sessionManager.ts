import { EventEmitter } from 'node:events';
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { ClaudeProcess, type CliMessage } from './claudeProcess.js';
import type { Config } from './config.js';
import type { Store } from './store.js';
import {
  PERMISSION_MODES,
  type Attachments,
  type PermissionDecision,
  type PermissionMode,
  type SessionEvent,
  type SessionEventBody,
  type SessionMeta,
  type SessionState,
  type Source,
  type TextDelta,
} from './types.js';

export interface CreateSessionOptions {
  title?: string;
  cwd?: string;
  permissionMode?: PermissionMode;
  model?: string | null;
  effort?: string | null;
  source: Source;
  /** Resume an existing Claude CLI conversation (e.g. one started in a terminal). */
  claudeSessionId?: string;
}

/** Info returned by the CLI `initialize` request: models, slash commands, account. */
export interface Capabilities {
  models: unknown[];
  commands: unknown[];
  agents: unknown[];
  account: unknown;
  version: string | null;
}

interface PendingPermission {
  requestId: string;
  toolName: string;
  toolUseId: string | null;
  input: Record<string, unknown>;
  suggestions: unknown[] | null;
}

interface Runtime {
  proc: ClaudeProcess | null;
  pending: Map<string, PendingPermission>;
  idleTimer: NodeJS.Timeout | null;
  currentMessageId: string | null;
  /** Conversation id used for the running process (until the first result is saved). */
  spawnSessionId: string | null;
  stderrTail: string;
}

const MAX_TOOL_RESULT = 20000;

/**
 * The heart of the daemon. Owns every session, runs `claude` processes and broadcasts
 * normalised events. The WebSocket server and the Telegram bot are just two views on top
 * of it; this is what keeps the app and Telegram in sync.
 *
 * Events:
 *  - 'event'   (ev: SessionEvent, replay: boolean)  stored history event (replay = imported old history)
 *  - 'delta'   (d: TextDelta)        live streaming chunk (not stored)
 *  - 'session' (meta: SessionMeta)   session created or changed
 *  - 'deleted' (id: string)
 *  - 'capabilities' (caps)
 */
export class SessionManager extends EventEmitter {
  private sessions = new Map<string, SessionMeta>();
  private runtimes = new Map<string, Runtime>();
  private caps: Capabilities | null = null;

  constructor(private config: Config, private store: Store) {
    super();
    this.setMaxListeners(100);
    for (const meta of store.listMeta()) {
      // Processes do not survive a daemon restart.
      if (meta.state !== 'idle') meta.state = 'idle';
      this.sessions.set(meta.id, meta);
    }
  }

  // ---------------------------------------------------------------- queries

  list(includeArchived = false): SessionMeta[] {
    return [...this.sessions.values()]
      .filter((s) => includeArchived || !s.archived)
      .sort((a, b) => b.updatedAt - a.updatedAt);
  }

  get(id: string): SessionMeta | undefined {
    return this.sessions.get(id);
  }

  require(id: string): SessionMeta {
    const s = this.sessions.get(id);
    if (!s) throw new Error(`Сессия не найдена: ${id}`);
    return s;
  }

  findByTopic(topicId: number): SessionMeta | undefined {
    for (const s of this.sessions.values()) if (s.telegramTopicId === topicId) return s;
    return undefined;
  }

  history(id: string, afterSeq = 0, limit?: number): SessionEvent[] {
    this.require(id);
    return this.store.readEvents(id, afterSeq, limit);
  }

  pendingPermissions(id: string): PendingPermission[] {
    return [...(this.runtimes.get(id)?.pending.values() ?? [])];
  }

  capabilities(): Capabilities | null {
    return this.caps;
  }

  // ---------------------------------------------------------------- mutations

  create(opts: CreateSessionOptions): SessionMeta {
    const cwd = path.resolve(opts.cwd || this.config.defaultCwd);
    this.assertAllowedDir(cwd);
    if (!fs.existsSync(cwd) || !fs.statSync(cwd).isDirectory()) throw new Error(`Папка не существует: ${cwd}`);
    const mode = opts.permissionMode ?? this.config.defaultPermissionMode;
    if (!PERMISSION_MODES.includes(mode)) throw new Error(`Неизвестный режим: ${mode}`);
    const now = Date.now();
    const meta: SessionMeta = {
      id: crypto.randomUUID(),
      title: (opts.title || '').trim() || `Сессия ${new Date(now).toLocaleString('ru-RU')}`,
      cwd,
      claudeSessionId: opts.claudeSessionId ?? null,
      permissionMode: mode,
      model: opts.model ?? this.config.defaultModel,
      effort: opts.effort ?? null,
      createdAt: now,
      updatedAt: now,
      state: 'idle',
      archived: false,
      lastSeq: 0,
      telegramTopicId: null,
      telegramVerbose: null,
      totalCostUsd: 0,
    };
    this.sessions.set(meta.id, meta);
    this.store.saveMeta(meta);
    this.emit('session', meta, opts.source);
    this.addEvent(meta, { type: 'info', text: `Сессия создана в папке ${cwd}` });
    return meta;
  }

  /**
   * Imports a conversation that was started elsewhere (e.g. `claude` in a terminal), like `/resume`.
   * If it is already imported, returns the existing session.
   */
  importCli(info: { claudeSessionId: string; cwd: string | null; title: string }, history: SessionEventBody[], source: Source): SessionMeta {
    for (const s of this.sessions.values()) if (s.claudeSessionId === info.claudeSessionId) return s;
    const meta = this.create({ title: info.title, cwd: info.cwd ?? undefined, claudeSessionId: info.claudeSessionId, source });
    // `replay` tells Telegram not to re-post the whole old history.
    for (const body of history) this.addEvent(meta, body, true);
    this.addEvent(meta, { type: 'info', text: 'История загружена из Claude Code CLI. Можно продолжать.' });
    return meta;
  }

  update(id: string, patch: Partial<Pick<SessionMeta, 'title' | 'archived' | 'telegramTopicId' | 'telegramVerbose'>>): SessionMeta {
    const meta = this.require(id);
    Object.assign(meta, patch);
    meta.updatedAt = Date.now();
    this.store.saveMeta(meta);
    this.emit('session', meta);
    return meta;
  }

  delete(id: string): void {
    this.require(id);
    this.stopProcess(id);
    this.sessions.delete(id);
    this.runtimes.delete(id);
    this.store.deleteSession(id);
    this.emit('deleted', id);
  }

  async sendMessage(id: string, text: string, source: Source, attachments: Attachments = {}): Promise<void> {
    const meta = this.require(id);
    if (meta.archived) this.update(id, { archived: false });
    const content: unknown[] = [];
    const savedFiles: string[] = [];
    if (attachments.files?.length) {
      const dir = path.join(this.store.uploadsDir, id);
      fs.mkdirSync(dir, { recursive: true });
      for (const f of attachments.files) {
        const safe = path.basename(f.name).replace(/[^\w.\-а-яА-ЯёЁ ]/g, '_') || 'file';
        const file = path.join(dir, `${Date.now()}-${safe}`);
        fs.writeFileSync(file, Buffer.from(f.data, 'base64'));
        savedFiles.push(file);
      }
    }
    for (const img of attachments.images ?? []) {
      content.push({ type: 'image', source: { type: 'base64', media_type: img.mediaType, data: img.data } });
    }
    let fullText = text;
    if (savedFiles.length) {
      fullText += `\n\n[Прикреплённые файлы: ${savedFiles.join(', ')}]`;
    }
    if (fullText.trim()) content.push({ type: 'text', text: fullText });
    if (!content.length) throw new Error('Пустое сообщение');

    this.addEvent(meta, {
      type: 'user',
      text,
      source,
      ...(attachments.images?.length ? { images: attachments.images.length } : {}),
      ...(savedFiles.length ? { files: savedFiles.map((f) => path.basename(f)) } : {}),
    });

    const rt = await this.ensureProcess(meta);
    this.clearIdle(rt);
    rt.proc!.sendUser(content);
    this.setState(meta, rt.pending.size ? 'waiting_permission' : 'running');
  }

  async interrupt(id: string, source: Source): Promise<void> {
    const meta = this.require(id);
    const rt = this.runtimes.get(id);
    if (!rt?.proc?.alive) return;
    // Deny anything that is waiting so the CLI can stop cleanly.
    for (const p of [...rt.pending.values()]) this.resolvePermission(meta, rt, p, { decision: 'deny', message: 'Прервано пользователем' }, source);
    try {
      await rt.proc.control({ subtype: 'interrupt' });
      this.addEvent(meta, { type: 'info', text: `Остановлено (${sourceName(source)})` });
    } catch (e) {
      this.addEvent(meta, { type: 'error', text: `Не удалось прервать: ${(e as Error).message}` });
    }
  }

  async setMode(id: string, mode: PermissionMode, source: Source): Promise<void> {
    if (!PERMISSION_MODES.includes(mode)) throw new Error(`Неизвестный режим: ${mode}`);
    const meta = this.require(id);
    const rt = this.runtimes.get(id);
    if (rt?.proc?.alive) await rt.proc.control({ subtype: 'set_permission_mode', mode });
    meta.permissionMode = mode;
    this.touch(meta);
    this.addEvent(meta, { type: 'mode', mode, source });
  }

  async setModel(id: string, model: string | null, source: Source): Promise<void> {
    const meta = this.require(id);
    const rt = this.runtimes.get(id);
    if (rt?.proc?.alive) await rt.proc.control({ subtype: 'set_model', model: model ?? 'default' });
    meta.model = model;
    this.touch(meta);
    this.addEvent(meta, { type: 'model', model, source });
  }

  setEffort(id: string, effort: string | null): void {
    const meta = this.require(id);
    meta.effort = effort;
    this.touch(meta);
    // Effort is a launch flag: restart the process on the next message.
    this.stopProcess(id);
    this.addEvent(meta, { type: 'info', text: `Уровень усилий: ${effort ?? 'по умолчанию'}` });
  }

  respondPermission(id: string, requestId: string, decision: PermissionDecision, source: Source): boolean {
    const meta = this.require(id);
    const rt = this.runtimes.get(id);
    const p = rt?.pending.get(requestId);
    if (!rt || !p) return false; // already answered elsewhere
    this.resolvePermission(meta, rt, p, decision, source);
    return true;
  }

  /** Stop every process (daemon shutdown). */
  shutdown(): void {
    for (const id of this.runtimes.keys()) this.stopProcess(id);
  }

  /** Spawn a short-lived process just to read models / slash commands / account. */
  async refreshCapabilities(): Promise<Capabilities | null> {
    const proc = new ClaudeProcess({
      claudePath: this.config.claudePath,
      cwd: this.config.defaultCwd,
      permissionMode: 'default',
      model: null,
      effort: null,
      newSessionId: crypto.randomUUID(),
      extraArgs: [...this.config.extraClaudeArgs, '--no-session-persistence'],
    });
    try {
      const r = await proc.control({ subtype: 'initialize' }, 30000);
      this.setCaps(r);
    } catch (e) {
      console.warn('[sessions] cannot read capabilities:', (e as Error).message);
    } finally {
      proc.kill();
    }
    return this.caps;
  }

  // ---------------------------------------------------------------- internals

  private assertAllowedDir(dir: string) {
    const ok = this.config.allowedRoots.some((root) => {
      const rel = path.relative(path.resolve(root), dir);
      return rel === '' || (!rel.startsWith('..') && !path.isAbsolute(rel));
    });
    if (!ok) throw new Error(`Папка вне разрешённых (allowedRoots): ${dir}`);
  }

  private runtime(id: string): Runtime {
    let rt = this.runtimes.get(id);
    if (!rt) {
      rt = { proc: null, pending: new Map(), idleTimer: null, currentMessageId: null, spawnSessionId: null, stderrTail: '' };
      this.runtimes.set(id, rt);
    }
    return rt;
  }

  private async ensureProcess(meta: SessionMeta): Promise<Runtime> {
    const rt = this.runtime(meta.id);
    if (rt.proc?.alive) return rt;
    this.setState(meta, 'starting');
    rt.spawnSessionId = meta.claudeSessionId ? null : crypto.randomUUID();
    rt.stderrTail = '';
    const proc = new ClaudeProcess({
      claudePath: this.config.claudePath,
      cwd: meta.cwd,
      permissionMode: meta.permissionMode,
      model: meta.model,
      effort: meta.effort,
      resumeSessionId: meta.claudeSessionId ?? undefined,
      newSessionId: rt.spawnSessionId ?? undefined,
      extraArgs: [...this.config.extraClaudeArgs, '--add-dir', path.join(this.store.uploadsDir, meta.id)],
    });
    fs.mkdirSync(path.join(this.store.uploadsDir, meta.id), { recursive: true });
    rt.proc = proc;
    proc.on('message', (m: CliMessage) => {
      try {
        this.onCliMessage(meta, rt, m);
      } catch (e) {
        console.error('[sessions] error handling CLI message', e);
      }
    });
    proc.on('stderr', (t: string) => {
      rt.stderrTail = (rt.stderrTail + t).slice(-2000);
    });
    proc.on('exit', (code: number | null, signal: string | null) => {
      if (rt.proc !== proc) return;
      rt.proc = null;
      for (const p of [...rt.pending.values()]) {
        rt.pending.delete(p.requestId);
        this.addEvent(meta, { type: 'permission_resolved', requestId: p.requestId, decision: 'deny', source: 'system', message: 'Процесс завершился' });
      }
      const wasBusy = meta.state === 'running' || meta.state === 'waiting_permission' || meta.state === 'starting';
      if (wasBusy && code !== 0 && signal !== 'SIGTERM') {
        const tail = rt.stderrTail.trim().split('\n').slice(-5).join('\n');
        this.addEvent(meta, { type: 'error', text: `claude завершился с кодом ${code ?? signal}${tail ? `:\n${tail}` : ''}` });
        this.setState(meta, 'error');
      } else if (meta.state !== 'idle') {
        this.setState(meta, 'idle');
      }
    });
    try {
      const r = await proc.control({ subtype: 'initialize' }, 60000);
      this.setCaps(r);
    } catch (e) {
      const tail = rt.stderrTail.trim();
      this.setState(meta, 'error');
      throw new Error(`Не удалось запустить claude: ${(e as Error).message}${tail ? `\n${tail}` : ''}`);
    }
    return rt;
  }

  private setCaps(r: any) {
    if (!r) return;
    this.caps = {
      models: r.models ?? [],
      commands: r.commands ?? [],
      agents: r.agents ?? [],
      account: r.account ?? null,
      version: r.claude_code_version ?? null,
    };
    this.emit('capabilities', this.caps);
  }

  private stopProcess(id: string) {
    const rt = this.runtimes.get(id);
    if (!rt) return;
    this.clearIdle(rt);
    rt.proc?.kill();
  }

  private clearIdle(rt: Runtime) {
    if (rt.idleTimer) clearTimeout(rt.idleTimer);
    rt.idleTimer = null;
  }

  private armIdle(meta: SessionMeta, rt: Runtime) {
    this.clearIdle(rt);
    const ms = this.config.idleTimeoutMinutes * 60_000;
    if (ms <= 0) return;
    rt.idleTimer = setTimeout(() => {
      if (meta.state === 'idle' && !rt.pending.size) rt.proc?.kill();
    }, ms);
    rt.idleTimer.unref();
  }

  private onCliMessage(meta: SessionMeta, rt: Runtime, m: CliMessage) {
    switch (m.type) {
      case 'system':
        if (m.subtype === 'init') {
          this.addEvent(meta, {
            type: 'init',
            claudeSessionId: m.session_id,
            model: m.model ?? null,
            tools: m.tools ?? [],
            slashCommands: m.slash_commands ?? [],
            cwd: m.cwd ?? meta.cwd,
          });
          rt.spawnSessionId = m.session_id;
        } else if (m.subtype === 'compact_boundary') {
          this.addEvent(meta, { type: 'info', text: 'Контекст сжат (compact)' });
        }
        return;

      case 'stream_event': {
        const ev = m.event;
        if (ev?.type === 'message_start') rt.currentMessageId = ev.message?.id ?? null;
        if (ev?.type === 'content_block_delta' && !m.parent_tool_use_id) {
          const d = ev.delta;
          if (d?.type === 'text_delta' || d?.type === 'thinking_delta') {
            const delta: TextDelta = {
              sessionId: meta.id,
              messageId: rt.currentMessageId,
              index: ev.index ?? 0,
              kind: d.type === 'text_delta' ? 'text' : 'thinking',
              text: d.text ?? d.thinking ?? '',
            };
            this.emit('delta', delta);
          }
        }
        return;
      }

      case 'assistant': {
        const parent = m.parent_tool_use_id ?? null;
        for (const block of m.message?.content ?? []) {
          if (block.type === 'text' && block.text) {
            this.addEvent(meta, { type: 'assistant_text', text: block.text, messageId: m.message?.id ?? null, parentToolUseId: parent });
          } else if (block.type === 'thinking' && block.thinking) {
            this.addEvent(meta, { type: 'thinking', text: block.thinking });
          } else if (block.type === 'tool_use') {
            this.addEvent(meta, { type: 'tool_use', toolUseId: block.id, name: block.name, input: block.input, parentToolUseId: parent });
          }
        }
        return;
      }

      case 'user': {
        const content = m.message?.content;
        if (!Array.isArray(content)) return;
        for (const block of content) {
          if (block.type !== 'tool_result') continue;
          const tur = m.tool_use_result && typeof m.tool_use_result === 'object' ? m.tool_use_result : null;
          this.addEvent(meta, {
            type: 'tool_result',
            toolUseId: block.tool_use_id,
            isError: !!block.is_error,
            content: truncate(stringifyToolContent(block.content), MAX_TOOL_RESULT),
            ...(tur?.structuredPatch ? { patch: tur.structuredPatch } : {}),
            ...(tur?.filePath ? { filePath: tur.filePath } : {}),
          });
        }
        return;
      }

      case 'result': {
        // The conversation is now on disk: from here on we resume it.
        const sid = m.session_id || rt.spawnSessionId;
        if (sid && meta.claudeSessionId !== sid) meta.claudeSessionId = sid;
        if (typeof m.total_cost_usd === 'number') meta.totalCostUsd += m.total_cost_usd;
        this.addEvent(meta, {
          type: 'result',
          isError: !!m.is_error,
          subtype: m.subtype ?? 'success',
          text: typeof m.result === 'string' ? m.result : null,
          durationMs: m.duration_ms ?? null,
          numTurns: m.num_turns ?? null,
          costUsd: m.total_cost_usd ?? null,
        });
        this.setState(meta, 'idle');
        this.armIdle(meta, rt);
        return;
      }

      case 'control_request': {
        const req = m.request ?? {};
        if (req.subtype === 'can_use_tool') {
          const p: PendingPermission = {
            requestId: m.request_id,
            toolName: req.tool_name,
            toolUseId: req.tool_use_id ?? null,
            input: req.input ?? {},
            suggestions: req.permission_suggestions ?? null,
          };
          rt.pending.set(p.requestId, p);
          this.addEvent(meta, {
            type: 'permission_request',
            requestId: p.requestId,
            toolName: p.toolName,
            toolUseId: p.toolUseId,
            input: p.input,
            description: req.description ?? req.title ?? null,
            suggestions: p.suggestions,
          });
          this.setState(meta, 'waiting_permission');
        } else {
          rt.proc?.respondError(m.request_id, `unsupported control request: ${req.subtype}`);
        }
        return;
      }

      case 'control_cancel_request': {
        const p = rt.pending.get(m.request_id);
        if (p) {
          rt.pending.delete(p.requestId);
          this.addEvent(meta, { type: 'permission_resolved', requestId: p.requestId, decision: 'deny', source: 'system', message: 'Запрос отменён' });
          if (!rt.pending.size && meta.state === 'waiting_permission') this.setState(meta, 'running');
        }
        return;
      }

      default:
        return;
    }
  }

  private resolvePermission(meta: SessionMeta, rt: Runtime, p: PendingPermission, d: PermissionDecision, source: Source) {
    rt.pending.delete(p.requestId);
    let response: Record<string, unknown>;
    if (d.decision === 'deny') {
      response = { behavior: 'deny', message: d.message || 'Пользователь отклонил', interrupt: false };
    } else {
      response = { behavior: 'allow', updatedInput: d.updatedInput ?? p.input };
      if (d.decision === 'allow_session' && p.suggestions?.length) response.updatedPermissions = p.suggestions;
    }
    try {
      rt.proc?.respondPermission(p.requestId, response);
    } catch (e) {
      console.warn('[sessions] cannot answer permission:', (e as Error).message);
    }
    this.addEvent(meta, {
      type: 'permission_resolved',
      requestId: p.requestId,
      decision: d.decision,
      source,
      ...(d.message ? { message: d.message } : {}),
    });
    // Accepting "always" for ExitPlanMode / setMode suggestions changes the mode.
    if (d.decision === 'allow_session') {
      for (const s of (p.suggestions ?? []) as any[]) {
        if (s?.type === 'setMode' && PERMISSION_MODES.includes(s.mode)) {
          meta.permissionMode = s.mode;
          this.addEvent(meta, { type: 'mode', mode: s.mode, source });
        }
      }
    }
    if (!rt.pending.size && meta.state === 'waiting_permission') this.setState(meta, 'running');
  }

  private setState(meta: SessionMeta, state: SessionState) {
    if (meta.state === state) return;
    meta.state = state;
    this.touch(meta);
    this.addEvent(meta, { type: 'state', state });
  }

  private touch(meta: SessionMeta) {
    meta.updatedAt = Date.now();
    this.store.saveMeta(meta);
    this.emit('session', meta);
  }

  private addEvent(meta: SessionMeta, body: SessionEventBody, replay = false): SessionEvent {
    meta.lastSeq += 1;
    meta.updatedAt = Date.now();
    const ev = { ...body, seq: meta.lastSeq, ts: meta.updatedAt, sessionId: meta.id } as SessionEvent;
    this.store.appendEvent(ev);
    this.store.saveMeta(meta);
    this.emit('event', ev, replay);
    return ev;
  }
}

function stringifyToolContent(c: unknown): string {
  if (typeof c === 'string') return c;
  if (Array.isArray(c)) {
    return c
      .map((b: any) => (b?.type === 'text' ? b.text : b?.type === 'image' ? '[изображение]' : JSON.stringify(b)))
      .join('\n');
  }
  return c == null ? '' : JSON.stringify(c);
}

function truncate(s: string, n: number): string {
  return s.length > n ? `${s.slice(0, n)}\n… (обрезано, всего ${s.length} символов)` : s;
}

export function sourceName(s: Source): string {
  return s === 'app' ? 'из приложения' : s === 'telegram' ? 'из Telegram' : s === 'cli' ? 'из терминала' : 'системой';
}
