import { test } from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { WebSocket } from 'ws';
import { defaultConfig, type Config } from '../src/config.js';
import { Store } from '../src/store.js';
import { SessionManager } from '../src/sessionManager.js';
import { AuthManager } from '../src/auth.js';
import { FileBrowser } from '../src/files.js';
import { startServer } from '../src/server.js';
import type { SessionEvent } from '../src/types.js';

// Child node processes (the fake CLI) must not think they are test runners.
delete process.env.NODE_TEST_CONTEXT;

const here = path.dirname(fileURLToPath(import.meta.url));
const FAKE = path.resolve(here, '../../test/fixtures/fake-claude.mjs');

function setup(): { config: Config; store: Store; sessions: SessionManager; tmp: string } {
  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'cr-test-'));
  const config: Config = {
    ...defaultConfig(),
    dataDir: path.join(tmp, 'data'),
    claudePath: FAKE,
    defaultCwd: tmp,
    allowedRoots: [tmp],
    port: 0,
  };
  const store = new Store(config.dataDir);
  const sessions = new SessionManager(config, store);
  return { config, store, sessions, tmp };
}

function waitEvent(sessions: SessionManager, pred: (e: SessionEvent) => boolean, ms = 5000): Promise<SessionEvent> {
  return new Promise((resolve, reject) => {
    const t = setTimeout(() => {
      sessions.off('event', on);
      reject(new Error('timeout waiting for event'));
    }, ms);
    const on = (e: SessionEvent) => {
      if (pred(e)) {
        clearTimeout(t);
        sessions.off('event', on);
        resolve(e);
      }
    };
    sessions.on('event', on);
  });
}

test('message round trip, history and resume', async () => {
  const { sessions, store, config } = setup();
  const s = sessions.create({ title: 'Тест', source: 'app' });
  const done = waitEvent(sessions, (e) => e.type === 'result');
  await sessions.sendMessage(s.id, 'привет', 'app');
  await done;
  const hist = sessions.history(s.id);
  assert.ok(hist.some((e) => e.type === 'user' && e.text === 'привет' && e.source === 'app'));
  assert.ok(hist.some((e) => e.type === 'assistant_text' && e.text === 'echo: привет'));
  assert.equal(sessions.get(s.id)!.state, 'idle');
  const claudeId = sessions.get(s.id)!.claudeSessionId;
  assert.ok(claudeId, 'claude session id saved after first result');

  // Daemon restart: a new manager reads the session from disk and resumes it.
  sessions.shutdown();
  const again = new SessionManager(config, store);
  const done2 = waitEvent(again, (e) => e.type === 'init');
  const result2 = waitEvent(again, (e) => e.type === 'result');
  await again.sendMessage(s.id, 'ещё', 'telegram');
  const init = await done2;
  assert.equal(init.type === 'init' && init.claudeSessionId, claudeId);
  await result2;
  again.shutdown();
});

test('permission request answered from one client is resolved for all', async () => {
  const { sessions } = setup();
  const s = sessions.create({ source: 'app' });
  const req = waitEvent(sessions, (e) => e.type === 'permission_request');
  await sessions.sendMessage(s.id, 'please WRITE', 'telegram');
  const ev = await req;
  assert.equal(sessions.get(s.id)!.state, 'waiting_permission');
  if (ev.type !== 'permission_request') throw new Error();
  const resolved = waitEvent(sessions, (e) => e.type === 'permission_resolved');
  const toolResult = waitEvent(sessions, (e) => e.type === 'tool_result');
  const result = waitEvent(sessions, (e) => e.type === 'result');
  assert.equal(sessions.respondPermission(s.id, ev.requestId, { decision: 'allow' }, 'telegram'), true);
  // second answer (e.g. from the app a moment later) is ignored
  assert.equal(sessions.respondPermission(s.id, ev.requestId, { decision: 'deny' }, 'app'), false);
  const r = await resolved;
  assert.equal(r.type === 'permission_resolved' && r.source, 'telegram');
  const tr = await toolResult;
  assert.equal(tr.type === 'tool_result' && tr.isError, false);
  await result;
  sessions.shutdown();
});

test('allow for session switches mode; setMode while running', async () => {
  const { sessions } = setup();
  const s = sessions.create({ source: 'app' });
  const req = waitEvent(sessions, (e) => e.type === 'permission_request');
  await sessions.sendMessage(s.id, 'WRITE', 'app');
  const ev = await req;
  if (ev.type !== 'permission_request') throw new Error();
  const result = waitEvent(sessions, (e) => e.type === 'result');
  sessions.respondPermission(s.id, ev.requestId, { decision: 'allow_session' }, 'app');
  assert.equal(sessions.get(s.id)!.permissionMode, 'acceptEdits');
  await result;
  await sessions.setMode(s.id, 'plan', 'telegram');
  assert.equal(sessions.get(s.id)!.permissionMode, 'plan');
  sessions.shutdown();
});

test('cwd outside allowed roots is rejected', () => {
  const { sessions } = setup();
  assert.throws(() => sessions.create({ cwd: '/etc', source: 'app' }), /разрешённых/);
});

test('websocket: auth, create, send, events pushed to every client', async () => {
  const { config, sessions } = setup();
  const auth = new AuthManager(config.claudePath);
  const server = await startServer({ config, sessions, auth, files: new FileBrowser(config.allowedRoots) });
  const port = (server.address() as any).port;

  const bad = new WebSocket(`ws://127.0.0.1:${port}/ws?token=wrong`);
  await new Promise<void>((resolve) => bad.on('error', () => resolve()));

  const open = (): Promise<WebSocket> =>
    new Promise((resolve, reject) => {
      const ws = new WebSocket(`ws://127.0.0.1:${port}/ws?token=${config.authToken}`);
      ws.on('open', () => resolve(ws));
      ws.on('error', reject);
    });
  const a = await open();
  const b = await open();
  let n = 0;
  const call = (ws: WebSocket, method: string, params: unknown = {}) =>
    new Promise<any>((resolve, reject) => {
      const id = ++n;
      const on = (d: Buffer) => {
        const m = JSON.parse(d.toString());
        if (m.id !== id) return;
        ws.off('message', on);
        m.error ? reject(new Error(m.error)) : resolve(m.result);
      };
      ws.on('message', on);
      ws.send(JSON.stringify({ id, method, params }));
    });

  const hello = await call(a, 'hello');
  assert.equal(hello.protocol, 1);
  assert.equal(hello.auth.loggedIn, true);
  const pushedToB = new Promise<any>((resolve) => {
    b.on('message', (d) => {
      const m = JSON.parse(d.toString());
      if (m.type === 'event' && m.event.type === 'assistant_text') resolve(m.event);
    });
  });
  const s = await call(a, 'sessions.create', { title: 'ws' });
  await call(a, 'sessions.send', { id: s.id, text: 'hi' });
  const ev = await pushedToB;
  assert.equal(ev.text, 'echo: hi');
  const list = await call(b, 'fs.list', { path: config.defaultCwd });
  assert.ok(Array.isArray(list.entries));
  await assert.rejects(call(b, 'fs.list', { path: '/etc' }));
  a.close();
  b.close();
  server.close();
  sessions.shutdown();
});
