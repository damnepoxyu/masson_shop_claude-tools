// Markdown (as Claude writes it) -> Telegram HTML, plus helpers to split long texts.

export function escapeHtml(s: string): string {
  return s.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
}

/** Renders inline markdown (bold, italic, code, links) in a line that contains no code fences. */
function inline(text: string): string {
  // Pull out inline code first so its contents are not formatted.
  const codes: string[] = [];
  let s = text.replace(/`([^`\n]+)`/g, (_m, c) => {
    codes.push(`<code>${escapeHtml(c)}</code>`);
    return `\u0000${codes.length - 1}\u0000`;
  });
  s = escapeHtml(s);
  s = s.replace(/\[([^\]\n]+)\]\((https?:\/\/[^)\s]+)\)/g, (_m, t, u) => `<a href="${u.replace(/"/g, '&quot;')}">${t}</a>`);
  s = s.replace(/\*\*([^*\n]+)\*\*/g, '<b>$1</b>');
  s = s.replace(/(^|[\s(])\*([^*\n]+)\*(?=[\s).,!?:;]|$)/g, '$1<i>$2</i>');
  s = s.replace(/(^|[\s(])_([^_\n]+)_(?=[\s).,!?:;]|$)/g, '$1<i>$2</i>');
  s = s.replace(/~~([^~\n]+)~~/g, '<s>$1</s>');
  s = s.replace(/\u0000(\d+)\u0000/g, (_m, i) => codes[Number(i)]);
  return s;
}

export function markdownToHtml(md: string): string {
  const lines = md.split('\n');
  const out: string[] = [];
  let inCode = false;
  let lang = '';
  let code: string[] = [];
  for (const line of lines) {
    const fence = line.match(/^\s*```\s*([\w+#.-]*)\s*$/);
    if (fence) {
      if (!inCode) {
        inCode = true;
        lang = fence[1];
        code = [];
      } else {
        out.push(renderCode(code.join('\n'), lang));
        inCode = false;
      }
      continue;
    }
    if (inCode) {
      code.push(line);
      continue;
    }
    const h = line.match(/^#{1,6}\s+(.*)$/);
    if (h) {
      out.push(`<b>${inline(h[1])}</b>`);
      continue;
    }
    const li = line.match(/^(\s*)[-*+]\s+(.*)$/);
    if (li) {
      out.push(`${li[1]}• ${inline(li[2])}`);
      continue;
    }
    const q = line.match(/^>\s?(.*)$/);
    if (q) {
      out.push(`<blockquote>${inline(q[1])}</blockquote>`);
      continue;
    }
    out.push(inline(line));
  }
  if (inCode) out.push(renderCode(code.join('\n'), lang));
  return out.join('\n').replace(/<\/blockquote>\n<blockquote>/g, '\n');
}

function renderCode(code: string, lang: string): string {
  const cls = lang ? ` class="language-${escapeHtml(lang)}"` : '';
  return `<pre><code${cls}>${escapeHtml(code)}</code></pre>`;
}

/**
 * Splits markdown into chunks of at most `max` characters at line boundaries,
 * closing and reopening code fences so every chunk renders on its own.
 */
export function splitMarkdown(md: string, max = 3500): string[] {
  if (md.length <= max) return [md];
  const chunks: string[] = [];
  let cur: string[] = [];
  let curLen = 0;
  let openFence: string | null = null;
  const flush = () => {
    if (!cur.length) return;
    let text = cur.join('\n');
    if (openFence !== null) text += '\n```';
    chunks.push(text);
    cur = openFence !== null ? [openFence] : [];
    curLen = cur.reduce((n, l) => n + l.length + 1, 0);
  };
  for (let line of md.split('\n')) {
    // Hard-wrap absurdly long lines.
    while (line.length > max - 20) {
      if (curLen) flush();
      cur.push(line.slice(0, max - 20));
      curLen = max;
      line = line.slice(max - 20);
    }
    if (curLen + line.length + 1 > max - 10) flush();
    cur.push(line);
    curLen += line.length + 1;
    const fence = line.match(/^\s*```/);
    if (fence) openFence = openFence === null ? line.trim() : null;
  }
  if (cur.length) {
    chunks.push(cur.join('\n'));
  }
  return chunks.filter((c) => c.trim() && c.trim() !== '```');
}

export function truncate(s: string, n: number): string {
  return s.length > n ? `${s.slice(0, n)}…` : s;
}

export function formatDuration(ms: number | null): string {
  if (ms == null) return '';
  const s = Math.round(ms / 1000);
  if (s < 60) return `${s} с`;
  const m = Math.floor(s / 60);
  if (m < 60) return `${m} мин ${s % 60} с`;
  return `${Math.floor(m / 60)} ч ${m % 60} мин`;
}

/** Turns a structuredPatch (array of hunks with `lines`) into unified diff text. */
export function patchToDiff(patch: unknown): string {
  if (!Array.isArray(patch)) return '';
  const out: string[] = [];
  for (const h of patch as any[]) {
    if (h && Array.isArray(h.lines)) {
      out.push(`@@ -${h.oldStart},${h.oldLines} +${h.newStart},${h.newLines} @@`);
      out.push(...h.lines);
    }
  }
  return out.join('\n');
}

/** One-line summary of a tool call, e.g. for Bash the command. */
export function describeToolInput(name: string, input: any): string {
  if (!input || typeof input !== 'object') return '';
  switch (name) {
    case 'Bash':
      return input.command ?? '';
    case 'Read':
    case 'Write':
    case 'Edit':
    case 'MultiEdit':
    case 'NotebookEdit':
      return input.file_path ?? input.notebook_path ?? '';
    case 'Glob':
    case 'Grep':
      return `${input.pattern ?? ''}${input.path ? `  (${input.path})` : ''}`;
    case 'WebFetch':
      return input.url ?? '';
    case 'WebSearch':
      return input.query ?? '';
    case 'Task':
    case 'Agent':
      return input.description ?? input.prompt ?? '';
    case 'TodoWrite':
      return Array.isArray(input.todos) ? input.todos.map((t: any) => `${t.status === 'completed' ? '✓' : t.status === 'in_progress' ? '…' : '○'} ${t.content}`).join('\n') : '';
    default: {
      const s = JSON.stringify(input, null, 1);
      return s.length > 600 ? s.slice(0, 600) + '…' : s;
    }
  }
}
