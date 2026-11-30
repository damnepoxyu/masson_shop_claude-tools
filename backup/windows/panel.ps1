# Панель управления бэкапом Claude для Windows 10/11. Запускается через "Claude Backup.bat".
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Windows.Forms, System.Drawing
[System.Windows.Forms.Application]::EnableVisualStyles()

$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$State = Join-Path $env:LOCALAPPDATA 'ClaudeBackup'
$Bin = Join-Path $State 'bin'
$Dest = Join-Path $env:USERPROFILE 'ClaudeBackups'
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
  New-Item -ItemType Directory -Force -Path $Bin, $Dest | Out-Null
  Copy-Item -Force (Join-Path $Here 'claude-backup.ps1') $Script
  $action = New-ScheduledTaskAction -Execute 'powershell.exe' `
    -Argument ('-NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File "{0}"' -f $Script)
  $user = "$env:USERDOMAIN\$env:USERNAME"
  $triggers = @(
    (New-ScheduledTaskTrigger -Daily -At '20:00'),
    (New-ScheduledTaskTrigger -AtLogOn -User $user)
  )
  $settings = New-ScheduledTaskSettingsSet -StartWhenAvailable -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -ExecutionTimeLimit (New-TimeSpan -Hours 2) -MultipleInstances IgnoreNew
  $principal = New-ScheduledTaskPrincipal -UserId $user -LogonType Interactive -RunLevel Limited
  Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $triggers -Settings $settings `
    -Principal $principal -Description 'Ежедневный бэкап Claude в папку ClaudeBackups' -Force | Out-Null
  Remove-Item $Paused -Force -ErrorAction SilentlyContinue
  Start-ScheduledTask -TaskName $TaskName
}

function Uninstall-Backup {
  Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
  Remove-Item $State -Recurse -Force -ErrorAction SilentlyContinue
}

function Last-Backup {
  $f = Get-ChildItem $Dest -Filter 'claude-backup-*.zip' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1
  if (-not $f) { return 'ещё не было' }
  return ('{0:dd.MM.yyyy} в {0:HH:mm}  ({1:N0} МБ)' -f $f.LastWriteTime, [math]::Max(1, $f.Length / 1MB))
}

function Status-Text {
  if (-not (Is-Installed)) { return 'Автобэкап: не установлен' }
  if (Test-Path $Paused) { $on = 'ВЫКЛЮЧЕН (на паузе)'; $next = 'не будет, пока не включите' }
  else { $on = 'включён'; $next = if ((Get-Date).Hour -ge 20) { 'завтра в 20:00' } else { 'сегодня в 20:00' } }
  return "Автобэкап: $on`r`nПоследний бэкап: $(Last-Backup)`r`nСледующий: $next`r`n`r`nХранятся 3 последних бэкапа в папке ClaudeBackups."
}

try {
  if (-not (Is-Installed)) {
    $r = Msg ("Бэкап Claude ещё не установлен.`r`n`r`nКаждый вечер в 20:00 будет сохраняться полный бэкап Claude в папку ClaudeBackups (в вашей папке пользователя). Если компьютер был выключен, бэкап сделается при следующем включении. Хранятся 3 последних бэкапа.`r`n`r`nПароли и токены входа в бэкап не попадают.`r`n`r`nУстановить?") 'YesNo' 'Question'
    if ($r -ne 'Yes') { exit 0 }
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
$form.ClientSize = New-Object System.Drawing.Size(420, 330)
$form.Font = New-Object System.Drawing.Font('Segoe UI', 10)

$status = New-Object System.Windows.Forms.Label
$status.Location = New-Object System.Drawing.Point(16, 12)
$status.Size = New-Object System.Drawing.Size(390, 100)
$form.Controls.Add($status)

function Add-Button($text, $y) {
  $b = New-Object System.Windows.Forms.Button
  $b.Text = $text
  $b.Location = New-Object System.Drawing.Point(16, $y)
  $b.Size = New-Object System.Drawing.Size(388, 34)
  $form.Controls.Add($b)
  return $b
}
$bNow = Add-Button 'Сделать бэкап сейчас' 118
$bOpen = Add-Button 'Открыть папку с бэкапами' 158
$bToggle = Add-Button '' 198
$bRemove = Add-Button 'Удалить автобэкап полностью' 238
$bClose = Add-Button 'Закрыть' 284

function Refresh {
  $status.Text = Status-Text
  $bToggle.Text = if (Test-Path $Paused) { 'Включить автобэкап' } else { 'Выключить автобэкап (пауза)' }
}

$bNow.Add_Click({
  $status.Text = 'Делаю бэкап, это может занять пару минут…'
  $form.Cursor = [System.Windows.Forms.Cursors]::WaitCursor; $form.Enabled = $false; $form.Refresh()
  $before = (Get-ChildItem $Dest -Filter 'claude-backup-*.zip' -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1).Name
  $p = Start-Process powershell.exe -WindowStyle Hidden -Wait -PassThru `
    -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$Script`"", '-Now')
  $form.Cursor = [System.Windows.Forms.Cursors]::Default; $form.Enabled = $true
  $after = Get-ChildItem $Dest -Filter 'claude-backup-*.zip' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
  if ($p.ExitCode -eq 0 -and $after -and $after.LastWriteTime -gt (Get-Date).AddMinutes(-30)) {
    if ((Msg "Готово! Бэкап сохранён:`r`n$($after.Name)`r`n`r`nПоказать файл?" 'YesNo') -eq 'Yes') {
      Start-Process explorer.exe "/select,`"$($after.FullName)`""
    }
  } else {
    Msg "Не получилось сделать бэкап.`r`nПодробности в файле:`r`n$State\backup.log`r`n`r`nОтправьте этот файл тому, кто помогает с настройкой." 'OK' 'Error' | Out-Null
  }
  Refresh
})
$bOpen.Add_Click({ New-Item -ItemType Directory -Force -Path $Dest | Out-Null; Start-Process explorer.exe "`"$Dest`"" })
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
  $r = Msg "Удалить автобэкап? Расписание и программа бэкапа будут удалены с этого компьютера.`r`n`r`nУже сделанные бэкапы в папке ClaudeBackups останутся." 'YesNo' 'Warning'
  if ($r -eq 'Yes') {
    Uninstall-Backup
    Msg 'Автобэкап удалён. Папку ClaudeBackups можно удалить вручную, если она больше не нужна.' | Out-Null
    $form.Close()
  }
})
$bClose.Add_Click({ $form.Close() })

Refresh
[void]$form.ShowDialog()
