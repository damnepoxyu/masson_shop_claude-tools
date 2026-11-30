# Claude backup for Windows 10/11 (built-in PowerShell 5.1, nothing to install).
# Packs Claude Code (%USERPROFILE%\.claude) and Claude desktop / Cowork local data into one
# dated zip in %USERPROFILE%\ClaudeBackups. Passwords, login tokens and cookies are left out.
#
#   claude-backup.ps1        scheduled run: only if this evening's (or a missed previous
#                            evening's) backup is not done yet
#   claude-backup.ps1 -Now   make a backup right now
param([switch]$Now)
$ErrorActionPreference = 'Continue'

$KeepDays = 3        # keep backups of the 3 most recent days
$EveningHour = 18    # a new day's backup is due from 18:00 (tries at 18, 20, 22, else next morning)
$State = Join-Path $env:LOCALAPPDATA 'ClaudeBackup'
$DefaultDest = Join-Path $env:USERPROFILE 'ClaudeBackups'
$DestFile = Join-Path $State 'dest'
$Dest = if ($env:CLAUDE_BACKUP_DIR) { $env:CLAUDE_BACKUP_DIR }
        elseif ((Test-Path $DestFile) -and (Get-Content $DestFile -Raw -Encoding UTF8).Trim()) { (Get-Content $DestFile -Raw -Encoding UTF8).Trim() }
        else { $DefaultDest }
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

# Claude desktop data: normal install, or Microsoft Store (MSIX) install.
$DesktopDirs = @()
$d = Join-Path $env:APPDATA 'Claude'
if (Test-Path $d) { $DesktopDirs += $d }
Get-ChildItem (Join-Path $env:LOCALAPPDATA 'Packages') -Directory -Filter '*Claude*' -ErrorAction SilentlyContinue | ForEach-Object {
  $p = Join-Path $_.FullName 'LocalCache\Roaming\Claude'
  if (Test-Path $p) { $DesktopDirs += $p }
}

$now = Get-Date
$Slot = if ($now.Hour -ge $EveningHour) { $now.ToString('yyyy-MM-dd') } else { $now.AddDays(-1).ToString('yyyy-MM-dd') }
$SlotFile = Join-Path $State 'last-slot'
if (-not $Now) {
  if (Test-Path (Join-Path $State 'paused')) { exit 0 }
  if ((Test-Path $SlotFile) -and ((Get-Content $SlotFile -Raw).Trim() -eq $Slot)) { exit 0 }
}

# Only one backup at a time.
$LockPath = Join-Path $State 'running.lock'
try { $lock = [IO.File]::Open($LockPath, 'OpenOrCreate', 'ReadWrite', 'None') } catch { exit 0 }

$Tmp = Join-Path $env:TEMP ("claude-backup-" + [guid]::NewGuid().ToString('N'))
try {
  # Name in the file: the name chosen at install, else the Claude account name, else the Windows user name.
  $NameFile = Join-Path $State 'name'
  $Person = if (Test-Path $NameFile) { (Get-Content $NameFile -Raw -Encoding UTF8).Trim() } else { '' }
  if (-not $Person -and (Test-Path $ClaudeJson)) {
    try {
      $acc = ([IO.File]::ReadAllText($ClaudeJson) | ConvertFrom-Json).oauthAccount
      if ($acc.displayName) { $Person = $acc.displayName } elseif ($acc.emailAddress) { $Person = ($acc.emailAddress -split '@')[0] }
    } catch {}
  }
  if (-not $Person) { $Person = $env:USERNAME }
  $UserTag = (($Person -replace '[\\/:*?"<>|\x00-\x1f]', '_') -replace '\s+', '_')
  $Name = "claude-backup-$UserTag-" + $now.ToString('yyyy-MM-dd_HH-mm')
  $Stage = Join-Path $Tmp $Name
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

  function Save-Clean($in, $out) {
    try {
      $j = [IO.File]::ReadAllText($in) | ConvertFrom-Json
      $txt = (Clean $j) | ConvertTo-Json -Depth 100
      [IO.File]::WriteAllText($out, $txt, (New-Object Text.UTF8Encoding $false))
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
    "Created:  $($now.ToString('yyyy-MM-dd HH:mm:ss zzz'))",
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
  Set-Content -Path $SlotFile -Value $Slot -Encoding ASCII
  Log ("done $Out ({0:N1} MB, $files files)" -f ((Get-Item $Out).Length / 1MB))

  # Keep backups of the $KeepDays most recent days, delete older ones.
  $all = Get-ChildItem $Dest -Filter 'claude-backup-*.zip' | Where-Object { $_.Name -match '(\d{4}-\d{2}-\d{2})_\d{2}-\d{2}\.zip$' } |
    ForEach-Object { [pscustomobject]@{ File = $_; Day = ([regex]::Match($_.Name, '(\d{4}-\d{2}-\d{2})_\d{2}-\d{2}\.zip$')).Groups[1].Value } }
  $keepDays = @($all | Select-Object -ExpandProperty Day -Unique | Sort-Object -Descending | Select-Object -First $KeepDays)
  $all | Where-Object { $keepDays -notcontains $_.Day } | ForEach-Object {
    Remove-Item $_.File.FullName -Force; Log "deleted old $($_.File.FullName)"
  }
  $lines = Get-Content $Log -Tail 500 -ErrorAction SilentlyContinue
  if ($lines) { Set-Content -Path $Log -Value $lines -Encoding UTF8 }
  Write-Output $Out
} catch {
  Log "FAILED: $_"
  exit 1
} finally {
  if (Test-Path $Tmp) { Remove-Item $Tmp -Recurse -Force -ErrorAction SilentlyContinue }
  if ($lock) { $lock.Close() }
}
