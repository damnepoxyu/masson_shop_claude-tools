// Shared types for the daemon. The desktop app speaks the same shapes over WebSocket
// (see docs/PROTOCOL.md).

/** Permission modes supported by the Claude Code CLI (`--permission-mode`). */
export const PERMISSION_MODES = ['default', 'acceptEdits', 'plan', 'auto', 'bypassPermissions'] as const;
export type PermissionMode = (typeof PERMISSION_MODES)[number];

/** Human readable (Russian) names, used by Telegram and as a hint for the app. */
export const PERMISSION_MODE_LABELS: Record<PermissionMode, string> = {
  default: 'Спрашивать разрешения',
  acceptEdits: 'Автоматически принимать правки',
  plan: 'Режим планирования',
  auto: 'Авто (Claude решает сам, опасное спрашивает)',
  bypassPermissions: 'Без разрешений (всё разрешено)',
};

/** Where an action came from. Used to avoid echoing a message back to its own source. */
export type Source = 'app' | 'telegram' | 'system' | 'cli';

export type SessionState = 'idle' | 'starting' | 'running' | 'waiting_permission' | 'error';

export interface SessionMeta {
  id: string;
  title: string;
  cwd: string;
  /** Claude CLI conversation id, used with `--resume`. */
  claudeSessionId: string | null;
  permissionMode: PermissionMode;
  model: string | null;
  effort: string | null;
  createdAt: number;
  updatedAt: number;
  state: SessionState;
  archived: boolean;
  /** Last event sequence number. */
  lastSeq: number;
  /** Telegram forum topic id (message_thread_id) for this session. */
  telegramTopicId: number | null;
  /** Show every tool call / edit in Telegram for this session (overrides the global default). */
  telegramVerbose: boolean | null;
  /** Total cost reported by the CLI (informational; on a subscription this is not billed). */
  totalCostUsd: number;
}

export interface ImageAttachment {
  /** e.g. image/png */
  mediaType: string;
  /** base64 without data: prefix */
  data: string;
  name?: string;
}

export interface FileAttachment {
  name: string;
  /** base64 contents */
  data: string;
}

export interface Attachments {
  images?: ImageAttachment[];
  files?: FileAttachment[];
}

/** Normalised session events. Stored in history (except `text_delta`) and broadcast to all clients. */
export type SessionEventBody =
  | { type: 'user'; text: string; source: Source; images?: number; files?: string[] }
  | { type: 'assistant_text'; text: string; messageId: string | null; parentToolUseId: string | null }
  | { type: 'thinking'; text: string }
  | { type: 'tool_use'; toolUseId: string; name: string; input: unknown; parentToolUseId: string | null }
  | {
      type: 'tool_result';
      toolUseId: string;
      isError: boolean;
      content: string;
      /** Structured patch from Edit/Write/MultiEdit tools, for diff rendering. */
      patch?: unknown;
      filePath?: string;
    }
  | {
      type: 'permission_request';
      requestId: string;
      toolName: string;
      toolUseId: string | null;
      input: unknown;
      description: string | null;
      suggestions: unknown[] | null;
    }
  | {
      type: 'permission_resolved';
      requestId: string;
      decision: PermissionDecisionKind;
      source: Source;
      message?: string;
    }
  | {
      type: 'result';
      isError: boolean;
      subtype: string;
      text: string | null;
      durationMs: number | null;
      numTurns: number | null;
      costUsd: number | null;
    }
  | { type: 'state'; state: SessionState }
  | { type: 'mode'; mode: PermissionMode; source: Source }
  | { type: 'model'; model: string | null; source: Source }
  | { type: 'info'; text: string }
  | { type: 'error'; text: string }
  | { type: 'init'; claudeSessionId: string; model: string | null; tools: string[]; slashCommands: string[]; cwd: string };

export type SessionEvent = SessionEventBody & { seq: number; ts: number; sessionId: string };

/** Ephemeral streaming chunk (not stored). */
export interface TextDelta {
  sessionId: string;
  messageId: string | null;
  index: number;
  kind: 'text' | 'thinking';
  text: string;
}

export type PermissionDecisionKind = 'allow' | 'allow_session' | 'deny';

export interface PermissionDecision {
  decision: PermissionDecisionKind;
  /** Optional replacement tool input (e.g. answers for AskUserQuestion). */
  updatedInput?: Record<string, unknown>;
  /** Message shown to Claude on deny. */
  message?: string;
}
