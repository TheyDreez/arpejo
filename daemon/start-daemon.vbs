Set fso = CreateObject("Scripting.FileSystemObject")
scriptDir = fso.GetParentFolderName(WScript.ScriptFullName)
daemonPath = fso.BuildPath(scriptDir, "bridge-daemon.js")
Set WshShell = CreateObject("WScript.Shell")
WshShell.Run "node.exe """ & daemonPath & """", 0, False
