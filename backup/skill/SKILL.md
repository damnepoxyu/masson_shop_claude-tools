---
name: claude-backup-now
description: Make a full Claude backup right now (Claude Code chats, Claude desktop and Cowork local data) into the ClaudeBackups folder, or check the daily auto-backup status.
---

# Claude backup now

The person uses the "Claude Backup" tool from the `backup/` folder of the claude-remote1 repository.
It saves a zip with all local Claude data to the backup folder: the path written in the file `dest`
in the state folder (below), or `ClaudeBackups` in the home folder if there is no such file.
Passwords and login tokens are never included. Reply in the person's language (usually Russian), simply.

## Make a backup now

Find out the operating system, then run the installed script:

- macOS:
  `/bin/bash "$HOME/Library/Application Support/ClaudeBackup/bin/claude-backup.sh" --now`
- Windows (PowerShell):
  `powershell -NoProfile -ExecutionPolicy Bypass -File "$env:LOCALAPPDATA\ClaudeBackup\bin\claude-backup.ps1" -Now`

The script prints the path of the new zip. Tell the person the file name, its size and the folder it is in,
ready to send.

If the script is not there, the auto-backup is not installed. Tell the person to double-click
`Claude Backup.command` (Mac) or `Claude Backup.bat` (Windows) from the backup kit and press "Установить".

If you run inside a sandbox or a virtual machine (for example Cowork) and cannot reach the person's home
folder, do not try to work around it. Tell the person to open the "Claude Backup" panel and press
"Сделать бэкап сейчас".

## Check status

- Backups: list `claude-backup-*.zip` in the backup folder, newest first.
- Auto-backup paused if the file `paused` exists in the state folder
  (macOS `~/Library/Application Support/ClaudeBackup`, Windows `%LOCALAPPDATA%\ClaudeBackup`).
- Problems: read the last lines of `backup.log` in that same state folder.

## Rules

- Never copy, print or send login files (`.credentials.json`, cookies, tokens).
- Do not send the backup anywhere yourself. The person sends it.
- claude.ai web chats and Cowork cloud chats are not on the computer. They get into the backup only if the
  person exports them by hand (claude.ai → Settings → Privacy → Export data) and puts the downloaded
  file into the `claude-ai-export` folder inside the backup folder.
