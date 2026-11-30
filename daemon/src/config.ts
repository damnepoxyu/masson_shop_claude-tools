import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import crypto from 'node:crypto';
import type { PermissionMode } from './types.js';

export interface TelegramConfig {
  /** Token from @BotFather. */
  botToken: string;
  /** Your personal Telegram user id. Every other user is ignored. */
  ownerId: number;
  /** Id of the forum supergroup (starts with -100). One topic per session is created there. */
  groupId: number;
  /** Default for "show every command and edit" in topics. */
  verbose: boolean;
}

export interface Config {
  /** Address to listen on. Use your Tailscale IP (100.x.y.z) or 127.0.0.1. */
  host: string;
  port: number;
  /** Secret token the desktop app must send. Generated on first run. */
  authToken: string;
  /** Where sessions and history are stored. */
  dataDir: string;
  /** Path to the `claude` binary. */
  claudePath: string;
  /** Default working folder for new sessions. */
  defaultCwd: string;
  /** Folders the app is allowed to browse / start sessions in. Empty = home folder only. */
  allowedRoots: string[];
  defaultPermissionMode: PermissionMode;
  defaultModel: string | null;
  /** Stop an idle claude process after this many minutes (the session can still be resumed). */
  idleTimeoutMinutes: number;
  /** Extra arguments passed to every `claude` invocation. */
  extraClaudeArgs: string[];
  telegram: TelegramConfig | null;
}

export function defaultConfigPath(): string {
  if (process.env.CLAUDE_REMOTE_CONFIG) return process.env.CLAUDE_REMOTE_CONFIG;
  return path.join(os.homedir(), '.config', 'claude-remote', 'config.json');
}

export function defaultConfig(): Config {
  const home = os.homedir();
  return {
    host: '127.0.0.1',
    port: 8787,
    authToken: crypto.randomBytes(24).toString('base64url'),
    dataDir: path.join(home, '.local', 'share', 'claude-remote'),
    claudePath: 'claude',
    defaultCwd: home,
    allowedRoots: [home],
    defaultPermissionMode: 'default',
    defaultModel: null,
    idleTimeoutMinutes: 30,
    extraClaudeArgs: [],
    telegram: null,
  };
}

function expandHome(p: string): string {
  if (p === '~') return os.homedir();
  if (p.startsWith('~/')) return path.join(os.homedir(), p.slice(2));
  return p;
}

/** Loads config, creating a default file (with a fresh auth token) if none exists. */
export function loadConfig(file = defaultConfigPath()): { config: Config; path: string; created: boolean } {
  const base = defaultConfig();
  let created = false;
  let raw: Partial<Config> = {};
  if (fs.existsSync(file)) {
    raw = JSON.parse(fs.readFileSync(file, 'utf8'));
  } else {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, JSON.stringify(base, null, 2) + '\n', { mode: 0o600 });
    created = true;
  }
  const config: Config = { ...base, ...raw, telegram: raw.telegram ? { ...defaultTelegram(), ...raw.telegram } : null };
  config.dataDir = expandHome(config.dataDir);
  config.defaultCwd = expandHome(config.defaultCwd);
  config.allowedRoots = (config.allowedRoots?.length ? config.allowedRoots : [os.homedir()]).map(expandHome);
  if (config.telegram && (!config.telegram.botToken || !config.telegram.ownerId || !config.telegram.groupId)) {
    console.warn('[config] telegram section is incomplete (botToken, ownerId, groupId are required) - Telegram is off');
    config.telegram = null;
  }
  if (!config.authToken || config.authToken.length < 16) throw new Error('authToken in config must be at least 16 characters');
  return { config, path: file, created };
}

function defaultTelegram(): TelegramConfig {
  return { botToken: '', ownerId: 0, groupId: 0, verbose: false };
}
