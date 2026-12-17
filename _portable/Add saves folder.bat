@echo off
setlocal
set "PORTABLE_ADDMODE=1"
call "%~dp0_portable-sync.bat"
exit /b %ERRORLEVEL%
