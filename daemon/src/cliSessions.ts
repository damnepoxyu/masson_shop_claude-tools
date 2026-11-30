import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import type { SessionEventBody } from './types.js';

/** A conversation found in ~/.claude/projects (e.g. started in a terminal with `claude`). */
export interface CliSessionInfo {
  claudeSessionId: string;
  cwd: string | null;
  title: string;
  updatedAt: number;
  file: string;
}

export function claudeProjectsDir(): string {
  const base = process.env.CLAUDE_CONFIG_DIR || path.join(os.homedir(), '.claude');
  return path.join(base, 'projects');
}

const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

function firstUserText(content: unknown): string | null {
  if (typeof content === 'string') return content;
  if (Array.isArray(content)) {
    for (const b of content as any[]) if (b?.type === 'text' && typeof b.text === 'string') return b.text;
  }
  return null;
}

/** Lists CLI conversations, newest first. Reads only the start of each file. */
export function listCliSessions(limit = 50, dir = claudeProjectsDir()): CliSessionInfo[] {
  if (!fs.existsSync(dir)) return [];
  const files: { file: string; mtime: number }[] = [];
  for (const proj of fs.readdirSync(dir)) {
    const pdir = path.join(dir, proj);
    let entries: string[];
    try {
      entries = fs.readdirSync(pdir);
    } catch {
      continue;
    }
    for (const f of entries) {
      if (!f.endsWith('.jsonl') || !UUID_RE.test(f.slice(0, -6))) continue;
      const file = path.join(pdir, f);
      files.push({ file, mtime: fs.statSync(file).mtimeMs });
    }
  }
  files.sort((a, b) => b.mtime - a.mtime);
  const out: CliSessionInfo[] = [];
  for (const { file, mtime } of files.slice(0, limit)) {
    let cwd: string | null = null;
    let title: string | null = null;
    let summary: string | null = null;
    const head = readHead(file, 256 * 1024);
    for (const line of head.split('\n')) {
      if (!line) continue;
      let o: any;
      try {
        o = JSON.parse(line);
      } catch {
        continue;
      }
      if (!cwd && typeof o.cwd === 'string') cwd = o.cwd;
      if (o.type === 'summary' && typeof o.summary === 'string') summary = o.summary;
      if (!title && o.type === 'user' && !o.isSidechain && !o.toolUseResult) {
        const t = firstUserText(o.message?.content);
        if (t && !t.startsWith('<')) title = t;
      }
      if (cwd && title) break;
    }
    out.push({
      claudeSessionId: path.basename(file, '.jsonl'),
      cwd,
      title: (summary || title || 'Без названия').replace(/\s+/g, ' ').slice(0, 80),
      updatedAt: mtime,
      file,
    });
  }
  return out;
}

function readHead(file: string, bytes: number): string {
  const fd = fs.openSync(file, 'r');
  try {
    const buf = Buffer.alloc(bytes);
    const n = fs.readSync(fd, buf, 0, bytes, 0);
    return buf.subarray(0, n).toString('utf8');
  } finally {
    fs.closeSync(fd);
  }
}

/** Converts a CLI transcript into our event format so the app/Telegram can show the old history. */
export function readCliHistory(file: string): SessionEventBody[] {
  const out: SessionEventBody[] = [];
  for (const line of fs.readFileSync(file, 'utf8').split('\n')) {
    if (!line) continue;
    let o: any;
    try {
      o = JSON.parse(line);
    } catch {
      continue;
    }
    if (o.isSidechain) continue;
    const content = o.message?.content;
    if (o.type === 'user') {
      if (typeof content === 'string') {
        if (!content.startsWith('<')) out.push({ type: 'user', text: content, source: 'cli' });
        continue;
      }
      if (!Array.isArray(content)) continue;
      for (const b of content) {
        if (b.type === 'text' && typeof b.text === 'string' && !b.text.startsWith('<')) out.push({ type: 'user', text: b.text, source: 'cli' });
        if (b.type === 'tool_result') {
          const text = typeof b.content === 'string' ? b.content : Array.isArray(b.content) ? b.content.map((x: any) => x.text ?? '').join('\n') : '';
          out.push({
            type: 'tool_result',
            toolUseId: b.tool_use_id,
            isError: !!b.is_error,
            content: text.slice(0, 20000),
            ...(o.toolUseResult?.structuredPatch ? { patch: o.toolUseResult.structuredPatch } : {}),
            ...(o.toolUseResult?.filePath ? { filePath: o.toolUseResult.filePath } : {}),
          });
        }
      }
    } else if (o.type === 'assistant' && Array.isArray(content)) {
      for (const b of content) {
        if (b.type === 'text' && b.text) out.push({ type: 'assistant_text', text: b.text, messageId: o.message?.id ?? null, parentToolUseId: null });
        if (b.type === 'tool_use') out.push({ type: 'tool_use', toolUseId: b.id, name: b.name, input: b.input, parentToolUseId: null });
      }
    }
  }
  return out;
}
