@echo off
setlocal
title Portable Save Sync

set "GAME_DIR=%~1"
if "%GAME_DIR:~-1%"=="\" set "GAME_DIR=%GAME_DIR:~0,-1%"

powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0_portable-sync.ps1" "%GAME_DIR%" "%~2" "%~3" "%~4" "%~5"
exit /b %ERRORLEVEL%
