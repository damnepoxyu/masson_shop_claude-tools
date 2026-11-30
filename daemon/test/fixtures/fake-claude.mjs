#!/usr/bin/env node
// Minimal stand-in for `claude -p --input-format stream-json --output-format stream-json`,
// used by the tests. Speaks the same control protocol as the real CLI.
import readline from 'node:readline';
import crypto from 'node:crypto';

const args = process.argv.slice(2);
const argVal = (n) => { const i = args.indexOf(n); return i >= 0 ? args[i + 1] : undefined; };
const sessionId = argVal('--resume') ?? argVal('--session-id') ?? crypto.randomUUID();
let mode = argVal('--permission-mode') ?? 'default';
const out = (o) => process.stdout.write(JSON.stringify(o) + '\n');
const waiting = new Map();
let inited = false;

if (args[0] === 'auth') {
  if (args[1] === 'status') out({ loggedIn: true, authMethod: 'claude.ai', email: 'test@example.com' });
  process.exit(0);
}
if (args[0] === '--version') { console.log('9.9.9 (fake)'); process.exit(0); }

const rl = readline.createInterface({ input: process.stdin });
rl.on('line', async (line) => {
  const m = JSON.parse(line);
  if (m.type === 'control_request') {
    const r = m.request;
    if (r.subtype === 'initialize') return out({ type: 'control_response', response: { subtype: 'success', request_id: m.request_id, response: { models: [{ value: 'default', displayName: 'Default' }, { value: 'opus', displayName: 'Opus' }], commands: [{ name: 'compact' }], account: {}, claude_code_version: '9.9.9' } } });
    if (r.subtype === 'set_permission_mode') { mode = r.mode; return out({ type: 'control_response', response: { subtype: 'success', request_id: m.request_id, response: { mode } } }); }
    if (r.subtype === 'interrupt') {
      for (const w of waiting.values()) w({ behavior: 'deny', message: 'interrupted' });
      out({ type: 'control_response', response: { subtype: 'success', request_id: m.request_id, response: {} } });
      return;
    }
    return out({ type: 'control_response', response: { subtype: 'success', request_id: m.request_id, response: {} } });
  }
  if (m.type === 'control_response') {
    const w = waiting.get(m.response.request_id);
    if (w) { waiting.delete(m.response.request_id); w(m.response.response); }
    return;
  }
  if (m.type === 'user') {
    if (!inited) { inited = true; out({ type: 'system', subtype: 'init', session_id: sessionId, model: 'fake', tools: ['Write'], slash_commands: ['compact'], cwd: process.cwd(), permissionMode: mode }); }
    const text = m.message.content.find((b) => b.type === 'text')?.text ?? '';
    const msgId = 'msg_' + crypto.randomUUID();
    out({ type: 'stream_event', event: { type: 'message_start', message: { id: msgId } }, session_id: sessionId, parent_tool_use_id: null });
    out({ type: 'stream_event', event: { type: 'content_block_delta', index: 0, delta: { type: 'text_delta', text: 'echo' } }, session_id: sessionId, parent_tool_use_id: null });
    out({ type: 'assistant', message: { id: msgId, content: [{ type: 'text', text: `echo: ${text}` }] }, parent_tool_use_id: null, session_id: sessionId });
    if (text.includes('WRITE') && mode !== 'bypassPermissions' && mode !== 'acceptEdits') {
      const toolUseId = 'toolu_' + crypto.randomUUID();
      const input = { file_path: '/tmp/x.txt', content: 'hi' };
      out({ type: 'assistant', message: { id: msgId, content: [{ type: 'tool_use', id: toolUseId, name: 'Write', input }] }, parent_tool_use_id: null, session_id: sessionId });
      const request_id = crypto.randomUUID();
      const resp = await new Promise((resolve) => { waiting.set(request_id, resolve); out({ type: 'control_request', request_id, request: { subtype: 'can_use_tool', tool_name: 'Write', input, tool_use_id: toolUseId, permission_suggestions: [{ type: 'setMode', mode: 'acceptEdits', destination: 'session' }] } }); });
      const ok = resp.behavior === 'allow';
      out({ type: 'user', message: { role: 'user', content: [{ type: 'tool_result', tool_use_id: toolUseId, content: ok ? 'File created' : `denied: ${resp.message}`, is_error: !ok }] }, tool_use_result: ok ? { type: 'create', filePath: '/tmp/x.txt', structuredPatch: [] } : undefined, session_id: sessionId });
    }
    out({ type: 'result', subtype: 'success', is_error: false, result: `echo: ${text}`, duration_ms: 1234, num_turns: 1, total_cost_usd: 0.01, session_id: sessionId });
  }
});
rl.on('close', () => process.exit(0));
