import http from 'node:http';
import crypto from 'node:crypto';
import { WebSocketServer, WebSocket } from 'ws';
import type { Config } from './config.js';
import type { SessionManager } from './sessionManager.js';
import type { AuthManager } from './auth.js';
import type { FileBrowser } from './files.js';
import { listCliSessions, readCliHistory } from './cliSessions.js';
import { PERMISSION_MODES, PERMISSION_MODE_LABELS, type PermissionMode } from './types.js';

export const PROTOCOL_VERSION = 1;

type Handler = (params: any) => unknown | Promise<unknown>;

export interface ServerDeps {
  config: Config;
  sessions: SessionManager;
  auth: AuthManager;
  files: FileBrowser;
  /** Extra info / settings provided by the Telegram bridge. */
  telegram?: { status(): unknown; setVerbose(v: boolean): void };
}

function tokenOk(given: string | null, expected: string): boolean {
  if (!given) return false;
  const a = Buffer.from(given);
  const b = Buffer.from(expected);
  return a.length === b.length && crypto.timingSafeEqual(a, b);
}

/**
 * WebSocket API used by the desktop app. JSON messages:
 *   client -> server: { id, method, params }
 *   server -> client: { id, result } | { id, error }  and pushes { type: 'event' | 'delta' | 'session' | ... }
 * See docs/PROTOCOL.md.
 */
export function startServer(deps: ServerDeps): Promise<http.Server> {
  const { config, sessions, auth, files } = deps;

  const httpServer = http.createServer((req, res) => {
    if (req.url === '/health') {
      res.writeHead(200, { 'content-type': 'application/json' });
      res.end(JSON.stringify({ ok: true, protocol: PROTOCOL_VERSION }));
      return;
    }
    res.writeHead(404);
    res.end();
  });

  const wss = new WebSocketServer({ noServer: true, maxPayload: 50 * 1024 * 1024 });
  httpServer.on('upgrade', (req, socket, head) => {
    const url = new URL(req.url ?? '/', 'http://x');
    const bearer = req.headers.authorization?.replace(/^Bearer\s+/i, '') ?? null;
    const token = url.searchParams.get('token') ?? bearer;
    if (url.pathname !== '/ws' || !tokenOk(token, config.authToken)) {
      socket.write('HTTP/1.1 401 Unauthorized\r\n\r\n');
      socket.destroy();
      return;
    }
    wss.handleUpgrade(req, socket, head, (ws) => wss.emit('connection', ws, req));
  });

  const broadcast = (msg: unknown) => {
    const data = JSON.stringify(msg);
    for (const c of wss.clients) if (c.readyState === WebSocket.OPEN) c.send(data);
  };
  sessions.on('event', (event) => broadcast({ type: 'event', event }));
  sessions.on('delta', (delta) => broadcast({ type: 'delta', delta }));
  sessions.on('session', (session) => broadcast({ type: 'session', session }));
  sessions.on('deleted', (id) => broadcast({ type: 'deleted', id }));
  sessions.on('capabilities', (capabilities) => broadcast({ type: 'capabilities', capabilities }));
  auth.on('login', (state) => broadcast({ type: 'login', state }));

  const handlers: Record<string, Handler> = {
    hello: async () => ({
      protocol: PROTOCOL_VERSION,
      sessions: sessions.list(true),
      capabilities: sessions.capabilities(),
      modes: PERMISSION_MODES.map((m) => ({ value: m, label: PERMISSION_MODE_LABELS[m] })),
      defaultCwd: config.defaultCwd,
      allowedRoots: config.allowedRoots,
      defaultPermissionMode: config.defaultPermissionMode,
      auth: await auth.status(),
      login: auth.login,
      telegram: deps.telegram?.status() ?? null,
    }),

    'sessions.list': (p) => sessions.list(!!p?.includeArchived),
    'sessions.get': (p) => ({ session: sessions.require(p.id), pending: sessions.pendingPermissions(p.id) }),
    'sessions.create': (p) =>
      sessions.create({
        title: p?.title,
        cwd: p?.cwd,
        permissionMode: p?.permissionMode as PermissionMode | undefined,
        model: p?.model ?? null,
        effort: p?.effort ?? null,
        source: 'app',
      }),
    'sessions.history': (p) => sessions.history(p.id, p.afterSeq ?? 0, p.limit),
    'sessions.send': async (p) => {
      await sessions.sendMessage(p.id, String(p.text ?? ''), 'app', p.attachments ?? {});
      return true;
    },
    'sessions.interrupt': async (p) => (await sessions.interrupt(p.id, 'app'), true),
    'sessions.setMode': async (p) => (await sessions.setMode(p.id, p.mode, 'app'), true),
    'sessions.setModel': async (p) => (await sessions.setModel(p.id, p.model ?? null, 'app'), true),
    'sessions.setEffort': (p) => (sessions.setEffort(p.id, p.effort ?? null), true),
    'sessions.permission': (p) =>
      sessions.respondPermission(p.id, p.requestId, { decision: p.decision, updatedInput: p.updatedInput, message: p.message }, 'app'),
    'sessions.rename': (p) => sessions.update(p.id, { title: String(p.title).slice(0, 120) }),
    'sessions.archive': (p) => sessions.update(p.id, { archived: p.archived !== false }),
    'sessions.setTelegramVerbose': (p) => sessions.update(p.id, { telegramVerbose: p.verbose ?? null }),
    'sessions.delete': (p) => (sessions.delete(p.id), true),

    'cli.list': (p) => listCliSessions(p?.limit ?? 50).map(({ file: _f, ...rest }) => rest),
    'cli.import': (p) => {
      const info = listCliSessions(500).find((s) => s.claudeSessionId === p.claudeSessionId);
      if (!info) throw new Error('Сессия CLI не найдена');
      return sessions.importCli(info, readCliHistory(info.file), 'app');
    },

    'fs.list': (p) => files.listDir(p.path ?? config.defaultCwd, !!p.showHidden),
    'fs.read': (p) => files.readFile(p.path, p.maxBytes),
    'fs.mkdir': (p) => files.mkdir(p.path),
    'git.diff': (p) => files.gitDiff(p.path ?? sessions.require(p.id).cwd),

    'auth.status': () => auth.status(),
    'auth.login': async () => ({ url: await auth.startLogin() }),
    'auth.code': (p) => (auth.submitCode(String(p.code)), true),
    'auth.cancel': () => (auth.cancelLogin(), true),
    'auth.logout': async () => {
      sessions.shutdown();
      return auth.logout();
    },

    'capabilities.refresh': () => sessions.refreshCapabilities(),
    'telegram.setVerbose': (p) => {
      if (!deps.telegram) throw new Error('Telegram не настроен');
      deps.telegram.setVerbose(!!p.verbose);
      return deps.telegram.status();
    },
  };

  wss.on('connection', (ws: WebSocket & { alive?: boolean }) => {
    ws.alive = true;
    ws.on('pong', () => (ws.alive = true));
    ws.on('message', async (data) => {
      let msg: any;
      try {
        msg = JSON.parse(data.toString());
      } catch {
        return;
      }
      const h = handlers[msg?.method];
      if (!h) {
        ws.send(JSON.stringify({ id: msg?.id, error: `Неизвестный метод: ${msg?.method}` }));
        return;
      }
      try {
        const result = await h(msg.params ?? {});
        ws.send(JSON.stringify({ id: msg.id, result: result ?? null }));
      } catch (e) {
        ws.send(JSON.stringify({ id: msg.id, error: (e as Error).message }));
      }
    });
  });

  const ping = setInterval(() => {
    for (const c of wss.clients as Set<WebSocket & { alive?: boolean }>) {
      if (c.alive === false) {
        c.terminate();
        continue;
      }
      c.alive = false;
      c.ping();
    }
  }, 30000);
  ping.unref();

  return new Promise((resolve, reject) => {
    httpServer.once('error', reject);
    httpServer.listen(config.port, config.host, () => resolve(httpServer));
  });
}
