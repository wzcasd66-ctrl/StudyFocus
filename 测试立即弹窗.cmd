@echo off
setlocal
set "PWSH=%LOCALAPPDATA%\Programs\PowerShell\7\pwsh.exe"
if not exist "%PWSH%" set "PWSH=C:\Program Files\PowerShell\7\pwsh.exe"
if not exist "%PWSH%" set "PWSH=pwsh.exe"
start "" /B "%PWSH%" -NoProfile -ExecutionPolicy Bypass -STA -WindowStyle Hidden -File "%~dp0StudyFocus.ps1" -TestNow
endlocal
