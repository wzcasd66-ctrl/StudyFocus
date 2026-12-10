@echo off
chcp 65001 >nul
set "PWSH=%LOCALAPPDATA%\Programs\PowerShell\7\pwsh.exe"
if not exist "%PWSH%" set "PWSH=C:\Program Files\PowerShell\7\pwsh.exe"
if not exist "%PWSH%" set "PWSH=pwsh.exe"
start "" /B "%PWSH%" -NoProfile -STA -WindowStyle Hidden -File "%~dp0StudyFocus.ps1" -TestNow
