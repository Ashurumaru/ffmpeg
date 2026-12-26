@echo off
rem Same as transcribe.cmd, but recognizes Russian only (-Language ru, no auto-detection).
rem Double-click it, drop files onto it, or pass parameters, for example:
rem   transcribe-ru.cmd -Formats txt,srt
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0scripts\transcribe.ps1" -Language ru %*
set "EXITCODE=%ERRORLEVEL%"
pause
exit /b %EXITCODE%
