@echo off
rem Double-click this file to start Tracklane on http://localhost:3000
rem Requires PowerShell 7 and a running SQL Server instance (see README.md)
cd /d "%~dp0"
where pwsh >nul 2>nul
if errorlevel 1 (
  echo PowerShell 7 ^(pwsh^) is required. Install it with:
  echo     winget install Microsoft.PowerShell
  pause
  exit /b 1
)
pwsh -NoProfile -ExecutionPolicy Bypass -File "%~dp0server.ps1" %*
if errorlevel 1 pause
