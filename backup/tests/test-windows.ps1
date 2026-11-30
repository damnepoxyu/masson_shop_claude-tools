# Automated checks for the Windows version on a real Windows machine (GitHub Actions windows runner).
# Usage: powershell -ExecutionPolicy Bypass -File test-windows.ps1 -Out <output folder>
param([string]$Out = "$env:TEMP\cb-test-out")
$ErrorActionPreference = 'Continue'
$Win = Resolve-Path (Join-Path $PSScriptRoot '..\windows')
New-Item -ItemType Directory -Force -Path $Out | Out-Null
$script:Fail = 0
function Check($name, [scriptblock]$cond) {
  $r = $false; try { $r = [bool](& $cond) } catch { Write-Host "  error: $_" }
  if ($r) { Write-Host "PASS: $name" } else { Write-Host "FAIL: $name"; $script:Fail = 1 }
}
function Utf8($path, $text) { New-Item -ItemType Directory -Force -Path (Split-Path $path) | Out-Null; [IO.File]::WriteAllText($path, $text) }
Add-Type -AssemblyName System.IO.Compression.FileSystem

# ---------- 0. Scripts parse in Windows PowerShell 5.1 ----------
Write-Host "PowerShell $($PSVersionTable.PSVersion)"
foreach ($f in Get-ChildItem $Win -Filter *.ps1) {
  $errs = $null
  [void][System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$null, [ref]$errs)
  Check "$($f.Name) has no syntax errors" { $errs.Count -eq 0 }
  if ($errs) { $errs | ForEach-Object { Write-Host "  $($_.Extent.StartLineNumber): $($_.Message)" } }
  $bytes = [IO.File]::ReadAllBytes($f.FullName)
  Check "$($f.Name) is saved as UTF-8 with BOM (Russian text shows correctly)" { $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF }
}

# ---------- 1. Backup script on fake data ----------
$T = Join-Path $env:TEMP ("cbt-" + [guid]::NewGuid().ToString('N'))
$H = Join-Path $T 'home'; $LA = Join-Path $T 'local'; $RA = Join-Path $T 'roaming'
Utf8 "$H\.claude\projects\C--work-proj\s.jsonl" '{"type":"assistant","message":{"usage":{"input_tokens":5,"output_tokens":7}},"text":"key sk-ant-api03-abcdefghijklmnopqrstu"}'
Utf8 "$H\.claude\.credentials.json" '{"claudeAiOauth":{"accessToken":"secret"}}'
Utf8 "$H\.claude\ide\1.lock" 'token'
Utf8 "$H\.claude\shell-snapshots\a.sh" 'export X=1'
Utf8 "$H\.claude\todos\a.json" '[]'
Utf8 "$H\.claude\settings.json" '{"env":{"ANTHROPIC_API_KEY":"sk-ant-xxxxxxxxxxxxxxxx"},"model":"opus"}'
Utf8 "$H\.claude.json" '{"oauthAccount":{"emailAddress":"e@x.ru","displayName":"Тест Тестов"},"primaryApiKey":"sk-ant-zzzzzzzzzzzzzzzz","projects":{"C:/p":{"lastCost":1.25,"lastTotalInputTokens":500,"mcpServers":{"a":{"env":{"K":"v"}}}}}}'
$D = "$RA\Claude"
Utf8 "$D\config.json" '{"oauth:tokenCache":"zz"}'
Utf8 "$D\claude_desktop_config.json" '{"mcpServers":{"x":{"env":{"K":"v"}}}}'
Utf8 "$D\Cache\a" 'c'; Utf8 "$D\Local Storage\a" 'c'; Utf8 "$D\Cookies" 'k'
Utf8 "$D\local-agent-mode-sessions\s1\a.jsonl" '{"s":1}'
$S = "$LA\ClaudeBackup"; $B = "$H\ClaudeBackups"

$saved = @{ USERPROFILE = $env:USERPROFILE; LOCALAPPDATA = $env:LOCALAPPDATA; APPDATA = $env:APPDATA }
function Fake { $env:USERPROFILE = $H; $env:LOCALAPPDATA = $LA; $env:APPDATA = $RA }
function Real { foreach ($k in $saved.Keys) { Set-Item "env:$k" $saved[$k] } }
function RunBackup([string[]]$a) {
  Fake
  $o = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $Win 'claude-backup.ps1') @a
  $script:code = $LASTEXITCODE
  Real
  return $o
}
function Zips { @(Get-ChildItem $B -Filter 'claude-backup-*.zip' -ErrorAction SilentlyContinue) }

RunBackup @('-Now') | Out-Null
# (read the name from the folder: console output may mangle non-Latin letters)
$zip = (Zips | Sort-Object LastWriteTime | Select-Object -Last 1).FullName
Check 'manual backup creates a zip' { $zip -and (Test-Path $zip) }
Check 'file name has account name' { (Split-Path $zip -Leaf) -like 'claude-backup-Тест_Тестов-20*' }
$z = [IO.Compression.ZipFile]::OpenRead($zip); $L = @($z.Entries | ForEach-Object { $_.FullName -replace '\\', '/' }); $z.Dispose()
$L | Set-Content (Join-Path $Out 'zip-listing.txt') -Encoding UTF8
Check 'Claude Code chat included' { $L -match 'claude-code/projects/C--work-proj/s.jsonl' }
Check 'Cowork session included' { $L -match 'local-agent-mode-sessions/s1/a.jsonl' }
Check 'no .credentials.json' { -not ($L -match 'credentials') }
Check 'no ide lock files' { -not ($L -match '/ide/') }
Check 'no shell snapshots' { -not ($L -match 'shell-snapshots') }
Check 'no desktop config.json (login token)' { -not ($L -match 'claude-desktop/config.json') }
Check 'no Local Storage / Cache / Cookies' { -not ($L -match 'Local Storage|/Cache/|Cookies') }
$X = Join-Path $T 'x'; [IO.Compression.ZipFile]::ExtractToDirectory($zip, $X)
$root = (Get-ChildItem $X -Directory | Select-Object -First 1).FullName
$CJ = [IO.File]::ReadAllText("$root\claude-code\claude.json"); $CJ | Set-Content (Join-Path $Out 'sanitized-claude.json') -Encoding UTF8
Check 'claude.json keeps cost and token counters' { $CJ -match '"lastCost":\s*1.25' -and $CJ -match 'lastTotalInputTokens' }
Check 'claude.json has no API key' { $CJ -notmatch 'sk-ant' }
Check 'settings.json env removed' { [IO.File]::ReadAllText("$root\claude-code\settings.json") -notmatch 'ANTHROPIC_API_KEY' }
Check 'desktop MCP config cleaned' { [IO.File]::ReadAllText("$root\claude-desktop\claude_desktop_config.json") -notmatch '"K"' }
$chat = [IO.File]::ReadAllText("$root\claude-code\projects\C--work-proj\s.jsonl")
Check 'key inside chat redacted' { $chat -match '\[REDACTED\]' -and $chat -notmatch 'sk-ant' }
Check 'token usage kept in chat' { $chat -match 'output_tokens' }
Check 'backup-info.txt present' { Test-Path "$root\backup-info.txt" }

# Schedule: a window that started a minute ago -> backup now; again -> nothing new.
$now = Get-Date; $m = $now.Hour * 60 + $now.Minute
if ($m -ge 2 -and $m -le 1430) {
  $f = $m - 1; $t2 = $m + 1
  [IO.File]::WriteAllText("$S\window", ('{0:00}:{1:00}-{2:00}:{3:00}' -f [math]::Floor($f / 60), ($f % 60), [math]::Floor($t2 / 60), ($t2 % 60)))
  Remove-Item "$S\last-slot", "$S\target" -ErrorAction SilentlyContinue
  Start-Sleep -Seconds 61
  $n1 = (Zips).Count; RunBackup @() | Out-Null; $n2 = (Zips).Count; RunBackup @() | Out-Null; $n3 = (Zips).Count
  Check 'scheduled run makes the daily backup' { $n2 -eq $n1 + 1 }
  Check 'second scheduled run the same day does nothing' { $n3 -eq $n2 }
}
[IO.File]::WriteAllText("$S\paused", '1'); Remove-Item "$S\last-slot" -ErrorAction SilentlyContinue
$before = (Zips).Count; RunBackup @() | Out-Null
Check 'paused: no backup' { (Zips).Count -eq $before }
Remove-Item "$S\paused"

foreach ($day in '2020-01-01', '2020-01-02', '2020-01-03', '2020-01-04') { [IO.File]::WriteAllText("$B\claude-backup-X-${day}_20-00.zip", '') }
RunBackup @('-Now') | Out-Null
Check 'keeps backups of 3 days' { @(Zips | ForEach-Object { $_.Name.Substring($_.Name.Length - 20, 10) } | Sort-Object -Unique).Count -eq 3 }

# Lock: while a backup runs, a second one exits with code 2.
$lock = [IO.File]::Open("$S\running.lock", 'OpenOrCreate', 'ReadWrite', 'None')
RunBackup @('-Now') | Out-Null; $lc = $script:code; $lock.Close()
Check 'second backup at the same time is refused (code 2)' { $lc -eq 2 }

# claude.ai export pickup from the real Downloads folder.
$dl = (New-Object -ComObject Shell.Application).NameSpace('shell:Downloads').Self.Path
if (-not $dl) { $dl = Join-Path $saved.USERPROFILE 'Downloads' }
New-Item -ItemType Directory -Force -Path $dl | Out-Null
$exp = Join-Path $dl 'data-test-export.zip'; Remove-Item $exp -ErrorAction SilentlyContinue
$src = Join-Path $T 'exp'; Utf8 "$src\conversations.json" '[]'
[IO.Compression.ZipFile]::CreateFromDirectory($src, $exp)
# (with the test profile, Windows may resolve "Downloads" inside it, so put the file there too)
New-Item -ItemType Directory -Force -Path "$H\Downloads" | Out-Null; Copy-Item $exp "$H\Downloads\"
RunBackup @('-ChatsRequested') | Out-Null
RunBackup @('-PickExport') | Out-Null
Get-ChildItem "$B\claude-ai-export" -Force -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "  export folder: $($_.Name)" }
Check 'claude.ai export picked into archive' { @(Get-ChildItem "$B\claude-ai-export" -Filter 'claude-chats-*.zip' -ErrorAction SilentlyContinue).Count -eq 1 }
Check 'pick remembered (chats-picked)' { ([IO.File]::ReadAllText("$S\chats-picked")).Trim() -match '^\d+$' }
Remove-Item $exp -ErrorAction SilentlyContinue
Copy-Item "$S\backup.log" (Join-Path $Out 'backup-script.log') -ErrorAction SilentlyContinue

# ---------- 2. The app: install, window, schedule, single window, uninstall ----------
$State = Join-Path $env:LOCALAPPDATA 'ClaudeBackup'
$AppDir = Join-Path $State 'app'
Remove-Item $State -Recurse -Force -ErrorAction SilentlyContinue
$env:CB_TEST = '1'
$env:CB_SNAPSHOT = Join-Path $Out 'window.png'
$p = Start-Process powershell.exe -PassThru -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$Win\panel.ps1`"")
if (-not $p.WaitForExit(120000)) { $p.Kill(); Write-Host 'panel did not finish in 2 minutes' }
$env:CB_SNAPSHOT = ''
Check 'install + window finished without hanging' { $p.HasExited }
Check 'app files copied' { (Test-Path "$AppDir\panel.ps1") -and (Test-Path "$AppDir\claude-backup.ps1") -and (Test-Path "$AppDir\launch.vbs") }
$task = Get-ScheduledTask -TaskName 'Claude Backup' -ErrorAction SilentlyContinue
Check 'scheduled task created' { $null -ne $task }
Check 'task starts the script without a console window (wscript)' { $task.Actions[0].Execute -like '*wscript.exe' }
Check 'Start menu shortcut' { Test-Path (Join-Path ([Environment]::GetFolderPath('Programs')) 'Claude Backup.lnk') }
Check 'desktop shortcut' { Test-Path (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Claude Backup.lnk') }
$reg = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\ClaudeBackup' -ErrorAction SilentlyContinue
Check 'listed in Settings > Apps' { $reg.DisplayName -eq 'Claude Backup' -and $reg.UninstallString -like '*-Uninstall*' }
Check 'window was drawn (snapshot)' { (Test-Path $env:TEMP) -and (Get-Item (Join-Path $Out 'window.png') -ErrorAction SilentlyContinue).Length -gt 1000 }
Check 'window was shown' { (Get-Content "$State\app.log" -Raw -Encoding UTF8) -match 'window shown' }

# The scheduled task really runs (through wscript + launch.vbs).
Start-ScheduledTask -TaskName 'Claude Backup'
$ok = $false
for ($i = 0; $i -lt 60; $i++) {
  Start-Sleep -Seconds 2
  $info = Get-ScheduledTaskInfo -TaskName 'Claude Backup'
  if ($info.LastRunTime -gt (Get-Date).AddMinutes(-5) -and (Get-ScheduledTask -TaskName 'Claude Backup').State -ne 'Running') { $ok = $true; break }
}
$info = Get-ScheduledTaskInfo -TaskName 'Claude Backup'
Write-Host "  task last result: $($info.LastTaskResult)"
Check 'scheduled task runs and finishes without error' { $ok -and $info.LastTaskResult -eq 0 }

# Start the installed app through its Start menu shortcut, then start it again: still one window.
$lnk = Join-Path ([Environment]::GetFolderPath('Programs')) 'Claude Backup.lnk'
Start-Process $lnk
Start-Sleep -Seconds 12
function PanelProcs { @(Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" | Where-Object { $_.CommandLine -like '*panel.ps1*' }) }
PanelProcs | ForEach-Object { Write-Host "  running: $($_.ProcessId) $($_.CommandLine)" }
Check 'app opens from the Start menu shortcut' { @(PanelProcs).Count -eq 1 }
try {
  $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
} catch { Add-Type -AssemblyName System.Windows.Forms, System.Drawing; $bounds = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds }
$scr = New-Object System.Drawing.Bitmap($bounds.Width, $bounds.Height); $g = [System.Drawing.Graphics]::FromImage($scr)
$g.CopyFromScreen($bounds.Location, [System.Drawing.Point]::Empty, $bounds.Size); $scr.Save((Join-Path $Out 'screen-open.png')); $g.Dispose(); $scr.Dispose()
Start-Process $lnk
Start-Sleep -Seconds 12
PanelProcs | ForEach-Object { Write-Host "  running: $($_.ProcessId) $($_.CommandLine)" }
Check 'opening again does not open a second window' { @(PanelProcs).Count -eq 1 }
Check 'second start brought the window forward' { (Get-Content "$State\app.log" -Raw -Encoding UTF8) -match 'already open' }
PanelProcs | ForEach-Object { Stop-Process -Id $_.ProcessId -Force }

Copy-Item "$State\app.log" (Join-Path $Out 'app.log') -ErrorAction SilentlyContinue
Copy-Item "$State\backup.log" (Join-Path $Out 'app-backup.log') -ErrorAction SilentlyContinue

# Uninstall the way Settings > Apps does it.
$u = Start-Process powershell.exe -PassThru -Wait -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$AppDir\panel.ps1`"", '-Uninstall')
Check 'uninstall removes the task' { $null -eq (Get-ScheduledTask -TaskName 'Claude Backup' -ErrorAction SilentlyContinue) }
Check 'uninstall removes shortcuts' { -not (Test-Path $lnk) -and -not (Test-Path (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Claude Backup.lnk')) }
Check 'uninstall removes Apps entry' { -not (Test-Path 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\ClaudeBackup') }
Check 'uninstall removes program files' { -not (Test-Path $AppDir) }

Write-Host ''
if ($script:Fail) { Write-Host 'SOME WINDOWS CHECKS FAILED' } else { Write-Host 'ALL WINDOWS CHECKS PASSED' }
exit $script:Fail
