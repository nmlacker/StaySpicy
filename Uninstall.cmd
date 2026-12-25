@echo off
if not exist "%~dp0StaySpicy.ps1" (
  echo Extract the whole zip first, then run this file again.
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0StaySpicy.ps1" -Uninstall
set RESULT=%ERRORLEVEL%
pause
exit /b %RESULT%
