#!/bin/bash
# Automated checks for the macOS app on a real Mac (GitHub Actions macos runner).
# Usage: test-mac.sh "<path to built Claude Backup.app>" <output folder>
set -u
APP="$1"; OUT="$2"
mkdir -p "$OUT"
SCRIPT="$APP/Contents/Resources/claude-backup.sh"
FAIL=0
ok()   { echo "PASS: $*"; }
bad()  { echo "FAIL: $*"; FAIL=1; }
check(){ if eval "$2"; then ok "$1"; else bad "$1"; fi; }

# ---------- 1. Backup script on fake data ----------
T="$(mktemp -d)"; H="$T/home"
mkdir -p "$H/.claude/projects/-Users-a-proj" "$H/.claude/ide" "$H/.claude/shell-snapshots" "$H/.claude/todos" \
  "$H/Library/Application Support/Claude/Cache" "$H/Library/Application Support/Claude/Local Storage" \
  "$H/Library/Application Support/Claude/local-agent-mode-sessions/s1" "$H/Downloads"
echo '{"type":"assistant","message":{"usage":{"input_tokens":5,"output_tokens":7}},"text":"key sk-ant-api03-abcdefghijklmnopqrstu"}' > "$H/.claude/projects/-Users-a-proj/s.jsonl"
echo '{"claudeAiOauth":{"accessToken":"secret"}}' > "$H/.claude/.credentials.json"
echo 'token' > "$H/.claude/ide/1.lock"
echo 'export X=1' > "$H/.claude/shell-snapshots/a.sh"
echo '[]' > "$H/.claude/todos/a.json"
echo '{"env":{"ANTHROPIC_API_KEY":"sk-ant-xxxxxxxxxxxxxxxx"},"model":"opus"}' > "$H/.claude/settings.json"
echo '{"oauthAccount":{"emailAddress":"e@x.ru","displayName":"Тест Тестов"},"primaryApiKey":"sk-ant-zzzzzzzzzzzzzzzz","projects":{"/p":{"lastCost":1.25,"lastTotalInputTokens":500,"mcpServers":{"a":{"env":{"K":"v"}}}}}}' > "$H/.claude.json"
D="$H/Library/Application Support/Claude"
echo '{"oauth:tokenCache":"zz"}' > "$D/config.json"
echo '{"mcpServers":{"x":{"env":{"K":"v"}}}}' > "$D/claude_desktop_config.json"
echo c > "$D/Cache/a"; echo c > "$D/Local Storage/a"; echo k > "$D/Cookies"
echo '{"s":1}' > "$D/local-agent-mode-sessions/s1/a.jsonl"

S="$H/Library/Application Support/ClaudeBackup"
OUTZIP="$(HOME="$H" /bin/bash "$SCRIPT" --now)"
check "manual backup creates a zip" '[ -f "$OUTZIP" ]'
check "file name has account name" 'case "$OUTZIP" in *claude-backup-Тест_Тестов-20*) true;; *) false;; esac'
L="$(unzip -l "$OUTZIP")"
echo "$L" > "$OUT/zip-listing.txt"
check "Claude Code chat included" 'echo "$L" | grep -aq "claude-code/projects/-Users-a-proj/s.jsonl"'
check "Cowork session included" 'echo "$L" | grep -aq "local-agent-mode-sessions/s1/a.jsonl"'
check "no .credentials.json" '! echo "$L" | grep -aq credentials'
check "no ide lock files" '! echo "$L" | grep -aq "/ide/"'
check "no shell snapshots" '! echo "$L" | grep -aq shell-snapshots'
check "no desktop config.json (login token)" '! echo "$L" | grep -aq "claude-desktop/config.json"'
check "no Local Storage / Cache / Cookies" '! echo "$L" | grep -aqE "Local Storage|/Cache/|Cookies"'
X="$T/x"; mkdir -p "$X"; (cd "$X" && unzip -q "$OUTZIP")
CJ="$(cat "$X"/*/claude-code/claude.json)"; echo "$CJ" > "$OUT/sanitized-claude.json"
check "claude.json keeps cost and token counters" 'echo "$CJ" | grep -aq "\"lastCost\": 1.25" && echo "$CJ" | grep -aq lastTotalInputTokens'
check "claude.json has no API key" '! echo "$CJ" | grep -aq "sk-ant"'
check "settings.json env removed" '! grep -aq ANTHROPIC_API_KEY "$X"/*/claude-code/settings.json'
check "desktop MCP config cleaned" '! grep -aq "\"K\"" "$X"/*/claude-desktop/claude_desktop_config.json'
check "key inside chat redacted" 'grep -aq "\[REDACTED\]" "$X"/*/claude-code/projects/-Users-a-proj/s.jsonl && ! grep -aq sk-ant "$X"/*/claude-code/projects/-Users-a-proj/s.jsonl'
check "token usage kept in chat" 'grep -aq output_tokens "$X"/*/claude-code/projects/-Users-a-proj/s.jsonl'

# Schedule logic: window that started a minute ago -> backup now; again -> nothing new.
NOWM=$(( 10#$(date +%H) * 60 + 10#$(date +%M) ))
if [ $NOWM -ge 2 ] && [ $NOWM -le 1430 ]; then
  F=$((NOWM - 1)); printf '%02d:%02d-%02d:%02d' $((F / 60)) $((F % 60)) $(((F + 1) / 60)) $(((F + 1) % 60)) > "$S/window"
  rm -f "$S/last-slot" "$S/target"
  sleep 61
  N1=$(ls "$H/ClaudeBackups"/claude-backup-*.zip | wc -l)
  HOME="$H" /bin/bash "$SCRIPT" >/dev/null
  N2=$(ls "$H/ClaudeBackups"/claude-backup-*.zip | wc -l)
  HOME="$H" /bin/bash "$SCRIPT" >/dev/null
  N3=$(ls "$H/ClaudeBackups"/claude-backup-*.zip | wc -l)
  check "scheduled run makes the daily backup" '[ $N2 -eq $((N1 + 1)) ]'
  check "second scheduled run the same day does nothing" '[ $N3 -eq $N2 ]'
fi
touch "$S/paused"; rm -f "$S/last-slot"
HOME="$H" /bin/bash "$SCRIPT" >/dev/null
check "paused: no backup" '[ $(ls "$H/ClaudeBackups"/claude-backup-*.zip | wc -l) -eq ${N3:-1} ]'
rm -f "$S/paused"

# Retention: only the last 3 days stay.
for d in 2020-01-01 2020-01-02 2020-01-03 2020-01-04; do touch "$H/ClaudeBackups/claude-backup-X-${d}_20-00.zip"; done
HOME="$H" /bin/bash "$SCRIPT" --now >/dev/null
check "keeps backups of 3 days" '[ $(ls "$H/ClaudeBackups"/claude-backup-*.zip | sed -E "s/.*([0-9]{4}-[0-9]{2}-[0-9]{2})_.*/\1/" | sort -u | wc -l) -eq 3 ]'

# claude.ai export pickup from Downloads.
(cd "$T" && echo '[]' > conversations.json && zip -q "$H/Downloads/data-export.zip" conversations.json)
HOME="$H" /bin/bash "$SCRIPT" --chats-requested
HOME="$H" /bin/bash "$SCRIPT" --pick-export
check "claude.ai export picked into archive" 'ls "$H/ClaudeBackups/claude-ai-export"/claude-chats-*.zip >/dev/null 2>&1'
ST="$(HOME="$H" /bin/bash "$SCRIPT" --status 2>"$OUT/status-errors.txt")"; echo "status exit code $?"; cat "$OUT/status-errors.txt"; echo "$ST" > "$OUT/status.txt"
check "status reports picked chats" 'echo "$ST" | grep -aqE "^chats_picked=[1-9]"'
cp "$S/backup.log" "$OUT/backup-script.log" 2>/dev/null

# ---------- 2. The app ----------
check "app binary is universal" 'lipo -info "$APP/Contents/MacOS/ClaudeBackup" | grep -aq "x86_64 arm64\|arm64 x86_64"'
check "app is signed (ad-hoc)" 'codesign --verify --deep "$APP"'
RS="$HOME/Library/Application Support/ClaudeBackup"
mkdir -p "$RS"; printf 'Тест' > "$RS/name"
CB_TEST=1 "$APP/Contents/MacOS/ClaudeBackup" --snapshot "$OUT/window-snapshot.png"
check "window can be drawn (snapshot)" '[ -s "$OUT/window-snapshot.png" ]'

# Install from a "download" folder: copies into /Applications and starts from there.
DL="$T/download"; mkdir -p "$DL"; ditto "$APP" "$DL/Claude Backup.app"
rm -rf "/Applications/Claude Backup.app"
CB_TEST=1 "$DL/Claude Backup.app/Contents/MacOS/ClaudeBackup"
check "installs into /Applications" '[ -x "/Applications/Claude Backup.app/Contents/MacOS/ClaudeBackup" ]'
sleep 12
PIDS="$(pgrep -f "/Applications/Claude Backup.app/Contents/MacOS/ClaudeBackup")"
check "installed app is running" '[ -n "$PIDS" ]'
check "window was shown" 'grep -aq "window shown" "$RS/app.log"'
check "schedule (LaunchAgent) loaded" 'launchctl print "gui/$(id -u)/com.claudebackup.daily" >/dev/null 2>&1'
screencapture -x "$OUT/screen-after-install.png" 2>/dev/null
open "/Applications/Claude Backup.app"; sleep 5
N="$(pgrep -f "/Applications/Claude Backup.app/Contents/MacOS/ClaudeBackup" | wc -l | tr -d ' ')"
check "opening again does not start a second copy" '[ "$N" -eq 1 ]'
check "app still running after reopen (not hung/crashed)" 'kill -0 $(echo "$PIDS" | head -1) 2>/dev/null'
screencapture -x "$OUT/screen-after-reopen.png" 2>/dev/null
pkill -f "/Applications/Claude Backup.app/Contents/MacOS/ClaudeBackup"; sleep 2
open "/Applications/Claude Backup.app"; sleep 8
check "starts again normally after quitting" 'pgrep -f "/Applications/Claude Backup.app/Contents/MacOS/ClaudeBackup" >/dev/null'
screencapture -x "$OUT/screen-second-start.png" 2>/dev/null
pkill -f "/Applications/Claude Backup.app/Contents/MacOS/ClaudeBackup"

# Deleting the app removes the schedule by itself.
rm -rf "/Applications/Claude Backup.app"
launchctl kickstart -k "gui/$(id -u)/com.claudebackup.daily" 2>/dev/null; sleep 5
check "after deleting the app the schedule removes itself" '[ ! -f "$HOME/Library/LaunchAgents/com.claudebackup.daily.plist" ]'

cp "$RS/app.log" "$OUT/app.log" 2>/dev/null
cp "$RS/backup.log" "$OUT/app-backup.log" 2>/dev/null
echo; [ $FAIL -eq 0 ] && echo "ALL MAC CHECKS PASSED" || echo "SOME MAC CHECKS FAILED"
exit $FAIL
