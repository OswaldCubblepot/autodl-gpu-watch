@echo off
chcp 65001 >nul
cd /d "%~dp0"
echo Starting AutoDL stock watcher (close this window to stop)...
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0watch-stock.ps1"
echo.
echo Watcher stopped. Press any key to close.
pause >nul