@echo off
rem Installs (first time) and opens Claude Backup. Double-click.
start "" powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0panel.ps1"
