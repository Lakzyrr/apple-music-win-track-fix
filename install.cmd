@echo off
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0src\Patch-AppleMusic.ps1" -Action Install -EnableAutoUpdate
pause
