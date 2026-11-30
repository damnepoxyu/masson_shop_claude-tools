#!/usr/bin/env bash
# Обновить демон до последней версии из GitHub и перезапустить.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/.."
git pull --ff-only
cd daemon
npm ci --no-audit --no-fund
npm run build
sudo systemctl restart claude-remote
echo "Обновлено. Логи: journalctl -u claude-remote -f"
