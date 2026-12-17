@echo off
setlocal
title Portable Save Sync

powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0_portable-sync.ps1" %*
exit /b %ERRORLEVEL%
