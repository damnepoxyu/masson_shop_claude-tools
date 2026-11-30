# Claude Backup window for Windows 10/11 (built-in PowerShell 5.1 + WinForms, nothing to install).
# First start (from the downloaded folder): installs the app for this user (Start menu and desktop
# shortcuts, "Apps" entry for uninstalling, daily schedule), then opens the window.
#   panel.ps1             open the window (installs/updates first if started from the download)
#   panel.ps1 -Uninstall  remove Claude Backup (used by Settings > Apps)
# For automated tests: CB_TEST=1 answers every question with the first button,
# CB_SNAPSHOT=<file.png> draws the window into a picture and closes it.
param([switch]$Uninstall)
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$State = Join-Path $env:LOCALAPPDATA 'ClaudeBackup'
$AppDir = Join-Path $State 'app'
$Script = Join-Path $AppDir 'claude-backup.ps1'
$Icon = Join-Path $AppDir 'ClaudeBackup.ico'
$TaskName = 'Claude Backup'
$UninstallKey = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Uninstall\ClaudeBackup'
$DefaultDest = Join-Path $env:USERPROFILE 'ClaudeBackups'
$Title = 'Бэкап Claude'
$ChatsUrl = 'https://claude.ai/settings/data-privacy-controls'
$Version = '1.0'
$IsTest = $env:CB_TEST -eq '1'
$Snapshot = $env:CB_SNAPSHOT
$Wscript = Join-Path $env:WINDIR 'System32\wscript.exe'

function AppLog($m) {
  try { New-Item -ItemType Directory -Force -Path $State | Out-Null
        Add-Content -Path (Join-Path $State 'app.log') -Value ('{0} {1}' -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $m) -Encoding UTF8 } catch {}
}
function Msg($text, $buttons = 'OK', $icon = 'Information') {
  AppLog "dialog: $($text -replace '\s+', ' ')"
  if ($IsTest) { if ($buttons -match 'Yes') { return 'Yes' } return 'OK' }
  [System.Windows.Forms.MessageBox]::Show($text, $Title, $buttons, $icon)
}
function StateFile($n) { Join-Path $State $n }
function ReadState($n) { $p = StateFile $n; if (Test-Path -LiteralPath $p) { try { return [IO.File]::ReadAllText($p).Trim() } catch {} } return '' }
function WriteState($n, $v) { New-Item -ItemType Directory -Force -Path $State | Out-Null; [IO.File]::WriteAllText((StateFile $n), [string]$v) }
function NumState($n) { $v = ReadState $n; if ($v -match '^\d+$') { return [long]$v } return [long]0 }
function Dest { $d = ReadState 'dest'; if ($d) { return $d } return $DefaultDest }
function Window { $w = ReadState 'window'; if ($w -match '^([01]\d|2[0-3]):[0-5]\d-([01]\d|2[0-3]):[0-5]\d$') { return $w } return '18:00-22:00' }
function PsArgs($file, $extra) { '-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}" {1}' -f $file, $extra }
# Scheduled task and shortcuts start the scripts through launch.vbs, so no console window ever flashes.
function VbsArgs($ps1, $extra) { ('"{0}" {1} {2}' -f (Join-Path $AppDir 'launch.vbs'), $ps1, $extra).Trim() }

# ---------------- install / uninstall ----------------
function Shortcut($path) {
  $s = (New-Object -ComObject WScript.Shell).CreateShortcut($path)
  $s.TargetPath = $Wscript
  $s.Arguments = VbsArgs 'panel.ps1' ''
  $s.WorkingDirectory = $AppDir
  $s.IconLocation = "$Icon,0"
  $s.Description = 'Бэкап Claude'
  $s.Save()
}

function Detect-Name {
  $n = ReadState 'name'; if ($n) { return $n }
  $cj = Join-Path $env:USERPROFILE '.claude.json'
  if (Test-Path $cj) {
    try {
      $acc = ([IO.File]::ReadAllText($cj) | ConvertFrom-Json).oauthAccount
      if ($acc.displayName) { return $acc.displayName }
      if ($acc.emailAddress) { return ($acc.emailAddress -split '@')[0] }
    } catch {}
  }
  return $env:USERNAME
}

function Ask-Text($question, $value) {
  $f = New-Object System.Windows.Forms.Form
  $f.Text = $Title; $f.StartPosition = 'CenterScreen'; $f.FormBorderStyle = 'FixedDialog'
  $f.MaximizeBox = $false; $f.MinimizeBox = $false; $f.TopMost = $true
  $f.ClientSize = New-Object System.Drawing.Size(400, 140); $f.Font = New-Object System.Drawing.Font('Segoe UI', 10)
  $l = New-Object System.Windows.Forms.Label; $l.Text = $question
  $l.Location = New-Object System.Drawing.Point(14, 12); $l.Size = New-Object System.Drawing.Size(372, 44); $f.Controls.Add($l)
  $t = New-Object System.Windows.Forms.TextBox; $t.Text = $value
  $t.Location = New-Object System.Drawing.Point(14, 58); $t.Size = New-Object System.Drawing.Size(372, 28); $f.Controls.Add($t)
  $ok = New-Object System.Windows.Forms.Button; $ok.Text = 'Сохранить'; $ok.DialogResult = 'OK'
  $ok.Location = New-Object System.Drawing.Point(150, 98); $ok.Size = New-Object System.Drawing.Size(116, 32); $f.Controls.Add($ok)
  $c = New-Object System.Windows.Forms.Button; $c.Text = 'Отмена'; $c.DialogResult = 'Cancel'
  $c.Location = New-Object System.Drawing.Point(272, 98); $c.Size = New-Object System.Drawing.Size(114, 32); $f.Controls.Add($c)
  $f.AcceptButton = $ok; $f.CancelButton = $c
  if ($IsTest) { return $value }
  if ($f.ShowDialog() -ne 'OK') { return $null }
  return $t.Text.Trim()
}

function Install-App {
  New-Item -ItemType Directory -Force -Path $AppDir, (Dest) | Out-Null
  if ($Here.TrimEnd('\') -ne $AppDir.TrimEnd('\')) {
    foreach ($f in 'panel.ps1', 'claude-backup.ps1', 'launch.vbs', 'ClaudeBackup.ico', 'ClaudeBackup.png') { Copy-Item -Force (Join-Path $Here $f) (Join-Path $AppDir $f) }
  }

  # Schedule: checks every 10 minutes and at sign-in; the script decides when to make the one backup a day.
  $action = New-ScheduledTaskAction -Execute $Wscript -Argument (VbsArgs 'claude-backup.ps1' '') -WorkingDirectory $AppDir
  $user = "$env:USERDOMAIN\$env:USERNAME"
  $every10 = New-ScheduledTaskTrigger -Daily -At '00:00'
  $every10.Repetition = (New-ScheduledTaskTrigger -Once -At '00:00' -RepetitionInterval (New-TimeSpan -Minutes 10) `
    -RepetitionDuration (New-TimeSpan -Hours 23 -Minutes 59)).Repetition
  $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Hours 2) -MultipleInstances IgnoreNew
  $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
  Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger @($every10, (New-ScheduledTaskTrigger -AtLogOn -User $user)) `
    -Settings $settings -Principal $principal -Description 'Бэкап Claude: раз в сутки в выбранный промежуток времени' -Force | Out-Null

  # Shortcuts
  Shortcut (Join-Path ([Environment]::GetFolderPath('Programs')) 'Claude Backup.lnk')
  Shortcut (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Claude Backup.lnk')

  # Settings > Apps entry with "Uninstall"
  New-Item -Path $UninstallKey -Force | Out-Null
  $vals = @{
    DisplayName = 'Claude Backup'; DisplayVersion = $Version; Publisher = 'Claude Backup'; DisplayIcon = $Icon
    InstallLocation = $AppDir; UninstallString = '"{0}" {1}' -f $Wscript, (VbsArgs 'panel.ps1' '-Uninstall')
  }
  foreach ($k in $vals.Keys) { New-ItemProperty -Path $UninstallKey -Name $k -Value $vals[$k] -PropertyType String -Force | Out-Null }
  foreach ($k in 'NoModify', 'NoRepair') { New-ItemProperty -Path $UninstallKey -Name $k -Value 1 -PropertyType DWord -Force | Out-Null }
}

function Uninstall-App {
  if ((Msg "Удалить Claude Backup с этого компьютера?`r`n`r`nАвтобэкап перестанет работать. Уже сделанные бэкапы останутся в папке:`r`n$(Dest)" 'YesNo' 'Question') -ne 'Yes') { return }
  $dest = Dest
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
  Remove-Item (Join-Path ([Environment]::GetFolderPath('Programs')) 'Claude Backup.lnk') -Force -ErrorAction SilentlyContinue
  Remove-Item (Join-Path ([Environment]::GetFolderPath('Desktop')) 'Claude Backup.lnk') -Force -ErrorAction SilentlyContinue
  Remove-Item $UninstallKey -Recurse -Force -ErrorAction SilentlyContinue
  Remove-Item $State -Recurse -Force -ErrorAction SilentlyContinue
  if (Test-Path $State) { Start-Sleep -Seconds 2; Remove-Item $State -Recurse -Force -ErrorAction SilentlyContinue }
  Msg "Claude Backup удалён.`r`n`r`nБэкапы остались в папке:`r`n$dest`r`nЕё можно удалить вручную, если она больше не нужна." | Out-Null
}

AppLog "start from $Here (uninstall=$Uninstall test=$IsTest)"
if ($Uninstall) { Uninstall-App; exit 0 }

try {
  $installed = (Test-Path $Script) -and ($null -ne (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue))
  $fromDownload = ($Here.TrimEnd('\') -ne $AppDir.TrimEnd('\'))
  if (-not $installed -or $fromDownload) {
    if (-not $installed) {
      $r = Msg ("Установить Claude Backup?`r`n`r`nРаз в день, вечером, приложение будет само сохранять полный бэкап Claude в папку ClaudeBackups. В меню «Пуск» и на рабочем столе появится ярлык «Claude Backup».") 'YesNo' 'Question'
      if ($r -ne 'Yes') { exit 0 }
      $n = Ask-Text 'Как вас подписывать в названии файла бэкапа?' (Detect-Name)
      WriteState 'name' $(if ($n) { $n } else { Detect-Name })
    }
    Install-App
    if (-not $installed) {
      Msg "Готово! Claude Backup установлен.`r`n`r`nТеперь его можно открывать ярлыком «Claude Backup» в меню «Пуск» или на рабочем столе. Скачанную папку можно удалить." | Out-Null
    }
    Start-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue
  }
} catch {
  AppLog "install failed: $_"
  Msg ("Не получилось установить Claude Backup.`r`n`r`n$_`r`n`r`nСделайте снимок экрана этого окна и отправьте тому, кто помогает с настройкой.") 'OK' 'Error' | Out-Null
  exit 1
}

# ---------------- window ----------------
# Only one window at a time: a second start just brings the open window to the front.
$mutex = New-Object System.Threading.Mutex($false, 'Local\ClaudeBackupWindow')
$haveMutex = $false
try { $haveMutex = $mutex.WaitOne(0) } catch [System.Threading.AbandonedMutexException] { $haveMutex = $true }
if (-not $haveMutex) {
  AppLog 'already open, bringing the window to the front'
  try { Add-Type -AssemblyName Microsoft.VisualBasic; [Microsoft.VisualBasic.Interaction]::AppActivate($Title) } catch {}
  exit 0
}
$ORANGE = [System.Drawing.Color]::FromArgb(201, 100, 66)
$GREEN = [System.Drawing.Color]::FromArgb(15, 157, 88)
$AMBER = [System.Drawing.Color]::FromArgb(230, 140, 0)
$GRAY = [System.Drawing.Color]::FromArgb(95, 95, 95)
$LINK = [System.Drawing.Color]::FromArgb(0, 95, 184)
$UI = New-Object System.Drawing.Font('Segoe UI', 10)
$UIB = New-Object System.Drawing.Font('Segoe UI Semibold', 10)
$GLYPH = New-Object System.Drawing.Font('Segoe MDL2 Assets', 13)

$form = New-Object System.Windows.Forms.Form
$form.Text = $Title
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedSingle'
$form.MaximizeBox = $false
$form.ClientSize = New-Object System.Drawing.Size(500, 640)
$form.Font = $UI
$form.BackColor = [System.Drawing.Color]::FromArgb(243, 243, 243)
try { $form.Icon = New-Object System.Drawing.Icon($Icon) } catch {}

function New-Label($parent, $text, $x, $y, $w, $h, $font = $UI, $color = $null) {
  $l = New-Object System.Windows.Forms.Label
  $l.Text = $text; $l.Location = New-Object System.Drawing.Point($x, $y); $l.Size = New-Object System.Drawing.Size($w, $h)
  $l.Font = $font; $l.AutoEllipsis = $true; $l.BackColor = [System.Drawing.Color]::Transparent
  if ($color) { $l.ForeColor = $color }
  $parent.Controls.Add($l); return $l
}
function New-Card($y, $h) {
  $p = New-Object System.Windows.Forms.Panel
  $p.Location = New-Object System.Drawing.Point(16, $y); $p.Size = New-Object System.Drawing.Size(468, $h)
  $p.BackColor = [System.Drawing.Color]::White
  $p.Add_Paint({ param($s, $e)
    $pen = New-Object System.Drawing.Pen([System.Drawing.Color]::FromArgb(225, 225, 225))
    $e.Graphics.DrawRectangle($pen, 0, 0, $s.Width - 1, $s.Height - 1)
    foreach ($ly in $s.Tag) { $e.Graphics.DrawLine($pen, 12, $ly, $s.Width - 12, $ly) }
  })
  $p.Tag = @()
  $form.Controls.Add($p); return $p
}
function New-Row($card, $y, $glyphChar, $name, $linkText, $onClick) {
  if ($y -gt 0) { $card.Tag = @($card.Tag) + $y }
  New-Label $card $glyphChar 12 ($y + 10) 26 24 $GLYPH $ORANGE | Out-Null
  New-Label $card $name 44 ($y + 11) 128 22 $UI $GRAY | Out-Null
  $v = New-Label $card '' 174 ($y + 11) $(if ($linkText) { 196 } else { 280 }) 22 $UIB
  if ($linkText) {
    $ll = New-Object System.Windows.Forms.LinkLabel
    $ll.Text = $linkText; $ll.TextAlign = 'MiddleRight'; $ll.LinkColor = $LINK; $ll.ActiveLinkColor = $LINK
    $ll.LinkBehavior = 'HoverUnderline'; $ll.Location = New-Object System.Drawing.Point(372, ($y + 10)); $ll.Size = New-Object System.Drawing.Size(84, 24)
    $ll.Add_LinkClicked($onClick); $card.Controls.Add($ll)
  }
  return $v
}
function Glyph-Image($char, $color) {
  $bmp = New-Object System.Drawing.Bitmap(22, 22)
  $g = [System.Drawing.Graphics]::FromImage($bmp)
  $g.TextRenderingHint = 'AntiAliasGridFit'
  $g.DrawString($char, (New-Object System.Drawing.Font('Segoe MDL2 Assets', 12)), (New-Object System.Drawing.SolidBrush($color)), 1, 3)
  $g.Dispose(); return $bmp
}

# Header
$logo = New-Object System.Windows.Forms.PictureBox
$logo.Location = New-Object System.Drawing.Point(20, 16); $logo.Size = New-Object System.Drawing.Size(60, 60); $logo.SizeMode = 'Zoom'
try { $logo.Image = [System.Drawing.Image]::FromFile((Join-Path $AppDir 'ClaudeBackup.png')) } catch {}
$form.Controls.Add($logo)
$dot = New-Object System.Windows.Forms.Label
$dot.Location = New-Object System.Drawing.Point(94, 24); $dot.Size = New-Object System.Drawing.Size(24, 24)
$dot.Font = New-Object System.Drawing.Font('Segoe MDL2 Assets', 10); $dot.ForeColor = [System.Drawing.Color]::White; $dot.TextAlign = 'MiddleCenter'
$gp = New-Object System.Drawing.Drawing2D.GraphicsPath; $gp.AddEllipse(0, 0, 24, 24); $dot.Region = New-Object System.Drawing.Region($gp)
$form.Controls.Add($dot)
$hdrTitle = New-Label $form '' 124 18 360 34 (New-Object System.Drawing.Font('Segoe UI Semibold', 15))
$subtitle = New-Label $form '' 94 52 390 22 $UI $GRAY

# Card 1: last / next
$c1 = New-Card 92 88
$vLast = New-Row $c1 0 ([char]0xE7B8) 'Последний бэкап' 'Показать' {
  $f = Get-ChildItem (Dest) -Filter 'claude-backup-*.zip' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if ($f) { Start-Process explorer.exe "/select,`"$($f.FullName)`"" } else { Msg 'Бэкапов пока нет. Нажмите «Сделать бэкап сейчас».' | Out-Null }
}
$vNext = New-Row $c1 44 ([char]0xE72A) 'Следующий' $null $null

# Card 2: settings
$c2 = New-Card 192 176
$vWindow = New-Row $c2 0 ([char]0xE823) 'Время бэкапа' 'Изменить' { Ask-Window; Refresh-UI }
$vFolder = New-Row $c2 44 ([char]0xE8B7) 'Папка' 'Изменить' {
  $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
  $dlg.Description = 'Куда сохранять бэкапы Claude'; $dlg.SelectedPath = (Dest)
  if ($dlg.ShowDialog() -eq 'OK' -and $dlg.SelectedPath) { WriteState 'dest' $dlg.SelectedPath }
  Refresh-UI
}
$vName = New-Row $c2 88 ([char]0xE77B) 'Чей бэкап' 'Изменить' {
  $n = Ask-Text 'Это имя пишется в названии файла бэкапа.' (Detect-Name)
  if ($n) { WriteState 'name' $n }
  Refresh-UI
}
New-Row $c2 132 ([char]0xE7E8) 'Автобэкап' $null $null | ForEach-Object { $_.Text = 'Делать бэкап сам каждый день'; $_.Width = 230 }
$toggle = New-Object System.Windows.Forms.Panel
$toggle.Location = New-Object System.Drawing.Point(412, 143); $toggle.Size = New-Object System.Drawing.Size(42, 22); $toggle.Cursor = 'Hand'
$toggle.Add_Paint({ param($s, $e)
  $g = $e.Graphics; $g.SmoothingMode = 'AntiAlias'
  $on = -not (Test-Path (StateFile 'paused'))
  $p = New-Object System.Drawing.Drawing2D.GraphicsPath
  $p.AddArc(0, 0, 20, 20, 90, 180); $p.AddArc(20, 0, 20, 20, 270, 180); $p.CloseFigure()
  $g.FillPath((New-Object System.Drawing.SolidBrush($(if ($on) { $LINK } else { [System.Drawing.Color]::FromArgb(160, 160, 160) }))), $p)
  $g.FillEllipse([System.Drawing.Brushes]::White, $(if ($on) { 24 } else { 4 }), 4, 12, 12)
})
$toggle.Add_Click({
  if (Test-Path (StateFile 'paused')) { Remove-Item (StateFile 'paused') -Force } else { WriteState 'paused' '1' }
  Refresh-UI
})
$c2.Controls.Add($toggle)
$toggle.BringToFront()

# Card 3: claude.ai chats
$c3 = New-Card 382 124
$vChats = New-Row $c3 0 ([char]0xE8BD) 'Обычные чаты' $null $null
$c3.Tag = @(44)
New-Label $c3 ([char]0xE916) 12 56 26 24 $GLYPH $GRAY | Out-Null
$timerLabel = New-Label $c3 '' 44 57 220 22 $UI $GRAY
$bChats = New-Object System.Windows.Forms.Button
$bChats.Text = 'Выгрузить обычные чаты'; $bChats.Location = New-Object System.Drawing.Point(262, 51); $bChats.Size = New-Object System.Drawing.Size(194, 32)
$bChats.Add_Click({
  Start-Process powershell.exe -WindowStyle Hidden -ArgumentList (PsArgs $Script '-ChatsRequested') -Wait
  Start-Process $ChatsUrl
  Msg "В браузере откроются настройки claude.ai.`r`n`r`n1. Нажмите «Export data» (Экспорт данных).`r`n2. Через некоторое время придёт письмо со ссылкой. Скачайте по ней файл.`r`n3. Больше ничего делать не нужно: Claude Backup сам найдёт файл в «Загрузках» и положит его в архив." | Out-Null
  Refresh-UI
})
$c3.Controls.Add($bChats)
New-Label $c3 'Чаты с сайта claude.ai хранятся в облаке Anthropic и в автобэкап сами не попадают. Их нужно выгружать вручную, приложение напомнит раз в 2 дня.' 12 88 444 34 (New-Object System.Drawing.Font('Segoe UI', 8.5)) $GRAY | Out-Null

# Main buttons
$bNow = New-Object System.Windows.Forms.Button
$bNow.Location = New-Object System.Drawing.Point(16, 520); $bNow.Size = New-Object System.Drawing.Size(468, 48)
$bNow.FlatStyle = 'Flat'; $bNow.FlatAppearance.BorderSize = 0; $bNow.BackColor = $ORANGE; $bNow.ForeColor = [System.Drawing.Color]::White
$bNow.Font = New-Object System.Drawing.Font('Segoe UI Semibold', 12); $bNow.Text = '  Сделать бэкап сейчас'
$bNow.Image = Glyph-Image ([char]0xE896) ([System.Drawing.Color]::White); $bNow.TextImageRelation = 'ImageBeforeText'
$form.Controls.Add($bNow)
$bOpen = New-Object System.Windows.Forms.Button
$bOpen.Location = New-Object System.Drawing.Point(16, 578); $bOpen.Size = New-Object System.Drawing.Size(468, 40)
$bOpen.FlatStyle = 'Flat'; $bOpen.FlatAppearance.BorderColor = [System.Drawing.Color]::FromArgb(208, 208, 208); $bOpen.BackColor = [System.Drawing.Color]::White
$bOpen.Text = '  Открыть папку с бэкапами'; $bOpen.Image = Glyph-Image ([char]0xE8B7) ([System.Drawing.Color]::Black); $bOpen.TextImageRelation = 'ImageBeforeText'
$bOpen.Add_Click({ $d = Dest; New-Item -ItemType Directory -Force -Path $d | Out-Null; Start-Process explorer.exe "`"$d`"" })
$form.Controls.Add($bOpen)

function Ask-Window {
  $f = New-Object System.Windows.Forms.Form
  $f.Text = $Title; $f.StartPosition = 'CenterParent'; $f.FormBorderStyle = 'FixedDialog'
  $f.MaximizeBox = $false; $f.MinimizeBox = $false
  $f.ClientSize = New-Object System.Drawing.Size(400, 190); $f.Font = $UI
  $l = New-Object System.Windows.Forms.Label
  $l.Text = 'В какой промежуток делать бэкап? Он сделается один раз в случайное время внутри. Если компьютер был выключен всё это время, бэкап сделается сразу при включении.'
  $l.Location = New-Object System.Drawing.Point(12, 10); $l.Size = New-Object System.Drawing.Size(376, 64); $f.Controls.Add($l)
  $from, $to = (Window) -split '-'
  $pickers = @()
  foreach ($pair in @(@(36, $from), @(182, $to))) {
    $p = New-Object System.Windows.Forms.DateTimePicker
    $p.Format = 'Custom'; $p.CustomFormat = 'HH:mm'; $p.ShowUpDown = $true
    $p.Value = [datetime]::Today.Add([TimeSpan]::Parse($pair[1]))
    $p.Location = New-Object System.Drawing.Point($pair[0], 92); $p.Size = New-Object System.Drawing.Size(100, 28)
    $f.Controls.Add($p); $pickers += $p
  }
  New-Label $f 'с' 12 95 20 24 | Out-Null
  New-Label $f 'до' 150 95 28 24 | Out-Null
  $ok = New-Object System.Windows.Forms.Button; $ok.Text = 'Сохранить'; $ok.DialogResult = 'OK'
  $ok.Location = New-Object System.Drawing.Point(150, 144); $ok.Size = New-Object System.Drawing.Size(120, 32); $f.Controls.Add($ok)
  $c = New-Object System.Windows.Forms.Button; $c.Text = 'Отмена'; $c.DialogResult = 'Cancel'
  $c.Location = New-Object System.Drawing.Point(278, 144); $c.Size = New-Object System.Drawing.Size(110, 32); $f.Controls.Add($c)
  $f.AcceptButton = $ok; $f.CancelButton = $c
  if ($f.ShowDialog($form) -ne 'OK') { return }
  $a = $pickers[0].Value.ToString('HH:mm'); $b = $pickers[1].Value.ToString('HH:mm')
  if ($b -le $a) { Msg 'Время «до» должно быть позже времени «с», в пределах одних суток. Например: с 18:00 до 22:00.' 'OK' 'Warning' | Out-Null; return }
  WriteState 'window' "$a-$b"
}

function Day-Text($dt) {
  $t = $dt.ToString('HH:mm')
  if ($dt.Date -eq (Get-Date).Date) { return "Сегодня в $t" }
  if ($dt.Date -eq (Get-Date).Date.AddDays(-1)) { return "Вчера в $t" }
  return $dt.ToString('dd.MM.yyyy') + " в $t"
}

$script:proc = $null
$script:chatsDue = 0

function Refresh-UI {
  $paused = Test-Path (StateFile 'paused')
  $running = $null -ne $script:proc
  $now = Get-Date
  $from, $to = (Window) -split '-'
  $today = $now.ToString('yyyy-MM-dd')
  $slot = if ($now.ToString('HH:mm') -ge $from) { $today } else { $now.AddDays(-1).ToString('yyyy-MM-dd') }
  $done = (ReadState 'last-slot') -eq $slot

  $dot.BackColor = if ($paused) { $AMBER } else { $GREEN }
  $dot.Text = if ($paused) { [string][char]0xE769 } else { [string][char]0xE73E }
  $hdrTitle.Text = if ($paused) { 'Автобэкап на паузе' } else { 'Автобэкап включён' }
  $subtitle.Text = if ($running) { 'Сейчас делается бэкап…' } elseif ($paused) { 'Бэкапы сами не делаются. Включите переключатель «Автобэкап».' } elseif ($done) { 'Сегодняшний бэкап уже сделан' } else { 'Сегодняшний бэкап ещё впереди' }

  $f = Get-ChildItem (Dest) -Filter 'claude-backup-*.zip' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
  $vLast.Text = if ($f) { '{0} · {1:N0} МБ' -f (Day-Text $f.LastWriteTime), [math]::Max(1, $f.Length / 1MB) } else { 'Ещё не было' }
  $vNext.Text = if ($paused) { 'Не будет, пока на паузе' } elseif ($done) { $(if ($slot -eq $today) { "Завтра, $from–$to" } else { "Сегодня, $from–$to" }) } elseif ($slot -eq $today) { "Сегодня до $to" } else { 'В ближайшие 10 минут' }
  $vWindow.Text = "Каждый день $from–$to"
  $vFolder.Text = Split-Path (Dest) -Leaf
  $vName.Text = Detect-Name
  $toggle.Invalidate()

  $picked = NumState 'chats-picked'; $reminded = NumState 'chats-reminded'
  $nowTs = [DateTimeOffset]::Now.ToUnixTimeSeconds()
  $script:chatsDue = if ($picked -eq 0 -and $reminded -eq 0) { $nowTs + 3600 } else { [math]::Max($picked, $reminded) + 172800 }
  $vChats.Text = if ($picked -gt 0) { 'В архиве с ' + (Day-Text ([DateTimeOffset]::FromUnixTimeSeconds($picked).LocalDateTime)).Replace('Сегодня в', 'сегодня,').Replace('Вчера в', 'вчера,') } else { 'Ещё не выгружались' }
  Update-Timer
}

function Update-Timer {
  $left = $script:chatsDue - [DateTimeOffset]::Now.ToUnixTimeSeconds()
  if ($left -le 0) { $timerLabel.Text = 'Пора выгрузить чаты'; $timerLabel.ForeColor = $ORANGE; return }
  $ts = [TimeSpan]::FromSeconds($left)
  $timerLabel.ForeColor = $GRAY
  $timerLabel.Text = 'Напоминание через ' + $(if ($ts.Days -gt 0) { "$($ts.Days) д " } else { '' }) + $ts.ToString('hh\:mm\:ss')
}

$bNow.Add_Click({
  if ($script:proc) { return }
  AppLog 'backup now'
  $script:proc = Start-Process powershell.exe -WindowStyle Hidden -PassThru -ArgumentList (PsArgs $Script '-Now')
  $bNow.Enabled = $false; $bNow.Text = '  Делаю бэкап…'
  Refresh-UI
})

$ticks = 0
$timer = New-Object System.Windows.Forms.Timer
$timer.Interval = 1000
$timer.Add_Tick({
  $script:ticks++
  if ($script:proc -and $script:proc.HasExited) {
    $code = $script:proc.ExitCode; $script:proc = $null
    AppLog "backup now finished, code $code"
    $bNow.Enabled = $true; $bNow.Text = '  Сделать бэкап сейчас'
    Refresh-UI
    $f = Get-ChildItem (Dest), $DefaultDest -Filter 'claude-backup-*.zip' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($code -eq 2) {
      Msg 'Бэкап уже делается в фоне по расписанию. Подождите пару минут, потом посмотрите «Последний бэкап».' | Out-Null
    } elseif ($code -eq 0 -and $f) {
      if ((Msg "Бэкап готов:`r`n$($f.Name)`r`n`r`nПоказать файл?" 'YesNo') -eq 'Yes') { Start-Process explorer.exe "/select,`"$($f.FullName)`"" }
    } else {
      Msg "Не получилось сделать бэкап.`r`nПодробности в файле:`r`n$State\backup.log`r`n`r`nОтправьте этот файл тому, кто помогает с настройкой." 'OK' 'Error' | Out-Null
    }
  }
  if ($script:ticks % 30 -eq 0) {
    if ((NumState 'chats-requested') -gt 0) { Start-Process powershell.exe -WindowStyle Hidden -ArgumentList (PsArgs $Script '-PickExport') }
    Refresh-UI
  } else { Update-Timer }
})
$timer.Start()

$form.Add_Shown({
  AppLog 'window shown'
  $form.Activate()
  if ($Snapshot) {
    $form.Refresh()
    $bmp = New-Object System.Drawing.Bitmap($form.Width, $form.Height)
    $form.DrawToBitmap($bmp, (New-Object System.Drawing.Rectangle(0, 0, $form.Width, $form.Height)))
    $bmp.Save($Snapshot, [System.Drawing.Imaging.ImageFormat]::Png); $bmp.Dispose()
    try {
      $b = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
      $scr = New-Object System.Drawing.Bitmap($b.Width, $b.Height)
      $g = [System.Drawing.Graphics]::FromImage($scr); $g.CopyFromScreen($b.Location, [System.Drawing.Point]::Empty, $b.Size); $g.Dispose()
      $scr.Save(($Snapshot -replace '\.png$', '-screen.png'), [System.Drawing.Imaging.ImageFormat]::Png); $scr.Dispose()
    } catch { AppLog "screen capture failed: $_" }
    $form.Close()
  }
})

try {
  Refresh-UI
  [void]$form.ShowDialog()
} catch {
  AppLog "window error: $_"
  Msg ("Ошибка в окне Claude Backup:`r`n`r`n$_") 'OK' 'Error' | Out-Null
} finally {
  AppLog 'window closed'
  try { $mutex.ReleaseMutex() } catch {}
}
