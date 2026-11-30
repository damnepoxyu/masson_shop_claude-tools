#!/bin/bash
# Claude backup for macOS.
# Packs Claude Code (~/.claude) and Claude desktop / Cowork local data into one dated zip
# in ~/ClaudeBackups. Passwords, login tokens and cookies are left out.
#
# Usage:
#   claude-backup.sh          scheduled run (every 10 minutes): makes one backup a day, at a random
#                             time inside the chosen window (default 18:00-22:00). If the computer
#                             was off the whole window, the backup is made as soon as it is back on.
#   claude-backup.sh --now    make a backup right now
set -u

KEEP_DAYS=3                  # keep backups of the 3 most recent days
STATE="${CLAUDE_BACKUP_STATE:-$HOME/Library/Application Support/ClaudeBackup}"
DEFAULT_DEST="$HOME/ClaudeBackups"
DEST="${CLAUDE_BACKUP_DIR:-$(cat "$STATE/dest" 2>/dev/null)}"
[ -n "$DEST" ] || DEST="$DEFAULT_DEST"
CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
CLAUDE_JSON="$HOME/.claude.json"
DESKTOP_DIR="${CLAUDE_DESKTOP_DIR:-$HOME/Library/Application Support/Claude}"
EXPORT_DIR="$DEST/claude-ai-export"
HERE="$(cd "$(dirname "$0")" && pwd)"

mkdir -p "$STATE"
LOG="$STATE/backup.log"
log() { echo "$(date '+%Y-%m-%d %H:%M:%S') $*" >> "$LOG"; }
# If the chosen folder can't be written (disk unplugged, macOS privacy block), use the default one.
if ! mkdir -p "$DEST" 2>/dev/null || ! ( : > "$DEST/.write-test" ) 2>/dev/null; then
  log "cannot write to $DEST, using $DEFAULT_DEST"
  DEST="$DEFAULT_DEST"; EXPORT_DIR="$DEST/claude-ai-export"; mkdir -p "$DEST"
fi
rm -f "$DEST/.write-test"
mkdir -p "$EXPORT_DIR"

notify() { # text [sound]
  command -v osascript >/dev/null 2>&1 || return 0
  osascript - "$1" "${2:-}" >/dev/null 2>&1 <<'AS'
on run argv
  if item 2 of argv is "" then
    display notification (item 1 of argv) with title "Бэкап Claude"
  else
    display notification (item 1 of argv) with title "Бэкап Claude" sound name (item 2 of argv)
  end if
end run
AS
}

# Time window "HH:MM-HH:MM" chosen in the control panel. Default 18:00-22:00.
WINDOW="$(cat "$STATE/window" 2>/dev/null)"
case "$WINDOW" in [0-2][0-9]:[0-5][0-9]-[0-2][0-9]:[0-5][0-9]) ;; *) WINDOW="18:00-22:00";; esac
to_min() { echo $(( 10#${1%%:*} * 60 + 10#${1##*:} )); }
FROM_MIN=$(to_min "${WINDOW%-*}"); TO_MIN=$(to_min "${WINDOW#*-}")
[ "$TO_MIN" -gt "$FROM_MIN" ] || TO_MIN=$((FROM_MIN + 1))
NOW_MIN=$(to_min "$(date +%H:%M)")

# "Slot" = the day this backup belongs to. A new slot starts at the window start time.
day_offset() { date -v"$1"d +%Y-%m-%d 2>/dev/null || date -d "$1 day" +%Y-%m-%d; }
TODAY="$(date +%Y-%m-%d)"
if [ "$NOW_MIN" -ge "$FROM_MIN" ]; then SLOT="$TODAY"; else SLOT="$(day_offset -1)"; fi

FORCE=0
[ "${1:-}" = "--now" ] && FORCE=1

if [ $FORCE -eq 0 ]; then
  if [ -f "$STATE/paused" ]; then exit 0; fi
  if [ "$(cat "$STATE/last-slot" 2>/dev/null)" = "$SLOT" ]; then exit 0; fi
  if [ "$SLOT" = "$TODAY" ]; then
    # Pick a random time inside today's window once, then wait for it.
    read -r T_SLOT T_WIN T_MIN 2>/dev/null < "$STATE/target"
    if [ "${T_SLOT:-}" != "$SLOT" ] || [ "${T_WIN:-}" != "$WINDOW" ]; then
      T_MIN=$(( FROM_MIN + RANDOM % (TO_MIN - FROM_MIN) ))
      echo "$SLOT $WINDOW $T_MIN" > "$STATE/target"
    fi
    [ "$NOW_MIN" -ge "$T_MIN" ] || exit 0
  fi
  # SLOT is yesterday: the computer was off during the window, make the missed backup now.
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

# Name in the file: the name chosen at install, else the Claude account name, else the Mac user's full name.
PERSON="$(cat "$STATE/name" 2>/dev/null)"
if [ -z "$PERSON" ] && [ -f "$CLAUDE_JSON" ]; then
  if command -v osascript >/dev/null 2>&1; then PERSON="$(osascript -l JavaScript "$HERE/sanitize.js" --name "$CLAUDE_JSON" 2>/dev/null)"
  elif command -v node >/dev/null 2>&1; then PERSON="$(node "$HERE/sanitize.js" --name "$CLAUDE_JSON" 2>/dev/null)"; fi
fi
[ -n "$PERSON" ] || PERSON="$(id -F 2>/dev/null)"
[ -n "$PERSON" ] || PERSON="$(id -un)"
USER_TAG="$(printf %s "$PERSON" | sed 's#[/\\:*?"<>|[:cntrl:]]#_#g; s/[[:space:]][[:space:]]*/_/g')"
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
if [ ! -s "$OUT.part" ]; then
  log "FAILED: zip not created"; rm -f "$OUT.part"
  notify "Бэкап не получился. Откройте панель «Claude Backup», там будет подсказка." "Basso"
  exit 1
fi
mv -f "$OUT.part" "$OUT"
echo "$SLOT" > "$STATE/last-slot"
SIZE="$(du -h "$OUT" | cut -f1 | tr -d ' ')"
log "done $OUT ($SIZE, $FILES files)"
notify "Бэкап сохранён: $NAME.zip ($SIZE)" "Glass"

# Keep backups of the $KEEP_DAYS most recent days, delete older ones.
date_of() { basename "$1" | sed -E 's/.*([0-9]{4}-[0-9]{2}-[0-9]{2})_[0-9]{2}-[0-9]{2}\.zip$/\1/'; }
KEEP_DATES="$(for f in "$DEST"/claude-backup-*.zip; do [ -f "$f" ] && date_of "$f"; done | sort -ru | head -n "$KEEP_DAYS")"
for f in "$DEST"/claude-backup-*.zip; do
  [ -f "$f" ] || continue
  if ! printf '%s\n' "$KEEP_DATES" | grep -qx "$(date_of "$f")"; then rm -f "$f" && log "deleted old $f"; fi
done
# Trim the log.
tail -n 500 "$LOG" > "$LOG.tmp" 2>/dev/null && mv -f "$LOG.tmp" "$LOG"
echo "$OUT"
