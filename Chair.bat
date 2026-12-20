@echo off
setlocal
cd /d "%~dp0"
set "PS=%SystemRoot%\System32\WindowsPowerShell\v1.0\powershell.exe"
set "LOG=%~dp0gui_run.log"
del "%LOG%" 2>nul

"%PS%" -NoProfile -STA -ExecutionPolicy Bypass -File "%~dp0gui.ps1" >"%LOG%" 2>&1

if errorlevel 1 (
  echo.
  echo [Chair] failed to start. Error log:
  echo ----------------------------------------
  type "%LOG%"
  echo ----------------------------------------
  "%PS%" -NoProfile -ExecutionPolicy Bypass -Command "Add-Type -AssemblyName System.Windows.Forms; [void][System.Windows.Forms.MessageBox]::Show((Get-Content '%LOG%' -Raw -EA SilentlyContinue), 'Chair - startup failed')" 2>nul
  pause
)
