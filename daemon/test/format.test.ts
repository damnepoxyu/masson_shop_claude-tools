import { test } from 'node:test';
import assert from 'node:assert/strict';
import { markdownToHtml, splitMarkdown, patchToDiff } from '../src/telegram/format.js';

test('markdown to telegram html', () => {
  assert.equal(markdownToHtml('**жирный** и `код <x>`'), '<b>жирный</b> и <code>код &lt;x&gt;</code>');
  assert.equal(markdownToHtml('```ts\nconst a = 1 < 2;\n```'), '<pre><code class="language-ts">const a = 1 &lt; 2;</code></pre>');
  assert.equal(markdownToHtml('# Заголовок'), '<b>Заголовок</b>');
  assert.equal(markdownToHtml('- пункт'), '• пункт');
});

test('split keeps code fences balanced', () => {
  const md = 'text\n```\n' + Array.from({ length: 400 }, (_, i) => `line ${i}`).join('\n') + '\n```\nend';
  const parts = splitMarkdown(md, 1000);
  assert.ok(parts.length > 1);
  for (const p of parts) {
    assert.ok(p.length <= 1000, `chunk too long: ${p.length}`);
    const fences = (p.match(/^\s*```/gm) ?? []).length;
    assert.equal(fences % 2, 0, 'every chunk has balanced fences');
  }
});

test('patch to diff', () => {
  const d = patchToDiff([{ oldStart: 1, oldLines: 1, newStart: 1, newLines: 1, lines: ['-a', '+b'] }]);
  assert.equal(d, '@@ -1,1 +1,1 @@\n-a\n+b');
});
