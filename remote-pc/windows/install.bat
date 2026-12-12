@echo off
REM Double-clic : lance l'installation RemotePC (demande les droits administrateur)
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0install.ps1" %*
pause
