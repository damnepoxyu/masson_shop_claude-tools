#!/usr/bin/env node
import { execFileSync } from 'node:child_process';
import { loadConfig, defaultConfigPath } from './config.js';
import { Store } from './store.js';
import { SessionManager } from './sessionManager.js';
import { AuthManager } from './auth.js';
import { FileBrowser } from './files.js';
import { startServer } from './server.js';
import { TelegramBridge } from './telegram/bridge.js';

function arg(name: string): string | undefined {
  const i = process.argv.indexOf(name);
  return i >= 0 ? process.argv[i + 1] : undefined;
}

async function main() {
  const configPath = arg('--config') ?? defaultConfigPath();
  const { config, path: cfgPath, created } = loadConfig(configPath);

  if (process.argv.includes('--print-token')) {
    console.log(config.authToken);
    return;
  }
  if (created) console.log(`[config] created ${cfgPath} — edit it and restart`);

  if (process.getuid?.() === 0) {
    console.warn('[warn] daemon runs as root. Claude Code refuses "bypass permissions" mode as root; better run as a normal user.');
  }
  try {
    const v = execFileSync(config.claudePath, ['--version'], { encoding: 'utf8', timeout: 20000 }).trim();
    console.log(`[claude] ${v}`);
  } catch {
    console.error(`[claude] cannot run "${config.claudePath}". Install Claude Code: curl -fsSL https://claude.ai/install.sh | bash`);
  }

  const store = new Store(config.dataDir);
  const sessions = new SessionManager(config, store);
  const auth = new AuthManager(config.claudePath);
  const files = new FileBrowser(config.allowedRoots);

  let telegram: TelegramBridge | null = null;
  if (config.telegram) {
    telegram = new TelegramBridge(config.telegram, config, sessions, auth, store);
    try {
      await telegram.start();
    } catch (e) {
      console.error('[telegram] failed to start:', (e as Error).message);
      telegram = null;
    }
  } else {
    console.log('[telegram] not configured (see docs/SETUP.ru.md)');
  }

  const server = await startServer({ config, sessions, auth, files, telegram: telegram ?? undefined });
  console.log(`[server] listening on ws://${config.host}:${config.port}/ws`);

  // Read models / slash commands in the background so the app can show them right away.
  void sessions.refreshCapabilities();

  const shutdown = async () => {
    console.log('shutting down…');
    sessions.shutdown();
    server.close();
    await telegram?.stop().catch(() => {});
    setTimeout(() => process.exit(0), 500).unref();
  };
  process.on('SIGINT', shutdown);
  process.on('SIGTERM', shutdown);
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
