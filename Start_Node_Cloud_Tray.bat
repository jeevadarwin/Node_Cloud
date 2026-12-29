@echo off
cd /d "%~dp0"
where pythonw >nul 2>nul
if %ERRORLEVEL%==0 (
  start "" /B pythonw "%~dp0tray.py"
) else (
  start "" /B python "%~dp0tray.py"
)
