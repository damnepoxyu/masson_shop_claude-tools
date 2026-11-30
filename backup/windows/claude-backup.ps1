# Claude backup for Windows 10/11 (built-in PowerShell 5.1, nothing to install).
# Packs Claude Code (%USERPROFILE%\.claude) and Claude desktop / Cowork local data into one
# dated zip in %USERPROFILE%\ClaudeBackups. Passwords, login tokens and cookies are left out.
#
#   claude-backup.ps1        scheduled run (every 10 minutes): one backup a day, at a random time inside
#                            the chosen window (default 18:00-22:00). If the computer was off the whole
#                            window, the backup is made as soon as it is back on.
#   claude-backup.ps1 -Now             make a backup right now
#   claude-backup.ps1 -PickExport      take a fresh claude.ai export zip from Downloads into the archive
#   claude-backup.ps1 -ChatsRequested  remember that the user just asked claude.ai for an export
param([switch]$Now, [switch]$PickExport, [switch]$ChatsRequested)
$ErrorActionPreference = 'Continue'

$KeepDays = 3        # keep backups of the 3 most recent days
$State = Join-Path $env:LOCALAPPDATA 'ClaudeBackup'
$DefaultDest = Join-Path $env:USERPROFILE 'ClaudeBackups'
# State files are small text files; ReadAllText understands both UTF-8 with and without BOM.
function ReadState($n) { $p = Join-Path $State $n; if (Test-Path -LiteralPath $p) { try { return [IO.File]::ReadAllText($p).Trim() } catch {} } return '' }
$Dest = if ($env:CLAUDE_BACKUP_DIR) { $env:CLAUDE_BACKUP_DIR } elseif (ReadState 'dest') { ReadState 'dest' } else { $DefaultDest }
$ClaudeDir = if ($env:CLAUDE_CONFIG_DIR) { $env:CLAUDE_CONFIG_DIR } else { Join-Path $env:USERPROFILE '.claude' }
$ClaudeJson = Join-Path $env:USERPROFILE '.claude.json'
$ExportDir = Join-Path $Dest 'claude-ai-export'

New-Item -ItemType Directory -Force -Path $State | Out-Null
$Log = Join-Path $State 'backup.log'
function Log($m) { Add-Content -Path $Log -Value ("{0} {1}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) -Encoding UTF8 }
# If the chosen folder can't be written (disk unplugged, no access), use the default one.
try {
  New-Item -ItemType Directory -Force -Path $Dest -ErrorAction Stop | Out-Null
  $probe = Join-Path $Dest '.write-test'
  [IO.File]::WriteAllText($probe, 'ok'); Remove-Item $probe -Force
} catch {
  Log "cannot write to $Dest, using $DefaultDest"
  $Dest = $DefaultDest; $ExportDir = Join-Path $Dest 'claude-ai-export'
}
New-Item -ItemType Directory -Force -Path $Dest, $ExportDir | Out-Null

function Notify($text, [switch]$Failed) {
  try {
    [void][Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime]
    [void][Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime]
    $xml = New-Object Windows.Data.Xml.Dom.XmlDocument
    $xml.LoadXml("<toast><visual><binding template='ToastGeneric'><text>Бэкап Claude</text><text>$([Security.SecurityElement]::Escape($text))</text></binding></visual></toast>")
    $appId = '{1AC14E77-02E7-4E5D-B744-2EB1AE5198B7}\WindowsPowerShell\v1.0\powershell.exe'
    [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($appId).Show([Windows.UI.Notifications.ToastNotification]::new($xml))
  } catch {
    try {
      Add-Type -AssemblyName System.Windows.Forms, System.Drawing
      $n = New-Object System.Windows.Forms.NotifyIcon
      $n.Icon = if ($Failed) { [System.Drawing.SystemIcons]::Error } else { [System.Drawing.SystemIcons]::Information }
      $n.Visible = $true
      $n.ShowBalloonTip(10000, 'Бэкап Claude', $text, $(if ($Failed) { 'Error' } else { 'Info' }))
      Start-Sleep -Seconds 10
      $n.Dispose()
    } catch {}
  }
}

# Claude desktop data: normal install, or Microsoft Store (MSIX) install.
$DesktopDirs = @()
$d = Join-Path $env:APPDATA 'Claude'
if (Test-Path $d) { $DesktopDirs += $d }
Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Packages') -Directory -Filter '*Claude*' -ErrorAction SilentlyContinue | ForEach-Object {
  $p = Join-Path $_.FullName 'LocalCache\Roaming\Claude'
  if (Test-Path $p) { $DesktopDirs += $p }
}

# Time window "HH:MM-HH:MM" chosen in the control panel. Default 18:00-22:00.
$Window = '18:00-22:00'
$w = ReadState 'window'
if ($w -match '^([01]\d|2[0-3]):[0-5]\d-([01]\d|2[0-3]):[0-5]\d$') { $Window = $w }
$FromMin = [int]$Window.Substring(0, 2) * 60 + [int]$Window.Substring(3, 2)
$ToMin = [int]$Window.Substring(6, 2) * 60 + [int]$Window.Substring(9, 2)
if ($ToMin -le $FromMin) { $ToMin = $FromMin + 1 }

$Started = Get-Date
$NowMin = $Started.Hour * 60 + $Started.Minute
$Today = $Started.ToString('yyyy-MM-dd')
# "Slot" = the day this backup belongs to. A new slot starts at the window start time.
$Slot = if ($NowMin -ge $FromMin) { $Today } else { $Started.AddDays(-1).ToString('yyyy-MM-dd') }

# Name in the file: the name chosen at install, else the Claude account name, else the Windows user name.
$Person = ReadState 'name'
if (-not $Person -and (Test-Path $ClaudeJson)) {
  try {
    $acc = ([IO.File]::ReadAllText($ClaudeJson) | ConvertFrom-Json).oauthAccount
    if ($acc.displayName) { $Person = $acc.displayName } elseif ($acc.emailAddress) { $Person = ($acc.emailAddress -split '@')[0] }
  } catch {}
}
if (-not $Person) { $Person = $env:USERNAME }
$UserTag = (($Person -replace '[\\/:*?"<>|\x00-\x1f]', '_') -replace '\s+', '_').Trim('.', '_')
if (-not $UserTag) { $UserTag = 'user' }

# --- claude.ai chats (they live in the cloud, only a manual export can be archived) ---
$ChatsPeriod = 172800   # remind every 2 days
$NowTs = [DateTimeOffset]::Now.ToUnixTimeSeconds()
function Num($file) { $v = ReadState $file; if ($v -match '^\d+$') { return [long]$v } return [long]0 }
function Put($file, $value) { [IO.File]::WriteAllText((Join-Path $State $file), [string]$value) }

function Chats-Due {
  $picked = Num 'chats-picked'; $reminded = Num 'chats-reminded'
  if ($picked -eq 0 -and $reminded -eq 0) { $reminded = $NowTs - $ChatsPeriod + 3600; Put 'chats-reminded' $reminded }  # first reminder in 1 hour
  return ([math]::Max($picked, $reminded) + $ChatsPeriod)
}

function Pick-Export {
  try { $dl = (New-Object -ComObject Shell.Application).NameSpace('shell:Downloads').Self.Path } catch { $dl = $null }
  if (-not $dl) { $dl = Join-Path $env:USERPROFILE 'Downloads' }
  if (-not (Test-Path $dl)) { return }
  $seen = Num 'chats-file-mtime'
  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $best = Get-ChildItem $dl -Filter '*.zip' -File -ErrorAction SilentlyContinue |
    Where-Object { $_.LastWriteTime -gt (Get-Date).AddDays(-30) -and ([DateTimeOffset]$_.LastWriteTime).ToUnixTimeSeconds() -gt $seen } |
    Sort-Object LastWriteTime -Descending | Where-Object {
      try { $z = [IO.Compression.ZipFile]::OpenRead($_.FullName); $ok = @($z.Entries | Where-Object { $_.Name -eq 'conversations.json' }).Count -gt 0; $z.Dispose(); $ok } catch { $false }
    } | Select-Object -First 1
  if (-not $best) { return }
  New-Item -ItemType Directory -Force -Path $ExportDir | Out-Null
  $outFile = Join-Path $ExportDir ("claude-chats-$UserTag-" + $best.LastWriteTime.ToString('yyyy-MM-dd_HH-mm') + '.zip')
  Copy-Item -Force $best.FullName "$outFile.part"; Move-Item -Force "$outFile.part" $outFile
  Get-ChildItem $ExportDir -Filter 'claude-chats-*.zip' | Where-Object { $_.Name -ne (Split-Path $outFile -Leaf) } | Remove-Item -Force
  Put 'chats-file-mtime' ([DateTimeOffset]$best.LastWriteTime).ToUnixTimeSeconds()
  Put 'chats-picked' $NowTs
  Remove-Item (Join-Path $State 'chats-requested') -Force -ErrorAction SilentlyContinue
  Log "picked claude.ai export $($best.FullName) -> $outFile"
  Notify 'Обычные чаты Claude добавлены в архив. Они попадут в следующий бэкап.'
}

if ($PickExport) { Pick-Export; exit 0 }
if ($ChatsRequested) { Put 'chats-requested' $NowTs; exit 0 }

if (-not $Now) {
  if (Test-Path (Join-Path $State 'paused')) { exit 0 }
  # Reminder to export claude.ai chats, every 2 days.
  if ($NowTs -ge (Chats-Due)) {
    Put 'chats-reminded' $NowTs
    Notify 'Обычные чаты claude.ai не попадают в автобэкап сами. Откройте Claude Backup и нажмите «Выгрузить обычные чаты», чтобы они были в архиве.'
  }
  # After the user asked claude.ai for an export, look for the downloaded file (for 7 days).
  if (($NowTs - (Num 'chats-requested')) -lt 604800) { Pick-Export }
  if ((ReadState 'last-slot') -eq $Slot) { exit 0 }
  if ($Slot -eq $Today) {
    # Pick a random time inside today's window once, then wait for it.
    $tf = Join-Path $State 'target'
    $t = @((ReadState 'target') -split ' ' | Where-Object { $_ })
    if ($t.Count -ne 3 -or $t[0] -ne $Slot -or $t[1] -ne $Window) {
      $t = @($Slot, $Window, [string](Get-Random -Minimum $FromMin -Maximum $ToMin))
      Put 'target' ($t -join ' ')
    }
    if ($NowMin -lt [int]$t[2]) { exit 0 }
  }
  # Slot is yesterday: the computer was off during the window, make the missed backup now.
}

# Only one backup at a time.
$LockPath = Join-Path $State 'running.lock'
# Exit code 2 = another backup is being made right now (the window tells the user to wait).
try { $lock = [IO.File]::Open($LockPath, 'OpenOrCreate', 'ReadWrite', 'None') } catch { Log 'another backup is running'; exit 2 }

$Tmp = Join-Path $env:TEMP ("claude-backup-" + [guid]::NewGuid().ToString('N'))
try {
  $Name = "claude-backup-$UserTag-" + $Started.ToString('yyyy-MM-dd_HH-mm')
  $Stage = Join-Path $Tmp ('claude-backup-' + $Started.ToString('yyyy-MM-dd_HH-mm'))  # folder inside the zip: Latin letters only
  New-Item -ItemType Directory -Force -Path $Stage | Out-Null
  Log "start $Name"

  # Never copied: logins, cookies, caches, big program files.
  $ExDirs = @('Cookies','Local Storage','Session Storage','IndexedDB','WebStorage','Partitions','Network',
    'Service Worker','Shared Dictionary','Cache','Code Cache','GPUCache','DawnCache','DawnGraphiteCache',
    'DawnWebGPUCache','ShaderCache','GrShaderCache','blob_storage','Crashpad','Dictionaries','sentry',
    'vm_bundles','claude-code','claude-code-vm')
  $ExFiles = @('.credentials.json','*credential*','*secret*','*.pem','*.key','.env','.env.*','Cookies',
    'Cookies-journal','Trust Tokens','Trust Tokens-journal','SharedStorage','SharedStorage-wal','*.lock')

  function Copy-Tree($src, $dst, $extraDirs, $extraFiles) {
    if (-not (Test-Path $src)) { return $false }
    $xd = @($ExDirs) + @($extraDirs)
    $xf = @($ExFiles) + @($extraFiles)
    # /R:0 /W:0 = skip files that are locked right now instead of waiting
    & robocopy.exe $src $dst /E /COPY:DT /R:0 /W:0 /NP /NFL /NDL /NJH /NJS /XJ /XD @xd /XF @xf | Out-Null
    return $true
  }

  $SecretKey = '(?i)(token|secret|password|passwd|api_?key|credential|cookie|oauth|session_?key|private_?key|^env$|^headers$|mcpServers)'
  $SecretValue = '(sk-ant-[A-Za-z0-9_\-]{10,}|\b(ghp|gho|ghu|ghs|github_pat)_[A-Za-z0-9_]{20,}|\bxox[abposr]-[A-Za-z0-9\-]{10,}|\bAKIA[0-9A-Z]{16}\b|Bearer\s+[A-Za-z0-9._\-]{20,})'

  function Clean($v) {
    if ($null -eq $v) { return $null }
    if ($v -is [System.Management.Automation.PSCustomObject]) {
      $o = [ordered]@{}
      foreach ($p in $v.PSObject.Properties) {
        $x = $p.Value
        if (($p.Name -match $SecretKey) -and ($x -is [string] -or $x -is [System.Management.Automation.PSCustomObject] -or $x -is [array])) {
          $o[$p.Name] = '[REMOVED]'
        } else { $o[$p.Name] = Clean $x }
      }
      return [pscustomobject]$o
    }
    if ($v -is [array]) { return ,@($v | ForEach-Object { Clean $_ }) }
    if ($v -is [string]) { return ($v -replace $SecretValue, '[REDACTED]') }
    return $v
  }

  function Save-Clean($in, $outFile) {
    try {
      $j = [IO.File]::ReadAllText($in) | ConvertFrom-Json
      $txt = (Clean $j) | ConvertTo-Json -Depth 100
      [IO.File]::WriteAllText($outFile, $txt, (New-Object Text.UTF8Encoding $false))
    } catch { Log "skip $in (could not clean): $_" }
  }

  $Included = @()
  # 1. Claude Code: all chats (projects\*.jsonl incl. token usage per message), history, todos, plans.
  $codeDst = Join-Path $Stage 'claude-code'
  $codeExDirs = @('ide','shell-snapshots','statsig','cache','debug','plugins','local','downloads') | ForEach-Object { Join-Path $ClaudeDir $_ }
  if (Copy-Tree $ClaudeDir $codeDst $codeExDirs @('settings.json','settings.local.json')) {
    $Included += "- claude-code: Claude Code chats and history ($ClaudeDir)"
    foreach ($f in 'settings.json','settings.local.json') {
      $src = Join-Path $ClaudeDir $f
      if (Test-Path $src) { Save-Clean $src (Join-Path $codeDst $f) }
    }
  }
  if (Test-Path $ClaudeJson) {
    New-Item -ItemType Directory -Force -Path $codeDst | Out-Null
    Save-Clean $ClaudeJson (Join-Path $codeDst 'claude.json')
  }

  # 2. Claude desktop app + Cowork sessions stored on this computer.
  $i = 0
  foreach ($dd in $DesktopDirs) {
    $dst = Join-Path $Stage ($(if ($i -eq 0) { 'claude-desktop' } else { "claude-desktop-$i" }))
    if (Copy-Tree $dd $dst @() @('config.json','claude_desktop_config.json')) {
      $Included += "- $(Split-Path $dst -Leaf): Claude desktop app and Cowork local data ($dd)"
      $cfg = Join-Path $dd 'claude_desktop_config.json'
      if (Test-Path $cfg) { Save-Clean $cfg (Join-Path $dst 'claude_desktop_config.json') }
    }
    $i++
  }

  # 3. Manual claude.ai export, if the user put it in the folder.
  if (Get-ChildItem $ExportDir -Force -ErrorAction SilentlyContinue) {
    Copy-Tree $ExportDir (Join-Path $Stage 'claude-ai-export') @() @() | Out-Null
    $Included += "- claude-ai-export: claude.ai chats exported by hand"
  }

  # Blank out well-known secret formats inside chat text.
  Get-ChildItem $Stage -Recurse -File -Include *.json, *.jsonl -ErrorAction SilentlyContinue |
    Where-Object { $_.Length -lt 200MB } | ForEach-Object {
      try {
        $t = [IO.File]::ReadAllText($_.FullName)
        if ($t -match $SecretValue) { [IO.File]::WriteAllText($_.FullName, ($t -replace $SecretValue, '[REDACTED]'), (New-Object Text.UTF8Encoding $false)) }
      } catch {}
    }

  $files = (Get-ChildItem $Stage -Recurse -File -ErrorAction SilentlyContinue | Measure-Object).Count
  $os = (Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue).Caption
  $info = @(
    'Claude backup',
    "Created:  $($Started.ToString('yyyy-MM-dd HH:mm:ss zzz'))",
    "User:     $env:USERNAME",
    "Computer: $env:COMPUTERNAME",
    "System:   $os",
    "Files:    $files",
    '', 'Included:') + $Included + @('',
    'Not included: passwords, login tokens, cookies, caches, program files.',
    'claude.ai web chats and Cowork cloud chats are only included if exported by hand',
    "into $ExportDir")
  [IO.File]::WriteAllLines((Join-Path $Stage 'backup-info.txt'), $info, (New-Object Text.UTF8Encoding $false))

  Add-Type -AssemblyName System.IO.Compression.FileSystem
  $Out = Join-Path $Dest "$Name.zip"
  $Part = "$Out.part"
  if (Test-Path $Part) { Remove-Item $Part -Force }
  [IO.Compression.ZipFile]::CreateFromDirectory($Stage, $Part, [IO.Compression.CompressionLevel]::Optimal, $true)
  Move-Item -Force $Part $Out
  Put 'last-slot' $Slot
  $sizeMb = (Get-Item $Out).Length / 1MB
  Log ("done $Out ({0:N1} MB, $files files)" -f $sizeMb)

  # Keep backups of the $KeepDays most recent days, delete older ones.
  $all = Get-ChildItem $Dest -Filter 'claude-backup-*.zip' | Where-Object { $_.Name -match '(\d{4}-\d{2}-\d{2})_\d{2}-\d{2}\.zip$' } |
    ForEach-Object { [pscustomobject]@{ File = $_; Day = ([regex]::Match($_.Name, '(\d{4}-\d{2}-\d{2})_\d{2}-\d{2}\.zip$')).Groups[1].Value } }
  $keepList = @($all | Select-Object -ExpandProperty Day -Unique | Sort-Object -Descending | Select-Object -First $KeepDays)
  $all | Where-Object { $keepList -notcontains $_.Day } | ForEach-Object {
    Remove-Item $_.File.FullName -Force; Log "deleted old $($_.File.FullName)"
  }
  $lines = Get-Content $Log -Tail 500 -ErrorAction SilentlyContinue
  if ($lines) { Set-Content -Path $Log -Value $lines -Encoding UTF8 }
  Write-Output $Out
  Notify ("Бэкап сохранён: $Name.zip ({0:N0} МБ)" -f [math]::Max(1, $sizeMb))
} catch {
  Log "FAILED: $_"
  Notify 'Бэкап не получился. Откройте «Claude Backup», там будет подсказка.' -Failed
  exit 1
} finally {
  if (Test-Path $Tmp) { Remove-Item $Tmp -Recurse -Force -ErrorAction SilentlyContinue }
  if ($lock) { $lock.Close() }
}
