#!/usr/bin/env bash
# Установка демона claude-remote на Debian / Ubuntu.
# Запускать от ОБЫЧНОГО пользователя (не root), у которого есть sudo:
#   bash deploy/install.sh
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DAEMON_DIR="$REPO_DIR/daemon"
CONFIG="$HOME/.config/claude-remote/config.json"
SERVICE=/etc/systemd/system/claude-remote.service

say() { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m%s\033[0m\n' "$*"; }

if [ "$(id -u)" = "0" ]; then
  echo "Не запускайте от root. Создайте обычного пользователя (adduser имя; usermod -aG sudo имя) и запустите от него."
  exit 1
fi
if ! grep -qiE 'debian|ubuntu' /etc/os-release; then
  warn "Скрипт рассчитан на Debian/Ubuntu. Продолжаю, но возможны ошибки."
fi

say "1/6 Системные пакеты"
sudo apt-get update -y
sudo apt-get install -y curl ca-certificates git

say "2/6 Node.js (нужна версия 20+)"
NODE_MAJOR=0
if command -v node >/dev/null; then NODE_MAJOR=$(node -p 'process.versions.node.split(".")[0]'); fi
if [ "$NODE_MAJOR" -lt 20 ]; then
  curl -fsSL https://deb.nodesource.com/setup_22.x | sudo -E bash -
  sudo apt-get install -y nodejs
fi
node --version

say "3/6 Claude Code CLI"
export PATH="$HOME/.local/bin:$PATH"
if ! command -v claude >/dev/null; then
  curl -fsSL https://claude.ai/install.sh | bash
fi
CLAUDE_BIN="$(command -v claude || echo "$HOME/.local/bin/claude")"
"$CLAUDE_BIN" --version

say "4/6 Сборка демона"
cd "$DAEMON_DIR"
npm ci --no-audit --no-fund
npm run build

say "5/6 Настройки ($CONFIG)"
node dist/src/index.js --config "$CONFIG" --print-token >/dev/null   # создаёт файл с токеном, если его нет
TS_IP=""
if command -v tailscale >/dev/null; then TS_IP="$(tailscale ip -4 2>/dev/null | head -1 || true)"; fi
if [ -z "$TS_IP" ]; then
  warn "Tailscale не найден или не подключён. Демон будет слушать только 127.0.0.1."
  warn "Установите Tailscale (см. docs/SETUP.ru.md) и запустите этот скрипт ещё раз."
fi

TG_TOKEN=""; TG_OWNER=""; TG_GROUP=""
if [ -t 0 ]; then
  read -r -p "Настроить Telegram-бота сейчас? [y/N] " yn || true
  if [[ "${yn:-}" =~ ^[YyДд] ]]; then
    read -r -p "  Токен бота от @BotFather: " TG_TOKEN
    read -r -p "  Ваш Telegram ID (число, узнать у @userinfobot): " TG_OWNER
    read -r -p "  ID группы с темами (начинается с -100): " TG_GROUP
  fi
fi

CFG="$CONFIG" TS_IP="$TS_IP" CLAUDE_BIN="$CLAUDE_BIN" TG_TOKEN="$TG_TOKEN" TG_OWNER="$TG_OWNER" TG_GROUP="$TG_GROUP" node -e '
const fs = require("fs");
const f = process.env.CFG;
const c = JSON.parse(fs.readFileSync(f, "utf8"));
if (process.env.TS_IP) c.host = process.env.TS_IP;
c.claudePath = process.env.CLAUDE_BIN;
if (process.env.TG_TOKEN && process.env.TG_OWNER && process.env.TG_GROUP) {
  c.telegram = { botToken: process.env.TG_TOKEN.trim(), ownerId: Number(process.env.TG_OWNER), groupId: Number(process.env.TG_GROUP), verbose: false };
}
fs.writeFileSync(f, JSON.stringify(c, null, 2) + "\n", { mode: 0o600 });
'

say "6/6 Служба systemd (автозапуск)"
sudo tee "$SERVICE" >/dev/null <<UNIT
[Unit]
Description=Claude Remote daemon (Claude Code CLI + desktop app + Telegram)
After=network-online.target tailscaled.service
Wants=network-online.target

[Service]
Type=simple
User=$USER
WorkingDirectory=$DAEMON_DIR
Environment=PATH=$HOME/.local/bin:/usr/local/bin:/usr/bin:/bin
Environment=CLAUDE_REMOTE_CONFIG=$CONFIG
ExecStart=$(command -v node) $DAEMON_DIR/dist/src/index.js
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
UNIT
sudo systemctl daemon-reload
sudo systemctl enable claude-remote >/dev/null
sudo systemctl restart claude-remote
sleep 2
sudo systemctl --no-pager --lines=5 status claude-remote || true

HOST=$(node -p "require('$CONFIG').host")
PORT=$(node -p "require('$CONFIG').port")
TOKEN=$(node -p "require('$CONFIG').authToken")
say "Готово!"
echo "Адрес для приложения:  ws://$HOST:$PORT/ws"
echo "Токен для приложения:  $TOKEN"
echo
if ! "$CLAUDE_BIN" auth status 2>/dev/null | grep -q '"loggedIn": *true'; then
  warn "Claude ещё не авторизован. Войдите: выполните  claude auth login  (или через приложение / команду /login в Telegram)."
fi
echo "Логи: journalctl -u claude-remote -f"
