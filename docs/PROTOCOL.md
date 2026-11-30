# Daemon WebSocket protocol (v1)

Used by the desktop app. Endpoint: `ws://<host>:<port>/ws?token=<authToken>` (or `Authorization: Bearer <token>`).
`GET /health` returns `{ ok, protocol }` without auth.

## Requests

Client sends `{ "id": 1, "method": "...", "params": { ... } }`, server answers `{ "id": 1, "result": ... }` or `{ "id": 1, "error": "message" }`.

| Method | Params | Result |
|---|---|---|
| `hello` | – | `{ protocol, sessions, capabilities, modes, defaultCwd, allowedRoots, defaultPermissionMode, auth, login, telegram }` |
| `sessions.list` | `{ includeArchived? }` | `SessionMeta[]` |
| `sessions.get` | `{ id }` | `{ session, pending }` (pending permission requests) |
| `sessions.create` | `{ title?, cwd?, permissionMode?, model?, effort? }` | `SessionMeta` |
| `sessions.history` | `{ id, afterSeq?, limit? }` | `SessionEvent[]` |
| `sessions.send` | `{ id, text, attachments?: { images?: [{mediaType, data(base64), name?}], files?: [{name, data(base64)}] } }` | `true` |
| `sessions.interrupt` | `{ id }` | `true` |
| `sessions.setMode` | `{ id, mode }` | `true` |
| `sessions.setModel` | `{ id, model \| null }` | `true` |
| `sessions.setEffort` | `{ id, effort \| null }` | `true` |
| `sessions.permission` | `{ id, requestId, decision: 'allow' \| 'allow_session' \| 'deny', updatedInput?, message? }` | `boolean` (false = already answered elsewhere) |
| `sessions.rename` | `{ id, title }` | `SessionMeta` |
| `sessions.archive` | `{ id, archived }` | `SessionMeta` |
| `sessions.setTelegramVerbose` | `{ id, verbose: boolean \| null }` | `SessionMeta` |
| `sessions.delete` | `{ id }` | `true` |
| `cli.list` | `{ limit? }` | conversations found in `~/.claude/projects` |
| `cli.import` | `{ claudeSessionId }` | `SessionMeta` (with imported history) |
| `fs.list` | `{ path, showHidden? }` | `{ path, entries: [{ name, dir, size, mtime }] }` |
| `fs.read` | `{ path, maxBytes? }` | `{ path, size, truncated, binary, content }` |
| `fs.mkdir` | `{ path }` | path |
| `git.diff` | `{ id }` or `{ path }` | `{ status, diff }` |
| `auth.status` | – | `{ loggedIn, email?, ... }` |
| `auth.login` | – | `{ url }` – open it, sign in, then call `auth.code` |
| `auth.code` | `{ code }` | `true`; result arrives as `login` push |
| `auth.cancel` | – | `true` |
| `auth.logout` | – | `{ ok, message }` |
| `capabilities.refresh` | – | `{ models, commands, agents, account, version }` |
| `telegram.setVerbose` | `{ verbose }` | telegram status |

## Pushes

Every connected client (and the Telegram bridge) receives the same stream:

- `{ type: 'event', event: SessionEvent }` – stored history event, has `seq` (per session, increasing). After reconnecting, call `sessions.history` with `afterSeq` = last seen seq.
- `{ type: 'delta', delta: { sessionId, messageId, index, kind: 'text'|'thinking', text } }` – live typing, not stored. The full text arrives later as an `assistant_text` event.
- `{ type: 'session', session: SessionMeta }` – created or changed.
- `{ type: 'deleted', id }`
- `{ type: 'capabilities', capabilities }`
- `{ type: 'login', state }` – login flow progress.

## SessionEvent types

`user` (text, source: app|telegram|cli|system), `assistant_text`, `thinking`, `tool_use` (name, input), `tool_result` (content, isError, patch?, filePath?), `permission_request` (requestId, toolName, input, suggestions), `permission_resolved` (decision, source), `result` (durationMs, numTurns, isError), `state` (idle|starting|running|waiting_permission|error), `mode`, `model`, `info`, `error`, `init`.

See `daemon/src/types.ts` for exact shapes. Special permission requests:
- `AskUserQuestion`: answer with `decision: 'allow'` and `updatedInput: { ...input, answers: { [question]: label } }`.
- `ExitPlanMode`: `allow` = run the plan, `allow_session` = run with auto-accepted edits, `deny` = keep planning.
