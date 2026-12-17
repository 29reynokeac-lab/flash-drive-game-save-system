@echo off
setlocal
set "PORTABLE_MANAGEMODE=1"
call "%~dp0_portable-sync.bat"
exit /b %ERRORLEVEL%
