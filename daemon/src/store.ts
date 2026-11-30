import fs from 'node:fs';
import path from 'node:path';
import type { SessionEvent, SessionMeta } from './types.js';

/**
 * Plain-file storage:
 *   <dataDir>/sessions/<id>.json   - session metadata
 *   <dataDir>/sessions/<id>.jsonl  - event history, one JSON object per line
 *   <dataDir>/state.json           - small daemon-wide state (e.g. telegram settings)
 */
export class Store {
  readonly sessionsDir: string;
  readonly uploadsDir: string;

  constructor(readonly dataDir: string) {
    this.sessionsDir = path.join(dataDir, 'sessions');
    this.uploadsDir = path.join(dataDir, 'uploads');
    fs.mkdirSync(this.sessionsDir, { recursive: true, mode: 0o700 });
    fs.mkdirSync(this.uploadsDir, { recursive: true, mode: 0o700 });
  }

  listMeta(): SessionMeta[] {
    const out: SessionMeta[] = [];
    for (const f of fs.readdirSync(this.sessionsDir)) {
      if (!f.endsWith('.json')) continue;
      try {
        out.push(JSON.parse(fs.readFileSync(path.join(this.sessionsDir, f), 'utf8')));
      } catch (e) {
        console.error(`[store] cannot read ${f}:`, e);
      }
    }
    return out;
  }

  saveMeta(meta: SessionMeta): void {
    const file = path.join(this.sessionsDir, `${meta.id}.json`);
    const tmp = `${file}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(meta, null, 2), { mode: 0o600 });
    fs.renameSync(tmp, file);
  }

  appendEvent(ev: SessionEvent): void {
    fs.appendFileSync(path.join(this.sessionsDir, `${ev.sessionId}.jsonl`), JSON.stringify(ev) + '\n', { mode: 0o600 });
  }

  /** Returns events with seq > afterSeq (all when afterSeq is 0), at most `limit` of the newest ones. */
  readEvents(sessionId: string, afterSeq = 0, limit = 5000): SessionEvent[] {
    const file = path.join(this.sessionsDir, `${sessionId}.jsonl`);
    if (!fs.existsSync(file)) return [];
    const lines = fs.readFileSync(file, 'utf8').split('\n');
    const out: SessionEvent[] = [];
    for (const line of lines) {
      if (!line) continue;
      try {
        const ev = JSON.parse(line) as SessionEvent;
        if (ev.seq > afterSeq) out.push(ev);
      } catch {
        /* skip a partially written line */
      }
    }
    return out.length > limit ? out.slice(out.length - limit) : out;
  }

  deleteSession(id: string): void {
    for (const ext of ['.json', '.jsonl']) fs.rmSync(path.join(this.sessionsDir, id + ext), { force: true });
    fs.rmSync(path.join(this.uploadsDir, id), { recursive: true, force: true });
  }

  readState<T>(key: string, fallback: T): T {
    const file = path.join(this.dataDir, 'state.json');
    try {
      const all = JSON.parse(fs.readFileSync(file, 'utf8'));
      return key in all ? all[key] : fallback;
    } catch {
      return fallback;
    }
  }

  writeState(key: string, value: unknown): void {
    const file = path.join(this.dataDir, 'state.json');
    let all: Record<string, unknown> = {};
    try {
      all = JSON.parse(fs.readFileSync(file, 'utf8'));
    } catch {
      /* new file */
    }
    all[key] = value;
    fs.writeFileSync(file, JSON.stringify(all, null, 2), { mode: 0o600 });
  }
}
