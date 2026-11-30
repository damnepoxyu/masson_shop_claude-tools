import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { defaultConfig, type Config } from '../src/config.js';
import { Store } from '../src/store.js';
import { SessionManager } from '../src/sessionManager.js';
import { AuthManager } from '../src/auth.js';
import { TelegramBridge } from '../src/telegram/bridge.js';

delete process.env.NODE_TEST_CONTEXT;
const here = path.dirname(fileURLToPath(import.meta.url));
const FAKE = path.resolve(here, '../../test/fixtures/fake-claude.mjs');

const OWNER = 111;
const GROUP = -1001234567890;

/** Bridge with the Telegram API mocked: records every call instead of hitting the network. */
function setup() {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'cr-tg-'));
  const config: Config = { ...defaultConfig(), dataDir: path.join(tmp, 'data'), claudePath: FAKE, defaultCwd: tmp, allowedRoots: [tmp] };
  const store = new Store(config.dataDir);
  const sessions = new SessionManager(config, store);
  const tg = { botToken: '1:x', ownerId: OWNER, groupId: GROUP, verbose: true };
  const bridge = new TelegramBridge(tg, config, sessions, new AuthManager(FAKE), store);
  const calls: { method: string; payload: any }[] = [];
  let topic = 100;
  let msgId = 1;
  bridge.bot.api.config.use(async (_prev, method, payload: any) => {
    calls.push({ method, payload });
    let result: any = true;
    if (method === 'createForumTopic') result = { message_thread_id: ++topic, name: payload.name };
    if (method === 'sendMessage') result = { message_id: ++msgId, chat: { id: payload.chat_id }, date: 0 };
    return { ok: true, result } as any;
  });
  bridge.bot.botInfo = { id: 1, is_bot: true, first_name: 'b', username: 'testbot' } as any;
  return { sessions, bridge, calls };
}

const tick = (ms = 300) => new Promise((r) => setTimeout(r, ms));

function update(text: string, threadId?: number, from = OWNER): any {
  return {
    update_id: Math.floor(Math.random() * 1e9),
    message: {
      message_id: 5,
      date: 0,
      chat: { id: GROUP, type: 'supergroup', is_forum: true },
      from: { id: from, is_bot: false, first_name: 'A' },
      text,
      ...(threadId ? { message_thread_id: threadId, is_topic_message: true } : {}),
      ...(text.startsWith('/') ? { entities: [{ type: 'bot_command', offset: 0, length: text.split(' ')[0].length }] } : {}),
    },
  };
}

test('session from app gets a topic and its messages are mirrored', async () => {
  const { sessions, calls } = setup();
  const s = sessions.create({ title: 'Из приложения', source: 'app' });
  await sessions.sendMessage(s.id, 'привет из приложения', 'app');
  await tick(800);
  const topic = calls.find((c) => c.method === 'createForumTopic');
  assert.equal(topic?.payload.name, 'Из приложения');
  const texts = calls.filter((c) => c.method === 'sendMessage').map((c) => c.payload.text as string);
  assert.ok(texts.some((t) => t.includes('из приложения') && t.includes('привет из приложения')), 'user message echoed');
  assert.ok(texts.some((t) => t.includes('echo: привет из приложения')), 'assistant answer posted');
  assert.ok(texts.some((t) => t.includes('Готово')), 'result posted');
  // all posted into the session topic
  for (const c of calls.filter((c) => c.method === 'sendMessage')) assert.equal(c.payload.message_thread_id, sessions.get(s.id)!.telegramTopicId);
  sessions.shutdown();
});

test('message in a topic goes to the session; strangers are ignored', async () => {
  const { sessions, bridge, calls } = setup();
  const s = sessions.create({ title: 't', source: 'app' });
  await tick(200);
  const topicId = sessions.get(s.id)!.telegramTopicId!;
  assert.ok(topicId);

  await bridge.bot.handleUpdate(update('чужой', topicId, 999));
  await tick(200);
  assert.ok(!sessions.history(s.id).some((e) => e.type === 'user'), 'stranger ignored');

  await bridge.bot.handleUpdate(update('сделай WRITE', topicId));
  await tick(800);
  const user = sessions.history(s.id).find((e) => e.type === 'user');
  assert.equal(user?.type === 'user' && user.source, 'telegram');
  // own message is not echoed back to Telegram
  assert.ok(!calls.some((c) => c.method === 'sendMessage' && String(c.payload.text).includes('сделай WRITE') && String(c.payload.text).includes('👤')));
  // permission card with buttons
  const card = calls.find((c) => c.method === 'sendMessage' && c.payload.reply_markup?.inline_keyboard);
  assert.ok(card, 'permission card sent');
  const allow = card!.payload.reply_markup.inline_keyboard[0][0].callback_data;
  await bridge.bot.handleUpdate({
    update_id: 2,
    callback_query: { id: 'c', from: { id: OWNER, is_bot: false, first_name: 'A' }, chat_instance: 'x', data: allow, message: { message_id: 1, date: 0, chat: { id: GROUP, type: 'supergroup' } } },
  } as any);
  await tick(800);
  const hist = sessions.history(s.id);
  assert.ok(hist.some((e) => e.type === 'permission_resolved' && e.decision === 'allow' && e.source === 'telegram'));
  assert.ok(hist.some((e) => e.type === 'result'));
  assert.ok(calls.some((c) => c.method === 'editMessageText' && String(c.payload.text).includes('Разрешено')), 'card updated');
  sessions.shutdown();
});

test('/new in general chat creates a session with a topic', async () => {
  const { sessions, bridge } = setup();
  await bridge.bot.handleUpdate(update('/new Мой проект'));
  await tick(300);
  const s = sessions.list()[0];
  assert.equal(s.title, 'Мой проект');
  assert.ok(s.telegramTopicId);
  sessions.shutdown();
});
