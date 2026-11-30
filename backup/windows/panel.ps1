# Панель управления бэкапом Claude для Windows 10/11. Запускается через "Claude Backup.bat".
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$State = Join-Path $env:LOCALAPPDATA 'ClaudeBackup'
$Bin = Join-Path $State 'bin'
$DefaultDest = Join-Path $env:USERPROFILE 'ClaudeBackups'
$DestFile = Join-Path $State 'dest'
$NameFile = Join-Path $State 'name'
function Dest {
  if (Test-Path $DestFile) { $d = (Get-Content $DestFile -Raw -Encoding UTF8).Trim(); if ($d) { return $d } }
  return $DefaultDest
}
$TaskName = 'Claude Backup'
$Script = Join-Path $Bin 'claude-backup.ps1'
$Paused = Join-Path $State 'paused'
$Title = 'Бэкап Claude'

function Msg($text, $buttons = 'OK', $icon = 'Information') {
  [System.Windows.Forms.MessageBox]::Show($text, $Title, $buttons, $icon)
}

function Is-Installed {
  (Test-Path $Script) -and ($null -ne (Get-ScheduledTask -TaskName $TaskName -ErrorAction SilentlyContinue))
}

function Install-Backup {
  New-Item -ItemType Directory -Force -Path $Bin, (Dest) | Out-Null
  Copy-Item -Force (Join-Path $Here 'claude-backup.ps1') $Script
  $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $Script)
  $user = "$env:USERDOMAIN\$env:USERNAME"
  # Checks every 10 minutes and at sign-in; the script itself decides when to make the one backup a day.
  $every10 = New-ScheduledTaskTrigger -Daily -At '00:00'
  $every10.Repetition = (New-ScheduledTaskTrigger -Once -At '00:00' -RepetitionInterval (New-TimeSpan -Minutes 10) `
    -RepetitionDuration (New-TimeSpan -Hours 23 -Minutes 59)).Repetition
  $triggers = @($every10, (New-ScheduledTaskTrigger -AtLogOn -User $user))
  $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Hours 2) -MultipleInstances IgnoreNew
  $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
  Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers -Settings $settings `
    -Principal $principal -Description 'Бэкап Claude: раз в сутки в выбранный промежуток времени' -Force | Out-Null
  Remove-Item $Paused -Force -ErrorAction SilentlyContinue
  Start-ScheduledTask -TaskName $TaskName
}

function Uninstall-Backup {
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
  Remove-Item $State -Recurse -Force -ErrorAction SilentlyContinue
}

function Last-Backup {
  $f = Get-ChildItem (Dest) -Filter 'claude-backup-*.zip' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if (-not $f) { return 'ещё не было' }
  return ('{0:dd.MM.yyyy} в {0:HH:mm}  ({1:N0} МБ)' -f $f.LastWriteTime, [math]::Max(1, $f.Length / 1MB))
}

$WindowFile = Join-Path $State 'window'
function Window {
  if (Test-Path $WindowFile) { $w = (Get-Content $WindowFile -Raw).Trim(); if ($w -match '^\d{2}:\d{2}-\d{2}:\d{2}$') { return $w } }
  return '18:00-22:00'
}

function Status-Text {
  if (-not (Is-Installed)) { return 'Автобэкап: не установлен' }
  if (Test-Path $Paused) { $on = 'ВЫКЛЮЧЕН (на паузе)'; $next = 'не будет, пока не включите' }
  else {
    $on = 'включён'
    $now = Get-Date
    $from, $to = (Window) -split '-'
    $today = $now.ToString('yyyy-MM-dd')
    $slot = if ($now.ToString('HH:mm') -ge $from) { $today } else { $now.AddDays(-1).ToString('yyyy-MM-dd') }
    $done = ''
    $sf = Join-Path $State 'last-slot'
    if (Test-Path $sf) { $done = (Get-Content $sf -Raw).Trim() }
    $next = if ($done -eq $slot) { if ($slot -eq $today) { "завтра между $from и $to" } else { "сегодня между $from и $to" } }
            elseif ($slot -eq $today) { "сегодня до $to" }
            else { 'в ближайшие 10 минут (вчерашний пропущен)' }
  }
  $name = if (Test-Path $NameFile) { (Get-Content $NameFile -Raw -Encoding UTF8).Trim() } else { '' }
  return "Автобэкап: $on`r`nВремя бэкапа: $((Window) -replace '-', ' – ')`r`nИмя в файлах: $name`r`nПапка: $(Dest)`r`nПоследний бэкап: $(Last-Backup)`r`nСледующий: $next`r`nХранятся бэкапы за 3 последних дня."
}

function Detect-Name {
  if (Test-Path $NameFile) { $n = (Get-Content $NameFile -Raw -Encoding UTF8).Trim(); if ($n) { return $n } }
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

function Ask-Name {
  $f = New-Object System.Windows.Forms.Form
  $f.Text = $Title; $f.StartPosition = 'CenterScreen'; $f.FormBorderStyle = 'FixedDialog'
  $f.MaximizeBox = $false; $f.MinimizeBox = $false
  $f.ClientSize = New-Object System.Drawing.Size(380, 130); $f.Font = New-Object System.Drawing.Font('Segoe UI', 10)
  $l = New-Object System.Windows.Forms.Label; $l.Text = 'Как вас подписывать в названии файла бэкапа?'
  $l.Location = New-Object System.Drawing.Point(12, 12); $l.Size = New-Object System.Drawing.Size(356, 24); $f.Controls.Add($l)
  $t = New-Object System.Windows.Forms.TextBox; $t.Text = (Detect-Name)
  $t.Location = New-Object System.Drawing.Point(12, 42); $t.Size = New-Object System.Drawing.Size(356, 28); $f.Controls.Add($t)
  $ok = New-Object System.Windows.Forms.Button; $ok.Text = 'Сохранить'; $ok.DialogResult = 'OK'
  $ok.Location = New-Object System.Drawing.Point(248, 84); $ok.Size = New-Object System.Drawing.Size(120, 32); $f.Controls.Add($ok)
  $f.AcceptButton = $ok
  [void]$f.ShowDialog()
  $n = $t.Text.Trim(); if (-not $n) { $n = Detect-Name }
  New-Item -ItemType Directory -Force -Path $State | Out-Null
  Set-Content -Path $NameFile -Value $n -Encoding UTF8
}

function Ask-Window {
  $f = New-Object System.Windows.Forms.Form
  $f.Text = $Title; $f.StartPosition = 'CenterScreen'; $f.FormBorderStyle = 'FixedDialog'
  $f.MaximizeBox = $false; $f.MinimizeBox = $false
  $f.ClientSize = New-Object System.Drawing.Size(400, 190); $f.Font = New-Object System.Drawing.Font('Segoe UI', 10)
  $l = New-Object System.Windows.Forms.Label
  $l.Text = 'В какой промежуток делать бэкап? Он сделается один раз в случайное время внутри. Если компьютер был выключен всё это время, бэкап сделается сразу при включении.'
  $l.Location = New-Object System.Drawing.Point(12, 10); $l.Size = New-Object System.Drawing.Size(376, 64); $f.Controls.Add($l)
  $from, $to = (Window) -split '-'
  function Picker($x, $value) {
    $p = New-Object System.Windows.Forms.DateTimePicker
    $p.Format = 'Custom'; $p.CustomFormat = 'HH:mm'; $p.ShowUpDown = $true
    $p.Value = [datetime]::Today.Add([TimeSpan]::Parse($value))
    $p.Location = New-Object System.Drawing.Point($x, 92); $p.Size = New-Object System.Drawing.Size(100, 28)
    $f.Controls.Add($p); return $p
  }
  $l1 = New-Object System.Windows.Forms.Label; $l1.Text = 'с'; $l1.Location = New-Object System.Drawing.Point(12, 95); $l1.Size = New-Object System.Drawing.Size(20, 24); $f.Controls.Add($l1)
  $pFrom = Picker 36 $from
  $l2 = New-Object System.Windows.Forms.Label; $l2.Text = 'до'; $l2.Location = New-Object System.Drawing.Point(150, 95); $l2.Size = New-Object System.Drawing.Size(28, 24); $f.Controls.Add($l2)
  $pTo = Picker 182 $to
  $ok = New-Object System.Windows.Forms.Button; $ok.Text = 'Сохранить'; $ok.DialogResult = 'OK'
  $ok.Location = New-Object System.Drawing.Point(150, 144); $ok.Size = New-Object System.Drawing.Size(120, 32); $f.Controls.Add($ok)
  $cancel = New-Object System.Windows.Forms.Button; $cancel.Text = 'Отмена'; $cancel.DialogResult = 'Cancel'
  $cancel.Location = New-Object System.Drawing.Point(278, 144); $cancel.Size = New-Object System.Drawing.Size(110, 32); $f.Controls.Add($cancel)
  $f.AcceptButton = $ok; $f.CancelButton = $cancel
  if ($f.ShowDialog() -ne 'OK') { return }
  $a = $pFrom.Value.ToString('HH:mm'); $b = $pTo.Value.ToString('HH:mm')
  if ($b -le $a) { Msg 'Время «до» должно быть позже времени «с», в пределах одних суток. Например: с 18:00 до 22:00.' 'OK' 'Warning' | Out-Null; return }
  New-Item -ItemType Directory -Force -Path $State | Out-Null
  Set-Content -Path $WindowFile -Value "$a-$b" -Encoding ASCII
  Msg "Сохранено. Бэкап будет делаться один раз в день между $a и $b." | Out-Null
}

function Choose-Dest {
  $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
  $dlg.Description = 'Выберите папку, куда сохранять бэкапы Claude'
  $dlg.SelectedPath = (Dest)
  if ($dlg.ShowDialog() -ne 'OK' -or -not $dlg.SelectedPath) { return }
  Set-Content -Path $DestFile -Value $dlg.SelectedPath -Encoding UTF8
  Msg "Теперь бэкапы будут сохраняться в:`r`n$($dlg.SelectedPath)`r`n`r`nСтарые бэкапы остались в прежней папке." | Out-Null
}

try {
  if (-not (Is-Installed)) {
    $r = Msg ("Бэкап Claude ещё не установлен.`r`n`r`nРаз в сутки, вечером (с 18:00 до 22:00, время потом можно поменять), будет сохраняться полный бэкап Claude в папку ClaudeBackups в вашей папке пользователя. Если вечером компьютер был выключен, бэкап сделается утром при включении. После каждого бэкапа появится уведомление. Хранятся бэкапы за 3 последних дня.`r`n`r`nПароли и токены входа в бэкап не попадают.`r`n`r`nУстановить?") 'YesNo' 'Question'
    if ($r -ne 'Yes') { exit 0 }
    Ask-Name
    Install-Backup
    Msg "Установлено! Первый бэкап сейчас сделается сам, файл появится в папке ClaudeBackups.`r`n`r`nЧтобы управлять бэкапом, снова откройте файл «Claude Backup»." | Out-Null
  } else {
    Copy-Item -Force (Join-Path $Here 'claude-backup.ps1') $Script   # keep installed copy up to date
  }
} catch {
  Msg ("Не получилось установить автобэкап.`r`n`r`n$_`r`n`r`nСделайте снимок экрана этого окна и отправьте тому, кто помогает с настройкой.") 'OK' 'Error' | Out-Null
  exit 1
}

$form = New-Object System.Windows.Forms.Form
$form.Text = $Title
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false
$form.ClientSize = New-Object System.Drawing.Size(440, 530)
$form.Font = New-Object System.Drawing.Font('Segoe UI', 10)

$status = New-Object System.Windows.Forms.Label
$status.Location = New-Object System.Drawing.Point(16, 12)
$status.Size = New-Object System.Drawing.Size(410, 170)
$form.Controls.Add($status)

function Add-Button($text, $y) {
  $b = New-Object System.Windows.Forms.Button
  $b.Text = $text
  $b.Location = New-Object System.Drawing.Point(16, $y)
  $b.Size = New-Object System.Drawing.Size(408, 34)
  $form.Controls.Add($b)
  return $b
}
$bNow = Add-Button 'Сделать бэкап сейчас' 192
$bOpen = Add-Button 'Открыть папку с бэкапами' 232
$bWin = Add-Button 'Время бэкапа' 272
$bDest = Add-Button 'Выбрать папку для бэкапов' 312
$bName = Add-Button 'Изменить имя в названии файла' 352
$bToggle = Add-Button '' 392
$bRemove = Add-Button 'Удалить автобэкап полностью' 432
$bClose = Add-Button 'Закрыть' 482

function Refresh {
  $status.Text = Status-Text
  $bToggle.Text = if (Test-Path $Paused) { 'Включить автобэкап' } else { 'Выключить автобэкап (пауза)' }
}

$bNow.Add_Click({
  $status.Text = 'Делаю бэкап, это может занять пару минут…'
  $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor; $form.Enabled = $false; $form.Refresh()
  $p = Start-Process powershell.exe -WindowStyle Hidden -Wait -PassThru `
    -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$Script`"", '-Now')
  $form.Cursor = [System.Windows.Forms.Cursors]::Default; $form.Enabled = $true
  $after = Get-ChildItem (Dest), $DefaultDest -Filter 'claude-backup-*.zip' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if ($p.ExitCode -eq 0 -and $after -and $after.LastWriteTime -gt (Get-Date).AddMinutes(-30)) {
    if ((Msg "Готово! Бэкап сохранён:`r`n$($after.Name)`r`n`r`nПоказать файл?" 'YesNo') -eq 'Yes') {
      Start-Process explorer.exe "/select,`"$($after.FullName)`""
    }
  } else {
    Msg "Не получилось сделать бэкап.`r`nПодробности в файле:`r`n$State\backup.log`r`n`r`nОтправьте этот файл тому, кто помогает с настройкой." 'OK' 'Error' | Out-Null
  }
  Refresh
})
$bOpen.Add_Click({ $d = Dest; New-Item -ItemType Directory -Force -Path $d | Out-Null; Start-Process explorer.exe "`"$d`"" })
$bWin.Add_Click({ Ask-Window; Refresh })
$bDest.Add_Click({ Choose-Dest; Refresh })
$bName.Add_Click({ Ask-Name; Refresh })
$bToggle.Add_Click({
  if (Test-Path $Paused) {
    Remove-Item $Paused -Force
    Msg 'Автобэкап снова включён.' | Out-Null
  } else {
    New-Item -ItemType File -Force -Path $Paused | Out-Null
    Msg 'Автобэкап выключен. Бэкапы больше не будут делаться сами, пока вы не включите его снова здесь.' | Out-Null
  }
  Refresh
})
$bRemove.Add_Click({
  $r = Msg "Удалить автобэкап? Расписание и программа бэкапа будут удалены с этого компьютера.`r`n`r`nУже сделанные бэкапы останутся в папке:`r`n$(Dest)" 'YesNo' 'Warning'
  if ($r -eq 'Yes') {
    Uninstall-Backup
    Msg 'Автобэкап удалён. Папку с бэкапами можно удалить вручную, если она больше не нужна.' | Out-Null
    $form.Close()
  }
})
$bClose.Add_Click({ $form.Close() })

Refresh
[void]$form.ShowDialog()
