@echo off
if not exist "%~dp0StaySpicy.ps1" (
  echo Extract the whole zip first, then run this file again.
  pause
  exit /b 1
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0StaySpicy.ps1" -Install
set RESULT=%ERRORLEVEL%
if not "%RESULT%"=="0" pause
if "%RESULT%"=="0" if exist "%LOCALAPPDATA%\StaySpicy\StaySpicy.exe" start "" "%LOCALAPPDATA%\StaySpicy\StaySpicy.exe"
exit /b %RESULT%
