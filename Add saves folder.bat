@echo off
setlocal
set "PORTABLE_ADDMODE=1"
call "%~dp0_portable-sync.bat" "%~dp0" "Hollow Knight" "hollow_knight.exe" LOCALLOW "Team Cherry\Hollow Knight"
exit /b %ERRORLEVEL%
