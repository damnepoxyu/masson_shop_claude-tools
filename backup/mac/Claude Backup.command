#!/bin/bash
# Панель управления бэкапом Claude для macOS. Запуск: двойной клик.
# При первом запуске устанавливает ежедневный бэкап (каждый вечер в 20:00;
# если Mac был выключен или спал, бэкап сделается при следующем включении).
set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
STATE="$HOME/Library/Application Support/ClaudeBackup"
BIN="$STATE/bin"
DEST="$HOME/ClaudeBackups"
LABEL="com.claudebackup.daily"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"

say_dialog() { # text [buttons...] -> prints the pressed button
  local text="$1"; shift
  local buttons="" b
  for b in "$@"; do buttons="$buttons\"$b\", "; done
  [ -z "$buttons" ] && buttons='"OK", '
  buttons="${buttons%, }"
  osascript -e "button returned of (display dialog \"$text\" with title \"Бэкап Claude\" buttons {$buttons} default button 1)" 2>/dev/null
}

is_installed() { [ -f "$PLIST" ] && [ -f "$BIN/claude-backup.sh" ]; }

install() {
  mkdir -p "$BIN" "$DEST" "$HOME/Library/LaunchAgents"
  cp -f "$HERE/claude-backup.sh" "$HERE/sanitize.js" "$BIN/"
  chmod +x "$BIN/claude-backup.sh"
  cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key>
  <array><string>/bin/bash</string><string>$BIN/claude-backup.sh</string></array>
  <key>StartCalendarInterval</key><dict><key>Hour</key><integer>20</integer><key>Minute</key><integer>0</integer></dict>
  <key>StartInterval</key><integer>3600</integer>
  <key>RunAtLoad</key><true/>
  <key>LowPriorityIO</key><true/>
  <key>Nice</key><integer>10</integer>
  <key>StandardOutPath</key><string>/dev/null</string>
  <key>StandardErrorPath</key><string>$STATE/launchd-errors.log</string>
</dict>
</plist>
PL
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null
  launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null || launchctl load "$PLIST" 2>/dev/null
  rm -f "$STATE/paused"
}

uninstall() {
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || launchctl unload "$PLIST" 2>/dev/null
  rm -f "$PLIST"
  rm -rf "$STATE"
}

last_backup() {
  local f; f="$(ls -1 "$DEST"/claude-backup-*.zip 2>/dev/null | sort -r | head -n 1)"
  if [ -z "$f" ]; then echo "ещё не было"; return; fi
  echo "$(stat -f '%Sm' -t '%d.%m.%Y в %H:%M' "$f" 2>/dev/null)  ($(du -h "$f" | cut -f1 | tr -d ' '))"
}

status_text() {
  if ! is_installed; then echo "Автобэкап: не установлен"; return; fi
  local on="включён" next
  if [ -f "$STATE/paused" ]; then on="ВЫКЛЮЧЕН (на паузе)"; next="не будет, пока не включите"
  elif [ "$(date +%H)" -ge 20 ]; then next="завтра в 20:00"
  else next="сегодня в 20:00"; fi
  echo "Автобэкап: $on\nПоследний бэкап: $(last_backup)\nСледующий: $next\nХранятся 3 последних бэкапа в папке ClaudeBackups."
}

backup_now() {
  osascript -e 'display notification "Делаю бэкап, это может занять минуту…" with title "Бэкап Claude"' 2>/dev/null
  echo "Делаю бэкап…"
  local out
  if is_installed; then out="$(/bin/bash "$BIN/claude-backup.sh" --now)"; else out="$(/bin/bash "$HERE/claude-backup.sh" --now)"; fi
  if [ -n "$out" ] && [ -f "$out" ]; then
    local b; b="$(say_dialog "Готово! Бэкап сохранён:\n$(basename "$out")" "Показать файл" "OK")"
    [ "$b" = "Показать файл" ] && open -R "$out"
  else
    say_dialog "Не получилось сделать бэкап. Подробности в файле:\n$STATE/backup.log" "OK" >/dev/null
  fi
}

# First start: offer to install.
if ! is_installed; then
  b="$(say_dialog "Бэкап Claude ещё не установлен.\n\nКаждый вечер в 20:00 будет сохраняться полный бэкап Claude в папку ClaudeBackups (в вашей домашней папке). Если Mac был выключен, бэкап сделается при следующем включении. Хранятся 3 последних бэкапа.\n\nПароли и токены входа в бэкап не попадают." "Установить" "Отмена")"
  if [ "$b" != "Установить" ]; then exit 0; fi
  install
  say_dialog "Установлено! Первый бэкап сейчас сделается сам, файл появится в папке ClaudeBackups.\n\nЧтобы управлять бэкапом, снова откройте этот файл (Claude Backup.command)." "OK" >/dev/null
fi

while true; do
  is_installed || exit 0
  cp -f "$HERE/claude-backup.sh" "$HERE/sanitize.js" "$BIN/" 2>/dev/null   # keep installed copy up to date
  if [ -f "$STATE/paused" ]; then toggle="Включить автобэкап"; else toggle="Выключить автобэкап (пауза)"; fi
  choice="$(osascript - "$(printf "%b" "$(status_text)")" "$toggle" <<'AS' 2>/dev/null
on run argv
  set theStatus to item 1 of argv
  set toggleItem to item 2 of argv
  set theItems to {"Сделать бэкап сейчас", "Открыть папку с бэкапами", toggleItem, "Удалить автобэкап полностью"}
  set r to choose from list theItems with title "Бэкап Claude" with prompt theStatus OK button name "Выбрать" cancel button name "Закрыть"
  if r is false then return "Закрыть"
  return item 1 of r
end run
AS
)"
  case "$choice" in
    "Сделать бэкап сейчас") backup_now ;;
    "Открыть папку с бэкапами") mkdir -p "$DEST"; open "$DEST" ;;
    "Выключить автобэкап (пауза)")
      touch "$STATE/paused"
      say_dialog "Автобэкап выключен. Бэкапы больше не будут делаться сами, пока вы не включите его снова в этом меню." "OK" >/dev/null ;;
    "Включить автобэкап")
      rm -f "$STATE/paused"
      say_dialog "Автобэкап снова включён." "OK" >/dev/null ;;
    "Удалить автобэкап полностью")
      b="$(say_dialog "Удалить автобэкап? Расписание и программа бэкапа будут удалены с этого Mac.\n\nУже сделанные бэкапы в папке ClaudeBackups останутся." "Удалить" "Отмена")"
      if [ "$b" = "Удалить" ]; then
        uninstall
        say_dialog "Автобэкап удалён. Папку ClaudeBackups можно удалить вручную, если она больше не нужна." "OK" >/dev/null
        exit 0
      fi ;;
    *) break ;;
  esac
done
echo "Готово. Это окно можно закрыть."
