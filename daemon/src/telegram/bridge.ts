import { Bot, InlineKeyboard, type Context } from 'grammy';
import { autoRetry } from '@grammyjs/auto-retry';
import path from 'node:path';
import type { TelegramConfig, Config } from '../config.js';
import type { SessionManager } from '../sessionManager.js';
import { sourceName } from '../sessionManager.js';
import type { AuthManager } from '../auth.js';
import type { Store } from '../store.js';
import { listCliSessions, readCliHistory } from '../cliSessions.js';
import {
  PERMISSION_MODES,
  PERMISSION_MODE_LABELS,
  type Attachments,
  type PermissionMode,
  type SessionEvent,
  type SessionMeta,
} from '../types.js';
import { describeToolInput, escapeHtml, formatDuration, markdownToHtml, patchToDiff, splitMarkdown, truncate } from './format.js';

const EDIT_TOOLS = new Set(['Edit', 'Write', 'MultiEdit', 'NotebookEdit']);

interface PermissionCard {
  sessionId: string;
  requestId: string;
  messageId: number | null;
  html: string;
  toolName: string;
  input: any;
  /** AskUserQuestion: collected answers so far. */
  answers: Record<string, string>;
}

/**
 * Telegram view of the sessions. Each session = one topic in a forum supergroup.
 * Everything that happens in a session (from the app, from Telegram, from Claude) is posted to its
 * topic, and messages written in the topic are sent to the session.
 */
export class TelegramBridge {
  readonly bot: Bot;
  private queues = new Map<string, Promise<unknown>>();
  private topicCreating = new Map<string, Promise<number | null>>();
  private cards = new Map<string, PermissionCard>();
  private cardSeq = 0;
  private toolUses = new Map<string, { name: string; input: any }>();
  private typing = new Map<string, NodeJS.Timeout>();
  private verbose: boolean;
  private botUsername = '';

  constructor(
    private tg: TelegramConfig,
    private config: Config,
    private sessions: SessionManager,
    private auth: AuthManager,
    private store: Store,
  ) {
    this.bot = new Bot(tg.botToken);
    this.bot.api.config.use(autoRetry({ maxRetryAttempts: 5, maxDelaySeconds: 60 }));
    this.verbose = store.readState('telegramVerbose', tg.verbose);
    this.setupHandlers();
    this.setupSync();
  }

  status() {
    return { enabled: true, verbose: this.verbose, groupId: this.tg.groupId, bot: this.botUsername };
  }

  setVerbose(v: boolean) {
    this.verbose = v;
    this.store.writeState('telegramVerbose', v);
  }

  async start() {
    const me = await this.bot.api.getMe();
    this.botUsername = me.username ?? "";
    await this.bot.api.setMyCommands([
      { command: 'new', description: 'Новая сессия: /new [папка] название' },
      { command: 'sessions', description: 'Список сессий' },
      { command: 'import', description: 'Подхватить сессию из claude CLI (/resume)' },
      { command: 'stop', description: 'Остановить Claude в этой сессии' },
      { command: 'mode', description: 'Режим разрешений' },
      { command: 'model', description: 'Модель' },
      { command: 'verbose', description: 'Показывать каждую команду и правку' },
      { command: 'diff', description: 'git diff рабочей папки' },
      { command: 'status', description: 'Состояние сессии' },
      { command: 'archive', description: 'Закрыть (архивировать) сессию' },
      { command: 'account', description: 'Аккаунт Claude: вход / выход' },
      { command: 'help', description: 'Помощь' },
    ]);
    this.bot.catch((err) => console.error('[telegram] handler error:', err.error));
    void this.bot.start({ drop_pending_updates: false, allowed_updates: ['message', 'callback_query'] });
    console.log(`[telegram] bot @${me.username} started`);
  }

  stop() {
    return this.bot.stop();
  }

  // ------------------------------------------------------------------ helpers

  private isOwner(ctx: Context): boolean {
    return ctx.from?.id === this.tg.ownerId;
  }

  private topicLink(topicId: number | null): string {
    if (!topicId) return '';
    const internal = String(this.tg.groupId).replace(/^-100/, '');
    return `https://t.me/c/${internal}/${topicId}`;
  }

  /** Runs tasks for one session strictly in order (keeps the topic readable). */
  private enqueue(sessionId: string, task: () => Promise<unknown>) {
    const prev = this.queues.get(sessionId) ?? Promise.resolve();
    const next = prev.then(task).catch((e) => console.error('[telegram] send failed:', e?.description ?? e?.message ?? e));
    this.queues.set(sessionId, next);
    void next.then(() => {
      if (this.queues.get(sessionId) === next) this.queues.delete(sessionId);
    });
  }

  private async ensureTopic(meta: SessionMeta): Promise<number | null> {
    if (meta.telegramTopicId) return meta.telegramTopicId;
    let p = this.topicCreating.get(meta.id);
    if (!p) {
      p = (async () => {
        const name = truncate(meta.title, 120);
        const topic = await this.bot.api.createForumTopic(this.tg.groupId, name);
        this.sessions.update(meta.id, { telegramTopicId: topic.message_thread_id });
        await this.bot.api.sendMessage(
          this.tg.groupId,
          `🆕 <b>${escapeHtml(meta.title)}</b>\n📁 <code>${escapeHtml(meta.cwd)}</code>\n⚙️ ${escapeHtml(PERMISSION_MODE_LABELS[meta.permissionMode])}${meta.model ? ` · ${escapeHtml(meta.model)}` : ''}\n\nПишите сюда — сообщения уйдут Claude. /help — команды.`,
          { message_thread_id: topic.message_thread_id, parse_mode: 'HTML', disable_notification: true },
        );
        return topic.message_thread_id;
      })().finally(() => this.topicCreating.delete(meta.id));
      this.topicCreating.set(meta.id, p);
    }
    return p;
  }

  /** Sends HTML to the session topic, re-creating the topic if it was deleted. Returns message id. */
  private async send(meta: SessionMeta, html: string, opts: { silent?: boolean; keyboard?: InlineKeyboard } = {}): Promise<number | null> {
    for (let attempt = 0; attempt < 2; attempt++) {
      const topicId = await this.ensureTopic(meta);
      if (!topicId) return null;
      try {
        const m = await this.bot.api.sendMessage(this.tg.groupId, html, {
          message_thread_id: topicId,
          parse_mode: 'HTML',
          disable_notification: opts.silent,
          reply_markup: opts.keyboard,
          link_preview_options: { is_disabled: true },
        });
        return m.message_id;
      } catch (e: any) {
        const d = String(e?.description ?? e?.message ?? '');
        if (/thread not found|TOPIC_DELETED|TOPIC_CLOSED/i.test(d) && attempt === 0) {
          if (/TOPIC_CLOSED/i.test(d)) {
            await this.bot.api.reopenForumTopic(this.tg.groupId, topicId).catch(() => {});
          } else {
            this.sessions.update(meta.id, { telegramTopicId: null });
          }
          continue;
        }
        if (/can't parse entities/i.test(d)) {
          // Fallback: plain text.
          const plain = html.replace(/<[^>]+>/g, '').replace(/&lt;/g, '<').replace(/&gt;/g, '>').replace(/&amp;/g, '&');
          const m = await this.bot.api.sendMessage(this.tg.groupId, truncate(plain, 4000), {
            message_thread_id: topicId,
            disable_notification: opts.silent,
            reply_markup: opts.keyboard,
          });
          return m.message_id;
        }
        throw e;
      }
    }
    return null;
  }

  private async sendMarkdown(meta: SessionMeta, md: string, opts: { silent?: boolean; prefix?: string } = {}) {
    const parts = splitMarkdown(md);
    for (let i = 0; i < parts.length; i++) {
      await this.send(meta, (i === 0 && opts.prefix ? opts.prefix : '') + markdownToHtml(parts[i]), { silent: opts.silent });
    }
  }

  private verboseFor(meta: SessionMeta): boolean {
    return meta.telegramVerbose ?? this.verbose;
  }

  // ------------------------------------------------------------------ sessions -> Telegram

  private setupSync() {
    this.sessions.on('session', (meta: SessionMeta) => {
      if (meta.archived || meta.telegramTopicId) return;
      this.enqueue(meta.id, () => this.ensureTopic(meta));
    });
    const lastTitles = new Map<string, { title: string; archived: boolean; topic: number | null }>();
    for (const s of this.sessions.list(true)) lastTitles.set(s.id, { title: s.title, archived: s.archived, topic: s.telegramTopicId });
    this.sessions.on('session', (meta: SessionMeta) => {
      const prev = lastTitles.get(meta.id);
      lastTitles.set(meta.id, { title: meta.title, archived: meta.archived, topic: meta.telegramTopicId });
      if (!prev || !meta.telegramTopicId) return;
      const topic = meta.telegramTopicId;
      if (prev.title !== meta.title) {
        this.enqueue(meta.id, () => this.bot.api.editForumTopic(this.tg.groupId, topic, { name: truncate(meta.title, 120) }));
      }
      if (prev.archived !== meta.archived) {
        this.enqueue(meta.id, () =>
          meta.archived ? this.bot.api.closeForumTopic(this.tg.groupId, topic) : this.bot.api.reopenForumTopic(this.tg.groupId, topic),
        );
      }
    });
    this.sessions.on('deleted', (id: string) => {
      const topic = lastTitles.get(id)?.topic;
      lastTitles.delete(id);
      this.stopTyping(id);
      if (topic) void this.bot.api.deleteForumTopic(this.tg.groupId, topic).catch(() => {});
    });
    this.sessions.on('event', (ev: SessionEvent, replay: boolean) => {
      if (replay) return;
      const meta = this.sessions.get(ev.sessionId);
      if (!meta) return;
      this.onEvent(meta, ev);
    });
  }

  private onEvent(meta: SessionMeta, ev: SessionEvent) {
    const verbose = this.verboseFor(meta);
    switch (ev.type) {
      case 'user':
        if (ev.source === 'telegram') return;
        this.enqueue(meta.id, () => {
          const extra = [ev.images ? `🖼 ${ev.images}` : '', ev.files?.length ? `📎 ${ev.files.join(', ')}` : ''].filter(Boolean).join(' ');
          return this.sendMarkdown(meta, ev.text + (extra ? `\n\n${extra}` : ''), {
            silent: true,
            prefix: `👤 <i>${escapeHtml(sourceName(ev.source))}:</i>\n`,
          });
        });
        return;

      case 'assistant_text':
        if (ev.parentToolUseId && !verbose) return;
        this.enqueue(meta.id, () => this.sendMarkdown(meta, ev.text, { silent: true, prefix: ev.parentToolUseId ? '🤖 <i>субагент:</i>\n' : '' }));
        return;

      case 'tool_use':
        this.toolUses.set(ev.toolUseId, { name: ev.name, input: ev.input });
        if (!verbose || EDIT_TOOLS.has(ev.name)) return; // edits are shown with their diff on tool_result
        if (ev.parentToolUseId) return;
        this.enqueue(meta.id, () => {
          const d = describeToolInput(ev.name, ev.input);
          return this.send(meta, `🔧 <b>${escapeHtml(ev.name)}</b>${d ? `\n<pre>${escapeHtml(truncate(d, 3000))}</pre>` : ''}`, { silent: true });
        });
        return;

      case 'tool_result': {
        const tu = this.toolUses.get(ev.toolUseId);
        this.toolUses.delete(ev.toolUseId);
        if (!verbose || !tu) return;
        if (EDIT_TOOLS.has(tu.name)) {
          const diff = patchToDiff(ev.patch) || (tu.name === 'Write' ? String(tu.input?.content ?? '') : '');
          const file = ev.filePath ?? tu.input?.file_path ?? '';
          this.enqueue(meta.id, () =>
            this.send(
              meta,
              `✏️ <b>${escapeHtml(tu.name)}</b> <code>${escapeHtml(file)}</code>${ev.isError ? ' ❌' : ''}` +
                (diff ? `\n<pre><code class="language-diff">${escapeHtml(truncate(diff, 3500))}</code></pre>` : ''),
              { silent: true },
            ),
          );
        } else if (ev.isError || tu.name === 'Bash') {
          if (!ev.content.trim()) return;
          this.enqueue(meta.id, () =>
            this.send(meta, `${ev.isError ? '⚠️' : '↳'} <pre>${escapeHtml(truncate(ev.content, 1500))}</pre>`, { silent: true }),
          );
        }
        return;
      }

      case 'permission_request':
        this.enqueue(meta.id, () => this.sendPermissionCard(meta, ev));
        return;

      case 'permission_resolved': {
        const entry = [...this.cards.entries()].find(([, c]) => c.requestId === ev.requestId);
        if (!entry) return;
        const [key, card] = entry;
        this.cards.delete(key);
        const label =
          ev.decision === 'deny' ? `❌ Отклонено${ev.message ? `: ${escapeHtml(ev.message)}` : ''}` : ev.decision === 'allow_session' ? '♾ Разрешено для сессии' : '✅ Разрешено';
        this.enqueue(meta.id, async () => {
          if (card.messageId)
            await this.bot.api
              .editMessageText(this.tg.groupId, card.messageId, `${card.html}\n\n${label} <i>(${escapeHtml(sourceName(ev.source))})</i>`, { parse_mode: 'HTML' })
              .catch(() => {});
        });
        return;
      }

      case 'result':
        this.stopTyping(meta.id);
        this.enqueue(meta.id, () =>
          this.send(
            meta,
            ev.isError
              ? `⚠️ <b>Завершено с ошибкой</b> (${escapeHtml(ev.subtype)})${ev.text ? `\n${escapeHtml(truncate(ev.text, 1500))}` : ''}`
              : `✅ <b>Готово</b>${ev.durationMs ? ` · ${formatDuration(ev.durationMs)}` : ''}${ev.numTurns ? ` · шагов: ${ev.numTurns}` : ''}`,
          ),
        );
        return;

      case 'state':
        if (ev.state === 'running') this.startTyping(meta);
        else if (ev.state !== 'starting') this.stopTyping(meta.id);
        return;

      case 'mode':
        this.enqueue(meta.id, () =>
          this.send(meta, `⚙️ Режим: <b>${escapeHtml(PERMISSION_MODE_LABELS[ev.mode])}</b> <i>(${escapeHtml(sourceName(ev.source))})</i>`, { silent: true }),
        );
        return;

      case 'model':
        this.enqueue(meta.id, () =>
          this.send(meta, `⚙️ Модель: <b>${escapeHtml(ev.model ?? 'по умолчанию')}</b> <i>(${escapeHtml(sourceName(ev.source))})</i>`, { silent: true }),
        );
        return;

      case 'info':
        this.enqueue(meta.id, () => this.send(meta, `ℹ️ ${escapeHtml(ev.text)}`, { silent: true }));
        return;

      case 'error':
        this.stopTyping(meta.id);
        this.enqueue(meta.id, () => this.send(meta, `❗️ ${escapeHtml(ev.text)}`));
        return;

      default:
        return;
    }
  }

  private startTyping(meta: SessionMeta) {
    if (this.typing.has(meta.id) || !meta.telegramTopicId) return;
    const tick = () => {
      const m = this.sessions.get(meta.id);
      if (!m?.telegramTopicId || (m.state !== 'running' && m.state !== 'starting')) return this.stopTyping(meta.id);
      void this.bot.api.sendChatAction(this.tg.groupId, 'typing', { message_thread_id: m.telegramTopicId }).catch(() => {});
    };
    tick();
    this.typing.set(meta.id, setInterval(tick, 4500));
  }

  private stopTyping(id: string) {
    const t = this.typing.get(id);
    if (t) clearInterval(t);
    this.typing.delete(id);
  }

  private async sendPermissionCard(meta: SessionMeta, ev: Extract<SessionEvent, { type: 'permission_request' }>) {
    this.stopTyping(meta.id);
    const key = (++this.cardSeq).toString(36);
    const input: any = ev.input ?? {};
    let html: string;
    const kb = new InlineKeyboard();

    if (ev.toolName === 'AskUserQuestion' && Array.isArray(input.questions)) {
      html = '❓ <b>Claude спрашивает</b>';
      input.questions.forEach((q: any, qi: number) => {
        html += `\n\n<b>${escapeHtml(q.header ? `${q.header}: ` : '')}${escapeHtml(q.question ?? '')}</b>`;
        (q.options ?? []).forEach((o: any, oi: number) => {
          html += `\n${oi + 1}. ${escapeHtml(o.label)}${o.description ? ` — <i>${escapeHtml(o.description)}</i>` : ''}`;
          kb.text(`${input.questions.length > 1 ? `${qi + 1}.` : ''}${oi + 1}. ${truncate(o.label, 30)}`, `q:${key}:${qi}:${oi}`).row();
        });
      });
      html += '\n\n<i>Или ответьте текстом в этот топик.</i>';
      kb.text('❌ Пропустить', `p:${key}:d`);
    } else if (ev.toolName === 'ExitPlanMode') {
      html = `📋 <b>План готов</b>\n\n${markdownToHtml(truncate(String(input.plan ?? ''), 3300))}`;
      kb.text('✅ Выполнять (спрашивать)', `p:${key}:a`).row();
      kb.text('⚡️ Выполнять с авто-правками', `p:${key}:s`).row();
      kb.text('✏️ Доработать план', `p:${key}:d`);
    } else {
      const d = describeToolInput(ev.toolName, input);
      html = `🔐 <b>Разрешить ${escapeHtml(ev.toolName)}?</b>${ev.description ? `\n${escapeHtml(truncate(ev.description, 300))}` : ''}`;
      if (EDIT_TOOLS.has(ev.toolName)) {
        const diff =
          ev.toolName === 'Edit'
            ? `--- ${input.old_string ?? ''}\n+++ ${input.new_string ?? ''}`
            : ev.toolName === 'Write'
              ? String(input.content ?? '')
              : JSON.stringify(input.edits ?? input, null, 1);
        html += `\n<code>${escapeHtml(input.file_path ?? '')}</code>\n<pre>${escapeHtml(truncate(diff, 2500))}</pre>`;
      } else if (d) {
        html += `\n<pre>${escapeHtml(truncate(d, 2500))}</pre>`;
      }
      kb.text('✅ Разрешить', `p:${key}:a`).text('❌ Отклонить', `p:${key}:d`).row();
      if (ev.suggestions?.length) kb.text('♾ Разрешать всегда в этой сессии', `p:${key}:s`);
    }

    const card: PermissionCard = {
      sessionId: meta.id,
      requestId: ev.requestId,
      messageId: null,
      html,
      toolName: ev.toolName,
      input,
      answers: {},
    };
    this.cards.set(key, card);
    card.messageId = await this.send(meta, html, { keyboard: kb });
  }

  // ------------------------------------------------------------------ Telegram -> sessions

  private setupHandlers() {
    const bot = this.bot;

    // Whitelist: only the owner, only in the configured group or a private chat with the owner.
    bot.use(async (ctx, next) => {
      if (!this.isOwner(ctx)) return;
      const chatId = ctx.chat?.id;
      if (chatId !== this.tg.groupId && ctx.chat?.type !== 'private') return;
      await next();
    });

    bot.on('callback_query:data', async (ctx) => {
      const data = ctx.callbackQuery.data;
      try {
        await this.onCallback(ctx, data);
      } catch (e) {
        await ctx.answerCallbackQuery({ text: truncate((e as Error).message, 190), show_alert: true }).catch(() => {});
        return;
      }
      await ctx.answerCallbackQuery().catch(() => {});
    });

    bot.on('message', async (ctx) => {
      const msg = ctx.message;
      const threadId = msg.is_topic_message ? msg.message_thread_id : undefined;
      const meta = threadId ? this.sessions.findByTopic(threadId) : undefined;
      let text = msg.text ?? msg.caption ?? '';
      if (msg.forum_topic_created || msg.forum_topic_edited || msg.forum_topic_closed || msg.forum_topic_reopened) return;

      if (text.startsWith('/')) {
        const m = text.match(/^\/(\w+)(?:@(\w+))?(?:\s+([\s\S]*))?$/);
        if (m && (!m[2] || m[2].toLowerCase() === this.botUsername.toLowerCase())) {
          const handled = await this.onCommand(ctx, m[1].toLowerCase(), (m[3] ?? '').trim(), meta);
          if (handled) return;
          text = `/${m[1]}${m[3] ? ` ${m[3]}` : ''}`; // unknown command -> pass to Claude (e.g. /compact)
        }
      }

      if (!meta) {
        if (!text.trim()) return;
        // A message outside a session topic starts a new session.
        const s = this.sessions.create({ title: truncate(text.replace(/\s+/g, ' '), 60), source: 'telegram' });
        await this.ensureTopic(s);
        await this.sendToSession(ctx, s, text);
        await ctx.reply(`Создал сессию «${escapeHtml(s.title)}» → <a href="${this.topicLink(this.sessions.get(s.id)?.telegramTopicId ?? null)}">открыть топик</a>`, {
          parse_mode: 'HTML',
          ...(threadId ? { message_thread_id: threadId } : {}),
        });
        return;
      }

      // An open AskUserQuestion can be answered with plain text.
      const card = [...this.cards.entries()].find(([, c]) => c.sessionId === meta.id && c.toolName === 'AskUserQuestion');
      if (card && text.trim() && !msg.photo && !msg.document) {
        const [, c] = card;
        const answers: Record<string, string> = { ...c.answers };
        for (const q of c.input.questions ?? []) if (!(q.question in answers)) answers[q.question] = text.trim();
        this.sessions.respondPermission(meta.id, c.requestId, { decision: 'allow', updatedInput: { ...c.input, answers } }, 'telegram');
        return;
      }

      await this.sendToSession(ctx, meta, text);
    });
  }

  private async sendToSession(ctx: Context, meta: SessionMeta, text: string) {
    const msg = ctx.message!;
    const attachments: Attachments = {};
    try {
      if (msg.photo?.length) {
        const best = msg.photo[msg.photo.length - 1];
        attachments.images = [{ mediaType: 'image/jpeg', data: await this.download(best.file_id) }];
      }
      if (msg.document) {
        const doc = msg.document;
        const data = await this.download(doc.file_id);
        if (doc.mime_type?.startsWith('image/') && /^image\/(png|jpeg|gif|webp)$/.test(doc.mime_type)) {
          attachments.images = [{ mediaType: doc.mime_type, data, name: doc.file_name }];
        } else {
          attachments.files = [{ name: doc.file_name ?? 'file', data }];
        }
      }
      await this.sessions.sendMessage(meta.id, text, 'telegram', attachments);
    } catch (e) {
      await this.send(meta, `❗️ ${escapeHtml((e as Error).message)}`);
    }
  }

  private async download(fileId: string): Promise<string> {
    const f = await this.bot.api.getFile(fileId);
    if (!f.file_path) throw new Error('Telegram не отдал файл (больше 20 МБ?)');
    const res = await fetch(`https://api.telegram.org/file/bot${this.tg.botToken}/${f.file_path}`);
    if (!res.ok) throw new Error(`Не удалось скачать файл: ${res.status}`);
    return Buffer.from(await res.arrayBuffer()).toString('base64');
  }

  private replyHtml(ctx: Context, html: string, kb?: InlineKeyboard) {
    const threadId = ctx.message?.is_topic_message ? ctx.message.message_thread_id : undefined;
    return ctx.reply(html, {
      parse_mode: 'HTML',
      reply_markup: kb,
      link_preview_options: { is_disabled: true },
      ...(threadId ? { message_thread_id: threadId } : {}),
    });
  }

  /** Returns true if the command was handled by the bot (otherwise it is passed to Claude). */
  private async onCommand(ctx: Context, cmd: string, arg: string, meta: SessionMeta | undefined): Promise<boolean> {
    const needSession = async () => {
      if (!meta) await this.replyHtml(ctx, 'Эта команда работает внутри топика сессии.');
      return meta;
    };
    switch (cmd) {
      case 'start':
      case 'help':
        await this.replyHtml(ctx, HELP);
        return true;

      case 'new': {
        let cwd: string | undefined;
        let title = arg;
        const m = arg.match(/^([~/]\S*)\s*(.*)$/);
        if (m) {
          cwd = m[1].startsWith('~') ? path.join(process.env.HOME ?? '', m[1].slice(1)) : m[1];
          title = m[2];
        }
        try {
          const s = this.sessions.create({ title, cwd, source: 'telegram' });
          await this.ensureTopic(s);
          await this.replyHtml(ctx, `Создал «${escapeHtml(s.title)}» → <a href="${this.topicLink(this.sessions.get(s.id)?.telegramTopicId ?? null)}">открыть топик</a>`);
        } catch (e) {
          await this.replyHtml(ctx, `❗️ ${escapeHtml((e as Error).message)}`);
        }
        return true;
      }

      case 'sessions': {
        const list = this.sessions.list(arg === 'all').slice(0, 30);
        if (!list.length) {
          await this.replyHtml(ctx, 'Сессий пока нет. /new — создать.');
          return true;
        }
        const lines = list.map((s) => {
          const icon = s.state === 'running' ? '🟢' : s.state === 'waiting_permission' ? '🟡' : s.state === 'error' ? '🔴' : s.archived ? '📦' : '⚪️';
          const link = this.topicLink(s.telegramTopicId);
          const name = escapeHtml(truncate(s.title, 50));
          return `${icon} ${link ? `<a href="${link}">${name}</a>` : name}\n   <code>${escapeHtml(s.cwd)}</code>`;
        });
        await this.replyHtml(ctx, `<b>Сессии</b> (/sessions all — с архивом)\n\n${lines.join('\n')}`);
        return true;
      }

      case 'import': {
        const known = new Set(this.sessions.list(true).map((s) => s.claudeSessionId));
        const list = listCliSessions(15).filter((s) => !known.has(s.claudeSessionId));
        if (!list.length) {
          await this.replyHtml(ctx, 'Новых сессий claude CLI на сервере не найдено.');
          return true;
        }
        const kb = new InlineKeyboard();
        for (const s of list.slice(0, 10)) kb.text(truncate(`${s.title}`, 40), `i:${s.claudeSessionId}`).row();
        await this.replyHtml(
          ctx,
          `<b>Сессии claude CLI</b> (как /resume):\n\n${list
            .slice(0, 10)
            .map((s) => `• ${escapeHtml(s.title)}\n   <code>${escapeHtml(s.cwd ?? '')}</code> · ${new Date(s.updatedAt).toLocaleString('ru-RU')}`)
            .join('\n')}`,
          kb,
        );
        return true;
      }

      case 'stop': {
        const s = await needSession();
        if (s) await this.sessions.interrupt(s.id, 'telegram');
        return true;
      }

      case 'mode': {
        const s = await needSession();
        if (!s) return true;
        if (arg && PERMISSION_MODES.includes(arg as PermissionMode)) {
          await this.sessions.setMode(s.id, arg as PermissionMode, 'telegram');
          return true;
        }
        const kb = new InlineKeyboard();
        for (const m of PERMISSION_MODES) kb.text(`${m === s.permissionMode ? '● ' : ''}${PERMISSION_MODE_LABELS[m]}`, `m:${s.id.slice(0, 8)}:${m}`).row();
        await this.replyHtml(ctx, `Текущий режим: <b>${escapeHtml(PERMISSION_MODE_LABELS[s.permissionMode])}</b>`, kb);
        return true;
      }

      case 'model': {
        const s = await needSession();
        if (!s) return true;
        if (arg) {
          await this.sessions.setModel(s.id, arg === 'default' ? null : arg, 'telegram');
          return true;
        }
        const models = (this.sessions.capabilities()?.models ?? []) as any[];
        const kb = new InlineKeyboard();
        for (const m of models.slice(0, 10)) kb.text(`${m.value === (s.model ?? 'default') ? '● ' : ''}${m.displayName ?? m.value}`, `M:${s.id.slice(0, 8)}:${m.value}`).row();
        await this.replyHtml(
          ctx,
          `Модель: <b>${escapeHtml(s.model ?? 'по умолчанию')}</b>${models.length ? '' : '\nСписок моделей появится после первого запуска Claude. Можно указать вручную: /model opus'}`,
          models.length ? kb : undefined,
        );
        return true;
      }

      case 'verbose': {
        const on = arg ? /^(on|1|да|вкл)/i.test(arg) : undefined;
        if (meta) {
          const v = on ?? !this.verboseFor(meta);
          this.sessions.update(meta.id, { telegramVerbose: v });
          await this.replyHtml(ctx, v ? '🔎 В этом топике будут видны все команды и правки.' : '🔕 В этом топике только сообщения и итог.');
        } else {
          const v = on ?? !this.verbose;
          this.setVerbose(v);
          await this.replyHtml(ctx, `По умолчанию для всех сессий: ${v ? 'показывать все команды и правки' : 'только сообщения и итог'}.`);
        }
        return true;
      }

      case 'diff': {
        const s = await needSession();
        if (!s) return true;
        const { execFile } = await import('node:child_process');
        const diff = await new Promise<string>((resolve) =>
          execFile('git', ['diff', 'HEAD', '--stat', '--patch'], { cwd: s.cwd, maxBuffer: 10 * 1024 * 1024 }, (err, out) =>
            resolve(err ? `Не git-репозиторий или ошибка: ${err.message}` : out || 'Изменений нет'),
          ),
        );
        for (const part of splitMarkdown('```diff\n' + diff + '\n```')) await this.replyHtml(ctx, markdownToHtml(part));
        return true;
      }

      case 'status': {
        const s = await needSession();
        if (!s) return true;
        await this.replyHtml(
          ctx,
          `<b>${escapeHtml(s.title)}</b>\nСостояние: ${s.state}\n📁 <code>${escapeHtml(s.cwd)}</code>\nРежим: ${escapeHtml(PERMISSION_MODE_LABELS[s.permissionMode])}\nМодель: ${escapeHtml(s.model ?? 'по умолчанию')}\nПодробный вывод: ${this.verboseFor(s) ? 'да' : 'нет'}`,
        );
        return true;
      }

      case 'title': {
        const s = await needSession();
        if (s && arg) this.sessions.update(s.id, { title: arg.slice(0, 120) });
        return true;
      }

      case 'archive': {
        const s = await needSession();
        if (s) this.sessions.update(s.id, { archived: true });
        return true;
      }

      case 'account':
      case 'login':
      case 'logout':
      case 'code':
        await this.onAccount(ctx, cmd, arg);
        return true;

      default:
        return false;
    }
  }

  private async onAccount(ctx: Context, cmd: string, arg: string) {
    if (cmd === 'code') {
      try {
        this.auth.submitCode(arg);
        const st = await waitFor(this.auth, 60000);
        await this.replyHtml(ctx, st);
      } catch (e) {
        await this.replyHtml(ctx, `❗️ ${escapeHtml((e as Error).message)}`);
      }
      return;
    }
    if (cmd === 'login') {
      try {
        const url = await this.auth.startLogin();
        await this.replyHtml(
          ctx,
          `1. Откройте ссылку и войдите в свой аккаунт Claude:\n${escapeHtml(url)}\n\n2. Скопируйте код, который покажет сайт, и отправьте сюда:\n<code>/code ВАШ_КОД</code>`,
        );
      } catch (e) {
        await this.replyHtml(ctx, `❗️ ${escapeHtml((e as Error).message)}`);
      }
      return;
    }
    if (cmd === 'logout') {
      this.sessions.shutdown();
      const r = await this.auth.logout();
      await this.replyHtml(ctx, r.ok ? '👋 Вы вышли из аккаунта Claude на сервере.' : `❗️ ${escapeHtml(r.message)}`);
      return;
    }
    const st = await this.auth.status();
    const kb = new InlineKeyboard();
    if (st.loggedIn) kb.text('Выйти из аккаунта', 'a:logout');
    else kb.text('Войти', 'a:login');
    await this.replyHtml(
      ctx,
      st.loggedIn
        ? `✅ Claude на сервере: вход выполнен${st.email ? ` (${escapeHtml(st.email)})` : ''}${st.subscriptionType ? `, ${escapeHtml(st.subscriptionType)}` : ''}`
        : '⚠️ Claude на сервере: вход не выполнен.',
      kb,
    );
  }

  private async onCallback(ctx: Context, data: string) {
    const [kind, a, b, c] = data.split(':');
    if (kind === 'p') {
      const card = this.cards.get(a);
      if (!card) throw new Error('Запрос уже обработан');
      const decision = b === 'a' ? 'allow' : b === 's' ? 'allow_session' : 'deny';
      const ok = this.sessions.respondPermission(card.sessionId, card.requestId, { decision }, 'telegram');
      if (!ok) throw new Error('Запрос уже обработан');
      return;
    }
    if (kind === 'q') {
      const card = this.cards.get(a);
      if (!card) throw new Error('Вопрос уже закрыт');
      const q = card.input.questions?.[Number(b)];
      const o = q?.options?.[Number(c)];
      if (!q || !o) return;
      card.answers[q.question] = o.label;
      if (Object.keys(card.answers).length >= (card.input.questions?.length ?? 1)) {
        this.sessions.respondPermission(card.sessionId, card.requestId, { decision: 'allow', updatedInput: { ...card.input, answers: card.answers } }, 'telegram');
      } else {
        await ctx.answerCallbackQuery({ text: `Ответ: ${o.label}` });
      }
      return;
    }
    if (kind === 'm' || kind === 'M') {
      const s = this.sessions.list(true).find((x) => x.id.startsWith(a));
      if (!s) throw new Error('Сессия не найдена');
      const value = data.split(':').slice(2).join(':');
      if (kind === 'm') await this.sessions.setMode(s.id, value as PermissionMode, 'telegram');
      else await this.sessions.setModel(s.id, value === 'default' ? null : value, 'telegram');
      await ctx.editMessageReplyMarkup({ reply_markup: undefined }).catch(() => {});
      return;
    }
    if (kind === 'i') {
      const id = data.slice(2);
      const info = listCliSessions(500).find((s) => s.claudeSessionId === id);
      if (!info) throw new Error('Сессия не найдена');
      const meta = this.sessions.importCli(info, readCliHistory(info.file), 'telegram');
      await this.ensureTopic(meta);
      const last = this.sessions
        .history(meta.id)
        .filter((e) => e.type === 'assistant_text' || e.type === 'user')
        .slice(-4);
      for (const e of last) {
        if (e.type === 'user') await this.sendMarkdown(meta, e.text, { silent: true, prefix: '👤 <i>(из истории)</i>\n' });
        if (e.type === 'assistant_text') await this.sendMarkdown(meta, e.text, { silent: true });
      }
      await ctx.reply(`Подхватил «${meta.title}». Продолжайте в топике.`);
      return;
    }
    if (kind === 'a') {
      if (a === 'login') return this.onAccount(ctx, 'login', '');
      if (a === 'logout') return this.onAccount(ctx, 'logout', '');
    }
  }
}

function waitFor(auth: AuthManager, ms: number): Promise<string> {
  return new Promise((resolve) => {
    const t = setTimeout(() => {
      auth.off('login', on);
      resolve('⏳ Проверка кода затянулась, посмотрите /account');
    }, ms);
    const on = (s: any) => {
      if (s.state === 'done') {
        clearTimeout(t);
        auth.off('login', on);
        resolve(s.ok ? '✅ Вход выполнен' : `❗️ ${s.message}`);
      }
    };
    auth.on('login', on);
  });
}

const HELP = `<b>Claude Code через Telegram</b>

Каждая сессия — отдельный топик в этой группе. Всё, что вы делаете в приложении, видно здесь, и наоборот.

<b>В общем чате:</b>
/new [папка] название — новая сессия (папка: например <code>~/projects/site</code>)
просто текст — создать сессию и сразу отправить задачу
/sessions — список сессий
/import — подхватить сессию, начатую в терминале (как /resume)
/verbose on|off — по умолчанию показывать каждую команду и правку
/account — аккаунт Claude (вход/выход)

<b>Внутри топика сессии:</b>
текст, фото, файл — отправить Claude
/stop — прервать
/mode — режим разрешений
/model — модель
/verbose — показывать все команды и правки в этом топике
/diff — git diff рабочей папки
/status — состояние
/title новое название
/archive — закрыть сессию
Любая другая /команда (например /compact) уходит в Claude.`;
