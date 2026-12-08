' Launch a watcher .ps1 with no console window (used by the startup shortcut).
' Usage: wscript run-watch-hidden.vbs [scriptName.ps1]
Dim fso, sh, dir, scriptName, cmd
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh = CreateObject("WScript.Shell")
dir = fso.GetParentFolderName(WScript.ScriptFullName)
sh.CurrentDirectory = dir
scriptName = "watch.ps1"
If WScript.Arguments.Count > 0 Then scriptName = WScript.Arguments(0)
cmd = "powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & dir & "\" & scriptName & """"
sh.Run cmd, 0, False