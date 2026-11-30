#!/bin/bash
# Claude backup for macOS.
# Packs Claude Code (~/.claude) and Claude desktop / Cowork local data into one dated zip
# in ~/ClaudeBackups. Passwords, login tokens and cookies are left out.
#
# Usage:
#   claude-backup.sh          scheduled run: makes a backup only if this evening's
#                             (or a missed previous evening's) backup is not done yet
#   claude-backup.sh --now    make a backup right now
set -u

KEEP=3                       # how many newest backups to keep
EVENING_HOUR=20              # the daily backup is due from 20:00
DEST="${CLAUDE_BACKUP_DIR:-$HOME/ClaudeBackups}"
STATE="${CLAUDE_BACKUP_STATE:-$HOME/Library/Application Support/ClaudeBackup}"
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
CLAUDE_JSON="$HOME/.claude.json"
DESKTOP_DIR="${CLAUDE_DESKTOP_DIR:-$HOME/Library/Application Support/Claude}"
EXPORT_DIR="$DEST/claude-ai-export"
HERE="$(cd "$(dirname "$0")" && pwd)"

mkdir -p "$DEST" "$STATE" "$EXPORT_DIR"
LOG="$STATE/backup.log"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"; }

# "Slot" = the evening this backup belongs to: today after 20:00, otherwise yesterday.
day_offset() { date -v"$1"d +%Y-%m-%d 2>/dev/null || date -d "$1 day" +%Y-%m-%d; }
if [ "$(date +%H)" -ge "$EVENING_HOUR" ]; then SLOT="$(date +%Y-%m-%d)"; else SLOT="$(day_offset -1)"; fi

FORCE=0
[ "${1:-}" = "--now" ] && FORCE=1

if [ $FORCE -eq 0 ]; then
  if [ -f "$STATE/paused" ]; then exit 0; fi
  if [ "$(cat "$STATE/last-slot" 2>/dev/null)" = "$SLOT" ]; then exit 0; fi
fi

# Only one backup at a time.
LOCK="$STATE/running.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  # stale lock older than 3 hours is removed
  if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +180 2>/dev/null)" ]; then rm -rf "$LOCK"; mkdir "$LOCK" || exit 1
  else exit 0; fi
fi
TMP="$(mktemp -d "${TMPDIR:-/tmp}/claude-backup.XXXXXX")"
trap 'rm -rf "$TMP" "$LOCK"' EXIT

USER_TAG="$(printf %s "$(id -un)" | tr -c 'A-Za-z0-9._-' '_')"
STAMP="$(date +%Y-%m-%d_%H-%M)"
NAME="claude-backup-${USER_TAG}-${STAMP}"
STAGE="$TMP/$NAME"
mkdir -p "$STAGE"
log "start $NAME"

# Folders/files that hold logins, cookies, caches or huge program files. Never copied.
COMMON_EXCLUDES=(
  ".credentials.json" "*credential*" "*secret*" "*.pem" "*.key" ".env" ".env.*"
  "Cookies" "Cookies-journal" "Local Storage" "Session Storage" "IndexedDB" "WebStorage"
  "Partitions" "Network" "Trust Tokens" "Trust Tokens-journal" "SharedStorage" "SharedStorage-wal"
  "Shared Dictionary" "Service Worker" "Cache" "Code Cache" "GPUCache" "DawnCache"
  "DawnGraphiteCache" "DawnWebGPUCache" "ShaderCache" "GrShaderCache" "blob_storage"
  "Crashpad" "Dictionaries" "sentry" "vm_bundles" "claude-code" "claude-code-vm"
  "*.lock" ".DS_Store"
)
CODE_EXCLUDES=( "/ide" "/shell-snapshots" "/statsig" "/cache" "/debug" "/plugins" "/local" "/downloads" )
DESKTOP_EXCLUDES=( "/config.json" )

copy_tree() { # src dst extra-excludes...
  local src="$1" dst="$2"; shift 2
  [ -d "$src" ] || return 1
  mkdir -p "$dst"
  local args=() targs=() p
  for p in "${COMMON_EXCLUDES[@]}" "$@"; do
    args+=(--exclude "$p")
    case "$p" in /*) targs+=(--exclude ".$p");; *) targs+=(--exclude "$p");; esac
  done
  if command -v rsync >/dev/null 2>&1; then
    rsync -a "${args[@]}" "$src/" "$dst/" 2>>"$LOG"
  else
    (cd "$src" && tar -cf - "${targs[@]}" . 2>>"$LOG") | (cd "$dst" && tar -xf -)
  fi
  return 0
}

# JSON settings files: copy with secrets removed (API keys, tokens, env vars, MCP server settings).
sanitize_json() { # in out
  if command -v osascript >/dev/null 2>&1; then
    osascript -l JavaScript "$HERE/sanitize.js" "$1" "$2" >/dev/null 2>>"$LOG"
  elif command -v node >/dev/null 2>&1; then
    node "$HERE/sanitize.js" "$1" "$2" 2>>"$LOG"
  else
    return 1
  fi
}

INCLUDED=""
# 1. Claude Code: all chats (projects/*.jsonl, incl. token usage per message), history, todos, plans.
if copy_tree "$CLAUDE_DIR" "$STAGE/claude-code" "${CODE_EXCLUDES[@]}"; then
  INCLUDED="$INCLUDED\n- claude-code: Claude Code chats and history ($CLAUDE_DIR)"
  for f in settings.json settings.local.json; do
    if [ -f "$CLAUDE_DIR/$f" ]; then
      rm -f "$STAGE/claude-code/$f"
      sanitize_json "$CLAUDE_DIR/$f" "$STAGE/claude-code/$f" || log "skip $f (could not clean)"
    fi
  done
fi
if [ -f "$CLAUDE_JSON" ]; then
  mkdir -p "$STAGE/claude-code"
  sanitize_json "$CLAUDE_JSON" "$STAGE/claude-code/claude.json" || log "skip .claude.json (could not clean)"
fi

# 2. Claude desktop app + Cowork sessions stored on this computer.
if copy_tree "$DESKTOP_DIR" "$STAGE/claude-desktop" "${DESKTOP_EXCLUDES[@]}"; then
  INCLUDED="$INCLUDED\n- claude-desktop: Claude desktop app and Cowork local data ($DESKTOP_DIR)"
  if [ -f "$DESKTOP_DIR/claude_desktop_config.json" ]; then
    rm -f "$STAGE/claude-desktop/claude_desktop_config.json"
    sanitize_json "$DESKTOP_DIR/claude_desktop_config.json" "$STAGE/claude-desktop/claude_desktop_config.json" || true
  fi
fi

# 3. Manual claude.ai export (Settings > Privacy > Export data), if the user put it in the folder.
if [ -n "$(ls -A "$EXPORT_DIR" 2>/dev/null)" ]; then
  copy_tree "$EXPORT_DIR" "$STAGE/claude-ai-export"
  INCLUDED="$INCLUDED\n- claude-ai-export: claude.ai chats exported by hand"
fi

# Blank out well-known secret formats that might appear inside chat text.
find "$STAGE" -type f \( -name '*.json' -o -name '*.jsonl' \) -size -200M -print0 2>/dev/null |
  xargs -0 perl -pi -e 's/sk-ant-[A-Za-z0-9_\-]{10,}/[REDACTED]/g; s/\b(ghp|gho|ghu|ghs|github_pat)_[A-Za-z0-9_]{20,}/[REDACTED]/g; s/\bxox[abposr]-[A-Za-z0-9\-]{10,}/[REDACTED]/g; s/\bAKIA[0-9A-Z]{16}\b/[REDACTED]/g' 2>>"$LOG"

FILES=$(find "$STAGE" -type f | wc -l | tr -d ' ')
{
  echo "Claude backup"
  echo "Created:  $(date '+%Y-%m-%d %H:%M:%S %Z')"
  echo "User:     $(id -un)"
  echo "Computer: $(scutil --get ComputerName 2>/dev/null || hostname)"
  echo "System:   macOS $(sw_vers -productVersion 2>/dev/null)"
  echo "Files:    $FILES"
  echo
  echo "Included:"
  printf "%b\n" "$INCLUDED" | sed "/^$/d"
  echo
  echo "Not included: passwords, login tokens, cookies, caches, program files."
  echo "claude.ai web chats and Cowork cloud chats are only included if exported by hand"
  echo "into $EXPORT_DIR"
} > "$STAGE/backup-info.txt"

OUT="$DEST/$NAME.zip"
(cd "$TMP" && zip -rqy "$OUT.part" "$NAME") 2>>"$LOG"
if [ ! -s "$OUT.part" ]; then log "FAILED: zip not created"; rm -f "$OUT.part"; exit 1; fi
mv -f "$OUT.part" "$OUT"
echo "$SLOT" > "$STATE/last-slot"
log "done $OUT ($(du -h "$OUT" | cut -f1), $FILES files)"

# Keep only the newest $KEEP backups.
ls -1 "$DEST"/claude-backup-*.zip 2>/dev/null | sort -r | tail -n +$((KEEP + 1)) | while read -r old; do
  rm -f "$old" && log "deleted old $old"
done
# Trim the log.
tail -n 500 "$LOG" > "$LOG.tmp" 2>/dev/null && mv -f "$LOG.tmp" "$LOG"
echo "$OUT"
