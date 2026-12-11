Option Explicit
Dim fso, shell, appDir, scriptPath, localAppData, cand1, cand2, pwshPath, cmd

Set fso = CreateObject("Scripting.FileSystemObject")
Set shell = CreateObject("WScript.Shell")

appDir = fso.GetParentFolderName(WScript.ScriptFullName)
scriptPath = fso.BuildPath(appDir, "StudyFocus.ps1")
localAppData = shell.ExpandEnvironmentStrings("%LOCALAPPDATA%")

cand1 = localAppData & "\Programs\PowerShell\7\pwsh.exe"
cand2 = "C:\Program Files\PowerShell\7\pwsh.exe"

If fso.FileExists(cand1) Then
    pwshPath = cand1
ElseIf fso.FileExists(cand2) Then
    pwshPath = cand2
Else
    pwshPath = "pwsh.exe"
End If

cmd = """" & pwshPath & """ -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File """ & scriptPath & """"

On Error Resume Next
shell.Run cmd, 0, False
If Err.Number <> 0 Then
    MsgBox "启动 StudyFocus 失败（未找到 PowerShell 7）：" & Err.Description, vbExclamation, "StudyFocus"
End If
