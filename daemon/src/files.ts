import fs from 'node:fs';
import path from 'node:path';
import { execFile } from 'node:child_process';

/** Read-only file access for the app (folder picker, file viewer, git diff), limited to allowed roots. */
export class FileBrowser {
  constructor(private roots: string[]) {}

  get allowedRoots(): string[] {
    return this.roots;
  }

  resolve(p: string): string {
    const abs = path.resolve(p);
    let real = abs;
    try {
      real = fs.realpathSync(abs);
    } catch {
      /* not existing yet */
    }
    const ok = this.roots.some((root) => {
      const r = path.resolve(root);
      for (const candidate of [abs, real]) {
        const rel = path.relative(r, candidate);
        if (!(rel === '' || (!rel.startsWith('..') && !path.isAbsolute(rel)))) return false;
      }
      return true;
    });
    if (!ok) throw new Error(`Нет доступа к ${abs}`);
    return abs;
  }

  listDir(p: string, showHidden = false): { path: string; entries: { name: string; dir: boolean; size: number; mtime: number }[] } {
    const dir = this.resolve(p);
    const entries = fs
      .readdirSync(dir, { withFileTypes: true })
      .filter((e) => showHidden || !e.name.startsWith('.'))
      .map((e) => {
        let size = 0;
        let mtime = 0;
        try {
          const st = fs.statSync(path.join(dir, e.name));
          size = st.size;
          mtime = st.mtimeMs;
        } catch {
          /* broken link */
        }
        return { name: e.name, dir: e.isDirectory(), size, mtime };
      })
      .sort((a, b) => (a.dir === b.dir ? a.name.localeCompare(b.name) : a.dir ? -1 : 1));
    return { path: dir, entries };
  }

  readFile(p: string, maxBytes = 1024 * 1024): { path: string; size: number; truncated: boolean; binary: boolean; content: string } {
    const file = this.resolve(p);
    const st = fs.statSync(file);
    if (st.isDirectory()) throw new Error('Это папка');
    const fd = fs.openSync(file, 'r');
    try {
      const n = Math.min(st.size, maxBytes);
      const buf = Buffer.alloc(n);
      fs.readSync(fd, buf, 0, n, 0);
      const binary = buf.subarray(0, 8000).includes(0);
      return {
        path: file,
        size: st.size,
        truncated: st.size > maxBytes,
        binary,
        content: binary ? buf.toString('base64') : buf.toString('utf8'),
      };
    } finally {
      fs.closeSync(fd);
    }
  }

  mkdir(p: string): string {
    const dir = this.resolve(p);
    fs.mkdirSync(dir, { recursive: true });
    return dir;
  }

  /** `git status` + `git diff` of a folder (empty strings if it is not a git repo). */
  gitDiff(p: string): Promise<{ status: string; diff: string }> {
    const cwd = this.resolve(p);
    const run = (args: string[]) =>
      new Promise<string>((resolve) =>
        execFile('git', args, { cwd, maxBuffer: 20 * 1024 * 1024, timeout: 20000 }, (err, stdout) => resolve(err ? '' : stdout)),
      );
    return Promise.all([run(['status', '--short']), run(['diff', 'HEAD'])]).then(([status, diff]) => ({ status, diff }));
  }
}
