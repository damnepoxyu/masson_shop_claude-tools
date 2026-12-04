' Starts a Claude Backup PowerShell script without any console window flashing on screen.
' Usage: wscript.exe launch.vbs <script.ps1> [arguments]
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh = CreateObject("WScript.Shell")
If WScript.Arguments.Count = 0 Then WScript.Quit 1
dir = fso.GetParentFolderName(WScript.ScriptFullName)
rest = ""
For i = 1 To WScript.Arguments.Count - 1
  rest = rest & " " & WScript.Arguments(i)
Next
cmd = "powershell.exe -NoProfile -NonInteractive -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & dir & "\" & WScript.Arguments(0) & """" & rest
WScript.Quit sh.Run(cmd, 0, True)
